// Format-free unit, regression, and OOM-sweep tests for `lib/schema/rules`:
// description IR & branch expansion, value equality/hashing across tape & programmatic values,
// exact arbitrary-exponent decimals, compiled leaf & enum evaluation, all 19 string formats,
// IDNA2008/UTS46/BiDi rules, and RFC 3986/3987/6570 URIs, IRIs, and URI templates.
package rules_test

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"
import "stury:testkit/util"

// ---------------------------------------------------------------------------
// 1. description.odin: keywords, ref_only, ref_end, node_children, branches, kinds_of
// ---------------------------------------------------------------------------

@(test)
description_keywords_refs_and_children :: proc(t: ^testing.T) {
	util.deadline(t)

	// ref_keyword and dynamic_keyword
	n_plain := rules.Node{}
	n_ref_dyn := rules.Node{spelled = {.Ref_Dynamic}}
	n_ref_rec := rules.Node{spelled = {.Ref_Recursive}}
	n_dyn_rec := rules.Node{spelled = {.Dynamic_Recursive}}
	testing.expect_value(t, rules.ref_keyword(&n_plain), "$ref")
	testing.expect_value(t, rules.ref_keyword(&n_ref_dyn), "$dynamicRef")
	testing.expect_value(t, rules.ref_keyword(&n_ref_rec), "$recursiveRef")
	testing.expect_value(t, rules.dynamic_keyword(&n_plain), "$dynamicRef")
	testing.expect_value(t, rules.dynamic_keyword(&n_dyn_rec), "$recursiveRef")

	// ref_only
	base := rules.Node{kinds = rules.EVERY_KIND, ref = rules.Node_Index(1), array = -1, object = -1}
	testing.expect(t, rules.ref_only(&base))
	arm_ids := [1]rules.Node_Index{0}
	bad_refs := [?]rules.Node{
		{kinds = rules.EVERY_KIND, array = -1, object = -1},
		{kinds = {.String}, ref = 1, array = -1, object = -1},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, rules = {min_length = 1}},
		{kinds = rules.EVERY_KIND, ref = 1, array = 0, object = -1},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = 0},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, has_enum = true},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, const_of = i64(1)},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, not = rules.Node_Index(0)},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, cond = {test = rules.Node_Index(0)}},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, dynamic_ref = rules.Node_Index(0)},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, unevaluated_items = rules.Node_Index(0)},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, unevaluated_properties = rules.Node_Index(0)},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, any_of = arm_ids[:]},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, all_of = arm_ids[:]},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, one_of = arm_ids[:]},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, xsd_decimal = true},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, xsd_nillable = true},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, xml_id_role = .Id},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, xsd_calendar = true},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, xsd_type_flags = {.Abstract}},
		{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1, xsd_builtin = 1},
	}
	for &bn in bad_refs { testing.expect(t, !rules.ref_only(&bn)) }
	dyn_only := rules.Node{kinds = rules.EVERY_KIND, dynamic_ref = rules.Node_Index(1), array = -1, object = -1}
	testing.expect(t, rules.ref_only(&dyn_only, is_dynamic = true) && !rules.ref_only(&base, is_dynamic = true))
	dyn_only.ref = rules.Node_Index(0)
	testing.expect(t, !rules.ref_only(&dyn_only, is_dynamic = true))

	// ref_end chains, cycles, self-cycle, out-of-bounds, negative
	rules.description_destroy(nil)
	d := rules.description_init(context.allocator)
	defer rules.description_destroy(&d)

	// 0 -> 1 -> 2 (String); 3 <-> 4 cycle; 5 -> 5 self-cycle
	append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, ref = 1, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, ref = 2, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = {.String}, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, ref = 4, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, ref = 3, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, ref = 5, array = -1, object = -1})

	testing.expect_value(t, rules.ref_end(&d, 0), rules.Node_Index(2))
	testing.expect_value(t, rules.ref_end(&d, 2), rules.Node_Index(2))
	testing.expect_value(t, rules.ref_end(&d, 3), rules.NONE)
	testing.expect_value(t, rules.ref_end(&d, 5), rules.NONE)
	testing.expect_value(t, rules.ref_end(&d, rules.Node_Index(-5)), rules.Node_Index(-5))
	testing.expect_value(t, rules.ref_end(&d, rules.Node_Index(99)), rules.Node_Index(99))
	// tabular_row_object bounds (C3)
	d.root = rules.Node_Index(-2)
	if ri, obj, ok := rules.tabular_row_object(&d); ok || ri != rules.NONE || obj != nil { testing.fail(t) }
	d.root = 0; d.nodes[1].ref = rules.Node_Index(99)
	if ri, obj, ok := rules.tabular_row_object(&d); ok || ri != rules.NONE || obj != nil { testing.fail(t) }
	d.nodes[1].ref = 2; d.root = rules.NONE

	// node_children: NONE sentinels skipped, in_place vs full traversal
	append(&d.arrays, rules.Array{items = rules.NONE, contains = rules.NONE})
	append(&d.objects, rules.Object{additional = rules.NONE, keys = rules.NONE})
	append(&d.nodes, rules.Node{
		kinds                  = {.Array, .Object},
		array                  = 0,
		object                 = 0,
		not                    = rules.NONE,
		cond                   = {test = rules.NONE, then = rules.NONE, other = rules.NONE},
		ref                    = rules.NONE,
		dynamic_ref            = rules.NONE,
		unevaluated_items      = rules.NONE,
		unevaluated_properties = rules.NONE,
	})
	ch := make([dynamic]rules.Node_Index, context.allocator)
	defer delete(ch)
	testing.expect_value(t, rules.node_children(&d, &d.nodes[6], &ch, false), nil)
	testing.expect_value(t, len(ch), 0)

	// Populated children node (index 7): verify in_place vs !in_place and no NONE sentinels
	all_sl := slice.clone([]rules.Node_Index{0}, context.allocator)
	any_sl := slice.clone([]rules.Node_Index{1}, context.allocator)
	one_sl := slice.clone([]rules.Node_Index{2}, context.allocator)
	pfx_sl := slice.clone([]rules.Node_Index{3}, context.allocator)
	mem_sl := slice.clone([]rules.Member{{name = "a", node = 4}, {name = "b", node = rules.NONE}}, context.allocator)
	pat_sl := slice.clone([]rules.Pattern{{expression = "^x", node = 5}, {expression = "^y", node = rules.NONE}}, context.allocator)
	dep_sl := slice.clone([]rules.Dependent{{name = "d1", node = rules.Node_Index(2)}, {name = "d2", node = rules.NONE}}, context.allocator)
	append(&d.arrays, rules.Array{prefix = pfx_sl, items = 1, contains = rules.Node_Index(0)})
	append(&d.objects, rules.Object{members = mem_sl, patterns = pat_sl, dependents = dep_sl, additional = 2, keys = 3})
	append(&d.nodes, rules.Node{
		kinds                  = rules.EVERY_KIND,
		all_of                 = all_sl,
		any_of                 = any_sl,
		one_of                 = one_sl,
		not                    = rules.Node_Index(0),
		cond                   = {test = rules.Node_Index(1), then = rules.Node_Index(2), other = rules.NONE},
		ref                    = rules.Node_Index(3),
		dynamic_ref            = rules.Node_Index(4),
		unevaluated_items      = rules.Node_Index(5),
		unevaluated_properties = rules.Node_Index(2),
		array                  = 1,
		object                 = 1,
	})
	// Exercise description_destroy cleanup on texts/bases/names as well
	append(&d.texts, strings.clone("owned_text", context.allocator))
	steps := make([]tape.Step, 1, context.allocator)
	steps[0] = tape.Name("root")
	append(&d.bases, rules.Base{steps = steps, uri = "https://example.com"})
	d.names[0] = "root"

	clear(&ch)
	testing.expect_value(t, rules.node_children(&d, &d.nodes[7], &ch, true), nil)
	// in_place: all_of(0), any_of(1), one_of(2), not(0), cond.test(1), cond.then(2), ref(3), dynamic_ref(4), dep[0](2) = 9
	testing.expect_value(t, len(ch), 9)
	for id in ch { testing.expect(t, id != rules.NONE) }

	clear(&ch)
	testing.expect_value(t, rules.node_children(&d, &d.nodes[7], &ch, false), nil)
	// full adds: mem[0](4), pat[0](5), additional(2), keys(3), uneval_items(5), uneval_props(2), prefix(3), items(1), contains(0) = 9 + 9 = 18
	testing.expect_value(t, len(ch), 18)
	for id in ch { testing.expect(t, id != rules.NONE) }

	// kinds_of: .Number implies .Integer
	append(&d.nodes, rules.Node{kinds = {.Number, .String}, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = {.Integer, .Bool}, array = -1, object = -1})
	testing.expect_value(t, rules.kinds_of(&d, {8, 9}), rules.Kinds{.Integer})
	testing.expect_value(t, rules.kinds_of(&d, {2}), rules.Kinds{.String})

	// description_uses_bytes: nested Values, Member_Values, and Node_Ref containers (C2)
	b_raw := rules.Bytes([]u8{1})
	b_arr := [1]rules.Value{b_raw}
	b_mem := [1]rules.Member_Value{{key = "k", value = b_raw}}
	b_nodes := [2]tape.Node{{kind = .Array, n = 2}, {kind = .Bytes}}
	b_doc := tape.Document{nodes = b_nodes[:]}
	b_plain := [1]rules.Value{i64(7)}
	for vc in ([?]struct{ v: rules.Value, want: bool }{{b_arr[:], true}, {b_mem[:], true}, {rules.Node_Ref{&b_doc, 0}, true}, {b_plain[:], false}}) {
		bd := rules.Description{nodes = make([dynamic]rules.Node, context.allocator)}
		append(&bd.nodes, rules.Node{kinds = rules.EVERY_KIND, const_of = vc.v, array = -1, object = -1})
		testing.expect_value(t, rules.description_uses_bytes(&bd), vc.want)
		delete(bd.nodes)
	}
}

@(private = "file")
Branch_Sweep :: struct {
	d:       ^rules.Description,
	root:    rules.Node_Index,
	choices: bool,
	limit:   int,
}

@(private = "file")
branch_sweep_alloc :: proc(data: rawptr, alloc: runtime.Allocator) {
	s := (^Branch_Sweep)(data)
	out, ok := rules.branches(s.d, {s.root}, s.choices, s.limit, alloc, context.allocator)
	if ok {
		for b in out { delete(b) }
		delete(out, alloc)
	}
}

@(private = "file")
branch_sweep_scratch :: proc(data: rawptr, scratch: runtime.Allocator) {
	s := (^Branch_Sweep)(data)
	out, ok := rules.branches(s.d, {s.root}, s.choices, s.limit, context.allocator, scratch)
	if ok {
		for b in out { delete(b) }
		delete(out, context.allocator)
	}
}

