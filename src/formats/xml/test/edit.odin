package xml_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"
import "stury:formats/xml"

@(test)
xml_edit_preserves_attrs_pi_cdata_and_edits_attrs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string(`<?pi keep?><!-- lead --><root><a B='1' c="2">old</a><keep><![CDATA[raw <tag>]]></keep></root>`)
	doc, err := xml.build(src, .Xml, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: xml.Overlay
	testing.expect(t, xml.edit_init(&ov, &doc, alloc) == nil)
	defer xml.edit_destroy(&ov)

	// Edit `<a>` text, update attribute `B` (preserving single quotes & case!), add `id`, delete `c`.
	ha, e1 := edit.set_path(&ov, {tape.Name("root"), tape.Name("a")}, edit.val_string("new & safe"))
	testing.expect(t, e1 == nil)
	testing.expect(t, edit.set_fact(&ov, ha, .Attribute, {"99"}, "B") == nil)
	testing.expect(t, edit.set_fact(&ov, ha, .Attribute, {"x1"}, "id") == nil)
	testing.expect(t, edit.del_fact(&ov, ha, .Attribute, "c") == nil)

	res, cerr := xml.commit(&ov, nil, {}, alloc)
	testing.expect(t, cerr == nil)
	defer edit.destroy_commit_result(&res)

	got := string(res.bytes)
	testing.expect(t, strings.has_prefix(got, `<?pi keep?><!-- lead --><root>`))
	testing.expect(t, strings.contains(got, `<a B='99' id="x1">new &amp; safe</a>`))
	testing.expect(t, strings.contains(got, `<keep><![CDATA[raw <tag>]]></keep>`))
}

@(test)
xml_edit_reorder_self_closing_and_group1_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Reorder child elements & expand self-closing element.
	{
		src := transmute([]u8)string(`<root><a/><b>2</b><c>3</c></root>`)
		doc, err := xml.build(src, .Xml, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect(t, xml.edit_init(&ov, &doc, alloc) == nil)
		defer xml.edit_destroy(&ov)

		_, e1 := edit.set_path(&ov, {tape.Name("root"), tape.Name("a")}, edit.val_string("1"))
		testing.expect(t, e1 == nil)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "root")
		rh, _ := edit.handle_for_base(&ov, rn)
		testing.expect(t, edit.reorder(&ov, rh, {2, 1, 0}) == nil)

		res, cerr := xml.commit(&ov, nil, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `<root><c>3</c><b>2</b><a>1</a></root>`)
	}

	// Group 1 refusals (must stay refused even under `reflow = true`!):
	// 1. XML comment containing `--`
	// 2. Invalid XML attribute/element name
	// 3. Array as document root
	// 4. Empty array on element
	{
		src := transmute([]u8)string(`<root><a>1</a></root>`)
		doc, err := xml.build(src, .Xml, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		// `--` in comment
		ov1: xml.Overlay
		testing.expect(t, xml.edit_init(&ov1, &doc, alloc) == nil)
		defer xml.edit_destroy(&ov1)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "root")
		an, _ := tape.member(tape.Reader{doc = &doc}, rn, "a")
		ha1, _ := edit.handle_for_base(&ov1, an)
		_ = edit.set_fact(&ov1, ha1, .Comment, {"bad -- comment"})
		_, ec := xml.commit(&ov1, nil, {reflow = true}, alloc)
		rc, okc := ec.(edit.Refusal)
		testing.expect(t, okc && rc.kind == .Bad_Xml_Comment && rc.group == .Format_Impossible)

		// Invalid XML attribute name
		ov2: xml.Overlay
		testing.expect(t, xml.edit_init(&ov2, &doc, alloc) == nil)
		defer xml.edit_destroy(&ov2)
		ha2, _ := edit.handle_for_base(&ov2, an)
		_ = edit.set_fact(&ov2, ha2, .Attribute, {"v"}, "1bad")
		_, en := xml.commit(&ov2, nil, {reflow = true}, alloc)
		rn2, okn := en.(edit.Refusal)
		testing.expect(t, okn && rn2.kind == .Bad_Name && rn2.group == .Format_Impossible)

		// Array as document root
		ov3: xml.Overlay
		testing.expect(t, xml.edit_init(&ov3, &doc, alloc) == nil)
		defer xml.edit_destroy(&ov3)
		rh3, _ := edit.ensure_root(&ov3)
		_ = edit.set(&ov3, rh3, edit.val_array())
		_, er := xml.commit(&ov3, nil, {reflow = true}, alloc)
		rr3, okr := er.(edit.Refusal)
		testing.expect(t, okr && rr3.kind == .Root_Shape && rr3.group == .Format_Impossible)

		// Empty array on element
		ov4: xml.Overlay
		testing.expect(t, xml.edit_init(&ov4, &doc, alloc) == nil)
		defer xml.edit_destroy(&ov4)
		ha4, _ := edit.handle_for_base(&ov4, an)
		_ = edit.set(&ov4, ha4, edit.val_array())
		_, ea := xml.commit(&ov4, nil, {reflow = true}, alloc)
		ra4, oka := ea.(edit.Refusal)
		testing.expect(t, oka && ra4.kind == .Empty_Markup_Array && ra4.group == .Format_Impossible)
	}
}

