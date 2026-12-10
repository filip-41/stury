package dsv_tests

import "base:runtime"
import "core:testing"
import "stury:formats/dsv"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(test)
dsv_edit_cell_preserves_untargeted_bytes_and_crlf :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string("name,note,qty\r\n\"alice\",\"a,b\",12\r\nbob,plain,5\r\n")
	doc, err := dsv.build(src, .Csv, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: dsv.Overlay
	testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
	defer dsv.edit_destroy(&ov)

	// Edit only row 1's qty cell; row 0's quoted `"alice"` and `"a,b"` and CRLF must remain byte-exact.
	_, e1 := edit.set_path(&ov, {tape.Index(1), tape.Name("qty")}, edit.val_string("99"))
	testing.expect(t, e1 == nil)

	res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
	testing.expect(t, cerr == nil)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, string(res.bytes), "name,note,qty\r\n\"alice\",\"a,b\",12\r\nbob,plain,99\r\n")
}

@(test)
dsv_edit_csv_quoting_and_row_ops :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string("a,b\n1,x\n2,y\n3,z\n")
	doc, err := dsv.build(src, .Csv, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: dsv.Overlay
	testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
	defer dsv.edit_destroy(&ov)

	// Quote automatically when cell contains comma or quote.
	_, e1 := edit.set_path(&ov, {tape.Index(0), tape.Name("b")}, edit.val_string("hello, \"world\""))
	testing.expect(t, e1 == nil)
	// Delete row 1 (`2,y`).
	testing.expect(t, edit.del_path(&ov, {tape.Index(1)}) == nil)

	spliced, res, cerr := dsv.commit_document(&ov, .Csv, {}, alloc)
	testing.expect(t, cerr == nil)
	defer tape.destroy_document(&spliced)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, string(res.bytes), "a,b\n1,\"hello, \"\"world\"\"\"\n3,z\n")

	fresh, ferr := dsv.build(res.bytes, .Csv, {}, alloc)
	testing.expect(t, ferr == nil)
	defer tape.destroy_document(&fresh)
	testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
}

@(test)
dsv_edit_no_header_and_tsv :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	// TSV with header
	src := transmute([]u8)string("k\tv\nalpha\t1\nbeta\t2\n")
	doc, err := dsv.build(src, .Tsv, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: dsv.Overlay
	testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
	defer dsv.edit_destroy(&ov)

	_, e1 := edit.set_path(&ov, {tape.Index(0), tape.Name("v")}, edit.val_string("ten\ttwo"))
	testing.expect(t, e1 == nil)

	res, cerr := dsv.commit(&ov, .Tsv, {}, alloc)
	testing.expect(t, cerr == nil)
	defer edit.destroy_commit_result(&res)
	testing.expect_value(t, string(res.bytes), "k\tv\nalpha\tten\\ttwo\nbeta\t2\n")

	// CSV without header
	nh_opts := dsv.Options{format = dsv.Dsv_Options{no_header = true}}
	nh_src := transmute([]u8)string("a,b\nc,d\n")
	nh_doc, nh_err := dsv.build(nh_src, .Csv, nh_opts, alloc)
	testing.expect(t, nh_err == nil)
	defer tape.destroy_document(&nh_doc)

	nh_ov: dsv.Overlay
	testing.expect(t, dsv.edit_init(&nh_ov, &nh_doc, alloc) == nil)
	defer dsv.edit_destroy(&nh_ov)

	_, e2 := edit.set_path(&nh_ov, {tape.Index(1), tape.Index(0)}, edit.val_string("C2"))
	testing.expect(t, e2 == nil)

	nh_res, nh_cerr := dsv.commit(&nh_ov, .Csv, {}, alloc)
	testing.expect(t, nh_cerr == nil)
	defer edit.destroy_commit_result(&nh_res)
	testing.expect_value(t, string(nh_res.bytes), "a,b\nC2,d\n")
}