@(test)
description_branches_dynamic_forks_and_oom :: proc(t: ^testing.T) {
	util.deadline(t)

	free_branches :: proc(bs: [][dynamic]rules.Node_Index) {
		for x in bs { delete(x) }
		delete(bs)
	}

	d := rules.description_init(context.allocator)
	defer rules.description_destroy(&d)

	// 0: String, 1: Integer, 2: Bool, 3: Null
	append(&d.nodes, rules.Node{kinds = {.String}, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = {.Integer}, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = {.Bool}, array = -1, object = -1})
	append(&d.nodes, rules.Node{kinds = {.Null}, array = -1, object = -1})

	// 4: .Dynamic_Static node (ref=0, dynamic_ref=1) with anchors on 1 and 2 sharing name "a"
	append(&d.nodes, rules.Node{
		kinds       = rules.EVERY_KIND,
		ref         = 0,
		dynamic_ref = 1,
		spelled     = {.Dynamic_Static},
		array       = -1,
		object      = -1,
	})
	append(&d.anchors, rules.Anchor{name = "a", resource = 0, node = 1})
	append(&d.anchors, rules.Anchor{name = "a", resource = 1, node = 2})

	b_static, ok_static := rules.branches(&d, {4}, false, 16)
	testing.expect(t, ok_static && len(b_static) == 1)
	if ok_static {
		testing.expect(t, slice.contains(b_static[0][:], rules.Node_Index(0)))
		testing.expect(t, slice.contains(b_static[0][:], rules.Node_Index(1)))
		testing.expect(t, !slice.contains(b_static[0][:], rules.Node_Index(2)))
		free_branches(b_static)
	}

	b_static_choices, ok_sc := rules.branches(&d, {4}, true, 16)
	testing.expect(t, ok_sc && len(b_static_choices) == 1)
	if ok_sc {
		testing.expect(t, !slice.contains(b_static_choices[0][:], rules.Node_Index(2)))
		free_branches(b_static_choices)
	}

	// 5: true dynamic_ref (without .Dynamic_Static) pointing at 1 -> fans out to {1, 2} when choices==true
	append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, dynamic_ref = 1, array = -1, object = -1})
	b_dyn_off, ok_doff := rules.branches(&d, {5}, false, 16)
	testing.expect(t, ok_doff && len(b_dyn_off) == 1)
	if ok_doff {
		testing.expect(t, !slice.contains(b_dyn_off[0][:], rules.Node_Index(1)))
		free_branches(b_dyn_off)
	}
	b_dyn_on, ok_don := rules.branches(&d, {5}, true, 16)
	testing.expect(t, ok_don && len(b_dyn_on) == 2)
	if ok_don {
		seen1, seen2 := false, false
		for x in b_dyn_on {
			if slice.contains(x[:], rules.Node_Index(1)) { seen1 = true }
			if slice.contains(x[:], rules.Node_Index(2)) { seen2 = true }
		}
		free_branches(b_dyn_on)
		testing.expect(t, seen1 && seen2)
	}

	// 6: dynamic_ref pointing to non-anchored target 3 -> single fallback branch containing 3
	append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, dynamic_ref = 3, array = -1, object = -1})
	b_fb, ok_fb := rules.branches(&d, {6}, true, 16)
	testing.expect(t, ok_fb && len(b_fb) == 1)
	if ok_fb {
		testing.expect(t, slice.contains(b_fb[0][:], rules.Node_Index(3)))
		free_branches(b_fb)
	}

	// 7: multi-way fork: any_of (2 arms) x one_of (2 arms) x cond (2 arms) x dynamic_ref (2 arms) = 16 branches
	any_arms := slice.clone([]rules.Node_Index{0, 1}, context.allocator)
	one_arms := slice.clone([]rules.Node_Index{2, 3}, context.allocator)
	all_arms := slice.clone([]rules.Node_Index{0}, context.allocator)
	append(&d.nodes, rules.Node{
		kinds       = rules.EVERY_KIND,
		all_of      = all_arms,
		any_of      = any_arms,
		one_of      = one_arms,
		cond        = {test = rules.Node_Index(0), then = rules.Node_Index(1), other = rules.Node_Index(2)},
		dynamic_ref = 1,
		array       = -1,
		object      = -1,
	})
	b_multi, ok_multi := rules.branches(&d, {7}, true, 32)
	testing.expect(t, ok_multi && len(b_multi) == 16)
	if ok_multi { free_branches(b_multi) }

	// Limit caps cleanly with zero leaks
	for lim in ([?]int{0, 1, 3, 15}) {
		b_lim, ok_lim := rules.branches(&d, {7}, true, lim)
		testing.expect(t, !ok_lim && b_lim == nil)
	}

	// OOM sweeps across both output allocator and scratch allocator
	job := Branch_Sweep{d = &d, root = 7, choices = true, limit = 32}
	sw_a := util.sweep_failures(branch_sweep_alloc, &job)
	testing.expectf(t, sw_a.bad == 0 && sw_a.refused > 0, "branches alloc sweep: %v", sw_a)
	sw_s := util.sweep_failures(branch_sweep_scratch, &job)
	testing.expectf(t, sw_s.bad == 0 && sw_s.refused > 0, "branches scratch sweep: %v", sw_s)
}

// ---------------------------------------------------------------------------
// 2. value.odin: value_kind, value_string, value_number_text, value_hash, value_equal
// ---------------------------------------------------------------------------

@(test)
value_kind_string_and_number_text :: proc(t: ^testing.T) {
	util.deadline(t)

	// Programmatic value_kind
	empty_arr := [0]rules.Value{}
	empty_obj := [0]rules.Member_Value{}
	testing.expect_value(t, rules.value_kind(rules.Null{}), rules.Value_Kind.Null)
	testing.expect_value(t, rules.value_kind(false), rules.Value_Kind.False)
	testing.expect_value(t, rules.value_kind(true), rules.Value_Kind.True)
	testing.expect_value(t, rules.value_kind(i64(-1)), rules.Value_Kind.Number)
	testing.expect_value(t, rules.value_kind(u64(1)), rules.Value_Kind.Number)
	testing.expect_value(t, rules.value_kind(f64(1.5)), rules.Value_Kind.Number)
	testing.expect_value(t, rules.value_kind(rules.Number_Text{"1.5"}), rules.Value_Kind.Number)
	testing.expect_value(t, rules.value_kind("abc"), rules.Value_Kind.String)
	testing.expect_value(t, rules.value_kind(empty_arr[:]), rules.Value_Kind.Array)
	testing.expect_value(t, rules.value_kind(empty_obj[:]), rules.Value_Kind.Object)
	testing.expect_value(t, rules.value_kind(rules.Node_Ref{nil, 0}), rules.Value_Kind.Null)

	// Synthetic document exercising every tape.Kind + decoded/binary/wide/quoted/fail numbers + interior string
	ds: Doc_Store
	defer doc_store_destroy(&ds)
	root := doc_open(&ds, .Array)
	n_null := doc_null(&ds)
	n_false := doc_bool(&ds, false)
	n_true := doc_bool(&ds, true)
	n_str := doc_str(&ds, .Value, `hello\nworld`, tape.SPELLING_DECODE)
	n_plain := doc_plain(&ds, "plain_text")
	n_bytes := doc_bytes(&ds, transmute([]u8)string("raw_bytes"))
	n_interior := doc_str(&ds, .Value, "interior_value", tape.SPELLING_DECODE | MOCK_INTERIOR_KEY)
	n_json_num := doc_num(&ds, "42.5")
	n_int_num := doc_num(&ds, "-123456789", MOCK_NUM_INT)
	n_uint_num := doc_num(&ds, "18446744073709551615", MOCK_NUM_UINT)
	n_float_bin := doc_num(&ds, "3.25", MOCK_NUM_FLOAT_BIN)
	n_nan_bin := doc_num(&ds, "NaN", MOCK_NUM_FLOAT_BIN)
	n_inf_bin := doc_num(&ds, "+Inf", MOCK_NUM_FLOAT_BIN)
	n_quoted := doc_num(&ds, `"1.5"`, MOCK_NUM_DECODED)
	n_underscored := doc_num(&ds, "1_000.25", MOCK_NUM_WIDE)
	n_fail := doc_num(&ds, "???", MOCK_NUM_FAIL)
	n_obj := doc_open(&ds, .Object)
	doc_close(&ds, n_obj, 0, .Object)
	doc_close(&ds, root, 17, .Array)
	doc_finalize(&ds)

	testing.expect_value(t, rules.value_kind(rules.Node_Ref{&ds.doc, n_null}), rules.Value_Kind.Null)
	testing.expect_value(t, rules.value_kind(rules.Node_Ref{&ds.doc, n_false}), rules.Value_Kind.False)
	testing.expect_value(t, rules.value_kind(rules.Node_Ref{&ds.doc, n_true}), rules.Value_Kind.True)
	testing.expect_value(t, rules.value_kind(rules.Node_Ref{&ds.doc, n_str}), rules.Value_Kind.String)
	testing.expect_value(t, rules.value_kind(rules.Node_Ref{&ds.doc, n_plain}), rules.Value_Kind.String)
	testing.expect_value(t, rules.value_kind(rules.Node_Ref{&ds.doc, n_bytes}), rules.Value_Kind.Bytes)
	testing.expect_value(t, rules.value_kind(rules.Node_Ref{&ds.doc, n_json_num}), rules.Value_Kind.Number)
	testing.expect_value(t, rules.value_kind(rules.Node_Ref{&ds.doc, root}), rules.Value_Kind.Array)
	testing.expect_value(t, rules.value_kind(rules.Node_Ref{&ds.doc, n_obj}), rules.Value_Kind.Object)
	testing.expect_value(t, rules.value_kind(rules.Node_Ref{&ds.doc, tape.NO_NODE}), rules.Value_Kind.Null)
	testing.expect_value(t, rules.value_kind(rules.Node_Ref{&ds.doc, tape.Node_Index(999)}), rules.Value_Kind.Null)

	// value_string: kind guards, small buf heap alloc & own_decoded_bytes shrink
	buf: [64]u8
	small: [4]u8

	s, own, ok := rules.value_string("direct", small[:])
	testing.expect(t, ok && !own && s == "direct")
	_, _, ok = rules.value_string(i64(42), buf[:])
	testing.expect(t, !ok)
	_, _, ok = rules.value_string(rules.Node_Ref{&ds.doc, n_json_num}, buf[:])
	testing.expect(t, !ok)
	_, _, ok = rules.value_string(rules.Node_Ref{&ds.doc, tape.NO_NODE}, buf[:])
	testing.expect(t, !ok)

	s, own, ok = rules.value_string(rules.Node_Ref{&ds.doc, n_str}, small[:], context.allocator)
	testing.expect(t, ok && own && s == "hello\nworld")
	if own { delete(s) }

	s, own, ok = rules.value_string(rules.Node_Ref{&ds.doc, n_interior}, small[:], context.allocator)
	testing.expect(t, ok && own && s == "interior_value")
	if own { delete(s) }

	s, own, ok = rules.value_string(rules.Node_Ref{&ds.doc, n_plain}, buf[:])
	testing.expect(t, ok && !own && s == "plain_text")
	_, _, ok = rules.value_string(rules.Node_Ref{&ds.doc, n_bytes}, buf[:])
	testing.expect(t, !ok)
	bs, bown, bok := rules.value_bytes(rules.Node_Ref{&ds.doc, n_bytes}, buf[:])
	testing.expect(t, bok && !bown && string(bs) == "raw_bytes")
	bs2, bown2, bok2 := rules.value_bytes(rules.Bytes(transmute([]u8)string("bin")), buf[:])
	testing.expect(t, bok2 && !bown2 && string(bs2) == "bin")

	// value_number_text: kind guards, small buf, all numeric node paths
	_, _, ok = rules.value_number_text("42", buf[:])
	testing.expect(t, !ok)
	_, _, ok = rules.value_number_text(rules.Node_Ref{&ds.doc, n_str}, buf[:])
	testing.expect(t, !ok)
	_, _, ok = rules.value_number_text(math.nan_f64(), buf[:])
	testing.expect(t, !ok)
	_, _, ok = rules.value_number_text(math.inf_f64(1), buf[:])
	testing.expect(t, !ok)
	_, _, ok = rules.value_number_text(rules.Number_Text{"1__0"}, buf[:])
	testing.expect(t, !ok)

	s, own, ok = rules.value_number_text(i64(-123456), small[:], context.allocator)
	testing.expect(t, ok && own && s == "-123456")
	if own { delete(s) }

	s, own, ok = rules.value_number_text(u64(18446744073709551615), small[:], context.allocator)
	testing.expect(t, ok && own && s == "18446744073709551615")
	if own { delete(s) }

	s, own, ok = rules.value_number_text(f64(123.456), small[:], context.allocator)
	testing.expect(t, ok && own && s == "123.456")
	if own { delete(s) }

	s, own, ok = rules.value_number_text(rules.Number_Text{"1_000.25"}, buf[:])
	testing.expect(t, ok && !own && s == "1000.25")

	s, own, ok = rules.value_number_text(rules.Node_Ref{&ds.doc, n_json_num}, buf[:])
	testing.expect(t, ok && !own && s == "42.5")

	s, own, ok = rules.value_number_text(rules.Node_Ref{&ds.doc, n_int_num}, buf[:])
	testing.expect(t, ok && !own && s == "-123456789")

	s, own, ok = rules.value_number_text(rules.Node_Ref{&ds.doc, n_uint_num}, buf[:])
	testing.expect(t, ok && !own && s == "18446744073709551615")

	s, own, ok = rules.value_number_text(rules.Node_Ref{&ds.doc, n_float_bin}, buf[:])
	testing.expect(t, ok && !own && s == "3.25")

	_, _, ok = rules.value_number_text(rules.Node_Ref{&ds.doc, n_nan_bin}, buf[:])
	testing.expect(t, !ok)
	_, _, ok = rules.value_number_text(rules.Node_Ref{&ds.doc, n_inf_bin}, buf[:])
	testing.expect(t, !ok)

	s, own, ok = rules.value_number_text(rules.Node_Ref{&ds.doc, n_quoted}, buf[:])
	testing.expect(t, ok && !own && s == "1.5")

	s, own, ok = rules.value_number_text(rules.Node_Ref{&ds.doc, n_underscored}, buf[:], mem.nil_allocator())
	testing.expect(t, ok && !own && s == "1000.25")

	_, _, ok = rules.value_number_text(rules.Node_Ref{&ds.doc, n_fail}, buf[:])
	testing.expect(t, !ok)
}

