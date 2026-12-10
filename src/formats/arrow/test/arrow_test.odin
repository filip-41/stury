package arrow_tests

import "base:intrinsics"
import "base:runtime"
import "core:bytes"
import "core:testing"
import "stury:formats/arrow"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:lang/jq"
import "stury:formats/json"
import "stury:lang/jsonpath"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import "stury:lib/query"
import "stury:lib/schema/rules"
import "stury:testkit"
import "stury:formats/yaml"

@(test)
arrow_file_and_stream_flat_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src_json := `[
		{"id": 1, "score": 9.5, "ok": true,  "name": "alice", "note": null},
		{"id": -2, "score": -0.25, "ok": false, "name": "bob", "note": "hi"},
		{"id": 3000000000, "score": 0.0, "ok": null, "name": "", "note": "héllo 🚀"},
		{"id": 4, "score": 12.75, "ok": true,  "name": null, "note": "end"}
	]`
	jdoc, jerr := json.build(transmute([]u8)src_json)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	for spec in ([?]arrow.Spec{.File, .Stream}) {
		for comp in ([?]arrow.Compression_Codec{.None, .LZ4_Frame, .Zstd}) {
			ipc, _, werr := arrow.write(&jdoc, spec, {}, {batch_rows = 2, compression = comp})
			testing.expectf(t, werr == nil, "spec=%v comp=%v werr=%v", spec, comp, werr)
			defer delete(ipc)

			verr := arrow.validate(ipc, spec)
			testing.expectf(t, verr == nil, "spec=%v comp=%v verr=%v", spec, comp, verr)

			adoc, berr := arrow.build(ipc, spec)
			testing.expectf(t, berr == nil, "spec=%v comp=%v berr=%v", spec, comp, berr)
			defer tape.destroy(&adoc)

			// Verify zero-copy for uncompressed IPC and `.Owns_Src` for LZ4_Frame.
			if comp == .None {
				testing.expect(t, .Owns_Src not_in adoc.flags)
				testing.expect(t, raw_data(adoc.src) == raw_data(ipc))
			} else {
				testing.expect(t, .Owns_Src in adoc.flags)
			}

			// Verify flat Arrow document uses `Tabular_Ext`.
			testing.expect(t, adoc.ext != nil)
			_, is_tab := adoc.ext.format.(tape.Tabular_Ext)
			testing.expect(t, is_tab)

			// Convert Arrow `tape.Document` back to JSON and check exact cell values!
			out_json, _, jwerr := json.write(&adoc)
			testing.expect_value(t, jwerr, nil)
			defer delete(out_json)

			r := tape.Reader{doc = &adoc}
			row0, p0 := tape.element(r, tape.ROOT, 0)
			testing.expect_value(t, p0, tape.Presence.Found)
			id0, pid := tape.member(r, row0, "id")
			testing.expect_value(t, pid, tape.Presence.Found)
			num0, nok := tape.node_number(&adoc, id0)
			testing.expect(t, nok && num0.kind == .Int && i64(num0.bits) == 1)

			row2, _ := tape.element(r, tape.ROOT, 2)
			note2, _ := tape.member(r, row2, "note")
			buf: [64]u8
			s2, s2ok := tape.node_text(&adoc, note2, buf[:])
			testing.expect(t, s2ok && s2 == "héllo 🚀")

			ok2, _ := tape.member(r, row2, "ok")
			testing.expect_value(t, adoc.nodes[ok2].kind, tape.Kind.Null)

			// Re-parse emitted JSON to verify structural validity and row count.
			rt_doc, rt_err := json.build(out_json)
			testing.expect_value(t, rt_err, nil)
			defer tape.destroy(&rt_doc)
			n_rows, np, _ := tape.length({doc = &rt_doc}, tape.ROOT, context.allocator)
			testing.expect(t, np == .Found && n_rows == 4)
		}
	}
}

