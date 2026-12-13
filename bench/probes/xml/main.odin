package xml_probe

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:formats/xml"

// Root XML benchmark probe covering validate (seq + par), DOM build/read (seq + par, including external-only
// `<!DOCTYPE ... SYSTEM>` nasa.xml, attributes-heavy osm-beatty.xml, logs.xml, sitemap, and deep-nested),
// find/scan, query, document write, byte-preserving edit/splice, typed unmarshal/marshal, and `.Members` records
// (seq + par).
//
// Each group and fixture is guarded by `bench.selected(...)` so `--only` loads only the fixtures its cases need,
// and frees each group's memory before moving to the next.

PAR_THREADS :: 6
ARENA_BLOCK :: 1 << 20
RECORD_BATCH :: 64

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
		probe_fail("xml probe: cannot read %s: %v", path, err)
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

// Builds a synthetic sitemap XML (~1.5 MiB) for sitemap-shaped element/URL parsing.
@(private = "file")
make_sitemap_fixture :: proc(allocator: runtime.Allocator) -> []u8 {
	b := strings.builder_make(0, 1600 * 1024, allocator)
	strings.write_string(&b, `<?xml version="1.0" encoding="UTF-8"?>` + "\n" + `<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">` + "\n")
	for i in 0 ..< 8000 {
		fmt.sbprintf(&b, "  <url><loc>https://example.org/docs/section-%02d/page-%05d.html</loc><lastmod>2026-10-%02d</lastmod><changefreq>weekly</changefreq><priority>0.%d</priority></url>\n", i % 20, i, 1 + i % 28, 1 + i % 9)
	}
	strings.write_string(&b, "</urlset>\n")
	return b.buf[:]
}

// Builds a synthetic deep-nested XML (~1 MiB, 64 levels deep per branch).
@(private = "file")
make_deep_fixture :: proc(allocator: runtime.Allocator) -> []u8 {
	b := strings.builder_make(0, 1100 * 1024, allocator)
	strings.write_string(&b, "<root>")
	for i in 0 ..< 1600 {
		for d in 0 ..< 48 {
			fmt.sbprintf(&b, "<n%d k=\"%d\">", d % 8, d)
		}
		fmt.sbprintf(&b, "leaf-%05d", i)
		for d := 47; d >= 0; d -= 1 {
			fmt.sbprintf(&b, "</n%d>", d % 8)
		}
	}
	strings.write_string(&b, "</root>")
	return b.buf[:]
}

// ---------------------------------------------------------------------------
// Group 1: Validate
// ---------------------------------------------------------------------------

Validate_Case :: struct {
	src:  []u8,
	opts: xml.Options,
}

bench_validate :: proc(c: ^Validate_Case) -> u64 {
	err := xml.validate(c.src, .Xml, c.opts, context.allocator)
	if err != nil {
		probe_fail("xml probe: validate failed: %v", err)
	}
	return u64(len(c.src)) * 31 + 1
}

