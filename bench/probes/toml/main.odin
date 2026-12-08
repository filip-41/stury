package toml_probe

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import bench "bench:harness"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import "stury:formats/toml"

// Root TOML benchmark probe covering validate, DOM build/read, find/scan, typed unmarshal/marshal,
// document write, byte-preserving edit/splice, records, and streaming schema check across
// `logs.toml`, `natural/uv-lock-airflow.toml`, `natural/cargo-lock-zed.toml`, and `natural/pyproject-airflow.toml`.
//
// Each group and fixture is guarded by `bench.selected(...)` so `--only` loads only the fixtures its cases need,
// and frees each group's memory before moving to the next.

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
		probe_fail("toml probe: cannot read %s: %v", path, err)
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
// Group 1: Validate
// ---------------------------------------------------------------------------

Validate_Case :: struct {
	src:  []u8,
	spec: toml.Spec,
}

bench_validate :: proc(c: ^Validate_Case) -> u64 {
	err := toml.validate(c.src, c.spec, {}, context.allocator)
	if err != nil {
		probe_fail("toml probe: validate failed: %v", err)
	}
	return u64(len(c.src)) * 31 + u64(c.spec) + 1
}

parity_validate :: proc(c: ^Validate_Case) -> string {
	err := toml.validate(c.src, c.spec, {}, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

run_validate_one :: proc(name, fixtures, rel: string, spec: toml.Spec) {
	if !bench.selected(name) {
		return
	}
	src := read_fixture(fixtures, rel)
	defer delete(src)
	c := Validate_Case{src = src, spec = spec}
	bench.run_with(name, len(src), &c, bench_validate, parity_validate)
}

run_validate_group :: proc(fixtures: string) {
	if !bench.selected(
		"validate_logs", "validate_uv_lock", "validate_uv_lock_11",
		"validate_cargo_lock", "validate_pyproject",
	) {
		return
	}
	run_validate_one("validate_logs", fixtures, "logs.toml", .Toml_1_0)
	if bench.selected("validate_uv_lock", "validate_uv_lock_11") {
		src := read_fixture(fixtures, "natural/uv-lock-airflow.toml")
		defer delete(src)
		c10 := Validate_Case{src = src, spec = .Toml_1_0}
		bench.run_with("validate_uv_lock", len(src), &c10, bench_validate, parity_validate)
		c11 := Validate_Case{src = src, spec = .Toml_1_1}
		bench.run_with("validate_uv_lock_11", len(src), &c11, bench_validate, parity_validate)
	}
	run_validate_one("validate_cargo_lock", fixtures, "natural/cargo-lock-zed.toml", .Toml_1_0)
	run_validate_one("validate_pyproject", fixtures, "natural/pyproject-airflow.toml", .Toml_1_0)
}

// ---------------------------------------------------------------------------
// Group 2: DOM Build & Read
// ---------------------------------------------------------------------------

Build_Case :: struct {
	src:  []u8,
	spec: toml.Spec,
}

bench_build :: proc(c: ^Build_Case) -> u64 {
	doc, err := toml.build(c.src, c.spec, {}, context.allocator)
	if err != nil {
		probe_fail("toml probe: build failed: %v", err)
	}
	defer toml.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + u64(len(doc.facts)) * 17 + doc.root_close + 1
}

parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := toml.build(c.src, c.spec, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer toml.destroy(&doc)
	return fmt.tprintf("nodes=%d facts=%d root_close=%d", len(doc.nodes), len(doc.facts), doc.root_close)
}

Doc_Read_Case :: struct {
	doc:     tape.Document,
	arr:     tape.Node_Index,
	src_len: int,
}

bench_read_logs :: proc(c: ^Doc_Read_Case) -> u64 {
	rd := toml.Reader{doc = &c.doc}
	arr_it, p, err := toml.children(rd, c.arr, context.allocator)
	if err != nil || p != .Found {
		probe_fail("toml probe: read_logs children failed: p=%v err=%v", p, err)
	}
	defer tape.destroy_children(&arr_it)

	buf: [512]u8
	entries: u64
	num_sum: u64
	text_len: u64
	for {
		_, elem, ep := toml.next_child(rd, &arr_it)
		if ep != .Found {
			break
		}
		entries += 1
		obj_it, op, oerr := toml.children(rd, elem, context.allocator)
		if oerr != nil || op != .Found {
			probe_fail("toml probe: read_logs obj children failed: p=%v err=%v", op, oerr)
		}
		for {
			k, v, vp := toml.next_child(rd, &obj_it)
			if vp != .Found {
				break
			}
			if ks, kok := toml.node_text(&c.doc, k, buf[:]); kok {
				text_len += u64(len(ks))
			}
			node := c.doc.nodes[v]
			if node.kind == .Number {
				if num, nok := toml.node_number(&c.doc, v); nok {
					if num.kind == .Int {
						num_sum += num.bits
					} else if num.kind == .Float {
						num_sum += u64(i64(transmute(f64)num.bits))
					}
				}
			} else if node.kind == .String {
				if vs, vok := toml.node_text(&c.doc, v, buf[:]); vok {
					text_len += u64(len(vs))
				}
			}
		}
		tape.destroy_children(&obj_it)
	}
	return entries * 31 + num_sum * 17 + text_len + 1
}

parity_read_logs :: proc(c: ^Doc_Read_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_read_logs(c))
}

bench_key_logs :: proc(c: ^Doc_Read_Case) -> u64 {
	rd := toml.Reader{doc = &c.doc}
	arr_it, p, err := toml.children(rd, c.arr, context.allocator)
	if err != nil || p != .Found {
		probe_fail("toml probe: key_logs children failed: p=%v err=%v", p, err)
	}
	defer tape.destroy_children(&arr_it)

	buf: [128]u8
	entries: u64
	status_sum: u64
	bytes_sum: u64
	id_len: u64
	for {
		_, elem, ep := toml.next_child(rd, &arr_it)
		if ep != .Found {
			break
		}
		entries += 1
		if sn, sp := toml.member(rd, elem, "status"); sp == .Found {
			if num, ok := toml.node_number(&c.doc, sn); ok {
				status_sum += num.bits
			}
		}
		if bn, bp := toml.member(rd, elem, "bytes"); bp == .Found {
			if num, ok := toml.node_number(&c.doc, bn); ok {
				bytes_sum += num.bits
			}
		}
		if dn, dp := toml.member(rd, elem, "duration_ms"); dp == .Found {
			if num, ok := toml.node_number(&c.doc, dn); ok {
				bytes_sum += u64(i64(transmute(f64)num.bits))
			}
		}
		if idn, idp := toml.member(rd, elem, "id"); idp == .Found {
			if s, ok := toml.node_text(&c.doc, idn, buf[:]); ok {
				id_len += u64(len(s))
			}
		}
	}
	return entries * 31 + status_sum * 17 + bytes_sum * 7 + id_len + 1
}

parity_key_logs :: proc(c: ^Doc_Read_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_key_logs(c))
}

