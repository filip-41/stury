package parquet_tests

import "base:intrinsics"
import "base:runtime"
import "core:bytes"
import "core:io"
import "core:mem"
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
import "stury:formats/parquet"
import "stury:testkit"
import "stury:formats/yaml"

@(test)
parquet_codecs_plain_and_dictionary_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src_json := `[
		{"id": 1,   "val": 1.25,  "ok": true,  "cat": "alpha", "note": null},
		{"id": -2,  "val": -3.5,  "ok": false, "cat": "beta",  "note": "hello"},
		{"id": 3,   "val": 0.0,   "ok": null,  "cat": "alpha", "note": "český 🚀"},
		{"id": 4,   "val": 99.75, "ok": true,  "cat": "alpha", "note": null},
		{"id": 5,   "val": 10.5,  "ok": false, "cat": null,    "note": "last"}
	]`
	jdoc, jerr := json.build(transmute([]u8)src_json)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	for codec in ([?]parquet.Compression_Codec{.Uncompressed, .Snappy, .Gzip, .Lz4_Raw, .Zstd}) {
		for use_dict in ([?]bool{false, true}) {
			pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 3, codec = codec, use_dictionary = use_dict})
			testing.expectf(t, werr == nil, "codec=%v dict=%v werr=%v", codec, use_dict, werr)
			defer delete(pq)

			verr := parquet.validate(pq)
			testing.expectf(t, verr == nil, "codec=%v dict=%v verr=%v", codec, use_dict, verr)

			pdoc, berr := parquet.build(pq)
			testing.expectf(t, berr == nil, "codec=%v dict=%v berr=%v", codec, use_dict, berr)
			defer tape.destroy(&pdoc)

			testing.expect(t, .Owns_Src in pdoc.flags)
			testing.expect(t, pdoc.ext != nil)
			_, is_tab := pdoc.ext.format.(tape.Tabular_Ext)
			testing.expect(t, is_tab)

			r := tape.Reader{doc = &pdoc}
			row0, _ := tape.element(r, tape.ROOT, 0)
			row2, _ := tape.element(r, tape.ROOT, 2)
			row4, _ := tape.element(r, tape.ROOT, 4)

			cat0, _ := tape.member(r, row0, "cat")
			cat2, _ := tape.member(r, row2, "cat")
			s0, _ := tape.node_text(&pdoc, cat0, nil)
			s2, _ := tape.node_text(&pdoc, cat2, nil)
			testing.expect_value(t, s0, "alpha")
			testing.expect_value(t, s2, "alpha")
			// Under RLE_DICTIONARY within the same row group, repeated `"alpha"` shares the exact same `lo` in `doc.src`!
			if use_dict {
				testing.expect_value(t, pdoc.nodes[cat0].lo, pdoc.nodes[cat2].lo)
			}

			note2, _ := tape.member(r, row2, "note")
			ns2, ns2ok := tape.node_text(&pdoc, note2, nil)
			testing.expect(t, ns2ok && ns2 == "český 🚀")

			ok2, _ := tape.member(r, row2, "ok")
			testing.expect_value(t, pdoc.nodes[ok2].kind, tape.Kind.Null)

			cat4, _ := tape.member(r, row4, "cat")
			testing.expect_value(t, pdoc.nodes[cat4].kind, tape.Kind.Null)

			id4, _ := tape.member(r, row4, "id")
			n4, n4ok := tape.node_number(&pdoc, id4)
			testing.expect(t, n4ok && n4.kind == .Int && i64(n4.bits) == 5)

			// Verify JSON serialization works cleanly over Parquet `tape.Document`.
			out_json, _, jwerr := json.write(&pdoc)
			testing.expect_value(t, jwerr, nil)
			defer delete(out_json)
			rt_doc, rt_err := json.build(out_json)
			testing.expect_value(t, rt_err, nil)
			defer tape.destroy(&rt_doc)
			n_rows, np, _ := tape.length({doc = &rt_doc}, tape.ROOT, context.allocator)
			testing.expect(t, np == .Found && n_rows == 5)
		}
	}
}

@(test)
parquet_binary_column_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// CBOR: [ { "raw": h'01020304' }, { "raw": h'ff00aa' } ]
	cbor_src := testkit.hex("82 a1 63 726177 44 01020304 a1 63 726177 43 ff00aa")
	cdoc, cerr := cbor.build(cbor_src)
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&cdoc)

	pq, _, werr := parquet.write(&cdoc, .Parquet, {}, {codec = .Gzip})
	testing.expect_value(t, werr, nil)
	defer delete(pq)

	pdoc, berr := parquet.build(pq)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&pdoc)

	r := tape.Reader{doc = &pdoc}
	row1, _ := tape.element(r, tape.ROOT, 1)
	v1, p1 := tape.member(r, row1, "raw")
	testing.expect_value(t, p1, tape.Presence.Found)
	testing.expect_value(t, pdoc.nodes[v1].kind, tape.Kind.Bytes)
	b1, b1ok := tape.node_text(&pdoc, v1, nil)
	testing.expect(t, b1ok && len(b1) == 3 && b1[0] == 0xff && b1[1] == 0x00 && b1[2] == 0xaa)
}

@(test)
parquet_column_pruning_and_row_group_statistics_pushdown :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Build a 10-column, 200-row table split into 10 RowGroups of 20 rows each.
	// `id` is strictly increasing [0..199], `grp` is `"g0".."g9"`, `note` is non-null only in RG 5..9.
	jbuf: [dynamic]u8
	defer delete(jbuf)
	append(&jbuf, '[')
	for r in 0 ..< 200 {
		if r > 0 { append(&jbuf, ',') }
		rg := r / 20
		append(&jbuf, ..transmute([]u8)string(`{"id":`))
		append_int(&jbuf, r)
		append(&jbuf, ..transmute([]u8)string(`,"grp":"g`))
		append(&jbuf, u8('0' + rg))
		append(&jbuf, ..transmute([]u8)string(`","val":`))
		append_int(&jbuf, r * 100)
		append(&jbuf, ..transmute([]u8)string(`,"note":`))
		if rg >= 5 {
			append(&jbuf, ..transmute([]u8)string(`"present"`))
		} else {
			append(&jbuf, ..transmute([]u8)string(`null`))
		}
		for c in 4 ..< 10 {
			append(&jbuf, ..transmute([]u8)string(`,"pad`))
			append(&jbuf, u8('0' + c))
			append(&jbuf, ..transmute([]u8)string(`":"payload_padding_0123456789_abcdef_`))
			append_int(&jbuf, r)
			append(&jbuf, '"')
		}
		append(&jbuf, '}')
	}
	append(&jbuf, ']')

	jdoc, jerr := json.build(jbuf[:])
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 20, codec = .Gzip, use_dictionary = true})
	testing.expect_value(t, werr, nil)
	defer delete(pq)

	// 1. Pure column pruning: read ONLY `val` across all 10 row groups.
	dem_val, _ := tape.demand_of({{tape.All{}, tape.Name("val")}})
	defer tape.destroy(&dem_val)
	st1: parquet.Scan_Stats
	doc1, err1 := parquet.scan_with_stats(pq, &dem_val, .Parquet, {}, {}, &st1)
	testing.expect_value(t, err1, nil)
	defer tape.destroy(&doc1)

	testing.expect_value(t, st1.columns_total, 10)
	testing.expect_value(t, st1.columns_read, 1)
	testing.expect_value(t, st1.row_groups_total, 10)
	testing.expect_value(t, st1.row_groups_read, 10)
	testing.expect_value(t, st1.rows_returned, i64(200))
	testing.expectf(t, st1.compressed_bytes_read < u64(len(pq)) / 3, "read=%d total=%d", st1.compressed_bytes_read, len(pq))

	// 2. Statistics pushdown (`id >= 185`) + column pruning (`val` only): skips 9 of 10 row groups!
	preds2 := []parquet.Stat_Pred{{column = "id", op = .Ge, value = i64(185)}}
	flt2 := parquet.Stat_Filter{preds = preds2, filter_rows = true}
	st2: parquet.Scan_Stats
	doc2, err2 := parquet.scan_filtered(pq, &dem_val, &flt2, .Parquet, {}, {}, &st2)
	testing.expect_value(t, err2, nil)
	defer tape.destroy(&doc2)

	testing.expect_value(t, st2.row_groups_total, 10)
	testing.expect_value(t, st2.row_groups_skipped, 9)
	testing.expect_value(t, st2.row_groups_read, 1)
	testing.expect_value(t, st2.columns_read, 2) // `val` (demanded) + `id` (row filter)
	testing.expect_value(t, st2.rows_scanned, i64(20))
	testing.expect_value(t, st2.rows_returned, i64(15)) // 185..199

	r2 := tape.Reader{doc = &doc2}
	a0, p0, ok0 := tape.answer(r2, 0, 0)
	testing.expect(t, ok0 && p0 == .Found)
	v0, _ := tape.node_number(&doc2, a0)
	testing.expect_value(t, i64(v0.bits), i64(18500))
	a14, p14, ok14 := tape.answer(r2, 0, 14)
	testing.expect(t, ok14 && p14 == .Found)
	v14, _ := tape.node_number(&doc2, a14)
	testing.expect_value(t, i64(v14.bits), i64(19900))

	// 3. Disjoint predicate (`id == 9999`): skips ALL 10 row groups, touches ZERO page bytes!
	preds3 := []parquet.Stat_Pred{{column = "id", op = .Eq, value = i64(9999)}}
	flt3 := parquet.Stat_Filter{preds = preds3, filter_rows = true}
	st3: parquet.Scan_Stats
	doc3, err3 := parquet.scan_filtered(pq, &dem_val, &flt3, .Parquet, {}, {}, &st3)
	testing.expect_value(t, err3, nil)
	defer tape.destroy(&doc3)
	testing.expect_value(t, st3.row_groups_skipped, 10)
	testing.expect_value(t, st3.row_groups_read, 0)
	testing.expect_value(t, st3.compressed_bytes_read, u64(0))
	testing.expect_value(t, st3.rows_returned, i64(0))

	// 4. Dictionary string statistics pushdown (`grp == "g7"`): skips 9 of 10 row groups!
	preds4 := []parquet.Stat_Pred{{column = "grp", op = .Eq, value = "g7"}}
	flt4 := parquet.Stat_Filter{preds = preds4, filter_rows = false}
	st4: parquet.Scan_Stats
	doc4, err4 := parquet.scan_filtered(pq, nil, &flt4, .Parquet, {}, {}, &st4)
	testing.expect_value(t, err4, nil)
	defer tape.destroy(&doc4)
	testing.expect_value(t, st4.row_groups_skipped, 9)
	testing.expect_value(t, st4.row_groups_read, 1)
	testing.expect_value(t, st4.rows_returned, i64(20))

	// 5. Null-count statistics pushdown (`note IS NOT NULL`): skips RG 0..4 (all-null)!
	preds5 := []parquet.Stat_Pred{{column = "note", op = .Is_Not_Null}}
	flt5 := parquet.Stat_Filter{preds = preds5, filter_rows = false}
	st5: parquet.Scan_Stats
	doc5, err5 := parquet.scan_filtered(pq, &dem_val, &flt5, .Parquet, {}, {}, &st5)
	testing.expect_value(t, err5, nil)
	defer tape.destroy(&doc5)
	testing.expect_value(t, st5.row_groups_skipped, 5)
	testing.expect_value(t, st5.row_groups_read, 5)
}

