package bstury_probe

import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:lang/jq"
import "stury:lib/core/bstury"
import "stury:lib/core/tape"
import "stury:lib/query"

// Benchmark probe for `stury:lib/core/bstury`: lossless save/load (owned, borrow, bor+nocrc, zstd),
// container validation, O(1) multi-document random access & `records_scan`, and end-to-end query
// comparison against JSON and inferred CSV on identical fixtures and exact output parity.

TABLE_MAX_BYTES :: 8 << 20
MULTIDOC_COUNT  :: 64
MULTIDOC_ROWS   :: 64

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
		probe_fail("bstury probe: cannot read %s: %v", path, err)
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
must_compile :: proc(src: string) -> ^jq.Program {
	prog, errs := jq.compile(src)
	if len(errs) > 0 || prog == nil {
		probe_fail("bstury probe: compile %q failed", src)
	}
	return prog
}

@(private = "file")
must_save :: proc(doc: ^tape.Document, opts: bstury.Save_Options) -> []u8 {
	blob, err := bstury.save_document(doc, opts, context.allocator)
	if err.kind != .None {
		probe_fail("bstury probe: save_document failed: %v (%s)", err.kind, err.detail)
	}
	return blob
}

@(private = "file")
checksum_value :: proc(h: ^query.Heap, v: query.Value) -> u64 {
	#partial switch query.type_of(v) {
	case .Null:
		return 1
	case .False:
		return 2
	case .True:
		return 3
	case .Number:
		if i, ok := query.as_i64(v); ok {
			return u64(i) * 1315423911 + 5
		}
		return u64(query.trunc_i64(v)) * 1315423911 + 7
	case .String:
		s := query.text_of(v)
		n := u64(len(s))
		if n == 0 {
			return 11
		}
		return n * 31 + u64(s[0]) * 17 + u64(s[n - 1]) + 13
	case .Array, .Object:
		return u64(query.length_of(h, v)) * 2654435761 + 19
	}
	return 23
}

@(private = "file")
eval_doc_jq :: proc(doc: ^tape.Document, prog: ^jq.Program) -> (count, sum: u64) {
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	dv, st := query.document_value(&h, doc^, owned = false)
	if st != .Ok {
		probe_fail("bstury probe: document_value failed: %v", st)
	}
	defer query.release(&h, dv)

	Sink :: struct {
		count: u64,
		sum:   u64,
	}
	sink := Sink{}
	run: jq.Run
	jq.run_init(&run, prog, &h, nil)
	defer jq.run_destroy(&run)

	end := jq.run_value(&run, dv, proc(d: rawptr, v: query.Value, hp: ^query.Heap) -> bool {
		s := (^Sink)(d)
		s.count += 1
		s.sum = s.sum * 31 + checksum_value(hp, v)
		query.release(hp, v)
		return true
	}, &sink)
	if end != .Done {
		probe_fail("bstury probe: jq eval failed: %v", end)
	}
	return sink.count, sink.sum
}

// ---------------------------------------------------------------------------
// Cases: Save / Load / Validate
// ---------------------------------------------------------------------------

Save_Case :: struct {
	doc:  ^tape.Document,
	opts: bstury.Save_Options,
}

@(private = "file")
bench_save :: proc(c: ^Save_Case) -> u64 {
	blob, err := bstury.save_document(c.doc, c.opts, context.allocator)
	if err.kind != .None {
		probe_fail("bstury probe: save failed: %v (%s)", err.kind, err.detail)
	}
	defer delete(blob)
	return bytes_checksum(blob)
}

@(private = "file")
parity_save :: proc(c: ^Save_Case) -> string {
	blob, err := bstury.save_document(c.doc, c.opts, context.allocator)
	if err.kind != .None {
		return fmt.tprintf("err=%v", err.kind)
	}
	defer delete(blob)
	return fmt.tprintf("bytes=%d chk=%016x", len(blob), bytes_checksum(blob))
}

Load_Case :: struct {
	blob: []u8,
	opts: bstury.Load_Options,
}

