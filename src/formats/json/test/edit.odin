package json_tests

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(private = "file")
json_ops :: proc(build_spec: json.Spec, commit_spec: Maybe(json.Spec) = nil) -> testkit.Edit_Ops {
	cs := commit_spec.? or_else build_spec
	code := uintptr(u8(build_spec)) | (uintptr(u8(cs)) << 8)
	return {
		ctx = rawptr(code),
		build = proc(ctx: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return json.build(src, json.Spec(uintptr(ctx) & 0xFF), {}, a)
		},
		commit = proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
			return json.commit(ov, json.Spec((uintptr(ctx) >> 8) & 0xFF), opts, a)
		},
		commit_document = proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
			return json.commit_document(ov, json.Spec((uintptr(ctx) >> 8) & 0xFF), opts, a)
		},
	}
}

@(private = "file")
expect_json_rebuild :: proc(t: ^testing.T, data: []u8, spec: json.Spec, loc := #caller_location) {
	chk, err := json.build(data, spec, {}, context.allocator)
	testing.expectf(t, err == nil, "rebuild (%v) failed on %q: %v", spec, string(data), err, loc = loc)
	tape.destroy_document(&chk)
}

@(private = "file")
expect_member_span :: proc(t: ^testing.T, doc: ^tape.Document, key, want: string, loc := #caller_location) {
	n, p := tape.member(tape.Reader{doc = doc}, tape.ROOT, key)
	testing.expect_value(t, p, tape.Presence.Found, loc = loc)
	if p == .Found {
		testing.expect_value(t, string(tape.span_bytes(doc, doc.nodes[n].lo, doc.nodes[n].n)), want, loc = loc)
	}
}

@(private = "file")
expect_head_comment :: proc(t: ^testing.T, doc: ^tape.Document, idx: int, want_val, want_comment: string, loc := #caller_location) {
	v, _ := tape.element(tape.Reader{doc = doc}, tape.ROOT, idx)
	testing.expect_value(t, string(tape.span_bytes(doc, doc.nodes[v].lo, doc.nodes[v].n)), want_val, loc = loc)
	found := false
	for f in tape.facts_of(doc, v) {
		if f.kind == .Comment && string(doc.src[f.lo:f.lo + u64(f.n)]) == want_comment {
			found = true
		}
	}
	testing.expect(t, found, loc = loc)
}

@(private = "file")
build_n_key_json :: proc(n: int, suffix := "", alloc := context.temp_allocator) -> string {
	b := strings.builder_make(0, n * 16 + len(suffix) + 2, alloc)
	strings.write_byte(&b, '{')
	for i in 0 ..< n {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		fmt.sbprintf(&b, `"k%d": %d`, i, i)
	}
	strings.write_string(&b, suffix)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(test)
json_edit_preserves_untargeted_bytes_and_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := "{\n  // lead a\n  \"a\": 1, // trail a\n  \"b\":   2,\n  \"c\": [ 10,  20 ],\n}\n"
	res, ok := testkit.run_edit(t, json_ops(.Jsonc), src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		// Edit only `"a"` and append `"d"`: `"b"` spacing (`"b":   2`), `"c"` spacing (`[ 10,  20 ]`), comments, trailing comma stay byte-exact!
		_, e1 := edit.set_path(ov, {tape.Name("a")}, edit.val_int(42))
		testing.expect(t, e1 == nil)
		_, e2 := edit.set_path(ov, {tape.Name("d")}, edit.val_string("hi"))
		testing.expect(t, e2 == nil)
	})
	if !ok { return }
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
	src := transmute([]u8)string("{\n  \"a\": 1,\n  \"b\": 2\n}\n")
	doc, err := json.build(src, .Json, {}, context.allocator)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: json.Overlay
	testing.expect(t, json.edit_init(&ov, &doc, context.allocator) == nil)
	defer json.edit_destroy(&ov)

	// Facts belong to the document/overlay, even on a plain JSON base!
	a_node, p := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
	testing.expect_value(t, p, tape.Presence.Found)
	ha, herr := edit.handle_for_base(&ov, a_node)
	testing.expect(t, herr == nil)
	testing.expect(t, edit.set_fact(&ov, ha, .Comment, {"added comment"}) == nil)
	testing.expect(t, edit.set_fact(&ov, ha, .Comment_Inline, {"inline note"}) == nil)

	// Committing to `.Jsonc` emits BOTH comments cleanly!
	res_c, err_c := json.commit(&ov, .Jsonc, {}, context.allocator)
	testing.expect(t, err_c == nil)
	defer edit.destroy_commit_result(&res_c)
	testing.expect(t, strings.contains(string(res_c.bytes), "// added comment"))
	testing.expect(t, strings.contains(string(res_c.bytes), "// inline note"))
	testing.expect_value(t, res_c.dropped, tape.Facts{})

	// Committing the same overlay to strict `.Json` drops comments cleanly and reports `dropped`!
	res_j, err_j := json.commit(&ov, .Json, {}, context.allocator)
	testing.expect(t, err_j == nil)
	defer edit.destroy_commit_result(&res_j)
	testing.expect(t, !strings.contains(string(res_j.bytes), "//"))
	testing.expect(t, .Comment in res_j.dropped)
	testing.expect(t, .Comment_Inline in res_j.dropped)
}

@(test)
json_edit_group2_flow_comments_reorder_and_json5_style :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Group 2: multi-item flow line with comments attached to the preceding item reorders cleanly!
	if res, ok := testkit.run_edit(t, json_ops(.Jsonc), `[1, /* first */ 2, /* second */ 3]`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.reorder(ov, root_h, {2, 0, 1}) == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "/* first */"))
		testing.expect(t, strings.contains(got, "/* second */"))
		check_doc, berr := json.build(res.bytes, .Jsonc, {}, context.allocator)
		testing.expect(t, berr == nil)
		defer tape.destroy_document(&check_doc)
		for want, idx in ([?]string{"3", "1", "2"}) {
			n, _ := tape.element(tape.Reader{doc = &check_doc}, tape.ROOT, idx)
			testing.expect_value(t, string(tape.span_bytes(&check_doc, check_doc.nodes[n].lo, check_doc.nodes[n].n)), want)
		}
	}

	// JSON5 style inheritance (unquoted keys + single quotes).
	testkit.expect_edit(t, json_ops(.Json5), `{a: 'hello', b: 2}`, `{a: 'hello', b: 2, c: 3}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("c")}, edit.val_int(3))
	})

	// Group 1 refusal: NaN in strict JSON stays refused even under `reflow = true`!
	testkit.expect_edit_refusal(t, json_ops(.Json), `{"x": 1}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		nan_bits := u64(0x7FF8_0000_0000_0000)
		_, _ = edit.set_path(ov, {tape.Name("x")}, edit.val_float(transmute(f64)nan_bits))
	}, .Format_Impossible, .Unspellable_Value, {reflow = true})
}

