package toml_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"
import "stury:formats/toml"

@(test)
toml_edit_preserves_sections_comments_and_inline_tables :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string("# top comment\nname = 'lit' # keep me\ninline = { x = 1, y = 2 }\n\n[server]\nhost = \"localhost\"\nport = 8080\n")
	doc, err := toml.build(src, .Toml_1_0, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: toml.Overlay
	testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
	defer toml.edit_destroy(&ov)

	_, e1 := edit.set_path(&ov, {tape.Name("server"), tape.Name("port")}, edit.val_int(9090))
	testing.expect(t, e1 == nil)
	_, e2 := edit.set_path(&ov, {tape.Name("inline"), tape.Name("z")}, edit.val_int(3))
	testing.expect(t, e2 == nil)

	res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
	testing.expect(t, cerr == nil)
	defer edit.destroy_commit_result(&res)

	got := string(res.bytes)
	testing.expect(t, strings.contains(got, "# top comment"))
	testing.expect(t, strings.contains(got, "name = 'lit' # keep me"))
	testing.expect(t, strings.contains(got, "port = 9090"))
	testing.expect(t, strings.contains(got, "z = 3"))
}

@(test)
toml_edit_group2_section_before_top_level_line_and_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Group 2: reordering root so `[sec]` is requested before top-level key `a` keeps `a` above `[sec]`!
	{
		src := transmute([]u8)string("a = 1\n\n[sec]\nx = 2\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		// Request section (idx 1) before top-level key `a` (idx 0).
		testing.expect(t, edit.reorder(&ov, root_h, {1, 0}) == nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		// Must parse back with `a` still in root table and `sec.x == 2`!
		check_doc, berr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expect(t, berr == nil)
		defer tape.destroy_document(&check_doc)
		_, pa := tape.member(tape.Reader{doc = &check_doc}, tape.ROOT, "a")
		testing.expect_value(t, pa, tape.Presence.Found)
		sec_n, ps := tape.member(tape.Reader{doc = &check_doc}, tape.ROOT, "sec")
		testing.expect_value(t, ps, tape.Presence.Found)
		_, px := tape.member(tape.Reader{doc = &check_doc}, sec_n, "x")
		testing.expect_value(t, px, tape.Presence.Found)
	}

	// Group 1 refusals: null in TOML, control byte in comment, invalid datetime tag (refused even with reflow=true!).
	{
		src := transmute([]u8)string("a = \"not-a-date\"\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		// Null refusal.
		ov1: toml.Overlay
		testing.expect(t, toml.edit_init(&ov1, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov1)
		_, _ = edit.set_path(&ov1, {tape.Name("a")}, edit.val_null())
		_, e_null := toml.commit(&ov1, .Toml_1_0, {reflow = true}, alloc)
		r1, ok1 := e_null.(edit.Refusal)
		testing.expect(t, ok1 && r1.group == .Format_Impossible && r1.kind == .Unspellable_Value)

		// Control byte in comment refusal.
		ov2: toml.Overlay
		testing.expect(t, toml.edit_init(&ov2, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov2)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(&ov2, an)
		_ = edit.set_fact(&ov2, ha, .Comment, {"bad\x01ctrl"})
		_, e_ctrl := toml.commit(&ov2, .Toml_1_0, {reflow = true}, alloc)
		r2, ok2 := e_ctrl.(edit.Refusal)
		testing.expect(t, ok2 && r2.group == .Format_Impossible && r2.kind == .Fact_No_Place)

		// Invalid datetime tag refusal.
		ov3: toml.Overlay
		testing.expect(t, toml.edit_init(&ov3, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov3)
		ha3, _ := edit.handle_for_base(&ov3, an)
		_ = edit.set_fact(&ov3, ha3, .Tag, {"date-local"})
		_, e_dt := toml.commit(&ov3, .Toml_1_0, {reflow = true}, alloc)
		r3, ok3 := e_dt.(edit.Refusal)
		testing.expect(t, ok3 && r3.group == .Format_Impossible && r3.kind == .Fact_No_Place)
	}
}

@(test)
toml_edit_reflow_multiline_quotes_sections_renames_and_aot :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Full reflow (`reflow = true` replacing a header table via `toml.write`!) + multiline `"` end escaping + `.@tag = "date"`.
	{
		src := transmute([]u8)string("d = \"2026-01-02\"\ns = \"old\"\n\n[tbl]\nx = 1\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)

		dn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "d")
		dh, _ := edit.handle_for_base(&ov, dn)
		testing.expect(t, edit.set_fact(&ov, dh, .Tag, {"date"}) == nil)

		sh, _ := edit.set_path(&ov, {tape.Name("s")}, edit.val_string("ends with quote\""))
		testing.expect(t, edit.set_style(&ov, sh, .Multiline_Double) == nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "d = 2026-01-02\n"))
		testing.expect(t, strings.contains(got, "ends with quote\\\"\"\"\""))

		// Verify reflow replacing `[tbl]` with scalar succeeds cleanly!
		_, _ = edit.set_path(&ov, {tape.Name("tbl")}, edit.val_int(99))
		res2, cerr2 := toml.commit(&ov, .Toml_1_0, {reflow = true}, alloc)
		testing.expect(t, cerr2 == nil)
		defer edit.destroy_commit_result(&res2)
		testing.expect(t, strings.contains(string(res2.bytes), "tbl = 99"))
	}

	// 2. Normalized section header matching (`[ a . b ]` and `['c']`), `rename_member`, and multiline inline `#` comment (no double comma!).
	{
		src := transmute([]u8)string("arr = [\n  1, # first\n  2\n]\ninline = { a = 1, b = 2 }\n\n[ a . b ]\nk = 1\n\n['c']\nv = 2\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)

		arr_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "arr")
		arr_h, _ := edit.handle_for_base(&ov, arr_n)
		_, _ = edit.insert_element(&ov, arr_h, -1, edit.val_int(3))

		inl_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "inline")
		inl_h, _ := edit.handle_for_base(&ov, inl_n)
		testing.expect(t, edit.rename_member(&ov, inl_h, "a", "alpha") == nil)

		a_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ab_n, _ := tape.member(tape.Reader{doc = &doc}, a_n, "b")
		ab_h, _ := edit.handle_for_base(&ov, ab_n)
		_, _ = edit.insert_member(&ov, ab_h, -1, "k2", edit.val_int(2))

		c_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "c")
		c_h, _ := edit.handle_for_base(&ov, c_n)
		testing.expect(t, edit.rename_member(&ov, c_h, "v", "val") == nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, !strings.contains(got, ",,"))
		testing.expect(t, strings.contains(got, "alpha = 1"))
		testing.expect(t, strings.contains(got, "k2 = 2"))
		testing.expect(t, strings.contains(got, "val = 2"))
	}

	// 3. `[[arr]]` AOT deletion also removes its `[arr.sub]` subtable, and insertion respects `ins.at`!
	{
		src := transmute([]u8)string("[[items]]\nname = \"first\"\n\n[items.sub]\nx = 1\n\n[[items]]\nname = \"second\"\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)

		it_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "items")
		it_h, _ := edit.handle_for_base(&ov, it_n)
		testing.expect(t, edit.del_element(&ov, it_h, 0) == nil)

		nv, _ := edit.new_node(&ov, edit.val_string("zero"))
		es := [1]edit.Object_Entry{{key = "name", value = nv}}
		_, _ = edit.insert_element(&ov, it_h, 0, edit.val_object(es[:]))

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, !strings.contains(got, "[items.sub]"))
		testing.expect(t, strings.index(got, `name = "zero"`) < strings.index(got, `name = "second"`))
	}
}

