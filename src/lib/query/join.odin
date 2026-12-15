package query

import "core:math"
import "core:strconv"

// Relational hash joins (`hash_join_fields`, `join_combine_rows`) and key-indexed lookup objects
// (`index_by`, `index_by_field`, `canonical_index_key`).

Join_Kind :: enum u8 {
	Inner,
	Left,
	Semi,
	Anti,
}

Join_Combine :: enum u8 {
	Pair,        // `[left, right]` (or `[left, null]` for unmatched `.Left` outer join)
	Merge_Right, // `left + right` (right overwrites overlapping keys; `left` if unmatched `.Left`)
	Merge_Left,  // `right + left` (left preserves overlapping keys; `left` if unmatched `.Left`)
}

@(private = "file")
join_combine_pair :: #force_inline proc(h: ^Heap, left, right: Value, has_right: bool) -> (res: Value, status: Status) {
	arr := make_array(h, 2) or_return
	defer if status != .Ok {
		release(h, arr)
	}
	append_owned(h, &arr, retain(left)) or_return
	append_owned(h, &arr, retain(right) if has_right else NULL) or_return
	return arr, .Ok
}

// Combines a matched `(left, right)` pair (or `(left, NULL)` when `!has_right` under left outer join)
// according to `combine`.
@(require_results)
join_combine_rows :: #force_inline proc(h: ^Heap, left, right: Value, has_right: bool, combine: Join_Combine) -> (res: Value, status: Status) {
	if combine == .Pair {
		return join_combine_pair(h, left, right, has_right)
	}
	if !has_right {
		return retain(left), .Ok
	}
	if type_of(left) != .Object || type_of(right) != .Object {
		return join_combine_pair(h, left, right, true)
	}
	if combine == .Merge_Right {
		return object_merge(h, left, right, deep = false)
	}
	return object_merge(h, right, left, deep = false)
}

// Performs an O(N + M) hash join between `left` and `right` collections using key extractors `left_key`
// and `right_key`. Preserves left input order and, for 1-to-many matches, right input order.
@(private = "file", require_results)
hash_join :: proc(
	h: ^Heap,
	left, right: Value,
	left_key, right_key: Key_Extractor,
	ctx: rawptr = nil,
	kind := Join_Kind.Inner,
	combine := Join_Combine.Pair,
) -> (res: Value, status: Status) {
	if h == nil {
		return NULL, .Error
	}
	if lt := type_of(left); lt != .Array && lt != .Object {
		return NULL, fail(h, .Types, .Iterate, left)
	}
	idx := hash_index_build(h, right, right_key, ctx) or_return
	defer hash_index_destroy(&idx)

	out := make_array(h, length_of(h, left)) or_return
	defer if status != .Ok {
		release(h, out)
	}
	cur := cursor_open(h, left) or_return
	defer cursor_close(&cur)
	for {
		k, lrow, more := cursor_next(h, &cur) or_return
		release(h, k)
		if !more {
			break
		}
		defer release(h, lrow)
		lkey, has_key := extract_join_key(h, left_key, ctx, lrow) or_return
		defer release(h, lkey)
		matches: []Value
		if has_key && lkey.kind != .Absent {
			matches = hash_index_lookup(&idx, lkey) or_return
		}
		switch kind {
		case .Inner, .Left:
			if len(matches) == 0 {
				if kind == .Left {
					joined := join_combine_rows(h, lrow, ABSENT, false, combine) or_return
					append_owned(h, &out, joined) or_return
				}
			} else {
				for rrow in matches {
					joined := join_combine_rows(h, lrow, rrow, true, combine) or_return
					append_owned(h, &out, joined) or_return
				}
			}
		case .Semi:
			if len(matches) > 0 {
				append_owned(h, &out, retain(lrow)) or_return
			}
		case .Anti:
			if len(matches) == 0 {
				append_owned(h, &out, retain(lrow)) or_return
			}
		}
	}
	return out, .Ok
}

