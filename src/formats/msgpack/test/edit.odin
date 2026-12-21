package msgpack_tests

import "base:runtime"
import "core:bytes"
import "core:testing"
import "stury:formats/json"
import "stury:formats/msgpack"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

// Byte-preserving MessagePack overlay editing tests: verbatim copy, `.Msgpack -> .Compact` upgrades
// (including int/bin map keys), `.Tag_Number`/`.Tag` ext/-1/datetime overrides, structural deltas, `.Base_Ref`, `.Bytes`,
// `.Raw`, reorder validation, incremental `commit_document`, depth limits, and OOM sweep.

@(private = "file")
mp_ops :: proc(build_spec := msgpack.Spec.Msgpack, commit_spec := msgpack.Spec.Msgpack) -> testkit.Edit_Ops {
	return {
		ctx = rawptr(uintptr(u8(build_spec)) | (uintptr(u8(commit_spec)) << 8)),
		build = proc(ctx: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return msgpack.build(src, msgpack.Spec(uintptr(ctx) & 0xff), {}, a)
		},
		commit = proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
			return msgpack.commit(ov, msgpack.Spec((uintptr(ctx) >> 8) & 0xff), opts, a)
		},
		commit_document = proc(ctx: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
			return msgpack.commit_document(ov, msgpack.Spec((uintptr(ctx) >> 8) & 0xff), opts, a)
		},
	}
}

@(test)
msgpack_edit_preserves_untouched_and_upgrades_compact :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. {"a": 1, "raw": [cc 0x02 (non-compact!), 3]} -> editing "a" preserves "raw" bytes verbatim under `.Msgpack`.
	{
		src := []u8{0x82, 0xa1, 'a', 0x01, 0xa3, 'r', 'a', 'w', 0x92, 0xcc, 0x02, 0x03}
		want := []u8{0x82, 0xa1, 'a', 0x2a, 0xa3, 'r', 'a', 'w', 0x92, 0xcc, 0x02, 0x03}
		spliced, res, ok := testkit.run_edit_doc(t, mp_ops(), src, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, e1 := edit.set_path(ov, {tape.Name("a")}, edit.val_int(42))
			testing.expect(t, e1 == nil)
		})
		if ok {
			defer tape.destroy_document(&spliced)
			defer edit.destroy_commit_result(&res)
			testing.expectf(t, bytes.equal(res.bytes, want), "got %x want %x", res.bytes, want)
			fresh, ferr := msgpack.build(res.bytes, .Msgpack)
			testing.expect_value(t, ferr, nil)
			defer tape.destroy_document(&fresh)
			testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
		}
	}

	// 2. `.Msgpack -> .Compact` upgrade also compacts non-compact integer & binary sibling keys inside an edited map!
	// {0xd0 0x01 (non-compact int 1): 0xcc 0x02, c4 01 'b': 0x01, "x": 0x00}
	{
		ksrc := []u8{0x83, 0xd0, 0x01, 0xcc, 0x02, 0xc4, 0x01, 'b', 0x01, 0xa1, 'x', 0x00}
		kwant := []u8{0x83, 0x01, 0x02, 0xc4, 0x01, 'b', 0x01, 0xa1, 'x', 0x09}
		cspliced, cres, ok := testkit.run_edit_doc(t, mp_ops(.Msgpack, .Compact), ksrc, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, e2 := edit.set_path(ov, {tape.Name("x")}, edit.val_int(9))
			testing.expect(t, e2 == nil)
		})
		if ok {
			defer tape.destroy_document(&cspliced)
			defer edit.destroy_commit_result(&cres)
			testing.expect_value(t, msgpack.validate(cres.bytes, .Compact), nil)
			testing.expectf(t, bytes.equal(cres.bytes, kwant), "got %x want %x", cres.bytes, kwant)
		}
	}
}