@(test)
json_edit_dup_keys_multi_insert_comments_and_target_override :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Structural delta on object containing duplicate keys triggers reflow cleanly (no panic!).
	testkit.expect_edit(t, json_ops(.Json), `{"a": 1, "a": 2, "b": 3}`, `{"a":2}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.del_member(ov, root_h, "b") == nil)
	}, {reflow = true})

	// 2. Multi-insert on empty-after-delete, `/* block */` comment before `,` preserved without dangling comma!
	if res, ok := testkit.run_edit(t, json_ops(.Jsonc), `[1 /* keep */, 2]`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.del_element(ov, root_h, 0) == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "/* keep */"))
		testing.expect(t, !strings.contains(string(res.bytes), ","))
	}
	testkit.expect_edit(t, json_ops(.Json), `[1]`, `[10,20]`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.del_element(ov, root_h, 0) == nil)
		_, _ = edit.insert_element(ov, root_h, -1, edit.val_int(10))
		_, _ = edit.insert_element(ov, root_h, -1, edit.val_int(20))
	})

	// 3. `.Bytes` base64 spelling + `.Raw` validation refuses malformed `.Raw` even on local single-node replace!
	testkit.expect_edit(t, json_ops(.Json), `{"b": 1, "r": 2}`, `{"b": "Zm9v", "r": 2}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		raw_bytes := [3]u8{'f', 'o', 'o'}
		_, _ = edit.set_path(ov, {tape.Name("b")}, edit.val_bytes(raw_bytes[:]))
	})
	if doc, berr := json.build(transmute([]u8)string(`{"r": 2}`), .Json, {}, context.allocator); berr == nil {
		defer tape.destroy_document(&doc)
		ov: json.Overlay
		if json.edit_init(&ov, &doc, context.allocator) == nil {
			defer json.edit_destroy(&ov)
			_, _ = edit.set_path(&ov, {tape.Name("r")}, edit.Edit_Value{kind = .Raw, text = "1, 2"})
			_, bad_err := json.commit(&ov, .Json, {}, context.allocator)
			testing.expect(t, bad_err != nil)
		}
	}

	// 4. Explicit `.Json` target overrides `.Jsonc` base format and strips comments!
	if res, ok := testkit.run_edit(t, json_ops(.Jsonc, .Json), "{\n  // drop me\n  \"a\": 1\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_int(2))
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, !strings.contains(string(res.bytes), "drop me"))
		testing.expect(t, .Comment in res.dropped)
	}
}

