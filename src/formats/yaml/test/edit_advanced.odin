package yaml_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(test)
anchor_reorder_moves_anchor_to_new_first_use :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Group 2 anchor reorder works by default (`reflow = false`): moves `&a` to the new first use and turns old anchor into `*a`.
	expect_edit_rules(t, {
		{src = "a: &x\n  k: 1\n  m: 2\nb: *x\nc: 3 # keep\n", op = .Reorder, text = "102", want = "b: &x\n  k: 1\n  m: 2\na: *x\nc: 3 # keep\n"},
		{src = "a: &x 1\nb: *x\nc: *x\nd: 9\n", op = .Reorder, text = "2103", want = "c: &x 1\nb: *x\na: *x\nd: 9\n"},
		{src = "a: !!str &x 1\nb: *x\n", op = .Reorder, text = "10", want = "b: !!str &x 1\na: *x\n"},
		{src = "a: &x |\n  one\n  two\nb: *x", op = .Reorder, text = "10", want = "b: &x |\n  one\n  two\na: *x"},
		{src = "f: {a: &x [1, 2], b: *x, c: 3}\n", op = .Reorder, path = "f", text = "102", want = "f: {b: &x [1, 2], a: *x, c: 3}\n"},
		{src = "a: &x\n  k: 1\nb: [*x]\n", op = .Reorder, text = "10", want = "b: [&x {k: 1}]\na: *x\n"},
	})

	// Nested block sequence items containing `&c` and `*c`, plus an untouched 3rd sibling: verify round-trip data equality!
	res, ok := expect_yaml_edit_parity(
		t,
		"- name: first\n  cfg: &c\n    port: 80\n- name: second\n  cfg: *c\n- name: third # untouched\n  port: 443\n",
		"- name: second\n  cfg:\n    port: 80\n- name: first\n  cfg:\n    port: 80\n- name: third\n  port: 443\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			rh, _ := edit.ensure_root(ov)
			testing.expect_value(t, edit.reorder(ov, rh, {1, 0, 2}), nil)
		},
		label = "nested seq anchor reorder",
	)
	if ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "- name: third # untouched\n  port: 443\n"), string(res.bytes))
	}
}

@(test)
group3_reflow_alias_unsharing :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	src := "a: &x\n  k: 1\n  m: 2\nb: *x\nc: *x\n"

	// 1. Editing through `*x` refuses without reflow, and cleanly unshares ONLY `b` under `reflow = true`.
	edit_bk :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, serr := edit.set_path(ov, path_steps("b.k"), edit.val_int(99))
		testing.expect_value(t, serr, nil)
	}
	testkit.expect_edit_refusal(t, yaml_ops(), src, edit_bk, .Alias_Unshare, .Alias_Edit_Requires_Reflow)
	if res, ok := expect_yaml_edit_parity(t, src, "a: {k: 1, m: 2}\nb: {k: 99, m: 2}\nc: {k: 1, m: 2}\n", edit_bk, opts = {reflow = true}, label = "unshare alias edit"); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, len(res.rewritten) > 0 && strings.contains(got, "a: &x\n  k: 1\n  m: 2\n") && strings.contains(got, "c: *x\n"), got)
	}

	// 2. Editing inside anchored `a` with live aliases: unshares `a`, moves `&x` to `b`, `c` stays `*x`.
	edit_ak :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, serr := edit.set_path(ov, path_steps("a.k"), edit.val_int(77))
		testing.expect_value(t, serr, nil)
	}
	testkit.expect_edit_refusal(t, yaml_ops(), src, edit_ak, .Alias_Unshare, .Anchor_Edit_Requires_Reflow)
	if res, ok := expect_yaml_edit_parity(t, src, "a: {k: 77, m: 2}\nb: {k: 1, m: 2}\nc: {k: 1, m: 2}\n", edit_ak, opts = {reflow = true}, label = "unshare anchor edit"); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, len(res.rewritten) > 0 && strings.contains(string(res.bytes), "c: *x\n"), string(res.bytes))
	}

	// 3. Editing BOTH anchor `a.k` AND first alias `b.m` while `c: *x` remains unedited.
	if res, ok := expect_yaml_edit_parity(t, src, "a: {k: 10, m: 2}\nb: {k: 1, m: 20}\nc: {k: 1, m: 2}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, path_steps("a.k"), edit.val_int(10))
		_, _ = edit.set_path(ov, path_steps("b.m"), edit.val_int(20))
	}, opts = {reflow = true}, label = "unshare both anchor and alias"); ok {
		edit.destroy_commit_result(&res)
	}

	// 4. Editing inside a flow alias `arr: [*x, *x]` unshares only element 0; element 1 stays `*x`.
	if res, ok := expect_yaml_edit_parity(t, "base: &x {k: 1, m: 2}\narr: [*x, *x]\n", "base: {k: 1, m: 2}\narr: [{k: 5, m: 2}, {k: 1, m: 2}]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, path_steps("arr.0.k"), edit.val_int(5))
	}, opts = {reflow = true}, label = "unshare flow alias"); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "*x]"), string(res.bytes))
	}
}

