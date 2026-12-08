package dsv_probe

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import bench "bench:harness"
import "stury:formats/dsv"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

// Root DSV benchmark probe covering validate (seq+par), DOM build (seq+par+infer), read/key,
// find/scan/query, typed unmarshal (seq+par), marshal, document write (verbatim+translate+text+wide),
// token writer, records (seq+par), byte-preserving edit (cell + row insert/delete), and streaming schema check
// across `table.csv`, `table.tsv`, `text.csv`, and `wide.csv`.
//
// Each group and fixture is guarded by `bench.selected(...)` so `--only` loads only the fixtures its cases need,
// and frees each group's memory before moving to the next.

PAR_THREADS :: 6
ARENA_BLOCK :: 1 << 20
RECORD_BATCH :: 256
EDIT_STEPS :: 16
// Keep streaming/marshal output <= 4 MiB so repeated dynamic-buffer growth stays below macOS libmalloc's 8 MiB large-realloc RSS retention cliff.
MARSHAL_TABLE_ROWS :: 49152
MARSHAL_TEXT_ROWS :: 36864
TOKEN_WRITER_MAX_BYTES :: 3 << 20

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
		probe_fail("dsv probe: cannot read %s: %v", path, err)
	}
	return data
}

@(private = "file")
bytes_checksum :: proc "contextless" (b: []u8) -> u64 {
	if len(b) == 0 {
		return 1
	}
	return u64(len(b)) * 31 + u64(b[0]) * 17 + u64(b[len(b) / 2]) * 7 + u64(b[len(b) - 1]) + 1
}

// ---------------------------------------------------------------------------
// Group 1: Validate (seq + par)
// ---------------------------------------------------------------------------

Validate_Case :: struct {
	src:  []u8,
	spec: dsv.Spec,
	opts: dsv.Options,
}

bench_validate :: proc(c: ^Validate_Case) -> u64 {
	err := dsv.validate(c.src, c.spec, c.opts, context.allocator)
	if err != nil {
		probe_fail("dsv probe: validate failed: %v", err)
	}
	return u64(len(c.src)) * 31 + u64(c.spec) + 1
}

parity_validate :: proc(c: ^Validate_Case) -> string {
	err := dsv.validate(c.src, c.spec, c.opts, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

run_validate_one :: proc(name, fixtures, rel: string, spec: dsv.Spec, runner: ^tape.Runner = nil) {
	if !bench.selected(name) {
		return
	}
	src := read_fixture(fixtures, rel)
	defer delete(src)
	c := Validate_Case{src = src, spec = spec, opts = {runner = runner}}
	bench.run_with(name, len(src), &c, bench_validate, parity_validate)
}

run_validate_group :: proc(fixtures: string, runner: ^tape.Runner) {
	if !bench.selected(
		"validate_table_csv", "validate_table_csv_par",
		"validate_table_tsv", "validate_text_csv", "validate_wide_csv",
	) {
		return
	}
	if bench.selected("validate_table_csv", "validate_table_csv_par") {
		src := read_fixture(fixtures, "table.csv")
		defer delete(src)
		c_seq := Validate_Case{src = src, spec = .Csv}
		bench.run_with("validate_table_csv", len(src), &c_seq, bench_validate, parity_validate)
		c_par := Validate_Case{src = src, spec = .Csv, opts = {runner = runner}}
		bench.run_with("validate_table_csv_par", len(src), &c_par, bench_validate, parity_validate)
	}
	run_validate_one("validate_table_tsv", fixtures, "table.tsv", .Tsv)
	run_validate_one("validate_text_csv", fixtures, "text.csv", .Csv)
	run_validate_one("validate_wide_csv", fixtures, "wide.csv", .Csv)
}

// ---------------------------------------------------------------------------
// Group 2: DOM Build & Read / Key
// ---------------------------------------------------------------------------

Build_Case :: struct {
	src:  []u8,
	spec: dsv.Spec,
	opts: dsv.Options,
}

bench_build :: proc(c: ^Build_Case) -> u64 {
	doc, err := dsv.build(c.src, c.spec, c.opts, context.allocator)
	if err != nil {
		probe_fail("dsv probe: build failed: %v", err)
	}
	defer dsv.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + u64(len(doc.facts)) * 17 + doc.root_close + 1
}

parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := dsv.build(c.src, c.spec, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer dsv.destroy(&doc)
	return fmt.tprintf("nodes=%d facts=%d root_close=%d", len(doc.nodes), len(doc.facts), doc.root_close)
}

Doc_Read_Case :: struct {
	doc:     tape.Document,
	src_len: int,
}

bench_read_table :: proc(c: ^Doc_Read_Case) -> u64 {
	rd := dsv.Reader{doc = &c.doc}
	arr_it, p, err := dsv.children(rd, dsv.ROOT, context.allocator)
	if err != nil || p != .Found {
		probe_fail("dsv probe: read_table children failed: p=%v err=%v", p, err)
	}
	defer tape.destroy_children(&arr_it)

	buf: [256]u8
	rows: u64
	num_sum: u64
	text_len: u64
	for {
		_, row, rp := dsv.next_child(rd, &arr_it)
		if rp != .Found {
			break
		}
		rows += 1
		obj_it, op, oerr := dsv.children(rd, row, context.allocator)
		if oerr != nil || op != .Found {
			probe_fail("dsv probe: read_table row children failed: p=%v err=%v", op, oerr)
		}
		for {
			_, v, vp := dsv.next_child(rd, &obj_it)
			if vp != .Found {
				break
			}
			node := c.doc.nodes[v]
			if node.kind == .Number {
				if num, nok := dsv.node_number(&c.doc, v); nok {
					if num.kind == .Int {
						num_sum += num.bits
					} else if num.kind == .Float {
						num_sum += u64(i64(transmute(f64)num.bits))
					}
				}
			} else if node.kind == .String || node.kind == .Plain {
				if vs, vok := dsv.node_text(&c.doc, v, buf[:]); vok {
					text_len += u64(len(vs))
				}
			}
		}
		tape.destroy_children(&obj_it)
	}
	return rows * 31 + num_sum * 17 + text_len + 1
}

parity_read_table :: proc(c: ^Doc_Read_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_read_table(c))
}

bench_key_table :: proc(c: ^Doc_Read_Case) -> u64 {
	rd := dsv.Reader{doc = &c.doc}
	arr_it, p, err := dsv.children(rd, dsv.ROOT, context.allocator)
	if err != nil || p != .Found {
		probe_fail("dsv probe: key_table children failed: p=%v err=%v", p, err)
	}
	defer tape.destroy_children(&arr_it)

	buf: [128]u8
	rows: u64
	qty_sum: u64
	code_len: u64
	for {
		_, row, rp := dsv.next_child(rd, &arr_it)
		if rp != .Found {
			break
		}
		rows += 1
		if qn, qp := dsv.member(rd, row, "qty"); qp == .Found {
			if num, ok := dsv.node_number(&c.doc, qn); ok {
				qty_sum += num.bits
			}
		}
		if pn, pp := dsv.member(rd, row, "price"); pp == .Found {
			if num, ok := dsv.node_number(&c.doc, pn); ok {
				qty_sum += u64(i64(transmute(f64)num.bits))
			}
		}
		if cn, cp := dsv.member(rd, row, "code"); cp == .Found {
			if s, ok := dsv.node_text(&c.doc, cn, buf[:]); ok {
				code_len += u64(len(s))
			}
		}
	}
	return rows * 31 + qty_sum * 17 + code_len + 1
}

parity_key_table :: proc(c: ^Doc_Read_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_key_table(c))
}

