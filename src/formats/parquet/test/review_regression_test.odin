package parquet_tests

import "base:intrinsics"
import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"
import "stury:formats/parquet"
import "stury:testkit"

// Regression tests for bugs B1–B10 and OOM safety found during the `parquet` package review.

@(private = "file")
rev_uvarint :: proc(buf: ^[dynamic]u8, v: u64) {
	u := v
	for {
		b := u8(u & 0x7F)
		u >>= 7
		if u != 0 {
			append(buf, b | 0x80)
		} else {
			append(buf, b)
			return
		}
	}
}

@(private = "file")
rev_zz32 :: proc(buf: ^[dynamic]u8, v: i32) {
	rev_uvarint(buf, u64(u32(v << 1) ~ u32(v >> 31)))
}

@(private = "file")
rev_zz64 :: proc(buf: ^[dynamic]u8, v: i64) {
	rev_uvarint(buf, u64(v << 1) ~ u64(v >> 63))
}

@(private = "file")
rev_fh :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, ft: u8) {
	d := fid - last^
	if d > 0 && d <= 15 {
		append(buf, (u8(d) << 4) | (ft & 0x0F))
	} else {
		append(buf, ft & 0x0F)
		rev_zz32(buf, i32(fid))
	}
	last^ = fid
}

@(private = "file")
rev_list :: proc(buf: ^[dynamic]u8, et: u8, n: int) {
	if n < 15 {
		append(buf, (u8(n) << 4) | (et & 0x0F))
	} else {
		append(buf, 0xF0 | (et & 0x0F))
		rev_uvarint(buf, u64(n))
	}
}

@(private = "file")
rev_str :: proc(buf: ^[dynamic]u8, s: string) {
	rev_uvarint(buf, u64(len(s)))
	append(buf, ..transmute([]u8)s)
}

@(private = "file")
rev_i32 :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, v: i32) {
	rev_fh(buf, last, fid, 5)
	rev_zz32(buf, v)
}

@(private = "file")
rev_i64 :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, v: i64) {
	rev_fh(buf, last, fid, 6)
	rev_zz64(buf, v)
}

@(private = "file")
rev_fstr :: proc(buf: ^[dynamic]u8, last: ^i16, fid: i16, s: string) {
	rev_fh(buf, last, fid, 8)
	rev_str(buf, s)
}

@(private = "file")
rev_append_footer :: proc(file: ^[dynamic]u8, fmd: []u8) {
	append(file, ..fmd)
	flen: [4]u8
	intrinsics.unaligned_store((^u32le)(&flen[0]), u32le(u32(len(fmd))))
	append(file, ..flen[:])
	append(file, 'P', 'A', 'R', '1')
}

// Builds a minimal single-column Parquet file with custom page header fields for targeted edge tests.
@(private = "file")
make_raw_single_col_parquet :: proc(
	phys_type: i32,
	col_name: string,
	is_utf8: bool,
	raw_pages: []u8,
	num_rows: i64,
	alloc := context.allocator,
) -> []u8 {
	file := make([dynamic]u8, alloc)
	append(&file, 'P', 'A', 'R', '1')
	data_off := i64(len(file))
	append(&file, ..raw_pages)
	comp_size := i64(len(raw_pages))

	fmd := make([dynamic]u8, alloc)
	defer delete(fmd)
	last := i16(0)
	rev_i32(&fmd, &last, 1, 2) // version = 2

	// schema: [root, leaf]
	rev_fh(&fmd, &last, 2, 9)
	rev_list(&fmd, 12, 2)
	// root
	rl := i16(0)
	rev_fstr(&fmd, &rl, 4, "schema")
	rev_i32(&fmd, &rl, 5, 1)
	append(&fmd, 0)
	// leaf (REQUIRED)
	ll := i16(0)
	rev_i32(&fmd, &ll, 1, phys_type)
	rev_i32(&fmd, &ll, 3, 0) // REQUIRED
	rev_fstr(&fmd, &ll, 4, col_name)
	if is_utf8 {
		rev_i32(&fmd, &ll, 6, 0) // ConvertedType.UTF8
	}
	append(&fmd, 0)

	rev_i64(&fmd, &last, 3, num_rows)

	// row_groups: 1
	rev_fh(&fmd, &last, 4, 9)
	rev_list(&fmd, 12, 1)
	rgl := i16(0)
	rev_fh(&fmd, &rgl, 1, 9)
	rev_list(&fmd, 12, 1)
	// ColumnChunk
	ccl := i16(0)
	rev_i64(&fmd, &ccl, 2, data_off)
	rev_fh(&fmd, &ccl, 3, 12) // ColumnMetaData
	cml := i16(0)
	rev_i32(&fmd, &cml, 1, phys_type)
	rev_fh(&fmd, &cml, 2, 9)
	rev_list(&fmd, 5, 1)
	rev_zz32(&fmd, 0) // PLAIN
	rev_fh(&fmd, &cml, 3, 9)
	rev_list(&fmd, 8, 1)
	rev_str(&fmd, col_name)
	rev_i32(&fmd, &cml, 4, 0) // UNCOMPRESSED
	rev_i64(&fmd, &cml, 5, num_rows)
	rev_i64(&fmd, &cml, 6, comp_size)
	rev_i64(&fmd, &cml, 7, comp_size)
	rev_i64(&fmd, &cml, 9, data_off)
	append(&fmd, 0) // end ColumnMetaData
	append(&fmd, 0) // end ColumnChunk
	rev_i64(&fmd, &rgl, 2, comp_size)
	rev_i64(&fmd, &rgl, 3, num_rows)
	append(&fmd, 0) // end RowGroup

	append(&fmd, 0) // end FileMetaData
	rev_append_footer(&file, fmd[:])
	return file[:]
}

