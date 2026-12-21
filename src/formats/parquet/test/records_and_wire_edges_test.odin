// Parquet records range/filter views, pruned scans, deep iterative schemas, and low-level page/wire edge cases.
package parquet_tests

import "base:intrinsics"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:formats/parquet"
import "stury:host"
import "stury:lib/core/tape"
import "stury:testkit"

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
	defer tape.destroy(&doc)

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

// Pruned flat `scan` preserves missing names on partial rows,
// and `build_partial_fast` deduplicates `partial.names` across rows.
@(test)
parquet_pruned_scan_missing_names :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	for i in 0 ..< 30 {
		if i > 0 { strings.write_byte(&sb, ',') }
		fmt.sbprintf(&sb, `{{"id":%d,"name":"u","val":99}}`, i)
	}
	strings.write_byte(&sb, ']')

	jdoc, jerr := json.build(transmute([]u8)strings.to_string(sb))
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)
	pq, _, werr := parquet.write(&jdoc)
	testing.expect_value(t, werr, nil)
	defer delete(pq)

	// `build_partial_fast` with a missing column across 30 rows must store `"absent_col"` only once in `partial.names`.
	dem_fast, derr1 := tape.demand_of({{tape.All{}, tape.Name("id")}, {tape.All{}, tape.Name("absent_col")}})
	testing.expect_value(t, derr1, nil)
	defer tape.destroy(&dem_fast)

	doc_fast, serr1 := parquet.scan(pq, &dem_fast)
	testing.expect_value(t, serr1, nil)
	defer tape.destroy(&doc_fast)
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

	// Limited scan (`All{limit > 0}`) must preserve `.Missing` for demanded absent column
	// and `.Not_Loaded` for pruned existing column `val`.
	dem_c, derr2 := tape.demand_of({{tape.All{limit = 5}, tape.Name("id")}, {tape.All{limit = 5}, tape.Name("nonexistent")}})
	testing.expect_value(t, derr2, nil)
	defer tape.destroy(&dem_c)

	doc_c, serr2 := parquet.scan(pq, &dem_c)
	testing.expect_value(t, serr2, nil)
	defer tape.destroy(&doc_c)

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
	dp := make_dict_page_raw([]u8{1, 0, 0, 0}, 1, enc = .Rle)
	defer delete(dp)
	pq1 := make_raw_single_col_parquet(1, "x", false, dp, 1)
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
	defer tape.destroy(&jdoc)
	pq, _, werr := parquet.write(&jdoc)
	testing.expect_value(t, werr, nil)
	defer delete(pq)
	doc, berr := parquet.build(pq)
	testing.expect_value(t, berr, nil)
	defer tape.destroy(&doc)

	// Corrupt the numeric cell's `lo` past `len(doc.src)` and verify `tape.node_text` returns not-ok.
	bad_node := tape.Node{lo = u64(len(doc.src)) + 100, n = 8, kind = .Number, role = .Value, spelling = doc.nodes[2].spelling}
	doc.nodes[2] = bad_node
	s, ok := tape.node_text(&doc, 2, nil)
	testing.expect(t, !ok && s == "", "expected OOB number text_decoded to return false")
}

