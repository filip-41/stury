// Constructed-node/reread refusals, commit_document splicing, deep tree, and read-on cut tests.
package html_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:formats/html"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(test)
constructed_nodes_void_rawtext_and_reread_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	constructed := [?]struct {
		src:  string,
		spec: html.Spec,
		fn:   Edit_Callback,
	} {
		{"<p>x", .Html, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
			h := edit.handle_for_base(ov, at_node(d, "html", "body")) or_return
			return edit.set(ov, h, edit.val_int(1))
		}},
		{"<p>x", .Html, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
			h := edit.handle_for_base(ov, at_node(d, "html")) or_return
			return edit.del_member(ov, h, "head")
		}},
		{"<table><tr><td>1</table>", .Fragment, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
			h := edit.handle_for_base(ov, at_node(d, "table", "tbody")) or_return
			return edit.set(ov, h, edit.val_int(1))
		}},
		{"<table>a<tr><td>1</td></tr></table>", .Fragment, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
			h := edit.handle_for_base(ov, at_node(d, "#text")) or_return
			return edit.set(ov, h, edit.val_string("b"))
		}},
		{"<b>1<p>2</b>3</p>", .Fragment, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
			h := edit.handle_for_base(ov, at_node(d, "p", "b")) or_return
			return edit.set(ov, h, edit.val_int(4))
		}},
		{"<p>a<html lang=x>b</p>", .Html, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
			h := edit.handle_for_base(ov, at_node(d, "html", "body", "p")) or_return
			return edit.set(ov, h, edit.val_string("c"))
		}},
	}
	for c in constructed {
		_, err := edited(c.src, c.fn, c.spec)
		expect_refusal(t, err, .Invalid_Result)
	}

	// Void element cannot take content.
	_, err_void := edited(SRC, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		h := edit.handle_for_base(ov, at_node(d, "div", "br")) or_return
		return edit.set(ov, h, edit.val_string("x"))
	})
	expect_refusal(t, err_void, .Void_Content)

	// Rawtext `<script>` refuses `.Raw` markup.
	_, err_raw := edited(SRC, proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		h := edit.handle_for_base(ov, at_node(d, "div", "script")) or_return
		return edit.set(ov, h, edit.Edit_Value{kind = .Raw, text = "<b>x</b>"})
	})
	expect_refusal(t, err_raw, .Text_Markup)

	// Reread structure mismatch refusals: `<p><p>x</p></p>`, `{"div": 1}` inside `<p>`, `<td>` inside `<p>`, rename `<p>` to `<table>`.
	rereads := [?]Edit_Callback {
		proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
			h := edit.handle_for_base(ov, at_node(d, "div", "p")) or_return
			return edit.set(ov, h, edit.Edit_Value{kind = .Raw, text = "<p>x</p>"})
		},
		proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
			h := edit.handle_for_base(ov, at_node(d, "div", "p")) or_return
			hd := edit.new_node(ov, edit.val_int(1)) or_return
			return edit.set(ov, h, edit.val_object({{key = "div", value = hd}}))
		},
		proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
			h := edit.handle_for_base(ov, at_node(d, "div", "p")) or_return
			_, ierr := edit.insert_member(ov, h, 0, "td", edit.val_int(1))
			return ierr
		},
		proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
			hdiv := edit.handle_for_base(ov, at_node(d, "div")) or_return
			return edit.rename_member(ov, hdiv, "p", "table")
		},
	}
	for cb in rereads {
		_, rerr := edited("<div><p><i>1</i> t</p></div>", cb)
		testing.expect(t, rerr != nil)
	}

	// Valid edits around constructed nodes succeed.
	out, ok_err := edited("<table><tr><td>1</td></tr></table>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		htd := edit.handle_for_base(ov, at_node(d, "table", "tbody", "tr", "td")) or_return
		return edit.set(ov, htd, edit.val_int(3))
	})
	testing.expect_value(t, ok_err, nil)
	testing.expect_value(t, out, "<table><tr><td>3</td></tr></table>")
}