// B1: Deep nested schema (500 levels) must build, validate, and stream iteratively without stack overflow.
@(test)
test_b1_deep_nested_schema_iterative :: proc(t: ^testing.T) {
	testkit.deadline(t)
	depth := 500
	file := make([dynamic]u8)
	defer delete(file)
	append(&file, 'P', 'A', 'R', '1')

	// Single DataPage v1 holding 1 REQUIRED INT32 value = 42.
	data_off := i64(len(file))
	page_hdr := make([dynamic]u8)
	defer delete(page_hdr)
	pl := i16(0)
	rev_i32(&page_hdr, &pl, 1, 0) // DATA_PAGE
	rev_i32(&page_hdr, &pl, 2, 4) // uncompressed
	rev_i32(&page_hdr, &pl, 3, 4) // compressed
	rev_fh(&page_hdr, &pl, 5, 12) // DataPageHeader
	dpl := i16(0)
	rev_i32(&page_hdr, &dpl, 1, 1) // num_values = 1
	rev_i32(&page_hdr, &dpl, 2, 0) // PLAIN
	rev_i32(&page_hdr, &dpl, 3, 3) // RLE
	rev_i32(&page_hdr, &dpl, 4, 3) // RLE
	append(&page_hdr, 0)
	append(&page_hdr, 0)
	append(&file, ..page_hdr[:])
	val_bytes: [4]u8
	intrinsics.unaligned_store((^i32le)(&val_bytes[0]), i32le(42))
	append(&file, ..val_bytes[:])
	chunk_size := i64(len(page_hdr) + 4)

	// Footer with `depth` nested REQUIRED struct groups ending in leaf `v`.
	fmd := make([dynamic]u8)
	defer delete(fmd)
	last := i16(0)
	rev_i32(&fmd, &last, 1, 2)
	rev_fh(&fmd, &last, 2, 9)
	rev_list(&fmd, 12, depth + 2)
	// root
	rl := i16(0)
	rev_fstr(&fmd, &rl, 4, "schema")
	rev_i32(&fmd, &rl, 5, 1)
	append(&fmd, 0)
	// `depth` intermediate REQUIRED struct groups
	for _ in 0 ..< depth {
		gl := i16(0)
		rev_i32(&fmd, &gl, 3, 0) // REQUIRED
		rev_fstr(&fmd, &gl, 4, "g")
		rev_i32(&fmd, &gl, 5, 1)
		append(&fmd, 0)
	}
	// leaf `v` (REQUIRED INT32)
	ll := i16(0)
	rev_i32(&fmd, &ll, 1, 1) // INT32
	rev_i32(&fmd, &ll, 3, 0) // REQUIRED
	rev_fstr(&fmd, &ll, 4, "v")
	append(&fmd, 0)

	rev_i64(&fmd, &last, 3, 1) // num_rows = 1
	rev_fh(&fmd, &last, 4, 9)
	rev_list(&fmd, 12, 1)
	rgl := i16(0)
	rev_fh(&fmd, &rgl, 1, 9)
	rev_list(&fmd, 12, 1)
	ccl := i16(0)
	rev_i64(&fmd, &ccl, 2, data_off)
	rev_fh(&fmd, &ccl, 3, 12)
	cml := i16(0)
	rev_i32(&fmd, &cml, 1, 1) // INT32
	rev_fh(&fmd, &cml, 2, 9)
	rev_list(&fmd, 5, 1)
	rev_zz32(&fmd, 0)
	rev_fh(&fmd, &cml, 3, 9)
	rev_list(&fmd, 8, depth + 1)
	for _ in 0 ..< depth { rev_str(&fmd, "g") }
	rev_str(&fmd, "v")
	rev_i32(&fmd, &cml, 4, 0) // UNCOMPRESSED
	rev_i64(&fmd, &cml, 5, 1)
	rev_i64(&fmd, &cml, 6, chunk_size)
	rev_i64(&fmd, &cml, 7, chunk_size)
	rev_i64(&fmd, &cml, 9, data_off)
	append(&fmd, 0)
	append(&fmd, 0)
	rev_i64(&fmd, &rgl, 2, chunk_size)
	rev_i64(&fmd, &rgl, 3, 1)
	append(&fmd, 0)
	append(&fmd, 0)
	rev_append_footer(&file, fmd[:])

	// Tight depth budget must fail cleanly with `.Depth`.
	tight_opts := parquet.Options{budget = {depth = 10}}
	tight_err := parquet.validate(file[:], .Parquet, tight_opts)
	ex, is_ex := tight_err.(tape.Exceeded)
	testing.expect(t, is_ex && ex.kind == .Depth, "expected Exceeded{.Depth}")

	// Large depth budget must validate and build cleanly without stack overflow.
	deep_opts := parquet.Options{budget = {depth = 1000}}
	testing.expect_value(t, parquet.validate(file[:], .Parquet, deep_opts), nil)
	doc, berr := parquet.build(file[:], .Parquet, deep_opts)
	testing.expect_value(t, berr, nil)
	defer parquet.destroy(&doc)

	// Walk all 500 levels down to `v` and verify value == 42.
	r := tape.Reader{doc = &doc}
	cur, p := tape.element(r, tape.ROOT, 0)
	testing.expect_value(t, p, tape.Presence.Found)
	for _ in 0 ..< depth {
		cur, p = tape.member(r, cur, "g")
		testing.expect_value(t, p, tape.Presence.Found)
	}
	vnode, vp := tape.member(r, cur, "v")
	testing.expect_value(t, vp, tape.Presence.Found)
	num, nok := tape.node_number(&doc, vnode)
	testing.expect(t, nok && num.kind == .Int && i64(num.bits) == 42, "expected leaf value 42")
}

