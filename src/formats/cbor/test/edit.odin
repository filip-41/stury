package cbor_tests

import "base:runtime"
import "core:bytes"
import "core:testing"
import "stury:formats/cbor"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(test)
cbor_edit_preserves_untouched_subitems_verbatim :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	// {"a": 1, "raw": [2, 3]} where "raw" uses non-minimal 2-byte encoding for 2 (0x18 0x02) -> must stay verbatim!
	src := []u8{0xa2, 0x61, 'a', 0x01, 0x63, 'r', 'a', 'w', 0x82, 0x18, 0x02, 0x03}
	doc, err := cbor.build(src, .Cbor, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: cbor.Overlay
	testing.expect(t, cbor.edit_init(&ov, &doc, alloc) == nil)
	defer cbor.edit_destroy(&ov)

	_, e1 := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(42))
	testing.expect(t, e1 == nil)

	spliced, res, cerr := cbor.commit_document(&ov, .Cbor, {}, alloc)
	testing.expect(t, cerr == nil)
	defer tape.destroy_document(&spliced)
	defer edit.destroy_commit_result(&res)

	// Expected: 0xa2, "a", 42 (0x18 0x2a), "raw", untouched [0x82, 0x18, 0x02, 0x03]
	want := []u8{0xa2, 0x61, 'a', 0x18, 0x2a, 0x63, 'r', 'a', 'w', 0x82, 0x18, 0x02, 0x03}
	testing.expectf(t, bytes.equal(res.bytes, want), "got %x, want %x", res.bytes, want)

	fresh, ferr := cbor.build(res.bytes, .Cbor, {}, alloc)
	testing.expect(t, ferr == nil)
	defer tape.destroy_document(&fresh)
	testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
}

@(test)
cbor_edit_tag_and_deterministic_sort :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	// {"bb": 1, "a": h'02'}
	src := []u8{0xa2, 0x62, 'b', 'b', 0x01, 0x61, 'a', 0x41, 0x02}
	doc, err := cbor.build(src, .Cbor, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	// 1. Add tag 24 (embedded CBOR on byte string) on "a" and commit as Deterministic ("a" < "bb").
	ov: cbor.Overlay
	testing.expect(t, cbor.edit_init(&ov, &doc, alloc) == nil)
	defer cbor.edit_destroy(&ov)

	root_h, _ := edit.ensure_root(&ov)
	_, a_base, a_ok := edit.lookup_member(&ov, root_h, "a")
	testing.expect(t, a_ok)
	a_h, ae := edit.handle_for_base(&ov, a_base)
	testing.expect(t, ae == nil)
	testing.expect(t, edit.set_tag_number(&ov, a_h, 24) == nil)

	spliced, res, cerr := cbor.commit_document(&ov, .Deterministic, {}, alloc)
	testing.expectf(t, cerr == nil, "cerr = %v", cerr)
	defer tape.destroy_document(&spliced)
	defer edit.destroy_commit_result(&res)

	// Deterministic: "a" first with tag 24 (0xd8 0x18) before h'02' (0x41 0x02), then "bb" -> 0x01.
	want := []u8{0xa2, 0x61, 'a', 0xd8, 0x18, 0x41, 0x02, 0x62, 'b', 'b', 0x01}
	testing.expectf(t, bytes.equal(res.bytes, want), "got %x, want %x", res.bytes, want)

	fresh, ferr := cbor.build(res.bytes, .Deterministic, {}, alloc)
	testing.expect(t, ferr == nil)
	defer tape.destroy_document(&fresh)
	testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
	testing.expect_value(t, len(spliced.facts), len(fresh.facts))
}

@(test)
cbor_edit_group1_invalid_tag_refusal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	src := []u8{0x01}
	doc, err := cbor.build(src, .Cbor, {}, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	ov: cbor.Overlay
	testing.expect(t, cbor.edit_init(&ov, &doc, alloc) == nil)
	defer cbor.edit_destroy(&ov)
	root_h, _ := edit.ensure_root(&ov)
	testing.expect(t, edit.set_tag_number(&ov, root_h, -1) == nil)

	res, cerr := cbor.commit(&ov, .Cbor, {reflow = true}, alloc)
	defer edit.destroy_commit_result(&res)
	ref, is_ref := cerr.(edit.Refusal)
	testing.expect(t, is_ref)
	testing.expect_value(t, ref.group, edit.Refusal_Group.Format_Impossible)
}