run_build_one :: proc(name, fixtures, rel: string, spec: toml.Spec) {
	if !bench.selected(name) {
		return
	}
	src := read_fixture(fixtures, rel)
	defer delete(src)
	c := Build_Case{src = src, spec = spec}
	bench.run_with(name, len(src), &c, bench_build, parity_build)
}

run_build_group :: proc(fixtures: string) {
	if !bench.selected(
		"build_logs", "build_uv_lock", "build_cargo_lock", "build_pyproject",
		"read_logs", "key_logs",
	) {
		return
	}
	if bench.selected("build_logs", "read_logs", "key_logs") {
		src := read_fixture(fixtures, "logs.toml")
		defer delete(src)
		c := Build_Case{src = src, spec = .Toml_1_0}
		bench.run_with("build_logs", len(src), &c, bench_build, parity_build)

		if bench.selected("read_logs", "key_logs") {
			doc, err := toml.build(src, .Toml_1_0, {}, context.allocator)
			if err != nil {
				probe_fail("toml probe: build logs for read/key failed: %v", err)
			}
			defer toml.destroy(&doc)
			logs_arr, p := toml.member(toml.Reader{doc = &doc}, toml.ROOT, "logs")
			if p != .Found {
				probe_fail("toml probe: logs.toml missing root.logs")
			}
			rc := Doc_Read_Case{doc = doc, arr = logs_arr, src_len = len(src)}
			bench.run_with("read_logs", len(src), &rc, bench_read_logs, parity_read_logs)
			bench.run_with("key_logs", len(src), &rc, bench_key_logs, parity_key_logs)
		}
	}
	run_build_one("build_uv_lock", fixtures, "natural/uv-lock-airflow.toml", .Toml_1_0)
	run_build_one("build_cargo_lock", fixtures, "natural/cargo-lock-zed.toml", .Toml_1_0)
	run_build_one("build_pyproject", fixtures, "natural/pyproject-airflow.toml", .Toml_1_0)
}

// ---------------------------------------------------------------------------
// Group 3: Find & Scan
// ---------------------------------------------------------------------------

Find_Case :: struct {
	src:      []u8,
	path:     []tape.Step,
	read:     tape.Read_Options,
	opts:     toml.Options,
	expected: tape.Presence,
}

bench_find :: proc(c: ^Find_Case) -> u64 {
	ans, err := toml.find(c.src, c.path, .Toml_1_0, c.read, c.opts, context.allocator)
	if err != nil || ans.outcome != c.expected {
		probe_fail("toml probe: find failed: err=%v outcome=%v want=%v", err, ans.outcome, c.expected)
	}
	return ans.lo * 31 + ans.hi * 17 + u64(ans.outcome) * 7 + u64(ans.kind) + 1
}

