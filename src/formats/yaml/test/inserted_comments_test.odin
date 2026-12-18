package yaml_tests

import "core:testing"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

// A comment fact attached to an inserted block value is emitted as a head comment above the inserted member/item,
// while the value keeps its block layout (indented under the key or dash).
@(test)
yaml_block_insert_with_comment_fact :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Block mapping member insert with a head comment on the inserted scalar.
	testkit.expect_edit_str(t, yaml_ops(), "a: 1\n", "a: 1\n# about b\nb: 2\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, rerr := edit.ensure_root(ov)
			testing.expect_value(t, rerr, nil)
			nh, ierr := edit.insert_member(ov, rh, -1, "b", edit.val_int(2))
			testing.expect_value(t, ierr, nil)
			testing.expect_value(t, edit.set_fact(ov, nh, .Comment, {"about b"}), nil)
		},
	)

	// Nested block mapping insert: comment is placed at the member column.
	testkit.expect_edit_str(t, yaml_ops(), "top:\n  a: 1\n", "top:\n  a: 1\n  # about b\n  b: 2\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			th, _ := edit.handle_for_base(ov, base_at(doc, "top"))
			nh, ierr := edit.insert_member(ov, th, -1, "b", edit.val_int(2))
			testing.expect_value(t, ierr, nil)
			testing.expect_value(t, edit.set_fact(ov, nh, .Comment, {"about b"}), nil)
		},
	)

	// Block sequence item insert with a head comment.
	testkit.expect_edit_str(t, yaml_ops(), "- x\n", "- x\n# about y\n- 'y'\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			lh, _ := edit.handle_for_base(ov, tape.ROOT)
			nh, ierr := edit.insert_element(ov, lh, -1, edit.val_string("y"))
			testing.expect_value(t, ierr, nil)
			testing.expect_value(t, edit.set_fact(ov, nh, .Comment, {"about y"}), nil)
		},
	)
}

// Comments cannot be spelled between flow collection items, so inserting a value carrying a comment fact into a flow
// collection is refused instead of producing invalid YAML.
@(test)
yaml_flow_insert_with_comment_fact_is_refused :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mutate_flow_seq :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		fh, _ := edit.handle_for_base(ov, base_at(doc, "f"))
		nh, ierr := edit.insert_element(ov, fh, -1, edit.val_int(3))
		testing.expect_value(t, ierr, nil)
		testing.expect_value(t, edit.set_fact(ov, nh, .Comment, {"note"}), nil)
	}
	testkit.expect_edit_refusal(t, yaml_ops(), "f: [1, 2]\n", mutate_flow_seq, .Format_Impossible, .Unspellable_Value)

	mutate_flow_map :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		mh, _ := edit.handle_for_base(ov, base_at(doc, "m"))
		nh, ierr := edit.insert_member(ov, mh, -1, "b", edit.val_int(2))
		testing.expect_value(t, ierr, nil)
		testing.expect_value(t, edit.set_fact(ov, nh, .Comment, {"note"}), nil)
	}
	testkit.expect_edit_refusal(t, yaml_ops(), "m: {a: 1}\n", mutate_flow_map, .Format_Impossible, .Unspellable_Value)

	// Comment on a descendant inside a newly built collection inserted into a flow sequence is refused.
	mutate_flow_nested_arr :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		fh, _ := edit.handle_for_base(ov, base_at(doc, "f"))
		ch, cerr := edit.new_node(ov, edit.val_int(9))
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, edit.set_fact(ov, ch, .Comment, {"nested"}), nil)
		elems := [1]edit.Handle{ch}
		_, ierr := edit.insert_element(ov, fh, -1, edit.val_array(elems[:]))
		testing.expect_value(t, ierr, nil)
	}
	testkit.expect_edit_refusal(t, yaml_ops(), "f: [1, 2]\n", mutate_flow_nested_arr, .Format_Impossible, .Unspellable_Value)

	// Comment on a descendant inside a newly built object inserted into a flow mapping is refused.
	mutate_flow_nested_obj :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		mh, _ := edit.handle_for_base(ov, base_at(doc, "m"))
		ch, cerr := edit.new_node(ov, edit.val_int(9))
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, edit.set_fact(ov, ch, .Comment_Inline, {"nested inline"}), nil)
		entries := [1]edit.Object_Entry{{key = "k", value = ch}}
		_, ierr := edit.insert_member(ov, mh, -1, "sub", edit.val_object(entries[:]))
		testing.expect_value(t, ierr, nil)
	}
	testkit.expect_edit_refusal(t, yaml_ops(), "m: {a: 1}\n", mutate_flow_nested_obj, .Format_Impossible, .Unspellable_Value)

	// Comment inside a base_ref subtree inserted into a flow collection is refused.
	mutate_flow_base_ref :: proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
		fh, _ := edit.handle_for_base(ov, base_at(doc, "f"))
		src_node := base_at(doc, "src")
		_, ierr := edit.insert_element(ov, fh, -1, edit.val_base_ref(src_node))
		testing.expect_value(t, ierr, nil)
	}
	testkit.expect_edit_refusal(t, yaml_ops(), "src:\n  # child note\n  x: 1\nf: [1]\n", mutate_flow_base_ref, .Format_Impossible, .Unspellable_Value)
}

// CRLF comment lines on inserted block values must not produce doubled `\r\r\n` line endings.
@(test)
yaml_block_insert_crlf_comments_no_double_cr :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Comment fact on inserted member in a CRLF document uses clean `\r\n` line endings (never `\r\r\n`).
	testkit.expect_edit_str(t, yaml_ops(), "a: 1\r\n", "a: 1\r\n# c1\r\n# c2\r\nb: 2\r\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			rh, rerr := edit.ensure_root(ov)
			testing.expect_value(t, rerr, nil)
			nh, ierr := edit.insert_member(ov, rh, -1, "b", edit.val_int(2))
			testing.expect_value(t, ierr, nil)
			testing.expect_value(t, edit.set_fact(ov, nh, .Comment, {"c1", "c2"}), nil)
		},
	)

	// Nested block mapping insert in a CRLF document keeps clean `\r\n` line endings and column alignment.
	testkit.expect_edit_str(
		t,
		yaml_ops(),
		"top:\r\n  a: 1\r\n",
		"top:\r\n  a: 1\r\n  # c1\r\n  # c2\r\n  b: 2\r\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, doc: ^tape.Document) {
			th, _ := edit.handle_for_base(ov, base_at(doc, "top"))
			nh, ierr := edit.insert_member(ov, th, -1, "b", edit.val_int(2))
			testing.expect_value(t, ierr, nil)
			testing.expect_value(t, edit.set_fact(ov, nh, .Comment, {"c1", "c2"}), nil)
		},
	)

	// Block sequence item insert with comment in a CRLF document uses clean `\r\n` line endings.
	testkit.expect_edit_str(
		t,
		yaml_ops(),
		"- x\r\n",
		"- x\r\n# about y\r\n- 'y'\r\n",
		proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			lh, _ := edit.handle_for_base(ov, tape.ROOT)
			nh, ierr := edit.insert_element(ov, lh, -1, edit.val_string("y"))
			testing.expect_value(t, ierr, nil)
			testing.expect_value(t, edit.set_fact(ov, nh, .Comment, {"about y"}), nil)
		},
	)
}
