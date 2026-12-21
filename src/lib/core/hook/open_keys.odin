package hook

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"

// Sentinel `Open_Keys.repeat` indicating no duplicate key has been observed.
NO_REPEAT :: max(u64)

// Default stack buffer capacity (`[OPEN_KEYS_INLINE]Open_Key`) for `Open_Keys`.
OPEN_KEYS_INLINE :: 64

// Maximum key count per object checked pairwise when all keys are undecoded `.String`/`.Plain`.
@(private = "file")
OPEN_KEYS_PAIRED :: 12

// Stack-backed open-addressed slot table capacity before spilling to `Open_Keys.allocator`.
@(private = "file")
OPEN_KEYS_SLOTS_INLINE :: 128

// Key entry held on an `Open_Keys` stack while its enclosing object is open.
Open_Key :: struct {
	key:   tape.Token,
	depth: u32,
	_pad:  u32,
}

#assert(size_of(Open_Key) == 24)

// Stack-backed streaming duplicate-key detector for `.Refuse` reads.
// Collects keys of open objects into caller-supplied inline storage (spilling to `allocator` only when deeper or
// wider than `room`) and checks each object on close using pairwise comparison for small plain objects and a
// stack-backed open-addressed hash table otherwise.
//
// Precedence: if `refused != nil`, allocation failed (OOM) and takes precedence over `repeat` (an earlier
// duplicate in an outer or unchecked object may have been missed).
Open_Keys :: struct {
	// Hot path + pairwise check fields grouped in Cache Line 1 (offsets 0..63 on 64-bit).
	// `depth`/`refused` separate `n` from `room`/`held` so LLVM keeps `n` as an 8-byte `ldr`, avoiding 16-byte `ldp`
	// store-forwarding stalls after `k.n += 1` in `open_keys_key`.
	n:         int,
	depth:     u32,
	refused:   runtime.Allocator_Error,
	room:      [^]Open_Key,
	held:      int,
	repeat:    u64,
	src:       []u8,
	format:    ^tape.Format,
	// Cold spill / destroy state in Cache Line 2 (offsets 64..103 on 64-bit; 104 B total).
	inline:    int,
	allocator: runtime.Allocator,
	ctx:       ^runtime.Context,
	seed:      u64,
}

#assert(size_of(Open_Keys) % size_of(u64) == 0 && align_of(Open_Keys) <= align_of(u64))
#assert(offset_of(Open_Keys, inline) == 64 when size_of(int) == 8 else true)
#assert(u8(tape.Kind.Plain) - u8(tape.Kind.String) == 1)

// Initializes `k` backed by caller-owned inline slice `room` (may be nil to allocate on first spill).
open_keys_init :: #force_inline proc "contextless" (k: ^Open_Keys, room: []Open_Key, src: []u8, format: ^tape.Format, allocator: runtime.Allocator, ctx: ^runtime.Context = nil, seed: u64 = 0) {
	k^ = {
		room      = raw_data(room),
		held      = len(room),
		inline    = len(room),
		src       = src,
		format    = format,
		allocator = allocator,
		ctx       = ctx,
		repeat    = NO_REPEAT,
		seed      = seed,
	}
}

// Frees any heap buffer grown past `room`. Safe on zero-initialized `Open_Keys{}` and idempotent.
open_keys_destroy :: #force_inline proc "contextless" (k: ^Open_Keys) {
	if k.held > k.inline {
		open_keys_free_heap(k)
	}
	k.room = nil
	k.held = 0
	k.inline = 0
	k.n = 0
}

@(private = "file", cold)
open_keys_free_heap :: #force_no_inline proc "contextless" (k: ^Open_Keys) {
	context = k.ctx^ if k.ctx != nil else runtime.default_context()
	free_stack(k.room, k.held, k.inline, k.allocator)
}

Skip_Mode :: enum u8 { None, Skip, Pass, Rest }
Skip_Gate :: struct {
	open: int,
	mode: Skip_Mode,
}