@(test)
group3_reflow_merge_key_override_and_expansion :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Modifying a merged member writes an explicit override key while keeping `<<: *b`, `base`, and `other` byte-exact.
	s1 := "base: &b\n  x: 1\n  y: 2\nchild:\n  <<: *b\n  y: 9\nother: 10 # keep\n"
	set_cx42 :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, serr := edit.set_path(ov, path_steps("child.x"), edit.val_int(42))
		testing.expect_value(t, serr, nil)
	}
	testkit.expect_edit_refusal(t, yaml_ops(.Yaml_Merge), s1, set_cx42, .Alias_Unshare, .Alias_Edit_Requires_Reflow)
	if res, ok := expect_yaml_edit_parity(t, s1, "base: {x: 1, y: 2}\nchild: {y: 9, x: 42}\nother: 10\n", set_cx42, .Yaml_Merge, {reflow = true}, label = "merge override block"); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "<<: *b") && strings.contains(got, "base: &b\n  x: 1\n  y: 2\n") && strings.contains(got, "other: 10 # keep\n"), got)
	}

	// 2. Modifying a merged member inside a flow mapping writes an explicit override key inside `{...}`.
	testkit.expect_edit(t, yaml_ops(.Yaml_Merge), "base: &b {x: 1, y: 2}\nchild: {<<: *b, y: 9}\n", "base: &b {x: 1, y: 2}\nchild: {<<: *b, y: 9, x: 42}\n", set_cx42, {reflow = true})

	// 3. Deleting a merged member refuses without reflow, and expands `<<: *b` into explicit members minus deleted key.
	s3 := "base: &b\n  x: 1\n  y: 2\n  z: 3\nchild:\n  <<: *b\n  y: 9\nother: 10 # keep\n"
	del_cx :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ch, _ := edit.handle_for_base(ov, base_at(doc, "child"))
		testing.expect_value(t, edit.del_member(ov, ch, "x"), nil)
	}
	testkit.expect_edit_refusal(t, yaml_ops(.Yaml_Merge), s3, del_cx, .Alias_Unshare, .Alias_Edit_Requires_Reflow)
	if res, ok := expect_yaml_edit_parity(t, s3, "base: {x: 1, y: 2, z: 3}\nchild: {y: 9, z: 3}\nother: 10\n", del_cx, .Yaml_Merge, {reflow = true}, label = "merge delete expand"); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expect(t, !strings.contains(got, "<<:") && strings.contains(got, "base: &b\n  x: 1\n  y: 2\n  z: 3\n") && strings.contains(got, "other: 10 # keep\n"), got)
	}

	// 4. Deleting an explicit override `y` that ALSO exists in `<<: *b` expands `<<: *b` so `base.y` does not resurface.
	if res, ok := expect_yaml_edit_parity(t, "base: &b {x: 1, y: 2, z: 3}\nchild: {<<: *b, y: 9}\n", "base: {x: 1, y: 2, z: 3}\nchild: {x: 1, z: 3}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ch, _ := edit.handle_for_base(ov, base_at(doc, "child"))
		testing.expect_value(t, edit.del_member(ov, ch, "y"), nil)
	}, .Yaml_Merge, {reflow = true}, label = "merge delete explicit shadow"); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, !strings.contains(string(res.bytes), "<<:"), string(res.bytes))
	}

	// 5. Editing `base.x` when `child` uses `<<: *b`: refuses without reflow; unshares `base` under `reflow = true`.
	s5 := "base: &b\n  x: 1\n  y: 2\nchild:\n  <<: *b\n  y: 9\n"
	set_bx100 :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, path_steps("base.x"), edit.val_int(100))
	}
	testkit.expect_edit_refusal(t, yaml_ops(.Yaml_Merge), s5, set_bx100, .Alias_Unshare, .Anchor_Edit_Requires_Reflow)
	if res, ok := expect_yaml_edit_parity(t, s5, "base: {x: 100, y: 2}\nchild: {y: 9, x: 1}\n", set_bx100, .Yaml_Merge, {reflow = true}, label = "merge base unshare"); ok {
		edit.destroy_commit_result(&res)
	}

	// 6. `edit.set_style` on a `<<:` merge mapping requires reflow and cleanly expands + restyles under `reflow = true`.
	style_child_flow :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ch, herr := edit.handle_for_base(ov, base_at(doc, "child"))
		testing.expect_value(t, herr, nil)
		testing.expect_value(t, edit.set_style(ov, ch, .Flow), nil)
	}
	testkit.expect_edit_refusal(t, yaml_ops(.Yaml_Merge), s5, style_child_flow, .Alias_Unshare, .Alias_Edit_Requires_Reflow)
	if res, ok := expect_yaml_edit_parity(t, s5, "base: {x: 1, y: 2}\nchild: {y: 9, x: 1}\n", style_child_flow, .Yaml_Merge, {reflow = true}, label = "merge set_style flow"); ok {
		defer edit.destroy_commit_result(&res)
		got := string(res.bytes)
		testing.expectf(t, !strings.contains(got, "<<:") && strings.contains(got, "{"), "expected expanded flow child: %q", got)
	}

	// 7. Failing-allocator OOM sweep over merge-key expansion (`bad == 0`, zero leaks).
	doc, _ := yaml.build(transmute([]u8)s5, .Yaml_Merge)
	defer tape.destroy(&doc)
	sw := testkit.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		d := (^tape.Document)(data)
		ov: yaml.Overlay
		if yaml.edit_init(&ov, d, a) != nil { return }
		defer yaml.edit_destroy(&ov)
		ch, cerr := edit.handle_for_base(&ov, base_at(d, "child"))
		if cerr != nil || edit.del_member(&ov, ch, "x") != nil { return }
		res, err := yaml.commit(&ov, .Yaml_Merge, {reflow = true}, a)
		if err == nil { edit.destroy_commit_result(&res) }
	}, &doc)
	testing.expectf(t, sw.bad == 0 && sw.refused >= 1, "merge reflow OOM sweep: %v", sw)
}