@(test)
json_edit_foot_comment_replace_dup_reflow_and_splice_doc :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. JSONC container replace (`val_object` and `val_raw`) + `.Comment_Foot` emits valid non-overlapping JSONC.
	foot_src := "{\n  \"a\": {\n    \"old\": 1\n    // old foot\n  }\n}\n"
	if spliced, res, ok := testkit.run_edit_doc(t, json_ops(.Jsonc), foot_src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		vy, _ := edit.new_node(ov, edit.val_int(2))
		ents := [1]edit.Object_Entry{{key = "y", value = vy}}
		ha, _ := edit.set_path(ov, {tape.Name("a")}, edit.val_object(ents[:]))
		testing.expect(t, edit.set_fact(ov, ha, .Comment_Foot, {"new foot"}, padded = true) == nil)
	}); ok {
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "\"y\": 2"))
		testing.expect(t, strings.contains(got, "// new foot"))
		testing.expect(t, !strings.contains(got, "// old foot"))
	}
	if res2, ok := testkit.run_edit(t, json_ops(.Jsonc), foot_src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ha2, _ := edit.set_path(ov, {tape.Name("a")}, edit.Edit_Value{kind = .Raw, text = "{\n    \"z\": 3\n  }"})
		testing.expect(t, edit.set_fact(ov, ha2, .Comment_Foot, {"raw foot"}, padded = true) == nil)
	}); ok {
		defer edit.destroy_commit_result(&res2)
		testing.expect(t, strings.contains(string(res2.bytes), "// raw foot"))
		expect_json_rebuild(t, res2.bytes, .Jsonc)
	}
	// R1-C7: `.Raw` ending in trailing comment records `.Comment_Foot` in `dropped`.
	if rc7, ok := testkit.run_edit(t, json_ops(.Jsonc), foot_src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ha, _ := edit.set_path(ov, {tape.Name("a")}, edit.Edit_Value{kind = .Raw, text = `{ "z": 3 } /* tail */`})
		testing.expect(t, edit.set_fact(ov, ha, .Comment_Foot, {"raw foot"}) == nil)
	}); ok {
		defer edit.destroy_commit_result(&rc7)
		testing.expect(t, .Comment_Foot in rc7.dropped)
	}
	// R1-C1: replacing `.Comment_Foot` on same line as `}` emits `/* ... */` so `}` is not swallowed.
	if rc1, ok := testkit.run_edit(t, json_ops(.Jsonc), "{\n  \"a\": 1\n  /* old */ }", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect(t, edit.set_fact(ov, rh, .Comment_Foot, {"new"}, padded = true) == nil)
	}); ok {
		defer edit.destroy_commit_result(&rc1)
		testing.expect(t, strings.contains(string(rc1.bytes), "/* new */"))
		expect_json_rebuild(t, rc1.bytes, .Jsonc)
	}

	// 2. JSONC duplicate-key reflow + `.Comment_Foot` does NOT produce overlapping splices.
	if res, ok := testkit.run_edit(t, json_ops(.Jsonc), "{\n  \"x\": 1,\n  \"x\": 2\n  // old foot\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("x")}, edit.val_int(99))
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.set_fact(ov, root_h, .Comment_Foot, {"new foot"}, padded = true) == nil)
	}, {reflow = true}); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "\"x\": 99"))
		testing.expect(t, strings.contains(got, "// new foot"))
		testing.expect(t, len(res.rewritten) > 0)
		expect_json_rebuild(t, res.bytes, .Jsonc)
	}

	// 3. Multi-splice incremental `commit_document` (zero leak, non-fallback incremental splice parity).
	if spliced, res, ok := testkit.run_edit_doc(t, json_ops(.Json), `{"a": 1, "b": "hi", "c": [1, 2]}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_int(100))
		_, _ = edit.set_path(ov, {tape.Name("b")}, edit.val_string("world"))
	}); ok {
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		fresh, ferr := json.build(res.bytes, .Json, {}, context.allocator)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
		testing.expect_value(t, string(res.bytes), `{"a": 100, "b": "world", "c": [1, 2]}`)
	}

	// 4. JSONC reorder fallback to `emit_json_reflow` must not duplicate head/inline `.Comment` splices.
	if res, ok := testkit.run_edit(t, json_ops(.Jsonc), "{\n  // old head\n  \"a\": {} // old inline\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		an, ap := tape.member(tape.Reader{doc = doc}, tape.ROOT, "a")
		testing.expect_value(t, ap, tape.Presence.Found)
		ha, herr := edit.handle_for_base(ov, an)
		testing.expect(t, herr == nil)
		testing.expect(t, edit.set_fact(ov, ha, .Comment, {"new head"}, padded = true) == nil)
		testing.expect(t, edit.set_fact(ov, ha, .Comment_Inline, {"new inline"}, padded = true) == nil)
		testing.expect(t, edit.set_fact(ov, ha, .Comment_Foot, {"foot note"}, padded = true) == nil)
		_, _ = edit.set_member(ov, ha, "x", edit.val_int(1))
		_, _ = edit.set_member(ov, ha, "y", edit.val_int(2))
		testing.expect(t, edit.reorder(ov, ha, {1, 0}) == nil)
	}, {reflow = true}); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect_value(t, strings.count(got, "// new head"), 1)
		testing.expect_value(t, strings.count(got, "// new inline"), 1)
		testing.expect_value(t, strings.count(got, "// foot note"), 1)
		testing.expect(t, strings.contains(got, "\"y\":2"))
		testing.expect(t, strings.contains(got, "\"x\":1"))
		chk, ck_err := json.build(res.bytes, .Jsonc, {}, context.allocator)
		testing.expect(t, ck_err == nil)
		defer tape.destroy_document(&chk)
		ca, pa := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "a")
		testing.expect_value(t, pa, tape.Presence.Found)
		c, cp, cerr2 := tape.children(tape.Reader{doc = &chk}, ca, context.allocator)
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

	// 1. JSON5 trailing-comma tail delete must drop deleted items' commas without leaving `,,`.
	testkit.expect_edit(t, json_ops(.Json5), `{a: 1, b: 2, c: 3,}`, `{a: 1, b: 2,}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect(t, edit.del_member(ov, rh, "c") == nil)
	})
	testkit.expect_edit(t, json_ops(.Json5), `{a: 1, b: 2, c: 3,}`, `{a: 1,}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect(t, edit.del_member(ov, rh, "c") == nil)
		testing.expect(t, edit.del_member(ov, rh, "b") == nil)
	})

	// 2. Cross-spec comment strip (`.Jsonc` -> `.Json`) alongside container replace, delete, and boundary whitespace.
	if res, ok := testkit.run_edit(t, json_ops(.Jsonc, .Json), `{"a": {/* c */ "x": 1}, "b": 2}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("a")}, edit.val_int(42))
		testing.expect(t, e1 == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{"a": 42, "b": 2}`)
		testing.expect(t, .Comment in res.dropped)
	}
	if res, ok := testkit.run_edit(t, json_ops(.Jsonc, .Json), `{"a": {/* c */ "x": 1}, "b": 2}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.del_member(ov, root_h, "a") == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{"b": 2}`)
		testing.expect(t, .Comment in res.dropped)
	}
	if res, ok := testkit.run_edit(t, json_ops(.Jsonc, .Json), `{"a": 1, /* c */ "b": 2}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.del_member(ov, root_h, "a") == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, !strings.contains(string(res.bytes), "/*"))
		expect_json_rebuild(t, res.bytes, .Json)
	}

	// 3. `.Comment_Inline` before sibling/closing brace uses `/* ... */` (not `//`), and multi-value emits all values.
	if res, ok := testkit.run_edit(t, json_ops(.Jsonc), `{"a": 1, "b": 2}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		an, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, "a")
		bn, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, "b")
		ha, _ := edit.handle_for_base(ov, an)
		hb, _ := edit.handle_for_base(ov, bn)
		testing.expect(t, edit.set_fact(ov, ha, .Comment_Inline, {"note a"}) == nil)
		testing.expect(t, edit.set_fact(ov, hb, .Comment_Inline, {"note b"}) == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "/* note a */"))
		testing.expect(t, strings.contains(got, "/* note b */"))
		testing.expect(t, !strings.contains(got, "//"))
		expect_json_rebuild(t, res.bytes, .Jsonc)
	}
	if res, ok := testkit.run_edit(t, json_ops(.Jsonc), "{\n  \"a\": 1,\n  \"b\": 2\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		an, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(ov, an)
		testing.expect(t, edit.set_fact(ov, ha, .Comment_Inline, {"first", "second"}) == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "/* first */"))
		testing.expect(t, strings.contains(got, "// second"))
		expect_json_rebuild(t, res.bytes, .Jsonc)
	}

	// 4. Multiline tail insert when closing `}` shares the last item's line stays strictly before `}`.
	if res, ok := testkit.run_edit(t, json_ops(.Json5), "{\n  a: 1, }", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect(t, e1 == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		chk, ck_err := json.build(res.bytes, .Json5, {}, context.allocator)
		testing.expect(t, ck_err == nil)
		defer tape.destroy_document(&chk)
		expect_member_span(t, &chk, "b", "2")
	}

	// 5. Block comments containing `*/` refuse with `.Fact_No_Place`, and JSON5 U+2028/U+2029 line comments switch to `/* */`.
	testkit.expect_edit_refusal(t, json_ops(.Json5), `{"a": 1, "b": 2}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		an, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(ov, an)
		testing.expect(t, edit.set_fact(ov, ha, .Comment_Inline, {"bad */ inject"}) == nil)
	}, .Format_Impossible, .Fact_No_Place)
	testkit.expect_edit_refusal(t, json_ops(.Json5), `{"a": 1}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		an, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(ov, an)
		testing.expect(t, edit.set_fact(ov, ha, .Comment_Inline, {"bad\x01ctrl"}) == nil)
	}, .Format_Impossible, .Fact_No_Place)

	if res, ok := testkit.run_edit(t, json_ops(.Json5), "{\n  a: 1\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		an, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(ov, an)
		testing.expect(t, edit.set_fact(ov, ha, .Comment, {"line1\u2028line2"}) == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "/* line1\u2028line2 */"))
		expect_json_rebuild(t, res.bytes, .Json5)
	}

	// 6. >16-member object ignores edited `.Key` handles in `push_edited_base_children` fast branch.
	if res, ok := testkit.run_edit(t, json_ops(.Json), `{"k0":0,"k1":1,"k2":2,"k3":3,"k4":4,"k5":5,"k6":6,"k7":7,"k8":8,"k9":9,"k10":10,"k11":11,"k12":12,"k13":13,"k14":14,"k15":15,"k16":16,"k17":17,"k18":18,"k19":19}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		k0_val, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, "k0")
		k0_key := k0_val - 1
		testing.expect_value(t, doc.nodes[k0_key].role, tape.Role.Key)
		kh, kh_err := edit.handle_for_base(ov, k0_key)
		testing.expect(t, kh_err == nil)
		testing.expect(t, edit.set(ov, kh, edit.val_int(999)) == nil)
		_, e1 := edit.set_path(ov, {tape.Name("k18")}, edit.val_int(180))
		testing.expect(t, e1 == nil)
		ov.has_structural = true
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), `"k0":0`))
		testing.expect(t, strings.contains(string(res.bytes), `"k18":180`))
		expect_json_rebuild(t, res.bytes, .Json)
	}

	// 7. Pre-comma block comment preserved on reorder, empty-container comments preserved on insert, and `.Style` on `.Container_Delta` does not overlap.
	testkit.expect_edit(t, json_ops(.Jsonc), `[1 /* pre-comma */, 2]`, `[2, 1 /* pre-comma */]`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.reorder(ov, root_h, {1, 0}) == nil)
	})
	if res, ok := testkit.run_edit(t, json_ops(.Jsonc), "{\n  // keep\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("a")}, edit.val_int(1))
		testing.expect(t, e1 == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "// keep"))
		testing.expect(t, strings.contains(got, `"a": 1`))
		expect_json_rebuild(t, res.bytes, .Jsonc)
	}
	if res, ok := testkit.run_edit(t, json_ops(.Json5), `{"a": {"x": 1}}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		an, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, "a")
		ha, _ := edit.handle_for_base(ov, an)
		testing.expect(t, edit.set_style(ov, ha, .Single) == nil)
		_, e1 := edit.set_member(ov, ha, "y", edit.val_int(2))
		testing.expect(t, e1 == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), `"y": 2`))
		expect_json_rebuild(t, res.bytes, .Json5)
	}

	// 8. Single-line empty container with block comment preserves comment on insert; OOM returns error without panic.
	testkit.expect_edit(t, json_ops(.Jsonc), `{/* keep */}`, `{"a": 1 /* keep */}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("a")}, edit.val_int(1))
		testing.expect(t, e1 == nil)
	})
	{
		doc, err := json.build(transmute([]u8)string(`{/* keep */}`), .Jsonc)
		defer tape.destroy_document(&doc)
		testing.expect(t, err == nil)
		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc) == nil)
		defer json.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_int(1))
		_, oom_err := json.commit(&ov, .Jsonc, {}, runtime.nil_allocator())
		testing.expect(t, oom_err != nil)
	}
}

@(test)
json_edit_spec_and_target_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, err := json.build(transmute([]u8)string(`{"a": 1}`), .Json, {}, context.allocator)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)
	ov: json.Overlay
	testing.expect(t, json.edit_init(&ov, &doc, context.allocator) == nil)
	defer json.edit_destroy(&ov)
	_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_int(2))
	foreign_fmt := tape.Format{name = "other", id = 200}
	for tc in ([]struct{ spec: Maybe(json.Spec), opts: edit.Options, want: edit.Error }{
		{json.Spec(99), {}, tape.Bad_Option{"spec"}},
		{nil, {target = &foreign_fmt}, tape.Bad_Option{"target"}},
		{.Json, {target = &foreign_fmt}, tape.Bad_Option{"target"}},
	}) {
		_, e1 := json.commit(&ov, tc.spec, tc.opts, context.allocator)
		testing.expect_value(t, e1, tc.want)
		_, _, e2 := json.commit_document(&ov, tc.spec, tc.opts, context.allocator)
		testing.expect_value(t, e2, tc.want)
	}
	// G012-F02: out-of-range Base_Ref on .Jsonc -> .Json must not panic.
	cdoc, _ := json.build(transmute([]u8)string(`{"a": 1}`), .Jsonc)
	defer tape.destroy_document(&cdoc)
	cov: json.Overlay
	_ = json.edit_init(&cov, &cdoc)
	defer json.edit_destroy(&cov)
	_, _ = edit.set_path(&cov, {tape.Name("a")}, edit.val_base_ref(tape.Node_Index(999)))
	br_res, br_err := json.commit(&cov, .Json)
	defer edit.destroy_commit_result(&br_res)
	testing.expect(t, br_err != nil || len(br_res.bytes) > 0)
}

