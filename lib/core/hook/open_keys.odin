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
	room:      [^]Open_Key,
	held:      int,
	inline:    int,
	n:         int,
	src:       []u8,
	format:    ^tape.Format,
	allocator: runtime.Allocator,
	ctx:       ^runtime.Context,
	repeat:    u64,
	depth:     u32,
	refused:   runtime.Allocator_Error,
}

#assert(size_of(Open_Keys) % size_of(u64) == 0 && align_of(Open_Keys) <= align_of(u64))
#assert(u8(tape.Kind.Plain) - u8(tape.Kind.String) == 1)

// Initializes `k` backed by caller-owned inline slice `room` (may be nil to allocate on first spill).
open_keys_init :: #force_inline proc "contextless" (k: ^Open_Keys, room: []Open_Key, src: []u8, format: ^tape.Format, allocator: runtime.Allocator, ctx: ^runtime.Context = nil) {
	k^ = {
		room      = raw_data(room),
		held      = len(room),
		inline    = len(room),
		src       = src,
		format    = format,
		allocator = allocator,
		ctx       = ctx,
		repeat    = NO_REPEAT,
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
open_keys_close :: #force_inline proc "contextless" (k: ^Open_Keys) #no_bounds_check {
	if k.refused == nil && k.n > 0 && k.room[k.n - 1].depth == k.depth {
		open_keys_judge(k)
	}
	if k.depth > 0 {
		k.depth -= 1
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
		j := i + 1
		for j < k.n && k.room[j].depth == d {
			j += 1
		}
		if j - i >= 2 {
			open_keys_check_group(k, k.room[i:j])
			if k.repeat != NO_REPEAT || k.refused != nil {
				return
			}
		}
		i = j
	}
}

// Records key `t` as a duplicate at the first byte of its spelling, keeping the earliest offset seen.
open_keys_repeat :: #force_inline proc "contextless" (k: ^Open_Keys, t: tape.Token) {
	at := t.lo
	if k.format != nil && k.format.bounds != nil {
		head, _ := k.format.bounds(k.src, t)
		at -= min(at, u64(head))
	}
	k.repeat = min(k.repeat, at)
}

@(private = "file", cold)
open_keys_grow :: #force_no_inline proc "contextless" (k: ^Open_Keys) -> bool {
	if u64(k.n) >= u64(max(u32)) {
		k.refused = .Out_Of_Memory
		return false
	}
	context = k.ctx^ if k.ctx != nil else runtime.default_context()
	if k.held <= 0 {
		need := OPEN_KEYS_INLINE * size_of(Open_Key)
		raw, aerr := runtime.mem_alloc_non_zeroed(need, align_of(Open_Key), k.allocator)
		if err := took(aerr, raw_data(raw), need); err != nil || len(raw) < need {
			if raw_data(raw) != nil {
				runtime.mem_free_with_size(raw_data(raw), len(raw), k.allocator)
			}
			k.refused = err if err != nil else .Out_Of_Memory
			return false
		}
		k.room, k.held = ([^]Open_Key)(raw_data(raw)), OPEN_KEYS_INLINE
		return true
	}
	if err := grow_stack(&k.room, &k.held, k.inline, k.allocator); err != nil {
		k.refused = err
		return false
	}
	return true
}

@(private = "file")
is_plain_key :: #force_inline proc "contextless" (t: tape.Token) -> bool {
	return u8(t.kind) - u8(tape.Kind.String) <= 1 && t.spelling & tape.SPELLING_DECODE == 0
}

@(private = "file")
open_bytes_eq :: #force_inline proc "contextless" (a, b: [^]u8, n: int) -> bool #no_bounds_check {
	i := 0
	for ; i + 8 <= n; i += 8 {
		if intrinsics.unaligned_load((^u64)(a[i:])) != intrinsics.unaligned_load((^u64)(b[i:])) {
			return false
		}
	}
	for ; i < n; i += 1 {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

@(private = "file")
open_keys_judge :: #force_no_inline proc "contextless" (k: ^Open_Keys) #no_bounds_check {
	from := k.n - 1
	for from > 0 && k.room[from - 1].depth == k.depth {
		from -= 1
	}
	keys := k.room[from:k.n]
	k.n = from
	if len(keys) < 2 {
		return
	}
	open_keys_check_group(k, keys)
}

