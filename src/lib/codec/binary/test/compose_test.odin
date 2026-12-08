package binary_test

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/codec/binary"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit/util"

@(test)
compose_binary_verbatim_shrink_tags_sort_and_indefinite :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. Verbatim untouched subtree copy + scalar replacement + `splice_document` parity.
	{
		src := make([dynamic]u8, 0, 64, alloc)
		defer delete(src)
		append(&src, MB_MAP, 2)
		_ = mb_put_str(&src, "a")
		_ = mb_put_i64(&src, 1)
		_ = mb_put_str(&src, "b")
		_ = mb_put_i64(&src, 2)

		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(1000))
		testing.expect(t, serr == nil)

		spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		res, cerr := binary.commit(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)

		spliced, sperr := edit.splice_document(&doc, &res, {}, mb_walk_fragment, nil, mb_full_build, nil, alloc)
		testing.expect(t, sperr == nil)
		defer tape.destroy_document(&spliced)

		fresh, ferr := mb_build(res.bytes, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		docs_semantically_equal(t, &spliced, &fresh, "binary scalar splice")
	}

	// 2. Non-minimal wide 3-byte map head shrunk to 2-byte head -> `head_changed` forces `full_rewalk`,
	//    keeping `splice_document` parity exact!
	{
		src := make([dynamic]u8, 0, 64, alloc)
		defer delete(src)
		append(&src, MB_MAP_WIDE, 2, 0) // 3-byte non-minimal head for count=2
		_ = mb_put_str(&src, "a")
		_ = mb_put_i64(&src, 1)
		_ = mb_put_str(&src, "b")
		_ = mb_put_i64(&src, 2)

		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		_, _ = edit.set_path(&ov, {tape.Name("a")}, edit.val_int(9))

		spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		res, cerr := binary.commit(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, len(res.splices) > 0 && res.splices[0].full_rewalk)

		spliced, sperr := edit.splice_document(&doc, &res, {}, mb_walk_fragment, nil, mb_full_build, nil, alloc)
		testing.expect(t, sperr == nil)
		defer tape.destroy_document(&spliced)

		fresh, ferr := mb_build(res.bytes, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		docs_semantically_equal(t, &spliced, &fresh, "binary shrunk map head")
	}

	// 3. Deleted `.Tag_Number` fact leaves no ghost tag in spliced `doc.facts`, and non-tag facts are recorded in `dropped`.
	{
		src := make([dynamic]u8, 0, 64, alloc)
		defer delete(src)
		append(&src, MB_MAP, 1)
		_ = mb_put_str(&src, "a")
		append(&src, MB_TAG, 24)
		_ = mb_put_bytes(&src, []u8{0x05})

		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		an, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "a")
		ah, _ := edit.handle_for_base(&ov, an)
		testing.expect(t, edit.del_fact(&ov, ah, .Tag_Number) == nil)
		testing.expect(t, edit.set_fact(&ov, ah, .Comment, {"ignored"}) == nil)

		spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		res, cerr := binary.commit(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil && .Comment in res.dropped)
		defer edit.destroy_commit_result(&res)

		spliced, sperr := edit.splice_document(&doc, &res, {}, mb_walk_fragment, nil, mb_full_build, nil, alloc)
		testing.expect(t, sperr == nil)
		defer tape.destroy_document(&spliced)
		testing.expect(t, len(spliced.facts) == 0 && .Tag_Number not_in spliced.present)
	}

	// 4. `.Strict` + `.Sorted_Maps` + `.Length_First`: upgrades indefinite map to definite, sorts keys by encoded
	//    length then lexicographic, and preserves integer base keys via `put_base_key`.
	{
		src := make([dynamic]u8, 0, 64, alloc)
		defer delete(src)
		append(&src, MB_MAP_INDEF)
		_ = mb_put_str(&src, "zz")
		_ = mb_put_i64(&src, 1)
		_ = mb_put_i64(&src, 7) // integer key (9 encoded bytes)
		_ = mb_put_str(&src, "seven")
		_ = mb_put_str(&src, "a")
		_ = mb_put_i64(&src, 2)
		append(&src, MB_BREAK)

		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		_, _ = edit.insert_member(&ov, rh, -1, "b", edit.val_int(3))

		spec := mb_spec(&MOCK_BIN_STRICT_FMT, {.Same_Family, .Strict, .Sorted_Maps, .Length_First})
		res, cerr := binary.commit(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)

		// Upgraded from indefinite (`0x4F`) to definite (`0x40, 0x04`).
		testing.expect(t, len(res.bytes) >= 2 && res.bytes[0] == MB_MAP && res.bytes[1] == 4)
		rebuilt, rerr := mb_build(res.bytes, alloc, &MOCK_BIN_STRICT_FMT)
		testing.expect(t, rerr == nil)
		defer tape.destroy_document(&rebuilt)

		// Order by length-first encoded key: "a" (3B), "b" (3B), "zz" (4B), int 7 (9B, still `.Number`!).
		testing.expect_value(t, string(rebuilt.src[rebuilt.nodes[1].lo:][:rebuilt.nodes[1].n]), "a")
		testing.expect_value(t, string(rebuilt.src[rebuilt.nodes[3].lo:][:rebuilt.nodes[3].n]), "b")
		testing.expect_value(t, string(rebuilt.src[rebuilt.nodes[5].lo:][:rebuilt.nodes[5].n]), "zz")
		testing.expect_value(t, rebuilt.nodes[7].kind, tape.Kind.Number)
	}

	// 5. Indefinite container preserved when `.Strict` is off; invalid reorder rejected; `nil_allocator` OOM safe.
	{
		src := make([dynamic]u8, 0, 32, alloc)
		defer delete(src)
		append(&src, MB_ARR_INDEF)
		_ = mb_put_i64(&src, 10)
		_ = mb_put_i64(&src, 20)
		append(&src, MB_BREAK)

		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		_, _ = edit.insert_element(&ov, rh, -1, edit.val_int(30))

		spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		res, cerr := binary.commit(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil && res.bytes[0] == MB_ARR_INDEF && res.bytes[len(res.bytes) - 1] == MB_BREAK)
		edit.destroy_commit_result(&res)

		// Bad reorder -> `.Bad_Order`.
		testing.expect(t, edit.reorder(&ov, rh, {0, 0, 1}) == nil)
		res_bad, bad_err := binary.commit(&ov, &spec, {}, alloc)
		edit.destroy_commit_result(&res_bad)
		ref, is_ref := bad_err.(edit.Refusal)
		testing.expect(t, is_ref && ref.kind == .Bad_Order)

		// `nil_allocator` -> `.Out_Of_Memory`.
		testing.expect(t, edit.reorder(&ov, rh, {2, 1, 0}) == nil)
		_, oom := binary.commit(&ov, &spec, {}, runtime.nil_allocator())
		testing.expect(t, oom == .Out_Of_Memory)
	}
}

