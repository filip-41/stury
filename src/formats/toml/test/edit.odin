package toml_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"
import "stury:formats/toml"

@(private = "file")
toml_ops :: proc(spec := toml.Spec.Toml_1_0) -> testkit.Edit_Ops {
	return {
		ctx = rawptr(uintptr(u8(spec))),
		build = proc(ctx: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return toml.build(src, toml.Spec(uintptr(ctx)), {}, a)
		},
		commit = proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
			return toml.commit(ov, toml.Spec(uintptr(ctx)), opts, a)
		},
		commit_document = proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
			return toml.commit_document(ov, toml.Spec(uintptr(ctx)), opts, a)
		},
	}
}

@(private = "file")
follow_path :: proc(doc: ^tape.Document, path: []tape.Step) -> (tape.Node_Index, tape.Presence) {
	r := tape.Reader{doc = doc}
	cur := tape.ROOT
	for s in path {
		p: tape.Presence
		#partial switch st in s {
		case tape.Name:  cur, p = tape.member(r, cur, string(st))
		case tape.Index: cur, p = tape.element(r, cur, int(st))
		case:            return tape.NO_NODE, .Missing
		}
		if p != .Found {
			return tape.NO_NODE, p
		}
	}
	return cur, .Found
}

@(private = "file")
handle_at :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document, path: []tape.Step, loc := #caller_location) -> edit.Handle {
	n, p := follow_path(doc, path)
	testing.expect_value(t, p, tape.Presence.Found, loc = loc)
	h, err := edit.handle_for_base(ov, n)
	testing.expect_value(t, err, nil, loc = loc)
	return h
}

@(private = "file")
expect_toml_doc :: proc(t: ^testing.T, data: []u8, spec := toml.Spec.Toml_1_0, loc := #caller_location) -> (tape.Document, bool) {
	doc, err := toml.build(data, spec)
	if !testing.expectf(t, err == nil, "invalid TOML (%v):\n%s", err, string(data), loc = loc) {
		tape.destroy_document(&doc)
		return {}, false
	}
	return doc, true
}

@(private = "file")
expect_path_span :: proc(t: ^testing.T, doc: ^tape.Document, path: []tape.Step, want: string, loc := #caller_location) {
	n, p := follow_path(doc, path)
	if testing.expect_value(t, p, tape.Presence.Found, loc = loc) {
		testing.expect_value(t, string(tape.span_bytes(doc, doc.nodes[n].lo, doc.nodes[n].n)), want, loc = loc)
	}
}

@(private = "file")
expect_found :: proc(t: ^testing.T, doc: ^tape.Document, path: []tape.Step, want := true, loc := #caller_location) {
	_, p := follow_path(doc, path)
	if want {
		testing.expect_value(t, p, tape.Presence.Found, loc = loc)
	} else {
		testing.expect(t, p != .Found, loc = loc)
	}
}

@(private = "file")
Date_Expect :: struct {
	name: string,
	kind: tape.Date_Kind,
}

@(private = "file")
expect_date_kinds :: proc(t: ^testing.T, doc: ^tape.Document, want: []Date_Expect, loc := #caller_location) {
	r := tape.Reader{doc = doc}
	for c in want {
		ni, p := tape.member(r, tape.ROOT, c.name)
		testing.expect_value(t, p, tape.Presence.Found, loc = loc)
		testing.expect_value(t, tape.date_kind(doc, ni), c.kind, loc = loc)
	}
}

@(test)
toml_edit_preserves_sections_comments_and_inline_tables :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "# top comment\nname = 'lit' # keep me\ninline = { x = 1, y = 2 }\n\n[server]\nhost = \"localhost\"\nport = 8080\n"
	res, ok := testkit.run_edit(t, toml_ops(), src, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("server"), tape.Name("port")}, edit.val_int(9090))
		testing.expect(t, e1 == nil)
		_, e2 := edit.set_path(ov, {tape.Name("inline"), tape.Name("z")}, edit.val_int(3))
		testing.expect(t, e2 == nil)
	})
	if ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "# top comment"))
		testing.expect(t, strings.contains(got, "name = 'lit' # keep me"))
		testing.expect(t, strings.contains(got, "port = 9090"))
		testing.expect(t, strings.contains(got, "z = 3"))
	}
}

@(test)
toml_edit_group2_section_before_top_level_line_and_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Group 2: reordering root so `[sec]` is requested before top-level key `a` keeps `a` above `[sec]`!
	res, ok := testkit.run_edit(t, toml_ops(), "a = 1\n\n[sec]\nx = 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.reorder(ov, root_h, {1, 0}) == nil)
	})
	if ok {
		defer edit.destroy_commit_result(&res)
		if chk, cok := expect_toml_doc(t, res.bytes); cok {
			defer tape.destroy_document(&chk)
			expect_found(t, &chk, {tape.Name("a")})
			expect_found(t, &chk, {tape.Name("sec"), tape.Name("x")})
		}
	}

	// Group 1 refusals: null in TOML, control byte in comment, invalid datetime tag (refused even with reflow=true!).
	src := "a = \"not-a-date\"\n"
	testkit.expect_edit_refusal(t, toml_ops(), src, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_null())
	}, .Format_Impossible, .Unspellable_Value, {reflow = true})

	testkit.expect_edit_refusal(t, toml_ops(), src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_ = edit.set_fact(ov, handle_at(t, ov, doc, {tape.Name("a")}), .Comment, {"bad\x01ctrl"})
	}, .Format_Impossible, .Fact_No_Place, {reflow = true})

	testkit.expect_edit_refusal(t, toml_ops(), src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_ = edit.set_fact(ov, handle_at(t, ov, doc, {tape.Name("a")}), .Tag, {"date-local"})
	}, .Format_Impossible, .Fact_No_Place, {reflow = true})
}

@(test)
toml_edit_reflow_multiline_quotes_sections_renames_and_aot :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Full reflow (`reflow = true` replacing a header table via `toml.write`!) + multiline `"` end escaping + `.@tag = "date"`.
	src1 := "d = \"2026-01-02\"\ns = \"old\"\n\n[tbl]\nx = 1\n"
	mutate_quotes :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect(t, edit.set_fact(ov, handle_at(t, ov, doc, {tape.Name("d")}), .Tag, {"date"}) == nil)
		sh, _ := edit.set_path(ov, {tape.Name("s")}, edit.val_string("ends with quote\""))
		testing.expect(t, edit.set_style(ov, sh, .Multiline_Double) == nil)
	}
	res1, ok1 := testkit.run_edit(t, toml_ops(), src1, mutate_quotes)
	if ok1 {
		defer edit.destroy_commit_result(&res1)
		got := string(res1.bytes)
		testing.expect(t, strings.contains(got, "d = 2026-01-02\n"))
		testing.expect(t, strings.contains(got, "ends with quote\\\"\"\"\""))
	}
	res1_reflow, ok1r := testkit.run_edit(t, toml_ops(), src1, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		mutate_quotes(t, ov, doc)
		_, _ = edit.set_path(ov, {tape.Name("tbl")}, edit.val_int(99))
	}, {reflow = true})
	if ok1r {
		defer edit.destroy_commit_result(&res1_reflow)
		testing.expect(t, strings.contains(string(res1_reflow.bytes), "tbl = 99"))
	}

	// 2. Normalized section header matching (`[ a . b ]` and `['c']`), `rename_member`, and multiline inline `#` comment (no double comma!).
	res2, ok2 := testkit.run_edit(t, toml_ops(), "arr = [\n  1, # first\n  2\n]\ninline = { a = 1, b = 2 }\n\n[ a . b ]\nk = 1\n\n['c']\nv = 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.insert_element(ov, handle_at(t, ov, doc, {tape.Name("arr")}), -1, edit.val_int(3))
		testing.expect(t, edit.rename_member(ov, handle_at(t, ov, doc, {tape.Name("inline")}), "a", "alpha") == nil)
		_, _ = edit.insert_member(ov, handle_at(t, ov, doc, {tape.Name("a"), tape.Name("b")}), -1, "k2", edit.val_int(2))
		testing.expect(t, edit.rename_member(ov, handle_at(t, ov, doc, {tape.Name("c")}), "v", "val") == nil)
	})
	if ok2 {
		defer edit.destroy_commit_result(&res2)
		got := string(res2.bytes)
		testing.expect(t, !strings.contains(got, ",,"))
		testing.expect(t, strings.contains(got, "alpha = 1"))
		testing.expect(t, strings.contains(got, "k2 = 2"))
		testing.expect(t, strings.contains(got, "val = 2"))
	}

	// 3. `[[arr]]` AOT deletion also removes its `[arr.sub]` subtable, and insertion respects `ins.at`!
	res3, ok3 := testkit.run_edit(t, toml_ops(), "[[items]]\nname = \"first\"\n\n[items.sub]\nx = 1\n\n[[items]]\nname = \"second\"\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		it_h := handle_at(t, ov, doc, {tape.Name("items")})
		testing.expect(t, edit.del_element(ov, it_h, 0) == nil)
		nv, _ := edit.new_node(ov, edit.val_string("zero"))
		es := [1]edit.Object_Entry{{key = "name", value = nv}}
		_, _ = edit.insert_element(ov, it_h, 0, edit.val_object(es[:]))
	})
	if ok3 {
		defer edit.destroy_commit_result(&res3)
		got := string(res3.bytes)
		testing.expect(t, !strings.contains(got, "[items.sub]"))
		testing.expect(t, strings.index(got, `name = "zero"`) < strings.index(got, `name = "second"`))
	}
}

