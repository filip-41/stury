package edit_test

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit/util"

open_mock_overlay :: proc(t: ^testing.T, doc: ^tape.Document, ov: ^edit.Overlay, src: string, alloc: runtime.Allocator, fmt: ^tape.Format = nil) -> edit.Handle {
	derr: tape.Error
	doc^, derr = mj_build(transmute([]u8)src, alloc, fmt)
	testing.expect(t, derr == nil)
	testing.expect(t, edit.init(ov, doc, alloc) == nil)
	rh, rerr := edit.ensure_root(ov)
	testing.expect(t, rerr == nil)
	return rh
}

@(test)
overlay_init_refusals_and_nil_guards :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// Nil destructor guards must be no-ops.
	edit.destroy(nil)
	edit.destroy_commit_result(nil)
	edit.destroy_fragment_tape(nil)
	testing.expect_value(t, edit.overlay_node_count(nil), 0)

	// Nil / empty document -> Group 1 `.No_Document`.
	ov: edit.Overlay
	err_nil := edit.init(&ov, nil, alloc)
	ref_nil, is_ref_nil := err_nil.(edit.Refusal)
	testing.expect(t, is_ref_nil && ref_nil.kind == .No_Document && ref_nil.group == .Format_Impossible)

	empty_doc: tape.Document
	err_empty := edit.init(&ov, &empty_doc, alloc)
	ref_empty, is_ref_empty := err_empty.(edit.Refusal)
	testing.expect(t, is_ref_empty && ref_empty.kind == .No_Document)

	// Partial document -> Group 1 `.Partial_Document`.
	doc, derr := mj_build(transmute([]u8)string(`{"a": 1, "b": 2}`), alloc)
	testing.expect(t, derr == nil)
	defer tape.destroy_document(&doc)

	pinfo: tape.Partial
	doc.partial = &pinfo
	err_part := edit.init(&ov, &doc, alloc)
	doc.partial = nil
	ref_part, is_ref_part := err_part.(edit.Refusal)
	testing.expect(t, is_ref_part && ref_part.kind == .Partial_Document && ref_part.group == .Format_Impossible)

	// Cut (streaming truncated) document -> Group 1 `.Partial_Document`.
	doc.flags += {.Cut}
	err_cut := edit.init(&ov, &doc, alloc)
	doc.flags -= {.Cut}
	ref_cut, is_ref_cut := err_cut.(edit.Refusal)
	testing.expect(t, is_ref_cut && ref_cut.kind == .Partial_Document && ref_cut.group == .Format_Impossible)

	// `init` with `nil_allocator` or zero `Allocator{}` fails cleanly with `.Out_Of_Memory`.
	err_oom := edit.init(&ov, &doc, runtime.nil_allocator())
	testing.expect(t, err_oom == .Out_Of_Memory)
	err_zero := edit.init(&ov, &doc, runtime.Allocator{})
	testing.expect(t, err_zero == .Out_Of_Memory && ov.by_base == nil)
}

@(test)
overlay_handle_stability_inline_storage_and_facts :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator
	doc: tape.Document
	ov: edit.Overlay
	_ = open_mock_overlay(t, &doc, &ov, `{"a": {"b": {"c": 1, "d": 2}}, "big": {"k1": 1, "k2": 2, "k3": 3, "k4": 4}}`, alloc)
	defer tape.destroy_document(&doc)
	defer edit.destroy(&ov)

	// Deep edit keeps ancestors `.Ancestor` with zero copied member lists.
	h1, e1 := edit.set_path(&ov, {tape.Name("a"), tape.Name("b"), tape.Name("c")}, edit.val_int(10))
	testing.expect(t, e1 == nil && h1 != edit.NO_HANDLE)

	rn, rok := edit.get_node(&ov, ov.root)
	testing.expect(t, rok && rn.state == .Ancestor && len(rn.members) == 0 && rn.delta == nil)

	// Successive edit preserves exact generational handle.
	h2, e2 := edit.set_path(&ov, {tape.Name("a"), tape.Name("b"), tape.Name("c")}, edit.val_int(20))
	testing.expect(t, e2 == nil && h1 == h2)

	// `get_node_by_idx` matches `get_node`, rejects 0 / out-of-range.
	n_idx, ok_idx := edit.get_node_by_idx(&ov, h1.idx)
	testing.expect(t, ok_idx && n_idx.val.i == 20)
	_, ok_zero := edit.get_node_by_idx(&ov, 0)
	_, ok_oob := edit.get_node_by_idx(&ov, 999999)
	testing.expect(t, !ok_zero && !ok_oob)

	// Inline bytes (<= 16) vs heap bytes (> 16), including self-referencing inline update.
	short_h, serr1 := edit.new_node(&ov, edit.val_string("short_16_bytes!!"))
	testing.expect(t, serr1 == nil)
	sn, _ := edit.get_node(&ov, short_h)
	testing.expect(t, sn.val_inline && sn.val.text == "short_16_bytes!!")
	// Overwrite with its own inline slice -> must copy via `inline_tmp` cleanly.
	testing.expect(t, edit.set(&ov, short_h, edit.val_string(sn.val.text[:5])) == nil)
	testing.expect(t, sn.val_inline && sn.val.text == "short")

	long_s := "this string definitely exceeds sixteen bytes inline storage"
	testing.expect(t, edit.set(&ov, short_h, edit.val_string(long_s)) == nil)
	testing.expect(t, !sn.val_inline && sn.val.text == long_s)

	raw_inline := [4]u8{1, 2, 3, 4}
	testing.expect(t, edit.set(&ov, short_h, edit.val_bytes(raw_inline[:])) == nil)
	testing.expect(t, sn.val_inline && len(sn.val.raw) == 4 && sn.val.raw[3] == 4)

	// Fact override updates `ov.present` cache, supports `.Attribute` per-name keys, and recomputes on delete.
	testing.expect(t, .Comment not_in ov.present)
	testing.expect(t, edit.set_fact(&ov, h1, .Comment, {"deep note"}) == nil)
	testing.expect(t, .Comment in ov.present)
	fo, fok := edit.find_fact_override(&ov, h1, .Comment)
	testing.expect(t, fok && len(fo.values) == 1 && fo.values[0] == "deep note")

	testing.expect(t, edit.set_fact(&ov, h1, .Attribute, {"v1"}, "id") == nil)
	testing.expect(t, edit.set_fact(&ov, h1, .Attribute, {"v2"}, "class") == nil)
	a1, ok_a1 := edit.find_fact_override(&ov, h1, .Attribute, "id")
	a2, ok_a2 := edit.find_fact_override(&ov, h1, .Attribute, "class")
	testing.expect(t, ok_a1 && a1.values[0] == "v1" && ok_a2 && a2.values[0] == "v2")

	testing.expect(t, edit.del_fact(&ov, h1, .Comment) == nil)
	fo_del, fok_del := edit.find_fact_override(&ov, h1, .Comment)
	testing.expect(t, fok_del && fo_del.deleted)
}

