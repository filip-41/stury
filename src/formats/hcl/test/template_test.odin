package hcl_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:formats/hcl"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(private = "file")
root_member :: proc(doc: ^tape.Document, name: string) -> (tape.Node_Index, bool) {
	r := tape.Reader{doc = doc}
	n, p := tape.member(r, tape.ROOT, name)
	return n, p == .Found
}

@(private = "file")
expect_template_flags :: proc(t: ^testing.T, doc: ^tape.Document, loc := #caller_location) {
	for tc in ([?]struct {
		key:  string,
		live: bool,
	}{
		{"a", true},
		{"b", false},
		{"c", true},
		{"d", false},
		{"e", true},
	}) {
		n, ok := root_member(doc, tc.key)
		testing.expectf(t, ok, "missing key %q", tc.key, loc = loc)
		testing.expectf(t, tape.template_syntax(doc, n) == tc.live, "key %q: want live=%v", tc.key, tc.live, loc = loc)
	}
}

@(private = "file")
edit_set_string_expect :: proc(
	t: ^testing.T,
	src, key, val, fact_val, want: string,
	validate_out: bool,
	alloc: runtime.Allocator,
	loc := #caller_location,
) {
	doc, err := hcl.build(transmute([]u8)src, .Hcl, {}, alloc)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, err, nil, loc = loc)

	ov: hcl.Overlay
	testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil, loc = loc)
	defer hcl.edit_destroy(&ov)
	h, e1 := edit.set_path(&ov, {tape.Name(key)}, edit.val_string(val))
	testing.expect_value(t, e1, nil, loc = loc)
	if len(fact_val) > 0 {
		testing.expect_value(t, edit.set_fact(&ov, h, .Template_Syntax, []string{fact_val}), nil, loc = loc)
	}

	new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
	defer tape.destroy_document(&new_doc)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, cerr, nil, loc = loc)
	testing.expect_value(t, string(res.bytes), want, loc = loc)
	if validate_out {
		testing.expect_value(t, hcl.validate(res.bytes), nil, loc = loc)
	}
}

@(test)
hcl_template_syntax_and_heredoc_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string(`a = "${var.x}"
b = "$${literal}"
c = <<-EOT
  live ${var.x}
EOT
d = <<-EOT
  literal $${x}
EOT
e = "%{if var.on}yes%{else}no%{endif}"
f = {
  "${var.k}" = 1
  "$${literal}" = 2
}
`)
	doc, err := hcl.build(src)
	defer hcl.destroy(&doc)
	testing.expect_value(t, err, nil)
	expect_template_flags(t, &doc)

	out, _, werr := hcl.write(&doc)
	defer delete(out)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, string(out), string(src))
	testing.expect_value(t, hcl.validate(out), nil)

	again, aerr := hcl.build(out)
	defer hcl.destroy(&again)
	testing.expect_value(t, aerr, nil)
	expect_template_flags(t, &again)
}

@(test)
hcl_template_syntax_edit_preserves_and_overrides :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	for tc in ([?]struct {
		src, key, val, fact_val, want: string,
	}{
		// A replacement of a live template value stays live.
		{"a = \"${var.x}\"\n", "a", "${var.y}", "", "a = \"${var.y}\"\n"},
		// Explicitly turning the fact off writes a literal `$${...}`.
		{"a = \"${var.x}\"\n", "a", "${var.y}", "false", "a = \"$${var.y}\"\n"},
		// Explicitly turning the fact on makes a newly assigned string live.
		{"b = \"plain\"\n", "b", "${var.z}", "true", "b = \"${var.z}\"\n"},
	}) {
		edit_set_string_expect(t, tc.src, tc.key, tc.val, tc.fact_val, tc.want, false, alloc)
	}
}

@(test)
hcl_heredoc_marker_collision_falls_back_to_quoted :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	// A preserved native marker (EOT, then FOO) reused in the new body must not close the heredoc early.
	for tc in ([?]struct {
		src, val, want: string,
	}{
		{"a = <<EOT\norig\nEOT\n", "EOT\nbody\n", "a = \"EOT\\nbody\\n\"\n"},
		{"a = <<FOO\norig\nFOO\n", "FOO\nbody\n", "a = \"FOO\\nbody\\n\"\n"},
	}) {
		edit_set_string_expect(t, tc.src, "a", tc.val, "", tc.want, true, alloc)
	}
}

@(test)
hcl_template_syntax_not_carried_onto_replaced_number :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	doc, err := hcl.build(transmute([]u8)string("a = \"${var.x}\"\n"), .Hcl, {}, alloc)
	defer tape.destroy_document(&doc)
	testing.expect_value(t, err, nil)
	a, aok := root_member(&doc, "a")
	testing.expect(t, aok && tape.template_syntax(&doc, a))

	ov: hcl.Overlay
	testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
	defer hcl.edit_destroy(&ov)
	ah, e1 := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(1))
	testing.expect_value(t, e1, nil)
	testing.expect_value(t, edit.set_fact(&ov, ah, .Template_Syntax, []string{"true"}), nil)

	new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
	defer tape.destroy_document(&new_doc)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, cerr, nil)
	testing.expect_value(t, string(res.bytes), "a = 1\n")
	a2, a2ok := root_member(&new_doc, "a")
	testing.expect(t, a2ok && !tape.template_syntax(&new_doc, a2), "template_syntax must not leak onto a number")
}

