package lua_probe

import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:formats/lua"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

// Benchmark probe for `stury:formats/lua` covering validate, DOM build, scan,
// typed unmarshal, document write (fast + sorted), byte-preserving edit/splice,
// records, and streaming schema check over deterministic synthetic Lua config inputs.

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

@(private = "file")
make_lua_fixture :: proc(n: int, include_comments: bool) -> []u8 {
	b := strings.builder_make(0, n * 64)
	if include_comments {
		strings.write_string(&b, "-- Generated Lua benchmark fixture\n")
	}
	strings.write_string(&b, "return {\n")
	for i in 0 ..< n {
		switch i & 3 {
		case 0:
			fmt.sbprintf(&b, "  svc_%05d_host = 'svc-%d.internal.example.com',\n", i, i)
		case 1:
			fmt.sbprintf(&b, "  svc_%05d_url = \"https://api.example.com/v1/items/%d\",\n", i, i)
		case 2:
			fmt.sbprintf(&b, "  svc_%05d_hex = 0x%x,\n", i, 1000 + i)
		case 3:
			if include_comments {
				fmt.sbprintf(&b, "  svc_%05d_port = %d, -- worker port\n", i, 8000 + (i % 1000))
			} else {
				fmt.sbprintf(&b, "  svc_%05d_port = %d,\n", i, 8000 + (i % 1000))
			}
		}
	}
	strings.write_string(&b, "}\n")
	return transmute([]u8)strings.to_string(b)
}

Validate_Case :: struct { src: []u8 }

@(private = "file")
bench_validate :: proc(c: ^Validate_Case) -> u64 {
	if err := lua.validate(c.src, .Lua, {}, context.allocator); err != nil {
		probe_fail("lua probe: validate failed: %v", err)
	}
	return u64(len(c.src)) * 31 + 1
}