@(test)
toml_edit_aot_subtables_implicit_and_dotted_tables :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. AOT `[items.sub]` isolation: editing, inserting, renaming, deleting on `items[1].sub` leaves `items[0].sub` untouched;
	//    inserting scalar/subtable into `items[0]` stays inside `items[0]` (never at EOF inside `[other]`).
	s1, res1, ok1 := testkit.run_edit_doc(t, toml_ops(), "[[items]]\nname = \"zero\"\n[items.sub]\nx = 1\n\n[[items]]\nname = \"one\"\n[items.sub]\nx = 2\ny = 3\n\n[other]\nz = 9\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		sub1_h := handle_at(t, ov, doc, {tape.Name("items"), tape.Index(1), tape.Name("sub")})
		testing.expect(t, edit.del_member(ov, sub1_h, "y") == nil)
		testing.expect(t, edit.rename_member(ov, sub1_h, "x", "x_new") == nil)
		_, _ = edit.insert_member(ov, sub1_h, -1, "added", edit.val_int(77))
		_, _ = edit.insert_member(ov, handle_at(t, ov, doc, {tape.Name("items"), tape.Index(0)}), -1, "tag", edit.val_string("zero-tag"))
	})
	if ok1 {
		defer tape.destroy_document(&s1)
		defer edit.destroy_commit_result(&res1)
		if chk, cok := expect_toml_doc(t, res1.bytes); cok {
			defer tape.destroy_document(&chk)
			expect_found(t, &chk, {tape.Name("items"), tape.Index(0), tape.Name("tag")})
			expect_found(t, &chk, {tape.Name("items"), tape.Index(0), tape.Name("sub"), tape.Name("x")})
			expect_found(t, &chk, {tape.Name("items"), tape.Index(1), tape.Name("sub"), tape.Name("x_new")})
			expect_found(t, &chk, {tape.Name("items"), tape.Index(1), tape.Name("sub"), tape.Name("y")}, false)
			expect_found(t, &chk, {tape.Name("items"), tape.Index(1), tape.Name("sub"), tape.Name("added")})
			expect_found(t, &chk, {tape.Name("other"), tape.Name("tag")}, false)
		}
	}

	// 2. Implicit super-table (`[a.b]` present, `[a]` absent) with trailing `[other]`:
	//    batching scalar inserts into `a` emits ONE `[a]` header before `[other]` (never inside `[other]`).
	res2, ok2 := testkit.run_edit(t, toml_ops(), "[a.b]\nx = 1\n\n[other]\ny = 2\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("a"), tape.Name("k1")}, edit.val_int(10))
		_, _ = edit.set_path(ov, {tape.Name("a"), tape.Name("k2")}, edit.val_int(20))
	})
	if ok2 {
		defer edit.destroy_commit_result(&res2)
		if chk, cok := expect_toml_doc(t, res2.bytes); cok {
			defer tape.destroy_document(&chk)
			expect_found(t, &chk, {tape.Name("a"), tape.Name("k1")})
			expect_found(t, &chk, {tape.Name("a"), tape.Name("k2")})
			expect_found(t, &chk, {tape.Name("other"), tape.Name("k1")}, false)
		}
	}

	// 3. Dotted-key table (`a.b = 1` at root AND `[sec]\na.b = 1`) + split dotted table delete/rename.
	s3, res3, ok3 := testkit.run_edit_doc(t, toml_ops(), "a.b = 1\nz = 0\na.c = 2\n\n[sec]\nd.x = 5\n\n[other]\ny = 9\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ah := handle_at(t, ov, doc, {tape.Name("a")})
		_, _ = edit.insert_member(ov, ah, -1, "k", edit.val_int(3))
		testing.expect(t, edit.del_member(ov, ah, "c") == nil)
		_, _ = edit.set_path(ov, {tape.Name("sec"), tape.Name("d"), tape.Name("w")}, edit.val_int(6))
	})
	if ok3 {
		defer tape.destroy_document(&s3)
		defer edit.destroy_commit_result(&res3)
		if chk, cok := expect_toml_doc(t, res3.bytes); cok {
			defer tape.destroy_document(&chk)
			expect_found(t, &chk, {tape.Name("a"), tape.Name("k")})
			expect_found(t, &chk, {tape.Name("a"), tape.Name("c")}, false)
			expect_found(t, &chk, {tape.Name("z")})
			expect_found(t, &chk, {tape.Name("sec"), tape.Name("d"), tape.Name("w")})
			expect_found(t, &chk, {tape.Name("other"), tape.Name("k")}, false)
			expect_found(t, &chk, {tape.Name("other"), tape.Name("w")}, false)
		}
	}

	// 4. Incremental `commit_document` leaf edit on TOML + full-reflow cleanup with prior splices (zero leaks).
	src4 := "a = 1\n[tbl]\nx = 2\n"
	s4, res4, ok4 := testkit.run_edit_doc(t, toml_ops(), src4, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_int(42))
	})
	if ok4 {
		defer tape.destroy_document(&s4)
		defer edit.destroy_commit_result(&res4)
		testing.expect_value(t, string(res4.bytes), "a = 42\n[tbl]\nx = 2\n")
	}
	res4r, ok4r := testkit.run_edit(t, toml_ops(), src4, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_int(42))
		_, _ = edit.set_path(ov, {tape.Name("tbl")}, edit.val_int(99))
	}, {reflow = true})
	if ok4r {
		defer edit.destroy_commit_result(&res4r)
		testing.expect(t, strings.contains(string(res4r.bytes), "tbl = 99"))
	}

	// 5. TOML reorder on implicit super-table (`!found_sec`) with inserted scalar MUST emit `[a]` header!
	res5, ok5 := testkit.run_edit(t, toml_ops(), "[other]\nz = 9\n\n[a.b]\nx = 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ha := handle_at(t, ov, doc, {tape.Name("a")})
		_, _ = edit.set_member(ov, ha, "k", edit.val_int(2))
		testing.expect(t, edit.reorder(ov, ha, {1, 0}) == nil)
	})
	if ok5 {
		defer edit.destroy_commit_result(&res5)
		testing.expect_value(t, string(res5.bytes), "[other]\nz = 9\n\n[a]\nk = 2\n[a.b]\nx = 1\n")
		if parsed, pok := expect_toml_doc(t, res5.bytes); pok {
			defer tape.destroy_document(&parsed)
			expect_path_span(t, &parsed, {tape.Name("a"), tape.Name("k")}, "2")
			expect_found(t, &parsed, {tape.Name("other"), tape.Name("k")}, false)
		}
	}
}

@(test)
toml_edit_inline_no_space_comments_and_multiline_strings :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `1#note` without leading space must never corrupt `1` into `11#note`.
	res1, ok1 := testkit.run_edit(t, toml_ops(), "arr = [\n  1#note\n]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, ierr := edit.insert_element(ov, handle_at(t, ov, doc, {tape.Name("arr")}), -1, edit.val_int(2))
		testing.expect(t, ierr == nil)
	})
	if ok1 {
		defer edit.destroy_commit_result(&res1)
		got := string(res1.bytes)
		testing.expectf(t, !strings.contains(got, "11#note"), "corrupted value: %q", got)
		testing.expectf(t, strings.contains(got, "1,#note"), "missing preserved comment: %q", got)
		if chk, cok := expect_toml_doc(t, res1.bytes); cok {
			defer tape.destroy_document(&chk)
			expect_path_span(t, &chk, {tape.Name("arr"), tape.Index(0)}, "1")
			expect_path_span(t, &chk, {tape.Name("arr"), tape.Index(1)}, "2")
		}
	}

	// 2. `1,#note` without space after comma must never emit `1,,#note`.
	res2, ok2 := testkit.run_edit(t, toml_ops(), "arr = [\n  1,#note\n  2\n]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.insert_element(ov, handle_at(t, ov, doc, {tape.Name("arr")}), -1, edit.val_int(3))
	})
	if ok2 {
		defer edit.destroy_commit_result(&res2)
		got := string(res2.bytes)
		testing.expectf(t, !strings.contains(got, ",,"), "double comma: %q", got)
		testing.expectf(t, strings.contains(got, "1,#note"), "comment lost: %q", got)
	}

	// 3. Single-line inline table containing a multiline string must stay single-line under TOML 1.0.
	res3, ok3 := testkit.run_edit(t, toml_ops(), "t = { a = \"\"\"\nhi\n\"\"\", b = 2 }\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, ierr := edit.insert_member(ov, handle_at(t, ov, doc, {tape.Name("t")}), -1, "c", edit.val_int(3))
		testing.expect(t, ierr == nil)
	})
	if ok3 {
		defer edit.destroy_commit_result(&res3)
		testing.expectf(t, strings.contains(string(res3.bytes), ", b = 2, c = 3 }"), "unexpected layout: %q", string(res3.bytes))
	}

	// 4. Leading `#` comments and foot comment inside a multiline inline array are preserved on delta.
	res4, ok4 := testkit.run_edit(t, toml_ops(), "arr = [\n  # first\n  1,\n  # second\n  2\n  # tail\n]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.insert_element(ov, handle_at(t, ov, doc, {tape.Name("arr")}), -1, edit.val_int(3))
	})
	if ok4 {
		defer edit.destroy_commit_result(&res4)
		got := string(res4.bytes)
		testing.expectf(t, strings.contains(got, "# first"), "lost # first: %q", got)
		testing.expectf(t, strings.contains(got, "# second"), "lost # second: %q", got)
		testing.expectf(t, strings.contains(got, "# tail"), "lost # tail: %q", got)
	}
}