@(test)
dsv_edit_group1_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := transmute([]u8)string("a\tb\nx\ty\n")
	doc, err := dsv.build(src, .Tsv, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	// Non-scalar cell value (array) is Group 1 refused even under reflow.
	ov: dsv.Overlay
	testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
	defer dsv.edit_destroy(&ov)
	_, e1 := edit.set_path(&ov, {tape.Index(0), tape.Name("b")}, edit.val_array(nil))
	testing.expect(t, e1 == nil)

	res, cerr := dsv.commit(&ov, .Tsv, {reflow = true}, alloc)
	defer edit.destroy_commit_result(&res)
	ref, is_ref := cerr.(edit.Refusal)
	testing.expect(t, is_ref)
	testing.expect_value(t, ref.group, edit.Refusal_Group.Format_Impossible)
}

@(test)
dsv_edit_infer_double_eof_unknown_col_comments_and_empty_cell :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. `infer = true` keeps string `"123"` quoted so it reads back as a string, NOT a number!
	{
		opts := dsv.Options{format = dsv.Dsv_Options{infer = true}}
		src := transmute([]u8)string("k,v\na,1\n")
		doc, err := dsv.build(src, .Csv, opts, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Index(0), tape.Name("v")}, edit.val_string("123"))

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "k,v\na,\"123\"\n")
	}

	// 2. Multiple EOF row inserts produce NO blank line, and unknown column key is refused!
	{
		src := transmute([]u8)string("a,b\n1,2\n")
		doc, err := dsv.build(src, .Csv, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)

		a1, _ := edit.new_node(&ov, edit.val_string("3"))
		b1, _ := edit.new_node(&ov, edit.val_string("4"))
		e1 := [2]edit.Object_Entry{{key = "a", value = a1}, {key = "b", value = b1}}
		_, _ = edit.insert_element(&ov, root_h, -1, edit.val_object(e1[:]))

		a2, _ := edit.new_node(&ov, edit.val_string("5"))
		b2, _ := edit.new_node(&ov, edit.val_string("6"))
		e2 := [2]edit.Object_Entry{{key = "a", value = a2}, {key = "b", value = b2}}
		_, _ = edit.insert_element(&ov, root_h, -1, edit.val_object(e2[:]))

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b\n1,2\n3,4\n5,6\n")

		// Unknown column key in inserted row must be refused!
		bad_v, _ := edit.new_node(&ov, edit.val_string("x"))
		bad_e := [1]edit.Object_Entry{{key = "no_such_col", value = bad_v}}
		_, _ = edit.insert_element(&ov, root_h, -1, edit.val_object(bad_e[:]))
		_, bad_err := dsv.commit(&ov, .Csv, {}, alloc)
		ref, is_ref := bad_err.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Bad_Name)
	}

	// 3. Root comment replacement does NOT duplicate existing comment lines, and empty cell `""` splices cleanly!
	{
		opts := dsv.Options{format = dsv.Dsv_Options{comment = '#'}}
		src := transmute([]u8)string("# old header note\na,b\n1,2\n")
		doc, err := dsv.build(src, .Csv, opts, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.set_fact(&ov, root_h, .Comment, {"new header note"}, padded = true) == nil)
		_, _ = edit.set_path(&ov, {tape.Index(0), tape.Name("b")}, edit.val_string(""))

		spliced, res, cerr := dsv.commit_document(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "# new header note\na,b\n1,\n")

		fresh, ferr := dsv.build(res.bytes, .Csv, opts, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
	}

	// 4. Multi-cell `commit_document` splice (zero leak under Tracking_Allocator + exact node/byte parity).
	{
		src := transmute([]u8)string("a,b,c\n1,2,3\n4,5,6\n")
		doc, err := dsv.build(src, .Csv, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Index(0), tape.Name("a")}, edit.val_string("ten"))
		_, _ = edit.set_path(&ov, {tape.Index(1), tape.Name("c")}, edit.val_string("sixty"))

		spliced, res, cerr := dsv.commit_document(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b,c\nten,2,3\n4,5,sixty\n")
	}
}