@(private = "file")
bench_load :: proc(c: ^Load_Case) -> u64 {
	ld, err := bstury.load_document(c.blob, c.opts, context.allocator)
	if err.kind != .None {
		probe_fail("bstury probe: load failed: %v (%s)", err.kind, err.detail)
	}
	defer bstury.destroy(&ld)
	return u64(len(ld.document.nodes)) * 31 + ld.document.root_close * 17 + u64(len(ld.document.facts)) + 1
}

@(private = "file")
parity_load :: proc(c: ^Load_Case) -> string {
	ld, err := bstury.load_document(c.blob, c.opts, context.allocator)
	if err.kind != .None {
		return fmt.tprintf("err=%v", err.kind)
	}
	defer bstury.destroy(&ld)
	return fmt.tprintf("nodes=%d facts=%d tab=%v", len(ld.document.nodes), len(ld.document.facts), ld.meta.is_tabular)
}

Validate_Case :: struct {
	blob: []u8,
}

@(private = "file")
bench_validate :: proc(c: ^Validate_Case) -> u64 {
	err := bstury.validate(c.blob, .Bstury, {}, context.allocator)
	if err != nil {
		probe_fail("bstury probe: validate failed: %v", err)
	}
	return u64(len(c.blob)) * 31 + 1
}

@(private = "file")
parity_validate :: proc(c: ^Validate_Case) -> string {
	err := bstury.validate(c.blob, .Bstury, {}, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.blob))
}

// ---------------------------------------------------------------------------
// Cases: End-to-End Lossless Query (bstury vs source JSON / CSV)
// ---------------------------------------------------------------------------

Query_Source :: enum u8 {
	Bstury_Borrow,
	Bstury_Zstd,
	Json,
	Csv_Infer,
}

Query_Case :: struct {
	src:  []u8,
	kind: Query_Source,
	prog: ^jq.Program,
}

@(private = "file")
run_query_once :: proc(c: ^Query_Case) -> (count, sum: u64) {
	switch c.kind {
	case .Bstury_Borrow:
		ld, err := bstury.load_document(c.src, {borrow = true}, context.allocator)
		if err.kind != .None {
			probe_fail("bstury probe: query load borrow failed: %v", err.kind)
		}
		defer bstury.destroy(&ld)
		return eval_doc_jq(&ld.document, c.prog)
	case .Bstury_Zstd:
		ld, err := bstury.load_document(c.src, {}, context.allocator)
		if err.kind != .None {
			probe_fail("bstury probe: query load zstd failed: %v", err.kind)
		}
		defer bstury.destroy(&ld)
		return eval_doc_jq(&ld.document, c.prog)
	case .Json:
		doc, err := json.build(c.src, .Json, {}, context.allocator)
		if err != nil {
			probe_fail("bstury probe: query json.build failed: %v", err)
		}
		defer tape.destroy(&doc)
		return eval_doc_jq(&doc, c.prog)
	case .Csv_Infer:
		doc, err := dsv.build(c.src, .Csv, {format = tape.Dsv_Options{infer = true}}, context.allocator)
		if err != nil {
			probe_fail("bstury probe: query dsv.build failed: %v", err)
		}
		defer tape.destroy(&doc)
		return eval_doc_jq(&doc, c.prog)
	}
	return 0, 0
}

@(private = "file")
bench_query :: proc(c: ^Query_Case) -> u64 {
	cnt, sum := run_query_once(c)
	return cnt * 1315423911 + sum + 1
}

@(private = "file")
parity_query :: proc(c: ^Query_Case) -> string {
	cnt, sum := run_query_once(c)
	return fmt.tprintf("count=%d sum=%016x", cnt, sum)
}

// ---------------------------------------------------------------------------
// Cases: Multi-Document Stream (O(1) Random Access + records_scan)
// ---------------------------------------------------------------------------

Multidoc_Save_Case :: struct {
	docs: []tape.Document,
}

