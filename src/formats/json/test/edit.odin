package json_tests

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(test)
json_edit_preserves_untargeted_bytes_and_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string("{\n  // lead a\n  \"a\": 1, // trail a\n  \"b\":   2,\n  \"c\": [ 10,  20 ],\n}\n")
	doc, err := json.build(src, .Jsonc, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: json.Overlay
	testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
	defer json.edit_destroy(&ov)

	// Edit only `"a"` and append `"d"`: `"b"` spacing (`"b":   2`), `"c"` spacing (`[ 10,  20 ]`), comments, trailing comma stay byte-exact!
	_, e1 := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(42))
	testing.expect(t, e1 == nil)
	_, e2 := edit.set_path(&ov, {tape.Name("d")}, edit.val_string("hi"))
	testing.expect(t, e2 == nil)

	res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
	testing.expect(t, cerr == nil)
	defer edit.destroy_commit_result(&res)

	got := string(res.bytes)
	testing.expect(t, strings.contains(got, "// lead a"))
	testing.expect(t, strings.contains(got, "\"a\": 42, // trail a"))
	testing.expect(t, strings.contains(got, "\"b\":   2,"))
	testing.expect(t, strings.contains(got, "\"c\": [ 10,  20 ],"))
	testing.expect(t, strings.contains(got, "\"d\": \"hi\""))
}

@(test)
json_edit_comment_facts_and_drop_on_strict_json :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string("{\n  \"a\": 1,\n  \"b\": 2\n}\n")
	doc, err := json.build(src, .Json, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: json.Overlay
	testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
	defer json.edit_destroy(&ov)

	// Facts belong to the document/overlay, even on a plain JSON base!
	a_node, p := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
	testing.expect_value(t, p, tape.Presence.Found)
	ha, herr := edit.handle_for_base(&ov, a_node)
	testing.expect(t, herr == nil)
	testing.expect(t, edit.set_fact(&ov, ha, .Comment, {"added comment"}) == nil)
	testing.expect(t, edit.set_fact(&ov, ha, .Comment_Inline, {"inline note"}) == nil)

	// Committing to `.Jsonc` emits BOTH comments cleanly!
	res_c, err_c := json.commit(&ov, .Jsonc, {}, alloc)
	testing.expect(t, err_c == nil)
	defer edit.destroy_commit_result(&res_c)
	testing.expect(t, strings.contains(string(res_c.bytes), "// added comment"))
	testing.expect(t, strings.contains(string(res_c.bytes), "// inline note"))
	testing.expect_value(t, res_c.dropped, tape.Facts{})

	// Committing the same overlay to strict `.Json` drops comments cleanly and reports `dropped`!
	res_j, err_j := json.commit(&ov, .Json, {}, alloc)
	testing.expect(t, err_j == nil)
	defer edit.destroy_commit_result(&res_j)
	testing.expect(t, !strings.contains(string(res_j.bytes), "//"))
	testing.expect(t, .Comment in res_j.dropped)
	testing.expect(t, .Comment_Inline in res_j.dropped)
}

