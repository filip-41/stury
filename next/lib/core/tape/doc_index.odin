package tape

import "base:intrinsics"
import "base:runtime"

// Lazy container index (`Doc_Index`), key hashing and distinct-key deduplication.

// Lazy per-document acceleration index built on demand by readers:
// - element offset arrays for wide arrays (`INDEX_ELEMENTS`+)
// - distinct-key hash tables for wide objects (`SMALL_OBJECT`+)
// - per-object duplicate-key bitsets (`examined` / `repeats`)
// - lazy line-checkpoint table (`lines`) for `node_place`
// Allocation failures degrade cleanly to linear walks. Zero-initialized with `allocator` set; free with `destroy_index`.
Doc_Index :: struct {
	examined:   []u64, // 1 bit per node: set once a whole object's keys have been checked for duplicates
	repeats:    []u64, // 1 bit per node: set when an examined object has duplicate or clashing keys
	entries:    [dynamic]Index_Entry,
	table:      []u32, // open-addressing map from node hash to 1-based `entries` index (0 = empty, <= 50% load)
	lines:      Line_Index, // lazy block-checkpoint line table and cursor for `node_place`
	allocator:  runtime.Allocator,
	last_node:  Node_Index, // 1-slot MRU cache of the last looked-up container node
	last_entry: u32, // 1-based index into `entries`, 0 when empty
}

// Per-container tables stored in a `Doc_Index` (either an array's element table or an object's distinct-key table).
// Each table owns its own allocation so `Children` cursors remain valid when `Doc_Index.entries` grows.
// Sized to 64 bytes (one cache line) so `&x.entries[i]` lowers to a shift instead of a multiply.
@(private)
Index_Entry :: struct {
	members:   []Distinct_Member,
	slots:     []Key_Slot,
	using _: struct #raw_union {
		elements: []Node_Index,
		kept:     []Kept_Child, // for a partial array, kept direct children sorted by index
	},
	block_len: int, // total byte length of the combined `slots` + `members` allocation when > 0
	node:      Node_Index,
	// True if two distinct keys of different kinds decode to the same text (e.g. YAML `1` vs `"1"`),
	// preventing hash lookup by name alone because `.First`/`.Last` must compare across both kinds.
	clash:     bool,
	is_kept:   bool,
}

when size_of(rawptr) == 8 {
	#assert(size_of(Index_Entry) == 64)
}

// The fewest elements a read passes in an array before the index lists its elements.
@(private)
INDEX_ELEMENTS :: 16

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

// Frees what the readers listed in `x` and leaves it zero. An object entry's `slots` and `members` share one block,
// freed whole.
destroy_index :: proc(x: ^Doc_Index) {
	if x == nil {
		return
	}
	for e in x.entries {
		if e.block_len > 0 {
			runtime.mem_free_with_size(raw_data(e.slots), e.block_len, x.allocator)
		} else if e.is_kept {
			delete(e.kept, x.allocator)
		} else {
			delete(e.elements, x.allocator)
		}
	}
	delete(x.entries)
	delete(x.table, x.allocator)
	if x.examined != nil {
		delete(raw_data(x.examined)[:2 * len(x.examined)], x.allocator)
	}
	destroy_line_index(&x.lines)
	x^ = {}
}

// The distinct keys of the whole object at `at` of `count` members, wider than `SMALL_OBJECT`, in `allocator`, or nil
// for an object that holds each key once, whose keys are counted first so it lists none.
@(private)
wide_members :: proc(doc: ^Document, at: Node_Index, count: int, allocator: runtime.Allocator) -> (members: []Distinct_Member, room: []Distinct_Member, err: runtime.Allocator_Error) {
	table_room: [WIDE_ROOM]Key_Slot = ---
	slots := key_table(count, table_room[:], allocator) or_return
	defer if len(slots) > len(table_room) {
		delete(slots, allocator)
	}
	if n, _ := distinct_keys(doc, at, nil, slots); n == count {
		return nil, nil, nil
	}
	made, merr2 := alloc_slice(Distinct_Member, count, allocator)
	if merr2 != nil {
		return nil, nil, merr2
	}
	members = made
	intrinsics.mem_zero(raw_data(slots), len(slots) * size_of(Key_Slot))
	n, _ := distinct_keys(doc, at, members, slots)
	return members[:n], members, nil
}

