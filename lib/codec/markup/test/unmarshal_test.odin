package markup_test

import "core:testing"
import "stury:lib/codec/markup"
import "stury:lib/core/tape"
import testkit "stury:test/util"

// Cyclic pointer/union types must terminate cleanly in `can_be_list` and `fill_attr_value` during `unmarshal_document`.
@(test)
test_doc_unmarshal_cyclic_types_terminate :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Cyc_Union :: union { ^Cyc_Union, string }
	Cyc_Maybe :: union { ^Cyc_Maybe }
	Mut_A :: union { ^Mut_B }
	Mut_B :: union { ^Mut_A }
	Cyc_List_First :: union { []string, ^Cyc_List_First }

	cfg := markup.Unmarshal_Config{tag = "xml", rules = &MOCK_RULES}

	// 1. `can_be_list` on struct fields with cyclic pointer-union types (`U :: union { ^U }`, `Node :: union { ^Node, string }`, mutual cycle).
	{
		src := transmute([]u8)string("nameok")
		nodes := [?]tape.Node{
			{lo = 0, n = 3, kind = .Object, role = .Value, spelling = 1},
			{lo = 0, n = 4, kind = .String, role = .Key},
			{lo = 4, n = 2, kind = .String, role = .Value},
		}
		doc := tape.Document{src = src, format = &MOCK_XML_FMT, nodes = nodes[:]}

		S_Maybe :: struct { cyc: ^Cyc_Maybe `xml:"cyc"`, name: string `xml:"name"` }
		sm: S_Maybe
		err := markup.unmarshal_document(&doc, &sm, S_Maybe, {borrow_strings = true}, {}, cfg, context.allocator, context.allocator, context.allocator)
		testing.expectf(t, err == nil && sm.name == "ok", "S_Maybe failed: %v", err)

		S_Union :: struct { node: Cyc_Union `xml:"node"`, name: string `xml:"name"` }
		su: S_Union
		err = markup.unmarshal_document(&doc, &su, S_Union, {borrow_strings = true}, {}, cfg, context.allocator, context.allocator, context.allocator)
		testing.expectf(t, err == nil && su.name == "ok", "S_Union failed: %v", err)

		S_Mut :: struct { a: Mut_A `xml:"a"`, name: string `xml:"name"` }
		smut: S_Mut
		err = markup.unmarshal_document(&doc, &smut, S_Mut, {borrow_strings = true}, {}, cfg, context.allocator, context.allocator, context.allocator)
		testing.expectf(t, err == nil && smut.name == "ok", "S_Mut failed: %v", err)
	}

	// 2. `can_be_list` still discovers list arms past a cyclic union arm (`[]string` alongside `^Cyc_List_First`).
	{
		src := transmute([]u8)string("itemab")
		nodes := [?]tape.Node{
			{lo = 0, n = 5, kind = .Object, role = .Value, spelling = 2},
			{lo = 0, n = 4, kind = .String, role = .Key},
			{lo = 4, n = 1, kind = .String, role = .Value},
			{lo = 0, n = 4, kind = .String, role = .Key},
			{lo = 5, n = 1, kind = .String, role = .Value},
		}
		doc := tape.Document{src = src, format = &MOCK_XML_FMT, nodes = nodes[:]}

		// `can_be_list` pops arms LIFO, so `^Cyc_List_First` is explored first and `[]string` is found past the cycle.
		S_List_First :: struct { item: Cyc_List_First `xml:"item"` }
		slf: S_List_First
		err := markup.unmarshal_document(&doc, &slf, S_List_First, {borrow_strings = true}, {}, cfg, context.allocator, context.allocator, context.allocator)
		testing.expectf(t, err == nil, "S_List_First failed: %v", err)
		if items, ok := slf.item.([]string); ok {
			testing.expect(t, len(items) == 2 && items[0] == "a" && items[1] == "b")
			delete(items)
		} else {
			testing.expect(t, false, "expected []string variant")
		}
	}

	// 3. `fill_attr_value` on cyclic nullable single-variant union/pointer attributes returns Bad_Option{"type"} without leaking.
	{
		src := transmute([]u8)string(`a="42"`)
		nodes := [?]tape.Node{
			{lo = 0, n = 1, kind = .Null, role = .Value},
		}
		facts := [?]tape.Fact{
			{lo = 0, n = u32(len(src)), node = 0, kind = .Attribute, spelling = 1},
		}
		doc := tape.Document{src = src, format = &MOCK_XML_FMT, nodes = nodes[:], facts = facts[:], present = {.Attribute}}

		Attr_Ptr :: struct { a: ^Cyc_Maybe `xml:"a"` }
		ap: Attr_Ptr
		err := markup.unmarshal_document(&doc, &ap, Attr_Ptr, {}, {}, cfg, context.allocator, context.allocator, context.allocator)
		testing.expect_value(t, err, tape.Error(tape.Bad_Option{"type"}))
		testing.expect_value(t, ap.a, nil)

		Attr_Maybe :: struct { a: Cyc_Maybe `xml:"a"` }
		am: Attr_Maybe
		err = markup.unmarshal_document(&doc, &am, Attr_Maybe, {}, {}, cfg, context.allocator, context.allocator, context.allocator)
		testing.expect_value(t, err, tape.Error(tape.Bad_Option{"type"}))
		testing.expect_value(t, am.a, nil)

		Attr_Mut :: struct { a: Mut_A `xml:"a"` }
		amut: Attr_Mut
		err = markup.unmarshal_document(&doc, &amut, Attr_Mut, {}, {}, cfg, context.allocator, context.allocator, context.allocator)
		testing.expect_value(t, err, tape.Error(tape.Bad_Option{"type"}))
		testing.expect_value(t, amut.a, nil)

		// Legitimate double pointer `^^int` still works cleanly.
		Attr_Double :: struct { a: ^^int `xml:"a"` }
		ad: Attr_Double
		err = markup.unmarshal_document(&doc, &ad, Attr_Double, {}, {}, cfg, context.allocator, context.allocator, context.allocator)
		testing.expectf(t, err == nil && ad.a != nil && ad.a^ != nil && ad.a^^ == 42, "Attr_Double failed: %v", err)
		if ad.a != nil {
			free(ad.a^)
			free(ad.a)
		}
	}
}
