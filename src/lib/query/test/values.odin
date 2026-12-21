package query_test

import "core:math"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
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
	hi, lo := query.int_value(max(i64)), query.int_value(min(i64))
	one := query.int_value(1)
	sum, _ := query.num_add(h, hi, one)
	diff, _ := query.num_sub(h, lo, one)
	testing.expect_value(t, as_json(h, sum), "9223372036854775808")
	testing.expect_value(t, as_json(h, diff), "-9223372036854775809")
	for v in ([]query.Value{p, q, d, big_neg, sum, diff}) {
		query.release(h, v)
	}
	for tc in ([?]struct { a, b: query.Value, rem: bool }{
		{one, query.int_value(0), false}, {query.double_value(1.5), query.double_value(0), false}, {one, query.int_value(0), true},
	}) {
		st: query.Status
		if tc.rem {
			_, st = query.num_rem(h, tc.a, tc.b, true)
		} else {
			_, st = query.num_div(h, tc.a, tc.b)
		}
		testing.expect_value(t, st, query.Status.Error)
		testing.expect_value(t, h.err.kind, query.Error_Kind.Zero_Divisor)
		query.clear_error(h)
	}
	for tc in ([?]struct { a, b: string, want: f64 }{{"5.0", "2", 1.0}, {"-5.0", "2", -1.0}, {"1e300", "3", math.mod(f64(1e300), f64(3))}, {"9007199254740993", "2.0", 0.0}}) {
		va, vb := read_text(t, h, tc.a), read_text(t, h, tc.b)
		defer query.release(h, va)
		defer query.release(h, vb)
		r, st := query.num_rem(h, va, vb, truncate = false)
		testing.expect_value(t, st, query.Status.Ok)
		testing.expect(t, r.kind == .Double && r.f == tc.want)
		query.release(h, r)
	}
	_, fzs := query.num_rem(h, query.double_value(1.5), query.int_value(0), truncate = false)
	testing.expect_value(t, fzs, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Zero_Divisor)
	query.clear_error(h)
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
	testing.expect(t, query.compare_numbers(h, query.text_borrowed("x"), one) != 0)
	str_node := read_text(t, h, `"abc"`)
	defer query.release(h, str_node)
	nv, nst := query.number_of(h, str_node)
	testing.expect(t, nst == .Ok && nv.kind == .Null && !query.is_integer(str_node))
	for bad in ([]string{"0h3ff00000_00000000", "0x1.8p+1", "nan(1)"}) {
		_, ok, ps := query.parse_number(h, bad, true)
		testing.expect(t, ps == .Ok && !ok)
	}
	v7, ok7, ps7 := query.parse_number(h, "007", true)
	testing.expect(t, ps7 == .Ok && ok7 && v7.kind == .Int && v7.i == 7)
	// Exact single-rounding 1024+ bit big_div_f64: (2^1030 + 1) / 2^1030 rounds to 1.0, (2^1030 + 2^978) / 2^1030 > 1.0.
	bx_s := strings.concatenate({"1", strings.repeat("0", 310, context.temp_allocator)}, context.temp_allocator)
	bx_n, bx_o, _ := query.parse_number(h, bx_s, false)
	defer query.release(h, bx_n)
	bd, bds := query.num_div(h, bx_n, bx_n)
	testing.expect(t, bx_o && bds == .Ok && bd.kind == .Int && bd.i == 1)
	// (2 * 10^310 + 1) / (10^310 + 1) stays exact under single rounding.
	num_s := strings.concatenate({"2", strings.repeat("0", 309, context.temp_allocator), "1"}, context.temp_allocator)
	den_s := strings.concatenate({"1", strings.repeat("0", 309, context.temp_allocator), "1"}, context.temp_allocator)
	bn, _, _ := query.parse_number(h, num_s, false)
	dn, _, _ := query.parse_number(h, den_s, false)
	defer query.release(h, bn)
	defer query.release(h, dn)
	bq, bqs := query.num_div(h, bn, dn)
	testing.expect(t, bqs == .Ok && bq.kind == .Double && bq.f == 2.0)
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
	o_del, ds := query.del_one(h, o, query.text_borrowed("kz0"))
	testing.expect_value(t, ds, query.Status.Ok)
	o = o_del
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
	// G204-F01: nested container crossing SMALL_ENTRIES inside fast object path must keep slot table valid.
	nested := read_text(t, h, `{"k0":0,"k1":1,"k2":2,"k3":3,"k4":4,"k5":5,"k6":6,"k7":7,"k8":{"n":1},"k9":9,"k10":10}`)
	defer query.release(h, nested)
	nf, ns := query.built_deep(h, nested)
	testing.expect_value(t, ns, query.Status.Ok)
	defer query.release(h, nf)
	k9, _ := query.member(h, nf, "k9")
	k10, _ := query.member(h, nf, "k10")
	testing.expect(t, query.has_member(h, nf, "k9") && k9.i == 9 && query.has_member(h, nf, "k10") && k10.i == 10)
	// C2: fast object path must use tape.span_bytes on .Held documents.
	hnodes := []tape.Node{{n = 3, kind = .Object, spelling = 1}, {lo = 1000, n = 1, kind = .String, role = .Key}, {lo = 1004, n = 1, kind = .String}}
	hspans := []tape.Held_Span{{1000, 0}, {1004, 1}}
	hext := tape.Doc_Ext{held = hspans}
	hdoc := tape.Document{src = transmute([]u8)string("kv"), nodes = hnodes, ext = &hext, flags = {.Held}}
	hv, hvs := query.document_value(h, hdoc, false)
	testing.expect_value(t, hvs, query.Status.Ok)
	defer query.release(h, hv)
	hf, hfs := query.built_deep(h, hv)
	testing.expect_value(t, hfs, query.Status.Ok)
	defer query.release(h, hf)
	testing.expect_value(t, as_json(h, hf), `{"k":"v"}`)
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

