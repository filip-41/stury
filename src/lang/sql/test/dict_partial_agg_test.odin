package sql_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/json"
import "stury:formats/parquet"
import "stury:lang/sql"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"
import "stury:testkit"

@(private = "file")
append_batch_str :: proc(slab: ^[dynamic]u8, s: string) -> tape.Node {
	lo := u64(len(slab))
	append(slab, ..transmute([]u8)s)
	return {lo = lo, n = u32(len(s)), kind = .String, role = .Value}
}

@(private = "file")
append_batch_int_str :: proc(slab: ^[dynamic]u8, v: i64) -> tape.Node {
	lo := u64(len(slab))
	buf: [32]u8 = ---
	s := fmt.bprintf(buf[:], "%d", v)
	append(slab, ..transmute([]u8)s)
	return {lo = lo, n = u32(len(s)), kind = .Number, role = .Value}
}

@(private = "file")
run_batches_sql :: proc(t: ^testing.T, sql_text: string, batches: []tape.Column_Batch, with_dicts: bool) -> []string {
	prog, cerr := sql.compile(sql_text)
	testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
	defer sql.destroy_program(prog)
	testing.expect(t, prog.plan.hints.column_agg.active)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer {
		testing.expect_value(t, query.heap_live(&h), u64(0))
		query.heap_destroy(&h)
	}
	run: sql.Run
	testing.expect_value(t, sql.run_init(&run, prog, &h), query.Run_End.Done)
	defer sql.run_destroy(&run)

	col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
	for b in batches {
		bc := b
		if !with_dicts {
			bc.dicts = nil
		}
		testing.expect_value(t, sql.feed_column_batch(&run, &bc), query.Run_End.Done)
	}
	testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), query.Run_End.Done)
	return col.rows[:]
}

@(private = "file")
check_dict_vs_std_batch :: proc(t: ^testing.T, sql_text: string, batch: tape.Column_Batch) {
	bs := [1]tape.Column_Batch{batch}
	got_dict := run_batches_sql(t, sql_text, bs[:], true)
	defer { for rs in got_dict { delete(rs) }; delete(got_dict) }
	got_std := run_batches_sql(t, sql_text, bs[:], false)
	defer { for rs in got_std { delete(rs) }; delete(got_std) }

	testing.expect_value(t, len(got_dict), len(got_std))
	for i in 0 ..< min(len(got_dict), len(got_std)) {
		testing.expect_value(t, got_dict[i], got_std[i])
	}
}

