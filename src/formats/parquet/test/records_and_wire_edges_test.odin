// Parquet records range/filter views, pruned scans, deep iterative schemas, and low-level page/wire edge cases.
package parquet_tests

import "base:intrinsics"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:formats/parquet"
import "stury:lib/core/tape"
import "stury:testkit"

@(private = "file")
append_raw_footer :: proc(file: ^[dynamic]u8, fmd: []u8) {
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
	tw_i32(&fmd, &last, 1, 2) // version = 2

	// schema: [root, leaf]
	tw_fh(&fmd, &last, 2, 9)
	tw_list(&fmd, 12, 2)
	// root
	rl := i16(0)
	tw_fstr(&fmd, &rl, 4, "schema")
	tw_i32(&fmd, &rl, 5, 1)
	append(&fmd, 0)
	// leaf (REQUIRED)
	ll := i16(0)
	tw_i32(&fmd, &ll, 1, phys_type)
	tw_i32(&fmd, &ll, 3, 0) // REQUIRED
	tw_fstr(&fmd, &ll, 4, col_name)
	if is_utf8 {
		tw_i32(&fmd, &ll, 6, 0) // ConvertedType.UTF8
	}
	append(&fmd, 0)

	tw_i64(&fmd, &last, 3, num_rows)

	// row_groups: 1
	tw_fh(&fmd, &last, 4, 9)
	tw_list(&fmd, 12, 1)
	rgl := i16(0)
	tw_fh(&fmd, &rgl, 1, 9)
	tw_list(&fmd, 12, 1)
	// ColumnChunk
	ccl := i16(0)
	tw_i64(&fmd, &ccl, 2, data_off)
	tw_fh(&fmd, &ccl, 3, 12) // ColumnMetaData
	cml := i16(0)
	tw_i32(&fmd, &cml, 1, phys_type)
	tw_fh(&fmd, &cml, 2, 9)
	tw_list(&fmd, 5, 1)
	tw_zz32(&fmd, 0) // PLAIN
	tw_fh(&fmd, &cml, 3, 9)
	tw_list(&fmd, 8, 1)
	tw_str(&fmd, col_name)
	tw_i32(&fmd, &cml, 4, 0) // UNCOMPRESSED
	tw_i64(&fmd, &cml, 5, num_rows)
	tw_i64(&fmd, &cml, 6, comp_size)
	tw_i64(&fmd, &cml, 7, comp_size)
	tw_i64(&fmd, &cml, 9, data_off)
	append(&fmd, 0) // end ColumnMetaData
	append(&fmd, 0) // end ColumnChunk
	tw_i64(&fmd, &rgl, 2, comp_size)
	tw_i64(&fmd, &rgl, 3, num_rows)
	append(&fmd, 0) // end RowGroup

	append(&fmd, 0) // end FileMetaData
	append_raw_footer(&file, fmd[:])
	return file[:]
}