@(test)
json_edit_group2_flow_comments_reorder_and_json5_style :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Group 2: multi-item flow line with comments attached to the preceding item reorders cleanly!
	{
		src := transmute([]u8)string(`[1, /* first */ 2, /* second */ 3]`)
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)

		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.reorder(&ov, root_h, {2, 0, 1}) == nil)

		res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "/* first */"))
		testing.expect(t, strings.contains(got, "/* second */"))
		// Verify semantic order is [3, 1, 2]!
		check_doc, berr := json.build(res.bytes, .Jsonc, {}, alloc)
		testing.expect(t, berr == nil)
		defer tape.destroy_document(&check_doc)
		n0, _ := tape.element(tape.Reader{doc = &check_doc}, tape.ROOT, 0)
		n1, _ := tape.element(tape.Reader{doc = &check_doc}, tape.ROOT, 1)
		n2, _ := tape.element(tape.Reader{doc = &check_doc}, tape.ROOT, 2)
		testing.expect_value(t, string(tape.span_bytes(&check_doc, check_doc.nodes[n0].lo, check_doc.nodes[n0].n)), "3")
		testing.expect_value(t, string(tape.span_bytes(&check_doc, check_doc.nodes[n1].lo, check_doc.nodes[n1].n)), "1")
		testing.expect_value(t, string(tape.span_bytes(&check_doc, check_doc.nodes[n2].lo, check_doc.nodes[n2].n)), "2")
	}

	// JSON5 style inheritance (unquoted keys + single quotes) and Group 1 refusal (NaN in strict JSON).
	{
		src := transmute([]u8)string(`{a: 'hello', b: 2}`)
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("c")}, edit.val_int(3))

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{a: 'hello', b: 2, c: 3}`)
	}

	// Group 1 refusal: NaN in strict JSON stays refused even under `reflow = true`!
	{
		src := transmute([]u8)string(`{"x": 1}`)
		doc, err := json.build(src, .Json, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		nan_bits := u64(0x7FF8_0000_0000_0000)
		_, _ = edit.set_path(&ov, {tape.Name("x")}, edit.val_float(transmute(f64)nan_bits))

		_, cerr := json.commit(&ov, .Json, {reflow = true}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref)
		testing.expect_value(t, ref.kind, edit.Refusal_Kind.Unspellable_Value)
		testing.expect_value(t, ref.group, edit.Refusal_Group.Format_Impossible)
	}
}

@(test)
json_edit_dup_keys_multi_insert_comments_and_target_override :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Structural delta on object containing duplicate keys triggers reflow cleanly (no panic!).
	{
		src := transmute([]u8)string(`{"a": 1, "a": 2, "b": 3}`)
		doc, err := json.build(src, .Json, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.del_member(&ov, root_h, "b") == nil)

		res, cerr := json.commit(&ov, .Json, {reflow = true}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{"a":2}`)
	}

	// 2. Multi-insert on empty-after-delete, `/* block */` comment before `,` preserved without dangling comma!
	{
		src := transmute([]u8)string(`[1 /* keep */, 2]`)
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.del_element(&ov, root_h, 0) == nil)

		res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "/* keep */"))
		testing.expect(t, !strings.contains(string(res.bytes), ","))
	}
	{
		src := transmute([]u8)string(`[1]`)
		doc, err := json.build(src, .Json, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.del_element(&ov, root_h, 0) == nil)
		_, _ = edit.insert_element(&ov, root_h, -1, edit.val_int(10))
		_, _ = edit.insert_element(&ov, root_h, -1, edit.val_int(20))

		res, cerr := json.commit(&ov, .Json, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `[10, 20]`)
	}

	// 3. `.Bytes` base64 spelling + `.Raw` validation refuses malformed `.Raw` even on local single-node replace!
	{
		src := transmute([]u8)string(`{"b": 1, "r": 2}`)
		doc, err := json.build(src, .Json, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		raw_bytes := [3]u8{'f', 'o', 'o'}
		_, _ = edit.set_path(&ov, {tape.Name("b")}, edit.val_bytes(raw_bytes[:]))

		res, cerr := json.commit(&ov, .Json, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{"b": "Zm9v", "r": 2}`)

		// Malformed `.Raw` must be caught by full-document validation!
		_, _ = edit.set_path(&ov, {tape.Name("r")}, edit.val_raw("1, 2"))
		_, bad_err := json.commit(&ov, .Json, {}, alloc)
		testing.expect(t, bad_err != nil)
	}

	// 4. Explicit `.Json` target overrides `.Jsonc` base format and strips comments!
	{
		src := transmute([]u8)string("{\n  // drop me\n  \"a\": 1\n}\n")
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_int(2))

		res, cerr := json.commit(&ov, .Json, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, !strings.contains(string(res.bytes), "drop me"))
		testing.expect(t, .Comment in res.dropped)
	}
}

@(test)
json_edit_foot_comment_replace_dup_reflow_and_splice_doc :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. JSONC container replace (`val_object` and `val_raw`) + `.Comment_Foot` emits valid non-overlapping JSONC.
	{
		src := transmute([]u8)string("{\n  \"a\": {\n    \"old\": 1\n    // old foot\n  }\n}\n")
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		vy, _ := edit.new_node(&ov, edit.val_int(2))
		ents := [1]edit.Object_Entry{{key = "y", value = vy}}
		ha, _ := edit.set_path(&ov, {tape.Name("a")}, edit.val_object(ents[:]))
		testing.expect(t, edit.set_fact(&ov, ha, .Comment_Foot, {"new foot"}, padded = true) == nil)

		spliced, res, cerr := json.commit_document(&ov, .Jsonc, {}, alloc)
		testing.expectf(t, cerr == nil, "val_object + Comment_Foot failed: %v", cerr)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "\"y\": 2"))
		testing.expect(t, strings.contains(got, "// new foot"))
		testing.expect(t, !strings.contains(got, "// old foot"))

		// Also with `.Raw` replacement + `.Comment_Foot`.
		ov2: json.Overlay
		testing.expect(t, json.edit_init(&ov2, &doc, alloc) == nil)
		defer json.edit_destroy(&ov2)
		ha2, _ := edit.set_path(&ov2, {tape.Name("a")}, edit.val_raw("{\n    \"z\": 3\n  }"))
		testing.expect(t, edit.set_fact(&ov2, ha2, .Comment_Foot, {"raw foot"}, padded = true) == nil)
		res2, cerr2 := json.commit(&ov2, .Jsonc, {}, alloc)
		testing.expectf(t, cerr2 == nil, "val_raw + Comment_Foot failed: %v", cerr2)
		defer edit.destroy_commit_result(&res2)
		testing.expect(t, strings.contains(string(res2.bytes), "// raw foot"))
		chk, ck_err := json.build(res2.bytes, .Jsonc, {}, alloc)
		testing.expect(t, ck_err == nil)
		tape.destroy_document(&chk)
	}

	// 2. JSONC duplicate-key reflow + `.Comment_Foot` does NOT produce overlapping splices.
	{
		src := transmute([]u8)string("{\n  \"x\": 1,\n  \"x\": 2\n  // old foot\n}\n")
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("x")}, edit.val_int(99))
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.set_fact(&ov, root_h, .Comment_Foot, {"new foot"}, padded = true) == nil)

		res, cerr := json.commit(&ov, .Jsonc, {reflow = true}, alloc)
		testing.expectf(t, cerr == nil, "dup-key + Comment_Foot reflow failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "\"x\": 99"))
		testing.expect(t, strings.contains(got, "// new foot"))
		testing.expect(t, len(res.rewritten) > 0)
		chk, ck_err := json.build(res.bytes, .Jsonc, {}, alloc)
		testing.expect(t, ck_err == nil)
		tape.destroy_document(&chk)
	}

	// 3. Multi-splice incremental `commit_document` (zero leak, non-fallback incremental splice parity).
	{
		src := transmute([]u8)string(`{"a": 1, "b": "hi", "c": [1, 2]}`)
		doc, err := json.build(src, .Json, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_int(100))
		_, _ = edit.set_path(&ov, {tape.Name("b")}, edit.val_string("world"))

		spliced, res, cerr := json.commit_document(&ov, .Json, {}, alloc)
		testing.expect(t, cerr == nil)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		fresh, ferr := json.build(res.bytes, .Json, {}, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
		testing.expect_value(t, string(res.bytes), `{"a": 100, "b": "world", "c": [1, 2]}`)
	}

	// 4. JSONC reorder fallback to `emit_json_reflow` must not duplicate head/inline `.Comment` splices.
	{
		src := transmute([]u8)string("{\n  // old head\n  \"a\": {} // old inline\n}\n")
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		an, ap := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		testing.expect_value(t, ap, tape.Presence.Found)
		ha, herr := edit.handle_for_base(&ov, an)
		testing.expect(t, herr == nil)
		testing.expect(t, edit.set_fact(&ov, ha, .Comment, {"new head"}, padded = true) == nil)
		testing.expect(t, edit.set_fact(&ov, ha, .Comment_Inline, {"new inline"}, padded = true) == nil)
		testing.expect(t, edit.set_fact(&ov, ha, .Comment_Foot, {"foot note"}, padded = true) == nil)
		_, _ = edit.set_member(&ov, ha, "x", edit.val_int(1))
		_, _ = edit.set_member(&ov, ha, "y", edit.val_int(2))
		testing.expect(t, edit.reorder(&ov, ha, {1, 0}) == nil)

		res, cerr := json.commit(&ov, .Jsonc, {reflow = true}, alloc)
		testing.expectf(t, cerr == nil, "reorder reflow with comments failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect_value(t, strings.count(got, "// new head"), 1)
		testing.expect_value(t, strings.count(got, "// new inline"), 1)
		testing.expect_value(t, strings.count(got, "// foot note"), 1)
		testing.expect(t, strings.contains(got, "\"y\":2"))
		testing.expect(t, strings.contains(got, "\"x\":1"))
		chk, ck_err := json.build(res.bytes, .Jsonc, {}, alloc)
		testing.expect(t, ck_err == nil)
		defer tape.destroy_document(&chk)
		ca, pa := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "a")
		testing.expect_value(t, pa, tape.Presence.Found)
		c, cp, cerr2 := tape.children(tape.Reader{doc = &chk}, ca, alloc)
		testing.expect(t, cerr2 == nil && cp == .Found)
		defer tape.destroy_children(&c)
		k0, v0, p0 := tape.next_child(tape.Reader{doc = &chk}, &c)
		k1, v1, p1 := tape.next_child(tape.Reader{doc = &chk}, &c)
		testing.expect(t, p0 == .Found && p1 == .Found)
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[k0].lo, chk.nodes[k0].n)), "y")
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[v0].lo, chk.nodes[v0].n)), "2")
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[k1].lo, chk.nodes[k1].n)), "x")
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[v1].lo, chk.nodes[v1].n)), "1")
	}
}

@(test)
json_edit_regressions_trailing_comma_strip_inline_tail_and_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. JSON5 trailing-comma tail delete must drop deleted items' commas without leaving `,,`.
	{
		src := transmute([]u8)string(`{a: 1, b: 2, c: 3,}`)
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.del_member(&ov, root_h, "c") == nil)

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expectf(t, cerr == nil, "json5 trailing comma single delete failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{a: 1, b: 2,}`)
		chk, ck_err := json.build(res.bytes, .Json5, {}, alloc)
		testing.expect(t, ck_err == nil)
		tape.destroy_document(&chk)

		// Deleting both tail items `b` and `c` must also produce valid JSON5.
		testing.expect(t, edit.del_member(&ov, root_h, "b") == nil)
		res2, cerr2 := json.commit(&ov, .Json5, {}, alloc)
		testing.expectf(t, cerr2 == nil, "json5 trailing comma double delete failed: %v", cerr2)
		defer edit.destroy_commit_result(&res2)
		testing.expect_value(t, string(res2.bytes), `{a: 1,}`)
		chk2, ck_err2 := json.build(res2.bytes, .Json5, {}, alloc)
		testing.expect(t, ck_err2 == nil)
		tape.destroy_document(&chk2)
	}

	// 2. Cross-spec comment strip (`.Jsonc` -> `.Json`) alongside container replace and delete.
	{
		src := transmute([]u8)string(`{"a": {/* c */ "x": 1}, "b": 2}`)
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		// Replace container enclosing comment as strict JSON.
		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(42))
		testing.expect(t, e1 == nil)
		res, cerr := json.commit(&ov, .Json, {}, alloc)
		testing.expectf(t, cerr == nil, "comment-strip + container replace failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{"a": 42, "b": 2}`)
		testing.expect(t, .Comment in res.dropped)

		// Delete container enclosing comment as strict JSON.
		ov2: json.Overlay
		testing.expect(t, json.edit_init(&ov2, &doc, alloc) == nil)
		defer json.edit_destroy(&ov2)
		root_h, _ := edit.ensure_root(&ov2)
		testing.expect(t, edit.del_member(&ov2, root_h, "a") == nil)
		res2, cerr2 := json.commit(&ov2, .Json, {}, alloc)
		testing.expectf(t, cerr2 == nil, "comment-strip + container delete failed: %v", cerr2)
		defer edit.destroy_commit_result(&res2)
		testing.expect_value(t, string(res2.bytes), `{"b": 2}`)
		testing.expect(t, .Comment in res2.dropped)
	}
	{
		// Comment sharing boundary whitespace with deleted sibling in single-line JSONC -> JSON.
		src := transmute([]u8)string(`{"a": 1, /* c */ "b": 2}`)
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.del_member(&ov, root_h, "a") == nil)
		res, cerr := json.commit(&ov, .Json, {}, alloc)
		testing.expectf(t, cerr == nil, "comment-strip + boundary whitespace delete failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, !strings.contains(string(res.bytes), "/*"))
		chk, ck_err := json.build(res.bytes, .Json, {}, alloc)
		testing.expect(t, ck_err == nil)
		tape.destroy_document(&chk)
	}

	// 3. `.Comment_Inline` before sibling/closing brace uses `/* ... */` (not `//`), and multi-value emits all values.
	{
		src := transmute([]u8)string(`{"a": 1, "b": 2}`)
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		bn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "b")
		ha, _ := edit.handle_for_base(&ov, an)
		hb, _ := edit.handle_for_base(&ov, bn)
		testing.expect(t, edit.set_fact(&ov, ha, .Comment_Inline, {"note a"}) == nil)
		testing.expect(t, edit.set_fact(&ov, hb, .Comment_Inline, {"note b"}) == nil)

		res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
		testing.expectf(t, cerr == nil, "single-line Comment_Inline failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "/* note a */"))
		testing.expect(t, strings.contains(got, "/* note b */"))
		testing.expect(t, !strings.contains(got, "//"))
		chk, ck_err := json.build(res.bytes, .Jsonc, {}, alloc)
		testing.expect(t, ck_err == nil)
		tape.destroy_document(&chk)
	}
	{
		src := transmute([]u8)string("{\n  \"a\": 1,\n  \"b\": 2\n}\n")
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(&ov, an)
		testing.expect(t, edit.set_fact(&ov, ha, .Comment_Inline, {"first", "second"}) == nil)

		res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
		testing.expectf(t, cerr == nil, "multi-value Comment_Inline failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "/* first */"))
		testing.expect(t, strings.contains(got, "// second"))
		chk, ck_err := json.build(res.bytes, .Jsonc, {}, alloc)
		testing.expect(t, ck_err == nil)
		tape.destroy_document(&chk)
	}

	// 4. Multiline tail insert when closing `}` shares the last item's line stays strictly before `}`.
	{
		src := transmute([]u8)string("{\n  a: 1, }")
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect(t, e1 == nil)

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expectf(t, cerr == nil, "multiline tail insert before inline brace failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		chk, ck_err := json.build(res.bytes, .Json5, {}, alloc)
		testing.expect(t, ck_err == nil)
		defer tape.destroy_document(&chk)
		bn, bp := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "b")
		testing.expect_value(t, bp, tape.Presence.Found)
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[bn].lo, chk.nodes[bn].n)), "2")
	}

	// 5. Block comments containing `*/` refuse with `.Fact_No_Place`, and JSON5 U+2028/U+2029 line comments switch to `/* */`.
	{
		src := transmute([]u8)string(`{"a": 1, "b": 2}`)
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(&ov, an)
		testing.expect(t, edit.set_fact(&ov, ha, .Comment_Inline, {"bad */ inject"}) == nil)

		_, cerr := json.commit(&ov, .Json5, {}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref)
		testing.expect_value(t, ref.kind, edit.Refusal_Kind.Fact_No_Place)

		// JSON5 line comment with U+2028 falls back to block comment cleanly.
		src2 := transmute([]u8)string("{\n  a: 1\n}\n")
		doc2, err2 := json.build(src2, .Json5, {}, alloc)
		testing.expect(t, err2 == nil)
		defer tape.destroy_document(&doc2)

		ov2: json.Overlay
		testing.expect(t, json.edit_init(&ov2, &doc2, alloc) == nil)
		defer json.edit_destroy(&ov2)
		an2, _ := tape.member(tape.Reader{doc = &doc2}, tape.ROOT, "a")
		ha2, _ := edit.handle_for_base(&ov2, an2)
		testing.expect(t, edit.set_fact(&ov2, ha2, .Comment, {"line1\u2028line2"}) == nil)

		res2, cerr2 := json.commit(&ov2, .Json5, {}, alloc)
		testing.expectf(t, cerr2 == nil, "json5 U+2028 comment failed: %v", cerr2)
		defer edit.destroy_commit_result(&res2)
		testing.expect(t, strings.contains(string(res2.bytes), "/* line1\u2028line2 */"))
		chk2, ck_err2 := json.build(res2.bytes, .Json5, {}, alloc)
		testing.expect(t, ck_err2 == nil)
		tape.destroy_document(&chk2)
	}

	// 6. >16-member object ignores edited `.Key` handles in `push_edited_base_children` fast branch.
	{
		src := transmute([]u8)string(`{"k0":0,"k1":1,"k2":2,"k3":3,"k4":4,"k5":5,"k6":6,"k7":7,"k8":8,"k9":9,"k10":10,"k11":11,"k12":12,"k13":13,"k14":14,"k15":15,"k16":16,"k17":17,"k18":18,"k19":19}`)
		doc, err := json.build(src, .Json, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)

		// Force structural path by adding a fact on root, then replace a `.Key` node directly plus value `k18`.
		k0_val, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "k0")
		k0_key := k0_val - 1
		testing.expect_value(t, doc.nodes[k0_key].role, tape.Role.Key)
		kh, kh_err := edit.handle_for_base(&ov, k0_key)
		testing.expect(t, kh_err == nil)
		testing.expect(t, edit.set(&ov, kh, edit.val_int(999)) == nil)
		_, e1 := edit.set_path(&ov, {tape.Name("k18")}, edit.val_int(180))
		testing.expect(t, e1 == nil)
		ov.has_structural = true

		res, cerr := json.commit(&ov, .Json, {}, alloc)
		testing.expectf(t, cerr == nil, ">16-member object edit failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), `"k0":0`))
		testing.expect(t, strings.contains(string(res.bytes), `"k18":180`))
		chk, ck_err := json.build(res.bytes, .Json, {}, alloc)
		testing.expect(t, ck_err == nil)
		tape.destroy_document(&chk)
	}

	// 7. Pre-comma block comment preserved on reorder, empty-container comments preserved on insert, and `.Style` on `.Container_Delta` does not overlap.
	{
		src := transmute([]u8)string(`[1 /* pre-comma */, 2]`)
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.reorder(&ov, root_h, {1, 0}) == nil)

		res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
		testing.expectf(t, cerr == nil, "pre-comma block comment reorder failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `[2, 1 /* pre-comma */]`)
	}
	{
		src := transmute([]u8)string("{\n  // keep\n}\n")
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(1))
		testing.expect(t, e1 == nil)

		res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
		testing.expectf(t, cerr == nil, "empty container with comment insert failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "// keep"))
		testing.expect(t, strings.contains(got, `"a": 1`))
		chk, ck_err := json.build(res.bytes, .Jsonc, {}, alloc)
		testing.expect(t, ck_err == nil)
		tape.destroy_document(&chk)
	}
	{
		src := transmute([]u8)string(`{"a": {"x": 1}}`)
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(&ov, an)
		testing.expect(t, edit.set_style(&ov, ha, .Single) == nil)
		_, e1 := edit.set_member(&ov, ha, "y", edit.val_int(2))
		testing.expect(t, e1 == nil)

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expectf(t, cerr == nil, ".Style on .Container_Delta failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), `"y": 2`))
		chk, ck_err := json.build(res.bytes, .Json5, {}, alloc)
		testing.expect(t, ck_err == nil)
		tape.destroy_document(&chk)
	}

	// 8. Single-line empty container with block comment preserves comment on insert; OOM returns error without panic.
	{
		src := transmute([]u8)string(`{/* keep */}`)
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(1))
		testing.expect(t, e1 == nil)

		res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
		testing.expectf(t, cerr == nil, "single-line empty container with comment insert failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{"a": 1 /* keep */}`)

		_, oom_err := json.commit(&ov, .Jsonc, {}, runtime.nil_allocator())
		testing.expect(t, oom_err != nil)
	}
}