parity_find :: proc(c: ^Find_Case) -> string {
	ans, err := toml.find(c.src, c.path, .Toml_1_0, c.read, c.opts, context.allocator)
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
	doc, err := toml.scan(c.src, &c.demand, .Toml_1_0, {}, {}, context.allocator)
	if err != nil {
		probe_fail("toml probe: scan failed: %v", err)
	}
	defer toml.destroy(&doc)
	rd := toml.Reader{doc = &doc}
	ans_total: u64
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			node, p, ok := toml.answer(rd, pi, k)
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
	doc, err := toml.scan(c.src, &c.demand, .Toml_1_0, {}, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer toml.destroy(&doc)
	rd := toml.Reader{doc = &doc}
	found := 0
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			_, p, ok := toml.answer(rd, pi, k)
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
	dem, derr := toml.demand_of(paths, allocator = context.allocator)
	if derr != nil {
		probe_fail("toml probe: demand_of %s failed: %v", name, derr)
	}
	defer toml.destroy(&dem)
	c := Scan_Case{src = src, demand = dem}
	bench.run_with(name, len(src), &c, bench_scan, parity_scan)
}

run_find_scan_group :: proc(fixtures: string) {
	if !bench.selected(
		"find_logs_first_stop", "find_logs_last", "find_logs_absent",
		"find_cargo_last", "find_pyproject_name",
		"scan_logs_id", "scan_logs_five", "scan_uv_names", "scan_cargo_names",
	) {
		return
	}
	if bench.selected("find_logs_first_stop", "find_logs_last", "find_logs_absent", "scan_logs_id", "scan_logs_five") {
		logs := read_fixture(fixtures, "logs.toml")
		defer delete(logs)

		p_first := [3]tape.Step{tape.Name("logs"), tape.Index(0), tape.Name("id")}
		p_last := [3]tape.Step{tape.Name("logs"), tape.Index(-1), tape.Name("id")}
		p_absent := [1]tape.Step{tape.Name("no_such_table")}
		c_first := Find_Case{src = logs, path = p_first[:], read = {stop_early = true}, opts = {dups = .First}, expected = .Found}
		c_last := Find_Case{src = logs, path = p_last[:], expected = .Found}
		c_absent := Find_Case{src = logs, path = p_absent[:], expected = .Missing}
		bench.run_with("find_logs_first_stop", len(logs), &c_first, bench_find, parity_find)
		bench.run_with("find_logs_last", len(logs), &c_last, bench_find, parity_find)
		bench.run_with("find_logs_absent", len(logs), &c_absent, bench_find, parity_find)

		p_id := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("id")}
		p_ts := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("ts")}
		p_level := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("level")}
		p_service := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("service")}
		p_status := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("status")}
		p_bytes := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("bytes")}
		run_scan_one("scan_logs_id", logs, [][]tape.Step{p_id[:]})
		run_scan_one("scan_logs_five", logs, [][]tape.Step{p_ts[:], p_level[:], p_service[:], p_status[:], p_bytes[:]})
	}
	if bench.selected("find_cargo_last", "scan_cargo_names") {
		cargo := read_fixture(fixtures, "natural/cargo-lock-zed.toml")
		defer delete(cargo)
		p_last := [3]tape.Step{tape.Name("package"), tape.Index(-1), tape.Name("name")}
		c_last := Find_Case{src = cargo, path = p_last[:], expected = .Found}
		bench.run_with("find_cargo_last", len(cargo), &c_last, bench_find, parity_find)

		p_names := [3]tape.Step{tape.Name("package"), tape.All{}, tape.Name("name")}
		p_vers := [3]tape.Step{tape.Name("package"), tape.All{}, tape.Name("version")}
		run_scan_one("scan_cargo_names", cargo, [][]tape.Step{p_names[:], p_vers[:]})
	}
	if bench.selected("scan_uv_names") {
		uv := read_fixture(fixtures, "natural/uv-lock-airflow.toml")
		defer delete(uv)
		p_names := [3]tape.Step{tape.Name("package"), tape.All{}, tape.Name("name")}
		p_vers := [3]tape.Step{tape.Name("package"), tape.All{}, tape.Name("version")}
		run_scan_one("scan_uv_names", uv, [][]tape.Step{p_names[:], p_vers[:]})
	}
	if bench.selected("find_pyproject_name") {
		py := read_fixture(fixtures, "natural/pyproject-airflow.toml")
		defer delete(py)
		p := [2]tape.Step{tape.Name("project"), tape.Name("name")}
		c := Find_Case{src = py, path = p[:], expected = .Found}
		bench.run_with("find_pyproject_name", len(py), &c, bench_find, parity_find)
	}
}

// ---------------------------------------------------------------------------
// Group 4: Typed Unmarshal & Marshal
// ---------------------------------------------------------------------------

Logs_Entry :: struct {
	ts:          string `toml:"ts"`,
	level:       string `toml:"level"`,
	service:     string `toml:"service"`,
	msg:         string `toml:"msg"`,
	status:      i32    `toml:"status"`,
	bytes:       i64    `toml:"bytes"`,
	duration_ms: f64    `toml:"duration_ms"`,
	id:          string `toml:"id"`,
}

