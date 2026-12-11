package yaml_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"
import "stury:formats/yaml"

@(private)
path_steps :: proc(path: string) -> []tape.Step {
	if path == "" {
		return nil
	}
	parts := strings.split(path, ".", context.temp_allocator)
	out := make([]tape.Step, len(parts), context.temp_allocator)
	for p, i in parts {
		if len(p) > 0 && p[0] >= '0' && p[0] <= '9' {
			n := 0
			for b in transmute([]u8)p {
				n = n * 10 + int(b - '0')
			}
			out[i] = tape.Index(n)
		} else {
			out[i] = tape.Name(p)
		}
	}
	return out
}

@(private)
base_at :: proc(doc: ^tape.Document, path: string) -> tape.Node_Index {
	cur := yaml.ROOT
	if path == "" {
		return cur
	}
	r := yaml.Reader{doc, nil}
	for p in strings.split(path, ".", context.temp_allocator) {
		if p == "@key" {
			return cur - 1
		}
		if len(p) > 0 && p[0] >= '0' && p[0] <= '9' {
			n := 0
			for b in transmute([]u8)p {
				n = n * 10 + int(b - '0')
			}
			cur, _ = yaml.element(r, cur, n)
		} else {
			cur, _ = yaml.member(r, cur, p)
		}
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
run_rule :: proc(r: Edit_Rule, spec := yaml.Spec.Yaml_1_2, edit_opts := yaml.Edit_Options{}) -> (out: string, err: yaml.Edit_Error) {
	doc, berr := yaml.build(transmute([]u8)r.src, spec, {}, context.temp_allocator)
	if berr != nil {
		if f, is_f := berr.(tape.Fault); is_f {
			return "", f
		}
		return "", edit.refuse(.Bad_Handle, "parse error")
	}
	ov: yaml.Overlay
	yaml.edit_init(&ov, &doc, context.temp_allocator) or_return
	defer yaml.edit_destroy(&ov)

	target := base_at(&doc, r.path)
	h: yaml.Handle
	h = edit.handle_for_base(&ov, target) or_return
	switch r.op {
	case .Set_Raw:
		edit.set(&ov, h, edit.val_raw(r.text)) or_return
	case .Insert_Raw:
		if doc.nodes[target].kind == .Object {
			edit.insert_member(&ov, h, r.at, r.key, edit.val_raw(r.text)) or_return
		} else {
			edit.insert_element(&ov, h, r.at, edit.val_raw(r.text)) or_return
		}
	case .Remove:
		parent_path := ""
		if dot := strings.last_index_byte(r.path, '.'); dot >= 0 {
			parent_path = r.path[:dot]
			step := r.path[dot + 1:]
			ph := edit.handle_for_base(&ov, base_at(&doc, parent_path)) or_return
			if doc.nodes[base_at(&doc, parent_path)].kind == .Object {
				edit.del_member(&ov, ph, step) or_return
			} else {
				idx := 0
				for b in transmute([]u8)step {
					idx = idx * 10 + int(b - '0')
				}
				edit.del_element(&ov, ph, idx) or_return
			}
		} else {
			ph := edit.handle_for_base(&ov, yaml.ROOT) or_return
			if doc.nodes[yaml.ROOT].kind == .Object {
				edit.del_member(&ov, ph, r.path) or_return
			} else {
				idx := 0
				for b in transmute([]u8)r.path {
					idx = idx * 10 + int(b - '0')
				}
				edit.del_element(&ov, ph, idx) or_return
			}
		}
	case .Fact:
		if r.fact == .Style {
			st := yaml.Style.None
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
		for b, i in transmute([]u8)r.text {
			order[i] = u32(b - '0')
		}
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

		// Block insertions & deletions preserving custom indents, CRLF, inner foot comments, and outer head comments when emptying container!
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
	})
}

@(test)
group1_and_group2_refusals_and_reflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Group 1 (`Format_Impossible`): duplicate-anchor shadowing reorder, invalid raw/comment/UTF-8, >1024B implicit key.
	// MUST still refuse even when `Options.reflow = true`!
	g1 := []Edit_Rule {
		{src = "l:\n  - &x 1\n  - &x 2\nb: *x\n", op = .Reorder, path = "l", text = "10", refused = .Bad_Order},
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

	// Group 3 (`Alias_Unshare`): edits through aliases, anchored nodes with live aliases, and active `<<` merge keys.
	// Refused with `.Alias_Edit_Requires_Reflow` when `reflow = false`, accepted cleanly when `reflow = true`!
	g3 := []Edit_Rule {
		{src = "a: &x 1\nb: *x\n", path = "a", text = "2"},
		{src = "a: &x\n  k: 1\nb: *x\n", path = "a.k", text = "2"},
		{src = "a: &x\n  k: 1\nb: *x\n", path = "b.k", text = "2"},
		{src = "a: &x\n  k: 1\nb: *x\n", op = .Insert_Raw, path = "b", at = 1, key = "l", text = "2"},
	}
	for r in g3 {
		_, err_no := run_rule(r, .Yaml_1_2, {reflow = false})
		ref, ok := err_no.(edit.Refusal)
		testing.expectf(t, ok && ref.group == .Alias_Unshare && ref.kind == .Alias_Edit_Requires_Reflow, "g3 no reflow %q: got %v", r.src, err_no)
		_, err_yes := run_rule(r, .Yaml_1_2, {reflow = true})
		testing.expectf(t, err_yes == nil, "g3 reflow %q: got %v", r.src, err_yes)
	}

	// Active `<<` merge freeze under `.Yaml_Merge` refuses without reflow and succeeds under `reflow = true`.
	merge_rule := Edit_Rule{src = "a: &x {k: 1}\nb:\n  <<: *x\n  l: 2\n", path = "b.l", text = "3"}
	{
		_, merr := run_rule(merge_rule, .Yaml_Merge, {reflow = false})
		ref, ok := merr.(edit.Refusal)
		testing.expectf(t, ok && ref.group == .Alias_Unshare && ref.kind == .Alias_Edit_Requires_Reflow, "merge reflow=false: %v", merr)
		mout, merr2 := run_rule(merge_rule, .Yaml_Merge, {reflow = true})
		testing.expectf(t, merr2 == nil && mout == "a: &x {k: 1}\nb:\n  <<: *x\n  l: 3\n", "merge reflow=true: %q (%v)", mout, merr2)
	}

	// Inactive `<<` literal does NOT block edits.
	_, ok_lit := run_rule({src = "a: 1\nb: \"<<\"\n", path = "a", text = "2"}, .Yaml_Merge)
	testing.expect_value(t, ok_lit, nil)

	// Group 2 (`Layout_Reflow_Needed`): refused without `reflow = true`, rewritten cleanly WITH `reflow = true`!
	g2 := []Edit_Rule {
		{src = "f: [a: 1]\n", op = .Insert_Raw, path = "f.0", at = 1, key = "b", text = "2", refused = .Layout_Reflow_Needed},
		{src = "f: [1, # one\n  2]\n", op = .Reorder, path = "f", text = "10", refused = .Layout_Reflow_Needed},
		{src = "f: [1, 2]\n", op = .Fact, path = "f.0", fact = .Comment, text = "note", refused = .Layout_Reflow_Needed},
		{src = "f: [1, 2]\n", op = .Fact, path = "f", fact = .Style, text = "block", refused = .Layout_Reflow_Needed},
	}
	for r in g2 {
		_, err_no := run_rule(r, .Yaml_1_2, {reflow = false})
		ref, ok := err_no.(edit.Refusal)
		testing.expectf(t, ok && ref.group == .Layout_Conflict && ref.kind == .Layout_Reflow_Needed, "g2 no reflow %q: %v", r.src, err_no)
		// Verify flow->block style reflow produces valid block YAML when `reflow = true`!
		if r.fact == .Style {
			doc, _ := yaml.build(transmute([]u8)r.src)
			defer yaml.destroy(&doc)
			ov: yaml.Overlay
			_ = yaml.edit_init(&ov, &doc)
			defer yaml.edit_destroy(&ov)
			fh, _ := edit.handle_for_base(&ov, base_at(&doc, "f"))
			_ = edit.set_style(&ov, fh, .Block)
			res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = true})
			testing.expect_value(t, cerr, nil)
			defer edit.destroy_commit_result(&res)
			testing.expect(t, len(res.rewritten) > 0 && strings.contains(string(res.bytes), "- 1"))
			testing.expect_value(t, yaml.validate(res.bytes), nil)
		}
	}
}

