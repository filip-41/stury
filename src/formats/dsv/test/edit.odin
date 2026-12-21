package dsv_tests

import "base:runtime"
import "core:testing"
import "stury:formats/dsv"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(private = "file")
Dsv_Cfg :: struct {
	spec: dsv.Spec,
	opts: dsv.Options,
}

@(private = "file")
dsv_ops :: proc(cfg: ^Dsv_Cfg) -> testkit.Edit_Ops {
	return {
		ctx = cfg,
		build = proc(ctx: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			c := (^Dsv_Cfg)(ctx)
			return dsv.build(src, c.spec, c.opts, a)
		},
		commit = proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
			c := (^Dsv_Cfg)(ctx)
			return dsv.commit(ov, c.spec, opts, a)
		},
		commit_document = proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
			c := (^Dsv_Cfg)(ctx)
			return dsv.commit_document(ov, c.spec, opts, a)
		},
	}
}

@(private = "file")
dsv_expect :: proc(t: ^testing.T, src, want: string, mutate: testkit.Edit_Mutate_Proc, spec := dsv.Spec.Csv, build_opts := dsv.Options{}, commit_opts := edit.Options{}, loc := #caller_location) {
	cfg := Dsv_Cfg{spec, build_opts}
	testkit.expect_edit(t, dsv_ops(&cfg), src, want, mutate, commit_opts, loc = loc)
}

@(private = "file")
dsv_expect_doc :: proc(
	t: ^testing.T, src, want: string, mutate: testkit.Edit_Mutate_Proc,
	spec := dsv.Spec.Csv, build_opts := dsv.Options{}, check_kinds := false, check_node1_obj := false, commit_opts := edit.Options{}, loc := #caller_location,
) {
	cfg := Dsv_Cfg{spec, build_opts}
	spliced, res, ok := testkit.run_edit_doc(t, dsv_ops(&cfg), src, mutate, commit_opts, loc = loc)
	if !ok {
		return
	}
	defer tape.destroy_document(&spliced)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, string(res.bytes), want, loc = loc)

	fresh, ferr := dsv.build(res.bytes, spec, build_opts)
	testing.expect_value(t, ferr, nil, loc = loc)
	defer tape.destroy_document(&fresh)
	testing.expect_value(t, len(spliced.nodes), len(fresh.nodes), loc = loc)
	if check_kinds {
		for i in 0 ..< min(len(spliced.nodes), len(fresh.nodes)) {
			testing.expect_value(t, spliced.nodes[i].kind, fresh.nodes[i].kind, loc = loc)
			testing.expect_value(t, spliced.nodes[i].role, fresh.nodes[i].role, loc = loc)
		}
	}
	if check_node1_obj {
		testing.expect_value(t, spliced.nodes[1].kind, tape.Kind.Object, loc = loc)
	}
}

@(private = "file")
dsv_expect_refusal :: proc(
	t: ^testing.T, src: string, mutate: testkit.Edit_Mutate_Proc,
	kind := edit.Refusal_Kind.None, spec := dsv.Spec.Csv, build_opts := dsv.Options{}, commit_opts := edit.Options{}, loc := #caller_location,
) {
	cfg := Dsv_Cfg{spec, build_opts}
	testkit.expect_edit_refusal(t, dsv_ops(&cfg), src, mutate, .Format_Impossible, kind, commit_opts, loc = loc)
}

@(private = "file")
dsv_obj_val :: proc(ov: ^edit.Overlay, kvs: [][2]string) -> edit.Edit_Value {
	entries := make([]edit.Object_Entry, len(kvs), context.temp_allocator)
	for kv, i in kvs {
		v, _ := edit.new_node(ov, edit.val_string(kv[1]))
		entries[i] = {key = kv[0], value = v}
	}
	return edit.val_object(entries)
}