Logs_Doc :: struct {
	logs: []Logs_Entry `toml:"logs"`,
}

Cargo_Package :: struct {
	name:         string   `toml:"name"`,
	version:      string   `toml:"version"`,
	source:       string   `toml:"source"`,
	checksum:     string   `toml:"checksum"`,
	dependencies: []string `toml:"dependencies"`,
}

Cargo_Lock_Doc :: struct {
	version:  i64             `toml:"version"`,
	packages: []Cargo_Package `toml:"package"`,
}

Pyproject_Author :: struct {
	name:  string `toml:"name"`,
	email: string `toml:"email"`,
}

Pyproject_Project :: struct {
	name:            string             `toml:"name"`,
	description:     string             `toml:"description"`,
	license:         string             `toml:"license"`,
	requires_python: string             `toml:"requires-python"`,
	authors:         []Pyproject_Author `toml:"authors"`,
	keywords:        []string           `toml:"keywords"`,
	classifiers:     []string           `toml:"classifiers"`,
	dependencies:    []string           `toml:"dependencies"`,
}

Pyproject_Build :: struct {
	requires:      []string `toml:"requires"`,
	build_backend: string   `toml:"build-backend"`,
}

Pyproject_Doc :: struct {
	build_system: Pyproject_Build   `toml:"build-system"`,
	project:      Pyproject_Project `toml:"project"`,
}

Unmarshal_Case :: struct($T: typeid) {
	src:    []u8,
	plan:   ^toml.Plan,
	borrow: bool,
	arena:  ^mem.Dynamic_Arena,
	alloc:  runtime.Allocator,
}

unmarshal_tally :: proc(v: ^$T) -> (count, sum: u64) {
	when T == Logs_Doc {
		count = u64(len(v.logs))
		for e in v.logs {
			sum += u64(e.bytes) + u64(e.status) + u64(len(e.id))
		}
	} else when T == Cargo_Lock_Doc {
		count = u64(len(v.packages))
		for pkg in v.packages {
			sum += u64(len(pkg.name)) + u64(len(pkg.version)) + u64(len(pkg.dependencies))
		}
	} else when T == Pyproject_Doc {
		count = u64(len(v.project.classifiers)) + u64(len(v.project.dependencies))
		sum = u64(len(v.project.name)) + u64(len(v.build_system.requires)) + u64(len(v.project.keywords))
	}
	return
}

bench_unmarshal :: proc(c: ^Unmarshal_Case($T)) -> u64 {
	mem.dynamic_arena_reset(c.arena)
	val: T
	err := toml.unmarshal(c.src, &val, .Toml_1_0, {plan = c.plan, borrow_strings = c.borrow}, {}, c.alloc)
	if err != nil {
		probe_fail("toml probe: unmarshal failed: %v", err)
	}
	count, sum := unmarshal_tally(&val)
	mem.dynamic_arena_reset(c.arena)
	free_all(context.temp_allocator)
	return count * 31 + sum * 17 + 1
}

parity_unmarshal :: proc(c: ^Unmarshal_Case($T)) -> string {
	mem.dynamic_arena_reset(c.arena)
	val: T
	err := toml.unmarshal(c.src, &val, .Toml_1_0, {plan = c.plan, borrow_strings = c.borrow}, {}, c.alloc)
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
	plan:      ^toml.Plan,
	out_bytes: int,
}

bench_marshal :: proc(c: ^Marshal_Case($T)) -> u64 {
	text, err := toml.marshal(c.val, .Toml_1_0, {}, c.plan, context.allocator)
	if err != nil || len(text) == 0 {
		probe_fail("toml probe: marshal failed: err=%v len=%d", err, len(text))
	}
	defer delete(text)
	return bytes_checksum(text)
}