parity_validate :: proc(c: ^Validate_Case) -> string {
	err := xml.validate(c.src, .Xml, c.opts, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

run_validate_group :: proc(fixtures: string, runner: ^tape.Runner) {
	if !bench.selected(
		"validate_logs", "validate_logs_par",
		"validate_nasa", "validate_osm", "validate_osm_par",
	) {
		return
	}
	if bench.selected("validate_logs", "validate_logs_par") {
		src := read_fixture(fixtures, "logs.xml")
		defer delete(src)
		c_seq := Validate_Case{src = src}
		bench.run_with("validate_logs", len(src), &c_seq, bench_validate, parity_validate)
		c_par := Validate_Case{src = src, opts = {runner = runner}}
		bench.run_with("validate_logs_par", len(src), &c_par, bench_validate, parity_validate)
	}
	if bench.selected("validate_nasa") {
		src := read_fixture(fixtures, "natural/nasa.xml")
		defer delete(src)
		c := Validate_Case{src = src}
		bench.run_with("validate_nasa", len(src), &c, bench_validate, parity_validate)
	}
	if bench.selected("validate_osm", "validate_osm_par") {
		src := read_fixture(fixtures, "natural/osm-beatty.xml")
		defer delete(src)
		c := Validate_Case{src = src}
		bench.run_with("validate_osm", len(src), &c, bench_validate, parity_validate)
		c_par := Validate_Case{src = src, opts = {runner = runner}}
		bench.run_with("validate_osm_par", len(src), &c_par, bench_validate, parity_validate)
	}
}

// ---------------------------------------------------------------------------
// Group 2: DOM Build (seq + par)
// ---------------------------------------------------------------------------

Build_Case :: struct {
	src:  []u8,
	opts: xml.Options,
}

bench_build :: proc(c: ^Build_Case) -> u64 {
	doc, err := xml.build(c.src, .Xml, c.opts, context.allocator)
	if err != nil {
		probe_fail("xml probe: build failed: %v", err)
	}
	defer xml.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + u64(len(doc.facts)) * 17 + doc.root_close + 1
}

parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := xml.build(c.src, .Xml, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer xml.destroy(&doc)
	return fmt.tprintf("nodes=%d facts=%d root_close=%d", len(doc.nodes), len(doc.facts), doc.root_close)
}

run_build_group :: proc(fixtures: string, runner: ^tape.Runner) {
	if !bench.selected(
		"build_logs", "build_logs_par",
		"build_nasa", "build_nasa_par",
		"build_osm", "build_osm_par",
		"build_sitemap", "build_deep",
	) {
		return
	}
	if bench.selected("build_logs", "build_logs_par") {
		src := read_fixture(fixtures, "logs.xml")
		defer delete(src)
		c_seq := Build_Case{src = src}
		bench.run_with("build_logs", len(src), &c_seq, bench_build, parity_build)
		c_par := Build_Case{src = src, opts = {runner = runner}}
		bench.run_with("build_logs_par", len(src), &c_par, bench_build, parity_build)
	}
	if bench.selected("build_nasa", "build_nasa_par") {
		src := read_fixture(fixtures, "natural/nasa.xml")
		defer delete(src)
		c_seq := Build_Case{src = src}
		bench.run_with("build_nasa", len(src), &c_seq, bench_build, parity_build)
		c_par := Build_Case{src = src, opts = {runner = runner}}
		bench.run_with("build_nasa_par", len(src), &c_par, bench_build, parity_build)
	}
	if bench.selected("build_osm", "build_osm_par") {
		src := read_fixture(fixtures, "natural/osm-beatty.xml")
		defer delete(src)
		c_seq := Build_Case{src = src}
		bench.run_with("build_osm", len(src), &c_seq, bench_build, parity_build)
		c_par := Build_Case{src = src, opts = {runner = runner}}
		bench.run_with("build_osm_par", len(src), &c_par, bench_build, parity_build)
	}
	if bench.selected("build_sitemap") {
		src := make_sitemap_fixture(context.allocator)
		defer delete(src)
		c := Build_Case{src = src}
		bench.run_with("build_sitemap", len(src), &c, bench_build, parity_build)
	}
	if bench.selected("build_deep") {
		src := make_deep_fixture(context.allocator)
		defer delete(src)
		c := Build_Case{src = src}
		bench.run_with("build_deep", len(src), &c, bench_build, parity_build)
	}
}

// ---------------------------------------------------------------------------
// Group 3: Find & Scan
// ---------------------------------------------------------------------------

Find_Case :: struct {
	src:      []u8,
	path:     []tape.Step,
	read:     tape.Read_Options,
	opts:     xml.Options,
	expected: tape.Presence,
}

bench_find :: proc(c: ^Find_Case) -> u64 {
	ans, err := xml.find(c.src, c.path, .Xml, c.read, c.opts, context.allocator)
	if err != nil || ans.outcome != c.expected {
		probe_fail("xml probe: find failed: err=%v outcome=%v want=%v", err, ans.outcome, c.expected)
	}
	return ans.lo * 31 + ans.hi * 17 + u64(ans.outcome) * 7 + u64(ans.kind) + 1
}

parity_find :: proc(c: ^Find_Case) -> string {
	ans, err := xml.find(c.src, c.path, .Xml, c.read, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	val := string(c.src[ans.lo:ans.hi]) if ans.outcome == .Found else ""
	return fmt.tprintf("outcome=%v kind=%v val=%s", ans.outcome, ans.kind, val)
}

Scan_Case :: struct {
	src:    []u8,
	demand: tape.Demand,
}

bench_scan :: proc(c: ^Scan_Case) -> u64 {
	doc, err := xml.scan(c.src, &c.demand, .Xml, {}, {}, context.allocator)
	if err != nil {
		probe_fail("xml probe: scan failed: %v", err)
	}
	defer xml.destroy(&doc)
	rd := xml.Reader{doc = &doc}
	ans_total: u64
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			node, p, ok := xml.answer(rd, pi, k)
			if !ok {
				break
			}
			if p == .Found {
				ans_total += 1
				if k == 0 {
					ans_total += doc.nodes[node].lo & 0xFF
				}
			}
		}
	}
	return u64(len(doc.nodes)) * 31 + ans_total * 17 + 1
}

parity_scan :: proc(c: ^Scan_Case) -> string {
	doc, err := xml.scan(c.src, &c.demand, .Xml, {}, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer xml.destroy(&doc)
	rd := xml.Reader{doc = &doc}
	found := 0
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			_, p, ok := xml.answer(rd, pi, k)
			if !ok {
				break
			}
			if p == .Found {
				found += 1
			}
		}
	}
	return fmt.tprintf("nodes=%d found=%d", len(doc.nodes), found)
}