@(test)
xml_edit_qnames_dtd_attlist_root_foot_multi_insert_and_escapes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. QNames with `:` (`xmlns:ns`, `xml:lang`, `ns:item`), root `.Comment_Foot` after `</root>`, and `\r` / attr escapes.
	{
		src := transmute([]u8)string(`<root xmlns:ns="urn:test"><ns:item xml:lang="en">hi</ns:item></root>`)
		doc, err := xml.build(src, .Xml, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect(t, xml.edit_init(&ov, &doc, alloc) == nil)
		defer xml.edit_destroy(&ov)

		ha, e1 := edit.set_path(&ov, {tape.Name("root"), tape.Name("ns:item")}, edit.val_string("line1\rline2"))
		testing.expect(t, e1 == nil)
		testing.expect(t, edit.set_fact(&ov, ha, .Attribute, {"a\tb\nc\rd"}, "ns:attr") == nil)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.set_fact(&ov, root_h, .Comment_Foot, {"epilogue"}, padded = true) == nil)

		res, cerr := xml.commit(&ov, nil, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, `ns:attr="a&#9;b&#10;c&#13;d"`))
		testing.expect(t, strings.contains(got, `line1&#13;line2`))
		testing.expect(t, strings.has_suffix(got, `</root><!-- epilogue -->`))
	}

	// 2. DTD `<!ATTLIST>` defaulted attribute does NOT corrupt the DTD when setting that attribute explicitly on the element!
	{
		src := transmute([]u8)string(`<!DOCTYPE root [<!ATTLIST a role CDATA "def">]><root><a id="1">hi</a></root>`)
		doc, err := xml.build(src, .Xml, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect(t, xml.edit_init(&ov, &doc, alloc) == nil)
		defer xml.edit_destroy(&ov)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "root")
		an, _ := tape.member(tape.Reader{doc = &doc}, rn, "a")
		ah, _ := edit.handle_for_base(&ov, an)
		testing.expect(t, edit.set_fact(&ov, ah, .Attribute, {"custom"}, "role") == nil)

		res, cerr := xml.commit(&ov, nil, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, `<!ATTLIST a role CDATA "def">`))
		testing.expect(t, strings.contains(got, `<a id="1" role="custom">hi</a>`))
	}

	// 3. Multi-child replacement of self-closing `<p/>` expands `<p/>` ONCE cleanly!
	{
		src := transmute([]u8)string(`<root><p/></root>`)
		doc, err := xml.build(src, .Xml, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect(t, xml.edit_init(&ov, &doc, alloc) == nil)
		defer xml.edit_destroy(&ov)
		ha, _ := edit.new_node(&ov, edit.val_string("1"))
		hb, _ := edit.new_node(&ov, edit.val_string("2"))
		entries := [2]edit.Object_Entry{{key = "a", value = ha}, {key = "b", value = hb}}
		_, e1 := edit.set_path(&ov, {tape.Name("root"), tape.Name("p")}, edit.val_object(entries[:]))
		testing.expect(t, e1 == nil)

		res, cerr := xml.commit(&ov, nil, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `<root><p><a>1</a><b>2</b></p></root>`)
	}
}

