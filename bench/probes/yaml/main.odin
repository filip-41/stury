package yaml_probe

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/check"
import "stury:lib/schema/model"
import "stury:lib/schema/rules"
import "stury:formats/yaml"

// Root YAML 1.2 benchmark probe covering validate, DOM build/read/query, find/scan, typed unmarshal/marshal,
// document write (block and flow), byte-preserving edit/splice, sequential and parallel multi-document records,
// streaming schema check, and model load/dump across synthetic K8s, GitHub Actions/anchors, logs, and stream corpora.

PAR_THREADS :: 6
ARENA_BLOCK :: 1 << 20
RECORD_BATCH :: 64

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

@(private = "file")
bytes_checksum :: proc "contextless" (b: []u8) -> u64 {
	if len(b) == 0 {
		return 1
	}
	return u64(len(b)) * 31 + u64(b[0]) * 17 + u64(b[len(b) / 2]) * 7 + u64(b[len(b) - 1]) + 1
}

// ---------------------------------------------------------------------------
// Synthetic YAML Corpora Generators
// ---------------------------------------------------------------------------

@(private = "file")
gen_k8s_corpus :: proc() -> []u8 {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 512 * 1024, context.allocator)
	strings.write_string(&b, "# Cluster workload manifests\napiVersion: apps/v1\nkind: DeploymentList\nmetadata:\n  cluster: prod-eu-west-1\n  revision: 42\nitems:\n")
	for i in 0 ..< 420 {
		fmt.sbprintf(
			&b,
			"  - name: service-%04d\n" +
			"    namespace: team-%d\n" +
			"    replicas: %d\n" +
			"    enabled: %s\n" +
			"    labels:\n" +
			"      app: svc-%04d\n" +
			"      tier: backend\n" +
			"      version: 'v1.%d.0'\n" +
			"    ports: [8080, 8443, %d]\n" +
			"    containers:\n" +
			"      - name: app\n" +
			"        image: registry.example.com/org/svc-%04d:1.%d.3\n" +
			"        cpu_millis: %d\n" +
			"        mem_mb: %d\n" +
			"        env:\n" +
			"          - name: LOG_LEVEL\n" +
			"            value: info\n" +
			"          - name: WORKER_ID\n" +
			"            value: \"worker-%04d\"\n" +
			"      - name: sidecar\n" +
			"        image: registry.example.com/org/envoy:1.29.0\n" +
			"        cpu_millis: 100\n" +
			"        mem_mb: 128\n",
			i, i % 12, (i % 6) + 1, "true" if i % 5 != 0 else "false",
			i, i % 20, 9000 + (i % 500), i, i % 15, 250 + (i % 8) * 100, 256 + (i % 8) * 128, i,
		)
	}
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
gen_actions_corpus :: proc() -> []u8 {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 420 * 1024, context.allocator)
	strings.write_string(
		&b,
		"# CI workflow pipeline\n" +
		"name: ci-matrix\n" +
		"defaults: &job_defaults\n" +
		"  runs-on: ubuntu-24.04\n" +
		"  timeout-minutes: 30\n" +
		"  retries: 2\n" +
		"env: &common_env\n" +
		"  CI: true\n" +
		"  RUST_BACKTRACE: '1'\n" +
		"jobs:\n",
	)
	for i in 0 ..< 420 {
		fmt.sbprintf(
			&b,
			"  job_%04d:\n" +
			"    <<: *job_defaults\n" +
			"    env: *common_env\n" +
			"    shard: %d\n" +
			"    steps:\n" +
			"      - name: checkout-%04d\n" +
			"        uses: actions/checkout@v4\n" +
			"        with:\n" +
			"          fetch-depth: 1\n" +
			"      - name: build-and-test-%04d\n" +
			"        run: |\n" +
			"          set -euo pipefail\n" +
			"          make build SHARD=%d\n" +
			"          make test-unit SHARD=%d\n" +
			"      - name: summary-%04d\n" +
			"        notes: >\n" +
			"          Completed build and verification pass\n" +
			"          for shard %04d with zero warnings.\n",
			i, i % 16, i, i, i % 16, i % 16, i, i,
		)
	}
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
gen_logs_corpus :: proc() -> []u8 {
	levels := [?]string{"info", "warn", "debug", "error", "trace"}
	services := [?]string{"gateway", "auth", "billing", "search", "ingest", "worker"}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 512 * 1024, context.allocator)
	strings.write_string(&b, "logs:\n")
	for i in 0 ..< 2400 {
		fmt.sbprintf(
			&b,
			"  - ts: 2026-05-12T10:%02d:%02d.%03dZ\n" +
			"    level: %s\n" +
			"    service: %s\n" +
			"    msg: \"handled request %06d on shard %d\"\n" +
			"    status: %d\n" +
			"    bytes: %d\n" +
			"    duration_ms: %d.%02d\n" +
			"    id: req-%08x\n",
			(i / 60) % 60, i % 60, (i * 17) % 1000,
			levels[i % len(levels)],
			services[i % len(services)],
			i, i % 16,
			200 if i % 11 != 0 else (404 if i % 3 == 0 else 503),
			512 + (i * 97) % 65536,
			1 + (i % 120), (i * 13) % 100,
			u32(0x1000_0000 + i),
		)
	}
	return transmute([]u8)strings.to_string(b)
}