@(test)
node_integer_arithmetic_stays_an_integer_until_it_overflows :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	a := read_text(t, h, "300")
	defer query.release(h, a)
	b := read_text(t, h, "4000000000")
	defer query.release(h, b)
	before := x.track.total_allocation_count
	for op in ([]proc(h: ^query.Heap, a, b: query.Value) -> (query.Value, query.Status){query.num_add, query.num_sub, query.num_mul}) {
		v, s := op(h, a, b)
		testing.expect_value(t, s, query.Status.Ok)
		testing.expect_value(t, v.kind, query.Kind.Int)
	}
	neg, ns := query.num_neg(h, a)
	testing.expect_value(t, ns, query.Status.Ok)
	testing.expect_value(t, neg.i, -300)
	testing.expect_value(t, x.track.total_allocation_count, before)

	huge := read_text(t, h, "9000000000000000000")
	defer query.release(h, huge)
	over, os := query.num_mul(h, huge, huge)
	testing.expect_value(t, os, query.Status.Ok)
	defer query.release(h, over)
	testing.expect_value(t, over.kind, query.Kind.Big)
}

@(test)
a_long_binary_number_reads_without_the_context_allocator :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	text := strings.concatenate({"1", strings.repeat("0", 599, context.temp_allocator)}, context.temp_allocator)
	v := read_text(t, h, text, &MOCK_BINARY)
	defer query.release(h, v)
	context.allocator = util.refusing_allocator()
	testing.expect_value(t, query.as_f64(v), math.inf_f64(1))
	testing.expect(t, query.is_integer(v))
}

@(test)
exact_big_int_compare_hash_and_divide :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// .Node integers past i64 compare and hash distinctly and match .Big.
	a_node := read_text(t, h, "100000000000000000000")
	defer query.release(h, a_node)
	b_node := read_text(t, h, "100000000000000000001")
	defer query.release(h, b_node)
	testing.expect(t, query.compare_numbers(h, a_node, b_node) < 0)
	testing.expect(t, !query.numbers_equal(h, a_node, b_node))

	a_big, sa := query.num_add(h, a_node, query.int_value(0))
	testing.expect_value(t, sa, query.Status.Ok)
	defer query.release(h, a_big)
	testing.expect(t, query.numbers_equal(h, a_node, a_big))
	ha, hsa := query.hash(h, a_node)
	hb, hsb := query.hash(h, a_big)
	testing.expect_value(t, hsa, query.Status.Ok)
	testing.expect_value(t, hsb, query.Status.Ok)
	testing.expect_value(t, ha, hb)

	// Exact integer Big(2^64) == Double(2^64) MUST have identical hashes.
	two64_node := read_text(t, h, "18446744073709551616")
	defer query.release(h, two64_node)
	two64_big, s64 := query.num_add(h, two64_node, query.int_value(0))
	testing.expect_value(t, s64, query.Status.Ok)
	defer query.release(h, two64_big)
	two64_dbl := query.double_value(18446744073709551616.0)
	testing.expect(t, query.numbers_equal(h, two64_big, two64_dbl))
	h_big, _ := query.hash(h, two64_big)
	h_dbl, _ := query.hash(h, two64_dbl)
	h_nod, _ := query.hash(h, two64_node)
	testing.expect_value(t, h_big, h_dbl)
	testing.expect_value(t, h_big, h_nod)

	// +/-Inf vs +/-10^310.
	huge_zeros := strings.repeat("0", 310, context.temp_allocator)
	huge_str := strings.concatenate({"1", huge_zeros}, context.temp_allocator)
	huge_node := read_text(t, h, huge_str)
	defer query.release(h, huge_node)
	huge_big, sh := query.num_add(h, huge_node, query.int_value(0))
	testing.expect_value(t, sh, query.Status.Ok)
	defer query.release(h, huge_big)
	pos_inf := query.double_value(math.inf_f64(1))
	neg_inf := query.double_value(math.inf_f64(-1))
	testing.expect(t, query.compare_numbers(h, pos_inf, huge_big) > 0)
	testing.expect(t, query.compare_numbers(h, huge_big, pos_inf) < 0)
	testing.expect(t, query.compare_numbers(h, neg_inf, huge_big) < 0)
	testing.expect(t, query.compare_numbers(h, pos_inf, huge_node) > 0)

	// Big division when both operands exceed f64 max (10^400 / 10^399 == 10.0, not NaN).
	d400_str := strings.concatenate({"1", strings.repeat("0", 400, context.temp_allocator)}, context.temp_allocator)
	d399_str := strings.concatenate({"1", strings.repeat("0", 399, context.temp_allocator)}, context.temp_allocator)
	d400_node := read_text(t, h, d400_str)
	defer query.release(h, d400_node)
	d399_node := read_text(t, h, d399_str)
	defer query.release(h, d399_node)
	q, sq := query.num_div(h, d400_node, d399_node)
	testing.expect_value(t, sq, query.Status.Ok)
	defer query.release(h, q)
	testing.expect(t, !math.is_nan(query.as_f64(q)))
	testing.expect(t, abs(query.as_f64(q) - 10.0) < 1e-12)
}