@(test)
edit_preserves_quotes_style_and_incremental_commit_document :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Preserves existing quote/fold styles & foreign `json` node spelling via `Base_Ref`.
	src := transmute([]u8)string("d: \"x\"\ns: 'a b'\nf: >\n  old\nj: 1\n")
	doc, err := yaml.build(src)
	defer yaml.destroy(&doc)
	expect_nil(t, err)

	held, jerr := json.build(transmute([]u8)string(`{"k":[1,{"m":null}]}`), .Json)
	defer json.destroy(&held)
	testing.expect_value(t, jerr, nil)

	ov: yaml.Overlay
	testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
	defer yaml.edit_destroy(&ov)

	_, _ = edit.set_path(&ov, path_steps("d"), edit.val_string("nginx:1.27"))
	_, _ = edit.set_path(&ov, path_steps("s"), edit.val_string("it's"))
	_, _ = edit.set_path(&ov, path_steps("f"), edit.val_string("new line\n"))
	held_yaml, _, _ := yaml.write(&held, .Yaml_1_2, {indent = 2}, context.temp_allocator)
	_, _ = edit.set_path(&ov, path_steps("j"), edit.val_raw(string(held_yaml)))
	_, _ = edit.set_path(&ov, path_steps("copied"), edit.val_base_ref(base_at(&doc, "d")))

	new_doc, res, cerr := yaml.commit_document(&ov, .Yaml_1_2)
	defer yaml.destroy(&new_doc)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, cerr, nil)
	got := string(res.bytes)
	testing.expect(t, strings.contains(got, "d: \"nginx:1.27\""), got)
	testing.expect(t, strings.contains(got, "s: 'it''s'"), got)
	testing.expect(t, strings.contains(got, "f: >\n  new line"), got)
	testing.expect(t, strings.contains(got, "k:\n"), got)

	// Verify `commit_document` on simple scalar produces `subtree_only` incremental splice matching full `yaml.build`!
	inc_src := transmute([]u8)string("a: 100\nb:\n  c: hello\n")
	inc_doc, _ := yaml.build(inc_src)
	defer yaml.destroy(&inc_doc)
	ov2: yaml.Overlay
	_ = yaml.edit_init(&ov2, &inc_doc)
	defer yaml.edit_destroy(&ov2)
	_, _ = edit.set_path(&ov2, path_steps("b.c"), edit.val_string("world"))
	d2, r2, c2 := yaml.commit_document(&ov2, .Yaml_1_2)
	defer yaml.destroy(&d2)
	defer edit.destroy_commit_result(&r2)
	testing.expect_value(t, c2, nil)
	testing.expect(t, len(r2.splices) == 1 && r2.splices[0].subtree_only)

	rebuilt, rb_err := yaml.build(r2.bytes)
	defer yaml.destroy(&rebuilt)
	expect_nil(t, rb_err)
	testing.expect(t, testkit.values_agree(t, &d2, yaml.ROOT, &rebuilt, yaml.ROOT, {}, "incremental commit_document"))
}