@(test)
xml_edit_dtd_underflow_uris_delete_insert_and_text_reflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. DTD `<!ATTLIST>` default attribute + `In_Place` entity before/after shrinking element via `commit_document`:
	//    must NOT underflow `u64` offsets on nodes/facts sitting BEFORE a shrinking splice!
	{
		src := transmute([]u8)string(`<!DOCTYPE root [<!ATTLIST b role CDATA "def"><!ENTITY e "long-expanded">]><root><a id="1">hi</a><b>&e;</b><c>after</c></root>`)
		doc, err := xml.build(src, .Xml, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect(t, xml.edit_init(&ov, &doc, alloc) == nil)
		defer xml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("root"), tape.Name("a")}, edit.val_string("x"))
		_, _ = edit.set_path(&ov, {tape.Name("root"), tape.Name("c")}, edit.val_string("much-longer-after"))

		spliced, res, cerr := xml.commit_document(&ov, nil, {}, alloc)
		testing.expect(t, cerr == nil)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)

		fresh, ferr := xml.build(res.bytes, .Xml, {}, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
		for i in 0 ..< len(fresh.nodes) {
			testing.expect_value(t, spliced.nodes[i].lo, fresh.nodes[i].lo)
		}
	}

	// 2. Equal-count delete + insert attribute edit on element with `Markup_Ext.uris` (`xmlns:ns="urn:&amp;1"`):
	//    `xml.namespace(&spliced, ...)` must stay accurate!
	{
		src := transmute([]u8)string(`<root xmlns:ns="urn:&amp;1"><ns:a old="drop" keep="yes">hi</ns:a></root>`)
		doc, err := xml.build(src, .Xml, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect(t, xml.edit_init(&ov, &doc, alloc) == nil)
		defer xml.edit_destroy(&ov)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "root")
		an, _ := tape.member(tape.Reader{doc = &doc}, rn, "ns:a")
		ah, _ := edit.handle_for_base(&ov, an)
		testing.expect(t, edit.del_fact(&ov, ah, .Attribute, "old") == nil)
		testing.expect(t, edit.set_fact(&ov, ah, .Attribute, {"x1"}, "id") == nil)

		spliced, res, cerr := xml.commit_document(&ov, nil, {}, alloc)
		testing.expect(t, cerr == nil)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)

		srn, _ := tape.member(tape.Reader{doc = &spliced}, tape.ROOT, "root")
		san, _ := tape.member(tape.Reader{doc = &spliced}, srn, "ns:a")
		uri, pres := xml.namespace(&spliced, san)
		testing.expect_value(t, pres, tape.Presence.Found)
		testing.expect_value(t, uri, "urn:&1")
	}

	// 3. Delete + insert at index 0 with leading whitespace (`[lead, hi)` merged with `[lo, lo)`) -> no overlap!
	{
		src := transmute([]u8)string("<root>\n  <a>1</a>\n  <b>2</b>\n</root>")
		doc, err := xml.build(src, .Xml, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect(t, xml.edit_init(&ov, &doc, alloc) == nil)
		defer xml.edit_destroy(&ov)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "root")
		rh, _ := edit.handle_for_base(&ov, rn)
		testing.expect(t, edit.del_member(&ov, rh, "a") == nil)
		_, _ = edit.insert_member(&ov, rh, 0, "c", edit.val_string("3"))

		res, cerr := xml.commit(&ov, nil, {}, alloc)
		testing.expectf(t, cerr == nil, "XML del+ins at 0 failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "<c>3</c>"))
		testing.expect(t, !strings.contains(string(res.bytes), "<a>1</a>"))
		chk, berr := xml.build(res.bytes, .Xml, {}, alloc)
		testing.expect(t, berr == nil)
		tape.destroy_document(&chk)
	}

	// 4. XML element with `#text` runs reordered: refuses with `reflow = false`, succeeds and sets `rewritten` with `reflow = true`!
	{
		src := transmute([]u8)string(`<r>hello<a>1</a>world<b>2</b></r>`)
		doc, err := xml.build(src, .Xml, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect(t, xml.edit_init(&ov, &doc, alloc) == nil)
		defer xml.edit_destroy(&ov)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "r")
		rh, _ := edit.handle_for_base(&ov, rn)
		testing.expect(t, edit.reorder(&ov, rh, {1, 0, 3, 2}) == nil)

		res0, cerr0 := xml.commit(&ov, nil, {reflow = false}, alloc)
		edit.destroy_commit_result(&res0)
		ref, is_ref := cerr0.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Layout_Reflow_Needed)

		res1, cerr1 := xml.commit(&ov, nil, {reflow = true}, alloc)
		testing.expectf(t, cerr1 == nil, "XML reflow reorder failed: %v", cerr1)
		defer edit.destroy_commit_result(&res1)
		testing.expect_value(t, string(res1.bytes), `<r><a>1</a>hello<b>2</b>world</r>`)
		testing.expect(t, len(res1.rewritten) > 0)
	}
}