@(test)
json_edit_spec_and_target_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string(`{"a": 1}`)
	doc, err := json.build(src, .Json, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: json.Overlay
	testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
	defer json.edit_destroy(&ov)
	_, e1 := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(2))
	testing.expect(t, e1 == nil)

	// Out-of-range spec returns Bad_Option{"spec"} without panicking.
	bad_spec := json.Spec(99)
	_, serr := json.commit(&ov, bad_spec, {}, alloc)
	testing.expect_value(t, serr, json.Edit_Error(tape.Bad_Option{"spec"}))
	_, _, sderr := json.commit_document(&ov, bad_spec, {}, alloc)
	testing.expect_value(t, sderr, json.Edit_Error(tape.Bad_Option{"spec"}))

	// Non-JSON opts.target returns Bad_Option{"target"}.
	foreign_fmt := tape.Format{name = "other", id = 200}
	_, terr := json.commit(&ov, nil, {target = &foreign_fmt}, alloc)
	testing.expect_value(t, terr, json.Edit_Error(tape.Bad_Option{"target"}))
	_, _, tderr := json.commit_document(&ov, nil, {target = &foreign_fmt}, alloc)
	testing.expect_value(t, tderr, json.Edit_Error(tape.Bad_Option{"target"}))
	_, terr2 := json.commit(&ov, .Json, {target = &foreign_fmt}, alloc)
	testing.expect_value(t, terr2, json.Edit_Error(tape.Bad_Option{"target"}))
}