@(test)
json_edit_forwards_budget_depth_above_default :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a document deeper than tape.DEFAULT_DEPTH.
	DEPTH :: tape.DEFAULT_DEPTH + 64
	b := strings.builder_make(0, DEPTH * 2 + 16, context.temp_allocator)
	for _ in 0 ..< DEPTH - 1 { strings.write_byte(&b, '[') }
	strings.write_string(&b, `{"x":1}`)
	for _ in 0 ..< DEPTH - 1 { strings.write_byte(&b, ']') }
	src := transmute([]u8)strings.to_string(b)

	budget := tape.Budget{depth = DEPTH + 256}
	doc, berr := json.build(src, .Json, {budget = budget}, context.allocator)
	testing.expectf(t, berr == nil, "deep build failed: %v", berr)
	defer tape.destroy_document(&doc)

	inner_obj := tape.Node_Index(DEPTH - 1)
	testing.expect_value(t, doc.nodes[inner_obj].kind, tape.Kind.Object)

	// 1. Scalar edit -> fast path + incremental splice_document.
	{
		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, context.allocator) == nil)
		defer json.edit_destroy(&ov)
		xn, xp := tape.member(tape.Reader{doc = &doc}, inner_obj, "x")
		testing.expect_value(t, xp, tape.Presence.Found)
		xh, xerr := edit.handle_for_base(&ov, xn)
		testing.expect(t, xerr == nil)
		testing.expect(t, edit.set(&ov, xh, edit.val_int(42)) == nil)

		sdoc, res, cerr := json.commit_document(&ov, .Json, {budget = budget}, context.allocator)
		testing.expectf(t, cerr == nil, "deep scalar commit_document failed: %v", cerr)
		defer tape.destroy_document(&sdoc)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), `"x":42`))
	}

	// 2. Structural insert -> full validate + full rebuild callback must forward opts.budget.
	{
		ov: json.Overlay
		testing.expect(t, json.edit_init(&ov, &doc, context.allocator) == nil)
		defer json.edit_destroy(&ov)
		oh, oerr := edit.handle_for_base(&ov, inner_obj)
		testing.expect(t, oerr == nil)
		_, merr := edit.set_member(&ov, oh, "y", edit.val_int(99))
		testing.expect(t, merr == nil)

		sdoc, res, cerr := json.commit_document(&ov, .Json, {budget = budget}, context.allocator)
		testing.expectf(t, cerr == nil, "deep structural commit_document failed: %v", cerr)
		defer tape.destroy_document(&sdoc)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), `"y":99`))

		// Default budget (tape.DEFAULT_DEPTH) still rejects this deep document.
		_, _, small_err := json.commit_document(&ov, .Json, {}, context.allocator)
		exc, is_exc := small_err.(tape.Exceeded)
		testing.expect(t, is_exc && exc.kind == .Depth)
		// R1-C4: `.Raw` deeper than DEFAULT_DEPTH forwards `opts.budget`.
		raw_deep := fmt.tprintf("%s1%s", strings.repeat("[", DEPTH, context.temp_allocator), strings.repeat("]", DEPTH, context.temp_allocator))
		_, _ = edit.set_member(&ov, oh, "rd", edit.Edit_Value{kind = .Raw, text = raw_deep})
		rd_res, rd_ok := json.commit(&ov, .Json, {budget = {depth = 2 * DEPTH + 256}})
		testing.expect_value(t, rd_ok, nil)
		defer edit.destroy_commit_result(&rd_res)
		_, rd_fail := json.commit(&ov, .Json, {})
		rde, is_rde := rd_fail.(tape.Exceeded)
		testing.expect(t, is_rde && rde.kind == .Depth)
	}
}

@(test)
json_edit_json5_line_comment_u2028_u2029_terminator :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// U+2028 terminates `//` comment before the comma in JSON5: deleting `a` must find and drop the comma after U+2028.
	if res, ok := testkit.run_edit(t, json_ops(.Json5), "{a: 1 // ls\u2028, b: 2}", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.del_member(ov, root_h, "a") == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		chk, ck_err := json.build(res.bytes, .Json5, {}, context.allocator)
		testing.expectf(t, ck_err == nil, "invalid json5 after delete: %q (%v)", string(res.bytes), ck_err)
		defer tape.destroy_document(&chk)
		_, ap := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "a")
		testing.expect_value(t, ap, tape.Presence.Missing)
		expect_member_span(t, &chk, "b", "2")
	}

	// U+2029 terminates `//` comment before trailing comma: inserting `c` must detect the existing comma after U+2029.
	if res, ok := testkit.run_edit(t, json_ops(.Json5), "{a: 1 // ps\u2029,}", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("c")}, edit.val_int(3))
		testing.expect(t, e1 == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		chk, ck_err := json.build(res.bytes, .Json5, {}, context.allocator)
		testing.expectf(t, ck_err == nil, "invalid json5 after insert: %q (%v)", string(res.bytes), ck_err)
		defer tape.destroy_document(&chk)
		expect_member_span(t, &chk, "c", "3")
	}
}

@(test)
json_edit_direct_scalar_fast_path :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `{"n":1,"f":1,"t":1,"i":1,"u":1,"d":1,"s":1,"sq":1}`
	testkit.expect_edit(
		t,
		json_ops(.Json5),
		src,
		`{"n":null,"f":false,"t":true,"i":-9223372036854775808,"u":18446744073709551615,"d":3.5,"s":"hi \"world\"\n\t\u0001","sq":'it\'s ok'}`,
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			_, _ = edit.set_path(ov, {tape.Name("n")}, edit.val_null())
			_, _ = edit.set_path(ov, {tape.Name("f")}, edit.val_bool(false))
			_, _ = edit.set_path(ov, {tape.Name("t")}, edit.val_bool(true))
			_, _ = edit.set_path(ov, {tape.Name("i")}, edit.val_int(min(i64)))
			_, _ = edit.set_path(ov, {tape.Name("u")}, edit.Edit_Value{kind = .Uint, u = max(u64)})
			_, _ = edit.set_path(ov, {tape.Name("d")}, edit.val_float(3.5))
			_, _ = edit.set_path(ov, {tape.Name("s")}, edit.val_string("hi \"world\"\n\t\x01"))
			hsq, _ := edit.set_path(ov, {tape.Name("sq")}, edit.val_string("it's ok"))
			testing.expect(t, edit.set_style(ov, hsq, .Single) == nil)
		},
	)

	// Non-finite float (+Inf) still refuses cleanly in strict JSON.
	testkit.expect_edit_refusal(t, json_ops(.Json5, .Json), src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("d")}, edit.val_float(math.inf_f64(1)))
	}, .Format_Impossible, .Unspellable_Value)
}