// Deep nested schema (500 levels) must build, validate, and stream iteratively without stack overflow.
@(test)
parquet_deep_nested_schema_iterative :: proc(t: ^testing.T) {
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
	tw_i32(&page_hdr, &pl, 1, 0) // DATA_PAGE
	tw_i32(&page_hdr, &pl, 2, 4) // uncompressed
	tw_i32(&page_hdr, &pl, 3, 4) // compressed
	tw_fh(&page_hdr, &pl, 5, 12) // DataPageHeader
	dpl := i16(0)
	tw_i32(&page_hdr, &dpl, 1, 1) // num_values = 1
	tw_i32(&page_hdr, &dpl, 2, 0) // PLAIN
	tw_i32(&page_hdr, &dpl, 3, 3) // RLE
	tw_i32(&page_hdr, &dpl, 4, 3) // RLE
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
	tw_i32(&fmd, &last, 1, 2)
	tw_fh(&fmd, &last, 2, 9)
	tw_list(&fmd, 12, depth + 2)
	// root
	rl := i16(0)
	tw_fstr(&fmd, &rl, 4, "schema")
	tw_i32(&fmd, &rl, 5, 1)
	append(&fmd, 0)
	// `depth` intermediate REQUIRED struct groups
	for _ in 0 ..< depth {
		gl := i16(0)
		tw_i32(&fmd, &gl, 3, 0) // REQUIRED
		tw_fstr(&fmd, &gl, 4, "g")
		tw_i32(&fmd, &gl, 5, 1)
		append(&fmd, 0)
	}
	// leaf `v` (REQUIRED INT32)
	ll := i16(0)
	tw_i32(&fmd, &ll, 1, 1) // INT32
	tw_i32(&fmd, &ll, 3, 0) // REQUIRED
	tw_fstr(&fmd, &ll, 4, "v")
	append(&fmd, 0)

	tw_i64(&fmd, &last, 3, 1) // num_rows = 1
	tw_fh(&fmd, &last, 4, 9)
	tw_list(&fmd, 12, 1)
	rgl := i16(0)
	tw_fh(&fmd, &rgl, 1, 9)
	tw_list(&fmd, 12, 1)
	ccl := i16(0)
	tw_i64(&fmd, &ccl, 2, data_off)
	tw_fh(&fmd, &ccl, 3, 12)
	cml := i16(0)
	tw_i32(&fmd, &cml, 1, 1) // INT32
	tw_fh(&fmd, &cml, 2, 9)
	tw_list(&fmd, 5, 1)
	tw_zz32(&fmd, 0)
	tw_fh(&fmd, &cml, 3, 9)
	tw_list(&fmd, 8, depth + 1)
	for _ in 0 ..< depth {
		tw_str(&fmd, "g")
	}
	tw_str(&fmd, "v")
	tw_i32(&fmd, &cml, 4, 0) // UNCOMPRESSED
	tw_i64(&fmd, &cml, 5, 1)
	tw_i64(&fmd, &cml, 6, chunk_size)
	tw_i64(&fmd, &cml, 7, chunk_size)
	tw_i64(&fmd, &cml, 9, data_off)
	append(&fmd, 0)
	append(&fmd, 0)
	tw_i64(&fmd, &rgl, 2, chunk_size)
	tw_i64(&fmd, &rgl, 3, 1)
	append(&fmd, 0)
	append(&fmd, 0)
	append_raw_footer(&file, fmd[:])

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

// Pruned flat `scan_filtered` preserves missing names on partial rows,
// and `build_partial_fast` deduplicates `partial.names` across rows.
@(test)
parquet_pruned_scan_missing_names :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sb := make([dynamic]u8)
	defer delete(sb)
	append(&sb, '[')
	for i in 0 ..< 30 {
		if i > 0 {
			append(&sb, ',')
		}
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

	// `build_partial_fast` with a missing column across 30 rows must store `"absent_col"` only once in `partial.names`.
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

	// Filtered scan with `All{limit > 0}` must preserve `.Missing` for demanded absent column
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

// Invalid DictionaryPage encoding and unknown PageType must be rejected.
@(test)
parquet_dict_encoding_and_unknown_page_type :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Case 1: DictionaryPage with unsupported encoding `.Rle` (3).
	dp := make([dynamic]u8)
	defer delete(dp)
	pl := i16(0)
	tw_i32(&dp, &pl, 1, 2) // DICTIONARY_PAGE
	tw_i32(&dp, &pl, 2, 4) // uncompressed
	tw_i32(&dp, &pl, 3, 4) // compressed
	tw_fh(&dp, &pl, 7, 12) // DictionaryPageHeader
	dhl := i16(0)
	tw_i32(&dp, &dhl, 1, 1) // num_values = 1
	tw_i32(&dp, &dhl, 2, 3) // encoding = RLE (invalid for DictionaryPage)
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
	tw_i32(&up, &ul, 1, 99) // unknown PageType
	tw_i32(&up, &ul, 2, 0)
	tw_i32(&up, &ul, 3, 0)
	append(&up, 0)
	pq2 := make_raw_single_col_parquet(1, "x", false, up[:], 1)
	defer delete(pq2)
	err2 := parquet.validate(pq2)
	testing.expect(t, err2 != nil, "expected error on unknown PageType")
}

// OOB `.Number` node in `parquet` format must return `"", false` (not `"0", true`).
@(test)
parquet_oob_number_node_text :: proc(t: ^testing.T) {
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

// Lax UTF-8 predicate matching U+FFFD and `find` rejecting mismatched uncompressed page sizes.
@(test)
parquet_lax_utf8_pred_and_find_page_size :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1) Raw UTF8 BYTE_ARRAY page containing invalid UTF-8 byte `0xFF`.
	page := make([dynamic]u8)
	defer delete(page)
	pl := i16(0)
	tw_i32(&page, &pl, 1, 0) // DATA_PAGE
	tw_i32(&page, &pl, 2, 5) // uncompressed = 4B len + 1B payload
	tw_i32(&page, &pl, 3, 5) // compressed
	tw_fh(&page, &pl, 5, 12)
	dpl := i16(0)
	tw_i32(&page, &dpl, 1, 1) // num_values = 1
	tw_i32(&page, &dpl, 2, 0) // PLAIN
	tw_i32(&page, &dpl, 3, 3)
	tw_i32(&page, &dpl, 4, 3)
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
	tw_i32(&bad_page, &bl, 1, 0) // DATA_PAGE
	tw_i32(&bad_page, &bl, 2, 8) // uncompressed = 8
	tw_i32(&bad_page, &bl, 3, 4) // compressed = 4 (mismatch for UNCOMPRESSED!)
	tw_fh(&bad_page, &bl, 5, 12)
	bdl := i16(0)
	tw_i32(&bad_page, &bdl, 1, 1)
	tw_i32(&bad_page, &bdl, 2, 0)
	tw_i32(&bad_page, &bdl, 3, 3)
	tw_i32(&bad_page, &bdl, 4, 3)
	append(&bad_page, 0)
	append(&bad_page, 0)
	append(&bad_page, 42, 0, 0, 0)

	pq_mismatch := make_raw_single_col_parquet(1, "x", false, bad_page[:], 1)
	defer delete(pq_mismatch)
	path := []tape.Step{tape.Index(0), tape.Name("x")}
	_, ferr := parquet.find(pq_mismatch, path)
	testing.expect(t, ferr != nil, "expected find to reject uncompressed_page_size != compressed_page_size")
}