@(test)
overlay_linking_pruning_move_and_clone :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator
	doc: tape.Document
	ov: edit.Overlay
	_ = open_mock_overlay(t, &doc, &ov, `{"box": {"inner": "hello", "k": 1}, "arr": [10, 20, 30]}`, alloc)
	defer tape.destroy_document(&doc)
	defer edit.destroy(&ov)

	// Unlinked `handle_for_base` + `base_subtree_has_edits` + `ensure_linked`.
	box_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "box")
	inner_n, _ := tape.member(tape.Reader{doc = &doc}, box_n, "inner")
	ih, ierr := edit.handle_for_base(&ov, inner_n)
	testing.expect(t, ierr == nil && ov.unlinked_parents)
	testing.expect(t, !edit.base_subtree_has_edits(&ov, box_n))
	testing.expect(t, edit.cache_ancestor_text(&ov, ih, "hello") == nil)
	testing.expect(t, edit.set(&ov, ih, edit.val_string("world")) == nil)
	testing.expect(t, edit.base_subtree_has_edits(&ov, box_n))
	testing.expect(t, edit.ensure_linked(&ov) == nil)
	testing.expect(t, !ov.unlinked_parents && ov.parents != nil && ov.root != edit.NO_HANDLE)
	testing.expect(t, edit.base_subtree_has_edits(&ov, box_n))

	// Replacing `box` prunes `inner_n` from `ov.by_base` while leaving `ih` readable.
	_, serr := edit.set_path(&ov, {tape.Name("box")}, edit.val_int(5))
	testing.expect(t, serr == nil)
	_, still_in_map := ov.by_base[inner_n]
	testing.expect(t, !still_in_map)
	in_node, ok_in := edit.get_node(&ov, ih)
	testing.expect(t, ok_in && in_node.base == tape.NO_NODE && in_node.base_ref == inner_n)

	// `move_node_payload` moves detached node into target, preserving target facts when src has none,
	// and rejects attached source nodes.
	arr_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "arr")
	arr_h, _ := edit.handle_for_base(&ov, arr_n)
	testing.expect(t, edit.set_fact(&ov, arr_h, .Comment, {"keep comment"}) == nil)
	detached, _ := edit.new_node(&ov, edit.val_string("moved_inline"))
	testing.expect(t, edit.move_node_payload(&ov, arr_h, detached) == nil)
	// `detached` handle is now invalid; `arr_h` has payload and preserved `.Comment`.
	_, det_ok := edit.get_node(&ov, detached)
	testing.expect(t, !det_ok)
	an, _ := edit.get_node(&ov, arr_h)
	testing.expect(t, an.val.kind == .String && an.val.text == "moved_inline")
	cf, has_cf := edit.find_fact_override(&ov, arr_h, .Comment)
	testing.expect(t, has_cf && cf.values[0] == "keep comment")

	// Rejects moving an attached base node.
	box_h, _ := edit.handle_for_base(&ov, box_n)
	merr := edit.move_node_payload(&ov, arr_h, box_h)
	mref, is_mref := merr.(edit.Refusal)
	testing.expect(t, is_mref && mref.kind == .Bad_Handle)

	// `clone_overlay` deep-clones nodes, inline bytes, facts, deltas, `by_base`, and remaps caller handles.
	remap := [2]edit.Handle{arr_h, box_h}
	cloned, cerr := edit.clone_overlay(&ov, remap[:], alloc)
	testing.expect(t, cerr == nil)
	defer edit.destroy(&cloned)

	cn, cok := edit.get_node(&cloned, remap[0])
	testing.expect(t, cok && cn.val_inline && cn.val.text == "moved_inline")
	// Mutating clone does not affect source overlay.
	testing.expect(t, edit.set(&cloned, remap[0], edit.val_int(777)) == nil)
	testing.expect(t, an.val.kind == .String && an.val.text == "moved_inline")

	// `discard_node` removes node cleanly.
	edit.discard_node(&cloned, remap[0])
	_, gone := edit.get_node(&cloned, remap[0])
	testing.expect(t, !gone)
}