@(private = "file")
gen_model_log_docs :: proc() -> (buf: []u8, docs: [][]u8, used_bytes: int) {
	levels := [?]string{"info", "warn", "debug", "error", "trace"}
	services := [?]string{"gateway", "auth", "billing", "search", "ingest", "worker"}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 320 * 1024, context.allocator)
	offsets := make([dynamic][2]int, 0, 1500, context.temp_allocator)
	for i in 0 ..< 1500 {
		lo := strings.builder_len(b)
		fmt.sbprintf(
			&b,
			"ts: 2026-05-12T10:%02d:%02d.%03dZ\n" +
			"level: %s\n" +
			"service: %s\n" +
			"msg: \"handled request %06d\"\n" +
			"status: %d\n" +
			"bytes: %d\n" +
			"duration_ms: %d.%02d\n" +
			"id: req-%08x\n",
			(i / 60) % 60, i % 60, (i * 17) % 1000,
			levels[i % len(levels)],
			services[i % len(services)],
			i,
			200 if i % 11 != 0 else 404,
			256 + (i * 73) % 32768,
			2 + (i % 90), (i * 7) % 100,
			u32(0x2000_0000 + i),
		)
		hi := strings.builder_len(b)
		append(&offsets, [2]int{lo, hi})
	}
	raw := transmute([]u8)strings.to_string(b)
	slices := make([][]u8, len(offsets), context.allocator)
	for pair, idx in offsets {
		slices[idx] = raw[pair[0]:pair[1]]
	}
	return raw, slices, len(raw)
}

@(private = "file")
gen_multidoc_stream :: proc() -> []u8 {
	levels := [?]string{"info", "warn", "debug", "error"}
	services := [?]string{"api", "auth", "billing", "edge", "queue"}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 1536 * 1024, context.allocator)
	for i in 0 ..< 4000 {
		fmt.sbprintf(
			&b,
			"---\n" +
			"id: evt-%06d\n" +
			"seq: %d\n" +
			"level: %s\n" +
			"service: %s\n" +
			"status: %d\n" +
			"latency_ms: %d.%d\n" +
			"tags: [prod, region-%d, v2]\n" +
			"meta:\n" +
			"  host: node-%03d\n" +
			"  region: eu-west-%d\n" +
			"  bytes: %d\n" +
			"  ok: %s\n",
			i, i,
			levels[i % len(levels)],
			services[i % len(services)],
			200 if i % 9 != 0 else 500,
			(i % 250) + 1, i % 10,
			i % 4,
			i % 64, (i % 3) + 1,
			1024 + (i * 53) % 16384,
			"true" if i % 9 != 0 else "false",
		)
	}
	return transmute([]u8)strings.to_string(b)
}

// ---------------------------------------------------------------------------
// Group 1: Validate
// ---------------------------------------------------------------------------

Validate_Case :: struct {
	src:  []u8,
	spec: yaml.Spec,
}

bench_validate :: proc(c: ^Validate_Case) -> u64 {
	err := yaml.validate(c.src, c.spec, {}, context.allocator)
	if err != nil {
		probe_fail("yaml probe: validate failed: %v", err)
	}
	return u64(len(c.src)) * 31 + u64(c.spec) + 1
}

parity_validate :: proc(c: ^Validate_Case) -> string {
	err := yaml.validate(c.src, c.spec, {}, context.allocator)
	return fmt.tprintf("ok=%v bytes=%d", err == nil, len(c.src))
}

run_validate_group :: proc() {
	if !bench.selected("validate_k8s", "validate_actions", "validate_actions_merge", "validate_logs", "validate_stream") {
		return
	}
	if bench.selected("validate_k8s") {
		src := gen_k8s_corpus()
		defer delete(src)
		c := Validate_Case{src = src, spec = .Yaml_1_2}
		bench.run_with("validate_k8s", len(src), &c, bench_validate, parity_validate)
	}
	if bench.selected("validate_actions", "validate_actions_merge") {
		src := gen_actions_corpus()
		defer delete(src)
		c1 := Validate_Case{src = src, spec = .Yaml_1_2}
		bench.run_with("validate_actions", len(src), &c1, bench_validate, parity_validate)
		c2 := Validate_Case{src = src, spec = .Yaml_Merge}
		bench.run_with("validate_actions_merge", len(src), &c2, bench_validate, parity_validate)
	}
	if bench.selected("validate_logs") {
		src := gen_logs_corpus()
		defer delete(src)
		c := Validate_Case{src = src, spec = .Yaml_1_2}
		bench.run_with("validate_logs", len(src), &c, bench_validate, parity_validate)
	}
	if bench.selected("validate_stream") {
		src := gen_multidoc_stream()
		defer delete(src)
		c := Validate_Case{src = src, spec = .Yaml_1_2}
		bench.run_with("validate_stream", len(src), &c, bench_validate, parity_validate)
	}
}

// ---------------------------------------------------------------------------
// Group 2: DOM Build, Read, & Query
// ---------------------------------------------------------------------------

Build_Case :: struct {
	src:  []u8,
	spec: yaml.Spec,
}

bench_build :: proc(c: ^Build_Case) -> u64 {
	doc, err := yaml.build(c.src, c.spec, {}, context.allocator)
	if err != nil {
		probe_fail("yaml probe: build failed: %v", err)
	}
	defer yaml.destroy(&doc)
	return u64(len(doc.nodes)) * 31 + u64(len(doc.facts)) * 17 + doc.root_close + 1
}