@(test)
toml_edit_dotted_comment_rename_aot_replace_v11_headers_and_foot :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Renaming a dotted key with a leading `#` comment preserves the comment and renames the key segment.
	testkit.expect_edit(t, toml_ops(), "# keep head\na.b.c = 1\n", "# keep head\nalpha.beta.c = 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.rename_member(ov, root_h, "a", "alpha") == nil)
		testing.expect(t, edit.rename_member(ov, handle_at(t, ov, doc, {tape.Name("a")}), "b", "beta") == nil)
	})

	// 2. Replacing `[[items]]` AoT triggers `.Layout_Reflow_Needed` unless `reflow = true`.
	aot_src := "[[items]]\nname = \"first\"\n\n[[items]]\nname = \"second\"\n"
	replace_aot :: proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("items")}, edit.val_int(42))
	}
	testkit.expect_edit_refusal(t, toml_ops(), aot_src, replace_aot, .Layout_Conflict, .Layout_Reflow_Needed)
	res2, ok2 := testkit.run_edit(t, toml_ops(), aot_src, replace_aot, {reflow = true})
	if ok2 {
		defer edit.destroy_commit_result(&res2)
		testing.expect(t, strings.contains(string(res2.bytes), "items = 42"))
	}

	// 3. TOML 1.1 `\e` and `\xHH` escapes in `[...]` section headers match normalized table paths.
	res3, ok3 := testkit.run_edit(t, toml_ops(.Toml_1_1), "[\"\\e\"]\nk = 1\n\n[\"\\x41\"]\nv = 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("\x1b"), tape.Name("k2")}, edit.val_int(10))
		testing.expect(t, e1 == nil)
		_, e2 := edit.set_path(ov, {tape.Name("A"), tape.Name("v2")}, edit.val_int(20))
		testing.expect(t, e2 == nil)
	})
	if ok3 {
		defer edit.destroy_commit_result(&res3)
		got := string(res3.bytes)
		// Must insert into existing sections instead of emitting duplicate `[A]` / `["\u001b"]` headers.
		testing.expectf(t, !strings.contains(got, "[A]"), "emitted duplicate [A] header:\n%s", got)
		testing.expectf(t, !strings.contains(got, `["\u001b"]`), "emitted duplicate esc header:\n%s", got)
		if chk, cok := expect_toml_doc(t, res3.bytes, .Toml_1_1); cok {
			defer tape.destroy_document(&chk)
			expect_found(t, &chk, {tape.Name("\x1b"), tape.Name("k2")})
			expect_found(t, &chk, {tape.Name("A"), tape.Name("v2")})
		}
	}
	testkit.expect_edit(t, toml_ops(.Toml_1_1), "[\"a\\u0020b\".\"c\\x21\\e\\\"\\\\\"]\nk = 1\n", "[\"a\\u0020b\".\"c\\x21\\e\\\"\\\\\"]\nk = 99\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, serr := edit.set_path(ov, {tape.Name("a b"), tape.Name("c!\x1b\"\\"), tape.Name("k")}, edit.val_int(99))
		testing.expect_value(t, serr, nil)
	})

	// 4. Root `.Comment_Foot` replaces existing foot comments rather than appending duplicates.
	testkit.expect_edit(t, toml_ops(), "a = 1\n# old foot 1\n# old foot 2\n", "a = 1\n# new foot\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.set_fact(ov, root_h, .Comment_Foot, {"new foot"}) == nil)
	})
}

@(test)
toml_edit_secondary_edges_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Renaming a parent table + inserting a subtable into it in the same commit uses the new header prefix.
	res1, ok1 := testkit.run_edit(t, toml_ops(), "[a]\nx = 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.rename_member(ov, root_h, "a", "b") == nil)
		yv, _ := edit.new_node(ov, edit.val_int(2))
		es := [1]edit.Object_Entry{{key = "y", value = yv}}
		sub_h, ierr := edit.insert_member(ov, handle_at(t, ov, doc, {tape.Name("a")}), -1, "sub", edit.val_object(es[:]))
		testing.expect(t, ierr == nil)
		testing.expect(t, edit.set_fact(ov, sub_h, .Comment, {"sub head"}) == nil)
		testing.expect(t, edit.set_fact(ov, sub_h, .Comment_Inline, {"sub inline"}) == nil)
	})
	if ok1 {
		defer edit.destroy_commit_result(&res1)
		got := string(res1.bytes)
		testing.expectf(t, strings.contains(got, "# sub head\n[b.sub] # sub inline\ny = 2\n"), "unexpected output:\n%s", got)
		testing.expect(t, !strings.contains(got, "[a.sub]"))
	}

	// 2. Dotted-key table inside an inline table refuses without reflow and succeeds with `reflow = true`.
	dot_inline := "t = { a.b = 1 }\n"
	add_dot_c :: proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("t"), tape.Name("a"), tape.Name("c")}, edit.val_int(2))
	}
	testkit.expect_edit_refusal(t, toml_ops(), dot_inline, add_dot_c, .Layout_Conflict, .Layout_Reflow_Needed)
	res2, ok2 := testkit.run_edit(t, toml_ops(), dot_inline, add_dot_c, {reflow = true})
	if ok2 {
		defer edit.destroy_commit_result(&res2)
		if chk, cok := expect_toml_doc(t, res2.bytes); cok {
			defer tape.destroy_document(&chk)
			expect_found(t, &chk, {tape.Name("t"), tape.Name("a"), tape.Name("c")})
		}
	}

	// 3. Placing a `#` comment inside a single-line inline container is refused cleanly.
	inl_src := "t = { a = 1, b = 2 }\narr = [1, 2]\n"
	testkit.expect_edit_refusal(t, toml_ops(), inl_src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_ = edit.set_fact(ov, handle_at(t, ov, doc, {tape.Name("t"), tape.Name("a")}), .Comment_Inline, {"bad"})
	}, .Format_Impossible, .Fact_No_Place)
	testkit.expect_edit_refusal(t, toml_ops(), inl_src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_ = edit.set_fact(ov, handle_at(t, ov, doc, {tape.Name("arr"), tape.Index(0)}), .Comment, {"bad"})
	}, .Format_Impossible, .Fact_No_Place)

	// 4. `nil_allocator` returns `.Out_Of_Memory` without panicking, and repeated commit does not mutate `ov.by_base`.
	{
		doc, err := toml.build(transmute([]u8)string("src_val = 7\narr = [1]\n"), .Toml_1_0)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: toml.Overlay
		testing.expect(t, toml.edit_init(&ov, &doc) == nil)
		defer toml.edit_destroy(&ov)
		_, _ = edit.insert_element(&ov, handle_at(t, &ov, &doc, {tape.Name("arr")}), -1, edit.val_int(2))

		_, oom_err := toml.commit(&ov, .Toml_1_0, {}, runtime.nil_allocator())
		testing.expect_value(t, oom_err, edit.Error(runtime.Allocator_Error.Out_Of_Memory))

		// Insert a table referencing a base node; committing must not grow `ov.by_base`.
		sv_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "src_val")
		ref_h, _ := edit.new_node(&ov, edit.val_base_ref(sv_n))
		es := [1]edit.Object_Entry{{key = "copied", value = ref_h}}
		root_h, _ := edit.ensure_root(&ov)
		_, _ = edit.insert_member(&ov, root_h, -1, "added", edit.val_object(es[:]))
		before := len(ov.by_base)
		res, cerr := toml.commit(&ov, .Toml_1_0)
		testing.expectf(t, cerr == nil, "base-ref table insert commit failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, len(ov.by_base), before)
		testing.expect(t, strings.contains(string(res.bytes), "[added]\ncopied = 7\n"))
	}
}

@(test)
toml_edit_reflow_preserves_datetimes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "odt = 1979-05-27T07:32:00Z\nldt = 1979-05-27T07:32:00\nld = 1979-05-27\nlt = 07:32:00\ns = \"1979-05-27\"\n\n[tbl]\nx = 1\n"
	res, ok := testkit.run_edit(t, toml_ops(), src, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e := edit.set_path(ov, {tape.Name("tbl")}, edit.val_int(99))
		testing.expect(t, e == nil)
	}, {reflow = true})
	if ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		for line in ([?]string{
			"odt = 1979-05-27T07:32:00Z\n",
			"ldt = 1979-05-27T07:32:00\n",
			"ld = 1979-05-27\n",
			"lt = 07:32:00\n",
			"s = \"1979-05-27\"\n",
		}) {
			testing.expectf(t, strings.contains(got, line), "missing %q in:\n%s", line, got)
		}
		if chk, cok := expect_toml_doc(t, res.bytes); cok {
			defer tape.destroy_document(&chk)
			expect_date_kinds(t, &chk, {{"odt", .Datetime}, {"ldt", .Local_Datetime}, {"ld", .Local_Date}, {"lt", .Local_Time}, {"s", .None}})
		}
	}
}