// Lax UTF-8 predicate matching U+FFFD (Eq/Lt/Gt) and rejecting mismatched uncompressed page sizes.
@(test)
parquet_lax_utf8_pred_and_page_size :: proc(t: ^testing.T) {
	testkit.deadline(t)
	page := make_page_v1_raw([]u8{1, 0, 0, 0, 0xFF}, 1, .Plain)
	defer delete(page)
	pq_bad_utf8 := make_raw_single_col_parquet(6, "s", true, page, 1)
	defer delete(pq_bad_utf8)
	count_match :: proc(ctx: rawptr, batch: ^tape.Column_Batch) -> bool {
		c := (^int)(ctx)
		for r in 0 ..< batch.nrows {
			if batch.row_mask == nil || batch.row_mask[r] { c^ += 1 }
		}
		return true
	}
	opts := parquet.Options{tolerate = {.Invalid_Utf8}}
	cols := []tape.Batch_Col{{name = "s"}}
	for tc in ([]struct{op: tape.Col_Op, v: string, want: int}{{.Eq, "\ufffd", 1}, {.Lt, "\xf0", 1}, {.Gt, "\xf0", 0}}) {
		preds := []tape.Col_Pred{{column = "s", op = tc.op, value = tc.v}}
		flt := tape.Col_Filter{preds = preds, filter_rows = true}
		matched := 0
		handled, serr := parquet.agg_scan_rgs(pq_bad_utf8, 0, 1, &flt, .Parquet, opts, cols, count_match, &matched)
		testing.expect(t, handled && serr == nil)
		testing.expect_value(t, matched, tc.want)
	}
	// Reject an uncompressed page whose `uncompressed_page_size != compressed_page_size`.
	bad_page := make_page_v1_raw([]u8{42, 0, 0, 0}, 1, .Plain, uncomp_size = 8)
	defer delete(bad_page)
	pq_mismatch := make_raw_single_col_parquet(1, "x", false, bad_page, 1)
	defer delete(pq_mismatch)
	_, berr := parquet.build(pq_mismatch)
	testing.expect(t, berr != nil, "expected build to reject uncompressed_page_size != compressed_page_size")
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
	defer tape.destroy(&jdoc)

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
	preds := [1]tape.Col_Pred{{column = "id", op = .Ge, value = i64(45)}}
	flt := tape.Col_Filter{preds = preds[:], filter_rows = true}
	dem, derr := tape.demand_of({{tape.Name("id")}, {tape.Name("tag")}})
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)

	scan_all_records :: proc(r: ^parquet.Records, dem: ^tape.Demand) -> int {
		out: [32]tape.Record
		docs: [32]tape.Document
		got := 0
		for {
			n := parquet.records_scan(r, dem, out[:], docs[:])
			if n == 0 { break }
			got += n
		}
		return got
	}
	r := parquet.records_open_range(pq, 1, 3, &flt)
	defer tape.destroy_records(&r)
	got := scan_all_records(&r, &dem)
	testing.expect_value(t, r.err, nil)
	testing.expect_value(t, got, 15)

	// Soundness: type-mismatched predicate (`tag > 10`) on a UTF-8 column must be ignored conservatively (returns all 60 rows).
	mis_preds := [1]tape.Col_Pred{{column = "tag", op = .Gt, value = i64(10)}}
	mis_flt := tape.Col_Filter{preds = mis_preds[:], filter_rows = true}
	r2 := parquet.records_open_range(pq, 0, 3, &mis_flt)
	defer tape.destroy_records(&r2)
	got2 := scan_all_records(&r2, &dem)
	testing.expect_value(t, r2.err, nil)
	testing.expect_value(t, got2, 60)

	// Fused batch scan yields 3 RGs * 20 rows = 60 rows total.
	bcols := [1]tape.Batch_Col{{name = "id"}}
	total_flat := 0
	count_sink :: proc(ctx: rawptr, batch: ^tape.Column_Batch) -> bool {
		(^int)(ctx)^ += batch.nrows
		return true
	}
	handled, aerr := parquet.agg_scan_rgs(pq, 0, 3, nil, .Parquet, {}, bcols[:], count_sink, &total_flat)
	testing.expect(t, handled && aerr == nil)
	testing.expect_value(t, total_flat, 60)
}