@(test)
dsv_edit_cell_preserves_untargeted_bytes_and_crlf :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Edit only row 1's qty cell; row 0's quoted `"alice"` and `"a,b"` and CRLF must remain byte-exact.
	dsv_expect(
		t,
		"name,note,qty\r\n\"alice\",\"a,b\",12\r\nbob,plain,5\r\n",
		"name,note,qty\r\n\"alice\",\"a,b\",12\r\nbob,plain,99\r\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, e1 := edit.set_path(ov, {tape.Index(1), tape.Name("qty")}, edit.val_string("99"))
			testing.expect(t, e1 == nil)
		},
	)
}

@(test)
dsv_edit_csv_quoting_and_row_ops :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dsv_expect_doc(t, "a,b\n1,x\n2,y\n3,z\n", "a,b\n1,\"hello, \"\"world\"\"\"\n3,z\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Index(0), tape.Name("b")}, edit.val_string("hello, \"world\""))
		testing.expect(t, e1 == nil)
		testing.expect(t, edit.del_path(ov, {tape.Index(1)}) == nil)
	})
}

@(test)
dsv_edit_no_header_and_tsv :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// TSV with header
	dsv_expect(t, "k\tv\nalpha\t1\nbeta\t2\n", "k\tv\nalpha\tten\\ttwo\nbeta\t2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Index(0), tape.Name("v")}, edit.val_string("ten\ttwo"))
		testing.expect(t, e1 == nil)
	}, .Tsv)

	// CSV without header
	dsv_expect(t, "a,b\nc,d\n", "a,b\nC2,d\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e2 := edit.set_path(ov, {tape.Index(1), tape.Index(0)}, edit.val_string("C2"))
		testing.expect(t, e2 == nil)
	}, .Csv, {format = tape.Dsv_Options{no_header = true}})
}

@(test)
dsv_edit_group1_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Non-scalar cell value (array) is Group 1 refused even under reflow.
	dsv_expect_refusal(t, "a\tb\nx\ty\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Index(0), tape.Name("b")}, edit.val_array(nil))
		testing.expect(t, e1 == nil)
	}, .None, .Tsv, {}, {reflow = true})
}

@(test)
dsv_edit_infer_double_eof_unknown_col_comments_and_empty_cell :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. `infer = true` keeps string `"123"` quoted so it reads back as a string, NOT a number!
	dsv_expect(t, "k,v\na,1\n", "k,v\na,\"123\"\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Index(0), tape.Name("v")}, edit.val_string("123"))
	}, .Csv, {format = tape.Dsv_Options{infer = true}})

	// 2. Multiple EOF row inserts produce NO blank line, and unknown column key is refused!
	dsv_expect(t, "a,b\n1,2\n", "a,b\n1,2\n3,4\n5,6\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		_, _ = edit.insert_element(ov, root_h, -1, dsv_obj_val(ov, {{"a", "3"}, {"b", "4"}}))
		_, _ = edit.insert_element(ov, root_h, -1, dsv_obj_val(ov, {{"a", "5"}, {"b", "6"}}))
	})
	dsv_expect_refusal(t, "a,b\n1,2\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		_, _ = edit.insert_element(ov, root_h, -1, dsv_obj_val(ov, {{"no_such_col", "x"}}))
	}, .Bad_Name)

	// 3. Multi-cell `commit_document` splice (zero leak under Tracking_Allocator + exact node/byte parity).
	dsv_expect_doc(t, "a,b,c\n1,2,3\n4,5,6\n", "a,b,c\nten,2,3\n4,5,sixty\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Index(0), tape.Name("a")}, edit.val_string("ten"))
		_, _ = edit.set_path(ov, {tape.Index(1), tape.Name("c")}, edit.val_string("sixty"))
	})
}

