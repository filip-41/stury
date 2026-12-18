package query

import "core:math"

// Relational join kinds and shared `Hash_Index` key-extraction helpers.

Join_Kind :: enum u8 {
	Inner,
	Left,
	Semi,
	Anti,
}

// Builds `[left, right]` (or `[left, null]` when `!has_right` under a left outer join).
@(require_results)
join_pair :: #force_inline proc(h: ^Heap, left, right: Value, has_right: bool) -> (res: Value, status: Status) {
	arr := make_array(h, 2) or_return
	defer if status != .Ok {
		release(h, arr)
	}
	append_owned(h, &arr, retain(left)) or_return
	append_owned(h, &arr, retain(right) if has_right else NULL) or_return
	return arr, .Ok
}

@(private)
Field_Key_Ctx :: struct {
	field: string,
}

@(private)
extract_object_field :: proc(h: ^Heap, row: Value, field: string) -> (res: Value, ok: bool, status: Status) {
	if type_of(row) != .Object {
		return ABSENT, false, .Ok
	}
	v := member(h, row, field) or_return
	return v, v.kind != .Absent, .Ok
}

@(private)
extract_join_key :: proc(h: ^Heap, extractor: Key_Extractor, ctx: rawptr, row: Value) -> (Value, bool, Status) {
	if extractor != nil {
		return extractor(ctx, h, row)
	}
	return retain(row), true, .Ok
}

@(private)
join_key_matchable :: proc(h: ^Heap, v: Value, mode: Key_Mode = {}) -> (ok: bool, status: Status) {
	if v.kind == .Absent {
		return .Distinct_Absent in mode, .Ok
	}
	if .Nan_Equal in mode || type_of(v) != .Number || v.kind == .Int || v.kind == .Big {
		return true, .Ok
	}
	if v.kind == .Double {
		return !math.is_nan(v.f), .Ok
	}
	if h != nil {
		num := number_of(h, v) or_return
		defer release(h, num)
		return !(num.kind == .Double && math.is_nan(num.f)), .Ok
	}
	return !math.is_nan(as_f64(v)), .Ok
}
