package yaml_tests

import "base:runtime"
import "core:strings"
import "core:testing"
import "stury:lib/ops/edit"
import "stury:testkit"
import "stury:formats/yaml"

@(test)
anchor_reorder_moves_anchor_to_new_first_use :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Group 2 anchor reorder works by default (`reflow = false`): moves `&a` to the new first use and turns old anchor into `*a`.
	expect_edit_rules(t, {
		// Block mapping with block container anchor + untouched sibling.
		{
			src  = "a: &x\n  k: 1\n  m: 2\nb: *x\nc: 3 # keep\n",
			op   = .Reorder,
			text = "102",
			want = "b: &x\n  k: 1\n  m: 2\na: *x\nc: 3 # keep\n",
		},
		// Scalar anchor + multiple aliases: earliest alias in new order receives `&x`, others stay `*x`.
		{
			src  = "a: &x 1\nb: *x\nc: *x\nd: 9\n",
			op   = .Reorder,
			text = "2103",
			want = "c: &x 1\nb: *x\na: *x\nd: 9\n",
		},
		// Tagged anchor preserves tag on the moved anchor.
		{
			src  = "a: !!str &x 1\nb: *x\n",
			op   = .Reorder,
			text = "10",
			want = "b: !!str &x 1\na: *x\n",
		},
		// Block scalar anchor with no trailing newline (`open_end`).
		{
			src  = "a: &x |\n  one\n  two\nb: *x",
			op   = .Reorder,
			text = "10",
			want = "b: &x |\n  one\n  two\na: *x",
		},
		// Flow mapping with anchor + untouched sibling.
		{
			src  = "f: {a: &x [1, 2], b: *x, c: 3}\n",
			op   = .Reorder,
			path = "f",
			text = "102",
			want = "f: {b: &x [1, 2], a: *x, c: 3}\n",
		},
		// Block container anchor moving into a flow alias target.
		{
			src  = "a: &x\n  k: 1\nb: [*x]\n",
			op   = .Reorder,
			text = "10",
			want = "b: [&x {k: 1}]\na: *x\n",
		},
	})

	// Nested block sequence items containing `&c` and `*c`, plus an untouched 3rd sibling: verify round-trip data equality!
	seq_src := transmute([]u8)string("- name: first\n  cfg: &c\n    port: 80\n- name: second\n  cfg: *c\n- name: third # untouched\n  port: 443\n")
	doc, berr := yaml.build(seq_src)
	defer yaml.destroy(&doc)
	expect_nil(t, berr)

	ov: yaml.Overlay
	testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
	defer yaml.edit_destroy(&ov)
	rh, _ := edit.ensure_root(&ov)
	testing.expect_value(t, edit.reorder(&ov, rh, {1, 0, 2}), nil)

	res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, cerr, nil)
	got := string(res.bytes)
	testing.expect(t, strings.contains(got, "- name: third # untouched\n  port: 443\n"), got)

	rebuilt, rerr := yaml.build(res.bytes)
	defer yaml.destroy(&rebuilt)
	expect_nil(t, rerr)
	// Verify item 0 is now `second` with `cfg.port == 80`, item 1 is `first` with `cfg.port == 80`, item 2 is `third`.
	want_doc, _ := yaml.build(transmute([]u8)string("- name: second\n  cfg:\n    port: 80\n- name: first\n  cfg:\n    port: 80\n- name: third\n  port: 443\n"))
	defer yaml.destroy(&want_doc)
	testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "nested seq anchor reorder"))
}

