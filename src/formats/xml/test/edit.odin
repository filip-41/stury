package xml_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:formats/xml"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(private = "file")
XML_EDIT_OPS :: testkit.Edit_Ops{
	build = proc(_: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		return xml.build(src, .Xml, {}, a)
	},
	commit = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
		return xml.commit(ov, .Xml, opts, a)
	},
	commit_document = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
		return xml.commit_document(ov, .Xml, opts, a)
	},
}

@(private = "file")
xml_node :: proc(doc: ^tape.Document, names: ..string) -> tape.Node_Index {
	at := tape.ROOT
	for name in names {
		at, _ = tape.member({doc = doc}, at, name)
	}
	return at
}

@(private = "file")
xml_named_pair :: proc(doc: ^tape.Document, parent_name, child_name: string) -> (a, b: tape.Node_Index) {
	p := xml_node(doc, parent_name)
	c, _ := tape.named({doc = doc}, p, child_name)
	defer tape.destroy_children(&c)
	_, a, _ = tape.next_child({doc = doc}, &c)
	_, b, _ = tape.next_child({doc = doc}, &c)
	return
}

@(test)
xml_edit_preserves_attrs_pi_cdata_and_edits_attrs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `<?pi keep?><!-- lead --><root><a B='1' c="2">old</a><keep><![CDATA[raw <tag>]]></keep></root>`
	res, ok := testkit.run_edit(t, XML_EDIT_OPS, src, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		// Edit `<a>` text, update attribute `B` (preserving single quotes & case!), add `id`, delete `c`.
		ha, e1 := edit.set_path(ov, {tape.Name("root"), tape.Name("a")}, edit.val_string("new & safe"))
		testing.expect(t, e1 == nil)
		testing.expect(t, edit.set_fact(ov, ha, .Attribute, {"99"}, "B") == nil)
		testing.expect(t, edit.set_fact(ov, ha, .Attribute, {"x1"}, "id") == nil)
		testing.expect(t, edit.del_fact(ov, ha, .Attribute, "c") == nil)
	})
	if !ok {
		return
	}
	defer edit.destroy_commit_result(&res)
	got := string(res.bytes)
	testing.expect(t, strings.has_prefix(got, `<?pi keep?><!-- lead --><root>`))
	testing.expect(t, strings.contains(got, `<a B='99' id="x1">new &amp; safe</a>`))
	testing.expect(t, strings.contains(got, `<keep><![CDATA[raw <tag>]]></keep>`))
}

@(test)
xml_edit_reorder_self_closing_and_group1_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Reorder child elements & expand self-closing element.
	testkit.expect_edit(t, XML_EDIT_OPS, `<root><a/><b>2</b><c>3</c></root>`, `<root><c>3</c><b>2</b><a>1</a></root>`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("root"), tape.Name("a")}, edit.val_string("1"))
		testing.expect(t, e1 == nil)
		rh, _ := edit.handle_for_base(ov, xml_node(doc, "root"))
		testing.expect(t, edit.reorder(ov, rh, {2, 1, 0}) == nil)
	})

	// Group 1 refusals (must stay refused even under `reflow = true`!):
	// 1. XML comment containing `--`, 2. Invalid XML attr name, 3. Array as root, 4. Empty array on element.
	Ref_Case :: struct {
		kind:   edit.Refusal_Kind,
		mutate: testkit.Edit_Mutate_Proc,
	}
	for c in ([?]Ref_Case{
		{.Bad_Xml_Comment, proc(_: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			ha, _ := edit.handle_for_base(ov, xml_node(doc, "root", "a"))
			_ = edit.set_fact(ov, ha, .Comment, {"bad -- comment"})
		}},
		{.Bad_Name, proc(_: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			ha, _ := edit.handle_for_base(ov, xml_node(doc, "root", "a"))
			_ = edit.set_fact(ov, ha, .Attribute, {"v"}, "1bad")
		}},
		{.Root_Shape, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, _ := edit.ensure_root(ov)
			_ = edit.set(ov, rh, edit.val_array())
		}},
		{.Empty_Markup_Array, proc(_: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			ha, _ := edit.handle_for_base(ov, xml_node(doc, "root", "a"))
			_ = edit.set(ov, ha, edit.val_array())
		}},
	}) {
		testkit.expect_edit_refusal(t, XML_EDIT_OPS, `<root><a>1</a></root>`, c.mutate, .Format_Impossible, c.kind, {reflow = true})
	}
}

