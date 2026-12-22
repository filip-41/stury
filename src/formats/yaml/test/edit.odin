package yaml_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(private)
yaml_ops :: proc(spec := yaml.Spec.Yaml_1_2) -> testkit.Edit_Ops {
	return {
		ctx = rawptr(uintptr(u8(spec))),
		build = proc(ctx: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return yaml.build(src, yaml.Spec(uintptr(ctx)), {}, a)
		},
		commit = proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
			return yaml.commit(ov, yaml.Spec(uintptr(ctx)), opts, a)
		},
		commit_document = proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
			return yaml.commit_document(ov, yaml.Spec(uintptr(ctx)), opts, a)
		},
	}
}

@(private)
expect_yaml_values_agree :: proc(
	t: ^testing.T, got_bytes: []u8, want_yaml: string, spec := yaml.Spec.Yaml_1_2, label := "", loc := #caller_location,
) {
	rebuilt, rerr := yaml.build(got_bytes, spec)
	defer tape.destroy(&rebuilt)
	testing.expectf(t, rerr == nil, "%s rebuild failed: %v\n%s", label, rerr, string(got_bytes), loc = loc)
	want_doc, werr := yaml.build(transmute([]u8)want_yaml)
	defer tape.destroy(&want_doc)
	testing.expectf(t, werr == nil, "%s want build failed: %v", label, werr, loc = loc)
	testing.expect(t, testkit.values_agree(t, &rebuilt, tape.ROOT, &want_doc, tape.ROOT, {}, label), loc = loc)
}

@(private)
expect_yaml_edit_parity :: proc(
	t: ^testing.T, src, want_yaml: string, mutate: testkit.Edit_Mutate_Proc,
	spec := yaml.Spec.Yaml_1_2, opts := edit.Options{}, want_bytes := "", label := "",
	loc := #caller_location,
) -> (res: edit.Commit_Result, ok: bool) {
	res, ok = testkit.run_edit(t, yaml_ops(spec), src, mutate, opts, loc = loc)
	if !ok { return {}, false }
	if want_bytes != "" {
		testing.expect_value(t, string(res.bytes), want_bytes, loc = loc)
	}
	expect_yaml_values_agree(t, res.bytes, want_yaml, spec, label, loc = loc)
	return res, true
}

@(private = "file")
parse_index :: proc "contextless" (s: string) -> (n: int, ok: bool) {
	if len(s) == 0 || s[0] < '0' || s[0] > '9' { return 0, false }
	for b in transmute([]u8)s { n = n * 10 + int(b - '0') }
	return n, true
}

@(private)
path_steps :: proc(path: string) -> []tape.Step {
	if path == "" { return nil }
	parts := strings.split(path, ".", context.temp_allocator)
	out := make([]tape.Step, len(parts), context.temp_allocator)
	for p, i in parts {
		if n, ok := parse_index(p); ok { out[i] = tape.Index(n) } else { out[i] = tape.Name(p) }
	}
	return out
}

@(private)
base_at :: proc(doc: ^tape.Document, path: string) -> tape.Node_Index {
	cur := tape.ROOT
	if path == "" { return cur }
	r := tape.Reader{doc, nil}
	for p in strings.split(path, ".", context.temp_allocator) {
		if p == "@key" { return cur - 1 }
		if n, ok := parse_index(p); ok { cur, _ = tape.element(r, cur, n) } else { cur, _ = tape.member(r, cur, p) }
	}
	return cur
}

@(private)
Edit_Op :: enum u8 {
	Set_Raw,
	Insert_Raw,
	Remove,
	Fact,
	Unfact,
	Reorder,
}

@(private)
Edit_Rule :: struct {
	src:     string,
	op:      Edit_Op,
	path:    string,
	text:    string,
	key:     string,
	at:      int,
	fact:    tape.Fact_Kind,
	want:    string,
	refused: edit.Refusal_Kind,
}

@(private)
run_rule :: proc(r: Edit_Rule, spec := yaml.Spec.Yaml_1_2, edit_opts := edit.Options{}) -> (out: string, err: edit.Error) {
	doc, berr := yaml.build(transmute([]u8)r.src, spec, {}, context.temp_allocator)
	if berr != nil {
		if f, is_f := berr.(tape.Fault); is_f { return "", f }
		return "", edit.refuse(.Bad_Handle, "parse error")
	}
	ov: yaml.Overlay
	yaml.edit_init(&ov, &doc, context.temp_allocator) or_return
	defer yaml.edit_destroy(&ov)

	target := base_at(&doc, r.path)
	h := edit.handle_for_base(&ov, target) or_return
	switch r.op {
	case .Set_Raw:
		edit.set(&ov, h, edit.Edit_Value{kind = .Raw, text = r.text}) or_return
	case .Insert_Raw:
		if doc.nodes[target].kind == .Object {
			edit.insert_member(&ov, h, r.at, r.key, edit.Edit_Value{kind = .Raw, text = r.text}) or_return
		} else {
			edit.insert_element(&ov, h, r.at, edit.Edit_Value{kind = .Raw, text = r.text}) or_return
		}
	case .Remove:
		parent_path, step := "", r.path
		if dot := strings.last_index_byte(r.path, '.'); dot >= 0 {
			parent_path, step = r.path[:dot], r.path[dot + 1:]
		}
		pnode := base_at(&doc, parent_path)
		ph := edit.handle_for_base(&ov, pnode) or_return
		if doc.nodes[pnode].kind == .Object {
			edit.del_member(&ov, ph, step) or_return
		} else {
			idx, _ := parse_index(step)
			edit.del_element(&ov, ph, idx) or_return
		}
	case .Fact:
		if r.fact == .Style {
			st := tape.Style.None
			switch r.text {
			case "plain":   st = .Plain
			case "single":  st = .Single
			case "double":  st = .Double
			case "literal": st = .Literal
			case "folded":  st = .Folded
			case "flow":    st = .Flow
			case "block":   st = .Block
			}
			edit.set_style(&ov, h, st) or_return
		} else {
			edit.set_fact(&ov, h, r.fact, {r.text}) or_return
		}
	case .Unfact:
		edit.del_fact(&ov, h, r.fact) or_return
	case .Reorder:
		order := make([]u32, len(r.text), context.temp_allocator)
		for b, i in transmute([]u8)r.text { order[i] = u32(b - '0') }
		edit.reorder(&ov, h, order) or_return
	}

	res := yaml.commit(&ov, spec, edit_opts, context.temp_allocator) or_return
	return string(res.bytes), nil
}

