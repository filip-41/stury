package query

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"

// Arrays and objects: built ones in blocks of the heap, and a document's, read through the tape's readers. An object
// holds each key once, in the order its keys first came. An operation that changes a container takes it by pointer,
// owned by the caller: it changes the block in place when the caller holds it alone, else a copy that replaces it.

@(private, rodata)
TAPE_NODE_TYPE := [tape.Kind]Type {
	.Null   = .Null,
	.False  = .False,
	.True   = .True,
	.Number = .Number,
	.String = .String,
	.Plain  = .String,
	.Bytes  = .Bytes,
	.Array  = .Array,
	.Object = .Object,
	.End    = .Null,
}

@(private)
array_size :: #force_inline proc "contextless" (cap: int) -> int {
	return size_of(Array_Block) + cap * size_of(Value)
}

@(private)
object_size :: #force_inline proc "contextless" (cap: int) -> int {
	return size_of(Object_Block) + cap * size_of(Entry)
}

@(private)
array_items :: #force_inline proc "contextless" (a: ^Array_Block) -> []Value {
	return ([^]Value)(uintptr(a) + size_of(Array_Block))[:a.len]
}

@(private)
object_entries :: #force_inline proc "contextless" (o: ^Object_Block) -> []Entry {
	return ([^]Entry)(uintptr(o) + size_of(Object_Block))[:o.len]
}

// The elements of built array `v`.
items_of :: #force_inline proc "contextless" (v: Value) -> []Value {
	return array_items((^Array_Block)(v.p))
}

// The entries of built object `v`.
entries_of :: #force_inline proc "contextless" (v: Value) -> []Entry {
	return object_entries((^Object_Block)(v.p))
}

@(private)
array_note_value :: #force_inline proc "contextless" (b: ^Array_Block, x: Value) {
	if x.held {
		b.flags |= BLOCK_HAS_HELD
	}
	if x.kind >= .Array {
		b.flags |= BLOCK_HAS_CONTAINER
		if b.flags & BLOCK_HAS_PARTIAL == 0 && value_has_partial(x) {
			b.flags |= BLOCK_HAS_PARTIAL
		}
	}
}

// The type of `v`.
type_of :: #force_inline proc "contextless" (v: Value) -> Type {
	switch v.kind {
	case .Absent:
		return .Absent
	case .Null:
		return .Null
	case .False:
		return .False
	case .True:
		return .True
	case .Int, .Double, .Big:
		return .Number
	case .String:
		return .String
	case .Bytes:
		return .Bytes
	case .Array:
		return .Array
	case .Object:
		return .Object
	case .Node:
		return TAPE_NODE_TYPE[node_token(v).kind]
	case .Overlay:
		return overlay_type(v)
	}
	return .Null
}

@(require_results)
make_array :: proc(h: ^Heap, cap: int) -> (res: Value, status: Status) {
	size := block_room(array_size(max(cap, 1)))
	b := alloc_block(h, size) or_return
	a := (^Array_Block)(b)
	a.next, a.len, a.cap = nil, 0, u32((size - size_of(Array_Block)) / size_of(Value))
	return {p = a, kind = .Array, held = true}, .Ok
}

@(require_results)
make_object :: proc(h: ^Heap, cap: int) -> (res: Value, status: Status) {
	size := block_room(object_size(max(cap, 1)))
	b := alloc_block(h, size) or_return
	o := (^Object_Block)(b)
	o.next_or_slots, o.len, o.cap = nil, 0, u32((size - size_of(Object_Block)) / size_of(Entry))
	return {p = o, kind = .Object, held = true}, .Ok
}

// Makes the built array `a^` one the caller alone holds, with room for `more` elements past its length.
@(require_results)
own_array :: proc(h: ^Heap, a: ^Value, more: int) -> Status {
	old := (^Array_Block)(a.p)
	n := int(old.len)
	if unique(a^) && n + more <= int(old.cap) {
		return .Ok
	}
	cap := n + more
	if unique(a^) {
		cap = max(cap, 2 * n)
		if old.class == DIRECT {
			b := resize_direct(h, old, array_size(int(old.cap)), array_size(cap)) or_return
			x := (^Array_Block)(b)
			x.cap = u32(cap)
			a.p = x
			return .Ok
		}
	}
	w := make_array(h, cap) or_return
	x := (^Array_Block)(w.p)
	items := array_items(old)
	runtime.mem_copy_non_overlapping(rawptr(uintptr(x) + size_of(Array_Block)), raw_data(items), n * size_of(Value))
	x.len, x.flags = u32(n), old.flags
	if unique(a^) {
		free_block(h, block_of(a^), array_size(int(old.cap)))
	} else {
		for v in items {
			_ = retain(v)
		}
		release(h, a^)
	}
	a^ = w
	return .Ok
}