@(test)
json_edit_forwards_budget_depth_above_default :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Build a document deeper than tape.DEFAULT_DEPTH.
	DEPTH :: tape.DEFAULT_DEPTH + 64
	b := strings.builder_make(0, DEPTH * 2 + 16, alloc)
	defer strings.builder_destroy(&b)
	for _ in 0 ..< DEPTH - 1 {
		strings.write_byte(&b, '[')
	}
	strings.write_string(&b, `{"x":1}`)
	for _ in 0 ..< DEPTH - 1 {
		strings.write_byte(&b, ']')
	}
	src := transmute([]u8)strings.to_string(b)

	budget := tape.Budget{depth = DEPTH + 256}
	doc, berr := json.build(src, .Json, {budget = budget}, alloc)
	testing.expectf(t, berr == nil, "deep build failed: %v", berr)
	defer tape.destroy_document(&doc)

	// Locate innermost object node directly and edit both scalar (fast + incremental) and container delta (full validate + full rebuild).
	inner_obj := tape.Node_Index(DEPTH - 1)
	testing.expect_value(t, doc.nodes[inner_obj].kind, tape.Kind.Object)

	// 1. Scalar edit -> fast path + incremental splice_document.
	{
		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		xn, xp := tape.member(tape.Reader{doc = &doc}, inner_obj, "x")
		testing.expect_value(t, xp, tape.Presence.Found)
		xh, xerr := edit.handle_for_base(&ov, xn)
		testing.expect(t, xerr == nil)
		testing.expect(t, edit.set(&ov, xh, edit.val_int(42)) == nil)

		sdoc, res, cerr := json.commit_document(&ov, .Json, {budget = budget}, alloc)
		testing.expectf(t, cerr == nil, "deep scalar commit_document failed: %v", cerr)
		defer tape.destroy_document(&sdoc)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), `"x":42`))
	}

	// 2. Structural insert -> full validate + full rebuild callback must forward opts.budget.
	{
		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		oh, oerr := edit.handle_for_base(&ov, inner_obj)
		testing.expect(t, oerr == nil)
		_, merr := edit.set_member(&ov, oh, "y", edit.val_int(99))
		testing.expect(t, merr == nil)

		sdoc, res, cerr := json.commit_document(&ov, .Json, {budget = budget}, alloc)
		testing.expectf(t, cerr == nil, "deep structural commit_document failed: %v", cerr)
		defer tape.destroy_document(&sdoc)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), `"y":99`))

		// Default budget (tape.DEFAULT_DEPTH) still rejects this deep document.
		_, _, small_err := json.commit_document(&ov, .Json, {}, alloc)
		exc, is_exc := small_err.(tape.Exceeded)
		testing.expect(t, is_exc && exc.kind == .Depth)
	}
}

@(test)
json_edit_json5_line_comment_u2028_u2029_terminator :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// U+2028 terminates `//` comment before the comma in JSON5: deleting `a` must find and drop the comma after U+2028.
	{
		src := transmute([]u8)string("{a: 1 // ls\u2028, b: 2}")
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expectf(t, err == nil, "build U+2028 json5 failed: %v", err)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.del_member(&ov, root_h, "a") == nil)

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expectf(t, cerr == nil, "delete across // + U+2028 failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		chk, ck_err := json.build(res.bytes, .Json5, {}, alloc)
		testing.expectf(t, ck_err == nil, "invalid json5 after delete: %q (%v)", string(res.bytes), ck_err)
		defer tape.destroy_document(&chk)
		_, ap := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "a")
		bn, bp := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "b")
		testing.expect_value(t, ap, tape.Presence.Missing)
		testing.expect_value(t, bp, tape.Presence.Found)
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[bn].lo, chk.nodes[bn].n)), "2")
	}

	// U+2029 terminates `//` comment before trailing comma: inserting `c` must detect the existing comma after U+2029.
	{
		src := transmute([]u8)string("{a: 1 // ps\u2029,}")
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expectf(t, err == nil, "build U+2029 json5 failed: %v", err)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("c")}, edit.val_int(3))
		testing.expect(t, e1 == nil)

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expectf(t, cerr == nil, "insert across // + U+2029 failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		chk, ck_err := json.build(res.bytes, .Json5, {}, alloc)
		testing.expectf(t, ck_err == nil, "invalid json5 after insert: %q (%v)", string(res.bytes), ck_err)
		defer tape.destroy_document(&chk)
		cn, cp := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "c")
		testing.expect_value(t, cp, tape.Presence.Found)
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[cn].lo, chk.nodes[cn].n)), "3")
	}
}

@(test)
json_edit_direct_scalar_fast_path :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string(`{"n":1,"f":1,"t":1,"i":1,"u":1,"d":1,"s":1,"sq":1}`)
	doc, err := json.build(src, .Json5, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: json.Overlay
	testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
	defer json.edit_destroy(&ov)
	_, _ = edit.set_path(&ov, {tape.Name("n")}, edit.val_null())
	_, _ = edit.set_path(&ov, {tape.Name("f")}, edit.val_bool(false))
	_, _ = edit.set_path(&ov, {tape.Name("t")}, edit.val_bool(true))
	_, _ = edit.set_path(&ov, {tape.Name("i")}, edit.val_int(min(i64)))
	_, _ = edit.set_path(&ov, {tape.Name("u")}, edit.Edit_Value{kind = .Uint, u = max(u64)})
	_, _ = edit.set_path(&ov, {tape.Name("d")}, edit.val_float(3.5))
	_, _ = edit.set_path(&ov, {tape.Name("s")}, edit.val_string("hi \"world\"\n\t\x01"))
	hsq, _ := edit.set_path(&ov, {tape.Name("sq")}, edit.val_string("it's ok"))
	testing.expect(t, edit.set_style(&ov, hsq, .Single) == nil)

	res, cerr := json.commit(&ov, .Json5, {}, alloc)
	testing.expectf(t, cerr == nil, "direct scalar commit failed: %v", cerr)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(
		t,
		string(res.bytes),
		`{"n":null,"f":false,"t":true,"i":-9223372036854775808,"u":18446744073709551615,"d":3.5,"s":"hi \"world\"\n\t\u0001","sq":'it\'s ok'}`,
	)

	// Non-finite float (+Inf) still refuses cleanly in strict JSON.
	ov2: json.Overlay
	testing.expect(t, json.edit_init(&ov2, &doc, alloc) == nil)
	defer json.edit_destroy(&ov2)
	_, _ = edit.set_path(&ov2, {tape.Name("d")}, edit.val_float(math.inf_f64(1)))
	_, ferr := json.commit(&ov2, .Json, {}, alloc)
	ref, is_ref := ferr.(edit.Refusal)
	testing.expect(t, is_ref && ref.kind == .Unspellable_Value)
}

@(test)
json_edit_large_object_container_delta_and_dups :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. 500 unique keys: insert + delete completes quickly (O(N), not O(N^2)) and preserves all untouched keys.
	N_KEYS :: 500
	b := strings.builder_make(0, N_KEYS * 16, alloc)
	defer strings.builder_destroy(&b)
	strings.write_byte(&b, '{')
	for i in 0 ..< N_KEYS {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		fmt.sbprintf(&b, `"k%d": %d`, i, i)
	}
	strings.write_byte(&b, '}')
	src := transmute([]u8)strings.to_string(b)

	doc, err := json.build(src, .Json, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: json.Overlay
	testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
	defer json.edit_destroy(&ov)
	root_h, _ := edit.ensure_root(&ov)
	testing.expect(t, edit.del_member(&ov, root_h, "k250") == nil)
	_, merr := edit.set_member(&ov, root_h, "k_new", edit.val_int(9999))
	testing.expect(t, merr == nil)

	t0 := time.now()
	res, cerr := json.commit(&ov, .Json, {}, alloc)
	elapsed := time.since(t0)
	testing.expectf(t, cerr == nil, "500-key container delta failed: %v", cerr)
	defer edit.destroy_commit_result(&res)
	testing.expectf(t, elapsed < 500 * time.Millisecond, "500-key container delta too slow: %v", elapsed)

	chk, ck_err := json.build(res.bytes, .Json, {}, alloc)
	testing.expect(t, ck_err == nil)
	defer tape.destroy_document(&chk)
	_, p250 := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "k250")
	n_new, p_new := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "k_new")
	n_last, p_last := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "k499")
	testing.expect_value(t, p250, tape.Presence.Missing)
	testing.expect_value(t, p_new, tape.Presence.Found)
	testing.expect_value(t, p_last, tape.Presence.Found)
	testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[n_new].lo, chk.nodes[n_new].n)), "9999")
	testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[n_last].lo, chk.nodes[n_last].n)), "499")

	// 2. 500-key object WITH a duplicate key (via escape): container delta detects it and refuses without reflow, succeeds with reflow.
	strings.builder_reset(&b)
	strings.write_byte(&b, '{')
	for i in 0 ..< N_KEYS {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		fmt.sbprintf(&b, `"k%d": %d`, i, i)
	}
	strings.write_string(&b, `, "\u006b0": 777}`)
	dup_src := transmute([]u8)strings.to_string(b)

	dup_doc, derr := json.build(dup_src, .Json, {}, alloc)
	testing.expect(t, derr == nil)
	defer tape.destroy_document(&dup_doc)

	dup_ov: json.Overlay
	testing.expect(t, json.edit_init(&dup_ov, &dup_doc, alloc) == nil)
	defer json.edit_destroy(&dup_ov)
	dup_root, _ := edit.ensure_root(&dup_ov)
	testing.expect(t, edit.del_member(&dup_ov, dup_root, "k10") == nil)

	_, ref_err := json.commit(&dup_ov, .Json, {}, alloc)
	ref, is_ref := ref_err.(edit.Refusal)
	testing.expectf(t, is_ref && ref.kind == .Layout_Reflow_Needed, "expected Layout_Reflow_Needed, got %v", ref_err)

	ref_res, ok_err := json.commit(&dup_ov, .Json, {reflow = true}, alloc)
	testing.expectf(t, ok_err == nil, "500-key dup reflow failed: %v", ok_err)
	defer edit.destroy_commit_result(&ref_res)
	testing.expect(t, len(ref_res.rewritten) > 0)
	chk2, ck2_err := json.build(ref_res.bytes, .Json, {}, alloc)
	testing.expect(t, ck2_err == nil)
	defer tape.destroy_document(&chk2)
	n0, p0 := tape.member(tape.Reader{doc = &chk2}, tape.ROOT, "k0")
	testing.expect_value(t, p0, tape.Presence.Found)
	testing.expect_value(t, string(tape.span_bytes(&chk2, chk2.nodes[n0].lo, chk2.nodes[n0].n)), "777")
}