@(test)
toml_edit_tag_kind_mismatch_style_validation_and_header_inline_comment :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Mismatched datetime tag kind (setting `"datetime"` on a `date-local` value) is refused.
	testkit.expect_edit_refusal(t, toml_ops(), "a = 1979-05-27T07:32:00Z\nb = 1979-05-27\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.set_fact(ov, handle_at(t, ov, doc, {tape.Name("b")}), .Tag, {"datetime"}), nil)
	}, .Format_Impossible, .Fact_No_Place)

	// 2. Invalid `.@style` overrides are refused, while valid `.Binary` on a non-negative integer succeeds.
	style_src := "a = 'lit'\nd = 1\nn = -5\n"
	Style_Refusal :: struct {
		key:   string,
		style: tape.Style,
	}
	for c in ([?]Style_Refusal{{"a", .Hex}, {"n", .Hex}, {"d", .Single}}) {
		sc := c
		testkit.expect_edit_refusal(t, toml_ops(), style_src, &sc, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document, user: rawptr) {
			case_p := (^Style_Refusal)(user)
			testing.expect_value(t, edit.set_style(ov, handle_at(t, ov, doc, {tape.Name(case_p.key)}), case_p.style), nil)
		}, .Format_Impossible, .Fact_No_Place)
	}
	testkit.expect_edit(t, toml_ops(), style_src, "a = 'lit'\nd = 0b1\nn = -5\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.set_style(ov, handle_at(t, ov, doc, {tape.Name("d")}), .Binary), nil)
	})

	// 3. Inline comment inserted on a `[table]` block header lands on the header line, not the last member.
	testkit.expect_edit(t, toml_ops(), "[t]\nx = 1\n", "[t] # hdr\nx = 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.set_fact(ov, handle_at(t, ov, doc, {tape.Name("t")}), .Comment_Inline, {"hdr"}), nil)
	})
}

@(test)
toml_edit_regressions_sibling_append_order_and_dotted_table_delete :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Appending to last `[t]` table alongside new sibling `[u]` keeps `y = 2` under `[t]`.
	testkit.expect_edit(t, toml_ops(), "[t]\nx = 1\n", "[t]\nx = 1\ny = 2\n\n[u]\nz = 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("t"), tape.Name("y")}, edit.val_int(2))
		testing.expect_value(t, e1, nil)
		uh, e2 := edit.set_path(ov, {tape.Name("u")}, edit.val_object())
		testing.expect_value(t, e2, nil)
		_, e3 := edit.set_member(ov, uh, "z", edit.val_int(1))
		testing.expect_value(t, e3, nil)
	})

	// Root with no sections yet: inserting a table `[u]` and a root scalar `y = 2` places `y = 2` before `[u]`.
	res_root, ok_root := testkit.run_edit(t, toml_ops(), "x = 1\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		uh, _ := edit.set_path(ov, {tape.Name("u")}, edit.val_object())
		_, _ = edit.set_member(ov, uh, "z", edit.val_int(1))
		_, _ = edit.set_path(ov, {tape.Name("y")}, edit.val_int(2))
	})
	if ok_root {
		defer edit.destroy_commit_result(&res_root)
		if chk, cok := expect_toml_doc(t, res_root.bytes); cok {
			defer tape.destroy_document(&chk)
			expect_found(t, &chk, {tape.Name("y")})
			expect_found(t, &chk, {tape.Name("u"), tape.Name("z")})
		}
	}

	// 2. Deleting the only key of a dotted/implicit table `top.a = 1` keeps empty `[top]`.
	res_top, ok_top := testkit.run_edit(t, toml_ops(), "top.a = 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(t, edit.del_path(ov, {tape.Name("top"), tape.Name("a")}), nil)
	})
	if ok_top {
		defer edit.destroy_commit_result(&res_top)
		testing.expect_value(t, string(res_top.bytes), "[top]\n")
		if chk, cok := expect_toml_doc(t, res_top.bytes); cok {
			defer tape.destroy_document(&chk)
			tn, pt := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "top")
			testing.expect_value(t, pt, tape.Presence.Found)
			testing.expect_value(t, chk.nodes[tn].kind, tape.Kind.Object)
			testing.expect_value(t, tape.child_count(&chk, tn, chk.nodes[tn]), 0)
		}
	}

	// Dotted subtable inside a section keeps sibling keys in `[sec]` and emits `[sec.sub]`.
	testkit.expect_edit(t, toml_ops(), "[sec]\nsub.a = 1\nother = 2\n", "[sec]\nother = 2\n[sec.sub]\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(t, edit.del_path(ov, {tape.Name("sec"), tape.Name("sub"), tape.Name("a")}), nil)
	})
}

@(test)
toml_edit_update_preserves_spelling_style :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Literal, multiline literal, multiline basic, hex, octal, and binary preserve spelling style on replace.
	src1 :=
		"lit = 'hello'\n" +
		"mlit = '''\nline1\n'''\n" +
		"mbas = \"\"\"\nalpha\n\"\"\"\n" +
		"hex = 0xff\n" +
		"oct = 0o77\n" +
		"bin = 0b101\n"
	want1 :=
		"lit = 'hello!'\n" +
		"mlit = '''\nline1\nline2'''\n" +
		"mbas = \"\"\"\nalpha\nbeta\"\"\"\n" +
		"hex = 0x100\n" +
		"oct = 0o100\n" +
		"bin = 0b110\n"
	res1, ok1 := testkit.run_edit(t, toml_ops(), src1, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("lit")}, edit.val_string("hello!"))
		_, _ = edit.set_path(ov, {tape.Name("mlit")}, edit.val_string("line1\nline2"))
		_, _ = edit.set_path(ov, {tape.Name("mbas")}, edit.val_string("alpha\nbeta"))
		_, _ = edit.set_path(ov, {tape.Name("hex")}, edit.val_int(256))
		_, _ = edit.set_path(ov, {tape.Name("oct")}, edit.val_int(64))
		_, _ = edit.set_path(ov, {tape.Name("bin")}, edit.val_int(6))
	})
	if ok1 {
		defer edit.destroy_commit_result(&res1)
		testing.expect_value(t, string(res1.bytes), want1)
		if chk, cok := expect_toml_doc(t, res1.bytes); cok {
			tape.destroy_document(&chk)
		}
	}

	// 2. Unrepresentable values and type changes fall back cleanly to default TOML spelling.
	res2, ok2 := testkit.run_edit(t, toml_ops(), "lit = 'ok'\nmlit = '''\nok\n'''\nhex = 0x10\noct = 0o10\nbin = 0b10\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("lit")}, edit.val_string("it's\nnew"))
		_, _ = edit.set_path(ov, {tape.Name("mlit")}, edit.val_string("has ''' triple"))
		_, _ = edit.set_path(ov, {tape.Name("hex")}, edit.val_int(-5))
		_, _ = edit.set_path(ov, {tape.Name("oct")}, edit.val_float(1.5))
		_, _ = edit.set_path(ov, {tape.Name("bin")}, edit.val_string("text"))
	})
	if ok2 {
		defer edit.destroy_commit_result(&res2)
		got := string(res2.bytes)
		for line in ([?]string{
			"lit = \"it's\\nnew\"\n",
			"mlit = \"\"\"\nhas ''' triple\"\"\"\n",
			"hex = -5\n",
			"oct = 1.5\n",
			"bin = \"text\"\n",
		}) {
			testing.expectf(t, strings.contains(got, line), "missing %q in %q", line, got)
		}
		if chk, cok := expect_toml_doc(t, res2.bytes); cok {
			tape.destroy_document(&chk)
		}
	}

	// 3. Explicit `.Style` deletion suppresses style inheritance.
	testkit.expect_edit(t, toml_ops(), "lit = 'hello'\nhex = 0x10\n", "lit = \"hello!\"\nhex = 17\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		hl, _ := edit.set_path(ov, {tape.Name("lit")}, edit.val_string("hello!"))
		testing.expect_value(t, edit.del_fact(ov, hl, .Style), nil)
		hh, _ := edit.set_path(ov, {tape.Name("hex")}, edit.val_int(17))
		testing.expect_value(t, edit.del_fact(ov, hh, .Style), nil)
	})
}