run_scan_one :: proc(name: string, src: []u8, paths: [][]tape.Step) {
	if !bench.selected(name) {
		return
	}
	dem, derr := xml.demand_of(paths, allocator = context.allocator)
	if derr != nil {
		probe_fail("xml probe: demand_of %s failed: %v", name, derr)
	}
	defer xml.destroy(&dem)
	c := Scan_Case{src = src, demand = dem}
	bench.run_with(name, len(src), &c, bench_scan, parity_scan)
}

run_find_scan_group :: proc(fixtures: string) {
	if !bench.selected(
		"find_logs_first_stop", "find_logs_last", "find_logs_absent",
		"find_nasa_last",
		"scan_logs_id", "scan_logs_five", "scan_nasa_titles",
	) {
		return
	}
	if bench.selected("find_logs_first_stop", "find_logs_last", "find_logs_absent", "scan_logs_id", "scan_logs_five") {
		logs := read_fixture(fixtures, "logs.xml")
		defer delete(logs)

		p_id := [3]tape.Step{tape.Name("logs"), tape.Name("log"), tape.Name("id")}
		p_absent := [2]tape.Step{tape.Name("logs"), tape.Name("no_such_tag")}
		c_first := Find_Case{src = logs, path = p_id[:], read = {stop_early = true}, opts = {dups = .First}, expected = .Found}
		c_last := Find_Case{src = logs, path = p_id[:], opts = {dups = .Last}, expected = .Found}
		c_absent := Find_Case{src = logs, path = p_absent[:], expected = .Missing}
		bench.run_with("find_logs_first_stop", len(logs), &c_first, bench_find, parity_find)
		bench.run_with("find_logs_last", len(logs), &c_last, bench_find, parity_find)
		bench.run_with("find_logs_absent", len(logs), &c_absent, bench_find, parity_find)

		p_ts := [3]tape.Step{tape.Name("logs"), tape.Name("log"), tape.Name("ts")}
		p_level := [3]tape.Step{tape.Name("logs"), tape.Name("log"), tape.Name("level")}
		p_service := [3]tape.Step{tape.Name("logs"), tape.Name("log"), tape.Name("service")}
		p_status := [3]tape.Step{tape.Name("logs"), tape.Name("log"), tape.Name("status")}
		p_bytes := [3]tape.Step{tape.Name("logs"), tape.Name("log"), tape.Name("bytes")}
		run_scan_one("scan_logs_id", logs, [][]tape.Step{p_id[:]})
		run_scan_one("scan_logs_five", logs, [][]tape.Step{p_ts[:], p_level[:], p_service[:], p_status[:], p_bytes[:]})
	}
	if bench.selected("find_nasa_last", "scan_nasa_titles") {
		nasa := read_fixture(fixtures, "natural/nasa.xml")
		defer delete(nasa)
		p_titles := [3]tape.Step{tape.Name("datasets"), tape.Name("dataset"), tape.Name("title")}
		c_last := Find_Case{src = nasa, path = p_titles[:], opts = {dups = .Last}, expected = .Found}
		bench.run_with("find_nasa_last", len(nasa), &c_last, bench_find, parity_find)

		run_scan_one("scan_nasa_titles", nasa, [][]tape.Step{p_titles[:]})
	}
}

// ---------------------------------------------------------------------------
// Group 4: Query (built Document)
// ---------------------------------------------------------------------------

Query_Case :: struct {
	doc:     tape.Document,
	demand:  tape.Demand,
	src_len: int,
}