// Anchors whose aliases are all deleted become editable again.
@(test)
removing_aliases_unfreezes_anchor_for_edits :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string("a: &x\n  k: 1\nb: *x\nc: [*x]\nd: 3\n")
	doc, err := yaml.build(src)
	defer yaml.destroy(&doc)
	expect_nil(t, err)

	ov: yaml.Overlay
	_ = yaml.edit_init(&ov, &doc)
	defer yaml.edit_destroy(&ov)
	_, _ = edit.set_path(&ov, path_steps("a.k"), edit.val_int(2))
	_, _ = edit.set_path(&ov, path_steps("b"), edit.val_int(0))

	// Still has `c: [*x]`, so refused without reflow!
	res1, e1 := yaml.commit(&ov, .Yaml_1_2)
	defer edit.destroy_commit_result(&res1)
	r1, ok1 := e1.(edit.Refusal)
	testing.expect(t, ok1 && r1.group == .Alias_Unshare && r1.kind == .Alias_Edit_Requires_Reflow)

	// Delete `c`, now `&x` has zero remaining live aliases!
	root_h, _ := edit.ensure_root(&ov)
	_ = edit.del_member(&ov, root_h, "c")
	res, e2 := yaml.commit(&ov, .Yaml_1_2)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, e2, nil)
	testing.expect_value(t, string(res.bytes), "a: &x\n  k: 2\nb: 0\nd: 3\n")
}

@(test)
empty_reorder_dead_ancestor_key_raw_and_oom_regression :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Reorder inserted elements inside previously empty flow `[]` and `{}` without OOB (`regroup_flow` count==0 guard).
	{
		doc, _ := yaml.build(transmute([]u8)string("f: []\nm: {}\n"))
		defer yaml.destroy(&doc)
		ov: yaml.Overlay
		_ = yaml.edit_init(&ov, &doc)
		defer yaml.edit_destroy(&ov)
		fh, _ := edit.handle_for_base(&ov, base_at(&doc, "f"))
		_, _ = edit.insert_element(&ov, fh, 0, edit.val_int(1))
		_, _ = edit.insert_element(&ov, fh, 1, edit.val_int(2))
		_ = edit.reorder(&ov, fh, {1, 0})

		mh, _ := edit.handle_for_base(&ov, base_at(&doc, "m"))
		_, _ = edit.insert_member(&ov, mh, 0, "a", edit.val_int(1))
		_, _ = edit.insert_member(&ov, mh, 1, "b", edit.val_int(2))
		_ = edit.reorder(&ov, mh, {1, 0})

		res, err := yaml.commit(&ov, .Yaml_1_2)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, string(res.bytes), "f: [2, 1]\nm: {b: 2, a: 1}\n")
	}

	// 2. Post-walk `.Key` rename skipped cleanly when parent/ancestor container is replaced, deleted, or reflowed!
	{
		doc, _ := yaml.build(transmute([]u8)string("outer:\n  mid:\n    old: 1\nkeep: 2\n"))
		defer yaml.destroy(&doc)
		ov: yaml.Overlay
		_ = yaml.edit_init(&ov, &doc)
		defer yaml.edit_destroy(&ov)
		kh, _ := edit.handle_for_base(&ov, base_at(&doc, "outer.mid.old.@key"))
		_ = edit.set(&ov, kh, edit.val_string("new"))
		outer_h, _ := edit.handle_for_base(&ov, base_at(&doc, "outer"))
		_ = edit.set(&ov, outer_h, edit.val_int(99))
		res, err := yaml.commit(&ov, .Yaml_1_2)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, string(res.bytes), "outer: 99\nkeep: 2\n")
	}

	// 3. `.Raw` `subtree_only` guard: disabled on container / flow parent / facted node / empty scalar / multi-line raw;
	// enabled only on un-facted block-parent scalar replaced by inline scalar raw!
	{
		src := transmute([]u8)string("s: 1\nc: [1]\nf: [1, 2]\nt: !!str 1\ne:\n")
		doc, _ := yaml.build(src)
		defer yaml.destroy(&doc)

		// Container replaced by scalar raw -> full rewalk (`subtree_only == false`) and agrees with rebuild!
		ov1: yaml.Overlay
		_ = yaml.edit_init(&ov1, &doc)
		defer yaml.edit_destroy(&ov1)
		ch, _ := edit.handle_for_base(&ov1, base_at(&doc, "c"))
		_ = edit.set(&ov1, ch, edit.val_raw("2"))
		d1, r1, e1 := yaml.commit_document(&ov1, .Yaml_1_2)
		defer yaml.destroy(&d1)
		defer edit.destroy_commit_result(&r1)
		testing.expect(t, e1 == nil && len(r1.splices) == 1 && !r1.splices[0].subtree_only)

		// Flow element & facted scalar & empty node -> not `subtree_only`, exact document match!
		ov2: yaml.Overlay
		_ = yaml.edit_init(&ov2, &doc)
		defer yaml.edit_destroy(&ov2)
		fh, _ := edit.handle_for_base(&ov2, base_at(&doc, "f.0"))
		_ = edit.set(&ov2, fh, edit.val_raw("9"))
		th, _ := edit.handle_for_base(&ov2, base_at(&doc, "t"))
		_ = edit.set(&ov2, th, edit.val_raw("x"))
		eh, _ := edit.handle_for_base(&ov2, base_at(&doc, "e"))
		_ = edit.set(&ov2, eh, edit.val_raw("z"))
		d2, r2, e2 := yaml.commit_document(&ov2, .Yaml_1_2)
		defer yaml.destroy(&d2)
		defer edit.destroy_commit_result(&r2)
		testing.expect_value(t, e2, nil)
		for sp in r2.splices {
			testing.expect(t, !sp.subtree_only)
		}
		rb2, _ := yaml.build(r2.bytes)
		defer yaml.destroy(&rb2)
		testing.expect(t, testkit.values_agree(t, &d2, yaml.ROOT, &rb2, yaml.ROOT, {}, "raw commit_document"))
	}

	// Verify flow->block style reflow on `yaml.ROOT` produces valid block YAML cleanly without dangling splice (`emit_yaml_reflow`)!
	{
		rdoc, _ := yaml.build(transmute([]u8)string("[1, 2]\n"))
		defer yaml.destroy(&rdoc)
		rov: yaml.Overlay
		_ = yaml.edit_init(&rov, &rdoc)
		defer yaml.edit_destroy(&rov)
		rh, _ := edit.ensure_root(&rov)
		_ = edit.set_style(&rov, rh, .Block)
		rres, rcerr := yaml.commit(&rov, .Yaml_1_2, {reflow = true})
		defer edit.destroy_commit_result(&rres)
		testing.expect(t, rcerr == nil && len(rres.rewritten) > 0 && strings.contains(string(rres.bytes), "- 1"))
		testing.expect_value(t, yaml.validate(rres.bytes), nil)
	}

	// 4. Failing-allocator sweep across `yaml.edit_init`, mutations, and `yaml.commit` (`bad == 0`, zero leaks).
	{
		src := transmute([]u8)string("a: 1\nb:\n  - 10\n  - 20\nf: [1, 2]\n")
		doc, _ := yaml.build(src)
		defer yaml.destroy(&doc)
		Sweep_Ctx :: struct {
			doc: ^yaml.Document,
		}
		sweep_edit := proc(data: rawptr, a: runtime.Allocator) {
			sc := (^Sweep_Ctx)(data)
			ov: yaml.Overlay
			if yaml.edit_init(&ov, sc.doc, a) != nil {
				return
			}
			defer yaml.edit_destroy(&ov)
			if _, err := edit.set_path(&ov, {tape.Name("a")}, edit.val_string("updated")); err != nil {
				return
			}
			bh, herr := edit.handle_for_base(&ov, base_at(sc.doc, "b"))
			if herr != nil {
				return
			}
			if edit.reorder(&ov, bh, {1, 0}) != nil {
				return
			}
			res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, a)
			if cerr == nil {
				edit.destroy_commit_result(&res)
			}
		}
		sc := Sweep_Ctx{&doc}
		sw := testkit.sweep_failures(sweep_edit, &sc)
		testing.expectf(t, sw.bad == 0 && sw.refused >= 1, "edit OOM sweep: %v", sw)
	}
}