@(test)
xml_edit_qnames_dtd_attlist_root_foot_multi_insert_and_escapes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. QNames with `:` (`xmlns:ns`, `xml:lang`, `ns:item`), root `.Comment_Foot` after `</root>`, and `\r` / attr escapes.
	if res, ok := testkit.run_edit(t, XML_EDIT_OPS, `<root xmlns:ns="urn:test"><ns:item xml:lang="en">hi</ns:item></root>`, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		ha, e1 := edit.set_path(ov, {tape.Name("root"), tape.Name("ns:item")}, edit.val_string("line1\rline2"))
		testing.expect(t, e1 == nil)
		testing.expect(t, edit.set_fact(ov, ha, .Attribute, {"a\tb\nc\rd"}, "ns:attr") == nil)
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.set_fact(ov, root_h, .Comment_Foot, {"epilogue"}, padded = true) == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, `ns:attr="a&#9;b&#10;c&#13;d"`))
		testing.expect(t, strings.contains(got, `line1&#13;line2`))
		testing.expect(t, strings.has_suffix(got, `</root><!-- epilogue -->`))
	}

	// 2. DTD `<!ATTLIST>` defaulted attribute does NOT corrupt the DTD when setting that attribute explicitly on the element!
	if res, ok := testkit.run_edit(t, XML_EDIT_OPS, `<!DOCTYPE root [<!ATTLIST a role CDATA "def">]><root><a id="1">hi</a></root>`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ah, _ := edit.handle_for_base(ov, xml_node(doc, "root", "a"))
		testing.expect(t, edit.set_fact(ov, ah, .Attribute, {"custom"}, "role") == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, `<!ATTLIST a role CDATA "def">`))
		testing.expect(t, strings.contains(got, `<a id="1" role="custom">hi</a>`))
	}

	// 3. Multi-child replacement of self-closing `<p/>` expands `<p/>` ONCE cleanly!
	testkit.expect_edit(t, XML_EDIT_OPS, `<root><p/></root>`, `<root><p><a>1</a><b>2</b></p></root>`, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		ha, _ := edit.new_node(ov, edit.val_string("1"))
		hb, _ := edit.new_node(ov, edit.val_string("2"))
		entries := [2]edit.Object_Entry{{key = "a", value = ha}, {key = "b", value = hb}}
		_, e1 := edit.set_path(ov, {tape.Name("root"), tape.Name("p")}, edit.val_object(entries[:]))
		testing.expect(t, e1 == nil)
	})
}

@(test)
xml_edit_dtd_underflow_uris_delete_insert_and_text_reflow :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. DTD `<!ATTLIST>` default attribute + `In_Place` entity before/after shrinking element via `commit_document`:
	//    must NOT underflow `u64` offsets on nodes/facts sitting BEFORE a shrinking splice!
	if spliced, res, ok := testkit.run_edit_doc(t, XML_EDIT_OPS, `<!DOCTYPE root [<!ATTLIST b role CDATA "def"><!ENTITY e "long-expanded">]><root><a id="1">hi</a><b>&e;</b><c>after</c></root>`, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("root"), tape.Name("a")}, edit.val_string("x"))
		_, _ = edit.set_path(ov, {tape.Name("root"), tape.Name("c")}, edit.val_string("much-longer-after"))
	}); ok {
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		fresh, ferr := xml.build(res.bytes, .Xml)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
		for i in 0 ..< len(fresh.nodes) {
			testing.expect_value(t, spliced.nodes[i].lo, fresh.nodes[i].lo)
		}
	}

	// 2. Equal-count delete + insert attribute edit on element with `Markup_Ext.uris` (`xmlns:ns="urn:&amp;1"`):
	//    `tape.namespace(&spliced, ...)` must stay accurate!
	if spliced, res, ok := testkit.run_edit_doc(t, XML_EDIT_OPS, `<root xmlns:ns="urn:&amp;1"><ns:a old="drop" keep="yes">hi</ns:a></root>`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ah, _ := edit.handle_for_base(ov, xml_node(doc, "root", "ns:a"))
		testing.expect(t, edit.del_fact(ov, ah, .Attribute, "old") == nil)
		testing.expect(t, edit.set_fact(ov, ah, .Attribute, {"x1"}, "id") == nil)
	}); ok {
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		uri, pres := tape.namespace(&spliced, xml_node(&spliced, "root", "ns:a"))
		testing.expect_value(t, pres, tape.Presence.Found)
		testing.expect_value(t, uri, "urn:&1")
	}

	// 3. Delete + insert at index 0 with leading whitespace (`[lead, hi)` merged with `[lo, lo)`) -> no overlap!
	if res, ok := testkit.run_edit(t, XML_EDIT_OPS, "<root>\n  <a>1</a>\n  <b>2</b>\n</root>", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, xml_node(doc, "root"))
		testing.expect(t, edit.del_member(ov, rh, "a") == nil)
		_, _ = edit.insert_member(ov, rh, 0, "c", edit.val_string("3"))
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "<c>3</c>"))
		testing.expect(t, !strings.contains(string(res.bytes), "<a>1</a>"))
		chk, berr := xml.build(res.bytes, .Xml)
		testing.expect(t, berr == nil)
		tape.destroy_document(&chk)
	}

	// 4. XML element with `#text` runs reordered: refuses with `reflow = false`, succeeds and sets `rewritten` with `reflow = true`!
	reorder_mixed :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, xml_node(doc, "r"))
		testing.expect(t, edit.reorder(ov, rh, {1, 0, 3, 2}) == nil)
	}
	testkit.expect_edit_refusal(t, XML_EDIT_OPS, `<r>hello<a>1</a>world<b>2</b></r>`, reorder_mixed, .Layout_Conflict, .Layout_Reflow_Needed, {reflow = false})
	if res1, ok := testkit.run_edit(t, XML_EDIT_OPS, `<r>hello<a>1</a>world<b>2</b></r>`, reorder_mixed, {reflow = true}); ok {
		defer edit.destroy_commit_result(&res1)
		testing.expect_value(t, string(res1.bytes), `<r><a>1</a>hello<b>2</b>world</r>`)
		testing.expect(t, len(res1.rewritten) > 0)
	}
}