// Verifies `count_rows`, `row_group_count`, `records_open_range` (with stats + row pre-filter and type-mismatch safety),
// and `records_next_flat_rg` across multi-RowGroup Parquet files.
@(test)
parquet_range_filter_count_and_flat_rg :: proc(t: ^testing.T) {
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
		if n == 0 {
			break
		}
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
		if n == 0 {
			break
		}
		got2 += n
	}
	testing.expect_value(t, r2.err, nil)
	testing.expect_value(t, got2, 60)

	// Flat RG direct column view yields 3 RGs * 20 rows = 60 rows total.
	r3 := parquet.records_open_range(pq, 0, 3)
	defer tape.destroy_records(&r3)
	col_names := [2]string{"id", "missing_col"}
	out_cols: [2][]tape.Node
	total_flat := 0
	for {
		view, has_rg, supported := parquet.records_next_flat_rg(&r3, col_names[:], out_cols[:])
		testing.expect(t, supported)
		if !has_rg {
			break
		}
		testing.expect_value(t, len(view.cols[0]), view.num_rows)
		testing.expect(t, view.cols[1] == nil)
		total_flat += view.num_rows
	}
	testing.expect_value(t, r3.err, nil)
	testing.expect_value(t, total_flat, 60)
}

// A corrupt footer claiming 1B rows must fail inside `records_load_rg`'s decomp/node limit
// rather than allocating a 1 GB `row_mask_buf` upfront in `agg_scan_rgs`.
@(test)
parquet_agg_scan_huge_bogus_num_rows :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pq := make_raw_single_col_parquet(1, "x", false, nil, 1_000_000_000)
	defer delete(pq)

	sink_cb :: proc(_: rawptr, _: ^tape.Column_Batch) -> bool {
		return true
	}
	preds := []parquet.Stat_Pred{{column = "x", op = .Gt, value = i64(0)}}
	flt := parquet.Stat_Filter{preds = preds, filter_rows = true}
	cols := []tape.Batch_Col{{name = "x"}}
	handled, aerr := parquet.agg_scan_rgs(pq, 0, 1, &flt, .Parquet, {}, cols, sink_cb, nil)
	testing.expect(t, handled)
	ex, is_ex := aerr.(tape.Exceeded)
	testing.expectf(t, is_ex && ex.kind == .Memory, "expected memory limit exceeded for 1B bogus rows, got %v", aerr)
}