@(test)
yaml_edit_regressions_splice_order_multiline_comment_flow_null_tags_aliases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. HIGH 1: appending to last nested block alongside sibling container keeps child under its block.
	{
		src := transmute([]u8)string("a:\n  x: 1\n")
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("a"), tape.Name("y")}, edit.val_int(2))
		testing.expect_value(t, e1, nil)
		bh, e2 := edit.set_path(&ov, {tape.Name("b")}, edit.val_object())
		testing.expect_value(t, e2, nil)
		_, e3 := edit.set_member(&ov, bh, "z", edit.val_int(1))
		testing.expect_value(t, e3, nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, alloc)
		testing.expectf(t, cerr == nil, "nested+sibling append: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a:\n  x: 1\n  'y': 2\nb:\n  z: 1\n")
	}
	{
		// 3-level nested block appends at the same EOF offset sort deepest-first.
		src := transmute([]u8)string("a:\n  b:\n    x: 1\n")
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("d")}, edit.val_int(4))
		_, _ = edit.set_path(&ov, {tape.Name("a"), tape.Name("c")}, edit.val_int(3))
		_, _ = edit.set_path(&ov, {tape.Name("a"), tape.Name("b"), tape.Name("y")}, edit.val_int(2))

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, alloc)
		testing.expectf(t, cerr == nil, "3-level append: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a:\n  b:\n    x: 1\n    'y': 2\n  c: 3\nd: 4\n")
	}

	// 2. HIGH 3: assigning multi-line string preserves trailing inline `#` comment on block header line.
	{
		src := transmute([]u8)string("x: foo  # c\n")
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("x")}, edit.val_string("a\nb"))
		testing.expect_value(t, e1, nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, alloc)
		testing.expectf(t, cerr == nil, "multiline string comment: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "x: |-  # c\n  a\n  b\n")

		chk, ck_err := yaml.build(res.bytes, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, ck_err, nil)
		defer tape.destroy_document(&chk)
		xn, xp := tape.member(tape.Reader{doc = &chk}, tape.ROOT, "x")
		testing.expect_value(t, xp, tape.Presence.Found)
		xt, xerr := edit.decode_node_text_tmp(&chk, xn, alloc)
		testing.expect_value(t, xerr, nil)
		defer edit.free_tmp_text(xt, alloc)
		testing.expect_value(t, xt.text, "a\nb")
	}
	{
		// Nested mapping & block sequence multi-line string with trailing `#` comment.
		src := transmute([]u8)string("p:\n  x: foo  # c\n  y: 1\n")
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("p"), tape.Name("x")}, edit.val_string("a\nb"))
		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "p:\n  x: |-  # c\n    a\n    b\n  y: 1\n")
	}

	// 3. HIGH 6: valid alias-heavy YAML builds cleanly without hitting `len(src) + 16` OOM cap, and honors `budget.nodes`.
	{
		src := transmute([]u8)string("a: &a [1,2,3,4,5,6,7,8,9]\nb: [*a,*a,*a,*a,*a,*a,*a,*a]\n")
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expectf(t, berr == nil, "alias-heavy build failed: %v", berr)
		defer tape.destroy_document(&doc)
		testing.expect(t, len(doc.nodes) > len(src) + 16)

		// Tight `--max-nodes` still refuses.
		_, tight_err := yaml.build(src, .Yaml_1_2, {budget = {nodes = 50}}, alloc)
		testing.expect(t, tight_err != nil)

		// Sufficient `--max-nodes` succeeds.
		doc2, berr2 := yaml.build(src, .Yaml_1_2, {budget = {nodes = 200}}, alloc)
		testing.expectf(t, berr2 == nil, "alias-heavy budget.nodes=200 failed: %v", berr2)
		defer tape.destroy_document(&doc2)
	}

	// 4. MEDIUM 2: flow mapping implicit-null key inserts `: ` instead of corrupting the key.
	{
		src := transmute([]u8)string("{a, b: 1}\n")
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("a")}, edit.val_string("X"))
		testing.expect_value(t, e1, nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{a: X, b: 1}\n")
	}

	// 5. MEDIUM 3 (YAML package level): `%YAML 1.2` directive doc preserves verbatim on identity edit and records split cleanly.
	{
		stream := transmute([]u8)string("a: 1\n...\n%YAML 1.2\n---\nb: 2\n")
		rec_r := yaml.records_open(stream, .Concatenated, .Yaml_1_2)
		defer yaml.destroy(&rec_r)
		recs: [4]tape.Record
		ans: [4]yaml.Span_Answer
		n := yaml.records_find(&rec_r, {yaml.Name("b")}, recs[:], ans[:], {}, alloc)
		testing.expectf(t, n == 2 && rec_r.err == nil, "records_find n=%d err=%v", n, rec_r.err)
		second := stream[recs[1].lo:recs[1].hi]
		testing.expect_value(t, string(second), "%YAML 1.2\n---\nb: 2\n")

		doc, berr := yaml.build(second, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "%YAML 1.2\n---\nb: 2\n")
	}

	// 6. Low YAML tags: re-assigning tag (with `.Tag_Number` deleted fact), quoting `!foo`, copying `!!str`, empty flow tagged scalar.
	{
		// Re-assigning tag with replaced value + deleted `.Tag_Number` does not double-tag or refuse.
		src := transmute([]u8)string("r: !foo bar\n")
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		rn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "r")
		rh, _ := edit.handle_for_base(&ov, rn)
		testing.expect_value(t, edit.set(&ov, rh, edit.val_string("bar")), nil)
		testing.expect_value(t, edit.set_fact(&ov, rh, .Tag, {"!foo"}), nil)
		testing.expect_value(t, edit.del_fact(&ov, rh, .Tag_Number), nil)
		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, alloc)
		testing.expectf(t, cerr == nil, "tag re-assign failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "r: !foo bar\n")
	}
	{
		// Setting scalar starting with `!` without tag quotes it cleanly.
		src := transmute([]u8)string("x: 1\n")
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("x")}, edit.val_string("!foo"))
		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "x: '!foo'\n")
	}
	{
		// Copying tagged scalar via `.Base_Ref` preserves `!!str` tag.
		src := transmute([]u8)string("a: 1\nb: !!str 123\n")
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		bn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "b")
		root_h, _ := edit.ensure_root(&ov)
		_, _ = edit.set_member(&ov, root_h, "c", edit.val_base_ref(bn))
		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a: 1\nb: !!str 123\nc: !!str 123\n")
	}
	{
		// Empty tagged flow scalar `{a: !!str}` + `.a = "EDITED"` emits space after tag.
		src := transmute([]u8)string("{a: !!str}\n")
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_string("EDITED"))
		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "{a: !!str EDITED}\n")
	}
}