@(private = "file")
bench_multidoc_save :: proc(c: ^Multidoc_Save_Case) -> u64 {
	blob, err := bstury.save_documents(c.docs, {origin_framing = .Lines}, context.allocator)
	if err.kind != .None {
		probe_fail("bstury probe: save_documents failed: %v", err.kind)
	}
	defer delete(blob)
	return bytes_checksum(blob)
}

@(private = "file")
parity_multidoc_save :: proc(c: ^Multidoc_Save_Case) -> string {
	blob, err := bstury.save_documents(c.docs, {origin_framing = .Lines}, context.allocator)
	if err.kind != .None {
		return fmt.tprintf("err=%v", err.kind)
	}
	defer delete(blob)
	return fmt.tprintf("docs=%d bytes=%d chk=%016x", len(c.docs), len(blob), bytes_checksum(blob))
}

Multidoc_At_Case :: struct {
	blob:  []u8,
	index: u32,
}

@(private = "file")
bench_multidoc_at :: proc(c: ^Multidoc_At_Case) -> u64 {
	ld, err := bstury.load_document_at(c.blob, c.index, {borrow = true}, context.allocator)
	if err.kind != .None {
		probe_fail("bstury probe: load_document_at failed: %v", err.kind)
	}
	defer bstury.destroy(&ld)
	return u64(len(ld.document.nodes)) * 31 + u64(c.index) + 1
}

@(private = "file")
parity_multidoc_at :: proc(c: ^Multidoc_At_Case) -> string {
	ld, err := bstury.load_document_at(c.blob, c.index, {borrow = true}, context.allocator)
	if err.kind != .None {
		return fmt.tprintf("err=%v", err.kind)
	}
	defer bstury.destroy(&ld)
	return fmt.tprintf("idx=%d nodes=%d", c.index, len(ld.document.nodes))
}

Multidoc_Scan_Case :: struct {
	blob: []u8,
}

@(private = "file")
bench_multidoc_scan :: proc(c: ^Multidoc_Scan_Case) -> u64 {
	recs := bstury.records_open(c.blob, .Concatenated, .Bstury)
	defer tape.destroy_records(&recs)
	if recs.err != nil {
		probe_fail("bstury probe: records_open failed: %v", recs.err)
	}

	out_recs: [16]tape.Record = ---
	out_docs: [16]tape.Document = ---
	total_nodes := u64(0)
	total_docs := u64(0)
	for {
		n := bstury.records_scan(&recs, nil, out_recs[:], out_docs[:], {}, context.allocator)
		if n == 0 {
			break
		}
		for i in 0 ..< n {
			total_nodes += u64(len(out_docs[i].nodes))
			total_docs += 1
		}
	}
	if recs.err != nil {
		probe_fail("bstury probe: records_scan err: %v", recs.err)
	}
	return total_docs * 1315423911 + total_nodes + 1
}

@(private = "file")
parity_multidoc_scan :: proc(c: ^Multidoc_Scan_Case) -> string {
	chk := bench_multidoc_scan(c)
	return fmt.tprintf("chk=%016x", chk)
}

@(private = "file")
build_multidoc_batch :: proc(doc_count, rows_per_doc: int) -> []tape.Document {
	docs := make([]tape.Document, doc_count, context.allocator)
	services := [4]string{"auth", "billing", "search", "edge"}
	for d in 0 ..< doc_count {
		sb := strings.builder_make(0, rows_per_doc * 64 + 32)
		fmt.sbprintf(&sb, `{{"batch":%d,"events":[`, d)
		for r in 0 ..< rows_per_doc {
			if r > 0 { strings.write_byte(&sb, ',') }
			fmt.sbprintf(&sb, `{{"id":%d,"svc":"%s","status":%d}}`, d * rows_per_doc + r, services[(d + r) & 3], 200 if (r % 7) != 0 else 503)
		}
		strings.write_string(&sb, "]}")
		src := transmute([]u8)strings.to_string(sb)
		doc, err := json.build(src, .Json, {}, context.allocator)
		if err != nil {
			probe_fail("bstury probe: build_multidoc_batch json.build failed: %v", err)
		}
		// Copy into owned bstury round-trip so we can free `src` safely.
		blob := must_save(&doc, {})
		tape.destroy(&doc)
		strings.builder_destroy(&sb)
		ld, lerr := bstury.load_document(blob, {}, context.allocator)
		delete(blob)
		if lerr.kind != .None {
			probe_fail("bstury probe: build_multidoc_batch load failed: %v", lerr.kind)
		}
		docs[d] = ld.document
	}
	return docs
}