@(test)
xml_edit_grouped_array_preserves_order_and_attributes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Deleting the 3rd `<book>` interleaved after `<mag>` keeps `<book id="c" lang="en">` in place with its attributes.
	testkit.expect_edit(
		t, XML_EDIT_OPS,
		`<lib><book id="a" lang="en-GB" class="new old"><title>A</title><note/></book><mag id="b"/><book id="c" lang="en"><title>C</title></book><book id="d" lang="fr" data-x="a b"/></lib>`,
		`<lib><book id="a" lang="en-GB" class="new old"><title>A</title><note/></book><mag id="b"/><book id="c" lang="en"><title>C</title></book></lib>`,
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			c, _ := tape.named({doc = doc}, xml_node(doc, "lib"), "book")
			defer tape.destroy_children(&c)
			books: [dynamic]tape.Node_Index
			defer delete(books)
			for {
				_, vn, p := tape.next_child({doc = doc}, &c)
				if p != .Found { break }
				append(&books, vn)
			}
			testing.expect_value(t, len(books), 3)
			b0_h, _ := edit.handle_for_base(ov, books[0])
			ref0, _ := edit.new_node(ov, edit.val_base_ref(books[0]))
			ref1, _ := edit.new_node(ov, edit.val_base_ref(books[1]))
			testing.expect_value(t, edit.set(ov, b0_h, edit.val_array({ref0, ref1})), nil)
		},
	)

	// 2. Deleting the 1st `<book>` and editing an attribute on `<book id="c">` preserves `<mag>` and untargeted bytes.
	testkit.expect_edit(
		t, XML_EDIT_OPS,
		`<lib><book id="a"/><mag id="b"/><book id="c" lang="en"><title>C</title></book></lib>`,
		`<lib><mag id="b"/><book id="c" lang="de"><title>C</title></book></lib>`,
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			b0, b1 := xml_named_pair(doc, "lib", "book")
			b0_h, _ := edit.handle_for_base(ov, b0)
			ref1, _ := edit.new_node(ov, edit.val_base_ref(b1))
			testing.expect_value(t, edit.set_fact(ov, ref1, .Attribute, {"de"}, "lang"), nil)
			testing.expect_value(t, edit.set(ov, b0_h, edit.val_array({ref1})), nil)
		},
	)

	// 3. Reversing `[book1, book0]` preserves all attributes on moved `Base_Ref` elements.
	testkit.expect_edit(
		t, XML_EDIT_OPS,
		`<lib><book id="a" k="1">A</book><mag id="m"/><book id="c" lang="en"><title>C</title></book></lib>`,
		`<lib><book id="c" lang="en"><title>C</title></book><book id="a" k="1">A</book><mag id="m"/></lib>`,
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			b0, b1 := xml_named_pair(doc, "lib", "book")
			b0_h, _ := edit.handle_for_base(ov, b0)
			ref1, _ := edit.new_node(ov, edit.val_base_ref(b1))
			ref0, _ := edit.new_node(ov, edit.val_base_ref(b0))
			testing.expect_value(t, edit.set(ov, b0_h, edit.val_array({ref1, ref0})), nil)
		},
	)

	// 4. Attribute update + delete on self-closing element and combined child + attribute + delete edits on object element.
	testkit.expect_edit(t, XML_EDIT_OPS, "<r\n a = 'one'\n b=\"2\"/>\n", "<r\n b=\"3\"/>\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, xml_node(doc, "r"))
		testing.expect_value(t, edit.set_fact(ov, rh, .Attribute, {"3"}, "b"), nil)
		testing.expect_value(t, edit.del_fact(ov, rh, .Attribute, "a"), nil)
	})
	testkit.expect_edit(t, XML_EDIT_OPS, `<r k="v"><c/><d/></r>`, `<r k="w"><c>C</c></r>`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.handle_for_base(ov, xml_node(doc, "r"))
		_, _ = edit.set_member(ov, rh, "c", edit.val_string("C"))
		testing.expect_value(t, edit.set_fact(ov, rh, .Attribute, {"w"}, "k"), nil)
		testing.expect_value(t, edit.del_member(ov, rh, "d"), nil)
	})
}