@(test)
toml_edit_aot_subtables_implicit_and_dotted_tables :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. AOT `[items.sub]` isolation: editing, inserting, renaming, deleting on `items[1].sub` leaves `items[0].sub` untouched;
	//    inserting scalar/subtable into `items[0]` stays inside `items[0]` (never at EOF inside `[other]`).
	{
		src := transmute([]u8)string("[[items]]\nname = \"zero\"\n[items.sub]\nx = 1\n\n[[items]]\nname = \"one\"\n[items.sub]\nx = 2\ny = 3\n\n[other]\nz = 9\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)

		it_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "items")
		it1, _ := tape.element(tape.Reader{doc = &doc}, it_n, 1)
		sub1, _ := tape.member(tape.Reader{doc = &doc}, it1, "sub")
		sub1_h, _ := edit.handle_for_base(&ov, sub1)
		testing.expect(t, edit.del_member(&ov, sub1_h, "y") == nil)
		testing.expect(t, edit.rename_member(&ov, sub1_h, "x", "x_new") == nil)
		_, _ = edit.insert_member(&ov, sub1_h, -1, "added", edit.val_int(77))

		it0, _ := tape.element(tape.Reader{doc = &doc}, it_n, 0)
		it0_h, _ := edit.handle_for_base(&ov, it0)
		_, _ = edit.insert_member(&ov, it0_h, -1, "tag", edit.val_string("zero-tag"))

		spliced, res, cerr := toml.commit_document(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "AOT subtable commit failed: %v", cerr)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)

		chk, berr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expectf(t, berr == nil, "AOT output invalid TOML:\n%s", string(res.bytes))
		defer tape.destroy_document(&chk)

		r := tape.Reader{doc = &chk}
		c_items, _ := tape.member(r, tape.ROOT, "items")
		c0, _ := tape.element(r, c_items, 0)
		c0_tag, p_tag := tape.member(r, c0, "tag")
		testing.expect_value(t, p_tag, tape.Presence.Found)
		_ = c0_tag
		c0_sub, _ := tape.member(r, c0, "sub")
		c0_x, p0x := tape.member(r, c0_sub, "x")
		testing.expect_value(t, p0x, tape.Presence.Found)
		_ = c0_x

		c1, _ := tape.element(r, c_items, 1)
		c1_sub, _ := tape.member(r, c1, "sub")
		_, p1x := tape.member(r, c1_sub, "x_new")
		_, p1y := tape.member(r, c1_sub, "y")
		_, p1a := tape.member(r, c1_sub, "added")
		testing.expect_value(t, p1x, tape.Presence.Found)
		testing.expect(t, p1y != .Found)
		testing.expect_value(t, p1a, tape.Presence.Found)

		c_other, _ := tape.member(r, tape.ROOT, "other")
		_, p_ot := tape.member(r, c_other, "tag")
		testing.expect(t, p_ot != .Found)
	}

	// 2. Implicit super-table (`[a.b]` present, `[a]` absent) with trailing `[other]`:
	//    batching scalar inserts into `a` emits ONE `[a]` header before `[other]` (never inside `[other]`).
	{
		src := transmute([]u8)string("[a.b]\nx = 1\n\n[other]\ny = 2\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a"), tape.Name("k1")}, edit.val_int(10))
		_, _ = edit.set_path(&ov, {tape.Name("a"), tape.Name("k2")}, edit.val_int(20))

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "implicit super-table commit failed: %v", cerr)
		defer edit.destroy_commit_result(&res)

		chk, berr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expectf(t, berr == nil, "implicit output invalid TOML:\n%s", string(res.bytes))
		defer tape.destroy_document(&chk)

		r := tape.Reader{doc = &chk}
		ca, _ := tape.member(r, tape.ROOT, "a")
		_, pk1 := tape.member(r, ca, "k1")
		_, pk2 := tape.member(r, ca, "k2")
		testing.expect_value(t, pk1, tape.Presence.Found)
		testing.expect_value(t, pk2, tape.Presence.Found)
		co, _ := tape.member(r, tape.ROOT, "other")
		_, pok1 := tape.member(r, co, "k1")
		testing.expect(t, pok1 != .Found)
	}

	// 3. Dotted-key table (`a.b = 1` at root AND `[sec]\na.b = 1`) + split dotted table delete/rename.
	{
		src := transmute([]u8)string("a.b = 1\nz = 0\na.c = 2\n\n[sec]\nd.x = 5\n\n[other]\ny = 9\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		// Rename/insert on split root dotted table `a` AND insert on `[sec]` dotted table `d`.
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ah, _ := edit.handle_for_base(&ov, an)
		_, _ = edit.insert_member(&ov, ah, -1, "k", edit.val_int(3))
		testing.expect(t, edit.del_member(&ov, ah, "c") == nil)
		_, _ = edit.set_path(&ov, {tape.Name("sec"), tape.Name("d"), tape.Name("w")}, edit.val_int(6))

		spliced, res, cerr := toml.commit_document(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "dotted table commit failed: %v", cerr)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)

		chk, berr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expectf(t, berr == nil, "dotted output invalid TOML:\n%s", string(res.bytes))
		defer tape.destroy_document(&chk)

		r := tape.Reader{doc = &chk}
		ca, _ := tape.member(r, tape.ROOT, "a")
		_, pk := tape.member(r, ca, "k")
		_, pc := tape.member(r, ca, "c")
		_, pz := tape.member(r, tape.ROOT, "z")
		testing.expect_value(t, pk, tape.Presence.Found)
		testing.expect(t, pc != .Found)
		testing.expect_value(t, pz, tape.Presence.Found)

		csec, _ := tape.member(r, tape.ROOT, "sec")
		cd, _ := tape.member(r, csec, "d")
		_, pw := tape.member(r, cd, "w")
		testing.expect_value(t, pw, tape.Presence.Found)

		coth, _ := tape.member(r, tape.ROOT, "other")
		_, pok := tape.member(r, coth, "k")
		_, pow := tape.member(r, coth, "w")
		testing.expect(t, pok != .Found && pow != .Found)
	}

	// 4. Incremental `commit_document` leaf edit on TOML + full-reflow cleanup with prior splices (zero leaks).
	{
		src := transmute([]u8)string("a = 1\n[tbl]\nx = 2\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov1: toml.Overlay
		testing.expect(t, toml.edit_init(&ov1, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov1)
		_, _ = edit.set_path(&ov1, {tape.Name("a")}, edit.val_int(42))
		spliced, res, cerr := toml.commit_document(&ov1, .Toml_1_0, {}, alloc)
		testing.expect(t, cerr == nil)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a = 42\n[tbl]\nx = 2\n")

		// Full reflow cleanup after emitting `a = 42` splice and replacing header table `[tbl]`.
		_, _ = edit.set_path(&ov1, {tape.Name("tbl")}, edit.val_int(99))
		res2, cerr2 := toml.commit(&ov1, .Toml_1_0, {reflow = true}, alloc)
		testing.expect(t, cerr2 == nil)
		defer edit.destroy_commit_result(&res2)
		testing.expect(t, strings.contains(string(res2.bytes), "tbl = 99"))
	}

	// 5. TOML reorder on implicit super-table (`!found_sec`) with inserted scalar MUST emit `[a]` header!
	{
		src := transmute([]u8)string("[other]\nz = 9\n\n[a.b]\nx = 1\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		an, ap := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		testing.expect_value(t, ap, tape.Presence.Found)
		ha, herr := edit.handle_for_base(&ov, an)
		testing.expect(t, herr == nil)
		_, _ = edit.set_member(&ov, ha, "k", edit.val_int(2))
		testing.expect(t, edit.reorder(&ov, ha, {1, 0}) == nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "implicit super-table reorder failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect_value(t, got, "[other]\nz = 9\n\n[a]\nk = 2\n[a.b]\nx = 1\n")

		parsed, perr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expect(t, perr == nil)
		defer tape.destroy_document(&parsed)
		r := tape.Reader{doc = &parsed}
		ca, pa := tape.member(r, tape.ROOT, "a")
		testing.expect_value(t, pa, tape.Presence.Found)
		vk, pk := tape.member(r, ca, "k")
		testing.expect_value(t, pk, tape.Presence.Found)
		testing.expect_value(t, string(tape.span_bytes(&parsed, parsed.nodes[vk].lo, parsed.nodes[vk].n)), "2")
		coth, _ := tape.member(r, tape.ROOT, "other")
		_, pok := tape.member(r, coth, "k")
		testing.expect(t, pok != .Found)

		// Mixed dotted key (`a.y = 1`) + implicit subtable (`[a.b]`) with inserted scalar + reorder succeeds losslessly without reflow.
		msrc := transmute([]u8)string("a.y = 1\n[a.b]\nx = 1\n")
		mdoc, merr := toml.build(msrc, .Toml_1_0, {}, alloc)
		testing.expect(t, merr == nil)
		defer tape.destroy_document(&mdoc)
		mov: toml.Overlay
		testing.expect(t, toml.edit_init(&mov, &mdoc, alloc) == nil)
		defer toml.edit_destroy(&mov)
		man, map_p := tape.member(tape.Reader{doc = &mdoc}, tape.ROOT, "a")
		testing.expect_value(t, map_p, tape.Presence.Found)
		mha, mherr := edit.handle_for_base(&mov, man)
		testing.expect(t, mherr == nil)
		_, _ = edit.set_member(&mov, mha, "k", edit.val_int(2))
		testing.expect(t, edit.reorder(&mov, mha, {2, 1, 0}) == nil)
		mres, mrcerr := toml.commit(&mov, .Toml_1_0, {reflow = false}, alloc)
		testing.expectf(t, mrcerr == nil, "mixed dotted+implicit reorder failed: %v", mrcerr)
		defer edit.destroy_commit_result(&mres)
		testing.expect_value(t, string(mres.bytes), "a.k = 2\na.y = 1\n[a.b]\nx = 1\n")
		mparsed, mperr := toml.build(mres.bytes, .Toml_1_0, {}, alloc)
		testing.expect(t, mperr == nil)
		tape.destroy_document(&mparsed)
	}
}

@(test)
toml_edit_inline_no_space_comments_and_multiline_strings :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. `1#note` without leading space must never corrupt `1` into `11#note`.
	{
		src := transmute([]u8)string("arr = [\n  1#note\n]\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		arr_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "arr")
		arr_h, _ := edit.handle_for_base(&ov, arr_n)
		_, ierr := edit.insert_element(&ov, arr_h, -1, edit.val_int(2))
		testing.expect(t, ierr == nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "1#note commit failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expectf(t, !strings.contains(got, "11#note"), "corrupted value: %q", got)
		testing.expectf(t, strings.contains(got, "1,#note"), "missing preserved comment: %q", got)

		chk, berr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expectf(t, berr == nil, "invalid TOML:\n%s", got)
		defer tape.destroy_document(&chk)
		r := tape.Reader{doc = &chk}
		ca, _ := tape.member(r, tape.ROOT, "arr")
		e0, _ := tape.element(r, ca, 0)
		e1, _ := tape.element(r, ca, 1)
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[e0].lo, chk.nodes[e0].n)), "1")
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[e1].lo, chk.nodes[e1].n)), "2")
	}

	// 2. `1,#note` without space after comma must never emit `1,,#note`.
	{
		src := transmute([]u8)string("arr = [\n  1,#note\n  2\n]\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		arr_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "arr")
		arr_h, _ := edit.handle_for_base(&ov, arr_n)
		_, _ = edit.insert_element(&ov, arr_h, -1, edit.val_int(3))

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "1,#note commit failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expectf(t, !strings.contains(got, ",,"), "double comma: %q", got)
		testing.expectf(t, strings.contains(got, "1,#note"), "comment lost: %q", got)
	}

	// 3. Single-line inline table containing a multiline string must stay single-line under TOML 1.0.
	{
		src := transmute([]u8)string("t = { a = \"\"\"\nhi\n\"\"\", b = 2 }\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		tn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "t")
		th, _ := edit.handle_for_base(&ov, tn)
		_, ierr := edit.insert_member(&ov, th, -1, "c", edit.val_int(3))
		testing.expect(t, ierr == nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "single-line inline table with multiline string failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expectf(t, strings.contains(got, ", b = 2, c = 3 }"), "unexpected layout: %q", got)
	}

	// 4. Leading `#` comments and foot comment inside a multiline inline array are preserved on delta.
	{
		src := transmute([]u8)string("arr = [\n  # first\n  1,\n  # second\n  2\n  # tail\n]\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		arr_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "arr")
		arr_h, _ := edit.handle_for_base(&ov, arr_n)
		_, _ = edit.insert_element(&ov, arr_h, -1, edit.val_int(3))

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "multiline array comments failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expectf(t, strings.contains(got, "# first"), "lost # first: %q", got)
		testing.expectf(t, strings.contains(got, "# second"), "lost # second: %q", got)
		testing.expectf(t, strings.contains(got, "# tail"), "lost # tail: %q", got)
	}
}

@(test)
toml_edit_dotted_comment_rename_aot_replace_v11_headers_and_foot :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Renaming a dotted key with a leading `#` comment preserves the comment and renames the key segment.
	{
		src := transmute([]u8)string("# keep head\na.b.c = 1\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.rename_member(&ov, root_h, "a", "alpha") == nil)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ah, _ := edit.handle_for_base(&ov, an)
		testing.expect(t, edit.rename_member(&ov, ah, "b", "beta") == nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "dotted comment rename failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect_value(t, got, "# keep head\nalpha.beta.c = 1\n")
	}

	// 2. Replacing `[[items]]` AoT triggers `.Layout_Reflow_Needed` unless `reflow = true`.
	{
		src := transmute([]u8)string("[[items]]\nname = \"first\"\n\n[[items]]\nname = \"second\"\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("items")}, edit.val_int(42))

		_, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Layout_Reflow_Needed, "expected Layout_Reflow_Needed, got %v", cerr)

		res2, cerr2 := toml.commit(&ov, .Toml_1_0, {reflow = true}, alloc)
		testing.expectf(t, cerr2 == nil, "AoT replace with reflow failed: %v", cerr2)
		defer edit.destroy_commit_result(&res2)
		testing.expect(t, strings.contains(string(res2.bytes), "items = 42"))
	}

	// 3. TOML 1.1 `\e` and `\xHH` escapes in `[...]` section headers match normalized table paths.
	{
		src := transmute([]u8)string("[\"\\e\"]\nk = 1\n\n[\"\\x41\"]\nv = 2\n")
		doc, err := toml.build(src, .Toml_1_1, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("\x1b"), tape.Name("k2")}, edit.val_int(10))
		testing.expect(t, e1 == nil)
		_, e2 := edit.set_path(&ov, {tape.Name("A"), tape.Name("v2")}, edit.val_int(20))
		testing.expect(t, e2 == nil)

		res, cerr := toml.commit(&ov, .Toml_1_1, {}, alloc)
		testing.expectf(t, cerr == nil, "TOML 1.1 escaped headers commit failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		// Must insert into existing sections instead of emitting duplicate `[A]` / `["\u001b"]` headers.
		testing.expectf(t, !strings.contains(got, "[A]"), "emitted duplicate [A] header:\n%s", got)
		testing.expectf(t, !strings.contains(got, `["\u001b"]`), "emitted duplicate esc header:\n%s", got)

		chk, berr := toml.build(res.bytes, .Toml_1_1, {}, alloc)
		testing.expectf(t, berr == nil, "invalid TOML 1.1:\n%s", got)
		defer tape.destroy_document(&chk)
		r := tape.Reader{doc = &chk}
		ce, pe := tape.member(r, tape.ROOT, "\x1b")
		testing.expect_value(t, pe, tape.Presence.Found)
		_, pk2 := tape.member(r, ce, "k2")
		testing.expect_value(t, pk2, tape.Presence.Found)
		ca, pa := tape.member(r, tape.ROOT, "A")
		testing.expect_value(t, pa, tape.Presence.Found)
		_, pv2 := tape.member(r, ca, "v2")
		testing.expect_value(t, pv2, tape.Presence.Found)
	}

	// 4. Root `.Comment_Foot` replaces existing foot comments rather than appending duplicates.
	{
		src := transmute([]u8)string("a = 1\n# old foot 1\n# old foot 2\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.set_fact(&ov, root_h, .Comment_Foot, {"new foot"}) == nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "foot comment replace failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a = 1\n# new foot\n")
	}
}

@(test)
toml_edit_secondary_edges_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Renaming a parent table + inserting a subtable into it in the same commit uses the new header prefix.
	{
		src := transmute([]u8)string("[a]\nx = 1\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.rename_member(&ov, root_h, "a", "b") == nil)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ah, _ := edit.handle_for_base(&ov, an)
		yv, _ := edit.new_node(&ov, edit.val_int(2))
		es := [1]edit.Object_Entry{{key = "y", value = yv}}
		sub_h, ierr := edit.insert_member(&ov, ah, -1, "sub", edit.val_object(es[:]))
		testing.expect(t, ierr == nil)
		// Also test head + inline comments on inserted `.Object` table.
		testing.expect(t, edit.set_fact(&ov, sub_h, .Comment, {"sub head"}) == nil)
		testing.expect(t, edit.set_fact(&ov, sub_h, .Comment_Inline, {"sub inline"}) == nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "rename + insert subtable failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expectf(t, strings.contains(got, "# sub head\n[b.sub] # sub inline\ny = 2\n"), "unexpected output:\n%s", got)
		testing.expect(t, !strings.contains(got, "[a.sub]"))
	}

	// 2. Dotted-key table inside an inline table refuses without reflow and succeeds with `reflow = true`.
	{
		src := transmute([]u8)string("t = { a.b = 1 }\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("t"), tape.Name("a"), tape.Name("c")}, edit.val_int(2))

		_, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Layout_Reflow_Needed, "expected Layout_Reflow_Needed, got %v", cerr)

		res, cerr2 := toml.commit(&ov, .Toml_1_0, {reflow = true}, alloc)
		testing.expectf(t, cerr2 == nil, "reflow failed: %v", cerr2)
		defer edit.destroy_commit_result(&res)
		chk, berr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expect(t, berr == nil)
		defer tape.destroy_document(&chk)
		r := tape.Reader{doc = &chk}
		ct, _ := tape.member(r, tape.ROOT, "t")
		ca, _ := tape.member(r, ct, "a")
		_, pc := tape.member(r, ca, "c")
		testing.expect_value(t, pc, tape.Presence.Found)
	}

	// 3. Placing a `#` comment inside a single-line inline container is refused cleanly.
	{
		src := transmute([]u8)string("t = { a = 1, b = 2 }\narr = [1, 2]\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov1: toml.Overlay
		testing.expect(t, toml.edit_init(&ov1, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov1)
		tn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "t")
		an, _ := tape.member(tape.Reader{doc = &doc}, tn, "a")
		ah, _ := edit.handle_for_base(&ov1, an)
		_ = edit.set_fact(&ov1, ah, .Comment_Inline, {"bad"})
		_, e1 := toml.commit(&ov1, .Toml_1_0, {}, alloc)
		r1, ok1 := e1.(edit.Refusal)
		testing.expectf(t, ok1 && r1.kind == .Fact_No_Place, "expected Fact_No_Place on inline table comment, got %v", e1)

		ov2: toml.Overlay
		testing.expect(t, toml.edit_init(&ov2, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov2)
		arr_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "arr")
		e0, _ := tape.element(tape.Reader{doc = &doc}, arr_n, 0)
		e0h, _ := edit.handle_for_base(&ov2, e0)
		_ = edit.set_fact(&ov2, e0h, .Comment, {"bad"})
		_, e2 := toml.commit(&ov2, .Toml_1_0, {}, alloc)
		r2, ok2 := e2.(edit.Refusal)
		testing.expectf(t, ok2 && r2.kind == .Fact_No_Place, "expected Fact_No_Place on single-line array comment, got %v", e2)
	}

	// 4. `nil_allocator` returns `.Out_Of_Memory` without panicking, and repeated commit does not mutate `ov.by_base`.
	{
		src := transmute([]u8)string("src_val = 7\narr = [1]\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
		defer toml.edit_destroy(&ov)
		arr_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "arr")
		arr_h, _ := edit.handle_for_base(&ov, arr_n)
		_, _ = edit.insert_element(&ov, arr_h, -1, edit.val_int(2))

		_, oom_err := toml.commit(&ov, .Toml_1_0, {}, runtime.nil_allocator())
		testing.expect_value(t, oom_err, toml.Edit_Error(runtime.Allocator_Error.Out_Of_Memory))

		// Insert a table referencing a base node; committing must not grow `ov.by_base`.
		sv_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "src_val")
		ref_h, _ := edit.new_node(&ov, edit.val_base_ref(sv_n))
		es := [1]edit.Object_Entry{{key = "copied", value = ref_h}}
		root_h, _ := edit.ensure_root(&ov)
		_, _ = edit.insert_member(&ov, root_h, -1, "added", edit.val_object(es[:]))
		before := len(ov.by_base)
		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "base-ref table insert commit failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, len(ov.by_base), before)
		testing.expect(t, strings.contains(string(res.bytes), "[added]\ncopied = 7\n"))
	}
}

@(test)
toml_edit_reflow_preserves_datetimes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string("odt = 1979-05-27T07:32:00Z\nldt = 1979-05-27T07:32:00\nld = 1979-05-27\nlt = 07:32:00\ns = \"1979-05-27\"\n\n[tbl]\nx = 1\n")
	doc, err := toml.build(src, .Toml_1_0, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: toml.Overlay
	testing.expect(t, toml.edit_init(&ov, &doc, alloc) == nil)
	defer toml.edit_destroy(&ov)
	_, e := edit.set_path(&ov, {tape.Name("tbl")}, edit.val_int(99))
	testing.expect(t, e == nil)

	res, cerr := toml.commit(&ov, .Toml_1_0, {reflow = true}, alloc)
	testing.expectf(t, cerr == nil, "reflow with datetimes failed: %v", cerr)
	defer edit.destroy_commit_result(&res)

	got := string(res.bytes)
	testing.expectf(t, strings.contains(got, "odt = 1979-05-27T07:32:00Z\n"), "lost odt:\n%s", got)
	testing.expectf(t, strings.contains(got, "ldt = 1979-05-27T07:32:00\n"), "lost ldt:\n%s", got)
	testing.expectf(t, strings.contains(got, "ld = 1979-05-27\n"), "lost ld:\n%s", got)
	testing.expectf(t, strings.contains(got, "lt = 07:32:00\n"), "lost lt:\n%s", got)
	testing.expectf(t, strings.contains(got, "s = \"1979-05-27\"\n"), "corrupted string s:\n%s", got)

	chk, berr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
	testing.expectf(t, berr == nil, "reflow output invalid TOML:\n%s", got)
	defer tape.destroy_document(&chk)
	r := tape.Reader{doc = &chk}
	for c in ([?]struct {
		name: string,
		kind: toml.Date_Kind,
	}{{"odt", .Datetime}, {"ldt", .Local_Datetime}, {"ld", .Local_Date}, {"lt", .Local_Time}, {"s", .None}}) {
		ni, p := tape.member(r, tape.ROOT, c.name)
		testing.expect_value(t, p, tape.Presence.Found)
		testing.expect_value(t, toml.date_kind(&chk, ni), c.kind)
	}
}

@(test)
toml_edit_tag_kind_mismatch_style_validation_and_header_inline_comment :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Mismatched datetime tag kind (setting `"datetime"` on a `date-local` value) is refused.
	{
		src := transmute([]u8)string("a = 1979-05-27T07:32:00Z\nb = 1979-05-27\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		bn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "b")
		bh, _ := edit.handle_for_base(&ov, bn)
		testing.expect_value(t, edit.set_fact(&ov, bh, .Tag, {"datetime"}), nil)
		_, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		ref, ok := cerr.(edit.Refusal)
		testing.expectf(t, ok && ref.kind == .Fact_No_Place, "expected Fact_No_Place on date-local as datetime, got %v", cerr)
	}

	// 2. Invalid `.@style` overrides are refused, while valid `.Binary` on a non-negative integer succeeds.
	{
		src := transmute([]u8)string("a = 'lit'\nd = 1\nn = -5\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		// `.Hex` on string -> refused.
		ov1: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov1, &doc, alloc), nil)
		defer toml.edit_destroy(&ov1)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ah, _ := edit.handle_for_base(&ov1, an)
		testing.expect_value(t, edit.set_style(&ov1, ah, .Hex), nil)
		_, e1 := toml.commit(&ov1, .Toml_1_0, {}, alloc)
		r1, ok1 := e1.(edit.Refusal)
		testing.expectf(t, ok1 && r1.kind == .Fact_No_Place, "hex on string: %v", e1)

		// `.Hex` on negative integer -> refused.
		ov2: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov2, &doc, alloc), nil)
		defer toml.edit_destroy(&ov2)
		nn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "n")
		nh, _ := edit.handle_for_base(&ov2, nn)
		testing.expect_value(t, edit.set_style(&ov2, nh, .Hex), nil)
		_, e2 := toml.commit(&ov2, .Toml_1_0, {}, alloc)
		r2, ok2 := e2.(edit.Refusal)
		testing.expectf(t, ok2 && r2.kind == .Fact_No_Place, "hex on negative int: %v", e2)

		// `.Single` on number -> refused.
		ov3: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov3, &doc, alloc), nil)
		defer toml.edit_destroy(&ov3)
		dn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "d")
		dh, _ := edit.handle_for_base(&ov3, dn)
		testing.expect_value(t, edit.set_style(&ov3, dh, .Single), nil)
		_, e3 := toml.commit(&ov3, .Toml_1_0, {}, alloc)
		r3, ok3 := e3.(edit.Refusal)
		testing.expectf(t, ok3 && r3.kind == .Fact_No_Place, "single on number: %v", e3)

		// `.Binary` on non-negative integer -> `d = 0b1`.
		ov4: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov4, &doc, alloc), nil)
		defer toml.edit_destroy(&ov4)
		dh4, _ := edit.handle_for_base(&ov4, dn)
		testing.expect_value(t, edit.set_style(&ov4, dh4, .Binary), nil)
		res4, e4 := toml.commit(&ov4, .Toml_1_0, {}, alloc)
		testing.expectf(t, e4 == nil, "binary on int: %v", e4)
		defer edit.destroy_commit_result(&res4)
		testing.expect_value(t, string(res4.bytes), "a = 'lit'\nd = 0b1\nn = -5\n")
	}

	// 3. Inline comment inserted on a `[table]` block header lands on the header line, not the last member.
	{
		src := transmute([]u8)string("[t]\nx = 1\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		tn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "t")
		th, _ := edit.handle_for_base(&ov, tn)
		testing.expect_value(t, edit.set_fact(&ov, th, .Comment_Inline, {"hdr"}), nil)
		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "header inline comment: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "[t] # hdr\nx = 1\n")
	}
}