@(test)
xml_edit_grouped_array_preserves_order_and_attributes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	// 1. Deleting the 3rd `<book>` interleaved after `<mag>` keeps `<book id="c" lang="en">` in place with its attributes.
	{
		src := `<lib><book id="a" lang="en-GB" class="new old"><title>A</title><note/></book><mag id="b"/><book id="c" lang="en"><title>C</title></book><book id="d" lang="fr" data-x="a b"/></lib>`
		doc, err := xml.build(transmute([]u8)src, .Xml, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)

		lib_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "lib")
		c, _ := tape.named(tape.Reader{doc = &doc}, lib_n, "book")
		defer tape.destroy_children(&c)
		books: [dynamic]tape.Node_Index
		defer delete(books)
		for {
			_, vn, p := tape.next_child(tape.Reader{doc = &doc}, &c)
			if p != .Found { break }
			append(&books, vn)
		}
		testing.expect_value(t, len(books), 3)

		b0_h, _ := edit.handle_for_base(&ov, books[0])
		ref0, _ := edit.new_node(&ov, edit.val_base_ref(books[0]))
		ref1, _ := edit.new_node(&ov, edit.val_base_ref(books[1]))
		testing.expect_value(t, edit.set(&ov, b0_h, edit.val_array({ref0, ref1})), nil)

		res, cerr := xml.commit(&ov, nil, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `<lib><book id="a" lang="en-GB" class="new old"><title>A</title><note/></book><mag id="b"/><book id="c" lang="en"><title>C</title></book></lib>`)
	}

	// 2. Deleting the 1st `<book>` and editing an attribute on `<book id="c">` preserves `<mag>` and untargeted bytes.
	{
		src := `<lib><book id="a"/><mag id="b"/><book id="c" lang="en"><title>C</title></book></lib>`
		doc, err := xml.build(transmute([]u8)src, .Xml, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)

		lib_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "lib")
		c, _ := tape.named(tape.Reader{doc = &doc}, lib_n, "book")
		defer tape.destroy_children(&c)
		_, b0, _ := tape.next_child(tape.Reader{doc = &doc}, &c)
		_, b1, _ := tape.next_child(tape.Reader{doc = &doc}, &c)

		b0_h, _ := edit.handle_for_base(&ov, b0)
		ref1, _ := edit.new_node(&ov, edit.val_base_ref(b1))
		testing.expect_value(t, edit.set_fact(&ov, ref1, .Attribute, {"de"}, "lang"), nil)
		testing.expect_value(t, edit.set(&ov, b0_h, edit.val_array({ref1})), nil)

		res, cerr := xml.commit(&ov, nil, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `<lib><mag id="b"/><book id="c" lang="de"><title>C</title></book></lib>`)
	}

	// 3. Reversing `[book1, book0]` preserves all attributes on moved `Base_Ref` elements.
	{
		src := `<lib><book id="a" k="1">A</book><mag id="m"/><book id="c" lang="en"><title>C</title></book></lib>`
		doc, err := xml.build(transmute([]u8)src, .Xml, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)

		lib_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "lib")
		c, _ := tape.named(tape.Reader{doc = &doc}, lib_n, "book")
		defer tape.destroy_children(&c)
		_, b0, _ := tape.next_child(tape.Reader{doc = &doc}, &c)
		_, b1, _ := tape.next_child(tape.Reader{doc = &doc}, &c)

		b0_h, _ := edit.handle_for_base(&ov, b0)
		ref1, _ := edit.new_node(&ov, edit.val_base_ref(b1))
		ref0, _ := edit.new_node(&ov, edit.val_base_ref(b0))
		testing.expect_value(t, edit.set(&ov, b0_h, edit.val_array({ref1, ref0})), nil)

		res, cerr := xml.commit(&ov, nil, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `<lib><book id="c" lang="en"><title>C</title></book><book id="a" k="1">A</book><mag id="m"/></lib>`)
	}

	// 4. Attribute update + delete on self-closing element and combined child + attribute + delete edits on object element.
	{
		src := "<r\n a = 'one'\n b=\"2\"/>\n"
		doc, err := xml.build(transmute([]u8)src, .Xml, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "r")
		rh, _ := edit.handle_for_base(&ov, rn)
		testing.expect_value(t, edit.set_fact(&ov, rh, .Attribute, {"3"}, "b"), nil)
		testing.expect_value(t, edit.del_fact(&ov, rh, .Attribute, "a"), nil)

		res, cerr := xml.commit(&ov, nil, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "<r\n b=\"3\"/>\n")
	}
	{
		src := `<r k="v"><c/><d/></r>`
		doc, err := xml.build(transmute([]u8)src, .Xml, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "r")
		rh, _ := edit.handle_for_base(&ov, rn)
		_, _ = edit.set_member(&ov, rh, "c", edit.val_string("C"))
		testing.expect_value(t, edit.set_fact(&ov, rh, .Attribute, {"w"}, "k"), nil)
		testing.expect_value(t, edit.del_member(&ov, rh, "d"), nil)

		res, cerr := xml.commit(&ov, nil, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `<r k="w"><c>C</c></r>`)
	}
}