@(test)
xml_edit_repeated_object_attrs_and_cdata_preservation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Attribute edit on repeated XML element wrapping child elements (both direct handle and grouped `Base_Ref`).
	rep_src := `<r><e id="1"><n>a</n></e><e id="2"><n>b</n></e></r>`
	rep_want := `<r><e id="1"><n>a</n></e><e id="3"><n>b</n></e></r>`
	testkit.expect_edit(t, XML_EDIT_OPS, rep_src, rep_want, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, e1 := xml_named_pair(doc, "r", "e")
		h1, _ := edit.handle_for_base(ov, e1)
		testing.expect_value(t, edit.set_fact(ov, h1, .Attribute, {"3"}, "id"), nil)
	})
	testkit.expect_edit(t, XML_EDIT_OPS, rep_src, rep_want, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		e0, e1 := xml_named_pair(doc, "r", "e")
		h0, _ := edit.handle_for_base(ov, e0)
		ref0, _ := edit.new_node(ov, edit.val_base_ref(e0))
		ref1, _ := edit.new_node(ov, edit.val_base_ref(e1))
		testing.expect_value(t, edit.set_fact(ov, ref1, .Attribute, {"3"}, "id"), nil)
		testing.expect_value(t, edit.set(ov, h0, edit.val_array({ref0, ref1})), nil)
	})

	// 2. Editing a child inside a replaced repeated element preserves untouched sibling CDATA and formatting verbatim!
	cdata_src := "<r>\n  <e>\n    <a>1</a>\n    <b><![CDATA[raw <tag>]]></b>\n  </e>\n  <e><a>2</a></e>\n</r>"
	testkit.expect_edit(
		t, XML_EDIT_OPS, cdata_src,
		"<r>\n  <e>\n    <a>9</a>\n    <b><![CDATA[raw <tag>]]></b>\n  </e>\n  <e><a>2</a></e>\n</r>",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			e0, _ := xml_named_pair(doc, "r", "e")
			b_n, _ := tape.member({doc = doc}, e0, "b")
			he0, _ := edit.handle_for_base(ov, e0)
			ha_new, _ := edit.new_node(ov, edit.val_string("9"))
			hb_ref, _ := edit.new_node(ov, edit.val_base_ref(b_n))
			entries := [2]edit.Object_Entry{{key = "a", value = ha_new}, {key = "b", value = hb_ref}}
			testing.expect_value(t, edit.set(ov, he0, edit.val_object(entries[:])), nil)
		},
	)
	if res2, ok := testkit.run_edit(t, XML_EDIT_OPS, cdata_src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		e0, _ := xml_named_pair(doc, "r", "e")
		b_n, _ := tape.member({doc = doc}, e0, "b")
		he0, _ := edit.handle_for_base(ov, e0)
		ha2, _ := edit.new_node(ov, edit.val_string("9"))
		hb2, _ := edit.new_node(ov, edit.val_base_ref(b_n))
		hc2, _ := edit.new_node(ov, edit.val_string("3"))
		entries := [3]edit.Object_Entry{{key = "a", value = ha2}, {key = "b", value = hb2}, {key = "c", value = hc2}}
		testing.expect_value(t, edit.set(ov, he0, edit.val_object(entries[:])), nil)
	}); ok {
		defer edit.destroy_commit_result(&res2)
		testing.expect(t, strings.contains(string(res2.bytes), `<a>9</a><b><![CDATA[raw <tag>]]></b><c>3</c>`))
	}
}

@(test)
xml_edit_refuses_invalid_utf8_and_nonchars_in_attrs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for bad in ([?]string{"bad\xff", "overlong\xc0\xaf", "surrogate\xed\xa0\x80", "nonchar\xef\xbf\xbe", "ctl\x01"}) {
		val := bad
		testkit.expect_edit_refusal(t, XML_EDIT_OPS, `<r a="ok">v</r>`, &val, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document, user: rawptr) {
			hr, _ := edit.handle_for_base(ov, xml_node(doc, "r"))
			testing.expect_value(t, edit.set_fact(ov, hr, .Attribute, {(^string)(user)^}, "a"), nil)
		}, .Format_Impossible, .Unspellable_Value)
	}
}

