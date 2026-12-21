package yaml_tests

import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(private = "file")
Insert_Comment_Case :: struct {
	src, want, parent_key, ins_key: string,
	comments:                       []string,
}

// A comment fact attached to an inserted block value is emitted as a head comment above the inserted member/item,
// preserving clean line endings (including CRLF documents without doubled `\r\r\n`).
@(test)
yaml_block_insert_with_comment_fact :: proc(t: ^testing.T) {
	testkit.deadline(t)
	cases := [?]Insert_Comment_Case{
		{"a: 1\n", "a: 1\n# about b\nb: 2\n", "", "b", {"about b"}},
		{"top:\n  a: 1\n", "top:\n  a: 1\n  # about b\n  b: 2\n", "top", "b", {"about b"}},
		{"- x\n", "- x\n# about y\n- 'y'\n", "", "", {"about y"}},
		{"a: 1\r\n", "a: 1\r\n# c1\r\n# c2\r\nb: 2\r\n", "", "b", {"c1", "c2"}},
		{"top:\r\n  a: 1\r\n", "top:\r\n  a: 1\r\n  # c1\r\n  # c2\r\n  b: 2\r\n", "top", "b", {"c1", "c2"}},
		{"- x\r\n", "- x\r\n# about y\r\n- 'y'\r\n", "", "", {"about y"}},
	}
	for c in cases {
		@static cur: Insert_Comment_Case
		cur = c
		testkit.expect_edit_str(t, yaml_ops(), c.src, c.want, proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			ph: edit.Handle
			if cur.parent_key == "" { ph, _ = edit.ensure_root(ov) } else { ph, _ = edit.handle_for_base(ov, base_at(doc, cur.parent_key)) }
			nh: edit.Handle
			ierr: edit.Error
			if cur.ins_key != "" { nh, ierr = edit.insert_member(ov, ph, -1, cur.ins_key, edit.val_int(2)) } else { nh, ierr = edit.insert_element(ov, ph, -1, edit.val_string("y")) }
			testing.expect_value(t, ierr, nil)
			testing.expect_value(t, edit.set_fact(ov, nh, .Comment, cur.comments), nil)
		})
	}
}

// Comments cannot be spelled between flow collection items, so inserting a value carrying a comment fact into a flow
// collection is refused instead of producing invalid YAML.
@(test)
yaml_flow_insert_with_comment_fact_is_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)
	cases := [?]struct {
		src: string,
		mut: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document),
	}{
		{"f: [1, 2]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			fh, _ := edit.handle_for_base(ov, base_at(doc, "f"))
			nh, _ := edit.insert_element(ov, fh, -1, edit.val_int(3))
			testing.expect_value(t, edit.set_fact(ov, nh, .Comment, {"note"}), nil)
		}},
		{"m: {a: 1}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			mh, _ := edit.handle_for_base(ov, base_at(doc, "m"))
			nh, _ := edit.insert_member(ov, mh, -1, "b", edit.val_int(2))
			testing.expect_value(t, edit.set_fact(ov, nh, .Comment, {"note"}), nil)
		}},
		{"f: [1, 2]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			fh, _ := edit.handle_for_base(ov, base_at(doc, "f"))
			ch, _ := edit.new_node(ov, edit.val_int(9))
			testing.expect_value(t, edit.set_fact(ov, ch, .Comment, {"nested"}), nil)
			elems := [1]edit.Handle{ch}
			_, _ = edit.insert_element(ov, fh, -1, edit.val_array(elems[:]))
		}},
		{"m: {a: 1}\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			mh, _ := edit.handle_for_base(ov, base_at(doc, "m"))
			ch, _ := edit.new_node(ov, edit.val_int(9))
			testing.expect_value(t, edit.set_fact(ov, ch, .Comment_Inline, {"nested inline"}), nil)
			entries := [1]edit.Object_Entry{{key = "k", value = ch}}
			_, _ = edit.insert_member(ov, mh, -1, "sub", edit.val_object(entries[:]))
		}},
		{"src:\n  # child note\n  x: 1\nf: [1]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			fh, _ := edit.handle_for_base(ov, base_at(doc, "f"))
			_, _ = edit.insert_element(ov, fh, -1, edit.val_base_ref(base_at(doc, "src")))
		}},
	}
	for c in cases {
		testkit.expect_edit_refusal(t, yaml_ops(), c.src, c.mut, .Format_Impossible, .Unspellable_Value)
	}
	// Regressions for B128/B129 edit fixes (G003-F01, G003-F02, R1-C1/C2/C3/C6/C7/C11, G021-F02).
	testkit.expect_edit_str(t, yaml_ops(), "[1, 2, 3]\n", "[1]\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_element(ov, rh, 1), nil)
		testing.expect_value(t, edit.del_element(ov, rh, 1), nil)
	})
	testkit.expect_edit_str(t, yaml_ops(), `["a # b"]` + "\n", "[]\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect_value(t, edit.del_element(ov, rh, 0), nil)
	})
	testkit.expect_edit_str(t, yaml_ops(), "f: [\n  1, 2]\n", "f: [\n  1, 3 ]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		fh, _ := edit.handle_for_base(ov, base_at(doc, "f"))
		testing.expect_value(t, edit.del_element(ov, fh, 1), nil)
		_, _ = edit.insert_element(ov, fh, -1, edit.val_int(3))
	})
	testkit.expect_edit_refusal(t, yaml_ops(), "f: [\n  # keep\n]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		fh, _ := edit.handle_for_base(ov, base_at(doc, "f"))
		_, _ = edit.insert_element(ov, fh, -1, edit.val_int(1))
	}, .Layout_Conflict, .Layout_Reflow_Needed)
	testkit.expect_edit_refusal(t, yaml_ops(), "f: [1]\n", proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		fh, _ := edit.handle_for_base(ov, base_at(doc, "f"))
		_, _ = edit.insert_element(ov, fh, -1, edit.Edit_Value{kind = .Raw, text = "1 # sneaky"})
	}, .Format_Impossible, .Unspellable_Value)
	testkit.expect_edit_refusal(t, yaml_ops(), "a: 1\n", proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		nh, _ := edit.insert_member(ov, rh, -1, "b", edit.val_int(2))
		testing.expect_value(t, edit.set_fact(ov, nh, .Comment, {"one\ntwo"}), nil)
	}, .Format_Impossible, .Fact_No_Place)
}
