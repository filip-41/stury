package hcl_probe

import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:formats/hcl"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

// Benchmark probe for `stury:formats/hcl` covering validate, DOM build (clean & commented),
// find/scan, typed unmarshal, document write (fast + sorted), surgical edit/splice,
// records, and streaming schema check over realistic Terraform/HCL2 configurations.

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

// Generates a realistic Terraform/HCL2 configuration (`n_resources` labeled `resource` blocks)
// with strings, numbers, booleans, tuples, nested blocks, literal maps, expressions, and optional comments.
@(private = "file")
make_hcl_fixture :: proc(n_resources: int, include_comments: bool) -> []u8 {
	b := strings.builder_make(0, n_resources * 320)
	if include_comments {
		strings.write_string(&b, "# Generated Terraform/HCL2 benchmark fixture\n")
	}
	strings.write_string(&b, "region = \"us-east-1\"\n")
	for i in 0 ..< n_resources {
		if include_comments {
			fmt.sbprintf(&b, "\n# Service node %d\n", i)
		} else {
			strings.write_byte(&b, '\n')
		}
		fmt.sbprintf(&b, "resource \"aws_instance\" \"node_%04d\" {{\n", i)
		fmt.sbprintf(&b, "  ami           = \"ami-%08x\"\n", i * 2654435761)
		fmt.sbprintf(&b, "  instance_type = \"t3.medium\"\n")
		fmt.sbprintf(&b, "  count         = %d\n", 1 + (i % 4))
		if i & 1 == 0 {
			strings.write_string(&b, "  monitoring    = true\n")
		} else {
			strings.write_string(&b, "  monitoring    = false\n")
		}
		fmt.sbprintf(&b, "  ports         = [80, 443, %d]\n", 8000 + (i % 1000))
		strings.write_string(&b, "  tags = {\n")
		fmt.sbprintf(&b, "    Name = \"svc-%04d\"\n", i)
		strings.write_string(&b, "    Env  = \"prod\"\n")
		strings.write_string(&b, "  }\n")
		if include_comments {
			strings.write_string(&b, "  ebs_block_device {\n    device_name = \"/dev/sda1\" // root volume\n    volume_size = 50\n  }\n")
		} else {
			strings.write_string(&b, "  ebs_block_device {\n    device_name = \"/dev/sda1\"\n    volume_size = 50\n  }\n")
		}
		strings.write_string(&b, "}\n")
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
	if err := hcl.validate(c.src, .Hcl, {}, context.allocator); err != nil {
		probe_fail("hcl probe: validate failed: %v", err)
	}
	return u64(len(c.src)) * 31 + 1
}

@(private = "file")
parity_validate :: proc(c: ^Validate_Case) -> string {
	err := hcl.validate(c.src, .Hcl, {}, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

@(private = "file")
run_validate_group :: proc() {
	if !bench.selected("validate_clean", "validate_commented") {
		return
	}
	if bench.selected("validate_clean") {
		src := make_hcl_fixture(2000, false)
		defer delete(src)
		c := Validate_Case{src = src}
		bench.run_with("validate_clean", len(src), &c, bench_validate, parity_validate)
	}
	if bench.selected("validate_commented") {
		src := make_hcl_fixture(2000, true)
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
	doc, err := hcl.build(c.src, .Hcl, {}, context.allocator)
	if err != nil {
		probe_fail("hcl probe: build failed: %v", err)
	}
	defer hcl.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + u64(len(doc.facts)) * 17 + 1
}

@(private = "file")
parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := hcl.build(c.src, .Hcl, {}, context.allocator)
	if err != nil {
		probe_fail("hcl probe: build parity failed: %v", err)
	}
	defer hcl.destroy(&doc)
	return fmt.tprintf("nodes=%d facts=%d", len(doc.nodes), len(doc.facts))
}

@(private = "file")
run_build_group :: proc() {
	if !bench.selected("build_clean", "build_commented") {
		return
	}
	if bench.selected("build_clean") {
		src := make_hcl_fixture(2000, false)
		defer delete(src)
		c := Build_Case{src = src}
		bench.run_with("build_clean", len(src), &c, bench_build, parity_build)
	}
	if bench.selected("build_commented") {
		src := make_hcl_fixture(2000, true)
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
	path: [4]tape.Step,
}

@(private = "file")
bench_find :: proc(c: ^Find_Case) -> u64 {
	ans, err := hcl.find(c.src, c.path[:], .Hcl, {}, {}, context.allocator)
	if err != nil || ans.outcome != .Found {
		probe_fail("hcl probe: find failed: %v", err)
	}
	return u64(ans.lo) * 31 + u64(ans.hi) + 1
}

@(private = "file")
parity_find :: proc(c: ^Find_Case) -> string {
	ans, err := hcl.find(c.src, c.path[:], .Hcl, {}, {}, context.allocator)
	if err != nil {
		probe_fail("hcl probe: find parity failed: %v", err)
	}
	return fmt.tprintf("out=%v lo=%d hi=%d", ans.outcome, ans.lo, ans.hi)
}

Scan_Case :: struct {
	src:    []u8,
	demand: ^tape.Demand,
}

@(private = "file")
bench_scan :: proc(c: ^Scan_Case) -> u64 {
	doc, err := hcl.scan(c.src, c.demand, .Hcl, {}, {}, context.allocator)
	if err != nil {
		probe_fail("hcl probe: scan failed: %v", err)
	}
	defer hcl.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + 1
}

@(private = "file")
parity_scan :: proc(c: ^Scan_Case) -> string {
	doc, err := hcl.scan(c.src, c.demand, .Hcl, {}, {}, context.allocator)
	if err != nil {
		probe_fail("hcl probe: scan parity failed: %v", err)
	}
	defer hcl.destroy(&doc)
	return fmt.tprintf("nodes=%d", len(doc.nodes))
}

@(private = "file")
run_find_scan_group :: proc() {
	if !bench.selected("find_deep", "scan_three") {
		return
	}
	src := make_hcl_fixture(2000, false)
	defer delete(src)
	if bench.selected("find_deep") {
		c := Find_Case{
			src  = src,
			path = {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("node_1999"), tape.Name("ami")},
		}
		bench.run_with("find_deep", len(src), &c, bench_find, parity_find)
	}
	if bench.selected("scan_three") {
		p1 := [4]tape.Step{tape.Name("resource"), tape.Name("aws_instance"), tape.Name("node_0000"), tape.Name("ami")}
		p2 := [4]tape.Step{tape.Name("resource"), tape.Name("aws_instance"), tape.Name("node_1000"), tape.Name("count")}
		p3 := [4]tape.Step{tape.Name("resource"), tape.Name("aws_instance"), tape.Name("node_1999"), tape.Name("ami")}
		paths := [3][]tape.Step{p1[:], p2[:], p3[:]}
		demand, derr := hcl.demand_of(paths[:], allocator = context.allocator)
		if derr != nil {
			probe_fail("hcl probe: demand_of failed: %v", derr)
		}
		defer hcl.destroy(&demand)
		c := Scan_Case{src = src, demand = &demand}
		bench.run_with("scan_three", len(src), &c, bench_scan, parity_scan)
	}
}

// ---------------------------------------------------------------------------
// Group 4: Write (fast + sorted)
// ---------------------------------------------------------------------------

Write_Case :: struct {
	doc:  ^tape.Document,
	opts: hcl.Write_Options,
}

@(private = "file")
bench_write :: proc(c: ^Write_Case) -> u64 {
	out, _, err := hcl.write(c.doc, .Hcl, c.opts, context.allocator)
	if err != nil {
		probe_fail("hcl probe: write failed: %v", err)
	}
	defer delete(out)
	return bytes_checksum(out)
}

@(private = "file")
parity_write :: proc(c: ^Write_Case) -> string {
	out, _, err := hcl.write(c.doc, .Hcl, c.opts, context.allocator)
	if err != nil {
		probe_fail("hcl probe: write parity failed: %v", err)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d csum=%d", len(out), bytes_checksum(out))
}

@(private = "file")
run_write_group :: proc() {
	if !bench.selected("write_fast", "write_sorted") {
		return
	}
	src := make_hcl_fixture(2000, false)
	defer delete(src)
	doc, err := hcl.build(src, .Hcl, {}, context.allocator)
	if err != nil {
		probe_fail("hcl probe: setup build failed: %v", err)
	}
	defer hcl.destroy(&doc)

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
// Group 5: Edit, Records, Typed, Check
// ---------------------------------------------------------------------------

Edit_Case :: struct {
	doc: ^tape.Document,
}

@(private = "file")
bench_edit :: proc(c: ^Edit_Case) -> u64 {
	ov: hcl.Overlay
	if err := hcl.edit_init(&ov, c.doc, context.allocator); err != nil {
		probe_fail("hcl probe: edit_init failed: %v", err)
	}
	defer hcl.edit_destroy(&ov)
	if _, err := edit.set_path(&ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("node_0100"), tape.Name("count")}, edit.val_int(9)); err != nil {
		probe_fail("hcl probe: set_path failed: %v", err)
	}
	res, cerr := hcl.commit(&ov, .Hcl, {}, context.allocator)
	if cerr != nil {
		probe_fail("hcl probe: commit failed: %v", cerr)
	}
	defer edit.destroy_commit_result(&res)
	return bytes_checksum(res.bytes)
}

@(private = "file")
parity_edit :: proc(c: ^Edit_Case) -> string {
	ov: hcl.Overlay
	_ = hcl.edit_init(&ov, c.doc, context.allocator)
	defer hcl.edit_destroy(&ov)
	_, _ = edit.set_path(&ov, {tape.Name("resource"), tape.Name("aws_instance"), tape.Name("node_0100"), tape.Name("count")}, edit.val_int(9))
	res, cerr := hcl.commit(&ov, .Hcl, {}, context.allocator)
	if cerr != nil {
		probe_fail("hcl probe: edit parity failed: %v", cerr)
	}
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d splices=%d", len(res.bytes), len(res.splices))
}

Instance_Cfg :: struct {
	ami:        string `hcl:"ami"`,
	count:      i64    `hcl:"count"`,
	monitoring: bool   `hcl:"monitoring"`,
}

Aws_Set :: struct {
	node0: Instance_Cfg `hcl:"node_0000"`,
	node1: Instance_Cfg `hcl:"node_0001"`,
}

Res_Set :: struct {
	aws: Aws_Set `hcl:"aws_instance"`,
}

Root_Cfg :: struct {
	region:   string  `hcl:"region"`,
	resource: Res_Set `hcl:"resource"`,
}

Typed_Case :: struct {
	src: []u8,
}

@(private = "file")
bench_unmarshal :: proc(c: ^Typed_Case) -> u64 {
	cfg: Root_Cfg
	if err := hcl.unmarshal(c.src, &cfg, .Hcl, {}, {}, context.allocator); err != nil {
		probe_fail("hcl probe: unmarshal failed: %v", err)
	}
	return u64(len(cfg.region) + len(cfg.resource.aws.node0.ami)) + u64(cfg.resource.aws.node0.count + cfg.resource.aws.node1.count) + 1
}

@(private = "file")
parity_unmarshal :: proc(c: ^Typed_Case) -> string {
	cfg: Root_Cfg
	if err := hcl.unmarshal(c.src, &cfg, .Hcl, {}, {}, context.allocator); err != nil {
		probe_fail("hcl probe: unmarshal parity failed: %v", err)
	}
	return fmt.tprintf("region=%s ami0=%s cnt0=%d", cfg.region, cfg.resource.aws.node0.ami, cfg.resource.aws.node0.count)
}

@(private = "file")
bench_records :: proc(c: ^Validate_Case) -> u64 {
	r := hcl.records_open(c.src, .Members, .Hcl, {}, {tape.Name("resource"), tape.Name("aws_instance")})
	defer hcl.destroy(&r)
	recs: [64]tape.Record
	for {
		_ = hcl.records_validate(&r, recs[:])
		if r.at == .Done {
			break
		}
	}
	if r.err != nil {
		probe_fail("hcl probe: records failed: %v", r.err)
	}
	return r.index + 1
}

@(private = "file")
parity_records :: proc(c: ^Validate_Case) -> string {
	r := hcl.records_open(c.src, .Members, .Hcl, {}, {tape.Name("resource"), tape.Name("aws_instance")})
	defer hcl.destroy(&r)
	recs: [64]tape.Record
	for {
		_ = hcl.records_validate(&r, recs[:])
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
	res := hcl.check(c.src, c.plan, .Hcl, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	if !res.valid || res.err.kind != .None {
		probe_fail("hcl probe: check failed: %v", res)
	}
	return u64(len(c.src)) * 17 + 1
}

@(private = "file")
parity_check :: proc(c: ^Check_Case) -> string {
	res := hcl.check(c.src, c.plan, .Hcl, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	return fmt.tprintf("valid=%v", res.valid)
}

@(private = "file")
run_misc_group :: proc() {
	if !bench.selected("edit_inplace", "unmarshal_head", "records_members", "check_resources") {
		return
	}
	if bench.selected("edit_inplace") {
		src := make_hcl_fixture(250, true)
		defer delete(src)
		doc, err := hcl.build(src, .Hcl, {}, context.allocator)
		if err != nil {
			probe_fail("hcl probe: edit setup build failed: %v", err)
		}
		defer hcl.destroy(&doc)
		c := Edit_Case{doc = &doc}
		bench.run_with("edit_inplace", len(src), &c, bench_edit, parity_edit)
	}
	if bench.selected("unmarshal_head") {
		src := make_hcl_fixture(100, false)
		defer delete(src)
		c := Typed_Case{src = src}
		bench.run_with("unmarshal_head", len(src), &c, bench_unmarshal, parity_unmarshal)
	}
	if bench.selected("records_members") {
		src := make_hcl_fixture(2000, false)
		defer delete(src)
		c := Validate_Case{src = src}
		bench.run_with("records_members", len(src), &c, bench_records, parity_records)
	}
	if bench.selected("check_resources") {
		src := make_hcl_fixture(500, false)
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

		inst_m := make([]rules.Member, 3)
		inst_m[0] = {name = "ami", node = str_n, required = true}
		inst_m[1] = {name = "count", node = num_n, required = true}
		inst_m[2] = {name = "monitoring", node = bool_n, required = true}
		append(&d.objects, rules.Object{members = inst_m, additional = rules.NONE, keys = rules.NONE})
		inst_n := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 0})

		append(&d.objects, rules.Object{additional = inst_n, keys = rules.NONE})
		aws_n := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 1})

		res_m := make([]rules.Member, 1)
		res_m[0] = {name = "aws_instance", node = aws_n, required = true}
		append(&d.objects, rules.Object{members = res_m, additional = rules.NONE, keys = rules.NONE})
		res_n := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 2})

		root_m := make([]rules.Member, 2)
		root_m[0] = {name = "region", node = str_n, required = true}
		root_m[1] = {name = "resource", node = res_n, required = true}
		append(&d.objects, rules.Object{members = root_m, additional = rules.NONE, keys = rules.NONE})
		root_n := rules.Node_Index(len(d.nodes))
		append(&d.nodes, rules.Node{kinds = {.Object}, array = -1, object = 3})
		d.root = root_n

		plan, cerr := check.compile(&d)
		if cerr.kind != .None {
			probe_fail("hcl probe: compile plan failed: %v", cerr)
		}
		defer check.plan_destroy(&plan)
		c := Check_Case{src = src, plan = &plan}
		bench.run_with("check_resources", len(src), &c, bench_check, parity_check)
	}
}

main :: proc() {
	run_validate_group()
	run_build_group()
	run_find_scan_group()
	run_write_group()
	run_misc_group()
}