@(private)
expect_edit_rules :: proc(t: ^testing.T, rules: []Edit_Rule, spec := yaml.Spec.Yaml_1_2, loc := #caller_location) {
	for r in rules {
		out, err := run_rule(r, spec)
		if r.refused != .None {
			ref, ok := err.(edit.Refusal)
			testing.expectf(t, ok && ref.kind == r.refused, "%q %v %s: got %v, want %v", r.src, r.op, r.path, err, r.refused, loc = loc)
			continue
		}
		testing.expectf(t, err == nil && out == r.want, "%q %v %s %q:\n got %q (%v)\nwant %q", r.src, r.op, r.path, r.text, out, err, r.want, loc = loc)
	}
}

@(test)
scalars_block_scalars_and_indent_preservation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	expect_edit_rules(t, {
		// Inline scalar, comments, EOL, quoted/block replacements.
		{src = "a: 1  # c\nb: 2\n", path = "a", text = "2", want = "a: 2  # c\nb: 2\n"},
		{src = "a: 1\nb: 2", path = "b", text = "'x'", want = "a: 1\nb: 'x'"},
		{src = "- x\n- y\n", path = "1", text = "z", want = "- x\n- z\n"},
		{src = "a:\nb: 1\n", path = "a", text = "2", want = "a: 2\nb: 1\n"},
		{src = "a:\n  1\nb: 2\n", path = "a", text = "3", want = "a:\n  3\nb: 2\n"},
		{src = "--- # c\na: 1\n...\n", path = "a", text = "2", want = "--- # c\na: 2\n...\n"},
		{src = "a: 1\n", path = "", text = "- 1", want = "- 1\n"},
		{src = "a: !!str 1\n", path = "a", text = "x", want = "a: !!str x\n"},
		{src = "a: 1\n", path = "a.@key", text = "b", want = "b: 1\n"},
		{src = "a: 1\n", path = "a.@key", text = "x: y", want = "'x: y': 1\n"},
		{src = "a: |\n  one\n  two\nb: 1\n", path = "a", text = "x", want = "a: x\nb: 1\n"},
		{src = "a: >-\n  one\n  two\nb: 1\n", path = "a", text = "|-\n  x\n  y", want = "a: |-\n  x\n  y\nb: 1\n"},
		{src = "a: 1  # c\nb: 2\n", path = "a", text = "k: 1\nl: 2", want = "a:  # c\n  k: 1\n  l: 2\nb: 2\n"},
		{src = "top:\n    a: 1\n", path = "top.a", text = "k: 1\nl:\n  - 2", want = "top:\n    a:\n        k: 1\n        l:\n          - 2\n"},
		{src = "a:  # c\n  k: 1\n", path = "a", text = "3", want = "a: 3 # c\n"},
		{src = "c: {p: q}\n", path = "c", text = "- 1", want = "c: [1]\n"},
		// Block insertions & deletions preserving custom indents, CRLF, inner foot comments, and outer head comments.
		{src = "a: 1\nb: 2\n", op = .Insert_Raw, at = 2, key = "c", text = "3", want = "a: 1\nb: 2\nc: 3\n"},
		{src = "a: 1\nb: 2\n", op = .Insert_Raw, at = 0, key = "c", text = "3", want = "c: 3\na: 1\nb: 2\n"},
		{src = "top:\n    a: 1\n", op = .Insert_Raw, path = "top", at = 1, key = "b", text = "x", want = "top:\n    a: 1\n    b: x\n"},
		{src = "a: 1\r\nb: 2\r\n", op = .Insert_Raw, at = 2, key = "c", text = "k: v", want = "a: 1\r\nb: 2\r\nc:\r\n  k: v\r\n"},
		{src = "a: 1\n# about b\nb: 2\nc: 3\n", op = .Remove, path = "b", want = "a: 1\nc: 3\n"},
		{src = "a: 1\nb: 2\n# foot\n", op = .Remove, path = "b", want = "a: 1\n# foot\n"},
		{src = "m:\n  a: 1\nn: 2\n", op = .Remove, path = "m.a", want = "m: {}\nn: 2\n"},
		{src = "# outer head\nm:\n  a: 1\nn: 2\n", op = .Remove, path = "m.a", want = "# outer head\nm: {}\nn: 2\n"},
		{src = "l:\n  - 1\n", op = .Remove, path = "l.0", want = "l: []\n"},
		// Flow collections & separators.
		{src = "f: [1, 2, 3]\n", op = .Remove, path = "f.1", want = "f: [1, 3]\n"},
		{src = "f: [1,2]\n", op = .Insert_Raw, path = "f", at = 2, text = "3", want = "f: [1,2,3]\n"},
		{src = "f: [1, 2]\n", op = .Insert_Raw, path = "f", at = 0, text = "0", want = "f: [0, 1, 2]\n"},
		{src = "m: {}\n", op = .Insert_Raw, path = "m", at = 0, key = "a", text = "1", want = "m: {a: 1}\n"},
		{src = "f: { a: 1 }\n", op = .Remove, path = "f.a", want = "f: {}\n"},
		{src = "[\n  1\n]\n", op = .Insert_Raw, at = 1, text = "2", want = "[\n  1,\n  2\n]\n"},
		// Reorders & comments / properties.
		{src = "a: 1 # one\n\n# about b\nb: |\n  x\n  y\n", op = .Reorder, text = "10", want = "# about b\nb: |\n  x\n  y\n\na: 1 # one\n"},
		{src = "f: [1, 2,  3]\n", op = .Reorder, path = "f", text = "210", want = "f: [3, 2,  1]\n"},
		{src = "f: [\n  1, # one\n  2\n  ]\n", op = .Reorder, path = "f", text = "10", want = "f: [\n  2,\n  1 # one\n  ]\n"},
		{src = "a: 1\nb: 2\n", op = .Fact, path = "b", fact = .Comment, text = "note", want = "a: 1\n# note\nb: 2\n"},
		{src = "a: 1\n# old\nb: 2\n", op = .Unfact, path = "b", fact = .Comment, want = "a: 1\nb: 2\n"},
		{src = "a: 1\nb: 2\n", op = .Fact, path = "b", fact = .Comment_Inline, text = "note", want = "a: 1\nb: 2 # note\n"},
		{src = "a: !!str 1\n", op = .Unfact, path = "a", fact = .Tag, want = "a: 1\n"},
		{src = "a:\n  k: 1\n", op = .Fact, path = "a", fact = .Anchor, text = "x", want = "a: &x\n  k: 1\n"},
		{src = "a: &x 1\nb: 2\n", op = .Fact, path = "b", fact = .Alias, text = "x", want = "a: &x 1\nb: *x\n"},
		// Head and inline comment fact parity (add, replace, delete).
		{src = "# top\na: 1 # keep\nb: 2\n", op = .Fact, path = "b", fact = .Comment, text = "about b", want = "# top\na: 1 # keep\n# about b\nb: 2\n"},
		{src = "# top\na: 1\n# old b\nb: 2 # keep\n", op = .Fact, path = "b", fact = .Comment, text = "new b", want = "# top\na: 1\n# new b\nb: 2 # keep\n"},
		{src = "# top\na: 1\n# old b\nb: 2 # keep\n", op = .Unfact, path = "b", fact = .Comment, want = "# top\na: 1\nb: 2 # keep\n"},
		{src = "nested:\n  # head a\n  a: 1\n  b: 2\n", op = .Fact, path = "nested.a", fact = .Comment_Inline, text = "inline a", want = "nested:\n  # head a\n  a: 1 # inline a\n  b: 2\n"},
		{src = "nested:\n  # head a\n  a: 1 # old inline\n  b: 2\n", op = .Fact, path = "nested.a", fact = .Comment_Inline, text = "updated", want = "nested:\n  # head a\n  a: 1 # updated\n  b: 2\n"},
		{src = "nested:\n  # head a\n  a: 1 # old inline\n  b: 2\n", op = .Unfact, path = "nested.a", fact = .Comment_Inline, want = "nested:\n  # head a\n  a: 1\n  b: 2\n"},
	})
}