@(test)
parquet_b164_wire_and_schema_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// C6: trailing unconsumed bytes inside footer -> Bad_Footer.
	f1 := make_raw_single_col_parquet(1, "x", false, nil, 0)
	defer delete(f1)
	flen := int(intrinsics.unaligned_load((^u32le)(raw_data(f1)[len(f1)-8:])))
	bad_tr: [dynamic]u8; defer delete(bad_tr)
	append(&bad_tr, ..f1[:len(f1)-8]); append(&bad_tr, 0x00)
	append_u32le(&bad_tr, u32(flen + 1)); append(&bad_tr, 'P', 'A', 'R', '1')
	testing.expect(t, parquet.validate(bad_tr[:]) != nil)
	// C1: budget.steps = 5 fails footer decode.
	st_err := parquet.validate(f1, .Parquet, {budget = {steps = 5}})
	se_ex, is_se := st_err.(tape.Exceeded)
	testing.expect(t, is_se && se_ex.kind == .Steps)
	// G042-F03: 2000-column schema dup check (open-addressed path).
	big_schema := make([dynamic]parquet.Schema_Element); defer delete(big_schema)
	append(&big_schema, parquet.Schema_Element{name = "r", repetition = .None, converted = .None, has_children = true, num_children = 2000})
	names := make([]string, 2000); defer { for s in names { delete(s) }; delete(names) }
	for i in 0 ..< 2000 {
		names[i] = fmt.aprintf("c%d", i)
		append(&big_schema, parquet.Schema_Element{name = names[i], has_type = true, phys_type = .Int32, repetition = .Required, converted = .None})
	}
	sw_ok1, sw_e1 := parquet.schema_writable(big_schema[:]); testing.expect(t, sw_e1 == nil && sw_ok1)
	big_schema[1999].name = names[0]
	sw_ok2, sw_e2 := parquet.schema_writable(big_schema[:]); testing.expect(t, sw_e2 == nil && !sw_ok2)
	// C3/C9: invalid Decimal / Uuid schema rejected.
	for bad_se in ([]parquet.Schema_Element{
		{name = "d", has_type = true, phys_type = .Int32, repetition = .Required, converted = .Decimal, precision = 10, scale = 0},
		{name = "u", has_type = true, phys_type = .Fixed_Len_Byte_Array, type_length = 8, repetition = .Required, converted = .None, logical = {kind = .Uuid}},
	}) {
		s := []parquet.Schema_Element{{name = "r", repetition = .None, converted = .None, has_children = true, num_children = 1}, bad_se}
		ok_s, err_s := parquet.schema_writable(s); testing.expect(t, err_s == nil && !ok_s)
	}
	// G042-F04: key-only MAP refused on write.
	kmap := []parquet.Schema_Element{
		{name = "r", repetition = .None, converted = .None, has_children = true, num_children = 1},
		{name = "m", repetition = .Optional, converted = .Map, has_children = true, num_children = 1},
		{name = "key_value", repetition = .Repeated, converted = .None, has_children = true, num_children = 1},
		{name = "key", has_type = true, phys_type = .Byte_Array, repetition = .Required, converted = .Utf8},
	}
	ok_k, err_k := parquet.schema_writable(kmap); testing.expect(t, err_k == nil && !ok_k)
	// G042-F01: LIST rule 3 (repeated wrapper with 1 repeated child -> 2-level).
	l2 := []parquet.Schema_Element{
		{name = "r", repetition = .None, converted = .None, has_children = true, num_children = 1},
		{name = "l", repetition = .Optional, converted = .List, has_children = true, num_children = 1},
		{name = "item", repetition = .Repeated, converted = .None, has_children = true, num_children = 1},
		{name = "sub", has_type = true, phys_type = .Int32, repetition = .Repeated, converted = .None},
	}
	ok_l, err_l := parquet.schema_writable(l2); testing.expect(t, err_l == nil && ok_l)
	// C2/C4: Time missing unit / Integer bad bit_width / duplicate union arm -> Bad_Thrift.
	bad_f := make([dynamic]u8); defer delete(bad_f)
	fl := i16(0)
	tw_i32(&bad_f, &fl, 1, 2); tw_fh(&bad_f, &fl, 2, 9); tw_list(&bad_f, 12, 2)
	s0 := i16(0); tw_fstr(&bad_f, &s0, 4, "r"); tw_i32(&bad_f, &s0, 5, 1); append(&bad_f, 0)
	s1 := i16(0); tw_i32(&bad_f, &s1, 1, 1); tw_i32(&bad_f, &s1, 3, 0); tw_fstr(&bad_f, &s1, 4, "t")
	tw_fh(&bad_f, &s1, 10, 12); lt := i16(0); tw_fh(&bad_f, &lt, 7, 12); append(&bad_f, 0, 0, 0)
	tw_i64(&bad_f, &fl, 3, 0); tw_fh(&bad_f, &fl, 4, 9); tw_list(&bad_f, 12, 0); append(&bad_f, 0)
	bad_pq := wrap_thrift_footer(bad_f[:]); defer delete(bad_pq)
	testing.expect(t, parquet.validate(bad_pq) != nil)
	// C5: has_type && has_children rejected.
	c5 := []parquet.Schema_Element{{name = "r", repetition = .None, converted = .None, has_children = true, num_children = 1}, {name = "x", has_type = true, has_children = true, phys_type = .Int32, repetition = .Required, converted = .None}}
	ok_c5, err_c5 := parquet.schema_writable(c5); testing.expect(t, err_c5 == nil && !ok_c5)
	// C7: missing required FileMetaData field 4 (row_groups) rejected.
	mf: [dynamic]u8; defer delete(mf)
	ml := i16(0); tw_i32(&mf, &ml, 1, 2); tw_fh(&mf, &ml, 2, 9); tw_list(&mf, 12, 1)
	ms := i16(0); tw_fstr(&mf, &ms, 4, "r"); tw_i32(&mf, &ms, 5, 0); append(&mf, 0)
	tw_i64(&mf, &ml, 3, 0); append(&mf, 0)
	mf_pq := wrap_thrift_footer(mf[:]); defer delete(mf_pq)
	testing.expect(t, parquet.validate(mf_pq) != nil)
}