@(test)
binary_negative_ints_and_bignum_query_and_json :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	root := read_text(t, h, `[-17, -24, -49, 18446744073709551616, 18446744073709551617]`, &MOCK_BINARY)
	defer query.release(h, root)

	out := make([dynamic]u8, h.allocator)
	defer delete(out)
	testing.expect_value(t, query.write_json(h, &out, root), query.Status.Ok)
	testing.expect_value(t, string(out[:]), "[-17,-24,-49,18446744073709551616,18446744073709551617]")

	for idx in 3 ..= 4 {
		big_elem, es := query.element(h, root, idx)
		testing.expect_value(t, es, query.Status.Ok)
		defer query.release(h, big_elem)
		testing.expect(t, query.is_integer(big_elem))
		testing.expect(t, abs(query.as_f64(big_elem) - 18446744073709551616.0) == 0)
		num, ns := query.number_of(h, big_elem)
		testing.expect_value(t, ns, query.Status.Ok)
		defer query.release(h, num)
		testing.expect_value(t, num.kind, query.Kind.Big)
	}
}

@(test)
hash_of_arrays_nested_past_the_depth_limit_is_a_depth_error :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	h.depth = 20
	deep := query.int_value(1)
	for _ in 0 ..< 100 {
		a, s := query.make_array(h, 1)
		testing.expect_value(t, s, query.Status.Ok)
		testing.expect_value(t, query.append_owned(h, &a, deep), query.Status.Ok)
		deep = a
	}
	defer query.release(h, deep)
	_, hs := query.hash(h, deep)
	testing.expect_value(t, hs, query.Status.Error)
	e := query.take_error(h)
	testing.expect_value(t, e.kind, query.Error_Kind.Depth)
	query.destroy_error(h, &e)
}

// A compare or equal reports only a failure of its own call, not a memory error an earlier call left on the heap.
@(test)
a_compare_after_an_earlier_memory_failure_succeeds :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	_ = query.fail(h, .Memory, .Sort)
	r, s := query.compare(h, query.int_value(1), query.int_value(2))
	testing.expect_value(t, s, query.Status.Ok)
	testing.expect_value(t, r, -1)
	same, es := query.equal(h, query.int_value(1), query.int_value(1))
	testing.expect_value(t, es, query.Status.Ok)
	testing.expect(t, same)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)
}