@(test)
yaml_edit_update_preserves_spelling_style :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Quotes, multiline and single-line block scalars, and hex/octal integers keep spelling style on replace.
	{
		src := transmute([]u8)string(
			"sq: 'hello'\n" +
			"dq: \"world\"\n" +
			"lit: |-\n  one\n  two\n" +
			"lit1: |-\n  solo\n" +
			"fld1: >-\n  fold\n" +
			"hex: 0x10\n" +
			"oct: 0o10\n",
		)
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("sq")}, edit.val_string("hello!"))
		_, _ = edit.set_path(&ov, {tape.Name("dq")}, edit.val_string("world!"))
		_, _ = edit.set_path(&ov, {tape.Name("lit")}, edit.val_string("one\ntwo!"))
		_, _ = edit.set_path(&ov, {tape.Name("lit1")}, edit.val_string("solo!"))
		_, _ = edit.set_path(&ov, {tape.Name("fld1")}, edit.val_string("fold!"))
		_, _ = edit.set_path(&ov, {tape.Name("hex")}, edit.val_int(17))
		_, _ = edit.set_path(&ov, {tape.Name("oct")}, edit.val_int(9))

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, alloc)
		testing.expectf(t, cerr == nil, "yaml style update failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		want :=
			"sq: 'hello!'\n" +
			"dq: \"world!\"\n" +
			"lit: |-\n  one\n  two!\n" +
			"lit1: |-\n  solo!\n" +
			"fld1: >-\n  fold!\n" +
			"hex: 0x11\n" +
			"oct: 0o11\n"
		testing.expect_value(t, string(res.bytes), want)
	}

	// 2. Incompatible replacements fall back cleanly (control chars, negative/float on radix, type change).
	{
		src := transmute([]u8)string("sq: 'hi'\nlit: |-\n  line\nhex: 0x10\noct: 0o10\n")
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("sq")}, edit.val_int(42))
		_, _ = edit.set_path(&ov, {tape.Name("lit")}, edit.val_string("bad\x01ctrl"))
		_, _ = edit.set_path(&ov, {tape.Name("hex")}, edit.val_int(-5))
		_, _ = edit.set_path(&ov, {tape.Name("oct")}, edit.val_float(1.5))

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, alloc)
		testing.expectf(t, cerr == nil, "yaml style fallback failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "sq: 42\nlit: \"bad\\x01ctrl\"\nhex: -5\noct: 1.5\n")
	}

	// 3. Explicit `.Style` deletion (`del_fact`) clears inherited style; explicit override wins.
	{
		src := transmute([]u8)string("a: 'hello'\nb: 'world'\nh: 0x10\n")
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		ha, _ := edit.set_path(&ov, {tape.Name("a")}, edit.val_string("hello!"))
		testing.expect_value(t, edit.del_fact(&ov, ha, .Style), nil)
		hb, _ := edit.set_path(&ov, {tape.Name("b")}, edit.val_string("world!"))
		testing.expect_value(t, edit.set_style(&ov, hb, .Double), nil)
		hh, _ := edit.set_path(&ov, {tape.Name("h")}, edit.val_int(17))
		testing.expect_value(t, edit.del_fact(&ov, hh, .Style), nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, alloc)
		testing.expectf(t, cerr == nil, "yaml explicit style clear/override failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a: hello!\nb: \"world!\"\nh: 17\n")
	}

	// 4. Whole-array replacement on a `.Flow` YAML array preserves `.Flow` through `materialize_subtree` and `yaml.write`.
	{
		src := transmute([]u8)string("arr: [1, 2]\n")
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		e0, _ := edit.new_node(&ov, edit.val_int(3))
		e1, _ := edit.new_node(&ov, edit.val_int(4))
		elems := [2]edit.Handle{e0, e1}
		_, serr := edit.set_path(&ov, {tape.Name("arr")}, edit.val_array(elems[:]))
		testing.expect_value(t, serr, nil)

		mat, merr := edit.materialize_subtree(&ov, ov.root, tape.ROOT, {flags = {.Dedup_Keys}}, alloc)
		testing.expect_value(t, merr, nil)
		defer tape.destroy_document(&mat)
		an, ap := tape.member(tape.Reader{doc = &mat}, tape.ROOT, "arr")
		testing.expect_value(t, ap, tape.Presence.Found)
		testing.expect_value(t, tape.style(&mat, an), tape.Style.Flow)

		out, _, werr := yaml.write(&mat, .Yaml_1_2, {indent = 2}, alloc)
		testing.expect_value(t, werr, nil)
		defer delete(out, alloc)
		testing.expect_value(t, string(out), "arr: [3, 4]\n")
	}

	// 5. Hex integers preserve uppercase vs lowercase digit case on replace.
	{
		src := transmute([]u8)string("hi: 0xFF\nlo: 0xab\n")
		doc, berr := yaml.build(src, .Yaml_1_2, {}, alloc)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc, alloc), nil)
		defer yaml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("hi")}, edit.val_int(254))
		_, _ = edit.set_path(&ov, {tape.Name("lo")}, edit.val_int(255))

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {}, alloc)
		testing.expectf(t, cerr == nil, "yaml hex digit case failed: %v", cerr)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "hi: 0xFE\nlo: 0xff\n")
	}
}