@(test)
xml_edit_repeated_object_attrs_and_cdata_preservation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	// 1. Attribute edit on repeated XML element wrapping child elements (both direct handle and grouped `Base_Ref`).
	{
		src := `<r><e id="1"><n>a</n></e><e id="2"><n>b</n></e></r>`
		doc, err := xml.build(transmute([]u8)src, .Xml, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		r_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "r")
		c, _ := tape.named(tape.Reader{doc = &doc}, r_n, "e")
		defer tape.destroy_children(&c)
		_, e0, _ := tape.next_child(tape.Reader{doc = &doc}, &c)
		_, e1, _ := tape.next_child(tape.Reader{doc = &doc}, &c)

		// Direct handle edit on 2nd `<e>`.
		ov1: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov1, &doc, alloc), nil)
		defer xml.edit_destroy(&ov1)
		h1, _ := edit.handle_for_base(&ov1, e1)
		testing.expect_value(t, edit.set_fact(&ov1, h1, .Attribute, {"3"}, "id"), nil)
		res1, cerr1 := xml.commit(&ov1, nil, {}, alloc)
		testing.expect_value(t, cerr1, nil)
		defer edit.destroy_commit_result(&res1)
		testing.expect_value(t, string(res1.bytes), `<r><e id="1"><n>a</n></e><e id="3"><n>b</n></e></r>`)

		// Grouped array replacement with `Base_Ref` + detached `Container_Delta` referencing `e1`.
		ov2: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov2, &doc, alloc), nil)
		defer xml.edit_destroy(&ov2)
		h0, _ := edit.handle_for_base(&ov2, e0)
		ref0, _ := edit.new_node(&ov2, edit.val_base_ref(e0))
		ref1, _ := edit.new_node(&ov2, edit.val_base_ref(e1))
		testing.expect_value(t, edit.set_fact(&ov2, ref1, .Attribute, {"3"}, "id"), nil)
		testing.expect_value(t, edit.set(&ov2, h0, edit.val_array({ref0, ref1})), nil)
		res2, cerr2 := xml.commit(&ov2, nil, {}, alloc)
		testing.expect_value(t, cerr2, nil)
		defer edit.destroy_commit_result(&res2)
		testing.expect_value(t, string(res2.bytes), `<r><e id="1"><n>a</n></e><e id="3"><n>b</n></e></r>`)
	}

	// 2. Editing a child inside a replaced repeated element preserves untouched sibling CDATA and formatting verbatim!
	{
		src := "<r>\n  <e>\n    <a>1</a>\n    <b><![CDATA[raw <tag>]]></b>\n  </e>\n  <e><a>2</a></e>\n</r>"
		doc, err := xml.build(transmute([]u8)src, .Xml, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		r_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "r")
		c, _ := tape.named(tape.Reader{doc = &doc}, r_n, "e")
		defer tape.destroy_children(&c)
		_, e0, _ := tape.next_child(tape.Reader{doc = &doc}, &c)
		b_n, _ := tape.member(tape.Reader{doc = &doc}, e0, "b")

		// In-place replaced `.Object` matching base child order preserves CDATA AND surrounding indentation.
		ov1: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov1, &doc, alloc), nil)
		defer xml.edit_destroy(&ov1)
		he0, _ := edit.handle_for_base(&ov1, e0)
		ha_new, _ := edit.new_node(&ov1, edit.val_string("9"))
		hb_ref, _ := edit.new_node(&ov1, edit.val_base_ref(b_n))
		entries := [2]edit.Object_Entry{{key = "a", value = ha_new}, {key = "b", value = hb_ref}}
		testing.expect_value(t, edit.set(&ov1, he0, edit.val_object(entries[:])), nil)
		res1, cerr1 := xml.commit(&ov1, nil, {}, alloc)
		testing.expect_value(t, cerr1, nil)
		defer edit.destroy_commit_result(&res1)
		testing.expect_value(t, string(res1.bytes), "<r>\n  <e>\n    <a>9</a>\n    <b><![CDATA[raw <tag>]]></b>\n  </e>\n  <e><a>2</a></e>\n</r>")

		// Replaced `.Object` with an added child still preserves untouched `Base_Ref` CDATA verbatim.
		ov2: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov2, &doc, alloc), nil)
		defer xml.edit_destroy(&ov2)
		he0_2, _ := edit.handle_for_base(&ov2, e0)
		ha2, _ := edit.new_node(&ov2, edit.val_string("9"))
		hb2, _ := edit.new_node(&ov2, edit.val_base_ref(b_n))
		hc2, _ := edit.new_node(&ov2, edit.val_string("3"))
		entries2 := [3]edit.Object_Entry{{key = "a", value = ha2}, {key = "b", value = hb2}, {key = "c", value = hc2}}
		testing.expect_value(t, edit.set(&ov2, he0_2, edit.val_object(entries2[:])), nil)
		res2, cerr2 := xml.commit(&ov2, nil, {}, alloc)
		testing.expect_value(t, cerr2, nil)
		defer edit.destroy_commit_result(&res2)
		testing.expect(t, strings.contains(string(res2.bytes), `<a>9</a><b><![CDATA[raw <tag>]]></b><c>3</c>`))
	}
}