@(test)
group3_reflow_alias_unsharing :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Editing through `*x` refuses without reflow, and cleanly unshares ONLY `b` under `reflow = true` while `a` and `c` keep original value!
	{
		src := transmute([]u8)string("a: &x\n  k: 1\n  m: 2\nb: *x\nc: *x\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, path_steps("b.k"), edit.val_int(99))
		testing.expect_value(t, serr, nil)

		_, e_no := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
		ref, is_ref := e_no.(edit.Refusal)
		testing.expectf(t, is_ref && ref.group == .Alias_Unshare && ref.kind == .Alias_Edit_Requires_Reflow, "alias edit no reflow: %v", e_no)

		res, e_yes := yaml.commit(&ov, .Yaml_1_2, {reflow = true})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, e_yes, nil)
		testing.expect(t, len(res.rewritten) > 0)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "a: &x\n  k: 1\n  m: 2\n") && strings.contains(got, "c: *x\n"), got)

		rebuilt, rerr := yaml.build(res.bytes)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
		want_doc, _ := yaml.build(transmute([]u8)string("a: {k: 1, m: 2}\nb: {k: 99, m: 2}\nc: {k: 1, m: 2}\n"))
		defer yaml.destroy(&want_doc)
		testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "unshare alias edit"))
	}

	// 2. Editing inside an anchored node `a` with live aliases `b: *x` and `c: *x`: unshares `a`, moves `&x` to `b`, `c` stays `*x`!
	{
		src := transmute([]u8)string("a: &x\n  k: 1\n  m: 2\nb: *x\nc: *x\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, path_steps("a.k"), edit.val_int(77))
		testing.expect_value(t, serr, nil)

		_, e_no := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
		ref, is_ref := e_no.(edit.Refusal)
		testing.expectf(t, is_ref && ref.group == .Alias_Unshare && ref.kind == .Alias_Edit_Requires_Reflow, "anchor edit no reflow: %v", e_no)

		res, e_yes := yaml.commit(&ov, .Yaml_1_2, {reflow = true})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, e_yes, nil)
		testing.expect(t, len(res.rewritten) > 0)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "c: *x\n"), got)

		rebuilt, rerr := yaml.build(res.bytes)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
		want_doc, _ := yaml.build(transmute([]u8)string("a: {k: 77, m: 2}\nb: {k: 1, m: 2}\nc: {k: 1, m: 2}\n"))
		defer yaml.destroy(&want_doc)
		testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "unshare anchor edit"))
	}

	// 3. Editing BOTH anchor `a.k` AND first alias `b.m` while `c: *x` remains unedited!
	{
		src := transmute([]u8)string("a: &x\n  k: 1\n  m: 2\nb: *x\nc: *x\n")
		doc, _ := yaml.build(src)
		defer yaml.destroy(&doc)

		ov: yaml.Overlay
		_ = yaml.edit_init(&ov, &doc)
		defer yaml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, path_steps("a.k"), edit.val_int(10))
		_, _ = edit.set_path(&ov, path_steps("b.m"), edit.val_int(20))

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = true})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)

		rebuilt, rerr := yaml.build(res.bytes)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
		want_doc, _ := yaml.build(transmute([]u8)string("a: {k: 10, m: 2}\nb: {k: 1, m: 20}\nc: {k: 1, m: 2}\n"))
		defer yaml.destroy(&want_doc)
		testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "unshare both anchor and alias"))
	}

	// 4. Editing inside a flow alias `arr: [*x, *x]` unshares only element 0; element 1 stays `*x`.
	{
		src := transmute([]u8)string("base: &x {k: 1, m: 2}\narr: [*x, *x]\n")
		doc, _ := yaml.build(src)
		defer yaml.destroy(&doc)

		ov: yaml.Overlay
		_ = yaml.edit_init(&ov, &doc)
		defer yaml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, path_steps("arr.0.k"), edit.val_int(5))

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = true})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect(t, strings.contains(string(res.bytes), "*x]"), string(res.bytes))

		rebuilt, rerr := yaml.build(res.bytes)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
		want_doc, _ := yaml.build(transmute([]u8)string("base: {k: 1, m: 2}\narr: [{k: 5, m: 2}, {k: 1, m: 2}]\n"))
		defer yaml.destroy(&want_doc)
		testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "unshare flow alias"))
	}
}

