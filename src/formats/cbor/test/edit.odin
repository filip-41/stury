package cbor_tests

import "base:runtime"
import "core:bytes"
import "core:testing"
import "stury:formats/cbor"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(private = "file")
cbor_ops :: proc(build_spec := cbor.Spec.Cbor, commit_spec := cbor.Spec.Cbor) -> testkit.Edit_Ops {
	return {
		ctx = rawptr(uintptr(u8(build_spec)) | (uintptr(u8(commit_spec)) << 8)),
		build = proc(ctx: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return cbor.build(src, cbor.Spec(uintptr(ctx) & 0xff), {}, a)
		},
		commit = proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
			return cbor.commit(ov, cbor.Spec((uintptr(ctx) >> 8) & 0xff), opts, a)
		},
		commit_document = proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
			return cbor.commit_document(ov, cbor.Spec((uintptr(ctx) >> 8) & 0xff), opts, a)
		},
	}
}

@(private = "file")
cbor_expect_doc :: proc(
	t: ^testing.T, src, want: []u8, mutate: testkit.Edit_Mutate_Proc,
	commit_spec := cbor.Spec.Cbor, loc := #caller_location,
) {
	spliced, res, ok := testkit.run_edit_doc(t, cbor_ops(.Cbor, commit_spec), src, mutate, loc = loc)
	if !ok {
		return
	}
	defer tape.destroy_document(&spliced)
	defer edit.destroy_commit_result(&res)
	testing.expectf(t, bytes.equal(res.bytes, want), "got %x, want %x", res.bytes, want, loc = loc)
	fresh, ferr := cbor.build(res.bytes, commit_spec)
	testing.expect_value(t, ferr, nil, loc = loc)
	defer tape.destroy_document(&fresh)
	testing.expect_value(t, len(spliced.nodes), len(fresh.nodes), loc = loc)
	testing.expect_value(t, len(spliced.facts), len(fresh.facts), loc = loc)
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
		.Deterministic,
	)
}

@(test)
cbor_edit_group1_invalid_tag_refusal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.expect_edit_refusal(t, cbor_ops(), []u8{0x01}, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.set_tag_number(ov, root_h, -1) == nil)
	}, .Format_Impossible, .None, {reflow = true})
	// B185 C1: editing/deleting tag 2..5 on folded numbers refuses `.Fact_No_Place`; replacing with container drops tag.
	for fsrc in ([?][]u8{{0xC2, 0x49, 1, 0, 0, 0, 0, 0, 0, 0, 0}, {0xC4, 0x82, 0x21, 0x05}}) {
		for spec in ([?]cbor.Spec{.Cbor, .Preferred}) {
			for mode in 0 ..< 3 {
				doc, berr := cbor.build(fsrc, .Cbor); testing.expect_value(t, berr, nil)
				ov: edit.Overlay; _ = cbor.edit_init(&ov, &doc)
				rh: edit.Handle
				if mode == 2 { rh, _ = edit.set_path(&ov, {}, edit.val_base_ref(0)) } else { rh, _ = edit.ensure_root(&ov) }
				_ = edit.del_fact(&ov, rh, .Tag_Number) if mode == 1 else edit.set_tag_number(&ov, rh, 99)
				_, cerr := cbor.commit(&ov, spec); ref, rok := cerr.(edit.Refusal)
				testing.expectf(t, rok && ref.kind == .Fact_No_Place && ref.group == .Format_Impossible, "mode=%d %v: %v", mode, spec, cerr)
				cbor.edit_destroy(&ov); tape.destroy(&doc)
			}
		}
	}
	cbor_expect_doc(t, {0xC2, 0x49, 1, 0, 0, 0, 0, 0, 0, 0, 0}, {0x80}, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {}, edit.val_array({}))
	})
}