@(test)
overlay_container_deltas_renames_reorders_and_base_ref :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator
	src := transmute([]u8)string(`{"a": {"k": 1}, "b": 2, "c": 3, "arr": [10, 20, 30]}`)
	doc, err := mj_build(src, alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	// 1. del -> set on a base key restores base member instead of duplicating `inserted_members`.
	{
		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.del_member(&ov, rh, "b") == nil)
		testing.expect_value(t, edit.container_len(&ov, rh), 3)
		_, serr := edit.set_member(&ov, rh, "b", edit.val_int(22))
		testing.expect(t, serr == nil)
		testing.expect_value(t, edit.container_len(&ov, rh), 4)
		rn, _ := edit.get_node(&ov, rh)
		testing.expect(t, rn.delta == nil || len(rn.delta.inserted_members) == 0)
	}

	// 2. Chained renames (`b -> x -> z`), rename back to original (`c -> y -> c`), rename to `""`, and del after rename.
	{
		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		testing.expect(t, edit.rename_member(&ov, rh, "b", "x") == nil)
		testing.expect(t, edit.rename_member(&ov, rh, "x", "z") == nil)
		testing.expect(t, edit.del_member(&ov, rh, "z") == nil)
		testing.expect(t, edit.rename_member(&ov, rh, "c", "y") == nil)
		testing.expect(t, edit.rename_member(&ov, rh, "y", "c") == nil)
		testing.expect(t, edit.rename_member(&ov, rh, "c", "") == nil)

		ms, oks, merr := edit.effective_members(&ov, rh, alloc)
		testing.expect(t, merr == nil)
		defer edit.destroy_effective_members(ms, oks, alloc)
		testing.expect_value(t, len(ms), 3)
		found_empty, found_b := false, false
		for m in ms {
			if m.key == "" && m.renamed { found_empty = true }
			if m.key == "b" || m.key == "z" { found_b = true }
		}
		testing.expect(t, found_empty && !found_b)
	}

	// 3. `.Base_Ref` -> `.Container_Delta` without aliasing `ov.by_base`, plus `set_element` after `del_element`.
	{
		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		_, a_base, a_ok := edit.lookup_member(&ov, rh, "a")
		testing.expect(t, a_ok)
		copy_h, cerr := edit.insert_member(&ov, rh, -1, "copy", edit.val_base_ref(a_base))
		testing.expect(t, cerr == nil)
		testing.expect(t, edit.del_member(&ov, copy_h, "k") == nil)
		testing.expect_value(t, edit.container_len(&ov, copy_h), 0)
		// Deleting then re-setting a key on `.Base_Ref` keeps it suppressed in `deleted_keys` (no duplicate).
		_, kset_err := edit.set_member(&ov, copy_h, "k", edit.val_int(99))
		testing.expect_value(t, kset_err, nil)
		cms, coks, cmerr := edit.effective_members(&ov, copy_h, alloc)
		testing.expect(t, cmerr == nil && len(cms) == 1 && cms[0].key == "k")
		edit.destroy_effective_members(cms, coks, alloc)
		a_h, _ := edit.handle_for_base(&ov, a_base, rh)
		_, _, k_still := edit.lookup_member(&ov, a_h, "k")
		testing.expect(t, k_still)

		// `.Base_Ref` array: `[10, 20, 30]` -> del(0) -> set(1, 99) -> `[20, 99]`.
		arr_node, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "arr")
		bref_h, _ := edit.new_node(&ov, edit.val_base_ref(arr_node))
		testing.expect(t, edit.del_element(&ov, bref_h, 0) == nil)
		_, se_err := edit.set_element(&ov, bref_h, 1, edit.val_int(99))
		testing.expect(t, se_err == nil)
		bref_eff, berr := edit.effective_elements(&ov, bref_h, alloc)
		testing.expect(t, berr == nil && len(bref_eff) == 2)
		testing.expect_value(t, bref_eff[0].base_idx, 1)
		testing.expect(t, bref_eff[1].is_inserted)
		delete(bref_eff, alloc)
	}

	// 4. `reorder` on `.Replaced` array & object, `effective_elements` non-array guard,
	//    `Container_Delta` `order` maintained across `del_element` and `insert_element`, negative indices & null padding.
	{
		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)

		e0, _ := edit.new_node(&ov, edit.val_int(1))
		e1, _ := edit.new_node(&ov, edit.val_int(2))
		e2, _ := edit.new_node(&ov, edit.val_int(3))
		elems := [3]edit.Handle{e0, e1, e2}
		arr_h, _ := edit.new_node(&ov, edit.val_array(elems[:]))
		testing.expect(t, edit.reorder(&ov, arr_h, {2, 0, 1}) == nil)
		eff, eerr := edit.effective_elements(&ov, arr_h, alloc)
		testing.expect(t, eerr == nil && len(eff) == 3)
		testing.expect(t, eff[0].handle == e2 && eff[1].handle == e0 && eff[2].handle == e1)
		delete(eff, alloc)

		// Bad reorder on `.Replaced` object refused with `.Bad_Order`.
		entries := [2]edit.Object_Entry{{"x", e0}, {"y", e1}}
		obj_h, _ := edit.new_node(&ov, edit.val_object(entries[:]))
		testing.expect(t, edit.reorder(&ov, obj_h, {1, 0}) == nil)
		bad_ord := edit.reorder(&ov, obj_h, {0, 0})
		ref_o, is_o := bad_ord.(edit.Refusal)
		testing.expect(t, is_o && ref_o.kind == .Bad_Order)

		// `effective_elements` on scalar and `effective_members` on array/scalar return nil cleanly.
		sc_eff, sc_err := edit.effective_elements(&ov, e0, alloc)
		testing.expect(t, sc_err == nil && sc_eff == nil)
		am_eff, am_ok, am_err := edit.effective_members(&ov, arr_h, alloc)
		testing.expect(t, am_err == nil && am_eff == nil && am_ok == "")
		sm_eff, sm_ok, sm_err := edit.effective_members(&ov, e0, alloc)
		testing.expect(t, sm_err == nil && sm_eff == nil && sm_ok == "")

		// C2: `base_hex_case` skips container keys (`{[1, 0xAA]: 0x10}`).
		hb: Doc_Builder
		db_init(&hb, &MOCK_JSON_FMT, alloc)
		defer db_destroy(&hb)
		ho := db_open(&hb, .Object)
		hk := db_open(&hb, .Array)
		db_scalar(&hb, .Number, "1")
		db_scalar(&hb, .Number, "0xAA")
		db_close(&hb, hk, 2)
		hv := db_scalar(&hb, .Number, "0x10")
		db_close(&hb, ho, 1)
		hdoc := db_doc(&hb)
		_, h_upper := edit.base_hex_case(&hdoc, hv)
		testing.expect(t, !h_upper)

		// Base array reorder + delete + insert + padding.
		arr_n, _ := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "arr")
		ba_h, _ := edit.handle_for_base(&ov, arr_n)
		testing.expect(t, edit.reorder(&ov, ba_h, {2, 1, 0}) == nil)
		testing.expect(t, edit.del_element(&ov, ba_h, 1) == nil)
		_, _ = edit.insert_element(&ov, ba_h, -1, edit.val_int(99))
		testing.expect_value(t, edit.container_len(&ov, ba_h), 3)
		// Padding out-of-bounds index 5 inserts nulls at indices 3 and 4.
		_, perr := edit.set_element(&ov, ba_h, 5, edit.val_int(55))
		testing.expect(t, perr == nil && edit.container_len(&ov, ba_h) == 6)
		// Negative and huge out-of-bounds indices refused with `.Bad_Position`.
		_, neg_err := edit.set_element(&ov, ba_h, -100, edit.val_int(1))
		nref, is_nref := neg_err.(edit.Refusal)
		testing.expect(t, is_nref && nref.kind == .Bad_Position)
		_, big_err := edit.set_element(&ov, ba_h, (1 << 20) + 10, edit.val_int(1))
		bref, is_bref := big_err.(edit.Refusal)
		testing.expect(t, is_bref && bref.kind == .Bad_Position)

		// G130-F04: `.Base_Ref` rename + reorder + set keeps slot in place.
		br_obj, _ := edit.new_node(&ov, edit.val_base_ref(tape.ROOT))
		testing.expect(t, edit.rename_member(&ov, br_obj, "a", "z") == nil)
		testing.expect(t, edit.reorder(&ov, br_obj, {0, 1, 2, 3}) == nil)
		_, zerr := edit.set_member(&ov, br_obj, "z", edit.val_int(9))
		testing.expect(t, zerr == nil)
		zms, zoks, zmerr := edit.effective_members(&ov, br_obj, alloc)
		testing.expect(t, zmerr == nil && len(zms) == 4 && zms[0].key == "z" && zms[1].key == "b")
		edit.destroy_effective_members(zms, zoks, alloc)

		// C3: `find_rename(..., by_new=true)` uses last-wins order.
		rh, _ := edit.ensure_root(&ov)
		_, b_base, _ := edit.lookup_member(&ov, rh, "b")
		testing.expect(t, edit.rename_member(&ov, rh, "a", "x") == nil)
		testing.expect(t, edit.rename_member(&ov, rh, "b", "x") == nil)
		_, x_cb, x_found := edit.lookup_member(&ov, rh, "x")
		testing.expect(t, x_found && x_cb == b_base)

		// `set_path` / `del_path` upfront concrete-step validation leaves overlay untouched.
		_, bad_p := edit.set_path(&ov, {tape.Name("ghost"), tape.All{}}, edit.val_int(1))
		testing.expect(t, bad_p != nil)
		_, _, exists := edit.lookup_member(&ov, rh, "ghost")
		testing.expect(t, !exists)
		testing.expect(t, edit.del_path(&ov, {}) != nil)
	}
}

