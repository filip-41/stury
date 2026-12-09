package tape

import "base:intrinsics"
import "base:runtime"

// Object key deduplication, hash-table probing, and small-object repeat checks shared by `Doc_Index` and `children`.

// A key of an object at its first place, and the values of its first and last members.
@(private)
Distinct_Member :: struct {
	key, first, last: Node_Index,
}

// The most members of an object whose repeated keys the readers find by comparing each key with the others, with no
// table, and that the index lists no table of.
@(private)
SMALL_OBJECT :: 8

// The slots of a key table `key_table` keeps in a caller's room, for a wide object of up to half as many members.
@(private)
WIDE_ROOM :: 128

@(private)
Key_Slot :: struct {
	hash:  u32,
	entry: u32, // 0 for an empty slot
}

#assert(size_of(Key_Slot) == 8 && size_of(Distinct_Member) == 12 && align_of(Key_Slot) == align_of(Distinct_Member))

// The distinct keys of the whole object at `at` of `count` members, wider than `SMALL_OBJECT`, in `allocator`, or nil
// for an object that holds each key once, whose keys are counted first so it lists none.
@(private, require_results)
wide_members :: proc(doc: ^Document, at: Node_Index, count: int, allocator: runtime.Allocator) -> (members: []Distinct_Member, room: []Distinct_Member, err: runtime.Allocator_Error) {
	table_room: [WIDE_ROOM]Key_Slot = ---
	slots := key_table(count, table_room[:], allocator) or_return
	defer if len(slots) > len(table_room) {
		delete(slots, allocator)
	}
	n, _ := distinct_keys(doc, at, nil, slots, false)
	if n == count {
		return nil, nil, nil
	}
	made := alloc_slice(Distinct_Member, n, allocator) or_return
	intrinsics.mem_zero(raw_data(slots), len(slots) * size_of(Key_Slot))
	got, _ := distinct_keys(doc, at, made, slots, true)
	return made[:got], made, nil
}

// An empty key table for `count` keys, in `room` when it fits and else in `allocator`, which the caller frees. A
// nil allocator's empty table is a refusal, as a key probe cannot read one.
@(private, require_results)
key_table :: proc(count: int, room: []Key_Slot, allocator: runtime.Allocator) -> ([]Key_Slot, runtime.Allocator_Error) {
	size := table_size(count)
	if size == 0 {
		return nil, .Out_Of_Memory
	}
	if size > len(room) {
		return alloc_slice(Key_Slot, size, allocator)
	}
	intrinsics.mem_zero(raw_data(room), size * size_of(Key_Slot))
	return room[:size], nil
}

// The slots of a key table at most half full for `count` keys, or 0 if it would overflow `int`.
@(private, require_results)
table_size :: #force_inline proc "contextless" (count: int) -> int {
	if count <= 0 {
		return 1
	}
	need := 2 * u64(count)
	lz := intrinsics.count_leading_zeros(need - 1)
	if lz == 0 {
		return 0
	}
	size := u64(1) << (64 - lz)
	if size > u64(max(int) / size_of(Key_Slot)) {
		return 0
	}
	return int(size)
}

// Whether two members of the whole object at `at`, of at most `SMALL_OBJECT` members, share a key or have keys of two
// kinds that read as one text.
@(private, require_results)
small_repeats :: proc "contextless" (doc: ^Document, at: Node_Index) -> bool #no_bounds_check {
	if intrinsics.expect(.Held in doc.flags, false) {
		return small_repeats_slow(doc, at)
	}
	nodes := raw_data(doc.nodes)
	node := nodes[at]
	count := node.spelling & MAX_CHILDREN
	if count <= 1 {
		return false
	}
	if intrinsics.expect(node.n == 1 + 2 * u32(count), true) {
		return small_repeats_flat_body(doc, at, int(count))
	}
	return small_repeats_nested(doc, at)
}

