// Streaming `html.check` and `html.check_fragment` parity against `schema/check.check_document(html.build)`.
package html_tests

import "core:testing"
import "stury:formats/html"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit"

@(test)
test_html_check_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Schema: {html: {head?: null/object, body: {article: {title: string minLength 2, tag?: array of ^[a-z]+$}}}}
	d: rules.Description
	d.allocator = context.allocator
	defer rules.description_destroy(&d)

	false_n := testkit.rules_add_false(&d)
	title_n := testkit.rules_add_scalar(&d, {.String}, {min_length = 2})
	tag_n := testkit.rules_add_array(&d, testkit.rules_add_scalar(&d, {.String}, {pattern = "^[a-z]+$"}))
	art_n := testkit.rules_add_object(&d, {{name = "title", node = title_n, required = true}, {name = "tag", node = tag_n}}, false_n)
	body_n := testkit.rules_add_object(&d, {{name = "article", node = art_n, required = true}}, false_n)
	any_n := testkit.rules_add_scalar(&d, {.Null, .Object})
	html_n := testkit.rules_add_object(&d, {{name = "head", node = any_n}, {name = "body", node = body_n, required = true}}, false_n)
	d.root = testkit.rules_add_object(&d, {{name = "html", node = html_n, required = true}}, false_n)

	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	cases := [?]testkit.Check_Str_Case{
		{`<!DOCTYPE html><article><title>Dune</title><tag>scifi</tag><tag>classic</tag></article>`, true},
		{`<!DOCTYPE html><article><title>Dune</title><tag>scifi</tag></article>`, true},
		{`<!DOCTYPE html><article><title>X</title></article>`, false},
		{`<!DOCTYPE html><article><title>Dune</title><tag>BAD!</tag></article>`, false},
		{`<!DOCTYPE html><article><title>Dune</title><tag>scifi</tag><tag>BAD!</tag></article>`, false},
		{`<!DOCTYPE html><article><title>Dune</title><unknown>1</unknown></article>`, false},
	}
	testkit.check_parity_cases(t, &plan, html.reads(.Html), html.as(.Html), cases[:], proc(src: []u8, p: ^check.Plan, s: ^check.Sink) -> check.Result {
		return html.check(src, p, .Html, {}, s)
	})
}

@(test)
test_html_check_fragment_and_dups_refuse :: proc(t: ^testing.T) {
	testkit.deadline(t)
	plan := testkit.rules_compile_object_plan(t, {{name = "title", kinds = {.String}, rules = {min_length = 2}, required = true}})
	defer check.plan_destroy(&plan)

	ok_r := html.check_fragment(transmute([]u8)string(`<title>Hello</title>`), &plan)
	defer check.result_destroy(&ok_r)
	testing.expect_value(t, ok_r.valid, true)

	bad_r := html.check_fragment(transmute([]u8)string(`<title>Hi</title><title>Dupe</title>`), &plan, {}, {dups = .Refuse})
	defer check.result_destroy(&bad_r)
	testing.expect(t, !bad_r.valid && bad_r.err.kind == .Duplicate_Key)

	// Custom fragment `context_name = "tr"` preserves `<td>` (body context would drop it).
	plan_tr := testkit.rules_compile_object_plan(t, {{name = "td", kinds = {.String}, rules = {min_length = 2}, required = true}})
	defer check.plan_destroy(&plan_tr)

	tr_ok := html.check_fragment(transmute([]u8)string(`<td>Hello</td>`), &plan_tr, {context_name = "tr"})
	defer check.result_destroy(&tr_ok)
	testing.expect_value(t, tr_ok.valid, true)

	tr_drop := html.check_fragment(transmute([]u8)string(`<td>Hello</td>`), &plan_tr)
	defer check.result_destroy(&tr_drop)
	testing.expect_value(t, tr_drop.valid, false)

	tr_dup := html.check_fragment(transmute([]u8)string(`<td>a</td><td>b</td>`), &plan_tr, {context_name = "tr"}, {dups = .Refuse})
	defer check.result_destroy(&tr_dup)
	testing.expect(t, !tr_dup.valid && tr_dup.err.kind == .Duplicate_Key && tr_dup.err.keyword == "duplicateKey")
}