@(test)
group3_reflow_merge_key_override_and_expansion :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Modifying a merged member writes an explicit override key while keeping `<<: *b`, `base`, and `other` byte-exact!
	{
		src := transmute([]u8)string("base: &b\n  x: 1\n  y: 2\nchild:\n  <<: *b\n  y: 9\nother: 10 # keep\n")
		doc, berr := yaml.build(src, .Yaml_Merge)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, path_steps("child.x"), edit.val_int(42))
		testing.expect_value(t, serr, nil)

		_, e_no := yaml.commit(&ov, .Yaml_Merge, {reflow = false})
		ref, is_ref := e_no.(edit.Refusal)
		testing.expectf(t, is_ref && ref.group == .Alias_Unshare && ref.kind == .Alias_Edit_Requires_Reflow, "merge override no reflow: %v", e_no)

		res, e_yes := yaml.commit(&ov, .Yaml_Merge, {reflow = true})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, e_yes, nil)
		got := string(res.bytes)
		testing.expect(t, strings.contains(got, "<<: *b"), got)
		testing.expect(t, strings.contains(got, "base: &b\n  x: 1\n  y: 2\n") && strings.contains(got, "other: 10 # keep\n"), got)

		rebuilt, rerr := yaml.build(res.bytes, .Yaml_Merge)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
		want_doc, _ := yaml.build(transmute([]u8)string("base: {x: 1, y: 2}\nchild: {y: 9, x: 42}\nother: 10\n"))
		defer yaml.destroy(&want_doc)
		testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "merge override block"))
	}

	// 2. Modifying a merged member inside a flow mapping writes an explicit override key inside `{...}`.
	{
		src := transmute([]u8)string("base: &b {x: 1, y: 2}\nchild: {<<: *b, y: 9}\n")
		doc, _ := yaml.build(src, .Yaml_Merge)
		defer yaml.destroy(&doc)

		ov: yaml.Overlay
		_ = yaml.edit_init(&ov, &doc)
		defer yaml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, path_steps("child.x"), edit.val_int(42))

		res, cerr := yaml.commit(&ov, .Yaml_Merge, {reflow = true})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "base: &b {x: 1, y: 2}\nchild: {<<: *b, y: 9, x: 42}\n")
	}

	// 3. Deleting a merged member refuses without reflow, and expands `<<: *b` into explicit members minus the deleted key under `reflow = true`!
	{
		src := transmute([]u8)string("base: &b\n  x: 1\n  y: 2\n  z: 3\nchild:\n  <<: *b\n  y: 9\nother: 10 # keep\n")
		doc, berr := yaml.build(src, .Yaml_Merge)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		ch, _ := edit.handle_for_base(&ov, base_at(&doc, "child"))
		testing.expect_value(t, edit.del_member(&ov, ch, "x"), nil)

		_, e_no := yaml.commit(&ov, .Yaml_Merge, {reflow = false})
		ref, is_ref := e_no.(edit.Refusal)
		testing.expectf(t, is_ref && ref.group == .Alias_Unshare && ref.kind == .Alias_Edit_Requires_Reflow, "merge delete no reflow: %v", e_no)

		res, e_yes := yaml.commit(&ov, .Yaml_Merge, {reflow = true})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, e_yes, nil)
		got := string(res.bytes)
		testing.expect(t, !strings.contains(got, "<<:"), got)
		testing.expect(t, strings.contains(got, "base: &b\n  x: 1\n  y: 2\n  z: 3\n") && strings.contains(got, "other: 10 # keep\n"), got)

		rebuilt, rerr := yaml.build(res.bytes, .Yaml_Merge)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
		want_doc, _ := yaml.build(transmute([]u8)string("base: {x: 1, y: 2, z: 3}\nchild: {y: 9, z: 3}\nother: 10\n"))
		defer yaml.destroy(&want_doc)
		testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "merge delete expand"))
	}

	// 4. Deleting an explicit override `y` that ALSO exists in `<<: *b` expands `<<: *b` so `base.y` does not resurface!
	{
		src := transmute([]u8)string("base: &b {x: 1, y: 2, z: 3}\nchild: {<<: *b, y: 9}\n")
		doc, _ := yaml.build(src, .Yaml_Merge)
		defer yaml.destroy(&doc)

		ov: yaml.Overlay
		_ = yaml.edit_init(&ov, &doc)
		defer yaml.edit_destroy(&ov)
		ch, _ := edit.handle_for_base(&ov, base_at(&doc, "child"))
		testing.expect_value(t, edit.del_member(&ov, ch, "y"), nil)

		res, cerr := yaml.commit(&ov, .Yaml_Merge, {reflow = true})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect(t, !strings.contains(string(res.bytes), "<<:"), string(res.bytes))

		rebuilt, rerr := yaml.build(res.bytes, .Yaml_Merge)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
		want_doc, _ := yaml.build(transmute([]u8)string("base: {x: 1, y: 2, z: 3}\nchild: {x: 1, z: 3}\n"))
		defer yaml.destroy(&want_doc)
		testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "merge delete explicit shadow"))
	}

	// 5. Editing `base.x` when `child` uses `<<: *b`: refuses without reflow; unshares `base` under `reflow = true` so `child.x` keeps `1`!
	{
		src := transmute([]u8)string("base: &b\n  x: 1\n  y: 2\nchild:\n  <<: *b\n  y: 9\n")
		doc, _ := yaml.build(src, .Yaml_Merge)
		defer yaml.destroy(&doc)

		ov: yaml.Overlay
		_ = yaml.edit_init(&ov, &doc)
		defer yaml.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, path_steps("base.x"), edit.val_int(100))

		_, e_no := yaml.commit(&ov, .Yaml_Merge, {reflow = false})
		ref, is_ref := e_no.(edit.Refusal)
		testing.expectf(t, is_ref && ref.group == .Alias_Unshare && ref.kind == .Alias_Edit_Requires_Reflow, "merge base edit no reflow: %v", e_no)

		res, cerr := yaml.commit(&ov, .Yaml_Merge, {reflow = true})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)

		rebuilt, rerr := yaml.build(res.bytes, .Yaml_Merge)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
		want_doc, _ := yaml.build(transmute([]u8)string("base: {x: 100, y: 2}\nchild: {y: 9, x: 1}\n"))
		defer yaml.destroy(&want_doc)
		testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "merge base unshare"))
	}

	// 6. Failing-allocator OOM sweep over anchor reorder + alias unsharing + merge-key expansion (`bad == 0`, zero leaks).
	{
		src := transmute([]u8)string("base: &b\n  x: 1\n  y: 2\nchild:\n  <<: *b\n  y: 9\n")
		doc, _ := yaml.build(src, .Yaml_Merge)
		defer yaml.destroy(&doc)
		Sweep_Ctx :: struct {
			doc: ^yaml.Document,
		}
		sweep_merge := proc(data: rawptr, a: runtime.Allocator) {
			sc := (^Sweep_Ctx)(data)
			ov: yaml.Overlay
			if yaml.edit_init(&ov, sc.doc, a) != nil { return }
			defer yaml.edit_destroy(&ov)
			ch, cerr := edit.handle_for_base(&ov, base_at(sc.doc, "child"))
			if cerr != nil { return }
			if edit.del_member(&ov, ch, "x") != nil { return }
			res, err := yaml.commit(&ov, .Yaml_Merge, {reflow = true}, a)
			if err == nil { edit.destroy_commit_result(&res) }
		}
		sc := Sweep_Ctx{&doc}
		sw := testkit.sweep_failures(sweep_merge, &sc)
		testing.expectf(t, sw.bad == 0 && sw.refused >= 1, "merge reflow OOM sweep: %v", sw)
	}
}