@(private = "file")
Value_Sweep :: struct {
	a, b: rules.Value,
	dups: tape.Duplicates,
}

@(private = "file")
value_hash_sweep :: proc(data: rawptr, scratch: runtime.Allocator) {
	s := (^Value_Sweep)(data)
	_, _ = rules.value_hash(s.a, s.dups, scratch)
}

@(private = "file")
value_equal_sweep :: proc(data: rawptr, scratch: runtime.Allocator) {
	s := (^Value_Sweep)(data)
	_, _ = rules.value_equal(s.a, s.b, s.dups, scratch)
}

@(test)
value_hash_equal_wide_dups_and_oom :: proc(t: ^testing.T) {
	util.deadline(t)

	// Zero-alloc scalar fast path succeeds even under nil_allocator
	hs, hse := rules.value_hash(i64(42), .Default, mem.nil_allocator())
	testing.expect(t, hse == nil && hs != 0)
	eqs, eqse := rules.value_equal(i64(42), f64(42.0), .Default, mem.nil_allocator())
	testing.expect(t, eqse == nil && eqs)
	eqz, eqze := rules.value_equal(f64(-0.0), i64(0), .Default, mem.nil_allocator())
	testing.expect(t, eqze == nil && eqz)

	// Numeric equality & hash identity across every representation
	nums := [?]rules.Value{i64(42), u64(42), f64(42.0), rules.Number_Text{"42.00"}, rules.Number_Text{"4.2e1"}, rules.Number_Text{"+42"}}
	h0, herr0 := rules.value_hash(nums[0])
	testing.expect(t, herr0 == nil)
	for n in nums[1:] {
		eq, eerr := rules.value_equal(nums[0], n)
		testing.expect(t, eerr == nil && eq)
		hn, herr := rules.value_hash(n)
		testing.expect(t, herr == nil && hn == h0)
	}
	eq_diff, derr := rules.value_equal(i64(42), i64(43))
	testing.expect(t, derr == nil && !eq_diff)

	// NaN / ±Inf equality & hash (both programmatic and Node_Ref)
	nan_v: rules.Value = math.nan_f64()
	pinf_v: rules.Value = math.inf_f64(1)
	ninf_v: rules.Value = math.inf_f64(-1)
	eq_nan, _ := rules.value_equal(nan_v, nan_v)
	testing.expect(t, !eq_nan)
	eq_pinf, _ := rules.value_equal(pinf_v, pinf_v)
	testing.expect(t, eq_pinf)
	eq_ninf, _ := rules.value_equal(ninf_v, ninf_v)
	testing.expect(t, eq_ninf)
	eq_infs, _ := rules.value_equal(pinf_v, ninf_v)
	testing.expect(t, !eq_infs)

	ds_spec: Doc_Store
	defer doc_store_destroy(&ds_spec)
	spec_arr := doc_open(&ds_spec, .Array)
	sn_nan := doc_num(&ds_spec, "NaN", MOCK_NUM_FLOAT_BIN)
	sn_pinf := doc_num(&ds_spec, "+Inf", MOCK_NUM_FLOAT_BIN)
	sn_fail1 := doc_num(&ds_spec, "rawA", MOCK_NUM_FAIL)
	sn_fail2 := doc_num(&ds_spec, "rawA", MOCK_NUM_FAIL)
	sn_fail3 := doc_num(&ds_spec, "rawB", MOCK_NUM_FAIL)
	doc_close(&ds_spec, spec_arr, 5, .Array)
	doc_finalize(&ds_spec)

	eq_sn, _ := rules.value_equal(rules.Node_Ref{&ds_spec.doc, sn_nan}, nan_v)
	testing.expect(t, !eq_sn)
	eq_sp, _ := rules.value_equal(rules.Node_Ref{&ds_spec.doc, sn_pinf}, pinf_v)
	testing.expect(t, eq_sp)
	h_sp1, _ := rules.value_hash(rules.Node_Ref{&ds_spec.doc, sn_pinf})
	h_sp2, _ := rules.value_hash(pinf_v)
	testing.expect_value(t, h_sp1, h_sp2)
	eq_f12, _ := rules.value_equal(rules.Node_Ref{&ds_spec.doc, sn_fail1}, rules.Node_Ref{&ds_spec.doc, sn_fail2})
	eq_f13, _ := rules.value_equal(rules.Node_Ref{&ds_spec.doc, sn_fail1}, rules.Node_Ref{&ds_spec.doc, sn_fail3})
	testing.expect(t, eq_f12 && !eq_f13)

	// Wide-decimal canonical hash parity across 30/31 and 50-digit carry & borrow boundaries
	wide_pairs := [?][2]string{
		// 30/31 boundary
		{"10e999999999999999999999999999999", "1e1000000000000000000000000000000"},
		{"0.1e1000000000000000000000000000000", "1e999999999999999999999999999999"},
		{"10e-1000000000000000000000000000000", "1e-999999999999999999999999999999"},
		// 50-digit carry & borrow across high/low split
		{"10e99999999999999999999999999999999999999999999999999", "1e100000000000000000000000000000000000000000000000000"},
		{"0.1e100000000000000000000000000000000000000000000000000", "1e99999999999999999999999999999999999999999999999999"},
		{"0.1e200000000000000000000000000000000000000000000000000", "1e199999999999999999999999999999999999999999999999999"},
		{"10e199999999999999999999999999999999999999999999999999", "1e200000000000000000000000000000000000000000000000000"},
	}
	for p in wide_pairs {
		va: rules.Value = rules.Number_Text{p[0]}
		vb: rules.Value = rules.Number_Text{p[1]}
		eq, eerr := rules.value_equal(va, vb)
		testing.expectf(t, eerr == nil && eq, "wide equal %q == %q", p[0], p[1])
		ha, hae := rules.value_hash(va)
		hb, hbe := rules.value_hash(vb)
		testing.expectf(t, hae == nil && hbe == nil && ha == hb, "wide hash mismatch for %q vs %q", p[0], p[1])
	}

	// Interior-subslice key cloning (MsgPack/CBOR-style right-aligned buf keys), >8 keys to exercise map path
	ds_int: Doc_Store
	defer doc_store_destroy(&ds_int)
	obj_int := doc_open(&ds_int, .Object)
	prog_int: [10]rules.Member_Value
	key_strs := [10]string{"1", "2", "3", "4", "5", "6", "7", "8", "9", "10"}
	for i in 0 ..< 10 {
		doc_str(&ds_int, .Key, key_strs[i], tape.SPELLING_DECODE | MOCK_INTERIOR_KEY)
		doc_num(&ds_int, key_strs[i])
		prog_int[9 - i] = {key = key_strs[i], value = i64(i + 1)}
	}
	doc_close(&ds_int, obj_int, 10, .Object)
	doc_finalize(&ds_int)

	eq_int, eint := rules.value_equal(rules.Node_Ref{&ds_int.doc, tape.ROOT}, rules.Value(prog_int[:]))
	testing.expect(t, eint == nil && eq_int)
	hi_doc, h1 := rules.value_hash(rules.Node_Ref{&ds_int.doc, tape.ROOT})
	hi_prg, h2 := rules.value_hash(rules.Value(prog_int[:]))
	testing.expect(t, h1 == nil && h2 == nil && hi_doc == hi_prg)

	// .Default dups honors format.dups: .Group (virtual arrays) and .First
	ds_grp1, ok_g1 := parse_mock_json(`{"root": {"x": "1", "x": "2"}}`, &MOCK_GROUP_FMT)
	testing.expect(t, ok_g1)
	defer doc_store_destroy(&ds_grp1)
	ds_grp2, ok_g2 := parse_mock_json(`{"root": {"x": "1", "x": "3"}}`, &MOCK_GROUP_FMT)
	testing.expect(t, ok_g2)
	defer doc_store_destroy(&ds_grp2)
	ds_grp3, ok_g3 := parse_mock_json(`{"root": {"x": "9", "x": "2"}}`, &MOCK_GROUP_FMT)
	testing.expect(t, ok_g3)
	defer doc_store_destroy(&ds_grp3)

	eq_g_same, _ := rules.value_equal(rules.Node_Ref{&ds_grp1.doc, tape.ROOT}, rules.Node_Ref{&ds_grp1.doc, tape.ROOT})
	eq_g_d2, _ := rules.value_equal(rules.Node_Ref{&ds_grp1.doc, tape.ROOT}, rules.Node_Ref{&ds_grp2.doc, tape.ROOT})
	eq_g_d1, _ := rules.value_equal(rules.Node_Ref{&ds_grp1.doc, tape.ROOT}, rules.Node_Ref{&ds_grp3.doc, tape.ROOT})
	testing.expect(t, eq_g_same && !eq_g_d2 && !eq_g_d1)

	x_items := [2]rules.Value{"1", "2"}
	inner_m := [1]rules.Member_Value{{key = "x", value = x_items[:]}}
	outer_m := [1]rules.Member_Value{{key = "root", value = inner_m[:]}}
	eq_g_prog, _ := rules.value_equal(rules.Node_Ref{&ds_grp1.doc, tape.ROOT}, rules.Value(outer_m[:]))
	hg1, _ := rules.value_hash(rules.Node_Ref{&ds_grp1.doc, tape.ROOT})
	hg2, _ := rules.value_hash(rules.Value(outer_m[:]))
	testing.expect(t, eq_g_prog && hg1 == hg2)

	// .First format.dups honored when dups == .Default
	ds_first, ok_f := parse_mock_json(`{"k": 1, "k": 2}`, &MOCK_FIRST_FMT)
	testing.expect(t, ok_f)
	defer doc_store_destroy(&ds_first)
	m_first := [1]rules.Member_Value{{key = "k", value = i64(1)}}
	m_last := [1]rules.Member_Value{{key = "k", value = i64(2)}}
	eq_f_def, _ := rules.value_equal(rules.Node_Ref{&ds_first.doc, tape.ROOT}, rules.Value(m_first[:]))
	eq_f_ovr, _ := rules.value_equal(rules.Node_Ref{&ds_first.doc, tape.ROOT}, rules.Value(m_last[:]), .Last)
	testing.expect(t, eq_f_def && eq_f_ovr)

	// Tabular_Ext rows (exercises `it.keys_n != 0` / `tape.cell_key`)
	hdrs := [2]string{"a", "b"}
	r0 := [2]string{"1", "2"}
	rows := [1][]string{r0[:]}
	ds_tab := build_tabular_doc(hdrs[:], rows[:])
	defer doc_store_destroy(&ds_tab)
	tab_m := [2]rules.Member_Value{{key = "a", value = "1"}, {key = "b", value = "2"}}
	tab_arr := [1]rules.Value{tab_m[:]}
	eq_tab, etab := rules.value_equal(rules.Node_Ref{&ds_tab.doc, tape.ROOT}, rules.Value(tab_arr[:]))
	testing.expect(t, etab == nil && eq_tab)
	ht1, hte1 := rules.value_hash(rules.Node_Ref{&ds_tab.doc, tape.ROOT})
	ht2, hte2 := rules.value_hash(rules.Value(tab_arr[:]))
	testing.expect(t, hte1 == nil && hte2 == nil && ht1 == ht2)

	// C3: Undecodable string/key does not report .Out_Of_Memory; C4: Number_Text raw-byte fallback.
	ds_bad: Doc_Store
	defer doc_store_destroy(&ds_bad)
	o_bad := doc_open(&ds_bad, .Object)
	doc_str(&ds_bad, .Key, "bad", tape.SPELLING_DECODE)
	doc_str(&ds_bad, .Value, "x")
	doc_close(&ds_bad, o_bad, 2, .Object)
	bad_fmt := MOCK_FMT
	bad_fmt.decode = proc "contextless" (_: []u8, _: tape.Node, _: []u8, _: ^tape.Format_Ext) -> (string, bool) { return "", false }
	doc_finalize(&ds_bad, &bad_fmt)
	_, e_undec := rules.value_equal(rules.Node_Ref{&ds_bad.doc, tape.ROOT}, rules.Node_Ref{&ds_bad.doc, tape.ROOT})
	_, h_undec := rules.value_hash(rules.Node_Ref{&ds_bad.doc, tape.ROOT})
	testing.expect(t, e_undec == nil && h_undec == nil)
	nt_foo, nt_bar := rules.Value(rules.Number_Text{"foo"}), rules.Value(rules.Number_Text{"bar"})
	eq_ff, _ := rules.value_equal(nt_foo, nt_foo)
	eq_fb, _ := rules.value_equal(nt_foo, nt_bar)
	hf, _ := rules.value_hash(nt_foo); hb, _ := rules.value_hash(nt_bar)
	testing.expect(t, eq_ff && !eq_fb && hf != hb)

	// Verify 10-key `ds_int` (>8 map threshold) hashes with zero heap allocations and requires scratch map for value_equal.
	h_int_nil, h_int_err := rules.value_hash(rules.Node_Ref{&ds_int.doc, tape.ROOT}, .Default, mem.nil_allocator())
	testing.expect(t, h_int_err == nil && h_int_nil == hi_doc)
	_, ew_nil_err := rules.value_equal(rules.Node_Ref{&ds_int.doc, tape.ROOT}, rules.Value(prog_int[:]), .Default, mem.nil_allocator())
	testing.expect_value(t, ew_nil_err, runtime.Allocator_Error.Out_Of_Memory)

	// Deep 20-level branching nested array spills the 16-slot inline stack in both value_hash and value_equal.
	leaf_arr := [1]rules.Value{i64(0)}
	deep_a_slots: [20][2]rules.Value
	deep_b_slots: [20][2]rules.Value
	deep_a_slots[0] = {i64(1), leaf_arr[:]}
	deep_b_slots[0] = {i64(2), leaf_arr[:]}
	for i in 1 ..< 20 {
		deep_a_slots[i] = {leaf_arr[:], deep_a_slots[i - 1][:]}
		deep_b_slots[i] = {leaf_arr[:], deep_b_slots[i - 1][:]}
	}
	deep_a := rules.Value(deep_a_slots[19][:])
	deep_b := rules.Value(deep_b_slots[19][:])
	_, h_deep_nil := rules.value_hash(deep_a, .Default, mem.nil_allocator())
	testing.expect_value(t, h_deep_nil, runtime.Allocator_Error.Out_Of_Memory)
	_, e_deep_nil := rules.value_equal(deep_a, deep_b, .Default, mem.nil_allocator())
	testing.expect_value(t, e_deep_nil, runtime.Allocator_Error.Out_Of_Memory)

	// OOM sweeps on value_hash and value_equal (deep stack spill, >8-key map, and nested .Group).
	sw_jobs := [?]Value_Sweep{
		{a = deep_a, b = deep_b, dups = .Default},
		{a = rules.Node_Ref{&ds_grp1.doc, tape.ROOT}, b = rules.Value(outer_m[:]), dups = .Default},
	}
	for &j in sw_jobs {
		sh := util.sweep_failures(value_hash_sweep, &j)
		testing.expectf(t, sh.bad == 0 && sh.refused > 0, "value_hash OOM sweep: %v", sh)
		se := util.sweep_failures(value_equal_sweep, &j)
		testing.expectf(t, se.bad == 0 && se.refused > 0, "value_equal OOM sweep: %v", se)
	}
	wide_job := Value_Sweep{a = rules.Node_Ref{&ds_int.doc, tape.ROOT}, b = rules.Value(prog_int[:]), dups = .Default}
	se_wide := util.sweep_failures(value_equal_sweep, &wide_job)
	testing.expectf(t, se_wide.bad == 0 && se_wide.refused > 0, "wide value_equal OOM sweep: %v", se_wide)
	free_all(context.temp_allocator)
}

