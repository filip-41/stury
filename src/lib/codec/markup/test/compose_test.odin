package markup_test

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/codec/markup"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit/util"

@(private = "file")
mm_open_ov :: proc(t: ^testing.T, doc: ^tape.Document, ov: ^edit.Overlay, s: string, is_html: bool) -> edit.Handle {
	alloc := context.allocator
	derr: tape.Error
	doc^, derr = mm_build(transmute([]u8)s, is_html, alloc)
	testing.expect(t, derr == nil)
	testing.expect(t, edit.init(ov, doc, alloc) == nil)
	rh, _ := edit.ensure_root(ov)
	return rh
}

@(private = "file")
mm_expect_commit :: proc(t: ^testing.T, ov: ^edit.Overlay, spec: ^markup.Compose_Spec, want: string, opts := edit.Options{}) {
	res, cerr := markup.commit(ov, spec, opts, context.allocator)
	testing.expectf(t, cerr == nil, "markup.commit failed: %v", cerr)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, string(res.bytes), want)
}

@(test)
compose_markup_xml_html_attrs_comments_and_reflow :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. HTML5 boolean/unquoted/quoted attrs, `<br/>` attr insert, `--` comments allowed by custom `comment_valid`,
	//    and `case_fold` deleting mixed-case duplicates (`<P>` + `<p>`).
	{
		hdoc: tape.Document; hov: edit.Overlay
		rh := mm_open_ov(t, &hdoc, &hov, `<input disabled><div class=foo>hi</div><br/><P>1</P><p>2</p>`, true)
		defer tape.destroy_document(&hdoc); defer edit.destroy(&hov)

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
		mm_expect_commit(t, &hov, &spec, `<input disabled="yes"><!-- a -- b --><div class="a b">hi</div><br id="1"/>`)
	}

	// 2. XML default `comment_valid` rejects `--` even when `reflow = true` (Group 1 `.Format_Impossible`).
	{
		xdoc: tape.Document; xov: edit.Overlay
		rh := mm_open_ov(t, &xdoc, &xov, `<r><a/></r>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&xov)
		_, r_b, _ := edit.lookup_member(&xov, rh, "r")
		r_h, _ := edit.handle_for_base(&xov, r_b, rh)
		_, a_b, _ := edit.lookup_member(&xov, r_h, "a")
		a_h, _ := edit.handle_for_base(&xov, a_b, r_h)
		testing.expect(t, edit.set_fact(&xov, a_h, .Comment, {"bad -- comment"}) == nil)

		spec := mm_spec(false)
		res, cerr := markup.commit(&xov, &spec, {reflow = true}, alloc)
		edit.destroy_commit_result(&res)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Bad_Xml_Comment && ref.group == .Format_Impossible)
	}

	// 3. XML non-contiguous comments preserve intervening `<?pi keep?>`, `<a/>` expands with `.Comment_Foot`.
	{
		xdoc: tape.Document; xov: edit.Overlay
		rh := mm_open_ov(t, &xdoc, &xov, `<r><!-- c1 --><?pi keep?><!-- c2 --><a/></r>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&xov)
		_, r_b, _ := edit.lookup_member(&xov, rh, "r")
		r_h, _ := edit.handle_for_base(&xov, r_b, rh)
		_, a_b, _ := edit.lookup_member(&xov, r_h, "a")
		a_h, _ := edit.handle_for_base(&xov, a_b, r_h)
		testing.expect(t, edit.set(&xov, a_h, edit.val_string("hi")) == nil)
		testing.expect(t, edit.set_fact(&xov, a_h, .Comment, {"new"}) == nil)
		testing.expect(t, edit.set_fact(&xov, a_h, .Comment_Foot, {"end"}) == nil)

		spec := mm_spec(false)
		mm_expect_commit(t, &xov, &spec, `<r><!-- new --><?pi keep?><a>hi<!-- end --></a></r>`)
	}

	// 4. XML element replacement + `splice_document` parity (`mm_walk_fragment_xml`), rename, reorder with `#text` reflow.
	{
		xdoc: tape.Document; xov: edit.Overlay
		_ = mm_open_ov(t, &xdoc, &xov, `<root><a id="1">old</a><b>keep</b></root>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&xov)
		_, _ = edit.set_path(&xov, {tape.Name("root"), tape.Name("a")}, edit.val_string("ONE_UPDATED"))

		spec := mm_spec(false)
		res, cerr := markup.commit(&xov, &spec, {}, alloc)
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
		xdoc: tape.Document; xov: edit.Overlay
		rh := mm_open_ov(t, &xdoc, &xov, `<r>hello<a>1</a><b>2</b></r>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&xov)
		_, r_b, _ := edit.lookup_member(&xov, rh, "r")
		r_h, _ := edit.handle_for_base(&xov, r_b, rh)
		testing.expect(t, edit.reorder(&xov, r_h, {2, 1, 0}) == nil)

		spec := mm_spec(false)
		r0, e0 := markup.commit(&xov, &spec, {reflow = false}, alloc)
		edit.destroy_commit_result(&r0)
		ref, is_ref := e0.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Layout_Reflow_Needed && ref.group == .Layout_Conflict)

		r1, e1 := markup.commit(&xov, &spec, {reflow = true}, alloc)
		testing.expect(t, e1 == nil)
		defer edit.destroy_commit_result(&r1)
		testing.expect(t, len(r1.rewritten) == 1)
		testing.expect_value(t, string(r1.bytes), `<r><b>2</b><a>1</a>hello</r>`)
	}

	// 6. Void element content refusal, empty/nested markup array refusals, rename element tags.
	{
		hdoc, herr := mm_build(transmute([]u8)string(`<br><p>one</p>`), true, alloc)
		testing.expect(t, herr == nil)
		defer tape.destroy_document(&hdoc)

		spec := mm_spec(true)
		{
			hov: edit.Overlay; testing.expect(t, edit.init(&hov, &hdoc, alloc) == nil); defer edit.destroy(&hov)
			_, _ = edit.set_path(&hov, {tape.Name("br")}, edit.val_string("bad"))
			r, e := markup.commit(&hov, &spec, {}, alloc); edit.destroy_commit_result(&r)
			ref, is_ref := e.(edit.Refusal); testing.expect(t, is_ref && ref.kind == .Void_Content)
		}
		{
			hov: edit.Overlay; testing.expect(t, edit.init(&hov, &hdoc, alloc) == nil); defer edit.destroy(&hov)
			_, _ = edit.set_path(&hov, {tape.Name("p")}, edit.val_array())
			r, e := markup.commit(&hov, &spec, {}, alloc); edit.destroy_commit_result(&r)
			ref, is_ref := e.(edit.Refusal); testing.expect(t, is_ref && ref.kind == .Empty_Markup_Array)
		}
		{
			hov: edit.Overlay; testing.expect(t, edit.init(&hov, &hdoc, alloc) == nil); defer edit.destroy(&hov)
			rh, _ := edit.ensure_root(&hov)
			testing.expect(t, edit.rename_member(&hov, rh, "p", "div") == nil)
			mm_expect_commit(t, &hov, &spec, `<br><div>one</div>`)
		}
	}
}