parity_marshal :: proc(c: ^Marshal_Case($T)) -> string {
	text, err := toml.marshal(c.val, .Toml_1_0, {}, c.plan, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(text)
	return fmt.tprintf("bytes=%d chk=%016x", len(text), bytes_checksum(text))
}

run_typed_group :: proc(fixtures: string) {
	if !bench.selected(
		"unmarshal_logs_borrow", "unmarshal_logs_copy",
		"unmarshal_cargo_borrow", "unmarshal_pyproject_borrow",
		"marshal_logs", "marshal_cargo",
	) {
		return
	}

	if bench.selected("unmarshal_logs_borrow", "unmarshal_logs_copy", "marshal_logs") {
		src := read_fixture(fixtures, "logs.toml")
		defer delete(src)
		plan, perr := toml.plan_make(Logs_Doc)
		if perr != nil {
			probe_fail("toml probe: plan_make Logs_Doc failed: %v", perr)
		}
		defer toml.plan_destroy(&plan)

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
			if err := toml.unmarshal(src, &val, .Toml_1_0, {plan = &plan, borrow_strings = true}, {}, alloc); err != nil {
				probe_fail("toml probe: setup marshal_logs unmarshal failed: %v", err)
			}
			sample, serr := toml.marshal(&val, .Toml_1_0, {}, &plan, context.allocator)
			if serr != nil {
				probe_fail("toml probe: setup marshal_logs failed: %v", serr)
			}
			out_len := len(sample)
			delete(sample)
			mc := Marshal_Case(Logs_Doc){val = &val, plan = &plan, out_bytes = out_len}
			bench.run_with("marshal_logs", out_len, &mc, bench_marshal, parity_marshal)
		}
	}

	if bench.selected("unmarshal_cargo_borrow", "marshal_cargo") {
		src := read_fixture(fixtures, "natural/cargo-lock-zed.toml")
		defer delete(src)
		plan, perr := toml.plan_make(Cargo_Lock_Doc)
		if perr != nil {
			probe_fail("toml probe: plan_make Cargo_Lock_Doc failed: %v", perr)
		}
		defer toml.plan_destroy(&plan)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		alloc := mem.dynamic_arena_allocator(&arena)

		if bench.selected("unmarshal_cargo_borrow") {
			c := Unmarshal_Case(Cargo_Lock_Doc){src = src, plan = &plan, borrow = true, arena = &arena, alloc = alloc}
			bench.run_with("unmarshal_cargo_borrow", len(src), &c, bench_unmarshal, parity_unmarshal)
		}
		if bench.selected("marshal_cargo") {
			mem.dynamic_arena_reset(&arena)
			val: Cargo_Lock_Doc
			if err := toml.unmarshal(src, &val, .Toml_1_0, {plan = &plan, borrow_strings = true}, {}, alloc); err != nil {
				probe_fail("toml probe: setup marshal_cargo unmarshal failed: %v", err)
			}
			sample, serr := toml.marshal(&val, .Toml_1_0, {}, &plan, context.allocator)
			if serr != nil {
				probe_fail("toml probe: setup marshal_cargo failed: %v", serr)
			}
			out_len := len(sample)
			delete(sample)
			mc := Marshal_Case(Cargo_Lock_Doc){val = &val, plan = &plan, out_bytes = out_len}
			bench.run_with("marshal_cargo", out_len, &mc, bench_marshal, parity_marshal)
		}
	}

	if bench.selected("unmarshal_pyproject_borrow") {
		src := read_fixture(fixtures, "natural/pyproject-airflow.toml")
		defer delete(src)
		plan, perr := toml.plan_make(Pyproject_Doc)
		if perr != nil {
			probe_fail("toml probe: plan_make Pyproject_Doc failed: %v", perr)
		}
		defer toml.plan_destroy(&plan)

		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
		defer mem.dynamic_arena_destroy(&arena)
		alloc := mem.dynamic_arena_allocator(&arena)

		c := Unmarshal_Case(Pyproject_Doc){src = src, plan = &plan, borrow = true, arena = &arena, alloc = alloc}
		bench.run_with("unmarshal_pyproject_borrow", len(src), &c, bench_unmarshal, parity_unmarshal)
	}
}

// ---------------------------------------------------------------------------
// Group 5: Write
// ---------------------------------------------------------------------------

Write_Case :: struct {
	doc:  tape.Document,
	opts: toml.Write_Options,
}

bench_write :: proc(c: ^Write_Case) -> u64 {
	out, _, err := toml.write(&c.doc, .Toml_1_0, c.opts, context.allocator)
	if err != nil {
		probe_fail("toml probe: write failed: %v", err)
	}
	defer delete(out)
	return bytes_checksum(out)
}