@(test)
xml_edit_refuses_invalid_utf8_and_nonchars_in_attrs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string(`<r a="ok">v</r>`)
	doc, berr := xml.build(src, .Xml, {}, alloc)
	testing.expect_value(t, berr, nil)
	defer tape.destroy_document(&doc)

	rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "r")
	for bad in ([?]string{"bad\xff", "overlong\xc0\xaf", "surrogate\xed\xa0\x80", "nonchar\xef\xbf\xbe", "ctl\x01"}) {
		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)
		hr, _ := edit.handle_for_base(&ov, rn)
		testing.expect_value(t, edit.set_fact(&ov, hr, .Attribute, {bad}, "a"), nil)
		_, cerr := xml.commit(&ov, .Xml, {}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Unspellable_Value, "xml attr %x: %v", transmute([]u8)bad, cerr)
	}
}

@(test)
xml_edit_materialized_child_attrs_escaped_and_validated :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Replacing a parent element with a new container holding a child whose attributes carry `<`, `&`, `"`, `\n`,
	// as well as untouched decoded XML attributes (`&amp;`) and QName tags/attrs, must escape all attributes validly.
	src := transmute([]u8)string(`<r xmlns:ns="http://example.com"><ns:a ns:k="1 &amp; 2">old</ns:a></r>`)
	doc, berr := xml.build(src, .Xml, {}, alloc)
	testing.expect_value(t, berr, nil)
	defer tape.destroy_document(&doc)

	ov: xml.Overlay
	testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
	defer xml.edit_destroy(&ov)
	rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "r")
	an, _ := tape.member(tape.Reader{doc = &doc}, rn, "ns:a")
	hr, _ := edit.handle_for_base(&ov, rn)
	ha_ref, _ := edit.new_node(&ov, edit.val_base_ref(an))
	hb, _ := edit.new_node(&ov, edit.val_string("hi"))
	testing.expect_value(t, edit.set_fact(&ov, hb, .Attribute, {`a < b & "c"` + "\n"}, "ns:v"), nil)
	entries := [2]edit.Object_Entry{{key = "ns:a", value = ha_ref}, {key = "ns:b", value = hb}}
	testing.expect_value(t, edit.set(&ov, hr, edit.val_object(entries[:])), nil)

	res, cerr := xml.commit(&ov, .Xml, {}, alloc)
	testing.expect_value(t, cerr, nil)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, xml.validate(res.bytes), nil)
	testing.expectf(t, strings.contains(string(res.bytes), `ns:k="1 &amp; 2"`), "untouched entity attr: %s", string(res.bytes))
	testing.expectf(t, strings.contains(string(res.bytes), `ns:v="a &lt; b &amp; &quot;c&quot;&#10;"`), "edited attr: %s", string(res.bytes))

	// 2. Invalid attribute name on a materialized child element must be refused with `.Bad_Name`.
	ov2: xml.Overlay
	testing.expect_value(t, xml.edit_init(&ov2, &doc, alloc), nil)
	defer xml.edit_destroy(&ov2)
	hr2, _ := edit.handle_for_base(&ov2, rn)
	hc, _ := edit.new_node(&ov2, edit.val_string("x"))
	testing.expect_value(t, edit.set_fact(&ov2, hc, .Attribute, {"1"}, "bad attr"), nil)
	entries2 := [1]edit.Object_Entry{{key = "c", value = hc}}
	testing.expect_value(t, edit.set(&ov2, hr2, edit.val_object(entries2[:])), nil)
	_, cerr2 := xml.commit(&ov2, .Xml, {}, alloc)
	ref2, is_ref2 := cerr2.(edit.Refusal)
	testing.expectf(t, is_ref2 && ref2.kind == .Bad_Name, "bad child attr name: %v", cerr2)
}