parity_build :: proc(c: ^Build_Case) -> string {
	doc, err := yaml.build(c.src, c.spec, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer yaml.destroy(&doc)
	return fmt.tprintf("nodes=%d facts=%d root_close=%d", len(doc.nodes), len(doc.facts), doc.root_close)
}

Doc_Read_Case :: struct {
	doc: tape.Document,
	arr: tape.Node_Index,
}

bench_read_logs :: proc(c: ^Doc_Read_Case) -> u64 {
	rd := yaml.Reader{doc = &c.doc}
	arr_it, p, err := yaml.children(rd, c.arr, context.allocator)
	if err != nil || p != .Found {
		probe_fail("yaml probe: read_logs children failed: p=%v err=%v", p, err)
	}
	defer tape.destroy_children(&arr_it)

	buf: [256]u8
	entries, num_sum, text_len: u64
	for {
		_, elem, ep := yaml.next_child(rd, &arr_it)
		if ep != .Found {
			break
		}
		entries += 1
		obj_it, op, oerr := yaml.children(rd, elem, context.allocator)
		if oerr != nil || op != .Found {
			probe_fail("yaml probe: read_logs obj children failed: p=%v err=%v", op, oerr)
		}
		for {
			k, v, vp := yaml.next_child(rd, &obj_it)
			if vp != .Found {
				break
			}
			if ks, kok := yaml.node_text(&c.doc, k, buf[:]); kok {
				text_len += u64(len(ks))
			}
			node := c.doc.nodes[v]
			if node.kind == .Number {
				if num, nok := yaml.node_number(&c.doc, v); nok {
					if num.kind == .Int {
						num_sum += num.bits
					} else if num.kind == .Float {
						num_sum += u64(i64(transmute(f64)num.bits))
					}
				}
			} else if node.kind == .String {
				if vs, vok := yaml.node_text(&c.doc, v, buf[:]); vok {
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
	rd := yaml.Reader{doc = &c.doc}
	arr_it, p, err := yaml.children(rd, c.arr, context.allocator)
	if err != nil || p != .Found {
		probe_fail("yaml probe: key_logs children failed: p=%v err=%v", p, err)
	}
	defer tape.destroy_children(&arr_it)

	buf: [128]u8
	entries, status_sum, bytes_sum, id_len: u64
	for {
		_, elem, ep := yaml.next_child(rd, &arr_it)
		if ep != .Found {
			break
		}
		entries += 1
		if sn, sp := yaml.member(rd, elem, "status"); sp == .Found {
			if num, ok := yaml.node_number(&c.doc, sn); ok {
				status_sum += num.bits
			}
		}
		if bn, bp := yaml.member(rd, elem, "bytes"); bp == .Found {
			if num, ok := yaml.node_number(&c.doc, bn); ok {
				bytes_sum += num.bits
			}
		}
		if idn, idp := yaml.member(rd, elem, "id"); idp == .Found {
			if s, ok := yaml.node_text(&c.doc, idn, buf[:]); ok {
				id_len += u64(len(s))
			}
		}
	}
	return entries * 31 + status_sum * 17 + bytes_sum * 7 + id_len + 1
}

parity_key_logs :: proc(c: ^Doc_Read_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_key_logs(c))
}

Query_Case :: struct {
	doc:    tape.Document,
	demand: tape.Demand,
}

bench_query :: proc(c: ^Query_Case) -> u64 {
	qdoc, err := yaml.query(yaml.Reader{doc = &c.doc}, &c.demand, {}, context.allocator)
	if err != nil {
		probe_fail("yaml probe: query failed: %v", err)
	}
	defer yaml.destroy(&qdoc)
	rd := yaml.Reader{doc = &qdoc}
	found: u64
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			node, p, ok := yaml.answer(rd, pi, k)
			if !ok {
				break
			}
			if p == .Found {
				found += 1 + (qdoc.nodes[node].lo & 0xFF)
			}
		}
	}
	return found * 31 + 1
}

parity_query :: proc(c: ^Query_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_query(c))
}

run_build_group :: proc() {
	if !bench.selected("build_k8s", "build_actions", "build_logs", "read_logs", "key_logs", "query_k8s") {
		return
	}
	if bench.selected("build_k8s", "query_k8s") {
		src := gen_k8s_corpus()
		defer delete(src)
		c := Build_Case{src = src, spec = .Yaml_1_2}
		bench.run_with("build_k8s", len(src), &c, bench_build, parity_build)
		if bench.selected("query_k8s") {
			doc, err := yaml.build(src, .Yaml_1_2, {}, context.allocator)
			if err != nil {
				probe_fail("yaml probe: build k8s for query failed: %v", err)
			}
			defer yaml.destroy(&doc)
			p1 := [?]tape.Step{tape.Name("items"), tape.All{}, tape.Name("containers"), tape.All{}, tape.Name("image")}
			p2 := [?]tape.Step{tape.Name("items"), tape.All{}, tape.Name("replicas")}
			dem, derr := yaml.demand_of([][]tape.Step{p1[:], p2[:]}, allocator = context.allocator)
			if derr != nil {
				probe_fail("yaml probe: query demand_of failed: %v", derr)
			}
			defer yaml.destroy(&dem)
			qc := Query_Case{doc = doc, demand = dem}
			bench.run_with("query_k8s", len(src), &qc, bench_query, parity_query)
		}
	}
	if bench.selected("build_actions") {
		src := gen_actions_corpus()
		defer delete(src)
		c := Build_Case{src = src, spec = .Yaml_Merge}
		bench.run_with("build_actions", len(src), &c, bench_build, parity_build)
	}
	if bench.selected("build_logs", "read_logs", "key_logs") {
		src := gen_logs_corpus()
		defer delete(src)
		c := Build_Case{src = src, spec = .Yaml_1_2}
		bench.run_with("build_logs", len(src), &c, bench_build, parity_build)
		if bench.selected("read_logs", "key_logs") {
			doc, err := yaml.build(src, .Yaml_1_2, {}, context.allocator)
			if err != nil {
				probe_fail("yaml probe: build logs for read failed: %v", err)
			}
			defer yaml.destroy(&doc)
			arr, p := yaml.member(yaml.Reader{doc = &doc}, yaml.ROOT, "logs")
			if p != .Found {
				probe_fail("yaml probe: logs missing root.logs")
			}
			rc := Doc_Read_Case{doc = doc, arr = arr}
			bench.run_with("read_logs", len(src), &rc, bench_read_logs, parity_read_logs)
			bench.run_with("key_logs", len(src), &rc, bench_key_logs, parity_key_logs)
		}
	}
}

// ---------------------------------------------------------------------------
// Group 3: Find & Scan
// ---------------------------------------------------------------------------

Find_Case :: struct {
	src:      []u8,
	path:     []tape.Step,
	read:     tape.Read_Options,
	opts:     yaml.Options,
	expected: tape.Presence,
}

bench_find :: proc(c: ^Find_Case) -> u64 {
	ans, err := yaml.find(c.src, c.path, .Yaml_1_2, c.read, c.opts, context.allocator)
	if err != nil || ans.outcome != c.expected {
		probe_fail("yaml probe: find failed: err=%v outcome=%v want=%v", err, ans.outcome, c.expected)
	}
	return ans.lo * 31 + ans.hi * 17 + u64(ans.outcome) * 7 + u64(ans.kind) + 1
}

parity_find :: proc(c: ^Find_Case) -> string {
	ans, err := yaml.find(c.src, c.path, .Yaml_1_2, c.read, c.opts, context.allocator)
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
	doc, err := yaml.scan(c.src, &c.demand, .Yaml_1_2, {}, {}, context.allocator)
	if err != nil {
		probe_fail("yaml probe: scan failed: %v", err)
	}
	defer yaml.destroy(&doc)
	rd := yaml.Reader{doc = &doc}
	ans_total: u64
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			node, p, ok := yaml.answer(rd, pi, k)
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
	doc, err := yaml.scan(c.src, &c.demand, .Yaml_1_2, {}, {}, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer yaml.destroy(&doc)
	rd := yaml.Reader{doc = &doc}
	found := 0
	for pi in 0 ..< len(c.demand.paths) {
		for k := 0; ; k += 1 {
			_, p, ok := yaml.answer(rd, pi, k)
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
	dem, derr := yaml.demand_of(paths, allocator = context.allocator)
	if derr != nil {
		probe_fail("yaml probe: demand_of %s failed: %v", name, derr)
	}
	defer yaml.destroy(&dem)
	c := Scan_Case{src = src, demand = dem}
	bench.run_with(name, len(src), &c, bench_scan, parity_scan)
}

run_find_scan_group :: proc() {
	if !bench.selected(
		"find_logs_first_stop", "find_logs_last", "find_k8s_absent",
		"scan_logs_id", "scan_logs_five", "scan_k8s_images",
	) {
		return
	}
	if bench.selected("find_logs_first_stop", "find_logs_last", "scan_logs_id", "scan_logs_five") {
		logs := gen_logs_corpus()
		defer delete(logs)
		p_first := [3]tape.Step{tape.Name("logs"), tape.Index(0), tape.Name("id")}
		p_last := [3]tape.Step{tape.Name("logs"), tape.Index(-1), tape.Name("id")}
		c_first := Find_Case{src = logs, path = p_first[:], read = {stop_early = true}, opts = {dups = .First}, expected = .Found}
		c_last := Find_Case{src = logs, path = p_last[:], expected = .Found}
		bench.run_with("find_logs_first_stop", len(logs), &c_first, bench_find, parity_find)
		bench.run_with("find_logs_last", len(logs), &c_last, bench_find, parity_find)

		p_id := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("id")}
		p_ts := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("ts")}
		p_level := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("level")}
		p_service := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("service")}
		p_status := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("status")}
		p_bytes := [3]tape.Step{tape.Name("logs"), tape.All{}, tape.Name("bytes")}
		run_scan_one("scan_logs_id", logs, [][]tape.Step{p_id[:]})
		run_scan_one("scan_logs_five", logs, [][]tape.Step{p_ts[:], p_level[:], p_service[:], p_status[:], p_bytes[:]})
	}
	if bench.selected("find_k8s_absent", "scan_k8s_images") {
		k8s := gen_k8s_corpus()
		defer delete(k8s)
		p_abs := [1]tape.Step{tape.Name("no_such_key")}
		c_abs := Find_Case{src = k8s, path = p_abs[:], expected = .Missing}
		bench.run_with("find_k8s_absent", len(k8s), &c_abs, bench_find, parity_find)

		p_img := [5]tape.Step{tape.Name("items"), tape.All{}, tape.Name("containers"), tape.All{}, tape.Name("image")}
		run_scan_one("scan_k8s_images", k8s, [][]tape.Step{p_img[:]})
	}
}