@(test)
compose_binary_oom_sweep_and_bounded_arena :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// Binary OOM sweep.
	bsrc := make([dynamic]u8, 0, 32, alloc)
	defer delete(bsrc)
	append(&bsrc, MB_MAP, 2)
	_ = mb_put_str(&bsrc, "b")
	_ = mb_put_i64(&bsrc, 1)
	_ = mb_put_str(&bsrc, "a")
	_ = mb_put_i64(&bsrc, 2)
	bdoc, berr := mb_build(bsrc[:], alloc)
	testing.expect(t, berr == nil)
	defer tape.destroy_document(&bdoc)

	sw_b := util.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		d := (^tape.Document)(data)
		ov: edit.Overlay
		if edit.init(&ov, d, a) != nil { return }
		defer edit.destroy(&ov)
		if rh, e := edit.ensure_root(&ov); e == nil {
			_, _ = edit.insert_member(&ov, rh, -1, "c", edit.val_int(3))
		}
		spec := mb_spec(&MOCK_BIN_STRICT_FMT, {.Same_Family, .Strict, .Sorted_Maps, .Length_First})
		res, cerr := binary.commit(&ov, &spec, {}, a)
		if cerr == nil {
			edit.destroy_commit_result(&res)
		}
	}, &bdoc, limit = 600)
	testing.expectf(t, sw_b.bad == 0, "binary OOM sweep leaked/bad-freed %d runs (first_bad=%d)", sw_b.bad, sw_b.first_bad)
	testing.expect(t, sw_b.refused > 0)

	// Bounded 16 KiB caller arena succeeds on single-scalar `binary.commit`.
	{
		backing: [16 * 1024]u8
		ba: mem.Arena
		src1 := make([dynamic]u8, 0, 32, alloc)
		defer delete(src1)
		append(&src1, MB_MAP, 1)
		_ = mb_put_str(&src1, "a")
		_ = mb_put_i64(&src1, 1)
		doc1, err1 := mb_build(src1[:], alloc)
		testing.expect(t, err1 == nil)
		defer tape.destroy_document(&doc1)
		bov: edit.Overlay
		testing.expect(t, edit.init(&bov, &doc1, alloc) == nil)
		defer edit.destroy(&bov)
		_, _ = edit.set_path(&bov, {tape.Name("a")}, edit.val_int(2))
		mem.arena_init(&ba, backing[:])
		bspec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		bres, bcerr := binary.commit(&bov, &bspec, {}, mem.arena_allocator(&ba))
		testing.expect(t, bcerr == nil && len(bres.bytes) == len(src1))
	}
}