// Fast-path bulk scalar replaces on a >64-key object exercise the O(N + K) hash path in `json_fast_has_duplicate_key`
// and O(K) splice emission when no comment strips exist: unique keys, unedited duplicates, and edited duplicates.
@(test)
edit_fast_bulk_replace_large_object_dups :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator
	N_KEYS :: 500
	b := strings.builder_make(context.temp_allocator)

	// 1. 500-key object with an UNEDITED duplicate key (`k0` and `\u006b0`) while 200 other keys are replaced.
	strings.write_byte(&b, '{')
	for i in 0 ..< N_KEYS {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		fmt.sbprintf(&b, `"k%d": %d`, i, i)
	}
	strings.write_string(&b, `, "\u006b0": 777}`)
	src := transmute([]u8)strings.to_string(b)

	doc, berr := json.build(src, .Json, {}, alloc)
	testing.expect(t, berr == nil)
	defer tape.destroy_document(&doc)

	ov: json.Overlay
	testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
	defer json.edit_destroy(&ov)
	for i in 1 ..= 200 {
		key := fmt.tprintf("k%d", i)
		_, serr := edit.set_path(&ov, {tape.Name(key)}, edit.val_int(i64(i + 10_000)))
		testing.expect(t, serr == nil)
	}
	res, cerr := json.commit(&ov, .Json, {}, alloc)
	testing.expectf(t, cerr == nil, "bulk replace with unedited dup failed: %v", cerr)
	defer edit.destroy_commit_result(&res)
	chk, ck_err := json.build(res.bytes, .Json, {}, alloc)
	testing.expect(t, ck_err == nil)
	defer tape.destroy_document(&chk)
	n200, p200 := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "k200")
	testing.expect_value(t, p200, tape.Presence.Found)
	testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[n200].lo, chk.nodes[n200].n)), "10200")

	// 2. Editing the duplicated key `k0` alongside other edits must detect the duplicate and refuse without reflow.
	_, serr0 := edit.set_path(&ov, {tape.Name("k0")}, edit.val_int(999))
	testing.expect(t, serr0 == nil)
	_, ref_err := json.commit(&ov, .Json, {}, alloc)
	ref, is_ref := ref_err.(edit.Refusal)
	testing.expectf(t, is_ref && ref.kind == .Layout_Reflow_Needed, "expected Layout_Reflow_Needed on edited dup, got %v", ref_err)

	ref_res, ok_err := json.commit(&ov, .Json, {reflow = true}, alloc)
	testing.expectf(t, ok_err == nil, "reflow on edited dup failed: %v", ok_err)
	defer edit.destroy_commit_result(&ref_res)
	chk2, ck2_err := json.build(ref_res.bytes, .Json, {}, alloc)
	testing.expect(t, ck2_err == nil)
	defer tape.destroy_document(&chk2)
	n0, p0 := tape.member(tape.Reader{doc = &chk2}, tape.ROOT, "k0")
	testing.expect_value(t, p0, tape.Presence.Found)
	testing.expect_value(t, string(tape.span_bytes(&chk2, chk2.nodes[n0].lo, chk2.nodes[n0].n)), "999")
}

@(test)
json_edit_preserves_untargeted_escapes_and_compact_single_member_sep :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Untargeted sibling string escapes (`\u00e9\/`) and scientific notation (`1e2`) stay byte-for-byte verbatim.
	{
		src := transmute([]u8)string("// lead\n{\"b\":1, \"a\":\"\\u00e9\\/\", \"n\":1e2}\n")
		doc, berr := json.build(src, .Jsonc, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect_value(t, serr, nil)

		res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
		testing.expectf(t, cerr == nil, "commit jsonc failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "// lead\n{\"b\":2, \"a\":\"\\u00e9\\/\", \"n\":1e2}\n")
	}

	// Single-member compact object uses `,` (no space) and preserves `.Base_Ref` raw escape spelling verbatim.
	{
		src := transmute([]u8)string(`{"a":"x\u00e9y"}`)
		doc, berr := json.build(src, .Json, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		an, ap := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		testing.expect_value(t, ap, tape.Presence.Found)
		root_h, rerr := edit.ensure_root(&ov)
		testing.expect_value(t, rerr, nil)
		_, serr := edit.set_member(&ov, root_h, "b", edit.val_base_ref(an))
		testing.expect_value(t, serr, nil)

		res, cerr := json.commit(&ov, .Json, {}, alloc)
		testing.expectf(t, cerr == nil, "commit compact single-member failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{"a":"x\u00e9y","b":"x\u00e9y"}`)
	}
}

@(test)
json_edit_regressions_compact_container_empty_indent_and_jsonc_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. HIGH 4: adding container to compact / NDJSON object spells compactly without newlines.
	{
		src := transmute([]u8)string(`{"a":1}`)
		doc, berr := json.build(src, .Json, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		bh, _ := edit.set_path(&ov, {tape.Name("b")}, edit.val_array())
		_, _ = edit.insert_element(&ov, bh, -1, edit.val_int(1))

		res, cerr := json.commit(&ov, .Json, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{"a":1,"b":[1]}`)
	}
	{
		// Replacing scalar with container in single-line JSON stays compact.
		src := transmute([]u8)string("{\"a\":1}\n")
		doc, berr := json.build(src, .Json, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		ah, _ := edit.set_path(&ov, {tape.Name("a")}, edit.val_array())
		_, _ = edit.insert_element(&ov, ah, -1, edit.val_int(1))
		_, _ = edit.insert_element(&ov, ah, -1, edit.val_int(2))

		res, cerr := json.commit(&ov, .Json, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{\"a\":[1,2]}\n")
	}

	// 2. Low: container inserted into empty `{}` stays compact on single-line `{}` and inherits parent indent on multiline `{\n  }`.
	{
		src := transmute([]u8)string("{\n  \"a\": {}\n}\n")
		doc, berr := json.build(src, .Json, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		bh, _ := edit.set_path(&ov, {tape.Name("a"), tape.Name("b")}, edit.val_array())
		_, _ = edit.insert_element(&ov, bh, -1, edit.val_int(1))

		res, cerr := json.commit(&ov, .Json, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{\n  \"a\": {\"b\": [1]}\n}\n")
	}
	{
		src := transmute([]u8)string("{\n  \"a\": {\n  }\n}\n")
		doc, berr := json.build(src, .Json, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		bh, _ := edit.set_path(&ov, {tape.Name("a"), tape.Name("b")}, edit.val_array())
		_, _ = edit.insert_element(&ov, bh, -1, edit.val_int(1))

		res, cerr := json.commit(&ov, .Json, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{\n  \"a\": {\n    \"b\": [\n      1\n    ]\n  }\n}\n")
	}

	// 3. Low JSONC: tail insert after `//` comment preserves space & comment ownership, and deleting+replacing all keys inserts no blank line after `{`.
	{
		src := transmute([]u8)string("{\n  \"a\": 1 // c\n}\n")
		doc, berr := json.build(src, .Jsonc, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("b")}, edit.val_int(2))

		res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{\n  \"a\": 1, // c\n  \"b\": 2\n}\n")
	}
	{
		src := transmute([]u8)string("{\n  \"a\": 1,\n  \"b\": 2\n}\n")
		doc, berr := json.build(src, .Jsonc, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.del_member(&ov, root_h, "a"), nil)
		testing.expect_value(t, edit.del_member(&ov, root_h, "b"), nil)
		_, _ = edit.set_member(&ov, root_h, "A", edit.val_int(1))
		_, _ = edit.set_member(&ov, root_h, "B", edit.val_int(2))

		res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{\n  \"A\": 1,\n  \"B\": 2\n}\n")
	}
	{
		// Deleting element 0 in multiline JSONC array deletes its inline comment cleanly and preserves neighbors.
		src := transmute([]u8)string("{\n  \"list\": [\n    \"a\", // first\n    \"b\", // second\n    \"c\"  // third\n  ]\n}\n")
		doc, berr := json.build(src, .Jsonc, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("list"), tape.Index(0)}), nil)

		res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{\n  \"list\": [\n    \"b\", // second\n    \"c\"  // third\n  ]\n}\n")
	}
}

@(test)
json5_edit_update_preserves_spelling_style :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. JSON5 single-quoted string and hex integer preserve spelling style on replace.
	{
		src := transmute([]u8)string(`{a: 'hello', h: 0x10, d: "double"}`)
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_string("hello!"))
		_, _ = edit.set_path(&ov, {tape.Name("h")}, edit.val_int(17))
		_, _ = edit.set_path(&ov, {tape.Name("d")}, edit.val_string("double!"))

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expectf(t, cerr == nil, "json5 style update failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{a: 'hello!', h: 0x11, d: "double!"}`)
	}
	{
		// Same update committed as strict JSON spells standard double quotes & decimal.
		src := transmute([]u8)string(`{"a": 'hello', "h": 0x10}`)
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_string("hello!"))
		_, _ = edit.set_path(&ov, {tape.Name("h")}, edit.val_int(17))

		res_j, cerr_j := json.commit(&ov, .Json, {}, alloc)
		testing.expectf(t, cerr_j == nil, "strict json commit failed: %v", cerr_j)
		defer edit.destroy_commit_result(&res_j)
		testing.expect_value(t, string(res_j.bytes), `{"a": "hello!", "h": 17}`)
	}

	// 2. Fallbacks (negative/float/type-change) and explicit `.Style` deletion.
	{
		src := transmute([]u8)string(`{a: 'hello', h: 0x10, b: 'clear', c: 0x20}`)
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_int(42))
		_, _ = edit.set_path(&ov, {tape.Name("h")}, edit.val_int(-5))
		hb, _ := edit.set_path(&ov, {tape.Name("b")}, edit.val_string("plain"))
		testing.expect_value(t, edit.del_fact(&ov, hb, .Style), nil)
		hc, _ := edit.set_path(&ov, {tape.Name("c")}, edit.val_int(33))
		testing.expect_value(t, edit.del_fact(&ov, hc, .Style), nil)

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expectf(t, cerr == nil, "json5 fallback/clear failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{a: 42, h: -5, b: "plain", c: 33}`)
	}

	// 3. JSON5 hex integer replaced alongside a comment override keeps `0x...`.
	{
		src := transmute([]u8)string("{\n  h: 0x10\n}\n")
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		hh, _ := edit.set_path(&ov, {tape.Name("h")}, edit.val_int(17))
		testing.expect_value(t, edit.set_fact(&ov, hh, .Comment_Inline, {"note"}), nil)

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expectf(t, cerr == nil, "json5 hex+comment failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{\n  h: 0x11 // note\n}\n")
	}
}