@(test)
arrow_all_integer_and_float_widths_and_binary :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Build a CBOR document with integers, floats, and raw byte strings.
	num_json := `[
		{"i8": -120, "i16": -30000, "i32": -100000, "i64": -9000000000, "u8": 250, "u16": 65000, "u32": 4000000000, "u64": 18000000000000000000, "f32": 1.5, "f64": 3.141592653589793}
	]`
	jdoc, jerr := json.build(transmute([]u8)num_json)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	fields := []arrow.Field{
		{name = "i8",  kind = .Int, bit_width = 8,  is_signed = true,  nullable = true},
		{name = "i16", kind = .Int, bit_width = 16, is_signed = true,  nullable = true},
		{name = "i32", kind = .Int, bit_width = 32, is_signed = true,  nullable = true},
		{name = "i64", kind = .Int, bit_width = 64, is_signed = true,  nullable = true},
		{name = "u8",  kind = .Int, bit_width = 8,  is_signed = false, nullable = true},
		{name = "u16", kind = .Int, bit_width = 16, is_signed = false, nullable = true},
		{name = "u32", kind = .Int, bit_width = 32, is_signed = false, nullable = true},
		{name = "u64", kind = .Int, bit_width = 64, is_signed = false, nullable = true},
		{name = "f32", kind = .Floating_Point, precision = .Single,    nullable = true},
		{name = "f64", kind = .Floating_Point, precision = .Double,    nullable = true},
	}
	explicit_schema := arrow.Schema{fields = fields}

	ipc, _, werr := arrow.write(&jdoc, .File, {}, {schema = &explicit_schema})
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	adoc, berr := arrow.build(ipc, .File)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&adoc)

	r := tape.Reader{doc = &adoc}
	row0, _ := tape.element(r, tape.ROOT, 0)

	check_i64 :: proc(t: ^testing.T, r: tape.Reader, row: tape.Node_Index, col: string, want: i64) {
		n, p := tape.member(r, row, col)
		testing.expectf(t, p == .Found, "missing %s", col)
		v, ok := tape.node_number(r.doc, n)
		testing.expectf(t, ok && v.kind == .Int && i64(v.bits) == want, "%s: got %v want %d", col, v, want)
	}
	check_i64(t, r, row0, "i8", -120)
	check_i64(t, r, row0, "i16", -30000)
	check_i64(t, r, row0, "i32", -100000)
	check_i64(t, r, row0, "i64", -9000000000)
	check_i64(t, r, row0, "u8", 250)
	check_i64(t, r, row0, "u16", 65000)
	check_i64(t, r, row0, "u32", 4000000000)

	u64_node, _ := tape.member(r, row0, "u64")
	u64_num, u64_ok := tape.node_number(&adoc, u64_node)
	testing.expect(t, u64_ok && u64_num.kind == .Uint && u64_num.bits == 18000000000000000000)

	f32_node, _ := tape.member(r, row0, "f32")
	f32_num, f32_ok := tape.node_number(&adoc, f32_node)
	testing.expect(t, f32_ok && f32_num.kind == .Float && transmute(f64)f32_num.bits == 1.5)

	f64_node, _ := tape.member(r, row0, "f64")
	f64_num, f64_ok := tape.node_number(&adoc, f64_node)
	testing.expect(t, f64_ok && f64_num.kind == .Float && transmute(f64)f64_num.bits == 3.141592653589793)

	// Binary column round-trip via CBOR.
	// CBOR: [ { "bin": h'deadbeef' } ]
	cbor_src := testkit.hex("81 a1 63 62696e 44 deadbeef")
	cdoc, cerr := cbor.build(cbor_src)
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&cdoc)

	b_ipc, _, bwerr := arrow.write(&cdoc, .File)
	testing.expect_value(t, bwerr, nil)
	defer delete(b_ipc)

	bdoc, bberr := arrow.build(b_ipc, .File)
	testing.expect_value(t, bberr, nil)
	defer tape.destroy(&bdoc)

	br := tape.Reader{doc = &bdoc}
	brow, _ := tape.element(br, tape.ROOT, 0)
	bval, bp := tape.member(br, brow, "bin")
	testing.expect_value(t, bp, tape.Presence.Found)
	testing.expect_value(t, bdoc.nodes[bval].kind, tape.Kind.Bytes)
	bstr, bok := tape.node_text(&bdoc, bval, nil)
	testing.expect(t, bok && len(bstr) == 4 && bstr[0] == 0xde && bstr[3] == 0xef)
}

