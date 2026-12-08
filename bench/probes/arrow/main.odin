package arrow_probe

import "core:bytes"
import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:formats/arrow"
import "stury:formats/dsv"
import "stury:host"
import "stury:formats/json"
import "stury:lib/core/tape"

// Benchmark probe for `stury:arrow`: IPC File & Stream validation, serial & parallel RecordBatch
// DOM build, LZ4_Frame decompression, nested Struct/List columns, column-pruned demand scan,
// streaming RecordBatch-bounded `records_scan`, and flat + nested Arrow IPC writing.
//
// Arrow buffers are materialized during setup from `bench/fixtures/table.csv` (prefix slice) and
// deterministic nested rows so no large binary fixtures need to be committed to git.

PAR_THREADS :: 6
TABLE_MAX_BYTES :: 3 << 20
BATCH_ROWS :: 8192
NESTED_ROWS :: 8192
NESTED_BATCH_ROWS :: 2048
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
		probe_fail("arrow probe: cannot read %s: %v", path, err)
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
encode_arrow :: proc(doc: ^tape.Document, spec: arrow.Spec, enc: arrow.Encode_Options) -> []u8 {
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 1 << 20, context.allocator)
	_, err := arrow.write_to(bytes.buffer_to_stream(&buf), doc, spec, {}, enc, context.allocator)
	if err != nil {
		bytes.buffer_destroy(&buf)
		probe_fail("arrow probe: setup write_to (%v) failed: %v", spec, err)
	}
	return buf.buf[:]
}

@(private = "file")
SERVICES := [8]string{
	"auth-gateway",
	"billing-core",
	"checkout-api",
	"search-index",
	"notify-queue",
	"profile-store",
	"metrics-ingest",
	"edge-router",
}

@(private = "file")
REGIONS := [4]string{"us-east-1", "us-west-2", "eu-west-1", "ap-south-1"}

@(private = "file")
build_nested_json :: proc(rows: int) -> []u8 {
	sb := strings.builder_make(0, rows * 128 + 16)
	strings.write_byte(&sb, '[')
	for i in 0 ..< rows {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		svc := SERVICES[i & 7]
		reg := REGIONS[(i >> 3) & 3]
		st := 200 if (i % 9) != 0 else 503
		fmt.sbprintf(
			&sb,
			`{{"id":%d,"service":"%s","status":%d,"meta":{{"region":"%s","tier":%d}},"tags":["v1","t%d","r%d"]}}`,
			i, svc, st, reg, (i % 3) + 1, i & 15, i & 7,
		)
	}
	strings.write_byte(&sb, ']')
	return transmute([]u8)strings.to_string(sb)
}

// ---------------------------------------------------------------------------
// Group 1: Validate
// ---------------------------------------------------------------------------

Validate_Case :: struct {
	src:  []u8,
	spec: arrow.Spec,
}

@(private = "file")
bench_validate :: proc(c: ^Validate_Case) -> u64 {
	err := arrow.validate(c.src, c.spec, {}, context.allocator)
	if err != nil {
		probe_fail("arrow probe: validate failed: %v", err)
	}
	return u64(len(c.src)) * 31 + u64(c.spec) + 1
}