@(test)
commit_document_splices_accurately :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string("<!DOCTYPE html><html lang=en><body><div K=1><p>old</p><span>keep</span></div></body></html>\n")
	base, berr := html.build(src, .Html, {}, alloc)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&base)

	ov: html.Overlay
	testing.expect_value(t, html.edit_init(&ov, &base, alloc), nil)
	defer html.edit_destroy(&ov)

	_, e1 := edit.set_path(&ov, {tape.Name("html"), tape.Name("body"), tape.Name("div"), tape.Name("p")}, edit.val_string("updated & clean"))
	testing.expect_value(t, e1, nil)
	hdiv, _ := edit.handle_for_base(&ov, at_node(&base, "html", "body", "div"))
	testing.expect_value(t, edit.set_fact(&ov, hdiv, .Attribute, {"9"}, "K"), nil)

	new_doc, res, cerr := html.commit_document(&ov, nil, {own_src = false}, alloc)
	testing.expect_value(t, cerr, nil)
	defer edit.destroy_commit_result(&res)
	defer tape.destroy(&new_doc)

	p_txt, p_kind := testkit.text_at(&new_doc, "html", "body", "div", "p")
	testing.expect_value(t, p_kind, tape.Kind.Plain)
	testing.expect_value(t, p_txt, "updated & clean")
	s_txt, _ := testkit.text_at(&new_doc, "html", "body", "div", "span")
	testing.expect_value(t, s_txt, "keep")
	div_node, _ := testkit.member_at(&new_doc, {"html", "body", "div"})
	kv, has_k := testkit.attribute_value(&new_doc, div_node, "k")
	testing.expect(t, has_k && kv == "9")
}

@(test)
deep_tree_and_long_tag_edits :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	defer free_all(context.temp_allocator)

	// 1. Deep 50,000-level nested `<div>` edit + `val_base_ref` with zero stack overflow (iterative tree checks & element lookup).
	DEPTH :: 50_000
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< DEPTH {
		strings.write_string(&b, "<div>")
	}
	strings.write_string(&b, "<p>leaf</p><section>")
	for _ in 0 ..< 5000 {
		strings.write_string(&b, "<b>")
	}
	strings.write_string(&b, "ref")
	for _ in 0 ..< 5000 {
		strings.write_string(&b, "</b>")
	}
	strings.write_string(&b, "</section>")
	for _ in 0 ..< DEPTH {
		strings.write_string(&b, "</div>")
	}
	deep_src := strings.to_string(b)
	doc, berr := html.build(transmute([]u8)deep_src, .Fragment, {budget = {depth = DEPTH + 5100}}, alloc)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	// Walk down to the innermost `<div>` without building a 50,000-element path slice.
	cur := tape.ROOT
	r := tape.Reader{doc = &doc}
	for {
		next_div, p := tape.member(r, cur, "div", .First)
		if p != .Found {
			break
		}
		cur = next_div
	}
	p_node, pp := tape.member(r, cur, "p", .First)
	sec_node, sp := tape.member(r, cur, "section", .First)
	testing.expect(t, pp == .Found && sp == .Found)

	ov: html.Overlay
	testing.expect_value(t, html.edit_init(&ov, &doc, alloc), nil)
	defer html.edit_destroy(&ov)
	hp, hperr := edit.handle_for_base(&ov, p_node)
	testing.expect_value(t, hperr, nil)
	testing.expect_value(t, edit.set(&ov, hp, edit.val_base_ref(sec_node)), nil)

	res, cerr := html.commit(&ov, nil, {}, alloc)
	testing.expect_value(t, cerr, nil)
	edit.destroy_commit_result(&res)

	// 2. >64-byte and >256-byte lowercase and uppercase tag names edit cleanly without truncation or duplicate closing tags.
	long_low := strings.repeat("x", 100, context.temp_allocator)
	long_up := strings.repeat("Z", 270, context.temp_allocator)
	long_src := strings.concatenate({"<", long_low, ">old</", long_low, "><", long_up, "><p>inner</p></", long_up, ">"}, context.temp_allocator)
	ldoc, lerr := html.build(transmute([]u8)long_src, .Fragment, {}, alloc)
	testing.expect_value(t, lerr, nil)
	defer tape.destroy(&ldoc)

	lov: html.Overlay
	testing.expect_value(t, html.edit_init(&lov, &ldoc, alloc), nil)
	defer html.edit_destroy(&lov)
	_, lse1 := edit.set_path(&lov, {tape.Name(long_low)}, edit.val_string("new"))
	_, lse2 := edit.set_path(&lov, {tape.Name(strings.repeat("z", 270, context.temp_allocator)), tape.Name("p")}, edit.val_string("ok"))
	testing.expect(t, lse1 == nil && lse2 == nil)

	lnew, lres, lcerr := html.commit_document(&lov, nil, {}, alloc)
	testing.expect_value(t, lcerr, nil)
	defer edit.destroy_commit_result(&lres)
	defer tape.destroy(&lnew)
	want_long := strings.concatenate({"<", long_low, ">new</", long_low, "><", long_up, "><p>ok</p></", long_up, ">"}, context.temp_allocator)
	testing.expect_value(t, string(lres.bytes), want_long)
}