@(test)
parquet_find_uncompressed_vs_compressed :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := `[{"id": 10, "name": "alice"}, {"id": 20, "name": "bob"}]`
	jdoc, jerr := json.build(transmute([]u8)src)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	// Uncompressed PLAIN supports zero-copy `Span_Answer` directly into `pq`.
	pq_raw, _, werr1 := parquet.write(&jdoc, .Parquet, {}, {codec = .Uncompressed, use_dictionary = false})
	testing.expect_value(t, werr1, nil)
	defer delete(pq_raw)

	ans, ferr := parquet.find(pq_raw, {tape.Index(1), tape.Name("name")})
	testing.expect_value(t, ferr, nil)
	testing.expect_value(t, ans.outcome, tape.Presence.Found)
	s, ok := tape.node_text(parquet.as(), pq_raw, tape.answer_node(ans), nil)
	testing.expect(t, ok && s == "bob")

	// GZIP compressed pages cannot produce an in-place `Span_Answer` into `src` -> explicit fault.
	pq_gz, _, werr2 := parquet.write(&jdoc, .Parquet, {}, {codec = .Gzip})
	testing.expect_value(t, werr2, nil)
	defer delete(pq_gz)
	_, ferr2 := parquet.find(pq_gz, {tape.Index(1), tape.Name("name")})
	testing.expect(t, ferr2 != nil)
}

@(test)
parquet_rules_description_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	orig := []parquet.Schema_Element{
		{name = "schema", repetition = .None, converted = .None, num_children = 6, has_children = true},
		{name = "id",      has_type = true, phys_type = .Int64, repetition = .Required, converted = .Int_64, logical = {kind = .Integer, bit_width = 64, is_signed = true}},
		{name = "u16",     has_type = true, phys_type = .Int32, repetition = .Optional, converted = .Uint_16, logical = {kind = .Integer, bit_width = 16, is_signed = false}},
		{name = "flag",    has_type = true, phys_type = .Boolean, repetition = .Required, converted = .None},
		{name = "ratio",   has_type = true, phys_type = .Double, repetition = .Optional, converted = .None},
		{name = "label",   has_type = true, phys_type = .Byte_Array, repetition = .Optional, converted = .Utf8, logical = {kind = .String}},
		{name = "created", has_type = true, phys_type = .Int64, repetition = .Required, converted = .Timestamp_Micros, logical = {kind = .Timestamp, is_utc = true}},
	}

	desc, derr := parquet.to_rules_description(orig)
	testing.expect_value(t, derr, nil)
	defer rules.description_destroy(&desc)

	rt, rerr := parquet.from_rules_description(&desc)
	testing.expect_value(t, rerr, parquet.Schema_Map_Error.None)
	defer parquet.destroy_schema_elements(rt)

	testing.expect_value(t, len(rt), len(orig))
	testing.expect(t, rt[1].name == "id" && rt[1].phys_type == .Int64 && rt[1].repetition == .Required && rt[1].logical.is_signed)
	testing.expect(t, rt[2].name == "u16" && rt[2].phys_type == .Int32 && rt[2].repetition == .Optional && rt[2].logical.bit_width == 16 && !rt[2].logical.is_signed)
	testing.expect(t, rt[3].name == "flag" && rt[3].phys_type == .Boolean && rt[3].repetition == .Required)
	testing.expect(t, rt[4].name == "ratio" && rt[4].phys_type == .Double && rt[4].repetition == .Optional)
	testing.expect(t, rt[5].name == "label" && rt[5].phys_type == .Byte_Array && rt[5].logical.kind == .String)
	testing.expect(t, rt[6].name == "created" && rt[6].phys_type == .Int64 && rt[6].logical.kind == .Timestamp && rt[6].logical.is_utc)
}

@(test)
parquet_arrow_jq_jsonpath_csv_cross_format :: proc(t: ^testing.T) {
	testkit.deadline(t)
	csv_src := "city,temp,active\nPrague,18.5,true\nOslo,7.0,false\nRome,24.25,true\n"
	cdoc, cerr := dsv.build(transmute([]u8)csv_src, .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&cdoc)

	// CSV -> Parquet (GZIP + RLE_DICTIONARY)
	pq, _, pwerr := parquet.write(&cdoc, .Parquet, {}, {codec = .Gzip, use_dictionary = true})
	testing.expect_value(t, pwerr, nil)
	defer delete(pq)

	// Parquet -> tape.Document
	pdoc, pberr := parquet.build(pq)
	testing.expect_value(t, pberr, nil)
	defer tape.destroy(&pdoc)

	// Parquet -> Arrow IPC -> tape.Document
	ipc, _, awerr := arrow.write(&pdoc, .File)
	testing.expect_value(t, awerr, nil)
	defer delete(ipc)
	adoc, aberr := arrow.build(ipc, .File)
	testing.expect_value(t, aberr, nil)
	defer tape.destroy(&adoc)

	// Run jq and JSONPath over the Parquet `tape.Document`!
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	inp, is := query.document_value(&h, pdoc, false)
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

	prog, perrs := jq.compile("[.[] | select(.active) | .city]")
	testing.expect_value(t, len(perrs), 0)
	defer jq.destroy_program(prog)
	jq_run: jq.Run
	jq.run_init(&jq_run, prog, &h, nil)
	defer jq.run_destroy(&jq_run)
	jq_col := Collect{h = &h}
	defer delete(jq_col.buf)
	testing.expect_value(t, jq.run_value(&jq_run, inp, jq_emit, &jq_col), jq.Run_End.Done)
	testing.expect_value(t, string(jq_col.buf[:]), `["Prague","Rome"]`)

	jp_prog, jperr := jsonpath.compile("$[?@.temp > 20].city")
	testing.expect_value(t, jperr.kind, jsonpath.Error_Kind.None)
	defer jsonpath.destroy_program(jp_prog)
	jp_col := Collect{h = &h}
	defer delete(jp_col.buf)
	testing.expect_value(t, jsonpath.eval(jp_prog, &h, inp, jp_emit, &jp_col), jsonpath.Run_End.Done)
	testing.expect_value(t, string(jp_col.buf[:]), `"Rome"`)

	// Arrow -> CSV matches original CSV!
	out_csv, _, cwerr := dsv.write(&adoc, .Csv)
	testing.expect_value(t, cwerr, nil)
	defer delete(out_csv)
	testing.expect_value(t, string(out_csv), csv_src)
}