// ---------------------------------------------------------------------------
// 3. decimal.odin: validation, normalization, comparison, i64, write, multipleOf
// ---------------------------------------------------------------------------

@(test)
decimals_normalize_compare_write_and_multiple_of :: proc(t: ^testing.T) {
	util.deadline(t)

	// write_decimal: zero, plain fractions, trailing zeros, split in head/tail, sci, wide carry/borrow
	write_cases := [?][2]string{
		{"0.00", "0"},
		{"12.3400", "12.34"},
		{"-0.005", "-0.005"},
		{"12e3", "12000"},
		{"1.234e2", "123.4"},
		{"1e30", "1e30"},
		{"1.5e-25", "1.5e-25"},
		{"10e9999999999999999999999999999999", "1e10000000000000000000000000000000"},
		{"0.1e10000000000000000000000000000000", "1e9999999999999999999999999999999"},
	}
	b := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&b)
	for wc in write_cases {
		strings.builder_reset(&b)
		rules.write_decimal(&b, spell.decimal_parse(wc[0]))
		testing.expectf(t, strings.to_string(b) == wc[1], "write_decimal(%q) = %q, want %q", wc[0], strings.to_string(b), wc[1])
	}
}

// ---------------------------------------------------------------------------
// 4. leaf.odin: merged, leaf_of, kept_leaf, judge_number, judge_string, enum_has, operand_text
// ---------------------------------------------------------------------------

// `refusals` counts the runs a failed allocation turned into a keyword refusal.
@(private = "file")
Leaf_Sweep :: struct {
	node:     ^rules.Node,
	edge:     rules.Rules,
	refusals: int,
}

@(private = "file")
leaf_sweep_arena :: proc(data: rawptr, backing: runtime.Allocator) {
	s := (^Leaf_Sweep)(data)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, backing, backing)
	defer mem.dynamic_arena_destroy(&arena)
	_, refused, _ := rules.leaf_of(s.node, s.edge, mem.dynamic_arena_allocator(&arena), nil, backing)
	if refused != "" { s.refusals += 1 }
}

@(private = "file")
leaf_sweep_scratch :: proc(data: rawptr, scratch: runtime.Allocator) {
	s := (^Leaf_Sweep)(data)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	_, refused, _ := rules.leaf_of(s.node, s.edge, mem.dynamic_arena_allocator(&arena), nil, scratch)
	if refused != "" { s.refusals += 1 }
}

