package arrow_tests

import "base:intrinsics"
import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/arrow"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import "stury:lib/schema/rules"
import "stury:testkit"

@(test)
arrow_error_message_formatting :: proc(t: ^testing.T) {
	testkit.deadline(t)
	bad := transmute([]u8)string("not arrow")
	verr := arrow.validate(bad, .File)
	testing.expect(t, verr != nil)
	buf: [256]u8
	msg := arrow.error_message(buf[:], verr, bad)
	testing.expect(t, len(msg) > 0)

	bad_s := transmute([]u8)string("\xff\xff\xff\xff\x00\x00\x00\x00")
	verr_s := arrow.validate(bad_s, .Stream)
	testing.expect(t, verr_s != nil)
	msg_s := arrow.error_message(buf[:], verr_s, bad_s)
	testing.expect(t, len(msg_s) > 0)
}

@(test)
arrow_nil_allocator_oom_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)
	nil_a := runtime.nil_allocator()

	src_json := `[{"id": 1, "name": "alice"}, {"id": 2, "name": "bob"}]`
	jdoc, jerr := json.build(transmute([]u8)src_json)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	ipc, _, werr := arrow.write(&jdoc, .File)
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	// Read / metadata / scan / find paths must return Out_Of_Memory cleanly under nil_allocator.
	testing.expect_value(t, arrow.validate(ipc, .File, {}, nil_a), tape.Error(runtime.Allocator_Error.Out_Of_Memory))
	_, berr := arrow.build(ipc, .File, {}, nil_a)
	testing.expect_value(t, berr, tape.Error(runtime.Allocator_Error.Out_Of_Memory))

	path := [?]tape.Step{tape.Index(0), tape.Name("id")}
	_, ferr := arrow.find(ipc, path[:], .File, {}, {}, nil_a)
	testing.expect_value(t, ferr, tape.Error(runtime.Allocator_Error.Out_Of_Memory))

	dem, derr := tape.demand_of({{tape.Index(0), tape.Name("id")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)
	_, serr := arrow.scan(ipc, &dem, .File, {}, {}, nil_a)
	testing.expect_value(t, serr, tape.Error(runtime.Allocator_Error.Out_Of_Memory))

	// Write / marshal / rules paths must return Out_Of_Memory cleanly under nil_allocator.
	_, _, wwerr := arrow.write(&jdoc, .File, {}, {}, nil_a)
	testing.expect_value(t, wwerr, arrow.Write_Error(runtime.Allocator_Error.Out_Of_Memory))

	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 64, context.allocator)
	defer bytes.buffer_destroy(&buf)
	_, wterr := arrow.write_to(bytes.buffer_to_stream(&buf), &jdoc, .File, {}, {}, nil_a)
	testing.expect_value(t, wterr, arrow.Write_Error(runtime.Allocator_Error.Out_Of_Memory))

	Row :: struct { id: i64 `arrow:"id"` }
	rows := [1]Row{{id = 7}}
	s := rows[:]
	_, merr := arrow.marshal(&s, .File, {}, nil, nil_a)
	testing.expect_value(t, merr, arrow.Write_Error(runtime.Allocator_Error.Out_Of_Memory))

	_, sderr := arrow.schema_description(ipc, .File, true, nil_a)
	testing.expect_value(t, sderr, tape.Error(runtime.Allocator_Error.Out_Of_Memory))

	sch := arrow.Schema{
		fields = []arrow.Field{{name = "id", kind = .Int, bit_width = 64, is_signed = true}},
	}
	_, trerr := arrow.to_rules_description(&sch, true, nil_a)
	testing.expect_value(t, trerr, runtime.Allocator_Error.Out_Of_Memory)

	desc, ok_sd := arrow.schema_description(ipc, .File)
	testing.expect_value(t, ok_sd, nil)
	defer rules.description_destroy(&desc)
	_, frerr := arrow.from_rules_description(&desc, nil_a)
	testing.expect_value(t, frerr, arrow.Schema_Map_Error(runtime.Allocator_Error.Out_Of_Memory))
}