@(test)
compare_and_write_json_budget_and_bounds :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Build a 12-level nested array so Small_Stack (N=8) in equal and stack in compare / write_json allocate via heap_allocator(h).
	make_nested :: proc(t: ^testing.T, h: ^query.Heap, depth: int) -> query.Value {
		v := query.int_value(1)
		for _ in 0 ..< depth {
			a, s := query.make_array(h, 1)
			testing.expect_value(t, s, query.Status.Ok)
			testing.expect_value(t, query.append_owned(h, &a, v), query.Status.Ok)
			v = a
		}
		return v
	}
	a := make_nested(t, h, 12)
	defer query.release(h, a)
	b := make_nested(t, h, 12)
	defer query.release(h, b)

	// Tight budget forces Small_Stack spill / Compare_Frame stack / Write_Frame stack to fail with .Memory.
	h.limit = h.used + 16
	_, cs := query.compare(h, a, b)
	testing.expect_value(t, cs, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)

	_, es := query.equal(h, a, b)
	testing.expect_value(t, es, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)

	buf := make([dynamic]u8, context.allocator)
	defer delete(buf)
	ws := query.write_json(h, &buf, a)
	testing.expect_value(t, ws, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Memory)
	query.clear_error(h)
	h.limit = 0

	// C1: compare_walk must release f.a's element when reading f.b's escaped element hits OOM.
	ea, _ := query.make_array(h, 1)
	defer query.release(h, ea)
	es_str, _ := query.text_value(h, "a\nb")
	_ = query.append_owned(h, &ea, es_str)
	eb := read_text(t, h, `["a\nc_pad_to_exceed_any_cached_small_string_block_size_1234567890_1234567890_1234567890_1234567890_1234567890"]`)
	defer query.release(h, eb)
	h.limit = h.used
	_, ecs := query.compare(h, ea, eb)
	testing.expect(t, ecs == .Error && h.err.kind == .Memory)
	query.clear_error(h)
	h.limit = 0
}

@(test)
equal_on_identical_container_with_nan_is_false :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	nan := query.double_value(math.nan_f64())

	// Flat array containing NaN: x == x must be false, while non-NaN x == x stays true.
	arr_nan, s1 := query.make_array(h, 2)
	testing.expect_value(t, s1, query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &arr_nan, query.int_value(1)), query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &arr_nan, nan), query.Status.Ok)
	defer query.release(h, arr_nan)
	eq_arr, es1 := query.equal(h, arr_nan, arr_nan)
	testing.expect(t, es1 == .Ok && !eq_arr)

	arr_ok, s2 := query.make_array(h, 2)
	testing.expect_value(t, s2, query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &arr_ok, query.int_value(1)), query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &arr_ok, query.double_value(2.5)), query.Status.Ok)
	defer query.release(h, arr_ok)
	eq_arr_ok, es2 := query.equal(h, arr_ok, arr_ok)
	testing.expect(t, es2 == .Ok && eq_arr_ok)

	// Flat object containing NaN: x == x must be false.
	obj_nan, s3 := query.make_object(h, 1)
	testing.expect_value(t, s3, query.Status.Ok)
	testing.expect_value(t, query.object_put(h, &obj_nan, query.text_borrowed("a"), nan), query.Status.Ok)
	defer query.release(h, obj_nan)
	eq_obj, es3 := query.equal(h, obj_nan, obj_nan)
	testing.expect(t, es3 == .Ok && !eq_obj)

	// Nested containers holding NaN (array-in-array, array-in-object): x == x must be false.
	nested_arr, s4 := query.make_array(h, 1)
	testing.expect_value(t, s4, query.Status.Ok)
	testing.expect_value(t, query.append_owned(h, &nested_arr, query.retain(arr_nan)), query.Status.Ok)
	defer query.release(h, nested_arr)
	eq_nested_arr, es4 := query.equal(h, nested_arr, nested_arr)
	testing.expect(t, es4 == .Ok && !eq_nested_arr)

	nested_obj, s5 := query.make_object(h, 1)
	testing.expect_value(t, s5, query.Status.Ok)
	testing.expect_value(t, query.object_put(h, &nested_obj, query.text_borrowed("k"), query.retain(arr_nan)), query.Status.Ok)
	defer query.release(h, nested_obj)
	eq_nested_obj, es5 := query.equal(h, nested_obj, nested_obj)
	testing.expect(t, es5 == .Ok && !eq_nested_obj)

	// Overlay holding a NaN mutation: x == x must be false.
	doc, berr := build_text(`{"a":1}`, allocator = h.allocator)
	testing.expect(t, berr == nil)
	ov, _, ovs := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, ovs, query.Status.Ok)
	p_arr, ps := query.make_array(h, 1)
	testing.expect_value(t, ps, query.Status.Ok)
	defer query.release(h, p_arr)
	testing.expect_value(t, query.append_owned(h, &p_arr, query.text_borrowed("a")), query.Status.Ok)
	ov2, ss := query.set_path(h, ov, p_arr, nan)
	testing.expect_value(t, ss, query.Status.Ok)
	defer query.release(h, ov2)
	eq_ov, es6 := query.equal(h, ov2, ov2)
	testing.expect(t, es6 == .Ok && !eq_ov)
}