@(test)
xml_edit_first_middle_last_attributes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string(`<r><a x="1" y="2" z="3">t</a></r>`)
	doc, berr := xml.build(src, .Xml, {}, alloc)
	testing.expect_value(t, berr, nil)
	defer tape.destroy_document(&doc)

	rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "r")
	an, _ := tape.member(tape.Reader{doc = &doc}, rn, "a")

	for tc in ([?]struct { attr, val, want: string }{
		{"x", "10", `<r><a x="10" y="2" z="3">t</a></r>`},
		{"y", "20", `<r><a x="1" y="20" z="3">t</a></r>`},
		{"z", "30", `<r><a x="1" y="2" z="30">t</a></r>`},
	}) {
		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)
		ha, _ := edit.handle_for_base(&ov, an)
		testing.expect_value(t, edit.set_fact(&ov, ha, .Attribute, {tc.val}, tc.attr), nil)
		res, cerr := xml.commit(&ov, .Xml, {}, alloc)
		testing.expectf(t, cerr == nil, "edit attr %s: %v", tc.attr, cerr)
		if cerr == nil {
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, string(res.bytes), tc.want)
		}
	}
}

@(test)
xml_edit_namespace_semantics_guard :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Deleting default `xmlns` on `<root xmlns="urn:x"><child/></root>` changes namespace semantics -> refused.
	{
		src := transmute([]u8)string(`<root xmlns="urn:x"><child/></root>`)
		doc, berr := xml.build(src, .Xml, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "root")

		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)
		hr, _ := edit.handle_for_base(&ov, rn)
		testing.expect_value(t, edit.del_fact(&ov, hr, .Attribute, "xmlns"), nil)
		_, cerr := xml.commit(&ov, .Xml, {}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Invalid_Result, "del default xmlns: %v", cerr)
	}

	// 2. Mutating default `xmlns` -> refused.
	{
		src := transmute([]u8)string(`<root xmlns="urn:x"><child/></root>`)
		doc, berr := xml.build(src, .Xml, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "root")

		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)
		hr, _ := edit.handle_for_base(&ov, rn)
		testing.expect_value(t, edit.set_fact(&ov, hr, .Attribute, {"urn:y"}, "xmlns"), nil)
		_, cerr := xml.commit(&ov, .Xml, {}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Invalid_Result, "mutate default xmlns: %v", cerr)
	}

	// 3. Rebinding in-use `xmlns:p` (element prefix) -> refused.
	{
		src := transmute([]u8)string(`<root xmlns:p="urn:1"><p:child/></root>`)
		doc, berr := xml.build(src, .Xml, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "root")

		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)
		hr, _ := edit.handle_for_base(&ov, rn)
		testing.expect_value(t, edit.set_fact(&ov, hr, .Attribute, {"urn:2"}, "xmlns:p"), nil)
		_, cerr := xml.commit(&ov, .Xml, {}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Invalid_Result, "rebind element xmlns:p: %v", cerr)
	}

	// 4. Rebinding in-use `xmlns:p` (surviving prefixed attribute) -> refused.
	{
		src := transmute([]u8)string(`<root xmlns:p="urn:1"><child p:a="1"/></root>`)
		doc, berr := xml.build(src, .Xml, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "root")

		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)
		hr, _ := edit.handle_for_base(&ov, rn)
		testing.expect_value(t, edit.set_fact(&ov, hr, .Attribute, {"urn:2"}, "xmlns:p"), nil)
		_, cerr := xml.commit(&ov, .Xml, {}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Invalid_Result, "rebind attr xmlns:p: %v", cerr)
	}

	// 5. Adding and deleting unused `xmlns:p` still succeed.
	{
		src := transmute([]u8)string(`<root xmlns:u="urn:old"><child/></root>`)
		doc, berr := xml.build(src, .Xml, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "root")

		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)
		hr, _ := edit.handle_for_base(&ov, rn)
		testing.expect_value(t, edit.del_fact(&ov, hr, .Attribute, "xmlns:u"), nil)
		testing.expect_value(t, edit.set_fact(&ov, hr, .Attribute, {"urn:new"}, "xmlns:v"), nil)
		res, cerr := xml.commit(&ov, .Xml, {}, alloc)
		testing.expectf(t, cerr == nil, "unused xmlns add/del: %v", cerr)
		if cerr == nil {
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, string(res.bytes), `<root xmlns:v="urn:new"><child/></root>`)
		}
	}
}