// ---------------------------------------------------------------------------
// Group 4: Typed Unmarshal & Marshal
// ---------------------------------------------------------------------------

Logs_Entry :: struct {
	ts:          string `yaml:"ts"`,
	level:       string `yaml:"level"`,
	service:     string `yaml:"service"`,
	msg:         string `yaml:"msg"`,
	status:      i32    `yaml:"status"`,
	bytes:       i64    `yaml:"bytes"`,
	duration_ms: f64    `yaml:"duration_ms"`,
	id:          string `yaml:"id"`,
}

Logs_Doc :: struct {
	logs: []Logs_Entry `yaml:"logs"`,
}

Unmarshal_Case :: struct {
	src:    []u8,
	plan:   ^yaml.Plan,
	borrow: bool,
	arena:  ^mem.Dynamic_Arena,
	alloc:  runtime.Allocator,
}

unmarshal_tally :: proc(v: ^Logs_Doc) -> (count, sum: u64) {
	count = u64(len(v.logs))
	for e in v.logs {
		sum += u64(e.bytes) + u64(e.status) + u64(len(e.id))
	}
	return
}

bench_unmarshal :: proc(c: ^Unmarshal_Case) -> u64 {
	mem.dynamic_arena_reset(c.arena)
	val: Logs_Doc
	err := yaml.unmarshal(c.src, &val, .Yaml_1_2, {plan = c.plan, borrow_strings = c.borrow}, {}, c.alloc)
	if err != nil {
		probe_fail("yaml probe: unmarshal failed: %v", err)
	}
	count, sum := unmarshal_tally(&val)
	mem.dynamic_arena_reset(c.arena)
	free_all(context.temp_allocator)
	return count * 31 + sum * 17 + 1
}