// Deltas of up to eight, exactly eight and nine or more deleted and renamed keys give one answer.
@(test)
overlay_effective_members_wide_delta_lookup :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	MEMBERS :: 24
	sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	for i in 0 ..< MEMBERS {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, "\"k%d\":%d", i, i)
	}
	strings.write_byte(&sb, '}')
	doc, err := mj_build(sb.buf[:], alloc)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	// `deleted` keys from the front are deleted, then `renamed` keys after them are renamed to `r<i>`.
	for counts in ([?][2]int{{7, 0}, {8, 0}, {4, 4}, {9, 0}, {5, 4}, {MEMBERS, 0}, {12, 12}}) {
		deleted, renamed := counts[0], counts[1]
		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		for i in 0 ..< deleted {
			testing.expect(t, edit.del_member(&ov, rh, fmt.tprintf("k%d", i)) == nil)
		}
		for i in deleted ..< deleted + renamed {
			testing.expect(t, edit.rename_member(&ov, rh, fmt.tprintf("k%d", i), fmt.tprintf("r%d", i)) == nil)
		}

		ms, oks, merr := edit.effective_members(&ov, rh, alloc)
		testing.expect(t, merr == nil)
		defer edit.destroy_effective_members(ms, oks, alloc)
		testing.expectf(t, len(ms) == MEMBERS - deleted, "deleted %d renamed %d: %d members", deleted, renamed, len(ms))
		for m, k in ms {
			i := deleted + k
			if i >= MEMBERS {
				break
			}
			want := fmt.tprintf("r%d", i) if i < deleted + renamed else fmt.tprintf("k%d", i)
			testing.expectf(t, m.key == want && m.renamed == (i < deleted + renamed), "deleted %d renamed %d: member %d is %q", deleted, renamed, k, m.key)
		}
	}
}

@(test)
overlay_tabular_and_escaped_keys_effective_members :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	// 1. Escaped keys decoded into `owned_keys` by `effective_members`.
	{
		doc: tape.Document
		ov: edit.Overlay
		rh := open_mock_overlay(t, &doc, &ov, `{"a\nb": 1, "\u0063": 2}`, alloc)
		defer tape.destroy_document(&doc)
		defer edit.destroy(&ov)
		ms, oks, merr := edit.effective_members(&ov, rh, alloc)
		testing.expect(t, merr == nil)
		defer edit.destroy_effective_members(ms, oks, alloc)
		testing.expect(t, len(ms) == 2 && len(oks) > 0)
		testing.expect_value(t, ms[0].key, "a\nb")
		testing.expect_value(t, ms[1].key, "c")
	}

	// 2. `Tabular_Ext` row `cell_key` handling in `effective_members`, `del_member`, `set_member`.
	{
		b: Doc_Builder
		db_init(&b, &MOCK_JSON_FMT, alloc)
		defer db_destroy(&b)
		rows := [2][]string{{"alice", "10"}, {"bob", "20"}}
		db_build_table(&b, {"name", "score"}, rows[:])
		doc := db_doc(&b)

		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc, alloc) == nil)
		defer edit.destroy(&ov)
		row0, p0 := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 0)
		testing.expect(t, p0 == .Found)
		r0_h, _ := edit.handle_for_base(&ov, row0)
		testing.expect(t, edit.del_member(&ov, r0_h, "score") == nil)
		ms, oks, merr := edit.effective_members(&ov, r0_h, alloc)
		testing.expect(t, merr == nil)
		defer edit.destroy_effective_members(ms, oks, alloc)
		testing.expect(t, len(ms) == 1 && ms[0].key == "name")
	}
}

@(test)
overlay_oom_sweep :: proc(t: ^testing.T) {
	util.deadline(t)
	doc, err := mj_build(transmute([]u8)string(`{"a": {"x": 1}, "arr": [1, 2, 3], "b": "hi"}`), context.allocator)
	testing.expect(t, err == nil)
	defer tape.destroy_document(&doc)

	sw := util.sweep_failures(proc(data: rawptr, a: runtime.Allocator) {
		d := (^tape.Document)(data)
		ov: edit.Overlay
		if edit.init(&ov, d, a) != nil {
			return
		}
		defer edit.destroy(&ov)
		if _, e := edit.set_path(&ov, {tape.Name("a"), tape.Name("y")}, edit.val_string("long_value_beyond_16_bytes")); e != nil {
			return
		}
		if rh, e := edit.ensure_root(&ov); e == nil {
			_ = edit.rename_member(&ov, rh, "b", "b2")
			_ = edit.del_member(&ov, rh, "b2")
			_ = edit.set_fact(&ov, rh, .Comment, {"note"})
			if arr_h, ab, ok := edit.lookup_member(&ov, rh, "arr"); ok {
				ah := arr_h
				if ah == edit.NO_HANDLE {
					ah, _ = edit.handle_for_base(&ov, ab, rh)
				}
				if ah != edit.NO_HANDLE {
					_ = edit.reorder(&ov, ah, {2, 0, 1})
					_ = edit.del_element(&ov, ah, 1)
					_, _ = edit.insert_element(&ov, ah, 0, edit.val_int(9))
				}
			}
		}
		cloned, ce := edit.clone_overlay(&ov, nil, a)
		if ce == nil {
			edit.destroy(&cloned)
		}
	}, &doc, limit = 600)
	testing.expectf(t, sw.bad == 0, "overlay OOM sweep leaked/bad-freed %d runs (first_bad=%d)", sw.bad, sw.first_bad)
	testing.expect(t, sw.refused > 0)
}

