package xml_tests

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/dsv"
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
		defer tape.destroy(&doc)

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
		defer tape.destroy(&doc)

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

	// Regression: an element carrying many attributes must materialize cleanly. `push_str`
	// used to call `grow_for` unconditionally per attribute piece, and `grow_for` doubles
	// capacity on every call, so `new_src` capacity exploded exponentially (~19 attributes
	// were enough to demand a multi-GiB reservation and fail with Out_Of_Memory).
	{
		sb := strings.builder_make(); defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "<r")
		for j in 0 ..< 100 {
			fmt.sbprintf(&sb, " a%d=\"v%d\"", j, j)
		}
		strings.write_string(&sb, ">text</r>")
		doc, berr := xml.build(transmute([]u8)strings.to_string(sb))
		testing.expect_value(t, berr, tape.Error(nil))
		defer tape.destroy(&doc)
		testing.expect_value(t, write.materialize_attrs(&doc), tape.Error(nil))
		out, _, werr := json.write(&doc, .Json)
		testing.expect_value(t, werr, json.Write_Error(nil))
		defer delete(out)
		testing.expect(t, strings.contains(string(out), `"@a0":"v0"`) && strings.contains(string(out), `"@a99":"v99"`) && strings.contains(string(out), `"#text":"text"`), string(out))
	}

	// OOM under `mem.nil_allocator()` leaves `doc` untouched with zero leaks.
	{
		src := `<r a="1"><c>hi</c></r>`
		doc, berr := xml.build(transmute([]u8)src)
		testing.expect_value(t, berr, tape.Error(nil))
		defer tape.destroy(&doc)
		orig_nodes := len(doc.nodes)
		orig_facts := len(doc.facts)

		err := write.materialize_attrs(&doc, mem.nil_allocator())
		testing.expect(t, err != nil)
		testing.expect_value(t, len(doc.nodes), orig_nodes)
		testing.expect_value(t, len(doc.facts), orig_facts)
		testing.expect(t, .Attribute in doc.present)
	}

	// C1: `.Held` XML document preserves `@attr` and `#text` via appended tail `Held_Span`.
	{
		doc, berr := xml.build(transmute([]u8)string(`<r a="1">hi</r>`))
		testing.expect_value(t, berr, tape.Error(nil))
		defer tape.destroy(&doc)
		shift :: u64(1000)
		for &n in doc.nodes { n.lo += shift }
		for &f in doc.facts { f.lo += shift }
		held_ext, herr := tape.ext_make(tape.Doc_Ext{held = []tape.Held_Span{{lo = shift, at = 0}}}, context.allocator)
		testing.expect_value(t, herr, nil)
		free(doc.ext, doc.allocator)
		doc.ext = held_ext
		doc.flags += {.Held}
		testing.expect_value(t, write.materialize_attrs(&doc), tape.Error(nil))
		out, _, werr := json.write(&doc, .Json)
		defer delete(out)
		testing.expect_value(t, werr, json.Write_Error(nil))
		testing.expect_value(t, string(out), `{"r":{"@a":"1","#text":"hi"}}`)
	}

	// C2: `.Undecodable` attribute returns `tape.Fault` and leaves `doc` untouched.
	{
		doc, berr := xml.build(transmute([]u8)string(`<r a="x">hi</r>`))
		testing.expect_value(t, berr, tape.Error(nil))
		defer tape.destroy(&doc)
		orig_nodes := len(doc.nodes)
		bad_fmt := doc.format^
		bad_fmt.decode = proc "contextless" (_: []u8, _: tape.Node, _: []u8, _: ^tape.Format_Ext) -> (string, bool) { return "", false }
		doc.format = &bad_fmt
		for &f in doc.facts { if f.kind == .Attribute { f.marks = {.Decodes} } }
		_, is_fault := write.materialize_attrs(&doc).(tape.Fault)
		testing.expect(t, is_fault && len(doc.nodes) == orig_nodes)
	}
}