@(test)
block_delete_and_reorder_lossless :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Block mapping delete + reorder preserves surviving comments and untouched siblings.
	if res, ok := expect_yaml_edit_parity(
		t,
		"# header\nkeep_before: 10 # stay\ncfg:\n  # drop a\n  a: 1 # inline a\n\n  # keep b\n  b: 2 # inline b\n  # keep c\n  c: 3\nkeep_after: 20 # untouched\n",
		"keep_before: 10\ncfg:\n  c: 3\n  b: 2\nkeep_after: 20\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			ch, _ := edit.handle_for_base(ov, base_at(doc, "cfg"))
			testing.expect_value(t, edit.del_member(ov, ch, "a"), nil)
			testing.expect_value(t, edit.reorder(ov, ch, {2, 1}), nil)
		},
		want_bytes = "# header\nkeep_before: 10 # stay\ncfg:\n  # keep c\n  c: 3\n  # keep b\n  b: 2 # inline b\nkeep_after: 20 # untouched\n",
		label = "block map del+reorder",
	); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, len(res.rewritten), 0)
	}

	// 2. Block sequence delete + reorder + insert preserves surviving comments & blank lines.
	if res, ok := expect_yaml_edit_parity(
		t,
		"items:\n  # one\n  - first\n\n  # two\n  - second # inline two\n  # three\n  - third\ntail: ok # untouched\n",
		"items: [second, first, fourth]\ntail: ok\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			ih, _ := edit.handle_for_base(ov, base_at(doc, "items"))
			testing.expect_value(t, edit.del_element(ov, ih, 2), nil)
			_, ierr := edit.insert_element(ov, ih, -1, edit.val_string("fourth"))
			testing.expect_value(t, ierr, nil)
			testing.expect_value(t, edit.reorder(ov, ih, {1, 0, 3}), nil)
		},
		want_bytes = "items:\n  # two\n  - second # inline two\n\n  # one\n  - first\n  - fourth\ntail: ok # untouched\n",
		label = "block seq del+reorder",
	); ok {
		edit.destroy_commit_result(&res)
	}

	// 3. Delete-all + reorder, compact mapping `- a: 1`, and anchor/alias delete+reorder.
	testkit.expect_edit(t, yaml_ops(), "m:\n  a: 1\n  b: 2\nkeep: 9\n", "m: {}\nkeep: 9\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		mh, _ := edit.handle_for_base(ov, base_at(doc, "m"))
		testing.expect_value(t, edit.reorder(ov, mh, {1, 0}), nil)
		testing.expect_value(t, edit.del_member(ov, mh, "a"), nil)
		testing.expect_value(t, edit.del_member(ov, mh, "b"), nil)
	})
	testkit.expect_edit(t, yaml_ops(), "a: 1\nb: 2", "d: 4\nc: 3", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_member(ov, rh, "a"), nil)
		testing.expect_value(t, edit.del_member(ov, rh, "b"), nil)
		_, _ = edit.insert_member(ov, rh, -1, "c", edit.val_int(3))
		_, _ = edit.insert_member(ov, rh, -1, "d", edit.val_int(4))
		testing.expect_value(t, edit.reorder(ov, rh, {3, 2}), nil)
	})
	compact_del_reorder :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		mh, _ := edit.handle_for_base(ov, base_at(doc, "0"))
		testing.expect_value(t, edit.del_member(ov, mh, "a"), nil)
		testing.expect_value(t, edit.reorder(ov, mh, {2, 1}), nil)
	}
	testkit.expect_edit(t, yaml_ops(), "- a: 1\n  b: 2\n  c: 3\n", "- c: 3\n  b: 2\n", compact_del_reorder)
	testkit.expect_edit_refusal(t, yaml_ops(), "- a: 1\n  b: 2\n  # head on c\n  c: 3\n", compact_del_reorder, .Layout_Conflict, .Layout_Reflow_Needed)

	testkit.expect_edit(t, yaml_ops(), "a: &x 1\nb: *x\nc: 2\n", "b: &x 1\na: *x\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_member(ov, rh, "c"), nil)
		testing.expect_value(t, edit.reorder(ov, rh, {1, 0}), nil)
	})
	testkit.expect_edit_refusal(t, yaml_ops(), "l:\n  - &x 1\n  - &x 2\n  - 3\nb: *x\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		lh, _ := edit.handle_for_base(ov, base_at(doc, "l"))
		testing.expect_value(t, edit.del_element(ov, lh, 2), nil)
		testing.expect_value(t, edit.reorder(ov, lh, {1, 0}), nil)
	}, .Layout_Conflict, .Layout_Reflow_Needed)
}