parity_write :: proc(c: ^Write_Case) -> string {
	out, dropped, err := toml.write(&c.doc, .Toml_1_0, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d dropped=%v chk=%016x", len(out), dropped, bytes_checksum(out))
}

run_write_one :: proc(name, fixtures, rel: string, opts: toml.Write_Options) {
	if !bench.selected(name) {
		return
	}
	src := read_fixture(fixtures, rel)
	defer delete(src)
	doc, berr := toml.build(src, .Toml_1_0, {}, context.allocator)
	if berr != nil {
		probe_fail("toml probe: build for %s failed: %v", name, berr)
	}
	defer toml.destroy(&doc)
	c := Write_Case{doc = doc, opts = opts}
	bench.run_with(name, len(src), &c, bench_write, parity_write)
}

run_write_group :: proc(fixtures: string) {
	if !bench.selected(
		"write_logs", "write_uv_lock", "write_cargo_lock",
		"write_pyproject", "write_pyproject_sorted",
	) {
		return
	}
	run_write_one("write_logs", fixtures, "logs.toml", {})
	run_write_one("write_uv_lock", fixtures, "natural/uv-lock-airflow.toml", {})
	run_write_one("write_cargo_lock", fixtures, "natural/cargo-lock-zed.toml", {})
	if bench.selected("write_pyproject", "write_pyproject_sorted") {
		src := read_fixture(fixtures, "natural/pyproject-airflow.toml")
		defer delete(src)
		doc, berr := toml.build(src, .Toml_1_0, {}, context.allocator)
		if berr != nil {
			probe_fail("toml probe: build pyproject for write failed: %v", berr)
		}
		defer toml.destroy(&doc)
		c1 := Write_Case{doc = doc}
		bench.run_with("write_pyproject", len(src), &c1, bench_write, parity_write)
		c2 := Write_Case{doc = doc, opts = {sort_keys = true}}
		bench.run_with("write_pyproject_sorted", len(src), &c2, bench_write, parity_write)
	}
}

// ---------------------------------------------------------------------------
// Group 6: Byte-Preserving Edit & Splice
// ---------------------------------------------------------------------------

Edit_Case :: struct {
	doc:       tape.Document,
	ov:        toml.Overlay,
	opts:      toml.Edit_Options,
	do_splice: bool,
	src_len:   int,
}

bench_edit :: proc(c: ^Edit_Case) -> u64 {
	if c.do_splice {
		spliced, res, err := toml.commit_document(&c.ov, .Toml_1_0, c.opts, context.allocator)
		if err != nil {
			probe_fail("toml probe: commit_document failed: %v", err)
		}
		defer toml.destroy(&spliced)
		defer edit.destroy_commit_result(&res)
		return bytes_checksum(res.bytes) ~ (u64(len(spliced.nodes)) * 13)
	}
	res, err := toml.commit(&c.ov, .Toml_1_0, c.opts, context.allocator)
	if err != nil {
		probe_fail("toml probe: commit failed: %v", err)
	}
	defer edit.destroy_commit_result(&res)
	return bytes_checksum(res.bytes)
}

parity_edit :: proc(c: ^Edit_Case) -> string {
	if c.do_splice {
		spliced, res, err := toml.commit_document(&c.ov, .Toml_1_0, c.opts, context.allocator)
		if err != nil {
			return fmt.tprintf("err=%v", err)
		}
		defer toml.destroy(&spliced)
		defer edit.destroy_commit_result(&res)
		return fmt.tprintf("bytes=%d nodes=%d chk=%016x", len(res.bytes), len(spliced.nodes), bytes_checksum(res.bytes))
	}
	res, err := toml.commit(&c.ov, .Toml_1_0, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d chk=%016x", len(res.bytes), bytes_checksum(res.bytes))
}

run_edit_group :: proc(fixtures: string) {
	if !bench.selected(
		"edit_cargo_scalar", "edit_cargo_splice",
		"edit_pyproject_table", "edit_pyproject_reflow",
	) {
		return
	}

	if bench.selected("edit_cargo_scalar", "edit_cargo_splice") {
		src := read_fixture(fixtures, "natural/cargo-lock-zed.toml")
		defer delete(src)
		doc, berr := toml.build(src, .Toml_1_0, {}, context.allocator)
		if berr != nil {
			probe_fail("toml probe: build cargo for edit failed: %v", berr)
		}
		defer toml.destroy(&doc)

		ov: toml.Overlay
		if e := toml.edit_init(&ov, &doc, context.allocator); e != nil {
			probe_fail("toml probe: edit_init cargo failed: %v", e)
		}
		defer toml.edit_destroy(&ov)
		if _, e := edit.set_path(&ov, {tape.Name("package"), tape.Index(0), tape.Name("version")}, edit.val_string("0.24.2")); e != nil {
			probe_fail("toml probe: edit set_path cargo failed: %v", e)
		}
		if _, e := edit.set_path(&ov, {tape.Name("package"), tape.Index(5), tape.Name("version")}, edit.val_string("9.9.9")); e != nil {
			probe_fail("toml probe: edit set_path cargo[5] failed: %v", e)
		}

		c1 := Edit_Case{doc = doc, ov = ov, src_len = len(src)}
		bench.run_with("edit_cargo_scalar", len(src), &c1, bench_edit, parity_edit)
		c2 := Edit_Case{doc = doc, ov = ov, do_splice = true, src_len = len(src)}
		bench.run_with("edit_cargo_splice", len(src), &c2, bench_edit, parity_edit)
	}

	if bench.selected("edit_pyproject_table", "edit_pyproject_reflow") {
		src := read_fixture(fixtures, "natural/pyproject-airflow.toml")
		defer delete(src)
		doc, berr := toml.build(src, .Toml_1_0, {}, context.allocator)
		if berr != nil {
			probe_fail("toml probe: build pyproject for edit failed: %v", berr)
		}
		defer toml.destroy(&doc)

		if bench.selected("edit_pyproject_table") {
			ov: toml.Overlay
			if e := toml.edit_init(&ov, &doc, context.allocator); e != nil {
				probe_fail("toml probe: edit_init pyproject failed: %v", e)
			}
			defer toml.edit_destroy(&ov)
			if _, e := edit.set_path(&ov, {tape.Name("project"), tape.Name("version")}, edit.val_string("3.0.0")); e != nil {
				probe_fail("toml probe: edit set_path pyproject failed: %v", e)
			}
			c := Edit_Case{doc = doc, ov = ov, src_len = len(src)}
			bench.run_with("edit_pyproject_table", len(src), &c, bench_edit, parity_edit)
		}
		if bench.selected("edit_pyproject_reflow") {
			ov: toml.Overlay
			if e := toml.edit_init(&ov, &doc, context.allocator); e != nil {
				probe_fail("toml probe: edit_init pyproject reflow failed: %v", e)
			}
			defer toml.edit_destroy(&ov)
			if _, e := edit.set_path(&ov, {tape.Name("build-system")}, edit.val_int(1)); e != nil {
				probe_fail("toml probe: edit set_path pyproject reflow failed: %v", e)
			}
			c := Edit_Case{doc = doc, ov = ov, opts = {reflow = true}, src_len = len(src)}
			bench.run_with("edit_pyproject_reflow", len(src), &c, bench_edit, parity_edit)
		}
	}
}

// ---------------------------------------------------------------------------
// Group 7: Records
// ---------------------------------------------------------------------------

Records_Case :: struct {
	src:    []u8,
	path:   []tape.Step,
	find_p: []tape.Step,
	demand: tape.Demand,
	mode:   enum { Validate, Find, Scan },
}

bench_records :: proc(c: ^Records_Case) -> u64 {
	r := toml.records_open(c.src, .Elements, .Toml_1_0, {}, c.path)
	defer tape.destroy(&r)

	recs: [RECORD_BATCH]tape.Record
	total: u64
	sum: u64
	switch c.mode {
	case .Validate:
		for {
			n := toml.records_validate(&r, recs[:], context.allocator)
			if n < len(recs) {
				break
			}
		}
		total = r.index
		sum = r.pos & 0xFFFF
	case .Find:
		ans: [RECORD_BATCH]tape.Span_Answer
		for {
			n := toml.records_find(&r, c.find_p, recs[:], ans[:], {}, context.allocator)
			if n == 0 {
				break
			}
			total += u64(n)
			for i in 0 ..< n {
				if ans[i].outcome == .Found {
					sum += ans[i].hi - ans[i].lo
				}
			}
		}
	case .Scan:
		docs: [RECORD_BATCH]tape.Document
		for {
			n := toml.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
			if n == 0 {
				break
			}
			total += u64(n)
			for i in 0 ..< n {
				sum += u64(len(docs[i].nodes))
			}
		}
	}
	if r.err != nil {
		probe_fail("toml probe: records failed: %v", r.err)
	}
	return total * 31 + sum * 17 + 1
}

parity_records :: proc(c: ^Records_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_records(c))
}

run_records_group :: proc(fixtures: string) {
	if !bench.selected(
		"records_validate_logs", "records_find_logs", "records_scan_logs",
		"records_validate_cargo",
	) {
		return
	}
	if bench.selected("records_validate_logs", "records_find_logs", "records_scan_logs") {
		src := read_fixture(fixtures, "logs.toml")
		defer delete(src)
		root_p := [1]tape.Step{tape.Name("logs")}
		find_p := [1]tape.Step{tape.Name("id")}
		c_val := Records_Case{src = src, path = root_p[:], mode = .Validate}
		bench.run_with("records_validate_logs", len(src), &c_val, bench_records, parity_records)

		c_find := Records_Case{src = src, path = root_p[:], find_p = find_p[:], mode = .Find}
		bench.run_with("records_find_logs", len(src), &c_find, bench_records, parity_records)

		if bench.selected("records_scan_logs") {
			p1 := [1]tape.Step{tape.Name("id")}
			p2 := [1]tape.Step{tape.Name("status")}
			dem, derr := toml.demand_of([][]tape.Step{p1[:], p2[:]}, allocator = context.allocator)
			if derr != nil {
				probe_fail("toml probe: records demand_of failed: %v", derr)
			}
			defer toml.destroy(&dem)
			c_scan := Records_Case{src = src, path = root_p[:], demand = dem, mode = .Scan}
			bench.run_with("records_scan_logs", len(src), &c_scan, bench_records, parity_records)
		}
	}
	if bench.selected("records_validate_cargo") {
		src := read_fixture(fixtures, "natural/cargo-lock-zed.toml")
		defer delete(src)
		root_p := [1]tape.Step{tape.Name("package")}
		c := Records_Case{src = src, path = root_p[:], mode = .Validate}
		bench.run_with("records_validate_cargo", len(src), &c, bench_records, parity_records)
	}
}

// ---------------------------------------------------------------------------
// Group 8: Streaming Schema Check
// ---------------------------------------------------------------------------

Check_Case :: struct {
	src:  []u8,
	plan: ^check.Plan,
}

bench_check :: proc(c: ^Check_Case) -> u64 {
	res := toml.check(c.src, c.plan, .Toml_1_0, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	if !res.valid {
		probe_fail("toml probe: check failed: err=%v", res.err)
	}
	return u64(len(c.src)) * 31 + 1
}

parity_check :: proc(c: ^Check_Case) -> string {
	res := toml.check(c.src, c.plan, .Toml_1_0, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	return fmt.tprintf("valid=%v bytes=%d", res.valid, len(c.src))
}

build_logs_plan :: proc() -> check.Plan {
	d: rules.Description
	d.allocator = context.allocator
	defer rules.description_destroy(&d)

	str_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.String}, rules = {min_length = 1}, array = -1, object = -1})
	int_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Integer}, rules = {minimum = "0"}, array = -1, object = -1})
	num_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Integer, .Number}, rules = {minimum = "0"}, array = -1, object = -1})
	false_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {}, array = -1, object = -1})

	entry_members := make([]rules.Member, 8)
	entry_members[0] = {name = "ts", node = str_n, required = true}
	entry_members[1] = {name = "level", node = str_n, required = true}
	entry_members[2] = {name = "service", node = str_n, required = true}
	entry_members[3] = {name = "msg", node = str_n, required = true}
	entry_members[4] = {name = "status", node = int_n, required = true}
	entry_members[5] = {name = "bytes", node = int_n, required = true}
	entry_members[6] = {name = "duration_ms", node = num_n, required = true}
	entry_members[7] = {name = "id", node = str_n, required = true}
	append(&d.objects, rules.Object{members = entry_members, additional = false_n, keys = rules.NONE})

	entry_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})

	append(&d.arrays, rules.Array{items = entry_n, contains = rules.NONE})
	arr_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Array}, array = 0, object = -1})

	root_members := make([]rules.Member, 1)
	root_members[0] = {name = "logs", node = arr_n, required = true}
	append(&d.objects, rules.Object{members = root_members, additional = false_n, keys = rules.NONE})
	root_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 1})
	d.root = root_n

	plan, cerr := check.compile(&d)
	if cerr.kind != .None {
		probe_fail("toml probe: compile logs plan failed: %v", cerr)
	}
	return plan
}