// Returns true when `t` lies inside skipped content and must be withheld from the inner hook.
// A skipped container's matching `.End` still reaches the inner hook (returns false).
skip_gate_withheld :: #force_inline proc "contextless" (g: ^Skip_Gate, t: tape.Token) -> bool {
	opens := t.role == .Value && (t.kind == .Array || t.kind == .Object)
	switch g.mode {
	case .None:
		return false
	case .Rest:
		return true
	case .Pass:
		if t.kind == .End {
			g.open -= 1
		} else if opens {
			g.open += 1
		}
		if g.open == 0 {
			g.mode = .None
		}
		return true
	case .Skip:
		if t.kind != .End {
			if opens {
				g.open += 1
			}
			return true
		}
		if g.open > 0 {
			g.open -= 1
			return true
		}
		g.mode = .None
	}
	return false
}

skip_gate_record :: #force_inline proc "contextless" (g: ^Skip_Gate, act: Action, t: tape.Token) {
	opens := t.role == .Value && (t.kind == .Array || t.kind == .Object)
	#partial switch act {
	case .Skip:
		if opens {
			g^ = {0, .Skip}
		} else if t.role == .Key {
			g^ = {0, .Pass}
		}
	case .Rest:
		if opens {
			g.mode = .Rest
		}
	}
}

// Records key, container-open, or container-close token `t`, judging an object's keys when it closes.
open_keys_token :: #force_inline proc "contextless" (k: ^Open_Keys, t: tape.Token) #no_bounds_check {
	if t.role == .Key {
		open_keys_key(k, t)
	} else if t.role == .Value && t.kind >= .Array {
		if t.kind == .End {
			open_keys_close(k)
		} else {
			open_keys_open(k)
		}
	}
}

// Records one key token `t` in the innermost open object at `k.depth`.
open_keys_key :: #force_inline proc "contextless" (k: ^Open_Keys, t: tape.Token) #no_bounds_check {
	if k.refused != nil {
		return
	}
	if k.n == k.held && !open_keys_grow(k) {
		return
	}
	k.room[k.n] = {key = t, depth = k.depth}
	k.n += 1
}

// Advances container nesting depth for an `.Array` or `.Object` opening.
open_keys_open :: #force_inline proc "contextless" (k: ^Open_Keys) {
	k.depth += 1
}

// Closes the innermost container, judging its keys if any were recorded at `k.depth`.
// Invariant for `#no_bounds_check`: `k.n > 0` guarantees `k.room[k.n - 1]` and (when `k.n > 1`) `k.room[k.n - 2]` are in bounds.
open_keys_close :: #force_inline proc "contextless" (k: ^Open_Keys) #no_bounds_check {
	d := k.depth
	if k.refused == nil && k.n > 0 && k.room[k.n - 1].depth == d {
		if k.n == 1 || k.room[k.n - 2].depth != d {
			k.n -= 1
		} else {
			open_keys_judge(k)
		}
	}
	if d > 0 {
		k.depth = d - 1
	}
}

// Judges all objects still open (e.g. after a walk fault or early stop) so an earlier duplicate is not missed.
open_keys_finish :: proc "contextless" (k: ^Open_Keys) #no_bounds_check {
	for k.n > 0 && k.refused == nil {
		k.depth = k.room[k.n - 1].depth
		open_keys_judge(k)
	}
}

// Non-destructively checks every currently open object in `k` for duplicate keys without popping `k.room`.
open_keys_check_open :: proc "contextless" (k: ^Open_Keys) #no_bounds_check {
	if k.refused != nil || k.n < 2 {
		return
	}
	i := 0
	for i < k.n {
		d := k.room[i].depth
		not_plain := tape.plain_key_fail(&k.room[i].key)
		j := i + 1
		for j < k.n && k.room[j].depth == d {
			not_plain |= tape.plain_key_fail(&k.room[j].key)
			j += 1
		}
		if j - i >= 2 {
			open_keys_check_group(k, k.room[i:j], not_plain == 0)
			if k.repeat != NO_REPEAT || k.refused != nil {
				return
			}
		}
		i = j
	}
}