@(test)
flow_mapping_replace_all_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Replacing all keys in a single-line flow mapping must emit the new keys (never `a: {}`).
	{
		src := transmute([]u8)string("a: {b: 1}\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		ah, herr := edit.handle_for_base(&ov, base_at(&doc, "a"))
		testing.expect_value(t, herr, nil)
		testing.expect_value(t, edit.del_member(&ov, ah, "b"), nil)
		_, serr1 := edit.set_member(&ov, ah, "c", edit.val_int(1))
		testing.expect_value(t, serr1, nil)
		_, serr2 := edit.set_member(&ov, ah, "d", edit.val_int(2))
		testing.expect_value(t, serr2, nil)

		res, cerr := yaml.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "a: {c: 1, d: 2}\n")
	}

	// Multiline flow mapping replacing all keys keeps comments and emits inserted entries on lines.
	{
		src := transmute([]u8)string("a: {\n  # keep\n  b: 1\n }\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		ah, herr := edit.handle_for_base(&ov, base_at(&doc, "a"))
		testing.expect_value(t, herr, nil)
		testing.expect_value(t, edit.del_member(&ov, ah, "b"), nil)
		_, serr := edit.set_member(&ov, ah, "c", edit.val_int(7))
		testing.expect_value(t, serr, nil)

		res, cerr := yaml.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "# keep") && strings.contains(got, "c: 7"), got)
		rebuilt, rerr := yaml.build(res.bytes)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
	}
}