@(test)
hcl_live_template_escapes_inner_quotes_and_mixed :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Unmodified native HCL live templates with inner quotes, nested braces, mixed `${a} $${b}`, and `\u0008`/`\u000c` round-trip verbatim.
	{
		src := transmute([]u8)string(
			"a = \"${join(\",\", [\"x\", \"y\"])}\"\n" +
			"b = \"${var.a} $${var.b}\"\n" +
			"c = \"\\u0008\\u000c${var.x}\"\n" +
			"d = <<-EOT\n  live ${var.a} and literal $${var.b}\nEOT\n" +
			"m = {\n  \"${var.k}_$${lit}\" = 1\n}\n",
		)
		doc, err := hcl.build(src, .Hcl, {}, alloc)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, err, nil)

		out, _, werr := hcl.write(&doc, .Hcl, {}, alloc)
		defer delete(out, alloc)
		testing.expect_value(t, werr, nil)
		testing.expect_value(t, string(out), string(src))
		testing.expect_value(t, hcl.validate(out, .Hcl, {}, alloc), nil)

		// With `ascii = true`, live template still keeps inner quotes unescaped and escapes `\b`/`\f` as `\u0008`/`\u000c`.
		out_ascii, _, awerr := hcl.write(&doc, .Hcl, {ascii = true}, alloc)
		defer delete(out_ascii, alloc)
		testing.expect_value(t, awerr, nil)
		testing.expect_value(t, hcl.validate(out_ascii, .Hcl, {}, alloc), nil)
		testing.expect(t, strings.contains(string(out_ascii), `a = "${join(",", ["x", "y"])}"`), string(out_ascii))
		testing.expect(t, strings.contains(string(out_ascii), `c = "\u0008\u000c${var.x}"`), string(out_ascii))
	}

	// 2. Edited live template strings: `\b`/`\f` use `\u0008`/`\u000c`, inner `"..."` and `\` in `${...}` are not double-escaped,
	// and mixed `${a} $${b}` stays mixed.
	{
		doc, err := hcl.build(transmute([]u8)string("a = \"${var.x}\"\nb = \"${var.y}\"\nc = \"${var.z}\"\n"), .Hcl, {}, alloc)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, err, nil)

		ov: hcl.Overlay
		testing.expect_value(t, hcl.edit_init(&ov, &doc, alloc), nil)
		defer hcl.edit_destroy(&ov)
		for kv in ([?]struct {
			k, v: string,
		}{
			{"a", "hi\b\f${join(\",\", [\"p\", \"q\"])}"},
			{"b", "${{k = \"a\\nb\"}}"},
			{"c", "quote \"here\" ${var.a} $${var.b}"},
		}) {
			_, e := edit.set_path(&ov, {tape.Name(kv.k)}, edit.val_string(kv.v))
			testing.expect_value(t, e, nil)
		}

		new_doc, res, cerr := hcl.commit_document(&ov, .Hcl, {}, alloc)
		defer tape.destroy_document(&new_doc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, hcl.validate(res.bytes, .Hcl, {}, alloc), nil)
		want := "a = \"hi\\u0008\\u000c${join(\",\", [\"p\", \"q\"])}\"\nb = \"${{k = \"a\\nb\"}}\"\nc = \"quote \\\"here\\\" ${var.a} $${var.b}\"\n"
		testing.expect_value(t, string(res.bytes), want)
	}
}

@(test)
hcl_write_heredoc_ascii_tab_and_spaces_fallback :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	for tc in ([?]struct {
		src, want, decoded: string,
		opts:               hcl.Write_Options,
		check_ascii:        bool,
	}{
		// 1. Non-ASCII heredoc under `ascii = true` falls back to `\uXXXX` quoted string and round-trips identically.
		{"msg = <<-EOT\n  café\nEOT\n", "msg = \"caf\\u00e9\\n\"\n", "", {ascii = true}, true},
		// 2. Indented `<<-` heredoc with `tab = true` falls back to quoted string (tabs would not be stripped by HCL2).
		{"msg = <<-EOT\n  hello\n  world\nEOT\n", "msg = \"hello\\nworld\\n\"\n", "hello\nworld\n", {tab = true}, false},
		// 3. Indented `<<-` heredoc with only space/newline body falls back to quoted string so spaces are not doubled.
		{"msg = <<-EOT\n  \nEOT\n", "msg = \"  \\n\"\n", "  \n", {}, false},
	}) {
		doc, err := hcl.build(transmute([]u8)tc.src, .Hcl, {}, alloc)
		defer tape.destroy_document(&doc)
		testing.expect_value(t, err, nil)

		out, _, werr := hcl.write(&doc, .Hcl, tc.opts, alloc)
		defer delete(out, alloc)
		testing.expect_value(t, werr, nil)
		testing.expect_value(t, string(out), tc.want)
		if tc.check_ascii {
			for b in out {
				testing.expect(t, b < 0x80, string(out))
			}
			testing.expect_value(t, hcl.validate(out, .Hcl, {}, alloc), nil)
		}
		if len(tc.decoded) > 0 {
			rebuilt, rerr := hcl.build(out, .Hcl, {}, alloc)
			defer tape.destroy_document(&rebuilt)
			testing.expect_value(t, rerr, nil)
			mn, mok := root_member(&rebuilt, "msg")
			testing.expect(t, mok)
			buf: [64]u8
			txt, tok := tape.node_text(&rebuilt, mn, buf[:])
			testing.expect(t, tok && txt == tc.decoded, txt)
		}
	}
}