// Appends `x`, which moves into the array, to the built array `a^` the caller owns.
@(require_results)
append_owned :: proc(h: ^Heap, a: ^Value, x: Value) -> Status #no_bounds_check {
	val := detach_sole_node_text(h, x)
	b := (^Array_Block)(a.p)
	if !(unique(a^) && b.len < b.cap) {
		if s := own_array(h, a, 1); s != .Ok {
			release(h, val)
			return s
		}
		b = (^Array_Block)(a.p)
	}
	([^]Value)(uintptr(b) + size_of(Array_Block))[b.len] = val
	b.len += 1
	array_note_value(b, val)
	return .Ok
}

// Sets element `i` of the built array `a^` the caller owns to `x`, which moves in, filling with nulls past its end.
@(require_results)
array_put :: proc(h: ^Heap, a: ^Value, i: int, x: Value) -> Status #no_bounds_check {
	n := int((^Array_Block)(a.p).len)
	if s := own_array(h, a, max(i + 1 - n, 0)); s != .Ok {
		release(h, x)
		return s
	}
	b := (^Array_Block)(a.p)
	items := ([^]Value)(uintptr(b) + size_of(Array_Block))
	for k in n ..< i {
		items[k] = NULL
	}
	if i < n {
		release(h, items[i])
	}
	items[i] = x
	b.len = u32(max(n, i + 1))
	array_note_value(b, x)
	return .Ok
}

// Fast word-at-a-time hash for short (`<= 8` byte) keys in built `Object_Block.slots` tables.
@(private = "file")
object_key_hash_short :: #force_inline proc "contextless" (p: [^]u8, n: int, seed: u64 = 0) -> u32 #no_bounds_check {
	w: u64
	switch {
	case n >= 4:
		w = u64(intrinsics.unaligned_load((^u32)(p))) | u64(intrinsics.unaligned_load((^u32)(p[n - 4:]))) << 32
	case n >= 2:
		w = u64(intrinsics.unaligned_load((^u16)(p))) | u64(p[n - 1]) << 16
	case n == 1:
		w = u64(p[0])
	}
	h := (u64(0x9E3779B97F4A7C15) ~ seed ~ w ~ (u64(n) << 56)) * 0x9E3779B97F4A7C15
	h ~= h >> 32
	return u32((h * 0x9E3779B97F4A7C15) >> 32)
}

@(private = "file")
object_key_hash :: #force_inline proc "contextless" (s: string, seed: u64 = 0) -> u32 #no_bounds_check {
	n := len(s)
	if intrinsics.expect(n <= 8, true) {
		return object_key_hash_short(raw_data(s), n, seed)
	}
	return tape.text_hash(transmute([]u8)s, seed)
}

@(private = "file", cold)
entry_node_text :: #force_no_inline proc "contextless" (v: Value) -> string {
	return string(node_bytes(v))
}

@(private = "file")
entry_key_text :: #force_inline proc "contextless" (v: Value) -> string #no_bounds_check {
	if intrinsics.expect(v.kind == .String, true) {
		return string(v.s[:v.n])
	}
	return entry_node_text(v)
}

@(private = "file")
raw_text_eq :: #force_inline proc "contextless" (s, ks: string) -> bool #no_bounds_check {
	n := len(ks)
	if len(s) != n {
		return false
	}
	a, b := raw_data(s), raw_data(ks)
	if a == b {
		return true
	}
	switch {
	case n > 16:
		return s == ks
	case n >= 8:
		return intrinsics.unaligned_load((^u64)(a)) == intrinsics.unaligned_load((^u64)(b)) &&
			intrinsics.unaligned_load((^u64)(a[n - 8:])) == intrinsics.unaligned_load((^u64)(b[n - 8:]))
	case n >= 4:
		return intrinsics.unaligned_load((^u32)(a)) == intrinsics.unaligned_load((^u32)(b)) &&
			intrinsics.unaligned_load((^u32)(a[n - 4:])) == intrinsics.unaligned_load((^u32)(b[n - 4:]))
	case n >= 2:
		return intrinsics.unaligned_load((^u16)(a)) == intrinsics.unaligned_load((^u16)(b)) && a[n - 1] == b[n - 1]
	}
	return n == 0 || a[0] == b[0]
}