@(test)
arrow_nested_list_and_struct_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src_json := `[
		{"id": 1, "tags": ["a", "b"], "meta": {"city": "Prague", "pop": 1300000}},
		{"id": 2, "tags": [], "meta": null},
		{"id": 3, "tags": null, "meta": {"city": "Brno", "pop": 400000}}
	]`
	jdoc, jerr := json.build(transmute([]u8)src_json)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	ipc, _, werr := arrow.write(&jdoc, .File, {}, {batch_rows = 2})
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	testing.expect_value(t, arrow.validate(ipc, .File), nil)

	adoc, berr := arrow.build(ipc, .File)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&adoc)

	// Nested schemas cannot use `Tabular_Ext` (demonstrated architectural constraint).
	testing.expect(t, adoc.ext == nil)

	// Navigate nested `Struct` and `List` via standard `tape` APIs!
	r := tape.Reader{doc = &adoc}
	row0, _ := tape.element(r, tape.ROOT, 0)
	tags0, tp := tape.member(r, row0, "tags")
	testing.expect_value(t, tp, tape.Presence.Found)
	tag1, t1p := tape.element(r, tags0, 1)
	testing.expect_value(t, t1p, tape.Presence.Found)
	ts, tok := tape.node_text(&adoc, tag1, nil)
	testing.expect(t, tok && ts == "b")

	meta0, mp := tape.member(r, row0, "meta")
	testing.expect_value(t, mp, tape.Presence.Found)
	city0, cp := tape.member(r, meta0, "city")
	testing.expect_value(t, cp, tape.Presence.Found)
	cs, cok := tape.node_text(&adoc, city0, nil)
	testing.expect(t, cok && cs == "Prague")

	// O(1) `find` into nested `List` and `Struct`!
	ans_tag, ferr1 := arrow.find(ipc, {tape.Index(0), tape.Name("tags"), tape.Index(1)}, .File)
	testing.expect_value(t, ferr1, nil)
	testing.expect_value(t, ans_tag.outcome, tape.Presence.Found)
	ftag, ftok := tape.node_text(arrow.as(.File), ipc, tape.answer_node(ans_tag), nil)
	testing.expect(t, ftok && ftag == "b")

	ans_city, ferr2 := arrow.find(ipc, {tape.Index(-1), tape.Name("meta"), tape.Name("city")}, .File)
	testing.expect_value(t, ferr2, nil)
	testing.expect_value(t, ans_city.outcome, tape.Presence.Found)
	fcity, fcok := tape.node_text(arrow.as(.File), ipc, tape.answer_node(ans_city), nil)
	testing.expect(t, fcok && fcity == "Brno")

	// Demand-driven scan on nested field prunes unrelated top-level columns!
	dem, derr := tape.demand_of({{tape.All{}, tape.Name("meta"), tape.Name("city")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)

	stats: arrow.Scan_Stats
	sdoc, serr := arrow.scan_with_stats(ipc, &dem, .File, {}, {}, &stats)
	testing.expect_value(t, serr, nil)
	defer tape.destroy(&sdoc)
	testing.expect_value(t, stats.columns_total, 3)
	testing.expect_value(t, stats.columns_read, 1)

	sr := tape.Reader{doc = &sdoc}
	a0, p0, ok0 := tape.answer(sr, 0, 0)
	testing.expect(t, ok0 && p0 == .Found)
	s0, _ := tape.node_text(&sdoc, a0, nil)
	testing.expect_value(t, s0, "Prague")
	// Row 1 has `meta: null`, so `.meta.city` records `.Missing` before Row 2's `"Brno"`.
	_, p1, ok1 := tape.answer(sr, 0, 1)
	testing.expect(t, ok1 && p1 == .Missing)
	a2, p2, ok2 := tape.answer(sr, 0, 2)
	testing.expect(t, ok2 && p2 == .Found)
	s2, _ := tape.node_text(&sdoc, a2, nil)
	testing.expect_value(t, s2, "Brno")
}

@(test)
arrow_column_pruning_and_batch_skipping :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Build a 10-column, 100-row Arrow IPC File split across 4 batches of 25 rows.
	jbuf: [dynamic]u8
	defer delete(jbuf)
	append(&jbuf, '[')
	for r in 0 ..< 100 {
		if r > 0 { append(&jbuf, ',') }
		append(&jbuf, '{')
		for c in 0 ..< 10 {
			if c > 0 { append(&jbuf, ',') }
			append(&jbuf, ..transmute([]u8)string("\"c"))
			append(&jbuf, u8('0' + c))
			append(&jbuf, ..transmute([]u8)string("\":"))
			if c == 9 {
				append(&jbuf, ..transmute([]u8)string("\"payload_string_0123456789_abcdef\""))
			} else {
				val := r * 10 + c
				digits: [16]u8
				k := len(digits)
				v := val
				for {
					k -= 1
					digits[k] = u8('0' + v % 10)
					v /= 10
					if v == 0 { break }
				}
				append(&jbuf, ..digits[k:])
			}
		}
		append(&jbuf, '}')
	}
	append(&jbuf, ']')

	jdoc, jerr := json.build(jbuf[:])
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	ipc, _, werr := arrow.write(&jdoc, .File, {}, {batch_rows = 25})
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	// 1. Prune to 1 of 10 columns across all rows.
	dem1, _ := tape.demand_of({{tape.All{}, tape.Name("c2")}})
	defer tape.destroy(&dem1)
	st1: arrow.Scan_Stats
	sdoc1, serr1 := arrow.scan_with_stats(ipc, &dem1, .File, {}, {}, &st1)
	testing.expect_value(t, serr1, nil)
	defer tape.destroy(&sdoc1)

	testing.expect_value(t, st1.columns_total, 10)
	testing.expect_value(t, st1.columns_read, 1)
	testing.expect_value(t, st1.batches_total, 4)
	testing.expect_value(t, st1.batches_read, 4)
	testing.expect_value(t, st1.rows_read, i64(100))
	// 1 int64 col * 100 rows = 800 bytes vs > 10 KB full IPC body!
	testing.expectf(t, st1.bytes_touched == 800, "bytes_touched=%d", st1.bytes_touched)

	// Verify answers match row 0 and row 99.
	sr1 := tape.Reader{doc = &sdoc1}
	n0, p0, ok0 := tape.answer(sr1, 0, 0)
	testing.expect(t, ok0 && p0 == .Found)
	num0, _ := tape.node_number(&sdoc1, n0)
	testing.expect_value(t, i64(num0.bits), i64(2))

	n99, p99, ok99 := tape.answer(sr1, 0, 99)
	testing.expect(t, ok99 && p99 == .Found)
	num99, _ := tape.node_number(&sdoc1, n99)
	testing.expect_value(t, i64(num99.bits), i64(992))

	// Un-demanded column returns `.Not_Loaded` on partial row object!
	row0, _ := tape.element(sr1, tape.ROOT, 0)
	_, p_other := tape.member(sr1, row0, "c5")
	testing.expect_value(t, p_other, tape.Presence.Not_Loaded)

	// 2. Single row + single column: skips 3 of 4 batches AND 9 of 10 columns!
	dem2, _ := tape.demand_of({{tape.Index(77), tape.Name("c3")}})
	defer tape.destroy(&dem2)
	st2: arrow.Scan_Stats
	sdoc2, serr2 := arrow.scan_with_stats(ipc, &dem2, .File, {}, {}, &st2)
	testing.expect_value(t, serr2, nil)
	defer tape.destroy(&sdoc2)

	testing.expect_value(t, st2.columns_read, 1)
	testing.expect_value(t, st2.batches_read, 1)
	testing.expect_value(t, st2.rows_read, i64(1))
	testing.expect_value(t, st2.bytes_touched, u64(200)) // 25 rows * 8B in batch 3

	sr2 := tape.Reader{doc = &sdoc2}
	a77, p77, ok77 := tape.answer(sr2, 0, 0)
	testing.expect(t, ok77 && p77 == .Found)
	v77, _ := tape.node_number(&sdoc2, a77)
	testing.expect_value(t, i64(v77.bits), i64(773))

	// 3. Missing column reports `.Missing` (not `.Not_Loaded`) via `Partial.missing`.
	dem3, _ := tape.demand_of({{tape.Index(0), tape.Name("nonexistent")}})
	defer tape.destroy(&dem3)
	sdoc3, serr3 := arrow.scan(ipc, &dem3, .File)
	testing.expect_value(t, serr3, nil)
	defer tape.destroy(&sdoc3)
	sr3 := tape.Reader{doc = &sdoc3}
	r3_0, p3_0 := tape.element(sr3, tape.ROOT, 0)
	testing.expect_value(t, p3_0, tape.Presence.Found)
	_, pm := tape.member(sr3, r3_0, "nonexistent")
	testing.expect_value(t, pm, tape.Presence.Missing)

	// 4. O(1) `find` directly into `ipc`.
	ans, ferr := arrow.find(ipc, {tape.Index(77), tape.Name("c3")}, .File)
	testing.expect_value(t, ferr, nil)
	testing.expect_value(t, ans.outcome, tape.Presence.Found)
	fn, fnok := tape.node_number(arrow.as(.File), ipc, tape.answer_node(ans))
	testing.expect(t, fnok && i64(fn.bits) == 773)
}