@(test)
dsv_edit_whole_row_replace_and_commit_document :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Multi-column whole-row replacement must trigger full rewalk so `commit_document` keeps row containers intact.
	{
		src := transmute([]u8)string("a,b\n1,2\n3,4\n")
		doc, err := dsv.build(src, .Csv, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)

		root_h, _ := edit.ensure_root(&ov)
		va, _ := edit.new_node(&ov, edit.val_string("10"))
		vb, _ := edit.new_node(&ov, edit.val_string("20"))
		entries := [2]edit.Object_Entry{{key = "a", value = va}, {key = "b", value = vb}}
		_, e1 := edit.set_element(&ov, root_h, 0, edit.val_object(entries[:]))
		testing.expect(t, e1 == nil)

		spliced, res, cerr := dsv.commit_document(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b\n10,20\n3,4\n")

		fresh, ferr := dsv.build(res.bytes, .Csv, {}, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
		for i in 0 ..< min(len(spliced.nodes), len(fresh.nodes)) {
			testing.expect_value(t, spliced.nodes[i].kind, fresh.nodes[i].kind)
			testing.expect_value(t, spliced.nodes[i].role, fresh.nodes[i].role)
		}
	}

	// Single-column whole-row replacement also keeps exact tape parity.
	{
		src := transmute([]u8)string("a\n1\n2\n")
		doc, err := dsv.build(src, .Csv, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)

		root_h, _ := edit.ensure_root(&ov)
		va, _ := edit.new_node(&ov, edit.val_string("99"))
		entries := [1]edit.Object_Entry{{key = "a", value = va}}
		_, e1 := edit.set_element(&ov, root_h, 0, edit.val_object(entries[:]))
		testing.expect(t, e1 == nil)

		spliced, res, cerr := dsv.commit_document(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a\n99\n2\n")

		fresh, ferr := dsv.build(res.bytes, .Csv, {}, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
		testing.expect_value(t, spliced.nodes[1].kind, tape.Kind.Object)
	}
}

@(test)
dsv_edit_root_array_replace :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// Replacing a headed root array re-spells the table with the new rows and header.
	{
		src := transmute([]u8)string("a,b\n1,2\n")
		doc, err := dsv.build(src, .Csv, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)

		x1, _ := edit.new_node(&ov, edit.val_string("10"))
		y1, _ := edit.new_node(&ov, edit.val_string("20"))
		e1 := [2]edit.Object_Entry{{key = "x", value = x1}, {key = "y", value = y1}}
		r1, _ := edit.new_node(&ov, edit.val_object(e1[:]))

		x2, _ := edit.new_node(&ov, edit.val_string("30"))
		y2, _ := edit.new_node(&ov, edit.val_string("40"))
		e2 := [2]edit.Object_Entry{{key = "x", value = x2}, {key = "y", value = y2}}
		r2, _ := edit.new_node(&ov, edit.val_object(e2[:]))

		rows := [2]dsv.Handle{r1, r2}
		testing.expect(t, edit.set(&ov, root_h, edit.val_array(rows[:])) == nil)

		spliced, res, cerr := dsv.commit_document(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "x,y\n10,20\n30,40\n")

		fresh, ferr := dsv.build(res.bytes, .Csv, {}, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
	}

	// Replacing root with an empty array produces empty bytes.
	{
		src := transmute([]u8)string("a,b\n1,2\n")
		doc, err := dsv.build(src, .Csv, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.set(&ov, root_h, edit.val_array(nil)) == nil)

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "")
	}

	// Replacing a headerless root array preserves `no_header` and UTF-8 BOM.
	{
		opts := dsv.Options{format = dsv.Dsv_Options{no_header = true}}
		src := transmute([]u8)string("\xEF\xBB\xBF1,2\n3,4\n")
		doc, err := dsv.build(src, .Csv, opts, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)

		c0, _ := edit.new_node(&ov, edit.val_string("9"))
		c1, _ := edit.new_node(&ov, edit.val_string("8"))
		cells := [2]dsv.Handle{c0, c1}
		r0, _ := edit.new_node(&ov, edit.val_array(cells[:]))
		rows := [1]dsv.Handle{r0}
		testing.expect(t, edit.set(&ov, root_h, edit.val_array(rows[:])) == nil)

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "\xEF\xBB\xBF9,8\n")
	}
}

@(test)
dsv_edit_row_container_delta_and_cell_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Headered ragged row: insert missing column, delete column, and rename column.
	{
		src := transmute([]u8)string("a,b,c\n1,2\n4,5,6\n7,8\n")
		doc, err := dsv.build(src, .Csv, {tolerate = {.Ragged}}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)

		// Row 0: insert missing `"c"`.
		_, e1 := edit.set_path(&ov, {tape.Index(0), tape.Name("c")}, edit.val_string("3"))
		testing.expect(t, e1 == nil)
		// Row 1: delete `"b"`.
		testing.expect(t, edit.del_path(&ov, {tape.Index(1), tape.Name("b")}) == nil)
		// Row 2: rename `"a"` -> `"c"`.
		r2_node, r2_p := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 2)
		testing.expect_value(t, r2_p, tape.Presence.Found)
		r2_h, r2_err := edit.handle_for_base(&ov, r2_node)
		testing.expect(t, r2_err == nil)
		testing.expect(t, edit.rename_member(&ov, r2_h, "a", "c") == nil)

		spliced, res, cerr := dsv.commit_document(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b,c\n1,2,3\n4,,6\n,8,7\n")

		fresh, ferr := dsv.build(res.bytes, .Csv, {}, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
	}

	// 2. Renaming a member to a key absent from the header must be refused.
	{
		src := transmute([]u8)string("a,b\n1,2\n")
		doc, err := dsv.build(src, .Csv, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		r0_h, _ := edit.handle_for_base(&ov, 1)
		testing.expect(t, edit.rename_member(&ov, r0_h, "a", "unknown") == nil)

		_, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Bad_Name)
	}

	// 3. Headerless array row `Container_Delta` (insert, delete, reorder).
	{
		opts := dsv.Options{format = dsv.Dsv_Options{no_header = true}}
		src := transmute([]u8)string("1,2,3\n4,5,6\n")
		doc, err := dsv.build(src, .Csv, opts, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		r0_h, _ := edit.handle_for_base(&ov, 1)
		testing.expect(t, edit.del_element(&ov, r0_h, 1) == nil)
		_, ierr := edit.insert_element(&ov, r0_h, -1, edit.val_string("9"))
		testing.expect(t, ierr == nil)
		// Surviving base indices are 0 ("1") and 2 ("3"); inserted element is slot 3 ("9").
		testing.expect(t, edit.reorder(&ov, r0_h, {3, 2, 0}) == nil)

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "9,3,1\n4,5,6\n")
	}

	// 4. Cell-level facts are recorded in `Commit_Result.dropped`.
	{
		opts := dsv.Options{format = dsv.Dsv_Options{comment = '#'}}
		src := transmute([]u8)string("a,b\n1,2\n")
		doc, err := dsv.build(src, .Csv, opts, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		cell_h, _ := edit.handle_for_base(&ov, 2)
		testing.expect(t, edit.set_fact(&ov, cell_h, .Comment, {"cell note"}) == nil)

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b\n1,2\n")
		testing.expect(t, .Comment in res.dropped)
	}

	// 5. Duplicate header columns do not duplicate a single member across both columns.
	{
		src := transmute([]u8)string("a,b,a\n1,2,3\n")
		doc, err := dsv.build(src, .Csv, {dups = .Last}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)

		va, _ := edit.new_node(&ov, edit.val_string("10"))
		vb, _ := edit.new_node(&ov, edit.val_string("20"))
		entries := [2]edit.Object_Entry{{key = "a", value = va}, {key = "b", value = vb}}
		_, _ = edit.insert_element(&ov, root_h, -1, edit.val_object(entries[:]))

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b,a\n1,2,3\n10,20,\n")
	}
}

@(test)
dsv_edit_reorder_comments_empty_order_and_delete_last_no_lf :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Row reorder preserves each row's leading comment.
	{
		opts := dsv.Options{format = dsv.Dsv_Options{comment = '#'}}
		src := transmute([]u8)string("a,b\n# c1\n1,2\n# c2\n3,4\n")
		doc, err := dsv.build(src, .Csv, opts, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.reorder(&ov, root_h, {1, 0}) == nil)

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b\n# c2\n3,4\n# c1\n1,2\n")
	}

	// 2. Deleting a commented row deletes its attached comment too.
	{
		opts := dsv.Options{format = dsv.Dsv_Options{comment = '#'}}
		src := transmute([]u8)string("a,b\n# c1\n1,2\n# c2\n3,4\n")
		doc, err := dsv.build(src, .Csv, opts, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		testing.expect(t, edit.del_path(&ov, {tape.Index(0)}) == nil)

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b\n# c2\n3,4\n")
	}

	// 3. Header-only table respects `d.order` on inserted rows.
	{
		src := transmute([]u8)string("a,b\n")
		doc, err := dsv.build(src, .Csv, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)

		a1, _ := edit.new_node(&ov, edit.val_string("1"))
		b1, _ := edit.new_node(&ov, edit.val_string("2"))
		e1 := [2]edit.Object_Entry{{key = "a", value = a1}, {key = "b", value = b1}}
		_, _ = edit.insert_element(&ov, root_h, -1, edit.val_object(e1[:]))

		a2, _ := edit.new_node(&ov, edit.val_string("3"))
		b2, _ := edit.new_node(&ov, edit.val_string("4"))
		e2 := [2]edit.Object_Entry{{key = "a", value = a2}, {key = "b", value = b2}}
		_, _ = edit.insert_element(&ov, root_h, -1, edit.val_object(e2[:]))

		testing.expect(t, edit.reorder(&ov, root_h, {1, 0}) == nil)

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b\n3,4\n1,2\n")
	}

	// 4. Deleting the last non-LF-terminated row and inserting at EOF emits no spurious blank line.
	{
		src := transmute([]u8)string("a,b\n1,2")
		doc, err := dsv.build(src, .Csv, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)

		testing.expect(t, edit.del_element(&ov, root_h, 0) == nil)
		a1, _ := edit.new_node(&ov, edit.val_string("3"))
		b1, _ := edit.new_node(&ov, edit.val_string("4"))
		e1 := [2]edit.Object_Entry{{key = "a", value = a1}, {key = "b", value = b1}}
		_, _ = edit.insert_element(&ov, root_h, -1, edit.val_object(e1[:]))

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b\n3,4\n")
	}
}

@(test)
dsv_edit_bom_and_comment_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	opts := dsv.Options{format = dsv.Dsv_Options{comment = '#'}}

	// 1. Root `.Comment` is inserted AFTER UTF-8 BOM so header column 0 is not corrupted.
	{
		src := transmute([]u8)string("\xEF\xBB\xBFa,b\n1,2\n")
		doc, err := dsv.build(src, .Csv, opts, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.set_fact(&ov, root_h, .Comment, {"note"}, padded = true) == nil)

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "\xEF\xBB\xBF# note\na,b\n1,2\n")

		reparsed, rerr := dsv.build(res.bytes, .Csv, opts, alloc)
		testing.expect(t, rerr == nil)
		defer tape.destroy_document(&reparsed)
		_, p := dsv.member({doc = &reparsed}, 1, "a")
		testing.expect_value(t, p, dsv.Presence.Found)
	}

	// 2. Replacing an existing root `.Comment` right after a UTF-8 BOM preserves the BOM.
	{
		src := transmute([]u8)string("\xEF\xBB\xBF# old\na,b\n1,2\n")
		doc, err := dsv.build(src, .Csv, opts, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.set_fact(&ov, root_h, .Comment, {"new"}, padded = true) == nil)

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "\xEF\xBB\xBF# new\na,b\n1,2\n")
	}

	// 3. Root `.Comment_Foot` is emitted AFTER EOF row inserts, and row `.Comment_Foot` is dropped.
	{
		src := transmute([]u8)string("a,b\n1,2\n")
		doc, err := dsv.build(src, .Csv, opts, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		r0_h, _ := edit.handle_for_base(&ov, 1)

		a1, _ := edit.new_node(&ov, edit.val_string("3"))
		b1, _ := edit.new_node(&ov, edit.val_string("4"))
		e1 := [2]edit.Object_Entry{{key = "a", value = a1}, {key = "b", value = b1}}
		_, _ = edit.insert_element(&ov, root_h, -1, edit.val_object(e1[:]))
		testing.expect(t, edit.set_fact(&ov, root_h, .Comment_Foot, {"tail"}, padded = true) == nil)
		testing.expect(t, edit.set_fact(&ov, r0_h, .Comment_Foot, {"row foot"}, padded = true) == nil)

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b\n1,2\n3,4\n# tail\n")
		testing.expect(t, .Comment_Foot in res.dropped)
	}

	// 4. Newlines inside comment values are prefixed with the comment byte rather than injecting data rows.
	{
		src := transmute([]u8)string("a,b\n1,2\n")
		doc, err := dsv.build(src, .Csv, opts, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.set_fact(&ov, root_h, .Comment, {"line1\n9,9\r\n8,8"}, padded = true) == nil)

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "# line1\n# 9,9\n# 8,8\na,b\n1,2\n")

		reparsed, rerr := dsv.build(res.bytes, .Csv, opts, alloc)
		testing.expect(t, rerr == nil)
		defer tape.destroy_document(&reparsed)
		n_rows, _, _ := tape.length({doc = &reparsed}, tape.ROOT, alloc)
		testing.expect_value(t, n_rows, 1)
	}
}

