package query_test

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/yaml"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit/mock"
import "stury:testkit/util"

@(test)
temporal_keys_compare_across_offsets_and_nanoseconds :: proc(t: ^testing.T) {
	util.deadline(t)
	z, zok := query.parse_temporal_key("2026-01-01T00:00:00Z", .Datetime)
	off, ook := query.parse_temporal_key("2026-01-01T01:00:00+01:00", .Datetime)
	neg, nok := query.parse_temporal_key("2025-12-31T19:00:00-05:00", .Datetime)
	testing.expect(t, zok && ook && nok)
	testing.expect_value(t, z.kind, tape.Date_Kind.Datetime)
	testing.expect_value(t, z.nsec, u32(0))

	cmp, cok := query.temporal_compare(z, off)
	testing.expect(t, cok && cmp == 0)
	cmp, cok = query.temporal_compare(neg, z)
	testing.expect(t, cok && cmp == 0)

	ns1, ns1ok := query.parse_temporal_key("2026-01-01T00:00:00.000000001Z", .Datetime)
	ns2, ns2ok := query.parse_temporal_key("2026-01-01T00:00:00.000000002Z", .Datetime)
	ns1_off, ns1offok := query.parse_temporal_key("2026-01-01T01:00:00.000000001+01:00", .Datetime)
	testing.expect(t, ns1ok && ns2ok && ns1offok)
	testing.expect_value(t, ns1.nsec, u32(1))
	testing.expect_value(t, ns2.nsec, u32(2))
	cmp, cok = query.temporal_compare(ns1, ns2)
	testing.expect(t, cok && cmp == -1)
	cmp, cok = query.temporal_compare(ns2, ns1)
	testing.expect(t, cok && cmp == 1)
	cmp, cok = query.temporal_compare(ns1, ns1_off)
	testing.expect(t, cok && cmp == 0)

	half, halfok := query.parse_temporal_key("2026-01-01T00:00:00.5Z", .Datetime)
	padded, paddedok := query.parse_temporal_key("2026-01-01T00:00:00.500000000Z", .Datetime)
	testing.expect(t, halfok && paddedok)
	testing.expect_value(t, half.nsec, u32(500_000_000))
	cmp, cok = query.temporal_compare(half, padded)
	testing.expect(t, cok && cmp == 0)
}

@(test)
temporal_keys_keep_local_kinds_and_reject_cross_kind :: proc(t: ^testing.T) {
	util.deadline(t)
	ldt, ldtok := query.parse_temporal_key("1970-01-01T00:00:01.25", .Local_Datetime)
	testing.expect(t, ldtok)
	testing.expect_value(t, ldt.kind, tape.Date_Kind.Local_Datetime)
	testing.expect_value(t, ldt.sec, i64(1))
	testing.expect_value(t, ldt.nsec, u32(250_000_000))

	ld, ldok := query.parse_temporal_key("1970-01-01", .Local_Date)
	testing.expect(t, ldok)
	testing.expect_value(t, ld.kind, tape.Date_Kind.Local_Date)
	testing.expect_value(t, ld.sec, i64(0))
	testing.expect_value(t, ld.nsec, u32(0))

	lt, ltok := query.parse_temporal_key("01:02:03.5", .Local_Time)
	testing.expect(t, ltok)
	testing.expect_value(t, lt.kind, tape.Date_Kind.Local_Time)
	testing.expect_value(t, lt.sec, i64(3723))
	testing.expect_value(t, lt.nsec, u32(500_000_000))

	_, cok := query.temporal_compare(ld, ldt)
	testing.expect(t, !cok)
	_, cok = query.temporal_compare(ldt, lt)
	testing.expect(t, !cok)

	bad := [?]struct {
		s:  string,
		dk: tape.Date_Kind,
	}{
		{"2026-01-01", .Datetime},
		{"2026-01-01T00:00:00", .Datetime},
		{"2026-01-01T00:00:00Z", .Local_Datetime},
		{"2026-01-01T00:00:00+01:00", .Local_Datetime},
		{"2026-02-29", .Local_Date},
		{"12:0", .Local_Time},
		{"12:60", .Local_Time},
		{"25:00:00", .Local_Time},
		{"12:00:00.", .Local_Time},
		{"2026-01-01", .None},
	}
	for c in bad {
		_, ok := query.parse_temporal_key(c.s, c.dk)
		testing.expectf(t, !ok, "%q as %v should be rejected", c.s, c.dk)
	}
}