// Updates every tenth element of an array of `len` elements and returns the least of three runs, in the thread's
// retired instructions where the machine counts them, as another thread's work does not move those, else in
// nanoseconds.
best_update_cost :: proc(t: ^testing.T, len: int, append_one := false) -> (best: u64) {
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	for i in 0 ..< len {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		strings.write_byte(&sb, '0')
	}
	strings.write_byte(&sb, ']')
	doc, derr := mj_build(transmute([]u8)strings.to_string(sb), context.allocator)
	testing.expect(t, derr == nil)
	defer tape.destroy_document(&doc)

	best = max(u64)
	_, counted := util.thread_instructions()
	_, has_cpu := util.thread_cpu_ns()
	runs := 3 if counted else 5
	for _ in 0 ..< runs {
		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &doc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		if append_one {
			_, ierr := edit.insert_element(&ov, rh, -1, edit.val_int(0))
			testing.expect(t, ierr == nil)
		}
		start, _ := util.thread_instructions()
		cpu_start, _ := util.thread_cpu_ns()
		tick := time.tick_now()
		for i := 0; i < len; i += 10 {
			_, serr := edit.set_element(&ov, rh, i, edit.val_int(1))
			testing.expect(t, serr == nil)
		}
		end, _ := util.thread_instructions()
		cpu_end, _ := util.thread_cpu_ns()
		best = min(best, end - start if counted else (cpu_end - cpu_start if has_cpu else u64(time.tick_since(tick))))
	}
	return best
}

@(test)
overlay_element_updates_of_one_array_grow_linearly :: proc(t: ^testing.T) {
	util.deadline(t)
	_, counted := util.thread_instructions()
	limit := u64(8 if counted else 12)
	small := best_update_cost(t, 10_000)
	large := best_update_cost(t, 40_000)
	// Four times the elements: about 4x when each update is O(1), about 16x when it walks the siblings.
	testing.expectf(t, large < small * limit, "4x elements cost %d against %d", large, small)
	dsmall := best_update_cost(t, 10_000, append_one = true)
	dlarge := best_update_cost(t, 40_000, append_one = true)
	testing.expectf(t, dlarge < dsmall * limit, "4x delta elements cost %d against %d", dlarge, dsmall)
}

// Regression tests for `.Base_Ref` delete+set deduplication, `move_node_payload` `ov.present` preservation,
// and `nil_allocator` OOM guards on `effective_elements`, `effective_members`, and `clone_overlay`.
@(test)
overlay_base_ref_del_set_move_present_and_nil_alloc :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator
	src := transmute([]u8)string(`{"a": {"x": 1, "y": 2}, "arr": [10, 20], "target": 0}`)
	doc, derr := mj_build(src, alloc)
	testing.expect_value(t, derr, nil)
	defer tape.destroy_document(&doc)

	ov: edit.Overlay
	testing.expect_value(t, edit.init(&ov, &doc, alloc), nil)
	defer edit.destroy(&ov)
	rh, _ := edit.ensure_root(&ov)

	// 1. `move_node_payload` into an unedited ancestor must preserve moved fact kinds in `ov.present`.
	testing.expect(t, .Comment not_in ov.present)
	_, t_base, t_ok := edit.lookup_member(&ov, rh, "target")
	testing.expect(t, t_ok)
	dst_h, dherr := edit.handle_for_base(&ov, t_base, rh)
	testing.expect_value(t, dherr, nil)
	src_h, sherr := edit.new_node(&ov, edit.val_int(42))
	testing.expect_value(t, sherr, nil)
	testing.expect_value(t, edit.set_fact(&ov, src_h, .Comment, {"moved note"}), nil)
	testing.expect(t, .Comment in ov.present)
	testing.expect_value(t, edit.move_node_payload(&ov, dst_h, src_h), nil)
	testing.expect(t, .Comment in ov.present)

	// 3. `nil_allocator` OOM safety on read views and `clone_overlay`.
	_, arr_base, arr_ok := edit.lookup_member(&ov, rh, "arr")
	testing.expect(t, arr_ok)
	arr_h, _ := edit.handle_for_base(&ov, arr_base, rh)
	_, e_oom := edit.effective_elements(&ov, arr_h, runtime.nil_allocator())
	testing.expect_value(t, e_oom, runtime.Allocator_Error.Out_Of_Memory)
	_, _, m_oom := edit.effective_members(&ov, rh, runtime.nil_allocator())
	testing.expect_value(t, m_oom, runtime.Allocator_Error.Out_Of_Memory)
	_, c_oom := edit.clone_overlay(&ov, nil, runtime.nil_allocator())
	testing.expect(t, c_oom == .Out_Of_Memory)
}