bench_key_wide :: proc(c: ^Doc_Read_Case) -> u64 {
	rd := dsv.Reader{doc = &c.doc}
	arr_it, p, err := dsv.children(rd, dsv.ROOT, context.allocator)
	if err != nil || p != .Found {
		probe_fail("dsv probe: key_wide children failed: p=%v err=%v", p, err)
	}
	defer tape.destroy_children(&arr_it)

	buf: [64]u8
	rows: u64
	sum: u64
	cols := [4]string{"c000", "c064", "c128", "c199"}
	for {
		_, row, rp := dsv.next_child(rd, &arr_it)
		if rp != .Found {
			break
		}
		rows += 1
		for col in cols {
			if cn, cp := dsv.member(rd, row, col); cp == .Found {
				if s, ok := dsv.node_text(&c.doc, cn, buf[:]); ok {
					sum += u64(len(s))
				}
			}
		}
	}
	return rows * 31 + sum * 17 + 1
}

parity_key_wide :: proc(c: ^Doc_Read_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_key_wide(c))
}

run_build_one :: proc(name, fixtures, rel: string, spec: dsv.Spec, opts := dsv.Options{}) {
	if !bench.selected(name) {
		return
	}
	src := read_fixture(fixtures, rel)
	defer delete(src)
	c := Build_Case{src = src, spec = spec, opts = opts}
	bench.run_with(name, len(src), &c, bench_build, parity_build)
}

run_build_group :: proc(fixtures: string, runner: ^tape.Runner) {
	if !bench.selected(
		"build_table_csv", "build_table_csv_par", "build_table_csv_infer",
		"build_table_tsv", "build_text_csv", "build_wide_csv",
		"read_table_csv", "key_table_csv", "key_wide_csv",
	) {
		return
	}
	if bench.selected("build_table_csv", "build_table_csv_par", "build_table_csv_infer", "read_table_csv", "key_table_csv") {
		src := read_fixture(fixtures, "table.csv")
		defer delete(src)
		c_seq := Build_Case{src = src, spec = .Csv}
		bench.run_with("build_table_csv", len(src), &c_seq, bench_build, parity_build)
		c_par := Build_Case{src = src, spec = .Csv, opts = {runner = runner}}
		bench.run_with("build_table_csv_par", len(src), &c_par, bench_build, parity_build)
		c_inf := Build_Case{src = src, spec = .Csv, opts = {format = dsv.Dsv_Options{infer = true}}}
		bench.run_with("build_table_csv_infer", len(src), &c_inf, bench_build, parity_build)

		if bench.selected("read_table_csv", "key_table_csv") {
			doc, err := dsv.build(src, .Csv, {format = dsv.Dsv_Options{infer = true}}, context.allocator)
			if err != nil {
				probe_fail("dsv probe: build table.csv for read/key failed: %v", err)
			}
			defer dsv.destroy(&doc)
			rc := Doc_Read_Case{doc = doc, src_len = len(src)}
			bench.run_with("read_table_csv", len(src), &rc, bench_read_table, parity_read_table)
			bench.run_with("key_table_csv", len(src), &rc, bench_key_table, parity_key_table)
		}
	}
	run_build_one("build_table_tsv", fixtures, "table.tsv", .Tsv)
	run_build_one("build_text_csv", fixtures, "text.csv", .Csv)
	if bench.selected("build_wide_csv", "key_wide_csv") {
		src := read_fixture(fixtures, "wide.csv")
		defer delete(src)
		c_w := Build_Case{src = src, spec = .Csv}
		bench.run_with("build_wide_csv", len(src), &c_w, bench_build, parity_build)
		if bench.selected("key_wide_csv") {
			doc, err := dsv.build(src, .Csv, {}, context.allocator)
			if err != nil {
				probe_fail("dsv probe: build wide.csv for key failed: %v", err)
			}
			defer dsv.destroy(&doc)
			rc := Doc_Read_Case{doc = doc, src_len = len(src)}
			bench.run_with("key_wide_csv", len(src), &rc, bench_key_wide, parity_key_wide)
		}
	}
}

// ---------------------------------------------------------------------------
// Group 3: Find / Scan / Query
// ---------------------------------------------------------------------------

Find_Case :: struct {
	src:      []u8,
	spec:     dsv.Spec,
	path:     []tape.Step,
	read:     tape.Read_Options,
	opts:     dsv.Options,
	expected: tape.Presence,
}

bench_find :: proc(c: ^Find_Case) -> u64 {
	ans, err := dsv.find(c.src, c.path, c.spec, c.read, c.opts, context.allocator)
	if err != nil || ans.outcome != c.expected {
		probe_fail("dsv probe: find failed: err=%v outcome=%v want=%v", err, ans.outcome, c.expected)
	}
	return ans.lo * 31 + ans.hi * 17 + u64(ans.outcome) * 7 + u64(ans.kind) + 1
}

