package query

import "core:math"

// Compact open-addressed hash set/multiset over `query.Value` (O(distinct) memory).
// Uses `query.hash` and `value_set_equal` (coalescing `NaN == NaN` and `Absent == Null`).

Value_Set_Entry :: struct {
	val:   Value,
	hash:  u64,
	count: u32,
}

Value_Set :: struct {
	h:       ^Heap,
	entries: [dynamic]Value_Set_Entry,
	buckets: []int, // (entry_idx + 1), 0 = empty
}

value_set_init :: proc(vs: ^Value_Set, h: ^Heap) {
	vs^ = {h = h}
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
value_set_equal :: proc(h: ^Heap, a, b: Value) -> (bool, Status) {
	ta, tb := type_of(a), type_of(b)
	if ta != tb {
		return false, .Ok
	}
	if ta == .Number {
		if a.kind == .Double && b.kind == .Double && math.is_nan(a.f) && math.is_nan(b.f) {
			return true, .Ok
		}
		return compare_numbers(h, a, b) == 0, .Error if h.err.kind != .None else .Ok
	}
	if ta == .Array || ta == .Object {
		c, st := compare(h, a, b, JSON_ORDER)
		return c == 0, st
	}
	return equal(h, a, b)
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

// Inserts `val` into `vs` (normalizing `.Absent` to `NULL`), incrementing its `count`.
// Returns `(entry_idx, added, status)`.
value_set_add :: proc(vs: ^Value_Set, val: Value, detach := false) -> (idx: int, added: bool, status: Status) {
	h := vs.h
	v := NULL if val.kind == .Absent else val
	hv := hash(h, v) or_return

	if len(vs.buckets) > 0 {
		mask := len(vs.buckets) - 1
		for at := int(hv) & mask; ; at = (at + 1) & mask {
			slot := vs.buckets[at]
			if slot == 0 {
				break
			}
			cand := slot - 1
			if vs.entries[cand].hash == hv {
				if value_set_equal(h, vs.entries[cand].val, v) or_return {
					vs.entries[cand].count += 1
					return cand, false, .Ok
				}
			}
		}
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