@(test)
multiline_flow_head_comments_on_reorder :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Multiline flow sequence with head + EOL comments + insert.
	if res, ok := expect_yaml_edit_parity(
		t,
		"before: 1 # keep\nf: [\n  # first head\n  1, # inline 1\n  # second head a\n  # second head b\n  2\n  ]\nafter: 2 # untouched\n",
		"before: 1\nf: [3, 2, 1]\nafter: 2\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			fh, _ := edit.handle_for_base(ov, base_at(doc, "f"))
			_, ierr := edit.insert_element(ov, fh, -1, edit.val_int(3))
			testing.expect_value(t, ierr, nil)
			testing.expect_value(t, edit.reorder(ov, fh, {2, 1, 0}), nil)
		},
		want_bytes = "before: 1 # keep\nf: [\n  3,\n  # second head a\n  # second head b\n  2,\n  # first head\n  1 # inline 1\n  ]\nafter: 2 # untouched\n",
		label = "multiline flow seq head comments",
	); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, len(res.rewritten), 0)
	}

	// 2. Multiline flow mapping reorder + delete middle / delete last with inline EOL comment.
	if res, ok := expect_yaml_edit_parity(
		t,
		"m: {\n  # about a\n  a: 1,\n  # drop b\n  b: 2,\n  # about c\n  c: 3 # tail c\n  }\n",
		"m: {c: 3, a: 1}\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			mh, _ := edit.handle_for_base(ov, base_at(doc, "m"))
			testing.expect_value(t, edit.del_member(ov, mh, "b"), nil)
			testing.expect_value(t, edit.reorder(ov, mh, {2, 0}), nil)
		},
		want_bytes = "m: {\n  # about c\n  c: 3, # tail c\n  # about a\n  a: 1\n  }\n",
		label = "multiline flow map head comments",
	); ok {
		edit.destroy_commit_result(&res)
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"m: {\n  # about a\n  a: 1,\n  # about b\n  b: 2,\n  # drop c\n  c: 3 # tail c\n  }\n",
		"m: {b: 2, a: 1}\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			mh, _ := edit.handle_for_base(ov, base_at(doc, "m"))
			testing.expect_value(t, edit.del_member(ov, mh, "c"), nil)
			testing.expect_value(t, edit.reorder(ov, mh, {1, 0}), nil)
		},
		want_bytes = "m: {\n  # about b\n  b: 2,\n  # about a\n  a: 1\n  }\n",
		label = "multiline flow del last eol comment",
	); ok {
		edit.destroy_commit_result(&res)
	}

	// 3. Non-1-per-line flow collections with head/EOL comments now reorder losslessly; detached/footer comments still refuse.
	expect_edit_rules(t, {
		{src = "f: [\n  # head\n  1, 2\n  ]\n", op = .Reorder, path = "f", text = "10", want = "f: [\n  2,\n  # head\n  1\n  ]\n"},
		{src = "f: [\n  # head 1\n  1, # inline 1\n  # head 2\n  2]\n", op = .Reorder, path = "f", text = "10", want = "f: [\n  # head 2\n  2,\n  # head 1\n  1 # inline 1\n  ]\n"},
		{src = "f: [1, # one\n  2]\n", op = .Reorder, path = "f", text = "10", want = "f: [2, 1 # one\n  ]\n"},
		{src = "f: [\n  1,\n  # detached\n\n  2\n  ]\n", op = .Reorder, path = "f", text = "10", refused = .Layout_Reflow_Needed},
		{src = "f: [\n  1,\n  2 # tail\n  # footer\n  ]\n", op = .Reorder, path = "f", text = "10", refused = .Layout_Reflow_Needed},
		{src = "f: [\n  # keep\n  1\n  ]\n", op = .Remove, path = "f.0", refused = .Layout_Reflow_Needed},
	})
	audit_src := "f: [v0, v1, # line0\n  v2, v3]\ntail: ok\n"
	rev4 :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		fh, _ := edit.handle_for_base(ov, base_at(doc, "f"))
		testing.expect_value(t, edit.reorder(ov, fh, {3, 2, 1, 0}), nil)
	}
	testkit.expect_edit(t, yaml_ops(), audit_src, "f: [v3, v2, v1, # line0\n  v0]\ntail: ok\n", rev4)
}