@(test)
json_edit_large_object_container_delta_and_dups :: proc(t: ^testing.T) {
	testkit.deadline(t)
	N_KEYS :: 500

	// 1. 500 unique keys: insert + delete preserves all untouched keys.
	if res, ok := testkit.run_edit(t, json_ops(.Json), build_n_key_json(N_KEYS), proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.del_member(ov, root_h, "k250") == nil)
		_, merr := edit.set_member(ov, root_h, "k_new", edit.val_int(9999))
		testing.expect(t, merr == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		chk, ck_err := json.build(res.bytes, .Json, {}, context.allocator)
		testing.expect(t, ck_err == nil)
		defer tape.destroy_document(&chk)
		_, p250 := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "k250")
		testing.expect_value(t, p250, tape.Presence.Missing)
		expect_member_span(t, &chk, "k_new", "9999")
		expect_member_span(t, &chk, "k499", "499")
	}

	// 2. 500-key object WITH a duplicate key (via escape): container delta detects it and refuses without reflow, succeeds with reflow.
	dup_src := build_n_key_json(N_KEYS, `, "\u006b0": 777`)
	del_k10 :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		dup_root, _ := edit.ensure_root(ov)
		testing.expect(t, edit.del_member(ov, dup_root, "k10") == nil)
	}
	testkit.expect_edit_refusal(t, json_ops(.Json), dup_src, del_k10, .Layout_Conflict, .Layout_Reflow_Needed)
	if ref_res, ok := testkit.run_edit(t, json_ops(.Json), dup_src, del_k10, {reflow = true}); ok {
		defer edit.destroy_commit_result(&ref_res)
		testing.expect(t, len(ref_res.rewritten) > 0)
		chk2, ck2_err := json.build(ref_res.bytes, .Json, {}, context.allocator)
		testing.expect(t, ck2_err == nil)
		defer tape.destroy_document(&chk2)
		expect_member_span(t, &chk2, "k0", "777")
	}
}

// Fast-path bulk scalar replaces on a >64-key object exercise the O(N + K) hash path in `json_fast_has_duplicate_key`
// and O(K) splice emission when no comment strips exist: unique keys, unedited duplicates, and edited duplicates.
@(test)
edit_fast_bulk_replace_large_object_dups :: proc(t: ^testing.T) {
	testkit.deadline(t)
	N_KEYS :: 500
	src := transmute([]u8)build_n_key_json(N_KEYS, `, "\u006b0": 777`)

	doc, berr := json.build(src, .Json, {}, context.allocator)
	testing.expect(t, berr == nil)
	defer tape.destroy_document(&doc)

	ov: json.Overlay
	testing.expect(t, json.edit_init(&ov, &doc, context.allocator) == nil)
	defer json.edit_destroy(&ov)
	for i in 1 ..= 200 {
		key := fmt.tprintf("k%d", i)
		_, serr := edit.set_path(&ov, {tape.Name(key)}, edit.val_int(i64(i + 10_000)))
		testing.expect(t, serr == nil)
	}
	res, cerr := json.commit(&ov, .Json, {}, context.allocator)
	testing.expectf(t, cerr == nil, "bulk replace with unedited dup failed: %v", cerr)
	defer edit.destroy_commit_result(&res)
	chk, ck_err := json.build(res.bytes, .Json, {}, context.allocator)
	testing.expect(t, ck_err == nil)
	defer tape.destroy_document(&chk)
	expect_member_span(t, &chk, "k200", "10200")

	// 2. Editing the duplicated key `k0` alongside other edits must detect the duplicate and refuse without reflow.
	_, serr0 := edit.set_path(&ov, {tape.Name("k0")}, edit.val_int(999))
	testing.expect(t, serr0 == nil)
	_, ref_err := json.commit(&ov, .Json, {}, context.allocator)
	ref, is_ref := ref_err.(edit.Refusal)
	testing.expectf(t, is_ref && ref.kind == .Layout_Reflow_Needed, "expected Layout_Reflow_Needed on edited dup, got %v", ref_err)

	ref_res, ok_err := json.commit(&ov, .Json, {reflow = true}, context.allocator)
	testing.expectf(t, ok_err == nil, "reflow on edited dup failed: %v", ok_err)
	defer edit.destroy_commit_result(&ref_res)
	chk2, ck2_err := json.build(ref_res.bytes, .Json, {}, context.allocator)
	testing.expect(t, ck2_err == nil)
	defer tape.destroy_document(&chk2)
	expect_member_span(t, &chk2, "k0", "999")
}

@(test)
json_edit_preserves_untargeted_escapes_and_compact_single_member_sep :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Untargeted sibling string escapes (`\u00e9\/`) and scientific notation (`1e2`) stay byte-for-byte verbatim.
	testkit.expect_edit(t, json_ops(.Jsonc), "// lead\n{\"b\":1, \"a\":\"\\u00e9\\/\", \"n\":1e2}\n", "// lead\n{\"b\":2, \"a\":\"\\u00e9\\/\", \"n\":1e2}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, serr := edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
		testing.expect_value(t, serr, nil)
	})

	// Single-member compact object uses `,` (no space) and preserves `.Base_Ref` raw escape spelling verbatim.
	testkit.expect_edit(t, json_ops(.Json), `{"a":"x\u00e9y"}`, `{"a":"x\u00e9y","b":"x\u00e9y"}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		an, ap := tape.member(tape.Reader{doc = doc}, tape.ROOT, "a")
		testing.expect_value(t, ap, tape.Presence.Found)
		root_h, rerr := edit.ensure_root(ov)
		testing.expect_value(t, rerr, nil)
		_, serr := edit.set_member(ov, root_h, "b", edit.val_base_ref(an))
		testing.expect_value(t, serr, nil)
	})
}

@(test)
json_edit_regressions_compact_container_empty_indent_and_jsonc_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Adding container to compact / NDJSON object spells compactly without newlines.
	testkit.expect_edit(t, json_ops(.Json), `{"a":1}`, `{"a":1,"b":[1]}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		bh, _ := edit.set_path(ov, {tape.Name("b")}, edit.val_array())
		_, _ = edit.insert_element(ov, bh, -1, edit.val_int(1))
	})
	testkit.expect_edit(t, json_ops(.Json), "{\"a\":1}\n", "{\"a\":[1,2]}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ah, _ := edit.set_path(ov, {tape.Name("a")}, edit.val_array())
		_, _ = edit.insert_element(ov, ah, -1, edit.val_int(1))
		_, _ = edit.insert_element(ov, ah, -1, edit.val_int(2))
	})

	// 2. Container inserted into empty `{}` stays compact on single-line `{}` and inherits parent indent on multiline `{\n  }`.
	insert_ab1 :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		bh, _ := edit.set_path(ov, {tape.Name("a"), tape.Name("b")}, edit.val_array())
		_, _ = edit.insert_element(ov, bh, -1, edit.val_int(1))
	}
	testkit.expect_edit(t, json_ops(.Json), "{\n  \"a\": {}\n}\n", "{\n  \"a\": {\"b\": [1]}\n}\n", insert_ab1)
	testkit.expect_edit(t, json_ops(.Json), "{\n  \"a\": {\n  }\n}\n", "{\n  \"a\": {\n    \"b\": [\n      1\n    ]\n  }\n}\n", insert_ab1)

	// 3. JSONC: tail insert after `//` comment preserves space & comment ownership, deleting+replacing all keys inserts no blank line,
	//    and deleting element 0 in multiline JSONC array deletes its inline comment cleanly and preserves neighbors.
	testkit.expect_edit(t, json_ops(.Jsonc), "{\n  \"a\": 1 // c\n}\n", "{\n  \"a\": 1, // c\n  \"b\": 2\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
	})
	testkit.expect_edit(t, json_ops(.Jsonc), "{\n  \"a\": 1,\n  \"b\": 2\n}\n", "{\n  \"A\": 1,\n  \"B\": 2\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_member(ov, root_h, "a"), nil)
		testing.expect_value(t, edit.del_member(ov, root_h, "b"), nil)
		_, _ = edit.set_member(ov, root_h, "A", edit.val_int(1))
		_, _ = edit.set_member(ov, root_h, "B", edit.val_int(2))
	})
	testkit.expect_edit(
		t,
		json_ops(.Jsonc),
		"{\n  \"list\": [\n    \"a\", // first\n    \"b\", // second\n    \"c\"  // third\n  ]\n}\n",
		"{\n  \"list\": [\n    \"b\", // second\n    \"c\"  // third\n  ]\n}\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			testing.expect_value(t, edit.del_path(ov, {tape.Name("list"), tape.Index(0)}), nil)
		},
	)
}