@(test)
xml_edit_materialized_child_attrs_escaped_and_validated :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `<r xmlns:ns="http://example.com"><ns:a ns:k="1 &amp; 2">old</ns:a></r>`

	// 1. Replacing a parent element with a new container holding a child whose attributes carry `<`, `&`, `"`, `\n`,
	// as well as untouched decoded XML attributes (`&amp;`) and QName tags/attrs, must escape all attributes validly.
	if res, ok := testkit.run_edit(t, XML_EDIT_OPS, src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		hr, _ := edit.handle_for_base(ov, xml_node(doc, "r"))
		ha_ref, _ := edit.new_node(ov, edit.val_base_ref(xml_node(doc, "r", "ns:a")))
		hb, _ := edit.new_node(ov, edit.val_string("hi"))
		testing.expect_value(t, edit.set_fact(ov, hb, .Attribute, {`a < b & "c"` + "\n"}, "ns:v"), nil)
		entries := [2]edit.Object_Entry{{key = "ns:a", value = ha_ref}, {key = "ns:b", value = hb}}
		testing.expect_value(t, edit.set(ov, hr, edit.val_object(entries[:])), nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, xml.validate(res.bytes), nil)
		testing.expectf(t, strings.contains(string(res.bytes), `ns:k="1 &amp; 2"`), "untouched entity attr: %s", string(res.bytes))
		testing.expectf(t, strings.contains(string(res.bytes), `ns:v="a &lt; b &amp; &quot;c&quot;&#10;"`), "edited attr: %s", string(res.bytes))
	}

	// 2. Invalid attribute name on a materialized child element must be refused with `.Bad_Name`.
	testkit.expect_edit_refusal(t, XML_EDIT_OPS, src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		hr, _ := edit.handle_for_base(ov, xml_node(doc, "r"))
		hc, _ := edit.new_node(ov, edit.val_string("x"))
		testing.expect_value(t, edit.set_fact(ov, hc, .Attribute, {"1"}, "bad attr"), nil)
		entries := [1]edit.Object_Entry{{key = "c", value = hc}}
		testing.expect_value(t, edit.set(ov, hr, edit.val_object(entries[:])), nil)
	}, .Format_Impossible, .Bad_Name)
}

@(test)
xml_edit_first_middle_last_attributes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Attr_Case :: struct {
		attr, val, want: string,
	}
	for tc in ([?]Attr_Case{
		{"x", "10", `<r><a x="10" y="2" z="3">t</a></r>`},
		{"y", "20", `<r><a x="1" y="20" z="3">t</a></r>`},
		{"z", "30", `<r><a x="1" y="2" z="30">t</a></r>`},
	}) {
		c := tc
		testkit.expect_edit(t, XML_EDIT_OPS, `<r><a x="1" y="2" z="3">t</a></r>`, c.want, &c, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document, user: rawptr) {
			tc := (^Attr_Case)(user)
			ha, _ := edit.handle_for_base(ov, xml_node(doc, "r", "a"))
			testing.expect_value(t, edit.set_fact(ov, ha, .Attribute, {tc.val}, tc.attr), nil)
		})
	}
}

@(test)
xml_edit_namespace_semantics_guard :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Ns_Case :: struct {
		src, attr, val: string,
		del:            bool,
	}
	// 1. Delete default `xmlns`, 2. Mutate default `xmlns`, 3. Rebind element `xmlns:p`, 4. Rebind attr `xmlns:p`.
	for tc in ([?]Ns_Case{
		{`<root xmlns="urn:x"><child/></root>`, "xmlns", "", true},
		{`<root xmlns="urn:x"><child/></root>`, "xmlns", "urn:y", false},
		{`<root xmlns:p="urn:1"><p:child/></root>`, "xmlns:p", "urn:2", false},
		{`<root xmlns:p="urn:1"><child p:a="1"/></root>`, "xmlns:p", "urn:2", false},
	}) {
		c := tc
		testkit.expect_edit_refusal(t, XML_EDIT_OPS, c.src, &c, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document, user: rawptr) {
			tc := (^Ns_Case)(user)
			hr, _ := edit.handle_for_base(ov, xml_node(doc, "root"))
			if tc.del {
				testing.expect_value(t, edit.del_fact(ov, hr, .Attribute, tc.attr), nil)
			} else {
				testing.expect_value(t, edit.set_fact(ov, hr, .Attribute, {tc.val}, tc.attr), nil)
			}
		}, .Format_Impossible, .Invalid_Result)
	}

	// 5. Adding and deleting unused `xmlns:p` still succeed.
	testkit.expect_edit(t, XML_EDIT_OPS, `<root xmlns:u="urn:old"><child/></root>`, `<root xmlns:v="urn:new"><child/></root>`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		hr, _ := edit.handle_for_base(ov, xml_node(doc, "root"))
		testing.expect_value(t, edit.del_fact(ov, hr, .Attribute, "xmlns:u"), nil)
		testing.expect_value(t, edit.set_fact(ov, hr, .Attribute, {"urn:new"}, "xmlns:v"), nil)
	})
}