@(test)
leaf_merge_compile_judge_enum_and_oom :: proc(t: ^testing.T) {
	util.deadline(t)

	// merged: tightening, numeric multipleOf equivalence, clashes, invalid bounds
	n_base := rules.Node{
		kinds = {.Number, .String},
		rules = {minimum = "1", maximum = "10", multiple_of = "0.5", min_length = 2, max_length = u64(10)},
		array = -1,
		object = -1,
	}
	mr, mclash := rules.merged(&n_base, {
		minimum           = "1",
		exclusive_minimum = true,
		maximum           = "5",
		multiple_of       = "0.50",
		min_length        = 3,
		max_length        = u64(8),
	})
	testing.expect_value(t, mclash, "")
	testing.expect(t, mr.minimum == "1" && mr.exclusive_minimum && mr.maximum == "5")
	testing.expect(t, mr.min_length == 3 && mr.max_length.? == 8)

	_, clash_mul := rules.merged(&n_base, {multiple_of = "0.25"})
	testing.expect_value(t, clash_mul, "multipleOf")
	n_fmt := rules.Node{kinds = {.String}, rules = {format = "email", assert_format = true}, array = -1, object = -1}
	_, clash_fmt := rules.merged(&n_fmt, {format = "ipv4", assert_format = true})
	testing.expect_value(t, clash_fmt, "format")
	n_mk := rules.Node{kinds = {.String}, rules = {markup = .Element}, array = -1, object = -1}
	_, clash_mk := rules.merged(&n_mk, {markup = .Attribute})
	testing.expect_value(t, clash_mk, "markup")
	n_pat := rules.Node{kinds = {.String}, rules = {pattern = "^a"}, array = -1, object = -1}
	_, clash_pat := rules.merged(&n_pat, {pattern = "^b"})
	testing.expect_value(t, clash_pat, "pattern")

	// Invalid minimum/maximum refused on either side
	_, r_min := rules.merged(&n_base, {minimum = "bad"})
	testing.expect_value(t, r_min, "minimum")
	_, r_emin := rules.merged(&n_base, {minimum = "bad", exclusive_minimum = true})
	testing.expect_value(t, r_emin, "exclusiveMinimum")
	n_bad_max := rules.Node{kinds = {.Number}, rules = {maximum = "bad"}, array = -1, object = -1}
	_, r_max := rules.merged(&n_bad_max, {maximum = "10"})
	testing.expect_value(t, r_max, "maximum")

	// leaf_of refuses NaN/+Inf/-Inf const & enum, container const/enum, multipleOf <= 0, invalid regex
	for bad_val in ([?]rules.Value{math.nan_f64(), math.inf_f64(1), math.inf_f64(-1)}) {
		nc := rules.Node{kinds = rules.EVERY_KIND, const_of = bad_val, array = -1, object = -1}
		_, rc, _ := rules.leaf_of(&nc, {})
		testing.expect_value(t, rc, "const")
	}
	enum_nan := [2]rules.Value{i64(1), math.nan_f64()}
	n_enan := rules.Node{kinds = rules.EVERY_KIND, has_enum = true, enum_of = enum_nan[:], array = -1, object = -1}
	_, r_enan, _ := rules.leaf_of(&n_enan, {})
	testing.expect_value(t, r_enan, "enum")

	obj_a := [1]rules.Member_Value{{key = "a", value = i64(1)}}
	enum_mix := [2]rules.Value{i64(1), rules.Value(obj_a[:])}
	n_cobj := rules.Node{kinds = rules.EVERY_KIND, const_of = rules.Value(obj_a[:]), has_enum = true, enum_of = enum_mix[:], array = -1, object = -1}
	_, r_cobj, _ := rules.leaf_of(&n_cobj, {})
	testing.expect_value(t, r_cobj, "const")
	n_eobj := rules.Node{kinds = rules.EVERY_KIND, const_of = i64(1), has_enum = true, enum_of = enum_mix[:], array = -1, object = -1}
	_, r_eobj, _ := rules.leaf_of(&n_eobj, {})
	testing.expect_value(t, r_eobj, "enum")

	for bad_mul in ([?]string{"0", "-5", "bad"}) {
		nm := rules.Node{kinds = {.Number}, rules = {multiple_of = bad_mul}, array = -1, object = -1}
		_, rm, _ := rules.leaf_of(&nm, {})
		testing.expect_value(t, rm, "multipleOf")
	}

	// Arena-backed leaf_of: cloned bounds survive freeing source strings (ASan check)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	alloc := mem.dynamic_arena_allocator(&arena)

	triv_node := rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1}
	triv_leaf, triv_ref, _ := rules.leaf_of(&triv_node, {}, alloc)
	testing.expect(t, triv_ref == "" && rules.trivial(&triv_leaf) && .Fast in triv_leaf.flags)

	min_s := strings.clone("0.5")
	max_s := strings.clone("10.25")
	mul_s := strings.clone("0.25")
	bound_node := rules.Node{kinds = {.Number}, rules = {minimum = min_s, maximum = max_s, multiple_of = mul_s}, array = -1, object = -1}
	bleaf, bref, _ := rules.leaf_of(&bound_node, {}, alloc)
	delete(min_s)
	delete(max_s)
	delete(mul_s)
	testing.expect(t, bref == "" && !rules.trivial(&bleaf) && .Fast not_in bleaf.flags)
	testing.expect_value(t, rules.judge_number(&bleaf, "1.25", nil), rules.Failures{})
	testing.expect(t, .Below_Minimum in rules.judge_number(&bleaf, "0.25", nil))
	testing.expect(t, .Above_Maximum in rules.judge_number(&bleaf, "11", nil))
	testing.expect(t, .Not_Multiple in rules.judge_number(&bleaf, "1.1", nil))

	// Fast i64 judge_number path + exclusive bounds
	fast_node := rules.Node{
		kinds  = {.Integer},
		rules  = {minimum = "10", exclusive_minimum = true, maximum = "20", exclusive_maximum = true},
		array  = -1,
		object = -1,
	}
	fleaf, fref, _ := rules.leaf_of(&fast_node, {}, alloc)
	testing.expect(t, fref == "" && .Fast in fleaf.flags)
	testing.expect_value(t, rules.judge_number(&fleaf, "15", i64(15)), rules.Failures{})
	testing.expect(t, .Below_Minimum in rules.judge_number(&fleaf, "10", i64(10)))
	testing.expect(t, .Above_Maximum in rules.judge_number(&fleaf, "20", i64(20)))

	// A whole number judged with its i64 value gives what its text gives, for whole, fractional, exponent and huge divisors.
	divisors := [?]string{"1", "2", "3", "5", "7", "10", "25", "1e2", "2.0", "0.5", "2.5", "1e-3", "0.3", "1e19", "100000000000000000000", "9223372036854775807", "9223372036854775808", "4611686018427387904"}
	values := [?]i64{0, 1, -1, 2, -2, 3, -3, 5, -5, 7, 10, -10, 15, 25, 100, -100, 1000000007, 4611686018427387904, max(i64), max(i64) - 1, min(i64), min(i64) + 1}
	for divisor in divisors {
		for with_minimum in ([2]bool{false, true}) {
			node := rules.Node{kinds = {.Integer}, rules = {multiple_of = divisor, minimum = "-9223372036854775808" if with_minimum else ""}, array = -1, object = -1}
			leaf, refused, _ := rules.leaf_of(&node, {}, alloc)
			testing.expect_value(t, refused, "")
			for v in values {
				text := fmt.tprintf("%d", v)
				testing.expectf(t, rules.judge_number(&leaf, text, v) == rules.judge_number(&leaf, text, nil), "%s multipleOf %s", text, divisor)
			}
		}
	}
	wholes := [?]struct { divisor: string, value: i64, multiple: bool }{
		{"5", 0, true}, {"5", -15, true}, {"5", 7, false}, {"9223372036854775807", max(i64), true}, {"9223372036854775807", min(i64), false},
		{"4611686018427387904", min(i64), true}, {"1", min(i64), true}, {"1e2", 300, true}, {"1e2", 250, false},
	}
	for w in wholes {
		node := rules.Node{kinds = {.Integer}, rules = {multiple_of = w.divisor}, array = -1, object = -1}
		leaf, _, _ := rules.leaf_of(&node, {}, alloc)
		fails := rules.judge_number(&leaf, fmt.tprintf("%d", w.value), w.value)
		testing.expectf(t, (.Not_Multiple not_in fails) == w.multiple, "%d multipleOf %s: %v", w.value, w.divisor, fails)
	}

	// judge_count
	testing.expect_value(t, rules.judge_count(3, 1, 5), rules.Failures{})
	testing.expect_value(t, rules.judge_count(0, 1, 5), rules.Failures{.Too_Few})
	testing.expect_value(t, rules.judge_count(6, 1, 5), rules.Failures{.Too_Many})

	// operand_text
	ot1 := rules.operand_text(&fleaf, .Below_Minimum, false, alloc)
	testing.expect_value(t, ot1, "greater than 10")
	ot2 := rules.operand_text(&bleaf, .Above_Maximum, false, alloc)
	testing.expect_value(t, ot2, "at most 10.25")
	multi_k_node := rules.Node{kinds = {.Null, .Bool, .Number, .Integer, .String}, rules = {min_length = 1, max_length = u64(3), min_items = 2, max_members = u64(1)}, array = -1, object = -1}
	mk_leaf, _, _ := rules.leaf_of(&multi_k_node, {}, alloc)
	testing.expect_value(t, rules.operand_text(&mk_leaf, .Wrong_Kind, false, alloc), "null, boolean, number or string")
	testing.expect_value(t, rules.operand_text(&mk_leaf, .Too_Short, false, alloc), "at least 1 character")
	testing.expect_value(t, rules.operand_text(&mk_leaf, .Too_Long, false, alloc), "at most 3 characters")
	testing.expect_value(t, rules.operand_text(&mk_leaf, .Too_Few, false, alloc), "at least 2 elements")
	testing.expect_value(t, rules.operand_text(&mk_leaf, .Too_Many, true, alloc), "at most 1 member")

	// judge_string: char count, pattern + Programs cache, step limit, .Regex format syntax vs .No_Memory
	progs := make(rules.Programs, context.allocator)
	defer delete(progs)
	snode := rules.Node{
		kinds  = {.String},
		rules  = {min_length = 2, max_length = u64(5), pattern = `^[a-z]+$`, format = "hostname", assert_format = true},
		array  = -1,
		object = -1,
	}
	sleaf, sref, _ := rules.leaf_of(&snode, {}, alloc, &progs)
	testing.expect_value(t, sref, "")
	// Second compile hits Programs cache
	sleaf2, sref2, _ := rules.leaf_of(&snode, {}, alloc, &progs)
	testing.expect(t, sref2 == "" && sleaf2.pattern == sleaf.pattern)

	scratch, serr := regex.scratch_make(context.allocator)
	testing.expect_value(t, serr.kind, regex.Error_Kind.None)
	defer regex.scratch_destroy(&scratch)

	fails, rerr := rules.judge_string(&sleaf, "abc", &scratch)
	testing.expect(t, fails == {} && rerr.kind == .None)
	fails, rerr = rules.judge_string(&sleaf, "a", &scratch)
	testing.expect(t, .Too_Short in fails && rerr.kind == .None)
	fails, rerr = rules.judge_string(&sleaf, "abcdef", &scratch)
	testing.expect(t, .Too_Long in fails && rerr.kind == .None)
	fails, rerr = rules.judge_string(&sleaf, "123", &scratch)
	testing.expect(t, .No_Match in fails && rerr.kind == .None)
	// Multi-byte UTF-8 counts Unicode code points (4 chars, not 5 bytes)
	utf_node := rules.Node{kinds = {.String}, rules = {min_length = 4, max_length = u64(4)}, array = -1, object = -1}
	utf_leaf, _, _ := rules.leaf_of(&utf_node, {}, alloc)
	fails, _ = rules.judge_string(&utf_leaf, "café", &scratch)
	testing.expect_value(t, fails, rules.Failures{})

	// .Regex format: invalid syntax returns .Bad_Format; failing format_scratch returns .No_Memory
	rnode := rules.Node{kinds = {.String}, rules = {format = "regex", assert_format = true}, array = -1, object = -1}
	rleaf, rref, _ := rules.leaf_of(&rnode, {}, alloc)
	testing.expect_value(t, rref, "")
	rf_ok, _ := rules.judge_string(&rleaf, `^[a-z]+$`, &scratch)
	testing.expect_value(t, rf_ok, rules.Failures{})
	rf_bad, _ := rules.judge_string(&rleaf, `[unclosed`, &scratch)
	testing.expect_value(t, rf_bad, rules.Failures{.Bad_Format})
	// Short regex fits in refusal's 4 KiB stack scratch without heap allocation; syntax error stays .Bad_Format even under nil_allocator;
	// a larger pattern spills the 4 KiB stack scratch and fails with .No_Memory.
	rf_short_nil, _ := rules.judge_string(&rleaf, `^[a-z]+$`, &scratch, 0, mem.nil_allocator())
	testing.expect_value(t, rf_short_nil, rules.Failures{})
	rf_bad_nil, _ := rules.judge_string(&rleaf, `[unclosed`, &scratch, 0, mem.nil_allocator())
	testing.expect_value(t, rf_bad_nil, rules.Failures{.Bad_Format})
	big_re := strings.repeat("(?:[a-z0-9]+)", 128, context.temp_allocator)
	rf_oom, _ := rules.judge_string(&rleaf, big_re, &scratch, 0, mem.nil_allocator())
	testing.expect_value(t, rf_oom, rules.Failures{.No_Memory})

	// enum_has: zero-copy long .String (> 128 B), .True/.False/.Null, .Number (short & >64 B), rejects .Plain/.Bytes
	long_s := strings.repeat("z", 160)
	defer delete(long_s)
	long_n := strings.concatenate({"1", strings.repeat("0", 70, context.temp_allocator)}, context.temp_allocator)
	vals := [7]rules.Value{long_s, true, false, rules.Null{}, i64(100), rules.Number_Text{long_n}, i64(0)}
	enode := rules.Node{kinds = rules.EVERY_KIND, has_enum = true, enum_of = vals[:], array = -1, object = -1}
	eleaf, eref, _ := rules.leaf_of(&enode, {}, alloc)
	testing.expect_value(t, eref, "")
	testing.expect(t, rules.enum_has(&eleaf, .String, long_s, mem.nil_allocator()))
	testing.expect(t, !rules.enum_has(&eleaf, .String, "nope", mem.nil_allocator()))
	testing.expect(t, rules.enum_has(&eleaf, .True, "", mem.nil_allocator()))
	testing.expect(t, rules.enum_has(&eleaf, .False, "", mem.nil_allocator()))
	testing.expect(t, rules.enum_has(&eleaf, .Null, "", mem.nil_allocator()))
	testing.expect(t, rules.enum_has(&eleaf, .Number, "1e2", mem.nil_allocator()))
	testing.expect(t, rules.enum_has(&eleaf, .Number, long_n, context.allocator))
	enum_oom := false
	testing.expect(t, !rules.enum_has(&eleaf, .Number, long_n, mem.nil_allocator(), &enum_oom) && enum_oom)
	for bad in ([]string{"NaN", "", "1_000"}) {
		testing.expect(t, !rules.enum_has(&eleaf, .Number, bad, mem.nil_allocator()))
	}
	testing.expect(t, !rules.enum_has(&eleaf, .Plain, long_s, mem.nil_allocator()))
	testing.expect(t, !rules.enum_has(&eleaf, .Bytes, long_s, mem.nil_allocator()))
	testing.expect(t, !rules.enum_has(&eleaf, .Array, "", mem.nil_allocator()))

	// Combined const + enum (matching vs disjoint)
	sc_vals := [2]rules.Value{i64(1), i64(2)}
	n_cm := rules.Node{kinds = rules.EVERY_KIND, const_of = i64(1), has_enum = true, enum_of = sc_vals[:], array = -1, object = -1}
	lcm, rcm, _ := rules.leaf_of(&n_cm, {}, alloc)
	testing.expect(t, rcm == "" && .Constant in lcm.flags && rules.enum_has(&lcm, .Number, "1") && !rules.enum_has(&lcm, .Number, "2"))
	n_cd := rules.Node{kinds = rules.EVERY_KIND, const_of = i64(9), has_enum = true, enum_of = sc_vals[:], array = -1, object = -1}
	lcd, rcd, _ := rules.leaf_of(&n_cd, {}, alloc)
	testing.expect(t, rcd == "" && .Constant not_in lcd.flags && lcd.plain == {} && !rules.enum_has(&lcd, .Number, "9"))

	// OOM sweeps on leaf_of (both arena backing and scratch)
	full_vals := [3]rules.Value{"alpha", i64(42), long_s}
	full_node := rules.Node{
		kinds    = rules.EVERY_KIND,
		rules    = {minimum = "1.5", maximum = "99.5", multiple_of = "0.5", pattern = `^([a-z0-9_.-]+@[a-z0-9-]+\.[a-z]{2,10}|\p{Letter}{2,20})$`},
		has_enum = true,
		enum_of  = full_vals[:],
		array    = -1,
		object   = -1,
	}
	ls := Leaf_Sweep{node = &full_node}
	sw_la := util.sweep_failures(leaf_sweep_arena, &ls)
	testing.expectf(t, sw_la.bad == 0 && sw_la.refused > 0, "leaf_of arena OOM sweep: %v", sw_la)
	sw_ls := util.sweep_failures(leaf_sweep_scratch, &ls)
	testing.expectf(t, sw_ls.bad == 0 && sw_ls.refused > 0, "leaf_of scratch OOM sweep: %v", sw_ls)
	testing.expectf(t, ls.refusals == 0, "leaf_of refused a keyword for a failed allocation %d times", ls.refusals)
	free_all(context.temp_allocator)
}