@(test)
arrow_flatbuf_corrupt_vtable_slot_rejected :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Craft a minimal Flatbuffer root table whose vtable slot 0 has offset 2 (< 4, overlapping soffset32).
	fb := [20]u8{}
	intrinsics.unaligned_store((^u32le)(&fb[0]), u32le(12))
	intrinsics.unaligned_store((^u16le)(&fb[4]), u16le(8))  // vtable_len
	intrinsics.unaligned_store((^u16le)(&fb[6]), u16le(8))  // object_len
	intrinsics.unaligned_store((^u16le)(&fb[8]), u16le(2))  // slot 0 = 2 (< 4: corrupt!)
	intrinsics.unaligned_store((^u16le)(&fb[10]), u16le(0)) // slot 1 = absent
	intrinsics.unaligned_store((^i32le)(&fb[12]), i32le(8)) // soffset -> byte 4

	msg := make([dynamic]u8)
	defer delete(msg)
	hdr := [8]u8{}
	intrinsics.unaligned_store((^u32le)(&hdr[0]), u32le(0xFFFFFFFF))
	intrinsics.unaligned_store((^i32le)(&hdr[4]), i32le(24))
	append(&msg, ..hdr[:])
	append(&msg, ..fb[:])
	pad := [4]u8{}
	append(&msg, ..pad[:])
	eos := [8]u8{0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0}
	append(&msg, ..eos[:])

	verr := arrow.validate(msg[:], .Stream)
	testing.expect(t, verr != nil)
	_, berr := arrow.build(msg[:], .Stream)
	testing.expect(t, berr != nil)
	testing.expect_value(t, berr, verr)
}

