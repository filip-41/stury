package cbor_tests

import "base:runtime"
import "core:bytes"
import "core:testing"
import "stury:formats/cbor"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(private = "file")
Cbor_Cfg :: struct {
	build_spec, commit_spec: cbor.Spec,
}

@(private = "file")
cbor_ops :: proc(cfg: ^Cbor_Cfg) -> testkit.Edit_Ops {
	return {
		ctx = cfg,
		build = proc(ctx: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return cbor.build(src, (^Cbor_Cfg)(ctx).build_spec, {}, a)
		},
		commit = proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
			return cbor.commit(ov, (^Cbor_Cfg)(ctx).commit_spec, opts, a)
		},
		commit_document = proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
			return cbor.commit_document(ov, (^Cbor_Cfg)(ctx).commit_spec, opts, a)
		},
	}
}

@(private = "file")
cbor_expect_doc :: proc(
	t: ^testing.T, src, want: []u8, mutate: testkit.Edit_Mutate_Proc,
	build_spec := cbor.Spec.Cbor, commit_spec := cbor.Spec.Cbor, check_facts := false, loc := #caller_location,
) {
	cfg := Cbor_Cfg{build_spec, commit_spec}
	spliced, res, ok := testkit.run_edit_doc(t, cbor_ops(&cfg), src, mutate, loc = loc)
	if !ok {
		return
	}
	defer tape.destroy_document(&spliced)
	defer edit.destroy_commit_result(&res)
	if len(want) > 0 {
		testing.expectf(t, bytes.equal(res.bytes, want), "got %x, want %x", res.bytes, want, loc = loc)
	}
	fresh, ferr := cbor.build(res.bytes, commit_spec)
	testing.expect_value(t, ferr, nil, loc = loc)
	defer tape.destroy_document(&fresh)
	testing.expect_value(t, len(spliced.nodes), len(fresh.nodes), loc = loc)
	if check_facts {
		testing.expect_value(t, len(spliced.facts), len(fresh.facts), loc = loc)
	}
}

@(test)
cbor_edit_preserves_untouched_subitems_verbatim :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// {"a": 1, "raw": [2, 3]} where "raw" uses non-minimal 2-byte encoding for 2 (0x18 0x02) -> must stay verbatim!
	cbor_expect_doc(
		t,
		{0xa2, 0x61, 'a', 0x01, 0x63, 'r', 'a', 'w', 0x82, 0x18, 0x02, 0x03},
		{0xa2, 0x61, 'a', 0x18, 0x2a, 0x63, 'r', 'a', 'w', 0x82, 0x18, 0x02, 0x03},
		proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, e1 := edit.set_path(ov, {tape.Name("a")}, edit.val_int(42))
			testing.expect(t, e1 == nil)
		},
	)
}

@(test)
cbor_edit_tag_and_deterministic_sort :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Add tag 24 (embedded CBOR on byte string) on "a" and commit as Deterministic ("a" < "bb").
	cbor_expect_doc(
		t,
		{0xa2, 0x62, 'b', 'b', 0x01, 0x61, 'a', 0x41, 0x02},
		{0xa2, 0x61, 'a', 0xd8, 0x18, 0x41, 0x02, 0x62, 'b', 'b', 0x01},
		proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			root_h, _ := edit.ensure_root(ov)
			_, a_base, a_ok := edit.lookup_member(ov, root_h, "a")
			testing.expect(t, a_ok)
			a_h, ae := edit.handle_for_base(ov, a_base)
			testing.expect(t, ae == nil && edit.set_tag_number(ov, a_h, 24) == nil)
		},
		.Cbor, .Deterministic, check_facts = true,
	)
}

@(test)
cbor_edit_group1_invalid_tag_refusal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	cfg := Cbor_Cfg{.Cbor, .Cbor}
	testkit.expect_edit_refusal(t, cbor_ops(&cfg), []u8{0x01}, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.set_tag_number(ov, root_h, -1) == nil)
	}, .Format_Impossible, .None, {reflow = true})
}

@(test)
cbor_edit_f16_subnormal_nested_sorted_upgrade_and_order :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Binary16 subnormal `5.960464477539063e-8` encodes as 3-byte `f9 00 01` in `.Preferred`!
	{
		cfg := Cbor_Cfg{.Preferred, .Preferred}
		testkit.expect_edit(t, cbor_ops(&cfg), []u8{0xa1, 0x61, 'f', 0x00}, []u8{0xa1, 0x61, 'f', 0xf9, 0x00, 0x01}, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, _ = edit.set_path(ov, {tape.Name("f")}, edit.val_float(5.960464477539063e-8))
		})
	}

	// 2. Nested array inside a `.Deterministic` sorted map + cross-spec `.Cbor` -> `.Deterministic` upgrade!
	cbor_expect_doc(
		t,
		{0xa2, 0x62, 'b', 'b', 0x82, 0x01, 0x02, 0x61, 'a', 0x18, 0x01},
		{0xa2, 0x61, 'a', 0x01, 0x62, 'b', 'b', 0x82, 0x01, 0x09},
		proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, _ = edit.set_path(ov, {tape.Name("bb"), tape.Index(1)}, edit.val_int(9))
		},
		.Cbor, .Deterministic,
	)

	// 3. `validate_order` refuses invalid permutation on CBOR container!
	{
		cfg := Cbor_Cfg{.Cbor, .Cbor}
		testkit.expect_edit_refusal(t, cbor_ops(&cfg), []u8{0x82, 0x01, 0x02}, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			root_h, _ := edit.ensure_root(ov)
			testing.expect(t, edit.reorder(ov, root_h, {0, 0}) == nil)
		}, .Format_Impossible, .Bad_Order)
	}

	// 4. Multi-edit incremental `commit_document` (zero leak, exact parity) + `walk_fragment` explicit depth limit!
	cbor_expect_doc(t, {0xa2, 0x61, 'a', 0x01, 0x61, 'b', 0x02}, nil, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("a")}, edit.val_int(99))
		_, _ = edit.set_path(ov, {tape.Name("b")}, edit.val_string("ok"))
	})
	{
		doc, err := cbor.build([]u8{0xa2, 0x61, 'a', 0x01, 0x61, 'b', 0x02}, .Cbor)
		testing.expect_value(t, err, nil)
		defer tape.destroy_document(&doc)
		ov: cbor.Overlay
		testing.expect_value(t, cbor.edit_init(&ov, &doc), nil)
		defer cbor.edit_destroy(&ov)
		a2, _ := edit.new_node(&ov, edit.val_int(1))
		inner1, _ := edit.new_node(&ov, edit.val_array({a2}))
		inner2, _ := edit.new_node(&ov, edit.val_array({inner1}))
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_array({inner2}))
		_, res2, derr := cbor.commit_document(&ov, .Cbor, {budget = {depth = 3}})
		edit.destroy_commit_result(&res2)
		ex, is_ex := derr.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Depth, "CBOR commit_document depth exceed expected, got %v", derr)
		_, cerr_b := cbor.commit(&ov, .Cbor, {budget = {depth = 3}})
		ex_b, is_ex_b := cerr_b.(tape.Exceeded)
		testing.expectf(t, is_ex_b && ex_b.kind == .Depth, "CBOR commit depth exceed expected, got %v", cerr_b)
	}
}