build_cargo_plan :: proc() -> check.Plan {
	d: rules.Description
	d.allocator = context.allocator
	defer rules.description_destroy(&d)

	str_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.String}, rules = {min_length = 1}, array = -1, object = -1})
	int_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Integer}, rules = {minimum = "1"}, array = -1, object = -1})
	deps_arr_idx := i32(len(d.arrays))
	append(&d.arrays, rules.Array{items = str_n, contains = rules.NONE})
	deps_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Array}, array = deps_arr_idx, object = -1})

	pkg_members := make([]rules.Member, 5)
	pkg_members[0] = {name = "name", node = str_n, required = true}
	pkg_members[1] = {name = "version", node = str_n, required = true}
	pkg_members[2] = {name = "source", node = str_n}
	pkg_members[3] = {name = "checksum", node = str_n}
	pkg_members[4] = {name = "dependencies", node = deps_n}
	append(&d.objects, rules.Object{members = pkg_members, additional = rules.NONE, keys = rules.NONE})
	pkg_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})

	pkgs_arr_idx := i32(len(d.arrays))
	append(&d.arrays, rules.Array{items = pkg_n, contains = rules.NONE})
	pkgs_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Array}, array = pkgs_arr_idx, object = -1})

	root_members := make([]rules.Member, 2)
	root_members[0] = {name = "version", node = int_n, required = true}
	root_members[1] = {name = "package", node = pkgs_n, required = true}
	append(&d.objects, rules.Object{members = root_members, additional = rules.NONE, keys = rules.NONE})
	root_n := rules.Node_Index(len(d.nodes))
	append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 1})
	d.root = root_n

	plan, cerr := check.compile(&d)
	if cerr.kind != .None {
		probe_fail("toml probe: compile cargo plan failed: %v", cerr)
	}
	return plan
}

run_check_group :: proc(fixtures: string) {
	if !bench.selected("check_logs", "check_cargo") {
		return
	}
	if bench.selected("check_logs") {
		src := read_fixture(fixtures, "logs.toml")
		defer delete(src)
		plan := build_logs_plan()
		defer check.plan_destroy(&plan)
		c := Check_Case{src = src, plan = &plan}
		bench.run_with("check_logs", len(src), &c, bench_check, parity_check)
	}
	if bench.selected("check_cargo") {
		src := read_fixture(fixtures, "natural/cargo-lock-zed.toml")
		defer delete(src)
		plan := build_cargo_plan()
		defer check.plan_destroy(&plan)
		c := Check_Case{src = src, plan = &plan}
		bench.run_with("check_cargo", len(src), &c, bench_check, parity_check)
	}
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"
	run_validate_group(fixtures)
	run_build_group(fixtures)
	run_find_scan_group(fixtures)
	run_typed_group(fixtures)
	run_write_group(fixtures)
	run_edit_group(fixtures)
	run_records_group(fixtures)
	run_check_group(fixtures)
}
