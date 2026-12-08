package sheet_probe

import "core:bytes"
import "core:fmt"
import "core:os"
import bench "bench:harness"
import "stury:formats/dsv"
import "stury:lib/core/tape"
import "stury:formats/sheet"

// Benchmark probe for `stury:sheet`: XLSX and ODS `validate`, `build`, demand `scan`, and `write`.
// Spreadsheet fixtures are generated in setup via `sheet.write_to` from an inferred prefix of
// `bench/fixtures/table.csv` so no binary fixtures need to be committed to git.

TABLE_MAX_BYTES :: 128 << 10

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
		probe_fail("sheet probe: cannot read %s: %v", path, err)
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
encode_sheet :: proc(doc: ^tape.Document, spec: sheet.Spec) -> []u8 {
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 128 << 10, context.allocator)
	_, err := sheet.write_to(bytes.buffer_to_stream(&buf), doc, spec, {}, context.allocator)
	if err != nil {
		bytes.buffer_destroy(&buf)
		probe_fail("sheet probe: setup write_to (%v) failed: %v", spec, err)
	}
	return buf.buf[:]
}

// ---------------------------------------------------------------------------
// Validate
// ---------------------------------------------------------------------------

Validate_Case :: struct {
	src:  []u8,
	spec: sheet.Spec,
}

@(private = "file")
bench_validate :: proc(c: ^Validate_Case) -> u64 {
	if err := sheet.validate(c.src, c.spec, {}, context.allocator); err != nil {
		probe_fail("sheet probe: validate (%v) failed: %v", c.spec, err)
	}
	return u64(len(c.src)) * 31 + 1
}

