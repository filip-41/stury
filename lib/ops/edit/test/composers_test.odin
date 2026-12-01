package edit_test

import "base:runtime"
import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:test/util"

@(test)
compose_binary_verbatim_shrink_tags_sort_and_indefinite :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. Verbatim untouched subtree copy + scalar replacement + `splice_document` parity.
	{
		src := make([dynamic]u8, 0, 64, alloc)
		defer delete(src)
		append(&src, MB_MAP, 2)
		_ = mb_put_str(&src, "a")
		_ = mb_put_i64(&src, 1)
		_ = mb_put_str(&src, "b")
		_ = mb_put_i64(&src, 2)

		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(1000))
		testing.expect(t, serr == nil)

		spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		res, cerr := edit.commit_binary(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)

		spliced, sperr := edit.splice_document(&doc, &res, {}, mb_walk_fragment, nil, mb_full_build, nil, alloc)
		testing.expect(t, sperr == nil)
		defer tape.destroy_document(&spliced)

		fresh, ferr := mb_build(res.bytes, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		docs_semantically_equal(t, &spliced, &fresh, "binary scalar splice")
	}

	// 2. Non-minimal wide 3-byte map head shrunk to 2-byte head -> `head_changed` forces `full_rewalk`,
	//    keeping `splice_document` parity exact!
	{
		src := make([dynamic]u8, 0, 64, alloc)
		defer delete(src)
		append(&src, MB_MAP_WIDE, 2, 0) // 3-byte non-minimal head for count=2
		_ = mb_put_str(&src, "a")
		_ = mb_put_i64(&src, 1)
		_ = mb_put_str(&src, "b")
		_ = mb_put_i64(&src, 2)

		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_int(9))

		spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		res, cerr := edit.commit_binary(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, len(res.splices) > 0 && res.splices[0].full_rewalk)

		spliced, sperr := edit.splice_document(&doc, &res, {}, mb_walk_fragment, nil, mb_full_build, nil, alloc)
		testing.expect(t, sperr == nil)
		defer tape.destroy_document(&spliced)

		fresh, ferr := mb_build(res.bytes, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		docs_semantically_equal(t, &spliced, &fresh, "binary shrunk map head")
	}

	// 3. Deleted `.Tag_Number` fact leaves no ghost tag in spliced `doc.facts`, and non-tag facts are recorded in `dropped`.
	{
		src := make([dynamic]u8, 0, 64, alloc)
		defer delete(src)
		append(&src, MB_MAP, 1)
		_ = mb_put_str(&src, "a")
		append(&src, MB_TAG, 24)
		_ = mb_put_bytes(&src, []u8{0x05})

		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ah, _ := edit.handle_for_base(&ov, an)
		testing.expect(t, edit.del_fact(&ov, ah, .Tag_Number) == nil)
		testing.expect(t, edit.set_fact(&ov, ah, .Comment, {"ignored"}) == nil)

		spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		res, cerr := edit.commit_binary(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil && .Comment in res.dropped)
		defer edit.destroy_commit_result(&res)

		spliced, sperr := edit.splice_document(&doc, &res, {}, mb_walk_fragment, nil, mb_full_build, nil, alloc)
		testing.expect(t, sperr == nil)
		defer tape.destroy_document(&spliced)
		testing.expect(t, len(spliced.facts) == 0 && .Tag_Number not_in spliced.present)
	}

	// 4. `.Strict` + `.Sorted_Maps` + `.Length_First`: upgrades indefinite map to definite, sorts keys by encoded
	//    length then lexicographic, and preserves integer base keys via `put_base_key`.
	{
		src := make([dynamic]u8, 0, 64, alloc)
		defer delete(src)
		append(&src, MB_MAP_INDEF)
		_ = mb_put_str(&src, "zz")
		_ = mb_put_i64(&src, 1)
		_ = mb_put_i64(&src, 7) // integer key (9 encoded bytes)
		_ = mb_put_str(&src, "seven")
		_ = mb_put_str(&src, "a")
		_ = mb_put_i64(&src, 2)
		append(&src, MB_BREAK)

		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		_, _ = edit.insert_member(&ov, rh, -1, "b", edit.val_int(3))

		spec := mb_spec(&MOCK_BIN_STRICT_FMT, {.Same_Family, .Strict, .Sorted_Maps, .Length_First})
		res, cerr := edit.commit_binary(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)

		// Upgraded from indefinite (`0x4F`) to definite (`0x40, 0x04`).
		testing.expect(t, len(res.bytes) >= 2 && res.bytes[0] == MB_MAP && res.bytes[1] == 4)
		rebuilt, rerr := mb_build(res.bytes, alloc, &MOCK_BIN_STRICT_FMT)
		testing.expect(t, rerr == nil)
		defer tape.destroy_document(&rebuilt)

		// Order by length-first encoded key: "a" (3B), "b" (3B), "zz" (4B), int 7 (9B, still `.Number`!).
		testing.expect_value(t, string(rebuilt.src[rebuilt.nodes[1].lo:][:rebuilt.nodes[1].n]), "a")
		testing.expect_value(t, string(rebuilt.src[rebuilt.nodes[3].lo:][:rebuilt.nodes[3].n]), "b")
		testing.expect_value(t, string(rebuilt.src[rebuilt.nodes[5].lo:][:rebuilt.nodes[5].n]), "zz")
		testing.expect_value(t, rebuilt.nodes[7].kind, tape.Kind.Number)
	}

	// 5. Indefinite container preserved when `.Strict` is off; invalid reorder rejected; `nil_allocator` OOM safe.
	{
		src := make([dynamic]u8, 0, 32, alloc)
		defer delete(src)
		append(&src, MB_ARR_INDEF)
		_ = mb_put_i64(&src, 10)
		_ = mb_put_i64(&src, 20)
		append(&src, MB_BREAK)

		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		_, _ = edit.insert_element(&ov, rh, -1, edit.val_int(30))

		spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		res, cerr := edit.commit_binary(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil && res.bytes[0] == MB_ARR_INDEF && res.bytes[len(res.bytes) - 1] == MB_BREAK)
		edit.destroy_commit_result(&res)

		// Bad reorder -> `.Bad_Order`.
		testing.expect(t, edit.reorder(&ov, rh, {0, 0, 1}) == nil)
		res_bad, bad_err := edit.commit_binary(&ov, &spec, {}, alloc)
		edit.destroy_commit_result(&res_bad)
		ref, is_ref := bad_err.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Bad_Order)

		// `nil_allocator` -> `.Out_Of_Memory`.
		testing.expect(t, edit.reorder(&ov, rh, {2, 1, 0}) == nil)
		_, oom := edit.commit_binary(&ov, &spec, {}, runtime.nil_allocator())
		testing.expect(t, oom == .Out_Of_Memory)
	}
}