@(test)
fact_write_any_wraps_synthetic_values_and_keeps_them_synthetic :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	testing.expect(t, query.value_is_synthetic(query.int_value(8080)))
	built, bs := query.make_object(h, 1)
	testing.expect_value(t, bs, query.Status.Ok)
	testing.expect(t, query.value_is_synthetic(built))
	key, ks := query.text_value(h, "a")
	testing.expect_value(t, ks, query.Status.Ok)
	testing.expect_value(t, query.object_put(h, &built, key, query.int_value(1)), query.Status.Ok)
	testing.expect(t, query.value_is_synthetic(built))

	// `set_path` with a fact step still refuses a constructed value.
	fk, _ := query.fact_key(h, .Tag)
	fp, _ := query.make_array(h, 1)
	defer query.release(h, fp)
	testing.expect_value(t, query.append_owned(h, &fp, fk), query.Status.Ok)
	_, fs := query.set_path(h, built, fp, query.text_borrowed("t"))
	testing.expect_value(t, fs, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Raised)
	testing.expect_value(t, query.text_of(h.err.a), "cannot edit attribute or fact on a missing or restructured node")
	query.clear_error(h)

	// Synthetic scalar carries a fact through an overlay and remains synthetic.
	res, st := query.fact_write_any(h, query.int_value(8080), .Comment, "", false, query.text_borrowed("port"))
	testing.expect_value(t, st, query.Status.Ok)
	defer query.release(h, res)
	testing.expect(t, query.value_is_synthetic(res))
	iv, iok := query.as_i64(res)
	testing.expect(t, iok)
	testing.expect_value(t, iv, i64(8080))
	comment, cs := query.fact_read(h, res, .Comment)
	testing.expect_value(t, cs, query.Status.Ok)
	defer query.release(h, comment)
	line, les := query.element(h, comment, 0)
	testing.expect_value(t, les, query.Status.Ok)
	defer query.release(h, line)
	testing.expect_value(t, query.text_of(line), "port")

	// Synthetic object carrier keeps its semantic shape and accepts facts.
	obj, os := query.make_object(h, 0)
	testing.expect_value(t, os, query.Status.Ok)
	ores, ost := query.fact_write_any(h, obj, .Comment, "", false, query.text_borrowed("empty note"))
	testing.expect_value(t, ost, query.Status.Ok)
	defer query.release(h, ores)
	testing.expect(t, query.value_is_synthetic(ores))
	testing.expect_value(t, query.type_of(ores), query.Type.Object)
	testing.expect_value(t, query.length_of(h, ores), 0)
	oc, ocs := query.fact_read(h, ores, .Comment)
	testing.expect_value(t, ocs, query.Status.Ok)
	defer query.release(h, oc)
	oline, olcs := query.element(h, oc, 0)
	testing.expect_value(t, olcs, query.Status.Ok)
	defer query.release(h, oline)
	testing.expect_value(t, query.text_of(oline), "empty note")

	// Document views are not synthetic; document-backed overlays are not synthetic.
	doc_v := read_text(t, h, `{"s": "a\nb", "n": 1}`)
	defer query.release(h, doc_v)
	testing.expect(t, !query.value_is_synthetic(doc_v))
	s_v, ss := query.member(h, doc_v, "s")
	testing.expect_value(t, ss, query.Status.Ok)
	defer query.release(h, s_v)
	testing.expect(t, !query.value_is_synthetic(s_v))
	n_v, ns := query.member(h, doc_v, "n")
	testing.expect_value(t, ns, query.Status.Ok)
	defer query.release(h, n_v)
	testing.expect(t, !query.value_is_synthetic(n_v))

	doc, err := build_text(`{"a": 1}`, allocator = h.allocator)
	testing.expect(t, err == nil)
	root, _, ovs := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, ovs, query.Status.Ok)
	defer query.release(h, root)
	testing.expect(t, !query.value_is_synthetic(root))
}

@(test)
same_origin_checks_document_nodes_and_overlay_handles :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	doc := read_text(t, h, `{"a": 1, "b": 2, "s": "a\nb"}`)
	defer query.release(h, doc)
	a1, _ := query.member(h, doc, "a")
	defer query.release(h, a1)
	a2, _ := query.member(h, doc, "a")
	defer query.release(h, a2)
	b, _ := query.member(h, doc, "b")
	defer query.release(h, b)
	testing.expect(t, query.same_origin(a1, a2))
	testing.expect(t, !query.same_origin(a1, b))
	testing.expect(t, !query.same_origin(a1, query.int_value(1)))

	s1, _ := query.member(h, doc, "s")
	defer query.release(h, s1)
	s2, _ := query.member(h, doc, "s")
	defer query.release(h, s2)
	testing.expect(t, query.same_origin(s1, s2))
	testing.expect(t, !query.same_origin(s1, a1))

	other := read_text(t, h, `{"a": 1}`)
	defer query.release(h, other)
	oa, _ := query.member(h, other, "a")
	defer query.release(h, oa)
	testing.expect(t, !query.same_origin(a1, oa))

	ov_doc, err := build_text(`{"x": 1}`, allocator = h.allocator)
	testing.expect(t, err == nil)
	root, _, st := query.overlay_from_doc(h, ov_doc, doc_owned = true)
	testing.expect_value(t, st, query.Status.Ok)
	defer query.release(h, root)
	alias := query.retain(root)
	testing.expect(t, query.same_origin(root, alias))
	query.release(h, alias)
	testing.expect(t, !query.same_origin(root, doc))

	synthetic, wst := query.overlay_wrap_value(h, query.int_value(1))
	testing.expect_value(t, wst, query.Status.Ok)
	defer query.release(h, synthetic)
	testing.expect(t, query.value_is_synthetic(synthetic))
	testing.expect(t, !query.same_origin(synthetic, synthetic))
}

@(test)
values_same_compares_facts_order_duplicates_and_members :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	a := read_text(t, h, `{"a": /* one */ 1, "b": [2, 3]}`)
	defer query.release(h, a)
	b := read_text(t, h, `{ "b" : [2,3], "a": /* one */ 1 }`)
	defer query.release(h, b)
	// Different member order alone is not equal.
	same, st := query.values_same(h, a, b)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, !same)

	same_doc := read_text(t, h, `{"a": /* one */ 1, "b": [2, 3]}`)
	defer query.release(h, same_doc)
	same, st = query.values_same(h, a, same_doc)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, same)

	diff_comment := read_text(t, h, `{"a": /* two */ 1, "b": [2, 3]}`)
	defer query.release(h, diff_comment)
	same, st = query.values_same(h, a, diff_comment)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, !same)

	// Fact order matters.
	order_ab := read_text(t, h, `{"a": /* one */ /* two */ 1}`)
	defer query.release(h, order_ab)
	order_ba := read_text(t, h, `{"a": /* two */ /* one */ 1}`)
	defer query.release(h, order_ba)
	same, st = query.values_same(h, order_ab, order_ba)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, !same)

	// Markup duplicate members and content order are preserved.
	m1 := read_text(t, h, `{"r": {"a": "1", "b": "x", "a": "2"}}`, &MOCK_MARKUP)
	defer query.release(h, m1)
	m2 := read_text(t, h, `{"r": {"a": "1", "b": "x", "a": "2"}}`, &MOCK_MARKUP)
	defer query.release(h, m2)
	m3 := read_text(t, h, `{"r": {"a": "2", "b": "x", "a": "1"}}`, &MOCK_MARKUP)
	defer query.release(h, m3)
	m4 := read_text(t, h, `{"r": {"a": "1", "a": "2", "b": "x"}}`, &MOCK_MARKUP)
	defer query.release(h, m4)
	same, st = query.values_same(h, m1, m2)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, same)
	same, _ = query.values_same(h, m1, m3)
	testing.expect(t, !same)
	same, _ = query.values_same(h, m1, m4)
	testing.expect(t, !same)

	// Attributes are part of equality.
	attr1 := read_text(t, h, `{"r": ~id="1" "x"}`, &MOCK_MARKUP)
	defer query.release(h, attr1)
	attr2 := read_text(t, h, `{"r": ~id="2" "x"}`, &MOCK_MARKUP)
	defer query.release(h, attr2)
	attr3 := read_text(t, h, `{"r": ~id="1" "x"}`, &MOCK_MARKUP)
	defer query.release(h, attr3)
	same, _ = query.values_same(h, attr1, attr3)
	testing.expect(t, same)
	same, _ = query.values_same(h, attr1, attr2)
	testing.expect(t, !same)

	// Built containers compare member order too.
	o1, _ := query.make_object(h, 2)
	defer query.release(h, o1)
	o2, _ := query.make_object(h, 2)
	defer query.release(h, o2)
	k1, _ := query.text_value(h, "a")
	k2, _ := query.text_value(h, "b")
	testing.expect_value(t, query.object_put(h, &o1, k1, query.int_value(1)), query.Status.Ok)
	testing.expect_value(t, query.object_put(h, &o1, k2, query.int_value(2)), query.Status.Ok)
	k3, _ := query.text_value(h, "b")
	k4, _ := query.text_value(h, "a")
	testing.expect_value(t, query.object_put(h, &o2, k3, query.int_value(2)), query.Status.Ok)
	testing.expect_value(t, query.object_put(h, &o2, k4, query.int_value(1)), query.Status.Ok)
	same, _ = query.values_same(h, o1, o1)
	testing.expect(t, same)
	same, _ = query.values_same(h, o1, o2)
	testing.expect(t, !same)

	// Overlays materialize with their facts/attributes and compare against the source document.
	ov_doc, oerr := build_text(`{"a": /* one */ 1, "b": [2, 3]}`, allocator = h.allocator)
	testing.expect(t, oerr == nil)
	ov_root, _, ovs := query.overlay_from_doc(h, ov_doc, doc_owned = true)
	testing.expect_value(t, ovs, query.Status.Ok)
	defer query.release(h, ov_root)
	same, st = query.values_same(h, ov_root, a)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, same)

	// Step budget is debited and bounds work.
	sb := query.step_budget_init(1, nil)
	same, st = query.values_same(h, a, same_doc, &sb)
	testing.expect(t, !same && st == query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Budget)
	query.clear_error(h)
}

