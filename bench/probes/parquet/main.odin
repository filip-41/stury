package parquet_probe

import "core:bytes"
import "core:fmt"
import "core:os"
import bench "bench:harness"
import "stury:formats/dsv"
import "stury:host"
import "stury:lib/core/tape"
import "stury:formats/parquet"

// Benchmark probe for `stury:parquet`: validation, serial & parallel RowGroup DOM build,
// LZ4_RAW & GZIP compressed reads with RLE_DICTIONARY, column-pruned demand scan,
// RowGroup min/max statistics pushdown (`agg_scan_rgs`), streaming `records_scan`,
// and uncompressed + compressed Parquet writing.
//
// Parquet buffers are generated in setup via `parquet.write_to` from an inferred prefix of
// `bench/fixtures/table.csv` so no large binary fixtures need to be committed to git.

PAR_THREADS :: 6
TABLE_MAX_BYTES :: 3 << 20
ROW_GROUP_ROWS :: 8192
RECORD_BATCH :: 256

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

@(private = "file")
read_fixture :: proc(fixtures, rel: string) -> []u8 {
	path := fmt.tprintf("%s/%s", fixtures, rel)
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {
		probe_fail("parquet probe: cannot read %s: %v", path, err)
	}
	return data
}

@(private = "file")
slice_rows_prefix :: proc(src: []u8, max_bytes: int) -> []u8 {
	if len(src) <= max_bytes {
		return src
	}
	cut := max_bytes
	for cut > 0 && src[cut - 1] != '\n' {
		cut -= 1
	}
	return src[:cut] if cut > 0 else src
}

@(private = "file")
bytes_checksum :: proc "contextless" (b: []u8) -> u64 #no_bounds_check {
	if len(b) == 0 {
		return 1
	}
	return u64(len(b)) * 31 + u64(b[0]) * 17 + u64(b[len(b) / 2]) * 7 + u64(b[len(b) - 1]) + 1
}

@(private = "file")
encode_parquet :: proc(doc: ^tape.Document, enc: parquet.Encode_Options) -> []u8 {
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 1 << 20, context.allocator)
	_, err := parquet.write_to(bytes.buffer_to_stream(&buf), doc, .Parquet, {}, enc, context.allocator)
	if err != nil {
		bytes.buffer_destroy(&buf)
		probe_fail("parquet probe: setup write_to (codec=%v) failed: %v", enc.codec, err)
	}
	return buf.buf[:]
}

// ---------------------------------------------------------------------------
// Group 1: Validate
// ---------------------------------------------------------------------------

Validate_Case :: struct {
	src: []u8,
}

@(private = "file")
bench_validate :: proc(c: ^Validate_Case) -> u64 {
	err := parquet.validate(c.src, .Parquet, {}, context.allocator)
	if err != nil {
		probe_fail("parquet probe: validate failed: %v", err)
	}
	return u64(len(c.src)) * 31 + 1
}