@(test)
json_edit_escapes_del_byte_in_keys_and_values :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string(`{"a":"x","b":"keep\u007f"}`)
	doc, berr := json.build(src, .Json, {}, alloc)
	testing.expect_value(t, berr, nil)
	defer tape.destroy_document(&doc)

	// 1. Standard JSON: DEL (`0x7f`) in both edited key and edited value escapes to `\u007f` matching `json.write`.
	{
		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("a")}, edit.val_string("v\x7fw"))
		testing.expect_value(t, e1, nil)
		_, e2 := edit.set_path(&ov, {tape.Name("k\x7f")}, edit.val_string("ok"))
		testing.expect_value(t, e2, nil)

		res, cerr := json.commit(&ov, .Json, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, !strings.contains_any(string(res.bytes), "\x7f"))
		testing.expect(t, strings.contains(string(res.bytes), `"v\u007fw"`))
		testing.expect(t, strings.contains(string(res.bytes), `"k\u007f"`))
	}

	// 2. JSON5 single-quoted value edit + base-string `.Single` style override also escape `0x7f` to `\u007f`.
	{
		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		ha, e1 := edit.set_path(&ov, {tape.Name("a")}, edit.val_string("p\x7fq"))
		testing.expect_value(t, e1, nil)
		testing.expect_value(t, edit.set_style(&ov, ha, .Single), nil)
		bn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "b")
		hb, e2 := edit.handle_for_base(&ov, bn)
		testing.expect_value(t, e2, nil)
		testing.expect_value(t, edit.set_style(&ov, hb, .Single), nil)

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, !strings.contains_any(string(res.bytes), "\x7f"))
		testing.expect(t, strings.contains(string(res.bytes), `'p\u007fq'`))
		testing.expect(t, strings.contains(string(res.bytes), `'keep\u007f'`))
	}
}

@(test)
json5_edit_preserves_hex_case_and_prefix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Preserve `0x` vs `0X` prefix and uppercase `A-F` vs lowercase `a-f` hex digits.
	{
		src := transmute([]u8)string(`{u: 0xFF, p: 0XFF, l: 0xab, s: +0xFF}`)
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("u")}, edit.val_int(254))
		_, _ = edit.set_path(&ov, {tape.Name("p")}, edit.val_int(16))
		_, _ = edit.set_path(&ov, {tape.Name("l")}, edit.val_int(255))
		_, _ = edit.set_path(&ov, {tape.Name("s")}, edit.val_int(254))

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expectf(t, cerr == nil, "json5 hex case commit failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{u: 0xFE, p: 0X10, l: 0xff, s: 0xFE}`)

		// Second edit on `0X10` (no hex letters, uppercase `0X`) still produces `0XFF`.
		doc2, err2 := json.build(res.bytes, .Json5, {}, alloc)
		testing.expect_value(t, err2, nil)
		defer tape.destroy_document(&doc2)

		ov2: json.Overlay
		testing.expect_value(t, json.edit_init(&ov2, &doc2, alloc), nil)
		defer json.edit_destroy(&ov2)
		_, _ = edit.set_path(&ov2, {tape.Name("p")}, edit.val_int(255))

		res2, cerr2 := json.commit(&ov2, .Json5, {}, alloc)
		testing.expectf(t, cerr2 == nil, "json5 0X10 -> 0XFF failed: %v", cerr2)
		defer edit.destroy_commit_result(&res2)
		testing.expect_value(t, string(res2.bytes), `{u: 0xFE, p: 0XFF, l: 0xff, s: 0xFE}`)
	}

	// 2. Multi-step edit in the same overlay (`0xFF` -> `16` -> `255`) and hex+comment keep uppercase.
	{
		src := transmute([]u8)string("{\n  h: 0xFF,\n  c: 0xDEAD\n}\n")
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("h")}, edit.val_int(16))
		_, _ = edit.set_path(&ov, {tape.Name("h")}, edit.val_int(255))
		hc, _ := edit.set_path(&ov, {tape.Name("c")}, edit.val_int(0xBEEF))
		testing.expect_value(t, edit.set_fact(&ov, hc, .Comment_Inline, {"tag"}), nil)

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expectf(t, cerr == nil, "json5 hex overlay roundtrip failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{\n  h: 0xFF,\n  c: 0xBEEF // tag\n}\n")
	}
}

@(test)
json_edit_preserves_inline_comment_spacing :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. JSONC preserves wide space gap between comma/value and inline comment on rewrite.
	{
		src := transmute([]u8)string("{\n  \"a\": 1,   // keep\n  \"b\": 2\n}\n")
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		ha, _ := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(9))
		testing.expect_value(t, edit.set_fact(&ov, ha, .Comment_Inline, {"keep"}), nil)

		res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
		testing.expectf(t, cerr == nil, "jsonc inline comment gap failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{\n  \"a\": 9,   // keep\n  \"b\": 2\n}\n")
	}

	// 2. JSON5 preserves multi-space and tab gaps before inline comments.
	{
		src := transmute([]u8)string("{\n  a: 1,   // note\n  b: 2,\t\t// tab\n}\n")
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		ha, _ := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(10))
		testing.expect_value(t, edit.set_fact(&ov, ha, .Comment_Inline, {"note"}), nil)
		hb, _ := edit.set_path(&ov, {tape.Name("b")}, edit.val_int(20))
		testing.expect_value(t, edit.set_fact(&ov, hb, .Comment_Inline, {"updated"}), nil)

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expectf(t, cerr == nil, "json5 inline comment gap failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{\n  a: 10,   // note\n  b: 20,\t\t// updated\n}\n")
	}
}