@(test)
group1_and_group2_refusals_and_reflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Group 1 (`Format_Impossible`): MUST still refuse even when `Options.reflow = true`!
	g1 := []Edit_Rule {
		{src = "a: 1\n", path = "a", text = "bad\n---\ntwo", refused = .Unspellable_Value},
		{src = "a: 1\n", op = .Fact, path = "a", fact = .Comment, text = "bad\x01c", refused = .Fact_No_Place},
	}
	for r in g1 {
		for reflow in ([2]bool{false, true}) {
			_, err := run_rule(r, .Yaml_1_2, {reflow = reflow})
			ref, ok := err.(edit.Refusal)
			testing.expectf(t, ok && ref.group == .Format_Impossible && ref.kind == r.refused, "g1 reflow=%v %q: got %v", reflow, r.src, err)
		}
	}

	// Duplicate-anchor shadowing crossing: `.Layout_Reflow_Needed` when `reflow = false`, reflows when `reflow = true`.
	dup_shadow_rule := Edit_Rule{src = "l:\n  - &x 1\n  - &x 2\nb: *x\n", op = .Reorder, path = "l", text = "10"}
	_, ds_err := run_rule(dup_shadow_rule, .Yaml_1_2, {reflow = false})
	ds_ref, ds_ok := ds_err.(edit.Refusal)
	testing.expectf(t, ds_ok && ds_ref.group == .Layout_Conflict && ds_ref.kind == .Layout_Reflow_Needed, "dup shadow reflow=false: got %v", ds_err)
	_, ds_err_yes := run_rule(dup_shadow_rule, .Yaml_1_2, {reflow = true})
	testing.expectf(t, ds_err_yes == nil, "dup shadow reflow=true: got %v", ds_err_yes)

	// Group 3 (`Alias_Unshare`): refused when `reflow = false`, accepted cleanly when `reflow = true`!
	g3 := []Edit_Rule {
		{src = "a: &x 1\nb: *x\n", path = "a", text = "2"},
		{src = "a: &x\n  k: 1\nb: *x\n", path = "a.k", text = "2"},
		{src = "a: &x\n  k: 1\nb: *x\n", path = "b.k", text = "2"},
		{src = "a: &x\n  k: 1\nb: *x\n", op = .Insert_Raw, path = "b", at = 1, key = "l", text = "2"},
	}
	for r, ri in g3 {
		_, err_no := run_rule(r, .Yaml_1_2, {reflow = false})
		ref, ok := err_no.(edit.Refusal)
		want_kind: edit.Refusal_Kind = .Anchor_Edit_Requires_Reflow if ri < 2 else .Alias_Edit_Requires_Reflow
		testing.expectf(t, ok && ref.group == .Alias_Unshare && ref.kind == want_kind, "g3 no reflow %q: got %v", r.src, err_no)
		_, err_yes := run_rule(r, .Yaml_1_2, {reflow = true})
		testing.expectf(t, err_yes == nil, "g3 reflow %q: got %v", r.src, err_yes)
	}

	// Active `<<` merge: editing an own key succeeds byte-locally without reflow, while editing an inherited/merged key refuses without reflow and succeeds under `reflow = true`.
	own_merge_rule := Edit_Rule{src = "a: &x {k: 1}\nb:\n  <<: *x\n  l: 2\n", path = "b.l", text = "3"}
	mout_own, merr_own := run_rule(own_merge_rule, .Yaml_Merge, {reflow = false})
	testing.expectf(t, merr_own == nil && mout_own == "a: &x {k: 1}\nb:\n  <<: *x\n  l: 3\n", "merge own-key reflow=false: %q (%v)", mout_own, merr_own)
	merge_rule := Edit_Rule{src = "a: &x {k: 1}\nb:\n  <<: *x\n  l: 2\n", path = "b.k", text = "3"}
	_, merr := run_rule(merge_rule, .Yaml_Merge, {reflow = false})
	mref, mok := merr.(edit.Refusal)
	testing.expectf(t, mok && mref.group == .Alias_Unshare && mref.kind == .Alias_Edit_Requires_Reflow, "merge inherited reflow=false: %v", merr)
	mout, merr2 := run_rule(merge_rule, .Yaml_Merge, {reflow = true})
	testing.expectf(t, merr2 == nil && strings.contains(mout, "k: 3"), "merge inherited reflow=true: %q (%v)", mout, merr2)
	_, ok_lit := run_rule({src = "a: 1\nb: \"<<\"\n", path = "a", text = "2"}, .Yaml_Merge)
	testing.expect_value(t, ok_lit, nil)

	// Group 2 (`Layout_Reflow_Needed`): refused without `reflow = true`, rewritten cleanly WITH `reflow = true`!
	g2 := []Edit_Rule {
		{src = "f: [a: 1]\n", op = .Insert_Raw, path = "f.0", at = 1, key = "b", text = "2", refused = .Layout_Reflow_Needed},
		{src = "f: [1, 2]\n", op = .Fact, path = "f.0", fact = .Comment, text = "note", refused = .Layout_Reflow_Needed},
		{src = "f: [1, 2]\n", op = .Fact, path = "f", fact = .Style, text = "block", refused = .Layout_Reflow_Needed},
	}
	for r in g2 {
		_, err_no := run_rule(r, .Yaml_1_2, {reflow = false})
		ref, ok := err_no.(edit.Refusal)
		testing.expectf(t, ok && ref.group == .Layout_Conflict && ref.kind == .Layout_Reflow_Needed, "g2 no reflow %q: %v", r.src, err_no)
		if r.fact == .Style {
			res, ok_r := testkit.run_edit(t, yaml_ops(), r.src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
				fh, _ := edit.handle_for_base(ov, base_at(doc, "f"))
				_ = edit.set_style(ov, fh, .Block)
			}, {reflow = true})
			if ok_r {
				defer edit.destroy_commit_result(&res)
				testing.expect(t, len(res.rewritten) > 0 && strings.contains(string(res.bytes), "- 1"))
				testing.expect_value(t, yaml.validate(res.bytes), nil)
			}
		}
	}
}