@(test)
msgpack_edit_tags_timestamps_deltas_and_refusals :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := []u8{0x82, 0xa1, 'b', 0xc4, 0x02, 0xde, 0xad, 0xa1, 't', 0xd6, 0xff, 0x51, 0x4b, 0x67, 0xb0}
	ops_c := mp_ops(.Compact, .Compact)

	// 1. Tag edits: `.Tag_Number` 42 on `.Bytes`, `"datetime"` on RFC 3339 `.String`, delete `.Tag_Number` on ext, and `.Base_Ref`
	if spliced, res, ok := testkit.run_edit_doc(t, ops_c, src, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		root_h, _ := edit.ensure_root(ov)
		_, b_base, b_ok := edit.lookup_member(ov, root_h, "b")
		testing.expect(t, b_ok)
		b_h, _ := edit.handle_for_base(ov, b_base)
		testing.expect(t, edit.set_tag_number(ov, b_h, 42) == nil)
		_, t_base, _ := edit.lookup_member(ov, root_h, "t")
		t_h, _ := edit.handle_for_base(ov, t_base)
		testing.expect(t, edit.del_fact(ov, t_h, .Tag_Number) == nil)
		dt_h, dt_err := edit.insert_member(ov, root_h, 0, "dt", edit.val_string("2013-03-21T20:04:00Z"))
		testing.expect(t, dt_err == nil && edit.set_fact(ov, dt_h, .Tag, {"datetime"}) == nil)
		_, ref_err := edit.insert_member(ov, root_h, 1, "cp", edit.val_base_ref(b_base))
		testing.expect(t, ref_err == nil)
		_, raw_err := edit.insert_member(ov, root_h, 2, "raw", edit.Edit_Value{kind = .Raw, text = "\x91\x2a"})
		testing.expect(t, raw_err == nil)
	}); ok {
		defer tape.destroy_document(&spliced)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, msgpack.validate(res.bytes, .Compact), nil)
		r := tape.Reader{&spliced, nil}
		b_n, _ := tape.member(r, tape.ROOT, "b")
		testing.expect_value(t, spliced.nodes[b_n].kind, tape.Kind.Bytes)
		testing.expect_value(t, len(spliced.facts), 2) // dt + b
		raw_n, raw_p := tape.member(r, tape.ROOT, "raw")
		testing.expect(t, raw_p == .Found && spliced.nodes[raw_n].kind == .Array)
		t_n, _ := tape.member(r, tape.ROOT, "t")
		ts_s, _ := text_of(&spliced, t_n)
		testing.expect_value(t, ts_s, "2013-03-21T20:04:00Z")
		testing.expect_value(t, tape.date_kind(&spliced, t_n), tape.Date_Kind.None)
	}

	// 2. Group 1 refusals (ext on container, Bad_Order, Bad_Option spec/target) + explicit `budget.depth` + OOM sweep
	testkit.expect_edit_refusal(t, ops_c, src, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect(t, edit.set_tag_number(ov, rh, 1) == nil)
	}, .Format_Impossible, .Fact_No_Place, {reflow = true})
	testkit.expect_edit_refusal(t, ops_c, []u8{0x92, 0x01, 0x02}, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
		rh, _ := edit.ensure_root(ov)
		testing.expect(t, edit.reorder(ov, rh, {0, 0}) == nil)
	}, .Format_Impossible, .Bad_Order)

	doc, err := msgpack.build(src, .Compact)
	testing.expect_value(t, err, nil)
	defer tape.destroy_document(&doc)
	{
		ov2: msgpack.Overlay
		testing.expect_value(t, msgpack.edit_init(&ov2, &doc), nil)
		defer msgpack.edit_destroy(&ov2)
		_, bad_spec := msgpack.commit(&ov2, msgpack.Spec(99), {})
		testing.expect_value(t, bad_spec, edit.Error(tape.Bad_Option{"spec"}))
		_, bad_tgt := msgpack.commit(&ov2, nil, {target = json.as(.Json)})
		testing.expect_value(t, bad_tgt, edit.Error(tape.Bad_Option{"target"}))
		leaf, _ := edit.new_node(&ov2, edit.val_int(1))
		in1, _ := edit.new_node(&ov2, edit.val_array({leaf}))
		in2, _ := edit.new_node(&ov2, edit.val_array({in1}))
		_, _ = edit.set_path(&ov2, {tape.Name("b")}, edit.val_array({in2}))
		_, res4, derr := msgpack.commit_document(&ov2, .Compact, {budget = {depth = 3}})
		edit.destroy_commit_result(&res4)
		ex, is_ex := derr.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Depth, "depth exceed got %v", derr)
	}

	// OOM sweep on `edit` + `commit`
	Sweep :: struct { doc: ^tape.Document }
	run_edit :: proc(data: rawptr, a: runtime.Allocator) {
		ov: msgpack.Overlay
		if msgpack.edit_init(&ov, (^Sweep)(data).doc, a) != nil { return }
		defer msgpack.edit_destroy(&ov)
		raw_bytes := [?]u8{0x01, 0x02}
		_, _ = edit.set_path(&ov, {tape.Name("t")}, edit.val_bytes(raw_bytes[:]))
		_, _ = edit.set_path(&ov, {tape.Name("b")}, edit.val_int(77))
		if cr, cerr := msgpack.commit(&ov, .Compact, {}, a); cerr == nil {
			edit.destroy_commit_result(&cr)
		}
	}
	sw := testkit.sweep_failures(run_edit, &Sweep{&doc})
	testing.expectf(t, sw.bad == 0 && sw.refused >= 1, "edit OOM sweep: %v", sw)
}