@(test)
arrow_rules_description_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	child_item := []arrow.Field{{name = "item", kind = .Int, bit_width = 32, is_signed = true, nullable = false}}
	struct_fields := []arrow.Field{
		{name = "x", kind = .Floating_Point, precision = .Double, nullable = false},
		{name = "y", kind = .Utf8, nullable = true},
	}
	orig := arrow.Schema{
		fields = []arrow.Field{
			{name = "id",      kind = .Int, bit_width = 64, is_signed = true, nullable = false},
			{name = "u8_col",  kind = .Int, bit_width = 8, is_signed = false, nullable = true},
			{name = "flag",    kind = .Bool, nullable = false},
			{name = "price",   kind = .Decimal, dec_prec = 10, dec_scale = 2, bit_width = 128, nullable = true},
			{name = "created", kind = .Timestamp, time_unit = .Microsecond, timezone = "UTC", nullable = false},
			{name = "nums",    kind = .List, children = child_item, nullable = true},
			{name = "pt",      kind = .Struct, children = struct_fields, nullable = true},
		},
	}

	desc, derr := arrow.to_rules_description(&orig)
	testing.expect_value(t, derr, nil)
	defer rules.description_destroy(&desc)

	rt, rerr := arrow.from_rules_description(&desc)
	testing.expect_value(t, rerr, arrow.Schema_Map_Error.None)
	defer arrow.destroy_schema(&rt)

	testing.expect_value(t, len(rt.fields), len(orig.fields))
	testing.expect(t, rt.fields[0].name == "id" && rt.fields[0].kind == .Int && rt.fields[0].bit_width == 64 && rt.fields[0].is_signed && !rt.fields[0].nullable)
	testing.expect(t, rt.fields[1].name == "u8_col" && rt.fields[1].kind == .Int && rt.fields[1].bit_width == 8 && !rt.fields[1].is_signed && rt.fields[1].nullable)
	testing.expect(t, rt.fields[2].name == "flag" && rt.fields[2].kind == .Bool && !rt.fields[2].nullable)
	testing.expect(t, rt.fields[3].name == "price" && rt.fields[3].kind == .Decimal && rt.fields[3].dec_prec == 10 && rt.fields[3].dec_scale == 2)
	testing.expect(t, rt.fields[4].name == "created" && rt.fields[4].kind == .Timestamp && rt.fields[4].timezone == "UTC")
	testing.expect(t, rt.fields[5].name == "nums" && rt.fields[5].kind == .List && len(rt.fields[5].children) == 1 && rt.fields[5].children[0].bit_width == 32)
	testing.expect(t, rt.fields[6].name == "pt" && rt.fields[6].kind == .Struct && len(rt.fields[6].children) == 2 && rt.fields[6].children[0].precision == .Double)
}

