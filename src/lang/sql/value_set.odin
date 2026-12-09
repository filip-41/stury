package sql

import "stury:lib/query"

// Open-addressed hash set for SQL `DISTINCT` and `COUNT`/`ARRAY_AGG`/`STRING_AGG(DISTINCT ...)`.
// Uses `sql_group_equal` so `NaN == NaN` and `Absent == Null` collapse into one entry.

@(private)
Value_Set :: struct {
	h:       ^query.Heap,
	items:   [dynamic]query.Value,
	hashes:  [dynamic]u64,
	buckets: []int, // (item_idx + 1), 0 = empty
}

@(private)
value_set_init :: proc(vs: ^Value_Set, h: ^query.Heap) {
	alloc := query.heap_allocator(h)
	vs^ = {h = h}
	vs.items.allocator = alloc
	vs.hashes.allocator = alloc
}

@(private)
value_set_destroy :: proc(vs: ^Value_Set) {
	if vs == nil || vs.h == nil {
		return
	}
	h := vs.h
	alloc := query.heap_allocator(h)
	for v in vs.items {
		query.release(h, v)
	}
	delete(vs.items)
	delete(vs.hashes)
	delete(vs.buckets, alloc)
	vs^ = {}
}

@(private = "file")
value_set_rehash :: proc(vs: ^Value_Set, new_cap: int) -> query.Status {
	alloc := query.heap_allocator(vs.h)
	buckets, err := make([]int, new_cap, alloc)
	if err != nil {
		return .Error
	}
	mask := new_cap - 1
	for hv, idx in vs.hashes {
		at := int(hv) & mask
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
value_set_probe :: proc(vs: ^Value_Set, v: query.Value, hv: u64) -> (idx: int, found: bool, st: query.Status) {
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
		if vs.hashes[cand] == hv {
			if sql_group_equal(vs.h, vs.items[cand], v) or_return {
				return cand, true, .Ok
			}
		}
	}
}

@(private)
value_set_find :: proc(vs: ^Value_Set, val: query.Value) -> (idx: int, found: bool, st: query.Status) {
	if len(vs.buckets) == 0 {
		return -1, false, .Ok
	}
	v := query.NULL if val.kind == .Absent else val
	hv := query.hash(vs.h, v) or_return
	return value_set_probe(vs, v, hv)
}

@(private)
value_set_insert_idx :: proc(vs: ^Value_Set, val: query.Value, detach := true) -> (idx: int, added: bool, st: query.Status) {
	h := vs.h
	v := query.NULL if val.kind == .Absent else val
	hv := query.hash(h, v) or_return

	if existing, found := value_set_probe(vs, v, hv) or_return; found {
		return existing, false, .Ok
	}

	if len(vs.items) >= len(vs.buckets) / 2 {
		if len(vs.buckets) > max(int) / 2 {
			return -1, false, .Error
		}
		value_set_rehash(vs, max(16, len(vs.buckets) * 2)) or_return
	}
	dv := query.detach_borrowed(h, v) or_return if detach else query.retain(v)
	if _, e1 := append(&vs.items, dv); e1 != nil {
		query.release(h, dv)
		return -1, false, .Error
	}
	if _, e2 := append(&vs.hashes, hv); e2 != nil {
		query.release(h, pop(&vs.items))
		return -1, false, .Error
	}
	mask := len(vs.buckets) - 1
	at := int(hv) & mask
	for vs.buckets[at] != 0 {
		at = (at + 1) & mask
	}
	vs.buckets[at] = len(vs.items)
	return len(vs.items) - 1, true, .Ok
}

@(private)
value_set_insert :: proc(vs: ^Value_Set, val: query.Value, detach := true) -> (added: bool, st: query.Status) {
	_, added, st = value_set_insert_idx(vs, val, detach)
	return
}