// ---------------------------------------------------------------------------
// 5. format.odin & format_name.odin: all 21 formats, email/idn-email, hostname/idn-hostname, ipv4/ipv6
// ---------------------------------------------------------------------------

@(private = "file")
fmt_ok :: proc(f: rules.String_Format, s: string, a := context.allocator) -> bool { ok, oom := rules.format_valid(f, s, a); return ok && !oom }

@(private = "file")
regex_format_sweep :: proc(data: rawptr, scratch: runtime.Allocator) {
	pat := (^string)(data)^
	_, _ = rules.format_valid(.Regex, pat, scratch)
}

@(test)
formats_all_and_name_edges :: proc(t: ^testing.T) {
	util.deadline(t)

	// format_of for all 21 names + unknown
	all_names := [?]struct { name: string, want: rules.String_Format }{
		{"date-time", .Date_Time},
		{"date", .Date},
		{"time", .Time},
		{"duration", .Duration},
		{"email", .Email},
		{"idn-email", .Idn_Email},
		{"hostname", .Hostname},
		{"idn-hostname", .Idn_Hostname},
		{"ipv4", .Ipv4},
		{"ipv6", .Ipv6},
		{"uri", .Uri},
		{"uri-reference", .Uri_Reference},
		{"iri", .Iri},
		{"iri-reference", .Iri_Reference},
		{"uri-template", .Uri_Template},
		{"uuid", .Uuid},
		{"json-pointer", .Json_Pointer},
		{"relative-json-pointer", .Relative_Json_Pointer},
		{"regex", .Regex},
		{"local-time", .Local_Time},
		{"local-date-time", .Local_Date_Time},
		{"unknown", .None},
		{"", .None},
	}
	for tc in all_names {
		testing.expect_value(t, rules.format_of(tc.name), tc.want)
	}
	testing.expect(t, fmt_ok(.None, "anything"))

	// Every entry in FORMAT_PATTERNS is valid ECMA-262 regex
	for pat in rules.FORMAT_PATTERNS {
		if pat != "" { testing.expect(t, fmt_ok(.Regex, pat)) }
	}

	huge_v6 := strings.repeat("1:", 500, context.temp_allocator)
	bad_utf8 := [?]u8{'a', 0xff, '@', 'b', '.', 'c'}
	bad_idn_utf8 := [?]u8{0xFF, '.', 'c', 'o', 'm'}
	loc64 := strings.repeat("a", 64, context.temp_allocator)
	loc65 := strings.repeat("a", 65, context.temp_allocator)
	dom189 := strings.concatenate({
		strings.repeat("b", 60, context.temp_allocator), ".",
		strings.repeat("c", 60, context.temp_allocator), ".",
		strings.repeat("d", 60, context.temp_allocator), ".123456",
	}, context.temp_allocator)
	dom190 := strings.concatenate({dom189, "7"}, context.temp_allocator)
	nil_a := mem.nil_allocator()
	cases := [?]struct{ f: rules.String_Format, good, bad: []string, a: runtime.Allocator }{
		{.Date, {"2024-02-29", "2000-02-29"}, {"2023-02-29", "1900-02-29", "2024-13-01", "2024-04-31"}, context.allocator},
		{.Time, {"23:59:60Z", "00:59:60+01:00", "22:59:60-01:00", "12:34:56.789123456z"}, {"23:58:60Z", "23:59:60+01:00", "12:34:56.Z", "24:00:00Z"}, context.allocator},
		{.Date_Time, {"2024-02-29T23:59:60Z", "2024-02-29t00:59:60+01:00"}, {"2024-02-29 23:59:59Z", "2023-02-29T00:00:00Z"}, context.allocator},
		{.Duration, {"P3Y6M4DT12H30M5S", "P4W", "PT1S"}, {"P", "PT", "P1Y2W", "P1DT", "P1Y2D"}, context.allocator},
		{.Ipv4, {"192.168.0.1", "0.0.0.0", "255.255.255.255"}, {"01.0.0.1", "256.0.0.1", "1.2.3", "1.2.3.4.", huge_v6}, context.allocator},
		{.Ipv6, {"::", "::1", "2001:db8::8a2e:370:7334", "::ffff:192.0.2.128", "::192.0.2.128", "1:2:3:4:5:6:1.2.3.4", "fe80::"}, {":::", ":1", "1:", "1:::", "1:2:3:4:5:6:7::8", "1:2:3:4:5:6::1.2.3.4", "::1.2.3.4:5", "2001::db8::1", "1:2:3:4:5:6:7:8:9", "1::2:", huge_v6}, context.allocator},
		{.Uuid, {"550e8400-e29b-41d4-a716-446655440000", "550E8400-E29B-41D4-A716-446655440000"}, {"550e8400-e29b-41d4-a716-44665544000", "550e8400-e29b-41d4-a716-44665544000g"}, context.allocator},
		{.Json_Pointer, {"", "/a/b~0c/d~1e"}, {"a/b", "/a~2b", "/a~"}, context.allocator},
		{.Relative_Json_Pointer, {"0#", "1/foo/0", "2+1/bar", "0-1#"}, {"01/a", "/a"}, context.allocator},
		{.Email, {"user.name+tag@example.com", `"quoted \"user\""@example.com`, "user@[192.168.0.1]", "user@[IPv6:2001:db8::1]", "user@[ipv6:::1]", strings.concatenate({loc64, "@", dom189}, context.temp_allocator)}, {".leading@example.com", "trailing.@example.com", "two..dots@example.com", "üser@bücher.example", strings.concatenate({loc64, "@", dom190}, context.temp_allocator), strings.concatenate({loc65, "@example.com"}, context.temp_allocator)}, context.allocator},
		{.Idn_Email, {"üser@bücher.example", `"üser name"@bücher.example`, "\u0085@example.com", strings.concatenate({loc64, "@", dom189}, context.temp_allocator)}, {`"a\é"@example.com`, "user@bad\u0085.example", string(bad_utf8[:]), strings.concatenate({loc64, "@", dom190}, context.temp_allocator)}, context.allocator},
		{.Hostname, {"example.com", "Sub-1.EXAMPLE.co.uk", "ab--cd.example", "xn--bcher-kva.example", "XN--BCHER-KVA.example"}, {"-bad.example.com", "bad-.example.com", "ex_ample.com", "bücher.example", ".example", "example.", "a..b", "xn--a-.example", "xn--ib9b.example"}, context.allocator},
		{.Idn_Hostname, {"example.com", "bücher.example", "xn--bcher-kva.example", "XN--BCHER-KVA.example", "日本語.jp"}, {string(bad_idn_utf8[:]), "ab--cd.example", "xn--abc-.example", "xn--bcher-kvb.example", "xn--ib9b.example", "xn--9999999999.example", "xn--ü-kva.example"}, context.allocator},
		{.Local_Time, {"00:00", "23:59", "12:34:56", "23:59:60", "08:09:10.123456789"}, {"", "12:30:00Z", "12:30:00+02:00", "24:00:00", "12:60", "12:34:56.", "2026-01-01", "2026-01-01T12:00:00"}, nil_a},
		{.Local_Date_Time, {"2026-12-18 12:30", "2026-12-18T12:30:00", "2026-12-18t12:30:00.5", "2026-12-18T12:30:00Z", "2026-12-18 12:30+02:00", "2024-02-29T23:59:60Z"}, {"", "2026-12-18", "12:30:00", "2023-02-29T12:00:00", "2026-12-18T24:00:00", "2026-12-18T12:30:00+25:00", "not-a-dt"}, nil_a},
	}
	for c in cases {
		for s in c.good { testing.expectf(t, fmt_ok(c.f, s, c.a), "expected valid %v: %q", c.f, s) }
		for s in c.bad { testing.expectf(t, !fmt_ok(c.f, s, c.a), "expected invalid %v: %q", c.f, s) }
	}

	// regex format + C1/>256B error message regression + OOM sweep
	testing.expect(t, fmt_ok(.Regex, `^[a-z]+\d{2,4}$`))
	testing.expect(t, fmt_ok(.Regex, `\p{Script=Greek}+`))
	testing.expect(t, !fmt_ok(.Regex, `[unclosed`))
	testing.expect(t, !fmt_ok(.Regex, `(`))
	long_grp := strings.concatenate({"(?<1", strings.repeat("a", 250, context.temp_allocator), ">x)"}, context.temp_allocator)
	long_cls := strings.concatenate({`\p{`, strings.repeat("A", 223, context.temp_allocator), `}`}, context.temp_allocator)
	for bad_re in ([]string{long_grp, long_cls}) {
		ok, oom := rules.format_valid(.Regex, bad_re)
		testing.expect(t, !ok && !oom)
	}
	big_valid_re := strings.repeat("(?:[a-z0-9]+)", 128, context.temp_allocator)
	big_invalid_re := strings.concatenate({big_valid_re, "[unclosed"}, context.temp_allocator)
	for pat in ([?]string{big_valid_re, big_invalid_re}) {
		p := pat
		sw := util.sweep_failures(regex_format_sweep, &p)
		testing.expectf(t, sw.bad == 0 && sw.refused > 0, "format_valid(.Regex, len=%d) sweep: %v", len(pat), sw)
	}
	free_all(context.temp_allocator)
}

// ---------------------------------------------------------------------------
// 6. format_idna.odin & uri.odin: CONTEXTJ/CONTEXTO/BiDi, URI/IRI/uri-template/uri_split
// ---------------------------------------------------------------------------