@(private = "file")
parity_validate :: proc(c: ^Validate_Case) -> string {
	err := parquet.validate(c.src, .Parquet, {}, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

// ---------------------------------------------------------------------------
// Group 2: DOM Build (Serial, Parallel, LZ4_RAW, GZIP)
// ---------------------------------------------------------------------------

Build_Case :: struct {
	src:  []u8,
	opts: parquet.Options,
}

@(private = "file")
bench_build :: proc(c: ^Build_Case) -> u64 {
	doc, err := parquet.build(c.src, .Parquet, c.opts, context.allocator)
	if err != nil {
		probe_fail("parquet probe: build failed: %v", err)
	}
	defer tape.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + doc.root_close * 17 + u64(len(doc.src)) + 1
}

@(private = "file")
parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := parquet.build(c.src, .Parquet, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer tape.destroy(&doc)
	return fmt.tprintf("nodes=%d root_close=%d", len(doc.nodes), doc.root_close)
}

// ---------------------------------------------------------------------------
// Group 3: Column-Pruned Scan & RowGroup Statistics Pushdown
// ---------------------------------------------------------------------------

Scan_Case :: struct {
	src:    []u8,
	demand: tape.Demand,
}

@(private = "file")
bench_scan :: proc(c: ^Scan_Case) -> u64 {
	doc, err := parquet.scan(c.src, &c.demand, .Parquet, {}, {}, context.allocator)
	if err != nil {
		probe_fail("parquet probe: scan failed: %v", err)
	}
	defer tape.destroy(&doc)
	rd := tape.Reader{doc = &doc}
	ans_total: u64
	for pi in 0 ..< len(c.demand.paths) {
		cnt := int(doc.partial.starts[pi + 1] - doc.partial.starts[pi])
		ans_total += u64(cnt)
		if cnt > 0 {
			n0, p0, _ := tape.answer(rd, pi, 0)
			if p0 == .Found {
				ans_total += u64(n0) * 7
			}
		}
	}
	return u64(len(doc.nodes)) * 31 + ans_total * 17 + 1
}

@(private = "file")
parity_scan :: proc(c: ^Scan_Case) -> string {
	doc, err := parquet.scan(c.src, &c.demand, .Parquet, {}, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer tape.destroy(&doc)
	found := 0
	rd := tape.Reader{doc = &doc}
	for pi in 0 ..< len(c.demand.paths) {
		cnt := int(doc.partial.starts[pi + 1] - doc.partial.starts[pi])
		for k in 0 ..< cnt {
			_, p, _ := tape.answer(rd, pi, k)
			if p == .Found {
				found += 1
			}
		}
	}
	return fmt.tprintf("nodes=%d found=%d", len(doc.nodes), found)
}

Agg_Filter_Case :: struct {
	src:    []u8,
	cols:   []tape.Batch_Col,
	filter: tape.Col_Filter,
	n_rgs:  int,
}

@(private = "file")
agg_count_sink :: proc(ctx: rawptr, batch: ^tape.Column_Batch) -> bool {
	cnt := (^u64)(ctx)
	if len(batch.row_mask) == 0 {
		cnt^ += u64(batch.nrows)
	} else {
		for m in batch.row_mask {
			if m { cnt^ += 1 }
		}
	}
	return true
}

@(private = "file")
bench_agg_filtered :: proc(c: ^Agg_Filter_Case) -> u64 {
	stats: tape.Agg_Scan_Stats
	rows: u64
	handled, err := parquet.agg_scan_rgs(c.src, 0, c.n_rgs, &c.filter, .Parquet, {}, c.cols, agg_count_sink, &rows, context.allocator, &stats)
	if err != nil || !handled {
		probe_fail("parquet probe: agg_scan_rgs failed: handled=%v err=%v", handled, err)
	}
	if stats.bytes_pruned == 0 {
		probe_fail("parquet probe: expected bytes_pruned > 0, got 0")
	}
	return rows * 31 + stats.bytes_pruned + 1
}

@(private = "file")
parity_agg_filtered :: proc(c: ^Agg_Filter_Case) -> string {
	stats: tape.Agg_Scan_Stats
	rows: u64
	handled, err := parquet.agg_scan_rgs(c.src, 0, c.n_rgs, &c.filter, .Parquet, {}, c.cols, agg_count_sink, &rows, context.allocator, &stats)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	return fmt.tprintf("handled=%v rows=%d total=%d pruned=%d", handled, rows, stats.total_rows, stats.bytes_pruned)
}

// ---------------------------------------------------------------------------
// Group 4: Streaming Records Scan
// ---------------------------------------------------------------------------

Records_Scan_Case :: struct {
	src:    []u8,
	demand: tape.Demand,
}

@(private = "file")
bench_records_scan :: proc(c: ^Records_Scan_Case) -> u64 {
	r := parquet.records_open(c.src, .Elements, .Parquet)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	total_recs: u64
	total_nodes: u64
	for {
		n := parquet.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
		for i in 0 ..< n {
			if recs[i].err != nil {
				probe_fail("parquet probe: records_scan record err=%v", recs[i].err)
			}
			total_nodes += u64(len(docs[i].nodes))
		}
		total_recs += u64(n)
		if n < RECORD_BATCH {
			break
		}
	}
	if r.err != nil || total_recs == 0 {
		probe_fail("parquet probe: records_scan failed: err=%v recs=%d", r.err, total_recs)
	}
	return total_recs * 31 + total_nodes * 17 + 1
}

@(private = "file")
parity_records_scan :: proc(c: ^Records_Scan_Case) -> string {
	r := parquet.records_open(c.src, .Elements, .Parquet)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	total_recs: u64
	total_nodes: u64
	for {
		n := parquet.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
		for i in 0 ..< n {
			total_nodes += u64(len(docs[i].nodes))
		}
		total_recs += u64(n)
		if n < RECORD_BATCH {
			break
		}
	}
	return fmt.tprintf("err=%v recs=%d nodes=%d", r.err, total_recs, total_nodes)
}

// ---------------------------------------------------------------------------
// Group 5: Write (Uncompressed, LZ4_RAW, GZIP)
// ---------------------------------------------------------------------------

Write_Case :: struct {
	doc: ^tape.Document,
	enc: parquet.Encode_Options,
}

@(private = "file")
bench_write :: proc(c: ^Write_Case) -> u64 {
	out, _, err := parquet.write(c.doc, .Parquet, {}, c.enc, context.allocator)
	if err != nil || len(out) == 0 {
		probe_fail("parquet probe: write failed: err=%v len=%d", err, len(out))
	}
	defer delete(out)
	return bytes_checksum(out)
}

@(private = "file")
parity_write :: proc(c: ^Write_Case) -> string {
	out, _, err := parquet.write(c.doc, .Parquet, {}, c.enc, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d chk=%016x", len(out), bytes_checksum(out))
}

// ---------------------------------------------------------------------------
// Entry Point
// ---------------------------------------------------------------------------

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"

	if !bench.selected(
		"validate_table", "build_table", "build_table_par",
		"build_table_lz4", "build_table_gzip",
		"scan_table_two_cols", "scan_table_filtered", "records_scan_table",
		"write_table", "write_table_lz4", "write_table_gzip",
	) {
		return
	}

	pool: host.Pool
	if perr := host.pool_init(&pool, PAR_THREADS); perr != nil {
		probe_fail("parquet probe: pool_init failed: %v", perr)
	}
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	csv_full := read_fixture(fixtures, "table.csv")
	csv_slice := slice_rows_prefix(csv_full, TABLE_MAX_BYTES)
	table_doc, berr := dsv.build(csv_slice, .Csv, {format = tape.Dsv_Options{infer = true}}, context.allocator)
	if berr != nil {
		probe_fail("parquet probe: dsv.build table.csv failed: %v", berr)
	}
	defer {
		tape.destroy(&table_doc)
		delete(csv_full)
	}

	if bench.selected(
		"validate_table", "build_table", "build_table_par",
		"scan_table_two_cols", "scan_table_filtered", "records_scan_table",
	) {
		pq_plain := encode_parquet(&table_doc, {row_group_rows = ROW_GROUP_ROWS, codec = .Uncompressed})
		defer delete(pq_plain)

		if bench.selected("validate_table") {
			c := Validate_Case{src = pq_plain}
			bench.run_with("validate_table", len(pq_plain), &c, bench_validate, parity_validate)
		}
		if bench.selected("build_table") {
			c := Build_Case{src = pq_plain}
			bench.run_with("build_table", len(pq_plain), &c, bench_build, parity_build)
		}
		if bench.selected("build_table_par") {
			c := Build_Case{src = pq_plain, opts = {runner = runner}}
			bench.run_with("build_table_par", len(pq_plain), &c, bench_build, parity_build)
		}
		if bench.selected("scan_table_two_cols") {
			p_id := [2]tape.Step{tape.All{}, tape.Name("id")}
			p_price := [2]tape.Step{tape.All{}, tape.Name("price")}
			dem, derr := tape.demand_of([][]tape.Step{p_id[:], p_price[:]}, allocator = context.allocator)
			if derr != nil {
				probe_fail("parquet probe: demand_of scan_table_two_cols failed: %v", derr)
			}
			defer tape.destroy(&dem)
			c := Scan_Case{src = pq_plain, demand = dem}
			bench.run_with("scan_table_two_cols", len(pq_plain), &c, bench_scan, parity_scan)
		}
		if bench.selected("scan_table_filtered") {
			n_rgs, rerr := parquet.row_group_count(pq_plain, .Parquet, {}, context.allocator)
			if rerr != nil {
				probe_fail("parquet probe: row_group_count failed: %v", rerr)
			}
			cols := [2]tape.Batch_Col{{name = "id"}, {name = "price"}}
			preds := [1]tape.Col_Pred{{column = "id", op = .Ge, value = i64(36000)}}
			c := Agg_Filter_Case{
				src    = pq_plain,
				cols   = cols[:],
				filter = {preds = preds[:], filter_rows = true},
				n_rgs  = n_rgs,
			}
			bench.run_with("scan_table_filtered", len(pq_plain), &c, bench_agg_filtered, parity_agg_filtered)
		}
		if bench.selected("records_scan_table") {
			p_id := [1]tape.Step{tape.Name("id")}
			p_code := [1]tape.Step{tape.Name("code")}
			dem, derr := tape.demand_of([][]tape.Step{p_id[:], p_code[:]}, allocator = context.allocator)
			if derr != nil {
				probe_fail("parquet probe: demand_of records_scan_table failed: %v", derr)
			}
			defer tape.destroy(&dem)
			c := Records_Scan_Case{src = pq_plain, demand = dem}
			bench.run_with("records_scan_table", len(pq_plain), &c, bench_records_scan, parity_records_scan)
		}
	}

	if bench.selected("build_table_lz4") {
		pq_lz4 := encode_parquet(&table_doc, {row_group_rows = ROW_GROUP_ROWS, codec = .Lz4_Raw, use_dictionary = true})
		defer delete(pq_lz4)
		c := Build_Case{src = pq_lz4}
		bench.run_with("build_table_lz4", len(pq_lz4), &c, bench_build, parity_build)
	}

	if bench.selected("build_table_gzip") {
		pq_gzip := encode_parquet(&table_doc, {row_group_rows = ROW_GROUP_ROWS, codec = .Gzip, use_dictionary = true})
		defer delete(pq_gzip)
		c := Build_Case{src = pq_gzip}
		bench.run_with("build_table_gzip", len(pq_gzip), &c, bench_build, parity_build)
	}

	if bench.selected("write_table") {
		enc := parquet.Encode_Options{row_group_rows = ROW_GROUP_ROWS, codec = .Uncompressed}
		probe_out := encode_parquet(&table_doc, enc)
		nbytes := len(probe_out)
		delete(probe_out)
		c := Write_Case{doc = &table_doc, enc = enc}
		bench.run_with("write_table", nbytes, &c, bench_write, parity_write)
	}

	if bench.selected("write_table_lz4") {
		enc := parquet.Encode_Options{row_group_rows = ROW_GROUP_ROWS, codec = .Lz4_Raw, use_dictionary = true}
		probe_out := encode_parquet(&table_doc, enc)
		nbytes := len(probe_out)
		delete(probe_out)
		c := Write_Case{doc = &table_doc, enc = enc}
		bench.run_with("write_table_lz4", nbytes, &c, bench_write, parity_write)
	}

	if bench.selected("write_table_gzip") {
		enc := parquet.Encode_Options{row_group_rows = ROW_GROUP_ROWS, codec = .Gzip, use_dictionary = true}
		probe_out := encode_parquet(&table_doc, enc)
		nbytes := len(probe_out)
		delete(probe_out)
		c := Write_Case{doc = &table_doc, enc = enc}
		bench.run_with("write_table_gzip", nbytes, &c, bench_write, parity_write)
	}
}