@(test)
cbor_edit_integer_key_decode_and_materialize_no_uaf :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// CBOR map {"": 1, 65535: 2}: key 65535 decodes right-aligned into `buf[16:21]`.
	doc, err := cbor.build([]u8{0xa2, 0x60, 0x01, 0x19, 0xff, 0xff, 0x02}, .Cbor)
	testing.expect_value(t, err, nil)
	defer tape.destroy_document(&doc)

	// Direct `edit.decode_node_text_tmp` must retain `buf` and return exact "65535" (never dangling/NULs).
	tk, terr := edit.decode_node_text_tmp(&doc, 3, context.allocator)
	testing.expect_value(t, terr, nil)
	defer edit.free_tmp_text(tk, context.allocator)
	testing.expect(t, tk.buf != nil && tk.text == "65535")

	// Overlay materialize & edit on the mixed-key CBOR map must preserve "65535" with zero ASan UAF.
	ov: cbor.Overlay
	testing.expect_value(t, cbor.edit_init(&ov, &doc), nil)
	defer cbor.edit_destroy(&ov)
	_, serr := edit.set_path(&ov, {tape.Name("")}, edit.val_int(9))
	testing.expect_value(t, serr, nil)

	mat, merr := edit.materialize_subtree(&ov, edit.NO_HANDLE, tape.ROOT, {})
	testing.expect_value(t, merr, nil)
	defer tape.destroy_document(&mat)
	vn, vp := tape.member(tape.Reader{doc = &mat}, tape.ROOT, "65535")
	testing.expect_value(t, vp, tape.Presence.Found)
	n, nok := tape.node_number(&mat, vn)
	testing.expect(t, nok && n.kind == .Int && i64(n.bits) == 2)
}

// `cbor.commit` validates UTF-8 on inserted map keys, preserves indefinite byte-string keys, and preserves `-2^64` integer keys.
@(test)
edit_key_utf8_indef_bytes_and_neg_2_64 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Invalid UTF-8 inserted key is refused with `.Unspellable_Value`.
	{
		cfg := Cbor_Cfg{.Cbor, .Cbor}
		testkit.expect_edit_refusal(t, cbor_ops(&cfg), []u8{0xA0}, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			bad_bytes := [2]u8{0xFF, 0xFE}
			_, serr := edit.set_path(ov, {tape.Name(string(bad_bytes[:]))}, edit.val_int(1))
			testing.expect_value(t, serr, nil)
		}, .Format_Impossible, .Unspellable_Value)
	}

	// Indefinite byte-string key + `-2^64` integer key survive map edit in `.Preferred`.
	{
		cfg := Cbor_Cfg{.Cbor, .Preferred}
		src := []u8{0xA2, 0x5F, 0x41, 0x01, 0x41, 0x02, 0xFF, 0x01, 0x3B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02}
		want := []u8{0xA3, 0x42, 0x01, 0x02, 0x01, 0x3B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02, 0x61, 'k', 0x03}
		res, ok := testkit.run_edit(t, cbor_ops(&cfg), src, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, serr := edit.set_path(ov, {tape.Name("k")}, edit.val_int(3))
			testing.expect_value(t, serr, nil)
		})
		if ok {
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, cbor.validate(res.bytes, .Preferred), nil)
			testing.expectf(t, bytes.equal(res.bytes, want), "edited bstr/-2^64 map: got=% x want=% x", res.bytes, want)
		}
	}

	// Replacing a tag-1 (epoch) integer with an incompatible string must be refused rather than emitting invalid CBOR.
	for spec in ([2]cbor.Spec{.Cbor, .Deterministic}) {
		doc, err := cbor.build([]u8{0xC1, 0x00}, spec)
		defer cbor.destroy(&doc)
		testing.expect_value(t, err, nil)
		ov: cbor.Overlay
		testing.expect_value(t, cbor.edit_init(&ov, &doc), nil)
		defer cbor.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {}, edit.val_string("fuzzed"))
		testing.expect_value(t, serr, nil)
		_, cerr := cbor.commit(&ov, spec)
		testing.expectf(t, cerr != nil, "expected tag-1 string refusal in %v", spec)
	}
}