@(test)
toml_edit_regressions_sibling_append_order_and_dotted_table_delete :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. HIGH 1: appending to last `[t]` table alongside new sibling `[u]` keeps `y = 2` under `[t]`.
	{
		src := transmute([]u8)string("[t]\nx = 1\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("t"), tape.Name("y")}, edit.val_int(2))
		testing.expect_value(t, e1, nil)
		uh, e2 := edit.set_path(&ov, {tape.Name("u")}, edit.val_object())
		testing.expect_value(t, e2, nil)
		_, e3 := edit.set_member(&ov, uh, "z", edit.val_int(1))
		testing.expect_value(t, e3, nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "table+sibling append: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "[t]\nx = 1\ny = 2\n\n[u]\nz = 1\n")
	}
	{
		// Root with no sections yet: inserting a table `[u]` and a root scalar `y = 2` places `y = 2` before `[u]`.
		src := transmute([]u8)string("x = 1\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		uh, _ := edit.set_path(&ov, {tape.Name("u")}, edit.val_object())
		_, _ = edit.set_member(&ov, uh, "z", edit.val_int(1))
		_, _ = edit.set_path(&ov, {tape.Name("y")}, edit.val_int(2))

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "root scalar+table append: %v", cerr)
		defer edit.destroy_commit_result(&res)
		chk, ck_err := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expect_value(t, ck_err, nil)
		defer tape.destroy_document(&chk)
		_, py := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "y")
		testing.expect_value(t, py, tape.Presence.Found)
		un, pu := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "u")
		testing.expect_value(t, pu, tape.Presence.Found)
		_, pz := tape.member(tape.Reader{doc = &chk}, un, "z")
		testing.expect_value(t, pz, tape.Presence.Found)
	}

	// 2. Low: deleting the only key of a dotted/implicit table `top.a = 1` keeps empty `[top]`.
	{
		src := transmute([]u8)string("top.a = 1\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("top"), tape.Name("a")}), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "dotted table delete: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "[top]\n")

		chk, ck_err := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expect_value(t, ck_err, nil)
		defer tape.destroy_document(&chk)
		tn, pt := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "top")
		testing.expect_value(t, pt, tape.Presence.Found)
		testing.expect_value(t, chk.nodes[tn].kind, tape.Kind.Object)
		testing.expect_value(t, tape.child_count(&chk, tn, chk.nodes[tn]), 0)
	}
	{
		// Dotted subtable inside a section keeps sibling keys in `[sec]` and emits `[sec.sub]`.
		src := transmute([]u8)string("[sec]\nsub.a = 1\nother = 2\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("sec"), tape.Name("sub"), tape.Name("a")}), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "nested dotted delete: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "[sec]\nother = 2\n[sec.sub]\n")
	}
}