@(private = "file")
entry_key_eq :: #force_inline proc "contextless" (v: Value, ks: string) -> bool #no_bounds_check {
	return raw_text_eq(entry_key_text(v), ks)
}

// The index of the entry of `o` with key `key`, -1 for none.
@(private)
find_key :: proc "contextless" (o: ^Object_Block, key: string) -> int #no_bounds_check {
	entries := object_entries(o)
	slots := object_slots(o)
	if slots == nil {
		for e, i in entries {
			if entry_key_eq(e.key, key) {
				return i
			}
		}
		return -1
	}
	mask := object_slot_count(o) - 1
	seed := object_slot_seed(o)
	for at := object_key_hash(key, seed) & mask; ; at = (at + 1) & mask {
		k := slots[at]
		if k == 0 {
			return -1
		}
		if entry_key_eq(entries[k - 1].key, key) {
			return int(k - 1)
		}
	}
}

// Rebuilds the key table of `o`, which has more than `SMALL_ENTRIES` entries, or drops it.
@(private)
index_keys :: proc(h: ^Heap, o: ^Object_Block) -> Status #no_bounds_check {
	free_object_slots(h, o)
	if o.len <= SMALL_ENTRIES {
		return .Ok
	}
	log2 := u8(4)
	for log2 < 31 && (u64(1) << log2) < 2 * u64(o.cap) {
		log2 += 1
	}
	count := u32(1) << log2
	seed := h.seed
	slots_bytes := u64(count) * size_of(u32)
	bytes := slots_bytes + (u64(size_of(u64)) if seed != 0 else 0)
	if h.limit != 0 && h.used + bytes > h.limit {
		return fail_memory(h)
	}
	mem, err := runtime.mem_alloc(int(bytes), align_of(u64) if seed != 0 else align_of(u32), h.allocator)
	if err != nil {
		return fail_memory(h)
	}
	h.used += bytes
	if seed != 0 {
		(^u64)(uintptr(raw_data(mem)) + uintptr(slots_bytes))^ = seed
	}
	o.next_or_slots, o.slot_log2, o.seeded = raw_data(mem), log2, seed != 0
	entries := ([^]Entry)(uintptr(o) + size_of(Object_Block))
	for i in 0 ..< o.len {
		slot_put_hash(o, object_key_hash(entry_key_text(entries[i].key), seed), i)
	}
	return .Ok
}

@(private = "file")
slot_put_hash :: #force_inline proc "contextless" (o: ^Object_Block, kh: u32, i: u32) #no_bounds_check {
	slots := object_slots(o)
	mask := (u32(1) << o.slot_log2) - 1
	at := kh & mask
	for slots[at] != 0 {
		at = (at + 1) & mask
	}
	slots[at] = i + 1
}

// Makes the built object `o^` one the caller alone holds, with room for `more` entries past its length.
@(private = "file", require_results)
own_object :: proc(h: ^Heap, o: ^Value, more: int) -> Status #no_bounds_check {
	old := (^Object_Block)(o.p)
	n := int(old.len)
	if unique(o^) && n + more <= int(old.cap) {
		return .Ok
	}
	cap := n + more
	if unique(o^) {
		cap = max(cap, 2 * n)
		if old.class == DIRECT {
			b := resize_direct(h, old, object_size(int(old.cap)), object_size(cap)) or_return
			x := (^Object_Block)(b)
			x.cap = u32(cap)
			o.p = x
			return index_keys(h, x)
		}
	}
	w := make_object(h, cap) or_return
	x := (^Object_Block)(w.p)
	entries := object_entries(old)
	runtime.mem_copy_non_overlapping(rawptr(uintptr(x) + size_of(Object_Block)), raw_data(entries), n * size_of(Entry))
	x.len, x.flags = u32(n), old.flags
	if unique(o^) {
		free_object_slots(h, old)
		free_block(h, block_of(o^), object_size(int(old.cap)))
	} else {
		for e in entries {
			_, _ = retain(e.key), retain(e.value)
		}
		release(h, o^)
	}
	o^ = w
	return index_keys(h, x)
}