@(test)
test_apply_container_plan_and_reorder_effective_slots :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	elem_int :: proc(ov: ^edit.Overlay, e: edit.Effective_Element) -> i64 {
		if e.handle != edit.NO_HANDLE {
			if n, ok := edit.get_node(ov, e.handle); ok && n.state == .Replaced && n.val.kind == .Int {
				return n.val.i
			}
		}
		if e.base != tape.NO_NODE {
			num, _ := tape.node_number(ov.base, e.base)
			return i64(num.bits)
		}
		return -999
	}

	// 1. Array plan on live base, replaced, and `.Base_Ref` containers.
	{
		doc: tape.Document
		ov: edit.Overlay
		rh := open_mock_overlay(t, &doc, &ov, `{"live":[10,20,30,40],"rep":[],"ref":null}`, alloc)
		defer tape.destroy_document(&doc)
		defer edit.destroy(&ov)

		live_h, lerr := edit.resolve_path(&ov, rh, {tape.Name("live")})
		testing.expect(t, lerr == nil && live_h != edit.NO_HANDLE)

		// Build a replaced array [10, 20, 30, 40].
		rep_h, rperr := edit.resolve_path(&ov, rh, {tape.Name("rep")})
		testing.expect(t, rperr == nil)
		testing.expect(t, edit.set(&ov, rep_h, edit.val_array()) == nil)
		for v in ([]i64{10, 20, 30, 40}) {
			_, ierr := edit.insert_element(&ov, rep_h, -1, edit.val_int(v))
			testing.expect(t, ierr == nil)
		}

		// Build a `.Base_Ref` array pointing at `live`'s base node.
		_, live_bn, _ := edit.lookup_member(&ov, rh, "live")
		ref_h, rferr := edit.set_path(&ov, {tape.Name("ref")}, edit.val_base_ref(live_bn))
		testing.expect(t, rferr == nil && ref_h != edit.NO_HANDLE)

		// On `[10, 20, 30, 40]`:
		// - delete slot 1 (20) -> surviving: [10(0), 30(2), 40(3)]
		// - move slot 3 (40) before slot 0 (10) -> [40(3), 10(0), 30(2)]
		// - prepend 1 -> [1, ...]
		// - append 99 -> [..., 99]
		// - anchored before slot 2 (30): 25; anchored after slot 2 (30): 35
		// Final expected order: [1, 40, 10, 25, 30, 35, 99].
		plan := edit.Container_Plan {
			deletes  = {1},
			moves    = {{from = 3, to = 0, before = true}},
			prepends = {{val = edit.val_int(1)}},
			appends  = {{val = edit.val_int(99)}},
			anchored = {
				{anchor_slot = 2, is_after = false, val = edit.val_int(25)},
				{anchor_slot = 2, is_after = true, val = edit.val_int(35)},
			},
		}
		want := []i64{1, 40, 10, 25, 30, 35, 99}

		for target in ([]edit.Handle{live_h, rep_h, ref_h}) {
			// Invalid move / anchor must fail atomically before mutating.
			_, bad_mv := edit.apply_container_plan(&ov, target, {moves = {{from = 99, to = 0, before = true}}}, alloc)
			testing.expect(t, bad_mv != nil)
			_, bad_anc := edit.apply_container_plan(&ov, target, {deletes = {1}, anchored = {{anchor_slot = 1, is_after = true}}}, alloc)
			testing.expect(t, bad_anc != nil)
			testing.expect_value(t, edit.container_len(&ov, target), 4)

			handles, perr := edit.apply_container_plan(&ov, target, plan, alloc)
			testing.expect(t, perr == nil)
			defer delete(handles, alloc)
			testing.expect_value(t, len(handles), 4)
			// Verify returned handle order: [prepends..., appends..., anchored...].
			if len(handles) == 4 {
				for want_v, hi in ([]i64{1, 99, 25, 35}) {
					nh, _ := edit.get_node(&ov, handles[hi])
					testing.expect_value(t, nh.val.i, want_v)
				}
			}

			eff, eerr := edit.effective_elements(&ov, target, alloc)
			testing.expect(t, eerr == nil)
			defer delete(eff, alloc)
			testing.expect_value(t, len(eff), len(want))
			for w, idx in want {
				testing.expect_value(t, elem_int(&ov, eff[idx]), w)
			}
		}

		// `reorder_effective_slots` reverses `live_h` (a `Container_Delta` with prior deletes+inserts+order) and `rep_h`.
		rev := []u32{6, 5, 4, 3, 2, 1, 0}
		for target in ([]edit.Handle{live_h, rep_h}) {
			testing.expect(t, edit.reorder_effective_slots(&ov, target, rev, alloc) == nil)
			eff, eerr := edit.effective_elements(&ov, target, alloc)
			testing.expect(t, eerr == nil)
			defer delete(eff, alloc)
			for idx in 0 ..< len(want) {
				testing.expect_value(t, elem_int(&ov, eff[idx]), want[len(want) - 1 - idx])
			}
			// Bad order rejected.
			testing.expect(t, edit.reorder_effective_slots(&ov, target, []u32{0, 0, 1, 2, 3, 4, 5}, alloc) != nil)
			testing.expect(t, edit.reorder_effective_slots(&ov, target, []u32{0, 1}, alloc) != nil)
		}
	}

	// 2. Object plan on both live base and replaced objects (deletes, moves, prepends, appends, anchored).
	{
		doc: tape.Document
		ov: edit.Overlay
		rh := open_mock_overlay(t, &doc, &ov, `{"live":{"a":1,"b":2,"c":3,"d":4},"rep":{}}`, alloc)
		defer tape.destroy_document(&doc)
		defer edit.destroy(&ov)

		live_h, _ := edit.resolve_path(&ov, rh, {tape.Name("live")})
		rep_h, _ := edit.resolve_path(&ov, rh, {tape.Name("rep")})
		testing.expect(t, edit.set(&ov, rep_h, edit.val_object()) == nil)
		for kv in ([]struct{ k: string, v: i64 }{{"a", 1}, {"b", 2}, {"c", 3}, {"d", 4}}) {
			_, _ = edit.insert_member(&ov, rep_h, -1, kv.k, edit.val_int(kv.v))
		}

		// Delete "b"(1), move "d"(3) before "a"(0), prepend "head", append "tail",
		// insert "pre_c" before "c"(2) and "post_c" after "c"(2).
		// Expected key order: ["head", "d", "a", "pre_c", "c", "post_c", "tail"].
		plan := edit.Container_Plan {
			deletes  = {1},
			moves    = {{from = 3, to = 0, before = true}},
			prepends = {{key = "head", val = edit.val_int(0)}},
			appends  = {{key = "tail", val = edit.val_int(9)}},
			anchored = {
				{anchor_slot = 2, is_after = false, key = "pre_c", val = edit.val_int(20)},
				{anchor_slot = 2, is_after = true, key = "post_c", val = edit.val_int(30)},
			},
		}
		want_keys := []string{"head", "d", "a", "pre_c", "c", "post_c", "tail"}

		for target in ([]edit.Handle{live_h, rep_h}) {
			handles, perr := edit.apply_container_plan(&ov, target, plan, alloc)
			testing.expect(t, perr == nil)
			defer delete(handles, alloc)
			testing.expect_value(t, len(handles), 4)

			eff, owned, eerr := edit.effective_members(&ov, target, alloc)
			testing.expect(t, eerr == nil)
			defer edit.destroy_effective_members(eff, owned, alloc)
			testing.expect_value(t, len(eff), len(want_keys))
			for wk, idx in want_keys {
				testing.expect_value(t, eff[idx].key, wk)
			}

			// Swap first two effective members via `reorder_effective_slots`.
			testing.expect(t, edit.reorder_effective_slots(&ov, target, []u32{1, 0, 2, 3, 4, 5, 6}, alloc) == nil)
			eff2, owned2, eerr2 := edit.effective_members(&ov, target, alloc)
			testing.expect(t, eerr2 == nil)
			defer edit.destroy_effective_members(eff2, owned2, alloc)
			testing.expect_value(t, eff2[0].key, "d")
			testing.expect_value(t, eff2[1].key, "head")
		}
	}

	// 3. G130-F02: `base_child_count` walks arrays > 8191 with no `counts` entries (`tape.child_count == -1`).
	{
		b: Doc_Builder
		db_init(&b, &MOCK_JSON_FMT, alloc)
		defer db_destroy(&b)
		arr_at := db_open(&b, .Array)
		for _ in 0 ..< 8200 {
			db_scalar(&b, .Number, "1")
		}
		db_close(&b, arr_at, 8200)
		wdoc := db_doc(&b)
		wdoc.counts = nil
		ov: edit.Overlay
		testing.expect(t, edit.init(&ov, &wdoc, alloc) == nil)
		defer edit.destroy(&ov)
		rh, _ := edit.ensure_root(&ov)
		ins_h, ierr := edit.insert_element(&ov, rh, -1, edit.val_int(99))
		testing.expect(t, ierr == nil)
		perm := make([]u32, 8201, alloc)
		defer delete(perm, alloc)
		perm[0] = 8200
		for i in 1 ..< 8201 { perm[i] = u32(i - 1) }
		testing.expect(t, edit.reorder_effective_slots(&ov, rh, perm, alloc) == nil)
		first_h, _, fok := edit.lookup_element(&ov, rh, 0)
		testing.expect(t, fok && first_h == ins_h)
	}
}