@(test)
check_query_value_bridges_nodes_synthetic_objects_and_overlays :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Number schema accepts integers and document `.Node` views.
	b := mock.db_init()
	b.d.root = mock.db_node(&b, mock.make_node({.Number}))
	num_plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&num_plan)

	num_doc := read_text(t, h, `42`)
	res, st := query.check_query_value(h, num_doc, &num_plan)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, res.valid)
	check.result_destroy(&res)
	query.release(h, num_doc)

	res, st = query.check_query_value(h, query.int_value(7), &num_plan)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, res.valid)
	check.result_destroy(&res)

	bad_doc := read_text(t, h, `"nope"`)
	res, st = query.check_query_value(h, bad_doc, &num_plan)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, !res.valid)
	check.result_destroy(&res)
	query.release(h, bad_doc)

	// Object schema accepts document nodes, synthetic objects, and overlays.
	bo := mock.db_init()
	val_node := mock.db_node(&bo, mock.make_node({.Integer}))
	members := [1]rules.Member{{name = "a", node = val_node, required = true}}
	bo.d.root = mock.db_node(&bo, mock.db_object(&bo, {
		members    = members[:],
		additional = rules.NONE,
		keys       = rules.NONE,
	}))
	obj_plan := mock.db_compile(t, &bo)
	defer check.plan_destroy(&obj_plan)

	obj_doc := read_text(t, h, `{"a": 1}`)
	defer query.release(h, obj_doc)
	res, st = query.check_query_value(h, obj_doc, &obj_plan)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, res.valid)
	check.result_destroy(&res)

	synth, os := query.make_object(h, 1)
	testing.expect_value(t, os, query.Status.Ok)
	k, ks := query.text_value(h, "a")
	testing.expect_value(t, ks, query.Status.Ok)
	testing.expect_value(t, query.object_put(h, &synth, k, query.int_value(3)), query.Status.Ok)
	res, st = query.check_query_value(h, synth, &obj_plan)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, res.valid)
	check.result_destroy(&res)
	query.release(h, synth)

	ov_doc, oerr := build_text(`{"a": 5}`, allocator = h.allocator)
	testing.expect(t, oerr == nil)
	ov_root, _, ovs := query.overlay_from_doc(h, ov_doc, doc_owned = true)
	testing.expect_value(t, ovs, query.Status.Ok)
	defer query.release(h, ov_root)
	res, st = query.check_query_value(h, ov_root, &obj_plan)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, res.valid)
	check.result_destroy(&res)
}

@(private = "file")
expect_glob :: proc(
	t: ^testing.T,
	alloc: runtime.Allocator,
	glob: string,
	matches: []string,
	misses: []string,
	loc := #caller_location,
) {
	pat, ok := query.glob_to_regex(glob, alloc)
	if !testing.expectf(t, ok, "glob %q rejected", glob, loc = loc) {
		return
	}
	re, rerr := query.regex_compile_owned(pat, {}, alloc)
	if !testing.expectf(t, rerr.kind == .None, "glob %q -> %q failed to compile: %v", glob, pat, rerr, loc = loc) {
		return
	}
	sc, serr := regex.scratch_make(alloc)
	if !testing.expect(t, serr.kind == .None, loc = loc) {
		return
	}
	defer regex.scratch_destroy(&sc)
	sb := query.step_budget_init(0, nil)
	for m in matches {
		found, retry, st := query.regex_search_bounded(re, &sc, m, 0, nil, &sb)
		testing.expectf(t, st == .Ok && found && !retry, "glob %q should match %q (pattern %q, st=%v found=%v retry=%v)", glob, m, pat, st, found, retry, loc = loc)
	}
	for m in misses {
		found, retry, st := query.regex_search_bounded(re, &sc, m, 0, nil, &sb)
		testing.expectf(t, st == .Ok && !found && !retry, "glob %q should not match %q (pattern %q, st=%v found=%v retry=%v)", glob, m, pat, st, found, retry, loc = loc)
	}
}