@(test)
root_replacement_preserves_directives_and_marker_spacing :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. `"---\n"` root replacement with `{b: 2}` does not duplicate `---`.
	{
		doc, berr := yaml.build(transmute([]u8)string("---\n"))
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		v2, _ := edit.new_node(&ov, edit.val_int(2))
		entries := [1]edit.Object_Entry{{key = "b", value = v2}}
		testing.expect_value(t, edit.set(&ov, rh, edit.val_object(entries[:])), nil)

		res, cerr := yaml.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "---\nb: 2\n")
	}

	// 2. `"---\n"` root replacement with scalar `42` inserts a separating space (`"--- 42\n"`, not `"---42\n"`).
	{
		doc, berr := yaml.build(transmute([]u8)string("---\n"))
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.set(&ov, rh, edit.val_int(42)), nil)

		res, cerr := yaml.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "--- 42\n")
	}

	// 3. `"---\nnull\n...\n"` root replacement with `{b: 2}` does not duplicate `---` or `...`.
	{
		doc, berr := yaml.build(transmute([]u8)string("---\nnull\n...\n"))
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		v2, _ := edit.new_node(&ov, edit.val_int(2))
		entries := [1]edit.Object_Entry{{key = "b", value = v2}}
		testing.expect_value(t, edit.set(&ov, rh, edit.val_object(entries[:])), nil)

		res, cerr := yaml.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "---\nb: 2\n...\n")
	}

	// 4. `"%YAML 1.2\n---\nnull\n"` root replacement with `{b: 2}` does not duplicate `%YAML 1.2` or `---`.
	{
		doc, berr := yaml.build(transmute([]u8)string("%YAML 1.2\n---\nnull\n"))
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		v2, _ := edit.new_node(&ov, edit.val_int(2))
		entries := [1]edit.Object_Entry{{key = "b", value = v2}}
		testing.expect_value(t, edit.set(&ov, rh, edit.val_object(entries[:])), nil)

		res, cerr := yaml.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "%YAML 1.2\n---\nb: 2\n")
	}
}

@(test)
flow_mapping_delete_with_inline_comment :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	Case :: struct {
		src:  string,
		key:  string,
		want: string,
	}
	cases := [?]Case {
		{"{a: 1, # c\n b: 2}\n", "a", "{\n b: 2}\n"},
		{"{a: 1, b: 2 # c\n}\n", "b", "{a: 1\n}\n"},
	}
	for c in cases {
		for reflow in ([?]bool{false, true}) {
			doc, berr := yaml.build(transmute([]u8)c.src)
			defer yaml.destroy(&doc)
			expect_nil(t, berr)

			ov: yaml.Overlay
			testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
			defer yaml.edit_destroy(&ov)
			rh, _ := edit.ensure_root(&ov)
			testing.expect_value(t, edit.del_member(&ov, rh, c.key), nil)

			res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = reflow})
			defer edit.destroy_commit_result(&res)
			testing.expectf(t, cerr == nil, "src=%q key=%q reflow=%v: %v", c.src, c.key, reflow, cerr)
			testing.expect_value(t, string(res.bytes), c.want)

			rebuilt, rerr := yaml.build(res.bytes)
			defer yaml.destroy(&rebuilt)
			expect_nil(t, rerr)
			_, gone := yaml.member({&rebuilt, nil}, yaml.ROOT, c.key)
			testing.expect_value(t, gone, yaml.Presence.Missing)
		}
	}

	// Comment on a subsequent line after comma refuses without reflow and succeeds under `reflow = true`.
	{
		src := transmute([]u8)string("{a: 1\n , # c\n b: 2}\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.del_member(&ov, rh, "a"), nil)

		_, err_no := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
		ref, is_ref := err_no.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Layout_Reflow_Needed)

		res, err_yes := yaml.commit(&ov, .Yaml_1_2, {reflow = true})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, err_yes, nil)
		rebuilt, rerr := yaml.build(res.bytes)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
		_, has_a := yaml.member({&rebuilt, nil}, yaml.ROOT, "a")
		_, has_b := yaml.member({&rebuilt, nil}, yaml.ROOT, "b")
		testing.expect_value(t, has_a, yaml.Presence.Missing)
		testing.expect_value(t, has_b, yaml.Presence.Found)
	}
}