// ---------------------------------------------------------------------------
// Cases: Demand-Driven Scan (`bstury.scan` & `records_scan` with `Demand`)
// ---------------------------------------------------------------------------

Scan_Case :: struct {
	blob:   []u8,
	demand: ^tape.Demand,
	read:   tape.Read_Options,
	opts:   tape.Options,
}

@(private = "file")
bench_scan :: proc(c: ^Scan_Case) -> u64 {
	doc, err := bstury.scan(c.blob, c.demand, .Bstury, c.read, c.opts, context.allocator)
	if err != nil {
		probe_fail("bstury probe: scan failed: %v", err)
	}
	defer tape.destroy(&doc)
	ans_n := u64(0)
	if doc.partial != nil {
		ans_n = u64(len(doc.partial.answers))
	}
	return u64(len(doc.nodes)) * 1315423911 + ans_n * 31 + 1
}

@(private = "file")
parity_scan :: proc(c: ^Scan_Case) -> string {
	doc, err := bstury.scan(c.blob, c.demand, .Bstury, c.read, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer tape.destroy(&doc)
	ans_n := len(doc.partial.answers) if doc.partial != nil else 0
	return fmt.tprintf("nodes=%d ans=%d stopped=%v", len(doc.nodes), ans_n, .Stopped in doc.flags)
}

Multidoc_Scan_Demand_Case :: struct {
	blob:   []u8,
	demand: ^tape.Demand,
}

@(private = "file")
bench_multidoc_scan_demand :: proc(c: ^Multidoc_Scan_Demand_Case) -> u64 {
	recs := bstury.records_open(c.blob, .Concatenated, .Bstury)
	defer tape.destroy_records(&recs)
	if recs.err != nil {
		probe_fail("bstury probe: records_open failed: %v", recs.err)
	}
	out_recs: [16]tape.Record = ---
	out_docs: [16]tape.Document = ---
	total_nodes := u64(0)
	total_ans := u64(0)
	for {
		n := bstury.records_scan(&recs, c.demand, out_recs[:], out_docs[:], {}, context.allocator)
		if n == 0 { break }
		for i in 0 ..< n {
			total_nodes += u64(len(out_docs[i].nodes))
			if out_docs[i].partial != nil {
				total_ans += u64(len(out_docs[i].partial.answers))
			}
		}
	}
	if recs.err != nil {
		probe_fail("bstury probe: records_scan demand err: %v", recs.err)
	}
	return total_ans * 1315423911 + total_nodes + 1
}

@(private = "file")
parity_multidoc_scan_demand :: proc(c: ^Multidoc_Scan_Demand_Case) -> string {
	return fmt.tprintf("chk=%016x", bench_multidoc_scan_demand(c))
}

// ---------------------------------------------------------------------------
// Entry Point
// ---------------------------------------------------------------------------

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"

	// 1. Tree workload: logs.json (628k nodes, 8.00 MiB JSON).
	if bench.selected(
		"save_logs", "save_logs_zstd",
		"load_logs_owned", "load_logs_borrow", "load_logs_bor_nocrc", "load_logs_zstd",
		"validate_logs",
		"query_logs_bstury", "query_logs_bstury_zstd", "query_logs_json",
		"scan_tree_pick_borrow", "scan_tree_stop_early",
	) {
		logs_json := read_fixture(fixtures, "logs.json")
		defer delete(logs_json)
		logs_doc, jerr := json.build(logs_json, .Json, {}, context.allocator)
		if jerr != nil {
			probe_fail("bstury probe: json.build logs.json failed: %v", jerr)
		}
		defer tape.destroy(&logs_doc)

		logs_raw := must_save(&logs_doc, {})
		defer delete(logs_raw)
		logs_zst := must_save(&logs_doc, {compression = .Zstd})
		defer delete(logs_zst)

		if bench.selected("save_logs") {
			c := Save_Case{doc = &logs_doc}
			bench.run_with("save_logs", len(logs_raw), &c, bench_save, parity_save)
		}
		if bench.selected("save_logs_zstd") {
			c := Save_Case{doc = &logs_doc, opts = {compression = .Zstd}}
			bench.run_with("save_logs_zstd", len(logs_zst), &c, bench_save, parity_save)
		}
		if bench.selected("load_logs_owned") {
			c := Load_Case{blob = logs_raw}
			bench.run_with("load_logs_owned", len(logs_raw), &c, bench_load, parity_load)
		}
		if bench.selected("load_logs_borrow") {
			c := Load_Case{blob = logs_raw, opts = {borrow = true}}
			bench.run_with("load_logs_borrow", len(logs_raw), &c, bench_load, parity_load)
		}
		if bench.selected("load_logs_bor_nocrc") {
			c := Load_Case{blob = logs_raw, opts = {borrow = true, skip_crc = true}}
			bench.run_with("load_logs_bor_nocrc", len(logs_raw), &c, bench_load, parity_load)
		}
		if bench.selected("load_logs_zstd") {
			c := Load_Case{blob = logs_zst}
			bench.run_with("load_logs_zstd", len(logs_zst), &c, bench_load, parity_load)
		}
		if bench.selected("validate_logs") {
			c := Validate_Case{blob = logs_raw}
			bench.run_with("validate_logs", len(logs_raw), &c, bench_validate, parity_validate)
		}
		if bench.selected("query_logs_bstury", "query_logs_bstury_zstd", "query_logs_json") {
			prog := must_compile(".logs[] | select(.status >= 450) | .id")
			defer jq.destroy_program(prog)
			if bench.selected("query_logs_bstury") {
				c := Query_Case{src = logs_raw, kind = .Bstury_Borrow, prog = prog}
				bench.run_with("query_logs_bstury", len(logs_json), &c, bench_query, parity_query)
			}
			if bench.selected("query_logs_bstury_zstd") {
				c := Query_Case{src = logs_zst, kind = .Bstury_Zstd, prog = prog}
				bench.run_with("query_logs_bstury_zstd", len(logs_json), &c, bench_query, parity_query)
			}
			if bench.selected("query_logs_json") {
				c := Query_Case{src = logs_json, kind = .Json, prog = prog}
				bench.run_with("query_logs_json", len(logs_json), &c, bench_query, parity_query)
			}
		}
		if bench.selected("scan_tree_pick_borrow") {
			paths := [][]tape.Step{{tape.Name("logs"), tape.All{}, tape.Name("status")}}
			dem, derr := tape.demand_of(paths)
			if derr != nil { probe_fail("bstury probe: demand_of failed") }
			defer tape.destroy_demand(&dem)
			c := Scan_Case{blob = logs_raw, demand = &dem}
			bench.run_with("scan_tree_pick_borrow", len(logs_raw), &c, bench_scan, parity_scan)
		}
		if bench.selected("scan_tree_stop_early") {
			paths := [][]tape.Step{{tape.Name("logs"), tape.Index(0), tape.Name("status")}}
			dem, derr := tape.demand_of(paths)
			if derr != nil { probe_fail("bstury probe: demand_of failed") }
			defer tape.destroy_demand(&dem)
			c := Scan_Case{blob = logs_raw, demand = &dem, read = {stop_early = true}, opts = {dups = .First}}
			bench.run_with("scan_tree_stop_early", len(logs_raw), &c, bench_scan, parity_scan)
		}
	}

	// 2. Typed tabular workload: table.csv with --infer (columnar .bstury streams).
	if bench.selected(
		"save_table_infer", "save_table_infer_zstd",
		"load_table_infer_owned", "load_table_infer_borrow", "load_table_infer_bor_nocrc", "load_table_infer_zstd",
		"validate_table_infer",
		"query_table_bstury", "query_table_bstury_zstd", "query_table_csv_infer",
		"scan_table_1col_borrow", "scan_table_1col_zstd", "scan_table_row_borrow",
	) {
		csv_full := read_fixture(fixtures, "table.csv")
		defer delete(csv_full)
		csv_src := slice_rows_prefix(csv_full, TABLE_MAX_BYTES)
		table_doc, derr := dsv.build(csv_src, .Csv, {format = tape.Dsv_Options{infer = true}}, context.allocator)
		if derr != nil {
			probe_fail("bstury probe: dsv.build table.csv (infer) failed: %v", derr)
		}
		defer tape.destroy(&table_doc)

		tab_raw := must_save(&table_doc, {})
		defer delete(tab_raw)
		tab_zst := must_save(&table_doc, {compression = .Zstd})
		defer delete(tab_zst)

		if bench.selected("save_table_infer") {
			c := Save_Case{doc = &table_doc}
			bench.run_with("save_table_infer", len(tab_raw), &c, bench_save, parity_save)
		}
		if bench.selected("save_table_infer_zstd") {
			c := Save_Case{doc = &table_doc, opts = {compression = .Zstd}}
			bench.run_with("save_table_infer_zstd", len(tab_zst), &c, bench_save, parity_save)
		}
		if bench.selected("load_table_infer_owned") {
			c := Load_Case{blob = tab_raw}
			bench.run_with("load_table_infer_owned", len(tab_raw), &c, bench_load, parity_load)
		}
		if bench.selected("load_table_infer_borrow") {
			c := Load_Case{blob = tab_raw, opts = {borrow = true}}
			bench.run_with("load_table_infer_borrow", len(tab_raw), &c, bench_load, parity_load)
		}
		if bench.selected("load_table_infer_bor_nocrc") {
			c := Load_Case{blob = tab_raw, opts = {borrow = true, skip_crc = true}}
			bench.run_with("load_table_infer_bor_nocrc", len(tab_raw), &c, bench_load, parity_load)
		}
		if bench.selected("load_table_infer_zstd") {
			c := Load_Case{blob = tab_zst}
			bench.run_with("load_table_infer_zstd", len(tab_zst), &c, bench_load, parity_load)
		}
		if bench.selected("validate_table_infer") {
			c := Validate_Case{blob = tab_raw}
			bench.run_with("validate_table_infer", len(tab_raw), &c, bench_validate, parity_validate)
		}
		if bench.selected("query_table_bstury", "query_table_bstury_zstd", "query_table_csv_infer") {
			prog := must_compile(".[] | select(.price >= 500) | .id")
			defer jq.destroy_program(prog)
			if bench.selected("query_table_bstury") {
				c := Query_Case{src = tab_raw, kind = .Bstury_Borrow, prog = prog}
				bench.run_with("query_table_bstury", len(csv_src), &c, bench_query, parity_query)
			}
			if bench.selected("query_table_bstury_zstd") {
				c := Query_Case{src = tab_zst, kind = .Bstury_Zstd, prog = prog}
				bench.run_with("query_table_bstury_zstd", len(csv_src), &c, bench_query, parity_query)
			}
			if bench.selected("query_table_csv_infer") {
				c := Query_Case{src = csv_src, kind = .Csv_Infer, prog = prog}
				bench.run_with("query_table_csv_infer", len(csv_src), &c, bench_query, parity_query)
			}
		}
		if bench.selected("scan_table_1col_borrow", "scan_table_1col_zstd") {
			paths := [][]tape.Step{{tape.All{}, tape.Name("price")}}
			dem, derr := tape.demand_of(paths)
			if derr != nil { probe_fail("bstury probe: demand_of failed") }
			defer tape.destroy_demand(&dem)
			if bench.selected("scan_table_1col_borrow") {
				c := Scan_Case{blob = tab_raw, demand = &dem}
				bench.run_with("scan_table_1col_borrow", len(tab_raw), &c, bench_scan, parity_scan)
			}
			if bench.selected("scan_table_1col_zstd") {
				c := Scan_Case{blob = tab_zst, demand = &dem}
				bench.run_with("scan_table_1col_zstd", len(tab_zst), &c, bench_scan, parity_scan)
			}
		}
		if bench.selected("scan_table_row_borrow") {
			paths := [][]tape.Step{{tape.Index(100), tape.Name("price")}}
			dem, derr := tape.demand_of(paths)
			if derr != nil { probe_fail("bstury probe: demand_of failed") }
			defer tape.destroy_demand(&dem)
			c := Scan_Case{blob = tab_raw, demand = &dem}
			bench.run_with("scan_table_row_borrow", len(tab_raw), &c, bench_scan, parity_scan)
		}
	}

	// 3. Plain string tabular workload: table.csv (no infer).
	if bench.selected("save_table_plain", "load_table_plain_borrow") {
		csv_full := read_fixture(fixtures, "table.csv")
		defer delete(csv_full)
		csv_src := slice_rows_prefix(csv_full, TABLE_MAX_BYTES)
		plain_doc, derr := dsv.build(csv_src, .Csv, {}, context.allocator)
		if derr != nil {
			probe_fail("bstury probe: dsv.build table.csv (plain) failed: %v", derr)
		}
		defer tape.destroy(&plain_doc)

		plain_raw := must_save(&plain_doc, {})
		defer delete(plain_raw)

		if bench.selected("save_table_plain") {
			c := Save_Case{doc = &plain_doc}
			bench.run_with("save_table_plain", len(plain_raw), &c, bench_save, parity_save)
		}
		if bench.selected("load_table_plain_borrow") {
			c := Load_Case{blob = plain_raw, opts = {borrow = true}}
			bench.run_with("load_table_plain_borrow", len(plain_raw), &c, bench_load, parity_load)
		}
	}

	// 4. Multi-document container: O(1) random access + `records_scan` streaming.
	if bench.selected("save_multidoc", "load_multidoc_at", "records_scan_multidoc", "records_scan_demand_multidoc") {
		docs := build_multidoc_batch(MULTIDOC_COUNT, MULTIDOC_ROWS)
		defer {
			for &d in docs { tape.destroy(&d) }
			delete(docs)
		}
		multi_blob, serr := bstury.save_documents(docs, {origin_framing = .Lines}, context.allocator)
		if serr.kind != .None {
			probe_fail("bstury probe: setup save_documents failed: %v", serr.kind)
		}
		defer delete(multi_blob)

		if bench.selected("save_multidoc") {
			c := Multidoc_Save_Case{docs = docs}
			bench.run_with("save_multidoc", len(multi_blob), &c, bench_multidoc_save, parity_multidoc_save)
		}
		if bench.selected("load_multidoc_at") {
			c := Multidoc_At_Case{blob = multi_blob, index = MULTIDOC_COUNT / 2}
			bench.run_with("load_multidoc_at", len(multi_blob) / MULTIDOC_COUNT, &c, bench_multidoc_at, parity_multidoc_at)
		}
		if bench.selected("records_scan_multidoc") {
			c := Multidoc_Scan_Case{blob = multi_blob}
			bench.run_with("records_scan_multidoc", len(multi_blob), &c, bench_multidoc_scan, parity_multidoc_scan)
		}
		if bench.selected("records_scan_demand_multidoc") {
			paths := [][]tape.Step{{tape.Name("events"), tape.All{}, tape.Name("status")}}
			dem, derr := tape.demand_of(paths)
			if derr != nil { probe_fail("bstury probe: demand_of failed") }
			defer tape.destroy_demand(&dem)
			c := Multidoc_Scan_Demand_Case{blob = multi_blob, demand = &dem}
			bench.run_with("records_scan_demand_multidoc", len(multi_blob), &c, bench_multidoc_scan_demand, parity_multidoc_scan_demand)
		}
	}
}