@(test)
glob_to_regex_translates_and_rejects_malformed_globs :: proc(t: ^testing.T) {
	util.deadline(t)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	alloc := mem.dynamic_arena_allocator(&arena)

	pat, ok := query.glob_to_regex("*.txt", alloc)
	testing.expect(t, ok)
	testing.expect(t, strings.has_prefix(pat, `\A(?s:`))
	testing.expect(t, strings.has_suffix(pat, `)\z`))

	expect_glob(t, alloc, "*.txt", {`a.txt`, `a/b.txt`, "a\nb.txt", `.txt`}, {`a.txt.bak`, `a.txtx`})
	expect_glob(t, alloc, "file?.txt", {`file1.txt`, "file\n.txt"}, {`file.txt`, `file12.txt`})
	expect_glob(t, alloc, "[a-z]", {`a`, `m`, `z`}, {`M`, `1`, `ab`, `-`})
	expect_glob(t, alloc, "[!0-9]", {`a`, `!`, "\n"}, {`0`, `5`, `9`})
	expect_glob(t, alloc, "{foo,bar}", {`foo`, `bar`}, {`baz`, `foobar`})
	expect_glob(t, alloc, "x{a,{b,c}}y", {`xay`, `xby`, `xcy`}, {`xdy`, `xayz`, `xac`})
	expect_glob(t, alloc, `.+()^$`, {`.+()^$`}, {`abc`, `x.+()^$`})
	expect_glob(t, alloc, `x.+()^$*y`, {`x.+()^$anythingy`, `x.+()^$y`}, {`x.+()^$`})
	expect_glob(t, alloc, `\*`, {`*`}, {`abc`, `a*`})
	expect_glob(t, alloc, `\[a\]`, {`[a]`}, {`a`})
	expect_glob(t, alloc, `[a-]`, {`a`, `-`}, {`b`})
	expect_glob(t, alloc, `[]a]`, {`]`, `a`}, {`b`})

	bad := [?]string{`[`, `[abc`, `[]`, `[!]`, `[z-a]`, `{a,b`, `a}`, `{a,{b,c}`, `\`}
	for g in bad {
		_, gok := query.glob_to_regex(g, alloc)
		testing.expectf(t, !gok, "glob %q should be rejected", g)
	}
}

@(test)
glob_to_regex_rejects_excessive_brace_nesting :: proc(t: ^testing.T) {
	util.deadline(t)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	alloc := mem.dynamic_arena_allocator(&arena)

	build_nested := proc(depth: int) -> string {
		buf: [1024]u8 = ---
		at := 0
		for _ in 0 ..< depth {
			buf[at] = '{'
			at += 1
		}
		buf[at] = 'a'
		at += 1
		for _ in 0 ..< depth {
			buf[at] = '}'
			at += 1
		}
		out := make([]u8, at)
		copy(out, buf[:at])
		return string(out)
	}

	at_limit := build_nested(64)
	defer delete(transmute([]u8)at_limit)
	_, ok := query.glob_to_regex(at_limit, alloc)
	testing.expect(t, ok)

	over := build_nested(65)
	defer delete(transmute([]u8)over)
	_, over_ok := query.glob_to_regex(over, alloc)
	testing.expect(t, !over_ok)
}

@(test)
check_query_value_respects_step_budget :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	b := mock.db_init()
	b.d.root = mock.db_node(&b, mock.make_node({.Number}))
	num_plan := mock.db_compile(t, &b)
	defer check.plan_destroy(&num_plan)

	arr, as := query.make_array(h, 16)
	testing.expect_value(t, as, query.Status.Ok)
	defer query.release(h, arr)
	for i in 0 ..< 16 {
		testing.expect_value(t, query.append_owned(h, &arr, query.int_value(i64(i))), query.Status.Ok)
	}

	// A limited budget aborts the container walk before converting every element.
	sb := query.step_budget_init(4, nil)
	res, st := query.check_query_value(h, arr, &num_plan, steps = &sb)
	check.result_destroy(&res)
	testing.expect_value(t, st, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Budget)
	query.clear_error(h)

	// A live cancellation flag aborts the walk even with no step limit.
	cancel: u32 = 1
	sb_cancel := query.step_budget_init(0, &cancel)
	res, st = query.check_query_value(h, arr, &num_plan, steps = &sb_cancel)
	check.result_destroy(&res)
	testing.expect_value(t, st, query.Status.Error)
	testing.expect_value(t, h.err.kind, query.Error_Kind.Budget)
	query.clear_error(h)

	// Without a budget the conversion completes.
	res, st = query.check_query_value(h, arr, &num_plan)
	check.result_destroy(&res)
	testing.expect_value(t, st, query.Status.Ok)
}

@(test)
bounded_regex_search_separates_budget_and_cancel :: proc(t: ^testing.T) {
	util.deadline(t)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	alloc := mem.dynamic_arena_allocator(&arena)

	re, rerr := query.regex_compile_owned(`^(a|a)*\1$`, {}, alloc)
	testing.expect_value(t, rerr.kind, regex.Error_Kind.None)
	re_plain, perr := query.regex_compile_owned("a", {}, alloc)
	testing.expect_value(t, perr.kind, regex.Error_Kind.None)
	sc, serr := regex.scratch_make(alloc)
	testing.expect_value(t, serr.kind, regex.Error_Kind.None)
	defer regex.scratch_destroy(&sc)

	sb := query.step_budget_init(100, nil)
	hit, retry, st := query.regex_search_bounded(re, &sc, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab", 0, nil, &sb)
	testing.expect(t, !hit)
	testing.expect(t, !retry)
	testing.expect_value(t, st, query.Status.Error)
	rem, limited := query.step_budget_remaining(&sb)
	testing.expect(t, limited && rem == 0)

	// Cancellation is checked even with no step limit (`steps == 0`).
	cancel: u32 = 1
	sb_cancel := query.step_budget_init(0, &cancel)
	hit, retry, st = query.regex_search_bounded(re_plain, &sc, "a", 0, nil, &sb_cancel)
	testing.expect(t, !hit && !retry && st == query.Status.Error)

	zero: u32 = 0
	sb_unlimited := query.step_budget_init(0, &zero)
	hit, retry, st = query.regex_search_bounded(re_plain, &sc, "a", 0, nil, &sb_unlimited)
	testing.expect(t, hit && !retry && st == query.Status.Ok)
}

@(test)
check_query_value_decodes_overlay_escaped_strings_and_yaml_binary :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// Schema expecting exact decoded string "a\nb" (3 bytes, NOT 4-byte wire `"a\\nb"`).
	bs := mock.db_init()
	str_node := mock.make_node({.String})
	str_node.const_of = rules.Value("a\nb")
	bs.d.root = mock.db_node(&bs, str_node)
	str_plan := mock.db_compile(t, &bs)
	defer check.plan_destroy(&str_plan)

	// Overlay holding a `Base_Ref` to an escaped JSON string node plus a fact override (so it stays `.Overlay`).
	doc, derr := build_text(`{"s": "a\nb", "t": "x"}`, allocator = h.allocator)
	testing.expect(t, derr == nil)
	ov_root, ov, ovs := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, ovs, query.Status.Ok)
	defer query.release(h, ov_root)
	s_base, sp := tape.member({doc = ov.base}, tape.ROOT, "s")
	testing.expect_value(t, sp, tape.Presence.Found)
	rh, rerr := edit.ensure_root(ov)
	testing.expect_value(t, rerr, nil)
	th, serr := edit.set_member(ov, rh, "t", edit.val_base_ref(s_base))
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, edit.set_fact(ov, th, .Comment, {"copied"}), nil)

	t_val, ts := query.member(h, ov_root, "t")
	testing.expect_value(t, ts, query.Status.Ok)
	defer query.release(h, t_val)
	testing.expect_value(t, t_val.kind, query.Kind.Overlay)

	res, rst := query.check_query_value(h, t_val, &str_plan)
	testing.expect_value(t, rst, query.Status.Ok)
	testing.expect(t, res.valid)
	check.result_destroy(&res)

	// Also verify YAML `!!binary` inside an overlay `Base_Ref` decodes as `.Bytes`.
	bb := mock.db_init()
	bin_node := mock.make_node({.Bytes})
	bin_node.const_of = rules.Value(rules.Bytes(transmute([]u8)string("Hello")))
	bb.d.root = mock.db_node(&bb, bin_node)
	bin_plan := mock.db_compile(t, &bb)
	defer check.plan_destroy(&bin_plan)

	ydoc, yerr := yaml.build(transmute([]u8)string("b: !!binary SGVsbG8=\nc: 1\n"), .Yaml_1_2, {}, h.allocator)
	testing.expect_value(t, yerr, nil)
	yroot, yov, yst := query.overlay_from_doc(h, ydoc, doc_owned = true)
	testing.expect_value(t, yst, query.Status.Ok)
	defer query.release(h, yroot)
	b_base, bp := tape.member({doc = yov.base}, tape.ROOT, "b")
	testing.expect_value(t, bp, tape.Presence.Found)
	yrh, yrerr := edit.ensure_root(yov)
	testing.expect_value(t, yrerr, nil)
	ch, cerr := edit.set_member(yov, yrh, "c", edit.val_base_ref(b_base))
	testing.expect_value(t, cerr, nil)
	testing.expect_value(t, edit.set_fact(yov, ch, .Comment, {"bin"}), nil)

	c_val, cs := query.member(h, yroot, "c")
	testing.expect_value(t, cs, query.Status.Ok)
	defer query.release(h, c_val)
	testing.expect_value(t, c_val.kind, query.Kind.Overlay)

	bres, brst := query.check_query_value(h, c_val, &bin_plan)
	testing.expect_value(t, brst, query.Status.Ok)
	testing.expect(t, bres.valid)
	check.result_destroy(&bres)
}

@(test)
values_same_tainted_partial_and_materialized_overlay_fact_order :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// 1. Tainted partial document vs `{}` must fail with `.Error` and `h.tainted`, never return `(true, .Ok)`.
	demand, derr := tape.demand_of({{tape.Name("missing")}}, allocator = h.allocator)
	testing.expect_value(t, derr, nil)
	defer tape.destroy_demand(&demand)
	pdoc, perr := scan_text(`{"a": 1, "b": 2}`, &demand, allocator = h.allocator)
	testing.expect_value(t, perr, nil)
	pval, pvst := query.document_value(h, pdoc, owned = true)
	testing.expect_value(t, pvst, query.Status.Ok)
	defer query.release(h, pval)

	empty_obj, eost := query.make_object(h, 0)
	testing.expect_value(t, eost, query.Status.Ok)
	defer query.release(h, empty_obj)

	h.tainted = false
	same, st := query.values_same(h, pval, empty_obj)
	testing.expect(t, !same && st == .Error && h.tainted)
	h.tainted = false

	// 2. Materialized overlay vs base doc with spelled `.Style` + edited `.Comment` must agree
	// even though `materialize_subtree` emits `.Style` before overlay-override `.Comment`.
	yaml_src := "a: 'hello'\n"
	ydoc_base, ye1 := yaml.build(transmute([]u8)string("# note\na: 'hello'\n"), .Yaml_1_2, {}, h.allocator)
	testing.expect_value(t, ye1, nil)
	base_v, bvst := query.document_value(h, ydoc_base, owned = true)
	testing.expect_value(t, bvst, query.Status.Ok)
	defer query.release(h, base_v)

	ydoc_ov, ye2 := yaml.build(transmute([]u8)yaml_src, .Yaml_1_2, {}, h.allocator)
	testing.expect_value(t, ye2, nil)
	ov_v, ov, ovst := query.overlay_from_doc(h, ydoc_ov, doc_owned = true)
	testing.expect_value(t, ovst, query.Status.Ok)
	defer query.release(h, ov_v)

	a_node, ap := tape.member({doc = ov.base}, tape.ROOT, "a")
	testing.expect_value(t, ap, tape.Presence.Found)
	ah, aherr := edit.handle_for_base(ov, a_node)
	testing.expect_value(t, aherr, nil)
	testing.expect_value(t, edit.set_fact(ov, ah, .Comment, {"note"}), nil)

	a_base_v, abvs := query.member(h, base_v, "a")
	testing.expect_value(t, abvs, query.Status.Ok)
	defer query.release(h, a_base_v)
	a_ov_v, aovs := query.member(h, ov_v, "a")
	testing.expect_value(t, aovs, query.Status.Ok)
	defer query.release(h, a_ov_v)

	same, st = query.values_same(h, a_ov_v, a_base_v)
	testing.expect_value(t, st, query.Status.Ok)
	testing.expect(t, same)
}

@(test)
num_round_normalizes_negative_zero :: proc(t: ^testing.T) {
	util.deadline(t)
	neg_zero := math.copy_sign(f64(0.0), -1.0)
	r0 := query.num_round(query.double_value(neg_zero), 0)
	testing.expect_value(t, r0.kind, query.Kind.Int)
	testing.expect_value(t, r0.i, i64(0))

	r2 := query.num_round(query.double_value(neg_zero), 2)
	testing.expect_value(t, r2.kind, query.Kind.Double)
	testing.expect(t, r2.f == 0 && !math.sign_bit(r2.f))

	rn := query.num_round(query.double_value(neg_zero), -1)
	testing.expect_value(t, rn.kind, query.Kind.Int)
	testing.expect_value(t, rn.i, i64(0))
}

@(test)
equal_group_distinguishes_distinct_node_containers_in_same_doc :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	doc, derr := build_text(`{"a":[1],"b":[2,3],"c":[1],"o1":{"k":1},"o2":{"k":2},"o3":{"k":1}}`, allocator = h.allocator)
	testing.expect_value(t, derr, nil)
	root, rst := query.document_value(h, doc, owned = true)
	testing.expect_value(t, rst, query.Status.Ok)
	defer query.release(h, root)

	a, ast := query.member(h, root, "a")
	b, bst := query.member(h, root, "b")
	c, cst := query.member(h, root, "c")
	o1, o1st := query.member(h, root, "o1")
	o2, o2st := query.member(h, root, "o2")
	o3, o3st := query.member(h, root, "o3")
	testing.expect(t, ast == .Ok && bst == .Ok && cst == .Ok && o1st == .Ok && o2st == .Ok && o3st == .Ok)
	defer {
		query.release(h, a)
		query.release(h, b)
		query.release(h, c)
		query.release(h, o1)
		query.release(h, o2)
		query.release(h, o3)
	}

	eq, st := query.equal_group(h, a, b)
	testing.expect(t, st == .Ok && !eq)
	eq, st = query.equal_group(h, a, a)
	testing.expect(t, st == .Ok && eq)
	eq, st = query.equal_group(h, a, c)
	testing.expect(t, st == .Ok && eq)
	eq, st = query.equal_group(h, o1, o2)
	testing.expect(t, st == .Ok && !eq)
	eq, st = query.equal_group(h, o1, o1)
	testing.expect(t, st == .Ok && eq)
	eq, st = query.equal_group(h, o1, o3)
	testing.expect(t, st == .Ok && eq)
}

@(test)
overlay_clone_value_preserves_non_root_handle_and_doc_block :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	doc, derr := build_text(`{"nested":{"k":1}}`, allocator = h.allocator)
	testing.expect_value(t, derr, nil)
	ov_root, _, ost := query.overlay_from_doc(h, doc, doc_owned = true)
	testing.expect_value(t, ost, query.Status.Ok)

	nested, nst := query.member(h, ov_root, "nested")
	testing.expect_value(t, nst, query.Status.Ok)
	// Wrap nested into an overlay handle via fact write so `nested_ov` points to a non-root handle.
	nested_ov, fst := query.fact_write_any(h, nested, .Comment, "", false, query.text_borrowed("sub"))
	testing.expect_value(t, fst, query.Status.Ok)
	testing.expect_value(t, nested_ov.kind, query.Kind.Overlay)

	cloned, cst := query.overlay_clone_value(h, query.retain(nested_ov))
	testing.expect_value(t, cst, query.Status.Ok)
	defer query.release(h, cloned)

	// Release original root and original nested overlay; cloned must still have live doc_block and handle.
	query.release(h, nested_ov)
	query.release(h, ov_root)

	k_val, kst := query.member(h, cloned, "k")
	testing.expect_value(t, kst, query.Status.Ok)
	defer query.release(h, k_val)
	kv, kok := query.as_i64(k_val)
	testing.expect(t, kok && kv == 1)
}

@(test)
values_same_partial_facts_overlay_and_tag_number_and_check_partial :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// 1. Partial scan without facts on a loaded scalar node taints `values_same`.
	demand, derr := tape.demand_of({{tape.Name("a")}}, allocator = h.allocator)
	testing.expect_value(t, derr, nil)
	defer tape.destroy_demand(&demand)
	pdoc, perr := scan_text(`{"a": 1, "b": 2}`, &demand, allocator = h.allocator)
	testing.expect_value(t, perr, nil)
	pval, pvst := query.document_value(h, pdoc, owned = true)
	testing.expect_value(t, pvst, query.Status.Ok)
	defer query.release(h, pval)

	a_node, ast := query.member(h, pval, "a")
	testing.expect_value(t, ast, query.Status.Ok)
	defer query.release(h, a_node)
	h.tainted = false
	same, sst := query.values_same(h, a_node, query.int_value(1))
	testing.expect(t, !same && sst == .Error && h.tainted)
	h.tainted = false

	// 2. Overlay whose base document is partial taints `values_same` and `check_query_value`.
	bs := mock.db_init()
	any_node := mock.make_node({.Object, .Number, .String, .Array, .Bool, .Null})
	bs.d.root = mock.db_node(&bs, any_node)
	plan := mock.db_compile(t, &bs)
	defer check.plan_destroy(&plan)

	// 2a. `check_query_value` on partial `.Node` sets `h.tainted` and returns `.Error`.
	h.tainted = false
	_, cst := query.check_query_value(h, pval, &plan)
	testing.expect(t, cst == .Error && h.tainted)
	h.tainted = false

	// 2b. Overlay backed by a base doc with `partial != nil` taints `values_same` and `check_query_value` (scalar unwrap).
	doc2, derr2 := build_text(`{"s": "hi", "b": 2}`, allocator = h.allocator)
	testing.expect_value(t, derr2, nil)
	pov, ov, povst := query.overlay_from_doc(h, doc2, doc_owned = true)
	testing.expect_value(t, povst, query.Status.Ok)
	defer query.release(h, pov)
	s_base, sp := tape.member({doc = ov.base}, tape.ROOT, "s")
	testing.expect_value(t, sp, tape.Presence.Found)
	sh, sherr := edit.handle_for_base(ov, s_base)
	testing.expect_value(t, sherr, nil)
	testing.expect_value(t, edit.set_fact(ov, sh, .Comment, {"note"}), nil)
	s_ov, sovst := query.member(h, pov, "s")
	testing.expect_value(t, sovst, query.Status.Ok)
	defer query.release(h, s_ov)
	testing.expect_value(t, s_ov.kind, query.Kind.Overlay)

	pinfo: tape.Partial
	ov.base.partial = &pinfo
	defer { ov.base.partial = nil }

	h.tainted = false
	same, sst = query.values_same(h, pov, pov)
	testing.expect(t, !same && sst == .Error && h.tainted)
	h.tainted = false

	// B7: read_attributes must taint on partial doc without facts.
	_, arst := query.fact_read(h, pov, .Attribute)
	testing.expect(t, arst == .Ok && h.tainted)
	h.tainted = false
	_, aidst := query.fact_read(h, pov, .Attribute, "id", true)
	testing.expect(t, aidst == .Ok && h.tainted)
	h.tainted = false

	// B8: check_query_value on partial container overlay taints and returns .Error.
	_, cst = query.check_query_value(h, pov, &plan)
	testing.expect(t, cst == .Error && h.tainted)
	h.tainted = false

	_, cst = query.check_query_value(h, s_ov, &plan)
	testing.expect(t, cst == .Error && h.tainted)
	h.tainted = false

	// 4. `.Tag_Number`: `.Int(0) == .Uint(0)` and `.Wide` compares via `fact_body`.
	make_tagged_doc :: proc(t: ^testing.T, alloc: runtime.Allocator, body: string, num: spell.Number) -> tape.Document {
		src := make([]u8, len(body) + 1, alloc)
		copy(src, body)
		src[len(body)] = 'x'
		nodes := make([]tape.Node, 1, alloc)
		nodes[0] = tape.Node{kind = .String, role = .Value, lo = u64(len(body)), n = 1}
		facts := make([]tape.Fact, 1, alloc)
		facts[0] = tape.Fact{kind = .Tag_Number, node = 0, lo = 0, n = u32(len(body)), value_at = 0, marks = {.Wide}}
		nums := [1]spell.Number{num}
		ext, eerr := tape.ext_make(tape.Doc_Ext{tag_numbers = nums[:]}, alloc)
		testing.expect_value(t, eerr, nil)
		return tape.Document{
			src        = src,
			nodes      = nodes,
			facts      = facts,
			ext        = ext,
			present    = {.Tag_Number},
			flags      = {.Owns_Src},
			root_close = u64(len(src)),
			allocator  = alloc,
		}
	}

	d_int0 := make_tagged_doc(t, h.allocator, "0", {kind = .Int, bits = 0})
	d_uint0 := make_tagged_doc(t, h.allocator, "0", {kind = .Uint, bits = 0})
	v_int0, vi0st := query.document_value(h, d_int0, owned = true)
	v_uint0, vu0st := query.document_value(h, d_uint0, owned = true)
	testing.expect(t, vi0st == .Ok && vu0st == .Ok)
	defer { query.release(h, v_int0); query.release(h, v_uint0) }
	same, sst = query.values_same(h, v_int0, v_uint0)
	testing.expect(t, sst == .Ok && same)

	d_w1 := make_tagged_doc(t, h.allocator, "999999999999999999999999", {kind = .Wide})
	d_w2 := make_tagged_doc(t, h.allocator, "999999999999999999999999", {kind = .Wide})
	d_w3 := make_tagged_doc(t, h.allocator, "888888888888888888888888", {kind = .Wide})
	v_w1, vw1s := query.document_value(h, d_w1, owned = true)
	v_w2, vw2s := query.document_value(h, d_w2, owned = true)
	v_w3, vw3s := query.document_value(h, d_w3, owned = true)
	testing.expect(t, vw1s == .Ok && vw2s == .Ok && vw3s == .Ok)
	defer { query.release(h, v_w1); query.release(h, v_w2); query.release(h, v_w3) }
	same, sst = query.values_same(h, v_w1, v_w2)
	testing.expect(t, sst == .Ok && same)
	same, sst = query.values_same(h, v_w1, v_w3)
	testing.expect(t, sst == .Ok && !same)
}

@(test)
glob_to_regex_unicode_character_classes :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h
	rc: query.Regex_Cache
	defer query.regex_cache_destroy(&rc)

	check_glob :: proc(t: ^testing.T, h: ^query.Heap, rc: ^query.Regex_Cache, glob: string, yes, no: []string) {
		pat, ok := query.glob_to_regex(glob, h.allocator)
		testing.expectf(t, ok, "glob %q should convert", glob)
		defer delete(pat, h.allocator)
		pv, pvst := query.text_value(h, pat)
		testing.expect_value(t, pvst, query.Status.Ok)
		defer query.release(h, pv)
		re, rst := query.regex_compile(h, rc, pv, .Oniguruma, {})
		testing.expectf(t, rst == .Ok && re != nil, "glob %q -> %q should compile", glob, pat)
		for s in yes {
			hit, mst := query.regex_search(h, rc, re, s, 0, nil)
			testing.expectf(t, mst == .Ok && hit, "glob %q should match %q", glob, s)
		}
		for s in no {
			hit, mst := query.regex_search(h, rc, re, s, 0, nil)
			testing.expectf(t, mst == .Ok && !hit, "glob %q should reject %q", glob, s)
		}
	}

	check_glob(t, h, &rc, "[α-ω]", {"α", "μ", "ω"}, {"a", "Ω", ""})
	check_glob(t, h, &rc, "[a-é]", {"a", "z", "é"}, {"ê", "A", ""})
	check_glob(t, h, &rc, "[]-a]", {"]", "^", "a"}, {"b", ""})

	// Reversed Unicode range must be rejected.
	_, bad_ok := query.glob_to_regex("[ω-α]", h.allocator)
	testing.expect(t, !bad_ok)
}

@(test)
temporal_keys_optional_seconds_and_long_fractional_digits :: proc(t: ^testing.T) {
	util.deadline(t)
	eq :: proc(a, b: query.Temporal_Key) -> bool { c, ok := query.temporal_compare(a, b); return ok && c == 0 }
	lt1, ok1 := query.parse_temporal_key("12:30", .Local_Time)
	lt2, ok2 := query.parse_temporal_key("12:30:00", .Local_Time)
	testing.expect(t, ok1 && ok2 && eq(lt1, lt2))

	ldt1, ok3 := query.parse_temporal_key("2026-01-01T12:30", .Local_Datetime)
	ldt2, ok4 := query.parse_temporal_key("2026-01-01T12:30:00", .Local_Datetime)
	testing.expect(t, ok3 && ok4 && eq(ldt1, ldt2))

	dt1, ok5 := query.parse_temporal_key("2026-01-01T12:30Z", .Datetime)
	dt2, ok6 := query.parse_temporal_key("2026-01-01T12:30:00Z", .Datetime)
	testing.expect(t, ok5 && ok6 && eq(dt1, dt2))

	long1, ok7 := query.parse_temporal_key("2026-01-01 12:00:00.123456789012", .Local_Datetime)
	long2, ok8 := query.parse_temporal_key("2026-01-01T12:00:00.123456789012", .Local_Datetime)
	testing.expect(t, ok7 && ok8 && eq(long1, long2))
	testing.expect_value(t, long1.nsec, u32(123_456_789))

	lp1, lok1 := query.parse_temporal_key("23:59:60", .Local_Time)
	lp2, lok2 := query.parse_temporal_key("23:59:60.0", .Local_Time)
	lp0, lok0 := query.parse_temporal_key("23:59:59", .Local_Time)
	testing.expect(t, lok1 && lok2 && lok0 && eq(lp1, lp2))
	lcmp, lcok := query.temporal_compare(lp0, lp1)
	testing.expect(t, lcok && lcmp < 0)
	lpd1, ldok1 := query.parse_temporal_key("2026-01-01T23:59:60", .Local_Datetime)
	lpd2, ldok2 := query.parse_temporal_key("2026-01-02T00:00:00", .Local_Datetime)
	testing.expect(t, ldok1 && ldok2 && eq(lpd1, lpd2))
}

@(test)
value_date_kind_node_tag_num_round_decimal_and_split_max_int :: proc(t: ^testing.T) {
	util.deadline(t)
	x: Test_Heap
	heap_start(&x)
	defer heap_done(t, &x)
	h := &x.h

	// 1. `value_date_kind` on `.Node` with `.Tag` fact falls through when `tape.date_kind` is `.None`.
	tag_str := tape.DATE_NAMES[tape.Date_Kind.Local_Date]
	val_str := "2026-01-01"
	src := make([]u8, len(tag_str) + len(val_str), h.allocator)
	copy(src, tag_str)
	copy(src[len(tag_str):], val_str)
	nodes := make([]tape.Node, 1, h.allocator)
	nodes[0] = tape.Node{kind = .String, role = .Value, lo = u64(len(tag_str)), n = u32(len(val_str))}
	facts := make([]tape.Fact, 1, h.allocator)
	facts[0] = tape.Fact{kind = .Tag, node = 0, lo = 0, n = u32(len(tag_str))}
	tdoc := tape.Document{
		src        = src,
		nodes      = nodes,
		facts      = facts,
		present    = {.Tag},
		flags      = {.Owns_Src},
		root_close = u64(len(src)),
		allocator  = h.allocator,
	}
	tv, tvst := query.document_value(h, tdoc, owned = true)
	testing.expect_value(t, tvst, query.Status.Ok)
	defer query.release(h, tv)
	testing.expect_value(t, query.value_date_kind(h, tv), tape.Date_Kind.Local_Date)
	// B9: value_date_kind must leave h.tainted == true on partial doc without facts.
	pinfo9: tape.Partial
	(^query.Doc_Block)(tv.p).doc.partial = &pinfo9
	h.tainted = false
	testing.expect_value(t, query.value_date_kind(h, tv), tape.Date_Kind.None)
	testing.expect(t, h.tainted)
	(^query.Doc_Block)(tv.p).doc.partial = nil
	h.tainted = false

	// 2. `num_round(1.00, 0)` normalizes integer-valued decimal `.Node` to `.Int(1)`.
	ndoc, nderr := build_text(`1.00`, allocator = h.allocator)
	testing.expect_value(t, nderr, nil)
	nv, nvst := query.document_value(h, ndoc, owned = true)
	testing.expect_value(t, nvst, query.Status.Ok)
	defer query.release(h, nv)
	r0 := query.num_round(nv, 0)
	defer query.release(h, r0)
	testing.expect_value(t, r0.kind, query.Kind.Int)
	testing.expect_value(t, r0.i, i64(1))

	// 3. `text_split` with `max_splits = max(int)` does not overflow.
	sv, svst := query.text_value(h, "a,b,c")
	testing.expect_value(t, svst, query.Status.Ok)
	defer query.release(h, sv)
	sp1, sp1st := query.text_split(h, sv, ",", max(int))
	testing.expect_value(t, sp1st, query.Status.Ok)
	defer query.release(h, sp1)
	testing.expect_value(t, query.length_of(h, sp1), 3)

	sp2, sp2st := query.text_split(h, sv, "", max(int))
	testing.expect_value(t, sp2st, query.Status.Ok)
	defer query.release(h, sp2)
	testing.expect_value(t, query.length_of(h, sp2), 5)
}

@(test)
plan_named_demand_clones_and_frees_path_and_format_hint :: proc(t: ^testing.T) {
	util.deadline(t)
	plan := query.Plan{allocator = context.allocator}
	defer query.destroy_plan(&plan)

	aux := [2]query.Named_Demand{
		{name = "owners", path = "owners.csv", format_hint = "", is_uri = true},
		{name = "people", path = "people.csv", format_hint = "csv", is_uri = false},
	}
	err := query.set_aux_demands(&plan, aux[:])
	testing.expect_value(t, err, nil)
	testing.expect_value(t, len(plan.aux), 2)
	if len(plan.aux) == 2 {
		testing.expect_value(t, plan.aux[0].name, "owners")
		testing.expect_value(t, plan.aux[0].path, "owners.csv")
		testing.expect_value(t, plan.aux[0].format_hint, "")
		testing.expect_value(t, plan.aux[0].is_uri, true)
		testing.expect_value(t, plan.aux[1].name, "people")
		testing.expect_value(t, plan.aux[1].path, "people.csv")
		testing.expect_value(t, plan.aux[1].format_hint, "csv")
		testing.expect_value(t, plan.aux[1].is_uri, false)
	}
}