@(test)
json5_edit_update_preserves_spelling_style :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. JSON5 single-quoted string and hex integer preserve spelling style on replace; strict JSON spells standard double quotes & decimal.
	testkit.expect_edit(t, json_ops(.Json5), `{a: 'hello', h: 0x10, d: "double"}`, `{a: 'hello!', h: 0x11, d: "double!"}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_string("hello!"))
		_, _ = edit.set_path(ov, {tape.Name("h")}, edit.val_int(17))
		_, _ = edit.set_path(ov, {tape.Name("d")}, edit.val_string("double!"))
	})
	testkit.expect_edit(t, json_ops(.Json5, .Json), `{"a": 'hello', "h": 0x10}`, `{"a": "hello!", "h": 17}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_string("hello!"))
		_, _ = edit.set_path(ov, {tape.Name("h")}, edit.val_int(17))
	})

	// 2. Fallbacks (negative/float/type-change) and explicit `.Style` deletion.
	testkit.expect_edit(t, json_ops(.Json5), `{a: 'hello', h: 0x10, b: 'clear', c: 0x20}`, `{a: 42, h: -5, b: "plain", c: 33}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_int(42))
		_, _ = edit.set_path(ov, {tape.Name("h")}, edit.val_int(-5))
		hb, _ := edit.set_path(ov, {tape.Name("b")}, edit.val_string("plain"))
		testing.expect_value(t, edit.del_fact(ov, hb, .Style), nil)
		hc, _ := edit.set_path(ov, {tape.Name("c")}, edit.val_int(33))
		testing.expect_value(t, edit.del_fact(ov, hc, .Style), nil)
	})

	// 3. JSON5 hex integer replaced alongside a comment override keeps `0x...`.
	testkit.expect_edit(t, json_ops(.Json5), "{\n  h: 0x10\n}\n", "{\n  h: 0x11 // note\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		hh, _ := edit.set_path(ov, {tape.Name("h")}, edit.val_int(17))
		testing.expect_value(t, edit.set_fact(ov, hh, .Comment_Inline, {"note"}), nil)
	})
}

@(test)
json_edit_escapes_del_byte_in_keys_and_values :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `{"a":"x","b":"keep\u007f"}`

	// 1. Standard JSON: DEL (`0x7f`) in both edited key and edited value escapes to `\u007f` matching `json.write`.
	if res, ok := testkit.run_edit(t, json_ops(.Json), src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("a")}, edit.val_string("v\x7fw"))
		testing.expect_value(t, e1, nil)
		_, e2 := edit.set_path(ov, {tape.Name("k\x7f")}, edit.val_string("ok"))
		testing.expect_value(t, e2, nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, !strings.contains_any(string(res.bytes), "\x7f"))
		testing.expect(t, strings.contains(string(res.bytes), `"v\u007fw"`))
		testing.expect(t, strings.contains(string(res.bytes), `"k\u007f"`))
	}

	// 2. JSON5 single-quoted value edit + base-string `.Single` style override also escape `0x7f` to `\u007f`.
	if res, ok := testkit.run_edit(t, json_ops(.Json, .Json5), src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ha, e1 := edit.set_path(ov, {tape.Name("a")}, edit.val_string("p\x7fq"))
		testing.expect_value(t, e1, nil)
		testing.expect_value(t, edit.set_style(ov, ha, .Single), nil)
		bn, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, "b")
		hb, e2 := edit.handle_for_base(ov, bn)
		testing.expect_value(t, e2, nil)
		testing.expect_value(t, edit.set_style(ov, hb, .Single), nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, !strings.contains_any(string(res.bytes), "\x7f"))
		testing.expect(t, strings.contains(string(res.bytes), `'p\u007fq'`))
		testing.expect(t, strings.contains(string(res.bytes), `'keep\u007f'`))
	}
}

@(test)
json5_edit_preserves_hex_case_and_prefix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	if res, ok := testkit.run_edit(t, json_ops(.Json5), `{u: 0xFF, p: 0XFF, l: 0xab, s: +0xFF}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("u")}, edit.val_int(254))
		_, _ = edit.set_path(ov, {tape.Name("p")}, edit.val_int(16))
		_, _ = edit.set_path(ov, {tape.Name("l")}, edit.val_int(255))
		_, _ = edit.set_path(ov, {tape.Name("s")}, edit.val_int(254))
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), `{u: 0xFE, p: 0X10, l: 0xff, s: 0xFE}`)
		testkit.expect_edit(t, json_ops(.Json5), string(res.bytes), `{u: 0xFE, p: 0XFF, l: 0xff, s: 0xFE}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			_, _ = edit.set_path(ov, {tape.Name("p")}, edit.val_int(255))
		})
	}
	testkit.expect_edit(t, json_ops(.Json5), "{\n  h: 0xFF,\n  c: 0xDEAD\n}\n", "{\n  h: 0xFF,\n  c: 0xBEEF // tag\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("h")}, edit.val_int(16))
		_, _ = edit.set_path(ov, {tape.Name("h")}, edit.val_int(255))
		hc, _ := edit.set_path(ov, {tape.Name("c")}, edit.val_int(0xBEEF))
		testing.expect_value(t, edit.set_fact(ov, hc, .Comment_Inline, {"tag"}), nil)
	})
	testkit.expect_edit(t, json_ops(.Json5), "{a: 0X10, b: 0x10, c: 0xaa}\n", "{a: 0XFF, b: 0xFF, c: 0xaa}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_int(255))
		_, _ = edit.set_path(ov, {tape.Name("b")}, edit.val_int(255))
	})
	testkit.expect_edit(t, json_ops(.Json5), "[0x10, 0xAB]\n", "[0xFF, 0xAB]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Index(0)}, edit.val_int(255))
	})
}

@(test)
json_edit_preserves_inline_comment_spacing :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. JSONC preserves wide space gap between comma/value and inline comment on rewrite.
	testkit.expect_edit(t, json_ops(.Jsonc), "{\n  \"a\": 1,   // keep\n  \"b\": 2\n}\n", "{\n  \"a\": 9,   // keep\n  \"b\": 2\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ha, _ := edit.set_path(ov, {tape.Name("a")}, edit.val_int(9))
		testing.expect_value(t, edit.set_fact(ov, ha, .Comment_Inline, {"keep"}), nil)
	})

	// 2. JSON5 preserves multi-space and tab gaps before inline comments.
	testkit.expect_edit(t, json_ops(.Json5), "{\n  a: 1,   // note\n  b: 2,\t\t// tab\n}\n", "{\n  a: 10,   // note\n  b: 20,\t\t// updated\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ha, _ := edit.set_path(ov, {tape.Name("a")}, edit.val_int(10))
		testing.expect_value(t, edit.set_fact(ov, ha, .Comment_Inline, {"note"}), nil)
		hb, _ := edit.set_path(ov, {tape.Name("b")}, edit.val_int(20))
		testing.expect_value(t, edit.set_fact(ov, hb, .Comment_Inline, {"updated"}), nil)
	})
}

@(test)
json_edit_empty_root_compact_spacing :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Compact `{}` root with nested object insertion uses consistent compact `:` spacing.
	testkit.expect_edit(t, json_ops(.Json), `{}`, `{"a":{"b":{"c":1}}}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		c_val, _ := edit.new_node(ov, edit.val_int(1))
		c_entries := [1]edit.Object_Entry{{key = "c", value = c_val}}
		b_val, _ := edit.new_node(ov, edit.val_object(c_entries[:]))
		b_entries := [1]edit.Object_Entry{{key = "b", value = b_val}}
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_object(b_entries[:]))
	}, {indent = 2})

	// 2. Compact `{}\n` and `[]` roots stay compact across multiple insertions, while spaced `{"x": {}}` keeps `: `.
	testkit.expect_edit(t, json_ops(.Json), "{}\n", "{\"a\":1,\"b\":2}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_int(1))
		_, _ = edit.set_path(ov, {tape.Name("b")}, edit.val_int(2))
	}, {indent = 2})
	testkit.expect_edit(t, json_ops(.Json), `[]`, `[1,2]`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		_, _ = edit.insert_element(ov, rh, -1, edit.val_int(1))
		_, _ = edit.insert_element(ov, rh, -1, edit.val_int(2))
	}, {indent = 2})
	testkit.expect_edit(t, json_ops(.Json), `{"x": {}}`, `{"x": {"a": 1}}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("x"), tape.Name("a")}, edit.val_int(1))
	})

	// 3. String payloads containing `", "` or `": "` do not fool compact empty-container layout detection,
	//    and negative JSON5 hex `-0xFF` keeps hex style and uppercase case on replacement.
	testkit.expect_edit(t, json_ops(.Json), `{"msg":"hello, world: ok","items":[]}`, `{"msg":"hello, world: ok","items":[1,2]}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		in_idx, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, "items")
		ih, _ := edit.handle_for_base(ov, in_idx)
		_, _ = edit.insert_element(ov, ih, -1, edit.val_int(1))
		_, _ = edit.insert_element(ov, ih, -1, edit.val_int(2))
	})
	testkit.expect_edit(t, json_ops(.Json5), `{a: -0xFF}`, `{a: 0xFE}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_int(254))
	})
}

@(test)
edit_layout_and_dups_oom_and_tail_insert :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Empty multiline container insert under OOM fails cleanly without corrupting layout.
	{
		doc, berr := json.build(transmute([]u8)string("{\n}\n"))
		defer tape.destroy(&doc)
		testing.expect_value(t, berr, nil)

		ov: json.Overlay
		testing.expect_value(t, json.edit_init(&ov, &doc), nil)
		defer json.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("k")}, edit.val_int(7))
		testing.expect_value(t, serr, nil)

		for limit in 0 ..= 6 {
			fa := testkit.Failing{backing = context.allocator, fail_at = limit, sticky = true}
			res, cerr := json.commit(&ov, .Json, {}, testkit.failing_allocator(&fa))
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
	testkit.expect_edit(t, json_ops(.Json5), "{a: 'hello', h: 0x10, sh: +0x10, d: 42}\n", "{a: \"hello\", h: 16, sh: 16, d: 42}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		for name in ([?]string{"a", "h", "d"}) {
			bn, p := tape.member(tape.Reader{doc = doc}, tape.ROOT, name)
			testing.expect_value(t, p, tape.Presence.Found)
			h, herr := edit.handle_for_base(ov, bn)
			testing.expect_value(t, herr, nil)
			testing.expect_value(t, edit.del_fact(ov, h, .Style), nil)
		}
		sh_n, sp := tape.member(tape.Reader{doc = doc}, tape.ROOT, "sh")
		testing.expect_value(t, sp, tape.Presence.Found)
		sh_h, sherr := edit.handle_for_base(ov, sh_n)
		testing.expect_value(t, sherr, nil)
		testing.expect_value(t, edit.set_style(ov, sh_h, .None), nil)
	})
	// R1-C8: unsupported `.Style` on non-.Json5 / ancestor scalar drops `.Style` with unchanged bytes.
	if rs, ok := testkit.run_edit(t, json_ops(.Json), `{"s":"hi"}`, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		bn, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, "s")
		h, _ := edit.handle_for_base(ov, bn)
		testing.expect_value(t, edit.set_style(ov, h, .Single), nil)
	}); ok {
		defer edit.destroy_commit_result(&rs)
		testing.expect(t, .Style in rs.dropped && string(rs.bytes) == `{"s":"hi"}`)
	}
}

@(private = "file")
build_commented_int_array :: proc(n: int, multiline: bool) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "[\n" if multiline else "[")
	for i in 0 ..< n {
		if !multiline && i > 0 { strings.write_string(&b, ", ") }
		if multiline { fmt.sbprintf(&b, "  // head%d\n  %d, // inline%d\n", i, i, i) } else { fmt.sbprintf(&b, "/*c%d*/ %d", i, i) }
	}
	strings.write_string(&b, "]\n" if multiline else "]")
	return strings.to_string(b)
}

@(private = "file")
Permute_Case :: struct {
	src, path: string,
	order:     []u32,
	want:      string,
}

@(private = "file")
permute_jsonc_case :: proc(t: ^testing.T, c: Permute_Case, loc := #caller_location) {
	c_local := c
	if res, ok := testkit.run_edit(t, json_ops(.Jsonc), c.src, &c_local, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document, user: rawptr) {
		pc := (^Permute_Case)(user)
		target := tape.ROOT
		if pc.path != "" {
			target, _ = tape.member(tape.Reader{doc = doc}, tape.ROOT, pc.path)
		}
		h, herr := edit.handle_for_base(ov, target)
		testing.expect(t, herr == nil)
		testing.expectf(t, edit.reorder(ov, h, pc.order) == nil, "reorder %q", pc.src)
	}, loc = loc); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), c.want, loc = loc)
		expect_json_rebuild(t, res.bytes, .Jsonc, loc = loc)
	}
}

// AB-12/W0-5 audit: a same-line block comment before the first item is that item's `.Comment`
// head fact. When the item moves off the first slot in a single-line container, emitting the
// chunk after `, ` would reattach the comment to the preceding item as `.Comment_Inline` on
// reparse; the reorder must put the head comment on its own line so it stays the item's head.
@(test)
json_edit_permute_singleline_first_head_comment :: proc(t: ^testing.T) {
	testkit.deadline(t)

	cases := [?]Permute_Case{
		{"[/*c0*/ 0, /*c1*/ 1, /*c2*/ 2]", "", {2, 1, 0}, "[2, 1, /*c2*/\n/*c0*/ 0 /*c1*/]"},
		{"[/*c0*/ 0, /*c1*/ 1, /*c2*/ 2]", "", {1, 2, 0}, "[1, /*c2*/ 2,\n/*c0*/ 0 /*c1*/]"},
		{"[/*c0*/ 0, /*c1*/ 1, /*c2*/ 2]", "", {2, 0, 1}, "[2,\n/*c0*/ 0, /*c1*/ 1 /*c2*/]"},
		{"{/*ca*/ \"a\": 0, /*cb*/ \"b\": 1, /*cc*/ \"c\": 2}", "", {2, 1, 0}, "{\"c\": 2, \"b\": 1, /*cc*/\n/*ca*/ \"a\": 0 /*cb*/}"},
		// Item stays first: no newline is introduced.
		{"[/*c0*/ 0, /*c1*/ 1, /*c2*/ 2]", "", {0, 2, 1}, "[/*c0*/ 0, /*c1*/ 2, 1 /*c2*/]"},
		// Nested container: bytes outside the permuted array are untouched.
		{"{\"arr\": [/*c0*/ 0, /*c1*/ 1], \"tail\": 9}", "arr", {1, 0}, "{\"arr\": [1,\n/*c0*/ 0 /*c1*/], \"tail\": 9}"},
		// A moved item ending in a `//` comment must be followed by a line break, or the
		// comment swallows the next item and the closing bracket.
		{"[0, 1, 2 // inline2\n]", "", {2, 0, 1}, "[2, // inline2\n0, 1\n]"},
		{"[0, // inline0\n1, 2]", "", {1, 2, 0}, "[1, 2, 0 // inline0\n]"},
	}
	for c, i in cases {
		permute_jsonc_case(t, c)
		_ = i
	}
	// R1-C2: reordering preserves 2nd+ inline comments after comma.
	permute_jsonc_case(t, {"[1, /* a */ /* b */\n 2]", "", {1, 0}, "[2, 1 /* a */ /* b */]"})

	// Fanout 64, single-line: reverse keeps `/*c0*/` as the head of `0` (last slot, own line).
	res64, ok64 := testkit.run_edit(t, json_ops(.Jsonc), build_commented_int_array(64, false), proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		order := make([]u32, 64, context.temp_allocator)
		for i in 0 ..< 64 { order[i] = u32(63 - i) }
		testing.expect(t, edit.reorder(ov, root_h, order) == nil)
	})
	if ok64 {
		defer edit.destroy_commit_result(&res64)
		got := string(res64.bytes)
		testing.expect(t, strings.has_suffix(got, "\n/*c0*/ 0 /*c1*/]"))
		testing.expect(t, strings.count(got, "/*c0*/") == 1)
		chk, berr := json.build(res64.bytes, .Jsonc, {}, context.allocator)
		testing.expect(t, berr == nil)
		defer tape.destroy_document(&chk)
		expect_head_comment(t, &chk, 63, "0", "/*c0*/")
	}
}