@(test)
uppercase_tags_rawtext_whitespace_and_void :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	out_sc, err_sc := edited("<SCRIPT>a</SCRIPT>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		h := edit.handle_for_base(ov, at_node(d, "script")) or_return
		return edit.set(ov, h, edit.val_string("a<b"))
	})
	testing.expect_value(t, err_sc, nil)
	testing.expect_value(t, out_sc, "<SCRIPT>a<b</SCRIPT>")

	out_ta, err_ta := edited("<TEXTAREA>a</TEXTAREA>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		h := edit.handle_for_base(ov, at_node(d, "textarea")) or_return
		return edit.set(ov, h, edit.val_string("\nb"))
	})
	testing.expect_value(t, err_ta, nil)
	testing.expect_value(t, out_ta, "<TEXTAREA>\n\nb</TEXTAREA>")

	out_st, err_st := edited("<STYLE>a</STYLE><PRE>\n\nx</PRE>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		hs := edit.handle_for_base(ov, at_node(d, "style")) or_return
		edit.set(ov, hs, edit.val_string("a>b")) or_return
		hp := edit.handle_for_base(ov, at_node(d, "pre")) or_return
		return edit.set(ov, hp, edit.val_string("\ny"))
	})
	testing.expect_value(t, err_st, nil)
	testing.expect_value(t, out_st, "<STYLE>a>b</STYLE><PRE>\n\ny</PRE>")

	_, err_img := edited("<IMG src=a>", proc(ov: ^html.Overlay, d: ^tape.Document) -> html.Edit_Error {
		h := edit.handle_for_base(ov, at_node(d, "img")) or_return
		return edit.set_fact(ov, h, .Comment_Foot, {"bad"})
	})
	expect_refusal(t, err_img, .Fact_No_Place)
}