bench_query :: proc(c: ^Query_Case) -> u64 {
	res, err := xml.query(xml.Reader{doc = &c.doc}, &c.demand, {}, context.allocator)
	if err != nil {
		probe_fail("xml probe: query failed: %v", err)
	}
	defer xml.destroy(&res)
	rd := xml.Reader{doc = &res}
	found: u64
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			node, p, ok := xml.answer(rd, pi, k)
			if !ok {
				break
			}
			if p == .Found {
				found += 1
				if k == 0 {
					found += res.nodes[node].lo & 0xFF
				}
			}
		}
	}
	return found * 31 + 1
}

parity_query :: proc(c: ^Query_Case) -> string {
	res, err := xml.query(xml.Reader{doc = &c.doc}, &c.demand, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer xml.destroy(&res)
	rd := xml.Reader{doc = &res}
	found := 0
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			_, p, ok := xml.answer(rd, pi, k)
			if !ok {
				break
			}
			if p == .Found {
				found += 1
			}
		}
	}
	return fmt.tprintf("found=%d", found)
}

run_query_group :: proc(fixtures: string) {
	if !bench.selected("query_logs_ids", "query_osm_nodes") {
		return
	}
	if bench.selected("query_logs_ids") {
		src := read_fixture(fixtures, "logs.xml")
		defer delete(src)
		doc, berr := xml.build(src, .Xml, {}, context.allocator)
		if berr != nil {
			probe_fail("xml probe: build logs for query failed: %v", berr)
		}
		defer xml.destroy(&doc)
		p := [3]tape.Step{tape.Name("logs"), tape.Name("log"), tape.Name("id")}
		dem, derr := xml.demand_of([][]tape.Step{p[:]}, allocator = context.allocator)
		if derr != nil {
			probe_fail("xml probe: demand_of query_logs_ids failed: %v", derr)
		}
		defer xml.destroy(&dem)
		c := Query_Case{doc = doc, demand = dem, src_len = len(src)}
		bench.run_with("query_logs_ids", len(src), &c, bench_query, parity_query)
	}
	if bench.selected("query_osm_nodes") {
		src := read_fixture(fixtures, "natural/osm-beatty.xml")
		defer delete(src)
		doc, berr := xml.build(src, .Xml, {}, context.allocator)
		if berr != nil {
			probe_fail("xml probe: build osm for query failed: %v", berr)
		}
		defer xml.destroy(&doc)
		p := [2]tape.Step{tape.Name("osm"), tape.Name("node")}
		dem, derr := xml.demand_of([][]tape.Step{p[:]}, allocator = context.allocator)
		if derr != nil {
			probe_fail("xml probe: demand_of query_osm_nodes failed: %v", derr)
		}
		defer xml.destroy(&dem)
		c := Query_Case{doc = doc, demand = dem, src_len = len(src)}
		bench.run_with("query_osm_nodes", len(src), &c, bench_query, parity_query)
	}
}

// ---------------------------------------------------------------------------
// Group 5: Write
// ---------------------------------------------------------------------------

Write_Case :: struct {
	doc:  tape.Document,
	opts: xml.Write_Options,
}

bench_write :: proc(c: ^Write_Case) -> u64 {
	out, _, err := xml.write(&c.doc, .Xml, c.opts, context.allocator)
	if err != nil {
		probe_fail("xml probe: write failed: %v", err)
	}
	defer delete(out)
	return bytes_checksum(out)
}