// Under `--tolerate invalid-utf8` (SPELLING_LAX), ordering predicates (`<`/`>`) must compare
// U+FFFD-replaced UTF-8 text (e.g. raw 0xFF -> U+FFFD "\xef\xbf\xbd" < "\xf0"), not raw bytes.
@(test)
parquet_lax_utf8_string_ordering_pred :: proc(t: ^testing.T) {
	testkit.deadline(t)
	page := make([dynamic]u8)
	defer delete(page)
	pl := i16(0)
	tw_i32(&page, &pl, 1, 0) // DATA_PAGE
	tw_i32(&page, &pl, 2, 5) // uncompressed: 4B len + 1B payload
	tw_i32(&page, &pl, 3, 5) // compressed
	tw_fh(&page, &pl, 5, 12) // DataPageHeader
	dpl := i16(0)
	tw_i32(&page, &dpl, 1, 1) // num_values = 1
	tw_i32(&page, &dpl, 2, 0) // PLAIN
	tw_i32(&page, &dpl, 3, 3) // RLE
	tw_i32(&page, &dpl, 4, 3) // RLE
	append(&page, 0)
	append(&page, 0)
	lraw: [4]u8
	intrinsics.unaligned_store((^u32le)(&lraw[0]), u32le(1))
	append(&page, ..lraw[:])
	append(&page, 0xFF) // invalid UTF-8 byte -> decodes to U+FFFD (0xEF 0xBF 0xBD)

	pq := make_raw_single_col_parquet(6, "s", true, page[:], 1)
	defer delete(pq)

	Count_Sink :: struct {
		matched: int,
	}
	count_cb :: proc(ctx: rawptr, batch: ^tape.Column_Batch) -> bool {
		cs := (^Count_Sink)(ctx)
		for r in 0 ..< batch.nrows {
			if batch.row_mask == nil || batch.row_mask[r] {
				cs.matched += 1
			}
		}
		return true
	}

	// Decoded U+FFFD ("\xef\xbf\xbd") < "\xf0" must match.
	lt_preds := []parquet.Stat_Pred{{column = "s", op = .Lt, value = "\xf0"}}
	lt_flt := parquet.Stat_Filter{preds = lt_preds, filter_rows = true}
	cols := []tape.Batch_Col{{name = "s"}}
	cs_lt: Count_Sink
	h_lt, e_lt := parquet.agg_scan_rgs(pq, 0, 1, &lt_flt, .Parquet, {tolerate = {.Invalid_Utf8}}, cols, count_cb, &cs_lt)
	testing.expect_value(t, e_lt, nil)
	testing.expect(t, h_lt)
	testing.expect_value(t, cs_lt.matched, 1)

	// Decoded U+FFFD ("\xef\xbf\xbd") > "\xf0" must NOT match.
	gt_preds := []parquet.Stat_Pred{{column = "s", op = .Gt, value = "\xf0"}}
	gt_flt := parquet.Stat_Filter{preds = gt_preds, filter_rows = true}
	cs_gt: Count_Sink
	h_gt, e_gt := parquet.agg_scan_rgs(pq, 0, 1, &gt_flt, .Parquet, {tolerate = {.Invalid_Utf8}}, cols, count_cb, &cs_gt)
	testing.expect_value(t, e_gt, nil)
	testing.expect(t, h_gt)
	testing.expect_value(t, cs_gt.matched, 0)
}