@(test)
parquet_write_yaml_forced_float_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src_yaml := `[{a: !!float 1}, {a: !!float -0}]`
	ydoc, yerr := yaml.build(transmute([]u8)src_yaml)
	testing.expect_value(t, yerr, nil)
	defer tape.destroy(&ydoc)

	pq, _, werr := parquet.write(&ydoc, .Parquet)
	testing.expect_value(t, werr, nil)
	defer delete(pq)

	pdoc, berr := parquet.build(pq)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&pdoc)

	r := tape.Reader{doc = &pdoc}
	row0, p0 := tape.element(r, tape.ROOT, 0)
	row1, p1 := tape.element(r, tape.ROOT, 1)
	testing.expect_value(t, p0, tape.Presence.Found)
	testing.expect_value(t, p1, tape.Presence.Found)

	a0, pa0 := tape.member(r, row0, "a")
	a1, pa1 := tape.member(r, row1, "a")
	testing.expect_value(t, pa0, tape.Presence.Found)
	testing.expect_value(t, pa1, tape.Presence.Found)

	n0, ok0 := tape.node_number(&pdoc, a0)
	n1, ok1 := tape.node_number(&pdoc, a1)
	testing.expect(t, ok0 && ok1)
	testing.expect_value(t, n0.kind, spell.Number_Kind.Float)
	testing.expect_value(t, n1.kind, spell.Number_Kind.Float)
	testing.expect_value(t, transmute(f64)n0.bits, f64(1.0))
	testing.expect_value(t, n1.bits, u64(1) << 63) // -0.0 preserves sign bit
}

@(test)
parquet_empty_input_refuses_zero_columns_and_allows_explicit_schema :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Empty inputs with no inferable columns must be refused cleanly (never emitting a 0-column Parquet file
	//    that DuckDB and strict readers reject).
	for empty_src in ([?]string{"[]", "{}", "[{}]", "[{}, {}]"}) {
		jdoc, jerr := json.build(transmute([]u8)empty_src)
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		_, _, werr := parquet.write(&jdoc)
		ref, is_ref := werr.(ops_write.Refused)
		testing.expectf(t, is_ref && ref.why == .No_Spelling, "%s -> got %v, want Refused{.No_Spelling}", empty_src, werr)
	}

	// 2. Explicit 0-column schema is rejected as `Bad_Option{"schema"}`.
	jempty, jerr := json.build(transmute([]u8)string("[]"))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jempty)
	zero_schema := [1]parquet.Schema_Element{
		{name = "schema", repetition = .None, num_children = 0, has_children = true},
	}
	_, _, zerr := parquet.write(&jempty, .Parquet, {}, {schema = zero_schema[:]})
	testing.expect_value(t, zerr, parquet.Write_Error(tape.Bad_Option{"schema"}))

	// 3. Empty array `[]` WITH an explicit non-empty schema writes a valid 0-row Parquet file with 0 row groups.
	valid_schema := [3]parquet.Schema_Element{
		{name = "schema", repetition = .None, num_children = 2, has_children = true},
		{name = "id", has_type = true, phys_type = .Int64, repetition = .Required},
		{name = "name", has_type = true, phys_type = .Byte_Array, repetition = .Optional, converted = .Utf8, logical = {kind = .String}},
	}
	pq, _, werr := parquet.write(&jempty, .Parquet, {}, {schema = valid_schema[:]})
	testing.expect_value(t, werr, nil)
	defer delete(pq)

	testing.expect_value(t, parquet.validate(pq), nil)
	info, ierr := parquet.inspect(pq)
	testing.expect_value(t, ierr, nil)
	defer parquet.inspect_destroy(&info)
	testing.expect_value(t, info.num_rows, i64(0))
	testing.expect_value(t, len(info.columns), 2)
	testing.expect_value(t, info.columns[0].path, "id")
	testing.expect_value(t, info.columns[1].path, "name")

	pdoc, berr := parquet.build(pq)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&pdoc)
	jout, _, joerr := json.write(&pdoc)
	defer delete(jout)
	testing.expect_value(t, joerr, nil)
	testing.expect_value(t, string(jout), "[]")
}

@(test)
parquet_snappy_multiblock_zstd_and_default_encode :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Build a >64 KiB page payload (spanning multiple Snappy 64 KiB compression blocks) with repetitive and varied strings,
	// signed/unsigned ints, floats, and nulls, and verify Snappy, Zstd, and DEFAULT_ENCODE_OPTIONS round-trip cleanly.
	b := make([dynamic]u8)
	defer delete(b)
	append(&b, '[')
	for i in 0 ..< 4000 {
		if i > 0 { append(&b, ',') }
		append(&b, `{"id":`)
		append_int(&b, i)
		append(&b, `,"svc":"service-name-`)
		append_int(&b, i % 12)
		append(&b, `","u":`)
		append(&b, "18446744073709551610" if i % 2 == 0 else "18446744073709551615")
		append(&b, `,"pad":"abcdefghijklmnopqrstuvwxyz0123456789"}`)
	}
	append(&b, ']')

	jdoc, jerr := json.build(b[:])
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	pq_raw, _, rerr := parquet.write(&jdoc, .Parquet, {}, {codec = .Uncompressed})
	testing.expect_value(t, rerr, nil)
	defer delete(pq_raw)

	for enc in ([?]parquet.Encode_Options{
		{codec = .Snappy},
		{codec = .Snappy, use_dictionary = true, use_delta = true},
		parquet.DEFAULT_ENCODE_OPTIONS,
	}) {
		pq, _, werr := parquet.write(&jdoc, .Parquet, {}, enc)
		testing.expectf(t, werr == nil, "enc=%v werr=%v", enc, werr)
		defer delete(pq)
		testing.expectf(t, len(pq) < len(pq_raw) / 2, "expected %v (%d B) < 50%% of uncompressed (%d B)", enc.codec, len(pq), len(pq_raw))
		testing.expect_value(t, parquet.validate(pq), nil)

		info, ierr := parquet.inspect(pq)
		testing.expect_value(t, ierr, nil)
		defer parquet.inspect_destroy(&info)
		testing.expect_value(t, info.num_rows, i64(4000))
		testing.expect_value(t, len(info.columns), 4)
		testing.expect(t, info.columns[0].has_min && info.columns[0].has_max)
		testing.expect_value(t, info.columns[0].min_value, "0")
		testing.expect_value(t, info.columns[0].max_value, "3999")
		testing.expect(t, info.columns[2].has_min && info.columns[2].has_max)
		testing.expect_value(t, info.columns[2].min_value, "18446744073709551610")
		testing.expect_value(t, info.columns[2].max_value, "18446744073709551615")

		pdoc, berr := parquet.build(pq)
		testing.expect_value(t, berr, nil)
		defer tape.destroy(&pdoc)
		r := tape.Reader{doc = &pdoc}
		last_row, lp := tape.element(r, tape.ROOT, 3999)
		testing.expect_value(t, lp, tape.Presence.Found)
		id_n, _ := tape.member(r, last_row, "id")
		num, nok := tape.node_number(&pdoc, id_n)
		testing.expect(t, nok && num.bits == 3999)
	}

	// Snappy edge cases: <15B payload, overlapping RLE (`off == 1`, `mlen > 64`), and >64 KiB incompressible block.
	edge_buf := make([dynamic]u8, 0, 140 * 1024)
	defer delete(edge_buf)
	append(&edge_buf, `[{"s":"tiny"},{"s":"`)
	for _ in 0 ..< 512 { append(&edge_buf, 'A') }
	append(&edge_buf, `"},{"s":"`)
	state := u32(0x12345678)
	for _ in 0 ..< 70000 {
		state = state * 1664525 + 1013904223
		ch := u8(0x23 + (state >> 26))
		append(&edge_buf, '_' if ch == '\\' else ch)
	}
	append(&edge_buf, `"}]`)
	edoc, ederr := json.build(edge_buf[:])
	testing.expect_value(t, ederr, nil)
	defer tape.destroy(&edoc)
	for codec in ([?]parquet.Compression_Codec{.Snappy, .Zstd}) {
		epq, _, ewerr := parquet.write(&edoc, .Parquet, {}, {codec = codec})
		testing.expect_value(t, ewerr, nil)
		defer delete(epq)
		testing.expect_value(t, parquet.validate(epq), nil)
		epdoc, epberr := parquet.build(epq)
		testing.expect_value(t, epberr, nil)
		defer tape.destroy(&epdoc)
		r := tape.Reader{doc = &epdoc}
		row2, p2 := tape.element(r, tape.ROOT, 2)
		testing.expect_value(t, p2, tape.Presence.Found)
		sn, _ := tape.member(r, row2, "s")
		sv, svok := tape.node_text(&epdoc, sn, nil)
		testing.expect(t, svok && len(sv) == 70000)
	}
}

// `write`, `write_to`, and `marshal` must reject unsupported `Write_Options` with `tape.Bad_Option`.
@(test)
parquet_write_and_marshal_bad_options :: proc(t: ^testing.T) {
	testkit.deadline(t)
	jdoc, jerr := json.build(transmute([]u8)string(`[{"a":1},{"a":2}]`))
	testing.expect_value(t, jerr, nil)
	defer json.destroy(&jdoc)

	// `write` refuses unsupported `indent`, `ascii`, `header`, and `framing`.
	_, _, werr1 := parquet.write(&jdoc, .Parquet, {indent = 2})
	_, is_bo1 := werr1.(tape.Bad_Option)
	testing.expect(t, is_bo1, "write indent should fail with Bad_Option")

	_, _, werr2 := parquet.write(&jdoc, .Parquet, {ascii = true})
	_, is_bo2 := werr2.(tape.Bad_Option)
	testing.expect(t, is_bo2, "write ascii should fail with Bad_Option")

	hdrs := []string{"a"}
	_, _, werr3 := parquet.write(&jdoc, .Parquet, {header = hdrs})
	_, is_bo3 := werr3.(tape.Bad_Option)
	testing.expect(t, is_bo3, "write header should fail with Bad_Option")

	_, _, werr4 := parquet.write(&jdoc, .Parquet, {framing = .Lines})
	_, is_bo4 := werr4.(tape.Bad_Option)
	testing.expect(t, is_bo4, "write framing should fail with Bad_Option")

	// `write_to` enforces the same option check.
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 64)
	defer bytes.buffer_destroy(&buf)
	_, wterr := parquet.write_to(bytes.buffer_to_stream(&buf), &jdoc, .Parquet, {indent = 4})
	_, is_bo5 := wterr.(tape.Bad_Option)
	testing.expect(t, is_bo5, "write_to indent should fail with Bad_Option")

	// `marshal` rejects `.Node` (since it marshals an Odin value, not a tape node) and `.Indent`.
	Row :: struct { a: i64 }
	rows := []Row{{a = 1}}
	_, merr1 := parquet.marshal(&rows, .Parquet, {indent = 2})
	_, is_bo6 := merr1.(tape.Bad_Option)
	testing.expect(t, is_bo6, "marshal indent should fail with Bad_Option")

	_, merr2 := parquet.marshal(&rows, .Parquet, {node = 1})
	_, is_bo7 := merr2.(tape.Bad_Option)
	testing.expect(t, is_bo7, "marshal node should fail with Bad_Option")
}