@(test)
compose_markup_xml_html_attrs_comments_and_reflow :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. HTML5 boolean/unquoted/quoted attrs, `<br/>` attr insert, `--` comments allowed by custom `comment_valid`,
	//    and `case_fold` deleting mixed-case duplicates (`<P>` + `<p>`).
	{
		hsrc := transmute([]u8)string(`<input disabled><div class=foo>hi</div><br/><P>1</P><p>2</p>`)
		hdoc, herr := mm_build(hsrc, true, alloc)
		testing.expect(t, herr == nil)
		defer tape.destroy_document(&hdoc)

		hov: edit.Overlay
		testing.expect(t, edit.init(&hov, &hdoc, alloc) == nil)
		defer edit.destroy(&hov)

		rh, _ := edit.ensure_root(&hov)
		_, in_b, _ := edit.lookup_member(&hov, rh, "input")
		in_h, _ := edit.handle_for_base(&hov, in_b, rh)
		testing.expect(t, edit.set_fact(&hov, in_h, .Attribute, {"yes"}, "disabled") == nil)

		_, div_b, _ := edit.lookup_member(&hov, rh, "div")
		div_h, _ := edit.handle_for_base(&hov, div_b, rh)
		testing.expect(t, edit.set_fact(&hov, div_h, .Attribute, {"a b"}, "class") == nil)
		testing.expect(t, edit.set_fact(&hov, div_h, .Comment, {"a -- b"}) == nil)

		_, br_b, _ := edit.lookup_member(&hov, rh, "br")
		br_h, _ := edit.handle_for_base(&hov, br_b, rh)
		testing.expect(t, edit.set_fact(&hov, br_h, .Attribute, {"1"}, "id") == nil)

		testing.expect(t, edit.del_member(&hov, rh, "p") == nil)

		spec := mm_spec(true)
		res, cerr := edit.commit_markup(&hov, &spec, {}, alloc)
		testing.expectf(t, cerr == nil, "HTML commit failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `<input disabled="yes"><!-- a -- b --><div class="a b">hi</div><br id="1"/>`)
	}

	// 2. XML default `comment_valid` rejects `--` even when `reflow = true` (Group 1 `.Format_Impossible`).
	{
		xsrc := transmute([]u8)string(`<r><a/></r>`)
		xdoc, xerr := mm_build(xsrc, false, alloc)
		testing.expect(t, xerr == nil)
		defer tape.destroy_document(&xdoc)

		xov: edit.Overlay
		testing.expect(t, edit.init(&xov, &xdoc, alloc) == nil)
		defer edit.destroy(&xov)
		rh, _ := edit.ensure_root(&xov)
		_, r_b, _ := edit.lookup_member(&xov, rh, "r")
		r_h, _ := edit.handle_for_base(&xov, r_b, rh)
		_, a_b, _ := edit.lookup_member(&xov, r_h, "a")
		a_h, _ := edit.handle_for_base(&xov, a_b, r_h)
		testing.expect(t, edit.set_fact(&xov, a_h, .Comment, {"bad -- comment"}) == nil)

		spec := mm_spec(false)
		res, cerr := edit.commit_markup(&xov, &spec, {reflow = true}, alloc)
		edit.destroy_commit_result(&res)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Bad_Xml_Comment && ref.group == .Format_Impossible)
	}

	// 3. XML non-contiguous comments preserve intervening `<?pi keep?>`, `<a/>` expands with `.Comment_Foot`.
	{
		xsrc := transmute([]u8)string(`<r><!-- c1 --><?pi keep?><!-- c2 --><a/></r>`)
		xdoc, xerr := mm_build(xsrc, false, alloc)
		testing.expect(t, xerr == nil)
		defer tape.destroy_document(&xdoc)

		xov: edit.Overlay
		testing.expect(t, edit.init(&xov, &xdoc, alloc) == nil)
		defer edit.destroy(&xov)
		rh, _ := edit.ensure_root(&xov)
		_, r_b, _ := edit.lookup_member(&xov, rh, "r")
		r_h, _ := edit.handle_for_base(&xov, r_b, rh)
		_, a_b, _ := edit.lookup_member(&xov, r_h, "a")
		a_h, _ := edit.handle_for_base(&xov, a_b, r_h)
		testing.expect(t, edit.set(&xov, a_h, edit.val_string("hi")) == nil)
		testing.expect(t, edit.set_fact(&xov, a_h, .Comment, {"new"}) == nil)
		testing.expect(t, edit.set_fact(&xov, a_h, .Comment_Foot, {"end"}) == nil)

		spec := mm_spec(false)
		res, cerr := edit.commit_markup(&xov, &spec, {}, alloc)
		testing.expectf(t, cerr == nil, "XML commit failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `<r><!-- new --><?pi keep?><a>hi<!-- end --></a></r>`)
	}

	// 4. XML element replacement + `splice_document` parity (`mm_walk_fragment_xml`), rename, reorder with `#text` reflow.
	{
		xsrc := transmute([]u8)string(`<root><a id="1">old</a><b>keep</b></root>`)
		xdoc, xerr := mm_build(xsrc, false, alloc)
		testing.expect(t, xerr == nil)
		defer tape.destroy_document(&xdoc)

		xov: edit.Overlay
		testing.expect(t, edit.init(&xov, &xdoc, alloc) == nil)
		defer edit.destroy(&xov)
		_, _ = edit.set_path(&xov, {tape.Name("root"), tape.Name("a")}, edit.val_string("ONE_UPDATED"))

		spec := mm_spec(false)
		res, cerr := edit.commit_markup(&xov, &spec, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)

		spliced, sperr := edit.splice_document(&xdoc, &res, {}, mm_walk_fragment_xml, nil, mm_full_build_xml, nil, alloc)
		testing.expect(t, sperr == nil)
		defer tape.destroy_document(&spliced)

		fresh, ferr := mm_build(res.bytes, false, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		docs_semantically_equal(t, &spliced, &fresh, "xml text splice")
	}

	// 5. Reordering a markup element containing `#text` refuses without `reflow` and rewrites with `reflow = true`.
	{
		xsrc := transmute([]u8)string(`<r>hello<a>1</a><b>2</b></r>`)
		xdoc, xerr := mm_build(xsrc, false, alloc)
		testing.expect(t, xerr == nil)
		defer tape.destroy_document(&xdoc)

		xov: edit.Overlay
		testing.expect(t, edit.init(&xov, &xdoc, alloc) == nil)
		defer edit.destroy(&xov)
		rh, _ := edit.ensure_root(&xov)
		_, r_b, _ := edit.lookup_member(&xov, rh, "r")
		r_h, _ := edit.handle_for_base(&xov, r_b, rh)
		testing.expect(t, edit.reorder(&xov, r_h, {2, 1, 0}) == nil)

		spec := mm_spec(false)
		r0, e0 := edit.commit_markup(&xov, &spec, {reflow = false}, alloc)
		edit.destroy_commit_result(&r0)
		ref, is_ref := e0.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Layout_Reflow_Needed && ref.group == .Layout_Conflict)

		r1, e1 := edit.commit_markup(&xov, &spec, {reflow = true}, alloc)
		testing.expect(t, e1 == nil)
		defer edit.destroy_commit_result(&r1)
		testing.expect(t, len(r1.rewritten) == 1)
		testing.expect_value(t, string(r1.bytes), `<r><b>2</b><a>1</a>hello</r>`)
	}

	// 6. Void element content refusal, empty/nested markup array refusals, rename element tags, `nil_allocator` OOM.
	{
		hsrc := transmute([]u8)string(`<br><p>one</p>`)
		hdoc, herr := mm_build(hsrc, true, alloc)
		testing.expect(t, herr == nil)
		defer tape.destroy_document(&hdoc)

		spec := mm_spec(true)
		// Void content refusal.
		{
			hov: edit.Overlay
			testing.expect(t, edit.init(&hov, &hdoc, alloc) == nil)
			defer edit.destroy(&hov)
			_, _ = edit.set_path(&hov, {tape.Name("br")}, edit.val_string("bad"))
			r, e := edit.commit_markup(&hov, &spec, {}, alloc)
			edit.destroy_commit_result(&r)
			ref, is_ref := e.(edit.Refusal)
			testing.expect(t, is_ref && ref.kind == .Void_Content)
		}
		// Empty array refusal.
		{
			hov: edit.Overlay
			testing.expect(t, edit.init(&hov, &hdoc, alloc) == nil)
			defer edit.destroy(&hov)
			_, _ = edit.set_path(&hov, {tape.Name("p")}, edit.val_array())
			r, e := edit.commit_markup(&hov, &spec, {}, alloc)
			edit.destroy_commit_result(&r)
			ref, is_ref := e.(edit.Refusal)
			testing.expect(t, is_ref && ref.kind == .Empty_Markup_Array)
		}
		// Rename `<p>` -> `<div>` updates both start and end tag, and `nil_allocator` returns `.Out_Of_Memory`.
		{
			hov: edit.Overlay
			testing.expect(t, edit.init(&hov, &hdoc, alloc) == nil)
			defer edit.destroy(&hov)
			rh, _ := edit.ensure_root(&hov)
			testing.expect(t, edit.rename_member(&hov, rh, "p", "div") == nil)
			r, e := edit.commit_markup(&hov, &spec, {}, alloc)
			testing.expect(t, e == nil && string(r.bytes) == `<br><div>one</div>`)
			edit.destroy_commit_result(&r)

			_, oom := edit.commit_markup(&hov, &spec, {}, runtime.nil_allocator())
			testing.expect(t, oom == .Out_Of_Memory)
		}
	}
}

