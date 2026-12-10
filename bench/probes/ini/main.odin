package ini_probe

import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:formats/ini"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

// Benchmark probe for `stury:formats/ini` covering validate, DOM build (direct & commented),
// find/scan, typed unmarshal, document write (fast + sorted), byte-preserving edit/splice,
// records, and streaming schema check over deterministic synthetic `.ini` inputs.

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

@(private = "file")
bytes_checksum :: proc "contextless" (b: []u8) -> u64 #no_bounds_check {
	if len(b) == 0 {
		return 1
	}
	return u64(len(b)) * 31 + u64(b[0]) * 17 + u64(b[len(b) / 2]) * 7 + u64(b[len(b) - 1]) + 1
}

// Generates a realistic large `.ini` payload (`n_sections` sections x 4 entries each)
// with plain, numeric, boolean, single-quoted, double-quoted, and optional comment lines.
@(private = "file")
make_ini_fixture :: proc(n_sections: int, include_comments: bool) -> []u8 {
	b := strings.builder_make(0, n_sections * 160)
	if include_comments {
		strings.write_string(&b, "# Generated INI benchmark fixture\n")
	}
	strings.write_string(&b, "app = stury-bench\nversion = 4\n")
	for i in 0 ..< n_sections {
		if include_comments {
			fmt.sbprintf(&b, "\n; Service %d configuration\n[service_%05d]\n", i, i)
		} else {
			fmt.sbprintf(&b, "\n[service_%05d]\n", i)
		}
		fmt.sbprintf(&b, "host = svc-%d.internal.example.com\n", i)
		fmt.sbprintf(&b, "port = %d\n", 8000 + (i % 1000))
		if i & 1 == 0 {
			strings.write_string(&b, "tls = true\n")
		} else {
			strings.write_string(&b, "tls = false\n")
		}
		if include_comments {
			fmt.sbprintf(&b, "token = 'pk_live_%08d' # worker key\n", i * 7919)
		} else if i & 3 == 1 {
			fmt.sbprintf(&b, "url = \"https://api.example.com/v1/%d?a=1\\nb=2\"\n", i)
		} else {
			fmt.sbprintf(&b, "token = 'pk_live_%08d'\n", i * 7919)
		}
	}
	return transmute([]u8)strings.to_string(b)
}

// ---------------------------------------------------------------------------
// Group 1: Validate
// ---------------------------------------------------------------------------

Validate_Case :: struct {
	src: []u8,
}

@(private = "file")
bench_validate :: proc(c: ^Validate_Case) -> u64 {
	if err := ini.validate(c.src, .Ini, {}, context.allocator); err != nil {
		probe_fail("ini probe: validate failed: %v", err)
	}
	return u64(len(c.src)) * 31 + 1
}