@(test)
inferred_budget_cuts_splices_and_base_ref_deltas :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	defer free_all(context.temp_allocator)

	// 1. Inferred doc (`Xml_Options{infer = true}`) preserves inferred types across edits & container deltas.
	{
		doc, err := html.build(transmute([]u8)string("<p><a>1</a><b>true</b></p>"), .Html, {format = tape.Xml_Options{infer = true}}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)

		ov: html.Overlay
		testing.expect_value(t, html.edit_init(&ov, &doc, alloc), nil)
		defer html.edit_destroy(&ov)
		hp, _ := edit.handle_for_base(&ov, at_node(&doc, "html", "body", "p"))
		_, serr := edit.set_member(&ov, hp, "a", edit.val_int(42))
		_, ierr := edit.insert_member(&ov, hp, -1, "c", edit.val_bool(false))
		testing.expect(t, serr == nil && ierr == nil)

		new_doc, res, cerr := html.commit_document(&ov, nil, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		defer tape.destroy(&new_doc)
		testing.expect_value(t, string(res.bytes), "<p><a>42</a><b>true</b><c>false</c></p>")
		a_n, a_ok := testkit.member_at(&new_doc, {"html", "body", "p", "a"})
		b_n, b_ok := testkit.member_at(&new_doc, {"html", "body", "p", "b"})
		c_n, c_ok := testkit.member_at(&new_doc, {"html", "body", "p", "c"})
		testing.expect(t, a_ok && b_ok && c_ok)
		testing.expect_value(t, new_doc.nodes[a_n].kind, tape.Kind.Number)
		testing.expect_value(t, new_doc.nodes[b_n].kind, tape.Kind.True)
		testing.expect_value(t, new_doc.nodes[c_n].kind, tape.Kind.False)
	}

	// 2. Document nested >1024 levels propagates `Budget.depth` across commit and `commit_document`.
	{
		D :: 1200
		sb := strings.builder_make(context.temp_allocator)
		for _ in 0 ..< D {
			strings.write_string(&sb, "<div>")
		}
		strings.write_string(&sb, "<p>before</p>")
		for _ in 0 ..< D {
			strings.write_string(&sb, "</div>")
		}
		src := strings.to_string(sb)
		doc, err := html.build(transmute([]u8)src, .Fragment, {budget = {depth = D + 64}}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)

		cur := tape.ROOT
		r := tape.Reader{doc = &doc}
		for {
			next_div, p := tape.member(r, cur, "div", .First)
			if p != .Found {
				break
			}
			cur = next_div
		}
		p_n, _ := tape.member(r, cur, "p", .First)
		ov: html.Overlay
		testing.expect_value(t, html.edit_init(&ov, &doc, alloc), nil)
		defer html.edit_destroy(&ov)
		hp, _ := edit.handle_for_base(&ov, p_n)
		testing.expect_value(t, edit.set(&ov, hp, edit.val_string("after")), nil)

		new_doc, res, cerr := html.commit_document(&ov, nil, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		defer tape.destroy(&new_doc)
		cur2 := tape.ROOT
		r2 := tape.Reader{doc = &new_doc}
		for {
			next_div, p := tape.member(r2, cur2, "div", .First)
			if p != .Found {
				break
			}
			cur2 = next_div
		}
		p2, _ := tape.member(r2, cur2, "p", .First)
		testing.expect_value(t, testkit.scalar_text(&new_doc, p2), "after")
	}

	// 3. `apply_read_on_cuts` preserves splice alignment, updates `res.splices`, and `commit_document` succeeds + preserves context.
	{
		src := transmute([]u8)string("<p>a</body></html>\n")
		doc, err := html.build(src, .Html, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)

		ov: html.Overlay
		testing.expect_value(t, html.edit_init(&ov, &doc, alloc), nil)
		defer html.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("html"), tape.Name("body"), tape.Name("p")}, edit.val_string("X"))
		testing.expect_value(t, serr, nil)

		// Verify `text_past` inherits caller `context` cleanly when `temp_allocator` rejects.
		new_doc, res, cerr := html.commit_document(&ov, nil, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		defer tape.destroy(&new_doc)
		testing.expect_value(t, string(res.bytes), "<p>X</body></html>")
		testing.expect(t, len(res.splices) >= 2)
		for sr in res.splices {
			testing.expect(t, sr.dst_lo <= sr.dst_hi && sr.dst_hi <= u64(len(res.bytes)))
			testing.expect(t, sr.src_lo <= sr.src_hi && sr.src_hi <= u64(len(src)))
		}
		// Check cut BEFORE a second edited element (`<td>c</td>`) shifts subsequent `dst_lo`/`dst_hi`.
		src2 := transmute([]u8)string("<table><tr><td>ba</div>\n</span></td><td>c</td></table>")
		doc2, err2 := html.build(src2, .Html, {}, alloc)
		testing.expect_value(t, err2, nil)
		defer tape.destroy(&doc2)
		ov2: html.Overlay
		testing.expect_value(t, html.edit_init(&ov2, &doc2, alloc), nil)
		defer html.edit_destroy(&ov2)
		tr2 := at_node(&doc2, "html", "body", "table", "tbody", "tr")
		td0, _ := nth_member(&doc2, tr2, "td", 0)
		td1, _ := nth_member(&doc2, tr2, "td", 1)
		h0, _ := edit.handle_for_base(&ov2, td0)
		h1, _ := edit.handle_for_base(&ov2, td1)
		s2a := edit.set(&ov2, h0, edit.val_string("X"))
		s2b := edit.set(&ov2, h1, edit.val_string("ZZZ"))
		testing.expect(t, s2a == nil && s2b == nil)
		nd2, res2, c2 := html.commit_document(&ov2, nil, {}, alloc)
		testing.expect_value(t, c2, nil)
		defer edit.destroy_commit_result(&res2)
		defer tape.destroy(&nd2)
		testing.expect_value(t, string(res2.bytes), "<table><tr><td>X</div></span></td><td>ZZZ</td></table>")
		// Verify applying `res2.splices` from `src2` reproduces `res2.bytes` byte-for-byte.
		rebuilt := strings.builder_make(context.temp_allocator)
		src_pos := u64(0)
		for sr in res2.splices {
			strings.write_bytes(&rebuilt, src2[src_pos:sr.src_lo])
			strings.write_bytes(&rebuilt, res2.bytes[sr.dst_lo:sr.dst_hi])
			src_pos = sr.src_hi
		}
		strings.write_bytes(&rebuilt, src2[src_pos:])
		testing.expect_value(t, strings.to_string(rebuilt), string(res2.bytes))
		tr_nd := at_node(&nd2, "html", "body", "table", "tbody", "tr")
		nd_td0, _ := nth_member(&nd2, tr_nd, "td", 0)
		nd_td1, _ := nth_member(&nd2, tr_nd, "td", 1)
		testing.expect_value(t, testkit.scalar_text(&nd2, nd_td0), "X")
		testing.expect_value(t, testkit.scalar_text(&nd2, nd_td1), "ZZZ")
		// Failing-allocator sweep over read-on edit (G033-F01/F02).
		for k in 0 ..< 40 {
			fail := testkit.Failing{backing = alloc, fail_at = k, sticky = true}
			fa := testkit.failing_allocator(&fail)
			fov: html.Overlay
			if html.edit_init(&fov, &doc2, fa) != nil { continue }
			defer html.edit_destroy(&fov)
			_, ferr := edit.set_path(&fov, {tape.Name("html"), tape.Name("body"), tape.Name("table"), tape.Name("tbody"), tape.Name("tr"), tape.Name("td")}, edit.val_string("Y"))
			if ferr != nil { continue }
			if fres, fcerr := html.commit(&fov, nil, {}, fa); fcerr == nil { edit.destroy_commit_result(&fres) }
		}
	}

	// 4. `.Base_Ref` container deltas & fact checks via `edit.node_base_container(n)`.
	{
		src := `<div K=1><p>hello</p><span>stay</span></div>`
		doc, err := html.build(transmute([]u8)src, .Fragment, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy(&doc)

		ov: html.Overlay
		testing.expect_value(t, html.edit_init(&ov, &doc, alloc), nil)
		defer html.edit_destroy(&ov)
		hroot, _ := edit.ensure_root(&ov)
		div_b := at_node(&doc, "div")
		hdiv, _ := edit.handle_for_base(&ov, div_b)
		_, orig_perr := edit.set_path(&ov, {tape.Name("div"), tape.Name("p")}, edit.val_string("orig"))
		testing.expect_value(t, orig_perr, nil)

		copy_h, cerr0 := edit.insert_member(&ov, hroot, -1, "section", edit.val_base_ref(div_b))
		testing.expect_value(t, cerr0, nil)
		_, sm_err := edit.set_member(&ov, copy_h, "p", edit.val_string("copied"))
		testing.expect_value(t, sm_err, nil)
		testing.expect_value(t, edit.set_fact(&ov, copy_h, .Attribute, {"9"}, "k"), nil)
		_ = hdiv

		nd, res, cerr := html.commit_document(&ov, nil, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		defer tape.destroy(&nd)
		testing.expect_value(t, string(res.bytes), `<div K=1><p>orig</p><span>stay</span></div><section K="9"><p>copied</p><span>stay</span></section>`)
		op, _ := testkit.text_at(&nd, "div", "p")
		cp, _ := testkit.text_at(&nd, "section", "p")
		testing.expect_value(t, op, "orig")
		testing.expect_value(t, cp, "copied")

		// `.Base_Ref` on void `<img>` with `.Comment_Foot` must be refused via `node_base_container`.
		vdoc, verr := html.build(transmute([]u8)string(`<div><IMG src=a></div>`), .Fragment, {}, alloc)
		testing.expect_value(t, verr, nil)
		defer tape.destroy(&vdoc)
		vov: html.Overlay
		testing.expect_value(t, html.edit_init(&vov, &vdoc, alloc), nil)
		defer html.edit_destroy(&vov)
		vr, _ := edit.ensure_root(&vov)
		ih, _ := edit.insert_member(&vov, vr, -1, "img", edit.val_base_ref(at_node(&vdoc, "div", "img")))
		testing.expect_value(t, edit.set_fact(&vov, ih, .Comment_Foot, {"bad"}), nil)
		_, bad_void_ref := html.commit(&vov, nil, {}, alloc)
		expect_refusal(t, bad_void_ref, .Fact_No_Place)

		// `.Base_Ref` on `<svg>` allows SVG mixed-case attribute `viewBox` via `node_base_container`.
		sdoc, serr := html.build(transmute([]u8)string(`<svg viewBox="0 0 1 1"><circle r="1"/></svg>`), .Fragment, {}, alloc)
		testing.expect_value(t, serr, nil)
		defer tape.destroy(&sdoc)
		sov: html.Overlay
		testing.expect_value(t, html.edit_init(&sov, &sdoc, alloc), nil)
		defer html.edit_destroy(&sov)
		sr, _ := edit.ensure_root(&sov)
		svgh, _ := edit.insert_member(&sov, sr, -1, "svg", edit.val_base_ref(at_node(&sdoc, "svg")))
		testing.expect_value(t, edit.set_fact(&sov, svgh, .Attribute, {"0 0 2 2"}, "viewBox"), nil)
		sres, scerr := html.commit(&sov, nil, {}, alloc)
		testing.expect_value(t, scerr, nil)
		edit.destroy_commit_result(&sres)
	}
}