@(test)
toml_edit_dotted_implicit_reorder_lossless :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Root dotted keys + implicit subtable + inserted scalar + reorder preserves comments & untargeted `[other]`.
	src1 :=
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
		"z = 99\n"
	want1 :=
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
	res1, ok1 := testkit.run_edit(t, toml_ops(), src1, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ha := handle_at(t, ov, doc, {tape.Name("a")})
		_, _ = edit.set_member(ov, ha, "k", edit.val_int(2))
		testing.expect_value(t, edit.reorder(ov, ha, {3, 1, 0, 2}), nil)
	}, {reflow = false})
	if ok1 {
		defer edit.destroy_commit_result(&res1)
		testing.expect_value(t, len(res1.rewritten), 0)
		testing.expect_value(t, string(res1.bytes), want1)
	}

	// 2. Dotted key + implicit subtable inside an enclosing `[sec]` emits relative dotted prefix `a.k = 2` (not `sec.a.k`).
	res2, ok2 := testkit.run_edit(t, toml_ops(), "[sec]\nkeep = 'ok'\na.y = 1\n[sec.a.b]\nx = 10\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ha := handle_at(t, ov, doc, {tape.Name("sec"), tape.Name("a")})
		_, _ = edit.set_member(ov, ha, "k", edit.val_int(2))
		testing.expect_value(t, edit.reorder(ov, ha, {2, 0, 1}), nil)
	}, {reflow = false})
	if ok2 {
		defer edit.destroy_commit_result(&res2)
		testing.expect_value(t, string(res2.bytes), "[sec]\nkeep = 'ok'\na.k = 2\na.y = 1\n[sec.a.b]\nx = 10\n")
		if chk, cok := expect_toml_doc(t, res2.bytes); cok {
			defer tape.destroy_document(&chk)
			expect_path_span(t, &chk, {tape.Name("sec"), tape.Name("a"), tape.Name("k")}, "2")
		}
	}

	// 3. Foreign-section table reorder, foreign-key dotted reorder, and foreign-section AoT reorder still refuse without reflow.
	for src in ([?]string{
		"a.y = 1\n[other]\nz = 9\n[a.b]\nx = 1\n",
		"a.y = 1\nother = 9\n[a.b]\nx = 1\n",
	}) {
		testkit.expect_edit_refusal(t, toml_ops(), src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			ha := handle_at(t, ov, doc, {tape.Name("a")})
			_, _ = edit.set_member(ov, ha, "k", edit.val_int(2))
			_ = edit.reorder(ov, ha, {2, 1, 0})
		}, .Layout_Conflict, .Layout_Reflow_Needed, {reflow = false})
	}
	testkit.expect_edit_refusal(t, toml_ops(), "[[items]]\nx = 1\n[other]\nz = 9\n[[items]]\nx = 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_ = edit.reorder(ov, handle_at(t, ov, doc, {tape.Name("items")}), {1, 0})
	}, .Layout_Conflict, .Layout_Reflow_Needed, {reflow = false})

	// 4. Mixed-range dotted members (`is_section = false` + `is_section = true` in the same member's ranges):
	//    per-range two-pass filtering never emits `[subtable]` before sibling keys.
	res4a, ok4a := testkit.run_edit(t, toml_ops(), "a.z = 2\na.b.y = 1\n[a.b.c]\nx = 10\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.reorder(ov, handle_at(t, ov, doc, {tape.Name("a")}), {1, 0}), nil)
	}, {reflow = false})
	if ok4a {
		defer edit.destroy_commit_result(&res4a)
		testing.expect_value(t, string(res4a.bytes), "a.b.y = 1\na.z = 2\n[a.b.c]\nx = 10\n")
		if chk, cok := expect_toml_doc(t, res4a.bytes); cok {
			defer tape.destroy_document(&chk)
			expect_path_span(t, &chk, {tape.Name("a"), tape.Name("z")}, "2")
			expect_path_span(t, &chk, {tape.Name("a"), tape.Name("b"), tape.Name("y")}, "1")
			expect_path_span(t, &chk, {tape.Name("a"), tape.Name("b"), tape.Name("c"), tape.Name("x")}, "10")
		}
	}
	res4b, ok4b := testkit.run_edit(t, toml_ops(), "top = 1\na.y = 1\n[a.b]\nx = 10\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.reorder(ov, rh, {1, 0}), nil)
	}, {reflow = false})
	if ok4b {
		defer edit.destroy_commit_result(&res4b)
		testing.expect_value(t, string(res4b.bytes), "a.y = 1\ntop = 1\n[a.b]\nx = 10\n")
		if chk, cok := expect_toml_doc(t, res4b.bytes); cok {
			defer tape.destroy_document(&chk)
			expect_path_span(t, &chk, {tape.Name("top")}, "1")
			expect_path_span(t, &chk, {tape.Name("a"), tape.Name("y")}, "1")
			expect_path_span(t, &chk, {tape.Name("a"), tape.Name("b"), tape.Name("x")}, "10")
		}
	}

	// 5. Deleting all base non-section members while reordering across an interleaved foreign key still refuses (never deletes `other = 9`).
	Refuse_Case :: struct { src: string, dels: []string, ins: string, ord: []u32 }
	for rc in ([?]Refuse_Case{
		{"a.y = 1\nother = 9\n[a.b]\nx = 1\n", {"y"}, "k", {2, 1}},
		{"a.y = 1\nother = 9\n[a.b]\nx = 1\n[a.c]\nz = 2\n", {"y"}, "", {2, 1}},
		{"a.y = 1\nother = 9\na.z = 2\n", {"y", "z"}, "k", {2}},
	}) {
		doc, berr := toml.build(transmute([]u8)rc.src, .Toml_1_0)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		ov: toml.Overlay
		testing.expect_value(t, toml.edit_init(&ov, &doc), nil)
		defer toml.edit_destroy(&ov)
		ha := handle_at(t, &ov, &doc, {tape.Name("a")})
		for dn in rc.dels { testing.expect_value(t, edit.del_member(&ov, ha, dn), nil) }
		if len(rc.ins) > 0 { _, _ = edit.set_member(&ov, ha, rc.ins, edit.val_int(2)) }
		testing.expect_value(t, edit.reorder(&ov, ha, rc.ord), nil)
		_, cerr := toml.commit(&ov, .Toml_1_0, {reflow = false})
		ref, rok := cerr.(edit.Refusal)
		testing.expectf(t, rok && (ref.group == .Layout_Conflict || ref.kind == .Layout_Reflow_Needed), "expected refusal for %q, got %v", rc.src, cerr)
	}
}

@(test)
toml_edit_table_add_delete_no_extra_newline :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Adding `[extra]\na = 1` then deleting `.extra` restores the exact original text (no extra trailing newline).
	orig := "[app]\nname = \"demo\"\n"
	added, ok := testkit.run_edit(t, toml_ops(), orig, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		av, _ := edit.new_node(ov, edit.val_int(1))
		entries := [1]edit.Object_Entry{{key = "a", value = av}}
		rh, _ := edit.ensure_root(ov)
		_, _ = edit.insert_member(ov, rh, -1, "extra", edit.val_object(entries[:]))
	})
	if ok {
		defer edit.destroy_commit_result(&added)
		testing.expect_value(t, string(added.bytes), "[app]\nname = \"demo\"\n\n[extra]\na = 1\n")
		testkit.expect_edit(t, toml_ops(), string(added.bytes), orig, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			testing.expect_value(t, edit.del_path(ov, {tape.Name("extra")}), nil)
		})
	}

	// 2–4. Extra trailing newline preservation, middle delete separator, nested CRLF section delete, trailing AoT delete.
	Del_Case :: struct {
		src:  string,
		path: []tape.Step,
		want: string,
	}
	for c in ([?]Del_Case{
		{"[app]\nname = \"demo\"\n\n\n[extra]\na = 1\n", {tape.Name("extra")}, "[app]\nname = \"demo\"\n\n"},
		{"[a]\nx = 1\n\n[b]\ny = 2\n\n[c]\nz = 3\n", {tape.Name("b")}, "[a]\nx = 1\n\n[c]\nz = 3\n"},
		{"[app]\r\nname = \"demo\"\r\n\r\n[extra]\r\na = 1\r\n\r\n[extra.sub]\r\nb = 2\r\n", {tape.Name("extra")}, "[app]\r\nname = \"demo\"\r\n"},
		{"[[items]]\nid = 1\n\n[[items]]\nid = 2\n", {tape.Name("items"), tape.Index(1)}, "[[items]]\nid = 1\n"},
	}) {
		dc := c
		testkit.expect_edit(t, toml_ops(), dc.src, dc.want, &dc, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document, user: rawptr) {
			cp := (^Del_Case)(user)
			testing.expect_value(t, edit.del_path(ov, cp.path), nil)
		})
	}

	// 5. Deleting the last section and inserting a new section at that slot never produces overlapping splices,
	//    and inserting two tables into an empty TOML document keeps a blank line between them.
	testkit.expect_edit(t, toml_ops(), "[a]\nx = 1\n\n[b]\ny = 2\n", "[a]\nx = 1\n\n[c]\nz = 3\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_member(ov, rh, "b"), nil)
		ch, _ := edit.insert_member(ov, rh, 1, "c", edit.val_object())
		_, _ = edit.set_member(ov, ch, "z", edit.val_int(3))
	})
	testkit.expect_edit(t, toml_ops(), "", "[a]\nx = 1\n\n[b]\ny = 2\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		ah, _ := edit.set_path(ov, {tape.Name("a")}, edit.val_object())
		_, _ = edit.set_member(ov, ah, "x", edit.val_int(1))
		bh, _ := edit.set_path(ov, {tape.Name("b")}, edit.val_object())
		_, _ = edit.set_member(ov, bh, "y", edit.val_int(2))
	})
}