parity_find :: proc(c: ^Find_Case) -> string {
	ans, err := dsv.find(c.src, c.path, c.spec, c.read, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	val := string(c.src[ans.lo:ans.hi]) if ans.outcome == .Found else ""
	return fmt.tprintf("outcome=%v kind=%v val=%s", ans.outcome, ans.kind, val)
}

Scan_Case :: struct {
	src:    []u8,
	spec:   dsv.Spec,
	demand: tape.Demand,
}

bench_scan :: proc(c: ^Scan_Case) -> u64 {
	doc, err := dsv.scan(c.src, &c.demand, c.spec, {}, {}, context.allocator)
	if err != nil {
		probe_fail("dsv probe: scan failed: %v", err)
	}
	defer dsv.destroy(&doc)
	rd := dsv.Reader{doc = &doc}
	ans_total: u64
	for pi in 0 ..< len(c.demand.paths) {
		cnt := int(doc.partial.starts[pi + 1] - doc.partial.starts[pi])
		ans_total += u64(cnt)
		if cnt > 0 {
			n0, p0, _ := dsv.answer(rd, pi, 0)
			if p0 == .Found {
				ans_total += doc.nodes[n0].lo & 0xFF
			}
		}
	}
	return u64(len(doc.nodes)) * 31 + ans_total * 17 + 1
}

parity_scan :: proc(c: ^Scan_Case) -> string {
	doc, err := dsv.scan(c.src, &c.demand, c.spec, {}, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer dsv.destroy(&doc)
	rd := dsv.Reader{doc = &doc}
	found := 0
	for pi in 0 ..< len(c.demand.paths) {
		cnt := int(doc.partial.starts[pi + 1] - doc.partial.starts[pi])
		for k in 0 ..< cnt {
			_, p, _ := dsv.answer(rd, pi, k)
			if p == .Found {
				found += 1
			}
		}
	}
	return fmt.tprintf("nodes=%d found=%d", len(doc.nodes), found)
}

Query_Case :: struct {
	doc:    tape.Document,
	demand: tape.Demand,
}

bench_query :: proc(c: ^Query_Case) -> u64 {
	res, err := dsv.query({&c.doc, nil}, &c.demand, {}, context.allocator)
	if err != nil {
		probe_fail("dsv probe: query failed: %v", err)
	}
	defer dsv.destroy(&res)
	rd := dsv.Reader{doc = &res}
	ans_total: u64
	for pi in 0 ..< len(c.demand.paths) {
		cnt := int(res.partial.starts[pi + 1] - res.partial.starts[pi])
		ans_total += u64(cnt)
		if cnt > 0 {
			n0, p0, _ := dsv.answer(rd, pi, 0)
			nl, pl, _ := dsv.answer(rd, pi, cnt - 1)
			ans_total += u64(n0) + u64(p0) + u64(nl) + u64(pl)
		}
	}
	return ans_total * 17 + 1
}

parity_query :: proc(c: ^Query_Case) -> string {
	res, err := dsv.query({&c.doc, nil}, &c.demand, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer dsv.destroy(&res)
	rd := dsv.Reader{doc = &res}
	found := 0
	for pi in 0 ..< len(c.demand.paths) {
		cnt := int(res.partial.starts[pi + 1] - res.partial.starts[pi])
		for k in 0 ..< cnt {
			_, p, _ := dsv.answer(rd, pi, k)
			if p == .Found {
				found += 1
			}
		}
	}
	return fmt.tprintf("found=%d", found)
}

run_find_scan_group :: proc(fixtures: string) {
	if !bench.selected(
		"find_table_early", "find_table_late", "find_wide_late",
		"scan_table_col", "scan_table_three", "scan_wide_five",
		"query_table_col", "query_table_three",
	) {
		return
	}

	if bench.selected("find_table_early", "find_table_late", "scan_table_col", "scan_table_three", "query_table_col", "query_table_three") {
		src := read_fixture(fixtures, "table.csv")
		defer delete(src)

		p_early := [2]tape.Step{tape.Index(5), tape.Name("code")}
		p_late := [2]tape.Step{tape.Index(200000), tape.Name("code")}
		c_early := Find_Case{src = src, spec = .Csv, path = p_early[:], read = {stop_early = true}, expected = .Found}
		c_late := Find_Case{src = src, spec = .Csv, path = p_late[:], read = {stop_early = true}, expected = .Found}
		bench.run_with("find_table_early", len(src), &c_early, bench_find, parity_find)
		bench.run_with("find_table_late", len(src), &c_late, bench_find, parity_find)

		p_id := [2]tape.Step{tape.All{}, tape.Name("id")}
		p_price := [2]tape.Step{tape.All{}, tape.Name("price")}
		p_code := [2]tape.Step{tape.All{}, tape.Name("code")}

		if bench.selected("scan_table_col") {
			dem, derr := dsv.demand_of([][]tape.Step{p_code[:]}, allocator = context.allocator)
			if derr != nil {
				probe_fail("dsv probe: demand_of scan_table_col failed: %v", derr)
			}
			defer dsv.destroy(&dem)
			c := Scan_Case{src = src, spec = .Csv, demand = dem}
			bench.run_with("scan_table_col", len(src), &c, bench_scan, parity_scan)
		}
		if bench.selected("scan_table_three") {
			dem, derr := dsv.demand_of([][]tape.Step{p_id[:], p_price[:], p_code[:]}, allocator = context.allocator)
			if derr != nil {
				probe_fail("dsv probe: demand_of scan_table_three failed: %v", derr)
			}
			defer dsv.destroy(&dem)
			c := Scan_Case{src = src, spec = .Csv, demand = dem}
			bench.run_with("scan_table_three", len(src), &c, bench_scan, parity_scan)
		}
		if bench.selected("query_table_col", "query_table_three") {
			doc, berr := dsv.build(src, .Csv, {}, context.allocator)
			if berr != nil {
				probe_fail("dsv probe: build table.csv for query failed: %v", berr)
			}
			defer dsv.destroy(&doc)

			if bench.selected("query_table_col") {
				dem, derr := dsv.demand_of([][]tape.Step{p_code[:]}, allocator = context.allocator)
				if derr != nil {
					probe_fail("dsv probe: demand_of query_table_col failed: %v", derr)
				}
				defer dsv.destroy(&dem)
				c := Query_Case{doc = doc, demand = dem}
				bench.run_with("query_table_col", len(src), &c, bench_query, parity_query)
			}
			if bench.selected("query_table_three") {
				dem, derr := dsv.demand_of([][]tape.Step{p_id[:], p_price[:], p_code[:]}, allocator = context.allocator)
				if derr != nil {
					probe_fail("dsv probe: demand_of query_table_three failed: %v", derr)
				}
				defer dsv.destroy(&dem)
				c := Query_Case{doc = doc, demand = dem}
				bench.run_with("query_table_three", len(src), &c, bench_query, parity_query)
			}
		}
	}

	if bench.selected("find_wide_late", "scan_wide_five") {
		src := read_fixture(fixtures, "wide.csv")
		defer delete(src)

		p_late := [2]tape.Step{tape.Index(6000), tape.Name("c199")}
		c_late := Find_Case{src = src, spec = .Csv, path = p_late[:], read = {stop_early = true}, expected = .Found}
		bench.run_with("find_wide_late", len(src), &c_late, bench_find, parity_find)

		if bench.selected("scan_wide_five") {
			p0 := [2]tape.Step{tape.All{}, tape.Name("c000")}
			p1 := [2]tape.Step{tape.All{}, tape.Name("c050")}
			p2 := [2]tape.Step{tape.All{}, tape.Name("c100")}
			p3 := [2]tape.Step{tape.All{}, tape.Name("c150")}
			p4 := [2]tape.Step{tape.All{}, tape.Name("c199")}
			dem, derr := dsv.demand_of([][]tape.Step{p0[:], p1[:], p2[:], p3[:], p4[:]}, allocator = context.allocator)
			if derr != nil {
				probe_fail("dsv probe: demand_of scan_wide_five failed: %v", derr)
			}
			defer dsv.destroy(&dem)
			c := Scan_Case{src = src, spec = .Csv, demand = dem}
			bench.run_with("scan_wide_five", len(src), &c, bench_scan, parity_scan)
		}
	}
}

// ---------------------------------------------------------------------------
// Group 4: Typed Unmarshal (seq + par) & Marshal
// ---------------------------------------------------------------------------

Table_Row :: struct {
	id:    i64    `csv:"id"`,
	ts:    i64    `csv:"ts"`,
	lat:   f64    `csv:"lat"`,
	lon:   f64    `csv:"lon"`,
	qty:   i32    `csv:"qty"`,
	price: f64    `csv:"price"`,
	score: f64    `csv:"score"`,
	ok:    bool   `csv:"ok"`,
	code:  string `csv:"code"`,
}

Text_Row :: struct {
	id:    i64    `csv:"id"`,
	name:  string `csv:"name"`,
	city:  string `csv:"city"`,
	quote: string `csv:"quote"`,
	note:  string `csv:"note"`,
}

Unmarshal_Case :: struct($T: typeid) {
	src:    []u8,
	spec:   dsv.Spec,
	plan:   ^dsv.Plan,
	borrow: bool,
	opts:   dsv.Options,
	arena:  ^mem.Dynamic_Arena,
	alloc:  runtime.Allocator,
}

unmarshal_tally :: proc(rows: []$T) -> (count, sum: u64) {
	count = u64(len(rows))
	when T == Table_Row {
		for r in rows {
			sum += u64(r.id) + u64(r.qty) + u64(len(r.code)) + u64(r.ok)
		}
	} else when T == Text_Row {
		for r in rows {
			sum += u64(r.id) + u64(len(r.name)) + u64(len(r.quote)) + u64(len(r.note))
		}
	}
	return
}

bench_unmarshal :: proc(c: ^Unmarshal_Case($T)) -> u64 {
	mem.dynamic_arena_reset(c.arena)
	rows: []T
	err := dsv.unmarshal(c.src, &rows, c.spec, {plan = c.plan, borrow_strings = c.borrow}, c.opts, c.alloc)
	if err != nil {
		probe_fail("dsv probe: unmarshal failed: %v", err)
	}
	count, sum := unmarshal_tally(rows)
	mem.dynamic_arena_reset(c.arena)
	free_all(context.temp_allocator)
	return count * 31 + sum * 17 + 1
}

parity_unmarshal :: proc(c: ^Unmarshal_Case($T)) -> string {
	mem.dynamic_arena_reset(c.arena)
	rows: []T
	err := dsv.unmarshal(c.src, &rows, c.spec, {plan = c.plan, borrow_strings = c.borrow}, c.opts, c.alloc)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	count, sum := unmarshal_tally(rows)
	mem.dynamic_arena_reset(c.arena)
	free_all(context.temp_allocator)
	return fmt.tprintf("count=%d sum=%d", count, sum)
}

Marshal_Case :: struct($T: typeid) {
	rows: ^[]T,
	spec: dsv.Spec,
	plan: ^dsv.Plan,
	opts: dsv.Write_Options,
}

bench_marshal :: proc(c: ^Marshal_Case($T)) -> u64 {
	text, err := dsv.marshal(c.rows, c.spec, c.opts, c.plan, context.allocator)
	if err != nil || len(text) == 0 {
		probe_fail("dsv probe: marshal failed: err=%v len=%d", err, len(text))
	}
	defer delete(text)
	return bytes_checksum(text)
}

parity_marshal :: proc(c: ^Marshal_Case($T)) -> string {
	text, err := dsv.marshal(c.rows, c.spec, c.opts, c.plan, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(text)
	return fmt.tprintf("bytes=%d chk=%016x", len(text), bytes_checksum(text))
}

run_typed_group :: proc(fixtures: string, runner: ^tape.Runner) {
	if !bench.selected(
		"unmarshal_table_borrow", "unmarshal_table_copy", "unmarshal_table_par",
		"unmarshal_table_tsv", "unmarshal_text_borrow",
		"marshal_table_csv", "marshal_table_tsv", "marshal_text_csv",
	) {
		return
	}

	if bench.selected(
		"unmarshal_table_borrow", "unmarshal_table_copy", "unmarshal_table_par",
		"marshal_table_csv", "marshal_table_tsv",
	) {
		src := read_fixture(fixtures, "table.csv")
		defer delete(src)
		plan, perr := dsv.plan_make([]Table_Row)
		if perr != nil {
			probe_fail("dsv probe: plan_make []Table_Row failed: %v", perr)
		}
		defer dsv.plan_destroy(&plan)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		alloc := mem.dynamic_arena_allocator(&arena)

		if bench.selected("unmarshal_table_borrow", "unmarshal_table_copy", "unmarshal_table_par") {
			c_b := Unmarshal_Case(Table_Row){src = src, spec = .Csv, plan = &plan, borrow = true, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_table_borrow", len(src), &c_b, bench_unmarshal, parity_unmarshal)
			c_c := Unmarshal_Case(Table_Row){src = src, spec = .Csv, plan = &plan, borrow = false, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_table_copy", len(src), &c_c, bench_unmarshal, parity_unmarshal)
			c_p := Unmarshal_Case(Table_Row){src = src, spec = .Csv, plan = &plan, borrow = true, opts = {runner = runner}, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_table_par", len(src), &c_p, bench_unmarshal, parity_unmarshal)
		}
		if bench.selected("marshal_table_csv", "marshal_table_tsv") {
			mem.dynamic_arena_reset(&arena)
			rows: []Table_Row
			if uerr := dsv.unmarshal(src, &rows, .Csv, {plan = &plan, borrow_strings = true}, {}, alloc); uerr != nil {
				probe_fail("dsv probe: unmarshal table.csv for marshal failed: %v", uerr)
			}
			mrows := rows[:min(len(rows), MARSHAL_TABLE_ROWS)]
			if bench.selected("marshal_table_csv") {
				probe_out, merr := dsv.marshal(&mrows, .Csv, {}, &plan, context.allocator)
				if merr != nil {
					probe_fail("dsv probe: marshal_table_csv setup failed: %v", merr)
				}
				nbytes := len(probe_out)
				delete(probe_out)
				mc := Marshal_Case(Table_Row){rows = &mrows, spec = .Csv, plan = &plan}
				bench.run_with("marshal_table_csv", nbytes, &mc, bench_marshal, parity_marshal)
			}
			if bench.selected("marshal_table_tsv") {
				probe_out, merr := dsv.marshal(&mrows, .Tsv, {}, &plan, context.allocator)
				if merr != nil {
					probe_fail("dsv probe: marshal_table_tsv setup failed: %v", merr)
				}
				nbytes := len(probe_out)
				delete(probe_out)
				mc := Marshal_Case(Table_Row){rows = &mrows, spec = .Tsv, plan = &plan}
				bench.run_with("marshal_table_tsv", nbytes, &mc, bench_marshal, parity_marshal)
			}
		}
	}

	if bench.selected("unmarshal_table_tsv") {
		src := read_fixture(fixtures, "table.tsv")
		defer delete(src)
		plan, perr := dsv.plan_make([]Table_Row)
		if perr != nil {
			probe_fail("dsv probe: plan_make []Table_Row tsv failed: %v", perr)
		}
		defer dsv.plan_destroy(&plan)
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		c := Unmarshal_Case(Table_Row){src = src, spec = .Tsv, plan = &plan, borrow = true, arena = &arena, alloc = mem.dynamic_arena_allocator(&arena)}
		bench.run_with("unmarshal_table_tsv", len(src), &c, bench_unmarshal, parity_unmarshal)
	}

	if bench.selected("unmarshal_text_borrow", "marshal_text_csv") {
		src := read_fixture(fixtures, "text.csv")
		defer delete(src)
		plan, perr := dsv.plan_make([]Text_Row)
		if perr != nil {
			probe_fail("dsv probe: plan_make []Text_Row failed: %v", perr)
		}
		defer dsv.plan_destroy(&plan)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		alloc := mem.dynamic_arena_allocator(&arena)

		if bench.selected("unmarshal_text_borrow") {
			c := Unmarshal_Case(Text_Row){src = src, spec = .Csv, plan = &plan, borrow = true, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_text_borrow", len(src), &c, bench_unmarshal, parity_unmarshal)
		}
		if bench.selected("marshal_text_csv") {
			mem.dynamic_arena_reset(&arena)
			rows: []Text_Row
			if uerr := dsv.unmarshal(src, &rows, .Csv, {plan = &plan, borrow_strings = true}, {}, alloc); uerr != nil {
				probe_fail("dsv probe: unmarshal text.csv for marshal failed: %v", uerr)
			}
			mrows := rows[:min(len(rows), MARSHAL_TEXT_ROWS)]
			probe_out, merr := dsv.marshal(&mrows, .Csv, {}, &plan, context.allocator)
			if merr != nil {
				probe_fail("dsv probe: marshal_text_csv setup failed: %v", merr)
			}
			nbytes := len(probe_out)
			delete(probe_out)
			mc := Marshal_Case(Text_Row){rows = &mrows, spec = .Csv, plan = &plan}
			bench.run_with("marshal_text_csv", nbytes, &mc, bench_marshal, parity_marshal)
		}
	}
}

// ---------------------------------------------------------------------------
// Group 5: Document Write & Token Writer
// ---------------------------------------------------------------------------

Write_Case :: struct {
	doc:  ^tape.Document,
	spec: dsv.Spec,
	opts: dsv.Write_Options,
}

bench_write :: proc(c: ^Write_Case) -> u64 {
	text, _, err := dsv.write(c.doc, c.spec, c.opts, context.allocator)
	if err != nil || len(text) == 0 {
		probe_fail("dsv probe: write failed: err=%v len=%d", err, len(text))
	}
	defer delete(text)
	return bytes_checksum(text)
}

parity_write :: proc(c: ^Write_Case) -> string {
	text, _, err := dsv.write(c.doc, c.spec, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(text)
	return fmt.tprintf("bytes=%d chk=%016x", len(text), bytes_checksum(text))
}

Token_Writer_Case :: struct {
	doc: ^tape.Document,
}

bench_token_writer :: proc(c: ^Token_Writer_Case) -> u64 {
	w: dsv.Writer
	if err := dsv.writer_start(&w, .Csv, {}, {}, context.allocator); err != nil {
		probe_fail("dsv probe: writer_start failed: %v", err)
	}
	if err := dsv.put(&w, c.doc, dsv.ROOT); err != nil {
		dsv.writer_drop(&w)
		probe_fail("dsv probe: token_writer put failed: %v", err)
	}
	text, err := dsv.writer_end(&w)
	if err != nil || len(text) == 0 {
		probe_fail("dsv probe: writer_end failed: err=%v len=%d", err, len(text))
	}
	defer delete(text)
	return bytes_checksum(text)
}

parity_token_writer :: proc(c: ^Token_Writer_Case) -> string {
	w: dsv.Writer
	if err := dsv.writer_start(&w, .Csv, {}, {}, context.allocator); err != nil {
		return fmt.tprintf("err=%v", err)
	}
	if err := dsv.put(&w, c.doc, dsv.ROOT); err != nil {
		dsv.writer_drop(&w)
		return fmt.tprintf("err=%v", err)
	}
	text, err := dsv.writer_end(&w)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(text)
	return fmt.tprintf("bytes=%d chk=%016x", len(text), bytes_checksum(text))
}

run_write_one :: proc(name, fixtures, rel: string, in_spec, out_spec: dsv.Spec) {
	if !bench.selected(name) {
		return
	}
	src := read_fixture(fixtures, rel)
	defer delete(src)
	doc, berr := dsv.build(src, in_spec, {}, context.allocator)
	if berr != nil {
		probe_fail("dsv probe: build %s for write failed: %v", rel, berr)
	}
	defer dsv.destroy(&doc)

	probe_out, _, werr := dsv.write(&doc, out_spec, {}, context.allocator)
	if werr != nil {
		probe_fail("dsv probe: write %s setup failed: %v", name, werr)
	}
	nbytes := len(probe_out)
	delete(probe_out)

	c := Write_Case{doc = &doc, spec = out_spec}
	bench.run_with(name, nbytes, &c, bench_write, parity_write)
}

run_write_group :: proc(fixtures: string) {
	if !bench.selected(
		"write_table_verbatim", "write_table_translate",
		"write_text_csv", "write_wide_csv",
		"token_writer_table_csv",
	) {
		return
	}
	if bench.selected("write_table_verbatim", "write_table_translate", "token_writer_table_csv") {
		src := read_fixture(fixtures, "table.csv")
		defer delete(src)
		if bench.selected("write_table_verbatim", "write_table_translate") {
			doc, berr := dsv.build(src, .Csv, {}, context.allocator)
			if berr != nil {
				probe_fail("dsv probe: build table.csv for write failed: %v", berr)
			}
			defer dsv.destroy(&doc)

			if bench.selected("write_table_verbatim") {
				c := Write_Case{doc = &doc, spec = .Csv}
				bench.run_with("write_table_verbatim", len(src), &c, bench_write, parity_write)
			}
			if bench.selected("write_table_translate") {
				c := Write_Case{doc = &doc, spec = .Tsv}
				bench.run_with("write_table_translate", len(src), &c, bench_write, parity_write)
			}
		}
		if bench.selected("token_writer_table_csv") {
			sub := slice_rows_prefix(src, TOKEN_WRITER_MAX_BYTES)
			sdoc, sberr := dsv.build(sub, .Csv, {}, context.allocator)
			if sberr != nil {
				probe_fail("dsv probe: build table.csv prefix for token_writer failed: %v", sberr)
			}
			defer dsv.destroy(&sdoc)
			c := Token_Writer_Case{doc = &sdoc}
			bench.run_with("token_writer_table_csv", len(sub), &c, bench_token_writer, parity_token_writer)
		}
	}
	run_write_one("write_text_csv", fixtures, "text.csv", .Csv, .Csv)
	run_write_one("write_wide_csv", fixtures, "wide.csv", .Csv, .Csv)
}

// ---------------------------------------------------------------------------
// Group 6: Records (seq + par)
// ---------------------------------------------------------------------------

Records_Val_Case :: struct {
	src:  []u8,
	spec: dsv.Spec,
	opts: dsv.Options,
}

bench_records_validate :: proc(c: ^Records_Val_Case) -> u64 {
	r := dsv.records_open(c.src, .Lines, c.spec, c.opts)
	defer tape.destroy_records(&r)
	bad: [RECORD_BATCH]tape.Record
	bad_total: u64
	for {
		n := dsv.records_validate(&r, bad[:], context.allocator)
		bad_total += u64(n)
		if n < len(bad) {
			break
		}
	}
	if r.err != nil || bad_total != 0 || r.index == 0 {
		probe_fail("dsv probe: records_validate failed: err=%v bad=%d count=%d", r.err, bad_total, r.index)
	}
	return r.index * 31 + bad_total + 1
}

parity_records_validate :: proc(c: ^Records_Val_Case) -> string {
	r := dsv.records_open(c.src, .Lines, c.spec, c.opts)
	defer tape.destroy_records(&r)
	bad: [RECORD_BATCH]tape.Record
	bad_total: u64
	for {
		n := dsv.records_validate(&r, bad[:], context.allocator)
		bad_total += u64(n)
		if n < len(bad) {
			break
		}
	}
	return fmt.tprintf("records=%d bad=%d err=%v", r.index, bad_total, r.err)
}

Records_Find_Case :: struct {
	src:  []u8,
	spec: dsv.Spec,
	path: []tape.Step,
	opts: dsv.Options,
}

bench_records_find :: proc(c: ^Records_Find_Case) -> u64 {
	r := dsv.records_open(c.src, .Lines, c.spec, c.opts)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	ans: [RECORD_BATCH]tape.Span_Answer
	total: u64
	found: u64
	for {
		n := dsv.records_find(&r, c.path, recs[:], ans[:], {}, context.allocator)
		for i in 0 ..< n {
			if recs[i].err != nil {
				probe_fail("dsv probe: records_find record err=%v", recs[i].err)
			}
			total += 1
			if ans[i].outcome == .Found {
				found += 1
			}
		}
		if n < len(recs) {
			break
		}
	}
	if r.err != nil || total == 0 {
		probe_fail("dsv probe: records_find failed: err=%v total=%d", r.err, total)
	}
	return total * 31 + found * 17 + 1
}

parity_records_find :: proc(c: ^Records_Find_Case) -> string {
	r := dsv.records_open(c.src, .Lines, c.spec, c.opts)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	ans: [RECORD_BATCH]tape.Span_Answer
	total: u64
	found: u64
	for {
		n := dsv.records_find(&r, c.path, recs[:], ans[:], {}, context.allocator)
		for i in 0 ..< n {
			total += 1
			if ans[i].outcome == .Found {
				found += 1
			}
		}
		if n < len(recs) {
			break
		}
	}
	return fmt.tprintf("records=%d found=%d err=%v", total, found, r.err)
}

Records_Scan_Case :: struct {
	src:    []u8,
	spec:   dsv.Spec,
	demand: tape.Demand,
	opts:   dsv.Options,
}

bench_records_scan :: proc(c: ^Records_Scan_Case) -> u64 {
	r := dsv.records_open(c.src, .Lines, c.spec, c.opts)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	total_recs: u64
	total_nodes: u64
	for {
		n := dsv.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
		for i in 0 ..< n {
			if recs[i].err != nil {
				probe_fail("dsv probe: records_scan record err=%v", recs[i].err)
			}
			total_recs += 1
			total_nodes += u64(len(docs[i].nodes))
		}
		if n < len(recs) {
			break
		}
	}
	if r.err != nil || total_recs == 0 {
		probe_fail("dsv probe: records_scan failed: err=%v recs=%d", r.err, total_recs)
	}
	return total_recs * 31 + total_nodes * 17 + 1
}

parity_records_scan :: proc(c: ^Records_Scan_Case) -> string {
	r := dsv.records_open(c.src, .Lines, c.spec, c.opts)
	defer tape.destroy_records(&r)
	recs: [RECORD_BATCH]tape.Record
	docs: [RECORD_BATCH]tape.Document
	total_recs: u64
	total_nodes: u64
	for {
		n := dsv.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
		for i in 0 ..< n {
			total_recs += 1
			total_nodes += u64(len(docs[i].nodes))
		}
		if n < len(recs) {
			break
		}
	}
	return fmt.tprintf("records=%d nodes=%d err=%v", total_recs, total_nodes, r.err)
}

run_records_group :: proc(fixtures: string, runner: ^tape.Runner) {
	if !bench.selected(
		"records_validate_table", "records_validate_table_par",
		"records_find_table", "records_find_table_par",
		"records_scan_table", "records_scan_table_par",
		"records_validate_text", "records_validate_text_par",
	) {
		return
	}

	if bench.selected(
		"records_validate_table", "records_validate_table_par",
		"records_find_table", "records_find_table_par",
		"records_scan_table", "records_scan_table_par",
	) {
		src := read_fixture(fixtures, "table.csv")
		defer delete(src)

		cv_seq := Records_Val_Case{src = src, spec = .Csv}
		bench.run_with("records_validate_table", len(src), &cv_seq, bench_records_validate, parity_records_validate)
		cv_par := Records_Val_Case{src = src, spec = .Csv, opts = {runner = runner}}
		bench.run_with("records_validate_table_par", len(src), &cv_par, bench_records_validate, parity_records_validate)

		p_code := [1]tape.Step{tape.Name("code")}
		cf_seq := Records_Find_Case{src = src, spec = .Csv, path = p_code[:]}
		bench.run_with("records_find_table", len(src), &cf_seq, bench_records_find, parity_records_find)
		cf_par := Records_Find_Case{src = src, spec = .Csv, path = p_code[:], opts = {runner = runner}}
		bench.run_with("records_find_table_par", len(src), &cf_par, bench_records_find, parity_records_find)

		if bench.selected("records_scan_table", "records_scan_table_par") {
			p_id := [1]tape.Step{tape.Name("id")}
			p_qty := [1]tape.Step{tape.Name("qty")}
			dem, derr := dsv.demand_of([][]tape.Step{p_id[:], p_qty[:], p_code[:]}, allocator = context.allocator)
			if derr != nil {
				probe_fail("dsv probe: demand_of records_scan_table failed: %v", derr)
			}
			defer dsv.destroy(&dem)
			cs_seq := Records_Scan_Case{src = src, spec = .Csv, demand = dem}
			bench.run_with("records_scan_table", len(src), &cs_seq, bench_records_scan, parity_records_scan)
			cs_par := Records_Scan_Case{src = src, spec = .Csv, demand = dem, opts = {runner = runner}}
			bench.run_with("records_scan_table_par", len(src), &cs_par, bench_records_scan, parity_records_scan)
		}
	}

	if bench.selected("records_validate_text", "records_validate_text_par") {
		src := read_fixture(fixtures, "text.csv")
		defer delete(src)
		c_seq := Records_Val_Case{src = src, spec = .Csv}
		bench.run_with("records_validate_text", len(src), &c_seq, bench_records_validate, parity_records_validate)
		c_par := Records_Val_Case{src = src, spec = .Csv, opts = {runner = runner}}
		bench.run_with("records_validate_text_par", len(src), &c_par, bench_records_validate, parity_records_validate)
	}
}

// ---------------------------------------------------------------------------
// Group 7: Byte-Preserving Edit (cell + row insert/delete)
// ---------------------------------------------------------------------------

Edit_Case :: struct {
	ov:   ^dsv.Overlay,
	spec: dsv.Spec,
}

bench_edit_commit :: proc(c: ^Edit_Case) -> u64 {
	res, err := dsv.commit(c.ov, c.spec, {}, context.allocator)
	if err != nil || len(res.bytes) == 0 {
		probe_fail("dsv probe: edit commit failed: err=%v len=%d", err, len(res.bytes))
	}
	defer edit.destroy_commit_result(&res)
	return bytes_checksum(res.bytes) * 31 + u64(len(res.splices)) + 1
}

parity_edit_commit :: proc(c: ^Edit_Case) -> string {
	res, err := dsv.commit(c.ov, c.spec, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d splices=%d chk=%016x", len(res.bytes), len(res.splices), bytes_checksum(res.bytes))
}

bench_edit_splice :: proc(c: ^Edit_Case) -> u64 {
	doc, res, err := dsv.commit_document(c.ov, c.spec, {}, context.allocator)
	if err != nil || len(doc.nodes) == 0 || len(res.bytes) == 0 {
		probe_fail("dsv probe: edit splice failed: err=%v nodes=%d bytes=%d", err, len(doc.nodes), len(res.bytes))
	}
	defer dsv.destroy(&doc)
	defer edit.destroy_commit_result(&res)
	return u64(len(doc.nodes)) * 31 + bytes_checksum(res.bytes) * 17 + doc.root_close + 1
}

parity_edit_splice :: proc(c: ^Edit_Case) -> string {
	doc, res, err := dsv.commit_document(c.ov, c.spec, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer dsv.destroy(&doc)
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d nodes=%d root_close=%d", len(res.bytes), len(doc.nodes), doc.root_close)
}

run_edit_group :: proc(fixtures: string) {
	if !bench.selected("edit_commit_cell_table", "edit_splice_cell_table", "edit_commit_row_table", "edit_commit_row_wide") {
		return
	}

	if bench.selected("edit_commit_cell_table", "edit_splice_cell_table", "edit_commit_row_table") {
		src := read_fixture(fixtures, "table.csv")
		defer delete(src)
		doc, berr := dsv.build(src, .Csv, {}, context.allocator)
		if berr != nil {
			probe_fail("dsv probe: build table.csv for edit failed: %v", berr)
		}
		defer dsv.destroy(&doc)

		n_rows, lp, lerr := dsv.length(dsv.Reader{doc = &doc}, dsv.ROOT, context.allocator)
		if lerr != nil || lp != .Found || n_rows <= EDIT_STEPS {
			probe_fail("dsv probe: table.csv length failed: p=%v err=%v", lp, lerr)
		}
		stride := max(n_rows / EDIT_STEPS, 1)

		if bench.selected("edit_commit_cell_table", "edit_splice_cell_table") {
			ov: dsv.Overlay
			if ierr := dsv.edit_init(&ov, &doc, context.allocator); ierr != nil {
				probe_fail("dsv probe: edit_init table cell failed: %v", ierr)
			}
			defer dsv.edit_destroy(&ov)
			for i in 0 ..< EDIT_STEPS {
				idx := min(i * stride, n_rows - 1)
				if _, e1 := edit.set_path(&ov, {tape.Index(idx), tape.Name("qty")}, edit.val_int(i64(1000 + i))); e1 != nil {
					probe_fail("dsv probe: edit set qty failed: %v", e1)
				}
				if _, e2 := edit.set_path(&ov, {tape.Index(idx), tape.Name("code")}, edit.val_string("UPD")); e2 != nil {
					probe_fail("dsv probe: edit set code failed: %v", e2)
				}
			}
			c := Edit_Case{ov = &ov, spec = .Csv}
			bench.run_with("edit_commit_cell_table", len(src), &c, bench_edit_commit, parity_edit_commit)
			bench.run_with("edit_splice_cell_table", len(src), &c, bench_edit_splice, parity_edit_splice)
		}

		if bench.selected("edit_commit_row_table") {
			ov: dsv.Overlay
			if ierr := dsv.edit_init(&ov, &doc, context.allocator); ierr != nil {
				probe_fail("dsv probe: edit_init table row failed: %v", ierr)
			}
			defer dsv.edit_destroy(&ov)
			root_h, rerr := edit.ensure_root(&ov)
			if rerr != nil {
				probe_fail("dsv probe: edit root table failed: %v", rerr)
			}
			for i in 0 ..< 8 {
				if e := edit.del_element(&ov, root_h, i * 100); e != nil {
					probe_fail("dsv probe: edit delete row failed: %v", e)
				}
				row_h, ierr := edit.insert_element(&ov, root_h, i * 100 + 1, edit.val_object())
				if ierr != nil {
					probe_fail("dsv probe: edit insert row failed: %v", ierr)
				}
				_, _ = edit.set_member(&ov, row_h, "id", edit.val_int(i64(900000 + i)))
				_, _ = edit.set_member(&ov, row_h, "ts", edit.val_int(1790099999))
				_, _ = edit.set_member(&ov, row_h, "lat", edit.val_float(12.345))
				_, _ = edit.set_member(&ov, row_h, "lon", edit.val_float(-67.89))
				_, _ = edit.set_member(&ov, row_h, "qty", edit.val_int(42))
				_, _ = edit.set_member(&ov, row_h, "price", edit.val_float(99.95))
				_, _ = edit.set_member(&ov, row_h, "score", edit.val_float(500.5))
				_, _ = edit.set_member(&ov, row_h, "ok", edit.val_bool(true))
				_, _ = edit.set_member(&ov, row_h, "code", edit.val_string("NEW,ROW"))
			}
			c := Edit_Case{ov = &ov, spec = .Csv}
			bench.run_with("edit_commit_row_table", len(src), &c, bench_edit_commit, parity_edit_commit)
		}
	}

	if bench.selected("edit_commit_row_wide") {
		src := read_fixture(fixtures, "wide.csv")
		defer delete(src)
		doc, berr := dsv.build(src, .Csv, {}, context.allocator)
		if berr != nil {
			probe_fail("dsv probe: build wide.csv for edit failed: %v", berr)
		}
		defer dsv.destroy(&doc)

		ov: dsv.Overlay
		if ierr := dsv.edit_init(&ov, &doc, context.allocator); ierr != nil {
			probe_fail("dsv probe: edit_init wide failed: %v", ierr)
		}
		defer dsv.edit_destroy(&ov)

		col_names := make([]string, 200)
		defer {
			for cn in col_names {
				delete(cn)
			}
			delete(col_names)
		}
		for j in 0 ..< 200 {
			col_names[j] = fmt.aprintf("c%03d", j)
		}
		root_h, rerr := edit.ensure_root(&ov)
		if rerr != nil {
			probe_fail("dsv probe: edit root wide failed: %v", rerr)
		}
		for i in 0 ..< 16 {
			if e := edit.del_element(&ov, root_h, i * 50); e != nil {
				probe_fail("dsv probe: edit delete wide row failed: %v", e)
			}
			row_h, ierr := edit.insert_element(&ov, root_h, i * 50 + 1, edit.val_object())
			if ierr != nil {
				probe_fail("dsv probe: edit insert wide row failed: %v", ierr)
			}
			for j in 0 ..< 200 {
				if j % 5 == 0 {
					_, _ = edit.set_member(&ov, row_h, col_names[j], edit.val_string("val"))
				} else {
					_, _ = edit.set_member(&ov, row_h, col_names[j], edit.val_int(i64(i * 200 + j)))
				}
			}
		}
		c := Edit_Case{ov = &ov, spec = .Csv}
		bench.run_with("edit_commit_row_wide", len(src), &c, bench_edit_commit, parity_edit_commit)
	}
}

// ---------------------------------------------------------------------------
// Group 8: Streaming Schema Check
// ---------------------------------------------------------------------------

Check_Case :: struct {
	src:      []u8,
	spec:     dsv.Spec,
	plan:     ^check.Plan,
	dsv_opts: dsv.Dsv_Options,
}

bench_check :: proc(c: ^Check_Case) -> u64 {
	res := dsv.check(c.src, c.plan, c.spec, {}, nil, context.allocator, c.dsv_opts)
	defer check.result_destroy(&res)
	if !res.valid {
		probe_fail("dsv probe: check failed: err=%v", res.err)
	}
	return u64(len(c.src)) * 31 + 1
}

parity_check :: proc(c: ^Check_Case) -> string {
	res := dsv.check(c.src, c.plan, c.spec, {}, nil, context.allocator, c.dsv_opts)
	defer check.result_destroy(&res)
	return fmt.tprintf("valid=%v bytes=%d", res.valid, len(c.src))
}

run_check_group :: proc(fixtures: string) {
	if !bench.selected("check_stream_table_csv") {
		return
	}
	src := read_fixture(fixtures, "table.csv")
	defer delete(src)

	d: rules.Description
	d.allocator = context.allocator
	defer rules.description_destroy(&d)

	int_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Integer}, array = -1, object = -1})
	num_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Number, .Integer}, array = -1, object = -1})
	bool_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Bool}, array = -1, object = -1})
	code_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.String}, rules = {min_length = 1, max_length = 8}, array = -1, object = -1})
	false_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {}, array = -1, object = -1})

	members := make([]rules.Member, 9)
	members[0] = {name = "id", node = int_n, required = true}
	members[1] = {name = "ts", node = int_n, required = true}
	members[2] = {name = "lat", node = num_n, required = true}
	members[3] = {name = "lon", node = num_n, required = true}
	members[4] = {name = "qty", node = int_n, required = true}
	members[5] = {name = "price", node = num_n, required = true}
	members[6] = {name = "score", node = num_n, required = true}
	members[7] = {name = "ok", node = bool_n, required = true}
	members[8] = {name = "code", node = code_n, required = true}
	append(&d.objects, rules.Object{members = members, additional = false_n, keys = rules.NONE})

	row_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
	append(&d.arrays, rules.Array{items = row_n})
	root := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Array}, array = 0, object = -1})
	d.root = root

	plan, cerr := check.compile(&d)
	if cerr.kind != .None {
		probe_fail("dsv probe: compile table schema failed: %v", cerr)
	}
	defer check.plan_destroy(&plan)

	c := Check_Case{src = src, spec = .Csv, plan = &plan, dsv_opts = {infer = true}}
	bench.run_with("check_stream_table_csv", len(src), &c, bench_check, parity_check)
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"

	pool: host.Pool
	runner: ^tape.Runner
	if bench.selected(
		"validate_table_csv_par", "build_table_csv_par", "unmarshal_table_par",
		"records_validate_table_par", "records_find_table_par", "records_scan_table_par",
		"records_validate_text_par",
	) {
		if perr := host.pool_init(&pool, PAR_THREADS); perr != nil {
			probe_fail("dsv probe: pool_init failed: %v", perr)
		}
		runner = &pool.runner
	}
	defer if runner != nil {
		host.pool_destroy(&pool)
	}

	run_validate_group(fixtures, runner)
	run_build_group(fixtures, runner)
	run_find_scan_group(fixtures)
	run_typed_group(fixtures, runner)
	run_write_group(fixtures)
	run_records_group(fixtures, runner)
	run_edit_group(fixtures)
	run_check_group(fixtures)
}