@(test)
toml_edit_update_preserves_spelling_style :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Literal, multiline literal, multiline basic, hex, octal, and binary preserve spelling style on replace.
	{
		src := transmute([]u8)string(
			"lit = 'hello'\n" +
			"mlit = '''\nline1\n'''\n" +
			"mbas = \"\"\"\nalpha\n\"\"\"\n" +
			"hex = 0xff\n" +
			"oct = 0o77\n" +
			"bin = 0b101\n",
		)
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("lit")}, edit.val_string("hello!"))
		_, _ = edit.set_path(&ov, {tape.Name("mlit")}, edit.val_string("line1\nline2"))
		_, _ = edit.set_path(&ov, {tape.Name("mbas")}, edit.val_string("alpha\nbeta"))
		_, _ = edit.set_path(&ov, {tape.Name("hex")}, edit.val_int(256))
		_, _ = edit.set_path(&ov, {tape.Name("oct")}, edit.val_int(64))
		_, _ = edit.set_path(&ov, {tape.Name("bin")}, edit.val_int(6))

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "toml style update failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		want :=
			"lit = 'hello!'\n" +
			"mlit = '''\nline1\nline2'''\n" +
			"mbas = \"\"\"\nalpha\nbeta\"\"\"\n" +
			"hex = 0x100\n" +
			"oct = 0o100\n" +
			"bin = 0b110\n"
		testing.expect_value(t, string(res.bytes), want)

		chk, berr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expectf(t, berr == nil, "toml style output invalid:\n%s", string(res.bytes))
		tape.destroy_document(&chk)
	}

	// 2. Unrepresentable values and type changes fall back cleanly to default TOML spelling.
	{
		src := transmute([]u8)string("lit = 'ok'\nmlit = '''\nok\n'''\nhex = 0x10\noct = 0o10\nbin = 0b10\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("lit")}, edit.val_string("it's\nnew"))
		_, _ = edit.set_path(&ov, {tape.Name("mlit")}, edit.val_string("has ''' triple"))
		_, _ = edit.set_path(&ov, {tape.Name("hex")}, edit.val_int(-5))
		_, _ = edit.set_path(&ov, {tape.Name("oct")}, edit.val_float(1.5))
		_, _ = edit.set_path(&ov, {tape.Name("bin")}, edit.val_string("text"))

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "toml style fallback failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expectf(t, strings.contains(got, "lit = \"it's\\nnew\"\n"), "lit fallback: %q", got)
		testing.expectf(t, strings.contains(got, "mlit = \"\"\"\nhas ''' triple\"\"\"\n"), "mlit fallback: %q", got)
		testing.expectf(t, strings.contains(got, "hex = -5\n"), "hex fallback: %q", got)
		testing.expectf(t, strings.contains(got, "oct = 1.5\n"), "oct fallback: %q", got)
		testing.expectf(t, strings.contains(got, "bin = \"text\"\n"), "bin fallback: %q", got)

		chk, berr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expectf(t, berr == nil, "toml fallback output invalid:\n%s", got)
		tape.destroy_document(&chk)
	}

	// 3. Explicit `.Style` deletion suppresses style inheritance.
	{
		src := transmute([]u8)string("lit = 'hello'\nhex = 0x10\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		hl, _ := edit.set_path(&ov, {tape.Name("lit")}, edit.val_string("hello!"))
		testing.expect_value(t, edit.del_fact(&ov, hl, .Style), nil)
		hh, _ := edit.set_path(&ov, {tape.Name("hex")}, edit.val_int(17))
		testing.expect_value(t, edit.del_fact(&ov, hh, .Style), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "toml style clear failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "lit = \"hello!\"\nhex = 17\n")
	}
}