@(test)
dsv_edit_direct_scalar_and_wide_header :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := context.allocator

	// 1. Direct scalar cell spelling under `infer` (empty string -> `""`, bool/int/uint/float, invalid UTF-8 / NaN refused).
	{
		src := transmute([]u8)string("a,b,c,d,e\n1,2,3,4,5\n")
		opts := dsv.Options{format = dsv.Dsv_Options{infer = true}}
		doc, err := dsv.build(src, .Csv, opts, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Index(0), tape.Name("a")}, edit.val_string(""))
		_, _ = edit.set_path(&ov, {tape.Index(0), tape.Name("b")}, edit.val_string("true"))
		_, _ = edit.set_path(&ov, {tape.Index(0), tape.Name("c")}, edit.Edit_Value{kind = .Uint, u = 42})
		_, _ = edit.set_path(&ov, {tape.Index(0), tape.Name("d")}, edit.val_bool(false))
		_, _ = edit.set_path(&ov, {tape.Index(0), tape.Name("e")}, edit.val_float(1.5))

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b,c,d,e\n\"\",\"true\",42,false,1.5\n")
	}

	// 2. Wide 16-column header (> HEADER_HASH_MIN) uses O(W) hash index for object-row insert.
	{
		src := transmute([]u8)string("c00,c01,c02,c03,c04,c05,c06,c07,c08,c09,c10,c11,c12,c13,c14,c15\n0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15\n")
		doc, err := dsv.build(src, .Csv, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		rh, _ := edit.insert_element(&ov, root_h, -1, edit.val_object())
		_, _ = edit.set_member(&ov, rh, "c15", edit.val_string("last,col"))
		_, _ = edit.set_member(&ov, rh, "c00", edit.val_int(99))
		_, _ = edit.set_member(&ov, rh, "c08", edit.val_bool(true))

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "c00,c01,c02,c03,c04,c05,c06,c07,c08,c09,c10,c11,c12,c13,c14,c15\n0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15\n99,,,,,,,,true,,,,,,,\"last,col\"\n")
	}

	// 3. Wide duplicate header (> HEADER_HASH_MIN with repeated column name) falls back cleanly.
	{
		src := transmute([]u8)string("k0,k1,k2,k3,k4,k5,k6,k7,k8,k0\n0,1,2,3,4,5,6,7,8,9\n")
		doc, err := dsv.build(src, .Csv, {dups = .Last}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect(t, dsv.edit_init(&ov, &doc, alloc) == nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		rh, _ := edit.insert_element(&ov, root_h, -1, edit.val_object())
		_, _ = edit.set_member(&ov, rh, "k0", edit.val_int(10))
		_, _ = edit.set_member(&ov, rh, "k8", edit.val_int(80))

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "k0,k1,k2,k3,k4,k5,k6,k7,k8,k0\n0,1,2,3,4,5,6,7,8,9\n10,,,,,,,,80,\n")
	}
}

