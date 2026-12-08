package query_test

import "core:math"
import "core:testing"
import "stury:lib/query"
import "stury:testkit/util"

@(test)
integers_stay_exact_past_i64 :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	a := query.int_value(100000000000)
	p, _ := query.num_mul(h, a, a)
	testing.expect_value(t, as_json(h, p), "10000000000000000000000")
	doc := read_text(t, h, "9007199254740993")
	q, _ := query.num_add(h, doc, query.int_value(0))
	query.release(h, doc)
	testing.expect_value(t, as_json(h, q), "9007199254740993")
	d, _ := query.num_div(h, p, a)
	testing.expect_value(t, as_json(h, d), "100000000000")
	testing.expect(t, d.kind == .Int)
	half, _ := query.num_div(h, query.int_value(1), query.int_value(2))
	testing.expect_value(t, as_json(h, half), "0.5")
	big_neg, _ := query.num_neg(h, query.int_value(min(i64)))
	testing.expect_value(t, as_json(h, big_neg), "9223372036854775808")
	back, _ := query.num_add(h, big_neg, query.int_value(-1))
	testing.expect(t, back.kind == .Int && back.i == max(i64))
	for v in ([]query.Value{p, q, d, big_neg}) {
		query.release(h, v)
	}
}

@(test)
integers_and_doubles_meet_by_value :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	one := query.int_value(1)
	testing.expect(t, query.numbers_equal(h, one, query.double_value(1)))
	testing.expect_value(t, query.compare_numbers(h, query.int_value(max(i64)), query.double_value(9223372036854775808.0)), -1)
	testing.expect_value(t, query.compare_numbers(h, query.double_value(0.5), one), -1)
	h1, _ := query.hash(h, one)
	h2, _ := query.hash(h, query.double_value(1))
	testing.expect_value(t, h1, h2)
	nan := query.double_value(transmute(f64)u64(0x7FF8000000000000))
	testing.expect(t, !query.numbers_equal(h, nan, nan))
	testing.expect_value(t, query.compare_numbers(h, nan, query.int_value(min(i64))), -1)
}

@(test)
documents_read_through_values :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	doc := read_text(t, h, `{"b": [1, 2.5, "xé"], "a": {"k": null}, "b": 7}`)
	defer query.release(h, doc)
	testing.expect_value(t, query.type_of(doc), query.Type.Object)
	testing.expect_value(t, query.length_of(h, doc), 2)
	b, _ := query.member(h, doc, "b")
	defer query.release(h, b)
	testing.expect_value(t, as_json(h, b), "7")
	missing, _ := query.member(h, doc, "zz")
	testing.expect_value(t, missing.kind, query.Kind.Absent)
	testing.expect_value(t, as_json(h, doc, {sort_keys = true}), `{"a":{"k":null},"b":7}`)
	arr := read_text(t, h, `[1, 2.5, "xé", "plain"]`)
	defer query.release(h, arr)
	s, _ := query.element(h, arr, -2)
	defer query.release(h, s)
	testing.expect_value(t, query.text_of(s), "xé")
	testing.expect_value(t, query.codepoint_count(query.text_of(s)), 2)
}

@(test)
built_values_change_in_place_when_held_once :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	a, _ := query.make_array(h, 0)
	for i in 0 ..< 1000 {
		testing.expect(t, query.append_owned(h, &a, query.int_value(i64(i))) == .Ok)
	}
	shared := query.retain(a)
	testing.expect(t, query.append_owned(h, &a, query.TRUE) == .Ok)
	testing.expect_value(t, query.length_of(h, shared), 1000)
	testing.expect_value(t, query.length_of(h, a), 1001)
	query.release(h, shared)
	o, _ := query.make_object(h, 0)
	for i in 0 ..< 40 {
		k, _ := query.text_value(h, string([]u8{'k', u8('a' + i % 26), u8('0' + i / 26)}))
		testing.expect(t, query.object_put(h, &o, k, query.int_value(i64(i))) == .Ok)
	}
	v, _ := query.member(h, o, "kz0")
	testing.expect_value(t, v.i, 25)
	testing.expect(t, query.object_delete(h, &o, "kz0") == .Ok)
	testing.expect(t, !query.has_member(h, o, "kz0"))
	testing.expect_value(t, query.length_of(h, o), 39)
	acc := query.text_borrowed("")
	for _ in 0 ..< 1000 {
		testing.expect(t, query.text_append(h, &acc, "abc") == .Ok)
	}
	testing.expect_value(t, len(query.text_of(acc)), 3000)
	query.release(h, acc)
	query.release(h, o)
	query.release(h, a)
}

