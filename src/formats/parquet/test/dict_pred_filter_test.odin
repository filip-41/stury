package parquet_tests

import "core:testing"
import "stury:formats/parquet"
import "stury:host"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
parquet_dict_predicate_oob_dict_id_rejected_in_rle_and_bitpacked :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Dictionary has 3 entries (IDs 0, 1, 2); ID 3 == D is out of bounds!
	dict_pay := make([dynamic]u8); defer delete(dict_pay)
	for v in ([?]i32{10, 20, 30}) {
		append_i32le(&dict_pay, v)
	}
	dict_pg := make_dict_page_raw(dict_pay[:], 3); defer delete(dict_pg)

	elem := parquet.Schema_Element{name = "k", has_type = true, phys_type = .Int32, repetition = .Required}
	schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
	path := [1]string{"k"}
	preds := [1]parquet.Stat_Pred{{column = "k", op = .Eq, value = i64(20)}}
	flt := parquet.Stat_Filter{preds = preds[:], filter_rows = true}

	// Case 1: Out-of-bounds dict ID `D` (3) in an RLE run -> rejected cleanly even under predicate filtering.
	{
		dp := make([dynamic]u8); defer delete(dp)
		append(&dp, 2) // bw = 2
		append_rle_run_u32(&dp, 8, 3, 2) // val=3 == D!
		data_pg := make_page_v1_raw(dp[:], 8, .Rle_Dictionary); defer delete(data_pg)
		pages := make([dynamic]u8); defer delete(pages)
		append(&pages, ..dict_pg)
		data_rel := i64(len(pages))
		append(&pages, ..data_pg)
		chunks := [1]Raw_Column_Spec{{
			elem = elem, path = path[:], codec = .Uncompressed, num_values = 8,
			pages = pages[:], has_dict = true, dict_rel = 0, data_rel = data_rel,
		}}
		pq := assemble_parquet_file(schema[:], 8, chunks[:]); defer delete(pq)
		doc, err := parquet.scan_filtered(pq, nil, &flt)
		defer parquet.destroy(&doc)
		testing.expect(t, err != nil)
		f, is_f := err.(tape.Fault)
		testing.expect(t, is_f && f.detail == 11) // Bad_Data
	}

	// Case 2: Out-of-bounds dict ID `D` (3) inside a bit-packed run -> rejected cleanly.
	{
		dp := make([dynamic]u8); defer delete(dp)
		append(&dp, 2) // bw = 2
		vals := [8]u32{0, 1, 2, 1, 3, 0, 1, 2} // vals[4] = 3 == D!
		append_bitpack_run_u32(&dp, vals[:], 2)
		data_pg := make_page_v1_raw(dp[:], 8, .Rle_Dictionary); defer delete(data_pg)
		pages := make([dynamic]u8); defer delete(pages)
		append(&pages, ..dict_pg)
		data_rel := i64(len(pages))
		append(&pages, ..data_pg)
		chunks := [1]Raw_Column_Spec{{
			elem = elem, path = path[:], codec = .Uncompressed, num_values = 8,
			pages = pages[:], has_dict = true, dict_rel = 0, data_rel = data_rel,
		}}
		pq := assemble_parquet_file(schema[:], 8, chunks[:]); defer delete(pq)
		doc, err := parquet.scan_filtered(pq, nil, &flt)
		defer parquet.destroy(&doc)
		testing.expect(t, err != nil)
		f, is_f := err.(tape.Fault)
		testing.expect(t, is_f && f.detail == 11) // Bad_Data
	}
}