@(test)
test_html_rejects_xml_arrays_and_wires_check_infer :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := transmute([]u8)string(`<!DOCTYPE html><html><body><p>42</p></body></html>`)
	frag := transmute([]u8)string(`<p>42</p>`)
	bad_opts := [2]tape.Options{
		{format = tape.Xml_Options{arrays = .Always}},
		{format = tape.Xml_Options{arrays = .Schema}},
	}
	steps := [?]tape.Step{tape.Name("p")}
	paths := [?][]tape.Step{steps[:]}
	dem, derr := tape.demand_of(paths[:])
	testing.expect_value(t, derr, nil)
	defer tape.destroy_demand(&dem)

	for opts in bad_opts {
		testing.expect_value(t, html.validate(src, .Html, opts), tape.Error(tape.Bad_Option{"format"}))
		testing.expect_value(t, html.validate_fragment(frag, {}, opts), tape.Error(tape.Bad_Option{"format"}))

		d1, e1 := html.build(src, .Html, opts)
		defer tape.destroy(&d1)
		testing.expect_value(t, e1, tape.Error(tape.Bad_Option{"format"}))

		d2, e2 := html.build_fragment(frag, {}, opts)
		defer tape.destroy(&d2)
		testing.expect_value(t, e2, tape.Error(tape.Bad_Option{"format"}))

		sd, se := html.scan(frag, &dem, .Fragment, opts = opts)
		defer tape.destroy(&sd)
		testing.expect_value(t, se, tape.Error(tape.Bad_Option{"format"}))

		_, _, we := tokens_of(string(src), .Html, opts)
		testing.expect_value(t, we, tape.Error(tape.Bad_Option{"format"}))

		recs := html.records_open(src, .Concatenated, .Html, opts)
		defer tape.destroy_records(&recs)
		testing.expect_value(t, recs.err, tape.Error(tape.Bad_Option{"format"}))
	}

	// `html.check` / `html.check_fragment` wire `xml_opts.infer` and refuse `xml_opts.arrays != .Auto`.
	// `<p>42</p>` is emitted as `.String` without `infer` (passes `{type: string}`) and as `.Number` with `infer` (fails `{type: string}`).
	plan := testkit.rules_compile_object_plan(t, {{name = "p", kinds = {.String}, required = true}}, allow_additional = true)
	defer check.plan_destroy(&plan)

	r_str := html.check_fragment(frag, &plan)
	defer check.result_destroy(&r_str)
	testing.expect_value(t, r_str.valid, true)

	r_inf := html.check_fragment(frag, &plan, opts = {format = tape.Xml_Options{infer = true}})
	defer check.result_destroy(&r_inf)
	testing.expect_value(t, r_inf.valid, false)

	for bad_fmt in ([?]tape.Format_Options{tape.Dsv_Options{}, tape.Xml_Options{arrays = .Always}, tape.Xml_Options{root = "r"}}) {
		r_bad_arr := html.check(src, &plan, opts = {format = bad_fmt})
		testing.expect(t, !r_bad_arr.valid && r_bad_arr.err.kind == .Bad_Option && r_bad_arr.err.keyword == "format")
		check.result_destroy(&r_bad_arr)
	}

	r_bad_frag := html.check_fragment(frag, &plan, opts = {format = tape.Xml_Options{arrays = .Schema}})
	defer check.result_destroy(&r_bad_frag)
	testing.expect(t, !r_bad_frag.valid && r_bad_frag.err.kind == .Bad_Option && r_bad_frag.err.keyword == "format")
}

@(test)
test_html_validate_all_warnings_and_hard_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Valid HTML yields 0 warnings and nil hard error.
	ws_ok, err_ok := html.validate_all(transmute([]u8)string(`<!DOCTYPE html><html><head><title>ok</title></head><body><p>hi</p></body></html>`))
	defer delete(ws_ok)
	testing.expect_value(t, err_ok, nil)
	testing.expect_value(t, len(ws_ok), 0)

	// Malformed HTML collects parse errors as warnings without failing.
	ws_bad, err_bad := html.validate_all(transmute([]u8)string(`<div><p>unclosed</span>`))
	defer delete(ws_bad)
	testing.expect_value(t, err_bad, nil)
	testing.expect(t, len(ws_bad) >= 2)

	// Fragment mode works cleanly.
	ws_frag, err_frag := html.validate_all(transmute([]u8)string(`<div>hi</span>`), .Fragment)
	defer delete(ws_frag)
	testing.expect_value(t, err_frag, nil)
	testing.expect(t, len(ws_frag) >= 1)

	// Option and budget errors remain hard errors even in warn mode.
	ws_opt, err_opt := html.validate_all(transmute([]u8)string(`<p>ok</p>`), .Html, {format = tape.Xml_Options{arrays = .Always}})
	defer delete(ws_opt)
	testing.expect_value(t, err_opt, tape.Error(tape.Bad_Option{"format"}))

	ws_b, err_b := html.validate_all(transmute([]u8)string(`<div><p>a</p><p>b</p></div>`), .Fragment, {budget = {steps = 1}})
	defer delete(ws_b)
	exc, is_exc := err_b.(tape.Exceeded)
	testing.expect(t, is_exc && exc.kind == .Steps)
}