@(test)
block_delete_and_reorder_lossless :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Block mapping delete + reorder: deletes comments of removed key, preserves comments of surviving keys,
	//    excludes deleted key's blank-line gap, and leaves untargeted sibling bytes untouched.
	{
		src := transmute([]u8)string(
			"# header\n" +
			"keep_before: 10 # stay\n" +
			"cfg:\n" +
			"  # drop a\n" +
			"  a: 1 # inline a\n" +
			"\n" +
			"  # keep b\n" +
			"  b: 2 # inline b\n" +
			"  # keep c\n" +
			"  c: 3\n" +
			"keep_after: 20 # untouched\n",
		)
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		ch, _ := edit.handle_for_base(&ov, base_at(&doc, "cfg"))
		testing.expect_value(t, edit.del_member(&ov, ch, "a"), nil)
		testing.expect_value(t, edit.reorder(&ov, ch, {2, 1}), nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, len(res.rewritten), 0)
		want :=
			"# header\n" +
			"keep_before: 10 # stay\n" +
			"cfg:\n" +
			"  # keep c\n" +
			"  c: 3\n" +
			"  # keep b\n" +
			"  b: 2 # inline b\n" +
			"keep_after: 20 # untouched\n"
		testing.expect_value(t, string(res.bytes), want)

		rebuilt, rerr := yaml.build(res.bytes)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
		want_doc, _ := yaml.build(transmute([]u8)string("keep_before: 10\ncfg:\n  c: 3\n  b: 2\nkeep_after: 20\n"))
		defer yaml.destroy(&want_doc)
		testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "block map del+reorder"))
	}

	// 2. Block sequence delete + reorder + insert: preserves surviving comments & adjacent blank lines, drops removed comment.
	{
		src := transmute([]u8)string(
			"items:\n" +
			"  # one\n" +
			"  - first\n" +
			"\n" +
			"  # two\n" +
			"  - second # inline two\n" +
			"  # three\n" +
			"  - third\n" +
			"tail: ok # untouched\n",
		)
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		ih, _ := edit.handle_for_base(&ov, base_at(&doc, "items"))
		testing.expect_value(t, edit.del_element(&ov, ih, 2), nil)
		_, ierr := edit.insert_element(&ov, ih, -1, edit.val_string("fourth"))
		testing.expect_value(t, ierr, nil)
		testing.expect_value(t, edit.reorder(&ov, ih, {1, 0, 3}), nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		want :=
			"items:\n" +
			"  # two\n" +
			"  - second # inline two\n" +
			"\n" +
			"  # one\n" +
			"  - first\n" +
			"  - fourth\n" +
			"tail: ok # untouched\n"
		testing.expect_value(t, string(res.bytes), want)

		rebuilt, rerr := yaml.build(res.bytes)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
		want_doc, _ := yaml.build(transmute([]u8)string("items: [second, first, fourth]\ntail: ok\n"))
		defer yaml.destroy(&want_doc)
		testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "block seq del+reorder"))
	}

	// 3. Delete-all + reorder: empty order emits `{}` cleanly; delete-all + insert + reorder with open_end preserves no trailing newline.
	{
		src := transmute([]u8)string("m:\n  a: 1\n  b: 2\nkeep: 9\n")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		mh, _ := edit.handle_for_base(&ov, base_at(&doc, "m"))
		testing.expect_value(t, edit.reorder(&ov, mh, {1, 0}), nil)
		testing.expect_value(t, edit.del_member(&ov, mh, "a"), nil)
		testing.expect_value(t, edit.del_member(&ov, mh, "b"), nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "m: {}\nkeep: 9\n")
	}
	{
		src := transmute([]u8)string("a: 1\nb: 2")
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.del_member(&ov, rh, "a"), nil)
		testing.expect_value(t, edit.del_member(&ov, rh, "b"), nil)
		_, _ = edit.insert_member(&ov, rh, -1, "c", edit.val_int(3))
		_, _ = edit.insert_member(&ov, rh, -1, "d", edit.val_int(4))
		testing.expect_value(t, edit.reorder(&ov, rh, {3, 2}), nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "d: 4\nc: 3")
	}

	// 4. Compact mapping `- a: 1`: delete+reorder works without head comment, and still refuses head-comment move onto compact dash line.
	{
		src := transmute([]u8)string("- a: 1\n  b: 2\n  c: 3\n")
		doc, _ := yaml.build(src)
		defer yaml.destroy(&doc)
		ov: yaml.Overlay
		_ = yaml.edit_init(&ov, &doc)
		defer yaml.edit_destroy(&ov)
		mh, _ := edit.handle_for_base(&ov, base_at(&doc, "0"))
		testing.expect_value(t, edit.del_member(&ov, mh, "a"), nil)
		testing.expect_value(t, edit.reorder(&ov, mh, {2, 1}), nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "- c: 3\n  b: 2\n")
	}
	{
		src := transmute([]u8)string("- a: 1\n  b: 2\n  # head on c\n  c: 3\n")
		doc, _ := yaml.build(src)
		defer yaml.destroy(&doc)
		ov: yaml.Overlay
		_ = yaml.edit_init(&ov, &doc)
		defer yaml.edit_destroy(&ov)
		mh, _ := edit.handle_for_base(&ov, base_at(&doc, "0"))
		testing.expect_value(t, edit.del_member(&ov, mh, "a"), nil)
		testing.expect_value(t, edit.reorder(&ov, mh, {2, 1}), nil)

		_, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Layout_Reflow_Needed, "compact head comment refusal: %v", cerr)
	}

	// 5. Anchor/alias reorder + delete preserves anchor swap and duplicate-anchor shadowing refusal.
	{
		src := transmute([]u8)string("a: &x 1\nb: *x\nc: 2\n")
		doc, _ := yaml.build(src)
		defer yaml.destroy(&doc)
		ov: yaml.Overlay
		_ = yaml.edit_init(&ov, &doc)
		defer yaml.edit_destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect_value(t, edit.del_member(&ov, rh, "c"), nil)
		testing.expect_value(t, edit.reorder(&ov, rh, {1, 0}), nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, string(res.bytes), "b: &x 1\na: *x\n")
	}
	{
		src := transmute([]u8)string("l:\n  - &x 1\n  - &x 2\n  - 3\nb: *x\n")
		doc, _ := yaml.build(src)
		defer yaml.destroy(&doc)
		ov: yaml.Overlay
		_ = yaml.edit_init(&ov, &doc)
		defer yaml.edit_destroy(&ov)
		lh, _ := edit.handle_for_base(&ov, base_at(&doc, "l"))
		testing.expect_value(t, edit.del_element(&ov, lh, 2), nil)
		testing.expect_value(t, edit.reorder(&ov, lh, {1, 0}), nil)

		_, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Bad_Order, "dup anchor shadow refusal: %v", cerr)
	}
}