@(test)
parquet_direct_dict_predicates_filter_only_and_agg_batch_dicts :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a 2-column dictionary Parquet file (`cat`: nullable UTF-8 RLE_DICTIONARY with long RLE runs + bitpacked tail;
	// `val`: INT64 RLE_DICTIONARY) across 2 RowGroups.
	dict_cats := [4]string{"alpha", "beta", "gamma", "delta"}
	cat_dict_pay := make([dynamic]u8); defer delete(cat_dict_pay)
	for s in dict_cats {
		append_u32le(&cat_dict_pay, u32(len(s)))
		append(&cat_dict_pay, ..transmute([]u8)s)
	}
	cat_dict_pg := make_dict_page_raw(cat_dict_pay[:], 4); defer delete(cat_dict_pg)

	// RG0: 40 rows: 10 "alpha" (RLE), 10 NULL (def=0), 10 "beta" (RLE), 10 mixed bit-packed [0,1,2,3,1,1,2,0,3,1]
	// Def levels (40): 10 ones, 10 zeros, 20 ones -> 30 non-nulls
	cat_dp0 := make([dynamic]u8); defer delete(cat_dp0)
	def0 := make([dynamic]u8); defer delete(def0)
	append_rle_run_u32(&def0, 10, 1, 1)
	append_rle_run_u32(&def0, 10, 0, 1)
	append_rle_run_u32(&def0, 20, 1, 1)
	append_u32le(&cat_dp0, u32(len(def0)))
	append(&cat_dp0, ..def0[:])
	append(&cat_dp0, 2) // bw=2 for dict ids
	append_rle_run_u32(&cat_dp0, 10, 0, 2) // "alpha"
	append_rle_run_u32(&cat_dp0, 10, 1, 2) // "beta"
	bp_ids := [10]u32{0, 1, 2, 3, 1, 1, 2, 0, 3, 1}
	append_bitpack_run_u32(&cat_dp0, bp_ids[:], 2)
	cat_data_pg0 := make_page_v1_raw(cat_dp0[:], 40, .Rle_Dictionary); defer delete(cat_data_pg0)

	cat_pages0 := make([dynamic]u8); defer delete(cat_pages0)
	append(&cat_pages0, ..cat_dict_pg)
	cat_data_rel0 := i64(len(cat_pages0))
	append(&cat_pages0, ..cat_data_pg0)

	val_dict_pay := make([dynamic]u8); defer delete(val_dict_pay)
	for v in ([?]i64{100, 200, 300}) { append_i64le(&val_dict_pay, v) }
	val_dict_pg := make_dict_page_raw(val_dict_pay[:], 3); defer delete(val_dict_pg)
	val_dp0 := make([dynamic]u8); defer delete(val_dp0)
	append(&val_dp0, 2)
	append_rle_run_u32(&val_dp0, 40, 1, 2) // all 200
	val_data_pg0 := make_page_v1_raw(val_dp0[:], 40, .Rle_Dictionary); defer delete(val_data_pg0)
	val_pages0 := make([dynamic]u8); defer delete(val_pages0)
	append(&val_pages0, ..val_dict_pg)
	val_data_rel0 := i64(len(val_pages0))
	append(&val_pages0, ..val_data_pg0)

	// RG1: 16 rows all "gamma" (cat=2) so `cat = 'beta'` rejects all rows in RG1 via direct dict predicate!
	cat_dp1 := make([dynamic]u8); defer delete(cat_dp1)
	def1 := make([dynamic]u8); defer delete(def1)
	append_rle_run_u32(&def1, 16, 1, 1)
	append_u32le(&cat_dp1, u32(len(def1)))
	append(&cat_dp1, ..def1[:])
	append(&cat_dp1, 2)
	append_rle_run_u32(&cat_dp1, 16, 2, 2)
	cat_data_pg1 := make_page_v1_raw(cat_dp1[:], 16, .Rle_Dictionary); defer delete(cat_data_pg1)
	cat_pages1 := make([dynamic]u8); defer delete(cat_pages1)
	append(&cat_pages1, ..cat_dict_pg)
	cat_data_rel1 := i64(len(cat_pages1))
	append(&cat_pages1, ..cat_data_pg1)

	val_dp1 := make([dynamic]u8); defer delete(val_dp1)
	append(&val_dp1, 2)
	append_rle_run_u32(&val_dp1, 16, 2, 2) // all 300
	val_data_pg1 := make_page_v1_raw(val_dp1[:], 16, .Rle_Dictionary); defer delete(val_data_pg1)
	val_pages1 := make([dynamic]u8); defer delete(val_pages1)
	append(&val_pages1, ..val_dict_pg)
	val_data_rel1 := i64(len(val_pages1))
	append(&val_pages1, ..val_data_pg1)

	el_cat := parquet.Schema_Element{name = "cat", has_type = true, phys_type = .Byte_Array, repetition = .Optional, converted = .Utf8}
	el_val := parquet.Schema_Element{name = "val", has_type = true, phys_type = .Int64, repetition = .Required}
	schema := [3]parquet.Schema_Element{{name = "schema", num_children = 2, has_children = true}, el_cat, el_val}
	p_cat := [1]string{"cat"}
	p_val := [1]string{"val"}
	rgs := [2]Raw_RG_Spec{
		{
			num_rows = 40,
			chunks = {
				{elem = el_cat, path = p_cat[:], codec = .Uncompressed, num_values = 40, pages = cat_pages0[:], has_dict = true, dict_rel = 0, data_rel = cat_data_rel0},
				{elem = el_val, path = p_val[:], codec = .Uncompressed, num_values = 40, pages = val_pages0[:], has_dict = true, dict_rel = 0, data_rel = val_data_rel0},
			},
		},
		{
			num_rows = 16,
			chunks = {
				{elem = el_cat, path = p_cat[:], codec = .Uncompressed, num_values = 16, pages = cat_pages1[:], has_dict = true, dict_rel = 0, data_rel = cat_data_rel1},
				{elem = el_val, path = p_val[:], codec = .Uncompressed, num_values = 16, pages = val_pages1[:], has_dict = true, dict_rel = 0, data_rel = val_data_rel1},
			},
		},
	}
	pq := assemble_multi_rg_parquet_file(schema[:], rgs[:]); defer delete(pq)

	// 1. `scan_filtered` with filter-only projection (`demand = [*].val`, `WHERE cat = 'beta'`):
	// `"beta"` occurs 10 times in RLE run + 4 times in bit-packed tail = 14 rows total!
	preds := [1]parquet.Stat_Pred{{column = "cat", op = .Eq, value = "beta"}}
	flt := parquet.Stat_Filter{preds = preds[:], filter_rows = true}
	dem := tape.Demand{
		nodes = {
			{edges = 0, n_edges = 1},
			{edges = 1, n_edges = 1},
			{n_ends = 1},
		},
		edges = {
			{step = tape.All{}, to = 1},
			{step = tape.Name("val"), to = 2},
		},
	}
	st := parquet.Scan_Stats{}
	doc, err := parquet.scan_filtered(pq, &dem, &flt, .Parquet, {}, {}, &st)
	testing.expect_value(t, err, nil)
	defer parquet.destroy(&doc)
	testing.expect_value(t, st.rows_returned, i64(14))

	// Check parallel execution parity with pool runner.
	pool: host.Pool
	host.pool_init(&pool, 2)
	defer host.pool_destroy(&pool)
	st_par := parquet.Scan_Stats{}
	doc_par, err_par := parquet.scan_filtered(pq, &dem, &flt, .Parquet, {}, {runner = &pool.runner}, &st_par)
	testing.expect_value(t, err_par, nil)
	defer parquet.destroy(&doc_par)
	testing.expect_value(t, st_par.rows_returned, i64(14))

	// 2. `agg_scan_rgs` exposes `batch.dicts` with `DICT_NULL_ID` and filtered `row_mask`.
	Sink_Ctx :: struct {
		t:          ^testing.T,
		seen_rows:  int,
		seen_nulls: int,
		batches:    int,
	}
	sctx := Sink_Ctx{t = t}
	cols := [2]tape.Batch_Col{{name = "cat"}, {name = "val"}}
	sink :: proc(raw: rawptr, b: ^tape.Column_Batch) -> bool {
		ctx := (^Sink_Ctx)(raw)
		ctx.batches += 1
		testing.expect(ctx.t, len(b.dicts) == 2)
		testing.expect(ctx.t, len(b.dicts[0].nodes) == 4)
		testing.expect(ctx.t, len(b.dicts[0].ids) == b.nrows)
		testing.expect(ctx.t, b.dicts[0].ids[10] == tape.DICT_NULL_ID) // RG0 null block
		for r in 0 ..< b.nrows {
			if b.dicts[0].ids[r] == tape.DICT_NULL_ID {
				ctx.seen_nulls += 1
			}
			if b.row_mask == nil || b.row_mask[r] {
				ctx.seen_rows += 1
				testing.expect_value(ctx.t, b.dicts[0].ids[r], u32(1)) // "beta"
			}
		}
		return true
	}
	handled, aerr := parquet.agg_scan_rgs(pq, 0, -1, &flt, .Parquet, {}, cols[:], sink, &sctx)
	testing.expect(t, handled)
	testing.expect_value(t, aerr, nil)
	testing.expect_value(t, sctx.batches, 1) // RG1 was skipped cleanly when `cat='beta'` matched 0 rows!
	testing.expect_value(t, sctx.seen_rows, 14)
	testing.expect_value(t, sctx.seen_nulls, 10)
}