@(test)
edit_preserves_quotes_style_and_incremental_commit_document :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	held, jerr := json.build(transmute([]u8)string(`{"k":[1,{"m":null}]}`), .Json)
	defer tape.destroy(&held)
	testing.expect_value(t, jerr, nil)
	held_yaml, _, _ := yaml.write(&held, .Yaml_1_2, {indent = 2}, context.temp_allocator)
	held_str := string(held_yaml)

	new_doc, res, ok := testkit.run_edit_doc(t, yaml_ops(), "d: \"x\"\ns: 'a b'\nf: >\n  old\nj: 1\n", &held_str, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document, user: rawptr) {
		_, _ = edit.set_path(ov, path_steps("d"), edit.val_string("nginx:1.27"))
		_, _ = edit.set_path(ov, path_steps("s"), edit.val_string("it's"))
		_, _ = edit.set_path(ov, path_steps("f"), edit.val_string("new line\n"))
		_, _ = edit.set_path(ov, path_steps("j"), edit.Edit_Value{kind = .Raw, text = (^string)(user)^})
		_, _ = edit.set_path(ov, path_steps("copied"), edit.val_base_ref(base_at(doc, "d")))
	})
	if ok {
		defer tape.destroy(&new_doc)
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "d: \"nginx:1.27\""), got)
		testing.expect(t, strings.contains(got, "s: 'it''s'"), got)
		testing.expect(t, strings.contains(got, "f: >\n  new line"), got)
		testing.expect(t, strings.contains(got, "k:\n"), got)
	}

	// Simple scalar `commit_document` produces `subtree_only` incremental splice matching full `yaml.build`.
	d2, r2, ok2 := testkit.run_edit_doc(t, yaml_ops(), "a: 100\nb:\n  c: hello\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, path_steps("b.c"), edit.val_string("world"))
	})
	if ok2 {
		defer tape.destroy(&d2)
		defer edit.destroy_commit_result(&r2)
		testing.expect(t, len(r2.splices) == 1 && r2.splices[0].subtree_only)
		rebuilt, rb_err := yaml.build(r2.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rb_err)
		testing.expect(t, testkit.values_agree(t, &d2, tape.ROOT, &rebuilt, tape.ROOT, {}, "incremental commit_document"))
	}
}

