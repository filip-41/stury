package query

// Compact open-addressed hash set/multiset over `query.Value` (O(distinct) memory).
// Uses `query.hash` and `equal_group` (coalescing `NaN == NaN` and `Absent == Null`).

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
value_set_rehash :: proc(vs: ^Value_Set, new_cap: int) -> Status {
	alloc := heap_allocator(vs.h)
	buckets, err := make([]int, new_cap, alloc)
	if err != nil {
		return fail_memory(vs.h)
	}
	mask := new_cap - 1
	for e, idx in vs.entries {
		at := int(e.hash) & mask
		for buckets[at] != 0 {
			at = (at + 1) & mask
		}
		buckets[at] = idx + 1
	}
	delete(vs.buckets, alloc)
	vs.buckets = buckets
	return .Ok
}

@(private = "file")
value_set_probe :: proc(vs: ^Value_Set, v: Value, hv: u64) -> (idx: int, found: bool, status: Status) {
	if len(vs.buckets) == 0 {
		return -1, false, .Ok
	}
	mask := len(vs.buckets) - 1
	for at := int(hv) & mask; ; at = (at + 1) & mask {
		slot := vs.buckets[at]
		if slot == 0 {
			return -1, false, .Ok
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
				return cand, true, .Ok
			}
		}
	}
}

// Looks up `val` (normalizing `.Absent` to `NULL` unless `.Distinct_Absent in vs.mode`) in `vs`, returning its entry index if present.
value_set_find :: proc(vs: ^Value_Set, val: Value) -> (idx: int, found: bool, status: Status) {
	if len(vs.buckets) == 0 {
		return -1, false, .Ok
	}
	v := val if (.Distinct_Absent in vs.mode || val.kind != .Absent) else NULL
	hv := (hash(vs.h, v) or_return) if vs.mode == {} else (hash_mode(vs.h, v, vs.mode) or_return)
	return value_set_probe(vs, v, hv)
}

// Inserts `val` into `vs` (normalizing `.Absent` to `NULL` unless `.Distinct_Absent in vs.mode`), incrementing its `count`.
// Returns `(entry_idx, added, status)`.
value_set_add :: proc(vs: ^Value_Set, val: Value, detach := false) -> (idx: int, added: bool, status: Status) {
	h := vs.h
	v := val if (.Distinct_Absent in vs.mode || val.kind != .Absent) else NULL
	hv := (hash(h, v) or_return) if vs.mode == {} else (hash_mode(h, v, vs.mode) or_return)

	if existing, found := value_set_probe(vs, v, hv) or_return; found {
		vs.entries[existing].count += 1
		return existing, false, .Ok
	}

	if len(vs.entries) >= len(vs.buckets) / 2 {
		if len(vs.buckets) > max(int) / 2 {
			return -1, false, fail_memory(h)
		}
		value_set_rehash(vs, max(16, len(vs.buckets) * 2)) or_return
	}
	stored := detach_borrowed(h, v) or_return if detach else retain(v)
	if _, aerr := append(&vs.entries, Value_Set_Entry{val = stored, hash = hv, count = 1}); aerr != nil {
		release(h, stored)
		return -1, false, fail_memory(h)
	}
	mask := len(vs.buckets) - 1
	at := int(hv) & mask
	for vs.buckets[at] != 0 {
		at = (at + 1) & mask
	}
	idx = len(vs.entries) - 1
	vs.buckets[at] = idx + 1
	return idx, true, .Ok
}