// An empty key table for `count` keys, in `room` when it fits and else in `allocator`, which the caller frees. A
// nil allocator's empty table is a refusal, as a key probe cannot read one.
@(private)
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

// Whether the index found the whole object at `at` holding each key once, without examining an object it did not.
@(private)
keys_known_once :: #force_inline proc "contextless" (r: Reader, at: Node_Index) -> bool #no_bounds_check {
	x := r.index
	return x != nil && x.examined != nil && x.examined[at / 64] & (1 << uint(at % 64)) != 0 && x.repeats[at / 64] & (1 << uint(at % 64)) == 0
}

// Whether the whole object at `at` holds each key once, which the index examines once and keeps. False with no index,
// and when the index cannot keep its verdict, which leaves the readers comparing keys.
@(private)
keys_once :: proc(r: Reader, at: Node_Index) -> bool #no_bounds_check {
	x := r.index
	node := r.doc.nodes[at]
	assert_contextless(node.kind == .Object && node.spelling & CONTAINER_PARTIAL == 0, "keys_once of a partial object or no object")
	if x == nil {
		return false
	}
	if x.examined != nil && x.examined[at / 64] & (1 << uint(at % 64)) != 0 {
		return x.repeats[at / 64] & (1 << uint(at % 64)) == 0
	}
	if count := child_count(r.doc, at, node); count > SMALL_OBJECT {
		e, ok := object_entry(r, at, count)
		return ok && len(e.members) == count
	}
	repeats := small_repeats(r.doc, at)
	return index_mark(r, at, repeats) && !repeats
}

// Whether two members of the whole object at `at`, of at most `SMALL_OBJECT` members, share a key or have keys of two
// kinds that read as one text.
@(private)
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