// Convenience hash join matching `left[left_field]` against `right[right_field]`.
@(require_results)
hash_join_fields :: proc(
	h: ^Heap,
	left, right: Value,
	left_field, right_field: string,
	kind := Join_Kind.Inner,
	combine := Join_Combine.Merge_Left,
) -> (Value, Status) {
	Pair_Ctx :: struct {
		left_field, right_field: string,
	}
	extract_l :: proc(ctx: rawptr, hp: ^Heap, row: Value) -> (Value, bool, Status) {
		return extract_object_field(hp, row, (^Pair_Ctx)(ctx).left_field)
	}
	extract_r :: proc(ctx: rawptr, hp: ^Heap, row: Value) -> (Value, bool, Status) {
		return extract_object_field(hp, row, (^Pair_Ctx)(ctx).right_field)
	}
	c := Pair_Ctx{left_field = left_field, right_field = right_field}
	return hash_join(h, left, right, extract_l, extract_r, &c, kind, combine)
}

// Builds a key-indexed lookup object `{key_text: row}` (or `{key_text: [rows]}` when `group_dups`
// is true) in a single O(N) pass over `collection`. Scalar keys use normalized text (`"1"` for `1` and `1.0`), and a NaN
// key is null.
@(require_results)
index_by :: proc(
	h: ^Heap,
	collection: Value,
	extractor: Key_Extractor,
	ctx: rawptr = nil,
	group_dups := false,
) -> (res: Value, status: Status) {
	if h == nil {
		return NULL, .Error
	}
	if ct := type_of(collection); ct != .Array && ct != .Object {
		return NULL, fail(h, .Types, .Iterate, collection)
	}
	Group_Bucket :: struct {
		key, arr: Value,
	}
	alloc := heap_allocator(h)
	n := length_of(h, collection)
	obj := make_object(h, n) or_return
	buckets: [dynamic]Group_Bucket
	buckets.allocator = alloc
	defer {
		if status != .Ok || group_dups {
			release(h, obj)
		}
		for &bk in buckets {
			release(h, bk.key)
			release(h, bk.arr)
		}
		delete(buckets)
	}
	if group_dups && n > 0 && reserve(&buckets, min(n, 64)) != nil {
		return NULL, fail_memory(h)
	}
	cur := cursor_open(h, collection) or_return
	defer cursor_close(&cur)
	for {
		k, row, more := cursor_next(h, &cur) or_return
		release(h, k)
		if !more {
			break
		}
		key, has_key, ks := extract_join_key(h, extractor, ctx, row)
		if ks != .Ok {
			release(h, row)
			release(h, key)
			return NULL, ks
		}
		matchable, ms := join_key_matchable(h, key)
		if ms != .Ok || !has_key {
			release(h, row)
			release(h, key)
			if ms != .Ok {
				return NULL, ms
			}
			continue
		}
		if !matchable {
			release(h, key)
			key = NULL
		}
		kstr, kstatus := canonical_index_key(h, key)
		release(h, key)
		if kstatus != .Ok || kstr.kind == .Absent {
			release(h, row)
			if kstatus != .Ok {
				return NULL, kstatus
			}
			continue
		}
		if !group_dups {
			object_put(h, &obj, kstr, row) or_return
			continue
		}
		existing, es := member(h, obj, text_of(kstr))
		if es != .Ok {
			release(h, kstr)
			release(h, row)
			return NULL, es
		}
		if existing.kind == .Absent {
			bucket, bs := make_array(h, 1)
			if bs != .Ok {
				release(h, kstr)
				release(h, row)
				return NULL, bs
			}
			if ps := append_owned(h, &bucket, row); ps != .Ok {
				release(h, bucket)
				release(h, kstr)
				return NULL, ps
			}
			gi := i64(len(buckets))
			if _, aerr := append(&buckets, Group_Bucket{key = kstr, arr = bucket}); aerr != nil {
				release(h, bucket)
				release(h, kstr)
				return NULL, fail_memory(h)
			}
			object_put(h, &obj, retain(kstr), int_value(gi)) or_return
		} else {
			release(h, kstr)
			append_owned(h, &buckets[int(existing.i)].arr, row) or_return
		}
	}
	if !group_dups {
		return obj, .Ok
	}
	release(h, obj)
	obj = ABSENT
	out := make_object(h, len(buckets)) or_return
	defer if status != .Ok {
		release(h, out)
	}
	for &bk in buckets {
		bk_key, bk_arr := bk.key, bk.arr
		bk = {}
		object_put(h, &out, bk_key, bk_arr) or_return
	}
	return out, .Ok
}