@(test)
order_is_by_type_then_value :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	vals := read_text(t, h, `[{"b":1}, {"a":2}, [1,2], [1], "b", "a", 3, 1.5, true, false, null]`)
	defer query.release(h, vals)
	built, _ := query.built(h, vals)
	defer query.release(h, built)
	items := query.items_of(built)
	testing.expect(t, query.sort_values(h, items) == .Ok)
	testing.expect_value(t, as_json(h, built), `[null,false,true,1.5,3,"a","b",[1],[1,2],{"a":2},{"b":1}]`)
	l, r := read_text(t, h, `{"a":[1,{"b":2.0}],"c":"x"}`), read_text(t, h, `{"c":"x","a":[1,{"b":2}]}`)
	same, _ := query.equal(h, l, r)
	testing.expect(t, same)
	query.release(h, l)
	query.release(h, r)
}

// A sort reads objects inside objects into forms to a few levels and compares past them as `compare` does: every pair
// of the sorted list is in `compare`'s order, and objects equal by `equal` sort next to each other.
@(test)
objects_in_objects_sort_as_compare_orders_them :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	vals := read_text(
		t,
		h,
		`[{"a":{"y":2,"x":1}},{"a":{"x":1,"y":1}},{"a":{"x":1}},{"a":{"x":{"p":{"q":{"r":{"s":2}}}}}},{"a":{"x":{"p":{"q":{"r":{"s":1}}}}}},` +
		`{"a":{"x":{"p":{"q":{"r":{"s":1,"t":0}}}}}},{"a":[{"x":1}]},{"a":1},{"a":{"y":1,"x":1}},{"b":{"x":1}},{"a":{"x":{"p":[1]}}},{"a":{"x":{"p":{}}}}]`,
	)
	defer query.release(h, vals)
	sorted, s := query.sort_by(h, vals)
	testing.expect(t, s == .Ok)
	defer query.release(h, sorted)
	items := query.items_of(sorted)
	for i in 0 ..< len(items) {
		for j in i + 1 ..< len(items) {
			r, _ := query.compare(h, items[i], items[j])
			testing.expectf(t, r <= 0, "%s sorts before %s", as_json(h, items[i]), as_json(h, items[j]))
		}
	}
	testing.expect_value(
		t,
		as_json(h, sorted),
		`[{"a":1},{"a":[{"x":1}]},{"a":{"x":1}},{"a":{"x":{"p":[1]}}},{"a":{"x":{"p":{}}}},{"a":{"x":{"p":{"q":{"r":{"s":1}}}}}},` +
		`{"a":{"x":{"p":{"q":{"r":{"s":2}}}}}},{"a":{"x":{"p":{"q":{"r":{"s":1,"t":0}}}}}},{"a":{"x":1,"y":1}},{"a":{"y":1,"x":1}},{"a":{"y":2,"x":1}},{"b":{"x":1}}]`,
	)
	l, _ := query.built(h, items[8])
	r, _ := query.built(h, items[9])
	same, _ := query.equal(h, l, r)
	testing.expect(t, same)
	other, _ := query.equal(h, l, items[10])
	testing.expect(t, !other)
	query.release(h, l)
	query.release(h, r)
}