@(test)
xml_edit_mixed_text_coalesce_and_attr_swap_reflow :: proc(t: ^testing.T) {
	testkit.deadline(t)

	del_b :: proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(t, edit.del_path(ov, {tape.Name("r"), tape.Name("p"), tape.Name("b")}), nil)
	}
	// 1. Deleting an element between adjacent `#text` runs verifies cleanly both with and without `reflow = true`.
	for reflow in ([?]bool{false, true}) {
		testkit.expect_edit(t, XML_EDIT_OPS, `<r><p>a<b>b</b>c</p></r>`, `<r><p>ac</p></r>`, del_b, {reflow = reflow})
	}
	// 2. Deleting an element between `#text` runs when another element survives.
	testkit.expect_edit(t, XML_EDIT_OPS, `<r><p>a<b>b</b>c<i>d</i></p></r>`, `<r><p>ac<i>d</i></p></r>`, del_b)

	// 3. Reversing repeated elements with attributes via cross-element `Base_Ref` moves attributes with elements
	//    while preserving sibling processing instructions byte-for-byte.
	for reflow in ([?]bool{false, true}) {
		testkit.expect_edit(
			t, XML_EDIT_OPS,
			`<r><?pi x?><v a="1">1</v><v a="2">2</v></r>`,
			`<r><?pi x?><v a="2">2</v><v a="1">1</v></r>`,
			proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
				it, p, _ := tape.children({doc = doc}, xml_node(doc, "r"), context.allocator, .Group)
				defer tape.destroy_children(&it)
				testing.expect_value(t, p, tape.Presence.Found)
				_, v0, _ := tape.next_child({doc = doc}, &it, .Group)
				_, v1, _ := tape.next_child({doc = doc}, &it, .Group)
				h0, _ := edit.handle_for_base(ov, v0)
				h1, _ := edit.handle_for_base(ov, v1)
				testing.expect_value(t, edit.set(ov, h0, edit.val_base_ref(v1)), nil)
				testing.expect_value(t, edit.set(ov, h1, edit.val_base_ref(v0)), nil)
			},
			{reflow = reflow},
		)
	}
}