// Fast flat-object duplicate check when caller already verified `count >= 2 && count < MAX_CHILDREN && node.n == 1 + 2 * count`.
@(private)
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
	base := nodes[at + 1:]
	mask: u64
	for i in 0 ..< count {
		kp := &base[2 * i]
		key_lo := kp.lo
		key_n: u32
		when ODIN_ENDIAN == .Little {
			hdr := (^u64)(uintptr(kp) + 8)^
			kind_dec := hdr & 0x0001_00FF_0000_0000
			if intrinsics.expect(kind_dec != (u64(Kind.String) << 32), false) {
				if kind_dec != (u64(Kind.Plain) << 32) {
					return small_repeats_slow(doc, at)
				}
			}
			key_n = u32(hdr)
		} else {
			t := kp^
			if intrinsics.expect(u8(t.kind) - u8(Kind.String) <= 1 && t.spelling & SPELLING_DECODE == 0, true) {
				key_n = t.n
			} else {
				return small_repeats_slow(doc, at)
			}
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
	base := nodes[at + 1:]
	mask := init_mask
	for i := start_i; i < count; i += 1 {
		kp := &base[2 * i]
		key_n: u32
		when ODIN_ENDIAN == .Little {
			hdr := (^u64)(uintptr(kp) + 8)^
			kind_dec := hdr & 0x0001_00FF_0000_0000
			if intrinsics.expect(kind_dec != (u64(Kind.String) << 32), false) {
				if kind_dec != (u64(Kind.Plain) << 32) {
					return small_repeats_slow(doc, at)
				}
			}
			key_n = u32(hdr)
		} else {
			t := kp^
			if intrinsics.expect(u8(t.kind) - u8(Kind.String) <= 1 && t.spelling & SPELLING_DECODE == 0, true) {
				key_n = t.n
			} else {
				return small_repeats_slow(doc, at)
			}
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

@(private, cold)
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
		key_n: u32
		when ODIN_ENDIAN == .Little {
			hdr := (^u64)(uintptr(kp) + 8)^
			kind_dec := hdr & 0x0001_00FF_0000_0000
			if intrinsics.expect(kind_dec != (u64(Kind.String) << 32), false) {
				if kind_dec != (u64(Kind.Plain) << 32) {
					return small_repeats_slow(doc, at)
				}
			}
			key_n = u32(hdr)
		} else {
			t := kp^
			if intrinsics.expect(u8(t.kind) - u8(Kind.String) <= 1 && t.spelling & SPELLING_DECODE == 0, true) {
				key_n = t.n
			} else {
				return small_repeats_slow(doc, at)
			}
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

// The elements of the whole array at `at` of `count` elements, listed in the reader's index the first time, false when
// the index cannot hold them.
@(private)
array_entry :: proc(r: Reader, at, first: Node_Index, count: int) -> (e: ^Index_Entry, ok: bool) #no_bounds_check {
	x := r.index
	if e, ok = index_entry(x, at); ok {
		return
	}
	elements, err := alloc_slice(Node_Index, count, x.allocator)
	if err != nil {
		return nil, false
	}
	for k, j := first, 0; j < count; j += 1 {
		elements[j] = k
		k = node_after(r.doc, k)
	}
	if added := index_add(x, {node = at, elements = elements}); added != nil {
		return added, true
	}
	delete(elements, x.allocator)
	return nil, false
}

// The kept direct children of the partial array at `at`, listed in the reader's index the first time, false when the
// index cannot hold them.
@(private)
partial_array_entry :: proc(r: Reader, at: Node_Index, node: Node) -> (e: ^Index_Entry, ok: bool) #no_bounds_check {
	x := r.index
	if e, ok = index_entry(x, at); ok {
		return
	}
	doc := r.doc
	end := at + Node_Index(node.n)
	start := kept_from(doc.partial, at)
	// First pass counts direct children kept in `at` so the index allocates exact capacity.
	c := Children{container = at, next = at + 1, kept = start}
	n := 0
	for ; c.next < end; c.next = node_after(doc, c.next) {
		if _, has := kept_place(doc.partial, &c); has {
			n += 1
		}
	}
	kept: []Kept_Child
	if n > 0 {
		err: runtime.Allocator_Error
		kept, err = alloc_slice(Kept_Child, n, x.allocator)
		if err != nil {
			return nil, false
		}
		c = Children{container = at, next = at + 1, kept = start}
		j := 0
		for ; c.next < end; c.next = node_after(doc, c.next) {
			if place, has := kept_place(doc.partial, &c); has {
				kept[j] = {node = c.next, index = place}
				j += 1
			}
		}
	}
	if added := index_add(x, {node = at, kept = kept, is_kept = true}); added != nil {
		return added, true
	}
	delete(kept, x.allocator)
	return nil, false
}

// The distinct keys of the whole object at `at` of `count` members and their table, listed in the reader's index the
// first time, false when the index cannot hold them. `slots` and `members` share one allocation whose `slots` prefix is
// zeroed and whose `members` tail is written by `distinct_keys`.
@(private)
object_entry :: proc(r: Reader, at: Node_Index, count: int) -> (e: ^Index_Entry, ok: bool) #no_bounds_check {
	x := r.index
	if e, ok = index_entry(x, at); ok {
		return
	}
	slot_n := table_size(count)
	if slot_n == 0 || count < 0 {
		return nil, false
	}
	slots_bytes := slot_n * size_of(Key_Slot)
	if count > (max(int) - slots_bytes) / size_of(Distinct_Member) {
		return nil, false
	}
	total := slots_bytes + count * size_of(Distinct_Member)
	raw, err := runtime.mem_alloc_non_zeroed(total, align_of(Key_Slot), x.allocator)
	if err != nil || len(raw) < total || raw_data(raw) == nil {
		runtime.mem_free_bytes(raw, x.allocator)
		return nil, false
	}
	base := raw_data(raw)
	intrinsics.mem_zero(base, slots_bytes)
	slots := ([^]Key_Slot)(base)[:slot_n]
	members := ([^]Distinct_Member)(base[slots_bytes:])[:count]
	n, clash := distinct_keys(r.doc, at, members, slots)
	entry := Index_Entry{node = at, members = members[:n], slots = slots, block_len = total, clash = clash}
	if index_mark(r, at, n < count || clash) {
		if added := index_add(x, entry); added != nil {
			return added, true
		}
	}
	runtime.mem_free_with_size(base, total, x.allocator)
	return nil, false
}

// The member `name` of the indexed object `e` under `dups`. Fast leaf path for unescaped `.String`/`.Plain` keys of at
// most 16 bytes on non-`.Held` documents; rare cases tail-call `index_member_slow`.
@(private)
index_member :: #force_inline proc "contextless" (doc: ^Document, e: ^Index_Entry, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	if intrinsics.expect(.Held in doc.flags || len(name) > 16, false) {
		return index_member_slow(doc, e, name, dups)
	}
	slots := raw_data(e.slots)
	members := raw_data(e.members)
	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	name_len := len(name)
	name_p := raw_data(name)
	h := text_hash(transmute([]u8)name)
	mask := u32(len(e.slots) - 1)
	for i := h & mask; ; i = (i + 1) & mask {
		s := slots[i]
		if s.entry == 0 {
			return NO_NODE, .Missing
		}
		if s.hash == h {
			m := members[s.entry - 1]
			kp := &nodes[m.key]
			when ODIN_ENDIAN == .Little {
				#assert(u8(Kind.Plain) - u8(Kind.String) == 1)
				hdr := (^u64)(uintptr(kp) + 8)^
				if intrinsics.expect(((u32(hdr >> 32) - u32(Kind.String)) & 0x0001_00FE) != 0, false) {
					return index_member_slow(doc, e, name, dups)
				}
				if int(u32(hdr)) == name_len && raw_key_eq_short(src[kp.lo:], name_p, name_len) {
					if intrinsics.expect(m.first == m.last, true) {
						return m.first, .Found
					}
					return m.first if read_dups(doc.format, dups) != .Last else m.last, .Found
				}
			} else {
				t := kp^
				if intrinsics.expect(u8(t.kind) - u8(Kind.String) <= 1 && t.spelling & SPELLING_DECODE == 0, true) {
					if int(t.n) == name_len && raw_key_eq_short(src[t.lo:], name_p, name_len) {
						if intrinsics.expect(m.first == m.last, true) {
							return m.first, .Found
						}
						return m.first if read_dups(doc.format, dups) != .Last else m.last, .Found
					}
				} else {
					return index_member_slow(doc, e, name, dups)
				}
			}
		}
	}
}