@(test)
composers_oom_sweep :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// Markup OOM sweep.
	xdoc, xerr := mm_build(transmute([]u8)string(`<r><a id="1">old</a><b>2</b></r>`), false, alloc)
	testing.expect(t, xerr == nil)
	defer tape.destroy_document(&xdoc)

	sw_m := util.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		d := (^tape.Document)(data)
		ov: edit.Overlay
		if edit.init(&ov, d, a) != nil { return }
		defer edit.destroy(&ov)
		if rh, e := edit.ensure_root(&ov); e == nil {
			if _, rb, ok := edit.lookup_member(&ov, rh, "r"); ok {
				if r_h, re := edit.handle_for_base(&ov, rb, rh); re == nil {
					_ = edit.rename_member(&ov, r_h, "b", "c")
					_, _ = edit.insert_member(&ov, r_h, -1, "d", edit.val_string("4"))
				}
			}
		}
		spec := mm_spec(false)
		res, cerr := edit.commit_markup(&ov, &spec, {}, a)
		if cerr == nil {
			edit.destroy_commit_result(&res)
		}
	}, &xdoc, limit = 600)
	testing.expectf(t, sw_m.bad == 0, "markup OOM sweep leaked/bad-freed %d runs (first_bad=%d)", sw_m.bad, sw_m.first_bad)
	testing.expect(t, sw_m.refused > 0)

	// Binary OOM sweep.
	bsrc := make([dynamic]u8, 0, 32, alloc)
	defer delete(bsrc)
	append(&bsrc, MB_MAP, 2)
	_ = mb_put_str(&bsrc, "b")
	_ = mb_put_i64(&bsrc, 1)
	_ = mb_put_str(&bsrc, "a")
	_ = mb_put_i64(&bsrc, 2)
	bdoc, berr := mb_build(bsrc[:], alloc)
	testing.expect(t, berr == nil)
	defer tape.destroy_document(&bdoc)

	sw_b := util.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		d := (^tape.Document)(data)
		ov: edit.Overlay
		if edit.init(&ov, d, a) != nil { return }
		defer edit.destroy(&ov)
		if rh, e := edit.ensure_root(&ov); e == nil {
			_, _ = edit.insert_member(&ov, rh, -1, "c", edit.val_int(3))
		}
		spec := mb_spec(&MOCK_BIN_STRICT_FMT, {.Same_Family, .Strict, .Sorted_Maps, .Length_First})
		res, cerr := edit.commit_binary(&ov, &spec, {}, a)
		if cerr == nil {
			edit.destroy_commit_result(&res)
		}
	}, &bdoc, limit = 600)
	testing.expectf(t, sw_b.bad == 0, "binary OOM sweep leaked/bad-freed %d runs (first_bad=%d)", sw_b.bad, sw_b.first_bad)
	testing.expect(t, sw_b.refused > 0)
}