@(test)
arrow_cross_format_jq_jsonpath_csv_pipeline :: proc(t: ^testing.T) {
	testkit.deadline(t)
	csv_src := "name,age,score\nalice,30,9.5\nbob,25,8.0\ncara,35,9.75\n"
	cdoc, cerr := dsv.build(transmute([]u8)csv_src, .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&cdoc)

	// CSV -> Arrow IPC
	ipc, _, werr := arrow.write(&cdoc, .File)
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	// Arrow IPC -> tape.Document
	adoc, berr := arrow.build(ipc, .File)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&adoc)

	// Run jq over the Arrow `tape.Document`!
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	inp, is := query.document_value(&h, adoc, false)
	testing.expect_value(t, is, query.Status.Ok)
	defer query.release(&h, inp)

	Collect :: struct {
		h:   ^query.Heap,
		buf: [dynamic]u8,
	}
	jq_emit :: proc(data: rawptr, v: query.Value, h: ^query.Heap) -> bool {
		col := (^Collect)(data)
		_ = query.write_json(h, &col.buf, v)
		query.release(h, v)
		return true
	}
	jp_emit :: proc(data: rawptr, v: query.Value, _: string) -> bool {
		col := (^Collect)(data)
		_ = query.write_json(col.h, &col.buf, v)
		query.release(col.h, v)
		return true
	}

	prog, perrs := jq.compile("[.[] | select(.age >= 30) | .name]")
	testing.expect_value(t, len(perrs), 0)
	defer jq.destroy_program(prog)

	jq_run: jq.Run
	jq.run_init(&jq_run, prog, &h, nil)
	defer jq.run_destroy(&jq_run)
	jq_col := Collect{h = &h}
	defer delete(jq_col.buf)
	jq_end := jq.run_value(&jq_run, inp, jq_emit, &jq_col)
	testing.expect_value(t, jq_end, jq.Run_End.Done)
	testing.expect_value(t, string(jq_col.buf[:]), `["alice","cara"]`)

	// Run JSONPath over the Arrow `tape.Document`!
	jp_prog, jperr := jsonpath.compile("$[?@.age < 30].name")
	testing.expect_value(t, jperr.kind, jsonpath.Error_Kind.None)
	defer jsonpath.destroy_program(jp_prog)

	jp_col := Collect{h = &h}
	defer delete(jp_col.buf)
	jp_end := jsonpath.eval(jp_prog, &h, inp, jp_emit, &jp_col)
	testing.expect_value(t, jp_end, jsonpath.Run_End.Done)
	testing.expect_value(t, string(jp_col.buf[:]), `"bob"`)

	// Arrow -> CSV round-trip!
	out_csv, _, cwerr := dsv.write(&adoc, .Csv)
	testing.expect_value(t, cwerr, nil)
	defer delete(out_csv)
	testing.expect_value(t, string(out_csv), "name,age,score\nalice,30,9.5\nbob,25,8.0\ncara,35,9.75\n")
}

