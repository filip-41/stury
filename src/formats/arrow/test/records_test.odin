// Arrow IPC records scanning, range filtering, flat chunk views, and budget edges.
package arrow_tests

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:formats/arrow"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
arrow_records_scan_fast_flat_and_utf8 :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Multi-batch flat table: verify records_scan fast flat path parity (missing cols, reordering, batch crossing, demand switch).
	src_json := `[
		{"a": 1, "b": "x", "c": true},
		{"a": 2, "b": "yy", "c": false},
		{"a": 3, "b": null, "c": true},
		{"a": 4, "b": "zzzz", "c": null},
		{"a": 5, "b": "ok", "c": false}
	]`
	jdoc, jerr := json.build(transmute([]u8)src_json)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	ipc, _, werr := arrow.write(&jdoc, .File, {}, {batch_rows = 2})
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	// Demand requesting reordered cols + missing col ("c", "missing_col", "a").
	dem, derr := tape.demand_of({{tape.Name("c")}, {tape.Name("missing_col")}, {tape.Name("a")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)

	// Stream rows across batch boundaries (batch_rows=2, read 3 then 2 with a different demand).
	rec := arrow.records_open(ipc, .Elements, .File)
	defer tape.destroy_records(&rec)

	out_meta: [3]tape.Record
	out_docs: [3]tape.Document
	n1 := arrow.records_scan(&rec, &dem, out_meta[:], out_docs[:])
	testing.expect_value(t, rec.err, nil)
	testing.expect_value(t, n1, 3)

	for i in 0 ..< 3 {
		d := &out_docs[i]
		r := tape.Reader{doc = d}
		an, ap := tape.member(r, tape.ROOT, "a")
		testing.expect_value(t, ap, tape.Presence.Found)
		anum, aok := tape.node_number(d, an)
		testing.expect(t, aok && i64(anum.bits) == i64(i + 1))

		_, mp := tape.member(r, tape.ROOT, "missing_col")
		testing.expect_value(t, mp, tape.Presence.Missing)

		// Unrequested column "b" must report Not_Loaded (partial object).
		_, bp := tape.member(r, tape.ROOT, "b")
		testing.expect_value(t, bp, tape.Presence.Not_Loaded)

		// Verify demand answers via tape.answer.
		_, p0, ok0 := tape.answer(r, 0, 0)
		_, p1, ok1 := tape.answer(r, 1, 0)
		_, p2, ok2 := tape.answer(r, 2, 0)
		testing.expect(t, ok0 && ok1 && ok2)
		testing.expect_value(t, p0, tape.Presence.Found)
		testing.expect_value(t, p1, tape.Presence.Missing)
		testing.expect_value(t, p2, tape.Presence.Found)
	}

	// Switch demand mid-batch to request previously-pruned column "b".
	dem_b, dberr := tape.demand_of({{tape.Name("b")}})
	testing.expect_value(t, dberr, nil)
	defer tape.destroy(&dem_b)

	n2 := arrow.records_scan(&rec, &dem_b, out_meta[:], out_docs[:])
	testing.expect_value(t, rec.err, nil)
	testing.expect_value(t, n2, 2)
	b_buf: [16]u8
	bn0, bp0 := tape.member(tape.Reader{doc = &out_docs[0]}, tape.ROOT, "b")
	testing.expect_value(t, bp0, tape.Presence.Found)
	bs0, bok0 := tape.node_text(&out_docs[0], bn0, b_buf[:])
	testing.expect(t, bok0 && bs0 == "zzzz")
	bn1, bp1 := tape.member(tape.Reader{doc = &out_docs[1]}, tape.ROOT, "b")
	testing.expect_value(t, bp1, tape.Presence.Found)
	bs1, bok1 := tape.node_text(&out_docs[1], bn1, b_buf[:])
	testing.expect(t, bok1 && bs1 == "ok")

	// 2. Budget.nodes enforcement on fast flat path.
	rec_lim := arrow.records_open(ipc, .Elements, .File, {budget = {nodes = 2}})
	defer tape.destroy_records(&rec_lim)
	n_lim := arrow.records_scan(&rec_lim, &dem, out_meta[:], out_docs[:])
	testing.expect_value(t, n_lim, 0)
	testing.expect_value(t, rec_lim.err, tape.Error(tape.Exceeded{at = 0, kind = .Nodes}))

	// 3. `records_scan` validates UTF-8 per batch (not per row) and rejects invalid UTF-8 cleanly.
	utf_fields := [1]arrow.Field{{name = "s", kind = .Utf8, nullable = false}}
	offs := transmute([12]u8)[3]i32le{0, 2, 4}
	bad_data := [4]u8{'o', 'k', 'x', 0xFF} // row 0 valid, row 1 invalid UTF-8
	fns := [1]Test_Field_Node{{length = 2}}
	bufs := [3][]u8{nil, offs[:], bad_data[:]}
	bad_stream := build_custom_ipc_stream(utf_fields[:], []i64{2}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
	defer delete(bad_stream)

	dem_s, dserr := tape.demand_of({{tape.Name("s")}})
	testing.expect_value(t, dserr, nil)
	defer tape.destroy(&dem_s)

	rec_f := arrow.records_open(bad_stream, .Elements, .Stream)
	defer tape.destroy_records(&rec_f)
	f_out: [2]tape.Record
	f_docs: [2]tape.Document
	fn_res := arrow.records_scan(&rec_f, &dem_s, f_out[:], f_docs[:])
	testing.expect_value(t, fn_res, 0)
	ff, fok := rec_f.err.(tape.Fault)
	testing.expect(t, fok && ff.kind == .Bad_Char && ff.detail == 13 && ff.at > 0 && ff.at < u64(len(bad_stream)))

	// 4. `records_scan` with `tolerate = {.Invalid_Utf8}` marks `.Tolerated` only on the row with invalid UTF-8.
	rec_tol := arrow.records_open(bad_stream, .Elements, .Stream, {tolerate = {.Invalid_Utf8}})
	defer tape.destroy_records(&rec_tol)
	tol_n := arrow.records_scan(&rec_tol, &dem_s, out_meta[:2], out_docs[:2])
	testing.expect_value(t, rec_tol.err, nil)
	testing.expect_value(t, tol_n, 2)
	testing.expect(t, .Tolerated not_in out_docs[0].flags)
	testing.expect(t, .Tolerated in out_docs[1].flags)
}

// Verifies `count_rows`, `batch_count`, `records_open_range` (with `Col_Filter` and type-mismatch safety),
// and `agg_scan_batches` over multi-batch Arrow IPC files.
@(test)
arrow_range_filter_count_and_flat_chunk :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	for i in 0 ..< 60 {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, `{{"id":%d,"tag":"t%02d"}}`, i, i)
	}
	strings.write_byte(&sb, ']')
	jdoc, jerr := json.build(transmute([]u8)strings.to_string(sb))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	ipc, _, werr := arrow.write(&jdoc, .File, {}, {batch_rows = 20})
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	cnt, cerr := arrow.count_rows(ipc, .File)
	testing.expect_value(t, cerr, nil)
	testing.expect_value(t, cnt, u64(60))

	nb, berr := arrow.batch_count(ipc, .File)
	testing.expect_value(t, berr, nil)
	testing.expect_value(t, nb, 3)

	preds := [1]tape.Col_Pred{{column = "id", op = .Ge, value = i64(45)}}
	flt := tape.Col_Filter{preds = preds[:], filter_rows = true}
	dem, derr := tape.demand_of({{tape.Name("id")}, {tape.Name("tag")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)

	count_range_rows :: proc(src: []u8, b_lo, b_hi: int, flt: ^tape.Col_Filter, dem: ^tape.Demand) -> (int, tape.Error) {
		r := arrow.records_open_range(src, b_lo, b_hi, flt, .Elements, .File)
		defer tape.destroy_records(&r)
		out: [32]tape.Record; docs: [32]tape.Document
		got := 0
		for {
			n := arrow.records_scan(&r, dem, out[:], docs[:])
			if n == 0 { break }
			got += n
		}
		return got, r.err
	}
	got, gerr := count_range_rows(ipc, 1, 3, &flt, &dem)
	testing.expect_value(t, gerr, nil)
	testing.expect_value(t, got, 15)

	// Type-mismatched predicate (`tag > 10`) on UTF-8 column must be ignored conservatively.
	mis_preds := [1]tape.Col_Pred{{column = "tag", op = .Gt, value = i64(10)}}
	mis_flt := tape.Col_Filter{preds = mis_preds[:], filter_rows = true}
	got2, gerr2 := count_range_rows(ipc, 0, 3, &mis_flt, &dem)
	testing.expect_value(t, gerr2, nil)
	testing.expect_value(t, got2, 60)

	// Fused batch scan yields 60 rows across 3 batches.
	bcols := [1]tape.Batch_Col{{name = "id"}}
	total_flat := 0
	count_sink :: proc(ctx: rawptr, batch: ^tape.Column_Batch) -> bool {
		(^int)(ctx)^ += batch.nrows
		return true
	}
	handled, aerr := arrow.agg_scan_batches(ipc, 0, 3, nil, .File, {}, bcols[:], count_sink, &total_flat)
	testing.expect(t, handled && aerr == nil)
	testing.expect_value(t, total_flat, 60)

	// `batch_count` and `count_rows` reject `opts.pieces != nil` cleanly.
	pieces: tape.Pieces
	_, bc_perr := arrow.batch_count(ipc, .File, {pieces = &pieces})
	testing.expect_value(t, bc_perr, tape.Error(tape.Bad_Option{"pieces"}))
	_, cr_perr := arrow.count_rows(ipc, .File, {pieces = &pieces})
	testing.expect_value(t, cr_perr, tape.Error(tape.Bad_Option{"pieces"}))

	// G005-F03: Budget.steps persists across batches in records_scan.
	{
		sj, _ := json.build(transmute([]u8)string(`[{"a":1},{"a":2}]`))
		defer tape.destroy(&sj)
		sipc, _, _ := arrow.write(&sj, .File, {}, {batch_rows = 1})
		defer delete(sipc)
		rs := arrow.records_open(sipc, .Elements, .File, {budget = {steps = 1}})
		defer tape.destroy_records(&rs)
		sm: [2]tape.Record; sd: [2]tape.Document
		_ = arrow.records_scan(&rs, nil, sm[:], sd[:])
		sex, is_sex := rs.err.(tape.Exceeded)
		testing.expect(t, is_sex && sex.kind == .Steps)
	}
	// G005-F04: Budget.memory enforced in records_scan.
	{
		rm := arrow.records_open(ipc, .Elements, .File, {budget = {memory = 1024}})
		defer tape.destroy_records(&rm)
		mm: [60]tape.Record; md: [60]tape.Document
		_ = arrow.records_scan(&rm, nil, mm[:], md[:])
		mex, is_mex := rm.err.(tape.Exceeded)
		testing.expect(t, is_mex && mex.kind == .Memory)
	}
	// G023-F02: agg_scan_batches falls back cleanly when node_pool exceeds budget.memory.
	{
		nf := [1]arrow.Field{{name = "id", kind = .Null, nullable = true}}
		nfns := [1]Test_Field_Node{{length = 100, null_count = 100}}
		ns := build_custom_ipc_stream(nf[:], []i64{100}, [][]Test_Field_Node{nfns[:]}, [][][]u8{nil}, .None)
		defer delete(ns)
		ah, ahe := arrow.agg_scan_batches(ns, 0, 1, nil, .Stream, {budget = {memory = 1024}}, bcols[:], count_sink, &total_flat)
		testing.expectf(t, !ah && ahe == nil, "G023-F02 got handled=%v err=%v", ah, ahe)
	}
	// G005-F06: IS NULL / IS NOT NULL on nested List column.
	{
		nj, _ := json.build(transmute([]u8)string(`[{"t":[1]},{"t":null}]`))
		defer tape.destroy(&nj)
		nipc, _, _ := arrow.write(&nj, .File)
		defer delete(nipc)
		p_null := [1]tape.Col_Pred{{column = "t", op = .Is_Null}}
		p_nn   := [1]tape.Col_Pred{{column = "t", op = .Is_Not_Null}}
		f_null := tape.Col_Filter{preds = p_null[:], filter_rows = true}
		f_nn   := tape.Col_Filter{preds = p_nn[:], filter_rows = true}
		n0, e0 := count_range_rows(nipc, 0, -1, &f_null, nil)
		n1, e1 := count_range_rows(nipc, 0, -1, &f_nn, nil)
		testing.expect(t, e0 == nil && n0 == 1 && e1 == nil && n1 == 1)
	}
	// G005-F07: lazy dup check catches duplicate top-level cols in agg_scan_batches.
	{
		df := [2]arrow.Field{{name = "id", kind = .Int, bit_width = 64, is_signed = true}, {name = "id", kind = .Int, bit_width = 64, is_signed = true}}
		v := transmute([8]u8)i64le(1)
		fns := [2]Test_Field_Node{{length = 1}, {length = 1}}
		bufs := [4][]u8{nil, v[:], nil, v[:]}
		ds := build_custom_ipc_stream(df[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
		defer delete(ds)
		dh, dhe := arrow.agg_scan_batches(ds, 0, 1, nil, .Stream, {}, bcols[:], count_sink, &total_flat)
		testing.expect(t, !dh && dhe == nil)
	}
}

@(test)
arrow_scan_and_records_preserve_date_flags :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Build an Arrow IPC File with a Date32 column (`d`) and Int64 column (`id`).
	sch := arrow.Schema{
		fields = []arrow.Field{
			{name = "id", kind = .Int, bit_width = 64, is_signed = true},
			{name = "d",  kind = .Date, date_unit = .Day},
		},
	}
	jdoc, jerr := json.build(transmute([]u8)string(`[{"id":1,"d":"2026-01-15"},{"id":2,"d":"2026-02-20"}]`))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)
	ipc, _, werr := arrow.write(&jdoc, .File, {}, {schema = &sch})
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	// 1. `arrow.scan` (fast flat demand on Date column) sets `.Dates` & `present += {.Tag}`.
	dem_d, derr := tape.demand_of({{tape.All{}, tape.Name("d")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem_d)
	sdoc, serr := arrow.scan(ipc, &dem_d, .File)
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&sdoc)
	testing.expect(t, .Dates in sdoc.flags && .Tag in sdoc.present)

	// 2. `arrow.records_scan` (whole & fast flat row demand) sets `.Dates` & `present += {.Tag}`.
	rec_w := arrow.records_open(ipc, .Elements, .File)
	defer tape.destroy_records(&rec_w)
	out: [4]tape.Record
	docs: [4]tape.Document
	nw := arrow.records_scan(&rec_w, nil, out[:], docs[:])
	testing.expect_value(t, nw, 2)
	testing.expect(t, .Dates in docs[0].flags && .Tag in docs[0].present)

	rdem, rderr := tape.demand_of({{tape.Name("d")}})
	testing.expect_value(t, rderr, nil)
	defer tape.destroy(&rdem)
	rec_p := arrow.records_open(ipc, .Elements, .File)
	defer tape.destroy_records(&rec_p)
	np := arrow.records_scan(&rec_p, &rdem, out[:], docs[:])
	testing.expect_value(t, np, 2)
	testing.expect(t, .Dates in docs[0].flags && .Tag in docs[0].present)
}

@(test)
arrow_records_scan_dict_is_null_pushdown :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Dictionary = [null, "a"]; rows = [idx 0 (valid idx -> null dict entry), idx 1 ("a"), null idx].
	fields := [2]arrow.Field{
		{name = "s", kind = .Utf8, nullable = true, has_dict = true, dict_id = 0, dict_index_bits = 8, dict_signed = true},
		{name = "id", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
	}
	dict_val := [1]u8{0x02} // entry 0 is null, entry 1 is valid ("a")
	dict_offs := [3]i32le{0, 0, 1}
	dict_data := "a"
	dict_nodes := [1]Test_Field_Node{{length = 2, null_count = 1}}
	dict_bufs := [3][]u8{dict_val[:], slice.to_bytes(dict_offs[:]), transmute([]u8)dict_data}

	row_val := [1]u8{0x03} // rows 0 & 1 valid, row 2 null
	row_idx := [3]i8{0, 1, 1}
	ids := [3]i64le{10, 20, 30}
	rec_nodes := [2]Test_Field_Node{{length = 3, null_count = 1}, {length = 3, null_count = 0}}
	rec_bufs := [4][]u8{row_val[:], slice.to_bytes(row_idx[:]), nil, slice.to_bytes(ids[:])}

	ipc := build_custom_dict_ipc(false, fields[:], 0, false, 2, dict_nodes[:], dict_bufs[:], 3, rec_nodes[:], rec_bufs[:])
	defer delete(ipc)

	p_null := [1]tape.Col_Pred{{column = "s", op = .Is_Null}}
	p_nn   := [1]tape.Col_Pred{{column = "s", op = .Is_Not_Null}}
	f_null := tape.Col_Filter{preds = p_null[:], filter_rows = true}
	f_nn   := tape.Col_Filter{preds = p_nn[:], filter_rows = true}

	dem, derr := tape.demand_of({{tape.Name("id")}, {tape.Name("s")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)

	// Check both general path (`demand == nil`) and fast flat path (`demand != nil`).
	for use_dem in ([2]bool{false, true}) {
		dptr := &dem if use_dem else nil
		r_null := arrow.records_open_range(ipc, 0, -1, &f_null, .Elements, .Stream)
		defer tape.destroy_records(&r_null)
		out: [4]tape.Record
		docs: [4]tape.Document
		n_null := arrow.records_scan(&r_null, dptr, out[:], docs[:])
		testing.expect_value(t, r_null.err, nil)
		testing.expectf(t, n_null == 2, "IS NULL use_dem=%v got %d want 2", use_dem, n_null)

		r_nn := arrow.records_open_range(ipc, 0, -1, &f_nn, .Elements, .Stream)
		defer tape.destroy_records(&r_nn)
		n_nn := arrow.records_scan(&r_nn, dptr, out[:], docs[:])
		testing.expect_value(t, r_nn.err, nil)
		testing.expectf(t, n_nn == 1, "IS NOT NULL use_dem=%v got %d want 1", use_dem, n_nn)
		if n_nn == 1 {
			idn, _ := tape.member(tape.Reader{doc = &docs[0]}, tape.ROOT, "id")
			num, ok := tape.node_number(&docs[0], idn)
			testing.expect(t, ok && i64(num.bits) == 20)
		}
	}
}
