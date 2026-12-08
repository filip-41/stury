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
	// Schema: {html: {head: null/object, body: {article: {title: string minLength 2, tag?: array of ^[a-z]+$, #text?: string}}}}
	d: rules.Description
	d.allocator = context.allocator
	defer rules.description_destroy(&d)

	title_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.String}, rules = {min_length = 2}, array = -1, object = -1})
	tag_item_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.String}, rules = {pattern = "^[a-z]+$"}, array = -1, object = -1})
	append(&d.arrays, rules.Array{items = tag_item_n})
	tag_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Array}, array = 0, object = -1})
	false_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {}, array = -1, object = -1})

	art_members := make([]rules.Member, 2)
	art_members[0] = {name = "title", node = title_n, required = true}
	art_members[1] = {name = "tag", node = tag_n}
	append(&d.objects, rules.Object{members = art_members, additional = false_n, keys = rules.NONE})
	art_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})

	body_members := make([]rules.Member, 1)
	body_members[0] = {name = "article", node = art_n, required = true}
	append(&d.objects, rules.Object{members = body_members, additional = false_n, keys = rules.NONE})
	body_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 1})

	any_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Null, .Object}, array = -1, object = -1})
	head_members := make([]rules.Member, 2)
	head_members[0] = {name = "head", node = any_n}
	head_members[1] = {name = "body", node = body_n, required = true}
	append(&d.objects, rules.Object{members = head_members, additional = false_n, keys = rules.NONE})
	html_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 2})

	root_members := make([]rules.Member, 1)
	root_members[0] = {name = "html", node = html_n, required = true}
	append(&d.objects, rules.Object{members = root_members, additional = false_n, keys = rules.NONE})
	root := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 3})
	d.root = root

	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	Case :: struct {
		input: string,
		valid: bool,
	}
	cases := [?]Case {
		{`<!DOCTYPE html><article><title>Dune</title><tag>scifi</tag><tag>classic</tag></article>`, true},
		{`<!DOCTYPE html><article><title>Dune</title><tag>scifi</tag></article>`, true},
		{`<!DOCTYPE html><article><title>X</title></article>`, false},
		{`<!DOCTYPE html><article><title>Dune</title><tag>BAD!</tag></article>`, false},
		{`<!DOCTYPE html><article><title>Dune</title><tag>scifi</tag><tag>BAD!</tag></article>`, false},
		{`<!DOCTYPE html><article><title>Dune</title><unknown>1</unknown></article>`, false},
	}
	for c in cases {
		src := transmute([]u8)c.input
		rs := html.check(src, &plan)
		sink_s: check.Sink
		check.sink_init(&sink_s)
		rss := html.check(src, &plan, .Html, {}, &sink_s)
		testkit.check_parity(t, &plan, html.reads(.Html), html.as(.Html), src, c.valid, rs, rss, &sink_s)
	}
}