@(test)
json_edit_empty_root_compact_spacing :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Compact `{}` root with nested object insertion uses consistent compact `:` spacing.
	{
		src := transmute([]u8)string(`{}`)
		doc, err := json.build(src, .Json, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		c_val, _ := edit.new_node(&ov, edit.val_int(1))
		c_entries := [1]edit.Object_Entry{{key = "c", value = c_val}}
		b_val, _ := edit.new_node(&ov, edit.val_object(c_entries[:]))
		b_entries := [1]edit.Object_Entry{{key = "b", value = b_val}}
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_object(b_entries[:]))

		res, cerr := json.commit(&ov, .Json, {indent = 2}, alloc)
		testing.expectf(t, cerr == nil, "empty root insert failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{"a":{"b":{"c":1}}}`)
	}

	// 2. Compact `{}\n` and `[]` roots stay compact across multiple insertions, while spaced `{"x": {}}` keeps `: `.
	{
		src := transmute([]u8)string("{}\n")
		doc, err := json.build(src, .Json, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_int(1))
		_, _ = edit.set_path(&ov, {tape.Name("b")}, edit.val_int(2))

		res, cerr := json.commit(&ov, .Json, {indent = 2}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{\"a\":1,\"b\":2}\n")
	}
	{
		src := transmute([]u8)string(`[]`)
		doc, err := json.build(src, .Json, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		_, _ = edit.insert_element(&ov, rh, -1, edit.val_int(1))
		_, _ = edit.insert_element(&ov, rh, -1, edit.val_int(2))

		res, cerr := json.commit(&ov, .Json, {indent = 2}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `[1,2]`)
	}
	{
		src := transmute([]u8)string(`{"x": {}}`)
		doc, err := json.build(src, .Json, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("x"), tape.Name("a")}, edit.val_int(1))

		res, cerr := json.commit(&ov, .Json, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{"x": {"a": 1}}`)
	}
	// 3. String payloads containing `", "` or `": "` do not fool compact empty-container layout detection,
	//    and negative JSON5 hex `-0xFF` keeps hex style and uppercase case on replacement.
	{
		src := transmute([]u8)string(`{"msg":"hello, world: ok","items":[]}`)
		doc, err := json.build(src, .Json, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		in_idx, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "items")
		ih, _ := edit.handle_for_base(&ov, in_idx)
		_, _ = edit.insert_element(&ov, ih, -1, edit.val_int(1))
		_, _ = edit.insert_element(&ov, ih, -1, edit.val_int(2))

		res, cerr := json.commit(&ov, .Json, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{"msg":"hello, world: ok","items":[1,2]}`)
	}
	{
		src := transmute([]u8)string(`{a: -0xFF}`)
		doc, err := json.build(src, .Json5, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_int(254))

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{a: 0xFE}`)
	}
}

@(test)
edit_layout_and_dups_oom_and_tail_insert :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Multiline tail insert after inline comment.
	{
		src := transmute([]u8)string("{\n  \"a\": 1 // keep\n}\n")
		doc, berr := json.build(src, .Jsonc)
		defer tape.destroy(&doc)
		testing.expect_value(t, berr, nil)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc), nil)
		defer json.edit_destroy(&ov)

		_, serr := edit.set_path(&ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect_value(t, serr, nil)

		res, cerr := json.commit(&ov, .Jsonc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "{\n  \"a\": 1, // keep\n  \"b\": 2\n}\n")
	}

	// 2. Empty multiline container insert under OOM fails cleanly without corrupting layout.
	{
		Fail_After :: struct {
			backing: runtime.Allocator,
			left:    int,
		}
		fail_proc :: proc(
			data: rawptr,
			mode: runtime.Allocator_Mode,
			size, alignment: int,
			old_memory: rawptr,
			old_size: int,
			location := #caller_location,
		) -> ([]byte, runtime.Allocator_Error) {
			f := (^Fail_After)(data)
			if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
				if f.left <= 0 {
					return nil, .Out_Of_Memory
				}
				f.left -= 1
			}
			return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, location)
		}

		src := transmute([]u8)string("{\n}\n")
		doc, berr := json.build(src)
		defer tape.destroy(&doc)
		testing.expect_value(t, berr, nil)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc), nil)
		defer json.edit_destroy(&ov)

		_, serr := edit.set_path(&ov, {tape.Name("k")}, edit.val_int(7))
		testing.expect_value(t, serr, nil)

		for limit in 0 ..= 6 {
			fa := Fail_After{backing = context.allocator, left = limit}
			alloc := runtime.Allocator{procedure = fail_proc, data = &fa}
			res, cerr := json.commit(&ov, .Json, {}, alloc)
			if cerr == nil {
				edit.destroy_commit_result(&res)
				break
			}
			testing.expect(t, res.bytes == nil)
			testing.expect(t, cerr == runtime.Allocator_Error.Out_Of_Memory)
		}
	}
}

@(test)
json5_edit_clear_ancestor_style :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("{a: 'hello', h: 0x10, sh: +0x10, d: 42}\n")
	doc, berr := json.build(src, .Json5)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	ov: json.Overlay
	testing.expect_value(t, json.edit_init(&ov, &doc), nil)
	defer json.edit_destroy(&ov)
	for name in ([?]string{"a", "h", "d"}) {
		bn, p := tape.member(tape.Reader{doc = &doc}, tape.ROOT, name)
		testing.expect_value(t, p, tape.Presence.Found)
		h, herr := edit.handle_for_base(&ov, bn)
		testing.expect_value(t, herr, nil)
		testing.expect_value(t, edit.del_fact(&ov, h, .Style), nil)
	}
	sh_n, sp := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "sh")
	testing.expect_value(t, sp, tape.Presence.Found)
	sh_h, sherr := edit.handle_for_base(&ov, sh_n)
	testing.expect_value(t, sherr, nil)
	testing.expect_value(t, edit.set_style(&ov, sh_h, .None), nil)

	res, cerr := json.commit(&ov, .Json5)
	testing.expect_value(t, cerr, nil)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, string(res.bytes), "{a: \"hello\", h: 16, sh: 16, d: 42}\n")
}

@(test)
json5_edit_hex_case_preserved_across_repeated_edits :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Repeated edit `0xFF -> 0x10 -> 0xFF` infers uppercase from sibling `0xAA` when `0x10` has no A-F/a-f.
	{
		src := transmute([]u8)string("{a: 0xFF, b: 0xAA}\n")
		doc1, berr1 := json.build(src, .Json5, {}, alloc)
		testing.expect_value(t, berr1, nil)
		defer tape.destroy_document(&doc1)

		ov1: json.Overlay
		testing.expect_value(t, json.edit_init(&ov1, &doc1, alloc), nil)
		defer json.edit_destroy(&ov1)
		_, _ = edit.set_path(&ov1, {tape.Name("a")}, edit.val_int(16))
		res1, cerr1 := json.commit(&ov1, .Json5, {}, alloc)
		testing.expect_value(t, cerr1, nil)
		defer edit.destroy_commit_result(&res1)
		testing.expect_value(t, string(res1.bytes), "{a: 0x10, b: 0xAA}\n")

		doc2, berr2 := json.build(res1.bytes, .Json5, {}, alloc)
		testing.expect_value(t, berr2, nil)
		defer tape.destroy_document(&doc2)

		ov2: json.Overlay
		testing.expect_value(t, json.edit_init(&ov2, &doc2, alloc), nil)
		defer json.edit_destroy(&ov2)
		_, _ = edit.set_path(&ov2, {tape.Name("a")}, edit.val_int(255))
		res2, cerr2 := json.commit(&ov2, .Json5, {}, alloc)
		testing.expect_value(t, cerr2, nil)
		defer edit.destroy_commit_result(&res2)
		testing.expect_value(t, string(res2.bytes), "{a: 0xFF, b: 0xAA}\n")
	}

	// 2. Explicit `0X10` keeps uppercase `0XFF` even with no siblings; lowercase sibling `0xaa` stays `0xff`.
	{
		src := transmute([]u8)string("{a: 0X10, b: 0x10, c: 0xaa}\n")
		doc, berr := json.build(src, .Json5, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_int(255))
		_, _ = edit.set_path(&ov, {tape.Name("b")}, edit.val_int(255))

		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{a: 0XFF, b: 0xFF, c: 0xaa}\n")
	}

	// 3. Array sibling hint `[0x10, 0xAB] -> [0xFF, 0xAB]` and lowercase-only sibling `{a: 0x10, b: 0xaa} -> {a: 0xff, b: 0xaa}`.
	{
		src := transmute([]u8)string("[0x10, 0xAB]\n")
		doc, berr := json.build(src, .Json5, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Index(0)}, edit.val_int(255))
		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "[0xFF, 0xAB]\n")
	}
	{
		src := transmute([]u8)string("{a: 0x10, b: 0xaa}\n")
		doc, berr := json.build(src, .Json5, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc, alloc), nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_int(255))
		res, cerr := json.commit(&ov, .Json5, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{a: 0xff, b: 0xaa}\n")
	}
}

@(private)
permute_jsonc_case :: proc(t: ^testing.T, alloc: runtime.Allocator, src: string, path: string, order: []u32, want: string) {
	doc, err := json.build(transmute([]u8)src, .Jsonc, {}, alloc)
	testing.expectf(t, err == nil, "build %q: %v", src, err)
	defer tape.destroy_document(&doc)
	ov: json.Overlay
	testing.expectf(t, json.edit_init(&ov, &doc, alloc) == nil, "init %q", src)
	defer json.edit_destroy(&ov)
	target := tape.ROOT
	if path != "" {
		target, _ = tape.member(tape.Reader{doc = &doc}, tape.ROOT, path)
	}
	h, herr := edit.handle_for_base(&ov, target)
	testing.expect(t, herr == nil)
	testing.expectf(t, edit.reorder(&ov, h, order) == nil, "reorder %q", src)
	res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
	testing.expectf(t, cerr == nil, "commit %q: %v", src, cerr)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, string(res.bytes), want)
	chk, berr := json.build(res.bytes, .Jsonc, {}, alloc)
	testing.expectf(t, berr == nil, "rebuild %q: %v", string(res.bytes), berr)
	defer tape.destroy_document(&chk)
}

// AB-12/W0-5 audit: a same-line block comment before the first item is that item's `.Comment`
// head fact. When the item moves off the first slot in a single-line container, emitting the
// chunk after `, ` would reattach the comment to the preceding item as `.Comment_Inline` on
// reparse; the reorder must put the head comment on its own line so it stays the item's head.
@(test)
json_edit_permute_singleline_first_head_comment :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	permute_jsonc_case(t, alloc, "[/*c0*/ 0, /*c1*/ 1, /*c2*/ 2]", "", {2, 1, 0}, "[2, 1, /*c2*/\n/*c0*/ 0 /*c1*/]")
	permute_jsonc_case(t, alloc, "[/*c0*/ 0, /*c1*/ 1, /*c2*/ 2]", "", {1, 2, 0}, "[1, /*c2*/ 2,\n/*c0*/ 0 /*c1*/]")
	permute_jsonc_case(t, alloc, "[/*c0*/ 0, /*c1*/ 1, /*c2*/ 2]", "", {2, 0, 1}, "[2,\n/*c0*/ 0, /*c1*/ 1 /*c2*/]")
	permute_jsonc_case(t, alloc, "{/*ca*/ \"a\": 0, /*cb*/ \"b\": 1, /*cc*/ \"c\": 2}", "", {2, 1, 0}, "{\"c\": 2, \"b\": 1, /*cc*/\n/*ca*/ \"a\": 0 /*cb*/}")
	// Item stays first: no newline is introduced.
	permute_jsonc_case(t, alloc, "[/*c0*/ 0, /*c1*/ 1, /*c2*/ 2]", "", {0, 2, 1}, "[/*c0*/ 0, /*c1*/ 2, 1 /*c2*/]")
	// Nested container: bytes outside the permuted array are untouched.
	permute_jsonc_case(t, alloc, "{\"arr\": [/*c0*/ 0, /*c1*/ 1], \"tail\": 9}", "arr", {1, 0}, "{\"arr\": [1,\n/*c0*/ 0 /*c1*/], \"tail\": 9}")
	// A moved item ending in a `//` comment must be followed by a line break, or the
	// comment swallows the next item and the closing bracket.
	permute_jsonc_case(t, alloc, "[0, 1, 2 // inline2\n]", "", {2, 0, 1}, "[2, // inline2\n0, 1\n]")
	permute_jsonc_case(t, alloc, "[0, // inline0\n1, 2]", "", {1, 2, 0}, "[1, 2, 0 // inline0\n]")

	// Reparse attachment for the reverse case: `/*c0*/` is `.Comment` of `0`.
	{
		src := transmute([]u8)string("[/*c0*/ 0, /*c1*/ 1, /*c2*/ 2]")
		doc, err := json.build(src, .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)
		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.reorder(&ov, root_h, {2, 1, 0}) == nil)
		res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		chk, berr := json.build(res.bytes, .Jsonc, {}, alloc)
		testing.expect(t, berr == nil)
		defer tape.destroy_document(&chk)
		v0, _ := tape.element(tape.Reader{doc = &chk}, tape.ROOT, 2)
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[v0].lo, chk.nodes[v0].n)), "0")
		found_head := false
		for f in tape.facts_of(&chk, v0) {
			if f.kind == .Comment && string(chk.src[f.lo:f.lo+u64(f.n)]) == "/*c0*/" {
				found_head = true
			}
		}
		testing.expect(t, found_head)
	}

	// Fanout 64, single-line: reverse keeps `/*c0*/` as the head of `0` (last slot, own line).
	{
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '[')
		for i in 0 ..< 64 {
			if i > 0 {
				strings.write_string(&b, ", ")
			}
			fmt.sbprintf(&b, "/*c%d*/ %d", i, i)
		}
		strings.write_string(&b, "]")
		doc, err := json.build(transmute([]u8)strings.to_string(b), .Jsonc, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)
		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
		defer json.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		order := make([]u32, 64, context.temp_allocator)
		for i in 0 ..< 64 {
			order[i] = u32(63 - i)
		}
		testing.expect(t, edit.reorder(&ov, root_h, order) == nil)
		res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
		testing.expectf(t, cerr == nil, "fanout64 commit: %v", cerr)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.has_suffix(got, "\n/*c0*/ 0 /*c1*/]"))
		testing.expect(t, strings.count(got, "/*c0*/") == 1)
		chk, berr := json.build(res.bytes, .Jsonc, {}, alloc)
		testing.expect(t, berr == nil)
		defer tape.destroy_document(&chk)
		v0, _ := tape.element(tape.Reader{doc = &chk}, tape.ROOT, 63)
		testing.expect_value(t, string(tape.span_bytes(&chk, chk.nodes[v0].lo, chk.nodes[v0].n)), "0")
		found_head := false
		for f in tape.facts_of(&chk, v0) {
			if f.kind == .Comment && string(chk.src[f.lo:f.lo+u64(f.n)]) == "/*c0*/" {
				found_head = true
			}
		}
		testing.expect(t, found_head)
	}
}