@(test)
dsv_edit_whole_row_replace_and_commit_document :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Multi-column whole-row replacement must trigger full rewalk so `commit_document` keeps row containers intact.
	dsv_expect_doc(t, "a,b\n1,2\n3,4\n", "a,b\n10,20\n3,4\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		_, e1 := edit.set_element(ov, root_h, 0, dsv_obj_val(ov, {{"a", "10"}, {"b", "20"}}))
		testing.expect(t, e1 == nil)
	}, check_kinds = true)

	// Single-column whole-row replacement also keeps exact tape parity.
	dsv_expect_doc(t, "a\n1\n2\n", "a\n99\n2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		_, e1 := edit.set_element(ov, root_h, 0, dsv_obj_val(ov, {{"a", "99"}}))
		testing.expect(t, e1 == nil)
	}, check_node1_obj = true)
}

@(test)
dsv_edit_root_array_replace :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Replacing a headed root array re-spells the table with the new rows and header.
	dsv_expect_doc(t, "a,b\n1,2\n", "x,y\n10,20\n30,40\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		r1, _ := edit.new_node(ov, dsv_obj_val(ov, {{"x", "10"}, {"y", "20"}}))
		r2, _ := edit.new_node(ov, dsv_obj_val(ov, {{"x", "30"}, {"y", "40"}}))
		testing.expect(t, edit.set(ov, root_h, edit.val_array({r1, r2})) == nil)
	})

	// Replacing root with an empty array produces empty bytes.
	dsv_expect(t, "a,b\n1,2\n", "", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.set(ov, root_h, edit.val_array(nil)) == nil)
	})

	// Replacing a headerless root array preserves `no_header` and UTF-8 BOM.
	dsv_expect(t, "\xEF\xBB\xBF1,2\n3,4\n", "\xEF\xBB\xBF9,8\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		c0, _ := edit.new_node(ov, edit.val_string("9"))
		c1, _ := edit.new_node(ov, edit.val_string("8"))
		r0, _ := edit.new_node(ov, edit.val_array({c0, c1}))
		testing.expect(t, edit.set(ov, root_h, edit.val_array({r0})) == nil)
	}, .Csv, {format = tape.Dsv_Options{no_header = true}})
}

@(test)
dsv_edit_row_container_delta_and_cell_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Headered ragged row: insert missing column, delete column, and rename column.
	dsv_expect_doc(t, "a,b,c\n1,2\n4,5,6\n7,8\n", "a,b,c\n1,2,3\n4,,6\n,8,7\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Index(0), tape.Name("c")}, edit.val_string("3"))
		testing.expect(t, e1 == nil)
		testing.expect(t, edit.del_path(ov, {tape.Index(1), tape.Name("b")}) == nil)
		r2_node, r2_p := tape.element(tape.Reader{doc = doc}, tape.ROOT, 2)
		testing.expect_value(t, r2_p, tape.Presence.Found)
		r2_h, r2_err := edit.handle_for_base(ov, r2_node)
		testing.expect(t, r2_err == nil)
		testing.expect(t, edit.rename_member(ov, r2_h, "a", "c") == nil)
	}, .Csv, {tolerate = {.Ragged}})

	// 2. Renaming a member to a key absent from the header must be refused.
	dsv_expect_refusal(t, "a,b\n1,2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		r0_h, _ := edit.handle_for_base(ov, 1)
		testing.expect(t, edit.rename_member(ov, r0_h, "a", "unknown") == nil)
	}, .Bad_Name)

	// 3. Headerless array row `Container_Delta` (insert, delete, reorder).
	dsv_expect(t, "1,2,3\n4,5,6\n", "9,3,1\n4,5,6\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		r0_h, _ := edit.handle_for_base(ov, 1)
		testing.expect(t, edit.del_element(ov, r0_h, 1) == nil)
		_, ierr := edit.insert_element(ov, r0_h, -1, edit.val_string("9"))
		testing.expect(t, ierr == nil)
		// Surviving base indices are 0 ("1") and 2 ("3"); inserted element is slot 3 ("9").
		testing.expect(t, edit.reorder(ov, r0_h, {3, 2, 0}) == nil)
	}, .Csv, {format = tape.Dsv_Options{no_header = true}})

	// 4. Cell-level facts are recorded in `Commit_Result.dropped`.
	{
		cfg := Dsv_Cfg{.Csv, {format = tape.Dsv_Options{comment = '#'}}}
		res, ok := testkit.run_edit(t, dsv_ops(&cfg), "a,b\n1,2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			cell_h, _ := edit.handle_for_base(ov, 2)
			testing.expect(t, edit.set_fact(ov, cell_h, .Comment, {"cell note"}) == nil)
		})
		if ok {
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, string(res.bytes), "a,b\n1,2\n")
			testing.expect(t, .Comment in res.dropped)
		}
	}

	// 5. Duplicate header columns do not duplicate a single member across both columns.
	dsv_expect(t, "a,b,a\n1,2,3\n", "a,b,a\n1,2,3\n10,20,\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		_, _ = edit.insert_element(ov, root_h, -1, dsv_obj_val(ov, {{"a", "10"}, {"b", "20"}}))
	}, .Csv, {dups = .Last})
}