// `parquet.write` handles `doc.format == nil` and huge `enc.row_group_rows` without crashing or overflowing.
@(test)
parquet_write_nil_format_and_huge_rg_rows :: proc(t: ^testing.T) {
	testkit.deadline(t)
	jdoc, jerr := json.build(transmute([]u8)string(`[{"a":1,"b":"hi"},{"a":2,"b":"yo"}]`))
	testing.expect_value(t, jerr, nil)
	defer json.destroy(&jdoc)

	// Huge `row_group_rows = max(int)` must not overflow `n_rgs` calculation.
	pq1, _, werr1 := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = max(int)})
	testing.expect_value(t, werr1, nil)
	defer delete(pq1)
	testing.expect_value(t, parquet.validate(pq1), nil)

	// Document with `doc.format == nil` must refuse cleanly instead of nil-dereferencing.
	sdoc, sjerr := json.build(transmute([]u8)string(`[{"s":"ok","b":true}]`))
	testing.expect_value(t, sjerr, nil)
	defer json.destroy(&sdoc)
	saved_fmt := sdoc.format
	sdoc.format = nil
	_, _, werr2 := parquet.write(&sdoc)
	sdoc.format = saved_fmt
	testing.expect(t, werr2 != nil, "expected error when doc.format == nil")
}

// `.Lz4_Raw` codec round-trips an all-null column cleanly.
@(test)
parquet_lz4_raw_all_null_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	jdoc, jerr := json.build(transmute([]u8)string(`[{"a":null},{"a":null}]`))
	testing.expect_value(t, jerr, nil)
	defer json.destroy(&jdoc)

	pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {codec = .Lz4_Raw})
	testing.expect_value(t, werr, nil)
	defer delete(pq)

	testing.expect_value(t, parquet.validate(pq), nil)
	doc, berr := parquet.build(pq)
	testing.expect_value(t, berr, nil)
	defer parquet.destroy(&doc)
	r := tape.Reader{doc = &doc}
	row0, p0 := tape.element(r, tape.ROOT, 0)
	testing.expect_value(t, p0, tape.Presence.Found)
	v0, vp0 := tape.member(r, row0, "a")
	testing.expect_value(t, vp0, tape.Presence.Found)
	testing.expect_value(t, doc.nodes[v0].kind, tape.Kind.Null)
}

// Pyarrow/liblz4 emits a 1-byte `{0x00}` block when compressing 0-byte all-null `LZ4_RAW`
// Dictionary_Page and Data_Page_V2 payloads; accept `{0x00}` and reject `{0x01}`.
@(test)
parquet_lz4_raw_pyarrow_empty_one_byte_block :: proc(t: ^testing.T) {
	testkit.deadline(t)
	build_lz4_all_null :: proc(dict_payload, v2_vals_payload: []u8) -> []u8 {
		schema := []parquet.Schema_Element{
			{name = "schema", repetition = .None, converted = .None, num_children = 1, has_children = true},
			{name = "x", has_type = true, phys_type = .Int32, repetition = .Optional, converted = .None},
		}
		pages := make([dynamic]u8)
		defer delete(pages)

		// Dictionary_Page: uncomp = 0, comp = len(dict_payload), num_values = 0.
		dict_rel := i64(len(pages))
		{
			last := i16(0)
			tw_i32(&pages, &last, 1, i32(parquet.Page_Type.Dictionary_Page))
			tw_i32(&pages, &last, 2, 0)
			tw_i32(&pages, &last, 3, i32(len(dict_payload)))
			tw_fh(&pages, &last, 7, 12)
			dl := i16(0)
			tw_i32(&pages, &dl, 1, 0)
			tw_i32(&pages, &dl, 2, i32(parquet.Encoding.Plain))
			append(&pages, 0, 0)
			append(&pages, ..dict_payload)
		}

		// Data_Page_V2: 2 all-null values, def_levels = RLE [0, 0], vals uncomp = 0, comp = len(v2_vals_payload).
		data_rel := i64(len(pages))
		defs := [2]u32{0, 0}
		def_bytes := make_rle_u32(defs[:], 1)
		defer delete(def_bytes)
		{
			last := i16(0)
			tw_i32(&pages, &last, 1, i32(parquet.Page_Type.Data_Page_V2))
			tw_i32(&pages, &last, 2, i32(len(def_bytes)))
			tw_i32(&pages, &last, 3, i32(len(def_bytes) + len(v2_vals_payload)))
			tw_fh(&pages, &last, 8, 12)
			dl := i16(0)
			tw_i32(&pages, &dl, 1, 2)
			tw_i32(&pages, &dl, 2, 2)
			tw_i32(&pages, &dl, 3, 2)
			tw_i32(&pages, &dl, 4, i32(parquet.Encoding.Rle_Dictionary))
			tw_i32(&pages, &dl, 5, i32(len(def_bytes)))
			tw_i32(&pages, &dl, 6, 0)
			tw_bool(&pages, &dl, 7, true)
			append(&pages, 0, 0)
			append(&pages, ..def_bytes)
			append(&pages, ..v2_vals_payload)
		}

		chunks := [1]Raw_Column_Spec{{
			elem       = schema[1],
			path       = {"x"},
			codec      = .Lz4_Raw,
			num_values = 2,
			pages      = pages[:],
			has_dict   = true,
			dict_rel   = dict_rel,
			data_rel   = data_rel,
		}}
		return assemble_parquet_file(schema, 2, chunks[:])
	}

	z0 := [1]u8{0x00}
	z1 := [1]u8{0x01}

	// Valid pyarrow 1-byte `{0x00}` empty blocks in both Dictionary_Page and Data_Page_V2.
	pq_ok := build_lz4_all_null(z0[:], z0[:])
	defer delete(pq_ok)
	testing.expect_value(t, parquet.validate(pq_ok), nil)
	doc, berr := parquet.build(pq_ok)
	testing.expect_value(t, berr, nil)
	defer parquet.destroy(&doc)
	jout, _, jerr := json.write(&doc)
	testing.expect_value(t, jerr, nil)
	defer delete(jout)
	testing.expect_value(t, string(jout), `[{"x":null},{"x":null}]`)

	// Negative: `{0x01}` in Dictionary_Page must fail.
	pq_bad_dict := build_lz4_all_null(z1[:], z0[:])
	defer delete(pq_bad_dict)
	testing.expect(t, parquet.validate(pq_bad_dict) != nil)
	_, bad_d_err := parquet.build(pq_bad_dict)
	testing.expect(t, bad_d_err != nil)

	// Negative: `{0x01}` in Data_Page_V2 must fail.
	pq_bad_v2 := build_lz4_all_null(z0[:], z1[:])
	defer delete(pq_bad_v2)
	testing.expect(t, parquet.validate(pq_bad_v2) != nil)
	_, bad_v2_err := parquet.build(pq_bad_v2)
	testing.expect(t, bad_v2_err != nil)
}