// Regression (P17): editing a non-first column (`col > 0`) to a value starting with `comment` must not treat it as a
// line-leading comment byte (Plain/TSV allow it; CSV writes it unquoted matching `dsv.write`).
@(test)
dsv_edit_comment_prefix_in_non_first_column :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	opts := dsv.Options{format = dsv.Dsv_Options{comment = '#'}}

	// Plain: column 1 accepts `#tag`, while column 0 still refuses `#tag`.
	{
		src := transmute([]u8)string("a,b\nx,y\n")
		doc, err := dsv.build(src, .Plain, opts, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect_value(t, dsv.edit_init(&ov, &doc, alloc), nil)
		defer dsv.edit_destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Index(0), tape.Name("b")}, edit.val_string("#tag"))
		testing.expect_value(t, e1, nil)
		res, cerr := dsv.commit(&ov, .Plain, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b\nx,#tag\n")

		// Column 0 starting with `#` must still be refused in Plain.
		ov0: dsv.Overlay
		testing.expect_value(t, dsv.edit_init(&ov0, &doc, alloc), nil)
		defer dsv.edit_destroy(&ov0)
		_, _ = edit.set_path(&ov0, {tape.Index(0), tape.Name("a")}, edit.val_string("#tag"))
		res0, cerr0 := dsv.commit(&ov0, .Plain, {}, alloc)
		defer edit.destroy_commit_result(&res0)
		ref, is_ref := cerr0.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Unspellable_Value)
	}

	// CSV: column 1 writes `#tag` unquoted, while column 0 quotes `"#tag"`.
	{
		src := transmute([]u8)string("a,b\nx,y\n")
		doc, err := dsv.build(src, .Csv, opts, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect_value(t, dsv.edit_init(&ov, &doc, alloc), nil)
		defer dsv.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Index(0), tape.Name("a")}, edit.val_string("#c0"))
		_, _ = edit.set_path(&ov, {tape.Index(0), tape.Name("b")}, edit.val_string("#c1"))
		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b\n\"#c0\",#c1\n")
	}
}