@(test)
arrow_rejects_malformed_inputs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	bad := transmute([]u8)string("not arrow")
	verr := arrow.validate(bad, .File)
	testing.expect(t, verr != nil)
	buf: [256]u8
	testing.expect(t, len(arrow.error_message(buf[:], verr, bad)) > 0)

	testing.expect(t, arrow.validate(transmute([]u8)string("ARROW1\x00\x00ARROW1"), .File) != nil)

	bad_s := transmute([]u8)string("\xff\xff\xff\xff\x00\x00\x00\x00")
	verr_s := arrow.validate(bad_s, .Stream)
	testing.expect(t, verr_s != nil)
	testing.expect(t, len(arrow.error_message(buf[:], verr_s, bad_s)) > 0)
}

@(test)
arrow_write_yaml_forced_float_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src_yaml := `[{a: !!float 1}, {a: !!float -0}]`
	ydoc, yerr := yaml.build(transmute([]u8)src_yaml)
	testing.expect_value(t, yerr, nil)
	defer tape.destroy(&ydoc)

	ipc, _, werr := arrow.write(&ydoc, .File)
	testing.expect_value(t, werr, nil)
	defer delete(ipc)

	adoc, berr := arrow.build(ipc, .File)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&adoc)

	r := tape.Reader{doc = &adoc}
	row0, p0 := tape.element(r, tape.ROOT, 0)
	row1, p1 := tape.element(r, tape.ROOT, 1)
	testing.expect_value(t, p0, tape.Presence.Found)
	testing.expect_value(t, p1, tape.Presence.Found)

	a0, pa0 := tape.member(r, row0, "a")
	a1, pa1 := tape.member(r, row1, "a")
	testing.expect_value(t, pa0, tape.Presence.Found)
	testing.expect_value(t, pa1, tape.Presence.Found)

	n0, ok0 := tape.node_number(&adoc, a0)
	n1, ok1 := tape.node_number(&adoc, a1)
	testing.expect(t, ok0 && ok1)
	testing.expect_value(t, n0.kind, spell.Number_Kind.Float)
	testing.expect_value(t, n1.kind, spell.Number_Kind.Float)
	testing.expect_value(t, transmute(f64)n0.bits, f64(1.0))
	testing.expect_value(t, n1.bits, u64(1) << 63) // -0.0 preserves sign bit
}