@(test)
cbor_edit_f16_subnormal_nested_sorted_upgrade_and_order :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Binary16 subnormal `5.960464477539063e-8` encodes as 3-byte `f9 00 01` in `.Preferred`!
	testkit.expect_edit(t, cbor_ops(.Preferred, .Preferred), []u8{0xa1, 0x61, 'f', 0x00}, []u8{0xa1, 0x61, 'f', 0xf9, 0x00, 0x01}, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		_, _ = edit.set_path(ov, {tape.Name("f")}, edit.val_float(5.960464477539063e-8))
	})

	// 2. Nested array inside a `.Deterministic` sorted map + cross-spec `.Cbor` -> `.Deterministic` upgrade!
	cbor_expect_doc(
		t,
		{0xa2, 0x62, 'b', 'b', 0x82, 0x01, 0x02, 0x61, 'a', 0x18, 0x01},
		{0xa2, 0x61, 'a', 0x01, 0x62, 'b', 'b', 0x82, 0x01, 0x09},
		proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, _ = edit.set_path(ov, {tape.Name("bb"), tape.Index(1)}, edit.val_int(9))
		},
		.Deterministic,
	)

	// 3. `validate_order` refuses invalid permutation on CBOR container!
	testkit.expect_edit_refusal(t, cbor_ops(), []u8{0x82, 0x01, 0x02}, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		testing.expect(t, edit.reorder(ov, root_h, {0, 0}) == nil)
	}, .Format_Impossible, .Bad_Order)

	// 4. Multi-edit incremental `commit_document` (zero leak, exact parity) + `walk_fragment` explicit depth limit!
	cbor_expect_doc(
		t,
		{0xa2, 0x61, 'a', 0x01, 0x61, 'b', 0x02},
		{0xa2, 0x61, 'a', 0x18, 0x63, 0x61, 'b', 0x62, 'o', 'k'},
		proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, e1 := edit.set_path(ov, {tape.Name("a")}, edit.val_int(99))
			_, e2 := edit.set_path(ov, {tape.Name("b")}, edit.val_string("ok"))
			testing.expect(t, e1 == nil && e2 == nil)
		},
	)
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
		d2, res2, derr := cbor.commit_document(&ov, .Cbor, {budget = {depth = 3}})
		tape.destroy_document(&d2)
		edit.destroy_commit_result(&res2)
		ex, is_ex := derr.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Depth, "CBOR commit_document depth exceed expected, got %v", derr)
		res_b, cerr_b := cbor.commit(&ov, .Cbor, {budget = {depth = 3}})
		edit.destroy_commit_result(&res_b)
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
	testkit.expect_edit_refusal(t, cbor_ops(), []u8{0xA0}, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		bad_bytes := [2]u8{0xFF, 0xFE}
		_, serr := edit.set_path(ov, {tape.Name(string(bad_bytes[:]))}, edit.val_int(1))
		testing.expect_value(t, serr, nil)
	}, .Format_Impossible, .Unspellable_Value)

	// Indefinite byte-string key + `-2^64` integer key survive map edit in `.Preferred`.
	cbor_expect_doc(
		t,
		{0xA2, 0x5F, 0x41, 0x01, 0x41, 0x02, 0xFF, 0x01, 0x3B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02},
		{0xA3, 0x42, 0x01, 0x02, 0x01, 0x3B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02, 0x61, 'k', 0x03},
		proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, serr := edit.set_path(ov, {tape.Name("k")}, edit.val_int(3))
			testing.expect_value(t, serr, nil)
		},
		.Preferred,
	)

	// Replacing a tag-1 (epoch) integer with an incompatible string must be refused rather than emitting invalid CBOR.
	for spec in ([2]cbor.Spec{.Cbor, .Deterministic}) {
		doc, err := cbor.build([]u8{0xC1, 0x00}, spec)
		defer tape.destroy(&doc)
		testing.expect_value(t, err, nil)
		ov: cbor.Overlay
		testing.expect_value(t, cbor.edit_init(&ov, &doc), nil)
		defer cbor.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {}, edit.val_string("fuzzed"))
		testing.expect_value(t, serr, nil)
		res, cerr := cbor.commit(&ov, spec)
		defer edit.destroy_commit_result(&res)
		f, is_f := cerr.(tape.Fault)
		testing.expectf(t, is_f && testkit.code_of(f) == "bad_tag_content", "expected bad_tag_content in %v, got %v", spec, cerr)
	}

	// `.Held` CBOR `.Bytes` map keys (definite & indefinite) preserve raw bytes across both `cbor.write` and `cbor.commit`.
	{
		src := []u8{0xA2, 0x42, 0xDE, 0xAD, 0x01, 0x5F, 0x41, 0xBE, 0x41, 0xEF, 0xFF, 0x02}
		held, berr := cbor.build(src, .Cbor)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&held)
		held_spans := [1]tape.Held_Span{{lo = 0, at = 0}}
		ext := tape.Doc_Ext{held = held_spans[:]}
		held.ext = &ext
		held.flags += {.Held}
		defer { held.ext = nil }

		written, _, werr := cbor.write(&held, .Preferred)
		testing.expect_value(t, werr, nil)
		defer delete(written)
		want_w := []u8{0xA2, 0x42, 0xDE, 0xAD, 0x01, 0x42, 0xBE, 0xEF, 0x02}
		testing.expectf(t, bytes.equal(written, want_w), "held write bstr keys: got=% x want=% x", written, want_w)

		ov: cbor.Overlay
		testing.expect_value(t, cbor.edit_init(&ov, &held), nil)
		defer cbor.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("k")}, edit.val_int(3))
		testing.expect_value(t, serr, nil)
		res, eerr := cbor.commit(&ov, .Preferred)
		testing.expect_value(t, eerr, nil)
		defer edit.destroy_commit_result(&res)
		want_e := []u8{0xA3, 0x42, 0xDE, 0xAD, 0x01, 0x42, 0xBE, 0xEF, 0x02, 0x61, 'k', 0x03}
		testing.expectf(t, bytes.equal(res.bytes, want_e), "held edit bstr keys: got=% x want=% x", res.bytes, want_e)
	}
}