@(test)
xml_edit_base_ref_moves_hoist_xmlns_and_verify :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Moving `<p:item>` from `<a xmlns:p="urn:one">` into `<b>` (no `xmlns:p`) hoists `xmlns:p="urn:one"`.
	src1 := `<root><a xmlns:p="urn:one"><p:item k="1">hi</p:item></a><b><keep/></b></root>`
	if d1, res1, ok1 := testkit.run_edit_doc(t, XML_EDIT_OPS, src1, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		item := xml_node(doc, "root", "a", "p:item")
		_, err := edit.set_path(ov, {tape.Name("root"), tape.Name("b"), tape.Name("p:item")}, edit.val_base_ref(item))
		testing.expect_value(t, err, nil)
	}); ok1 {
		defer tape.destroy_document(&d1)
		defer edit.destroy_commit_result(&res1)
		testing.expect_value(t, xml.validate(res1.bytes), nil)
		testing.expectf(t, strings.contains(string(res1.bytes), `xmlns:p="urn:one"`), "expected hoisted xmlns:p: %s", string(res1.bytes))
		moved_n := xml_node(&d1, "root", "b", "p:item")
		uri, pres := tape.namespace(&d1, moved_n)
		testing.expect_value(t, pres, tape.Presence.Found)
		testing.expect_value(t, uri, "urn:one")
	}

	// 2. Moving unprefixed `<item>` from `<a xmlns="urn:one" xmlns:q="urn:q">` into `<b xmlns="urn:two">` hoists both.
	src2 := `<root><a xmlns="urn:one" xmlns:q="urn:q"><item q:x="1"><sub/></item></a><b xmlns="urn:two"><keep/></b></root>`
	if d2, res2, ok2 := testkit.run_edit_doc(t, XML_EDIT_OPS, src2, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		item := xml_node(doc, "root", "a", "{urn:one}item")
		_, err := edit.set_path(ov, {tape.Name("root"), tape.Name("b"), tape.Name("item")}, edit.val_base_ref(item))
		testing.expect_value(t, err, nil)
	}); ok2 {
		defer tape.destroy_document(&d2)
		defer edit.destroy_commit_result(&res2)
		testing.expect_value(t, xml.validate(res2.bytes), nil)
		moved_item := xml_node(&d2, "root", "b", "{urn:one}item")
		uri, pres := tape.namespace(&d2, moved_item)
		testing.expect_value(t, pres, tape.Presence.Found)
		testing.expect_value(t, uri, "urn:one")
		sub_n, sub_p := tape.member({doc = &d2}, moved_item, "{urn:one}sub")
		testing.expect_value(t, sub_p, tape.Presence.Found)
		sub_uri, sub_np := tape.namespace(&d2, sub_n)
		testing.expect_value(t, sub_np, tape.Presence.Found)
		testing.expect_value(t, sub_uri, "urn:one")
	}

	// 3. Moving unprefixed `<item>` from no-namespace `<a>` into `<b xmlns="urn:two">` hoists `xmlns=""`.
	src3 := `<root><a><item>plain</item></a><b xmlns="urn:two"><keep/></b></root>`
	if d3, res3, ok3 := testkit.run_edit_doc(t, XML_EDIT_OPS, src3, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		item := xml_node(doc, "root", "a", "item")
		_, err := edit.set_path(ov, {tape.Name("root"), tape.Name("b"), tape.Name("item")}, edit.val_base_ref(item))
		testing.expect_value(t, err, nil)
	}); ok3 {
		defer tape.destroy_document(&d3)
		defer edit.destroy_commit_result(&res3)
		testing.expect_value(t, xml.validate(res3.bytes), nil)
		testing.expectf(t, strings.contains(string(res3.bytes), `xmlns=""`), "expected xmlns=\"\" undeclaration: %s", string(res3.bytes))
		moved_item := xml_node(&d3, "root", "b", "{}item")
		uri, pres := tape.namespace(&d3, moved_item)
		testing.expect_value(t, pres, tape.Presence.Missing)
		testing.expect_value(t, uri, "")
	}

	// 4. In-place replacement of `<b xmlns:p="urn:two"><p:item>old</p:item></b>` with `val_base_ref(a/p:item)` hoists `xmlns:p="urn:one"`.
	src4 := `<root><a xmlns:p="urn:one"><p:item><p:sub>ok</p:sub></p:item></a><b xmlns:p="urn:two"><p:item>old</p:item></b></root>`
	if d4, res4, ok4 := testkit.run_edit_doc(t, XML_EDIT_OPS, src4, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		a_item := xml_node(doc, "root", "a", "p:item")
		b_item := xml_node(doc, "root", "b", "p:item")
		hb, err := edit.handle_for_base(ov, b_item)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, edit.set(ov, hb, edit.val_base_ref(a_item)), nil)
	}); ok4 {
		defer tape.destroy_document(&d4)
		defer edit.destroy_commit_result(&res4)
		testing.expect_value(t, xml.validate(res4.bytes), nil)
		b_item := xml_node(&d4, "root", "b", "p:item")
		uri, pres := tape.namespace(&d4, b_item)
		testing.expect_value(t, pres, tape.Presence.Found)
		testing.expect_value(t, uri, "urn:one")
	}

	// 5. Moving `Base_Ref` inside a `val_object` wrapper also hoists and verifies.
	if d5, res5, ok5 := testkit.run_edit_doc(t, XML_EDIT_OPS, src1, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		item := xml_node(doc, "root", "a", "p:item")
		ih, herr := edit.new_node(ov, edit.val_base_ref(item))
		testing.expect_value(t, herr, nil)
		entries := [1]edit.Object_Entry{{key = "p:item", value = ih}}
		_, err := edit.set_path(ov, {tape.Name("root"), tape.Name("b"), tape.Name("wrap")}, edit.val_object(entries[:]))
		testing.expect_value(t, err, nil)
	}); ok5 {
		defer tape.destroy_document(&d5)
		defer edit.destroy_commit_result(&res5)
		testing.expect_value(t, xml.validate(res5.bytes), nil)
		moved_n := xml_node(&d5, "root", "b", "wrap", "p:item")
		uri, pres := tape.namespace(&d5, moved_n)
		testing.expect_value(t, pres, tape.Presence.Found)
		testing.expect_value(t, uri, "urn:one")
	}

	// 6. Moved `Base_Ref` that enters `.Container_Delta` (child added/edited) still hoists inherited `xmlns`.
	if d6, res6, ok6 := testkit.run_edit_doc(t, XML_EDIT_OPS, src4, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		a_item := xml_node(doc, "root", "a", "p:item")
		b_item := xml_node(doc, "root", "b", "p:item")
		hb, err := edit.handle_for_base(ov, b_item)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, edit.set(ov, hb, edit.val_base_ref(a_item)), nil)
		_, serr := edit.set_member(ov, hb, "p:extra", edit.val_string("delta"))
		testing.expect_value(t, serr, nil)
	}); ok6 {
		defer tape.destroy_document(&d6)
		defer edit.destroy_commit_result(&res6)
		testing.expect_value(t, xml.validate(res6.bytes), nil)
		b_item := xml_node(&d6, "root", "b", "p:item")
		uri, pres := tape.namespace(&d6, b_item)
		testing.expect_value(t, pres, tape.Presence.Found)
		testing.expect_value(t, uri, "urn:one")
		extra := xml_node(&d6, "root", "b", "p:item", "p:extra")
		extra_uri, extra_pres := tape.namespace(&d6, extra)
		testing.expect_value(t, extra_pres, tape.Presence.Found)
		testing.expect_value(t, extra_uri, "urn:one")
	}
}