@(test)
cbor_edit_f16_subnormal_nested_sorted_upgrade_and_order :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()

	// 1. Binary16 subnormal `5.960464477539063e-8` encodes as 3-byte `f9 00 01` in `.Preferred`!
	{
		src := []u8{0xa1, 0x61, 'f', 0x00}
		doc, err := cbor.build(src, .Preferred, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: cbor.Overlay
		testing.expect(t, cbor.edit_init(&ov, &doc, alloc) == nil)
		defer cbor.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("f")}, edit.val_float(5.960464477539063e-8))

		res, cerr := cbor.commit(&ov, .Preferred, {}, alloc)
		testing.expectf(t, cerr == nil, "cerr = %v", cerr)
		defer edit.destroy_commit_result(&res)
		want := []u8{0xa1, 0x61, 'f', 0xf9, 0x00, 0x01}
		testing.expectf(t, bytes.equal(res.bytes, want), "got %x, want %x", res.bytes, want)
	}

	// 2. Nested array inside a `.Deterministic` sorted map + cross-spec `.Cbor` -> `.Deterministic` upgrade!
	{
		// {"bb": [1, 2], "a": 0x18 0x01 (non-minimal 1)}
		src := []u8{0xa2, 0x62, 'b', 'b', 0x82, 0x01, 0x02, 0x61, 'a', 0x18, 0x01}
		doc, err := cbor.build(src, .Cbor, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: cbor.Overlay
		testing.expect(t, cbor.edit_init(&ov, &doc, alloc) == nil)
		defer cbor.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("bb"), tape.Index(1)}, edit.val_int(9))

		spliced, res, cerr := cbor.commit_document(&ov, .Deterministic, {}, alloc)
		testing.expect(t, cerr == nil)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		// Deterministic: "a": 0x01 (preferred!), "bb": [1, 9]
		want := []u8{0xa2, 0x61, 'a', 0x01, 0x62, 'b', 'b', 0x82, 0x01, 0x09}
		testing.expectf(t, bytes.equal(res.bytes, want), "got %x, want %x", res.bytes, want)

		fresh, ferr := cbor.build(res.bytes, .Deterministic, {}, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
	}

	// 3. `validate_order` refuses invalid permutation on CBOR container!
	{
		src := []u8{0x82, 0x01, 0x02}
		doc, err := cbor.build(src, .Cbor, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: cbor.Overlay
		testing.expect(t, cbor.edit_init(&ov, &doc, alloc) == nil)
		defer cbor.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.reorder(&ov, root_h, {0, 0}) == nil)

		_, cerr := cbor.commit(&ov, .Cbor, {}, alloc)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Bad_Order)
	}

	// 4. Multi-edit incremental `commit_document` (zero leak, exact parity) + `walk_fragment` explicit depth limit!
	{
		src := []u8{0xa2, 0x61, 'a', 0x01, 0x61, 'b', 0x02}
		doc, err := cbor.build(src, .Cbor, {}, alloc)
		testing.expect(t, err == nil)
		defer tape.destroy_document(&doc)

		ov: cbor.Overlay
		testing.expect(t, cbor.edit_init(&ov, &doc, alloc) == nil)
		defer cbor.edit_destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_int(99))
		_, _ = edit.set_path(&ov, {tape.Name("b")}, edit.val_string("ok"))

		spliced, res, cerr := cbor.commit_document(&ov, .Cbor, {}, alloc)
		testing.expect(t, cerr == nil)
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)

		fresh, ferr := cbor.build(res.bytes, .Cbor, {}, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))

		// Explicit `budget.depth` exceeded in CBOR `commit_document`: root depth 1 + nested raw array depth 3 = 4 > 3.
		ov2: cbor.Overlay
		testing.expect(t, cbor.edit_init(&ov2, &doc, alloc) == nil)
		defer cbor.edit_destroy(&ov2)
		a2, _ := edit.new_node(&ov2, edit.val_int(1))
		inner1, _ := edit.new_node(&ov2, edit.val_array({a2}))
		inner2, _ := edit.new_node(&ov2, edit.val_array({inner1}))
		_, _ = edit.set_path(&ov2, {tape.Name("a")}, edit.val_array({inner2}))
		_, res2, derr := cbor.commit_document(&ov2, .Cbor, {budget = {depth = 3}}, alloc)
		edit.destroy_commit_result(&res2)
		ex, is_ex := derr.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Depth, "CBOR commit_document depth exceed expected, got %v", derr)

		// `cbor.commit` itself must also honor `opts.budget` during validation (depth 4 > 3).
		_, cerr_b := cbor.commit(&ov2, .Cbor, {budget = {depth = 3}}, alloc)
		ex_b, is_ex_b := cerr_b.(tape.Exceeded)
		testing.expectf(t, is_ex_b && ex_b.kind == .Depth, "CBOR commit depth exceed expected, got %v", cerr_b)
	}
}