@(test)
sql_dict_partial_groupby_thresholds_and_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	slab := make([dynamic]u8); defer delete(slab)
	fmt_json := json.as(.Json)
	sql_text := `SELECT k, COUNT(*) AS n, COUNT(v) AS nv, SUM(v) AS s, AVG(v) AS a, MIN(s) AS mn, MAX(s) AS mx FROM _ GROUP BY k ORDER BY k`

	// 1. Dense threshold (`D = 64 <= 4096`, `nrows = 600 >= 256`, with NULLs + string MIN/MAX).
	{
		D :: 64
		N :: 600
		dict_nodes := make([]tape.Node, D); defer delete(dict_nodes)
		for i in 0 ..< D {
			buf: [16]u8 = ---
			dict_nodes[i] = append_batch_str(&slab, fmt.bprintf(buf[:], "k_%03d", i))
		}
		k_col := make([]tape.Node, N); defer delete(k_col)
		k_ids := make([]u32, N); defer delete(k_ids)
		v_col := make([]tape.Node, N); defer delete(v_col)
		s_col := make([]tape.Node, N); defer delete(s_col)
		s_pool := [4]tape.Node{
			append_batch_str(&slab, "pear"),
			append_batch_str(&slab, "apple"),
			append_batch_str(&slab, "zebra"),
			append_batch_str(&slab, "kiwi"),
		}

		for r in 0 ..< N {
			if r % 11 == 0 {
				k_ids[r] = tape.DICT_NULL_ID
				k_col[r] = {kind = .Null, role = .Value}
			} else {
				id := u32((r * 7) % D)
				k_ids[r] = id
				k_col[r] = dict_nodes[id]
			}
			if r % 5 == 0 {
				v_col[r] = {kind = .Null, role = .Value}
				s_col[r] = {kind = .Null, role = .Value}
			} else {
				v_col[r] = append_batch_int_str(&slab, i64((r % 37) - 10))
				s_col[r] = s_pool[r % len(s_pool)]
			}
		}

		names := [3]string{"k", "v", "s"}
		cols := [3][]tape.Node{k_col, v_col, s_col}
		dicts := [3]tape.Column_Dict{{nodes = dict_nodes, ids = k_ids}, {}, {}}
		b := tape.Column_Batch{format = fmt_json, src = slab[:], names = names[:], cols = cols[:], dicts = dicts[:], nrows = N}
		check_dict_vs_std_batch(t, sql_text, b)
	}

	// 2. Sparse thresholds:
	//    (a) `D = 100`, `n_sel = 40 < 256` via `row_mask` -> sparse hash
	//    (b) `D = 8192 <= 65536`, `n_sel = 4096 >= D/2` -> sparse hash
	//    (c) `D = 8192`, `n_sel = 100 < D/2` -> fallback to standard hash
	//    (d) `D = 65537 > 65536` -> fallback to standard hash
	for tc in ([?]struct{ d, n, n_sel: int }{
		{d = 100, n = 200, n_sel = 40},
		{d = 8192, n = 4096, n_sel = 4096},
		{d = 8192, n = 100, n_sel = 100},
		{d = 65537, n = 200, n_sel = 200},
	}) {
		clear(&slab)
		dn := make([]tape.Node, tc.d); defer delete(dn)
		for i in 0 ..< tc.d {
			buf: [16]u8 = ---
			dn[i] = append_batch_str(&slab, fmt.bprintf(buf[:], "g%05d", i))
		}
		k_col := make([]tape.Node, tc.n); defer delete(k_col)
		k_ids := make([]u32, tc.n); defer delete(k_ids)
		v_col := make([]tape.Node, tc.n); defer delete(v_col)
		s_col := make([]tape.Node, tc.n); defer delete(s_col)
		rmask: []bool
		if tc.n_sel < tc.n {
			rmask = make([]bool, tc.n)
			for r in 0 ..< tc.n_sel { rmask[r] = true }
		}
		defer delete(rmask)

		for r in 0 ..< tc.n {
			id := u32((r * 13) % tc.d)
			k_ids[r] = id
			k_col[r] = dn[id]
			v_col[r] = append_batch_int_str(&slab, i64(r + 1))
			s_col[r] = dn[id]
		}
		names := [3]string{"k", "v", "s"}
		cols := [3][]tape.Node{k_col, v_col, s_col}
		dicts := [3]tape.Column_Dict{{nodes = dn, ids = k_ids}, {}, {}}
		b := tape.Column_Batch{format = fmt_json, src = slab[:], names = names[:], cols = cols[:], dicts = dicts[:], row_mask = rmask, nrows = tc.n}
		check_dict_vs_std_batch(t, sql_text, b)
	}

	// 3. Out-of-bounds dict ID (`id == D`) fails cleanly with zero heap leaks.
	{
		clear(&slab)
		dn := [2]tape.Node{append_batch_str(&slab, "a"), append_batch_str(&slab, "b")}
		k_col := [3]tape.Node{dn[0], dn[1], dn[0]}
		k_ids := [3]u32{0, 2, 0} // k_ids[1] = 2 == D!
		v_col := [3]tape.Node{append_batch_int_str(&slab, 1), append_batch_int_str(&slab, 2), append_batch_int_str(&slab, 3)}
		s_col := k_col

		prog, cerr := sql.compile(sql_text)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		run: sql.Run
		testing.expect_value(t, sql.run_init(&run, prog, &h), query.Run_End.Done)
		defer sql.run_destroy(&run)
		names := [3]string{"k", "v", "s"}
		cols := [3][]tape.Node{k_col[:], v_col[:], s_col[:]}
		dicts := [3]tape.Column_Dict{{nodes = dn[:], ids = k_ids[:]}, {}, {}}
		b := tape.Column_Batch{format = fmt_json, src = slab[:], names = names[:], cols = cols[:], dicts = dicts[:], nrows = 3}
		testing.expect_value(t, sql.feed_column_batch(&run, &b), query.Run_End.Failed)
	}
}