@(private = "file")
parity_validate :: proc(c: ^Validate_Case) -> string {
	err := lua.validate(c.src, .Lua, {}, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

@(private = "file")
run_validate_group :: proc() {
	if !bench.selected("validate_flat", "validate_commented") { return }
	if bench.selected("validate_flat") {
		src := make_lua_fixture(8000, false)
		defer delete(src)
		c := Validate_Case{src = src}
		bench.run_with("validate_flat", len(src), &c, bench_validate, parity_validate)
	}
	if bench.selected("validate_commented") {
		src := make_lua_fixture(8000, true)
		defer delete(src)
		c := Validate_Case{src = src}
		bench.run_with("validate_commented", len(src), &c, bench_validate, parity_validate)
	}
}

Build_Case :: struct { src: []u8 }

@(private = "file")
bench_build :: proc(c: ^Build_Case) -> u64 {
	doc, err := lua.build(c.src, .Lua, {}, context.allocator)
	if err != nil {
		probe_fail("lua probe: build failed: %v", err)
	}
	defer tape.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + u64(len(doc.facts)) * 17 + 1
}

@(private = "file")
parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := lua.build(c.src, .Lua, {}, context.allocator)
	if err != nil {
		probe_fail("lua probe: build parity failed: %v", err)
	}
	defer tape.destroy(&doc)
	return fmt.tprintf("nodes=%d facts=%d", len(doc.nodes), len(doc.facts))
}

@(private = "file")
run_build_group :: proc() {
	if !bench.selected("build_flat", "build_commented") { return }
	if bench.selected("build_flat") {
		src := make_lua_fixture(8000, false)
		defer delete(src)
		c := Build_Case{src = src}
		bench.run_with("build_flat", len(src), &c, bench_build, parity_build)
	}
	if bench.selected("build_commented") {
		src := make_lua_fixture(8000, true)
		defer delete(src)
		c := Build_Case{src = src}
		bench.run_with("build_commented", len(src), &c, bench_build, parity_build)
	}
}

Scan_Case :: struct {
	src:    []u8,
	demand: ^tape.Demand,
}

@(private = "file")
bench_scan :: proc(c: ^Scan_Case) -> u64 {
	doc, err := lua.scan(c.src, c.demand, .Lua, {}, {}, context.allocator)
	if err != nil {
		probe_fail("lua probe: scan failed: %v", err)
	}
	defer tape.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + 1
}

@(private = "file")
parity_scan :: proc(c: ^Scan_Case) -> string {
	doc, err := lua.scan(c.src, c.demand, .Lua, {}, {}, context.allocator)
	if err != nil {
		probe_fail("lua probe: scan parity failed: %v", err)
	}
	defer tape.destroy(&doc)
	return fmt.tprintf("nodes=%d", len(doc.nodes))
}

@(private = "file")
run_scan_group :: proc() {
	if !bench.selected("scan_three") { return }
	src := make_lua_fixture(8000, false)
	defer delete(src)
	p1 := [1]tape.Step{tape.Name("svc_00000_host")}
	p2 := [1]tape.Step{tape.Name("svc_04000_host")}
	p3 := [1]tape.Step{tape.Name("svc_07996_host")}
	paths := [3][]tape.Step{p1[:], p2[:], p3[:]}
	demand, derr := tape.demand_of(paths[:], allocator = context.allocator)
	if derr != nil {
		probe_fail("lua probe: demand_of failed: %v", derr)
	}
	defer tape.destroy(&demand)
	c := Scan_Case{src = src, demand = &demand}
	bench.run_with("scan_three", len(src), &c, bench_scan, parity_scan)
}

Write_Case :: struct {
	doc:  ^tape.Document,
	opts: lua.Write_Options,
}

@(private = "file")
bench_write :: proc(c: ^Write_Case) -> u64 {
	out, _, err := lua.write(c.doc, .Lua, c.opts, context.allocator)
	if err != nil {
		probe_fail("lua probe: write failed: %v", err)
	}
	defer delete(out)
	return bytes_checksum(out)
}

@(private = "file")
parity_write :: proc(c: ^Write_Case) -> string {
	out, _, err := lua.write(c.doc, .Lua, c.opts, context.allocator)
	if err != nil {
		probe_fail("lua probe: write parity failed: %v", err)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d csum=%d", len(out), bytes_checksum(out))
}

@(private = "file")
run_write_group :: proc() {
	if !bench.selected("write_fast", "write_sorted") { return }
	src := make_lua_fixture(8000, false)
	defer delete(src)
	doc, err := lua.build(src, .Lua, {}, context.allocator)
	if err != nil {
		probe_fail("lua probe: setup build failed: %v", err)
	}
	defer tape.destroy(&doc)
	if bench.selected("write_fast") {
		c := Write_Case{doc = &doc, opts = {indent = 2}}
		bench.run_with("write_fast", len(src), &c, bench_write, parity_write)
	}
	if bench.selected("write_sorted") {
		c := Write_Case{doc = &doc, opts = {indent = 2, sort_keys = true}}
		bench.run_with("write_sorted", len(src), &c, bench_write, parity_write)
	}
}

Edit_Case :: struct { doc: ^tape.Document }

@(private = "file")
bench_edit :: proc(c: ^Edit_Case) -> u64 {
	ov: lua.Overlay
	if err := lua.edit_init(&ov, c.doc, context.allocator); err != nil {
		probe_fail("lua probe: edit_init failed: %v", err)
	}
	defer lua.edit_destroy(&ov)
	if _, err := edit.set_path(&ov, {tape.Name("svc_00500_host")}, edit.val_string("updated.internal")); err != nil {
		probe_fail("lua probe: set_path failed: %v", err)
	}
	res, cerr := lua.commit(&ov, .Lua, {}, context.allocator)
	if cerr != nil {
		probe_fail("lua probe: commit failed: %v", cerr)
	}
	defer edit.destroy_commit_result(&res)
	return bytes_checksum(res.bytes)
}

@(private = "file")
parity_edit :: proc(c: ^Edit_Case) -> string {
	ov: lua.Overlay
	_ = lua.edit_init(&ov, c.doc, context.allocator)
	defer lua.edit_destroy(&ov)
	_, _ = edit.set_path(&ov, {tape.Name("svc_00500_host")}, edit.val_string("updated.internal"))
	res, cerr := lua.commit(&ov, .Lua, {}, context.allocator)
	if cerr != nil {
		probe_fail("lua probe: edit parity failed: %v", cerr)
	}
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d splices=%d", len(res.bytes), len(res.splices))
}

App_Config :: struct {
	host: string `lua:"svc_00000_host"`,
	url:  string `lua:"svc_00001_url"`,
	hex:  i64    `lua:"svc_00002_hex"`,
	port: i64    `lua:"svc_00003_port"`,
}

Typed_Case :: struct { src: []u8 }

@(private = "file")
bench_unmarshal :: proc(c: ^Typed_Case) -> u64 {
	cfg: App_Config
	if err := lua.unmarshal(c.src, &cfg, .Lua, {}, {}, context.allocator); err != nil {
		probe_fail("lua probe: unmarshal failed: %v", err)
	}
	return u64(len(cfg.host) + len(cfg.url)) + u64(cfg.hex) + u64(cfg.port) + 1
}

@(private = "file")
parity_unmarshal :: proc(c: ^Typed_Case) -> string {
	cfg: App_Config
	if err := lua.unmarshal(c.src, &cfg, .Lua, {}, {}, context.allocator); err != nil {
		probe_fail("lua probe: unmarshal parity failed: %v", err)
	}
	return fmt.tprintf("host=%s port=%d", cfg.host, cfg.port)
}

@(private = "file")
bench_records :: proc(c: ^Validate_Case) -> u64 {
	r := lua.records_open(c.src, .Members, .Lua, {}, nil)
	defer tape.destroy(&r)
	recs: [64]tape.Record
	for {
		_ = lua.records_validate(&r, recs[:])
		if r.at == .Done { break }
	}
	if r.err != nil {
		probe_fail("lua probe: records failed: %v", r.err)
	}
	return r.index + 1
}

@(private = "file")
parity_records :: proc(c: ^Validate_Case) -> string {
	r := lua.records_open(c.src, .Members, .Lua, {}, nil)
	defer tape.destroy(&r)
	recs: [64]tape.Record
	for {
		_ = lua.records_validate(&r, recs[:])
		if r.at == .Done { break }
	}
	return fmt.tprintf("count=%d err=%v", r.index, r.err == nil)
}

Check_Case :: struct {
	src:  []u8,
	plan: ^check.Plan,
}

@(private = "file")
bench_check :: proc(c: ^Check_Case) -> u64 {
	res := lua.check(c.src, c.plan, .Lua, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	if !res.valid || res.err.kind != .None {
		probe_fail("lua probe: check failed: %v", res)
	}
	return u64(len(c.src)) * 17 + 1
}

@(private = "file")
parity_check :: proc(c: ^Check_Case) -> string {
	res := lua.check(c.src, c.plan, .Lua, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	return fmt.tprintf("valid=%v", res.valid)
}

@(private = "file")
run_misc_group :: proc() {
	if !bench.selected("edit_inplace", "unmarshal_head", "records_members", "check_flat") { return }
	if bench.selected("edit_inplace") {
		src := make_lua_fixture(2000, true)
		defer delete(src)
		doc, err := lua.build(src, .Lua, {}, context.allocator)
		if err != nil { probe_fail("lua probe: edit setup build failed: %v", err) }
		defer tape.destroy(&doc)
		c := Edit_Case{doc = &doc}
		bench.run_with("edit_inplace", len(src), &c, bench_edit, parity_edit)
	}
	if bench.selected("unmarshal_head") {
		src := make_lua_fixture(1000, false)
		defer delete(src)
		c := Typed_Case{src = src}
		bench.run_with("unmarshal_head", len(src), &c, bench_unmarshal, parity_unmarshal)
	}
	if bench.selected("records_members") {
		src := make_lua_fixture(8000, false)
		defer delete(src)
		c := Validate_Case{src = src}
		bench.run_with("records_members", len(src), &c, bench_records, parity_records)
	}
	if bench.selected("check_flat") {
		src := make_lua_fixture(4000, false)
		defer delete(src)
		d: rules.Description
		d.allocator = context.allocator
		defer rules.description_destroy(&d)
		any_n := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.String, .Number}, array = -1, object = -1})
		members := make([]rules.Member, 2)
		members[0] = {name = "svc_00000_host", node = any_n, required = true}
		members[1] = {name = "svc_00003_port", node = any_n, required = true}
		append(&d.objects, rules.Object{members = members, additional = any_n, keys = rules.NONE})
		d.root = rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})
		plan, cerr := check.compile(&d)
		if cerr.kind != .None { probe_fail("lua probe: compile plan failed: %v", cerr) }
		defer check.plan_destroy(&plan)
		c := Check_Case{src = src, plan = &plan}
		bench.run_with("check_flat", len(src), &c, bench_check, parity_check)
	}
}

main :: proc() {
	run_validate_group()
	run_build_group()
	run_scan_group()
	run_write_group()
	run_misc_group()
}