@(private = "file")
parity_validate :: proc(c: ^Validate_Case) -> string {
	err := sheet.validate(c.src, c.spec, {}, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

// ---------------------------------------------------------------------------
// Build
// ---------------------------------------------------------------------------

Build_Case :: struct {
	src:  []u8,
	spec: sheet.Spec,
}

@(private = "file")
bench_build :: proc(c: ^Build_Case) -> u64 {
	doc, err := sheet.build(c.src, c.spec, {}, context.allocator)
	if err != nil {
		probe_fail("sheet probe: build (%v) failed: %v", c.spec, err)
	}
	defer sheet.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + doc.root_close * 17 + u64(len(doc.src)) + 1
}

@(private = "file")
parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := sheet.build(c.src, c.spec, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer sheet.destroy(&doc)
	return fmt.tprintf("nodes=%d root_close=%d", len(doc.nodes), doc.root_close)
}

// ---------------------------------------------------------------------------
// Scan
// ---------------------------------------------------------------------------

Scan_Case :: struct {
	src:    []u8,
	spec:   sheet.Spec,
	demand: tape.Demand,
}

@(private = "file")
bench_scan :: proc(c: ^Scan_Case) -> u64 {
	doc, err := sheet.scan(c.src, &c.demand, c.spec, {}, {}, context.allocator)
	if err != nil {
		probe_fail("sheet probe: scan (%v) failed: %v", c.spec, err)
	}
	defer sheet.destroy(&doc)
	rd := sheet.Reader{doc = &doc}
	ans_total: u64
	for pi in 0 ..< len(c.demand.paths) {
		cnt := int(doc.partial.starts[pi + 1] - doc.partial.starts[pi])
		ans_total += u64(cnt)
		if cnt > 0 {
			n0, p0, _ := sheet.answer(rd, pi, 0)
			if p0 == .Found {
				ans_total += u64(n0) * 7
			}
		}
	}
	return u64(len(doc.nodes)) * 31 + ans_total * 17 + 1
}

@(private = "file")
parity_scan :: proc(c: ^Scan_Case) -> string {
	doc, err := sheet.scan(c.src, &c.demand, c.spec, {}, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer sheet.destroy(&doc)
	found := 0
	rd := sheet.Reader{doc = &doc}
	for pi in 0 ..< len(c.demand.paths) {
		cnt := int(doc.partial.starts[pi + 1] - doc.partial.starts[pi])
		for k in 0 ..< cnt {
			_, p, _ := sheet.answer(rd, pi, k)
			if p == .Found {
				found += 1
			}
		}
	}
	return fmt.tprintf("nodes=%d found=%d", len(doc.nodes), found)
}

// ---------------------------------------------------------------------------
// Write
// ---------------------------------------------------------------------------

Write_Case :: struct {
	doc:  ^tape.Document,
	spec: sheet.Spec,
}

@(private = "file")
bench_write :: proc(c: ^Write_Case) -> u64 {
	out, _, err := sheet.write(c.doc, c.spec, {}, context.allocator)
	if err != nil || len(out) == 0 {
		probe_fail("sheet probe: write (%v) failed: err=%v len=%d", c.spec, err, len(out))
	}
	defer delete(out)
	return bytes_checksum(out)
}

@(private = "file")
parity_write :: proc(c: ^Write_Case) -> string {
	out, _, err := sheet.write(c.doc, c.spec, {}, context.allocator)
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
		"validate_xlsx", "build_xlsx", "scan_xlsx", "write_xlsx",
		"validate_ods", "build_ods", "scan_ods", "write_ods",
	) {
		return
	}

	csv_full := read_fixture(fixtures, "table.csv")
	csv_slice := slice_rows_prefix(csv_full, TABLE_MAX_BYTES)
	table_doc, berr := dsv.build(csv_slice, .Csv, {format = dsv.Dsv_Options{infer = true}}, context.allocator)
	if berr != nil {
		probe_fail("sheet probe: dsv.build table.csv failed: %v", berr)
	}
	defer {
		dsv.destroy(&table_doc)
		delete(csv_full)
	}

	p_id := [2]tape.Step{tape.All{}, tape.Name("id")}
	p_price := [2]tape.Step{tape.All{}, tape.Name("price")}
	dem, derr := sheet.demand_of([][]tape.Step{p_id[:], p_price[:]}, allocator = context.allocator)
	if derr != nil {
		probe_fail("sheet probe: demand_of failed: %v", derr)
	}
	defer sheet.destroy(&dem)

	if bench.selected("validate_xlsx", "build_xlsx", "scan_xlsx", "write_xlsx") {
		xlsx_bytes := encode_sheet(&table_doc, .Xlsx)
		defer delete(xlsx_bytes)
		if bench.selected("validate_xlsx") {
			c := Validate_Case{src = xlsx_bytes, spec = .Xlsx}
			bench.run_with("validate_xlsx", len(xlsx_bytes), &c, bench_validate, parity_validate)
		}
		if bench.selected("build_xlsx") {
			c := Build_Case{src = xlsx_bytes, spec = .Xlsx}
			bench.run_with("build_xlsx", len(xlsx_bytes), &c, bench_build, parity_build)
		}
		if bench.selected("scan_xlsx") {
			c := Scan_Case{src = xlsx_bytes, spec = .Xlsx, demand = dem}
			bench.run_with("scan_xlsx", len(xlsx_bytes), &c, bench_scan, parity_scan)
		}
		if bench.selected("write_xlsx") {
			c := Write_Case{doc = &table_doc, spec = .Xlsx}
			bench.run_with("write_xlsx", len(xlsx_bytes), &c, bench_write, parity_write)
		}
	}

	if bench.selected("validate_ods", "build_ods", "scan_ods", "write_ods") {
		ods_bytes := encode_sheet(&table_doc, .Ods)
		defer delete(ods_bytes)
		if bench.selected("validate_ods") {
			c := Validate_Case{src = ods_bytes, spec = .Ods}
			bench.run_with("validate_ods", len(ods_bytes), &c, bench_validate, parity_validate)
		}
		if bench.selected("build_ods") {
			c := Build_Case{src = ods_bytes, spec = .Ods}
			bench.run_with("build_ods", len(ods_bytes), &c, bench_build, parity_build)
		}
		if bench.selected("scan_ods") {
			c := Scan_Case{src = ods_bytes, spec = .Ods, demand = dem}
			bench.run_with("scan_ods", len(ods_bytes), &c, bench_scan, parity_scan)
		}
		if bench.selected("write_ods") {
			c := Write_Case{doc = &table_doc, spec = .Ods}
			bench.run_with("write_ods", len(ods_bytes), &c, bench_write, parity_write)
		}
	}
}