@(test)
arrow_empty_output_has_non_null_flatbuffer_vectors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	read_u16le :: proc(b: []u8, off: int) -> u16 {
		return u16(intrinsics.unaligned_load((^u16le)(&b[off])))
	}
	read_i32le :: proc(b: []u8, off: int) -> i32 {
		return i32(intrinsics.unaligned_load((^i32le)(&b[off])))
	}
	read_u32le :: proc(b: []u8, off: int) -> u32 {
		return u32(intrinsics.unaligned_load((^u32le)(&b[off])))
	}
	table_slot_offset :: proc(buf: []u8, tpos: int, slot: int) -> (off: int, present: bool) {
		soff := int(read_i32le(buf, tpos))
		vt := tpos - soff
		vlen := int(read_u16le(buf, vt))
		slot_off := 4 + slot * 2
		if slot_off + 2 > vlen {
			return 0, false
		}
		foff := int(read_u16le(buf, vt + slot_off))
		if foff == 0 {
			return 0, false
		}
		return tpos + foff, true
	}

	// 1. Empty array `[]` and empty-object rows `[{}]` without an explicit schema refuse cleanly with `.No_Spelling`,
	//    matching Parquet's refusal when no columns can be inferred.
	jdoc, jerr := json.build(transmute([]u8)string("[]"))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	for spec in ([?]arrow.Spec{.File, .Stream}) {
		_, _, werr := arrow.write(&jdoc, spec)
		ref, is_ref := werr.(ops_write.Refused)
		testing.expectf(t, is_ref && ref.node == 0 && ref.why == .No_Spelling, "spec=%v expected Refused{0, .No_Spelling}, got %v", spec, werr)
	}
	empty_row_doc, ererr := json.build(transmute([]u8)string("[{}]"))
	testing.expect_value(t, ererr, nil)
	defer tape.destroy(&empty_row_doc)
	for spec in ([?]arrow.Spec{.File, .Stream}) {
		_, _, werr := arrow.write(&empty_row_doc, spec)
		ref, is_ref := werr.(ops_write.Refused)
		testing.expectf(t, is_ref && ref.node == 0 && ref.why == .No_Spelling, "spec=%v [{}] expected Refused{0, .No_Spelling}, got %v", spec, werr)
	}

	// 1b. Empty array `[]` WITH an explicit 0-column schema still emits non-null empty `Schema.fields`,
	//     `Footer.dictionaries`, and `Footer.recordBatches` FlatBuffers vectors (required by `pyarrow`), and round-trips cleanly.
	empty_sch := arrow.Schema{}
	for spec in ([?]arrow.Spec{.File, .Stream}) {
		ipc, _, werr := arrow.write(&jdoc, spec, {}, {schema = &empty_sch})
		testing.expectf(t, werr == nil, "spec=%v err=%v", spec, werr)
		defer delete(ipc)

		testing.expect_value(t, arrow.validate(ipc, spec), nil)
		info, ierr := arrow.inspect(ipc)
		testing.expect_value(t, ierr, nil)
		defer arrow.inspect_destroy(&info)
		testing.expect_value(t, info.num_rows, i64(0))
		testing.expect_value(t, len(info.columns), 0)

		adoc, berr := arrow.build(ipc, spec)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&adoc)
		jout, _, joerr := json.write(&adoc)
		defer delete(jout)
		testing.expect_value(t, joerr, nil)
		testing.expect_value(t, string(jout), "[]")

		// Verify FlatBuffer `Schema.fields` vector is explicitly present (non-null, length 0).
		msg_off := 8 if spec == .File else 0
		meta_len := int(read_i32le(ipc, msg_off + 4))
		msg_buf := ipc[msg_off + 8:][:meta_len]
		msg_root := int(read_u32le(msg_buf, 0))
		hdr_field, hdr_ok := table_slot_offset(msg_buf, msg_root, 2)
		testing.expect(t, hdr_ok)
		schema_pos := hdr_field + int(read_u32le(msg_buf, hdr_field))
		fields_slot, fields_present := table_slot_offset(msg_buf, schema_pos, 1)
		testing.expectf(t, fields_present, "spec=%v: Schema.fields must not be null", spec)
		if fields_present {
			vec_pos := fields_slot + int(read_u32le(msg_buf, fields_slot))
			testing.expect_value(t, read_u32le(msg_buf, vec_pos), u32(0))
		}

		if spec == .File {
			flen := int(read_i32le(ipc, len(ipc) - 10))
			fbuf := ipc[len(ipc) - 10 - flen:][:flen]
			froot := int(read_u32le(fbuf, 0))
			fs_slot, fs_ok := table_slot_offset(fbuf, froot, 1)
			testing.expect(t, fs_ok)
			fschema_pos := fs_slot + int(read_u32le(fbuf, fs_slot))
			ff_slot, ff_present := table_slot_offset(fbuf, fschema_pos, 1)
			testing.expect(t, ff_present)
			if ff_present {
				testing.expect_value(t, read_u32le(fbuf, ff_slot + int(read_u32le(fbuf, ff_slot))), u32(0))
			}
			_, dicts_present := table_slot_offset(fbuf, froot, 2)
			_, batches_present := table_slot_offset(fbuf, froot, 3)
			testing.expect(t, dicts_present && batches_present)
		}
	}

	// 2. Empty array `[]` with explicit schema emits valid 0-row Arrow IPC preserving column definitions.
	fields := [2]arrow.Field{
		{name = "id", kind = .Int, bit_width = 64, is_signed = true, nullable = false},
		{name = "name", kind = .Utf8, nullable = true},
	}
	sch := arrow.Schema{fields = fields[:]}
	for spec in ([?]arrow.Spec{.File, .Stream}) {
		ipc, _, werr := arrow.write(&jdoc, spec, {}, {schema = &sch})
		testing.expect_value(t, werr, nil)
		defer delete(ipc)
		testing.expect_value(t, arrow.validate(ipc, spec), nil)
		info, ierr := arrow.inspect(ipc)
		testing.expect_value(t, ierr, nil)
		defer arrow.inspect_destroy(&info)
		testing.expect_value(t, info.num_rows, i64(0))
		testing.expect_value(t, len(info.columns), 2)
		testing.expect_value(t, info.columns[0].name, "id")
		testing.expect_value(t, info.columns[1].name, "name")
	}
}