@(test)
toml_edit_dotted_implicit_reorder_lossless :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Root dotted keys + implicit subtable + inserted scalar + reorder preserves comments & untargeted `[other]`.
	{
		src := transmute([]u8)string(
			"# doc header\n" +
			"top = 'keep'\n" +
			"# about a\n" +
			"a.y = 1 # inline y\n" +
			"# about z\n" +
			"a.z = 3\n" +
			"# about b\n" +
			"[a.b]\n" +
			"x = 10\n" +
			"\n" +
			"# untouched section\n" +
			"[other]\n" +
			"z = 99\n",
		)
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(&ov, an)
		_, _ = edit.set_member(&ov, ha, "k", edit.val_int(2))
		testing.expect_value(t, edit.reorder(&ov, ha, {3, 1, 0, 2}), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {reflow = false}, alloc)
		testing.expectf(t, cerr == nil, "dotted+implicit reorder failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, len(res.rewritten), 0)
		want :=
			"# doc header\n" +
			"top = 'keep'\n" +
			"# about a\n" +
			"a.k = 2\n" +
			"# about z\n" +
			"a.z = 3\n" +
			"a.y = 1 # inline y\n" +
			"# about b\n" +
			"[a.b]\n" +
			"x = 10\n" +
			"\n" +
			"# untouched section\n" +
			"[other]\n" +
			"z = 99\n"
		testing.expect_value(t, string(res.bytes), want)

		chk, berr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expectf(t, berr == nil, "invalid TOML:\n%s", string(res.bytes))
		defer tape.destroy_document(&chk)
		r := tape.Reader{doc = &chk}
		ca, _ := tape.member(r, tape.ROOT, "a")
		c, p, _ := tape.children(r, ca, alloc)
		testing.expect_value(t, p, tape.Presence.Found)
		defer tape.destroy_children(&c)
		keys := make([dynamic]string, 0, 4, alloc)
		defer delete(keys)
		for {
			kn, _, np := tape.next_child(r, &c)
			if np != .Found { break }
			append(&keys, string(tape.span_bytes(&chk, chk.nodes[kn].lo, chk.nodes[kn].n)))
		}
		testing.expectf(t, len(keys) == 4 && keys[0] == "k" && keys[1] == "z" && keys[2] == "y" && keys[3] == "b", "unexpected key order: %v", keys[:])
		vk, _ := tape.member(r, ca, "k")
		vz, _ := tape.member(r, ca, "z")
		vy, _ := tape.member(r, ca, "y")
		vb, _ := tape.member(r, ca, "b")
		vx, _ := tape.member(r, vb, "x")
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[vk].lo, chk.nodes[vk].n)), "2")
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[vz].lo, chk.nodes[vz].n)), "3")
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[vy].lo, chk.nodes[vy].n)), "1")
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[vx].lo, chk.nodes[vx].n)), "10")
	}

	// 2. Dotted key + implicit subtable inside an enclosing `[sec]` emits relative dotted prefix `a.k = 2` (not `sec.a.k`).
	{
		src := transmute([]u8)string(
			"[sec]\n" +
			"keep = 'ok'\n" +
			"a.y = 1\n" +
			"[sec.a.b]\n" +
			"x = 10\n",
		)
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		sec_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "sec")
		an, _ := tape.member(tape.Reader{doc = &doc}, sec_n, "a")
		ha, _ := edit.handle_for_base(&ov, an)
		_, _ = edit.set_member(&ov, ha, "k", edit.val_int(2))
		testing.expect_value(t, edit.reorder(&ov, ha, {2, 0, 1}), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {reflow = false}, alloc)
		testing.expectf(t, cerr == nil, "scoped dotted+implicit reorder failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "[sec]\nkeep = 'ok'\na.k = 2\na.y = 1\n[sec.a.b]\nx = 10\n")

		chk, berr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expectf(t, berr == nil, "invalid scoped TOML:\n%s", string(res.bytes))
		defer tape.destroy_document(&chk)
		r := tape.Reader{doc = &chk}
		cs, _ := tape.member(r, tape.ROOT, "sec")
		ca, _ := tape.member(r, cs, "a")
		vk, pk := tape.member(r, ca, "k")
		testing.expect_value(t, pk, tape.Presence.Found)
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[vk].lo, chk.nodes[vk].n)), "2")
	}

	// 3. Foreign-section table reorder, foreign-key dotted reorder, and foreign-section AoT reorder still refuse without reflow.
	{
		src := transmute([]u8)string("a.y = 1\n[other]\nz = 9\n[a.b]\nx = 1\n")
		doc, _ := toml.build(src, .Toml_1_0, {}, alloc)
		defer tape.destroy_document(&doc)
		ov: toml.Overlay
		_ = toml.edit_init(&ov, &doc, alloc)
		defer toml.edit_destroy(&ov)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(&ov, an)
		_, _ = edit.set_member(&ov, ha, "k", edit.val_int(2))
		_ = edit.reorder(&ov, ha, {2, 1, 0})
		_, cerr := toml.commit(&ov, .Toml_1_0, {reflow = false}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Layout_Reflow_Needed, "foreign section refusal: %v", cerr)
	}
	{
		src := transmute([]u8)string("a.y = 1\nother = 9\n[a.b]\nx = 1\n")
		doc, _ := toml.build(src, .Toml_1_0, {}, alloc)
		defer tape.destroy_document(&doc)
		ov: toml.Overlay
		_ = toml.edit_init(&ov, &doc, alloc)
		defer toml.edit_destroy(&ov)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(&ov, an)
		_, _ = edit.set_member(&ov, ha, "k", edit.val_int(2))
		_ = edit.reorder(&ov, ha, {2, 1, 0})
		_, cerr := toml.commit(&ov, .Toml_1_0, {reflow = false}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Layout_Reflow_Needed, "foreign interleaved key refusal: %v", cerr)
	}
	{
		src := transmute([]u8)string("[[items]]\nx = 1\n[other]\nz = 9\n[[items]]\nx = 2\n")
		doc, _ := toml.build(src, .Toml_1_0, {}, alloc)
		defer tape.destroy_document(&doc)
		ov: toml.Overlay
		_ = toml.edit_init(&ov, &doc, alloc)
		defer toml.edit_destroy(&ov)
		in_, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "items")
		hi, _ := edit.handle_for_base(&ov, in_)
		_ = edit.reorder(&ov, hi, {1, 0})
		_, cerr := toml.commit(&ov, .Toml_1_0, {reflow = false}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Layout_Reflow_Needed, "foreign AoT section refusal: %v", cerr)
	}

	// 4. Mixed-range dotted members (`is_section = false` + `is_section = true` in the same member's ranges):
	//    per-range two-pass filtering never emits `[subtable]` before sibling keys.
	{
		src := transmute([]u8)string("a.z = 2\na.b.y = 1\n[a.b.c]\nx = 10\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(&ov, an)
		testing.expect_value(t, edit.reorder(&ov, ha, {1, 0}), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {reflow = false}, alloc)
		testing.expectf(t, cerr == nil, "mixed-range dotted reorder failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a.b.y = 1\na.z = 2\n[a.b.c]\nx = 10\n")

		chk, berr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expectf(t, berr == nil, "invalid mixed-range TOML:\n%s", string(res.bytes))
		defer tape.destroy_document(&chk)
		r := tape.Reader{doc = &chk}
		ca, _ := tape.member(r, tape.ROOT, "a")
		vz, pz := tape.member(r, ca, "z")
		vb, pb := tape.member(r, ca, "b")
		vy, py := tape.member(r, vb, "y")
		vc, pc := tape.member(r, vb, "c")
		vx, px := tape.member(r, vc, "x")
		testing.expect(t, pz == .Found && pb == .Found && py == .Found && pc == .Found && px == .Found)
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[vz].lo, chk.nodes[vz].n)), "2")
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[vy].lo, chk.nodes[vy].n)), "1")
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[vx].lo, chk.nodes[vx].n)), "10")
	}
	{
		src := transmute([]u8)string("top = 1\na.y = 1\n[a.b]\nx = 10\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.reorder(&ov, rh, {1, 0}), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {reflow = false}, alloc)
		testing.expectf(t, cerr == nil, "root mixed-range dotted reorder failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a.y = 1\ntop = 1\n[a.b]\nx = 10\n")

		chk, berr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expectf(t, berr == nil, "invalid root mixed-range TOML:\n%s", string(res.bytes))
		defer tape.destroy_document(&chk)
		r := tape.Reader{doc = &chk}
		vt, pt := tape.member(r, tape.ROOT, "top")
		ca, pa := tape.member(r, tape.ROOT, "a")
		vy, py := tape.member(r, ca, "y")
		vb, pb := tape.member(r, ca, "b")
		vx, px := tape.member(r, vb, "x")
		testing.expect(t, pt == .Found && pa == .Found && py == .Found && pb == .Found && px == .Found)
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[vt].lo, chk.nodes[vt].n)), "1")
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[vy].lo, chk.nodes[vy].n)), "1")
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[vx].lo, chk.nodes[vx].n)), "10")
	}

	// 5. Deleting all base non-section members while reordering across an interleaved foreign key still refuses (never deletes `other = 9`).
	{
		// Repro A: delete `a.y`, insert `a.k = 2`, reorder `{2, 1}` across `other = 9`.
		src := transmute([]u8)string("a.y = 1\nother = 9\n[a.b]\nx = 1\n")
		doc, _ := toml.build(src, .Toml_1_0, {}, alloc)
		defer tape.destroy_document(&doc)
		ov: toml.Overlay
		_ = toml.edit_init(&ov, &doc, alloc)
		defer toml.edit_destroy(&ov)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(&ov, an)
		testing.expect_value(t, edit.del_member(&ov, ha, "y"), nil)
		_, _ = edit.set_member(&ov, ha, "k", edit.val_int(2))
		testing.expect_value(t, edit.reorder(&ov, ha, {2, 1}), nil)
		_, cerr := toml.commit(&ov, .Toml_1_0, {reflow = false}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Layout_Reflow_Needed, "deleted dotted + insert foreign gap refusal: %v", cerr)
	}
	{
		// Repro B: delete `a.y`, reorder surviving subtables `{2, 1}` across `other = 9`.
		src := transmute([]u8)string("a.y = 1\nother = 9\n[a.b]\nx = 1\n[a.c]\nz = 2\n")
		doc, _ := toml.build(src, .Toml_1_0, {}, alloc)
		defer tape.destroy_document(&doc)
		ov: toml.Overlay
		_ = toml.edit_init(&ov, &doc, alloc)
		defer toml.edit_destroy(&ov)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(&ov, an)
		testing.expect_value(t, edit.del_member(&ov, ha, "y"), nil)
		testing.expect_value(t, edit.reorder(&ov, ha, {2, 1}), nil)
		_, cerr := toml.commit(&ov, .Toml_1_0, {reflow = false}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Layout_Reflow_Needed, "deleted dotted + subtable reorder foreign gap refusal: %v", cerr)
	}
	{
		// Repro C: delete `a.y` and `a.z`, insert `a.k = 3`, reorder `{2}` across `other = 9`.
		src := transmute([]u8)string("a.y = 1\nother = 9\na.z = 2\n")
		doc, _ := toml.build(src, .Toml_1_0, {}, alloc)
		defer tape.destroy_document(&doc)
		ov: toml.Overlay
		_ = toml.edit_init(&ov, &doc, alloc)
		defer toml.edit_destroy(&ov)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(&ov, an)
		testing.expect_value(t, edit.del_member(&ov, ha, "y"), nil)
		testing.expect_value(t, edit.del_member(&ov, ha, "z"), nil)
		_, _ = edit.set_member(&ov, ha, "k", edit.val_int(3))
		testing.expect_value(t, edit.reorder(&ov, ha, {2}), nil)
		_, cerr := toml.commit(&ov, .Toml_1_0, {reflow = false}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Layout_Reflow_Needed, "deleted all dotted + insert foreign gap refusal: %v", cerr)
	}

	// 6. Defensive `toml_implicit_dotted_prefix` path: exercises root & `[sec]`-scoped prefix derivation
	//    when an implicit table has base dotted keys without `.Dotted` container style bits.
	{
		src := transmute([]u8)string("a.y = 1\n[a.b]\nx = 1\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		doc.nodes[an].spelling = (doc.nodes[an].spelling &~ tape.CONTAINER_STYLE) | tape.CONTAINER_STYLE // `.Implicit`

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		ha, _ := edit.handle_for_base(&ov, an)
		_, _ = edit.set_member(&ov, ha, "k", edit.val_int(2))
		testing.expect_value(t, edit.reorder(&ov, ha, {2, 1, 0}), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {reflow = false}, alloc)
		testing.expectf(t, cerr == nil, "implicit dotted prefix root failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a.k = 2\na.y = 1\n[a.b]\nx = 1\n")
	}
	{
		src := transmute([]u8)string("[sec]\na.y = 1\n[sec.a.b]\nx = 1\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)
		sec_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "sec")
		an, _ := tape.member(tape.Reader{doc = &doc}, sec_n, "a")
		doc.nodes[an].spelling = (doc.nodes[an].spelling &~ tape.CONTAINER_STYLE) | tape.CONTAINER_STYLE // `.Implicit`

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		ha, _ := edit.handle_for_base(&ov, an)
		_, _ = edit.set_member(&ov, ha, "k", edit.val_int(2))
		testing.expect_value(t, edit.reorder(&ov, ha, {2, 1, 0}), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {reflow = false}, alloc)
		testing.expectf(t, cerr == nil, "implicit dotted prefix scoped failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "[sec]\na.k = 2\na.y = 1\n[sec.a.b]\nx = 1\n")
	}
}

@(test)
toml_edit_table_add_delete_no_extra_newline :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Adding `[extra]\na = 1` then deleting `.extra` restores the exact original text (no extra trailing newline).
	{
		orig := "[app]\nname = \"demo\"\n"
		doc, err := toml.build(transmute([]u8)orig, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		av, _ := edit.new_node(&ov, edit.val_int(1))
		entries := [1]edit.Object_Entry{{key = "a", value = av}}
		rh, _ := edit.ensure_root(&ov)
		_, _ = edit.insert_member(&ov, rh, -1, "extra", edit.val_object(entries[:]))

		added, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "add [extra] failed: %v", cerr)
		defer edit.destroy_commit_result(&added)
		testing.expect_value(t, string(added.bytes), "[app]\nname = \"demo\"\n\n[extra]\na = 1\n")

		doc2, err2 := toml.build(added.bytes, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err2, nil)
		defer tape.destroy_document(&doc2)

		ov2: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov2, &doc2, alloc), nil)
		defer toml.edit_destroy(&ov2)
		testing.expect_value(t, edit.del_path(&ov2, {tape.Name("extra")}), nil)

		deleted, cerr2 := toml.commit(&ov2, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr2 == nil, "delete .extra failed: %v", cerr2)
		defer edit.destroy_commit_result(&deleted)
		testing.expect_value(t, string(deleted.bytes), orig)
	}

	// 2. Preserves pre-existing extra trailing newline on untouched sections, and keeps separator on middle delete.
	{
		src := transmute([]u8)string("[app]\nname = \"demo\"\n\n\n[extra]\na = 1\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("extra")}), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "[app]\nname = \"demo\"\n\n")
	}
	{
		src := transmute([]u8)string("[a]\nx = 1\n\n[b]\ny = 2\n\n[c]\nz = 3\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("b")}), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "[a]\nx = 1\n\n[c]\nz = 3\n")
	}

	// 3. Nested `[extra]` + `[extra.sub]` deletion coalesces cleanly without overlapping splices, and CRLF works too.
	{
		src := transmute([]u8)string("[app]\r\nname = \"demo\"\r\n\r\n[extra]\r\na = 1\r\n\r\n[extra.sub]\r\nb = 2\r\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("extra")}), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "nested CRLF section delete failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "[app]\r\nname = \"demo\"\r\n")
	}

	// 4. Deleting trailing `[[aot]]` element trims its preceding blank separator line.
	{
		src := transmute([]u8)string("[[items]]\nid = 1\n\n[[items]]\nid = 2\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("items"), tape.Index(1)}), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "[[items]]\nid = 1\n")
	}

	// 5. Deleting the last section and inserting a new section at that slot never produces overlapping splices,
	//    and inserting two tables into an empty TOML document keeps a blank line between them.
	{
		src := transmute([]u8)string("[a]\nx = 1\n\n[b]\ny = 2\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.del_member(&ov, rh, "b"), nil)
		ch, _ := edit.insert_member(&ov, rh, 1, "c", edit.val_object())
		_, _ = edit.set_member(&ov, ch, "z", edit.val_int(3))

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "delete-last+insert failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "[a]\nx = 1\n\n[c]\nz = 3\n")
	}
	{
		src := transmute([]u8)string("")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		ah, _ := edit.set_path(&ov, {tape.Name("a")}, edit.val_object())
		_, _ = edit.set_member(&ov, ah, "x", edit.val_int(1))
		bh, _ := edit.set_path(&ov, {tape.Name("b")}, edit.val_object())
		_, _ = edit.set_member(&ov, bh, "y", edit.val_int(2))

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "empty doc multi-table insert failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "[a]\nx = 1\n\n[b]\ny = 2\n")
	}
}

@(test)
toml_edit_preserves_inline_comment_spacing_and_hex_case :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	src := transmute([]u8)string("a = 1   # keep gap\nb = 2\t\t# tab gap\nh = 0xFF\nl = 0xab\n")
	doc, err := toml.build(src, .Toml_1_0, {}, alloc)
	testing.expect_value(t, err, nil)
	defer tape.destroy_document(&doc)

	ov: toml.Overlay
	testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
	defer toml.edit_destroy(&ov)
	ha, _ := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(9))
	testing.expect_value(t, edit.set_fact(&ov, ha, .Comment_Inline, {"keep gap"}), nil)
	hb, _ := edit.set_path(&ov, {tape.Name("b")}, edit.val_int(20))
	testing.expect_value(t, edit.set_fact(&ov, hb, .Comment_Inline, {"updated"}), nil)
	_, _ = edit.set_path(&ov, {tape.Name("h")}, edit.val_int(254))
	_, _ = edit.set_path(&ov, {tape.Name("l")}, edit.val_int(255))

	res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
	testing.expectf(t, cerr == nil, "toml inline spacing/hex failed: %v", cerr)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, string(res.bytes), "a = 9   # keep gap\nb = 20\t\t# updated\nh = 0xFE\nl = 0xff\n")
}