@(test)
dsv_edit_reorder_comments_empty_order_and_delete_last_no_lf :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	cmt_opts := dsv.Options{format = tape.Dsv_Options{comment = '#'}}

	// 1. Row reorder preserves each row's leading comment.
	dsv_expect(t, "a,b\n# c1\n1,2\n# c2\n3,4\n", "a,b\n# c2\n3,4\n# c1\n1,2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.reorder(ov, root_h, {1, 0}) == nil)
	}, .Csv, cmt_opts)

	// 2. Deleting a commented row deletes its attached comment too.
	dsv_expect(t, "a,b\n# c1\n1,2\n# c2\n3,4\n", "a,b\n# c2\n3,4\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect(t, edit.del_path(ov, {tape.Index(0)}) == nil)
	}, .Csv, cmt_opts)

	// 3. Header-only table respects `d.order` on inserted rows.
	dsv_expect(t, "a,b\n", "a,b\n3,4\n1,2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		_, _ = edit.insert_element(ov, root_h, -1, dsv_obj_val(ov, {{"a", "1"}, {"b", "2"}}))
		_, _ = edit.insert_element(ov, root_h, -1, dsv_obj_val(ov, {{"a", "3"}, {"b", "4"}}))
		testing.expect(t, edit.reorder(ov, root_h, {1, 0}) == nil)
	})

	// 4. Deleting the last non-LF-terminated row and inserting at EOF emits no spurious blank line.
	dsv_expect(t, "a,b\n1,2", "a,b\n3,4\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.del_element(ov, root_h, 0) == nil)
		_, _ = edit.insert_element(ov, root_h, -1, dsv_obj_val(ov, {{"a", "3"}, {"b", "4"}}))
	})
}

