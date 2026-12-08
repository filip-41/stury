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

	book_members := make([]rules.Member, 2)
	book_members[0] = {name = "title", node = title_n, required = true}
	book_members[1] = {name = "tag", node = tag_n}
	append(&d.objects, rules.Object{members = book_members, additional = false_n, keys = rules.NONE})

	book_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})

	root_members := make([]rules.Member, 1)
	root_members[0] = {name = "book", node = book_n, required = true}
	append(&d.objects, rules.Object{members = root_members, additional = false_n, keys = rules.NONE})

	root := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 1})
	d.root = root

	plan, cerr := check.compile(&d)
	testing.expect_value(t, cerr.kind, check.Error_Kind.None)
	defer check.plan_destroy(&plan)

	Case :: struct {
		input: string,
		valid: bool,
	}
	cases := [?]Case{
		{`<book><title>Dune</title><tag>scifi</tag><tag>classic</tag></book>`, true},
		{`<book><title>Dune</title><tag>scifi</tag></book>`, true},
		{`<!DOCTYPE book [<!ENTITY t "Foundation">]><book><title>&t;</title></book>`, true},
		{`<book><title>X</title></book>`, false},
		{`<book><title>Dune</title><tag>BAD!</tag></book>`, false},
		{`<book><title>Dune</title><tag>scifi</tag><tag>BAD!</tag></book>`, false},
		{`<book><title>Dune</title><unknown>1</unknown></book>`, false},
	}

	for c in cases {
		src := transmute([]u8)c.input
		r_s := xml.check(src, &plan)
		sink_s: check.Sink
		check.sink_init(&sink_s)
		r_ss := xml.check(src, &plan, .Xml, {}, &sink_s)
		testkit.check_parity(t, &plan, xml.reads(.Xml), xml.as(.Xml), src, c.valid, r_s, r_ss, &sink_s)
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
	defer xml.destroy(&good_doc)
	rg := check.check_value(rules.Node_Ref{doc = &good_doc, node = tape.ROOT}, &plan)
	defer check.result_destroy(&rg)
	testing.expect(t, rg.valid)

	// 2. Invalid attribute (`id="bad"`) MUST fail via `check_value(Node_Ref)` both at root and nested inside a `Member_Value`!
	bad_doc, berr := xml.build(transmute([]u8)string(`<item id="bad">42</item>`))
	testing.expect_value(t, berr, nil)
	defer xml.destroy(&bad_doc)
	rb_root := check.check_value(rules.Node_Ref{doc = &bad_doc, node = tape.ROOT}, &plan)
	defer check.result_destroy(&rb_root)
	testing.expect(t, !rb_root.valid)

	item_node, ip := xml.member({&bad_doc, nil}, tape.ROOT, "item")
	testing.expect_value(t, ip, tape.Presence.Found)
	nested := [1]rules.Member_Value{{key = "item", value = rules.Node_Ref{doc = &bad_doc, node = item_node}}}
	rb_nested := check.check_value(rules.Value(nested[:]), &plan)
	defer check.result_destroy(&rb_nested)
	testing.expect(t, !rb_nested.valid)
}