@(test)
test_resolve_path_and_format_error :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	doc: tape.Document
	ov: edit.Overlay
	_ = open_mock_overlay(t, &doc, &ov, `{"a":{"b":[10,20]},"n":null,"num":5}`, alloc)
	defer tape.destroy_document(&doc)
	defer edit.destroy(&ov)

	// 1. Live-base `resolve_path` never triggers `ensure_parents` and links parents cleanly.
	h, err := edit.resolve_path(&ov, edit.NO_HANDLE, {tape.Name("a"), tape.Name("b"), tape.Index(1)})
	testing.expect(t, err == nil && h != edit.NO_HANDLE)
	testing.expect(t, ov.parents == nil && !ov.unlinked_parents)
	testing.expect(t, edit.set(&ov, h, edit.val_int(22)) == nil)
	testing.expect(t, ov.parents == nil)

	// Starting from a non-root handle resolves relative steps.
	ah, aerr := edit.resolve_path(&ov, edit.NO_HANDLE, {tape.Name("a")})
	testing.expect(t, aerr == nil && ah != edit.NO_HANDLE)
	b0, b0err := edit.resolve_path(&ov, ah, {tape.Name("b"), tape.Index(0)})
	testing.expect(t, b0err == nil && b0 != edit.NO_HANDLE)

	// Missing member with `create = false` returns `NO_HANDLE, nil`.
	miss, merr := edit.resolve_path(&ov, edit.NO_HANDLE, {tape.Name("a"), tape.Name("nope")}, create = false)
	testing.expect(t, merr == nil && miss == edit.NO_HANDLE)

	// Wrong container kind refused with `.Wrong_Container`.
	_, wc_err := edit.resolve_path(&ov, edit.NO_HANDLE, {tape.Name("num"), tape.Name("x")}, create = true, promote_null = true)
	wc_ref, is_wc := wc_err.(edit.Refusal)
	testing.expect(t, is_wc && wc_ref.kind == .Wrong_Container)

	// Null promotion: refused when `promote_null = false`, promoted to object when `promote_null = true`.
	_, no_prom := edit.resolve_path(&ov, edit.NO_HANDLE, {tape.Name("n"), tape.Name("k")}, create = true, promote_null = false)
	testing.expect(t, no_prom != nil)
	nh, nerr := edit.resolve_path(&ov, edit.NO_HANDLE, {tape.Name("n"), tape.Name("k")}, create = true, promote_null = true)
	testing.expect(t, nerr == nil && nh != edit.NO_HANDLE)
	testing.expect(t, edit.set(&ov, nh, edit.val_int(7)) == nil)
	found_h, _, found_ok := edit.lookup_member(&ov, ov.root, "n")
	testing.expect(t, found_ok && edit.node_kind(&ov, found_h) == .Object)

	// 2. `format_error` hints across refusal groups and other error arms.
	expect_fmt :: proc(t: ^testing.T, e: edit.Error, want: string, alloc: runtime.Allocator) {
		got := edit.format_error(e, alloc)
		defer delete(got, alloc)
		testing.expect_value(t, got, want)
	}
	expect_fmt(t, edit.refuse(.Layout_Reflow_Needed, "multiline flow"), "multiline flow (re-run with --reflow)", alloc)
	expect_fmt(t, edit.refuse(.Anchor_Edit_Requires_Reflow, "editing an anchored node"), "editing an anchored node (re-run with --reflow to unshare, or --edit-anchors to update aliases too)", alloc)
	expect_fmt(t, edit.refuse(.Alias_Edit_Requires_Reflow, "alias path"), "alias path (re-run with --reflow; unshares this path only)", alloc)
	expect_fmt(t, edit.refuse(.Formula_Cell, "cell has formula"), "cell has formula (re-run with --overwrite-formulas)", alloc)
	expect_fmt(t, edit.refuse(.Bad_Path, ""), "edit refused", alloc)
	expect_fmt(t, tape.Exceeded{kind = .Depth}, "budget exceeded: Exceeds the depth limit (--max-depth)", alloc)
	expect_fmt(t, tape.Bad_Option{option = "x"}, "invalid edit target or syntax", alloc)
	expect_fmt(t, runtime.Allocator_Error.Out_Of_Memory, "out of memory", alloc)
	expect_fmt(t, nil, "edit failed", alloc)
}