@(test)
dsv_edit_bom_and_comment_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	opts := dsv.Options{format = tape.Dsv_Options{comment = '#'}}
	cfg := Dsv_Cfg{.Csv, opts}

	// 1. Root `.Comment` is inserted AFTER UTF-8 BOM so header column 0 is not corrupted.
	if res, ok := testkit.run_edit(t, dsv_ops(&cfg), "\xEF\xBB\xBFa,b\n1,2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.set_fact(ov, root_h, .Comment, {"note"}, padded = true) == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "\xEF\xBB\xBF# note\na,b\n1,2\n")
		reparsed, rerr := dsv.build(res.bytes, .Csv, opts)
		testing.expect(t, rerr == nil)
		defer tape.destroy_document(&reparsed)
		_, p := tape.member({doc = &reparsed}, 1, "a")
		testing.expect_value(t, p, tape.Presence.Found)
	}

	// 2. Replacing an existing root `.Comment` right after a UTF-8 BOM preserves the BOM.
	dsv_expect_doc(t, "\xEF\xBB\xBF# old\na,b\n1,2\n", "\xEF\xBB\xBF# new\na,b\n1,2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.set_fact(ov, root_h, .Comment, {"new"}, padded = true) == nil)
	}, .Csv, opts)

	// 3. Root `.Comment_Foot` is emitted AFTER EOF row inserts, and row `.Comment_Foot` is dropped.
	if res, ok := testkit.run_edit(t, dsv_ops(&cfg), "a,b\n1,2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		r0_h, _ := edit.handle_for_base(ov, 1)
		_, _ = edit.insert_element(ov, root_h, -1, dsv_obj_val(ov, {{"a", "3"}, {"b", "4"}}))
		testing.expect(t, edit.set_fact(ov, root_h, .Comment_Foot, {"tail"}, padded = true) == nil)
		testing.expect(t, edit.set_fact(ov, r0_h, .Comment_Foot, {"row foot"}, padded = true) == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b\n1,2\n3,4\n# tail\n")
		testing.expect(t, .Comment_Foot in res.dropped)
	}

	// 4. Newlines inside comment values are prefixed with the comment byte rather than injecting data rows.
	if res, ok := testkit.run_edit(t, dsv_ops(&cfg), "a,b\n1,2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.set_fact(ov, root_h, .Comment, {"line1\n9,9\r\n8,8"}, padded = true) == nil)
	}); ok {
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "# line1\n# 9,9\n# 8,8\na,b\n1,2\n")
		reparsed, rerr := dsv.build(res.bytes, .Csv, opts)
		testing.expect(t, rerr == nil)
		defer tape.destroy_document(&reparsed)
		n_rows, _, _ := tape.length({doc = &reparsed}, tape.ROOT, context.allocator)
		testing.expect_value(t, n_rows, 1)
	}
}

@(test)
dsv_edit_direct_scalar_and_wide_header :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Direct scalar cell spelling under `infer` (empty string -> `""`, bool/int/uint/float).
	dsv_expect(t, "a,b,c,d,e\n1,2,3,4,5\n", "a,b,c,d,e\n\"\",\"true\",42,false,1.5\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Index(0), tape.Name("a")}, edit.val_string(""))
		_, _ = edit.set_path(ov, {tape.Index(0), tape.Name("b")}, edit.val_string("true"))
		_, _ = edit.set_path(ov, {tape.Index(0), tape.Name("c")}, edit.Edit_Value{kind = .Uint, u = 42})
		_, _ = edit.set_path(ov, {tape.Index(0), tape.Name("d")}, edit.val_bool(false))
		_, _ = edit.set_path(ov, {tape.Index(0), tape.Name("e")}, edit.val_float(1.5))
	}, .Csv, {format = tape.Dsv_Options{infer = true}})

	// 2. Wide 16-column header (> tape.SMALL_OBJECT) uses O(W) hash index for object-row insert.
	dsv_expect(
		t,
		"c00,c01,c02,c03,c04,c05,c06,c07,c08,c09,c10,c11,c12,c13,c14,c15\n0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15\n",
		"c00,c01,c02,c03,c04,c05,c06,c07,c08,c09,c10,c11,c12,c13,c14,c15\n0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15\n99,,,,,,,,true,,,,,,,\"last,col\"\n",
		proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			root_h, _ := edit.ensure_root(ov)
			rh, _ := edit.insert_element(ov, root_h, -1, edit.val_object())
			_, _ = edit.set_member(ov, rh, "c15", edit.val_string("last,col"))
			_, _ = edit.set_member(ov, rh, "c00", edit.val_int(99))
			_, _ = edit.set_member(ov, rh, "c08", edit.val_bool(true))
		},
	)

	// 3. Wide duplicate header (> tape.SMALL_OBJECT with repeated column name) falls back cleanly.
	dsv_expect(
		t,
		"k0,k1,k2,k3,k4,k5,k6,k7,k8,k0\n0,1,2,3,4,5,6,7,8,9\n",
		"k0,k1,k2,k3,k4,k5,k6,k7,k8,k0\n0,1,2,3,4,5,6,7,8,9\n10,,,,,,,,80,\n",
		proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			root_h, _ := edit.ensure_root(ov)
			rh, _ := edit.insert_element(ov, root_h, -1, edit.val_object())
			_, _ = edit.set_member(ov, rh, "k0", edit.val_int(10))
			_, _ = edit.set_member(ov, rh, "k8", edit.val_int(80))
		},
		.Csv, {dups = .Last},
	)
}