// `validate`, `build`, `scan`, `write`, and `from_rules_description` return `Out_Of_Memory` cleanly under `nil_allocator`.
@(test)
parquet_nil_allocator_oom_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)
	jdoc, jerr := json.build(transmute([]u8)string(`[{"id":1,"name":"alice"},{"id":2,"name":"bob"}]`))
	testing.expect_value(t, jerr, nil)
	defer json.destroy(&jdoc)
	pq, _, werr := parquet.write(&jdoc)
	testing.expect_value(t, werr, nil)
	defer delete(pq)

	nil_alloc := runtime.nil_allocator()
	testing.expect(t, parquet.validate(pq, .Parquet, {}, nil_alloc) != nil, "validate OOM")
	_, berr := parquet.build(pq, .Parquet, {}, nil_alloc)
	testing.expect(t, berr != nil, "build OOM")

	dem, derr := tape.demand_of({{tape.All{}, tape.Name("id")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)
	_, serr := parquet.scan(pq, &dem, .Parquet, {}, {}, nil_alloc)
	testing.expect(t, serr != nil, "scan OOM")

	_, _, woerr := parquet.write(&jdoc, .Parquet, {}, {}, nil_alloc)
	testing.expect(t, woerr != nil, "write OOM")

	schema := []parquet.Schema_Element{
		{name = "schema", num_children = 2, has_children = true},
		{name = "id", phys_type = .Int64, has_type = true, repetition = .Required},
		{name = "label", phys_type = .Byte_Array, has_type = true, repetition = .Optional, converted = .Utf8},
	}
	desc, desc_err := parquet.to_rules_description(schema)
	testing.expect_value(t, desc_err, nil)
	defer rules.description_destroy(&desc)

	elems, ferr := parquet.from_rules_description(&desc, nil_alloc)
	testing.expect(t, ferr == .Out_Of_Memory && elems == nil, "expected OOM error from from_rules_description")
}

@(private = "file")
skip_compact_uvarint :: proc(buf: []u8, pos: ^int) -> bool {
	for {
		if pos^ >= len(buf) { return false }
		b := buf[pos^]
		pos^ += 1
		if b & 0x80 == 0 { return true }
	}
}

@(private = "file")
read_compact_uvarint :: proc(buf: []u8, pos: ^int) -> (v: int, ok: bool) {
	shift := uint(0)
	for {
		if pos^ >= len(buf) || shift > 28 { return 0, false }
		b := buf[pos^]
		pos^ += 1
		v |= int(b & 0x7F) << shift
		if b & 0x80 == 0 { return v, true }
		shift += 7
	}
}

// Advances `pos` past one Thrift compact-protocol value (used to locate a page's payload).
@(private = "file")
skip_compact_value :: proc(buf: []u8, pos: ^int, typ: u8) -> bool {
	switch typ {
	case 1, 2: // BOOLEAN: the value lives in the field header
		return true
	case 3: // BYTE
		pos^ += 1
	case 4, 5, 6: // I16, I32, I64
		if !skip_compact_uvarint(buf, pos) { return false }
	case 7: // DOUBLE
		pos^ += 8
	case 8: // BINARY
		n, ok := read_compact_uvarint(buf, pos)
		if !ok { return false }
		pos^ += n
	case 9, 10: // LIST, SET
		if pos^ >= len(buf) { return false }
		hdr := buf[pos^]
		pos^ += 1
		n := int(hdr >> 4)
		if n == 15 {
			m, ok := read_compact_uvarint(buf, pos)
			if !ok { return false }
			n = m
		}
		for _ in 0 ..< n {
			if !skip_compact_value(buf, pos, hdr & 0x0F) { return false }
		}
	case 11: // MAP
		n, ok := read_compact_uvarint(buf, pos)
		if !ok { return false }
		if n == 0 { return true }
		if pos^ >= len(buf) { return false }
		kv := buf[pos^]
		pos^ += 1
		for _ in 0 ..< n {
			if !skip_compact_value(buf, pos, kv >> 4) { return false }
			if !skip_compact_value(buf, pos, kv & 0x0F) { return false }
		}
	case 12: // STRUCT
		for {
			if pos^ >= len(buf) { return false }
			b := buf[pos^]
			pos^ += 1
			if b == 0 { return true }
			if b >> 4 == 0 && !skip_compact_uvarint(buf, pos) { return false }
			if !skip_compact_value(buf, pos, b & 0x0F) { return false }
		}
	case:
		return false
	}
	return pos^ <= len(buf)
}

// A one-entry dictionary must still encode its indices with bit width >= 1: DuckDB and Arrow reject a
// zero-width RLE_DICTIONARY stream, which carries no RLE/bit-packed payload at all. Our own reader
// tolerates it, so inspect the data page directly instead of only round-tripping.
@(test)
parquet_constant_column_dictionary_stream_is_non_empty :: proc(t: ^testing.T) {
	testkit.deadline(t)
	for src in ([?]string{
		`[{"s":"z"},{"s":"z"}]`, // constant non-empty string
		`[{"s":""},{"s":""}]`,   // constant empty string
		`[{"n":7},{"n":7}]`,     // constant number
	}) {
		jdoc, jerr := json.build(transmute([]u8)src)
		testing.expectf(t, jerr == nil, "src=%s jerr=%v", src, jerr)
		defer tape.destroy(&jdoc)

		pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {codec = .Uncompressed, use_dictionary = true})
		testing.expectf(t, werr == nil, "src=%s werr=%v", src, werr)
		defer delete(pq)

		pdoc, berr := parquet.build(pq)
		testing.expectf(t, berr == nil, "src=%s berr=%v", src, berr)
		defer tape.destroy(&pdoc)

		info, ierr := parquet.inspect(pq)
		testing.expectf(t, ierr == nil, "src=%s ierr=%v", src, ierr)
		defer parquet.inspect_destroy(&info)
		testing.expect_value(t, len(info.row_groups), 1)
		col := info.row_groups[0].columns[0]

		pos := int(col.data_page_offset)
		testing.expect(t, skip_compact_value(pq, &pos, 12)) // PageHeader struct
		// Skip the v1 repetition/definition levels, which precede the encoded values.
		for max_level in ([?]u32{info.columns[0].max_rep, info.columns[0].max_def}) {
			if max_level == 0 { continue }
			testing.expect(t, pos + 4 <= len(pq))
			n := int(intrinsics.unaligned_load((^u32le)(&pq[pos])))
			pos += 4 + n
		}
		testing.expect(t, pos + 1 <= len(pq))

		footer_len := int(intrinsics.unaligned_load((^u32le)(&pq[len(pq) - 8])))
		footer_start := len(pq) - 8 - footer_len
		bw := pq[pos]
		testing.expectf(t, bw >= 1, "src=%s dictionary index bit width = %d", src, bw)
		testing.expectf(t, pos + 1 < footer_start, "src=%s dictionary index stream is empty", src)
	}
}

// Sink state for the agg-scan stats test below.
Agg_Scan_Sink :: struct {
	rows:    int,
	batches: int,
}

agg_scan_sink :: proc(ctx: rawptr, batch: ^tape.Column_Batch) -> bool {
	sc := (^Agg_Scan_Sink)(ctx)
	sc.rows += batch.nrows
	sc.batches += 1
	return true
}

// The fused scan reports stats covering every delivered row.
@(test)
parquet_agg_scan_stats :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [dynamic]u8
	append(&buf, '[')
	for i in 0 ..< 90 {
		if i > 0 { append(&buf, ',') }
		cat := "alpha" if i % 3 == 0 else ("beta" if i % 3 == 1 else "gamma")
		pre := `{"cat":"`
		mid := `","v":`
		append(&buf, ..transmute([]u8)pre)
		append(&buf, ..transmute([]u8)cat)
		append(&buf, ..transmute([]u8)mid)
		append_int(&buf, i)
		append(&buf, '}')
	}
	append(&buf, ']')
	defer delete(buf)
	jdoc, jerr := json.build(buf[:])
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 30, codec = .Uncompressed, use_dictionary = true})
	testing.expect_value(t, werr, nil)
	defer delete(pq)

	sc: Agg_Scan_Sink
	stats: parquet.Agg_Scan_Stats
	cols := []tape.Batch_Col{{name = "cat"}, {name = "v"}}
	handled, aerr := parquet.agg_scan_rgs(pq, 0, 3, nil, .Parquet, {}, cols, agg_scan_sink, &sc, context.allocator, &stats)
	testing.expect_value(t, aerr, nil)
	testing.expect(t, handled, "agg scan must handle a flat dict-encoded file")
	testing.expect_value(t, sc.rows, 90)
	testing.expect_value(t, sc.batches, 3)
	testing.expect_value(t, stats.total_rows, u64(90))
	testing.expect_value(t, stats.bytes_pruned, u64(0))
}

@(private = "file")
append_int :: proc(buf: ^[dynamic]u8, v: int) {
	digits: [20]u8
	k := len(digits)
	x := v
	for {
		k -= 1
		digits[k] = u8('0' + x % 10)
		x /= 10
		if x == 0 { break }
	}
	append(buf, ..digits[k:])
}

@(private = "file")
pq_readback_json :: proc(t: ^testing.T, pq: []u8) -> string {
	testing.expect_value(t, parquet.validate(pq), nil)
	pdoc, berr := parquet.build(pq)
	testing.expectf(t, berr == nil, "parquet rebuild failed: %v", berr)
	defer tape.destroy(&pdoc)
	out_json, _, jwerr := json.write(&pdoc)
	testing.expect_value(t, jwerr, nil)
	defer delete(out_json)
	out := make([]u8, len(out_json))
	copy(out, out_json)
	return string(out)
}