@(test)
xml_edit_mixed_text_coalesce_and_attr_swap_reflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Deleting an element between adjacent `#text` runs (`<r><p>a<b>b</b>c</p></r>` -> `<r><p>ac</p></r>`)
	//    verifies cleanly both with and without `reflow = true`.
	for reflow in ([?]bool{false, true}) {
		src := transmute([]u8)string(`<r><p>a<b>b</b>c</p></r>`)
		doc, berr := xml.build(src, .Xml, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("r"), tape.Name("p"), tape.Name("b")}), nil)

		res, cerr := xml.commit(&ov, .Xml, {reflow = reflow}, alloc)
		testing.expectf(t, cerr == nil, "mixed text delete (reflow=%v): %v", reflow, cerr)
		if cerr == nil {
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, string(res.bytes), `<r><p>ac</p></r>`)
		}
	}

	// 2. Deleting an element between `#text` runs when another element survives (`<r><p>a<b>b</b>c<i>d</i></p></r>` -> `<r><p>ac<i>d</i></p></r>`).
	{
		src := transmute([]u8)string(`<r><p>a<b>b</b>c<i>d</i></p></r>`)
		doc, berr := xml.build(src, .Xml, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("r"), tape.Name("p"), tape.Name("b")}), nil)

		res, cerr := xml.commit(&ov, .Xml, {}, alloc)
		testing.expectf(t, cerr == nil, "mixed text delete with surviving sibling: %v", cerr)
		if cerr == nil {
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, string(res.bytes), `<r><p>ac<i>d</i></p></r>`)
		}
	}

	// 3. Reversing repeated elements with attributes via cross-element `Base_Ref` moves attributes with elements
	//    while preserving sibling processing instructions byte-for-byte.
	for reflow in ([?]bool{false, true}) {
		src := transmute([]u8)string(`<r><?pi x?><v a="1">1</v><v a="2">2</v></r>`)
		doc, berr := xml.build(src, .Xml, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		r_node, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "r")
		it, p, _ := tape.children(tape.Reader{doc = &doc}, r_node, alloc, .Group)
		defer tape.destroy_children(&it)
		testing.expect_value(t, p, tape.Presence.Found)
		_, v0, _ := tape.next_child(tape.Reader{doc = &doc}, &it, .Group)
		_, v1, _ := tape.next_child(tape.Reader{doc = &doc}, &it, .Group)

		ov: xml.Overlay
		testing.expect_value(t, xml.edit_init(&ov, &doc, alloc), nil)
		defer xml.edit_destroy(&ov)
		h0, _ := edit.handle_for_base(&ov, v0)
		h1, _ := edit.handle_for_base(&ov, v1)
		testing.expect_value(t, edit.set(&ov, h0, edit.val_base_ref(v1)), nil)
		testing.expect_value(t, edit.set(&ov, h1, edit.val_base_ref(v0)), nil)

		res, cerr := xml.commit(&ov, .Xml, {reflow = reflow}, alloc)
		testing.expectf(t, cerr == nil, "XML repeated-element attr swap (reflow=%v): %v", reflow, cerr)
		if cerr == nil {
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, string(res.bytes), `<r><?pi x?><v a="2">2</v><v a="1">1</v></r>`)
		}
	}
}