// Regression (P17): editing a non-first column (`col > 0`) to a value starting with `comment` must not treat it as a
// line-leading comment byte (Plain/TSV allow it; CSV writes it unquoted matching `dsv.write`).
@(test)
dsv_edit_comment_prefix_in_non_first_column :: proc(t: ^testing.T) {
	testkit.deadline(t)
	opts := dsv.Options{format = tape.Dsv_Options{comment = '#'}}

	// Plain: column 1 accepts `#tag`, while column 0 still refuses `#tag`.
	dsv_expect_doc(t, "a,b\nx,y\n", "a,b\nx,#tag\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e1 := edit.set_path(ov, {tape.Index(0), tape.Name("b")}, edit.val_string("#tag"))
		testing.expect_value(t, e1, nil)
	}, .Plain, opts)
	dsv_expect_refusal(t, "a,b\nx,y\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Index(0), tape.Name("a")}, edit.val_string("#tag"))
	}, .Unspellable_Value, .Plain, opts)

	// CSV: column 1 writes `#tag` unquoted, while column 0 quotes `"#tag"`.
	dsv_expect_doc(t, "a,b\nx,y\n", "a,b\n\"#c0\",#c1\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Index(0), tape.Name("a")}, edit.val_string("#c0"))
		_, _ = edit.set_path(ov, {tape.Index(0), tape.Name("b")}, edit.val_string("#c1"))
	}, .Csv, opts)
}

@(test)
dsv_edit_column_delete_reorder_and_reflow_add_rename :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// 1. Table-wide column delete (`del(.b)` on all rows) removes column `b` from header and rows.
	dsv_expect_doc(t, "a,b,c\n1,2,3\n4,5,6\n", "a,c\n1,3\n4,6\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(t, edit.del_path(ov, {tape.Index(0), tape.Name("b")}), nil)
		testing.expect_value(t, edit.del_path(ov, {tape.Index(1), tape.Name("b")}), nil)
	})

	// 2. Table-wide column reorder (`{b, a}` on all rows) reorders header and rows.
	dsv_expect(t, "a,b\n1,2\n3,4\n", "b,a\n2,1\n4,3\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		_, e0 := edit.set_element(ov, root_h, 0, dsv_obj_val(ov, {{"b", "2"}, {"a", "1"}}))
		_, e1 := edit.set_element(ov, root_h, 1, dsv_obj_val(ov, {{"b", "4"}, {"a", "3"}}))
		testing.expect_value(t, e0, nil)
		testing.expect_value(t, e1, nil)
	})

	// 3. Column add under `reflow = true` extends header cleanly; `reflow = false` still refuses `.Bad_Name`.
	add_col :: proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, e0 := edit.set_path(ov, {tape.Index(0), tape.Name("c")}, edit.val_string("9"))
		_, e1 := edit.set_path(ov, {tape.Index(1), tape.Name("c")}, edit.val_string("10"))
		testing.expect_value(t, e0, nil)
		testing.expect_value(t, e1, nil)
	}
	dsv_expect_refusal(t, "a,b\n1,2\n3,4\n", add_col, .Bad_Name, .Csv, {}, {reflow = false})
	dsv_expect(t, "a,b\n1,2\n3,4\n", "a,b,c\n1,2,9\n3,4,10\n", add_col, .Csv, {}, {reflow = true})

	// 4. Column rename under `reflow = true` renames header cleanly; `reflow = false` still refuses `.Bad_Name`.
	rename_col :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		r0_node, _ := tape.element(tape.Reader{doc = doc}, tape.ROOT, 0)
		r1_node, _ := tape.element(tape.Reader{doc = doc}, tape.ROOT, 1)
		r0_h, _ := edit.handle_for_base(ov, r0_node)
		r1_h, _ := edit.handle_for_base(ov, r1_node)
		testing.expect_value(t, edit.rename_member(ov, r0_h, "a", "x"), nil)
		testing.expect_value(t, edit.rename_member(ov, r1_h, "a", "x"), nil)
	}
	dsv_expect_refusal(t, "a,b\n1,2\n3,4\n", rename_col, .Bad_Name, .Csv, {}, {reflow = false})
	dsv_expect(t, "a,b\n1,2\n3,4\n", "x,b\n1,2\n3,4\n", rename_col, .Csv, {}, {reflow = true})
}