@(test)
idna_context_bidi_and_uri_iri_template :: proc(t: ^testing.T) {
	util.deadline(t)

	// CONTEXTO: middle dot U+00B7, Greek Keraia U+0375, Hebrew Geresh U+05F3 & Gershayim U+05F4
	testing.expect(t, fmt_ok(.Idn_Hostname, "l\u00B7l.example"))
	testing.expect(t, !fmt_ok(.Idn_Hostname, "a\u00B7b.example"))
	testing.expect(t, fmt_ok(.Idn_Hostname, "\u0375\u03B1.example"))
	testing.expect(t, !fmt_ok(.Idn_Hostname, "\u0375a.example"))
	testing.expect(t, fmt_ok(.Idn_Hostname, "\u05D0\u05F3.example"))
	testing.expect(t, !fmt_ok(.Idn_Hostname, "a\u05F3.example"))
	testing.expect(t, fmt_ok(.Idn_Hostname, "\u05D0\u05F4\u05D1.example"))
	testing.expect(t, !fmt_ok(.Idn_Hostname, "a\u05F4.example"))

	// U+30FB Katakana Middle Dot: requires Han/Hiragana/Katakana in the label
	testing.expect(t, fmt_ok(.Idn_Hostname, "a\u30FB漢.example"))
	testing.expect(t, !fmt_ok(.Idn_Hostname, "a\u30FBb.example"))
	// 45x U+30FB + Han fits in 63-byte Punycode and validates in linear time
	dots45 := strings.concatenate({strings.repeat("\u30FB", 45, context.temp_allocator), "漢.example"}, context.temp_allocator)
	testing.expect(t, fmt_ok(.Idn_Hostname, dots45))
	// 62x U+30FB + Han runs in linear time (punycode exceeds 63-byte label cap and rejects cleanly)
	dots62 := strings.concatenate({strings.repeat("\u30FB", 62, context.temp_allocator), "漢.example"}, context.temp_allocator)
	testing.expect(t, !fmt_ok(.Idn_Hostname, dots62))

	// Arabic-Indic (U+0660..0669) vs Extended Arabic-Indic (U+06F0..06F9) digit mixing
	testing.expect(t, fmt_ok(.Idn_Hostname, "\u0627\u0660\u0661.example"))
	testing.expect(t, fmt_ok(.Idn_Hostname, "\u0627\u06F0\u06F1.example"))
	testing.expect(t, !fmt_ok(.Idn_Hostname, "\u0627\u0660\u06F0.example"))

	// CONTEXTJ: ZWJ U+200D (after virama U+094D) and ZWNJ U+200C (after virama or Arabic dual-joining)
	testing.expect(t, fmt_ok(.Idn_Hostname, "\u0915\u094D\u200D\u0915.example"))
	testing.expect(t, !fmt_ok(.Idn_Hostname, "a\u200Db.example"))
	testing.expect(t, fmt_ok(.Idn_Hostname, "\u0915\u094D\u200C\u0915.example"))
	// Arabic dual-joining Beh (U+0628) + transparent Fatha (U+064E) + ZWNJ + Beh
	testing.expect(t, fmt_ok(.Idn_Hostname, "\u0628\u064E\u200C\u0628.example"))
	testing.expect(t, !fmt_ok(.Idn_Hostname, "a\u200Cb.example"))

	// Leading combining mark refused
	testing.expect(t, !fmt_ok(.Idn_Hostname, "\u0300a.example"))

	// RFC 5893 BiDi rules:
	// Valid RTL label + valid ASCII LTR label
	testing.expect(t, fmt_ok(.Idn_Hostname, "abc.\u05D0\u05D1"))
	// Valid RTL label with trailing NSM (U+05B0)
	testing.expect(t, fmt_ok(.Idn_Hostname, "\u05D0\u05D1\u05B0.example"))
	// Earlier ASCII label starting with digit (EN) fails Bidi Rule on 2nd pass when domain has RTL label
	testing.expect(t, !fmt_ok(.Idn_Hostname, "123.\u05D0\u05D1"))
	// Mixing LTR and RTL in one label refused
	testing.expect(t, !fmt_ok(.Idn_Hostname, "a\u05D0.example"))
	// Mixing EN (ASCII digit) and AN (Arabic-Indic digit) in one RTL label refused
	testing.expect(t, !fmt_ok(.Idn_Hostname, "\u06271\u0660.example"))

	// uri & uri-reference
	testing.expect(t, fmt_ok(.Uri, "https://user:pass@example.com:8080/a/b?x=1#frag"))
	testing.expect(t, fmt_ok(.Uri, "http://[v1.fe80::a+en1]/"))
	testing.expect(t, fmt_ok(.Uri, "http://[::1]:8080/"))
	testing.expect(t, !fmt_ok(.Uri, "/relative/path"))
	testing.expect(t, !fmt_ok(.Uri, "https://example.com/bad%2"))
	testing.expect(t, !fmt_ok(.Uri, "https://example.com:abc/"))
	testing.expect(t, !fmt_ok(.Uri, "https://bücher.example/über"))
	testing.expect(t, fmt_ok(.Uri_Reference, "/relative/path"))
	testing.expect(t, fmt_ok(.Uri_Reference, "#frag"))
	testing.expect(t, fmt_ok(.Uri_Reference, "a:b/c"))
	testing.expect(t, fmt_ok(.Uri_Reference, "./a:b"))
	testing.expect(t, !fmt_ok(.Uri_Reference, "1a:b"))

	// iri & iri-reference: iprivate allowed ONLY in query, invalid UTF-8 rejected
	testing.expect(t, fmt_ok(.Iri, "https://bücher.example/über?q=日本語"))
	testing.expect(t, fmt_ok(.Iri_Reference, "/über/straße"))
	testing.expect(t, fmt_ok(.Iri, "https://example.com/p?q=\uE000"))
	testing.expect(t, !fmt_ok(.Iri, "https://example.com/\uE000"))
	testing.expect(t, !fmt_ok(.Iri, "https://example.com/p#\uE000"))
	bad_iri := [?]u8{'h', 't', 't', 'p', ':', '/', '/', 'a', '/', 0xFF}
	testing.expect(t, !fmt_ok(.Iri, string(bad_iri[:])))
	testing.expect(t, !fmt_ok(.Iri_Reference, string(bad_iri[:])))

	// uri-template (including wasm32 32-bit overflow "{a:4294967297}" rejection)
	testing.expect(t, fmt_ok(.Uri_Template, "https://example.com/{id}/search{?q,lang}"))
	testing.expect(t, fmt_ok(.Uri_Template, "https://example.com/{+path:6}/{var:9999}/{list*}/{a%20b.c}"))
	testing.expect(t, fmt_ok(.Uri_Template, "https://example.com/\uE000/{id}"))
	testing.expect(t, !fmt_ok(.Uri_Template, "https://example.com/{unclosed"))
	testing.expect(t, !fmt_ok(.Uri_Template, "https://example.com/{var:0}"))
	testing.expect(t, !fmt_ok(.Uri_Template, "https://example.com/{var:01}"))
	testing.expect(t, !fmt_ok(.Uri_Template, "https://example.com/{var:10000}"))
	testing.expect(t, !fmt_ok(.Uri_Template, "{a:4294967297}"))
	testing.expect(t, !fmt_ok(.Uri_Template, "https://example.com/{var,}"))
	testing.expect(t, !fmt_ok(.Uri_Template, "https://example.com/{=reserved}"))
	testing.expect(t, !fmt_ok(.Uri_Template, "https://example.com/{a..b}"))
	testing.expect(t, fmt_ok(.Uri_Template, "https://example.com/it's/{id}"))
	testing.expect(t, fmt_ok(.Uri_Template, "http://example.com/home/'"))
	testing.expect(t, !fmt_ok(.Uri_Template, "https://example.com/bad\"quote/{id}"))
	testing.expect(t, !fmt_ok(.Uri_Template, string(bad_iri[:])))

	// uri_split: empty fragment/query flags vs absent
	u_full := rules.uri_split("https://user@host:80/a/b?q=1#frag")
	testing.expect(t, u_full.has_scheme && u_full.scheme == "https")
	testing.expect(t, u_full.has_authority && u_full.authority == "user@host:80")
	testing.expect_value(t, u_full.path, "/a/b")
	testing.expect(t, u_full.has_query && u_full.query == "q=1")
	testing.expect(t, u_full.has_fragment && u_full.fragment == "frag")

	u_empty_frag := rules.uri_split("http://a/b#")
	testing.expect(t, u_empty_frag.has_fragment && u_empty_frag.fragment == "" && u_empty_frag.path == "/b")
	u_no_frag := rules.uri_split("http://a/b")
	testing.expect(t, !u_no_frag.has_fragment && u_no_frag.fragment == "" && !u_no_frag.has_query)
	u_empty_q := rules.uri_split("http://a/b?")
	testing.expect(t, u_empty_q.has_query && u_empty_q.query == "" && !u_empty_q.has_fragment)
	free_all(context.temp_allocator)
}

// A leaf's pattern searches through its automaton unless the caller asks for none, so a step budget the backtracker
// runs out of still gets an answer.
@(test)
test_leaf_pattern_judges_through_an_automaton :: proc(t: ^testing.T) {
	util.deadline(t)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	alloc := mem.dynamic_arena_allocator(&arena)
	scratch, serr := regex.scratch_make(context.allocator)
	testing.expect_value(t, serr.kind, regex.Error_Kind.None)
	defer regex.scratch_destroy(&scratch)
	node := rules.Node{kinds = {.String}, rules = {pattern = `^(ab|cd)+$`}, array = -1, object = -1}
	leaf, refused, _ := rules.leaf_of(&node, {}, alloc)
	testing.expect_value(t, refused, "")
	testing.expect(t, leaf.pattern != nil && leaf.pattern.dfa != nil)
	fails, rerr := rules.judge_string(&leaf, "abcdabcdab", &scratch, steps = 1)
	testing.expect(t, fails == {} && rerr.kind == .None)
	fails, rerr = rules.judge_string(&leaf, "abcdabcdax", &scratch, steps = 1)
	testing.expect(t, fails == {.No_Match} && rerr.kind == .None)
	bare, _, _ := rules.leaf_of(&node, {}, alloc, automaton = false)
	testing.expect(t, bare.pattern != nil && bare.pattern.dfa == nil)
	fails, _ = rules.judge_string(&bare, "abcdabcdab", &scratch, steps = 1)
	testing.expect_value(t, fails, rules.Failures{.Pattern_Undecided})
}

// ---------------------------------------------------------------------------
// 7. Kind.Bytes, Layered IR primitives, and canonical clone_value / graft / clone_description
// ---------------------------------------------------------------------------

@(test)
test_bytes_kind_and_leaf :: proc(t: ^testing.T) {
	util.deadline(t)
	testing.expect(t, .Bytes in rules.EVERY_KIND)
	testing.expect(t, .Bytes not_in rules.EVERY_JSON_KIND)
	testing.expect_value(t, rules.EVERY_KIND - rules.EVERY_JSON_KIND, rules.Kinds{.Bytes})

	b1 := rules.Bytes([]u8{0xde, 0xad, 0xbe, 0xef})
	b2 := rules.Bytes([]u8{0xde, 0xad, 0xbe, 0xef})
	b3 := rules.Bytes([]u8{0xde, 0xad})
	testing.expect_value(t, rules.value_kind(b1), rules.Value_Kind.Bytes)

	eq1, e1 := rules.value_equal(b1, b2)
	testing.expect(t, e1 == nil && eq1)
	eq2, e2 := rules.value_equal(b1, b3)
	testing.expect(t, e2 == nil && !eq2)
	// Bytes and String with identical underlying bytes are distinct kinds.
	eq3, e3 := rules.value_equal(rules.Bytes(transmute([]u8)string("hi")), rules.Value("hi"))
	testing.expect(t, e3 == nil && !eq3)

	h1, he1 := rules.value_hash(b1)
	h2, he2 := rules.value_hash(b2)
	testing.expect(t, he1 == nil && he2 == nil && h1 == h2)

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	alloc := mem.dynamic_arena_allocator(&arena)

	enum_vals := [2]rules.Value{b1, rules.Value("hi")}
	n := rules.Node{
		kinds    = {.Bytes, .String},
		rules    = {min_length = 2, max_length = 4},
		has_enum = true,
		enum_of  = enum_vals[:],
		array    = -1,
		object   = -1,
	}
	l, refused, lerr := rules.leaf_of(&n, allocator = alloc)
	testing.expect(t, refused == "" && lerr == nil)
	testing.expect(t, rules.enum_has(&l, .Bytes, string(([]u8)(b1))))
	testing.expect(t, !rules.enum_has(&l, .String, string(([]u8)(b1))))
	testing.expect(t, rules.enum_has(&l, .String, "hi"))
	testing.expect(t, !rules.enum_has(&l, .Bytes, "hi"))
	testing.expect_value(t, rules.judge_bytes(&l, ([]u8)(b1)), rules.Failures{})
	testing.expect_value(t, rules.judge_bytes(&l, []u8{1}), rules.Failures{.Too_Short})
	testing.expect_value(t, rules.judge_bytes(&l, []u8{1, 2, 3, 4, 5}), rules.Failures{.Too_Long})
}