// Opt-in `edit_anchors = true`: edits an anchored node in place so all `*alias` and `<<: *alias`
// consumers follow, while still refusing alias edits and anchor deletions without `reflow = true`.
@(test)
edit_anchors_in_place_propagates_to_aliases_and_merges :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Block mapping anchor: scalar edit, insert, delete keep `&b`, update all `*b` aliases, zero reflows, `commit_document` parity.
	s1 := "base: &b\n  x: 1 # keep\n  y: 2\na: *b\nc: *b\n"
	mut_base :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, e1 := edit.set_path(ov, path_steps("base.x"), edit.val_int(99))
		_, e2 := edit.set_path(ov, path_steps("base.z"), edit.val_int(3))
		testing.expect(t, e1 == nil && e2 == nil && edit.del_path(ov, path_steps("base.y")) == nil)
	}
	testkit.expect_edit_refusal(t, yaml_ops(), s1, mut_base, .Alias_Unshare, .Anchor_Edit_Requires_Reflow)
	if d_out, res, ok := testkit.run_edit_doc(t, yaml_ops(), s1, mut_base, {edit_anchors = true}); ok {
		defer tape.destroy(&d_out)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, len(res.rewritten), 0)
		testing.expect_value(t, string(res.bytes), "base: &b\n  x: 99 # keep\n  z: 3\na: *b\nc: *b\n")
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, testkit.values_agree(t, &d_out, tape.ROOT, &rebuilt, tape.ROOT, {}, "commit_document anchor edit"))
		expect_yaml_values_agree(t, res.bytes, "base: {x: 99, z: 3}\na: {x: 99, z: 3}\nc: {x: 99, z: 3}\n", label = "anchor edit aliases follow")
	}

	// 2. Scalar anchor, scalar->block, next-line `&b`, and next-line `&b # keep` replacements.
	testkit.expect_edit(t, yaml_ops(), "s: &s 'hello'\nu: *s\n", "s: &s 'hello!'\nu: *s\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, path_steps("s"), edit.val_string("hello!"))
	}, {edit_anchors = true})
	testkit.expect_edit(t, yaml_ops(), "s: &s 'hello'\nu: *s\n", "s: &s\n  k: 1\nu: *s\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		sh, _ := edit.set_path(ov, path_steps("s"), edit.val_object())
		_, _ = edit.set_member(ov, sh, "k", edit.val_int(1))
	}, {edit_anchors = true})
	set_base42 :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, path_steps("base"), edit.val_int(42))
	}
	if res, ok := expect_yaml_edit_parity(t, "base:\n  &b\n  x: 1\nuse: *b\n", "base: 42\nuse: 42\n", set_base42, opts = {edit_anchors = true}, label = "next-line anchor replace"); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "&b 42") && strings.contains(string(res.bytes), "use: *b"), string(res.bytes))
	}
	if res, ok := testkit.run_edit(t, yaml_ops(), "base:\n  &b # keep\n  x: 1\nuse: *b\n", set_base42, {edit_anchors = true}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "&b 42 # keep"), string(res.bytes))
		testing.expect_value(t, yaml.validate(res.bytes), nil)
	}

	// 3. Merge-key consumer follows anchor edit in place; anchored mapping key rename keeps `&k`.
	if res, ok := expect_yaml_edit_parity(
		t,
		"base: &b\n  x: 1\n  y: 2\nsvc:\n  <<: *b\n  y: 9\n",
		"base: {x: 42, y: 2}\nsvc: {y: 9, x: 42}\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) { _, _ = edit.set_path(ov, path_steps("base.x"), edit.val_int(42)) },
		.Yaml_Merge,
		{edit_anchors = true},
		want_bytes = "base: &b\n  x: 42\n  y: 2\nsvc:\n  <<: *b\n  y: 9\n",
		label = "merge consumer follows anchor",
	); ok {
		edit.destroy_commit_result(&res)
	}
	testkit.expect_edit(t, yaml_ops(), "&k foo: 1\nbar: *k\n", "&k baz: 1\nbar: *k\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.rename_member(ov, rh, "foo", "baz"), nil)
	}, {edit_anchors = true})

	// 4. Safety refusals under `edit_anchors = true` (alias edit, live anchor delete, clobbering nested `&i`), plus `reflow = true` recovery.
	nest_src := "base: &b\n  inner: &i\n    v: 1\nuse_b: *b\nuse_i: *i\n"
	testkit.expect_edit_refusal(t, yaml_ops(), nest_src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, path_steps("use_b.inner.v"), edit.val_int(9))
	}, .Alias_Unshare, .Alias_Edit_Requires_Reflow, {edit_anchors = true})
	testkit.expect_edit_refusal(t, yaml_ops(), nest_src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_ = edit.del_path(ov, path_steps("base"))
	}, .Alias_Unshare, .Alias_Edit_Requires_Reflow, {edit_anchors = true})
	clobber_base :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, path_steps("base"), edit.val_int(0))
	}
	testkit.expect_edit_refusal(t, yaml_ops(), nest_src, clobber_base, .Alias_Unshare, .Alias_Edit_Requires_Reflow, {edit_anchors = true})
	if res, ok := expect_yaml_edit_parity(t, nest_src, "base: 0\nuse_b: 0\nuse_i: {v: 1}\n", clobber_base, opts = {edit_anchors = true, reflow = true}, label = "nested unshare with outer edit_anchors"); ok {
		edit.destroy_commit_result(&res)
	}

	// 5. Combined `edit_anchors = true, reflow = true` + restyling anchored container keeps single `&b`.
	mix_src := "base: &b\n  x: 1\n  y: 2\nsvc: *b\nother: *b\n"
	if res, ok := expect_yaml_edit_parity(t, mix_src, "base: {x: 99, y: 2}\nsvc: {x: 1, y: 88}\nother: {x: 99, y: 2}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, _ = edit.set_path(ov, path_steps("base.x"), edit.val_int(99))
		_, _ = edit.set_path(ov, path_steps("svc.y"), edit.val_int(88))
	}, opts = {edit_anchors = true, reflow = true}, label = "edit_anchors + reflow mixed"); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "base: &b\n") && strings.contains(string(res.bytes), "other: *b\n"), string(res.bytes))
	}
	if res, ok := testkit.run_edit(t, yaml_ops(), mix_src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		bh, _ := edit.handle_for_base(ov, base_at(doc, "base"))
		testing.expect_value(t, edit.set_style(ov, bh, .Flow), nil)
	}, {edit_anchors = true, reflow = true}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, strings.count(string(res.bytes), "&b"), 1)
		testing.expect(t, strings.contains(string(res.bytes), "base: &b {"), string(res.bytes))
		testing.expect_value(t, yaml.validate(res.bytes), nil)
	}

	// 6. Deleting/renaming `.@anchor` or setting `.@alias` on live-aliased anchor refuses without reflow, unshares with reflow.
	live_src := "other: &o 9\nbase: &b\n  x: 1\nuse: *b\n"
	live_cases := [?]struct { mutate: testkit.Edit_Mutate_Proc, must_have, must_not: string } {
		{proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) { bh, _ := edit.handle_for_base(ov, base_at(doc, "base")); testing.expect_value(t, edit.del_fact(ov, bh, .Anchor), nil) }, "", "&b"},
		{proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) { bh, _ := edit.handle_for_base(ov, base_at(doc, "base")); testing.expect_value(t, edit.set_fact(ov, bh, .Anchor, {"c"}), nil) }, "&c", ""},
		{proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) { bh, _ := edit.handle_for_base(ov, base_at(doc, "base")); testing.expect_value(t, edit.set_fact(ov, bh, .Alias, {"o"}), nil) }, "", ""},
	}
	for c in live_cases {
		testkit.expect_edit_refusal(t, yaml_ops(), live_src, c.mutate, .Alias_Unshare, .Alias_Edit_Requires_Reflow, {edit_anchors = true})
		if res, ok := testkit.run_edit(t, yaml_ops(), live_src, c.mutate, {edit_anchors = true, reflow = true}); ok {
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, yaml.validate(res.bytes), nil)
			if c.must_have != "" { testing.expect(t, strings.contains(string(res.bytes), c.must_have), string(res.bytes)) }
			if c.must_not != "" { testing.expect(t, !strings.contains(string(res.bytes), c.must_not), string(res.bytes)) }
		}
	}

	// 7. Unaliased nested anchor inside a live-aliased anchor is editable; simultaneous anchor reorder + edit refuses without reflow.
	testkit.expect_edit(t, yaml_ops(), "base: &b\n  inner: &u\n    v: 1\n  keep: 2\nuse: *b\n", "base: &b\n  keep: 2\nuse: *b\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		testing.expect_value(t, edit.del_path(ov, path_steps("base.inner")), nil)
	}, {edit_anchors = true})
	reorder_edit :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.reorder(ov, rh, {1, 0}), nil)
		_, _ = edit.set_path(ov, path_steps("base.x"), edit.val_int(9))
	}
	testkit.expect_edit_refusal(t, yaml_ops(), "base: &b\n  x: 1\nuse: *b\n", reorder_edit, .Layout_Conflict, .Layout_Reflow_Needed, {edit_anchors = true})
	if res, ok := testkit.run_edit(t, yaml_ops(), "base: &b\n  x: 1\nuse: *b\n", reorder_edit, {edit_anchors = true, reflow = true}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, yaml.validate(res.bytes), nil)
	}
}