@(test)
cbor_edit_integer_key_decode_and_materialize_no_uaf :: proc(t: ^testing.T) {
	testkit.deadline(t)
	alloc := runtime.heap_allocator()
	// CBOR map {"": 1, 65535: 2}: key 65535 decodes right-aligned into `buf[16:21]`.
	src := []u8{0xa2, 0x60, 0x01, 0x19, 0xff, 0xff, 0x02}
	doc, err := cbor.build(src, .Cbor, {}, alloc)
	testing.expect_value(t, err, nil)
	defer tape.destroy_document(&doc)

	// Direct `edit.decode_node_text_tmp` must retain `buf` and return exact "65535" (never dangling/NULs).
	tk, terr := edit.decode_node_text_tmp(&doc, 3, alloc)
	testing.expect_value(t, terr, nil)
	defer edit.free_tmp_text(tk, alloc)
	testing.expect(t, tk.buf != nil)
	testing.expect_value(t, tk.text, "65535")

	// Overlay materialize & edit on the mixed-key CBOR map must preserve "65535" with zero ASan UAF.
	ov: cbor.Overlay
	testing.expect_value(t, cbor.edit_init(&ov, &doc, alloc), nil)
	defer cbor.edit_destroy(&ov)
	_, serr := edit.set_path(&ov, {tape.Name("")}, edit.val_int(9))
	testing.expect_value(t, serr, nil)

	mat, merr := edit.materialize_subtree(&ov, edit.NO_HANDLE, tape.ROOT, {}, alloc)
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
		doc, err := cbor.build([]u8{0xA0})
		defer cbor.destroy(&doc)
		testing.expect_value(t, err, nil)
		ov: cbor.Overlay
		testing.expect_value(t, cbor.edit_init(&ov, &doc), nil)
		defer cbor.edit_destroy(&ov)
		bad_bytes := [2]u8{0xFF, 0xFE}
		bad_key := string(bad_bytes[:])
		_, serr := edit.set_path(&ov, {tape.Name(bad_key)}, edit.val_int(1))
		testing.expect_value(t, serr, nil)
		_, cerr := cbor.commit(&ov, .Cbor)
		ref, is_ref := cerr.(edit.Refusal)
		testing.expectf(t, is_ref && ref.kind == .Unspellable_Value, "bad utf8 key: got %v", cerr)
	}

	// Indefinite byte-string key + `-2^64` integer key survive map edit in `.Preferred`.
	{
		// `{ (_ h'01', h'02'): 1, -18446744073709551616: 2 }`
		src := []u8{
			0xA2,
			0x5F, 0x41, 0x01, 0x41, 0x02, 0xFF, 0x01,
			0x3B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02,
		}
		doc, err := cbor.build(src, .Cbor)
		defer cbor.destroy(&doc)
		testing.expect_value(t, err, nil)
		ov: cbor.Overlay
		testing.expect_value(t, cbor.edit_init(&ov, &doc), nil)
		defer cbor.edit_destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("k")}, edit.val_int(3))
		testing.expect_value(t, serr, nil)
		res, cerr := cbor.commit(&ov, .Preferred)
		testing.expect_value(t, cerr, nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, cbor.validate(res.bytes, .Preferred), nil)
		want := []u8{
			0xA3,
			0x42, 0x01, 0x02, 0x01,
			0x3B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02,
			0x61, 'k', 0x03,
		}
		testing.expectf(t, string(res.bytes) == string(want), "edited bstr/-2^64 map: got=% x want=% x", res.bytes, want)
	}

	// Replacing a tag-1 (epoch) integer with an incompatible string must be refused rather than emitting invalid CBOR.
	for spec in ([2]cbor.Spec{.Cbor, .Deterministic}) {
		src := []u8{0xC1, 0x00}
		doc, err := cbor.build(src, spec)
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