// Anchors whose aliases are all deleted become editable again.
@(test)
removing_aliases_unfreezes_anchor_for_edits :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	src := "a: &x\n  k: 1\nb: *x\nc: [*x]\nd: 3\n"
	testkit.expect_edit_refusal(t, yaml_ops(), src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, path_steps("a.k"), edit.val_int(2))
		_, _ = edit.set_path(ov, path_steps("b"), edit.val_int(0))
	}, .Alias_Unshare, .Anchor_Edit_Requires_Reflow)

	testkit.expect_edit(t, yaml_ops(), src, "a: &x\n  k: 2\nb: 0\nd: 3\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, path_steps("a.k"), edit.val_int(2))
		_, _ = edit.set_path(ov, path_steps("b"), edit.val_int(0))
		root_h, _ := edit.ensure_root(ov)
		_ = edit.del_member(ov, root_h, "c")
	})
}

@(test)
empty_reorder_dead_ancestor_key_raw_and_oom_regression :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Reorder inserted elements inside previously empty flow `[]` and `{}` without OOB.
	testkit.expect_edit(t, yaml_ops(), "f: []\nm: {}\n", "f: [2, 1]\nm: {b: 2, a: 1}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		fh, _ := edit.handle_for_base(ov, base_at(doc, "f"))
		_, _ = edit.insert_element(ov, fh, 0, edit.val_int(1))
		_, _ = edit.insert_element(ov, fh, 1, edit.val_int(2))
		_ = edit.reorder(ov, fh, {1, 0})
		mh, _ := edit.handle_for_base(ov, base_at(doc, "m"))
		_, _ = edit.insert_member(ov, mh, 0, "a", edit.val_int(1))
		_, _ = edit.insert_member(ov, mh, 1, "b", edit.val_int(2))
		_ = edit.reorder(ov, mh, {1, 0})
	})

	// 2. Post-walk `.Key` rename skipped cleanly when parent/ancestor container is replaced, deleted, or reflowed.
	testkit.expect_edit(t, yaml_ops(), "outer:\n  mid:\n    old: 1\nkeep: 2\n", "outer: 99\nkeep: 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		kh, _ := edit.handle_for_base(ov, base_at(doc, "outer.mid.old.@key"))
		_ = edit.set(ov, kh, edit.val_string("new"))
		outer_h, _ := edit.handle_for_base(ov, base_at(doc, "outer"))
		_ = edit.set(ov, outer_h, edit.val_int(99))
	})

	// 3. `.Raw` `subtree_only` guard on container / flow parent / facted node / empty scalar.
	raw_src := "s: 1\nc: [1]\nf: [1, 2]\nt: !!str 1\ne:\n"
	if d1, r1, ok1 := testkit.run_edit_doc(t, yaml_ops(), raw_src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ch, _ := edit.handle_for_base(ov, base_at(doc, "c"))
		_ = edit.set(ov, ch, edit.Edit_Value{kind = .Raw, text = "2"})
	}); ok1 {
		defer tape.destroy(&d1)
		defer edit.destroy_commit_result(&r1)
		testing.expect(t, len(r1.splices) == 1 && !r1.splices[0].subtree_only)
	}
	d2, r2, ok2 := testkit.run_edit_doc(t, yaml_ops(), raw_src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		for tc in ([?]struct { p, v: string }{{"f.0", "9"}, {"t", "x"}, {"e", "z"}}) {
			h, _ := edit.handle_for_base(ov, base_at(doc, tc.p))
			_ = edit.set(ov, h, edit.Edit_Value{kind = .Raw, text = tc.v})
		}
	})
	if ok2 {
		defer tape.destroy(&d2)
		defer edit.destroy_commit_result(&r2)
		for sp in r2.splices { testing.expect(t, !sp.subtree_only) }
		rb2, _ := yaml.build(r2.bytes)
		defer tape.destroy(&rb2)
		testing.expect(t, testkit.values_agree(t, &d2, tape.ROOT, &rb2, tape.ROOT, {}, "raw commit_document"))
	}

	// Flow->block style reflow on `tape.ROOT` produces valid block YAML cleanly.
	if rres, ok := testkit.run_edit(t, yaml_ops(), "[1, 2]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		_ = edit.set_style(ov, rh, .Block)
	}, {reflow = true}); ok {
		defer edit.destroy_commit_result(&rres)
		testing.expect(t, len(rres.rewritten) > 0 && strings.contains(string(rres.bytes), "- 1"))
		testing.expect_value(t, yaml.validate(rres.bytes), nil)
	}

	// 4. Failing-allocator sweep across `yaml.edit_init`, mutations, and `yaml.commit` (`bad == 0`, zero leaks).
	doc, _ := yaml.build(transmute([]u8)string("a: 1\nb:\n  - 10\n  - 20\nf: [1, 2]\n"))
	defer tape.destroy(&doc)
	sw := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		d := (^tape.Document)(data)
		ov: yaml.Overlay
		if yaml.edit_init(&ov, d, a) != nil { return }
		defer yaml.edit_destroy(&ov)
		if _, err := edit.set_path(&ov, {tape.Name("a")}, edit.val_string("updated")); err != nil { return }
		bh, herr := edit.handle_for_base(&ov, base_at(d, "b"))
		if herr != nil || edit.reorder(&ov, bh, {1, 0}) != nil { return }
		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, a)
		if cerr == nil { edit.destroy_commit_result(&res) }
	}, &doc)
	testing.expectf(t, sw.bad == 0 && sw.refused >= 1, "edit OOM sweep: %v", sw)
}