@(test)
toml_edit_escaped_header_path :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Exercises `normalize_toml_header_path` via `escape_at` for `\u`, `\x`, `\e`, `\"`, `\\`.
	hdr_src := transmute([]u8)string("[\"a\\u0020b\".\"c\\x21\\e\\\"\\\\\"]\nk = 1\n")
	doc, berr := toml.build(hdr_src, .Toml_1_1)
	defer toml.destroy(&doc)
	testing.expect_value(t, berr, nil)

	ov: toml.Overlay
	testing.expect_value(t, toml.edit_init(&ov, &doc), nil)
	defer toml.edit_destroy(&ov)
	p := []toml.Step{toml.Name("a b"), toml.Name("c!\x1b\"\\"), toml.Name("k")}
	_, serr := edit.set_path(&ov, p, edit.Edit_Value{kind = .Int, i = 99})
	testing.expect_value(t, serr, nil)
	res, cerr := toml.commit(&ov, toml.Spec.Toml_1_1)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, cerr, nil)
	testing.expect_value(t, toml.validate(res.bytes, .Toml_1_1), nil)
}

@(test)
toml_edit_clear_ancestor_style :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string("lit = 'hello'\nhex = 0xff\noct = 0o77\nbin = 0b101\nnum = 1_000\nbas = \"hi\"\n")
	doc, berr := toml.build(src, .Toml_1_0, {}, alloc)
	testing.expect_value(t, berr, nil)
	defer tape.destroy_document(&doc)

	ov: toml.Overlay
	testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
	defer toml.edit_destroy(&ov)
	for name in ([?]string{"lit", "hex", "oct", "num", "bas"}) {
		bn, p := tape.member(tape.Reader{doc = &doc}, tape.ROOT, name)
		testing.expect_value(t, p, tape.Presence.Found)
		h, herr := edit.handle_for_base(&ov, bn)
		testing.expect_value(t, herr, nil)
		testing.expect_value(t, edit.del_fact(&ov, h, .Style), nil)
	}
	bin_n, bp := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "bin")
	testing.expect_value(t, bp, tape.Presence.Found)
	bin_h, bherr := edit.handle_for_base(&ov, bin_n)
	testing.expect_value(t, bherr, nil)
	testing.expect_value(t, edit.set_style(&ov, bin_h, .None), nil)

	res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
	testing.expect_value(t, cerr, nil)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, string(res.bytes), "lit = \"hello\"\nhex = 255\noct = 63\nbin = 5\nnum = 1_000\nbas = \"hi\"\n")
}