// B2: `write`, `write_to`, and `marshal` must reject unsupported `Write_Options` with `tape.Bad_Option`.
@(test)
test_b2_write_and_marshal_bad_options :: proc(t: ^testing.T) {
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

// B3 & B4: Pruned flat `scan_filtered` Case C preserves missing names on partial rows,
// and `build_partial_fast` deduplicates `partial.names` across rows.
@(test)
test_b3_b4_pruned_scan_missing_names :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sb := make([dynamic]u8)
	defer delete(sb)
	append(&sb, '[')
	for i in 0 ..< 30 {
		if i > 0 { append(&sb, ',') }
		append(&sb, ..transmute([]u8)string(`{"id":`))
		if i < 10 {
			append(&sb, u8('0' + i))
		} else {
			append(&sb, u8('0' + i / 10), u8('0' + i % 10))
		}
		append(&sb, ..transmute([]u8)string(`,"name":"u","val":99}`))
	}
	append(&sb, ']')

	jdoc, jerr := json.build(sb[:])
	testing.expect_value(t, jerr, nil)
	defer json.destroy(&jdoc)
	pq, _, werr := parquet.write(&jdoc)
	testing.expect_value(t, werr, nil)
	defer delete(pq)

	// B4: `build_partial_fast` with a missing column across 30 rows must store `"absent_col"` only ONCE in `partial.names`.
	dem_fast, derr1 := tape.demand_of({{tape.All{}, tape.Name("id")}, {tape.All{}, tape.Name("absent_col")}})
	testing.expect_value(t, derr1, nil)
	defer tape.destroy(&dem_fast)

	doc_fast, serr1 := parquet.scan(pq, &dem_fast)
	testing.expect_value(t, serr1, nil)
	defer parquet.destroy(&doc_fast)
	testing.expect(t, doc_fast.partial != nil, "expected partial block")
	testing.expect_value(t, len(doc_fast.partial.names), len("absent_col"))
	rf := tape.Reader{doc = &doc_fast}
	for i in 0 ..< 30 {
		row, rp := tape.element(rf, tape.ROOT, i)
		testing.expect_value(t, rp, tape.Presence.Found)
		_, mp_abs := tape.member(rf, row, "absent_col")
		testing.expect_value(t, mp_abs, tape.Presence.Missing)
		_, mp_val := tape.member(rf, row, "val")
		testing.expect_value(t, mp_val, tape.Presence.Not_Loaded)
	}

	// B3: Case C fallback (`has_filter && All{limit > 0}`) must preserve `.Missing` for demanded absent column
	// and `.Not_Loaded` for pruned existing column `val`.
	dem_c, derr2 := tape.demand_of({{tape.All{limit = 5}, tape.Name("id")}, {tape.All{limit = 5}, tape.Name("nonexistent")}})
	testing.expect_value(t, derr2, nil)
	defer tape.destroy(&dem_c)

	preds := []parquet.Stat_Pred{{column = "id", op = .Ge, value = i64(10)}}
	flt := parquet.Stat_Filter{preds = preds, filter_rows = true}
	doc_c, serr2 := parquet.scan_filtered(pq, &dem_c, &flt)
	testing.expect_value(t, serr2, nil)
	defer parquet.destroy(&doc_c)

	rc := tape.Reader{doc = &doc_c}
	row0, rp0 := tape.element(rc, tape.ROOT, 0)
	testing.expect_value(t, rp0, tape.Presence.Found)
	_, cp_id := tape.member(rc, row0, "id")
	testing.expect_value(t, cp_id, tape.Presence.Found)
	_, cp_abs := tape.member(rc, row0, "nonexistent")
	testing.expect_value(t, cp_abs, tape.Presence.Missing)
	_, cp_val := tape.member(rc, row0, "val")
	testing.expect_value(t, cp_val, tape.Presence.Not_Loaded)
}