// AB-12/W0-5 guard: multiline JSONC reorder (fanout 16) already keeps head and inline
// comments with their items byte-for-byte; the single-line fix above must not disturb it.
@(test)
json_edit_permute_multiline_corpus_guard :: proc(t: ^testing.T) {
	testkit.deadline(t)
	N :: 16
	want := strings.builder_make(context.temp_allocator)
	strings.write_string(&want, "[\n")
	for i := N - 1; i >= 0; i -= 1 {
		fmt.sbprintf(&want, "  // head%d\n  %d%s // inline%d\n", i, i, "" if i == 0 else ",", i)
	}
	strings.write_string(&want, "]\n")

	testkit.expect_edit(t, json_ops(.Jsonc), build_commented_int_array(N, true), strings.to_string(want), proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		order := make([]u32, N, context.temp_allocator)
		for i in 0 ..< N { order[i] = u32(N - 1 - i) }
		testing.expect(t, edit.reorder(ov, root_h, order) == nil)
	})
}

@(test)
json_edit_sibling_quote_style_and_root_header_delete :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Task 1: JSON5 inserting a string into a single-quoted object inherits `'...'`; explicit `.Double` overrides it.
	testkit.expect_edit(t, json_ops(.Json5), "{\n  a: 'one',\n  b: 'two',\n}\n", "{\n  a: 'one',\n  b: 'two',\n  c: 'three',\n  d: \"four\",\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		_, e1 := edit.insert_member(ov, rh, -1, "c", edit.val_string("three"))
		hd, e2 := edit.insert_member(ov, rh, -1, "d", edit.val_string("four"))
		testing.expect(t, e1 == nil && e2 == nil)
		testing.expect_value(t, edit.set_style(ov, hd, .Double), nil)
	})

	// Task 2: Deleting item 0 preserves top-of-root `//` file-header pragmas and blank-line-separated comments.
	testkit.expect_edit(t, json_ops(.Jsonc), "{\n  // file header\n  \"a\": 1,\n  \"b\": 2\n}\n", "{\n  // file header\n  \"b\": 2\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_member(ov, rh, "a"), nil)
	})
	testkit.expect_edit(t, json_ops(.Jsonc), "{\n  /* banner */\n\n  \"a\": 1,\n  \"b\": 2\n}\n", "{\n  /* banner */\n\n  \"b\": 2\n}\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_member(ov, rh, "a"), nil)
	})
	// Contiguous inline `/*c0*/` comment on item 0 stays attached when reordering single-line arrays (verified above).
	permute_jsonc_case(t, {"[/*c0*/ 0, 1]", "", {1, 0}, "[1,\n/*c0*/ 0]"})
}