@(test)
compose_markup_oom_sweep_and_bounded_arena :: proc(t: ^testing.T) {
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
		res, cerr := markup.commit(&ov, &spec, {}, a)
		if cerr == nil {
			edit.destroy_commit_result(&res)
		}
	}, &xdoc, limit = 600)
	testing.expectf(t, sw_m.bad == 0, "markup OOM sweep leaked/bad-freed %d runs (first_bad=%d)", sw_m.bad, sw_m.first_bad)
	testing.expect(t, sw_m.refused > 0)

	// Bounded 16 KiB caller arena succeeds on single-scalar `markup.commit`.
	{
		backing: [16 * 1024]u8
		ba: mem.Arena
		doc1, err1 := mm_build(transmute([]u8)string(`<r><a>1</a></r>`), false, alloc)
		testing.expect(t, err1 == nil)
		defer tape.destroy_document(&doc1)
		xov: edit.Overlay
		testing.expect(t, edit.init(&xov, &doc1, alloc) == nil)
		defer edit.destroy(&xov)
		_, _ = edit.set_path(&xov, {tape.Name("r"), tape.Name("a")}, edit.Edit_Value{kind = .Raw, text = "2"})
		mem.arena_init(&ba, backing[:])
		xspec := mm_spec(false)
		xres, xcerr := markup.commit(&xov, &xspec, {}, mem.arena_allocator(&ba))
		testing.expect(t, xcerr == nil && string(xres.bytes) == `<r><a>2</a></r>`)
	}
}