// Convenience lookup-object builder keyed by object member `key_field`.
@(require_results)
index_by_field :: proc(h: ^Heap, collection: Value, key_field: string, group_dups := false) -> (Value, Status) {
	ctx := Field_Key_Ctx{field = key_field}
	return index_by(h, collection, index_field_extractor, &ctx, group_dups)
}

// Converts a scalar/value join key to normalized string form,
// ensuring numeric equivalence (`1` and `1.0` both format to `"1"`), sorted keys on compound objects,
// and distinct markers for `+Inf`/`-Inf`. The result is an object member name, as jq's `INDEX` takes `tostring`, so
// `"1"` and `1`, `"null"` and `null`, `"Infinity"` and `+Inf` share one key, unlike `Hash_Index`, which keeps types apart.
@(require_results)
canonical_index_key :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	switch type_of(v) {
	case .Absent:
		return ABSENT, .Ok
	case .Null:
		return text_borrowed("null"), .Ok
	case .False:
		return text_borrowed("false"), .Ok
	case .True:
		return text_borrowed("true"), .Ok
	case .String:
		return text_value(h, text_of(v))
	case .Bytes:
		return encode_base(h, string(bytes_of(v)), .Base64, true)
	case .Number:
		num := number_of(h, v) or_return
		defer release(h, num)
		if num.kind == .Double {
			if math.is_nan(num.f) {
				return ABSENT, .Ok
			}
			if math.is_inf(num.f, 1) {
				return text_borrowed("Infinity"), .Ok
			}
			if math.is_inf(num.f, -1) {
				return text_borrowed("-Infinity"), .Ok
			}
		}
		if iv, is_int := as_i64(num); is_int {
			buf: [32]u8
			return text_value(h, strconv.write_int(buf[:], iv, 10))
		}
		return format_json_owned(h, num)
	case .Array, .Object:
		return format_json_owned(h, v)
	}
	return ABSENT, .Ok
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
join_key_matchable :: proc(h: ^Heap, v: Value) -> (ok: bool, status: Status) {
	if v.kind == .Absent {
		return false, .Ok
	}
	if type_of(v) != .Number || v.kind == .Int || v.kind == .Big {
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

// The key of `row` for `index_by_field`: a missing member or a null row is null, and a row of another type is refused.
@(private = "file")
index_field_extractor :: proc(ctx: rawptr, h: ^Heap, row: Value) -> (key: Value, ok: bool, status: Status) {
	#partial switch type_of(row) {
	case .Object:
		v := member(h, row, (^Field_Key_Ctx)(ctx).field) or_return
		return NULL if v.kind == .Absent else v, true, .Ok
	case .Null, .Absent:
		return NULL, true, .Ok
	}
	return ABSENT, false, fail(h, .Types, .Index, row, text_borrowed((^Field_Key_Ctx)(ctx).field))
}

@(private = "file")
format_json_owned :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	buf := make([dynamic]u8, 0, 32, heap_allocator(h))
	if buf == nil {
		return ABSENT, fail_memory(h)
	}
	defer delete(buf)
	write_json(h, &buf, v, {sort_keys = true}) or_return
	return text_value(h, string(buf[:]))
}