@(test)
objects_order_by_keys_then_values :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	vals := read_text(t, h, `[{"b":1,"a":2},{"a":1,"b":9},{"a":1},{"c":0},{},{"a":1,"b":2},{"a":"s","b":1.5},{"a":[{"z":1}]},{"a":[{"z":0}]},[{"a":1}],[{"a":0}]]`)
	defer query.release(h, vals)
	sorted, s := query.sort_by(h, vals)
	testing.expect(t, s == .Ok)
	defer query.release(h, sorted)
	testing.expect_value(
		t,
		as_json(h, sorted),
		`[[{"a":0}],[{"a":1}],{},{"a":1},{"a":[{"z":0}]},{"a":[{"z":1}]},{"a":1,"b":2},{"a":1,"b":9},{"b":1,"a":2},{"a":"s","b":1.5},{"c":0}]`,
	)
	first, _ := query.runs_by(h, vals, query.ABSENT, .First)
	defer query.release(h, first)
	testing.expect_value(t, query.length_of(h, first), 11)
	least, _ := query.extreme_by(h, vals, query.ABSENT, false)
	defer query.release(h, least)
	testing.expect_value(t, as_json(h, least), `[{"a":0}]`)
	dups := read_text(t, h, `[{"a":1,"b":2},{"b":2,"a":1},{"a":1}]`)
	defer query.release(h, dups)
	groups, _ := query.runs_by(h, dups, query.ABSENT, .Group)
	defer query.release(h, groups)
	testing.expect_value(t, as_json(h, groups), `[[{"a":1}],[{"a":1,"b":2},{"b":2,"a":1}]]`)
}

@(test)
deep_copies_read_no_document :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	text := `{"a":[1,2.5,{"b":"x\n"},[]],"c":{"d":null,"e":12345678901234567890,"f":"plain"},"g":true}`
	doc := read_text(t, h, text)
	flat, s := query.built_deep(h, doc)
	testing.expect(t, s == .Ok)
	query.release(h, doc)
	testing.expect_value(t, as_json(h, flat), text)
	defer query.release(h, flat)
	scalar := query.built_deep(h, query.int_value(3)) or_else query.NULL
	testing.expect_value(t, as_json(h, scalar), "3")
}

// A custom `query.Collation` (e.g. SQL NULLS LAST) orders values consistently across `compare`, `sort_values`,
// `sort_by`, and `extreme_by`.
@(test)
custom_collation_orders_nulls_last :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	SQL_ORDER :: query.Collation {
		rank = {.False = 0, .True = 1, .Number = 2, .String = 3, .Bytes = 4, .Array = 5, .Object = 6, .Null = 7, .Absent = 7},
	}

	c_null, _ := query.compare(h, query.int_value(9), query.NULL, SQL_ORDER)
	testing.expect(t, c_null < 0)
	c_abs, _ := query.compare(h, query.NULL, query.ABSENT, SQL_ORDER)
	testing.expect_value(t, c_abs, 0)

	vals := read_text(t, h, `[null, {"a":1}, [2], "z", 1, true, false, null]`)
	defer query.release(h, vals)

	sorted, st := query.sort_by(h, vals, query.ABSENT, SQL_ORDER)
	testing.expect_value(t, st, query.Status.Ok)
	defer query.release(h, sorted)
	testing.expect_value(t, as_json(h, sorted), `[false,true,1,"z",[2],{"a":1},null,null]`)

	desc_arr, _ := query.built(h, vals)
	defer query.release(h, desc_arr)
	testing.expect_value(t, query.sort_values(h, query.items_of(desc_arr), nil, SQL_ORDER, true), query.Status.Ok)
	testing.expect_value(t, as_json(h, desc_arr), `[null,null,{"a":1},[2],"z",1,true,false]`)

	lo, _ := query.extreme_by(h, vals, query.ABSENT, false, SQL_ORDER)
	hi, _ := query.extreme_by(h, vals, query.ABSENT, true, SQL_ORDER)
	defer query.release(h, lo)
	defer query.release(h, hi)
	testing.expect_value(t, as_json(h, lo), "false")
	testing.expect_value(t, as_json(h, hi), "null")
}

@(test)
runs_pick_the_first_of_equal_keys :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	rows := read_text(t, h, `[{"k":1,"v":"a"},{"k":2,"v":"b"},{"k":1,"v":"c"},{"k":2,"v":"d"},{"k":3,"v":"e"}]`)
	defer query.release(h, rows)
	keys := read_text(t, h, `[1,2,1,2,3]`)
	defer query.release(h, keys)
	first, fs := query.runs_by(h, rows, keys, .First)
	testing.expect_value(t, fs, query.Status.Ok)
	defer query.release(h, first)
	testing.expect_value(t, as_json(h, first), `[{"k":1,"v":"a"},{"k":2,"v":"b"},{"k":3,"v":"e"}]`)
}