// AB-12/W0-5 guard: multiline JSONC reorder (fanout 16) already keeps head and inline
// comments with their items byte-for-byte; the single-line fix above must not disturb it.
@(test)
json_edit_permute_multiline_corpus_guard :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	N :: 16
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "[\n")
	for i in 0 ..< N {
		fmt.sbprintf(&b, "  // head%d\n  %d, // inline%d\n", i, i, i)
	}
	strings.write_string(&b, "]\n")
	doc, err := json.build(transmute([]u8)strings.to_string(b), .Jsonc, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)
	ov: json.Overlay
	testing.expect(t, json.edit_init(&ov, &doc, alloc) == nil)
	defer json.edit_destroy(&ov)
	root_h, _ := edit.ensure_root(&ov)
	order := make([]u32, N, context.temp_allocator)
	for i in 0 ..< N {
		order[i] = u32(N - 1 - i)
	}
	testing.expect(t, edit.reorder(&ov, root_h, order) == nil)
	res, cerr := json.commit(&ov, .Jsonc, {}, alloc)
	testing.expect(t, cerr == nil)
	defer edit.destroy_commit_result(&res)
	want := strings.builder_make(context.temp_allocator)
	strings.write_string(&want, "[\n")
	for i := N - 1; i >= 0; i -= 1 {
		if i == 0 {
			fmt.sbprintf(&want, "  // head%d\n  %d // inline%d\n", i, i, i)
		} else {
			fmt.sbprintf(&want, "  // head%d\n  %d, // inline%d\n", i, i, i)
		}
	}
	strings.write_string(&want, "]\n")
	testing.expect_value(t, string(res.bytes), strings.to_string(want))
}