parity_unmarshal :: proc(c: ^Unmarshal_Case) -> string {
	mem.dynamic_arena_reset(c.arena)
	val: Logs_Doc
	err := yaml.unmarshal(c.src, &val, .Yaml_1_2, {plan = c.plan, borrow_strings = c.borrow}, {}, c.alloc)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	count, sum := unmarshal_tally(&val)
	mem.dynamic_arena_reset(c.arena)
	free_all(context.temp_allocator)
	return fmt.tprintf("count=%d sum=%d", count, sum)
}

Marshal_Case :: struct {
	val:  ^Logs_Doc,
	plan: ^yaml.Plan,
	opts: yaml.Write_Options,
}

bench_marshal :: proc(c: ^Marshal_Case) -> u64 {
	text, err := yaml.marshal(c.val, .Yaml_1_2, c.opts, c.plan, context.allocator)
	if err != nil || len(text) == 0 {
		probe_fail("yaml probe: marshal failed: err=%v len=%d", err, len(text))
	}
	defer delete(text)
	return bytes_checksum(text)
}

parity_marshal :: proc(c: ^Marshal_Case) -> string {
	text, err := yaml.marshal(c.val, .Yaml_1_2, c.opts, c.plan, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(text)
	return fmt.tprintf("bytes=%d chk=%016x", len(text), bytes_checksum(text))
}

run_typed_group :: proc() {
	if !bench.selected("unmarshal_logs_borrow", "unmarshal_logs_copy", "marshal_logs_block", "marshal_logs_flow") {
		return
	}
	src := gen_logs_corpus()
	defer delete(src)
	plan, perr := yaml.plan_make(Logs_Doc)
	if perr != nil {
		probe_fail("yaml probe: plan_make Logs_Doc failed: %v", perr)
	}
	defer yaml.plan_destroy(&plan)

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator, ARENA_BLOCK)
	defer mem.dynamic_arena_destroy(&arena)
	alloc := mem.dynamic_arena_allocator(&arena)

	if bench.selected("unmarshal_logs_borrow") {
		c := Unmarshal_Case{src = src, plan = &plan, borrow = true, arena = &arena, alloc = alloc}
		bench.run_with("unmarshal_logs_borrow", len(src), &c, bench_unmarshal, parity_unmarshal)
	}
	if bench.selected("unmarshal_logs_copy") {
		c := Unmarshal_Case{src = src, plan = &plan, borrow = false, arena = &arena, alloc = alloc}
		bench.run_with("unmarshal_logs_copy", len(src), &c, bench_unmarshal, parity_unmarshal)
	}
	if bench.selected("marshal_logs_block", "marshal_logs_flow") {
		mem.dynamic_arena_reset(&arena)
		val: Logs_Doc
		if err := yaml.unmarshal(src, &val, .Yaml_1_2, {plan = &plan, borrow_strings = true}, {}, alloc); err != nil {
			probe_fail("yaml probe: setup marshal unmarshal failed: %v", err)
		}
		if bench.selected("marshal_logs_block") {
			sample, serr := yaml.marshal(&val, .Yaml_1_2, {indent = 2}, &plan, context.allocator)
			if serr != nil {
				probe_fail("yaml probe: setup marshal block failed: %v", serr)
			}
			out_len := len(sample)
			delete(sample)
			mc := Marshal_Case{val = &val, plan = &plan, opts = {indent = 2}}
			bench.run_with("marshal_logs_block", out_len, &mc, bench_marshal, parity_marshal)
		}
		if bench.selected("marshal_logs_flow") {
			sample, serr := yaml.marshal(&val, .Yaml_1_2, {}, &plan, context.allocator)
			if serr != nil {
				probe_fail("yaml probe: setup marshal flow failed: %v", serr)
			}
			out_len := len(sample)
			delete(sample)
			mc := Marshal_Case{val = &val, plan = &plan, opts = {}}
			bench.run_with("marshal_logs_flow", out_len, &mc, bench_marshal, parity_marshal)
		}
	}
}

// ---------------------------------------------------------------------------
// Group 5: Write (Block + Flow)
// ---------------------------------------------------------------------------

Write_Case :: struct {
	doc:  tape.Document,
	opts: yaml.Write_Options,
}

bench_write :: proc(c: ^Write_Case) -> u64 {
	out, _, err := yaml.write(&c.doc, .Yaml_1_2, c.opts, context.allocator)
	if err != nil {
		probe_fail("yaml probe: write failed: %v", err)
	}
	defer delete(out)
	return bytes_checksum(out)
}