@(test)
test_apply_container_plan_positional_without_moves :: proc(t: ^testing.T) {
	util.deadline(t)
	alloc := context.allocator

	doc: tape.Document
	ov: edit.Overlay
	rh := open_mock_overlay(t, &doc, &ov, `{"obj":{"a":1,"b":2,"c":3},"arr":[10,20,30]}`, alloc)
	defer tape.destroy_document(&doc)
	defer edit.destroy(&ov)

	// Object plan with deletes, prepends, appends, and anchored before/after inserts (no moves)
	// must keep `delta.order` empty while preserving exact member order and returned handle order.
	obj_h, _ := edit.resolve_path(&ov, rh, {tape.Name("obj")})
	obj_plan := edit.Container_Plan{
		deletes  = {1}, // delete "b"
		prepends = {{key = "pre", val = edit.val_int(0)}},
		appends  = {{key = "app", val = edit.val_int(9)}},
		anchored = {
			{anchor_slot = 2, is_after = false, key = "pre_c", val = edit.val_int(25)},
			{anchor_slot = 0, is_after = true, key = "post_a", val = edit.val_int(15)},
		},
	}
	obj_handles, oerr := edit.apply_container_plan(&ov, obj_h, obj_plan, alloc)
	testing.expect_value(t, oerr, nil)
	defer delete(obj_handles, alloc)
	testing.expect_value(t, len(obj_handles), 4)
	if len(obj_handles) == 4 {
		// Returned handles must stay in [prepends..., appends..., anchored...] order.
		n0, _ := edit.get_node(&ov, obj_handles[0])
		n1, _ := edit.get_node(&ov, obj_handles[1])
		n2, _ := edit.get_node(&ov, obj_handles[2])
		n3, _ := edit.get_node(&ov, obj_handles[3])
		testing.expect_value(t, n0.val.i, i64(0))
		testing.expect_value(t, n1.val.i, i64(9))
		testing.expect_value(t, n2.val.i, i64(25))
		testing.expect_value(t, n3.val.i, i64(15))
	}
	obj_n, _ := edit.get_node(&ov, obj_h)
	testing.expect(t, obj_n.delta != nil && len(obj_n.delta.order) == 0)

	eff_m, owned_m, merr := edit.effective_members(&ov, obj_h, alloc)
	testing.expect_value(t, merr, nil)
	defer edit.destroy_effective_members(eff_m, owned_m, alloc)
	want_keys := []string{"pre", "a", "post_a", "pre_c", "c", "app"}
	testing.expect_value(t, len(eff_m), len(want_keys))
	for wk, i in want_keys {
		testing.expect_value(t, eff_m[i].key, wk)
	}

	// Array plan with anchored insert after slot 0 keeps `delta.order` empty.
	arr_h, _ := edit.resolve_path(&ov, rh, {tape.Name("arr")})
	arr_handles, aerr := edit.apply_container_plan(&ov, arr_h, {anchored = {{anchor_slot = 0, is_after = true, val = edit.val_int(15)}}}, alloc)
	testing.expect_value(t, aerr, nil)
	defer delete(arr_handles, alloc)
	arr_n, _ := edit.get_node(&ov, arr_h)
	testing.expect(t, arr_n.delta != nil && len(arr_n.delta.order) == 0)
	eff_e, eerr := edit.effective_elements(&ov, arr_h, alloc)
	testing.expect_value(t, eerr, nil)
	defer delete(eff_e, alloc)
	testing.expect_value(t, len(eff_e), 4)
	testing.expect(t, eff_e[0].base_idx == 0 && eff_e[1].is_inserted && eff_e[2].base_idx == 1 && eff_e[3].base_idx == 2)

	// Duplicate-key single-sibling deletion (E1), G130-F03 (rename + delete slot + set), and C2 (delete slot + del_member + set).
	dup_fmt := MOCK_JSON_FMT
	dup_fmt.dups = .Group
	ddoc: tape.Document
	dov: edit.Overlay
	drh := open_mock_overlay(t, &ddoc, &dov, `{"book": 1, "book": 2, "book": 3}`, alloc, &dup_fmt)
	defer tape.destroy_document(&ddoc)
	defer edit.destroy(&dov)
	dh, derr := edit.apply_container_plan(&dov, drh, {deletes = {1}}, alloc)
	testing.expect(t, derr == nil)
	delete(dh, alloc)
	deff, down, dmerr := edit.effective_members(&dov, drh, alloc)
	testing.expect(t, dmerr == nil && len(deff) == 2 && deff[0].base_idx == 0 && deff[1].base_idx == 2)
	_, dcb, dfound := edit.lookup_member(&dov, drh, "book")
	testing.expect(t, dfound && dcb == deff[1].base_val)
	edit.destroy_effective_members(deff, down, alloc)
	// G130-F03: rename `base_idx=2` to "tome", delete slot 1 (`base_idx=2`), then set "tome" to 99.
	testing.expect(t, edit.rename_member(&dov, drh, "book", "tome") == nil)
	dh2, derr2 := edit.apply_container_plan(&dov, drh, {deletes = {1}}, alloc)
	testing.expect(t, derr2 == nil)
	delete(dh2, alloc)
	_, terr := edit.set_member(&dov, drh, "tome", edit.val_int(99))
	testing.expect(t, terr == nil)
	th, _, tfound := edit.lookup_member(&dov, drh, "tome")
	tn, tok := edit.get_node(&dov, th)
	testing.expect(t, tfound && tok && tn.val.i == 99)
	// C2: delete remaining "book" (`base_idx=0`) via both slot delete and `del_member`, then restore.
	dh3, derr3 := edit.apply_container_plan(&dov, drh, {deletes = {0}}, alloc)
	testing.expect(t, derr3 == nil)
	delete(dh3, alloc)
	testing.expect(t, edit.del_member(&dov, drh, "book") == nil)
	_, rerr := edit.set_member(&dov, drh, "book", edit.val_int(7))
	testing.expect(t, rerr == nil)
	_, _, rfound := edit.lookup_member(&dov, drh, "book")
	testing.expect(t, rfound)
}

@(test)
trailing_comma_skips_lua_block_comment :: proc(t: ^testing.T) {
	util.deadline(t)
	src := "{\n  a = 1,\n  --[[cmt]]\n}"
	fmt_stub := MOCK_JSON_FMT
	fmt_stub.close_end = proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) {
		return u64(len(doc.src)), at == 0
	}
	nodes := [?]tape.Node{
		{lo = 0, n = 2, kind = .Object, role = .Value, spelling = 1},
		{lo = 4, n = 1, kind = .String, role = .Key},
		{lo = 8, n = 1, kind = .Number, role = .Value},
	}
	doc := tape.Document{
		src    = transmute([]u8)src,
		format = &fmt_stub,
		nodes  = nodes[:],
	}
	spec := edit.Style_Spec{syntax = {.Dash_Comments}}
	has_comma, valid := edit.container_has_trailing_comma(&doc, spec, 0)
	testing.expect(t, valid && has_comma)
}