@(test)
sql_dict_partial_groupby_bypass_past_080_after_100k_and_parquet_e2e :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Multi-batch > 0.80 distinct ratio bypass after `dict_bypass_min_rows`:
	//    Batch 1: 1,024 rows, D = 900 keys ("g000000".."g000899") -> 0.879 distinct ratio (< 2,000 rows).
	//    Batch 2: 1,280 rows, D = 1,100 keys ("g000900".."g001999") -> crosses 2,000 rows with > 0.80 ratio -> mid-batch bailout at row 1,024!
	//    Batch 3: 512 rows, D = 450 keys overlapping "g000000".."g000099" + new "g002000".."g002349" -> hits cross-batch bypass immediately
	//             AND verifies global key merge (never retains narrow i8/i16 local dict IDs across batches!).
	{
		fmt_json := json.as(.Json)
		sql_text := `SELECT k, COUNT(*) AS n, SUM(v) AS s FROM _ GROUP BY k`
		prog, cerr := sql.compile(sql_text)
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		run: sql.Run
		testing.expect_value(t, sql.run_init(&run, prog, &h), query.Run_End.Done)
		defer sql.run_destroy(&run)
		when ODIN_TEST {
			run.dict_bypass_min_rows = 2_000
			run.dict_bypass_check_min = 256
		}

		make_and_feed :: proc(t: ^testing.T, r: ^sql.Run, f: ^tape.Format, nrows, dlen, base_idx: int, overlap_n: int) {
			slab := make([dynamic]u8); defer delete(slab)
			dn := make([]tape.Node, dlen); defer delete(dn)
			for i in 0 ..< dlen {
				buf: [16]u8 = ---
				gid := i if i < overlap_n else base_idx + (i - overlap_n)
				dn[i] = append_batch_str(&slab, fmt.bprintf(buf[:], "g%06d", gid))
			}
			k_col := make([]tape.Node, nrows); defer delete(k_col)
			k_ids := make([]u32, nrows); defer delete(k_ids)
			v_col := make([]tape.Node, nrows); defer delete(v_col)
			one_nd := append_batch_int_str(&slab, 1)
			for i in 0 ..< nrows {
				id := u32(i if i < dlen else i % dlen)
				k_ids[i] = id
				k_col[i] = dn[id]
				v_col[i] = one_nd
			}
			names := [2]string{"k", "v"}
			cols := [2][]tape.Node{k_col, v_col}
			dicts := [2]tape.Column_Dict{{nodes = dn, ids = k_ids}, {}}
			b := tape.Column_Batch{format = f, src = slab[:], names = names[:], cols = cols[:], dicts = dicts[:], nrows = nrows}
			testing.expect_value(t, sql.feed_column_batch(r, &b), query.Run_End.Done)
		}

		make_and_feed(t, &run, fmt_json, 1_024, 900, 0, 0)
		make_and_feed(t, &run, fmt_json, 1_280, 1_100, 900, 0)
		make_and_feed(t, &run, fmt_json, 512, 450, 2_000, 100)

		Count_Ctx :: struct {
			h:      ^query.Heap,
			groups: int,
			total:  i64,
		}
		cctx := Count_Ctx{h = &h}
		cb :: proc(raw: rawptr, v: query.Value) -> bool {
			ctx := (^Count_Ctx)(raw)
			defer query.release(ctx.h, v)
			ctx.groups += 1
			n_val, nst := query.member(ctx.h, v, "n")
			if nst == .Ok {
				defer query.release(ctx.h, n_val)
				if iv, exact := query.as_exact_i64(n_val); exact {
					ctx.total += iv
				}
			}
			return true
		}
		testing.expect_value(t, sql.run_finish(&run, cb, &cctx), query.Run_End.Done)
		// Total unique groups: 900 + 1,100 + 350 = 2,350; total rows: 1,024 + 1,280 + 512 = 2,816.
		testing.expect_value(t, cctx.groups, 2_350)
		testing.expect_value(t, cctx.total, i64(2_816))
	}

	// 2. End-to-end Parquet + SQL (`stury.sql_eval`) with dictionary-encoded columns across RowGroups + WHERE filter.
	{
		sb := strings.builder_make(); defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '[')
		for i in 0 ..< 300 {
			if i > 0 { strings.write_byte(&sb, ',') }
			cat := "alpha" if i % 3 == 0 else ("beta" if i % 3 == 1 else "gamma")
			tag := "drop" if i % 10 == 0 else "keep"
			strings.write_string(&sb, `{"cat":"`)
			strings.write_string(&sb, cat)
			strings.write_string(&sb, `","tag":"`)
			strings.write_string(&sb, tag)
			strings.write_string(&sb, `","v":`)
			strings.write_int(&sb, (i % 7) + 1)
			strings.write_byte(&sb, '}')
		}
		strings.write_byte(&sb, ']')
		json_bytes := transmute([]u8)strings.to_string(sb)

		jdoc, jerr := json.build(json_bytes)
		testing.expect_value(t, jerr, nil)
		defer tape.destroy(&jdoc)
		pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 120, use_dictionary = true})
		testing.expect_value(t, werr, nil)
		defer delete(pq)

		sql_q := `SELECT cat, COUNT(*) AS n, SUM(v) AS s, MIN(v) AS mn, MAX(v) AS mx FROM _ WHERE tag = 'keep' GROUP BY cat ORDER BY cat`
		prog, cerr := stury.sql_compile(sql_q)
		testing.expect(t, cerr.kind == .None)
		defer stury.sql_destroy(prog)

		emit_rows :: proc(data: rawptr, v: []u8) -> bool {
			out := (^[dynamic]string)(data)
			append(out, strings.clone(string(v)))
			return true
		}

		pq_rows := make([dynamic]string)
		defer { for s in pq_rows { delete(s) }; delete(pq_rows) }
		res_pq := stury.sql_eval(prog, pq, engine.spec_of_id(.Parquet), emit_rows, &pq_rows)
		defer stury.query_result_destroy(&res_pq)
		testing.expect_value(t, res_pq.err, stury.Query_Error.None)

		json_rows := make([dynamic]string)
		defer { for s in json_rows { delete(s) }; delete(json_rows) }
		res_js := stury.sql_eval(prog, json_bytes, engine.spec_of_id(.Json), emit_rows, &json_rows)
		defer stury.query_result_destroy(&res_js)
		testing.expect_value(t, res_js.err, stury.Query_Error.None)

		testing.expect_value(t, len(pq_rows), len(json_rows))
		for i in 0 ..< min(len(pq_rows), len(json_rows)) {
			testing.expect_value(t, pq_rows[i], json_rows[i])
		}
	}
}