// In-place `.@style` edits on unchanged YAML `.Ancestor` nodes: radix styles, `.@style = null` resets,
// mismatched-style refusals, and non-root anchored container reflow without duplicate `&anchor`.
@(test)
yaml_edit_ancestor_style_set_reset_and_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Setting hex/octal on existing integers and clearing styles with `del_fact(.Style)`.
	testkit.expect_edit(t, yaml_ops(), "n: 255\no: 63\nsq: 'hello'\nh: 0x10\n", "n: 0xff\no: 0o77\nsq: hello\nh: 16\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		nh, _ := edit.handle_for_base(ov, base_at(doc, "n"))
		oh, _ := edit.handle_for_base(ov, base_at(doc, "o"))
		sqh, _ := edit.handle_for_base(ov, base_at(doc, "sq"))
		hh, _ := edit.handle_for_base(ov, base_at(doc, "h"))
		testing.expect_value(t, edit.set_style(ov, nh, .Hex), nil)
		testing.expect_value(t, edit.set_style(ov, oh, .Octal), nil)
		testing.expect_value(t, edit.del_fact(ov, sqh, .Style), nil)
		testing.expect_value(t, edit.del_fact(ov, hh, .Style), nil)
	})

	// 2. YAML 1.1 octal (`077`) and binary (`0b...`) set and reset on `.Ancestor` integers.
	{
		y11 := tape.Yaml_Options{dialect = .Yaml_1_1}
		doc, berr := yaml.build(transmute([]u8)string("o: 63\nb: 5\nc: 0b101\n"), .Yaml_1_2, {format = y11})
		defer tape.destroy(&doc)
		expect_nil(t, berr)
		ov: yaml.Overlay
		_ = yaml.edit_init(&ov, &doc)
		defer yaml.edit_destroy(&ov)
		oh, _ := edit.handle_for_base(&ov, base_at(&doc, "o"))
		bh, _ := edit.handle_for_base(&ov, base_at(&doc, "b"))
		ch, _ := edit.handle_for_base(&ov, base_at(&doc, "c"))
		_ = edit.set_style(&ov, oh, .Octal)
		_ = edit.set_style(&ov, bh, .Binary)
		_ = edit.del_fact(&ov, ch, .Style)
		res, cerr := yaml.commit(&ov, .Yaml_1_2, {format = y11}, context.allocator)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "o: 077\nb: 0b101\nc: 5\n")
	}

	// 3. Mismatched styles on `.Ancestor` nodes refuse cleanly with `.Fact_No_Place`.
	Bad_Case :: struct { path: string, style: tape.Style }
	for c in ([?]Bad_Case{{"s", .Hex}, {"neg", .Hex}, {"n", .Single}, {"n", .Binary}, {"s", .Flow}}) {
		cc := c
		testkit.expect_edit_refusal(t, yaml_ops(), "s: hi\nn: 10\nneg: -5\n", &cc, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document, user: rawptr) {
			bc := (^Bad_Case)(user)
			h, _ := edit.handle_for_base(ov, base_at(doc, bc.path))
			_ = edit.set_style(ov, h, bc.style)
		}, .Format_Impossible, .Fact_No_Place)
	}

	// 4. Unaliased anchored flow container reflowed to block keeps single `&u`; `.Style = .Block` + new `.Tag` keeps sibling comments.
	if res, ok := testkit.run_edit(t, yaml_ops(), "a: &u [1, 2]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ah, _ := edit.handle_for_base(ov, base_at(doc, "a"))
		_ = edit.set_style(ov, ah, .Block)
	}, {reflow = true}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, strings.count(string(res.bytes), "&u"), 1)
		testing.expect_value(t, yaml.validate(res.bytes), nil)
	}
	if res, ok := testkit.run_edit(t, yaml_ops(), "a: {x: 1}\nkeep: 'lit' # stay\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		ah, _ := edit.handle_for_base(ov, base_at(doc, "a"))
		_ = edit.set_style(ov, ah, .Block)
		_ = edit.set_fact(ov, ah, .Tag, {"!t"})
	}, {reflow = true}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect(t, strings.contains(string(res.bytes), "!t") && strings.contains(string(res.bytes), "keep: 'lit' # stay\n"), string(res.bytes))
		testing.expect_value(t, yaml.validate(res.bytes), nil)
	}
}

@(test)
yaml_delete_preserves_floating_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	expect_edit_rules(t, {
		// 1. Blank-line-fenced floating comment between deleted item and next sibling survives.
		{src = "a: 1\n\n# floating\n\nb: 2\n", op = .Remove, path = "a", want = "# floating\n\nb: 2\n"},
		{src = "z: 0\na: 1\n\n# floating\n\nb: 2\n", op = .Remove, path = "a", want = "z: 0\n\n# floating\n\nb: 2\n"},
		{src = "z: 0\n\na: 1\n\n# float1\n\n# float2\n\nb: 2\n", op = .Remove, path = "a", want = "z: 0\n\n# float1\n\n# float2\n\nb: 2\n"},
		// 2. Nested block mapping and compact sequence entry preserve blank-line-fenced floating comments.
		{src = "m:\n  a: 1\n\n  # floating\n\n  b: 2\n", op = .Remove, path = "m.a", want = "m:\n  # floating\n\n  b: 2\n"},
		{src = "- a: 1\n\n  # floating\n\n  b: 2\n", op = .Remove, path = "0.a", want = "-\n\n  # floating\n\n  b: 2\n"},
		// 3. Blank-line-fenced indented floating comment after scalar is neither swallowed by `a` nor `b`.
		{src = "a: 1\n\n  # indented floating\n\nb: 2\n", op = .Remove, path = "a", want = "  # indented floating\n\nb: 2\n"},
		{src = "a: 1\n\n  # indented floating\n\nb: 2\n", op = .Remove, path = "b", want = "a: 1\n\n  # indented floating\n\n"},
	})
}