// Returns the first byte offset of key token `t`'s spelling (adjusting for opening delimiters via `k.format.bounds`).
open_key_start :: #force_inline proc "contextless" (k: ^Open_Keys, t: tape.Token) -> u64 {
	at := t.lo
	if k.format != nil && k.format.bounds != nil {
		head, _ := k.format.bounds(k.src, t)
		at -= min(at, u64(head))
	}
	return at
}

// Records key `t` as a duplicate at the first byte of its spelling, keeping the earliest offset seen.
open_keys_repeat :: #force_inline proc "contextless" (k: ^Open_Keys, t: tape.Token) {
	k.repeat = min(k.repeat, open_key_start(k, t))
}

@(private = "file", cold)
open_keys_alloc :: #force_no_inline proc(k: ^Open_Keys, need, align: int) -> (rawptr, bool) {
	raw, aerr := runtime.mem_alloc_non_zeroed(need, align, k.allocator)
	if err := took(aerr, raw_data(raw), need); err != nil || len(raw) < need {
		if raw_data(raw) != nil {
			runtime.mem_free_with_size(raw_data(raw), len(raw), k.allocator)
		}
		k.refused = err if err != nil else .Out_Of_Memory
		return nil, false
	}
	return raw_data(raw), true
}

@(private = "file", cold)
open_keys_grow :: #force_no_inline proc "contextless" (k: ^Open_Keys) -> bool {
	if u64(k.n) >= u64(max(u32)) {
		k.refused = .Out_Of_Memory
		return false
	}
	context = k.ctx^ if k.ctx != nil else runtime.default_context()
	if k.held <= 0 {
		ptr, ok := open_keys_alloc(k, OPEN_KEYS_INLINE * size_of(Open_Key), align_of(Open_Key))
		if !ok {
			return false
		}
		k.room, k.held = ([^]Open_Key)(ptr), OPEN_KEYS_INLINE
		return true
	}
	if err := grow_stack(&k.room, &k.held, k.inline, k.allocator); err != nil {
		k.refused = err
		return false
	}
	return true
}

// Overlapping-word byte equality; caller guarantees `n >= 0` and `a[:n]`, `b[:n]` are readable.
@(private = "file")
open_bytes_eq :: #force_inline proc "contextless" (a, b: [^]u8, n: int) -> bool #no_bounds_check {
	if n <= 16 {
		if n >= 8 {
			return intrinsics.unaligned_load((^u64)(a)) == intrinsics.unaligned_load((^u64)(b)) &&
				intrinsics.unaligned_load((^u64)(a[n - 8:])) == intrinsics.unaligned_load((^u64)(b[n - 8:]))
		}
		if n >= 4 {
			return intrinsics.unaligned_load((^u32)(a)) == intrinsics.unaligned_load((^u32)(b)) &&
				intrinsics.unaligned_load((^u32)(a[n - 4:])) == intrinsics.unaligned_load((^u32)(b[n - 4:]))
		}
		if n >= 2 {
			return intrinsics.unaligned_load((^u16)(a)) == intrinsics.unaligned_load((^u16)(b)) &&
				intrinsics.unaligned_load((^u16)(a[n - 2:])) == intrinsics.unaligned_load((^u16)(b[n - 2:]))
		}
		return n == 0 || a[0] == b[0]
	}
	i := 0
	for i + 8 <= n {
		if intrinsics.unaligned_load((^u64)(a[i:])) != intrinsics.unaligned_load((^u64)(b[i:])) {
			return false
		}
		i += 8
	}
	return intrinsics.unaligned_load((^u64)(a[n - 8:])) == intrinsics.unaligned_load((^u64)(b[n - 8:]))
}