@(test)
toml_edit_empty_array_of_tables_keeps_key :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	Case :: struct {
		src:  string,
		path: []tape.Step,
		want: string,
	}
	cases := [?]Case{
		// Standalone root AoT -> `list = []`.
		{"[[list]]\na = 1\n", {tape.Name("list")}, "list = []\n"},
		// Root scalar + AoT -> keeps scalar and emits `list = []`.
		{"keep = 1\n[[list]]\na = 1\n", {tape.Name("list")}, "keep = 1\nlist = []\n"},
		// Foreign `[other]` before root `[[list]]` -> `list = []` lands at root before `[other]`.
		{"[other]\nx = 1\n\n[[list]]\na = 1\n", {tape.Name("list")}, "list = []\n[other]\nx = 1\n"},
		// Explicit `[parent]` header -> `list = []` lands inside `[parent]`.
		{"[parent]\nx = 1\n\n[[parent.list]]\na = 1\n", {tape.Name("parent"), tape.Name("list")}, "[parent]\nx = 1\nlist = []\n"},
		// Implicit super-table `[[parent.list]]` -> emits `[parent]\nlist = []\n`.
		{"[[parent.list]]\na = 1\n", {tape.Name("parent"), tape.Name("list")}, "[parent]\nlist = []\n"},
		// Dotted parent `parent.x = 1` -> emits `parent.list = []` (never invalid `[parent]` reopen).
		{"parent.x = 1\n\n[[parent.list]]\na = 1\n", {tape.Name("parent"), tape.Name("list")}, "parent.x = 1\nparent.list = []\n"},
		// Nested AoT inside outer AoT element -> emits `sub = []` inside that outer element.
		{"[[items]]\nname = \"a\"\n[[items.sub]]\nk = 1\n\n[[items]]\nname = \"b\"\n[[items.sub]]\nk = 2\n",
			{tape.Name("items"), tape.Index(0), tape.Name("sub")},
			"[[items]]\nname = \"a\"\nsub = []\n[[items]]\nname = \"b\"\n[[items.sub]]\nk = 2\n"},
	}

	follow :: proc(doc: ^tape.Document, path: []tape.Step) -> (tape.Node_Index, tape.Presence) {
		r := tape.Reader{doc = doc}
		cur := tape.ROOT
		for s in path {
			p: tape.Presence
			#partial switch st in s {
			case tape.Name:  cur, p = tape.member(r, cur, string(st))
			case tape.Index: cur, p = tape.element(r, cur, int(st))
			case:            return tape.NO_NODE, .Missing
			}
			if p != .Found { return tape.NO_NODE, p }
		}
		return cur, .Found
	}

	for c in cases {
		// 1. Via `del_element` (Container_Delta emptying all elements, as `reconcile_overlay` produces for `.list = []`).
		{
			doc, berr := toml.build(transmute([]u8)c.src, .Toml_1_0, {}, alloc)
			testing.expect_value(t, berr, nil)
			defer tape.destroy_document(&doc)

			ov: toml.Overlay
			testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
			defer toml.edit_destroy(&ov)
			target_n, p := follow(&doc, c.path)
			testing.expect_value(t, p, tape.Presence.Found)
			th, herr := edit.handle_for_base(&ov, target_n)
			testing.expect_value(t, herr, nil)
			testing.expect_value(t, edit.del_element(&ov, th, 0), nil)

			res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
			testing.expectf(t, cerr == nil, "del_element empty AoT failed for %q: %v", c.src, cerr)
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, string(res.bytes), c.want)

			rebuilt, rerr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
			testing.expectf(t, rerr == nil, "rebuilt TOML invalid: %q", string(res.bytes))
			defer tape.destroy_document(&rebuilt)
			rn, rp := follow(&rebuilt, c.path)
			testing.expect_value(t, rp, tape.Presence.Found)
			testing.expect_value(t, rebuilt.nodes[rn].kind, tape.Kind.Array)
			testing.expect_value(t, tape.child_count(&rebuilt, rn, rebuilt.nodes[rn]), 0)
		}

		// 2. Via direct `edit.set_path` with `edit.val_array()`.
		{
			doc, berr := toml.build(transmute([]u8)c.src, .Toml_1_0, {}, alloc)
			testing.expect_value(t, berr, nil)
			defer tape.destroy_document(&doc)

			ov: toml.Overlay
			testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
			defer toml.edit_destroy(&ov)
			_, serr := edit.set_path(&ov, c.path, edit.val_array())
			testing.expect_value(t, serr, nil)

			res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
			testing.expectf(t, cerr == nil, "set_path empty AoT failed for %q: %v", c.src, cerr)
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, string(res.bytes), c.want)
		}
	}

	// Emptying two sibling implicit AoTs under the same parent emits one `[parent]` header without overlap.
	{
		src := transmute([]u8)string("[[parent.a]]\nx = 1\n\n[[parent.b]]\ny = 2\n")
		doc, berr := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("parent"), tape.Name("a")}, edit.val_array())
		_, e2 := edit.set_path(&ov, {tape.Name("parent"), tape.Name("b")}, edit.val_array())
		testing.expect(t, e1 == nil && e2 == nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "two sibling implicit AoTs failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
		testing.expectf(t, rerr == nil, "invalid TOML: %q", string(res.bytes))
		defer tape.destroy_document(&rebuilt)
		an, ap := follow(&rebuilt, []tape.Step{tape.Name("parent"), tape.Name("a")})
		bn, bp := follow(&rebuilt, []tape.Step{tape.Name("parent"), tape.Name("b")})
		testing.expect(t, ap == .Found && bp == .Found)
		testing.expect(t, rebuilt.nodes[an].kind == .Array && tape.child_count(&rebuilt, an, rebuilt.nodes[an]) == 0)
		testing.expect(t, rebuilt.nodes[bn].kind == .Array && tape.child_count(&rebuilt, bn, rebuilt.nodes[bn]) == 0)
	}
}