@(test)
multiline_flow_head_comments_on_reorder :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Multiline flow sequence with whole-line head comments + EOL comments + insert: comments move with their items.
	{
		src := transmute([]u8)string(
			"before: 1 # keep\n" +
			"f: [\n" +
			"  # first head\n" +
			"  1, # inline 1\n" +
			"  # second head a\n" +
			"  # second head b\n" +
			"  2\n" +
			"  ]\n" +
			"after: 2 # untouched\n",
		)
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		fh, _ := edit.handle_for_base(&ov, base_at(&doc, "f"))
		_, ierr := edit.insert_element(&ov, fh, -1, edit.val_int(3))
		testing.expect_value(t, ierr, nil)
		testing.expect_value(t, edit.reorder(&ov, fh, {2, 1, 0}), nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, len(res.rewritten), 0)
		want :=
			"before: 1 # keep\n" +
			"f: [\n" +
			"  3,\n" +
			"  # second head a\n" +
			"  # second head b\n" +
			"  2,\n" +
			"  # first head\n" +
			"  1 # inline 1\n" +
			"  ]\n" +
			"after: 2 # untouched\n"
		testing.expect_value(t, string(res.bytes), want)

		rebuilt, rerr := yaml.build(res.bytes)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
		want_doc, _ := yaml.build(transmute([]u8)string("before: 1\nf: [3, 2, 1]\nafter: 2\n"))
		defer yaml.destroy(&want_doc)
		testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "multiline flow seq head comments"))
	}

	// 2. Multiline flow mapping reorder + delete with head comments: comments move with surviving entries, deleted comment removed.
	{
		src := transmute([]u8)string(
			"m: {\n" +
			"  # about a\n" +
			"  a: 1,\n" +
			"  # drop b\n" +
			"  b: 2,\n" +
			"  # about c\n" +
			"  c: 3 # tail c\n" +
			"  }\n",
		)
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		mh, _ := edit.handle_for_base(&ov, base_at(&doc, "m"))
		testing.expect_value(t, edit.del_member(&ov, mh, "b"), nil)
		testing.expect_value(t, edit.reorder(&ov, mh, {2, 0}), nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		want :=
			"m: {\n" +
			"  # about c\n" +
			"  c: 3, # tail c\n" +
			"  # about a\n" +
			"  a: 1\n" +
			"  }\n"
		testing.expect_value(t, string(res.bytes), want)

		rebuilt, rerr := yaml.build(res.bytes)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
		want_doc, _ := yaml.build(transmute([]u8)string("m: {c: 3, a: 1}\n"))
		defer yaml.destroy(&want_doc)
		testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "multiline flow map head comments"))
	}

	// 3. Deleting the last item with an inline EOL comment (and no trailing comma) while reordering drops its comment cleanly.
	{
		src := transmute([]u8)string(
			"m: {\n" +
			"  # about a\n" +
			"  a: 1,\n" +
			"  # about b\n" +
			"  b: 2,\n" +
			"  # drop c\n" +
			"  c: 3 # tail c\n" +
			"  }\n",
		)
		doc, berr := yaml.build(src)
		defer yaml.destroy(&doc)
		expect_nil(t, berr)

		ov: yaml.Overlay
		testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
		defer yaml.edit_destroy(&ov)
		mh, _ := edit.handle_for_base(&ov, base_at(&doc, "m"))
		testing.expect_value(t, edit.del_member(&ov, mh, "c"), nil)
		testing.expect_value(t, edit.reorder(&ov, mh, {1, 0}), nil)

		res, cerr := yaml.commit(&ov, .Yaml_1_2, {reflow = false})
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cerr, nil)
		want :=
			"m: {\n" +
			"  # about b\n" +
			"  b: 2,\n" +
			"  # about a\n" +
			"  a: 1\n" +
			"  }\n"
		testing.expect_value(t, string(res.bytes), want)

		rebuilt, rerr := yaml.build(res.bytes)
		defer yaml.destroy(&rebuilt)
		expect_nil(t, rerr)
		want_doc, _ := yaml.build(transmute([]u8)string("m: {b: 2, a: 1}\n"))
		defer yaml.destroy(&want_doc)
		testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "multiline flow del last eol comment"))
	}

	// 4. Refusals stay intact: shared-line items, closing bracket sharing line with last item, opening-line comment,
	//    detached comment, trailing footer comment, and clearing commented flow.
	refuse_rules := []Edit_Rule {
		{src = "f: [\n  # head\n  1, 2\n  ]\n", op = .Reorder, path = "f", text = "10", refused = .Layout_Reflow_Needed},
		{src = "f: [\n  # head 1\n  1, # inline 1\n  # head 2\n  2]\n", op = .Reorder, path = "f", text = "10", refused = .Layout_Reflow_Needed},
		{src = "f: [1, # one\n  2]\n", op = .Reorder, path = "f", text = "10", refused = .Layout_Reflow_Needed},
		{src = "f: [\n  1,\n  # detached\n\n  2\n  ]\n", op = .Reorder, path = "f", text = "10", refused = .Layout_Reflow_Needed},
		{src = "f: [\n  1,\n  2 # tail\n  # footer\n  ]\n", op = .Reorder, path = "f", text = "10", refused = .Layout_Reflow_Needed},
		{src = "f: [\n  # keep\n  1\n  ]\n", op = .Remove, path = "f.0", refused = .Layout_Reflow_Needed},
	}
	expect_edit_rules(t, refuse_rules)
}