// Setting `""` on CSV without `infer` writes an unquoted empty cell with `.String` kind;
// with `infer = true`, `""` writes quoted `""` (`.String`) while `null` writes unquoted `,` (`.Null`).
@(test)
dsv_edit_empty_cell_csv_default_vs_infer :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	set_a_empty :: proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, err := edit.set_path(ov, {tape.Index(0), tape.Name("a")}, edit.val_string(""))
		testing.expect_value(t, err, nil)
	}
	set_a_null :: proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, err := edit.set_path(ov, {tape.Index(0), tape.Name("a")}, edit.val_null())
		testing.expect_value(t, err, nil)
	}

	dsv_expect_doc(t, "a,b\nx,y\n", "a,b\n,y\n", set_a_empty, .Csv, {}, check_kinds = true)
	dsv_expect_doc(t, "a,b\nx,y\n", "a,b\n\"\",y\n", set_a_empty, .Csv, {format = tape.Dsv_Options{infer = true}}, check_kinds = true)
	dsv_expect_doc(t, "a,b\nx,y\n", "a,b\n,y\n", set_a_null, .Csv, {format = tape.Dsv_Options{infer = true}}, check_kinds = true)
	dsv_expect_refusal(t, "a\tb\nx\ty\n", set_a_empty, .Unspellable_Value, .Tsv)
}

@(test)
dsv_edit_tolerate_and_single_col_and_moved_comment :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Ragged CSV delete row & lazy-quotes reverse honor `opts.tolerate` (G063-F01).
	dsv_expect_doc(t, "a,b,c\n1,2\n3,4,5\n", "a,b,c\n1,2\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(t, edit.del_path(ov, {tape.Index(1)}), nil)
	}, .Csv, {tolerate = {.Ragged}}, commit_opts = {tolerate = {.Ragged}})
	dsv_expect_doc(t, "a,b\n1,x\"y\n2,3\n", "a,b\n2,3\n1,x\"y\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.reorder(ov, rh, {1, 0}), nil)
	}, .Csv, {tolerate = {.Bare_Quote}}, commit_opts = {tolerate = {.Bare_Quote}})

	// 1-col CSV `""` stays quoted; lone `null` and deleted lone col refused (G029-F01 + R1 C3).
	dsv_expect_doc(t, "k\na\nb\n", "k\n\"\"\nb\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, err := edit.set_path(ov, {tape.Index(0), tape.Name("k")}, edit.val_string(""))
		testing.expect_value(t, err, nil)
	})
	dsv_expect_refusal(t, "k\na\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Index(0), tape.Name("k")}, edit.val_null())
	}, .Unspellable_Value)
	dsv_expect_refusal(t, "k\na\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_ = edit.del_path(ov, {tape.Index(0), tape.Name("k")})
	}, .Unspellable_Value)
	dsv_expect_refusal(t, "k\na\n", proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Index(0), tape.Name("k")}, edit.Edit_Value{kind = .Raw, text = ""})
	}, .Unspellable_Value)

	// Deleting col 0 quotes moved `#hash` at col 0 (G029-F02).
	dsv_expect_doc(t, "x,#hash\n", "\"#hash\"\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		testing.expect_value(t, edit.del_path(ov, {tape.Index(0), tape.Index(0)}), nil)
	}, .Csv, {format = tape.Dsv_Options{comment = '#', no_header = true}})
}