@(private = "file")
open_keys_check_group :: #force_inline proc "contextless" (k: ^Open_Keys, keys: []Open_Key) #no_bounds_check {
	all_plain := true
	for &e in keys {
		if !is_plain_key(e.key) {
			all_plain = false
			break
		}
	}
	if all_plain && len(keys) <= OPEN_KEYS_PAIRED {
		base := raw_data(k.src)
		for i in 1 ..< len(keys) {
			a := keys[i].key
			an, ap := a.n, base[a.lo:]
			for j in 0 ..< i {
				b := keys[j].key
				if b.kind == a.kind && b.n == an && open_bytes_eq(base[b.lo:], ap, int(an)) {
					open_keys_repeat(k, a)
					break
				}
			}
		}
		return
	}
	open_keys_hashed(k, keys, all_plain)
}

@(private = "file")
open_keys_hashed :: proc "contextless" (k: ^Open_Keys, keys: []Open_Key, all_plain: bool) #no_bounds_check {
	if len(keys) > max(int) / (4 * size_of(u32)) || u64(len(keys)) >= u64(max(u32)) {
		k.refused = .Out_Of_Memory
		return
	}
	size := 16
	for size < 2 * len(keys) {
		size <<= 1
	}
	small: [OPEN_KEYS_SLOTS_INLINE]u32 = ---
	slots: []u32
	heap_slots := false
	if size <= OPEN_KEYS_SLOTS_INLINE {
		slots = small[:size]
	} else {
		context = k.ctx^ if k.ctx != nil else runtime.default_context()
		need := size * size_of(u32)
		raw, aerr := runtime.mem_alloc_non_zeroed(need, align_of(u32), k.allocator)
		if err := took(aerr, raw_data(raw), need); err != nil || len(raw) < need {
			if raw_data(raw) != nil {
				runtime.mem_free_with_size(raw_data(raw), len(raw), k.allocator)
			}
			k.refused = err if err != nil else .Out_Of_Memory
			return
		}
		slots, heap_slots = ([^]u32)(raw_data(raw))[:size], true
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
			at := tape.text_hash(src[ek.lo:][:en]) & mask
			dup := false
			for ; slots[at] != 0; at = (at + 1) & mask {
				prev := keys[slots[at] - 1].key
				if prev.kind == ek.kind && int(prev.n) == en && open_bytes_eq(base[prev.lo:], ep, en) {
					open_keys_repeat(k, ek)
					dup = true
					break
				}
			}
			if !dup {
				slots[at] = u32(i + 1)
			}
		}
		return
	}
	fmt := k.format
	has_hash := fmt != nil && fmt.key_hash != nil
	has_same := fmt != nil && fmt.same_text != nil
	for &e, i in keys {
		ek := e.key
		h: u32
		if is_plain_key(ek) || !has_hash {
			h = tape.text_hash(src[ek.lo:][:ek.n])
		} else {
			h = fmt.key_hash(src, ek)
		}
		at := h & mask
		dup := false
		for ; slots[at] != 0; at = (at + 1) & mask {
			prev := keys[slots[at] - 1].key
			same: bool
			if has_same {
				same = tape.same_keys(fmt, src, prev, src, ek)
			} else {
				same = prev.kind == ek.kind && prev.n == ek.n && open_bytes_eq(base[prev.lo:], base[ek.lo:], int(ek.n))
			}
			if same {
				open_keys_repeat(k, ek)
				dup = true
				break
			}
		}
		if !dup {
			slots[at] = u32(i + 1)
		}
	}
}