@(private = "file", cold, require_results)
object_note_container :: #force_no_inline proc "contextless" (b: ^Object_Block, x: Value) -> Status {
	b.flags |= BLOCK_HAS_CONTAINER
	if b.flags & BLOCK_HAS_PARTIAL == 0 && value_has_partial(x) {
		b.flags |= BLOCK_HAS_PARTIAL
	}
	return .Ok
}

@(private = "file")
object_note_value :: #force_inline proc "contextless" (b: ^Object_Block, key, x: Value) {
	if key.held || x.held {
		b.flags |= BLOCK_HAS_HELD
	}
	if x.kind >= .Array {
		b.flags |= BLOCK_HAS_CONTAINER
		if b.flags & BLOCK_HAS_PARTIAL == 0 && value_has_partial(x) {
			b.flags |= BLOCK_HAS_PARTIAL
		}
	}
}

@(private = "file", require_results)
object_replace_at :: #force_no_inline proc(h: ^Heap, o: ^Value, k: int, key, x: Value) -> Status #no_bounds_check {
	if s := own_object(h, o, 0); s != .Ok {
		release(h, key)
		release(h, x)
		return s
	}
	b := (^Object_Block)(o.p)
	e := &object_entries(b)[k]
	release(h, e.value)
	release(h, key)
	e.value = x
	object_note_value(b, {}, x)
	return .Ok
}

@(private = "file", cold, require_results)
object_insert_grow :: #force_no_inline proc(h: ^Heap, o: ^Value, key, x: Value, kh: u32 = 0, kh_seed: u64 = 0, has_kh := false) -> Status #no_bounds_check {
	if s := own_object(h, o, 1); s != .Ok {
		release(h, key)
		release(h, x)
		return s
	}
	b := (^Object_Block)(o.p)
	([^]Entry)(uintptr(b) + size_of(Object_Block))[b.len] = {key, x}
	b.len += 1
	object_note_value(b, key, x)
	if b.slot_log2 != 0 {
		cur_seed := object_slot_seed(b)
		slot_kh := kh if (has_kh && cur_seed == kh_seed) else object_key_hash(entry_key_text(key), cur_seed)
		slot_put_hash(b, slot_kh, b.len - 1)
	} else if b.len > SMALL_ENTRIES {
		return index_keys(h, b)
	}
	return .Ok
}

@(private = "file", require_results)
object_put_small :: #force_no_inline proc(h: ^Heap, o: ^Value, key, x: Value) -> Status #no_bounds_check {
	ks := entry_key_text(key)
	b := (^Object_Block)(o.p)
	for e, i in object_entries(b) {
		if entry_key_eq(e.key, ks) {
			return object_replace_at(h, o, i, key, x)
		}
	}
	if intrinsics.expect(!(unique(o^) && b.len < b.cap), false) {
		return object_insert_grow(h, o, key, x)
	}
	([^]Entry)(uintptr(b) + size_of(Object_Block))[b.len] = {key, x}
	b.len += 1
	object_note_value(b, key, x)
	return index_keys(h, b) if b.len > SMALL_ENTRIES else .Ok
}

@(private = "file", cold, require_results)
object_put_slow :: #force_no_inline proc(h: ^Heap, o: ^Value, key, x: Value) -> Status #no_bounds_check {
	b := (^Object_Block)(o.p)
	if b.slot_log2 == 0 {
		return object_put_small(h, o, key, x)
	}
	ks := entry_key_text(key)
	slots := object_slots(b)
	entries := object_entries(b)
	mask := (u32(1) << b.slot_log2) - 1
	slot_seed := object_slot_seed(b)
	kh := object_key_hash(ks, slot_seed)
	at := kh & mask
	for {
		slot := slots[at]
		if slot == 0 {
			break
		}
		if entry_key_eq(entries[slot - 1].key, ks) {
			return object_replace_at(h, o, int(slot - 1), key, x)
		}
		at = (at + 1) & mask
	}
	if intrinsics.expect(!(unique(o^) && b.len < b.cap), false) {
		return object_insert_grow(h, o, key, x, kh, slot_seed, true)
	}
	([^]Entry)(uintptr(b) + size_of(Object_Block))[b.len] = {key, x}
	b.len += 1
	slots[at] = b.len
	object_note_value(b, key, x)
	return .Ok
}