parity_write :: proc(c: ^Write_Case) -> string {
	out, dropped, err := yaml.write(&c.doc, .Yaml_1_2, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer delete(out)
	return fmt.tprintf("bytes=%d dropped=%v chk=%016x", len(out), dropped, bytes_checksum(out))
}

run_write_group :: proc() {
	if !bench.selected("write_k8s_block", "write_k8s_flow", "write_k8s_sorted", "write_logs_block", "write_logs_flow") {
		return
	}
	if bench.selected("write_k8s_block", "write_k8s_flow", "write_k8s_sorted") {
		src := gen_k8s_corpus()
		defer delete(src)
		doc, berr := yaml.build(src, .Yaml_1_2, {}, context.allocator)
		if berr != nil {
			probe_fail("yaml probe: build k8s for write failed: %v", berr)
		}
		defer yaml.destroy(&doc)
		c_blk := Write_Case{doc = doc, opts = {indent = 2}}
		bench.run_with("write_k8s_block", len(src), &c_blk, bench_write, parity_write)
		c_flw := Write_Case{doc = doc, opts = {}}
		bench.run_with("write_k8s_flow", len(src), &c_flw, bench_write, parity_write)
		c_srt := Write_Case{doc = doc, opts = {indent = 2, sort_keys = true}}
		bench.run_with("write_k8s_sorted", len(src), &c_srt, bench_write, parity_write)
	}
	if bench.selected("write_logs_block", "write_logs_flow") {
		src := gen_logs_corpus()
		defer delete(src)
		doc, berr := yaml.build(src, .Yaml_1_2, {}, context.allocator)
		if berr != nil {
			probe_fail("yaml probe: build logs for write failed: %v", berr)
		}
		defer yaml.destroy(&doc)
		c_blk := Write_Case{doc = doc, opts = {indent = 2}}
		bench.run_with("write_logs_block", len(src), &c_blk, bench_write, parity_write)
		c_flw := Write_Case{doc = doc, opts = {}}
		bench.run_with("write_logs_flow", len(src), &c_flw, bench_write, parity_write)
	}
}

// ---------------------------------------------------------------------------
// Group 6: Byte-Preserving Edit & Splice
// ---------------------------------------------------------------------------

Edit_Case :: struct {
	doc:       tape.Document,
	ov:        yaml.Overlay,
	opts:      yaml.Edit_Options,
	do_splice: bool,
}

bench_edit :: proc(c: ^Edit_Case) -> u64 {
	if c.do_splice {
		spliced, res, err := yaml.commit_document(&c.ov, .Yaml_1_2, c.opts, context.allocator)
		if err != nil {
			probe_fail("yaml probe: commit_document failed: %v", err)
		}
		defer yaml.destroy(&spliced)
		defer edit.destroy_commit_result(&res)
		return bytes_checksum(res.bytes) ~ (u64(len(spliced.nodes)) * 13)
	}
	res, err := yaml.commit(&c.ov, .Yaml_1_2, c.opts, context.allocator)
	if err != nil {
		probe_fail("yaml probe: commit failed: %v", err)
	}
	defer edit.destroy_commit_result(&res)
	return bytes_checksum(res.bytes)
}

parity_edit :: proc(c: ^Edit_Case) -> string {
	if c.do_splice {
		spliced, res, err := yaml.commit_document(&c.ov, .Yaml_1_2, c.opts, context.allocator)
		if err != nil {
			return fmt.tprintf("err=%v", err)
		}
		defer yaml.destroy(&spliced)
		defer edit.destroy_commit_result(&res)
		return fmt.tprintf("bytes=%d nodes=%d chk=%016x", len(res.bytes), len(spliced.nodes), bytes_checksum(res.bytes))
	}
	res, err := yaml.commit(&c.ov, .Yaml_1_2, c.opts, context.allocator)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer edit.destroy_commit_result(&res)
	return fmt.tprintf("bytes=%d chk=%016x", len(res.bytes), bytes_checksum(res.bytes))
}

run_edit_group :: proc() {
	if !bench.selected("edit_k8s_scalar", "edit_k8s_splice", "edit_k8s_insert", "edit_k8s_reflow") {
		return
	}
	src := gen_k8s_corpus()
	defer delete(src)
	doc, berr := yaml.build(src, .Yaml_1_2, {}, context.allocator)
	if berr != nil {
		probe_fail("yaml probe: build k8s for edit failed: %v", berr)
	}
	defer yaml.destroy(&doc)

	if bench.selected("edit_k8s_scalar", "edit_k8s_splice") {
		ov: yaml.Overlay
		if e := yaml.edit_init(&ov, &doc, context.allocator); e != nil {
			probe_fail("yaml probe: edit_init k8s failed: %v", e)
		}
		defer yaml.edit_destroy(&ov)
		if _, e := edit.set_path(&ov, {tape.Name("items"), tape.Index(0), tape.Name("replicas")}, edit.val_int(9)); e != nil {
			probe_fail("yaml probe: edit set_path k8s[0] failed: %v", e)
		}
		if _, e := edit.set_path(&ov, {tape.Name("items"), tape.Index(50), tape.Name("replicas")}, edit.val_int(12)); e != nil {
			probe_fail("yaml probe: edit set_path k8s[50] failed: %v", e)
		}
		if _, e := edit.set_path(&ov, {tape.Name("metadata"), tape.Name("revision")}, edit.val_int(43)); e != nil {
			probe_fail("yaml probe: edit set_path revision failed: %v", e)
		}
		c1 := Edit_Case{doc = doc, ov = ov}
		bench.run_with("edit_k8s_scalar", len(src), &c1, bench_edit, parity_edit)
		c2 := Edit_Case{doc = doc, ov = ov, do_splice = true}
		bench.run_with("edit_k8s_splice", len(src), &c2, bench_edit, parity_edit)
	}
	if bench.selected("edit_k8s_insert") {
		ov: yaml.Overlay
		if e := yaml.edit_init(&ov, &doc, context.allocator); e != nil {
			probe_fail("yaml probe: edit_init k8s insert failed: %v", e)
		}
		defer yaml.edit_destroy(&ov)
		lbl_n, lp := yaml.member(yaml.Reader{doc = &doc}, yaml.ROOT, "metadata")
		if lp != .Found {
			probe_fail("yaml probe: k8s missing metadata")
		}
		mh, herr := edit.handle_for_base(&ov, lbl_n)
		if herr != nil {
			probe_fail("yaml probe: handle_for_base failed: %v", herr)
		}
		if _, e := edit.insert_member(&ov, mh, 0, "owner", edit.val_string("platform-core")); e != nil {
			probe_fail("yaml probe: insert_member failed: %v", e)
		}
		c := Edit_Case{doc = doc, ov = ov}
		bench.run_with("edit_k8s_insert", len(src), &c, bench_edit, parity_edit)
	}
	if bench.selected("edit_k8s_reflow") {
		ov: yaml.Overlay
		if e := yaml.edit_init(&ov, &doc, context.allocator); e != nil {
			probe_fail("yaml probe: edit_init k8s reflow failed: %v", e)
		}
		defer yaml.edit_destroy(&ov)
		if _, e := edit.set_path(&ov, {tape.Name("metadata"), tape.Name("revision")}, edit.val_int(99)); e != nil {
			probe_fail("yaml probe: edit set_path reflow failed: %v", e)
		}
		c := Edit_Case{doc = doc, ov = ov, opts = {reflow = true}}
		bench.run_with("edit_k8s_reflow", len(src), &c, bench_edit, parity_edit)
	}
}

// ---------------------------------------------------------------------------
// Group 7: Multi-Document Records (Sequential + Parallel)
// ---------------------------------------------------------------------------

Records_Case :: struct {
	src:    []u8,
	runner: ^tape.Runner,
	find_p: []tape.Step,
	demand: tape.Demand,
	mode:   enum { Validate, Find, Scan },
}

bench_records :: proc(c: ^Records_Case) -> u64 {
	r := yaml.records_open(c.src, .Concatenated, .Yaml_1_2, {runner = c.runner})
	defer tape.destroy(&r)

	recs: [RECORD_BATCH]tape.Record
	total, sum: u64
	switch c.mode {
	case .Validate:
		for {
			n := yaml.records_validate(&r, recs[:], context.allocator)
			if n < len(recs) {
				break
			}
		}
		total = r.index
		sum = r.pos & 0xFFFF
	case .Find:
		ans: [RECORD_BATCH]tape.Span_Answer
		for {
			n := yaml.records_find(&r, c.find_p, recs[:], ans[:], {}, context.allocator)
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
			n := yaml.records_scan(&r, &c.demand, recs[:], docs[:], {}, context.allocator)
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
		probe_fail("yaml probe: records failed: %v", r.err)
	}
	return total * 31 + sum * 17 + 1
}

parity_records :: proc(c: ^Records_Case) -> string {
	return fmt.tprintf("sum=%016x", bench_records(c))
}

run_records_group :: proc(runner: ^tape.Runner) {
	if !bench.selected(
		"records_validate_stream", "records_validate_stream_par",
		"records_find_stream", "records_find_stream_par",
		"records_scan_stream", "records_scan_stream_par",
	) {
		return
	}
	src := gen_multidoc_stream()
	defer delete(src)

	find_p := [2]tape.Step{tape.Name("meta"), tape.Name("bytes")}
	c_val := Records_Case{src = src, mode = .Validate}
	bench.run_with("records_validate_stream", len(src), &c_val, bench_records, parity_records)
	c_val_par := Records_Case{src = src, runner = runner, mode = .Validate}
	bench.run_with("records_validate_stream_par", len(src), &c_val_par, bench_records, parity_records)

	c_find := Records_Case{src = src, find_p = find_p[:], mode = .Find}
	bench.run_with("records_find_stream", len(src), &c_find, bench_records, parity_records)
	c_find_par := Records_Case{src = src, runner = runner, find_p = find_p[:], mode = .Find}
	bench.run_with("records_find_stream_par", len(src), &c_find_par, bench_records, parity_records)

	if bench.selected("records_scan_stream", "records_scan_stream_par") {
		p1 := [1]tape.Step{tape.Name("id")}
		p2 := [2]tape.Step{tape.Name("meta"), tape.Name("bytes")}
		dem, derr := yaml.demand_of([][]tape.Step{p1[:], p2[:]}, allocator = context.allocator)
		if derr != nil {
			probe_fail("yaml probe: records demand_of failed: %v", derr)
		}
		defer yaml.destroy(&dem)
		c_scan := Records_Case{src = src, demand = dem, mode = .Scan}
		bench.run_with("records_scan_stream", len(src), &c_scan, bench_records, parity_records)
		c_scan_par := Records_Case{src = src, runner = runner, demand = dem, mode = .Scan}
		bench.run_with("records_scan_stream_par", len(src), &c_scan_par, bench_records, parity_records)
	}
}

// ---------------------------------------------------------------------------
// Group 8: Model Load & Dump
// ---------------------------------------------------------------------------

Model_Log_Record :: struct {
	ts:          string `model:"pattern=^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$"`,
	level:       string `model:"pattern=^(trace|debug|info|warn|error)$"`,
	service:     string `model:"len>=1,len<=16"`,
	msg:         string `model:"len>=1,len<=200"`,
	status:      i64    `model:">=100,<=599"`,
	bytes:       i64    `model:">=0"`,
	duration_ms: f64    `model:">=0,<=60000"`,
	id:          string `model:"pattern=^req-[0-9a-f]{8}$"`,
	region:      string `model:"len<=16"`,
}

Model_Case :: struct {
	reg:    model.Registry,
	m:      model.Model(Model_Log_Record),
	buf:    []u8,
	docs:   [][]u8,
	bytes:  int,
	values: []Model_Log_Record,
	hold:   mem.Dynamic_Arena,
	arena:  mem.Dynamic_Arena,
	alloc:  runtime.Allocator,
	wopts:  yaml.Write_Options,
}

bench_model_load :: proc(c: ^Model_Case) -> u64 {
	accepted, sum: u64
	for doc in c.docs {
		v: Model_Log_Record
		if lerr := yaml.load(&c.m, doc, &v, .Yaml_1_2, nil, {}, c.alloc); lerr != nil {
			probe_fail("yaml probe: model load failed: %v", lerr)
		}
		accepted += 1
		sum += u64(v.bytes)
		free_all(context.temp_allocator)
	}
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	return sum * 31 + accepted + 1
}

parity_model_load :: proc(c: ^Model_Case) -> string {
	accepted, sum: u64
	for doc in c.docs {
		v: Model_Log_Record
		if lerr := yaml.load(&c.m, doc, &v, .Yaml_1_2, nil, {}, c.alloc); lerr != nil {
			return fmt.tprintf("err=%v", lerr)
		}
		accepted += 1
		sum += u64(v.bytes)
		free_all(context.temp_allocator)
	}
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	return fmt.tprintf("accepted=%d sum=%d", accepted, sum)
}

bench_model_dump :: proc(c: ^Model_Case) -> u64 {
	total_bytes: u64
	for &v in c.values {
		text, derr := yaml.dump(&c.m, &v, {}, c.wopts, nil, c.alloc)
		if derr != nil || len(text) == 0 {
			probe_fail("yaml probe: model dump failed: %v", derr)
		}
		total_bytes += u64(len(text))
		free_all(context.temp_allocator)
	}
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	return total_bytes * 31 + u64(len(c.values)) + 1
}

parity_model_dump :: proc(c: ^Model_Case) -> string {
	total_bytes: u64
	for &v in c.values {
		text, derr := yaml.dump(&c.m, &v, {}, c.wopts, nil, c.alloc)
		if derr != nil {
			return fmt.tprintf("err=%v", derr)
		}
		total_bytes += u64(len(text))
		free_all(context.temp_allocator)
	}
	mem.dynamic_arena_reset(&c.arena)
	free_all(context.temp_allocator)
	return fmt.tprintf("records=%d bytes=%d", len(c.values), total_bytes)
}

run_model_group :: proc() {
	if !bench.selected("model_load_logs", "model_dump_logs_block", "model_dump_logs_flow") {
		return
	}
	c: Model_Case
	mem.dynamic_arena_init(&c.hold, context.allocator, context.allocator, ARENA_BLOCK)
	mem.dynamic_arena_init(&c.arena, context.allocator, context.allocator, ARENA_BLOCK)
	c.alloc = mem.dynamic_arena_allocator(&c.arena)
	defer {
		model.destroy(&c.m)
		model.destroy(&c.reg)
		delete(c.values)
		delete(c.docs)
		delete(c.buf)
		mem.dynamic_arena_destroy(&c.hold)
		mem.dynamic_arena_destroy(&c.arena)
	}

	if rerr := model.register_default(&c.reg, Model_Log_Record, "region", "local"); rerr != nil {
		probe_fail("yaml probe: model register_default failed: %v", rerr)
	}
	m, cerr := model.compile(&c.reg, Model_Log_Record)
	if cerr != nil {
		probe_fail("yaml probe: model compile failed: %v", cerr)
	}
	c.m = m
	c.buf, c.docs, c.bytes = gen_model_log_docs()

	if bench.selected("model_load_logs") {
		bench.run_with("model_load_logs", c.bytes, &c, bench_model_load, parity_model_load)
	}
	if bench.selected("model_dump_logs_block", "model_dump_logs_flow") {
		hold := mem.dynamic_arena_allocator(&c.hold)
		c.values = make([]Model_Log_Record, len(c.docs))
		for doc, i in c.docs {
			if lerr := yaml.load(&c.m, doc, &c.values[i], .Yaml_1_2, nil, {}, hold); lerr != nil {
				probe_fail("yaml probe: model setup load[%d] failed: %v", i, lerr)
			}
			free_all(context.temp_allocator)
		}
		if bench.selected("model_dump_logs_block") {
			c.wopts = {indent = 2}
			bench.run_with("model_dump_logs_block", c.bytes, &c, bench_model_dump, parity_model_dump)
		}
		if bench.selected("model_dump_logs_flow") {
			c.wopts = {}
			bench.run_with("model_dump_logs_flow", c.bytes, &c, bench_model_dump, parity_model_dump)
		}
	}
}

// ---------------------------------------------------------------------------
// Group 9: Streaming Schema Check
// ---------------------------------------------------------------------------

Check_Case :: struct {
	src:  []u8,
	plan: ^check.Plan,
}

bench_check :: proc(c: ^Check_Case) -> u64 {
	res := yaml.check(c.src, c.plan, .Yaml_1_2, {}, nil, context.allocator)
	defer check.result_destroy(&res)
	if !res.valid {
		probe_fail("yaml probe: check failed: err=%v", res.err)
	}
	return u64(len(c.src)) * 31 + 1
}

parity_check :: proc(c: ^Check_Case) -> string {
	res := yaml.check(c.src, c.plan, .Yaml_1_2, {}, nil, context.allocator)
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
		probe_fail("yaml probe: compile logs plan failed: %v", cerr)
	}
	return plan
}

run_check_group :: proc() {
	if !bench.selected("check_logs") {
		return
	}
	src := gen_logs_corpus()
	defer delete(src)
	plan := build_logs_plan()
	defer check.plan_destroy(&plan)
	c := Check_Case{src = src, plan = &plan}
	bench.run_with("check_logs", len(src), &c, bench_check, parity_check)
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

main :: proc() {
	pool: host.Pool
	runner: ^tape.Runner
	if bench.selected("records_validate_stream_par", "records_find_stream_par", "records_scan_stream_par") {
		if perr := host.pool_init(&pool, PAR_THREADS); perr != nil {
			probe_fail("yaml probe: pool_init failed: %v", perr)
		}
		runner = &pool.runner
	}
	defer if runner != nil {
		host.pool_destroy(&pool)
	}

	run_validate_group()
	run_build_group()
	run_find_scan_group()
	run_typed_group()
	run_write_group()
	run_edit_group()
	run_records_group(runner)
	run_model_group()
	run_check_group()
}