@(test)
arrow_write_options_nullable_and_number_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Unsupported write options are rejected with Bad_Option.
	jdoc, jerr := json.build(transmute([]u8)string(`[{"a": 1}]`))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	_, _, e_indent := arrow.write(&jdoc, .File, {indent = 2})
	_, is_bo_indent := e_indent.(tape.Bad_Option)
	testing.expect(t, is_bo_indent)
	_, _, e_ascii := arrow.write(&jdoc, .File, {ascii = true})
	_, is_bo_ascii := e_ascii.(tape.Bad_Option)
	testing.expect(t, is_bo_ascii)
	_, _, e_frame := arrow.write(&jdoc, .Stream, {framing = .Lines})
	_, is_bo_frame := e_frame.(tape.Bad_Option)
	testing.expect(t, is_bo_frame)

	Row :: struct { a: i64 `arrow:"a"` }
	rows := [1]Row{{a = 1}}
	rs := rows[:]
	_, m_indent := arrow.marshal(&rs, .File, {indent = 2})
	_, is_bo_m := m_indent.(tape.Bad_Option)
	testing.expect(t, is_bo_m)

	// 2. Explicit non-nullable schema refuses missing fields across generic JSON, uniform CSV, and nested Structs.
	req_fields := [2]arrow.Field{
		{name = "a", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
		{name = "b", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
	}
	req_schema := arrow.Schema{fields = req_fields[:]}
	_, _, e_miss_json := arrow.write(&jdoc, .File, {}, {schema = &req_schema})
	_, is_ref_json := e_miss_json.(ops_write.Refused)
	testing.expect(t, is_ref_json)

	csv_doc, cerr := dsv.build(transmute([]u8)string("a\n1\n2\n"), .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&csv_doc)
	_, _, e_miss_csv := arrow.write(&csv_doc, .File, {}, {schema = &req_schema})
	_, is_ref_csv := e_miss_csv.(ops_write.Refused)
	testing.expect(t, is_ref_csv)

	// Missing nested Struct field when nullable = false must also be refused.
	nested_doc, nerr := json.build(transmute([]u8)string(`[{"s": {"x": 1}}]`))
	testing.expect_value(t, nerr, nil)
	defer tape.destroy(&nested_doc)
	st_children := [2]arrow.Field{
		{name = "x", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
		{name = "y", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
	}
	st_fields := [1]arrow.Field{{name = "s", kind = .Struct, nullable = false, children = st_children[:]}}
	st_schema := arrow.Schema{fields = st_fields[:], has_nested = true}
	_, _, e_miss_struct := arrow.write(&nested_doc, .File, {}, {schema = &st_schema})
	_, is_ref_struct := e_miss_struct.(ops_write.Refused)
	testing.expect(t, is_ref_struct)

	// 3. Bit-exact parity for fast-path i64 / f64 edge numbers (CSV uniform tabular + JSON).
	csv_pure := "id,val\n0,-0.0\n-0,0.0\n-9223372036854775808,-67.54717\n9223372036854775807,0.00000000000001\n123456789012345678,1e300\n-123456789012345678,1e-300\n"
	pdoc, perr := dsv.build(transmute([]u8)csv_pure, .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect_value(t, perr, nil)
	defer tape.destroy(&pdoc)

	for spec in ([2]arrow.Spec{.File, .Stream}) {
		ipc, _, werr := arrow.write(&pdoc, spec, {}, {batch_rows = 2})
		testing.expect_value(t, werr, nil)
		defer delete(ipc)
		testing.expect_value(t, arrow.validate(ipc, spec), nil)

		adoc, berr := arrow.build(ipc, spec)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&adoc)

		r := tape.Reader{doc = &adoc}
		expected_ids := [6]i64{0, 0, min(i64), max(i64), 123456789012345678, -123456789012345678}
		expected_vals := [6]u64{
			u64(1) << 63, // -0.0
			0,            // +0.0
			transmute(u64)f64(-67.54717),
			transmute(u64)f64(0.00000000000001),
			transmute(u64)f64(1e300),
			transmute(u64)f64(1e-300),
		}
		for i in 0 ..< 6 {
			row, rp := tape.element(r, tape.ROOT, i)
			testing.expect_value(t, rp, tape.Presence.Found)
			id_n, idp := tape.member(r, row, "id")
			val_n, valp := tape.member(r, row, "val")
			testing.expect_value(t, idp, tape.Presence.Found)
			testing.expect_value(t, valp, tape.Presence.Found)
			id_num, ok1 := tape.node_number(&adoc, id_n)
			val_num, ok2 := tape.node_number(&adoc, val_n)
			testing.expect(t, ok1 && ok2)
			testing.expect_value(t, id_num.kind, spell.Number_Kind.Int)
			testing.expect_value(t, i64(id_num.bits), expected_ids[i])
			testing.expect_value(t, val_num.kind, spell.Number_Kind.Float)
			testing.expect_value(t, val_num.bits, expected_vals[i])
		}
	}

	// Wide float (1e400) must still be refused cleanly during inference.
	wdoc, wjerr := json.build(transmute([]u8)string(`[{"x": 1.5}, {"x": 1e400}]`))
	testing.expect_value(t, wjerr, nil)
	defer tape.destroy(&wdoc)
	_, _, w_wide_err := arrow.write(&wdoc, .File)
	_, is_wide_ref := w_wide_err.(ops_write.Refused)
	testing.expect(t, is_wide_ref)
}

@(test)
arrow_records_scan_fast_flat_and_find_regressions :: proc(t: ^testing.T) {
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

	// Switch demand mid-batch to request previously-pruned column "b"!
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

	// 3. `records_find` validates UTF-8 per batch (not per row) and rejects invalid UTF-8 cleanly.
	utf_fields := [1]arrow.Field{{name = "s", kind = .Utf8, nullable = false}}
	offs := transmute([12]u8)[3]i32le{0, 2, 4}
	bad_data := [4]u8{'o', 'k', 'x', 0xFF} // row 0 valid, row 1 invalid UTF-8
	fns := [1]Test_Field_Node{{length = 2}}
	bufs := [3][]u8{nil, offs[:], bad_data[:]}
	bad_stream := build_custom_ipc_stream(utf_fields[:], []i64{2}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
	defer delete(bad_stream)

	rec_f := arrow.records_open(bad_stream, .Elements, .Stream)
	defer tape.destroy_records(&rec_f)
	f_out: [2]tape.Record
	f_ans: [2]tape.Span_Answer
	fp := [1]tape.Step{tape.Name("s")}
	fn_res := arrow.records_find(&rec_f, fp[:], f_out[:], f_ans[:])
	testing.expect_value(t, fn_res, 0)
	ff, fok := rec_f.err.(tape.Fault)
	testing.expect(t, fok && ff.kind == .Bad_Char && ff.detail == 13 && ff.at > 0 && ff.at < u64(len(bad_stream)))

	// 4. `records_scan` with `tolerate = {.Invalid_Utf8}` marks `.Tolerated` only on the row with invalid UTF-8!
	dem_s, dserr := tape.demand_of({{tape.Name("s")}})
	testing.expect_value(t, dserr, nil)
	defer tape.destroy(&dem_s)

	rec_tol := arrow.records_open(bad_stream, .Elements, .Stream, {tolerate = {.Invalid_Utf8}})
	defer tape.destroy_records(&rec_tol)
	tol_n := arrow.records_scan(&rec_tol, &dem_s, out_meta[:2], out_docs[:2])
	testing.expect_value(t, rec_tol.err, nil)
	testing.expect_value(t, tol_n, 2)
	testing.expect(t, .Tolerated not_in out_docs[0].flags)
	testing.expect(t, .Tolerated in out_docs[1].flags)
}

@(test)
arrow_find_null_map_key_and_budget_memory :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `find` on a Map with a null Utf8 key matches `build` (`""` empty string key).
	entry_fields := [2]arrow.Field{
		{name = "key", kind = .Utf8, nullable = true},
		{name = "value", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
	}
	entries_struct := [1]arrow.Field{{name = "entries", kind = .Struct, nullable = false, children = entry_fields[:]}}
	map_fields := [1]arrow.Field{{name = "m", kind = .Map, nullable = false, children = entries_struct[:]}}

	map_offs := transmute([8]u8)[2]i32le{0, 2}
	key_val := [1]u8{0b0000_0010} // entry 0 key is NULL, entry 1 key is "k"
	key_offs := transmute([12]u8)[3]i32le{0, 0, 1}
	key_data := [1]u8{'k'}
	vals := transmute([16]u8)[2]i64le{42, 99}

	fns := [4]Test_Field_Node{
		{length = 1},
		{length = 2},
		{length = 2, null_count = 1},
		{length = 2},
	}
	bufs := [8][]u8{
		nil, map_offs[:],
		nil,
		key_val[:], key_offs[:], key_data[:],
		nil, vals[:],
	}
	s := build_custom_ipc_stream(map_fields[:], []i64{1}, [][]Test_Field_Node{fns[:]}, [][][]u8{bufs[:]}, .None)
	defer delete(s)

	doc, berr := arrow.build(s, .Stream)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	// `find` for `[0].m[""]` must find value 42, matching `build`!
	path_empty := [3]tape.Step{tape.Index(0), tape.Name("m"), tape.Name("")}
	ans, ferr := arrow.find(s, path_empty[:], .Stream)
	testing.expect_value(t, ferr, nil)
	testing.expect_value(t, ans.outcome, tape.Presence.Found)
	testing.expect_value(t, ans.kind, tape.Kind.Number)

	r := tape.Reader{doc = &doc}
	row0, _ := tape.element(r, tape.ROOT, 0)
	m_node, _ := tape.member(r, row0, "m")
	v_node, vp := tape.member(r, m_node, "")
	testing.expect_value(t, vp, tape.Presence.Found)
	v_num, vok := tape.node_number(&doc, v_node)
	testing.expect(t, vok && i64(v_num.bits) == 42)

	// 2. `budget.memory` enforcement in `validate_map_no_dup_keys_prepared` for >64 entries.
	N_ENT :: 70
	mo70 := transmute([8]u8)[2]i32le{0, N_ENT}
	ko70 := make([]i32le, N_ENT + 1)
	defer delete(ko70)
	kd70 := make([dynamic]u8)
	defer delete(kd70)
	kv70 := make([]i64le, N_ENT)
	defer delete(kv70)
	for i in 0 ..< N_ENT {
		ko70[i] = i32le(len(kd70))
		append(&kd70, u8('a' + (i % 26)), u8('0' + (i / 26)))
		kv70[i] = i64le(i)
	}
	ko70[N_ENT] = i32le(len(kd70))
	fns70 := [4]Test_Field_Node{{length = 1}, {length = N_ENT}, {length = N_ENT}, {length = N_ENT}}
	bufs70 := [8][]u8{
		nil, mo70[:],
		nil,
		nil, slice_as_bytes(ko70), kd70[:],
		nil, slice_as_bytes(kv70),
	}
	s70 := build_custom_ipc_stream(map_fields[:], []i64{1}, [][]Test_Field_Node{fns70[:]}, [][][]u8{bufs70[:]}, .None)
	defer delete(s70)
	testing.expect_value(t, arrow.validate(s70, .Stream, {dups = .Refuse}), nil)
	// With budget.memory smaller than the hash table needed for 70 entries, must fail with Exceeded{.Memory}.
	err70 := arrow.validate(s70, .Stream, {dups = .Refuse, budget = {memory = 1500}})
	ex70, is_ex := err70.(tape.Exceeded)
	testing.expect(t, is_ex && ex70.kind == .Memory)
}

@(private = "file")
slice_as_bytes :: proc(s: []$T) -> []u8 {
	if len(s) == 0 { return nil }
	return ([^]u8)(raw_data(s))[:len(s) * size_of(T)]
}

// Verifies `count_rows`, `batch_count`, `records_open_range` (with `Col_Filter` and type-mismatch safety),
// and `records_next_flat_chunk` over multi-batch Arrow IPC files.
@(test)
test_range_filter_count_and_flat_chunk :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	for i in 0 ..< 60 {
		if i > 0 { strings.write_byte(&sb, ',') }
		fmt.sbprintf(&sb, `{{"id":%d,"tag":"t%02d"}}`, i, i)
	}
	strings.write_byte(&sb, ']')
	jdoc, jerr := json.build(transmute([]u8)strings.to_string(sb))
	testing.expect_value(t, jerr, nil)
	defer json.destroy(&jdoc)

	ipc, _, werr := arrow.write(&jdoc, .File, {}, {batch_rows = 20})
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	cnt, cerr := arrow.count_rows(ipc, .File)
	testing.expect_value(t, cerr, nil)
	testing.expect_value(t, cnt, u64(60))

	nb, berr := arrow.batch_count(ipc, .File)
	testing.expect_value(t, berr, nil)
	testing.expect_value(t, nb, 3)

	preds := [1]arrow.Col_Pred{{column = "id", op = .Ge, value = i64(45)}}
	flt := arrow.Col_Filter{preds = preds[:], filter_rows = true}
	dem, derr := tape.demand_of({{tape.Name("id")}, {tape.Name("tag")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)

	r := arrow.records_open_range(ipc, 1, 3, &flt, .Elements, .File)
	defer tape.destroy_records(&r)
	out: [32]tape.Record
	docs: [32]tape.Document
	got := 0
	for {
		n := arrow.records_scan(&r, &dem, out[:], docs[:])
		if n == 0 { break }
		got += n
	}
	testing.expect_value(t, r.err, nil)
	testing.expect_value(t, got, 15)

	// Type-mismatched predicate (`tag > 10`) on UTF-8 column must be ignored conservatively.
	mis_preds := [1]arrow.Col_Pred{{column = "tag", op = .Gt, value = i64(10)}}
	mis_flt := arrow.Col_Filter{preds = mis_preds[:], filter_rows = true}
	r2 := arrow.records_open_range(ipc, 0, 3, &mis_flt, .Elements, .File)
	defer tape.destroy_records(&r2)
	got2 := 0
	for {
		n := arrow.records_scan(&r2, &dem, out[:], docs[:])
		if n == 0 { break }
		got2 += n
	}
	testing.expect_value(t, r2.err, nil)
	testing.expect_value(t, got2, 60)

	// Flat batch chunk view yields 60 rows across 3 batches.
	r3 := arrow.records_open_range(ipc, 0, 3, nil, .Elements, .File)
	defer tape.destroy_records(&r3)
	col_names := [2]string{"id", "missing_col"}
	buf0: [16]tape.Node
	buf1: [16]tape.Node
	col_bufs := [2][]tape.Node{buf0[:], buf1[:]}
	out_cols: [2][]tape.Node
	total_flat := 0
	for {
		chunk, has_chunk, supported := arrow.records_next_flat_chunk(&r3, col_names[:], col_bufs[:], out_cols[:], 16)
		testing.expect(t, supported)
		if !has_chunk { break }
		testing.expect_value(t, len(chunk.cols[0]), chunk.num_rows)
		testing.expect(t, chunk.cols[1] == nil)
		total_flat += chunk.num_rows
	}
	testing.expect_value(t, r3.err, nil)
	testing.expect_value(t, total_flat, 60)
}