@(private = "file")
doc_has_comment_fact :: proc(doc: ^tape.Document, kind: tape.Fact_Kind, want: string) -> bool {
	for f in doc.facts {
		if f.kind != kind { continue }
		if string(tape.span_bytes(doc, f.lo, f.n)) == want { return true }
	}
	return false
}

@(test)
yaml_reflow_unshare_preserves_comments :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	drop_a :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_member(ov, rh, "a"), nil)
	}
	drop_base :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_member(ov, rh, "base"), nil)
	}

	// 1. Repro: `drop input.a` on anchored block mapping preserves inline comment on last child.
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x\n  v: 1 # comment v\nb: *x\n",
		"b: {v: 1}\n",
		drop_a,
		opts = {reflow = true},
		want_bytes = "b:\n  v: 1 # comment v\n",
		label = "drop anchor preserves last-child inline comment",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# comment v"), string(res.bytes))
	}

	// 2. `drop input.a` with anchor inline + head before first child + child inlines + foot + 2 surviving aliases.
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x # anchor inline\n  # head v\n  v: 1 # comment v\n  w: 2 # comment w\n  # foot x\nb: *x\nc: *x\n",
		"b: {v: 1, w: 2}\nc: {v: 1, w: 2}\n",
		drop_a,
		opts = {reflow = true},
		want_bytes = "b: &x # anchor inline\n  # head v\n  v: 1 # comment v\n  w: 2 # comment w\n  # foot x\nc: *x\n",
		label = "drop anchor moves &x and all comments to first alias",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment, "# anchor inline") || doc_has_comment_fact(&rebuilt, .Comment_Inline, "# anchor inline"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment, "# head v"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# comment v"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# comment w"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Foot, "# foot x"), string(res.bytes))
	}

	// 3. `drop input.a` with 1 surviving alias inlines standalone block node with anchor inline + head + child inline + foot.
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x # anchor inline\n  # head v\n  v: 1 # comment v\n  # foot x\nb: *x\n",
		"b: {v: 1}\n",
		drop_a,
		opts = {reflow = true},
		want_bytes = "b: # anchor inline\n  # head v\n  v: 1 # comment v\n  # foot x\n",
		label = "drop anchor single alias preserves all comments",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, !strings.contains(string(res.bytes), "&x"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# anchor inline"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment, "# head v"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# comment v"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Foot, "# foot x"), string(res.bytes))
	}

	// 4. `drop input.a` on scalar & empty anchors with inline comments (1 alias and 2 aliases).
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x 42 # scalar cmt\nb: *x\n",
		"b: 42\n",
		drop_a,
		opts = {reflow = true},
		want_bytes = "b: 42 # scalar cmt\n",
		label = "drop scalar anchor preserves inline comment",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# scalar cmt"), string(res.bytes))
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x 42 # scalar cmt\nb: *x\nc: *x\n",
		"b: 42\nc: 42\n",
		drop_a,
		opts = {reflow = true},
		want_bytes = "b: &x 42 # scalar cmt\nc: *x\n",
		label = "drop scalar anchor 2 aliases preserves inline comment",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# scalar cmt"), string(res.bytes))
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x # empty cmt\nb: *x\n",
		"b: null\n",
		drop_a,
		opts = {reflow = true},
		want_bytes = "b: null # empty cmt\n",
		label = "drop empty scalar anchor preserves inline comment",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# empty cmt"), string(res.bytes))
	}

	// 5. Flow alias targets (`b: [*x]`, `b: [*x, *x]`, `b: { k: *x }`) stay valid YAML when unsharing commented anchors.
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x # anchor inline\n  # head v\n  v: 1 # comment v\n  # foot x\nb: [*x]\n",
		"b: [{v: 1}]\n",
		drop_a,
		opts = {reflow = true},
		label = "flow seq target commented block anchor",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment, "# anchor inline"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment, "# head v"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# comment v"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Foot, "# foot x"), string(res.bytes))
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x # anchor inline\n  # head v\n  v: 1 # comment v\nb: [*x, *x]\n",
		"b: [{v: 1}, {v: 1}]\n",
		drop_a,
		opts = {reflow = true},
		label = "flow seq target 2 aliases commented block anchor",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, strings.contains(string(res.bytes), "&x") && strings.contains(string(res.bytes), "*x"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# comment v"), string(res.bytes))
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x\n  v: 1 # comment v\nb: { k: *x }\n",
		"b: {k: {v: 1}}\n",
		drop_a,
		opts = {reflow = true},
		label = "flow map target commented block anchor",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# comment v"), string(res.bytes))
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x 42 # scalar cmt\nb: [*x]\n",
		"b: [42]\n",
		drop_a,
		opts = {reflow = true},
		label = "flow seq target commented scalar anchor",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# scalar cmt"), string(res.bytes))
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x 42 # scalar cmt\nb: [*x, 99]\n",
		"b: [42, 99]\n",
		drop_a,
		opts = {reflow = true},
		label = "flow seq target with trailing sibling commented scalar anchor",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# scalar cmt"), string(res.bytes))
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x 42 # scalar cmt\nb: { k: *x, m: 2 }\n",
		"b: {k: 42, m: 2}\n",
		drop_a,
		opts = {reflow = true},
		label = "flow map target with trailing sibling commented scalar anchor",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# scalar cmt"), string(res.bytes))
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x 42 # scalar cmt\nb: [*x]\nc: *x\n",
		"b: [42]\nc: 42\n",
		drop_a,
		opts = {reflow = true},
		label = "flow seq target 2 aliases commented scalar anchor",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, strings.contains(string(res.bytes), "&x 42") && strings.contains(string(res.bytes), "c: *x\n"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# scalar cmt"), string(res.bytes))
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x | # lit cmt\n  one\n  two\nb: [*x]\n",
		"b: [\"one\\ntwo\\n\"]\n",
		drop_a,
		opts = {reflow = true},
		label = "flow seq target commented block scalar anchor",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment, "# lit cmt"), string(res.bytes))
	}

	// 6. Block sequence targets and sibling-comment boundary isolation (never steal `# about b`).
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x\n  # head v\n  v: 1 # comment v\nitems:\n  - *x\n",
		"items: [{v: 1}]\n",
		drop_a,
		opts = {reflow = true},
		want_bytes = "items:\n  -\n    # head v\n    v: 1 # comment v\n",
		label = "block seq target head comment stays head",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment, "# head v"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# comment v"), string(res.bytes))
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x\n  # head v\n  v: 1 # comment v\nitems:\n  - *x # item cmt\n",
		"items: [{v: 1}]\n",
		drop_a,
		opts = {reflow = true},
		want_bytes = "items:\n  - # item cmt\n    # head v\n    v: 1 # comment v\n",
		label = "block seq target preserves existing item inline comment",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# item cmt"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment, "# head v"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# comment v"), string(res.bytes))
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x\n  v: 1 # comment v\n# about b\nb: *x\n",
		"b: {v: 1}\n",
		drop_a,
		opts = {reflow = true},
		want_bytes = "# about b\nb:\n  v: 1 # comment v\n",
		label = "sibling comment at parent col not stolen",
	); ok {
		edit.destroy_commit_result(&res)
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x\n- 1 # elem 1\n# about b\nb: *x\n",
		"b: [1]\n",
		drop_a,
		opts = {reflow = true},
		want_bytes = "# about b\nb:\n- 1 # elem 1\n",
		label = "0-indented seq sibling comment not stolen",
	); ok {
		edit.destroy_commit_result(&res)
	}

	// 7. Anchor unshare via `set` on anchor, `<<:` merge alias unshare (block + flow), and anchor reorder with comments.
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x # anchor inline\n  # head v\n  v: 1 # comment v\nb: *x\nc: *x\n",
		"a: {v: 99}\nb: {v: 1}\nc: {v: 1}\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			_, serr := edit.set_path(ov, path_steps("a.v"), edit.val_int(99))
			testing.expect_value(t, serr, nil)
		},
		opts = {reflow = true},
		want_bytes = "a: # anchor inline\n  # head v\n  v: 99 # comment v\nb: &x # anchor inline\n  # head v\n  v: 1 # comment v\nc: *x\n",
		label = "set on anchor preserves comments on both anchor and moved alias",
	); ok {
		edit.destroy_commit_result(&res)
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"base: &b # base inline\n  # head x\n  x: 1 # comment x\nchild:\n  <<: *b\n  y: 2 # comment y\n",
		"child: {y: 2, x: 1}\n",
		drop_base,
		.Yaml_Merge,
		opts = {reflow = true},
		want_bytes = "child:\n  <<: # base inline\n    # head x\n    x: 1 # comment x\n  y: 2 # comment y\n",
		label = "drop merge anchor block target preserves comments",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes, .Yaml_Merge)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment, "# head x"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# comment x"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# comment y"), string(res.bytes))
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"base: &b\n  x: 1 # comment x\nchild:\n  <<: [*b]\n  y: 2\n",
		"child: {y: 2, x: 1}\n",
		drop_base,
		.Yaml_Merge,
		opts = {reflow = true},
		label = "drop merge anchor flow seq target stays valid and preserves comment",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes, .Yaml_Merge)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# comment x"), string(res.bytes))
	}
	if res, ok := expect_yaml_edit_parity(
		t,
		"a: &x # anchor inline\n  # head v\n  v: 1 # comment v\n  # foot x\nb: *x\n",
		"b: {v: 1}\na: {v: 1}\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			rh, _ := edit.ensure_root(ov)
			testing.expect_value(t, edit.reorder(ov, rh, {1, 0}), nil)
		},
		want_bytes = "b: &x # anchor inline\n  # head v\n  v: 1 # comment v\n  # foot x\na: *x\n",
		label = "anchor reorder moves block comments cleanly without duplicating",
	); ok {
		defer edit.destroy_commit_result(&res)
		rebuilt, rerr := yaml.build(res.bytes)
		defer tape.destroy(&rebuilt)
		expect_nil(t, rerr)
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment, "# anchor inline") || doc_has_comment_fact(&rebuilt, .Comment_Inline, "# anchor inline"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment, "# head v"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Inline, "# comment v"), string(res.bytes))
		testing.expect(t, doc_has_comment_fact(&rebuilt, .Comment_Foot, "# foot x"), string(res.bytes))
	}
}

@(test)
yaml_edit_sibling_quote_and_same_anchor_alias_crossing :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Task 1: Inserting a string into a single-quoted YAML sequence/mapping inherits `'...'`.
	testkit.expect_edit_str(t, yaml_ops(), "a: 'one'\nb: 'two'\n", "a: 'one'\nb: 'two'\nc: 'three'\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		_, err := edit.insert_member(ov, rh, -1, "c", edit.val_string("three"))
		testing.expect_value(t, err, nil)
	})
	testkit.expect_edit_str(t, yaml_ops(), "['a', 'b']\n", "['a', 'b', 'c']\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		_, err := edit.insert_element(ov, rh, -1, edit.val_string("c"))
		testing.expect_value(t, err, nil)
	})

	// Task 4: Two aliases pointing to the SAME anchor definition can cross freely even when `&x` is defined >1 time in doc.
	src := "d1: &x 1\nl:\n  - *x\n  - *x\nd2: &x 2\n"
	testkit.expect_edit_str(t, yaml_ops(), src, src, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		lh, _ := edit.handle_for_base(ov, base_at(doc, "l"))
		testing.expect_value(t, edit.reorder(ov, lh, {1, 0}), nil)
	})
}