@(test)
compose_markup_base_ref_container_delta :: proc(t: ^testing.T) {
	util.deadline(t)
	spec := mm_spec(false)

	// 1. Insert a `.Base_Ref` container and mutate inside it (`n.base == NO_NODE, n.base_ref != NO_NODE, .Container_Delta`).
	{
		xdoc: tape.Document; ov: edit.Overlay
		rh := mm_open_ov(t, &xdoc, &ov, `<r><a><x>1</x><y>2</y></a></r>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&ov)
		_, r_b, _ := edit.lookup_member(&ov, rh, "r")
		r_h, _ := edit.handle_for_base(&ov, r_b, rh)
		_, a_b, _ := edit.lookup_member(&ov, r_h, "a")

		copy_h, cerr := edit.insert_member(&ov, r_h, -1, "copy", edit.val_base_ref(a_b))
		testing.expect(t, cerr == nil)
		_, _ = edit.set_member(&ov, copy_h, "x", edit.val_string("9"))
		testing.expect(t, edit.del_member(&ov, copy_h, "y") == nil)
		_, _ = edit.insert_member(&ov, copy_h, -1, "z", edit.val_string("3"))
		mm_expect_commit(t, &ov, &spec, `<r><a><x>1</x><y>2</y></a><copy><x>9</x><z>3</z></copy></r>`)
	}

	// 2. Replace an existing base element with `val_base_ref(other)` and mutate into `.Container_Delta`.
	{
		xdoc: tape.Document; ov: edit.Overlay
		rh := mm_open_ov(t, &xdoc, &ov, `<r><a><old>0</old></a><b><k>1</k><m>2</m></b><e/></r>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&ov)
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
		testing.expect(t, edit.set(&ov, e_h, edit.val_base_ref(b_b)) == nil)
		testing.expect(t, edit.del_member(&ov, e_h, "k") == nil)
		mm_expect_commit(t, &ov, &spec, `<r><a copied="yes"><k>1</k><n>3</n></a><b><k>1</k><m>2</m></b><e><m>2</m></e></r>`)
	}

	// 3. Replace ROOT with `val_base_ref(tape.ROOT)` and rename its root element -> commits cleanly!
	{
		xdoc: tape.Document; ov: edit.Overlay
		rh := mm_open_ov(t, &xdoc, &ov, `<r><a>1</a></r>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&ov)
		testing.expect(t, edit.set(&ov, rh, edit.val_base_ref(tape.ROOT)) == nil)
		testing.expect(t, edit.rename_member(&ov, rh, "r", "root2") == nil)
		mm_expect_commit(t, &ov, &spec, `<root2><a>1</a></root2>`)
	}

	// 4. Grouped array replacement inside container delta keeps surviving interleaved siblings in place.
	{
		xdoc: tape.Document; ov: edit.Overlay
		rh := mm_open_ov(t, &xdoc, &ov, `<r><b id="1">x</b><m/><b id="2">y</b><b id="3">z</b><d/></r>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&ov)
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
		mm_expect_commit(t, &ov, &spec, `<r><b id="1">x</b><m/><b id="2">y</b></r>`)
	}
}