@(test)
toml_edit_preserves_inline_comment_spacing_and_hex_case :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "a = 1   # keep gap\nb = 2\t\t# tab gap\nh = 0xFF\nl = 0xab\n"
	want := "a = 9   # keep gap\nb = 20\t\t# updated\nh = 0xFE\nl = 0xff\n"
	testkit.expect_edit(t, toml_ops(), src, want, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		ha, _ := edit.set_path(ov, {tape.Name("a")}, edit.val_int(9))
		testing.expect_value(t, edit.set_fact(ov, ha, .Comment_Inline, {"keep gap"}), nil)
		hb, _ := edit.set_path(ov, {tape.Name("b")}, edit.val_int(20))
		testing.expect_value(t, edit.set_fact(ov, hb, .Comment_Inline, {"updated"}), nil)
		_, _ = edit.set_path(ov, {tape.Name("h")}, edit.val_int(254))
		_, _ = edit.set_path(ov, {tape.Name("l")}, edit.val_int(255))
	})
}

@(test)
toml_edit_clear_ancestor_style :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "lit = 'hello'\nhex = 0xff\noct = 0o77\nbin = 0b101\nnum = 1_000\nbas = \"hi\"\n"
	want := "lit = \"hello\"\nhex = 255\noct = 63\nbin = 5\nnum = 1_000\nbas = \"hi\"\n"
	testkit.expect_edit(t, toml_ops(), src, want, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		for name in ([?]string{"lit", "hex", "oct", "num", "bas"}) {
			testing.expect_value(t, edit.del_fact(ov, handle_at(t, ov, doc, {tape.Name(name)}), .Style), nil)
		}
		testing.expect_value(t, edit.set_style(ov, handle_at(t, ov, doc, {tape.Name("bin")}), .None), nil)
	})
}

@(test)
toml_edit_empty_array_of_tables_keeps_key :: proc(t: ^testing.T) {
	testkit.deadline(t)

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

	for &c in cases {
		// 1. Via `del_element` (Container_Delta emptying all elements, as `reconcile_overlay` produces for `.list = []`).
		res, ok := testkit.run_edit(t, toml_ops(), c.src, &c, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document, user: rawptr) {
			cp := (^Case)(user)
			testing.expect_value(t, edit.del_element(ov, handle_at(t, ov, doc, cp.path), 0), nil)
		})
		if ok {
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, string(res.bytes), c.want)
			if rebuilt, rok := expect_toml_doc(t, res.bytes); rok {
				defer tape.destroy_document(&rebuilt)
				rn, rp := follow_path(&rebuilt, c.path)
				testing.expect_value(t, rp, tape.Presence.Found)
				testing.expect_value(t, rebuilt.nodes[rn].kind, tape.Kind.Array)
				testing.expect_value(t, tape.child_count(&rebuilt, rn, rebuilt.nodes[rn]), 0)
			}
		}

		// 2. Via direct `edit.set_path` with `edit.val_array()`.
		testkit.expect_edit(t, toml_ops(), c.src, c.want, &c, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document, user: rawptr) {
			cp := (^Case)(user)
			_, serr := edit.set_path(ov, cp.path, edit.val_array())
			testing.expect_value(t, serr, nil)
		})
	}

	// Emptying two sibling implicit AoTs under the same parent emits one `[parent]` header without overlap.
	res_sib, ok_sib := testkit.run_edit(t, toml_ops(), "[[parent.a]]\nx = 1\n\n[[parent.b]]\ny = 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("parent"), tape.Name("a")}, edit.val_array())
		_, e2 := edit.set_path(ov, {tape.Name("parent"), tape.Name("b")}, edit.val_array())
		testing.expect(t, e1 == nil && e2 == nil)
	})
	if ok_sib {
		defer edit.destroy_commit_result(&res_sib)
		if rebuilt, rok := expect_toml_doc(t, res_sib.bytes); rok {
			defer tape.destroy_document(&rebuilt)
			for key in ([?]string{"a", "b"}) {
				n, p := follow_path(&rebuilt, []tape.Step{tape.Name("parent"), tape.Name(key)})
				testing.expect_value(t, p, tape.Presence.Found)
				testing.expect(t, rebuilt.nodes[n].kind == .Array && tape.child_count(&rebuilt, n, rebuilt.nodes[n]) == 0)
			}
		}
	}
}

@(test)
toml_edit_preserves_native_datetime_literals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src :=
		"odt = 1979-05-27T07:32:00Z\n" +
		"ldt = 1979-05-27T07:32:00\n" +
		"ld = 1979-05-27\n" +
		"lt = 07:32:00\n" +
		"str = \"1979-05-27\"\n" +
		"[tbl]\n" +
		"x = 1\n"

	// 1. In-place string replacements onto existing TOML datetime nodes stay unquoted native literals;
	// non-date strings quote cleanly; plain string targets stay quoted.
	res1, ok1 := testkit.run_edit(t, toml_ops(.Toml_1_1), src, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("odt")}, edit.val_string("2020-01-01T00:00:00Z"))
		_, e2 := edit.set_path(ov, {tape.Name("ldt")}, edit.val_string("2020-01-02T03:04:05"))
		_, e3 := edit.set_path(ov, {tape.Name("ld")}, edit.val_string("2020-01-03"))
		_, e4 := edit.set_path(ov, {tape.Name("lt")}, edit.val_string("12:34:56"))
		_, e5 := edit.set_path(ov, {tape.Name("str")}, edit.val_string("2020-01-04"))
		testing.expect(t, e1 == nil && e2 == nil && e3 == nil && e4 == nil && e5 == nil)
	})
	if ok1 {
		defer edit.destroy_commit_result(&res1)
		got := string(res1.bytes)
		for line in ([?]string{
			"odt = 2020-01-01T00:00:00Z\n",
			"ldt = 2020-01-02T03:04:05\n",
			"ld = 2020-01-03\n",
			"lt = 12:34:56\n",
			"str = \"2020-01-04\"\n",
		}) {
			testing.expect(t, strings.contains(got, line), got)
		}
		if chk, cok := expect_toml_doc(t, res1.bytes, .Toml_1_1); cok {
			defer tape.destroy_document(&chk)
			expect_date_kinds(t, &chk, {{"odt", .Datetime}, {"ldt", .Local_Datetime}, {"ld", .Local_Date}, {"lt", .Local_Time}, {"str", .None}})
		}
	}

	// 2. Non-date string replacement onto a datetime node quotes cleanly; explicit `.Tag` deletion also quotes.
	res2, ok2 := testkit.run_edit(t, toml_ops(.Toml_1_1), src, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("odt")}, edit.val_string("not-a-date"))
		lh, e2 := edit.set_path(ov, {tape.Name("ld")}, edit.val_string("2020-01-03"))
		e3 := edit.del_fact(ov, lh, .Tag)
		testing.expect(t, e1 == nil && e2 == nil && e3 == nil)
	})
	if ok2 {
		defer edit.destroy_commit_result(&res2)
		got := string(res2.bytes)
		testing.expect(t, strings.contains(got, "odt = \"not-a-date\"\n"), got)
		testing.expect(t, strings.contains(got, "ld = \"2020-01-03\"\n"), got)
	}
}

@(test)
toml_edit_comment_fact_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Add and replace head + inline comments on scalars and tables, preserving untouched formatting.
	want1 :=
		"# keep top\n" +
		"a = 1 # keep a\n" +
		"\n" +
		"# server block\n" +
		"[server]\n" +
		"# bind address\n" +
		"host = 'localhost' # ipv4\n" +
		"port = 8080 # listen port\n"
	testkit.expect_edit(t, toml_ops(), "# keep top\na = 1 # keep a\n\n[server]\nhost = 'localhost'\nport = 8080 # old port\n", want1, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		sh := handle_at(t, ov, doc, {tape.Name("server")})
		hh := handle_at(t, ov, doc, {tape.Name("server"), tape.Name("host")})
		ph := handle_at(t, ov, doc, {tape.Name("server"), tape.Name("port")})
		testing.expect_value(t, edit.set_fact(ov, sh, .Comment, {"server block"}), nil)
		testing.expect_value(t, edit.set_fact(ov, hh, .Comment, {"bind address"}), nil)
		testing.expect_value(t, edit.set_fact(ov, hh, .Comment_Inline, {"ipv4"}), nil)
		testing.expect_value(t, edit.set_fact(ov, ph, .Comment_Inline, {"listen port"}), nil)
	})

	// 2. Delete head + inline comments (`del_fact`), keeping surrounding bytes lossless.
	testkit.expect_edit(t, toml_ops(), "# keep top\na = 1 # keep a\n\n# drop me\nb = 2 # drop inline\n", "# keep top\na = 1 # keep a\n\nb = 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		bh := handle_at(t, ov, doc, {tape.Name("b")})
		testing.expect_value(t, edit.del_fact(ov, bh, .Comment), nil)
		testing.expect_value(t, edit.del_fact(ov, bh, .Comment_Inline), nil)
	})
}