@(test)
utf8_bom_not_counted_as_indent_column :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	BOM :: "\xef\xbb\xbf"

	// 1. Inserting a new root key after a BOM-prefixed block mapping keeps column 0 and the BOM.
	{
		src := transmute([]u8)string(BOM + "a: 1\nb: 2\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		_, serr := edit.set_member(&ov, rh, "c", edit.val_int(3))
		testing.expect_value(t, serr, nil)

		res, cerr := yaml.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expectf(t, cerr == nil, "BOM insert failed: %v", cerr)
		testing.expect_value(t, string(res.bytes), BOM + "a: 1\nb: 2\nc: 3\n")
	}

	// 2. Replacing first key's scalar with a block mapping indents by 2 (not 3 BOM + 2 = 5).
	{
		src := transmute([]u8)string(BOM + "a: 1\nb: 2\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		xh, _ := edit.new_node(&ov, edit.val_int(1))
		_, serr := edit.set_path(&ov, {tape.Name("a")}, edit.val_object({{key = "x", value = xh}}))
		testing.expect_value(t, serr, nil)

		res, cerr := yaml.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expectf(t, cerr == nil, "BOM map replace failed: %v", cerr)
		testing.expect_value(t, string(res.bytes), BOM + "a:\n  x: 1\nb: 2\n")
	}

	// 3. Deleting every key and inserting a new one preserves BOM with zero spurious spaces.
	{
		src := transmute([]u8)string(BOM + "a: 1\nb: 2\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.del_member(&ov, rh, "a"), nil)
		testing.expect_value(t, edit.del_member(&ov, rh, "b"), nil)
		_, serr := edit.set_member(&ov, rh, "c", edit.val_int(3))
		testing.expect_value(t, serr, nil)

		res, cerr := yaml.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expectf(t, cerr == nil, "BOM del all + insert failed: %v", cerr)
		testing.expect_value(t, string(res.bytes), BOM + "c: 3\n")
	}

	// 4. Reordering and adding head comment on line 0 keep the BOM at byte 0.
	{
		src := transmute([]u8)string(BOM + "a: 1\nb: 2\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.reorder(&ov, rh, {1, 0}), nil)

		res, cerr := yaml.commit(&ov)
		defer edit.destroy_commit_result(&res)
		testing.expectf(t, cerr == nil, "BOM reorder failed: %v", cerr)
		testing.expect_value(t, string(res.bytes), BOM + "b: 2\na: 1\n")
	}
}

@(test)
yaml_edit_reflow_reports_unshare_events :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Editing through an alias `*def` under `reflow = true` records an unshare event for `def` at `.service.cfg`.
	{
		src := transmute([]u8)string("defaults: &def\n  x: 1\n  y: 2\nservice:\n  cfg: *def\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("service"), tape.Name("cfg"), tape.Name("x")}, edit.val_int(9))
		testing.expect_value(t, serr, nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = true})
		defer edit.destroy_commit_result(&res)
		testing.expectf(t, cerr == nil, "alias reflow failed: %v", cerr)
		testing.expect_value(t, len(res.unshared), 1)
		if len(res.unshared) == 1 {
			testing.expect_value(t, res.unshared[0].anchor, "def")
			testing.expect_value(t, res.unshared[0].path, ".service.cfg")
			testing.expect(t, strings.contains(res.unshared[0].detail, "standalone"), res.unshared[0].detail)
		}
	}

	// 2. Editing an anchored node `&def` with 2 aliases under `reflow = true` reports unshare moving `&def` to `.service.c1`.
	{
		src := transmute([]u8)string("defaults: &def\n  x: 1\nservice:\n  c1: *def\n  c2: *def\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("defaults"), tape.Name("x")}, edit.val_int(9))
		testing.expect_value(t, serr, nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = true})
		defer edit.destroy_commit_result(&res)
		testing.expectf(t, cerr == nil, "anchor reflow failed: %v", cerr)
		testing.expect_value(t, len(res.unshared), 1)
		if len(res.unshared) == 1 {
			testing.expect_value(t, res.unshared[0].anchor, "def")
			testing.expect_value(t, res.unshared[0].path, ".defaults")
			testing.expect(t, strings.contains(res.unshared[0].detail, ".service.c1"), res.unshared[0].detail)
		}
	}

	// 3. `edit_anchors = true` edits `&def` in place without unsharing and emits zero unshare events.
	{
		src := transmute([]u8)string("defaults: &def\n  x: 1\nservice:\n  cfg: *def\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("defaults"), tape.Name("x")}, edit.val_int(9))
		testing.expect_value(t, serr, nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {edit_anchors = true})
		defer edit.destroy_commit_result(&res)
		testing.expectf(t, cerr == nil, "edit_anchors failed: %v", cerr)
		testing.expect_value(t, len(res.unshared), 0)
	}

	// 4. Deleting a merged key under `reflow = true` expands `<<` and records a merge-key unshare event.
	{
		src := transmute([]u8)string("base: &b\n  x: 1\n  y: 2\nhost:\n  <<: *b\n  z: 3\n")
		doc, berr := yaml.build(src, .Yaml_Merge)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Name("host"), tape.Name("x")}), nil)

		res, cerr := yaml.commit(&ov, .Yaml_Merge, {reflow = true})
		defer edit.destroy_commit_result(&res)
		testing.expectf(t, cerr == nil, "merge reflow failed: %v", cerr)
		testing.expect_value(t, len(res.unshared), 1)
		if len(res.unshared) == 1 {
			testing.expect_value(t, res.unshared[0].anchor, "<<")
			testing.expect_value(t, res.unshared[0].path, ".host")
		}
	}
}

@(test)
yaml_edit_comment_fact_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	expect_edit_rules(t, {
		// Head comment: add, replace, delete while preserving untouched siblings and inline comments.
		{src = "# top\na: 1 # keep\nb: 2\n", op = .Fact, path = "b", fact = .Comment, text = "about b", want = "# top\na: 1 # keep\n# about b\nb: 2\n"},
		{src = "# top\na: 1\n# old b\nb: 2 # keep\n", op = .Fact, path = "b", fact = .Comment, text = "new b", want = "# top\na: 1\n# new b\nb: 2 # keep\n"},
		{src = "# top\na: 1\n# old b\nb: 2 # keep\n", op = .Unfact, path = "b", fact = .Comment, want = "# top\na: 1\nb: 2 # keep\n"},
		// Inline comment: add, replace, delete while preserving head comments and indentation.
		{src = "nested:\n  # head a\n  a: 1\n  b: 2\n", op = .Fact, path = "nested.a", fact = .Comment_Inline, text = "inline a", want = "nested:\n  # head a\n  a: 1 # inline a\n  b: 2\n"},
		{src = "nested:\n  # head a\n  a: 1 # old inline\n  b: 2\n", op = .Fact, path = "nested.a", fact = .Comment_Inline, text = "updated", want = "nested:\n  # head a\n  a: 1 # updated\n  b: 2\n"},
		{src = "nested:\n  # head a\n  a: 1 # old inline\n  b: 2\n", op = .Unfact, path = "nested.a", fact = .Comment_Inline, want = "nested:\n  # head a\n  a: 1\n  b: 2\n"},
	})
}