@(private = "file")
parity_validate :: proc(c: ^Validate_Case) -> string {
	err := arrow.validate(c.src, c.spec, {}, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

// ---------------------------------------------------------------------------
// Group 2: DOM Build (Serial, Parallel, LZ4, Stream, Nested)
// ---------------------------------------------------------------------------

Build_Case :: struct {
	src:  []u8,
	spec: arrow.Spec,
	opts: arrow.Options,
}

@(private = "file")
bench_build :: proc(c: ^Build_Case) -> u64 {
	doc, err := arrow.build(c.src, c.spec, c.opts, context.allocator)
	if err != nil {
		probe_fail("arrow probe: build failed: %v", err)
	}
	defer arrow.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + doc.root_close * 17 + u64(len(doc.src)) + 1
}

@(private = "file")
parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := arrow.build(c.src, c.spec, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer arrow.destroy(&doc)
	return fmt.tprintf("nodes=%d root_close=%d", len(doc.nodes), doc.root_close)
}

// ---------------------------------------------------------------------------
// Group 3: Column-Pruned Scan
// ---------------------------------------------------------------------------

Scan_Case :: struct {
	src:       []u8,
	spec:      arrow.Spec,
	demand:    tape.Demand,
	want_cols: int,
}

@(private = "file")
bench_scan :: proc(c: ^Scan_Case) -> u64 {
	stats: arrow.Scan_Stats
	doc, err := arrow.scan_with_stats(c.src, &c.demand, c.spec, {}, {}, &stats, context.allocator)
	if err != nil {
		probe_fail("arrow probe: scan failed: %v", err)
	}
	defer arrow.destroy(&doc)
	if c.want_cols > 0 && stats.columns_read != c.want_cols {
		probe_fail("arrow probe: expected %d columns read, got %d", c.want_cols, stats.columns_read)
	}
	rd := arrow.Reader{doc = &doc}
	ans_total: u64
	for pi in 0 ..< len(c.demand.paths) {
		cnt := int(doc.partial.starts[pi + 1] - doc.partial.starts[pi])
		ans_total += u64(cnt)
		if cnt > 0 {
			n0, p0, _ := arrow.answer(rd, pi, 0)
			if p0 == .Found {
				ans_total += u64(n0) * 7
			}
		}
	}
	return u64(len(doc.nodes)) * 31 + ans_total * 17 + u64(stats.columns_read) + 1
}

@(private = "file")
parity_scan :: proc(c: ^Scan_Case) -> string {
	stats: arrow.Scan_Stats
	doc, err := arrow.scan_with_stats(c.src, &c.demand, c.spec, {}, {}, &stats, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer arrow.destroy(&doc)
	found := 0
	rd := arrow.Reader{doc = &doc}
	for pi in 0 ..< len(c.demand.paths) {
		cnt := int(doc.partial.starts[pi + 1] - doc.partial.starts[pi])
		for k in 0 ..< cnt {
			_, p, _ := arrow.answer(rd, pi, k)
			if p == .Found {
				found += 1
			}
		}
	}
	return fmt.tprintf("nodes=%d found=%d cols=%d/%d rows=%d", len(doc.nodes), found, stats.columns_read, stats.columns_total, stats.rows_read)
}

// ---------------------------------------------------------------------------
// Group 4: Streaming Records Scan
// ---------------------------------------------------------------------------

Records_Scan_Case :: struct {
	src:    []u8,
	spec:   arrow.Spec,
	demand: tape.Demand,
}

@(private = "file")
bench_records_scan :: proc(c: ^Records_Scan_Case) -> u64 {
	r := arrow.records_open(c.src, .Elements, c.spec)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	total_recs: u64
	total_nodes: u64
	for {
		n := arrow.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
		for i in 0 ..< n {
			if recs[i].err != nil {
				probe_fail("arrow probe: records_scan record err=%v", recs[i].err)
			}
			total_nodes += u64(len(docs[i].nodes))
		}
		total_recs += u64(n)
		if n < RECORD_BATCH {
			break
		}
	}
	if r.err != nil || total_recs == 0 {
		probe_fail("arrow probe: records_scan failed: err=%v recs=%d", r.err, total_recs)
	}
	return total_recs * 31 + total_nodes * 17 + 1
}

@(private = "file")
parity_records_scan :: proc(c: ^Records_Scan_Case) -> string {
	r := arrow.records_open(c.src, .Elements, c.spec)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	total_recs: u64
	total_nodes: u64
	for {
		n := arrow.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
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
// Group 5: Write (File, Stream, Nested)
// ---------------------------------------------------------------------------

Write_Case :: struct {
	doc:  ^tape.Document,
	spec: arrow.Spec,
	enc:  arrow.Encode_Options,
}

@(private = "file")
bench_write :: proc(c: ^Write_Case) -> u64 {
	out, _, err := arrow.write(c.doc, c.spec, {}, c.enc, context.allocator)
	if err != nil || len(out) == 0 {
		probe_fail("arrow probe: write failed: err=%v len=%d", err, len(out))
	}
	defer delete(out)
	return bytes_checksum(out)
}

@(private = "file")
parity_write :: proc(c: ^Write_Case) -> string {
	out, _, err := arrow.write(c.doc, c.spec, {}, c.enc, context.allocator)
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

	pool: host.Pool
	if perr := host.pool_init(&pool, PAR_THREADS); perr != nil {
		probe_fail("arrow probe: pool_init failed: %v", perr)
	}
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// Flat table group (inferred prefix of table.csv -> multi-batch Arrow IPC).
	if bench.selected(
		"validate_table", "validate_stream",
		"build_table", "build_table_par", "build_table_lz4", "build_stream",
		"scan_table_two_cols", "records_scan_table",
		"write_table", "write_stream",
	) {
		csv_full := read_fixture(fixtures, "table.csv")
		csv_slice := slice_rows_prefix(csv_full, TABLE_MAX_BYTES)
		table_doc, berr := dsv.build(csv_slice, .Csv, {format = dsv.Dsv_Options{infer = true}}, context.allocator)
		if berr != nil {
			probe_fail("arrow probe: dsv.build table.csv failed: %v", berr)
		}
		defer {
			dsv.destroy(&table_doc)
			delete(csv_full)
		}

		if bench.selected("validate_table", "build_table", "build_table_par", "scan_table_two_cols", "records_scan_table") {
			ipc_file := encode_arrow(&table_doc, .File, {batch_rows = BATCH_ROWS})
			defer delete(ipc_file)

			if bench.selected("validate_table") {
				c := Validate_Case{src = ipc_file, spec = .File}
				bench.run_with("validate_table", len(ipc_file), &c, bench_validate, parity_validate)
			}
			if bench.selected("build_table") {
				c := Build_Case{src = ipc_file, spec = .File}
				bench.run_with("build_table", len(ipc_file), &c, bench_build, parity_build)
			}
			if bench.selected("build_table_par") {
				c := Build_Case{src = ipc_file, spec = .File, opts = {runner = runner}}
				bench.run_with("build_table_par", len(ipc_file), &c, bench_build, parity_build)
			}
			if bench.selected("scan_table_two_cols") {
				p_id := [2]tape.Step{tape.All{}, tape.Name("id")}
				p_price := [2]tape.Step{tape.All{}, tape.Name("price")}
				dem, derr := arrow.demand_of([][]tape.Step{p_id[:], p_price[:]}, allocator = context.allocator)
				if derr != nil {
					probe_fail("arrow probe: demand_of scan_table_two_cols failed: %v", derr)
				}
				defer arrow.destroy(&dem)
				c := Scan_Case{src = ipc_file, spec = .File, demand = dem, want_cols = 2}
				bench.run_with("scan_table_two_cols", len(ipc_file), &c, bench_scan, parity_scan)
			}
			if bench.selected("records_scan_table") {
				p_id := [1]tape.Step{tape.Name("id")}
				p_code := [1]tape.Step{tape.Name("code")}
				dem, derr := arrow.demand_of([][]tape.Step{p_id[:], p_code[:]}, allocator = context.allocator)
				if derr != nil {
					probe_fail("arrow probe: demand_of records_scan_table failed: %v", derr)
				}
				defer arrow.destroy(&dem)
				c := Records_Scan_Case{src = ipc_file, spec = .File, demand = dem}
				bench.run_with("records_scan_table", len(ipc_file), &c, bench_records_scan, parity_records_scan)
			}
		}

		if bench.selected("build_table_lz4") {
			ipc_lz4 := encode_arrow(&table_doc, .File, {batch_rows = BATCH_ROWS, compression = .LZ4_Frame})
			defer delete(ipc_lz4)
			c := Build_Case{src = ipc_lz4, spec = .File}
			bench.run_with("build_table_lz4", len(ipc_lz4), &c, bench_build, parity_build)
		}

		if bench.selected("validate_stream", "build_stream") {
			ipc_stream := encode_arrow(&table_doc, .Stream, {batch_rows = BATCH_ROWS})
			defer delete(ipc_stream)
			if bench.selected("validate_stream") {
				c := Validate_Case{src = ipc_stream, spec = .Stream}
				bench.run_with("validate_stream", len(ipc_stream), &c, bench_validate, parity_validate)
			}
			if bench.selected("build_stream") {
				c := Build_Case{src = ipc_stream, spec = .Stream}
				bench.run_with("build_stream", len(ipc_stream), &c, bench_build, parity_build)
			}
		}

		if bench.selected("write_table") {
			probe_out := encode_arrow(&table_doc, .File, {batch_rows = BATCH_ROWS})
			nbytes := len(probe_out)
			delete(probe_out)
			c := Write_Case{doc = &table_doc, spec = .File, enc = {batch_rows = BATCH_ROWS}}
			bench.run_with("write_table", nbytes, &c, bench_write, parity_write)
		}
		if bench.selected("write_stream") {
			probe_out := encode_arrow(&table_doc, .Stream, {batch_rows = BATCH_ROWS})
			nbytes := len(probe_out)
			delete(probe_out)
			c := Write_Case{doc = &table_doc, spec = .Stream, enc = {batch_rows = BATCH_ROWS}}
			bench.run_with("write_stream", nbytes, &c, bench_write, parity_write)
		}
	}

	// Nested Struct + List columns group.
	if bench.selected("build_nested", "write_nested") {
		nested_json := build_nested_json(NESTED_ROWS)
		defer delete(nested_json)
		nested_doc, jerr := json.build(nested_json, .Json, {}, context.allocator)
		if jerr != nil {
			probe_fail("arrow probe: json.build nested failed: %v", jerr)
		}
		defer json.destroy(&nested_doc)

		if bench.selected("build_nested") {
			ipc_nested := encode_arrow(&nested_doc, .File, {batch_rows = NESTED_BATCH_ROWS})
			defer delete(ipc_nested)
			c := Build_Case{src = ipc_nested, spec = .File}
			bench.run_with("build_nested", len(ipc_nested), &c, bench_build, parity_build)
		}
		if bench.selected("write_nested") {
			probe_out := encode_arrow(&nested_doc, .File, {batch_rows = NESTED_BATCH_ROWS})
			nbytes := len(probe_out)
			delete(probe_out)
			c := Write_Case{doc = &nested_doc, spec = .File, enc = {batch_rows = NESTED_BATCH_ROWS}}
			bench.run_with("write_nested", nbytes, &c, bench_write, parity_write)
		}
	}
}