@(test)
toml_edit_keeps_integral_floats_float :: proc(t: ^testing.T) {
	testkit.deadline(t)
	res, ok := testkit.run_edit(t, toml_ops(), "f = 1.5\ng = 1.5\ni = 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		// jq normalizes `2.0` and `2.5e3` to integers before the edit value is built.
		_, e1 := edit.set_path(ov, {tape.Name("f")}, edit.val_int(2))
		_, e2 := edit.set_path(ov, {tape.Name("g")}, edit.val_int(2500))
		_, e3 := edit.set_path(ov, {tape.Name("i")}, edit.val_int(2))
		testing.expect(t, e1 == nil && e2 == nil && e3 == nil)
	})
	if ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "f = 2.0\n"), got)
		testing.expect(t, strings.contains(got, "g = 2500.0\n"), got)
		testing.expect(t, strings.contains(got, "i = 2\n"), got)
		if chk, cok := expect_toml_doc(t, res.bytes); cok {
			defer tape.destroy_document(&chk)
			r := tape.Reader{doc = &chk}
			for c in ([?]struct {
				name: string,
				kind: spell.Number_Kind,
			}{{"f", .Float}, {"g", .Float}, {"i", .Int}}) {
				ni, p := tape.member(r, tape.ROOT, c.name)
				testing.expect_value(t, p, tape.Presence.Found)
				num, nok := tape.node_number(&chk, ni)
				testing.expect(t, nok)
				testing.expect_value(t, num.kind, c.kind)
			}
		}
	}
}

// Array-of-tables reorder carries each element's head and inline comments with it when no foot comment is involved.
@(test)
toml_aot_reorder_trivia_audit_guard :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "# first\n[[items]]\nname = \"a\" # ia\nv = 0\n# second\n[[items]]\nname = \"b\" # ib\nv = 1\n# third\n[[items]]\nname = \"c\" # ic\nv = 2\n"
	want := "# third\n[[items]]\nname = \"c\" # ic\nv = 2\n# first\n[[items]]\nname = \"a\" # ia\nv = 0\n# second\n[[items]]\nname = \"b\" # ib\nv = 1\n"
	testkit.expect_edit(t, toml_ops(), src, want, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.reorder(ov, handle_at(t, ov, doc, {tape.Name("items")}), {2, 0, 1}), nil)
	})
}

@(test)
toml_edit_float_coercion_skips_radix_and_large_ints :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "h = 1.5\no = 2.5\nb = 3.5\nbig = 4.5\nneg = 5.5\nsmall = 6.5\n"
	want := "h = 0xff\no = 0o77\nb = 0b101\nbig = 9007199254740993\nneg = -9007199254740993\nsmall = 42.0\n"
	testkit.expect_edit(t, toml_ops(), src, want, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		hh, e1 := edit.set_path(ov, {tape.Name("h")}, edit.val_int(255))
		testing.expect_value(t, e1, nil)
		testing.expect_value(t, edit.set_style(ov, hh, .Hex), nil)

		oh, e2 := edit.set_path(ov, {tape.Name("o")}, edit.val_int(63))
		testing.expect_value(t, e2, nil)
		testing.expect_value(t, edit.set_style(ov, oh, .Octal), nil)

		bh, e3 := edit.set_path(ov, {tape.Name("b")}, edit.val_int(5))
		testing.expect_value(t, e3, nil)
		testing.expect_value(t, edit.set_style(ov, bh, .Binary), nil)

		_, e4 := edit.set_path(ov, {tape.Name("big")}, edit.val_int(i64(1 << 53) + 1))
		testing.expect_value(t, e4, nil)
		_, e5 := edit.set_path(ov, {tape.Name("neg")}, edit.val_int(-i64(1 << 53) - 1))
		testing.expect_value(t, e5, nil)
		_, e6 := edit.set_path(ov, {tape.Name("small")}, edit.val_int(42))
		testing.expect_value(t, e6, nil)
	})
}

@(test)
toml_floating_comments_and_section_fencing :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Multiline inline array preserves blank-line-fenced floating comments across delete, insert, and reorder.
	arr_src := "arr = [\n  # banner\n\n  1,\n\n  # floating\n\n  2\n]\n"
	testkit.expect_edit(t, toml_ops(), arr_src, "arr = [\n  # banner\n\n  # floating\n\n  2\n]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.del_element(ov, handle_at(t, ov, doc, {tape.Name("arr")}), 0), nil)
	})
	testkit.expect_edit(t, toml_ops(), arr_src, "arr = [\n  # banner\n\n  1\n\n  # floating\n]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.del_element(ov, handle_at(t, ov, doc, {tape.Name("arr")}), 1), nil)
	})
	testkit.expect_edit(t, toml_ops(), arr_src, "arr = [\n  # banner\n\n  1,\n\n  # floating\n\n  2,\n  3\n]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, ierr := edit.insert_element(ov, handle_at(t, ov, doc, {tape.Name("arr")}), -1, edit.val_int(3))
		testing.expect_value(t, ierr, nil)
	})
	testkit.expect_edit(t, toml_ops(), arr_src, "arr = [\n  # banner\n\n  2,\n\n  # floating\n\n  1\n]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.reorder(ov, handle_at(t, ov, doc, {tape.Name("arr")}), {1, 0}), nil)
	})
	testkit.expect_edit(t, toml_ops(), "arr = [\n  1, # inline\n\n  # floating\n\n  2\n]\n", "arr = [\n  1, # inline\n\n  # floating\n\n  2,\n  3\n]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, ierr := edit.insert_element(ov, handle_at(t, ov, doc, {tape.Name("arr")}), -1, edit.val_int(3))
		testing.expect_value(t, ierr, nil)
	})

	// 2. TOML 1.1 multiline inline table preserves blank-line-fenced floating comments.
	tbl_src := "t = {\n  a = 1,\n\n  # floating\n\n  b = 2\n}\n"
	testkit.expect_edit(t, toml_ops(.Toml_1_1), tbl_src, "t = {\n  # floating\n\n  b = 2\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.del_member(ov, handle_at(t, ov, doc, {tape.Name("t")}), "a"), nil)
	})
	testkit.expect_edit(t, toml_ops(.Toml_1_1), tbl_src, "t = {\n  a = 1,\n\n  # floating\n\n  b = 2,\n  c = 3\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, ierr := edit.insert_member(ov, handle_at(t, ov, doc, {tape.Name("t")}), -1, "c", edit.val_int(3))
		testing.expect_value(t, ierr, nil)
	})

	// 3. `leaf_line_range` and `scan_toml_sections` blank-line fences preserve floating comments on delete & insert.
	testkit.expect_edit(t, toml_ops(), "a = 1\n\n# floating\n\nb = 2\n", "a = 1\n\n# floating\n\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(t, edit.del_path(ov, {tape.Name("b")}), nil)
	})
	testkit.expect_edit(t, toml_ops(), "# banner\n\n# about a\na = 1\nb = 2\n", "# banner\n\nb = 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(t, edit.del_path(ov, {tape.Name("a")}), nil)
	})
	sec_src := "[a]\nx = 1\n\n# floating\n\n[b]\ny = 2\n"
	testkit.expect_edit(t, toml_ops(), sec_src, "# floating\n\n[b]\ny = 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(t, edit.del_path(ov, {tape.Name("a")}), nil)
	})
	testkit.expect_edit(t, toml_ops(), sec_src, "[a]\nx = 1\nz = 2\n\n# floating\n\n[b]\ny = 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, serr := edit.set_path(ov, {tape.Name("a"), tape.Name("z")}, edit.val_int(2))
		testing.expect_value(t, serr, nil)
	})
	testkit.expect_edit(t, toml_ops(), "[a]\nx = 1\n\n# eof floating\n", "# eof floating\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(t, edit.del_path(ov, {tape.Name("a")}), nil)
	})

	// 4. Multiline string ending with blank line + `# inside` must not be trimmed as a floating comment.
	ml_hash_src := "[a]\ns = \"\"\"\nline1\n\n# inside\n\"\"\"\n\n[b]\ny = 2\n"
	testkit.expect_edit(t, toml_ops(), ml_hash_src, "[a]\ns = \"\"\"\nline1\n\n# inside\n\"\"\"\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(t, edit.del_path(ov, {tape.Name("b")}), nil)
	})
	testkit.expect_edit(t, toml_ops(), ml_hash_src, "[b]\ny = 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(t, edit.del_path(ov, {tape.Name("a")}), nil)
	})

	// G048-F02: replacing scalar with all-object array emits inline `[{x = 1}]`.
	testkit.expect_edit(t, toml_ops(), "a = 1\n", "a = [{x = 1}]\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		ha, _ := edit.new_node(ov, edit.val_int(1))
		e := [1]edit.Object_Entry{{key = "x", value = ha}}
		ho, _ := edit.new_node(ov, edit.val_object(e[:]))
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_array({ho}))
	})
	// G080-F02: deleting `.Comment_Foot` on a header table succeeds.
	testkit.expect_edit(t, toml_ops(), "[a]\nx = 1\n# foot\n", "[a]\nx = 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.del_fact(ov, handle_at(t, ov, doc, {tape.Name("a")}), .Comment_Foot), nil)
	})
	// G080-F05: `.Comment_Inline` on `[[a]]` lands on header line, not after last child.
	testkit.expect_edit(t, toml_ops(), "[[a]]\nx = 1\n", "[[a]] # hi\nx = 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.set_fact(ov, handle_at(t, ov, doc, {tape.Name("a")}), .Comment_Inline, {"hi"}), nil)
	})
	// R1 C5: setting `.Flow` style on a `[tbl]` block table refuses without reflow instead of emitting `[tbl]{...}`.
	testkit.expect_edit_refusal(t, toml_ops(), "[tbl]\na = 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.set_style(ov, handle_at(t, ov, doc, {tape.Name("tbl")}), .Flow), nil)
	}, .Layout_Conflict, .Layout_Reflow_Needed, {reflow = false})
	// R1 C1: `.Base_Ref` onto an existing string keeps its text.
	testkit.expect_edit(t, toml_ops(), "a = \"hi\"\nb = \"bye\"\n", "a = \"bye\"\nb = \"bye\"\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		bn, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, "b")
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_base_ref(bn))
	})
	// R1 C2: child `.Comment_Inline` set on surviving item inside multiline inline `Container_Delta` is preserved.
	testkit.expect_edit(t, toml_ops(), "arr = [\n  1,\n  2,\n]\n", "arr = [\n  1, # one\n  2,\n  3\n]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ha := handle_at(t, ov, doc, {tape.Name("arr")})
		h0 := handle_at(t, ov, doc, {tape.Name("arr"), tape.Index(0)})
		testing.expect_value(t, edit.set_fact(ov, h0, .Comment_Inline, {"one"}), nil)
		_, _ = edit.insert_element(ov, ha, -1, edit.val_int(3))
	})
	// R1 C7: `.Comment_Foot` on inserted node refuses `.Fact_No_Place`.
	testkit.expect_edit_refusal(t, toml_ops(), "a = 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		hn, _ := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
		_ = edit.set_fact(ov, hn, .Comment_Foot, {"f"})
	}, .Format_Impossible, .Fact_No_Place)
	// B136 C2: AoT reorder preserves newline when EOF element lacks trailing `\n`.
	testkit.expect_edit(t, toml_ops(.Toml_1_0), "[[items]]\na = 1\n\n[[items]]\nb = 2", "[[items]]\nb = 2\n[[items]]\na = 1\n\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.reorder(ov, handle_at(t, ov, doc, {tape.Name("items")}), {1, 0}), nil)
	})
	// B136 C7/G080-F01: deleting `a[1]` across intervening `[b]` also deletes `[a.c]`.
	testkit.expect_edit(t, toml_ops(.Toml_1_0), "[[a]]\nx = 1\n[[a]]\nx = 2\n[b]\ny = 2\n[a.c]\nz = 3\n", "[[a]]\nx = 1\n[b]\ny = 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.del_element(ov, handle_at(t, ov, doc, {tape.Name("a")}), 1), nil)
	})
	// B136 C8: emptying `[[parent.a]]` with `.parent.k = 1` leaves no leading `\n`.
	testkit.expect_edit(t, toml_ops(.Toml_1_0), "[[parent.a]]\nx = 1\n", "[parent]\nk = 1\na = []\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		hp := handle_at(t, ov, doc, {tape.Name("parent")})
		_, _ = edit.set_member(ov, hp, "k", edit.val_int(1))
		_, _ = edit.set_member(ov, hp, "a", edit.val_array(nil))
	})
	// B136 C9/G049-F01: deleting all members of implicit table with trailing blank line emits `[a]`.
	testkit.expect_edit(t, toml_ops(.Toml_1_0), "[a.b]\nx = 1\n\n", "[a]\n\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.del_member(ov, handle_at(t, ov, doc, {tape.Name("a")}), "b"), nil)
	})
	// B136 C10/G049-F02: rename parent table + delete descendant section in one commit.
	testkit.expect_edit(t, toml_ops(.Toml_1_0), "[a]\nx = 1\n[a.b]\ny = 2\n", "[z]\nx = 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		hr := handle_at(t, ov, doc, {})
		testing.expect_value(t, edit.rename_member(ov, hr, "a", "z"), nil)
		testing.expect_value(t, edit.del_member(ov, handle_at(t, ov, doc, {tape.Name("a")}), "b"), nil)
	})
	// B136 C11/G050-F01: table reorder across blank-line-fenced floating comment refuses without reflow.
	testkit.expect_edit_refusal(t, toml_ops(.Toml_1_0), "a = 1\n\n# float\n\nb = 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.reorder(ov, handle_at(t, ov, doc, {}), {1, 0}), nil)
	}, .Layout_Conflict, .Layout_Reflow_Needed, {reflow = false})
	// B136 C12/G080-F06: nested AoT replaced with non-table array refuses with reflow hint when false.
	testkit.expect_edit_refusal(t, toml_ops(.Toml_1_0), "[[a.b]]\nx = 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		hb := handle_at(t, ov, doc, {tape.Name("a"), tape.Name("b")})
		_, _ = edit.insert_element(ov, hb, -1, edit.val_int(7))
	}, .Layout_Conflict, .Layout_Reflow_Needed, {reflow = false})
}