@(test)
yaml_edit_regressions_splice_order_multiline_comment_flow_null_tags_aliases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Nested + sibling block appends and 3-level EOF appends sort deepest-first.
	testkit.expect_edit(t, yaml_ops(), "a:\n  x: 1\n", "a:\n  x: 1\n  'y': 2\nb:\n  z: 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("a"), tape.Name("y")}, edit.val_int(2))
		testing.expect_value(t, e1, nil)
		bh, e2 := edit.set_path(ov, {tape.Name("b")}, edit.val_object())
		testing.expect_value(t, e2, nil)
		_, e3 := edit.set_member(ov, bh, "z", edit.val_int(1))
		testing.expect_value(t, e3, nil)
	})
	testkit.expect_edit(t, yaml_ops(), "a:\n  b:\n    x: 1\n", "a:\n  b:\n    x: 1\n    'y': 2\n  c: 3\nd: 4\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("d")}, edit.val_int(4))
		_, _ = edit.set_path(ov, {tape.Name("a"), tape.Name("c")}, edit.val_int(3))
		_, _ = edit.set_path(ov, {tape.Name("a"), tape.Name("b"), tape.Name("y")}, edit.val_int(2))
	})

	// 2. Multi-line string preserves trailing inline `#` comment on block header line.
	if res, ok := testkit.run_edit(t, yaml_ops(), "x: foo  # c\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("x")}, edit.val_string("a\nb"))
		testing.expect_value(t, e1, nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "x: |-  # c\n  a\n  b\n")
		chk, ck_err := yaml.build(res.bytes, .Yaml_1_2)
		testing.expect_value(t, ck_err, nil)
		defer tape.destroy_document(&chk)
		xn, xp := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "x")
		testing.expect_value(t, xp, tape.Presence.Found)
		xt, xerr := edit.decode_node_text_tmp(&chk, xn, context.allocator)
		testing.expect_value(t, xerr, nil)
		defer edit.free_tmp_text(xt, context.allocator)
		testing.expect_value(t, xt.text, "a\nb")
	}
	testkit.expect_edit(t, yaml_ops(), "p:\n  x: foo  # c\n  y: 1\n", "p:\n  x: |-  # c\n    a\n    b\n  y: 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("p"), tape.Name("x")}, edit.val_string("a\nb"))
	})

	// 3. Valid alias-heavy YAML builds cleanly without hitting `len(src) + 16` OOM cap, and honors `budget.nodes`.
	{
		src := transmute([]u8)string("a: &a [1,2,3,4,5,6,7,8,9]\nb: [*a,*a,*a,*a,*a,*a,*a,*a]\n")
		doc, berr := yaml.build(src, .Yaml_1_2)
		testing.expectf(t, berr == nil, "alias-heavy build failed: %v", berr)
		defer tape.destroy_document(&doc)
		testing.expect(t, len(doc.nodes) > len(src) + 16)
		_, tight_err := yaml.build(src, .Yaml_1_2, {budget = {nodes = 50}})
		testing.expect(t, tight_err != nil)
		doc2, berr2 := yaml.build(src, .Yaml_1_2, {budget = {nodes = 200}})
		testing.expectf(t, berr2 == nil, "alias-heavy budget.nodes=200 failed: %v", berr2)
		defer tape.destroy_document(&doc2)
	}

	// 4. Flow mapping implicit-null key inserts `: ` instead of corrupting the key.
	testkit.expect_edit(t, yaml_ops(), "{a, b: 1}\n", "{a: X, b: 1}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Name("a")}, edit.val_string("X"))
		testing.expect_value(t, e1, nil)
	})

	// 5. `%YAML 1.2` directive doc preserves verbatim on identity edit and records split cleanly.
	{
		stream := transmute([]u8)string("a: 1\n...\n%YAML 1.2\n---\nb: 2\n")
		rec_r := yaml.records_open(stream, .Concatenated, .Yaml_1_2)
		defer tape.destroy(&rec_r)
		recs: [4]tape.Record
		n := yaml.records_next(&rec_r, recs[:], context.allocator)
		testing.expectf(t, n == 2 && rec_r.err == nil, "records_next n=%d err=%v", n, rec_r.err)
		second := string(stream[recs[1].lo:recs[1].hi])
		testing.expect_value(t, second, "%YAML 1.2\n---\nb: 2\n")
		testkit.expect_edit(t, yaml_ops(), second, second, nil)
	}

	// 6. YAML tags: re-assigning tag (with deleted `.Tag_Number`), quoting `!foo`, copying `!!str`, empty flow tagged scalar.
	testkit.expect_edit(t, yaml_ops(), "r: !foo bar\n", "r: !foo bar\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rn, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, "r")
		rh, _ := edit.handle_for_base(ov, rn)
		testing.expect_value(t, edit.set(ov, rh, edit.val_string("bar")), nil)
		testing.expect_value(t, edit.set_fact(ov, rh, .Tag, {"!foo"}), nil)
		testing.expect_value(t, edit.del_fact(ov, rh, .Tag_Number), nil)
	})
	testkit.expect_edit(t, yaml_ops(), "x: 1\n", "x: '!foo'\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("x")}, edit.val_string("!foo"))
	})
	testkit.expect_edit(t, yaml_ops(), "a: 1\nb: !!str 123\n", "a: 1\nb: !!str 123\nc: !!str 123\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		bn, _ := tape.member(tape.Reader{doc = doc}, tape.ROOT, "b")
		root_h, _ := edit.ensure_root(ov)
		_, _ = edit.set_member(ov, root_h, "c", edit.val_base_ref(bn))
	})
	testkit.expect_edit(t, yaml_ops(), "{a: !!str}\n", "{a: !!str EDITED}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_string("EDITED"))
	})
}