@(test)
sql_column_batch_owned_names_and_parquet_groupby_uaf_regression :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Freed heap-allocated `batch.names` + `batch.src` before `sql.run_finish` (ASan UAF guard)
	//    across long (>8 byte) and short column names on both dict and non-dict Column_Batches.
	fmt_json := json.as(.Json)
	for use_dicts in ([2]bool{false, true}) {
		for col_name in ([2]string{"country_code", "cc"}) {
			sql_text := fmt.aprintf("SELECT %s, COUNT(*) AS n FROM _ GROUP BY %s ORDER BY %s", col_name, col_name, col_name)
			defer delete(sql_text)
			prog, cerr := sql.compile(sql_text, {permissive = true})
			testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
			defer sql.destroy_program(prog)
			testing.expect(t, prog.plan.hints.column_agg.active)

			h: query.Heap
			query.heap_init(&h, context.allocator)
			defer {
				testing.expect_value(t, query.heap_live(&h), u64(0))
				query.heap_destroy(&h)
			}
			run: sql.Run
			testing.expect_value(t, sql.run_init(&run, prog, &h), query.Run_End.Done)
			defer sql.run_destroy(&run)

			// Feed two batches whose `names` and `src` slabs are poisoned and freed before `run_finish`.
			for batch_vals in ([2][3]string{{"US", "PL", "US"}, {"DE", "PL", "US"}}) {
				slab := make([dynamic]u8)
				dn := [3]tape.Node{
					append_batch_str(&slab, "DE"),
					append_batch_str(&slab, "PL"),
					append_batch_str(&slab, "US"),
				}
				col_nodes := make([]tape.Node, len(batch_vals))
				col_ids := make([]u32, len(batch_vals))
				for s, ri in batch_vals {
					id: u32 = 0 if s == "DE" else (1 if s == "PL" else 2)
					col_ids[ri] = id
					col_nodes[ri] = dn[id]
				}
				heap_name := strings.clone(col_name)
				names := make([]string, 1)
				names[0] = heap_name
				cols := [1][]tape.Node{col_nodes}
				dicts := [1]tape.Column_Dict{{nodes = dn[:], ids = col_ids}}
				b := tape.Column_Batch{
					format = fmt_json,
					src    = slab[:],
					names  = names,
					cols   = cols[:],
					dicts  = dicts[:] if use_dicts else nil,
					nrows  = len(batch_vals),
				}
				testing.expect_value(t, sql.feed_column_batch(&run, &b), query.Run_End.Done)

				// Poison and free both `names` and `slab` BEFORE `sql.run_finish`.
				for &ch in transmute([]u8)heap_name { ch = 'X' }
				delete(heap_name)
				delete(names)
				for &ch in slab { ch = 0xAA }
				delete(slab)
				delete(col_nodes)
				delete(col_ids)
			}

			col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
			defer destroy_collected(&col)
			testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), query.Run_End.Done)
			testing.expect_value(t, len(col.rows), 3)
			if len(col.rows) == 3 {
				want0 := fmt.aprintf(`{{"%s":"DE","n":1}}`, col_name); defer delete(want0)
				want1 := fmt.aprintf(`{{"%s":"PL","n":2}}`, col_name); defer delete(want1)
				want2 := fmt.aprintf(`{{"%s":"US","n":3}}`, col_name); defer delete(want2)
				testing.expect_value(t, col.rows[0], want0)
				testing.expect_value(t, col.rows[1], want1)
				testing.expect_value(t, col.rows[2], want2)
			}
		}
	}

	// 2. End-to-end Parquet `GROUP BY` (no WHERE, multi-RG parallel, dict-encoded, long >8 byte column name `country_code`).
	sb := strings.builder_make(); defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	codes := [4]string{"DE", "FR", "PL", "US"}
	for i in 0 ..< 120 {
		if i > 0 { strings.write_byte(&sb, ',') }
		fmt.sbprintf(&sb, `{{"country_code":"%s","v":%d}}`, codes[i % 4], i + 1)
	}
	strings.write_byte(&sb, ']')
	json_bytes := transmute([]u8)strings.to_string(sb)
	jdoc, jerr := json.build(json_bytes)
	testing.expect_value(t, jerr, nil)
	defer tape.destroy(&jdoc)

	pq, _, werr := parquet.write(&jdoc, .Parquet, {}, {row_group_rows = 30, use_dictionary = true})
	testing.expect_value(t, werr, nil)
	defer delete(pq)

	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)

	emit_rows :: proc(data: rawptr, v: []u8) -> bool {
		out := (^[dynamic]string)(data)
		append(out, strings.clone(string(v)))
		return true
	}

	prog, cerr := stury.sql_compile("SELECT country_code, COUNT(*) AS n FROM _ GROUP BY country_code ORDER BY country_code")
	testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
	defer stury.sql_destroy(prog)

	want := make([dynamic]string)
	defer { for s in want { delete(s) }; delete(want) }
	res_js := stury.sql_eval(prog, json_bytes, engine.spec_of_id(.Json), emit_rows, &want)
	defer stury.query_result_destroy(&res_js)
	testing.expect_value(t, res_js.err, stury.Query_Error.None)

	got := make([dynamic]string)
	defer { for s in got { delete(s) }; delete(got) }
	res_pq := stury.sql_eval(prog, pq, engine.spec_of_id(.Parquet), emit_rows, &got, {framing = .Elements, read = {runner = &pool.runner}})
	defer stury.query_result_destroy(&res_pq)
	testing.expect_value(t, res_pq.err, stury.Query_Error.None)
	testing.expect_value(t, len(got), len(want))
	for i in 0 ..< min(len(got), len(want)) {
		testing.expect_value(t, got[i], want[i])
	}
}