@(test)
parquet_corrupt_num_rows_bounded_before_row_mask_alloc :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Corrupt `num_rows = 1_000_000_000` with a tiny 4-byte page and 1 MiB budget must fail
	// cleanly with `tape.Exceeded{.Memory}` BEFORE allocating a 1 GB `row_mask` in both
	// `scan_filtered` (`keep_cols` empty / missing-col `Is_Null`) and filter-only `agg_scan_rgs` (`cols = nil`).
	pay := [4]u8{1, 0, 0, 0}
	pg := make_page_v1_raw(pay[:], 1, .Plain); defer delete(pg)
	elem := parquet.Schema_Element{name = "k", has_type = true, phys_type = .Int32, repetition = .Required}
	schema := [2]parquet.Schema_Element{{name = "schema", num_children = 1, has_children = true}, elem}
	path := [1]string{"k"}
	chunks := [1]Raw_Column_Spec{{elem = elem, path = path[:], codec = .Uncompressed, num_values = 1, pages = pg}}
	pq := assemble_parquet_file(schema[:], 1_000_000_000, chunks[:]); defer delete(pq)

	tight_opts := parquet.Options{budget = {memory = 1 << 20}}

	// 1. `scan_filtered` with `keep_cols` all false (`[*].missing`) + missing-column `Is_Null` (`cols_decoded == 0`).
	dem := tape.Demand{
		nodes = {{edges = 0, n_edges = 1}, {edges = 1, n_edges = 1}, {n_ends = 1}},
		edges = {{step = tape.All{}, to = 1}, {step = tape.Name("missing"), to = 2}},
	}
	flt_scan := parquet.Stat_Filter{
		preds = {{column = "missing", op = .Is_Null}},
		filter_rows = true,
	}
	doc, serr := parquet.scan_filtered(pq, &dem, &flt_scan, .Parquet, {}, tight_opts)
	defer parquet.destroy(&doc)
	testing.expect(t, serr == tape.Error(tape.Exceeded{at = 0, kind = .Memory}))

	// 2. Filter-only `agg_scan_rgs` (`cols = nil`, i.e., `SELECT COUNT(*) WHERE k = 1`).
	flt_agg := parquet.Stat_Filter{
		preds = {{column = "k", op = .Eq, value = i64(1)}},
		filter_rows = true,
	}
	noop_sink :: proc(_: rawptr, _: ^tape.Column_Batch) -> bool { return true }
	handled, aerr := parquet.agg_scan_rgs(pq, 0, -1, &flt_agg, .Parquet, tight_opts, nil, noop_sink, nil)
	testing.expect(t, handled)
	testing.expect(t, aerr == tape.Error(tape.Exceeded{at = 0, kind = .Memory}))
}