// Fast flat-object duplicate check when caller already verified `count >= 2 && count <= SMALL_OBJECT && node.n == 1 + 2 * count`
// on a valid non-partial `.Object` at `at`.
@(private, require_results)
small_repeats_flat :: proc "contextless" (doc: ^Document, at: Node_Index, count: int) -> bool #no_bounds_check {
	if intrinsics.expect(.Held in doc.flags, false) {
		return small_repeats_slow(doc, at)
	}
	return small_repeats_flat_body(doc, at, count)
}

@(private = "file")
small_repeats_flat_body :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index, count: int) -> bool #no_bounds_check {
	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	base := nodes[uint(at) + 1:]
	mask: u64
	for i in 0 ..< count {
		kp := &base[2 * i]
		key_lo := kp.lo
		key_n, plain := plain_key_len(kp)
		if intrinsics.expect(!plain, false) {
			return small_repeats_slow(doc, at)
		}
		if intrinsics.expect(key_n == 0, false) {
			return small_repeats_flat_check(doc, at, i, mask)
		}
		fb := u32(src[key_lo])
		bit := u64(1) << ((fb + (key_n << 2)) & 63)
		if intrinsics.expect(mask & bit != 0, false) {
			return small_repeats_flat_check(doc, at, i, mask)
		}
		mask |= bit
	}
	return false
}

@(private = "file", cold)
small_repeats_flat_check :: #force_no_inline proc "contextless" (doc: ^Document, at: Node_Index, start_i: int, init_mask: u64) -> bool #no_bounds_check {
	nodes := raw_data(doc.nodes)
	count := int(nodes[at].spelling & MAX_CHILDREN)
	src := raw_data(doc.src)
	base := nodes[uint(at) + 1:]
	mask := init_mask
	for i := start_i; i < count; i += 1 {
		kp := &base[2 * i]
		key_n, plain := plain_key_len(kp)
		if intrinsics.expect(!plain, false) {
			return small_repeats_slow(doc, at)
		}
		key_lo := kp.lo
		fb := u32(src[key_lo]) if key_n > 0 else 0
		bit := u64(1) << ((fb + (key_n << 2)) & 63)
		if mask & bit != 0 {
			key_p := src[key_lo:]
			for j in 0 ..< i {
				prev := &base[2 * j]
				if prev.n == key_n && raw_key_eq(src[prev.lo:], key_p, int(key_n)) {
					return true
				}
			}
		}
		mask |= bit
	}
	return false
}

// Invariant: `at` is a valid non-partial `.Object` in `doc.nodes` with at most `SMALL_OBJECT` members.
@(private, cold, require_results)
small_repeats_nested :: #force_no_inline proc "contextless" (doc: ^Document, at: Node_Index) -> bool #no_bounds_check {
	if intrinsics.expect(.Held in doc.flags, false) {
		return small_repeats_slow(doc, at)
	}
	los: [SMALL_OBJECT]u64 = ---
	lens: [SMALL_OBJECT]u32 = ---
	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	mask: u64
	n := 0
	end := at + Node_Index(nodes[at].n)
	for k := at + 1; k < end; {
		kp := &nodes[k]
		key_n, plain := plain_key_len(kp)
		if intrinsics.expect(!plain, false) {
			return small_repeats_slow(doc, at)
		}
		key_lo := kp.lo
		fb := u32(src[key_lo]) if key_n > 0 else 0
		bit := u64(1) << ((fb + (key_n << 2)) & 63)
		if intrinsics.expect(mask & bit != 0, false) {
			key_p := src[key_lo:]
			for i in 0 ..< n {
				if lens[i] == key_n && raw_key_eq(src[los[i]:], key_p, int(key_n)) {
					return true
				}
			}
		}
		mask |= bit
		los[n], lens[n] = key_lo, key_n
		n += 1
		when ODIN_ENDIAN == .Little {
			#assert(size_of(Token) == 16 && offset_of(Token, n) == 8 && offset_of(Token, kind) == 12)
			// Upper 64-bit word (`n`, `kind`, `role`, `spelling`) of value node `nodes[k + 1]`.
			vhdr := (^u64)(uintptr(kp) + 24)^
			if u8(vhdr >> 32) > u8(Kind.Plain) {
				k += 1 + Node_Index(u32(vhdr))
			} else {
				k += 2
			}
		} else {
			v := nodes[k + 1]
			if v.kind > .Plain {
				k += 1 + Node_Index(v.n)
			} else {
				k += 2
			}
		}
	}
	return false
}