@(test)
integer_arithmetic_overflows_into_big_and_refuses_zero :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	hi, lo := query.int_value(max(i64)), query.int_value(min(i64))
	one := query.int_value(1)

	sum, s1 := query.num_add(h, hi, one)
	testing.expect_value(t, s1, query.Status.Ok)
	testing.expect_value(t, as_json(h, sum), "9223372036854775808")
	diff, s2 := query.num_sub(h, lo, one)
	testing.expect_value(t, s2, query.Status.Ok)
	testing.expect_value(t, as_json(h, diff), "-9223372036854775809")
	back, s3 := query.num_sub(h, sum, one)
	testing.expect_value(t, s3, query.Status.Ok)
	testing.expect(t, back.kind == .Int && back.i == max(i64))
	for v in ([]query.Value{sum, diff}) {
		query.release(h, v)
	}

	_, zs := query.num_div(h, one, query.int_value(0))
	testing.expect_value(t, zs, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Zero_Divisor)
	query.clear_error(h)
	_, fs := query.num_div(h, query.double_value(1.5), query.double_value(0))
	testing.expect_value(t, fs, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Zero_Divisor)
	query.clear_error(h)
	_, rs := query.num_rem(h, one, query.int_value(0), true)
	testing.expect_value(t, rs, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Zero_Divisor)
	query.clear_error(h)
}

@(test)
big_integers_hash_and_order_by_value :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	a := read_text(t, h, `123456789012345678901234567890`)
	b := read_text(t, h, `123456789012345678901234567890`)
	neg := read_text(t, h, `-123456789012345678901234567890`)
	defer query.release(h, a)
	defer query.release(h, b)
	defer query.release(h, neg)
	ha, _ := query.hash(h, a)
	hb, _ := query.hash(h, b)
	testing.expect_value(t, ha, hb)
	same, _ := query.equal(h, a, b)
	testing.expect(t, same)
	c, _ := query.compare(h, a, neg)
	testing.expect_value(t, c, 1)
	c, _ = query.compare(h, neg, query.int_value(min(i64)))
	testing.expect_value(t, c, -1)
	c, _ = query.compare(h, a, query.int_value(max(i64)))
	testing.expect_value(t, c, 1)

	zero, negzero := query.int_value(0), query.double_value(math.copy_sign(f64(0), -1))
	testing.expect(t, query.numbers_equal(h, zero, negzero))
	h0, _ := query.hash(h, zero)
	hn, _ := query.hash(h, negzero)
	testing.expect_value(t, h0, hn)
}

@(test)
container_edges_replace_refuse_and_stay_bounded :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	o, _ := query.make_object(h, 0)
	defer query.release(h, o)
	for k, i in ([]string{"a", "b", "c"}) {
		key, _ := query.text_value(h, k)
		testing.expect_value(t, query.object_put(h, &o, key, query.int_value(i64(i))), query.Status.Ok)
	}
	again, _ := query.text_value(h, "b")
	testing.expect_value(t, query.object_put(h, &o, again, query.int_value(9)), query.Status.Ok)
	testing.expect_value(t, as_json(h, o), `{"a":0,"b":9,"c":2}`)

	arr := read_text(t, h, `[1,2,3]`)
	defer query.release(h, arr)
	for i in ([]int{3, 4, -4, -100}) {
		e, s := query.element(h, arr, i)
		testing.expect_value(t, s, query.Status.Ok)
		testing.expect_value(t, e.kind, query.Kind.Absent)
	}
	first, _ := query.element(h, arr, -3)
	defer query.release(h, first)
	testing.expect_value(t, as_json(h, first), "1")

	none := read_text(t, h, `[]`)
	defer query.release(h, none)
	for greatest in ([]bool{false, true}) {
		e, s := query.extreme_by(h, none, query.ABSENT, greatest)
		testing.expect_value(t, s, query.Status.Ok)
		testing.expect_value(t, e.kind, query.Kind.Null)
	}

	deep := read_text(t, h, `[[[[[[1]]]]]]`)
	defer query.release(h, deep)
	h.depth = 3
	_, ds := query.built_deep(h, deep)
	testing.expect_value(t, ds, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Depth)
	query.clear_error(h)
}