// Buffered-vs-streamed parity through the prescan stream writer: widening,
// neg+u64 promotion, late/gone columns, and all-null columns must read back
// byte-identically to the buffered whole-table writer.
@(test)
parquet_prescan_streamed_vs_buffered_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		name:     string,
		chunk1:   string,
		chunk2:   string,
		combined: string,
	}
	cases := [?]Case{
		{name = "widening", chunk1 = `[{"v":1},{"v":2}]`, chunk2 = `[{"v":1.5}]`, combined = `[{"v":1},{"v":2},{"v":1.5}]`},
		{name = "neg_u64", chunk1 = `[{"v":-1}]`, chunk2 = `[{"v":18446744073709551615}]`, combined = `[{"v":-1},{"v":18446744073709551615}]`},
		{name = "u64", chunk1 = `[{"v":9223372036854775808}]`, chunk2 = `[{"v":5}]`, combined = `[{"v":9223372036854775808},{"v":5}]`},
		{name = "late_gone", chunk1 = `[{"a":1,"b":"x"},{"a":2,"b":"y"}]`, chunk2 = `[{"a":3,"c":true}]`, combined = `[{"a":1,"b":"x"},{"a":2,"b":"y"},{"a":3,"c":true}]`},
		{name = "all_null", chunk1 = `[{"a":1,"n":null}]`, chunk2 = `[{"a":2,"n":null}]`, combined = `[{"a":1,"n":null},{"a":2,"n":null}]`},
		{name = "nulls", chunk1 = `[{"a":1,"b":10},{"a":null,"b":20}]`, chunk2 = `[{"a":3,"b":null}]`, combined = `[{"a":1,"b":10},{"a":null,"b":20},{"a":3,"b":null}]`},
	}
	for c in cases {
		d1, e1 := json.build(transmute([]u8)c.chunk1)
		testing.expect_value(t, e1, nil)
		defer tape.destroy(&d1)
		d2, e2 := json.build(transmute([]u8)c.chunk2)
		testing.expect_value(t, e2, nil)
		defer tape.destroy(&d2)
		dall, e3 := json.build(transmute([]u8)c.combined)
		testing.expect_value(t, e3, nil)
		defer tape.destroy(&dall)

		bpq, _, bwerr := parquet.write(&dall, .Parquet, {}, parquet.DEFAULT_ENCODE_OPTIONS)
		testing.expectf(t, bwerr == nil, "%s buffered write: %v", c.name, bwerr)
		defer delete(bpq)
		want := pq_readback_json(t, bpq)
		defer delete(transmute([]u8)want)

		acc: parquet.Schema_Accum
		parquet.schema_accum_init(&acc, context.allocator)
		testing.expectf(t, parquet.schema_accum_add(&acc, &d1, tape.ROOT), "%s prescan chunk1", c.name)
		testing.expectf(t, parquet.schema_accum_add(&acc, &d2, tape.ROOT), "%s prescan chunk2", c.name)
		inferred := parquet.schema_accum_finish(&acc)
		defer parquet.destroy_stream_schema(&inferred)

		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 1024, context.allocator)
		defer bytes.buffer_destroy(&buf)
		sw: parquet.Stream_Writer
		enc := parquet.DEFAULT_ENCODE_OPTIONS
		enc.row_group_rows = 2
		ok, werr := parquet.stream_writer_begin_inferred(&sw, bytes.buffer_to_stream(&buf), {}, enc, &inferred, context.allocator)
		testing.expectf(t, ok && werr == nil, "%s stream begin ok=%v err=%v", c.name, ok, werr)
		defer parquet.stream_writer_destroy(&sw)
		testing.expect_value(t, parquet.stream_writer_write_doc(&sw, &d1, tape.ROOT), nil)
		testing.expect_value(t, parquet.stream_writer_write_doc(&sw, &d2, tape.ROOT), nil)
		testing.expect_value(t, parquet.stream_writer_finish(&sw), nil)
		got := pq_readback_json(t, bytes.buffer_to_bytes(&buf))
		defer delete(transmute([]u8)got)
		testing.expectf(t, got == want, "%s streamed=%s buffered=%s", c.name, got, want)
	}

	// Duplicate keys under each build policy must resolve identically in
	// the buffered writer and the streamed prescan gather.
	dup_src := `[{"a":1,"a":3},{"a":2,"a":4}]`
	for pol in ([?]tape.Duplicates{.First, .Last, .Group, .All}) {
		d1, e1 := json.build(transmute([]u8)dup_src, .Json, {dups = pol})
		testing.expect_value(t, e1, nil)
		defer tape.destroy(&d1)
		bpq, _, bwerr := parquet.write(&d1, .Parquet, {}, parquet.DEFAULT_ENCODE_OPTIONS)
		testing.expectf(t, bwerr == nil, "dups=%v buffered write: %v", pol, bwerr)
		defer delete(bpq)
		want := pq_readback_json(t, bpq)
		defer delete(transmute([]u8)want)

		acc: parquet.Schema_Accum
		parquet.schema_accum_init(&acc, context.allocator)
		testing.expect(t, parquet.schema_accum_add(&acc, &d1, tape.ROOT))
		inferred := parquet.schema_accum_finish(&acc)
		defer parquet.destroy_stream_schema(&inferred)
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 1024, context.allocator)
		defer bytes.buffer_destroy(&buf)
		sw: parquet.Stream_Writer
		ok, werr := parquet.stream_writer_begin_inferred(&sw, bytes.buffer_to_stream(&buf), {}, parquet.DEFAULT_ENCODE_OPTIONS, &inferred, context.allocator)
		testing.expectf(t, ok && werr == nil, "dups=%v stream begin ok=%v err=%v", pol, ok, werr)
		defer parquet.stream_writer_destroy(&sw)
		testing.expect_value(t, parquet.stream_writer_write_doc(&sw, &d1, tape.ROOT), nil)
		testing.expect_value(t, parquet.stream_writer_finish(&sw), nil)
		got := pq_readback_json(t, bytes.buffer_to_bytes(&buf))
		defer delete(transmute([]u8)got)
		testing.expectf(t, got == want, "dups=%v streamed=%s buffered=%s", pol, got, want)
	}

	// Tabular (CSV) document through the prescan stream writer.
	csv_src := "a,b\n1,x\n2,y\n"
	cdoc, cerr := dsv.build(transmute([]u8)csv_src, .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect_value(t, cerr, nil)
	defer tape.destroy(&cdoc)
	bpq2, _, bwerr2 := parquet.write(&cdoc, .Parquet, {}, parquet.DEFAULT_ENCODE_OPTIONS)
	testing.expect_value(t, bwerr2, nil)
	defer delete(bpq2)
	want2 := pq_readback_json(t, bpq2)
	defer delete(transmute([]u8)want2)
	acc2: parquet.Schema_Accum
	parquet.schema_accum_init(&acc2, context.allocator)
	testing.expect(t, parquet.schema_accum_add(&acc2, &cdoc, tape.ROOT), "csv prescan")
	inferred2 := parquet.schema_accum_finish(&acc2)
	defer parquet.destroy_stream_schema(&inferred2)
	buf2: bytes.Buffer
	bytes.buffer_init_allocator(&buf2, 0, 1024, context.allocator)
	defer bytes.buffer_destroy(&buf2)
	sw2: parquet.Stream_Writer
	ok2, werr2 := parquet.stream_writer_begin_inferred(&sw2, bytes.buffer_to_stream(&buf2), {}, parquet.DEFAULT_ENCODE_OPTIONS, &inferred2, context.allocator)
	testing.expectf(t, ok2 && werr2 == nil, "csv stream begin ok=%v err=%v", ok2, werr2)
	defer parquet.stream_writer_destroy(&sw2)
	testing.expect_value(t, parquet.stream_writer_write_doc(&sw2, &cdoc, tape.ROOT), nil)
	testing.expect_value(t, parquet.stream_writer_finish(&sw2), nil)
	got2 := pq_readback_json(t, bytes.buffer_to_bytes(&buf2))
	defer delete(transmute([]u8)got2)
	testing.expectf(t, got2 == want2, "csv streamed=%s buffered=%s", got2, want2)
}

// Mixed-type duplicate values: only the policy-selected occurrence may
// widen the schema (int+float, neg+u64) in both the prescan and the
// buffered writer; streamed and buffered readbacks must agree.
@(test)
parquet_prescan_dup_mixed_type_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	Case :: struct {
		name: string,
		src:  string,
	}
	cases := [?]Case{
		{name = "int_float", src = `[{"a":1,"a":2.5},{"a":3,"a":4.5}]`},
		{name = "float_int", src = `[{"a":2.5,"a":1},{"a":4.5,"a":3}]`},
		{name = "neg_u64", src = `[{"a":-1,"a":18446744073709551615},{"a":-2,"a":9223372036854775808}]`},
		{name = "u64_neg", src = `[{"a":18446744073709551615,"a":-1},{"a":9223372036854775808,"a":-2}]`},
	}
	for pol in ([?]tape.Duplicates{.First, .Group, .Last}) {
		for c in cases {
			d1, e1 := json.build(transmute([]u8)c.src, .Json, {dups = pol})
			testing.expect_value(t, e1, nil)
			defer tape.destroy(&d1)

			bpq, _, bwerr := parquet.write(&d1, .Parquet, {}, parquet.DEFAULT_ENCODE_OPTIONS)
			testing.expectf(t, bwerr == nil, "%s dups=%v buffered write: %v", c.name, pol, bwerr)
			defer delete(bpq)
			want := pq_readback_json(t, bpq)
			defer delete(transmute([]u8)want)

			acc: parquet.Schema_Accum
			parquet.schema_accum_init(&acc, context.allocator)
			testing.expectf(t, parquet.schema_accum_add(&acc, &d1, tape.ROOT), "%s dups=%v prescan", c.name, pol)
			inferred := parquet.schema_accum_finish(&acc)
			defer parquet.destroy_stream_schema(&inferred)
			buf: bytes.Buffer
			bytes.buffer_init_allocator(&buf, 0, 1024, context.allocator)
			defer bytes.buffer_destroy(&buf)
			sw: parquet.Stream_Writer
			ok, werr := parquet.stream_writer_begin_inferred(&sw, bytes.buffer_to_stream(&buf), {}, parquet.DEFAULT_ENCODE_OPTIONS, &inferred, context.allocator)
			testing.expectf(t, ok && werr == nil, "%s dups=%v stream begin ok=%v err=%v", c.name, pol, ok, werr)
			defer parquet.stream_writer_destroy(&sw)
			testing.expect_value(t, parquet.stream_writer_write_doc(&sw, &d1, tape.ROOT), nil)
			testing.expect_value(t, parquet.stream_writer_finish(&sw), nil)
			got := pq_readback_json(t, bytes.buffer_to_bytes(&buf))
			defer delete(transmute([]u8)got)
			testing.expectf(t, got == want, "%s dups=%v streamed=%s buffered=%s", c.name, pol, got, want)
		}
	}
}