parity_write :: proc(c: ^Write_Case) -> string {
	out, dropped, err := xml.write(&c.doc, .Xml, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d dropped=%v chk=%016x", len(out), dropped, bytes_checksum(out))
}

run_write_one :: proc(name, fixtures, rel: string, opts: xml.Write_Options) {
	if !bench.selected(name) {
		return
	}
	src := read_fixture(fixtures, rel)
	defer delete(src)
	doc, berr := xml.build(src, .Xml, {}, context.allocator)
	if berr != nil {
		probe_fail("xml probe: build for %s failed: %v", name, berr)
	}
	defer xml.destroy(&doc)
	c := Write_Case{doc = doc, opts = opts}
	bench.run_with(name, len(src), &c, bench_write, parity_write)
}

run_write_group :: proc(fixtures: string) {
	if !bench.selected("write_logs", "write_logs_pretty", "write_nasa", "write_osm") {
		return
	}
	if bench.selected("write_logs", "write_logs_pretty") {
		src := read_fixture(fixtures, "logs.xml")
		defer delete(src)
		doc, berr := xml.build(src, .Xml, {}, context.allocator)
		if berr != nil {
			probe_fail("xml probe: build logs for write failed: %v", berr)
		}
		defer xml.destroy(&doc)
		c1 := Write_Case{doc = doc}
		bench.run_with("write_logs", len(src), &c1, bench_write, parity_write)
		c2 := Write_Case{doc = doc, opts = {indent = 2}}
		bench.run_with("write_logs_pretty", len(src), &c2, bench_write, parity_write)
	}
	run_write_one("write_nasa", fixtures, "natural/nasa.xml", {})
	run_write_one("write_osm", fixtures, "natural/osm-beatty.xml", {})
}

// ---------------------------------------------------------------------------
// Group 6: Byte-Preserving Edit & Splice
// ---------------------------------------------------------------------------

Edit_Case :: struct {
	doc:       tape.Document,
	ov:        xml.Overlay,
	opts:      xml.Edit_Options,
	do_splice: bool,
	src_len:   int,
}

bench_edit :: proc(c: ^Edit_Case) -> u64 {
	if c.do_splice {
		spliced, res, err := xml.commit_document(&c.ov, nil, c.opts, context.allocator)
		if err != nil {
			probe_fail("xml probe: commit_document failed: %v", err)
		}
		defer xml.destroy(&spliced)
		defer edit.destroy_commit_result(&res)
		return bytes_checksum(res.bytes) ~ (u64(len(spliced.nodes)) * 13)
	}
	res, err := xml.commit(&c.ov, nil, c.opts, context.allocator)
	if err != nil {
		probe_fail("xml probe: commit failed: %v", err)
	}
	defer edit.destroy_commit_result(&res)
	return bytes_checksum(res.bytes)
}

parity_edit :: proc(c: ^Edit_Case) -> string {
	if c.do_splice {
		spliced, res, err := xml.commit_document(&c.ov, nil, c.opts, context.allocator)
		if err != nil {
			return fmt.tprintf("err=%v", err)
		}
		defer xml.destroy(&spliced)
		defer edit.destroy_commit_result(&res)
		return fmt.tprintf("bytes=%d nodes=%d chk=%016x", len(res.bytes), len(spliced.nodes), bytes_checksum(res.bytes))
	}
	res, err := xml.commit(&c.ov, nil, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d chk=%016x", len(res.bytes), bytes_checksum(res.bytes))
}

run_edit_group :: proc(fixtures: string) {
	if !bench.selected("edit_logs_scalar", "edit_logs_splice", "edit_osm_attr") {
		return
	}
	if bench.selected("edit_logs_scalar", "edit_logs_splice") {
		src := read_fixture(fixtures, "logs.xml")
		defer delete(src)
		doc, berr := xml.build(src, .Xml, {}, context.allocator)
		if berr != nil {
			probe_fail("xml probe: build logs for edit failed: %v", berr)
		}
		defer xml.destroy(&doc)

		ov: xml.Overlay
		if e := xml.edit_init(&ov, &doc, context.allocator); e != nil {
			probe_fail("xml probe: edit_init logs failed: %v", e)
		}
		defer xml.edit_destroy(&ov)
		if _, e := edit.set_path(&ov, {tape.Name("logs"), tape.Name("log"), tape.Name("status")}, edit.val_string("201")); e != nil {
			probe_fail("xml probe: edit set_path logs failed: %v", e)
		}
		c_sc := Edit_Case{doc = doc, ov = ov, do_splice = false, src_len = len(src)}
		bench.run_with("edit_logs_scalar", len(src), &c_sc, bench_edit, parity_edit)
		c_sp := Edit_Case{doc = doc, ov = ov, do_splice = true, src_len = len(src)}
		bench.run_with("edit_logs_splice", len(src), &c_sp, bench_edit, parity_edit)
	}
	if bench.selected("edit_osm_attr") {
		src := read_fixture(fixtures, "natural/osm-beatty.xml")
		defer delete(src)
		doc, berr := xml.build(src, .Xml, {}, context.allocator)
		if berr != nil {
			probe_fail("xml probe: build osm for edit failed: %v", berr)
		}
		defer xml.destroy(&doc)

		ov: xml.Overlay
		if e := xml.edit_init(&ov, &doc, context.allocator); e != nil {
			probe_fail("xml probe: edit_init osm failed: %v", e)
		}
		defer xml.edit_destroy(&ov)
		osm_n, op := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "osm")
		if op != .Found {
			probe_fail("xml probe: osm root missing")
		}
		node_n, np := tape.member(tape.Reader{doc = &doc}, osm_n, "node")
		if np != .Found {
			probe_fail("xml probe: osm first node missing")
		}
		h, herr := edit.handle_for_base(&ov, node_n)
		if herr != nil {
			probe_fail("xml probe: handle_for_base osm node failed: %v", herr)
		}
		if e := edit.set_fact(&ov, h, .Attribute, {"99"}, "version"); e != nil {
			probe_fail("xml probe: set_fact osm attr failed: %v", e)
		}
		c := Edit_Case{doc = doc, ov = ov, do_splice = false, src_len = len(src)}
		bench.run_with("edit_osm_attr", len(src), &c, bench_edit, parity_edit)
	}
}

// ---------------------------------------------------------------------------
// Group 7: Typed Unmarshal & Marshal
// ---------------------------------------------------------------------------

Logs_Entry :: struct {
	ts:          string `xml:"ts"`,
	level:       string `xml:"level"`,
	service:     string `xml:"service"`,
	msg:         string `xml:"msg"`,
	status:      i32    `xml:"status"`,
	bytes:       i64    `xml:"bytes"`,
	duration_ms: f64    `xml:"duration_ms"`,
	id:          string `xml:"id"`,
}

Logs_Body :: struct {
	logs: []Logs_Entry `xml:"log"`,
}

Logs_Doc :: struct {
	logs: Logs_Body `xml:"logs"`,
}

Osm_Node :: struct {
	id:        i64    `xml:"id"`,
	timestamp: string `xml:"timestamp"`,
	uid:       i64    `xml:"uid"`,
	user:      string `xml:"user"`,
	visible:   bool   `xml:"visible"`,
	version:   i32    `xml:"version"`,
	changeset: i64    `xml:"changeset"`,
	lat:       f64    `xml:"lat"`,
	lon:       f64    `xml:"lon"`,
}

Osm_Body :: struct {
	version:   string     `xml:"version"`,
	generator: string     `xml:"generator"`,
	nodes:     []Osm_Node `xml:"node"`,
}

Osm_Doc :: struct {
	osm: Osm_Body `xml:"osm"`,
}

Unmarshal_Case :: struct($T: typeid) {
	src:    []u8,
	plan:   ^xml.Plan,
	borrow: bool,
	arena:  ^mem.Dynamic_Arena,
	alloc:  runtime.Allocator,
}

unmarshal_tally :: proc(v: ^$T) -> (count, sum: u64) {
	when T == Logs_Doc {
		count = u64(len(v.logs.logs))
		for e in v.logs.logs {
			sum += u64(e.bytes) + u64(e.status) + u64(len(e.id))
		}
	} else when T == Osm_Doc {
		count = u64(len(v.osm.nodes))
		for nd in v.osm.nodes {
			sum += u64(nd.id) + u64(nd.version) + u64(len(nd.user))
		}
	}
	return
}

bench_unmarshal :: proc(c: ^Unmarshal_Case($T)) -> u64 {
	mem.dynamic_arena_reset(c.arena)
	val: T
	err := xml.unmarshal(c.src, &val, .Xml, {plan = c.plan, borrow_strings = c.borrow}, {}, c.alloc)
	if err != nil {
		probe_fail("xml probe: unmarshal failed: %v", err)
	}
	count, sum := unmarshal_tally(&val)
	mem.dynamic_arena_reset(c.arena)
	free_all(context.temp_allocator)
	return count * 31 + sum * 17 + 1
}

parity_unmarshal :: proc(c: ^Unmarshal_Case($T)) -> string {
	mem.dynamic_arena_reset(c.arena)
	val: T
	err := xml.unmarshal(c.src, &val, .Xml, {plan = c.plan, borrow_strings = c.borrow}, {}, c.alloc)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	count, sum := unmarshal_tally(&val)
	mem.dynamic_arena_reset(c.arena)
	free_all(context.temp_allocator)
	return fmt.tprintf("count=%d sum=%d", count, sum)
}

Marshal_Case :: struct($T: typeid) {
	val:       ^T,
	plan:      ^xml.Plan,
	out_bytes: int,
}

bench_marshal :: proc(c: ^Marshal_Case($T)) -> u64 {
	text, err := xml.marshal(c.val, .Xml, {}, c.plan, context.allocator)
	if err != nil || len(text) == 0 {
		probe_fail("xml probe: marshal failed: err=%v len=%d", err, len(text))
	}
	defer delete(text)
	return bytes_checksum(text)
}

parity_marshal :: proc(c: ^Marshal_Case($T)) -> string {
	text, err := xml.marshal(c.val, .Xml, {}, c.plan, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(text)
	return fmt.tprintf("bytes=%d chk=%016x", len(text), bytes_checksum(text))
}

run_typed_group :: proc(fixtures: string) {
	if !bench.selected(
		"unmarshal_logs_borrow", "unmarshal_logs_copy", "marshal_logs",
		"unmarshal_osm_borrow", "marshal_osm",
	) {
		return
	}

	if bench.selected("unmarshal_logs_borrow", "unmarshal_logs_copy", "marshal_logs") {
		src := read_fixture(fixtures, "logs.xml")
		defer delete(src)
		plan, perr := xml.plan_make(Logs_Doc)
		if perr != nil {
			probe_fail("xml probe: plan_make Logs_Doc failed: %v", perr)
		}
		defer xml.plan_destroy(&plan)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		alloc := mem.dynamic_arena_allocator(&arena)

		if bench.selected("unmarshal_logs_borrow") {
			c := Unmarshal_Case(Logs_Doc){src = src, plan = &plan, borrow = true, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_logs_borrow", len(src), &c, bench_unmarshal, parity_unmarshal)
		}
		if bench.selected("unmarshal_logs_copy") {
			c := Unmarshal_Case(Logs_Doc){src = src, plan = &plan, borrow = false, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_logs_copy", len(src), &c, bench_unmarshal, parity_unmarshal)
		}
		if bench.selected("marshal_logs") {
			mem.dynamic_arena_reset(&arena)
			val: Logs_Doc
			if err := xml.unmarshal(src, &val, .Xml, {plan = &plan, borrow_strings = true}, {}, alloc); err != nil {
				probe_fail("xml probe: setup marshal_logs unmarshal failed: %v", err)
			}
			sample, serr := xml.marshal(&val, .Xml, {}, &plan, context.allocator)
			if serr != nil {
				probe_fail("xml probe: setup marshal_logs failed: %v", serr)
			}
			out_len := len(sample)
			delete(sample)
			mc := Marshal_Case(Logs_Doc){val = &val, plan = &plan, out_bytes = out_len}
			bench.run_with("marshal_logs", out_len, &mc, bench_marshal, parity_marshal)
		}
	}

	if bench.selected("unmarshal_osm_borrow", "marshal_osm") {
		src := read_fixture(fixtures, "natural/osm-beatty.xml")
		defer delete(src)
		plan, perr := xml.plan_make(Osm_Doc)
		if perr != nil {
			probe_fail("xml probe: plan_make Osm_Doc failed: %v", perr)
		}
		defer xml.plan_destroy(&plan)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		alloc := mem.dynamic_arena_allocator(&arena)

		if bench.selected("unmarshal_osm_borrow") {
			c := Unmarshal_Case(Osm_Doc){src = src, plan = &plan, borrow = true, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_osm_borrow", len(src), &c, bench_unmarshal, parity_unmarshal)
		}
		if bench.selected("marshal_osm") {
			mem.dynamic_arena_reset(&arena)
			val: Osm_Doc
			if err := xml.unmarshal(src, &val, .Xml, {plan = &plan, borrow_strings = true}, {}, alloc); err != nil {
				probe_fail("xml probe: setup marshal_osm unmarshal failed: %v", err)
			}
			sample, serr := xml.marshal(&val, .Xml, {}, &plan, context.allocator)
			if serr != nil {
				probe_fail("xml probe: setup marshal_osm failed: %v", serr)
			}
			out_len := len(sample)
			delete(sample)
			mc := Marshal_Case(Osm_Doc){val = &val, plan = &plan, out_bytes = out_len}
			bench.run_with("marshal_osm", out_len, &mc, bench_marshal, parity_marshal)
		}
	}
}

// ---------------------------------------------------------------------------
// Group 8: Records (.Members seq + par)
// ---------------------------------------------------------------------------

Records_Mode :: enum u8 {
	Validate,
	Find,
	Scan,
}

Records_Case :: struct {
	src:    []u8,
	path:   []tape.Step,
	find_p: []tape.Step,
	demand: tape.Demand,
	opts:   xml.Options,
	mode:   Records_Mode,
}

bench_records :: proc(c: ^Records_Case) -> u64 {
	r := xml.records_open(c.src, .Members, .Xml, c.opts, c.path)
	defer xml.destroy(&r)

	recs: [RECORD_BATCH]tape.Record
	total: u64
	switch c.mode {
	case .Validate:
		for {
			bad := xml.records_validate(&r, recs[:], context.allocator)
			if bad != 0 {
				probe_fail("xml probe: records_validate reported %d bad records", bad)
			}
			if r.at == .Done || r.err != nil {
				break
			}
		}
		if r.err != nil {
			probe_fail("xml probe: records_validate error: %v", r.err)
		}
		total = r.index
	case .Find:
		ans: [RECORD_BATCH]tape.Span_Answer
		for {
			n := xml.records_find(&r, c.find_p, recs[:], ans[:], {}, context.allocator)
			for i in 0 ..< n {
				if ans[i].outcome == .Found {
					total += ans[i].hi - ans[i].lo
				}
			}
			if n < len(recs) {
				break
			}
		}
		if r.err != nil {
			probe_fail("xml probe: records_find error: %v", r.err)
		}
	case .Scan:
		docs: [RECORD_BATCH]tape.Document
		for {
			n := xml.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
			for i in 0 ..< n {
				total += u64(len(docs[i].nodes))
			}
			if n < len(recs) {
				break
			}
		}
		if r.err != nil {
			probe_fail("xml probe: records_scan error: %v", r.err)
		}
	}
	return r.index * 31 + total * 17 + 1
}

parity_records :: proc(c: ^Records_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_records(c))
}

run_records_group :: proc(fixtures: string, runner: ^tape.Runner) {
	if !bench.selected(
		"records_validate_logs", "records_validate_logs_par",
		"records_find_logs", "records_scan_logs",
		"records_validate_osm",
	) {
		return
	}
	if bench.selected("records_validate_logs", "records_validate_logs_par", "records_find_logs", "records_scan_logs") {
		src := read_fixture(fixtures, "logs.xml")
		defer delete(src)
		find_p := [1]tape.Step{tape.Name("id")}
		c_val := Records_Case{src = src, mode = .Validate}
		bench.run_with("records_validate_logs", len(src), &c_val, bench_records, parity_records)
		c_val_par := Records_Case{src = src, opts = {runner = runner}, mode = .Validate}
		bench.run_with("records_validate_logs_par", len(src), &c_val_par, bench_records, parity_records)

		c_find := Records_Case{src = src, find_p = find_p[:], mode = .Find}
		bench.run_with("records_find_logs", len(src), &c_find, bench_records, parity_records)

		if bench.selected("records_scan_logs") {
			p1 := [1]tape.Step{tape.Name("id")}
			p2 := [1]tape.Step{tape.Name("status")}
			dem, derr := xml.demand_of([][]tape.Step{p1[:], p2[:]}, allocator = context.allocator)
			if derr != nil {
				probe_fail("xml probe: records demand_of failed: %v", derr)
			}
			defer xml.destroy(&dem)
			c_scan := Records_Case{src = src, demand = dem, mode = .Scan}
			bench.run_with("records_scan_logs", len(src), &c_scan, bench_records, parity_records)
		}
	}
	if bench.selected("records_validate_osm") {
		src := read_fixture(fixtures, "natural/osm-beatty.xml")
		defer delete(src)
		c := Records_Case{src = src, mode = .Validate}
		bench.run_with("records_validate_osm", len(src), &c, bench_records, parity_records)
	}
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"

	pool: host.Pool
	runner: ^tape.Runner
	if bench.selected("validate_logs_par", "validate_osm_par", "build_logs_par", "build_nasa_par", "build_osm_par", "records_validate_logs_par") {
		if perr := host.pool_init(&pool, PAR_THREADS); perr != nil {
			probe_fail("xml probe: pool_init failed: %v", perr)
		}
		runner = &pool.runner
	}
	defer if runner != nil {
		host.pool_destroy(&pool)
	}

	run_validate_group(fixtures, runner)
	run_build_group(fixtures, runner)
	run_find_scan_group(fixtures)
	run_query_group(fixtures)
	run_write_group(fixtures)
	run_edit_group(fixtures)
	run_typed_group(fixtures)
	run_records_group(fixtures, runner)
}
