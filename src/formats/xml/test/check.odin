// Streaming `xml.check` vs `check.check_document(xml.build)` parity (including DTD entities & grouped children).
package xml_tests

import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:testkit"
import "stury:formats/xml"

@(test)
test_xml_check_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Schema: {book: {title: string minLength 2, tag?: array of string matching ^[a-z]+$}}
	// Per stury's markup contract, repeated XML sibling elements group into an array in document order.
	plan := testkit.rules_compile_object_plan(t, {
		{name = "title", kinds = {.String}, rules = {min_length = 2}, required = true},
		{name = "tag", item_kinds = {.String}, item_rules = {pattern = "^[a-z]+$"}},
	}, wrappers = {"book"})
	defer check.plan_destroy(&plan)

	cases := [?]testkit.Check_Str_Case{
		{`<book><title>Dune</title><tag>scifi</tag><tag>classic</tag></book>`, true},
		{`<book><title>Dune</title><tag>scifi</tag></book>`, true},
		{`<!DOCTYPE book [<!ENTITY t "Foundation">]><book><title>&t;</title></book>`, true},
		{`<book><title>X</title></book>`, false},
		{`<book><title>Dune</title><tag>BAD!</tag></book>`, false},
		{`<book><title>Dune</title><tag>scifi</tag><tag>BAD!</tag></book>`, false},
		{`<book><title>Dune</title><unknown>1</unknown></book>`, false},
	}
	testkit.check_parity_cases(t, &plan, xml.reads(.Xml), xml.as(.Xml), cases[:], proc(src: []u8, p: ^check.Plan, s: ^check.Sink) -> check.Result {
		return xml.check(src, p, .Xml, {}, s)
	})

	// `opts.format` accepts `tape.Xml_Options` (with `arrays == .Auto`, `root == ""`) and refuses other format options.
	for bad_fmt in ([?]tape.Format_Options{tape.Dsv_Options{}, tape.Xml_Options{arrays = .Always}, tape.Xml_Options{root = "r"}}) {
		r_bad := xml.check(transmute([]u8)string(`<book><title>Dune</title></book>`), &plan, .Xml, {format = bad_fmt})
		testing.expect(t, !r_bad.valid && r_bad.err.kind == .Bad_Option && r_bad.err.keyword == "format")
		check.result_destroy(&r_bad)
	}
}

@(test)
test_check_value_xml_node_ref_preserves_format :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Schema: {item: integer with required XML attribute `id` matching `^[0-9]+$`}.
	d: rules.Description
	d.allocator = context.allocator
	defer rules.description_destroy(&d)

	id_attr_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.String}, rules = {pattern = "^[0-9]+$"}, array = -1, object = -1})
	attr_members := make([]rules.Member, 1)
	attr_members[0] = {name = "id", node = id_attr_n, required = true}
	attr_obj_idx := i32(len(d.objects))
	append(&d.objects, rules.Object{members = attr_members, additional = rules.NONE, keys = rules.NONE})

	item_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Integer}, array = -1, object = -1, attributes = attr_obj_idx + 1})

	root_members := make([]rules.Member, 1)
	root_members[0] = {name = "item", node = item_n, required = true}
	root_obj_idx := i32(len(d.objects))
	append(&d.objects, rules.Object{members = root_members, additional = rules.NONE, keys = rules.NONE})
	d.root = rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = root_obj_idx})

	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	// 1. Valid XML doc: scalar `<item id="12">42</item>` coerces `"42"` to integer and validates `@id`.
	good_doc, gerr := xml.build(transmute([]u8)string(`<item id="12">42</item>`))
	testing.expect_value(t, gerr, nil)
	defer tape.destroy(&good_doc)
	rg := check.check_value(rules.Node_Ref{doc = &good_doc, node = tape.ROOT}, &plan)
	defer check.result_destroy(&rg)
	testing.expect(t, rg.valid)

	// 2. Invalid attribute (`id="bad"`) MUST fail via `check_value(Node_Ref)` both at root and nested inside a `Member_Value`!
	bad_doc, berr := xml.build(transmute([]u8)string(`<item id="bad">42</item>`))
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&bad_doc)
	rb_root := check.check_value(rules.Node_Ref{doc = &bad_doc, node = tape.ROOT}, &plan)
	defer check.result_destroy(&rb_root)
	testing.expect(t, !rb_root.valid)

	item_node, ip := tape.member({&bad_doc, nil}, tape.ROOT, "item")
	testing.expect_value(t, ip, tape.Presence.Found)
	nested := [1]rules.Member_Value{{key = "item", value = rules.Node_Ref{doc = &bad_doc, node = item_node}}}
	rb_nested := check.check_value(rules.Value(nested[:]), &plan)
	defer check.result_destroy(&rb_nested)
	testing.expect(t, !rb_nested.valid)

	// G165-F03 / R1-C4: root `Node_Ref` rejects `doc.partial != nil` via `check_document_node`.
	part_doc := good_doc
	part_err: tape.Partial
	part_doc.partial = &part_err
	rp := check.check_value(rules.Node_Ref{doc = &part_doc, node = tape.ROOT}, &plan)
	defer check.result_destroy(&rp)
	testing.expect(t, !rp.valid && rp.err.kind == .Unsupported)

	// G165-F02: nested XML `Node_Ref` keeps XML's `.Group` default for repeated `<tag>`.
	p_grp := testkit.rules_compile_object_plan(t, {{name = "tag", item_kinds = {.String}, required = true}}, wrappers = {"book"})
	defer check.plan_destroy(&p_grp)
	g_doc, gd_err := xml.build(transmute([]u8)string(`<book><tag>a</tag><tag>b</tag></book>`))
	testing.expect_value(t, gd_err, nil)
	defer tape.destroy(&g_doc)
	book_node, bp := tape.member({&g_doc, nil}, tape.ROOT, "book")
	testing.expect_value(t, bp, tape.Presence.Found)
	rg_nested := check.check_value(rules.Value([]rules.Member_Value{{key = "book", value = rules.Node_Ref{doc = &g_doc, node = book_node}}}), &p_grp)
	defer check.result_destroy(&rg_nested)
	testing.expect(t, rg_nested.valid)
}