@(private = "file")
open_keys_judge :: #force_no_inline proc "contextless" (k: ^Open_Keys) #no_bounds_check {
	d := k.depth
	end := k.n
	from := end - 1
	not_plain := tape.plain_key_fail(&k.room[from].key)
	for from > 0 && k.room[from - 1].depth == d {
		from -= 1
		not_plain |= tape.plain_key_fail(&k.room[from].key)
	}
	k.n = from
	keys := k.room[from:end]
	if len(keys) < 2 {
		return
	}
	open_keys_check_group(k, keys, not_plain == 0)
}

@(private = "file")
open_keys_check_group :: #force_inline proc "contextless" (k: ^Open_Keys, keys: []Open_Key, all_plain: bool) #no_bounds_check {
	if all_plain && len(keys) <= OPEN_KEYS_PAIRED {
		base := raw_data(k.src)
		for i in 1 ..< len(keys) {
			a := keys[i].key
			an, ap := a.n, base[a.lo:]
			for j in 0 ..< i {
				b := keys[j].key
				if b.n == an && b.kind == a.kind && open_bytes_eq(base[b.lo:], ap, int(an)) {
					open_keys_repeat(k, a)
					return
				}
			}
		}
		return
	}
	open_keys_hashed(k, keys, all_plain)
}

// Kept out-of-line so `open_keys_judge` does not allocate the 512 B inline hash table on small-object closes.
@(private = "file")
open_keys_hashed :: #force_no_inline proc "contextless" (k: ^Open_Keys, keys: []Open_Key, all_plain: bool) #no_bounds_check {
	if len(keys) > max(int) / (4 * size_of(u32)) || u64(len(keys)) >= u64(max(u32)) {
		k.refused = .Out_Of_Memory
		return
	}
	need_slots := uint(2 * len(keys))
	size := max(16, int(uint(1) << (8 * size_of(uint) - intrinsics.count_leading_zeros(need_slots - 1))))
	small: [OPEN_KEYS_SLOTS_INLINE]u32 = ---
	slots: []u32
	heap_slots := false
	if size <= OPEN_KEYS_SLOTS_INLINE {
		slots = small[:size]
	} else {
		context = k.ctx^ if k.ctx != nil else runtime.default_context()
		ptr, ok := open_keys_alloc(k, size * size_of(u32), align_of(u32))
		if !ok {
			return
		}
		slots, heap_slots = ([^]u32)(ptr)[:size], true
	}
	defer if heap_slots {
		context = k.ctx^ if k.ctx != nil else runtime.default_context()
		runtime.mem_free_with_size(raw_data(slots), size * size_of(u32), k.allocator)
	}
	intrinsics.mem_zero(raw_data(slots), size * size_of(u32))
	mask := u32(size - 1)
	src := k.src
	base := raw_data(src)
	if all_plain {
		for &e, i in keys {
			ek := e.key
			en := int(ek.n)
			ep := base[ek.lo:]
			at := tape.text_hash(ep[:en], k.seed) & mask
			for ; slots[at] != 0; at = (at + 1) & mask {
				prev := keys[slots[at] - 1].key
				if prev.n == ek.n && prev.kind == ek.kind && open_bytes_eq(base[prev.lo:], ep, en) {
					open_keys_repeat(k, ek)
					return
				}
			}
			slots[at] = u32(i + 1)
		}
		return
	}
	fmt := k.format
	has_same := fmt != nil && fmt.same_text != nil
	for &e, i in keys {
		ek := e.key
		h := tape.token_key_hash(src, fmt, ek, k.seed)
		at := h & mask
		for ; slots[at] != 0; at = (at + 1) & mask {
			prev := keys[slots[at] - 1].key
			same: bool
			if has_same {
				same = tape.same_keys(fmt, src, prev, src, ek)
			} else {
				same = prev.n == ek.n && prev.kind == ek.kind && open_bytes_eq(base[prev.lo:], base[ek.lo:], int(ek.n))
			}
			if same {
				open_keys_repeat(k, ek)
				return
			}
		}
		slots[at] = u32(i + 1)
	}
}
