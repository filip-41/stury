package typed

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Missed-key dispatch, struct member lookup, per-frame seen-member bitsets, and pre-populated map seen-key sets.

// Mask covering the inline member bits `0 ..< SEEN_BITS` of `Frame.seen`.
@(private = "file")
SEEN_MASK :: (u64(1) << SEEN_BITS) - 1

// A key the struct did not expect next, or a map's.
@(private, require_results)
key_miss :: #force_no_inline proc "contextless" (h: ^Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	if .Dead in h.flags {
		return s, .Skip
	}
	f := &h.frames[h.sp - 1]
	owner := frame_owner(f)
	#partial switch owner.kind {
	case .Struct, .Required:
		return struct_key(h, s, t, f, owner)
	case .Map:
		return map_key(h, s, t, f, owner)
	}
	return s, .Skip
}

// Moves the cursor to the member named by key `t`. A member the type does not name is passed, or refused under
// `refuse_unknown`. Under `.First`, a repeated member is skipped immediately, and any first-seen out-of-order member
// moves `s.b` to its solo record so every later key comes here. Under `.Last`, a repeat is reset before it is read
// again, and `s.b` moves to the solo record when a member after this one was already read, so a cursor match is never
// a repeat.
// Invariant for `#no_bounds_check`: `owner.meta`, `member.meta`, and `h.plan.meta[member.meta].solo` are valid plan
// indices produced by `plan_finish`.
@(private = "file", require_results)
struct_key :: proc "contextless" (h: ^Reader, s: hook.Regs, t: tape.Token, f: ^Frame, owner: ^Record) -> (hook.Regs, hook.Action) #no_bounds_check {
	s := s
	m := &h.plan.meta[owner.meta]
	i := member_index(h, owner, m, t)
	if i < 0 {
		if .Unknown in h.flags {
			return refuse_at(h, s, t, .Unknown_Field, token_start(h, t), h.sp, nil, key_span(h, t), true)
		}
		return s, .Skip
	}
	if f.seen & SEEN_ON == 0 && !seen_start(h, f, m) {
		return refuse_memory(h, s, t)
	}
	mark_run(f, owner, u64(m.count), s.b)
	member := &([^]Record)(owner.first)[i]
	if seen_set(f, uint(i)) {
		if .First in h.flags {
			return s, .Skip
		}
		if !reset(h, member, uintptr(s.c) + uintptr(member.offset), f.seen & SEEN_TARGET != 0) {
			return refuse_memory(h, s, t)
		}
	}
	if .First in h.flags || read_after(f, uint(i), uint(m.count)) {
		s.b = u64(uintptr(&h.plan.records[h.plan.meta[member.meta].solo]))
	} else {
		s.b = u64(uintptr(member)) + size_of(Record)
		f.run = u64(i + 1)
	}
	return s, .Next
}

// The most members of a struct whose names are compared one by one before its hash is taken.
@(private = "file")
SCAN_MEMBERS :: 8

// The member of struct `owner` whose name key `t` reads as, -1 for none.
// Invariants for `#no_bounds_check`: the walk gives `t.lo + u64(t.n) <= h.len` for plain keys; `plan_finish` guarantees
// `m.slots_n` is a non-zero power of two with load factor <= 0.5 (so probing terminates), `m.slots + m.slots_n <= len(h.plan.slots)`,
// every non-zero entry `k` satisfies `1 <= k <= m.count`, and every `r.meta < len(h.plan.meta)`.
@(private = "file", require_results)
member_index :: proc "contextless" (h: ^Reader, owner: ^Record, m: ^Meta, t: tape.Token) -> int #no_bounds_check {
	plain := t.kind == .String && t.spelling & tape.SPELLING_DECODE == 0
	if plain && m.len_mask & (u64(1) << min(u64(t.n), 63)) == 0 {
		return -1
	}
	members := ([^]Record)(owner.first)
	if plain && m.count <= SCAN_MEMBERS {
		when ODIN_ENDIAN != .Little {
			#panic("member_index assumes little-endian Token layout")
		}
		t_word := (transmute([2]u64)t)[1] & hook.KEY_MASK
		if t.n <= 8 {
			if t.lo + 8 <= h.len {
				w := kernel.load8(h.base[t.lo:])
				for i in 0 ..< int(m.count) {
					r := &members[i]
					if r.word == t_word && (w ~ r.head) & r.tail == 0 {
						return i
					}
				}
				if .Unspelled not_in m.flags {
					return -1
				}
			}
		} else {
			p := h.base[t.lo:]
			n := u64(t.n)
			head := kernel.load8(p)
			tail := kernel.load8(p[n - 8:])
			for i in 0 ..< int(m.count) {
				r := &members[i]
				if r.word == t_word && head == r.head && tail == r.tail && (n <= 16 || key_rest(h, r, p, n)) {
					return i
				}
			}
			if .Unspelled not_in m.flags {
				return -1
			}
		}
	}
	src := h.base[:h.len]
	mask := m.slots_n - 1
	// A plain key hashes as its bytes in the text, matching `tape.text_hash` in the plan table with no indirect call;
	// a decoded key goes out of line through `Format.key_hash`.
	hash := tape.text_hash(src[t.lo:][:t.n]) if plain else member_hash(h, src, t)
	at := hash & mask
	for {
		k := h.plan.slots[m.slots + at]
		if k == 0 {
			return -1
		}
		r := &members[k - 1]
		if plain && r.word != NO_KEY && (t.n > 8 || t.lo + 8 <= h.len) {
			if hook.expected_hit(h, r, t, h.base, h.len, key_rest) {
				return int(k - 1)
			}
		} else if tape.key_names(h.format, src, t, h.plan.meta[r.meta].name) {
			return int(k - 1)
		}
		at = (at + 1) & mask
	}
}