// Sets member `key`, a string, of the built object `o^` the caller owns to `x`. Both move into the object.
@(require_results)
object_put :: proc(h: ^Heap, o: ^Value, key: Value, x: Value) -> Status #no_bounds_check {
	b := (^Object_Block)(o.p)
	if b.slot_log2 == 0 {
		return object_put_small(h, o, key, x)
	}
	if intrinsics.expect(key.kind != .String || key.n > 8, false) {
		return object_put_slow(h, o, key, x)
	}
	ks := string(key.s[:key.n])
	slots := object_slots(b)
	entries := object_entries(b)
	mask := (u32(1) << b.slot_log2) - 1
	slot_seed := object_slot_seed(b)
	kh := object_key_hash_short(key.s, int(key.n), slot_seed)
	at := kh & mask
	for {
		slot := slots[at]
		if slot == 0 {
			break
		}
		ek := entries[slot - 1].key
		if intrinsics.expect(ek.kind != .String, false) {
			return object_put_slow(h, o, key, x)
		}
		if ek.n == key.n && raw_text_eq(string(ek.s[:ek.n]), ks) {
			return object_replace_at(h, o, int(slot - 1), key, x)
		}
		at = (at + 1) & mask
	}
	if intrinsics.expect(!(unique(o^) && b.len < b.cap), false) {
		return object_insert_grow(h, o, key, x, kh, slot_seed, true)
	}
	([^]Entry)(uintptr(b) + size_of(Object_Block))[b.len] = {key, x}
	b.len += 1
	slots[at] = b.len
	if key.held || x.held {
		b.flags |= BLOCK_HAS_HELD
	}
	if intrinsics.expect(x.kind >= .Array, false) {
		return object_note_container(b, x)
	}
	return .Ok
}

// Appends member `{key, x}` to the built object `o^` the caller owns when `key` is guaranteed not already present.
@(require_results)
object_put_fresh :: proc(h: ^Heap, o: ^Value, key: Value, x: Value) -> Status #no_bounds_check {
	b := (^Object_Block)(o.p)
	if !(unique(o^) && b.len < b.cap) {
		return object_insert_grow(h, o, key, x)
	}
	([^]Entry)(uintptr(b) + size_of(Object_Block))[b.len] = {key, x}
	b.len += 1
	object_note_value(b, key, x)
	if b.slot_log2 != 0 {
		slot_put_hash(b, object_key_hash(entry_key_text(key), object_slot_seed(b)), b.len - 1)
	} else if b.len > SMALL_ENTRIES {
		return index_keys(h, b)
	}
	return .Ok
}

// Removes member `key` of the built object `o^` the caller owns, when it has one.
@(require_results)
object_delete :: proc(h: ^Heap, o: ^Value, key: string) -> Status {
	if find_key((^Object_Block)(o.p), key) < 0 {
		return .Ok
	}
	own_object(h, o, 0) or_return
	b := (^Object_Block)(o.p)
	k := find_key(b, key)
	entries := ([^]Entry)(uintptr(b) + size_of(Object_Block))
	release(h, entries[k].key)
	release(h, entries[k].value)
	copy(entries[k:b.len - 1], entries[k + 1:b.len])
	b.len -= 1
	return index_keys(h, b)
}

// Removes all members named by `keys` (string values) from the built object `o^` in one pass and rebuilds its index once.
@(require_results)
object_delete_many :: proc(h: ^Heap, o: ^Value, keys: []Value) -> Status {
	if len(keys) == 0 {
		return .Ok
	}
	if len(keys) == 1 {
		return object_delete(h, o, text_of(keys[0]))
	}
	b := (^Object_Block)(o.p)
	n := int(b.len)
	if n == 0 {
		return .Ok
	}
	alloc := heap_allocator(h)
	gone := make([]bool, n, alloc)
	if gone == nil {
		return fail_memory(h)
	}
	defer delete(gone, alloc)
	removed := 0
	for k in keys {
		if idx := find_key(b, text_of(k)); idx >= 0 && !gone[idx] {
			gone[idx] = true
			removed += 1
		}
	}
	if removed == 0 {
		return .Ok
	}
	own_object(h, o, 0) or_return
	b = (^Object_Block)(o.p)
	entries := ([^]Entry)(uintptr(b) + size_of(Object_Block))
	w := 0
	for i in 0 ..< n {
		if gone[i] {
			release(h, entries[i].key)
			release(h, entries[i].value)
		} else {
			if w != i {
				entries[w] = entries[i]
			}
			w += 1
		}
	}
	b.len = u32(w)
	return index_keys(h, b)
}