// Invariant: `at` is a valid non-partial `.Object` in `doc.nodes` with at most `SMALL_OBJECT` members.
@(private = "file", cold)
small_repeats_slow :: #force_no_inline proc "contextless" (doc: ^Document, at: Node_Index) -> bool #no_bounds_check {
	keys: [SMALL_OBJECT]Node_Index = ---
	// Each key's length, which two keys of one text share unless one of them decodes (including numeric keys).
	sizes: [SMALL_OBJECT]u64 = ---
	n := 0
	end := at + Node_Index(doc.nodes[at].n)
	for k := at + 1; k < end; k = node_after(doc, k + 1) {
		t := doc.nodes[k]
		size := u64(t.n) if !text_decodes(t) else max(u64)
		for i in 0 ..< n {
			if (sizes[i] == size || sizes[i] == max(u64) || size == max(u64)) && doc_same_text(doc, doc.nodes[keys[i]], t) {
				return true
			}
		}
		keys[n], sizes[n] = k, size
		n += 1
	}
	return false
}

// The number of distinct keys of the whole object at `at`, found through the empty hash table `slots`, and with
// `HAS_MEM` each distinct key in text order with its first and last values, the slots' entries then one past a member.
// Keys are hashed and compared by the format's one relation, `Format.key_hash` with `same_keys`. Unescaped
// `.String`/`.Plain` keys on non-`.Held` documents hash directly via `text_hash_short`/`text_hash` and compare via
// `raw_key_eq_short`, avoiding an indirect `Format.key_hash` call on every key.
// Invariant: `len(slots)` is a power of two strictly greater than the object's distinct key count, and when `HAS_MEM`
// holds `len(members)` is at least the distinct key count.
@(private, require_results)
distinct_keys :: proc "contextless" (doc: ^Document, at: Node_Index, members: []Distinct_Member, slots: []Key_Slot, $HAS_MEM: bool) -> (n: int, clash: bool) #no_bounds_check {
	if intrinsics.expect(.Held in doc.flags, false) {
		return distinct_keys_slow(doc, at, members, slots)
	}
	node := doc.nodes[at]
	if intrinsics.expect(node.n == 1 + 2 * u32(node.spelling & MAX_CHILDREN), true) {
		return distinct_keys_loop(doc, at, members, slots, HAS_MEM, true)
	}
	return distinct_keys_loop(doc, at, members, slots, HAS_MEM, false)
}

@(private = "file")
distinct_keys_loop :: proc "contextless" (doc: ^Document, at: Node_Index, members: []Distinct_Member, slots: []Key_Slot, $HAS_MEM, $FLAT: bool) -> (n: int, clash: bool) #no_bounds_check {
	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	slot_p := raw_data(slots)
	when HAS_MEM {
		mem_p := raw_data(members)
	}
	mask := u32(len(slots) - 1)
	end := at + Node_Index(nodes[at].n)
	for k := at + 1; k < end; {
		kp := &nodes[k]
		h: u32
		key_n, plain := plain_key_len(kp)
		if intrinsics.expect(plain, true) {
			if intrinsics.expect(key_n <= 16, true) {
				h = text_hash_short(src[kp.lo:], int(key_n))
			} else {
				h = text_hash(src[kp.lo:][:key_n])
			}
		} else {
			h = distinct_key_hash_cold(doc, kp^)
		}
		i := h & mask
		for {
			s := &slot_p[i]
			if s.entry == 0 {
				s.hash = h
				when HAS_MEM {
					mem_p[n] = {k, k + 1, k + 1}
					s.entry = u32(n) + 1
				} else {
					s.entry = u32(k) + 1
				}
				n += 1
				break
			}
			if intrinsics.expect(s.hash == h, false) {
				when HAS_MEM {
					key := mem_p[s.entry - 1].key
				} else {
					key := Node_Index(s.entry - 1)
				}
				same, clashing := distinct_key_match(doc, &nodes[key], &nodes[k])
				clash ||= clashing
				if same {
					when HAS_MEM {
						mem_p[s.entry - 1].last = k + 1
					}
					break
				}
			}
			i = (i + 1) & mask
		}
		when FLAT {
			k += 2
		} else {
			value := k + 1
			if intrinsics.expect(nodes[value].kind > .Plain, false) {
				k = value + Node_Index(nodes[value].n)
			} else {
				k = value + 1
			}
		}
	}
	return
}

