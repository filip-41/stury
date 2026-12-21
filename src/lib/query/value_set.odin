package query

// Compact open-addressed hash set/multiset over `query.Value` (O(distinct) memory).
// Respects `Key_Mode` (`.Distinct_Absent`, `hash_mode`, `equal_mode`, `equal_group_mode`).

@(private)
Value_Set_Entry :: struct {
	val:   Value,
	hash:  u64,
	count: u32,
}

Value_Set :: struct {
	h:       ^Heap,
	entries: [dynamic]Value_Set_Entry,
	buckets: []int, // (entry_idx + 1), 0 = empty
	mode:    Key_Mode,
}

value_set_init :: proc(vs: ^Value_Set, h: ^Heap, mode := Key_Mode{}) {
	vs^ = {h = h, mode = mode}
	vs.entries.allocator = heap_allocator(h)
}

value_set_destroy :: proc(vs: ^Value_Set) {
	if vs == nil || vs.h == nil {
		return
	}
	h := vs.h
	alloc := heap_allocator(h)
	for e in vs.entries {
		release(h, e.val)
	}
	delete(vs.entries)
	delete(vs.buckets, alloc)
	vs^ = {}
}

@(private = "file")
vs_insert_slot :: #force_inline proc "contextless" (buckets: []int, hv: u64, idx: int) {
	mask := len(buckets) - 1
	at := int(hv) & mask
	for buckets[at] != 0 {
		at = (at + 1) & mask
	}
	buckets[at] = idx + 1
}

@(private = "file")
vs_hash :: #force_inline proc(vs: ^Value_Set, val: Value) -> (v: Value, hv: u64, status: Status) {
	v = val if (.Distinct_Absent in vs.mode || val.kind != .Absent) else NULL
	hv = (hash(vs.h, v) or_return) if vs.mode == {} else (hash_mode(vs.h, v, vs.mode) or_return)
	return v, hv, .Ok
}

@(private = "file")
value_set_rehash :: proc(vs: ^Value_Set, new_cap: int) -> Status {
	alloc := heap_allocator(vs.h)
	buckets, err := make([]int, new_cap, alloc)
	if err != nil {
		return fail_memory(vs.h)
	}
	for e, idx in vs.entries {
		vs_insert_slot(buckets, e.hash, idx)
	}
	delete(vs.buckets, alloc)
	vs.buckets = buckets
	return .Ok
}

@(private = "file")
value_set_probe :: proc(vs: ^Value_Set, v: Value, hv: u64) -> (idx: int, slot_at: int, found: bool, status: Status) {
	if len(vs.buckets) == 0 {
		return -1, -1, false, .Ok
	}
	mask := len(vs.buckets) - 1
	for at := int(hv) & mask; ; at = (at + 1) & mask {
		slot := vs.buckets[at]
		if slot == 0 {
			return -1, at, false, .Ok
		}
		cand := slot - 1
		if vs.entries[cand].hash == hv {
			eq: bool
			if vs.mode == {} {
				eq = equal_group(vs.h, vs.entries[cand].val, v) or_return
			} else if .Distinct_Absent in vs.mode {
				eq = equal_mode(vs.h, vs.entries[cand].val, v, vs.mode) or_return
			} else {
				eq = equal_group_mode(vs.h, vs.entries[cand].val, v, vs.mode) or_return
			}
			if eq {
				return cand, at, true, .Ok
			}
		}
	}
}

// Looks up `val` (normalizing `.Absent` to `NULL` unless `.Distinct_Absent in vs.mode`) in `vs`, returning its entry index if present.
value_set_find :: proc(vs: ^Value_Set, val: Value) -> (idx: int, found: bool, status: Status) {
	if len(vs.buckets) == 0 {
		return -1, false, .Ok
	}
	v, hv := vs_hash(vs, val) or_return
	idx, _, found, status = value_set_probe(vs, v, hv)
	return
}

// Inserts `val` into `vs` (normalizing `.Absent` to `NULL` unless `.Distinct_Absent in vs.mode`), incrementing its `count`.
// Returns `(entry_idx, added, status)`.
value_set_add :: proc(vs: ^Value_Set, val: Value, detach := false) -> (idx: int, added: bool, status: Status) {
	h := vs.h
	v, hv := vs_hash(vs, val) or_return

	existing, slot_at, found := value_set_probe(vs, v, hv) or_return
	if found {
		vs.entries[existing].count += 1
		return existing, false, .Ok
	}

	rehashed := false
	if len(vs.entries) >= len(vs.buckets) / 2 {
		if len(vs.buckets) > max(int) / 2 {
			return -1, false, fail_memory(h)
		}
		value_set_rehash(vs, max(16, len(vs.buckets) * 2)) or_return
		rehashed = true
	}
	stored := detach_borrowed(h, v) or_return if detach else retain(v)
	if _, aerr := append(&vs.entries, Value_Set_Entry{val = stored, hash = hv, count = 1}); aerr != nil {
		release(h, stored)
		return -1, false, fail_memory(h)
	}
	idx = len(vs.entries) - 1
	if rehashed {
		vs_insert_slot(vs.buckets, hv, idx)
	} else {
		vs.buckets[slot_at] = idx + 1
	}
	return idx, true, .Ok
}

// Fixed-size open-addressing index over `items` using `equal` semantics (`NaN` skipped), shared by `contains` and `array_without`.
@(private)
Equal_Index :: struct {
	slots:  []u32,
	hashes: []u64,
	items:  []Value,
	mask:   int,
}

@(private)
equal_index_init :: proc(h: ^Heap, items: []Value, min_slots: int) -> (idx: Equal_Index, status: Status) {
	if len(items) > max(int) / 4 {
		return {}, fail_memory(h)
	}
	size := min_slots
	for size < 2 * len(items) {
		size <<= 1
	}
	alloc := heap_allocator(h)
	slots := make([]u32, size, alloc)
	hashes := make([]u64, len(items), alloc)
	if slots == nil || hashes == nil {
		delete(slots, alloc)
		delete(hashes, alloc)
		return {}, fail_memory(h)
	}
	return Equal_Index{slots = slots, hashes = hashes, items = items, mask = size - 1}, .Ok
}

@(private)
equal_index_destroy :: proc(h: ^Heap, idx: ^Equal_Index) {
	alloc := heap_allocator(h)
	delete(idx.slots, alloc)
	delete(idx.hashes, alloc)
	idx^ = {}
}

@(private)
equal_index_insert :: proc(h: ^Heap, idx: ^Equal_Index, i: int, x: Value, hx: u64) -> (inserted: bool, status: Status) #no_bounds_check {
	idx.hashes[i] = hx
	for at := int(hx) & idx.mask; ; at = (at + 1) & idx.mask {
		j := int(idx.slots[at]) - 1
		if j < 0 {
			idx.slots[at] = u32(i + 1)
			return true, .Ok
		}
		if idx.hashes[j] == hx && (equal(h, idx.items[j], x) or_return) {
			return false, .Ok
		}
	}
}

@(private)
equal_index_contains :: proc(h: ^Heap, idx: ^Equal_Index, x: Value, hx: u64) -> (found: bool, status: Status) #no_bounds_check {
	for at := int(hx) & idx.mask; ; at = (at + 1) & idx.mask {
		j := int(idx.slots[at]) - 1
		if j < 0 {
			return false, .Ok
		}
		if idx.hashes[j] == hx && (equal(h, idx.items[j], x) or_return) {
			return true, .Ok
		}
	}
}