@(test)
yaml_edit_update_preserves_spelling_style :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Quotes, block scalars, and hex/octal integers keep spelling style on replace.
	testkit.expect_edit(
		t,
		yaml_ops(),
		"sq: 'hello'\ndq: \"world\"\nlit: |-\n  one\n  two\nlit1: |-\n  solo\nfld1: >-\n  fold\nhex: 0x10\noct: 0o10\n",
		"sq: 'hello!'\ndq: \"world!\"\nlit: |-\n  one\n  two!\nlit1: |-\n  solo!\nfld1: >-\n  fold!\nhex: 0x11\noct: 0o11\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			_, _ = edit.set_path(ov, {tape.Name("sq")}, edit.val_string("hello!"))
			_, _ = edit.set_path(ov, {tape.Name("dq")}, edit.val_string("world!"))
			_, _ = edit.set_path(ov, {tape.Name("lit")}, edit.val_string("one\ntwo!"))
			_, _ = edit.set_path(ov, {tape.Name("lit1")}, edit.val_string("solo!"))
			_, _ = edit.set_path(ov, {tape.Name("fld1")}, edit.val_string("fold!"))
			_, _ = edit.set_path(ov, {tape.Name("hex")}, edit.val_int(17))
			_, _ = edit.set_path(ov, {tape.Name("oct")}, edit.val_int(9))
		},
	)

	// 2. Incompatible replacements fall back cleanly; explicit `.Style` delete clears, override wins; hex digit case preserved.
	testkit.expect_edit(
		t,
		yaml_ops(),
		"sq: 'hi'\nlit: |-\n  line\nhex: 0x10\noct: 0o10\n",
		"sq: 42\nlit: \"bad\\x01ctrl\"\nhex: -5\noct: 1.5\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			_, _ = edit.set_path(ov, {tape.Name("sq")}, edit.val_int(42))
			_, _ = edit.set_path(ov, {tape.Name("lit")}, edit.val_string("bad\x01ctrl"))
			_, _ = edit.set_path(ov, {tape.Name("hex")}, edit.val_int(-5))
			_, _ = edit.set_path(ov, {tape.Name("oct")}, edit.val_float(1.5))
		},
	)
	testkit.expect_edit(t, yaml_ops(), "a: 'hello'\nb: 'world'\nh: 0x10\n", "a: hello!\nb: \"world!\"\nh: 17\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ha, _ := edit.set_path(ov, {tape.Name("a")}, edit.val_string("hello!"))
		testing.expect_value(t, edit.del_fact(ov, ha, .Style), nil)
		hb, _ := edit.set_path(ov, {tape.Name("b")}, edit.val_string("world!"))
		testing.expect_value(t, edit.set_style(ov, hb, .Double), nil)
		hh, _ := edit.set_path(ov, {tape.Name("h")}, edit.val_int(17))
		testing.expect_value(t, edit.del_fact(ov, hh, .Style), nil)
	})
	testkit.expect_edit(t, yaml_ops(), "hi: 0xFF\nlo: 0xab\n", "hi: 0xFE\nlo: 0xff\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("hi")}, edit.val_int(254))
		_, _ = edit.set_path(ov, {tape.Name("lo")}, edit.val_int(255))
	})

	// 3. Whole-array replacement on a `.Flow` YAML array preserves `.Flow` through `materialize_subtree` and `yaml.write`.
	{
		doc, berr := yaml.build(transmute([]u8)string("arr: [1, 2]\n"), .Yaml_1_2)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		e0, _ := edit.new_node(&ov, edit.val_int(3))
		e1, _ := edit.new_node(&ov, edit.val_int(4))
		elems := [2]edit.Handle{e0, e1}
		_, serr := edit.set_path(&ov, {tape.Name("arr")}, edit.val_array(elems[:]))
		testing.expect_value(t, serr, nil)

		mat, merr := edit.materialize_subtree(&ov, ov.root, tape.ROOT, {flags = {.Dedup_Keys}}, context.allocator)
		testing.expect_value(t, merr, nil)
		defer tape.destroy_document(&mat)
		an, ap := tape.member(tape.Reader{doc = &mat}, tape.ROOT, "arr")
		testing.expect_value(t, ap, tape.Presence.Found)
		testing.expect_value(t, tape.style(&mat, an), tape.Style.Flow)
		out, _, werr := yaml.write(&mat, .Yaml_1_2, {indent = 2}, context.allocator)
		testing.expect_value(t, werr, nil)
		defer delete(out)
		testing.expect_value(t, string(out), "arr: [3, 4]\n")
	}
}