// A tag number keeps its number through an overlay, a materialized document and a binary commit, read from the fact
// with no format.
@(test)
tag_number_round_trips :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator
	src := make([dynamic]u8, 0, 64, alloc)
	defer delete(src)
	append(&src, MB_MAP, 2)
	_ = mb_put_str(&src, "a")
	append(&src, MB_TAG, 24)
	_ = mb_put_str(&src, "x")
	_ = mb_put_str(&src, "b")
	append(&src, MB_TAG, 9)
	_ = mb_put_str(&src, "y")
	doc, derr := mb_build(src[:], alloc)
	testing.expect(t, derr == nil)
	defer tape.destroy_document(&doc)

	ov: edit.Overlay
	testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
	defer edit.destroy(&ov)
	bn, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "b")
	bh, _ := edit.handle_for_base(&ov, bn)
	testing.expect(t, edit.set_tag_number(&ov, bh, 7) == nil)
	rh, _ := edit.ensure_root(&ov)

	mat, merr := edit.materialize_subtree(&ov, rh, tape.ROOT, {}, alloc)
	testing.expect(t, merr == nil)
	defer tape.destroy_document(&mat)
	numbers: [dynamic]i64
	defer delete(numbers)
	for f in mat.facts {
		if n, ok := tape.fact_number(&mat, f); ok {
			append(&numbers, i64(n.bits))
		}
	}
	testing.expect(t, .Tag_Number in mat.present && len(numbers) == 2 && numbers[0] == 24 && numbers[1] == 7)

	spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
	res, cerr := binary.commit(&ov, &spec, {}, alloc)
	testing.expect(t, cerr == nil)
	defer edit.destroy_commit_result(&res)
	out, berr := mb_build(res.bytes, alloc)
	testing.expect(t, berr == nil)
	defer tape.destroy_document(&out)
	got: [dynamic]i64
	defer delete(got)
	for f in out.facts {
		if n, ok := tape.fact_number(&out, f); ok {
			append(&got, i64(n.bits))
		}
	}
	testing.expect(t, len(got) == 2 && got[0] == 24 && got[1] == 7)
}