@(test)
compose_markup_base_ref_container_delta :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator
	spec := mm_spec(false)

	// 1. Insert a `.Base_Ref` container and mutate inside it (`n.base == NO_NODE, n.base_ref != NO_NODE, .Container_Delta`).
	{
		xsrc := transmute([]u8)string(`<r><a><x>1</x><y>2</y></a></r>`)
		xdoc, xerr := mm_build(xsrc, false, alloc)
		testing.expect(t, xerr == nil)
		defer tape.destroy_document(&xdoc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &xdoc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		_, r_b, _ := edit.lookup_member(&ov, rh, "r")
		r_h, _ := edit.handle_for_base(&ov, r_b, rh)
		_, a_b, _ := edit.lookup_member(&ov, r_h, "a")

		copy_h, cerr := edit.insert_member(&ov, r_h, -1, "copy", edit.val_base_ref(a_b))
		testing.expect(t, cerr == nil)
		_, serr := edit.set_member(&ov, copy_h, "x", edit.val_string("9"))
		testing.expect(t, serr == nil)
		testing.expect(t, edit.del_member(&ov, copy_h, "y") == nil)
		_, ierr := edit.insert_member(&ov, copy_h, -1, "z", edit.val_string("3"))
		testing.expect(t, ierr == nil)

		res, cmerr := edit.commit_markup(&ov, &spec, {}, alloc)
		testing.expectf(t, cmerr == nil, "inserted base_ref delta commit failed: %v", cmerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `<r><a><x>1</x><y>2</y></a><copy><x>9</x><z>3</z></copy></r>`)
	}

	// 2. Replace an existing base element with `val_base_ref(other)` and mutate into `.Container_Delta`
	//    (`n.base == a_b, n.base_ref == b_b`): `<a>` receives mutated `<b>` content while `<b>` stays untouched!
	{
		xsrc := transmute([]u8)string(`<r><a><old>0</old></a><b><k>1</k><m>2</m></b><e/></r>`)
		xdoc, xerr := mm_build(xsrc, false, alloc)
		testing.expect(t, xerr == nil)
		defer tape.destroy_document(&xdoc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &xdoc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		_, r_b, _ := edit.lookup_member(&ov, rh, "r")
		r_h, _ := edit.handle_for_base(&ov, r_b, rh)
		_, a_b, _ := edit.lookup_member(&ov, r_h, "a")
		a_h, _ := edit.handle_for_base(&ov, a_b, r_h)
		_, b_b, _ := edit.lookup_member(&ov, r_h, "b")
		_, e_b, _ := edit.lookup_member(&ov, r_h, "e")
		e_h, _ := edit.handle_for_base(&ov, e_b, r_h)

		testing.expect(t, edit.set(&ov, a_h, edit.val_base_ref(b_b)) == nil)
		testing.expect(t, edit.del_member(&ov, a_h, "m") == nil)
		_, _ = edit.insert_member(&ov, a_h, -1, "n", edit.val_string("3"))
		testing.expect(t, edit.set_fact(&ov, a_h, .Attribute, {"yes"}, "copied") == nil)

		// Also replace self-closing `<e/>` with mutated `val_base_ref(b_b)` -> expands `<e>...</e>`.
		testing.expect(t, edit.set(&ov, e_h, edit.val_base_ref(b_b)) == nil)
		testing.expect(t, edit.del_member(&ov, e_h, "k") == nil)

		res, cmerr := edit.commit_markup(&ov, &spec, {}, alloc)
		testing.expectf(t, cmerr == nil, "replaced base_ref delta commit failed: %v", cmerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `<r><a copied="yes"><k>1</k><n>3</n></a><b><k>1</k><m>2</m></b><e><m>2</m></e></r>`)
	}

	// 3. Replace ROOT with `val_base_ref(tape.ROOT)` and rename its root element -> commits cleanly!
	{
		xsrc := transmute([]u8)string(`<r><a>1</a></r>`)
		xdoc, xerr := mm_build(xsrc, false, alloc)
		testing.expect(t, xerr == nil)
		defer tape.destroy_document(&xdoc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &xdoc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.set(&ov, rh, edit.val_base_ref(tape.ROOT)) == nil)
		testing.expect(t, edit.rename_member(&ov, rh, "r", "root2") == nil)

		res, cmerr := edit.commit_markup(&ov, &spec, {}, alloc)
		testing.expectf(t, cmerr == nil, "root base_ref delta commit failed: %v", cmerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `<root2><a>1</a></root2>`)
	}

	// 4. Grouped array replacement inside container delta keeps surviving interleaved siblings in place + OOM-clean.
	{
		xsrc := transmute([]u8)string(`<r><b id="1">x</b><m/><b id="2">y</b><b id="3">z</b><d/></r>`)
		xdoc, xerr := mm_build(xsrc, false, alloc)
		testing.expect(t, xerr == nil)
		defer tape.destroy_document(&xdoc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &xdoc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		_, r_b, _ := edit.lookup_member(&ov, rh, "r")
		r_h, _ := edit.handle_for_base(&ov, r_b, rh)
		c, _ := tape.named(tape.Reader{doc = &xdoc}, r_b, "b")
		defer tape.destroy_children(&c)
		_, b0, _ := tape.next_child(tape.Reader{doc = &xdoc}, &c)
		_, b1, _ := tape.next_child(tape.Reader{doc = &xdoc}, &c)
		b0_h, _ := edit.handle_for_base(&ov, b0, r_h)
		ref0, _ := edit.new_node(&ov, edit.val_base_ref(b0))
		ref1, _ := edit.new_node(&ov, edit.val_base_ref(b1))
		testing.expect(t, edit.set(&ov, b0_h, edit.val_array({ref0, ref1})) == nil)
		testing.expect(t, edit.del_member(&ov, r_h, "d") == nil)

		res, cmerr := edit.commit_markup(&ov, &spec, {}, alloc)
		testing.expectf(t, cmerr == nil, "grouped array delta commit failed: %v", cmerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `<r><b id="1">x</b><m/><b id="2">y</b></r>`)
	}
}

// A tag number keeps its number through an overlay, a materialized document and a binary commit, read from the fact
// with no format.
@(test)
tag_number_round_trips :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator
	src := make([dynamic]u8, 0, 64, alloc)
	defer delete(src)
	append(&src, MB_MAP, 2)
	_ = mb_put_str(&src, "a")
	append(&src, MB_TAG, 24)
	_ = mb_put_str(&src, "x")
	_ = mb_put_str(&src, "b")
	append(&src, MB_TAG, 9)
	_ = mb_put_str(&src, "y")
	doc, derr := mb_build(src[:], alloc)
	testing.expect(t, derr == nil)
	defer tape.destroy_document(&doc)

	ov: edit.Overlay
	testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
	defer edit.destroy(&ov)
	bn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "b")
	bh, _ := edit.handle_for_base(&ov, bn)
	testing.expect(t, edit.set_tag_number(&ov, bh, 7) == nil)
	rh, _ := edit.ensure_root(&ov)

	mat, merr := edit.materialize_subtree(&ov, rh, tape.ROOT, {}, alloc)
	testing.expect(t, merr == nil)
	defer tape.destroy_document(&mat)
	numbers: [dynamic]i64
	defer delete(numbers)
	for f in mat.facts {
		if n, ok := tape.fact_number(&mat, f); ok {
			append(&numbers, i64(n.bits))
		}
	}
	testing.expect(t, .Tag_Number in mat.present && len(numbers) == 2 && numbers[0] == 24 && numbers[1] == 7)

	spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
	res, cerr := edit.commit_binary(&ov, &spec, {}, alloc)
	testing.expect(t, cerr == nil)
	defer edit.destroy_commit_result(&res)
	out, berr := mb_build(res.bytes, alloc)
	testing.expect(t, berr == nil)
	defer tape.destroy_document(&out)
	got: [dynamic]i64
	defer delete(got)
	for f in out.facts {
		if n, ok := tape.fact_number(&out, f); ok {
			append(&got, i64(n.bits))
		}
	}
	testing.expect(t, len(got) == 2 && got[0] == 24 && got[1] == 7)
}

