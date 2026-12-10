package dotenv_probe

import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:formats/dotenv"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

// Benchmark probe for `stury:formats/dotenv` covering validate, DOM build, find/scan,
// typed unmarshal/marshal, document write (fast + sorted), byte-preserving edit/splice,
// records, and streaming schema check over deterministic synthetic `.env` inputs.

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

// Generates a realistic large `.env` payload (`n` entries) with bare, single-quoted,
// double-quoted (with escapes), `export `, and comment lines.
@(private = "file")
make_dotenv_fixture :: proc(n: int, include_comments: bool) -> []u8 {
	b := strings.builder_make(0, n * 48)
	if include_comments {
		strings.write_string(&b, "# Generated dotenv benchmark fixture\n")
	}
	for i in 0 ..< n {
		switch i & 3 {
		case 0:
			fmt.sbprintf(&b, "SERVICE_%05d_HOST=svc-%d.internal.example.com\n", i, i)
		case 1:
			fmt.sbprintf(&b, "export SERVICE_%05d_URL=\"https://api.example.com/v1/items/%d?token=abc\\ndef\"\n", i, i)
		case 2:
			fmt.sbprintf(&b, "SERVICE_%05d_KEY='pk_live_%08d_secret'\n", i, i * 7919)
		case 3:
			if include_comments {
				fmt.sbprintf(&b, "SERVICE_%05d_PORT=%d # worker port\n", i, 8000 + (i % 1000))
			} else {
				fmt.sbprintf(&b, "SERVICE_%05d_PORT=%d\n", i, 8000 + (i % 1000))
			}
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
	if err := dotenv.validate(c.src, .Dotenv, {}, context.allocator); err != nil {
		probe_fail("dotenv probe: validate failed: %v", err)
	}
	return u64(len(c.src)) * 31 + 1
}

@(private = "file")
parity_validate :: proc(c: ^Validate_Case) -> string {
	err := dotenv.validate(c.src, .Dotenv, {}, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

@(private = "file")
run_validate_group :: proc() {
	if !bench.selected("validate_flat", "validate_commented") {
		return
	}
	if bench.selected("validate_flat") {
		src := make_dotenv_fixture(16000, false)
		defer delete(src)
		c := Validate_Case{src = src}
		bench.run_with("validate_flat", len(src), &c, bench_validate, parity_validate)
	}
	if bench.selected("validate_commented") {
		src := make_dotenv_fixture(16000, true)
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
	doc, err := dotenv.build(c.src, .Dotenv, {}, context.allocator)
	if err != nil {
		probe_fail("dotenv probe: build failed: %v", err)
	}
	defer dotenv.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + u64(len(doc.facts)) * 17 + 1
}

@(private = "file")
parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := dotenv.build(c.src, .Dotenv, {}, context.allocator)
	if err != nil {
		probe_fail("dotenv probe: build parity failed: %v", err)
	}
	defer dotenv.destroy(&doc)
	return fmt.tprintf("nodes=%d facts=%d", len(doc.nodes), len(doc.facts))
}

@(private = "file")
run_build_group :: proc() {
	if !bench.selected("build_flat", "build_commented") {
		return
	}
	if bench.selected("build_flat") {
		src := make_dotenv_fixture(16000, false)
		defer delete(src)
		c := Build_Case{src = src}
		bench.run_with("build_flat", len(src), &c, bench_build, parity_build)
	}
	if bench.selected("build_commented") {
		src := make_dotenv_fixture(16000, true)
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
	path: [1]tape.Step,
	stop: bool,
}

@(private = "file")
bench_find :: proc(c: ^Find_Case) -> u64 {
	opts := tape.Options{dups = .First if c.stop else .Default}
	ans, err := dotenv.find(c.src, c.path[:], .Dotenv, {stop_early = c.stop}, opts, context.allocator)
	if err != nil || ans.outcome != .Found {
		probe_fail("dotenv probe: find failed: %v", err)
	}
	return u64(ans.lo) * 31 + u64(ans.hi) + 1
}

@(private = "file")
parity_find :: proc(c: ^Find_Case) -> string {
	opts := tape.Options{dups = .First if c.stop else .Default}
	ans, err := dotenv.find(c.src, c.path[:], .Dotenv, {stop_early = c.stop}, opts, context.allocator)
	if err != nil {
		probe_fail("dotenv probe: find parity failed: %v", err)
	}
	return fmt.tprintf("out=%v lo=%d hi=%d", ans.outcome, ans.lo, ans.hi)
}

Scan_Case :: struct {
	src:    []u8,
	demand: ^tape.Demand,
}

@(private = "file")
bench_scan :: proc(c: ^Scan_Case) -> u64 {
	doc, err := dotenv.scan(c.src, c.demand, .Dotenv, {}, {}, context.allocator)
	if err != nil {
		probe_fail("dotenv probe: scan failed: %v", err)
	}
	defer dotenv.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + 1
}

@(private = "file")
parity_scan :: proc(c: ^Scan_Case) -> string {
	doc, err := dotenv.scan(c.src, c.demand, .Dotenv, {}, {}, context.allocator)
	if err != nil {
		probe_fail("dotenv probe: scan parity failed: %v", err)
	}
	defer dotenv.destroy(&doc)
	return fmt.tprintf("nodes=%d", len(doc.nodes))
}

@(private = "file")
run_find_scan_group :: proc() {
	if !bench.selected("find_early", "find_late", "scan_three") {
		return
	}
	src := make_dotenv_fixture(16000, false)
	defer delete(src)
	if bench.selected("find_early") {
		c := Find_Case{src = src, path = {tape.Name("SERVICE_00004_HOST")}, stop = true}
		bench.run_with("find_early", len(src), &c, bench_find, parity_find)
	}
	if bench.selected("find_late") {
		c := Find_Case{src = src, path = {tape.Name("SERVICE_15996_HOST")}, stop = false}
		bench.run_with("find_late", len(src), &c, bench_find, parity_find)
	}
	if bench.selected("scan_three") {
		p1 := [1]tape.Step{tape.Name("SERVICE_00000_HOST")}
		p2 := [1]tape.Step{tape.Name("SERVICE_08000_HOST")}
		p3 := [1]tape.Step{tape.Name("SERVICE_15996_HOST")}
		paths := [3][]tape.Step{p1[:], p2[:], p3[:]}
		demand, derr := dotenv.demand_of(paths[:], allocator = context.allocator)
		if derr != nil {
			probe_fail("dotenv probe: demand_of failed: %v", derr)
		}
		defer dotenv.destroy(&demand)
		c := Scan_Case{src = src, demand = &demand}
		bench.run_with("scan_three", len(src), &c, bench_scan, parity_scan)
	}
}

// ---------------------------------------------------------------------------
// Group 4: Write (fast + sorted)
// ---------------------------------------------------------------------------

Write_Case :: struct {
	doc:  ^tape.Document,
	opts: dotenv.Write_Options,
}

@(private = "file")
bench_write :: proc(c: ^Write_Case) -> u64 {
	out, _, err := dotenv.write(c.doc, .Dotenv, c.opts, context.allocator)
	if err != nil {
		probe_fail("dotenv probe: write failed: %v", err)
	}
	defer delete(out)
	return bytes_checksum(out)
}

@(private = "file")
parity_write :: proc(c: ^Write_Case) -> string {
	out, _, err := dotenv.write(c.doc, .Dotenv, c.opts, context.allocator)
	if err != nil {
		probe_fail("dotenv probe: write parity failed: %v", err)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d csum=%d", len(out), bytes_checksum(out))
}

@(private = "file")
run_write_group :: proc() {
	if !bench.selected("write_fast", "write_sorted") {
		return
	}
	src := make_dotenv_fixture(16000, false)
	defer delete(src)
	doc, err := dotenv.build(src, .Dotenv, {}, context.allocator)
	if err != nil {
		probe_fail("dotenv probe: setup build failed: %v", err)
	}
	defer dotenv.destroy(&doc)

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
	ov: dotenv.Overlay
	if err := dotenv.edit_init(&ov, c.doc, context.allocator); err != nil {
		probe_fail("dotenv probe: edit_init failed: %v", err)
	}
	defer dotenv.edit_destroy(&ov)
	if _, err := edit.set_path(&ov, {tape.Name("SERVICE_00500_HOST")}, edit.val_string("updated.internal")); err != nil {
		probe_fail("dotenv probe: set_path failed: %v", err)
	}
	res, cerr := dotenv.commit(&ov, .Dotenv, {}, context.allocator)
	if cerr != nil {
		probe_fail("dotenv probe: commit failed: %v", cerr)
	}
	defer edit.destroy_commit_result(&res)
	return bytes_checksum(res.bytes)
}

@(private = "file")
parity_edit :: proc(c: ^Edit_Case) -> string {
	ov: dotenv.Overlay
	_ = dotenv.edit_init(&ov, c.doc, context.allocator)
	defer dotenv.edit_destroy(&ov)
	_, _ = edit.set_path(&ov, {tape.Name("SERVICE_00500_HOST")}, edit.val_string("updated.internal"))
	res, cerr := dotenv.commit(&ov, .Dotenv, {}, context.allocator)
	if cerr != nil {
		probe_fail("dotenv probe: edit parity failed: %v", cerr)
	}
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d splices=%d", len(res.bytes), len(res.splices))
}

App_Config :: struct {
	host:   string `dotenv:"SERVICE_00000_HOST"`,
	url:    string `dotenv:"SERVICE_00001_URL"`,
	key:    string `dotenv:"SERVICE_00002_KEY"`,
	port:   string `dotenv:"SERVICE_00003_PORT"`,
	host_b: string `dotenv:"SERVICE_00004_HOST"`,
}

Typed_Case :: struct {
	src: []u8,
	val: App_Config,
}

@(private = "file")
bench_unmarshal :: proc(c: ^Typed_Case) -> u64 {
	cfg: App_Config
	if err := dotenv.unmarshal(c.src, &cfg, .Dotenv, {}, {}, context.allocator); err != nil {
		probe_fail("dotenv probe: unmarshal failed: %v", err)
	}
	defer delete(cfg.url)
	return u64(len(cfg.host) + len(cfg.url) + len(cfg.key) + len(cfg.port) + len(cfg.host_b)) + 1
}

@(private = "file")
parity_unmarshal :: proc(c: ^Typed_Case) -> string {
	cfg: App_Config
	if err := dotenv.unmarshal(c.src, &cfg, .Dotenv, {}, {}, context.allocator); err != nil {
		probe_fail("dotenv probe: unmarshal parity failed: %v", err)
	}
	defer delete(cfg.url)
	return fmt.tprintf("host=%s port=%s", cfg.host, cfg.port)
}

@(private = "file")
bench_records :: proc(c: ^Validate_Case) -> u64 {
	r := dotenv.records_open(c.src, .Members, .Dotenv, {}, nil)
	defer dotenv.destroy(&r)
	recs: [64]tape.Record
	for {
		_ = dotenv.records_validate(&r, recs[:])
		if r.at == .Done {
			break
		}
	}
	if r.err != nil {
		probe_fail("dotenv probe: records failed: %v", r.err)
	}
	return r.index + 1
}

@(private = "file")
parity_records :: proc(c: ^Validate_Case) -> string {
	r := dotenv.records_open(c.src, .Members, .Dotenv, {}, nil)
	defer dotenv.destroy(&r)
	recs: [64]tape.Record
	for {
		_ = dotenv.records_validate(&r, recs[:])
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
	res := dotenv.check(c.src, c.plan, .Dotenv, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	if !res.valid || res.err.kind != .None {
		probe_fail("dotenv probe: check failed: %v", res)
	}
	return u64(len(c.src)) * 17 + 1
}

@(private = "file")
parity_check :: proc(c: ^Check_Case) -> string {
	res := dotenv.check(c.src, c.plan, .Dotenv, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	return fmt.tprintf("valid=%v", res.valid)
}

@(private = "file")
run_misc_group :: proc() {
	if !bench.selected("edit_inplace", "unmarshal_head", "records_members", "check_flat") {
		return
	}
	if bench.selected("edit_inplace") {
		src := make_dotenv_fixture(2000, true)
		defer delete(src)
		doc, err := dotenv.build(src, .Dotenv, {}, context.allocator)
		if err != nil {
			probe_fail("dotenv probe: edit setup build failed: %v", err)
		}
		defer dotenv.destroy(&doc)
		c := Edit_Case{doc = &doc}
		bench.run_with("edit_inplace", len(src), &c, bench_edit, parity_edit)
	}
	if bench.selected("unmarshal_head") {
		src := make_dotenv_fixture(1000, false)
		defer delete(src)
		c := Typed_Case{src = src}
		bench.run_with("unmarshal_head", len(src), &c, bench_unmarshal, parity_unmarshal)
	}
	if bench.selected("records_members") {
		src := make_dotenv_fixture(16000, false)
		defer delete(src)
		c := Validate_Case{src = src}
		bench.run_with("records_members", len(src), &c, bench_records, parity_records)
	}
	if bench.selected("check_flat") {
		src := make_dotenv_fixture(4000, false)
		defer delete(src)
		d: rules.Description
		d.allocator = context.allocator
		defer rules.description_destroy(&d)
		str_n := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.String}, array = -1, object = -1})
		members := make([]rules.Member, 2)
		members[0] = {name = "SERVICE_00000_HOST", node = str_n, required = true}
		members[1] = {name = "SERVICE_00003_PORT", node = str_n, required = true}
		append(&d.objects, rules.Object{members = members, additional = str_n, keys = rules.NONE})
		root_n := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
		d.root = root_n
		plan, cerr := check.compile(&d)
		if cerr.kind != .None {
			probe_fail("dotenv probe: compile plan failed: %v", cerr)
		}
		defer check.plan_destroy(&plan)
		c := Check_Case{src = src, plan = &plan}
		bench.run_with("check_flat", len(src), &c, bench_check, parity_check)
	}
}

main :: proc() {
	run_validate_group()
	run_build_group()
	run_find_scan_group()
	run_write_group()
	run_misc_group()
}