@(test)
compose_binary_leaf_splice_validate_skip_and_array_coalesce :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	Val_Count :: struct {
		calls: int,
	}
	counting_validate :: proc(data: rawptr, src: []u8, a: runtime.Allocator) -> tape.Error {
		(^Val_Count)(data).calls += 1
		return mb_validate(nil, src, a)
	}

	// 1. Leaf-only splice inside nested indefinite & definite containers skips redundant `spec.validate`,
	//    preserves base tags on untouched/replaced leaves, and maintains exact `splice_document` parity.
	{
		src := make([dynamic]u8, 0, 128, alloc)
		defer delete(src)
		append(&src, MB_MAP_INDEF)
		_ = mb_put_str(&src, "arr")
		append(&src, MB_ARR, 4)
		_ = mb_put_i64(&src, 10)
		append(&src, MB_TAG, 7)
		_ = mb_put_i64(&src, 20)
		_ = mb_put_str(&src, "keep")
		_ = mb_put_i64(&src, 40)
		_ = mb_put_str(&src, "z")
		_ = mb_put_i64(&src, 99)
		append(&src, MB_BREAK)

		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		_, e1 := edit.set_path(&ov, {tape.Name("arr"), tape.Index(1)}, edit.val_int(200))
		_, e2 := edit.set_path(&ov, {tape.Name("z")}, edit.val_string("updated"))
		testing.expect(t, e1 == nil && e2 == nil)

		vc := Val_Count{}
		spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		spec.validate = counting_validate
		spec.data = &vc

		res, cerr := binary.commit(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, vc.calls, 0)
		testing.expect_value(t, len(res.splices), 2)
		testing.expect(t, res.splices[0].subtree_only && !res.splices[0].full_rewalk)
		testing.expect(t, res.splices[1].subtree_only && !res.splices[1].full_rewalk)

		spliced, sperr := edit.splice_document(&doc, &res, {}, mb_walk_fragment, nil, mb_full_build, nil, alloc)
		testing.expect(t, sperr == nil)
		defer tape.destroy_document(&spliced)
		fresh, ferr := mb_build(res.bytes, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		docs_semantically_equal(t, &spliced, &fresh, "leaf splice nested indef+def")

		// Non-zero `opts.budget` MUST still invoke `spec.validate`.
		res_b, cerr_b := binary.commit(&ov, &spec, {budget = {depth = 16}}, alloc)
		testing.expect(t, cerr_b == nil)
		edit.destroy_commit_result(&res_b)
		testing.expect_value(t, vc.calls, 1)

		// `.Raw` leaf replacement MUST still invoke `spec.validate`.
		ov_raw: edit.Overlay
		testing.expect(t, edit.init(&ov_raw, &doc, alloc) == nil)
		defer edit.destroy(&ov_raw)
		raw_int := make([dynamic]u8, 0, 16, alloc)
		defer delete(raw_int)
		_ = mb_put_i64(&raw_int, 777)
		_, er := edit.set_path(&ov_raw, {tape.Name("z")}, edit.val_raw(string(raw_int[:])))
		testing.expect(t, er == nil)
		res_r, cerr_r := binary.commit(&ov_raw, &spec, {}, alloc)
		testing.expect(t, cerr_r == nil)
		edit.destroy_commit_result(&res_r)
		testing.expect_value(t, vc.calls, 2)
	}

	// 2. Contiguous untouched array-run coalescing (structural insert/delete & non-contiguous reorder).
	{
		src := make([dynamic]u8, 0, 128, alloc)
		defer delete(src)
		append(&src, MB_ARR, 8)
		for i in 0 ..< 8 {
			_ = mb_put_i64(&src, i64(i * 10))
		}
		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.del_element(&ov, rh, 3) == nil)
		_, _ = edit.insert_element(&ov, rh, 5, edit.val_int(999))
		_, _ = edit.set_element(&ov, rh, 1, edit.val_int(111))

		spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		res, cerr := binary.commit(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)

		rebuilt, rerr := mb_build(res.bytes, alloc)
		testing.expect(t, rerr == nil)
		defer tape.destroy_document(&rebuilt)
		want := [8]i64{0, 111, 20, 40, 999, 50, 60, 70}
		for wv, idx in want {
			en, p := tape.element(tape.Reader{doc = &rebuilt}, tape.ROOT, idx)
			testing.expect(t, p == .Found)
			num, nok := tape.node_number(&rebuilt, en)
			testing.expect(t, nok && i64(num.bits) == wv)
		}

		// Reorder breaks contiguous runs cleanly.
		testing.expect(t, edit.reorder(&ov, rh, {7, 6, 5, 4, 2, 1, 0, 8}) == nil)
		res2, cerr2 := binary.commit(&ov, &spec, {}, alloc)
		testing.expect(t, cerr2 == nil)
		defer edit.destroy_commit_result(&res2)
		rebuilt2, rerr2 := mb_build(res2.bytes, alloc)
		testing.expect(t, rerr2 == nil)
		defer tape.destroy_document(&rebuilt2)
		want2 := [8]i64{70, 60, 50, 40, 20, 111, 0, 999}
		for wv, idx in want2 {
			en, p := tape.element(tape.Reader{doc = &rebuilt2}, tape.ROOT, idx)
			testing.expect(t, p == .Found)
			num, nok := tape.node_number(&rebuilt2, en)
			testing.expect(t, nok && i64(num.bits) == wv)
		}
	}

	// 3. Leaf-only splice OOM sweep (0 leaks / bad frees).
	{
		src := make([dynamic]u8, 0, 64, alloc)
		defer delete(src)
		append(&src, MB_MAP, 3)
		_ = mb_put_str(&src, "a")
		_ = mb_put_i64(&src, 1)
		_ = mb_put_str(&src, "b")
		_ = mb_put_i64(&src, 2)
		_ = mb_put_str(&src, "c")
		_ = mb_put_i64(&src, 3)
		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		sw := util.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
			d := (^tape.Document)(data)
			ov: edit.Overlay
			if edit.init(&ov, d, a) != nil { return }
			defer edit.destroy(&ov)
			if _, e := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(10)); e != nil { return }
			if _, e := edit.set_path(&ov, {tape.Name("c")}, edit.val_string("hi")); e != nil { return }
			spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
			res, cerr := binary.commit(&ov, &spec, {}, a)
			if cerr == nil {
				edit.destroy_commit_result(&res)
			}
		}, &doc, limit = 600)
		testing.expectf(t, sw.bad == 0, "binary leaf-splice OOM sweep leaked/bad-freed %d runs (first_bad=%d)", sw.bad, sw.first_bad)
		testing.expect(t, sw.refused > 0)
	}
}