@(test)
xml_write_at_attr_guards_ns_and_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Non-dematerialized `@` members must be refused (no stack underflow, no silent data loss).
	for bad in ([?]string{
		`{"@a":{"x":1}}`,
		`{"@a":"1"}`,
		`{"r":{"@":{"x":1}}}`,
		`{"r":{"@":"1"}}`,
		`{"r":{"@xmlns:p":""}}`,
		`{"r":{"@xmlns:p":null}}`,
	}) {
		jdoc, jerr := json.build(transmute([]u8)bad)
		testing.expectf(t, jerr == nil, "build %q: %v", bad, jerr)
		defer tape.destroy(&jdoc)
		out, _, werr := xml.write(&jdoc)
		defer delete(out)
		r, is_ref := werr.(xml.Refused)
		testing.expectf(t, is_ref && r.why == .No_Spelling, "%q: got err=%v out=%q", bad, werr, string(out))
	}

	// 2. Tabular CSV column starting with `@` is not dematerialized and must be refused.
	{
		cdoc, cerr := dsv.build(transmute([]u8)string("@a,b\n1,2\n"), .Csv)
		testing.expect_value(t, cerr, tape.Error(nil))
		defer tape.destroy(&cdoc)
		out, _, werr := xml.write(&cdoc, .Xml, {format = tape.Xml_Options{root = "rows"}})
		defer delete(out)
		r, is_ref := werr.(xml.Refused)
		testing.expectf(t, is_ref && r.why == .No_Spelling, "csv @a: got err=%v out=%q", werr, string(out))
	}

	// 3. Comments attached to a dematerialized `@attr` member are reported in `dropped`.
	{
		jdoc, jerr := json.build(transmute([]u8)string(`{"r":{/* attr note */ "@a":"1","b":"2"}}`), .Jsonc)
		testing.expect_value(t, jerr, tape.Error(nil))
		defer tape.destroy(&jdoc)
		out, dropped, werr := xml.write(&jdoc)
		defer delete(out)
		testing.expect_value(t, werr, xml.Write_Error(nil))
		testing.expect_value(t, string(out), `<r a="1"><b>2</b></r>`)
		testing.expect(t, .Comment in dropped, "comment on dematerialized @attr must be recorded in dropped")
	}

	// 4. Materialized XML documents with `@xmlns:p` + `@p:a` re-bind prefixes even with `s.xml == true`.
	{
		src := `<r xmlns:p="urn:x" p:a="1"><p:c p:b="2">hi</p:c></r>`
		xdoc, xerr := xml.build(transmute([]u8)src)
		testing.expect_value(t, xerr, tape.Error(nil))
		defer tape.destroy(&xdoc)
		testing.expect_value(t, write.materialize_attrs(&xdoc), tape.Error(nil))
		out, dropped, werr := xml.write(&xdoc)
		defer delete(out)
		testing.expect_value(t, werr, xml.Write_Error(nil))
		testing.expect_value(t, dropped, tape.Facts{})
		testing.expect_value(t, string(out), src)
		testing.expect_value(t, xml.validate(out), tape.Error(nil))
	}
}

@(test)
heap_sheet_archive_and_html_scripting_survive_ext_remap :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `materialize_attrs` on a doc with `.Heap` `sheet.archive` must transfer ownership cleanly without double-free.
	{
		src := `<r a="1">hi</r>`
		doc, berr := xml.build(transmute([]u8)src)
		testing.expect_value(t, berr, tape.Error(nil))
		defer tape.destroy(&doc)
		arch := make([]u8, 16, doc.allocator)
		for i in 0 ..< len(arch) { arch[i] = u8(i + 1) }
		ext_in := doc.ext^ if doc.ext != nil else tape.Doc_Ext{}
		ext_in.sheet = tape.Sheet_Map{archive = arch, archive_mode = .Heap}
		new_ext, herr := tape.ext_make(ext_in, doc.allocator)
		testing.expect_value(t, herr, nil)
		tape.destroy_ext(doc.ext, doc.allocator)
		doc.ext = new_ext
		testing.expect_value(t, write.materialize_attrs(&doc), tape.Error(nil))
		testing.expect(t, doc.ext != nil && doc.ext.sheet.archive_mode == .Heap && len(doc.ext.sheet.archive) == 16)
	}

	// 2. `group_members` (`remap_ext`) preserves `Html_Ext.scripting`.
	{
		nodes := []tape.Node{
			{kind = .Object, role = .Value, n = 5, spelling = 2},
			{kind = .String, role = .Key, lo = 0, n = 1},
			{kind = .String, role = .Value, lo = 1, n = 1},
			{kind = .String, role = .Key, lo = 0, n = 1},
			{kind = .String, role = .Value, lo = 2, n = 1},
		}
		ends := []tape.Html_End{{node = 0, end = 3}}
		hext, herr := tape.ext_make(tape.Doc_Ext{format = tape.Html_Ext{ends = ends, scripting = true}}, context.allocator)
		testing.expect_value(t, herr, nil)
		defer tape.destroy_ext(hext, context.allocator)
		hdoc := tape.Document{src = transmute([]u8)string("a12"), nodes = nodes, ext = hext}
		res, gerr := write.group_members(&hdoc, {remap_ext = true}, context.allocator, context.allocator)
		testing.expect_value(t, gerr, nil)
		defer {
			delete(res.nodes)
			delete(res.facts)
			delete(res.counts)
			delete(res.new_to_old)
			tape.destroy_ext(res.ext, context.allocator)
		}
		testing.expect(t, res.had_dup && res.ext != nil)
		hm, ok := res.ext.format.(tape.Html_Ext)
		testing.expect(t, ok && hm.scripting)
	}
}