@(test)
parquet_stream_writer_tracking_allocator_and_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Distinct Tracking_Allocator (not context.allocator) catches wrong-allocator delete() and schema_accum_finish shrink/empty leak.
	{
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		talloc := mem.tracking_allocator(&track)

		// Empty accumulator must free backing buffer and refuse begin cleanly.
		empty_acc: parquet.Schema_Accum
		parquet.schema_accum_init(&empty_acc, talloc)
		empty_cols := parquet.schema_accum_finish(&empty_acc)
		ebuf: bytes.Buffer
		bytes.buffer_init_allocator(&ebuf, 0, 64, talloc)
		esw: parquet.Stream_Writer
		eok, eerr := parquet.stream_writer_begin_inferred(&esw, bytes.buffer_to_stream(&ebuf), {}, parquet.DEFAULT_ENCODE_OPTIONS, &empty_cols, talloc)
		testing.expect(t, !eok && eerr == nil)
		parquet.destroy_stream_schema(&empty_cols)
		bytes.buffer_destroy(&ebuf)

		// Non-empty object-row stream (exercises stream_write_object_rows with distinct allocator).
		d1, e1 := json.build(transmute([]u8)string(`[{"a":1,"b":"x"},{"a":2,"b":null}]`), .Json, {}, talloc)
		testing.expect_value(t, e1, nil)
		acc: parquet.Schema_Accum
		parquet.schema_accum_init(&acc, talloc)
		testing.expect(t, parquet.schema_accum_add(&acc, &d1, tape.ROOT))
		inferred := parquet.schema_accum_finish(&acc)

		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 256, talloc)
		sw: parquet.Stream_Writer
		ok, werr := parquet.stream_writer_begin_inferred(&sw, bytes.buffer_to_stream(&buf), {}, parquet.DEFAULT_ENCODE_OPTIONS, &inferred, talloc)
		testing.expectf(t, ok && werr == nil, "begin ok=%v err=%v", ok, werr)
		parquet.destroy_stream_schema(&inferred)
		testing.expect_value(t, parquet.stream_writer_write_doc(&sw, &d1, tape.ROOT), nil)
		testing.expect_value(t, parquet.stream_writer_finish(&sw), nil)
		got := pq_readback_json(t, bytes.buffer_to_bytes(&buf))
		testing.expect_value(t, got, `[{"a":1,"b":"x"},{"a":2,"b":null}]`)
		delete(transmute([]u8)got)
		parquet.stream_writer_destroy(&sw)
		bytes.buffer_destroy(&buf)
		tape.destroy(&d1)

		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
			"parquet stream distinct allocator leaked: allocs=%d bad_frees=%d", len(track.allocation_map), len(track.bad_free_array))
	}

	// 2. `.Plain` strings from YAML through Parquet stream writer.
	{
		ydoc, yerr := yaml.build(transmute([]u8)string("- k: hello\n- k: world\n"), .Yaml_1_2)
		testing.expect_value(t, yerr, nil)
		defer tape.destroy(&ydoc)
		acc: parquet.Schema_Accum
		parquet.schema_accum_init(&acc, context.allocator)
		testing.expect(t, parquet.schema_accum_add(&acc, &ydoc, tape.ROOT))
		inferred := parquet.schema_accum_finish(&acc)
		defer parquet.destroy_stream_schema(&inferred)
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 256, context.allocator)
		defer bytes.buffer_destroy(&buf)
		sw: parquet.Stream_Writer
		ok, werr := parquet.stream_writer_begin_inferred(&sw, bytes.buffer_to_stream(&buf), {}, parquet.DEFAULT_ENCODE_OPTIONS, &inferred, context.allocator)
		testing.expectf(t, ok && werr == nil, "yaml plain begin ok=%v err=%v", ok, werr)
		defer parquet.stream_writer_destroy(&sw)
		testing.expect_value(t, parquet.stream_writer_write_doc(&sw, &ydoc, tape.ROOT), nil)
		testing.expect_value(t, parquet.stream_writer_finish(&sw), nil)
		got := pq_readback_json(t, bytes.buffer_to_bytes(&buf))
		defer delete(transmute([]u8)got)
		testing.expect_value(t, got, `[{"k":"hello"},{"k":"world"}]`)
	}

	// 3. Cross-chunk date + plain JSON string demotion.
	{
		ydoc, yerr := yaml.build(transmute([]u8)string("- d: 2026-01-15\n"), .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		testing.expect_value(t, yerr, nil)
		defer tape.destroy(&ydoc)
		testing.expect(t, .Dates in ydoc.flags)
		jdoc, jerr := json.build(transmute([]u8)string(`[{"d":"not-a-date"}]`))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)

		acc: parquet.Schema_Accum
		parquet.schema_accum_init(&acc, context.allocator)
		testing.expect(t, parquet.schema_accum_add(&acc, &ydoc, tape.ROOT))
		testing.expect(t, parquet.schema_accum_add(&acc, &jdoc, tape.ROOT))
		inferred := parquet.schema_accum_finish(&acc)
		defer parquet.destroy_stream_schema(&inferred)
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 256, context.allocator)
		defer bytes.buffer_destroy(&buf)
		sw: parquet.Stream_Writer
		ok, werr := parquet.stream_writer_begin_inferred(&sw, bytes.buffer_to_stream(&buf), {}, parquet.DEFAULT_ENCODE_OPTIONS, &inferred, context.allocator)
		testing.expectf(t, ok && werr == nil, "demote begin ok=%v err=%v", ok, werr)
		defer parquet.stream_writer_destroy(&sw)
		testing.expect_value(t, parquet.stream_writer_write_doc(&sw, &ydoc, tape.ROOT), nil)
		testing.expect_value(t, parquet.stream_writer_write_doc(&sw, &jdoc, tape.ROOT), nil)
		testing.expect_value(t, parquet.stream_writer_finish(&sw), nil)
		elems, serr := parquet.extract_schema(bytes.buffer_to_bytes(&buf))
		testing.expect_value(t, serr, nil)
		defer parquet.destroy_schema_elements(elems)
		testing.expect_value(t, len(elems), 2)
		if len(elems) == 2 {
			testing.expect_value(t, elems[1].phys_type, parquet.Physical_Type.Byte_Array)
			testing.expect_value(t, elems[1].logical.kind, parquet.Logical_Kind.String)
		}
		got := pq_readback_json(t, bytes.buffer_to_bytes(&buf))
		defer delete(transmute([]u8)got)
		testing.expect_value(t, got, `[{"d":"2026-01-15"},{"d":"not-a-date"}]`)
	}

	// 4. Subset-column tabular chunks (missing optional column in chunk 2).
	{
		c1, e1 := dsv.build(transmute([]u8)string("a,b\n1,x\n"), .Csv, {format = tape.Dsv_Options{infer = true}})
		testing.expect_value(t, e1, nil)
		defer tape.destroy(&c1)
		c2, e2 := dsv.build(transmute([]u8)string("a\n2\n"), .Csv, {format = tape.Dsv_Options{infer = true}})
		testing.expect_value(t, e2, nil)
		defer tape.destroy(&c2)

		acc: parquet.Schema_Accum
		parquet.schema_accum_init(&acc, context.allocator)
		testing.expect(t, parquet.schema_accum_add(&acc, &c1, tape.ROOT))
		testing.expect(t, parquet.schema_accum_add(&acc, &c2, tape.ROOT))
		inferred := parquet.schema_accum_finish(&acc)
		defer parquet.destroy_stream_schema(&inferred)
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 256, context.allocator)
		defer bytes.buffer_destroy(&buf)
		sw: parquet.Stream_Writer
		ok, werr := parquet.stream_writer_begin_inferred(&sw, bytes.buffer_to_stream(&buf), {}, parquet.DEFAULT_ENCODE_OPTIONS, &inferred, context.allocator)
		testing.expectf(t, ok && werr == nil, "subset csv begin ok=%v err=%v", ok, werr)
		defer parquet.stream_writer_destroy(&sw)
		testing.expect_value(t, parquet.stream_writer_write_doc(&sw, &c1, tape.ROOT), nil)
		testing.expect_value(t, parquet.stream_writer_write_doc(&sw, &c2, tape.ROOT), nil)
		testing.expect_value(t, parquet.stream_writer_finish(&sw), nil)
		got := pq_readback_json(t, bytes.buffer_to_bytes(&buf))
		defer delete(transmute([]u8)got)
		testing.expect_value(t, got, `[{"a":1,"b":"x"},{"a":2,"b":null}]`)
	}

	// 5. Escaped date strings in stream_value_fits (valid accepted, invalid refused).
	{
		ydoc, yerr := yaml.build(transmute([]u8)string("- d: 2026-01-15\n"), .Yaml_1_2, {format = tape.Yaml_Options{dialect = .Yaml_1_1}})
		testing.expect_value(t, yerr, nil)
		defer tape.destroy(&ydoc)
		esc_ok, eok := json.build(transmute([]u8)string(`[{"d":"2026-\u00301-16"}]`))
		testing.expect_value(t, eok, nil)
		defer tape.destroy(&esc_ok)
		esc_bad, ebad := json.build(transmute([]u8)string(`[{"d":"not-\u0061-date"}]`))
		testing.expect_value(t, ebad, nil)
		defer tape.destroy(&esc_bad)

		acc: parquet.Schema_Accum
		parquet.schema_accum_init(&acc, context.allocator)
		testing.expect(t, parquet.schema_accum_add(&acc, &ydoc, tape.ROOT))
		inferred := parquet.schema_accum_finish(&acc)
		defer parquet.destroy_stream_schema(&inferred)
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 256, context.allocator)
		defer bytes.buffer_destroy(&buf)
		sw: parquet.Stream_Writer
		ok, werr := parquet.stream_writer_begin_inferred(&sw, bytes.buffer_to_stream(&buf), {}, parquet.DEFAULT_ENCODE_OPTIONS, &inferred, context.allocator)
		testing.expectf(t, ok && werr == nil, "esc date begin ok=%v err=%v", ok, werr)
		defer parquet.stream_writer_destroy(&sw)
		testing.expect_value(t, parquet.stream_writer_write_doc(&sw, &esc_ok, tape.ROOT), nil)
		_, is_ref := parquet.stream_writer_write_doc(&sw, &esc_bad, tape.ROOT).(ops_write.Refused)
		testing.expect(t, is_ref, "invalid escaped date must be refused")
	}

	// 6. Int32 overflow in stream_value_fits + nil sink + nil doc guard.
	{
		dnull, en := json.build(transmute([]u8)string(`[{"n":null}]`))
		testing.expect_value(t, en, nil)
		defer tape.destroy(&dnull)
		dbig, eb := json.build(transmute([]u8)string(`[{"n":3000000000}]`))
		testing.expect_value(t, eb, nil)
		defer tape.destroy(&dbig)
		dfit, ef := json.build(transmute([]u8)string(`[{"n":42}]`))
		testing.expect_value(t, ef, nil)
		defer tape.destroy(&dfit)

		// Nil sink rejected (schema stays caller-owned on failure).
		acc_nil: parquet.Schema_Accum
		parquet.schema_accum_init(&acc_nil, context.allocator)
		testing.expect(t, parquet.schema_accum_add(&acc_nil, &dnull, tape.ROOT))
		sc_nil := parquet.schema_accum_finish(&acc_nil)
		defer parquet.destroy_stream_schema(&sc_nil)
		sw_nil: parquet.Stream_Writer
		ok_nil, err_nil := parquet.stream_writer_begin_inferred(&sw_nil, io.Writer{}, {}, parquet.DEFAULT_ENCODE_OPTIONS, &sc_nil, context.allocator)
		parquet.stream_writer_destroy(&sw_nil)
		testing.expect(t, !ok_nil)
		testing.expect_value(t, err_nil, parquet.Write_Error(tape.Bad_Option{"sink"}))

		// Int32 overflow refused, in-range i32 accepted, nil/OOB/nil-format doc refused.
		acc: parquet.Schema_Accum
		parquet.schema_accum_init(&acc, context.allocator)
		testing.expect(t, parquet.schema_accum_add(&acc, &dnull, tape.ROOT))
		sc := parquet.schema_accum_finish(&acc)
		defer parquet.destroy_stream_schema(&sc)
		buf: bytes.Buffer
		bytes.buffer_init_allocator(&buf, 0, 256, context.allocator)
		defer bytes.buffer_destroy(&buf)
		sw: parquet.Stream_Writer
		ok, werr := parquet.stream_writer_begin_inferred(&sw, bytes.buffer_to_stream(&buf), {}, parquet.DEFAULT_ENCODE_OPTIONS, &sc, context.allocator)
		testing.expectf(t, ok && werr == nil, "int32 begin ok=%v err=%v", ok, werr)
		defer parquet.stream_writer_destroy(&sw)
		_, is_ref_ovf := parquet.stream_writer_write_doc(&sw, &dbig, tape.ROOT).(ops_write.Refused)
		testing.expect(t, is_ref_ovf, "Int32 overflow must be refused")
		_, is_ref_nil := parquet.stream_writer_write_doc(&sw, nil, tape.ROOT).(ops_write.Refused)
		testing.expect(t, is_ref_nil, "nil doc must be refused")
		_, is_ref_oob := parquet.stream_writer_write_doc(&sw, &dfit, tape.Node_Index(9999)).(ops_write.Refused)
		testing.expect(t, is_ref_oob, "OOB root must be refused")
		nofmt := dfit
		nofmt.format = nil
		_, is_ref_fmt := parquet.stream_writer_write_doc(&sw, &nofmt, tape.ROOT).(ops_write.Refused)
		testing.expect(t, is_ref_fmt, "nil doc.format must be refused")
		testing.expect_value(t, parquet.stream_writer_write_doc(&sw, &dfit, tape.ROOT), nil)
		testing.expect_value(t, parquet.stream_writer_finish(&sw), nil)
	}
}