@(test)
dsv_edit_column_delete_reorder_and_reflow_add_rename :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Table-wide column delete (`del(.b)` on all rows) removes column `b` from header and rows.
	{
		src := transmute([]u8)string("a,b,c\n1,2,3\n4,5,6\n")
		doc, err := dsv.build(src, .Csv, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect_value(t, dsv.edit_init(&ov, &doc, alloc), nil)
		defer dsv.edit_destroy(&ov)
		testing.expect_value(t, edit.del_path(&ov, {tape.Index(0), tape.Name("b")}), nil)
		testing.expect_value(t, edit.del_path(&ov, {tape.Index(1), tape.Name("b")}), nil)

		spliced, res, cerr := dsv.commit_document(&ov, .Csv, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,c\n1,3\n4,6\n")

		fresh, ferr := dsv.build(res.bytes, .Csv, {}, alloc)
		testing.expect_value(t, ferr, nil)
		defer tape.destroy_document(&fresh)
		testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
	}

	// 2. Table-wide column reorder (`{b, a}` on all rows) reorders header and rows.
	{
		src := transmute([]u8)string("a,b\n1,2\n3,4\n")
		doc, err := dsv.build(src, .Csv, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect_value(t, dsv.edit_init(&ov, &doc, alloc), nil)
		defer dsv.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)

		b0, _ := edit.new_node(&ov, edit.val_string("2"))
		a0, _ := edit.new_node(&ov, edit.val_string("1"))
		e0 := [2]edit.Object_Entry{{key = "b", value = b0}, {key = "a", value = a0}}
		_, e_r0 := edit.set_element(&ov, root_h, 0, edit.val_object(e0[:]))
		testing.expect_value(t, e_r0, nil)

		b1, _ := edit.new_node(&ov, edit.val_string("4"))
		a1, _ := edit.new_node(&ov, edit.val_string("3"))
		e1 := [2]edit.Object_Entry{{key = "b", value = b1}, {key = "a", value = a1}}
		_, e_r1 := edit.set_element(&ov, root_h, 1, edit.val_object(e1[:]))
		testing.expect_value(t, e_r1, nil)

		res, cerr := dsv.commit(&ov, .Csv, {}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "b,a\n2,1\n4,3\n")
	}

	// 3. Column add under `reflow = true` extends header cleanly; `reflow = false` still refuses `.Bad_Name`.
	{
		src := transmute([]u8)string("a,b\n1,2\n3,4\n")
		doc, err := dsv.build(src, .Csv, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect_value(t, dsv.edit_init(&ov, &doc, alloc), nil)
		defer dsv.edit_destroy(&ov)
		_, e0 := edit.set_path(&ov, {tape.Index(0), tape.Name("c")}, edit.val_string("9"))
		testing.expect_value(t, e0, nil)
		_, e1 := edit.set_path(&ov, {tape.Index(1), tape.Name("c")}, edit.val_string("10"))
		testing.expect_value(t, e1, nil)

		_, no_ref_err := dsv.commit(&ov, .Csv, {reflow = false}, alloc)
		ref, is_ref := no_ref_err.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Bad_Name)

		res, cerr := dsv.commit(&ov, .Csv, {reflow = true}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "a,b,c\n1,2,9\n3,4,10\n")
	}

	// 4. Column rename under `reflow = true` renames header cleanly; `reflow = false` still refuses `.Bad_Name`.
	{
		src := transmute([]u8)string("a,b\n1,2\n3,4\n")
		doc, err := dsv.build(src, .Csv, {}, alloc)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)

		ov: dsv.Overlay
		testing.expect_value(t, dsv.edit_init(&ov, &doc, alloc), nil)
		defer dsv.edit_destroy(&ov)
		r0_node, _ := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 0)
		r1_node, _ := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 1)
		r0_h, _ := edit.handle_for_base(&ov, r0_node)
		r1_h, _ := edit.handle_for_base(&ov, r1_node)
		testing.expect_value(t, edit.rename_member(&ov, r0_h, "a", "x"), nil)
		testing.expect_value(t, edit.rename_member(&ov, r1_h, "a", "x"), nil)

		_, no_ref_err := dsv.commit(&ov, .Csv, {reflow = false}, alloc)
		ref, is_ref := no_ref_err.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Bad_Name)

		res, cerr := dsv.commit(&ov, .Csv, {reflow = true}, alloc)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, string(res.bytes), "x,b\n1,2\n3,4\n")
	}
}