@(test)
toml_edit_sibling_style_and_narrow_reflow :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Task 1: Inserting into a literal-quoted `'...'` table/array inherits single quotes.
	testkit.expect_edit(t, toml_ops(.Toml_1_0), "a = 'one'\nb = 'two'\n", "a = 'one'\nb = 'two'\nc = 'three'\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		_, err := edit.insert_member(ov, rh, -1, "c", edit.val_string("three"))
		testing.expect_value(t, err, nil)
	})
	testkit.expect_edit(t, toml_ops(.Toml_1_0), "arr = ['a', 'b']\n", "arr = ['a', 'b', 'c']\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ha := handle_at(t, ov, doc, {tape.Name("arr")})
		_, err := edit.insert_element(ov, ha, -1, edit.val_string("c"))
		testing.expect_value(t, err, nil)
	})

	// Task 3a: Dotted table edit inside inline table with `reflow = true` reflows only that inline table.
	in_src := "# keep header\nother = 1\nt = { a.x = 1, b = 2 }\ntail = 9\n"
	if res, ok := testkit.run_edit(t, toml_ops(.Toml_1_0), in_src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ha := handle_at(t, ov, doc, {tape.Name("t"), tape.Name("a")})
		_, err := edit.set_member(ov, ha, "y", edit.val_int(2))
		testing.expect_value(t, err, nil)
	}, {reflow = true}); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.has_prefix(got, "# keep header\nother = 1\nt = {"))
		testing.expect(t, strings.has_suffix(got, "}\ntail = 9\n"))
		if chk, cok := expect_toml_doc(t, res.bytes); cok {
			defer tape.destroy_document(&chk)
			expect_path_span(t, &chk, {tape.Name("t"), tape.Name("a"), tape.Name("x")}, "1")
			expect_path_span(t, &chk, {tape.Name("t"), tape.Name("a"), tape.Name("y")}, "2")
		}
	}

	// Task 3b: Replacing `[tbl]` or changing `[tbl]` -> `.Flow` with `reflow = true` leaves `[other]` byte-exact.
	sec_src := "[tbl]\nx = 1\n\n[other]\nkeep   =   99 # exact\n"
	if res, ok := testkit.run_edit(t, toml_ops(.Toml_1_0), sec_src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ht := handle_at(t, ov, doc, {tape.Name("tbl")})
		testing.expect_value(t, edit.set_style(ov, ht, .Flow), nil)
	}, {reflow = true}); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "keep   =   99 # exact"), got)
		if chk, cok := expect_toml_doc(t, res.bytes); cok {
			defer tape.destroy_document(&chk)
			expect_path_span(t, &chk, {tape.Name("tbl"), tape.Name("x")}, "1")
			expect_path_span(t, &chk, {tape.Name("other"), tape.Name("keep")}, "99")
		}
	}

	// Task 3c: Foreign-section table & AoT reorders under `reflow = true` preserve `[other]` byte-for-byte.
	if res, ok := testkit.run_edit(t, toml_ops(.Toml_1_0), "a.y = 1\n[other]\nz   =   9 # keep\n[a.b]\nx = 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ha := handle_at(t, ov, doc, {tape.Name("a")})
		_, _ = edit.set_member(ov, ha, "k", edit.val_int(2))
		testing.expect_value(t, edit.reorder(ov, ha, {2, 1, 0}), nil)
	}, {reflow = true}); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "[other]\nz   =   9 # keep\n"), got)
		if chk, cok := expect_toml_doc(t, res.bytes); cok {
			defer tape.destroy_document(&chk)
			expect_path_span(t, &chk, {tape.Name("a"), tape.Name("k")}, "2")
			expect_path_span(t, &chk, {tape.Name("other"), tape.Name("z")}, "9")
		}
	}
	if res, ok := testkit.run_edit(t, toml_ops(.Toml_1_0), "[[items]]\nx = 1\n[other]\nz   =   9 # keep\n[[items]]\nx = 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.reorder(ov, handle_at(t, ov, doc, {tape.Name("items")}), {1, 0}), nil)
	}, {reflow = true}); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "[other]\nz   =   9 # keep\n"), got)
		testing.expect_value(t, got, "[[items]]\nx = 2\n[other]\nz   =   9 # keep\n[[items]]\nx = 1\n")
	}
}