@(test)
parquet_agg_scan_ci_names_float_pred_and_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. Canonical schema names when cols use ci = true.
	{
		jdoc, jerr := json.build(transmute([]u8)string(`[{"Dept":"eng","Val":10},{"Dept":"ops","Val":20}]`))
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {codec = .Uncompressed})
		testing.expect_value(t, werr, nil)
		defer delete(pq)

		Name_Sink :: struct {
			t:    ^testing.T,
			seen: int,
		}
		name_cb :: proc(ctx: rawptr, batch: ^tape.Column_Batch) -> bool {
			s := (^Name_Sink)(ctx)
			s.seen += batch.nrows
			testing.expect_value(s.t, len(batch.names), 2)
			if len(batch.names) == 2 {
				testing.expect_value(s.t, batch.names[0], "Dept")
				testing.expect_value(s.t, batch.names[1], "Val")
			}
			return true
		}
		ns := Name_Sink{t = t}
		cols := []tape.Batch_Col{{name = "dept", ci = true}, {name = "val", ci = true}}
		handled, aerr := parquet.agg_scan_rgs(pq, 0, 1, nil, .Parquet, {}, cols, name_cb, &ns)
		testing.expect_value(t, aerr, nil)
		testing.expect(t, handled)
		testing.expect_value(t, ns.seen, 2)
	}

	// 2. Float/Double vs 2^53 + 1 must decline pushdown in agg_scan_rgs.
	{
		fdoc, ferr := json.build(transmute([]u8)string(`[{"x":9007199254740992.0},{"x":1.5}]`))
		testing.expect_value(t, ferr, nil)
		defer tape.destroy(&fdoc)
		fpq, _, fwerr := parquet.write(&fdoc, .Parquet, {}, {codec = .Uncompressed})
		testing.expect_value(t, fwerr, nil)
		defer delete(fpq)

		preds := []parquet.Stat_Pred{{column = "x", op = .Eq, value = (i64(1) << 53) + 1}}
		flt := parquet.Stat_Filter{preds = preds, filter_rows = true}
		sc: Agg_Scan_Sink
		cols := []tape.Batch_Col{{name = "x"}}
		handled, aerr := parquet.agg_scan_rgs(fpq, 0, 1, &flt, .Parquet, {}, cols, agg_scan_sink, &sc)
		testing.expect_value(t, aerr, nil)
		testing.expect(t, !handled, "Float/Double vs 2^53+1 must decline pushdown")
		testing.expect_value(t, sc.batches, 0)
	}

	// 3. Tight memory budget on agg_scan_rgs with filter_rows=true fails cleanly with Exceeded (.Memory).
	{
		buf: [dynamic]u8
		defer delete(buf)
		append(&buf, '[')
		for i in 0 ..< 4096 {
			if i > 0 { append(&buf, ',') }
			pre := `{"v":`
			append(&buf, ..transmute([]u8)pre)
			append_int(&buf, i)
			append(&buf, '}')
		}
		append(&buf, ']')
		jdoc, jerr := json.build(buf[:])
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 4096, codec = .Uncompressed})
		testing.expect_value(t, werr, nil)
		defer delete(pq)

		preds := []parquet.Stat_Pred{{column = "v", op = .Ge, value = i64(0)}}
		flt := parquet.Stat_Filter{preds = preds, filter_rows = true}
		sc: Agg_Scan_Sink
		cols := []tape.Batch_Col{{name = "v"}}
		handled, aerr := parquet.agg_scan_rgs(pq, 0, 1, &flt, .Parquet, {budget = {memory = 4096}}, cols, agg_scan_sink, &sc)
		testing.expect(t, handled)
		ex, is_ex := aerr.(tape.Exceeded)
		testing.expectf(t, is_ex && ex.kind == .Memory, "expected memory budget exceeded, got %v", aerr)
	}
}