@(test)
parquet_b167_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// G015-F01: flat validate enforces budget.nodes cumulatively.
	jdoc, jerr := json.build(transmute([]u8)string(`[{"a":1,"b":2},{"a":3,"b":4},{"a":5,"b":6}]`))
	testing.expect_value(t, jerr, nil); defer tape.destroy(&jdoc)
	pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 1})
	testing.expect_value(t, werr, nil); defer delete(pq)
	ve := parquet.validate(pq, .Parquet, {budget = {nodes = 5}})
	vex, is_vex := ve.(tape.Exceeded)
	testing.expect(t, is_vex && vex.kind == .Nodes, "G015-F01 flat validate nodes")
	// G015-F05: flat column chunk num_values mismatch rejected.
	dp := make_page_v1_raw([]u8{1, 0, 0, 0}, 1, .Plain)
	defer delete(dp)
	pq_bad_nv := make_raw_single_col_parquet(1, "x", false, dp, 2)
	defer delete(pq_bad_nv)
	testing.expect(t, parquet.validate(pq_bad_nv) != nil, "G015-F05 validate")
	_, bnv_err := parquet.build(pq_bad_nv)
	testing.expect(t, bnv_err != nil, "G015-F05 build")
	// G045-F01 / G015-F03: parallel & serial builds enforce budget.memory.
	jn, jnerr := json.build(transmute([]u8)string(`[{"a":[1,2,3],"s":"abcdefghij"},{"a":[4,5,6],"s":"klmnopqrst"}]`))
	testing.expect_value(t, jnerr, nil); defer tape.destroy(&jn)
	pqn, _, wnerr := parquet.write(&jn, .Parquet, {}, {row_group_rows = 1})
	testing.expect_value(t, wnerr, nil); defer delete(pqn)
	_, bm_err := parquet.build(pqn, .Parquet, {budget = {memory = 64}})
	bex, is_bex := bm_err.(tape.Exceeded)
	testing.expect(t, is_bex && bex.kind == .Memory, "G015-F03 nested build mem")
	pool: host.Pool
	host.pool_init(&pool, 2)
	defer host.pool_destroy(&pool)
	_, pm_err := parquet.build(pqn, .Parquet, {runner = &pool.runner, budget = {memory = 64}})
	pex, is_pex := pm_err.(tape.Exceeded)
	testing.expect(t, is_pex && pex.kind == .Memory, "G045-F01 par nested build mem")
}