@(test)
msgpack_edit_base_ref_structural_shrunk_header_and_foreign_docs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ops_c := mp_ops(.Compact, .Compact)
	ops_m := mp_ops()

	// 1. Structural edits (`insert_member`, `del_member`, `reorder`, `insert_element`) on `.Base_Ref` containers
	//    both newly created (`n.base == NO_NODE`) and replacing an existing node (`n.base != NO_NODE`).
	{
		src := []u8{
			0x83,
			0xa3, 'a', 'r', 'r', 0x93, 0x0a, 0x14, 0x1e,
			0xa3, 'o', 'b', 'j', 0x82, 0xa1, 'k', 0x01, 0xa1, 'm', 0x02,
			0xa1, 's', 0x2a,
		}
		spliced, res, ok := testkit.run_edit_doc(t, ops_c, src, proc(t: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			root_h, _ := edit.ensure_root(ov)
			_, arr_base, _ := edit.lookup_member(ov, root_h, "arr")
			_, obj_base, _ := edit.lookup_member(ov, root_h, "obj")
			cp_arr, aerr := edit.insert_member(ov, root_h, -1, "cp_arr", edit.val_base_ref(arr_base))
			testing.expect_value(t, aerr, nil)
			testing.expect(t, edit.del_element(ov, cp_arr, 1) == nil)
			_, ierr := edit.insert_element(ov, cp_arr, -1, edit.val_int(99))
			testing.expect_value(t, ierr, nil)
			testing.expect(t, edit.reorder(ov, cp_arr, {3, 2, 0}) == nil)
			_, s_base, _ := edit.lookup_member(ov, root_h, "s")
			s_h, _ := edit.handle_for_base(ov, s_base)
			testing.expect(t, edit.set(ov, s_h, edit.val_base_ref(obj_base)) == nil)
			testing.expect(t, edit.del_member(ov, s_h, "k") == nil)
			_, merr := edit.insert_member(ov, s_h, -1, "added", edit.val_int(7))
			testing.expect_value(t, merr, nil)
		})
		if ok {
			defer tape.destroy_document(&spliced)
			defer edit.destroy_commit_result(&res)
			testing.expect_value(t, msgpack.validate(res.bytes, .Compact), nil)
			fresh, ferr := msgpack.build(res.bytes, .Compact)
			defer tape.destroy_document(&fresh)
			testing.expect_value(t, ferr, nil)
			testing.expect_value(t, len(spliced.nodes), len(fresh.nodes))
			testkit.values_agree(t, &fresh, tape.ROOT, &spliced, tape.ROOT, {number_values = true}, "base_ref structural")
			// Check `cp_arr` == [99, 30, 10] and `s` == {"m": 2, "added": 7}.
			cp_n, _ := tape.member({&spliced, nil}, tape.ROOT, "cp_arr")
			c0, _ := tape.element({&spliced, nil}, cp_n, 0)
			c2, _ := tape.element({&spliced, nil}, cp_n, 2)
			n0, _ := tape.node_number(&spliced, c0)
			n2, _ := tape.node_number(&spliced, c2)
			testing.expect(t, n0.bits == 99 && n2.bits == 10)
			s_n, _ := tape.member({&spliced, nil}, tape.ROOT, "s")
			add_n, add_p := tape.member({&spliced, nil}, s_n, "added")
			k_n, k_p := tape.member({&spliced, nil}, s_n, "k")
			testing.expect(t, add_p == .Found && k_p == .Missing && k_n == tape.NO_NODE)
			an, _ := tape.node_number(&spliced, add_n)
			testing.expect_value(t, an.bits, u64(7))
		}
	}

	// 2. Non-compact container header shrinking (`0xdc 0x00 0x02` -> `0x92`) on `.Ancestor` state in `commit_document`,
	//    plus `opts.budget` propagation into `commit` and `commit_document`.
	{
		ksrc := []u8{0xdc, 0x00, 0x02, 0x01, 0x02}
		spliced, res, ok := testkit.run_edit_doc(t, ops_m, ksrc, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, _ = edit.set_path(ov, {tape.Index(1)}, edit.val_int(3))
		})
		if ok {
			defer tape.destroy_document(&spliced)
			defer edit.destroy_commit_result(&res)
			want := []u8{0x92, 0x01, 0x03}
			testing.expectf(t, bytes.equal(res.bytes, want), "shrunk header got %x want %x", res.bytes, want)
			e0, _ := tape.element({&spliced, nil}, tape.ROOT, 0)
			e1, _ := tape.element({&spliced, nil}, tape.ROOT, 1)
			v0, _ := tape.node_number(&spliced, e0)
			v1, _ := tape.node_number(&spliced, e1)
			testing.expect(t, spliced.nodes[e0].lo == 1 && spliced.nodes[e1].lo == 2 && v0.bits == 1 && v1.bits == 3)
		}
		kdoc, kerr := msgpack.build(ksrc, .Msgpack)
		testing.expect_value(t, kerr, nil)
		defer tape.destroy_document(&kdoc)
		kov: msgpack.Overlay
		testing.expect_value(t, msgpack.edit_init(&kov, &kdoc), nil)
		defer msgpack.edit_destroy(&kov)
		_, _ = edit.set_path(&kov, {tape.Index(1)}, edit.val_int(3))
		_, doc_res, bud_doc_err := msgpack.commit_document(&kov, .Msgpack, {budget = {nodes = 2}})
		edit.destroy_commit_result(&doc_res)
		ex_n, is_ex_n := bud_doc_err.(tape.Exceeded)
		testing.expectf(t, is_ex_n && ex_n.kind == .Nodes, "budget.nodes commit_document got %v", bud_doc_err)

		ov_d: msgpack.Overlay
		testing.expect_value(t, msgpack.edit_init(&ov_d, &kdoc), nil)
		defer msgpack.edit_destroy(&ov_d)
		inner, _ := edit.new_node(&ov_d, edit.val_int(9))
		_, _ = edit.set_path(&ov_d, {tape.Index(0)}, edit.val_array({inner}))
		cres_d, bud_commit_err := msgpack.commit(&ov_d, .Msgpack, {budget = {depth = 1}})
		edit.destroy_commit_result(&cres_d)
		ex_d, is_ex_d := bud_commit_err.(tape.Exceeded)
		testing.expectf(t, is_ex_d && ex_d.kind == .Depth, "budget.depth commit got %v", bud_commit_err)
	}

	// 3. Committing edits over foreign JSON & synthetic documents (sibling non-string keys & dropped facts preserved accurately).
	{
		jops := testkit.Edit_Ops{
			build = proc(_: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
				return json.build(src, .Json, {}, a)
			},
			commit_document = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
				return msgpack.commit_document(ov, .Compact, opts, a)
			},
		}
		if jspliced, jres, ok := testkit.run_edit_doc(t, jops, `{"b":[1,2],"a":10}`, proc(_: ^testing.T, ov: ^edit.Overlay, _: ^tape.Document) {
			_, _ = edit.set_path(ov, {tape.Name("b"), tape.Index(1)}, edit.val_int(99))
		}); ok {
			defer tape.destroy_document(&jspliced)
			defer edit.destroy_commit_result(&jres)
			testing.expect_value(t, msgpack.validate(jres.bytes, .Compact), nil)
		}

		// Synthetic foreign map `{1: 100, "tag": <bytes with unknown .Tag_Number 24>, "chunked": <decoded bytes "a|b">, "c": 3}` ->
		// edit `"c" = 7` and apply `.Tag_Number` 9 to `"chunked"` (proving foreign decoded `.Bytes` in `apply_tag_on_base_leaf`).
		fsrc := transmute([]u8)string("1100tag\x09chunkeda|bc3")
		fnodes := [9]tape.Node{
			{lo = 0, n = 9, kind = .Object, role = .Value, spelling = 4},
			{lo = 0, n = 1, kind = .Number, role = .Key}, {lo = 1, n = 3, kind = .Number, role = .Value},
			{lo = 4, n = 3, kind = .String, role = .Key}, {lo = 7, n = 1, kind = .Bytes, role = .Value},
			{lo = 8, n = 7, kind = .String, role = .Key}, {lo = 15, n = 3, kind = .Bytes, role = .Value, spelling = tape.SPELLING_DECODE},
			{lo = 18, n = 1, kind = .String, role = .Key}, {lo = 19, n = 1, kind = .Number, role = .Value},
		}
		ffacts := [2]tape.Fact{{node = 4, value_at = 24, kind = .Tag_Number}, {node = 6, kind = .Comment}}
		fdoc := tape.Document{src = fsrc, nodes = fnodes[:], facts = ffacts[:], present = {.Tag_Number, .Comment}, format = &SYNTH_FORMAT, root_close = u64(len(fsrc))}
		cov: msgpack.Overlay
		testing.expect_value(t, msgpack.edit_init(&cov, &fdoc), nil)
		defer msgpack.edit_destroy(&cov)
		_, _ = edit.set_path(&cov, {tape.Name("c")}, edit.val_int(7))
		ch_h, _ := edit.handle_for_base(&cov, 6)
		testing.expect_value(t, edit.set_tag_number(&cov, ch_h, 9), nil)
		br_h, _ := edit.set_path(&cov, {tape.Name("ref")}, edit.val_base_ref(6))
		testing.expect_value(t, edit.set_tag_number(&cov, br_h, 9), nil)
		cspliced, cres, ccerr := msgpack.commit_document(&cov, .Compact)
		testing.expectf(t, ccerr == nil, "foreign->msgpack edit: %v", ccerr)
		defer tape.destroy_document(&cspliced)
		defer edit.destroy_commit_result(&cres)
		testing.expect_value(t, msgpack.validate(cres.bytes, .Compact), nil)
		testing.expect(t, .Tag_Number in cres.dropped && .Comment in cres.dropped)
		n1, p1 := tape.member({&cspliced, nil}, tape.ROOT, "1")
		nv1, _ := tape.node_number(&cspliced, n1)
		testing.expect(t, p1 == .Found && nv1.bits == 100)
		chn, chp := tape.member({&cspliced, nil}, tape.ROOT, "chunked")
		testing.expect(t, chp == .Found && cspliced.nodes[chn].kind == .Bytes)
		testing.expect_value(t, string(tape.span_bytes(&cspliced, cspliced.nodes[chn].lo, cspliced.nodes[chn].n)), "ab")
	}

	// Regression tests:
	// 1) `.Delete` tag override on a `.Base_Ref` container succeeds (does not fail as "ext tag cannot wrap containers").
	// 2) `.Bytes` edit with numeric tag `-1` and a 12-byte non-compact timestamp payload canonicalizes under `.Compact`.
	if sdoc, res, ok := testkit.run_edit_doc(t, ops_c, testkit.hex("82 a1 61 92 01 02 a1 62 00"), proc(t: ^testing.T, ov: ^edit.Overlay, bdoc: ^tape.Document) {
		a_node, ap := tape.member({bdoc, nil}, tape.ROOT, "a")
		testing.expect_value(t, ap, tape.Presence.Found)
		ch, cerr := edit.set_path(ov, {tape.Name("c")}, edit.val_base_ref(a_node))
		testing.expect(t, cerr == nil && edit.del_fact(ov, ch, .Tag_Number) == nil)
		non_compact_ts := [12]u8{}
		bh, bserr := edit.set_path(ov, {tape.Name("b")}, edit.val_bytes(non_compact_ts[:]))
		testing.expect(t, bserr == nil && edit.set_tag_number(ov, bh, -1) == nil)
	}); ok {
		defer tape.destroy_document(&sdoc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, msgpack.validate(res.bytes, .Compact), nil)
		bn, bp := tape.member({&sdoc, nil}, tape.ROOT, "b")
		btxt, bok := text_of(&sdoc, bn)
		testing.expect(t, bp == .Found && tape.date_kind(&sdoc, bn) == .Datetime && bok && btxt == "1970-01-01T00:00:00Z")
		cn, cp := tape.member({&sdoc, nil}, tape.ROOT, "c")
		testing.expect(t, cp == .Found && sdoc.nodes[cn].kind == .Array)
	}

	// 3) Foreign `.Dates` document with empty `present == {}` preserves `.Datetime` conversion in `edit.commit`.
	{
		dsrc := transmute([]u8)string("2013-03-21T20:04:00Z")
		dnodes := [2]tape.Node{
			{lo = 0, n = 2, kind = .Array, role = .Value, spelling = 1},
			{lo = 0, n = 20, kind = .String, role = .Value, spelling = tape.date_bits(.Datetime)},
		}
		ddoc := tape.Document{src = dsrc, nodes = dnodes[:], flags = {.Dates}, format = &SYNTH_FORMAT, root_close = u64(len(dsrc))}
		ov: msgpack.Overlay
		testing.expect_value(t, msgpack.edit_init(&ov, &ddoc), nil)
		defer msgpack.edit_destroy(&ov)
		root_h, _ := edit.ensure_root(&ov)
		_, aerr := edit.insert_element(&ov, root_h, -1, edit.val_int(7))
		testing.expect_value(t, aerr, nil)
		sdoc, res, rerr := msgpack.commit_document(&ov, .Compact)
		testing.expectf(t, rerr == nil, "foreign dates edit commit: %v", rerr)
		defer tape.destroy_document(&sdoc)
		defer edit.destroy_commit_result(&res)
		testing.expect_value(t, tape.date_kind(&sdoc, 1), tape.Date_Kind.Datetime)
	}

	// B190 C1: deleting `.Tag_Number` on a foreign epoch-tagged `.Number` strips the tag.
	{
		nsrc := transmute([]u8)string("1700000000")
		nnodes := [1]tape.Node{{lo = 0, n = 10, kind = .Number, role = .Value}}
		nfacts := [1]tape.Fact{{node = 0, value_at = 1, kind = .Tag_Number}}
		ndoc := tape.Document{src = nsrc, nodes = nnodes[:], facts = nfacts[:], present = {.Tag_Number}, format = &SYNTH_FORMAT, root_close = 10}
		ov: msgpack.Overlay
		testing.expect_value(t, msgpack.edit_init(&ov, &ndoc), nil)
		defer msgpack.edit_destroy(&ov)
		rh, _ := edit.handle_for_base(&ov, 0)
		testing.expect_value(t, edit.del_fact(&ov, rh, .Tag_Number), nil)
		sdoc, res, rerr := msgpack.commit_document(&ov, .Compact)
		testing.expect_value(t, rerr, nil)
		defer tape.destroy_document(&sdoc)
		defer edit.destroy_commit_result(&res)
		testing.expect(t, sdoc.nodes[0].kind == .Number && tape.date_kind(&sdoc, 0) == .None)
	}
}