// B5: `parquet.write` handles `doc.format == nil` and huge `enc.row_group_rows` without crashing or overflowing.
@(test)
test_b5_write_nil_format_and_huge_rg_rows :: proc(t: ^testing.T) {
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

// B6: Invalid DictionaryPage encoding and unknown PageType must be rejected.
@(test)
test_b6_dict_encoding_and_unknown_page_type :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Case 1: DictionaryPage with unsupported encoding `.Rle` (3).
	dp := make([dynamic]u8)
	defer delete(dp)
	pl := i16(0)
	rev_i32(&dp, &pl, 1, 2) // DICTIONARY_PAGE
	rev_i32(&dp, &pl, 2, 4) // uncompressed
	rev_i32(&dp, &pl, 3, 4) // compressed
	rev_fh(&dp, &pl, 7, 12) // DictionaryPageHeader
	dhl := i16(0)
	rev_i32(&dp, &dhl, 1, 1) // num_values = 1
	rev_i32(&dp, &dhl, 2, 3) // encoding = RLE (invalid for DictionaryPage)
	append(&dp, 0)
	append(&dp, 0)
	append(&dp, 1, 0, 0, 0)
	pq1 := make_raw_single_col_parquet(1, "x", false, dp[:], 1)
	defer delete(pq1)
	err1 := parquet.validate(pq1)
	testing.expect(t, err1 != nil, "expected error on RLE-encoded DictionaryPage")

	// Case 2: Unknown PageType = 99.
	up := make([dynamic]u8)
	defer delete(up)
	ul := i16(0)
	rev_i32(&up, &ul, 1, 99) // unknown PageType
	rev_i32(&up, &ul, 2, 0)
	rev_i32(&up, &ul, 3, 0)
	append(&up, 0)
	pq2 := make_raw_single_col_parquet(1, "x", false, up[:], 1)
	defer delete(pq2)
	err2 := parquet.validate(pq2)
	testing.expect(t, err2 != nil, "expected error on unknown PageType")
}