// Out-of-line cold wrapper keeping the indirect `Format.key_hash` call out of `member_index`'s register allocation.
@(private = "file", cold, require_results)
member_hash :: #force_no_inline proc "contextless" (h: ^Reader, src: []u8, t: tape.Token) -> u32 {
	return h.format.key_hash(src, t)
}

// Starts tracking which members of the struct in frame `f` were read, false when memory is refused.
@(private, require_results)
seen_start :: #force_inline proc "contextless" (h: ^Reader, f: ^Frame, m: ^Meta) -> bool {
	if m.count > SEEN_BITS && !seen_start_wide(h, f, m) {
		return false
	}
	f.seen, f.run = f.seen | SEEN_ON, 0
	return true
}

@(private = "file", cold, require_results)
seen_start_wide :: #force_no_inline proc "contextless" (h: ^Reader, f: ^Frame, m: ^Meta) -> bool {
	context = h.ctx
	need := int(wide_words(m)) * size_of(u64)
	words, err := runtime.mem_alloc(need, align_of(u64), h.scratch)
	if hook.took(err, raw_data(words), need) != nil || len(words) < need {
		if raw_data(words) != nil {
			runtime.mem_free_with_size(raw_data(words), len(words), h.scratch)
		}
		return false
	}
	f.data = raw_data(words)
	f.seen |= SEEN_WIDE
	return true
}

// Precondition: `m.count > SEEN_BITS`.
@(private = "file", require_results)
wide_words :: #force_inline proc "contextless" (m: ^Meta) -> u32 {
	return (m.count - SEEN_BITS + 63) / 64
}

// Frees the words a struct's frame tracks its wide members in.
@(private)
seen_end :: #force_inline proc "contextless" (h: ^Reader, f: ^Frame, m: ^Meta) {
	if f.seen & SEEN_WIDE != 0 {
		seen_end_wide(h, f, m)
	}
}

@(private = "file", cold)
seen_end_wide :: #force_no_inline proc "contextless" (h: ^Reader, f: ^Frame, m: ^Meta) {
	context = h.ctx
	runtime.mem_free_with_size(f.data, int(wide_words(m)) * size_of(u64), h.scratch)
	f.seen &~= SEEN_WIDE
}

// Sets member `i`'s mark in frame `f` and says whether it was already set.
@(private)
seen_set :: proc "contextless" (f: ^Frame, i: uint) -> bool {
	if i < SEEN_BITS {
		bit := u64(1) << i
		was := f.seen & bit != 0
		f.seen |= bit
		return was
	}
	w := i - SEEN_BITS
	word := &([^]u64)(f.data)[w >> 6]
	bit := u64(1) << (w & 63)
	was := word^ & bit != 0
	word^ |= bit
	return was
}

// Whether a member after member `i` of the `count` in frame `f` was read, taken as so past the inline bits `seen` holds.
@(private = "file", require_results)
read_after :: proc "contextless" (f: ^Frame, i, count: uint) -> bool {
	if i + 1 >= count {
		return false
	}
	return count > SEEN_BITS || (f.seen & SEEN_MASK) >> (i + 1) != 0
}

@(private, require_results)
seen_has :: proc "contextless" (f: ^Frame, i: uint) -> bool {
	if i < SEEN_BITS {
		return f.seen & (u64(1) << i) != 0
	}
	w := i - SEEN_BITS
	return ([^]u64)(f.data)[w >> 6] & (u64(1) << (w & 63)) != 0
}