@(private = "file", cold)
index_member_slow :: #force_no_inline proc "contextless" (doc: ^Document, e: ^Index_Entry, name: string, dups: Duplicates) -> (Node_Index, Presence) #no_bounds_check {
	slots, members := e.slots, e.members
	h := text_hash(transmute([]u8)name)
	mask := u32(len(slots) - 1)
	policy := read_dups(doc.format, dups)
	for i := h & mask; ; i = (i + 1) & mask {
		s := slots[i]
		if s.entry == 0 {
			return NO_NODE, .Missing
		}
		if s.hash == h {
			m := members[s.entry - 1]
			if doc_names(doc, doc.nodes[m.key], name) {
				return m.first if policy != .Last else m.last, .Found
			}
		}
	}
}

// The number of distinct keys of the whole object at `at`, found through the empty hash table `slots`, and with
// `members` each distinct key in text order with its first and last values, the slots' entries then one past a member.
// Keys are hashed and compared by the format's one relation, `Format.key_hash` with `same_keys`. Unescaped
// `.String`/`.Plain` keys on non-`.Held` documents hash directly via `text_hash` and compare via `raw_key_eq_short`,
// avoiding an indirect `Format.key_hash` call on every key.
@(private)
distinct_keys :: proc "contextless" (doc: ^Document, at: Node_Index, members: []Distinct_Member, slots: []Key_Slot) -> (n: int, clash: bool) #no_bounds_check {
	if intrinsics.expect(.Held in doc.flags, false) {
		return distinct_keys_slow(doc, at, members, slots)
	}
	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	slot_p := raw_data(slots)
	mem_p := raw_data(members)
	has_mem := members != nil
	mask := u32(len(slots) - 1)
	end := at + Node_Index(nodes[at].n)
	for k := at + 1; k < end; {
		value := k + 1
		kp := &nodes[k]
		h: u32
		plain: bool
		key_n: u32
		key_kind: u8
		when ODIN_ENDIAN == .Little {
			#assert(u8(Kind.Plain) - u8(Kind.String) == 1)
			hdr := (^u64)(uintptr(kp) + 8)^
			plain = ((u32(hdr >> 32) - u32(Kind.String)) & 0x0001_00FE) == 0
			key_n = u32(hdr)
			key_kind = u8(hdr >> 32)
		} else {
			t := kp^
			plain = u8(t.kind) - u8(Kind.String) <= 1 && t.spelling & SPELLING_DECODE == 0
			key_n = t.n
			key_kind = u8(t.kind)
		}
		if intrinsics.expect(plain, true) {
			h = text_hash(src[kp.lo:][:key_n])
		} else {
			h = distinct_key_hash_cold(doc, kp^)
		}
		i := h & mask
		for {
			s := &slot_p[i]
			if s.entry == 0 {
				s.hash = h
				if !has_mem {
					s.entry = u32(k) + 1
				} else {
					mem_p[n] = {k, value, value}
					s.entry = u32(n) + 1
				}
				n += 1
				break
			}
			if s.hash == h {
				key := Node_Index(s.entry - 1) if !has_mem else mem_p[s.entry - 1].key
				ep := &nodes[key]
				same := false
				if intrinsics.expect(plain && key_n <= 16, true) {
					eplain: bool
					ekey_n: u32
					ekey_kind: u8
					when ODIN_ENDIAN == .Little {
						ehdr := (^u64)(uintptr(ep) + 8)^
						eplain = ((u32(ehdr >> 32) - u32(Kind.String)) & 0x0001_00FE) == 0
						ekey_n = u32(ehdr)
						ekey_kind = u8(ehdr >> 32)
					} else {
						et := ep^
						eplain = u8(et.kind) - u8(Kind.String) <= 1 && et.spelling & SPELLING_DECODE == 0
						ekey_n = et.n
						ekey_kind = u8(et.kind)
					}
					if intrinsics.expect(eplain, true) {
						if ekey_n == key_n && raw_key_eq_short(src[ep.lo:], src[kp.lo:], int(key_n)) {
							if ekey_kind == key_kind {
								same = true
							} else {
								clash = true
							}
						}
					} else {
						same = distinct_key_match_cold(doc, ep^, kp^, &clash)
					}
				} else {
					same = distinct_key_match_cold(doc, ep^, kp^, &clash)
				}
				if same {
					if has_mem {
						mem_p[s.entry - 1].last = value
					}
					break
				}
			}
			i = (i + 1) & mask
		}
		if intrinsics.expect(nodes[value].kind > .Plain, false) {
			k = value + Node_Index(nodes[value].n)
		} else {
			k = value + 1
		}
	}
	return
}