// B7: `.Lz4_Raw` codec round-trips an all-null column cleanly.
@(test)
test_b7_lz4_raw_all_null_roundtrip :: proc(t: ^testing.T) {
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

// B8: OOB `.Number` node in `parquet` format must return `"", false` (not `"0", true`).
@(test)
test_b8_text_decoded_oob_number :: proc(t: ^testing.T) {
	testkit.deadline(t)
	jdoc, jerr := json.build(transmute([]u8)string(`[{"n":1}]`))
	testing.expect_value(t, jerr, nil)
	defer json.destroy(&jdoc)
	pq, _, werr := parquet.write(&jdoc)
	testing.expect_value(t, werr, nil)
	defer delete(pq)
	doc, berr := parquet.build(pq)
	testing.expect_value(t, berr, nil)
	defer parquet.destroy(&doc)

	// Corrupt the numeric cell's `lo` past `len(doc.src)` and verify `tape.node_text` returns not-ok.
	bad_node := tape.Node{lo = u64(len(doc.src)) + 100, n = 8, kind = .Number, role = .Value, spelling = doc.nodes[2].spelling}
	doc.nodes[2] = bad_node
	s, ok := tape.node_text(&doc, 2, nil)
	testing.expect(t, !ok && s == "", "expected OOB number text_decoded to return false")
}

// B9: `from_rules_description` OOM cleanup safety under `nil_allocator`.
@(test)
test_b9_from_rules_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	schema := []parquet.Schema_Element{
		{name = "schema", num_children = 2, has_children = true},
		{name = "id", phys_type = .Int64, has_type = true, repetition = .Required},
		{name = "label", phys_type = .Byte_Array, has_type = true, repetition = .Optional, converted = .Utf8},
	}
	desc, derr := parquet.to_rules_description(schema)
	testing.expect_value(t, derr, nil)
	defer rules.description_destroy(&desc)

	elems, err := parquet.from_rules_description(&desc, runtime.nil_allocator())
	testing.expect(t, err == .Out_Of_Memory && elems == nil, "expected OOM error from from_rules_description")
}

// B10: Lax UTF-8 predicate matching U+FFFD and `find` rejecting mismatched uncompressed page sizes.
@(test)
test_b10_lax_utf8_pred_and_find_page_size :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1) Raw UTF8 BYTE_ARRAY page containing invalid UTF-8 byte `0xFF`.
	page := make([dynamic]u8)
	defer delete(page)
	pl := i16(0)
	rev_i32(&page, &pl, 1, 0) // DATA_PAGE
	rev_i32(&page, &pl, 2, 5) // uncompressed = 4B len + 1B payload
	rev_i32(&page, &pl, 3, 5) // compressed
	rev_fh(&page, &pl, 5, 12)
	dpl := i16(0)
	rev_i32(&page, &dpl, 1, 1) // num_values = 1
	rev_i32(&page, &dpl, 2, 0) // PLAIN
	rev_i32(&page, &dpl, 3, 3)
	rev_i32(&page, &dpl, 4, 3)
	append(&page, 0)
	append(&page, 0)
	append(&page, 1, 0, 0, 0, 0xFF) // len=1, byte=0xFF

	pq_bad_utf8 := make_raw_single_col_parquet(6, "s", true, page[:], 1)
	defer delete(pq_bad_utf8)

	preds := []parquet.Stat_Pred{{column = "s", op = .Eq, value = "\ufffd"}}
	flt := parquet.Stat_Filter{preds = preds, filter_rows = true}
	opts := parquet.Options{tolerate = {.Invalid_Utf8}}
	doc, serr := parquet.scan_filtered(pq_bad_utf8, nil, &flt, .Parquet, {}, opts)
	testing.expect_value(t, serr, nil)
	defer parquet.destroy(&doc)
	nrows, np, _ := tape.length(tape.Reader{doc = &doc}, tape.ROOT, context.allocator)
	testing.expect(t, np == .Found && nrows == 1, "expected 1 matching lax-UTF-8 row")

	// 2) `find` rejects an uncompressed page whose `uncompressed_page_size != compressed_page_size`.
	bad_page := make([dynamic]u8)
	defer delete(bad_page)
	bl := i16(0)
	rev_i32(&bad_page, &bl, 1, 0) // DATA_PAGE
	rev_i32(&bad_page, &bl, 2, 8) // uncompressed = 8
	rev_i32(&bad_page, &bl, 3, 4) // compressed = 4 (mismatch for UNCOMPRESSED!)
	rev_fh(&bad_page, &bl, 5, 12)
	bdl := i16(0)
	rev_i32(&bad_page, &bdl, 1, 1)
	rev_i32(&bad_page, &bdl, 2, 0)
	rev_i32(&bad_page, &bdl, 3, 3)
	rev_i32(&bad_page, &bdl, 4, 3)
	append(&bad_page, 0)
	append(&bad_page, 0)
	append(&bad_page, 42, 0, 0, 0)

	pq_mismatch := make_raw_single_col_parquet(1, "x", false, bad_page[:], 1)
	defer delete(pq_mismatch)
	path := []tape.Step{tape.Index(0), tape.Name("x")}
	_, ferr := parquet.find(pq_mismatch, path)
	testing.expect(t, ferr != nil, "expected find to reject uncompressed_page_size != compressed_page_size")
}