@(test)
xml_edit_grouped_replace_drops_stale_attrs_and_fact_only_cdata :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Replacing grouped elements with fresh values (`len(tails_j) == 0`) drops stale attributes on `occ[0]`.
	testkit.expect_edit(
		t, XML_EDIT_OPS,
		`<r><item id="1" extra="a">One</item><item id="2">Two</item></r>`,
		`<r><item>X</item><item>Y</item></r>`,
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			i0, _ := xml_named_pair(doc, "r", "item")
			h0, _ := edit.handle_for_base(ov, i0)
			e0, _ := edit.new_node(ov, edit.val_string("X"))
			e1, _ := edit.new_node(ov, edit.val_string("Y"))
			testing.expect_value(t, edit.set(ov, h0, edit.val_array({e0, e1})), nil)
		},
	)

	// Replacing single base element with fresh array also drops stale attributes on `occ[0]`.
	testkit.expect_edit(
		t, XML_EDIT_OPS,
		`<r><item id="1">One</item></r>`,
		`<r><item>X</item><item>Y</item></r>`,
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			i0 := xml_node(doc, "r", "item")
			h0, _ := edit.handle_for_base(ov, i0)
			e0, _ := edit.new_node(ov, edit.val_string("X"))
			e1, _ := edit.new_node(ov, edit.val_string("Y"))
			testing.expect_value(t, edit.set(ov, h0, edit.val_array({e0, e1})), nil)
		},
	)

	// Fact-only edit on a CDATA element preserves CDATA verbatim and does not report subtree content edits.
	testkit.expect_edit(
		t, XML_EDIT_OPS,
		`<r><raw><![CDATA[<x>&y]]></raw></r>`,
		`<r><raw id="1"><![CDATA[<x>&y]]></raw></r>`,
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			rn := xml_node(doc, "r", "raw")
			hr, _ := edit.handle_for_base(ov, rn)
			testing.expect_value(t, edit.set_fact(ov, hr, .Attribute, {"1"}, "id"), nil)
			testing.expect(t, !edit.base_subtree_has_edits(ov, rn))
		},
	)

	// Cross-element Container_Delta `Base_Ref` syncs attribute additions/removals on `<a>`.
	testkit.expect_edit(
		t, XML_EDIT_OPS,
		`<r><a id="1" old="x"><n>1</n></a><b id="2" extra="y"><n>2</n></b></r>`,
		`<r><a id="2" extra="y"><n>9</n></a><b id="2" extra="y"><n>2</n></b></r>`,
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			an := xml_node(doc, "r", "a")
			bn := xml_node(doc, "r", "b")
			ha, _ := edit.handle_for_base(ov, an)
			testing.expect_value(t, edit.set(ov, ha, edit.val_base_ref(bn)), nil)
			_, serr := edit.set_member(ov, ha, "n", edit.val_string("9"))
			testing.expect_value(t, serr, nil)
		},
	)
	// G084-F03: attr update and delete round-trip without end_tag_end OOB panic.
	testkit.expect_edit(t, XML_EDIT_OPS, `<r a="1">x</r>`, `<r a="xy">x</r>`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		hr, _ := edit.handle_for_base(ov, xml_node(doc, "r"))
		testing.expect_value(t, edit.set_fact(ov, hr, .Attribute, {"xy"}, "a"), nil)
	})
	testkit.expect_edit(t, XML_EDIT_OPS, `<r a="1">x</r>`, `<r>x</r>`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		hr, _ := edit.handle_for_base(ov, xml_node(doc, "r"))
		testing.expect_value(t, edit.del_fact(ov, hr, .Attribute, "a"), nil)
	})
	// G175-F02: #text runs separated by a grouped-array element are not coalesced across the group.
	testkit.expect_edit(t, XML_EDIT_OPS, `<r>text<a>1</a>tail</r>`, `<r>text<a>x</a><a>y</a>tail</r>`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ha, _ := edit.handle_for_base(ov, xml_node(doc, "r", "a"))
		ex, _ := edit.new_node(ov, edit.val_string("x"))
		ey, _ := edit.new_node(ov, edit.val_string("y"))
		testing.expect_value(t, edit.set(ov, ha, edit.val_array({ex, ey})), nil)
	})
}

@(test)
xml_edit_preserves_numeric_entity_spellings :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.expect_edit(t, XML_EDIT_OPS, `<p>a&#8212;b</p>`, `<p>x&#8212;y &amp; z</p>`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		hp, _ := edit.handle_for_base(ov, xml_node(doc, "p"))
		testing.expect_value(t, edit.set(ov, hp, edit.val_string("x\u2014y & z")), nil)
	})
	testkit.expect_edit(t, XML_EDIT_OPS, `<p>a&#x2014;b</p>`, `<p>hello&#x2014;world</p>`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		hp, _ := edit.handle_for_base(ov, xml_node(doc, "p"))
		testing.expect_value(t, edit.set(ov, hp, edit.val_string("hello\u2014world")), nil)
	})
}