@(private = "file", cold)
distinct_key_hash_cold :: #force_no_inline proc "contextless" (doc: ^Document, t: Token) -> u32 {
	return doc.format.key_hash(doc.src, t)
}

@(private = "file", cold)
distinct_key_match_cold :: #force_no_inline proc "contextless" (doc: ^Document, a, b: Token, clash: ^bool) -> bool {
	if same_keys(doc.format, doc.src, a, doc.src, b) {
		return true
	}
	if a.kind != b.kind && doc.format.same_text(doc.src, a, doc.src, b) {
		clash^ = true
	}
	return false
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
				if members == nil {
					s.entry = u32(k) + 1
				} else {
					members[n] = {k, value, value}
					s.entry = u32(n) + 1
				}
				n += 1
				break
			}
			if s.hash == h {
				key := Node_Index(s.entry - 1) if members == nil else members[s.entry - 1].key
				if doc_same_keys(doc, doc.nodes[key], t) {
					if members != nil {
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

// Keeps in the reader's index whether the whole object at `at` repeats a key, false when memory is refused.
@(private = "file")
index_mark :: proc(r: Reader, at: Node_Index, repeats: bool) -> bool #no_bounds_check {
	x := r.index
	if x.examined == nil {
		words := (len(r.doc.nodes) + 63) / 64
		bits, err := alloc_slice(u64, 2 * words, x.allocator)
		if err != nil {
			return false
		}
		x.examined, x.repeats = bits[:words], bits[words:]
	}
	x.examined[at / 64] |= 1 << uint(at % 64)
	if repeats {
		x.repeats[at / 64] |= 1 << uint(at % 64)
	}
	return true
}

// The entry of the container at `at` in `x`, false for one it lists no table of.
@(private)
index_entry :: #force_inline proc "contextless" (x: ^Doc_Index, at: Node_Index) -> (^Index_Entry, bool) #no_bounds_check {
	if intrinsics.expect(x.last_entry != 0 && x.last_node == at, true) {
		return &x.entries[x.last_entry - 1], true
	}
	if len(x.table) == 0 {
		return nil, false
	}
	mask := u32(len(x.table) - 1)
	for h := node_hash(at) & mask; ; h = (h + 1) & mask {
		e := x.table[h]
		if e == 0 {
			return nil, false
		}
		if entry := &x.entries[e - 1]; entry.node == at {
			x.last_node, x.last_entry = at, e
			return entry, true
		}
	}
}

// Adds `e` to `x`, returning its entry pointer or nil when memory is refused.
@(private = "file")
index_add :: proc(x: ^Doc_Index, e: Index_Entry) -> ^Index_Entry #no_bounds_check {
	if u64(len(x.entries)) + 1 > u64(max(u32)) {
		return nil
	}
	if 2 * (u64(len(x.entries)) + 1) > u64(len(x.table)) {
		want := max(u64(16), 2 * u64(len(x.table)))
		if want > u64(max(int) / size_of(u32)) {
			return nil
		}
		table, err := alloc_slice(u32, int(want), x.allocator)
		if err != nil {
			return nil
		}
		mask := u32(len(table) - 1)
		for i in 0 ..< len(x.entries) {
			h := node_hash(x.entries[i].node) & mask
			for table[h] != 0 {
				h = (h + 1) & mask
			}
			table[h] = u32(i) + 1
		}
		delete(x.table, x.allocator)
		x.table = table
	}
	if x.entries.allocator.procedure == nil {
		x.entries.allocator = x.allocator
	}
	if n, err := append(&x.entries, e); err != nil || n == 0 {
		return nil
	}
	mask := u32(len(x.table) - 1)
	h := node_hash(e.node) & mask
	for x.table[h] != 0 {
		h = (h + 1) & mask
	}
	x.table[h] = u32(len(x.entries))
	x.last_node, x.last_entry = e.node, u32(len(x.entries))
	return &x.entries[len(x.entries) - 1]
}

@(private = "file")
node_hash :: #force_inline proc "contextless" (at: Node_Index) -> u32 {
	return u32((u64(at) * 0x9E3779B97F4A7C15) >> 32)
}

// The slots of a key table at most half full for `count` keys, or 0 if it would overflow `int`.
@(private = "file")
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

// Allocates a zeroed slice of `n` elements of `T` in `allocator`, treating a nil or short allocation as `.Out_Of_Memory`.
@(private = "file")
alloc_slice :: proc($T: typeid, n: int, allocator: runtime.Allocator) -> ([]T, runtime.Allocator_Error) {
	s, err := make([]T, n, allocator)
	if err == nil && (len(s) < n || n > 0 && raw_data(s) == nil) {
		delete(s, allocator)
		return nil, .Out_Of_Memory
	}
	return s, err
}