// Marks the members cursor `b` passed by their keys since `Frame.run`. A cursor outside the struct's block (at a solo
// record or `POSITION_BLOCK`) passed none.
@(private)
mark_run :: proc "contextless" (f: ^Frame, owner: ^Record, count, b: u64) {
	first := u64(uintptr(owner.first))
	if b < first || b > first + count * size_of(Record) {
		return
	}
	upto := (b - first) / size_of(Record)
	if upto > f.run {
		// A single shift masks the run of members the cursor passed: SEEN_BITS is 61, so every shift is below 64.
		if upto <= SEEN_BITS {
			f.seen |= ((u64(1) << uint(upto)) - 1) &~ ((u64(1) << uint(f.run)) - 1)
		} else {
			for i in f.run ..< upto {
				seen_set(f, uint(i))
			}
		}
		f.run = upto
	}
}

// Whether a pre-populated map's frame met decoded/canonical key `k` before in this object, adding it when not.
// String keys store `map[string]rawptr` (value is the scratch-cloned buffer pointer, nil when borrowed from `src`);
// integer/enum keys store `map[u64]struct {}` keyed by canonical `k[0]`.
@(private, require_results)
first_met :: proc(h: ^Reader, f: ^Frame, key_kind: Read_Kind, k: [2]u64) -> (met: bool, err: runtime.Allocator_Error) {
	if key_kind == .String {
		if f.run == 0 {
			set := new(map[string]rawptr, h.scratch) or_return
			if set == nil {
				return false, .Out_Of_Memory
			}
			set.allocator = h.scratch
			f.run = u64(uintptr(set))
		}
		set := (^map[string]rawptr)(uintptr(f.run))
		k := k
		s := (^string)(&k)^
		if s in set {
			return true, nil
		}
		stored := s
		cloned: rawptr
		if len(s) > 0 && uintptr(raw_data(s)) - uintptr(h.base) >= uintptr(h.len) {
			buf, aerr := runtime.mem_alloc_non_zeroed(len(s), 1, h.scratch)
			if hook.took(aerr, raw_data(buf), len(s)) != nil || len(buf) < len(s) {
				if raw_data(buf) != nil {
					runtime.mem_free_with_size(raw_data(buf), len(buf), h.scratch)
				}
				return false, aerr if aerr != nil else .Out_Of_Memory
			}
			intrinsics.mem_copy_non_overlapping(raw_data(buf), raw_data(s), len(s))
			stored = string(buf[:len(s)])
			cloned = raw_data(buf)
		}
		if ptr, merr := map_insert(set, stored, cloned); ptr == nil {
			if cloned != nil {
				runtime.mem_free_with_size(cloned, len(s), h.scratch)
			}
			return false, merr if merr != nil else .Out_Of_Memory
		}
		return false, nil
	}
	if f.run == 0 {
		set := new(map[u64]struct {}, h.scratch) or_return
		if set == nil {
			return false, .Out_Of_Memory
		}
		set.allocator = h.scratch
		f.run = u64(uintptr(set))
	}
	set := (^map[u64]struct {})(uintptr(f.run))
	if k[0] in set {
		return true, nil
	}
	if ptr, merr := map_insert(set, k[0], struct {}{}); ptr == nil {
		return false, merr if merr != nil else .Out_Of_Memory
	}
	return false, nil
}

// Removes key `k` from a pre-populated map frame's `first_met` set (for an empty delimited cell taken back).
@(private)
first_remove :: proc "contextless" (h: ^Reader, f: ^Frame, key_kind: Read_Kind, k: [2]u64) {
	if f.run == 0 {
		return
	}
	context = h.ctx
	if key_kind == .String {
		set := (^map[string]rawptr)(uintptr(f.run))
		k := k
		s := (^string)(&k)^
		if p, ok := set[s]; ok {
			delete_key(set, s)
			if p != nil {
				runtime.mem_free_with_size(p, len(s), h.scratch)
			}
		}
		return
	}
	set := (^map[u64]struct {})(uintptr(f.run))
	delete_key(set, k[0])
}

@(private)
first_end :: proc "contextless" (h: ^Reader, f: ^Frame, is_string: bool) {
	if f.run == 0 {
		return
	}
	context = h.ctx
	if is_string {
		set := (^map[string]rawptr)(uintptr(f.run))
		for s, p in set^ {
			if p != nil {
				runtime.mem_free_with_size(p, len(s), h.scratch)
			}
		}
		delete(set^)
		free(set, h.scratch)
	} else {
		set := (^map[u64]struct {})(uintptr(f.run))
		delete(set^)
		free(set, h.scratch)
	}
	f.run = 0
}