@(test)
compose_binary_nil_allocator_spill_indef_upgrade_and_reorder :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. `runtime.nil_allocator()` returns `.Out_Of_Memory` (never silent success or panic) on:
	//    (a) strict & non-strict leaf splice, (b) root scalar replacement (`emit_iterative`),
	//    (c) object/array reorder with deletions (`validate_container_order`, both <=256 and >256 items).
	{
		src := make([dynamic]u8, 0, 64, alloc)
		defer delete(src)
		append(&src, MB_MAP, 2)
		_ = mb_put_str(&src, "a")
		_ = mb_put_i64(&src, 1)
		_ = mb_put_str(&src, "b")
		_ = mb_put_i64(&src, 2)
		doc, derr := mb_build(src[:], alloc, &MOCK_BIN_STRICT_FMT)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(99))
		testing.expect(t, serr == nil)

		spec_strict := mb_spec(&MOCK_BIN_STRICT_FMT, {.Same_Family, .Strict})
		_, oom_leaf_strict := binary.commit(&ov, &spec_strict, {}, runtime.nil_allocator())
		testing.expect_value(t, oom_leaf_strict, edit.Error(runtime.Allocator_Error.Out_Of_Memory))

		spec_lax := mb_spec(&MOCK_BIN_STRICT_FMT, {.Same_Family})
		_, oom_leaf_lax := binary.commit(&ov, &spec_lax, {}, runtime.nil_allocator())
		testing.expect_value(t, oom_leaf_lax, edit.Error(runtime.Allocator_Error.Out_Of_Memory))

		// Root scalar replacement (`emit_iterative` path).
		ov_root: edit.Overlay
		testing.expect(t, edit.init(&ov_root, &doc, alloc) == nil)
		defer edit.destroy(&ov_root)
		_, rerr := edit.set_path(&ov_root, nil, edit.val_int(7))
		testing.expect(t, rerr == nil)
		_, oom_root := binary.commit(&ov_root, &spec_lax, {}, runtime.nil_allocator())
		testing.expect_value(t, oom_root, edit.Error(runtime.Allocator_Error.Out_Of_Memory))

		// Object reorder with deleted key and zero deleted keys.
		ov_ord: edit.Overlay
		testing.expect(t, edit.init(&ov_ord, &doc, alloc) == nil)
		defer edit.destroy(&ov_ord)
		rh_ord, _ := edit.ensure_root(&ov_ord)
		testing.expect(t, edit.reorder(&ov_ord, rh_ord, {1, 0}) == nil)
		res_ord, cerr_ord := binary.commit(&ov_ord, &spec_lax, {}, alloc)
		testing.expect(t, cerr_ord == nil)
		edit.destroy_commit_result(&res_ord)

		testing.expect(t, edit.del_member(&ov_ord, rh_ord, "a") == nil)
		testing.expect(t, edit.reorder(&ov_ord, rh_ord, {1}) == nil)
		_, oom_ord := binary.commit(&ov_ord, &spec_lax, {}, runtime.nil_allocator())
		testing.expect_value(t, oom_ord, edit.Error(runtime.Allocator_Error.Out_Of_Memory))

		// >256-element array reorder with deletion under `nil_allocator()` (heap `deleted_flags` path).
		big_src := make([dynamic]u8, 0, 3000, alloc)
		defer delete(big_src)
		append(&big_src, MB_ARR_WIDE, u8(260 & 0xFF), u8(260 >> 8))
		for i in 0 ..< 260 {
			_ = mb_put_i64(&big_src, i64(i))
		}
		big_doc, bderr := mb_build(big_src[:], alloc)
		testing.expect(t, bderr == nil)
		defer tape.destroy_document(&big_doc)
		ov_big: edit.Overlay
		testing.expect(t, edit.init(&ov_big, &big_doc, alloc) == nil)
		defer edit.destroy(&ov_big)
		rh_big, _ := edit.ensure_root(&ov_big)
		testing.expect(t, edit.del_element(&ov_big, rh_big, 0) == nil)
		ord_big := make([]u32, 259, alloc)
		defer delete(ord_big, alloc)
		for i in 0 ..< 259 {
			ord_big[i] = u32(259 - i)
		}
		testing.expect(t, edit.reorder(&ov_big, rh_big, ord_big) == nil)
		_, oom_big := binary.commit(&ov_big, &spec_lax, {}, runtime.nil_allocator())
		testing.expect_value(t, oom_big, edit.Error(runtime.Allocator_Error.Out_Of_Memory))
	}

	// 2. `try_leaf_splice` spilling past the 32-element inline span buffer (40 edited leaves).
	{
		N :: 40
		src := make([dynamic]u8, 0, 512, alloc)
		defer delete(src)
		append(&src, MB_ARR, N)
		for i in 0 ..< N {
			_ = mb_put_i64(&src, i64(i))
		}
		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		for i in 0 ..< N {
			_, serr := edit.set_path(&ov, {tape.Index(i)}, edit.val_int(i64(1000 + i)))
			testing.expect(t, serr == nil)
		}
		spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		res, cerr := binary.commit(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil && len(res.splices) == N)
		defer edit.destroy_commit_result(&res)

		spliced, sperr := edit.splice_document(&doc, &res, {}, mb_walk_fragment, nil, mb_full_build, nil, alloc)
		testing.expect(t, sperr == nil)
		defer tape.destroy_document(&spliced)
		fresh, ferr := mb_build(res.bytes, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		docs_semantically_equal(t, &spliced, &fresh, "leaf splice >32 spill")
	}

	// 3. `was_indef != use_indef` with equal head length (1-byte indef -> 1-byte def head) still sets `full_rewalk`.
	{
		same_len_head :: proc "contextless" (src: []u8, at: u64) -> u64 {
			_, _ = src, at
			return 2
		}
		src := make([dynamic]u8, 0, 64, alloc)
		defer delete(src)
		append(&src, MB_ARR_INDEF)
		_ = mb_put_i64(&src, 10)
		_ = mb_put_i64(&src, 20)
		append(&src, MB_BREAK)
		doc, derr := mb_build(src[:], alloc)
		testing.expect(t, derr == nil)
		defer tape.destroy_document(&doc)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		_, serr := edit.set_path(&ov, {tape.Index(0)}, edit.val_int(99))
		testing.expect(t, serr == nil)

		spec := mb_spec(&MOCK_BIN_FMT, {.Same_Family})
		spec.put_indefinite = nil // forces `use_indef = false` while `was_indef = true`
		spec.head_len = same_len_head // returns 2 == `len(MB_ARR, 2)` so `head_changed` is false
		res, cerr := binary.commit(&ov, &spec, {}, alloc)
		testing.expect(t, cerr == nil)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, len(res.splices) > 0 && res.splices[0].full_rewalk)
		testing.expect(t, res.bytes[0] == MB_ARR && res.bytes[len(res.bytes) - 1] != MB_BREAK)

		spliced, sperr := edit.splice_document(&doc, &res, {}, mb_walk_fragment, nil, mb_full_build, nil, alloc)
		testing.expect(t, sperr == nil)
		defer tape.destroy_document(&spliced)
		fresh, ferr := mb_build(res.bytes, alloc)
		testing.expect(t, ferr == nil)
		defer tape.destroy_document(&fresh)
		docs_semantically_equal(t, &spliced, &fresh, "indef->def same head len")
	}
}