@(test)
compose_binary_leaf_splice_validate_skip_and_array_coalesce :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	Val_Count :: struct {
		calls: int,
	}
	counting_validate :: proc(data: rawptr, src: []u8, a: runtime.Allocator) -> tape.Error {
		(^Val_Count)(data).calls += 1
		return mb_validate(nil, src, a)
	}

	// 1. Leaf-only splice inside nested indefinite & definite containers skips redundant `spec.validate`,
	//    preserves base tags on untouched/replaced leaves, and maintains exact `splice_document` parity.
	{
		src := make([dynamic]u8, 0, 128, alloc)
		defer delete(src)
		append(&src, MB_MAP_INDEF)
		_ = mb_put_str(&src, "arr")
		append(&src, MB_ARR, 4)
		_ = mb_put_i64(&src, 10)
		append(&src, MB_TAG, 7)
		_ = mb_put_i64(&src, 20)
		_ = mb_put_str(&src, "keep")
		_ = mb_put_i64(&src, 40)
		_ = mb_put_str(&src, "z")
		_ = mb_put_i64(&src, 99)
		append(&src, MB_BREAK)

		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("arr"), tape.Index(1)}, edit.val_int(200))
		_, e2 := edit.set_path(&ov, {tape.Name("z")}, edit.val_string("updated"))
		testing.expect(t, e1 == nil && e2 == nil)

		vc := Val_Count{}
		spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		spec.validate = counting_validate
		spec.data = &vc

		res, cerr := edit.commit_binary(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, vc.calls, 0)
		testing.expect_value(t, len(res.splices), 2)
		testing.expect(t, res.splices[0].subtree_only && !res.splices[0].full_rewalk)
		testing.expect(t, res.splices[1].subtree_only && !res.splices[1].full_rewalk)

		spliced, sperr := edit.splice_document(&doc, &res, {}, mb_walk_fragment, nil, mb_full_build, nil, alloc)
		testing.expect(t, sperr == nil)
		defer tape.destroy_document(&spliced)
		fresh, ferr := mb_build(res.bytes, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		docs_semantically_equal(t, &spliced, &fresh, "leaf splice nested indef+def")

		// Non-zero `opts.budget` MUST still invoke `spec.validate`.
		res_b, cerr_b := edit.commit_binary(&ov, &spec, {budget = {depth = 16}}, alloc)
		testing.expect(t, cerr_b == nil)
		edit.destroy_commit_result(&res_b)
		testing.expect_value(t, vc.calls, 1)

		// `.Raw` leaf replacement MUST still invoke `spec.validate`.
		ov_raw: edit.Overlay
		testing.expect(t, edit.init(&ov_raw, &doc, alloc) == nil)
		defer edit.destroy(&ov_raw)
		raw_int := make([dynamic]u8, 0, 16, alloc)
		defer delete(raw_int)
		_ = mb_put_i64(&raw_int, 777)
		_, er := edit.set_path(&ov_raw, {tape.Name("z")}, edit.val_raw(string(raw_int[:])))
		testing.expect(t, er == nil)
		res_r, cerr_r := edit.commit_binary(&ov_raw, &spec, {}, alloc)
		testing.expect(t, cerr_r == nil)
		edit.destroy_commit_result(&res_r)
		testing.expect_value(t, vc.calls, 2)
	}

	// 2. Contiguous untouched array-run coalescing (structural insert/delete & non-contiguous reorder).
	{
		src := make([dynamic]u8, 0, 128, alloc)
		defer delete(src)
		append(&src, MB_ARR, 8)
		for i in 0 ..< 8 {
			_ = mb_put_i64(&src, i64(i * 10))
		}
		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.del_element(&ov, rh, 3) == nil)
		_, _ = edit.insert_element(&ov, rh, 5, edit.val_int(999))
		_, _ = edit.set_element(&ov, rh, 1, edit.val_int(111))

		spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		res, cerr := edit.commit_binary(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)

		rebuilt, rerr := mb_build(res.bytes, alloc)
		testing.expect(t, rerr == nil)
		defer tape.destroy_document(&rebuilt)
		want := [8]i64{0, 111, 20, 40, 999, 50, 60, 70}
		for wv, idx in want {
			en, p := tape.element(tape.Reader{doc = &rebuilt}, tape.ROOT, idx)
			testing.expect(t, p == .Found)
			num, nok := tape.node_number(&rebuilt, en)
			testing.expect(t, nok && i64(num.bits) == wv)
		}

		// Reorder breaks contiguous runs cleanly.
		testing.expect(t, edit.reorder(&ov, rh, {7, 6, 5, 4, 2, 1, 0, 8}) == nil)
		res2, cerr2 := edit.commit_binary(&ov, &spec, {}, alloc)
		testing.expect(t, cerr2 == nil)
		defer edit.destroy_commit_result(&res2)
		rebuilt2, rerr2 := mb_build(res2.bytes, alloc)
		testing.expect(t, rerr2 == nil)
		defer tape.destroy_document(&rebuilt2)
		want2 := [8]i64{70, 60, 50, 40, 20, 111, 0, 999}
		for wv, idx in want2 {
			en, p := tape.element(tape.Reader{doc = &rebuilt2}, tape.ROOT, idx)
			testing.expect(t, p == .Found)
			num, nok := tape.node_number(&rebuilt2, en)
			testing.expect(t, nok && i64(num.bits) == wv)
		}
	}

	// 3. Leaf-only splice OOM sweep (0 leaks / bad frees).
	{
		src := make([dynamic]u8, 0, 64, alloc)
		defer delete(src)
		append(&src, MB_MAP, 3)
		_ = mb_put_str(&src, "a")
		_ = mb_put_i64(&src, 1)
		_ = mb_put_str(&src, "b")
		_ = mb_put_i64(&src, 2)
		_ = mb_put_str(&src, "c")
		_ = mb_put_i64(&src, 3)
		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		sw := util.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
			d := (^tape.Document)(data)
			ov: edit.Overlay
			if edit.init(&ov, d, a) != nil { return }
			defer edit.destroy(&ov)
			if _, e := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(10)); e != nil { return }
			if _, e := edit.set_path(&ov, {tape.Name("c")}, edit.val_string("hi")); e != nil { return }
			spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
			res, cerr := edit.commit_binary(&ov, &spec, {}, a)
			if cerr == nil {
				edit.destroy_commit_result(&res)
			}
		}, &doc, limit = 600)
		testing.expectf(t, sw.bad == 0, "binary leaf-splice OOM sweep leaked/bad-freed %d runs (first_bad=%d)", sw.bad, sw.first_bad)
		testing.expect(t, sw.refused > 0)
	}
}