@(test)
test_html_check_fragment_and_dups_refuse :: proc(t: ^testing.T) {
	testkit.deadline(t)
	d: rules.Description
	d.allocator = context.allocator
	defer rules.description_destroy(&d)

	str_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.String}, rules = {min_length = 2}, array = -1, object = -1})
	false_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {}, array = -1, object = -1})
	members := make([]rules.Member, 1)
	members[0] = {name = "title", node = str_n, required = true}
	append(&d.objects, rules.Object{members = members, additional = false_n, keys = rules.NONE})
	d.root = rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})

	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	ok_r := html.check_fragment(transmute([]u8)string(`<title>Hello</title>`), &plan)
	defer check.result_destroy(&ok_r)
	testing.expect_value(t, ok_r.valid, true)

	bad_r := html.check_fragment(transmute([]u8)string(`<title>Hi</title><title>Dupe</title>`), &plan, {}, {dups = .Refuse})
	defer check.result_destroy(&bad_r)
	testing.expect(t, !bad_r.valid && bad_r.err.kind == .Duplicate_Key)

	// Custom fragment `context_name = "tr"` preserves `<td>` (body context would drop it).
	d_tr: rules.Description
	d_tr.allocator = context.allocator
	defer rules.description_destroy(&d_tr)
	cell_n := rules.Node_Index(len(d_tr.nodes))
	append(&d_tr.nodes, rules.Node{kinds = {.String}, rules = {min_length = 2}, array = -1, object = -1})
	tr_false := rules.Node_Index(len(d_tr.nodes))
	append(&d_tr.nodes, rules.Node{kinds = {}, array = -1, object = -1})
	tr_members := make([]rules.Member, 1)
	tr_members[0] = {name = "td", node = cell_n, required = true}
	append(&d_tr.objects, rules.Object{members = tr_members, additional = tr_false, keys = rules.NONE})
	d_tr.root = rules.Node_Index(len(d_tr.nodes))
	append(&d_tr.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
	plan_tr, perr := check.compile(&d_tr)
	testing.expect_value(t, perr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan_tr)

	tr_ok := html.check_fragment(transmute([]u8)string(`<td>Hello</td>`), &plan_tr, {context_name = "tr"})
	defer check.result_destroy(&tr_ok)
	testing.expect_value(t, tr_ok.valid, true)

	tr_drop := html.check_fragment(transmute([]u8)string(`<td>Hello</td>`), &plan_tr)
	defer check.result_destroy(&tr_drop)
	testing.expect_value(t, tr_drop.valid, false)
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
		defer html.destroy(&d1)
		testing.expect_value(t, e1, tape.Error(tape.Bad_Option{"format"}))

		d2, e2 := html.build_fragment(frag, {}, opts)
		defer html.destroy(&d2)
		testing.expect_value(t, e2, tape.Error(tape.Bad_Option{"format"}))

		_, fe := html.find(frag, steps[:], .Fragment, opts = opts)
		testing.expect_value(t, fe, tape.Error(tape.Bad_Option{"format"}))

		sd, se := html.scan(frag, &dem, .Fragment, opts = opts)
		defer html.destroy(&sd)
		testing.expect_value(t, se, tape.Error(tape.Bad_Option{"format"}))

		_, _, we := tokens_of(string(src), .Html, opts)
		testing.expect_value(t, we, tape.Error(tape.Bad_Option{"format"}))

		recs := html.records_open(src, .Concatenated, .Html, opts)
		defer tape.destroy_records(&recs)
		testing.expect_value(t, recs.err, tape.Error(tape.Bad_Option{"format"}))
	}

	// `html.check` / `html.check_fragment` wire `xml_opts.infer` and refuse `xml_opts.arrays != .Auto`.
	// `<p>42</p>` is emitted as `.String` without `infer` (passes `{type: string}`) and as `.Number` with `infer` (fails `{type: string}`).
	d: rules.Description
	d.allocator = context.allocator
	defer rules.description_destroy(&d)
	str_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.String}, array = -1, object = -1})
	members := make([]rules.Member, 1)
	members[0] = {name = "p", node = str_n, required = true}
	append(&d.objects, rules.Object{members = members, additional = rules.NONE, keys = rules.NONE})
	d.root = rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})

	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	r_str := html.check_fragment(frag, &plan)
	defer check.result_destroy(&r_str)
	testing.expect_value(t, r_str.valid, true)

	r_inf := html.check_fragment(frag, &plan, xml_opts = {infer = true})
	defer check.result_destroy(&r_inf)
	testing.expect_value(t, r_inf.valid, false)

	r_bad_arr := html.check(src, &plan, xml_opts = {arrays = .Always})
	defer check.result_destroy(&r_bad_arr)
	testing.expect(t, !r_bad_arr.valid && r_bad_arr.err.kind == .Bad_Option && r_bad_arr.err.keyword == "format")

	r_bad_frag := html.check_fragment(frag, &plan, xml_opts = {arrays = .Schema})
	defer check.result_destroy(&r_bad_frag)
	testing.expect(t, !r_bad_frag.valid && r_bad_frag.err.kind == .Bad_Option && r_bad_frag.err.keyword == "format")
}