@(private = "file")
parity_validate :: proc(c: ^Validate_Case) -> string {
	err := ini.validate(c.src, .Ini, {}, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

@(private = "file")
run_validate_group :: proc() {
	if !bench.selected("validate_clean", "validate_commented") {
		return
	}
	if bench.selected("validate_clean") {
		src := make_ini_fixture(4000, false)
		defer delete(src)
		c := Validate_Case{src = src}
		bench.run_with("validate_clean", len(src), &c, bench_validate, parity_validate)
	}
	if bench.selected("validate_commented") {
		src := make_ini_fixture(4000, true)
		defer delete(src)
		c := Validate_Case{src = src}
		bench.run_with("validate_commented", len(src), &c, bench_validate, parity_validate)
	}
}

// ---------------------------------------------------------------------------
// Group 2: DOM Build
// ---------------------------------------------------------------------------

Build_Case :: struct {
	src: []u8,
}

@(private = "file")
bench_build :: proc(c: ^Build_Case) -> u64 {
	doc, err := ini.build(c.src, .Ini, {}, context.allocator)
	if err != nil {
		probe_fail("ini probe: build failed: %v", err)
	}
	defer ini.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + u64(len(doc.facts)) * 17 + 1
}

@(private = "file")
parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := ini.build(c.src, .Ini, {}, context.allocator)
	if err != nil {
		probe_fail("ini probe: build parity failed: %v", err)
	}
	defer ini.destroy(&doc)
	return fmt.tprintf("nodes=%d facts=%d", len(doc.nodes), len(doc.facts))
}

@(private = "file")
run_build_group :: proc() {
	if !bench.selected("build_direct", "build_commented") {
		return
	}
	if bench.selected("build_direct") {
		src := make_ini_fixture(4000, false)
		defer delete(src)
		c := Build_Case{src = src}
		bench.run_with("build_direct", len(src), &c, bench_build, parity_build)
	}
	if bench.selected("build_commented") {
		src := make_ini_fixture(4000, true)
		defer delete(src)
		c := Build_Case{src = src}
		bench.run_with("build_commented", len(src), &c, bench_build, parity_build)
	}
}

// ---------------------------------------------------------------------------
// Group 3: Find & Scan
// ---------------------------------------------------------------------------

Find_Case :: struct {
	src:  []u8,
	path: [2]tape.Step,
	stop: bool,
}

@(private = "file")
bench_find :: proc(c: ^Find_Case) -> u64 {
	opts := tape.Options{dups = .First if c.stop else .Default}
	ans, err := ini.find(c.src, c.path[:], .Ini, {stop_early = c.stop}, opts, context.allocator)
	if err != nil || ans.outcome != .Found {
		probe_fail("ini probe: find failed: %v", err)
	}
	return u64(ans.lo) * 31 + u64(ans.hi) + 1
}

@(private = "file")
parity_find :: proc(c: ^Find_Case) -> string {
	opts := tape.Options{dups = .First if c.stop else .Default}
	ans, err := ini.find(c.src, c.path[:], .Ini, {stop_early = c.stop}, opts, context.allocator)
	if err != nil {
		probe_fail("ini probe: find parity failed: %v", err)
	}
	return fmt.tprintf("out=%v lo=%d hi=%d", ans.outcome, ans.lo, ans.hi)
}

Scan_Case :: struct {
	src:    []u8,
	demand: ^tape.Demand,
}

@(private = "file")
bench_scan :: proc(c: ^Scan_Case) -> u64 {
	doc, err := ini.scan(c.src, c.demand, .Ini, {}, {}, context.allocator)
	if err != nil {
		probe_fail("ini probe: scan failed: %v", err)
	}
	defer ini.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + 1
}

@(private = "file")
parity_scan :: proc(c: ^Scan_Case) -> string {
	doc, err := ini.scan(c.src, c.demand, .Ini, {}, {}, context.allocator)
	if err != nil {
		probe_fail("ini probe: scan parity failed: %v", err)
	}
	defer ini.destroy(&doc)
	return fmt.tprintf("nodes=%d", len(doc.nodes))
}

@(private = "file")
run_find_scan_group :: proc() {
	if !bench.selected("find_early", "find_late", "scan_three") {
		return
	}
	src := make_ini_fixture(4000, false)
	defer delete(src)
	if bench.selected("find_early") {
		c := Find_Case{src = src, path = {tape.Name("service_00004"), tape.Name("host")}, stop = true}
		bench.run_with("find_early", len(src), &c, bench_find, parity_find)
	}
	if bench.selected("find_late") {
		c := Find_Case{src = src, path = {tape.Name("service_03999"), tape.Name("host")}, stop = false}
		bench.run_with("find_late", len(src), &c, bench_find, parity_find)
	}
	if bench.selected("scan_three") {
		p1 := [2]tape.Step{tape.Name("service_00000"), tape.Name("host")}
		p2 := [2]tape.Step{tape.Name("service_02000"), tape.Name("port")}
		p3 := [2]tape.Step{tape.Name("service_03999"), tape.Name("host")}
		paths := [3][]tape.Step{p1[:], p2[:], p3[:]}
		demand, derr := ini.demand_of(paths[:], allocator = context.allocator)
		if derr != nil {
			probe_fail("ini probe: demand_of failed: %v", derr)
		}
		defer ini.destroy(&demand)
		c := Scan_Case{src = src, demand = &demand}
		bench.run_with("scan_three", len(src), &c, bench_scan, parity_scan)
	}
}

// ---------------------------------------------------------------------------
// Group 4: Write (fast + sorted)
// ---------------------------------------------------------------------------

Write_Case :: struct {
	doc:  ^tape.Document,
	opts: ini.Write_Options,
}

@(private = "file")
bench_write :: proc(c: ^Write_Case) -> u64 {
	out, _, err := ini.write(c.doc, .Ini, c.opts, context.allocator)
	if err != nil {
		probe_fail("ini probe: write failed: %v", err)
	}
	defer delete(out)
	return bytes_checksum(out)
}

@(private = "file")
parity_write :: proc(c: ^Write_Case) -> string {
	out, _, err := ini.write(c.doc, .Ini, c.opts, context.allocator)
	if err != nil {
		probe_fail("ini probe: write parity failed: %v", err)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d csum=%d", len(out), bytes_checksum(out))
}

@(private = "file")
run_write_group :: proc() {
	if !bench.selected("write_fast", "write_sorted") {
		return
	}
	src := make_ini_fixture(4000, false)
	defer delete(src)
	doc, err := ini.build(src, .Ini, {}, context.allocator)
	if err != nil {
		probe_fail("ini probe: setup build failed: %v", err)
	}
	defer ini.destroy(&doc)

	if bench.selected("write_fast") {
		c := Write_Case{doc = &doc}
		bench.run_with("write_fast", len(src), &c, bench_write, parity_write)
	}
	if bench.selected("write_sorted") {
		c := Write_Case{doc = &doc, opts = {sort_keys = true}}
		bench.run_with("write_sorted", len(src), &c, bench_write, parity_write)
	}
}

// ---------------------------------------------------------------------------
// Group 5: Edit & Records & Typed & Check
// ---------------------------------------------------------------------------

Edit_Case :: struct {
	doc: ^tape.Document,
}

@(private = "file")
bench_edit :: proc(c: ^Edit_Case) -> u64 {
	ov: ini.Overlay
	if err := ini.edit_init(&ov, c.doc, context.allocator); err != nil {
		probe_fail("ini probe: edit_init failed: %v", err)
	}
	defer ini.edit_destroy(&ov)
	if _, err := edit.set_path(&ov, {tape.Name("service_00250"), tape.Name("port")}, edit.val_int(9443)); err != nil {
		probe_fail("ini probe: set_path failed: %v", err)
	}
	res, cerr := ini.commit(&ov, .Ini, {}, context.allocator)
	if cerr != nil {
		probe_fail("ini probe: commit failed: %v", cerr)
	}
	defer edit.destroy_commit_result(&res)
	return bytes_checksum(res.bytes)
}

@(private = "file")
parity_edit :: proc(c: ^Edit_Case) -> string {
	ov: ini.Overlay
	_ = ini.edit_init(&ov, c.doc, context.allocator)
	defer ini.edit_destroy(&ov)
	_, _ = edit.set_path(&ov, {tape.Name("service_00250"), tape.Name("port")}, edit.val_int(9443))
	res, cerr := ini.commit(&ov, .Ini, {}, context.allocator)
	if cerr != nil {
		probe_fail("ini probe: edit parity failed: %v", cerr)
	}
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d splices=%d", len(res.bytes), len(res.splices))
}

Svc_Config :: struct {
	host:  string `ini:"host"`,
	port:  i64    `ini:"port"`,
	tls:   bool   `ini:"tls"`,
	token: string `ini:"token"`,
}

App_Config :: struct {
	app:     string     `ini:"app"`,
	version: i64        `ini:"version"`,
	svc0:    Svc_Config `ini:"service_00000"`,
	svc2:    Svc_Config `ini:"service_00002"`,
}

Typed_Case :: struct {
	src: []u8,
}

@(private = "file")
bench_unmarshal :: proc(c: ^Typed_Case) -> u64 {
	cfg: App_Config
	if err := ini.unmarshal(c.src, &cfg, .Ini, {}, {}, context.allocator); err != nil {
		probe_fail("ini probe: unmarshal failed: %v", err)
	}
	return u64(len(cfg.app) + len(cfg.svc0.host) + len(cfg.svc2.host)) + u64(cfg.svc0.port + cfg.svc2.port) + 1
}

@(private = "file")
parity_unmarshal :: proc(c: ^Typed_Case) -> string {
	cfg: App_Config
	if err := ini.unmarshal(c.src, &cfg, .Ini, {}, {}, context.allocator); err != nil {
		probe_fail("ini probe: unmarshal parity failed: %v", err)
	}
	return fmt.tprintf("app=%s port0=%d tls0=%v", cfg.app, cfg.svc0.port, cfg.svc0.tls)
}

@(private = "file")
bench_records :: proc(c: ^Validate_Case) -> u64 {
	r := ini.records_open(c.src, .Members, .Ini, {}, nil)
	defer ini.destroy(&r)
	recs: [64]tape.Record
	for {
		_ = ini.records_validate(&r, recs[:])
		if r.at == .Done {
			break
		}
	}
	if r.err != nil {
		probe_fail("ini probe: records failed: %v", r.err)
	}
	return r.index + 1
}

@(private = "file")
parity_records :: proc(c: ^Validate_Case) -> string {
	r := ini.records_open(c.src, .Members, .Ini, {}, nil)
	defer ini.destroy(&r)
	recs: [64]tape.Record
	for {
		_ = ini.records_validate(&r, recs[:])
		if r.at == .Done {
			break
		}
	}
	return fmt.tprintf("count=%d err=%v", r.index, r.err == nil)
}

Check_Case :: struct {
	src:  []u8,
	plan: ^check.Plan,
}

@(private = "file")
bench_check :: proc(c: ^Check_Case) -> u64 {
	res := ini.check(c.src, c.plan, .Ini, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	if !res.valid || res.err.kind != .None {
		probe_fail("ini probe: check failed: %v", res)
	}
	return u64(len(c.src)) * 17 + 1
}

@(private = "file")
parity_check :: proc(c: ^Check_Case) -> string {
	res := ini.check(c.src, c.plan, .Ini, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	return fmt.tprintf("valid=%v", res.valid)
}

@(private = "file")
run_misc_group :: proc() {
	if !bench.selected("edit_inplace", "unmarshal_head", "records_members", "check_sections") {
		return
	}
	if bench.selected("edit_inplace") {
		src := make_ini_fixture(500, true)
		defer delete(src)
		doc, err := ini.build(src, .Ini, {}, context.allocator)
		if err != nil {
			probe_fail("ini probe: edit setup build failed: %v", err)
		}
		defer ini.destroy(&doc)
		c := Edit_Case{doc = &doc}
		bench.run_with("edit_inplace", len(src), &c, bench_edit, parity_edit)
	}
	if bench.selected("unmarshal_head") {
		src := make_ini_fixture(250, false)
		defer delete(src)
		c := Typed_Case{src = src}
		bench.run_with("unmarshal_head", len(src), &c, bench_unmarshal, parity_unmarshal)
	}
	if bench.selected("records_members") {
		src := make_ini_fixture(4000, false)
		defer delete(src)
		c := Validate_Case{src = src}
		bench.run_with("records_members", len(src), &c, bench_records, parity_records)
	}
	if bench.selected("check_sections") {
		src := make_ini_fixture(1000, false)
		defer delete(src)
		d: rules.Description
		d.allocator = context.allocator
		defer rules.description_destroy(&d)
		str_n := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.String}, array = -1, object = -1})
		num_n := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.Number}, array = -1, object = -1})
		bool_n := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.Bool}, array = -1, object = -1})
		any_sec_m := make([]rules.Member, 3)
		any_sec_m[0] = {name = "host", node = str_n, required = true}
		any_sec_m[1] = {name = "port", node = num_n, required = true}
		any_sec_m[2] = {name = "tls", node = bool_n, required = true}
		append(&d.objects, rules.Object{members = any_sec_m, additional = str_n, keys = rules.NONE})
		sec_n := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
		root_m := make([]rules.Member, 2)
		root_m[0] = {name = "app", node = str_n, required = true}
		root_m[1] = {name = "version", node = num_n, required = true}
		append(&d.objects, rules.Object{members = root_m, additional = sec_n, keys = rules.NONE})
		root_n := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 1})
		d.root = root_n
		plan, cerr := check.compile(&d)
		if cerr.kind != .None {
			probe_fail("ini probe: compile plan failed: %v", cerr)
		}
		defer check.plan_destroy(&plan)
		c := Check_Case{src = src, plan = &plan}
		bench.run_with("check_sections", len(src), &c, bench_check, parity_check)
	}
}

main :: proc() {
	run_validate_group()
	run_build_group()
	run_find_scan_group()
	run_write_group()
	run_misc_group()
}