@(test)
jsonc_reflow_duplicate_key_does_not_duplicate_root_foot :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Post-root foot comment after `}` must appear once after `}`, never duplicated inside `}`.
	{
		src := "{\n  \"a\": 1,\n  \"dup\": 1,\n  \"dup\": 2\n}\n// foot\n"
		doc, berr := json.build(transmute([]u8)src, .Jsonc, {dups = .All})
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)

		rh, rerr := edit.ensure_root(&ov)
		testing.expect_value(t, rerr, nil)
		_, derr := edit.set_member(&ov, rh, "dup", edit.val_int(9))
		testing.expect_value(t, derr, nil)

		res, cerr := json.commit(&ov, .Jsonc, {reflow = true})
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)

		want := "{\n  \"a\": 1,\n  \"dup\": 9\n}\n// foot\n"
		testing.expect_value(t, string(res.bytes), want)
		expect_json_rebuild(t, res.bytes, .Jsonc)
	}

	// 2. Inside-root foot comment stays inside `}`, while post-root foot comment stays outside `}` without duplication.
	{
		src := "{\n  \"a\": 1,\n  \"dup\": 1,\n  \"dup\": 2\n  // inside\n}\n// outside\n"
		doc, berr := json.build(transmute([]u8)src, .Jsonc, {dups = .All})
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)

		rh, _ := edit.ensure_root(&ov)
		_, derr := edit.set_member(&ov, rh, "dup", edit.val_int(9))
		testing.expect_value(t, derr, nil)

		res, cerr := json.commit(&ov, .Jsonc, {reflow = true})
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)

		got := string(res.bytes)
		testing.expect_value(t, strings.count(got, "// inside"), 1)
		testing.expect_value(t, strings.count(got, "// outside"), 1)
		testing.expectf(t, strings.has_suffix(got, "}\n// outside\n"), "got=%q", got)
		expect_json_rebuild(t, res.bytes, .Jsonc)
	}

	// 3. Reflow and root replace with `.Comment_Foot` override delete old post-root foot comment after `}`.
	{
		// 3a: duplicate-key reflow with `.Comment_Foot` override replaces old post-root foot.
		src := "{\n  \"a\": 1,\n  \"dup\": 1,\n  \"dup\": 2\n}\n// old foot\n"
		doc, berr := json.build(transmute([]u8)src, .Jsonc, {dups = .All})
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		ov: edit.Overlay
		testing.expect_value(t, edit.init(&ov, &doc), nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		_, _ = edit.set_member(&ov, rh, "dup", edit.val_int(9))
		testing.expect_value(t, edit.set_fact(&ov, rh, .Comment_Foot, {"new foot"}, padded = true), nil)
		res, cerr := json.commit(&ov, .Jsonc, {reflow = true})
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, !strings.contains(got, "old foot"), got)
		testing.expect_value(t, strings.count(got, "// new foot"), 1)
		expect_json_rebuild(t, res.bytes, .Jsonc)
	}
	{
		// 3b: root replace with `.Comment_Foot` override (set and delete) strips old post-root foot.
		src := "{\n  \"a\": 1\n}\n// old foot\n"
		doc, berr := json.build(transmute([]u8)src, .Jsonc, {})
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov1: edit.Overlay
		testing.expect_value(t, edit.init(&ov1, &doc), nil)
		defer edit.destroy(&ov1)
		rh1, _ := edit.ensure_root(&ov1)
		testing.expect_value(t, edit.set(&ov1, rh1, edit.val_object()), nil)
		_, _ = edit.set_member(&ov1, rh1, "b", edit.val_int(2))
		testing.expect_value(t, edit.set_fact(&ov1, rh1, .Comment_Foot, {"fresh foot"}, padded = true), nil)
		res1, cerr1 := json.commit(&ov1, .Jsonc, {})
		testing.expect_value(t, cerr1, nil)
		defer edit.destroy_commit_result(&res1)
		got1 := string(res1.bytes)
		testing.expect(t, !strings.contains(got1, "old foot"), got1)
		testing.expect_value(t, strings.count(got1, "// fresh foot"), 1)
		expect_json_rebuild(t, res1.bytes, .Jsonc)

		ov2: edit.Overlay
		testing.expect_value(t, edit.init(&ov2, &doc), nil)
		defer edit.destroy(&ov2)
		rh2, _ := edit.ensure_root(&ov2)
		testing.expect_value(t, edit.set(&ov2, rh2, edit.val_object()), nil)
		_, _ = edit.set_member(&ov2, rh2, "b", edit.val_int(2))
		testing.expect_value(t, edit.del_fact(&ov2, rh2, .Comment_Foot), nil)
		res2, cerr2 := json.commit(&ov2, .Jsonc, {})
		testing.expect_value(t, cerr2, nil)
		defer edit.destroy_commit_result(&res2)
		got2 := string(res2.bytes)
		testing.expect(t, !strings.contains(got2, "old foot"), got2)
		expect_json_rebuild(t, res2.bytes, .Jsonc)
	}
}
