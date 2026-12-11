package xml_tests

import "core:mem"
import "core:testing"
import "stury:formats/json"
import "stury:formats/xml"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:testkit"

@(test)
materialize_attrs_xml_shapes_comments_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Case :: struct {
		xml_src:   string,
		want_json: string,
	}
	cases := [?]Case{
		{`<r a="1"><c>hi</c></r>`, `{"r":{"@a":"1","c":"hi"}}`},
		{`<r a="1" b="2">hi</r>`, `{"r":{"@a":"1","@b":"2","#text":"hi"}}`},
		{`<r a="1"/>`, `{"r":{"@a":"1"}}`},
		{`<r a="x &amp; y" b=""><c d="1">v1</c><c d="2">v2</c></r>`, `{"r":{"@a":"x & y","@b":"","c":[{"@d":"1","#text":"v1"},{"@d":"2","#text":"v2"}]}}`},
		{`<r><c>plain</c></r>`, `{"r":{"c":"plain"}}`},
	}

	for tc in cases {
		doc, berr := xml.build(transmute([]u8)tc.xml_src)
		testing.expectf(t, berr == nil, "build %q failed: %v", tc.xml_src, berr)
		defer xml.destroy(&doc)

		merr := write.materialize_attrs(&doc)
		testing.expectf(t, merr == nil, "materialize_attrs %q failed: %v", tc.xml_src, merr)
		testing.expect(t, .Attribute not_in doc.present, tc.xml_src)

		out, dropped, werr := json.write(&doc, .Json)
		testing.expectf(t, werr == nil, "json.write %q failed: %v", tc.xml_src, werr)
		defer delete(out)
		testing.expect(t, .Attribute not_in dropped, tc.xml_src)
		testing.expect_value(t, string(out), tc.want_json)
	}

	// Comments stay preserved on remapped nodes while `.Attribute` is removed.
	{
		src := `<!-- top --><r a="1"><!-- inner -->hi</r>`
		doc, berr := xml.build(transmute([]u8)src)
		testing.expect_value(t, berr, tape.Error(nil))
		defer xml.destroy(&doc)

		testing.expect_value(t, write.materialize_attrs(&doc), tape.Error(nil))
		testing.expect(t, .Attribute not_in doc.present)
		testing.expect(t, .Comment in doc.present)
		out, dropped, werr := json.write(&doc, .Json)
		testing.expect_value(t, werr, json.Write_Error(nil))
		defer delete(out)
		testing.expect(t, .Attribute not_in dropped)
		testing.expect(t, .Comment in dropped)
		testing.expect_value(t, string(out), `{"r":{"@a":"1","#text":"hi"}}`)
	}

	// OOM under `mem.nil_allocator()` leaves `doc` untouched with zero leaks.
	{
		src := `<r a="1"><c>hi</c></r>`
		doc, berr := xml.build(transmute([]u8)src)
		testing.expect_value(t, berr, tape.Error(nil))
		defer xml.destroy(&doc)
		orig_nodes := len(doc.nodes)
		orig_facts := len(doc.facts)

		err := write.materialize_attrs(&doc, mem.nil_allocator())
		testing.expect(t, err != nil)
		testing.expect_value(t, len(doc.nodes), orig_nodes)
		testing.expect_value(t, len(doc.facts), orig_facts)
		testing.expect(t, .Attribute in doc.present)
	}
}