@(private = "file")
Clone_Sweep :: struct {
	val:  rules.Value,
	desc: ^rules.Description,
}

@(private = "file")
clone_value_sweep_fn :: proc(data: rawptr, a: runtime.Allocator) {
	v := (^rules.Value)(data)^
	cv, err := rules.clone_value(v, a, a)
	if err == nil {
		rules.value_destroy(&cv, a)
	}
}

@(private = "file")
clone_desc_sweep_fn :: proc(data: rawptr, a: runtime.Allocator) {
	s := (^Clone_Sweep)(data)
	cp, err := rules.clone_description(s.desc, a, a)
	if err == nil {
		rules.description_destroy(&cp)
	}
}

@(test)
test_clone_value_graft_and_clone_description :: proc(t: ^testing.T) {
	util.deadline(t)

	// Build a grouped-duplicate document (XML `.Group` semantics) with Bytes and non-finite Number.
	ds: Doc_Store
	defer doc_store_destroy(&ds)
	root := doc_open(&ds, .Object)
	doc_str(&ds, .Key, "item")
	doc_num(&ds, "1")
	doc_str(&ds, .Key, "item")
	doc_num(&ds, "2")
	doc_str(&ds, .Key, "raw")
	doc_bytes(&ds, transmute([]u8)string("bin"))
	doc_str(&ds, .Key, "inf")
	doc_num(&ds, "+Inf", MOCK_NUM_FLOAT_BIN)
	doc_str(&ds, .Key, "nan")
	doc_num(&ds, "NaN", MOCK_NUM_FLOAT_BIN)
	doc_close(&ds, root, 10, .Object)
	doc_finalize(&ds, &MOCK_GROUP_FMT)

	ref_val := rules.Value(rules.Node_Ref{doc = &ds.doc, node = root})
	cloned, cerr := rules.clone_value(ref_val, context.allocator, context.allocator)
	testing.expect_value(t, cerr, nil)
	defer rules.value_destroy(&cloned, context.allocator)

	// Verify `.Group` turned repeated "item" keys into a 2-element array, `.Bytes` preserved as Bytes,
	// and non-finite numbers preserved as f64.
	mv, is_obj := cloned.([]rules.Member_Value)
	testing.expect(t, is_obj && len(mv) == 4)
	if is_obj && len(mv) == 4 {
		testing.expect_value(t, mv[0].key, "item")
		arr, is_arr := mv[0].value.([]rules.Value)
		testing.expect(t, is_arr && len(arr) == 2)
		testing.expect_value(t, mv[1].key, "raw")
		_, is_bytes := mv[1].value.(rules.Bytes)
		testing.expect(t, is_bytes)
		testing.expect_value(t, mv[2].key, "inf")
		inf_f, is_inf := mv[2].value.(f64)
		testing.expect(t, is_inf && math.is_inf(inf_f, 1))
		testing.expect_value(t, mv[3].key, "nan")
		nan_f, is_nan := mv[3].value.(f64)
		testing.expect(t, is_nan && math.is_nan(nan_f))
	}

	// Full Description with roots, keys, scalar metadata, bases, uri, ext, anchors, names, and nested Values.
	src := rules.Description{
		allocator = context.allocator,
		root      = 0,
		uri       = "https://example.test/schema",
		ext       = rules.Sql_Table_Ext{schema_name = "app", table_name = "users"},
	}
	defer rules.description_destroy(&src)
	key_cols, _ := slice.clone([]string{"id"}, context.allocator)
	arr_keys, _ := slice.clone([]rules.Key_Constraint{{members = key_cols, primary = true}}, context.allocator)
	append(&src.arrays, rules.Array{items = 1, keys = arr_keys})
	members, _ := slice.clone([]rules.Member{{name = "id", node = 2, required = true}}, context.allocator)
	append(&src.objects, rules.Object{members = members, additional = rules.NONE, keys = rules.NONE})
	enum_slice, _ := slice.clone([]rules.Value{ref_val}, context.allocator)
	append(&src.nodes, rules.Node{kinds = {.Array}, array = 0, object = -1, title = "users_list"})
	append(&src.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0, title = "user"})
	append(&src.nodes, rules.Node{
		kinds    = {.Integer},
		array    = -1,
		object   = -1,
		scalar   = {kind = .Int64},
		has_enum = true,
		enum_of  = enum_slice,
		const_of = ref_val,
	})
	append(&src.anchors, rules.Anchor{name = "row", resource = 0, node = 1})
	src.names = make(map[rules.Node_Index]string, 4, context.allocator)
	src.names[1] = "user"
	append(&src.roots, rules.Named_Root{name = "users", node = 0}, rules.Named_Root{name = "user", node = 1})
	bsteps, _ := slice.clone([]tape.Step{tape.Name("properties"), tape.Name("id")}, context.allocator)
	btarget, _ := slice.clone([]tape.Step{tape.Name("$defs"), tape.Name("id_t")}, context.allocator)
	append(&src.bases, rules.Base{steps = bsteps, uri = "https://example.test/id", owner = "https://example.test/schema", target = btarget})

	// Clone description into an independent Description; verify every field survived & zero leaks on destroy.
	dup, derr := rules.clone_description(&src, context.allocator, context.allocator)
	testing.expect_value(t, derr, nil)
	defer rules.description_destroy(&dup)

	testing.expect_value(t, dup.root, rules.Node_Index(0))
	testing.expect_value(t, dup.uri, "https://example.test/schema")
	testing.expect_value(t, len(dup.nodes), 3)
	testing.expect_value(t, dup.nodes[2].scalar.kind, rules.Scalar_Kind.Int64)
	testing.expect_value(t, len(dup.arrays[0].keys), 1)
	testing.expect(t, dup.arrays[0].keys[0].primary && len(dup.arrays[0].keys[0].members) == 1 && dup.arrays[0].keys[0].members[0] == "id")
	testing.expect_value(t, len(dup.bases), 1)
	testing.expect_value(t, dup.bases[0].uri, "https://example.test/id")
	testing.expect_value(t, dup.bases[0].owner, "https://example.test/schema")
	testing.expect_value(t, len(dup.bases[0].target), 2)
	testing.expect_value(t, dup.bases[0].target[0], tape.Step(tape.Name("$defs")))
	testing.expect_value(t, dup.bases[0].target[1], tape.Step(tape.Name("id_t")))
	rnode, rfound := rules.NONE, false
	for r in dup.roots { if r.name == "user" { rnode, rfound = r.node, true; break } }
	testing.expect(t, rfound && rnode == 1)
	ext_sql, is_sql := dup.ext.(rules.Sql_Table_Ext)
	testing.expect(t, is_sql && ext_sql.schema_name == "app" && ext_sql.table_name == "users")

	// Shallow clone & destroy.
	sh, sh_err := rules.clone_description_shallow(&src, context.allocator)
	testing.expect_value(t, sh_err, nil)
	testing.expect_value(t, len(sh.nodes), 3)
	testing.expect_value(t, sh.names[1], "user")
	rules.description_destroy_shallow(&sh)

	// OOM sweeps proving zero leaks on any allocation failure in clone_value and clone_description.
	sw := Clone_Sweep{val = ref_val, desc = &src}
	res_v := util.sweep_failures(clone_value_sweep_fn, &ref_val)
	testing.expectf(t, res_v.bad == 0 && res_v.refused > 0, "clone_value OOM sweep: %v", res_v)
	res_d := util.sweep_failures(clone_desc_sweep_fn, &sw)
	testing.expectf(t, res_d.bad == 0 && res_d.refused > 0, "clone_description OOM sweep: %v", res_d)
}

@(test)
test_regressions_graft_none_wide_destroy_and_nil_allocator :: proc(t: ^testing.T) {
	util.deadline(t)

	// B1: graft must preserve Maybe(Node_Index)(NONE) rather than rebasing NONE + nb into nb - 1.
	into := rules.description_init(context.allocator)
	defer rules.description_destroy(&into)
	for _ in 0 ..< 5 {
		append(&into.nodes, rules.Node{kinds = {.Null}, array = -1, object = -1})
	}
	from := rules.description_init(context.allocator)
	defer rules.description_destroy(&from)
	dep_sl, _ := slice.clone([]rules.Dependent{{name = "d", node = rules.NONE}}, context.allocator)
	append(&from.arrays, rules.Array{items = rules.NONE, contains = rules.NONE})
	append(&from.objects, rules.Object{additional = rules.NONE, keys = rules.NONE, dependents = dep_sl})
	append(&from.nodes, rules.Node{
		kinds                  = rules.EVERY_KIND,
		array                  = 0,
		object                 = 0,
		not                    = rules.NONE,
		ref                    = rules.NONE,
		dynamic_ref            = rules.NONE,
		cond                   = {test = rules.NONE, then = rules.NONE, other = rules.NONE},
		unevaluated_items      = rules.NONE,
		unevaluated_properties = rules.NONE,
	})
	from.root = 0
	rebased, gerr := rules.graft(&into, &from)
	testing.expect(t, gerr == nil && rebased == 5)
	gn := &into.nodes[rebased]
	testing.expect_value(t, gn.not.?, rules.NONE)
	testing.expect_value(t, gn.ref.?, rules.NONE)
	testing.expect_value(t, gn.dynamic_ref.?, rules.NONE)
	testing.expect_value(t, gn.cond.test.?, rules.NONE)
	testing.expect_value(t, gn.cond.then.?, rules.NONE)
	testing.expect_value(t, gn.cond.other.?, rules.NONE)
	testing.expect_value(t, gn.unevaluated_items.?, rules.NONE)
	testing.expect_value(t, gn.unevaluated_properties.?, rules.NONE)
	testing.expect_value(t, into.arrays[0].contains.?, rules.NONE)
	testing.expect_value(t, into.objects[0].dependents[0].node.?, rules.NONE)

	// B2: value_destroy on a >64-element wide array under OOM teardown leaks nothing (zero heap allocs in value_destroy).
	wide_arr: [100]rules.Value
	for i in 0 ..< len(wide_arr) { wide_arr[i] = "wide-element" }
	wide_val: rules.Value = wide_arr[:]
	sw_wide := util.sweep_failures(clone_value_sweep_fn, &wide_val)
	testing.expectf(t, sw_wide.bad == 0 && sw_wide.refused > 0, "wide clone_value/value_destroy OOM sweep: %v", sw_wide)

	// B3/B5/B6: nil_allocator returns clean OOM errors without panicking across clone_value, leaf_of, program_of, branches, node_children.
	nil_a := mem.nil_allocator()
	_, e_str := rules.clone_value(rules.Value("hello"), nil_a, nil_a)
	testing.expect_value(t, e_str, runtime.Allocator_Error.Out_Of_Memory)
	_, e_arr := rules.clone_value(wide_val, nil_a, nil_a)
	testing.expect_value(t, e_arr, runtime.Allocator_Error.Out_Of_Memory)

	_, pe := rules.program_of(nil, "^[a-z]+$", nil_a, nil_a)
	testing.expect_value(t, pe.kind, regex.Error_Kind.Memory)

	b_nil, b_ok := rules.branches(&into, {0}, true, 16, nil_a, nil_a)
	testing.expect(t, !b_ok && b_nil == nil)
	ch_nil := make([dynamic]rules.Node_Index, nil_a)
	testing.expect_value(t, rules.node_children(&into, &into.nodes[0], &ch_nil, false), nil)
	ch_node := rules.Node{kinds = rules.EVERY_KIND, ref = 0, array = -1, object = -1}
	testing.expect_value(t, rules.node_children(&into, &ch_node, &ch_nil, false), runtime.Allocator_Error.Out_Of_Memory)
}