// OOM smoke test: `validate`, `build`, `scan`, and `write` must return `Out_Of_Memory` cleanly under `nil_allocator`.
@(test)
test_oom_nil_allocator_safety :: proc(t: ^testing.T) {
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
}

// Verifies `count_rows`, `row_group_count`, `records_open_range` (with stats + row pre-filter and type-mismatch safety),
// and `records_next_flat_rg` across multi-RowGroup Parquet files.
@(test)
test_range_filter_count_and_flat_rg :: proc(t: ^testing.T) {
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

	pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 20})
	testing.expect_value(t, werr, nil)
	defer delete(pq)

	cnt, cerr := parquet.count_rows(pq)
	testing.expect_value(t, cerr, nil)
	testing.expect_value(t, cnt, u64(60))

	n_rgs, rgerr := parquet.row_group_count(pq)
	testing.expect_value(t, rgerr, nil)
	testing.expect_value(t, n_rgs, 3)

	// Range [1, 3) with predicate `id >= 45` prunes RG 1 via stats and returns only rows 45..59 (15 rows).
	preds := [1]parquet.Stat_Pred{{column = "id", op = .Ge, value = i64(45)}}
	flt := parquet.Stat_Filter{preds = preds[:], filter_rows = true}
	dem, derr := tape.demand_of({{tape.Name("id")}, {tape.Name("tag")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)

	r := parquet.records_open_range(pq, 1, 3, &flt)
	defer tape.destroy_records(&r)
	out: [32]tape.Record
	docs: [32]tape.Document
	got := 0
	for {
		n := parquet.records_scan(&r, &dem, out[:], docs[:])
		if n == 0 { break }
		got += n
	}
	testing.expect_value(t, r.err, nil)
	testing.expect_value(t, got, 15)

	// Soundness: type-mismatched predicate (`tag > 10`) on a UTF-8 column must be ignored conservatively (returns all 60 rows).
	mis_preds := [1]parquet.Stat_Pred{{column = "tag", op = .Gt, value = i64(10)}}
	mis_flt := parquet.Stat_Filter{preds = mis_preds[:], filter_rows = true}
	r2 := parquet.records_open_range(pq, 0, 3, &mis_flt)
	defer tape.destroy_records(&r2)
	got2 := 0
	for {
		n := parquet.records_scan(&r2, &dem, out[:], docs[:])
		if n == 0 { break }
		got2 += n
	}
	testing.expect_value(t, r2.err, nil)
	testing.expect_value(t, got2, 60)

	// Flat RG direct column view yields 3 RGs × 20 rows = 60 rows total.
	r3 := parquet.records_open_range(pq, 0, 3)
	defer tape.destroy_records(&r3)
	col_names := [2]string{"id", "missing_col"}
	out_cols: [2][]tape.Node
	total_flat := 0
	for {
		view, has_rg, supported := parquet.records_next_flat_rg(&r3, col_names[:], out_cols[:])
		testing.expect(t, supported)
		if !has_rg { break }
		testing.expect_value(t, len(view.cols[0]), view.num_rows)
		testing.expect(t, view.cols[1] == nil)
		total_flat += view.num_rows
	}
	testing.expect_value(t, r3.err, nil)
	testing.expect_value(t, total_flat, 60)
}