// `edit.set_style` on a `<<:` merge mapping requires reflow and cleanly expands + restyles under `reflow = true`.
@(test)
edit_set_style_on_merge_mapping :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	src := transmute([]u8)string("base: &b\n  x: 1\n  y: 2\nchild:\n  <<: *b\n  y: 9\n")
	doc, berr := yaml.build(src, .Yaml_Merge)
	defer yaml.destroy(&doc)
	expect_nil(t, berr)

	ov: yaml.Overlay
	testing.expect_value(t, yaml.edit_init(&ov, &doc), nil)
	defer yaml.edit_destroy(&ov)
	ch, herr := edit.handle_for_base(&ov, base_at(&doc, "child"))
	testing.expect_value(t, herr, nil)
	testing.expect_value(t, edit.set_style(&ov, ch, .Flow), nil)

	_, e_no := yaml.commit(&ov, .Yaml_Merge, {reflow = false})
	ref, is_ref := e_no.(edit.Refusal)
	testing.expectf(t, is_ref && ref.kind == .Alias_Edit_Requires_Reflow, "set_style merge no reflow: %v", e_no)

	res, e_yes := yaml.commit(&ov, .Yaml_Merge, {reflow = true})
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, e_yes, nil)
	got := string(res.bytes)
	testing.expectf(t, !strings.contains(got, "<<:") && strings.contains(got, "{"), "expected expanded flow child: %q", got)

	rebuilt, rerr := yaml.build(res.bytes, .Yaml_Merge)
	defer yaml.destroy(&rebuilt)
	expect_nil(t, rerr)
	want_doc, _ := yaml.build(transmute([]u8)string("base: {x: 1, y: 2}\nchild: {y: 9, x: 1}\n"))
	defer yaml.destroy(&want_doc)
	testing.expect(t, testkit.values_agree(t, &rebuilt, yaml.ROOT, &want_doc, yaml.ROOT, {}, "merge set_style flow"))
}