@(private = "file", cold)
distinct_key_hash_cold :: #force_no_inline proc "contextless" (doc: ^Document, t: Token) -> u32 {
	if doc.format == nil || doc.format.key_hash == nil {
		if text_decodes(t) || t.lo > u64(len(doc.src)) || u64(t.n) > u64(len(doc.src)) - t.lo {
			return 0
		}
		return text_hash(doc.src[t.lo:][:t.n])
	}
	return doc.format.key_hash(doc.src, t)
}

@(private = "file", cold)
distinct_key_match :: #force_no_inline proc "contextless" (doc: ^Document, ep, kp: ^Token) -> (same, clashing: bool) #no_bounds_check {
	key_n, key_kind, plain := plain_key_hdr(kp)
	if intrinsics.expect(plain && key_n <= 16, true) {
		ekey_n, ekey_kind, eplain := plain_key_hdr(ep)
		if intrinsics.expect(eplain, true) {
			if ekey_n == key_n && raw_key_eq_short(raw_data(doc.src)[ep.lo:], raw_data(doc.src)[kp.lo:], int(key_n)) {
				return ekey_kind == key_kind, ekey_kind != key_kind
			}
			return false, false
		}
	}
	a, b := ep^, kp^
	if doc.format == nil || doc.format.same_text == nil {
		if doc_same_text(doc, a, b) {
			return a.kind == b.kind, a.kind != b.kind
		}
		return false, false
	}
	if same_keys(doc.format, doc.src, a, doc.src, b) {
		return true, false
	}
	return false, a.kind != b.kind && doc.format.same_text(doc.src, a, doc.src, b)
}

@(private = "file", cold)
distinct_keys_slow :: #force_no_inline proc "contextless" (doc: ^Document, at: Node_Index, members: []Distinct_Member, slots: []Key_Slot) -> (n: int, clash: bool) #no_bounds_check {
	mask := u32(len(slots) - 1)
	end := at + Node_Index(doc.nodes[at].n)
	for k := at + 1; k < end; k = node_after(doc, k + 1) {
		value := k + 1
		t := doc.nodes[k]
		h := doc_key_hash(doc, t)
		i := h & mask
		for {
			s := &slots[i]
			if s.entry == 0 {
				s.hash = h
				if len(members) == 0 {
					s.entry = u32(k) + 1
				} else {
					members[n] = {k, value, value}
					s.entry = u32(n) + 1
				}
				n += 1
				break
			}
			if s.hash == h {
				key := Node_Index(s.entry - 1) if len(members) == 0 else members[s.entry - 1].key
				same := doc_same_keys(doc, doc.nodes[key], t) if doc.format != nil && doc.format.same_text != nil else (doc.nodes[key].kind == t.kind && doc_same_text(doc, doc.nodes[key], t))
				if same {
					if len(members) > 0 {
						members[s.entry - 1].last = value
					}
					break
				}
				if doc.nodes[key].kind != t.kind && doc_same_text(doc, doc.nodes[key], t) {
					clash = true
				}
			}
			i = (i + 1) & mask
		}
	}
	return
}