@(test)
parquet_page_crc32_verification_via_core_hash :: proc(t: ^testing.T) {
	testkit.deadline(t)

	payload := [8]u8{42, 0, 0, 0, 0, 0, 0, 0} // INT64 LE = 42

	ok_page := make_page_v1_raw(payload[:], 1, .Plain, with_crc = true, crc_xor = 0)
	defer delete(ok_page)
	pq_ok := make_raw_single_col_parquet(2, "k", false, ok_page, 1) // INT64 = 2
	defer delete(pq_ok)

	doc, berr := parquet.build(pq_ok)
	defer parquet.destroy(&doc)
	testing.expect_value(t, berr, nil)

	ans, ferr := parquet.find(pq_ok, {tape.Index(0), tape.Name("k")})
	testing.expect_value(t, ferr, nil)
	testing.expect_value(t, ans.outcome, tape.Presence.Found)

	bad_page := make_page_v1_raw(payload[:], 1, .Plain, with_crc = true, crc_xor = 1)
	defer delete(bad_page)
	pq_bad := make_raw_single_col_parquet(2, "k", false, bad_page, 1) // INT64 = 2
	defer delete(pq_bad)

	bad_doc, bad_berr := parquet.build(pq_bad)
	defer parquet.destroy(&bad_doc)
	bf, is_bf := bad_berr.(tape.Fault)
	testing.expect(t, is_bf && bf.detail == 5) // Bad_Page

	_, bad_ferr := parquet.find(pq_bad, {tape.Index(0), tape.Name("k")})
	ff, is_ff := bad_ferr.(tape.Fault)
	testing.expect(t, is_ff && ff.detail == 5) // Bad_Page
}