@(test)
compose_markup_edge_cases_and_deep_iterative :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. Deleting an attribute immediately followed by another attribute with no whitespace preserves one space.
	{
		hdoc: tape.Document; ov: edit.Overlay
		rh := mm_open_ov(t, &hdoc, &ov, `<div id="1"class="2">hi</div>`, true)
		defer tape.destroy_document(&hdoc); defer edit.destroy(&ov)
		_, div_b, _ := edit.lookup_member(&ov, rh, "div")
		div_h, _ := edit.handle_for_base(&ov, div_b, rh)
		testing.expect(t, edit.del_fact(&ov, div_h, .Attribute, "id") == nil)
		spec := mm_spec(true)
		mm_expect_commit(t, &ov, &spec, `<div class="2">hi</div>`)
	}
	// A8: deleting quoted attr after unquoted attr preserves separating space.
	{
		hdoc: tape.Document; ov: edit.Overlay
		rh := mm_open_ov(t, &hdoc, &ov, `<div a=1 b="2"c="3"></div>`, true)
		defer tape.destroy_document(&hdoc); defer edit.destroy(&ov)
		_, div_b, _ := edit.lookup_member(&ov, rh, "div")
		div_h, _ := edit.handle_for_base(&ov, div_b, rh)
		testing.expect(t, edit.del_fact(&ov, div_h, .Attribute, "b") == nil)
		spec := mm_spec(true)
		mm_expect_commit(t, &ov, &spec, `<div a=1 c="3"></div>`)
	}

	// 2. HTML5 void element `<br>` (non-self-closing) must refuse `.Comment_Foot` with `.Fact_No_Place`.
	{
		hdoc: tape.Document; ov: edit.Overlay
		rh := mm_open_ov(t, &hdoc, &ov, `<br><p>ok</p>`, true)
		defer tape.destroy_document(&hdoc); defer edit.destroy(&ov)
		_, br_b, _ := edit.lookup_member(&ov, rh, "br")
		br_h, _ := edit.handle_for_base(&ov, br_b, rh)
		testing.expect(t, edit.set_fact(&ov, br_h, .Comment_Foot, {"bad"}) == nil)
		spec := mm_spec(true)
		res, cerr := markup.commit(&ov, &spec, {}, alloc)
		edit.destroy_commit_result(&res)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Fact_No_Place, "expected Fact_No_Place on void <br>, got %v", cerr)
	}

	// 3. Deeply nested overlay object spelling and in-place replacement (4,000 levels) succeed iteratively.
	{
		DEPTH :: 4000
		xdoc: tape.Document; ov: edit.Overlay
		_ = mm_open_ov(t, &xdoc, &ov, `<r><a>old</a></r>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&ov)
		cur, err := edit.new_node(&ov, edit.val_string("leaf"))
		testing.expect(t, err == nil)
		for _ in 0 ..< DEPTH {
			cur, err = edit.new_node(&ov, edit.val_object({{key = "n", value = cur}}))
			testing.expect(t, err == nil)
		}
		_, serr := edit.set_path(&ov, {tape.Name("r"), tape.Name("a")}, edit.val_object({{key = "n", value = cur}}))
		testing.expect(t, serr == nil)
		spec := mm_spec(false)
		res, cerr := markup.commit(&ov, &spec, {}, alloc)
		testing.expectf(t, cerr == nil, "deep iterative spell failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, len(res.bytes), 6 + (DEPTH + 1) * 7 + 4 + 8)
	}

	// 4. With `hoist_xmlns = true`, moving a `Base_Ref` element into another scope hoists inherited `xmlns:prefix`.
	{
		xdoc: tape.Document; ov: edit.Overlay
		_ = mm_open_ov(t, &xdoc, &ov, `<r><a xmlns:p="urn:one"><p:x k="1">v</p:x></a><b/></r>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&ov)
		rd := tape.Reader{doc = &xdoc}
		rn, _ := tape.member(rd, tape.ROOT, "r")
		an, _ := tape.member(rd, rn, "a")
		px_b, _ := tape.member(rd, an, "p:x")
		bn, _ := tape.member(rd, rn, "b")
		hb, _ := edit.handle_for_base(&ov, bn)
		ih, _ := edit.new_node(&ov, edit.val_base_ref(px_b))
		entries := [1]edit.Object_Entry{{key = "p:x", value = ih}}
		testing.expect_value(t, edit.set(&ov, hb, edit.val_object(entries[:])), nil)
		spec := mm_spec(false)
		spec.hoist_xmlns = true
		mm_expect_commit(t, &ov, &spec, `<r><a xmlns:p="urn:one"><p:x k="1">v</p:x></a><b><p:x xmlns:p="urn:one" k="1">v</p:x></b></r>`)
	}

	// A1 (R1-C1): DTD defaulted attr pointing outside start tag is decoded, not raw-copied.
	{
		xdoc: tape.Document; ov: edit.Overlay
		rh := mm_open_ov(t, &xdoc, &ov, `<!-- a role CDATA "def" --><r><a>x</a></r>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&ov)
		_, r_b, _ := edit.lookup_member(&ov, rh, "r")
		r_h, _ := edit.handle_for_base(&ov, r_b, rh)
		_, a_b, _ := edit.lookup_member(&ov, r_h, "a")
		orig_facts := xdoc.facts
		defer { xdoc.facts = orig_facts }
		dtd_facts := [1]tape.Fact{{node = a_b, kind = .Attribute, lo = 7, n = 16, spelling = 4}}
		xdoc.facts = dtd_facts[:]
		xdoc.present += {.Attribute}
		_, _ = edit.insert_member(&ov, r_h, -1, "b", edit.val_base_ref(a_b))
		spec := mm_spec(false)
		mm_expect_commit(t, &ov, &spec, `<!-- a role CDATA "def" --><r><a>x</a><b role="def">x</b></r>`)
	}

	// A2 (R1-C2): array-replace + reorder/rename refuses instead of emitting overlapping splices.
	{
		xdoc: tape.Document; ov: edit.Overlay
		rh := mm_open_ov(t, &xdoc, &ov, `<r><a>1</a><b>2</b></r>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&ov)
		_, r_b, _ := edit.lookup_member(&ov, rh, "r"); r_h, _ := edit.handle_for_base(&ov, r_b, rh)
		_, a_b, _ := edit.lookup_member(&ov, r_h, "a"); a_h, _ := edit.handle_for_base(&ov, a_b, r_h)
		e0, _ := edit.new_node(&ov, edit.val_string("x")); e1, _ := edit.new_node(&ov, edit.val_string("y"))
		testing.expect(t, edit.set(&ov, a_h, edit.val_array({e0, e1})) == nil)
		testing.expect(t, edit.reorder(&ov, r_h, {1, 0}) == nil)
		spec := mm_spec(false)
		res, cerr := markup.commit(&ov, &spec, {}, alloc); edit.destroy_commit_result(&res)
		ref, is_ref := cerr.(edit.Refusal); testing.expect(t, is_ref && ref.kind == .Layout_Reflow_Needed)
	}

	// A3 (R1-C3 + G174-F03): reorder when all base items deleted + `#text` insert succeeds in requested order.
	{
		xdoc: tape.Document; ov: edit.Overlay
		rh := mm_open_ov(t, &xdoc, &ov, `<r><a>1</a><b>2</b></r>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&ov)
		_, r_b, _ := edit.lookup_member(&ov, rh, "r"); r_h, _ := edit.handle_for_base(&ov, r_b, rh)
		testing.expect(t, edit.del_member(&ov, r_h, "a") == nil)
		testing.expect(t, edit.del_member(&ov, r_h, "b") == nil)
		_, _ = edit.insert_member(&ov, r_h, -1, tape.TEXT_KEY, edit.val_string("hi"))
		_, _ = edit.insert_member(&ov, r_h, -1, "c", edit.val_string("3"))
		testing.expect(t, edit.reorder(&ov, r_h, {3, 2}) == nil)
		spec := mm_spec(false)
		mm_expect_commit(t, &ov, &spec, `<r><c>3</c>hi</r>`)
	}

	// A4 (G174-F02) + A6 (R1-C6): deleting element preserves intervening `<?pi?>`, deletes orphaned comment.
	{
		xdoc: tape.Document; ov: edit.Overlay
		rh := mm_open_ov(t, &xdoc, &ov, `<r><!-- c1 --><?pi keep?><a>1</a><b>2</b></r>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&ov)
		_, r_b, _ := edit.lookup_member(&ov, rh, "r"); r_h, _ := edit.handle_for_base(&ov, r_b, rh)
		testing.expect(t, edit.del_member(&ov, r_h, "a") == nil)
		spec := mm_spec(false)
		mm_expect_commit(t, &ov, &spec, `<r><?pi keep?><b>2</b></r>`)
	}

	// A5 (R1-C4) + A7 (R1-C5): array replace preserves comment/foot facts; anchor insert respects comment bounds.
	{
		xdoc: tape.Document; ov: edit.Overlay
		rh := mm_open_ov(t, &xdoc, &ov, `<r><!-- head --><a>1</a><!-- note --><a>2</a></r>`, false)
		defer tape.destroy_document(&xdoc); defer edit.destroy(&ov)
		_, r_b, _ := edit.lookup_member(&ov, rh, "r"); r_h, _ := edit.handle_for_base(&ov, r_b, rh)
		c, _ := tape.named(tape.Reader{doc = &xdoc}, r_b, "a"); defer tape.destroy_children(&c)
		_, a0, _ := tape.next_child(tape.Reader{doc = &xdoc}, &c)
		_, a1, _ := tape.next_child(tape.Reader{doc = &xdoc}, &c)
		a0_h, _ := edit.handle_for_base(&ov, a0, r_h)
		e0, _ := edit.new_node(&ov, edit.val_string("x")); ref1, _ := edit.new_node(&ov, edit.val_base_ref(a1))
		testing.expect(t, edit.set(&ov, a0_h, edit.val_array({e0, ref1})) == nil)
		testing.expect(t, edit.set_fact(&ov, a0_h, .Comment, {"hdr"}) == nil)
		testing.expect(t, edit.set_fact(&ov, a0_h, .Comment_Foot, {"ft"}) == nil)
		spec := mm_spec(false)
		mm_expect_commit(t, &ov, &spec, `<r><!-- hdr --><a>x<!-- ft --></a><!-- note --><a>2</a></r>`)
	}

	// C1: `collect_doc_attrs` frees partial entries and returns nil on mid-loop OOM.
	{
		src := transmute([]u8)string(`a="1" b="2"`)
		facts := [2]tape.Fact{{node = 0, kind = .Attribute, lo = 0, n = 5, spelling = 1}, {node = 0, kind = .Attribute, lo = 6, n = 5, spelling = 1}}
		doc := tape.Document{src = src, facts = facts[:]}
		for limit in 0 ..< 5 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, alloc)
			fa := util.Failing{backing = mem.tracking_allocator(&track), fail_at = limit, sticky = true}
			buf: [dynamic]u8
			buf.allocator = util.failing_allocator(&fa)
			defer delete(buf)
			out, oerr := markup.collect_doc_attrs(&doc, 0, &buf, util.failing_allocator(&fa))
			testing.expect(t, oerr == .Out_Of_Memory && out == nil && len(track.allocation_map) == 0)
			mem.tracking_allocator_destroy(&track)
		}
	}
}