@(test)
flow_mapping_replace_delete_and_root_markers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Replacing all keys in single-line and multiline flow mappings.
	testkit.expect_edit(t, yaml_ops(), "a: {b: 1}\n", "a: {c: 1, d: 2}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ah, _ := edit.handle_for_base(ov, base_at(doc, "a"))
		testing.expect_value(t, edit.del_member(ov, ah, "b"), nil)
		_, _ = edit.set_member(ov, ah, "c", edit.val_int(1))
		_, _ = edit.set_member(ov, ah, "d", edit.val_int(2))
	})
	if res, ok := testkit.run_edit(t, yaml_ops(), "a: {\n  # keep\n  b: 1\n }\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ah, _ := edit.handle_for_base(ov, base_at(doc, "a"))
		testing.expect_value(t, edit.del_member(ov, ah, "b"), nil)
		_, _ = edit.set_member(ov, ah, "c", edit.val_int(7))
	}); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "# keep") && strings.contains(got, "c: 7"), got)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
	}

	// 2. Root replacement preserves `---`, `...`, and `%YAML 1.2` directives and inserts marker space for scalar.
	set_root_b2 :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		v2, _ := edit.new_node(ov, edit.val_int(2))
		entries := [1]edit.Object_Entry{{key = "b", value = v2}}
		testing.expect_value(t, edit.set(ov, rh, edit.val_object(entries[:])), nil)
	}
	for c in ([?]struct { src, want: string }{
		{"---\n", "---\nb: 2\n"},
		{"---\nnull\n...\n", "---\nb: 2\n...\n"},
		{"%YAML 1.2\n---\nnull\n", "%YAML 1.2\n---\nb: 2\n"},
	}) {
		testkit.expect_edit(t, yaml_ops(), c.src, c.want, set_root_b2)
	}
	testkit.expect_edit(t, yaml_ops(), "---\n", "--- 42\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.set(ov, rh, edit.val_int(42)), nil)
	})

	// 3. Flow mapping delete with inline comments (same line succeeds; comment after newline requires reflow).
	for c in ([?]struct { src, key, want: string }{
		{"{a: 1, # c\n b: 2}\n", "a", "{\n b: 2}\n"},
		{"{a: 1, b: 2 # c\n}\n", "b", "{a: 1\n}\n"},
	}) {
		key := c.key
		for reflow in ([?]bool{false, true}) {
			if res, ok := testkit.run_edit(t, yaml_ops(), c.src, &key, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document, user: rawptr) {
				rh, _ := edit.ensure_root(ov)
				testing.expect_value(t, edit.del_member(ov, rh, (^string)(user)^), nil)
			}, {reflow = reflow}); ok {
				defer edit.destroy_commit_result(&res)
				testing.expect_value(t, string(res.bytes), c.want)
				rebuilt, rerr := yaml.build(res.bytes)
				defer tape.destroy(&rebuilt)
				expect_nil(t, rerr)
				_, gone := tape.member({&rebuilt, nil}, tape.ROOT, key)
				testing.expect_value(t, gone, tape.Presence.Missing)
			}
		}
	}
	del_a :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_member(ov, rh, "a"), nil)
	}
	nl_comment := "{a: 1\n , # c\n b: 2}\n"
	testkit.expect_edit_refusal(t, yaml_ops(), nl_comment, del_a, .Layout_Conflict, .Layout_Reflow_Needed)
	if res, ok := testkit.run_edit(t, yaml_ops(), nl_comment, del_a, {reflow = true}); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		_, has_a := tape.member({&rebuilt, nil}, tape.ROOT, "a")
		_, has_b := tape.member({&rebuilt, nil}, tape.ROOT, "b")
		testing.expect(t, has_a == .Missing && has_b == .Found)
	}
}

@(test)
utf8_bom_not_counted_as_indent_column :: proc(t: ^testing.T) {
	testkit.deadline(t)
	BOM :: "\xef\xbb\xbf"
	src := BOM + "a: 1\nb: 2\n"
	testkit.expect_edit(t, yaml_ops(), src, BOM + "a: 1\nb: 2\nc: 3\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		_, serr := edit.set_member(ov, rh, "c", edit.val_int(3))
		testing.expect_value(t, serr, nil)
	})
	testkit.expect_edit(t, yaml_ops(), src, BOM + "a:\n  x: 1\nb: 2\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		xh, _ := edit.new_node(ov, edit.val_int(1))
		_, serr := edit.set_path(ov, {tape.Name("a")}, edit.val_object({{key = "x", value = xh}}))
		testing.expect_value(t, serr, nil)
	})
	testkit.expect_edit(t, yaml_ops(), src, BOM + "c: 3\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_member(ov, rh, "a"), nil)
		testing.expect_value(t, edit.del_member(ov, rh, "b"), nil)
		_, serr := edit.set_member(ov, rh, "c", edit.val_int(3))
		testing.expect_value(t, serr, nil)
	})
	testkit.expect_edit(t, yaml_ops(), src, BOM + "b: 2\na: 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.reorder(ov, rh, {1, 0}), nil)
	})
}

@(test)
yaml_edit_reflow_reports_unshare_events :: proc(t: ^testing.T) {
	testkit.deadline(t)
	check_unshare :: proc(
		t: ^testing.T, spec: yaml.Spec, src: string, opts: edit.Options,
		mutate: testkit.Edit_Mutate_Proc, want_count: int, want_anchor := "", want_path := "", want_detail := "",
		loc := #caller_location,
	) {
		res, ok := testkit.run_edit(t, yaml_ops(spec), src, mutate, opts, loc = loc)
		if !ok { return }
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, len(res.unshared), want_count, loc = loc)
		if want_count == 1 && len(res.unshared) == 1 {
			testing.expect_value(t, res.unshared[0].anchor, want_anchor, loc = loc)
			testing.expect_value(t, res.unshared[0].path, want_path, loc = loc)
			if want_detail != "" {
				testing.expect(t, strings.contains(res.unshared[0].detail, want_detail), res.unshared[0].detail, loc = loc)
			}
		}
	}

	check_unshare(t, .Yaml_1_2, "defaults: &def\n  x: 1\n  y: 2\nservice:\n  cfg: *def\n", {reflow = true}, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, serr := edit.set_path(ov, {tape.Name("service"), tape.Name("cfg"), tape.Name("x")}, edit.val_int(9))
		testing.expect_value(t, serr, nil)
	}, 1, "def", ".service.cfg", "standalone")

	check_unshare(t, .Yaml_1_2, "defaults: &def\n  x: 1\nservice:\n  c1: *def\n  c2: *def\n", {reflow = true}, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, serr := edit.set_path(ov, {tape.Name("defaults"), tape.Name("x")}, edit.val_int(9))
		testing.expect_value(t, serr, nil)
	}, 1, "def", ".defaults", ".service.c1")

	check_unshare(t, .Yaml_1_2, "defaults: &def\n  x: 1\nservice:\n  cfg: *def\n", {edit_anchors = true}, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, serr := edit.set_path(ov, {tape.Name("defaults"), tape.Name("x")}, edit.val_int(9))
		testing.expect_value(t, serr, nil)
	}, 0)

	check_unshare(t, .Yaml_Merge, "base: &b\n  x: 1\n  y: 2\nhost:\n  <<: *b\n  z: 3\n", {reflow = true}, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.del_path(ov, {tape.Name("host"), tape.Name("x")}), nil)
	}, 1, "<<", ".host")
}