@(test)
arrow_zstd_and_lz4_compress_large_table :: proc(t: ^testing.T) {
	testkit.deadline(t)
	b := make([dynamic]u8, 0, 128 * 1024)
	defer delete(b)
	append(&b, '[')
	for i in 0 ..< 1500 {
		if i > 0 { append(&b, ',') }
		append(&b, `{"id":`)
		digits: [20]u8
		k := len(digits)
		x := i
		for {
			k -= 1
			digits[k] = u8('0' + x % 10)
			x /= 10
			if x == 0 { break }
		}
		append(&b, ..digits[k:])
		append(&b, `,"svc":"payments-eu-central-1","msg":"repeated compressible payload 0123456789abcdef"}`)
	}
	append(&b, ']')

	jdoc, jerr := json.build(b[:])
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	raw_ipc, _, rerr := arrow.write(&jdoc, .File, {}, {compression = .None})
	testing.expect_value(t, rerr, nil)
	defer delete(raw_ipc)

	for spec in ([?]arrow.Spec{.File, .Stream}) {
		for comp in ([?]arrow.Compression_Codec{.LZ4_Frame, .Zstd}) {
			ipc, _, werr := arrow.write(&jdoc, spec, {}, {compression = comp})
			testing.expectf(t, werr == nil, "spec=%v comp=%v werr=%v", spec, comp, werr)
			defer delete(ipc)
			testing.expectf(t, len(ipc) < len(raw_ipc) / 2, "expected %v (%d B) < 50%% of raw (%d B)", comp, len(ipc), len(raw_ipc))
			testing.expect_value(t, arrow.validate(ipc, spec), nil)
			adoc, berr := arrow.build(ipc, spec)
			testing.expect_value(t, berr, nil)
			defer tape.destroy(&adoc)
			r := tape.Reader{doc = &adoc}
			row, rp := tape.element(r, tape.ROOT, 1499)
			testing.expect_value(t, rp, tape.Presence.Found)
			id_n, _ := tape.member(r, row, "id")
			num, nok := tape.node_number(&adoc, id_n)
			testing.expect(t, nok && num.bits == 1499)
		}
	}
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