@(test)
toml_edit_preserves_native_datetime_literals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	src := transmute([]u8)string(
		"odt = 1979-05-27T07:32:00Z\n" +
		"ldt = 1979-05-27T07:32:00\n" +
		"ld = 1979-05-27\n" +
		"lt = 07:32:00\n" +
		"str = \"1979-05-27\"\n" +
		"[tbl]\n" +
		"x = 1\n",
	)

	// 1. In-place string replacements onto existing TOML datetime nodes stay unquoted native literals;
	// non-date strings quote cleanly; plain string targets stay quoted.
	{
		doc, berr := toml.build(src, .Toml_1_1, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("odt")}, edit.val_string("2020-01-01T00:00:00Z"))
		_, e2 := edit.set_path(&ov, {tape.Name("ldt")}, edit.val_string("2020-01-02T03:04:05"))
		_, e3 := edit.set_path(&ov, {tape.Name("ld")}, edit.val_string("2020-01-03"))
		_, e4 := edit.set_path(&ov, {tape.Name("lt")}, edit.val_string("12:34:56"))
		_, e5 := edit.set_path(&ov, {tape.Name("str")}, edit.val_string("2020-01-04"))
		testing.expect(t, e1 == nil && e2 == nil && e3 == nil && e4 == nil && e5 == nil)

		res, cerr := toml.commit(&ov, .Toml_1_1, {}, alloc)
		testing.expectf(t, cerr == nil, "datetime splice failed: %v", cerr)
		defer edit.destroy_commit_result(&res)

		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "odt = 2020-01-01T00:00:00Z\n"), got)
		testing.expect(t, strings.contains(got, "ldt = 2020-01-02T03:04:05\n"), got)
		testing.expect(t, strings.contains(got, "ld = 2020-01-03\n"), got)
		testing.expect(t, strings.contains(got, "lt = 12:34:56\n"), got)
		testing.expect(t, strings.contains(got, "str = \"2020-01-04\"\n"), got)

		chk, cerr2 := toml.build(res.bytes, .Toml_1_1, {}, alloc)
		testing.expect_value(t, cerr2, nil)
		defer tape.destroy_document(&chk)
		r := tape.Reader{doc = &chk}
		for c in ([?]struct { name: string, kind: toml.Date_Kind }{
			{"odt", .Datetime}, {"ldt", .Local_Datetime}, {"ld", .Local_Date}, {"lt", .Local_Time}, {"str", .None},
		}) {
			ni, p := tape.member(r, tape.ROOT, c.name)
			testing.expect_value(t, p, tape.Presence.Found)
			testing.expect_value(t, toml.date_kind(&chk, ni), c.kind)
		}
	}

	// 2. Non-date string replacement onto a datetime node quotes cleanly; explicit `.Tag` deletion also quotes.
	{
		doc, berr := toml.build(src, .Toml_1_1, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("odt")}, edit.val_string("not-a-date"))
		lh, e2 := edit.set_path(&ov, {tape.Name("ld")}, edit.val_string("2020-01-03"))
		e3 := edit.del_fact(&ov, lh, .Tag)
		testing.expect(t, e1 == nil && e2 == nil && e3 == nil)

		res, cerr := toml.commit(&ov, .Toml_1_1, {}, alloc)
		testing.expectf(t, cerr == nil, "datetime fallback failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "odt = \"not-a-date\"\n"), got)
		testing.expect(t, strings.contains(got, "ld = \"2020-01-03\"\n"), got)
	}

	// 3. Full-document reflow preserves updated native datetime literals too.
	{
		doc, berr := toml.build(src, .Toml_1_1, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("odt")}, edit.val_string("2025-06-01T12:00:00Z"))
		_, e2 := edit.set_path(&ov, {tape.Name("tbl")}, edit.val_int(99))
		testing.expect(t, e1 == nil && e2 == nil)

		res, cerr := toml.commit(&ov, .Toml_1_1, {reflow = true}, alloc)
		testing.expectf(t, cerr == nil, "datetime reflow failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "odt = 2025-06-01T12:00:00Z\n"), got)
		testing.expect(t, strings.contains(got, "tbl = 99\n"), got)
	}
}

@(test)
toml_edit_comment_fact_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Add and replace head + inline comments on scalars and tables, preserving untouched formatting.
	{
		src := transmute([]u8)string("# keep top\na = 1 # keep a\n\n[server]\nhost = 'localhost'\nport = 8080 # old port\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		r := tape.Reader{doc = &doc}
		srv, _ := tape.member(r, tape.ROOT, "server")
		host, _ := tape.member(r, srv, "host")
		port, _ := tape.member(r, srv, "port")
		hh, _ := edit.handle_for_base(&ov, host)
		ph, _ := edit.handle_for_base(&ov, port)
		sh, _ := edit.handle_for_base(&ov, srv)

		testing.expect_value(t, edit.set_fact(&ov, sh, .Comment, {"server block"}), nil)
		testing.expect_value(t, edit.set_fact(&ov, hh, .Comment, {"bind address"}), nil)
		testing.expect_value(t, edit.set_fact(&ov, hh, .Comment_Inline, {"ipv4"}), nil)
		testing.expect_value(t, edit.set_fact(&ov, ph, .Comment_Inline, {"listen port"}), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "toml comment set failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		want :=
			"# keep top\n" +
			"a = 1 # keep a\n" +
			"\n" +
			"# server block\n" +
			"[server]\n" +
			"# bind address\n" +
			"host = 'localhost' # ipv4\n" +
			"port = 8080 # listen port\n"
		testing.expect_value(t, string(res.bytes), want)
	}

	// 2. Delete head + inline comments (`del_fact`), keeping surrounding bytes lossless.
	{
		src := transmute([]u8)string("# keep top\na = 1 # keep a\n\n# drop me\nb = 2 # drop inline\n")
		doc, err := toml.build(src, .Toml_1_0, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
		defer toml.edit_destroy(&ov)
		bn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "b")
		bh, _ := edit.handle_for_base(&ov, bn)
		testing.expect_value(t, edit.del_fact(&ov, bh, .Comment), nil)
		testing.expect_value(t, edit.del_fact(&ov, bh, .Comment_Inline), nil)

		res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
		testing.expectf(t, cerr == nil, "toml comment delete failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "# keep top\na = 1 # keep a\n\nb = 2\n")
	}
}

@(test)
toml_edit_keeps_integral_floats_float :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string("f = 1.5\ng = 1.5\ni = 1\n")

	doc, err := toml.build(src, .Toml_1_0, {}, alloc)
	testing.expect_value(t, err, nil)
	defer tape.destroy_document(&doc)

	ov: toml.Overlay
	testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
	defer toml.edit_destroy(&ov)

	// jq normalizes `2.0` and `2.5e3` to integers before the edit value is built.
	_, e1 := edit.set_path(&ov, {tape.Name("f")}, edit.val_int(2))
	_, e2 := edit.set_path(&ov, {tape.Name("g")}, edit.val_int(2500))
	_, e3 := edit.set_path(&ov, {tape.Name("i")}, edit.val_int(2))
	testing.expect(t, e1 == nil && e2 == nil && e3 == nil)

	res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
	testing.expectf(t, cerr == nil, "float preservation failed: %v", cerr)
	defer edit.destroy_commit_result(&res)

	got := string(res.bytes)
	testing.expect(t, strings.contains(got, "f = 2.0\n"), got)
	testing.expect(t, strings.contains(got, "g = 2500.0\n"), got)
	testing.expect(t, strings.contains(got, "i = 2\n"), got)

	chk, berr := toml.build(res.bytes, .Toml_1_0, {}, alloc)
	testing.expect_value(t, berr, nil)
	defer tape.destroy_document(&chk)
	r := tape.Reader{doc = &chk}
	for c in ([?]struct {
		name: string,
		kind: spell.Number_Kind,
	}{{"f", .Float}, {"g", .Float}, {"i", .Int}}) {
		ni, p := tape.member(r, tape.ROOT, c.name)
		testing.expect_value(t, p, tape.Presence.Found)
		num, ok := tape.node_number(&chk, ni)
		testing.expect(t, ok)
		testing.expect_value(t, num.kind, c.kind)
	}
	}

// AB-12/W0-5 audit guard: array-of-tables reorder carries each element's head and inline
// comments with it when no foot comment is involved (the foot-comment case is unfixed).
@(test)
toml_aot_reorder_trivia_audit_guard :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string("# first\n[[items]]\nname = \"a\" # ia\nv = 0\n# second\n[[items]]\nname = \"b\" # ib\nv = 1\n# third\n[[items]]\nname = \"c\" # ic\nv = 2\n")
	doc, err := toml.build(src, .Toml_1_0, {}, alloc)
	testing.expect_value(t, err, nil)
	defer tape.destroy_document(&doc)
	ov: toml.Overlay
	testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
	defer toml.edit_destroy(&ov)
	items_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "items")
	ih, herr := edit.handle_for_base(&ov, items_n)
	testing.expect_value(t, herr, nil)
	testing.expect_value(t, edit.reorder(&ov, ih, {2, 0, 1}), nil)
	res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
	testing.expectf(t, cerr == nil, "aot reorder failed: %v", cerr)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, string(res.bytes), "# third\n[[items]]\nname = \"c\" # ic\nv = 2\n# first\n[[items]]\nname = \"a\" # ia\nv = 0\n# second\n[[items]]\nname = \"b\" # ib\nv = 1\n")
}

@(test)
toml_edit_float_coercion_skips_radix_and_large_ints :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string("h = 1.5\no = 2.5\nb = 3.5\nbig = 4.5\nneg = 5.5\nsmall = 6.5\n")
	doc, err := toml.build(src, .Toml_1_0, {}, alloc)
	testing.expect_value(t, err, nil)
	defer tape.destroy_document(&doc)

	ov: toml.Overlay
	testing.expect_value(t, toml.edit_init(&ov, &doc, alloc), nil)
	defer toml.edit_destroy(&ov)

	hh, e1 := edit.set_path(&ov, {tape.Name("h")}, edit.val_int(255))
	testing.expect_value(t, e1, nil)
	testing.expect_value(t, edit.set_style(&ov, hh, .Hex), nil)

	oh, e2 := edit.set_path(&ov, {tape.Name("o")}, edit.val_int(63))
	testing.expect_value(t, e2, nil)
	testing.expect_value(t, edit.set_style(&ov, oh, .Octal), nil)

	bh, e3 := edit.set_path(&ov, {tape.Name("b")}, edit.val_int(5))
	testing.expect_value(t, e3, nil)
	testing.expect_value(t, edit.set_style(&ov, bh, .Binary), nil)

	big_val := i64(1 << 53) + 1
	neg_val := -i64(1 << 53) - 1
	_, e4 := edit.set_path(&ov, {tape.Name("big")}, edit.val_int(big_val))
	testing.expect_value(t, e4, nil)
	_, e5 := edit.set_path(&ov, {tape.Name("neg")}, edit.val_int(neg_val))
	testing.expect_value(t, e5, nil)
	_, e6 := edit.set_path(&ov, {tape.Name("small")}, edit.val_int(42))
	testing.expect_value(t, e6, nil)

	res, cerr := toml.commit(&ov, .Toml_1_0, {}, alloc)
	testing.expectf(t, cerr == nil, "commit failed: %v", cerr)
	defer edit.destroy_commit_result(&res)
	want := "h = 0xff\no = 0o77\nb = 0b101\nbig = 9007199254740993\nneg = -9007199254740993\nsmall = 42.0\n"
	testing.expect_value(t, string(res.bytes), want)
}
