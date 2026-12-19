package sq_probe

import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:engine"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// Benchmark probe for Stury Query (`sq`): compile/plan latency, narrow JSON point scans,
// zero-DOM streaming folds (`count`, `sum`, early-stop `first_if`), filter/projection over
// JSON/NDJSON/CSV, algebraic grouping, hash-indexed auxiliary joins, raw-source regex search,
// and lossless `update { ... }` commits through `stury.sq_edit`.
//
// Every timed case receives raw input bytes and runs end-to-end through `stury.sq_eval` or
// `stury.sq_edit`; no DOM is built before timing. Matching jq and SQL cases run through
// `stury.jq_run` and `stury.sql_eval` over identical raw bytes with three-way byte parity.

CSV_MAX_BYTES :: 4 << 20
SYNTH_ROWS :: 20000
SEARCH_LINES :: 24000
SEARCH_ERROR_EVERY :: 750
FNV_OFFSET :: u64(14695981039346656037)
FNV_PRIME :: u64(1099511628211)

SERVICES := [9]string{
	"checkout", "cart", "auth", "search", "shipping",
	"payments", "inventory", "profile", "edge",
}

REGIONS := [4]string{"us-east", "us-west", "eu-west", "ap-south"}

COMPILE_QUERIES := [10]string{
	`input.a.b`,
	`update { set input.a = 9 }`,
	`for o in input { where o.status >= 450; yield { id: o.id, service: o.service, bytes: o.bytes } }`,
	`count(inputs)`,
	`sum(inputs[*].amount)`,
	`first(for o in inputs { where o.id == 12345; yield o })`,
	`group o in input by k = o.region into rows { yield { k, n: count(rows), s: sum(rows[*].amount) } }`,
	`for o in input { left_join s in sources.svcs on o.service == s.name; yield { id: o.id, owner: s.owner ?? 'none' } }`,
	`search(raw(input), ~r/TODO:\s+(?<who>\w+)/)`,
	`check { assert input.name != '' else 'name empty' }`,
}

SQ_FILTER_ARRAY :: `for r in input { where r.status >= 450; yield { id: r.id, service: r.service, amount: r.amount } }`
SQ_FILTER_LOGS :: `for r in input.logs { where r.status >= 450; yield { id: r.id, service: r.service, bytes: r.bytes } }`
JQ_FILTER_LOGS :: `.logs[] | select(.status >= 450) | {id: .id, service: .service, bytes: .bytes}`
SQL_FILTER_LOGS :: `SELECT id, service, bytes FROM _.logs WHERE status >= 450`

SQ_FILTER_NDJSON :: `for r in [input] { where r.status >= 450; yield { id: r.id, service: r.service, bytes: r.bytes } }`
JQ_FILTER_NDJSON :: `select(.status >= 450) | {id: .id, service: .service, bytes: .bytes}`
SQL_FILTER_NDJSON :: `SELECT id, service, bytes FROM _ WHERE status >= 450`

SQ_FILTER_CSV :: `for r in [input] { where r.qty > 5000 and r.ok; yield { id: r.id, code: r.code, qty: r.qty } }`
JQ_FILTER_CSV :: `select(.qty > 5000 and .ok == true) | {id: .id, code: .code, qty: .qty}`
SQL_FILTER_CSV :: `SELECT id, code, qty FROM _ WHERE qty > 5000 AND ok = true`

SQ_COUNT_JSON :: `{ n: count(input.logs) }`
JQ_COUNT_JSON :: `{n: (.logs | length)}`
SQL_COUNT_JSON :: `SELECT COUNT(*) AS n FROM _.logs`

SQ_SUM_JSON :: `{ s: sum(input.logs[*].bytes) }`
JQ_SUM_JSON :: `{s: ([.logs[].bytes] | add)}`
SQL_SUM_JSON :: `SELECT SUM(bytes) AS s FROM _.logs`

SQ_GROUP_LOGS :: `group o in input.logs by k = o.service into rows { order by k; yield { k, n: count(rows), s: sum(rows[*].bytes) } }`
JQ_GROUP_LOGS :: `.logs | group_by(.service) | map({k: .[0].service, n: length, s: (map(.bytes) | add)}) | .[]`
SQL_GROUP_LOGS :: `SELECT service AS k, COUNT(*) AS n, SUM(bytes) AS s FROM _.logs GROUP BY service ORDER BY k`

SQ_JOIN_LOGS :: `for o in input.logs { where o.status >= 450; left_join s in sources.svcs on o.service == s.name; yield { id: o.id, owner: s.owner ?? 'none' } }`
JQ_JOIN_LOGS :: `.logs[] | select(.status >= 450) | left_join($svcs; .service; .name) | {id: .[0].id, owner: (.[1].owner // "none")}`
SQL_JOIN_LOGS :: `SELECT l.id AS id, COALESCE(s.owner, 'none') AS owner FROM _.logs l LEFT JOIN svcs s ON l.service = s.name WHERE l.status >= 450`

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
		probe_fail("sq probe: cannot read %s: %v", path, err)
	}
	return data
}

@(private = "file")
slice_rows_prefix :: proc(src: []u8, max_bytes: int) -> []u8 {
	if len(src) <= max_bytes { return src }
	cut := max_bytes
	for cut > 0 && src[cut - 1] != '\n' { cut -= 1 }
	return src[:cut] if cut > 0 else src
}

@(private = "file")
any_selected :: proc(names: []string) -> bool {
	for n in names {
		if bench.selected(n) { return true }
	}
	return false
}

@(private = "file")
fnv_bytes :: proc(h: u64, b: []u8) -> u64 {
	x := h
	for c in b { x = (x ~ u64(c)) * FNV_PRIME }
	return x
}

Emit_Sink :: struct {
	count: u64,
	bytes: u64,
	hash:  u64,
}

@(private = "file")
emit_hash :: proc(ctx: rawptr, b: []u8) -> bool {
	s := (^Emit_Sink)(ctx)
	s.count += 1
	s.bytes += u64(len(b))
	s.hash = (fnv_bytes(s.hash, b) ~ 0xff) * FNV_PRIME
	return true
}

@(private = "file")
sink_checksum :: proc(s: Emit_Sink) -> u64 {
	return s.count * 1000003 + (s.hash ~ (s.bytes * 31)) + 1
}

@(private = "file")
sink_parity :: proc(s: Emit_Sink) -> string {
	return fmt.tprintf("count=%d bytes=%d hash=%016x", s.count, s.bytes, s.hash)
}

@(private = "file")
must_sq_compile :: proc(src: string) -> ^stury.Sq_Program {
	prog, err, msg := stury.sq_compile(src)
	if err != .None || prog == nil {
		if len(msg) > 0 {
			fmt.eprintfln("sq probe: sq_compile error: %s", msg)
			delete(msg)
		}
		probe_fail("sq probe: sq_compile failed (%v): %s", err, src)
	}
	if len(msg) > 0 { delete(msg) }
	return prog
}

@(private = "file")
must_jq_compile :: proc(src: string, opts := jq.Compile_Options{}) -> ^stury.Jq_Program {
	prog, errs := stury.jq_compile(src, opts)
	if len(errs) > 0 || prog == nil {
		probe_fail("sq probe: jq_compile failed (%d errors): %s", len(errs), src)
	}
	return prog
}

@(private = "file")
must_sql_compile :: proc(src: string, opts := stury.Sql_Compile_Options{}) -> ^stury.Sql_Program {
	prog, cerr := stury.sql_compile(src, opts)
	if prog == nil || cerr.kind != .None {
		probe_fail("sq probe: sql_compile failed (%v): %s", cerr.kind, cerr.message)
	}
	return prog
}

Query_Prog :: union {
	^stury.Sq_Program,
	^stury.Jq_Program,
	^stury.Sql_Program,
}

Query_Case :: struct {
	prog: Query_Prog,
	src:  []u8,
	spec: stury.Spec,
	opts: stury.Query_Options,
}

@(private = "file")
eval_query_sink :: proc(c: ^Query_Case) -> Emit_Sink {
	sink := Emit_Sink{hash = FNV_OFFSET}
	res: stury.Query_Result
	switch p in c.prog {
	case ^stury.Sq_Program:  res = stury.sq_eval(p, c.src, c.spec, emit_hash, &sink, c.opts)
	case ^stury.Jq_Program:  res = stury.jq_run(p, c.src, c.spec, emit_hash, &sink, c.opts)
	case ^stury.Sql_Program: res = stury.sql_eval(p, c.src, c.spec, emit_hash, &sink, c.opts)
	}
	defer stury.query_result_destroy(&res)
	if res.err != .None {
		probe_fail("sq probe: query eval failed: %v %s", res.err, res.message)
	}
	return sink
}

@(private = "file")
bench_query :: proc(c: ^Query_Case) -> u64 {
	return sink_checksum(eval_query_sink(c))
}

@(private = "file")
parity_query :: proc(c: ^Query_Case) -> string {
	return sink_parity(eval_query_sink(c))
}

@(private = "file")
run_query_case :: proc(name: string, prog: Query_Prog, src: []u8, spec: stury.Spec, opts := stury.Query_Options{}) {
	if !bench.selected(name) { return }
	c := Query_Case{prog = prog, src = src, spec = spec, opts = opts}
	bench.run_with(name, len(src), &c, bench_query, parity_query)
}

@(private = "file")
run_three_way :: proc(
	tag: string,
	sq_name, jq_name, sql_name: string,
	sq_src, jq_src, sql_src: string,
	src: []u8,
	spec: stury.Spec,
	opts := stury.Query_Options{},
	jq_opts := jq.Compile_Options{},
	sql_opts := stury.Sql_Compile_Options{},
) {
	if !bench.selected(sq_name, jq_name, sql_name) { return }
	sq_p := must_sq_compile(sq_src)
	jq_p := must_jq_compile(jq_src, jq_opts)
	sql_p := must_sql_compile(sql_src, sql_opts)
	defer stury.sq_destroy(sq_p)
	defer stury.jq_destroy(jq_p)
	defer stury.sql_destroy(sql_p)
	sq_c := Query_Case{prog = sq_p, src = src, spec = spec, opts = opts}
	jq_c := Query_Case{prog = jq_p, src = src, spec = spec, opts = opts}
	sql_c := Query_Case{prog = sql_p, src = src, spec = spec, opts = opts}
	s_sq := eval_query_sink(&sq_c)
	s_jq := eval_query_sink(&jq_c)
	s_sql := eval_query_sink(&sql_c)
	if s_sq != s_jq || s_sq != s_sql {
		probe_fail("sq probe: %s parity mismatch: sq(%s) jq(%s) sql(%s)", tag, sink_parity(s_sq), sink_parity(s_jq), sink_parity(s_sql))
	}
	run_query_case(sq_name, sq_p, src, spec, opts)
	run_query_case(jq_name, jq_p, src, spec, opts)
	run_query_case(sql_name, sql_p, src, spec, opts)
}

@(private = "file")
expect_route :: proc(
	name: string,
	prog: ^stury.Sq_Program,
	spec: stury.Spec,
	framing: engine.Framing,
	input_bytes: int,
	want: engine.Route_Kind,
	slurp := false,
) {
	plan := stury.sq_plan(prog)
	dec := engine.decide(plan, spec, framing, stury.build_route_options({
		input_bytes     = input_bytes,
		slurp           = slurp,
		avail_callbacks = stury.sq_avail_callbacks(prog, plan),
	}))
	if dec.kind != want {
		probe_fail("sq probe: %s routed to %v, want %v", name, dec.kind, want)
	}
}

@(private = "file")
expect_fold_hint :: proc(name: string, prog: ^stury.Sq_Program, want: query.Fold_Kind) {
	plan := stury.sq_plan(prog)
	if plan.hints.fold.kind != want {
		probe_fail("sq probe: %s fold hint %v, want %v", name, plan.hints.fold.kind, want)
	}
}

// ---------------------------------------------------------------------------
// Fixture builders (raw bytes only; no DOM)
// ---------------------------------------------------------------------------

@(private = "file")
build_aux_services_json :: proc() -> []u8 {
	sb := strings.builder_make(0, 512)
	strings.write_byte(&sb, '[')
	for i in 0 ..< 8 {
		if i > 0 { strings.write_byte(&sb, ',') }
		fmt.sbprintf(&sb, `{{"name":"%s","owner":"team-%d","tier":%d}}`, SERVICES[i], i & 3, (i % 3) + 1)
	}
	strings.write_byte(&sb, ']')
	return transmute([]u8)strings.to_string(sb)
}

@(private = "file")
build_events_fixtures :: proc(count: int) -> (ndjson: []u8, json_array: []u8) {
	nb := strings.builder_make(0, count * 118)
	jb := strings.builder_make(0, count * 116 + 2)
	strings.write_byte(&jb, '[')
	for i in 0 ..< count {
		svc := SERVICES[i % len(SERVICES)]
		region := REGIONS[(i * 3 + i / 11) % len(REGIONS)]
		status := 200 + (i * 37) % 300
		amount := 1 + (i * 104729) % 1000
		fmt.sbprintf(&nb, `{{"id":%d,"service":"%s","region":"%s","status":%d,"amount":%d}}`, i + 1, svc, region, status, amount)
		strings.write_byte(&nb, '\n')
		if i > 0 { strings.write_byte(&jb, ',') }
		fmt.sbprintf(&jb, `{{"id":%d,"service":"%s","region":"%s","status":%d,"amount":%d}}`, i + 1, svc, region, status, amount)
	}
	strings.write_byte(&jb, ']')
	return transmute([]u8)strings.to_string(nb), transmute([]u8)strings.to_string(jb)
}

@(private = "file")
build_search_text :: proc(count: int) -> []u8 {
	sb := strings.builder_make(0, count * 78)
	for i in 0 ..< count {
		svc := SERVICES[i % len(SERVICES)]
		if i % SEARCH_ERROR_EVERY == SEARCH_ERROR_EVERY - 1 {
			fmt.sbprintf(&sb, "2026-10-03T04:%02d:%02dZ ERROR svc=%s msg=upstream refused attempt=%d\n", (i / 60) % 60, i % 60, svc, i + 1)
		} else {
			fmt.sbprintf(&sb, "2026-10-03T04:%02d:%02dZ INFO svc=%s msg=request completed status=200\n", (i / 60) % 60, i % 60, svc)
		}
	}
	return transmute([]u8)strings.to_string(sb)
}

@(private = "file")
build_update_jsonc :: proc(count: int) -> []u8 {
	sb := strings.builder_make(0, count * 96 + 256)
	strings.write_string(&sb, "// header comment: keep\n{\n  \"title\": \"old\",\n  \"meta\": {\"theme\": \"light\" /* inline keep */, \"count\": 0},\n  \"items\": [\n")
	for i in 0 ..< count {
		if i > 0 { strings.write_string(&sb, ",\n") }
		if i % 16 == 0 { fmt.sbprintf(&sb, "    // item %d comment\n", i) }
		fmt.sbprintf(&sb, `    {{"id":%d,"service":"%s","amount":%d,"status":%d}}`, i + 1, SERVICES[i % len(SERVICES)], 1 + (i * 31) % 500, 200 + (i * 37) % 300)
	}
	strings.write_string(&sb, "\n  ]\n}\n")
	return transmute([]u8)strings.to_string(sb)
}

// ---------------------------------------------------------------------------
// Case executors & workload blocks
// ---------------------------------------------------------------------------

Compile_Case :: struct {
	n: int,
}

@(private = "file")
bench_sq_compile :: proc(c: ^Compile_Case) -> u64 {
	acc := u64(1)
	for q, i in COMPILE_QUERIES {
		prog, err, msg := stury.sq_compile(q)
		if err != .None || prog == nil {
			if len(msg) > 0 {
				fmt.eprintfln("sq probe: compile_queries[%d] error: %s", i, msg)
				delete(msg)
			}
			probe_fail("sq probe: compile_queries[%d] failed: %v", i, err)
		}
		if len(msg) > 0 { delete(msg) }
		plan := stury.sq_plan(prog)
		acc = acc * 31 + u64(plan.main.mode) * 17 + u64(plan.hints.fold.kind) * 13 + u64(plan.hints.split.kind) * 7 + 1
		stury.sq_destroy(prog)
	}
	return acc + u64(c.n)
}

@(private = "file")
parity_sq_compile :: proc(c: ^Compile_Case) -> string {
	return fmt.tprintf("queries=%d sum=%016x", c.n, bench_sq_compile(c))
}

Update_Case :: struct {
	prog: ^stury.Sq_Program,
	src:  []u8,
	spec: stury.Spec,
	opts: stury.Query_Options,
}

@(private = "file")
bench_sq_edit :: proc(c: ^Update_Case) -> u64 {
	out, res := stury.sq_edit(c.prog, c.src, c.spec, c.opts)
	defer stury.query_result_destroy(&res)
	if res.err != .None {
		if out != nil { delete(out) }
		probe_fail("sq probe: sq_edit failed: %v %s", res.err, res.message)
	}
	chk := fnv_bytes(FNV_OFFSET, out)
	n := u64(len(out))
	if out != nil { delete(out) }
	return n * 31 + chk + 1
}

@(private = "file")
parity_sq_edit :: proc(c: ^Update_Case) -> string {
	out, res := stury.sq_edit(c.prog, c.src, c.spec, c.opts)
	defer stury.query_result_destroy(&res)
	if res.err != .None {
		if out != nil { delete(out) }
		return fmt.tprintf("err=%v", res.err)
	}
	chk := fnv_bytes(FNV_OFFSET, out)
	n := len(out)
	if out != nil { delete(out) }
	return fmt.tprintf("bytes=%d hash=%016x", n, chk)
}

@(private = "file")
run_compile_block :: proc() {
	if !bench.selected("sq_compile") { return }
	c := Compile_Case{n = len(COMPILE_QUERIES)}
	total_bytes := 0
	for q in COMPILE_QUERIES { total_bytes += len(q) }
	bench.run_with("sq_compile", total_bytes, &c, bench_sq_compile, parity_sq_compile)
}

@(private = "file")
run_logs_json_block :: proc(fixtures: string) {
	names := [?]string{
		"sq_point_scan",
		"sq_filter_proj_json", "jq_filter_proj_json", "sql_filter_proj_json",
		"sq_count_json", "jq_count_json", "sql_count_json",
		"sq_sum_json", "jq_sum_json", "sql_sum_json",
		"sq_group_logs", "jq_group_logs", "sql_group_logs",
		"sq_join_logs", "jq_join_logs", "sql_join_logs",
	}
	if !any_selected(names[:]) { return }
	src := read_fixture(fixtures, "logs.json")
	defer delete(src)

	if bench.selected("sq_point_scan") {
		prog := must_sq_compile(`input.logs[1234].status + 1`)
		defer stury.sq_destroy(prog)
		expect_route("sq_point_scan", prog, json.Spec.Json, .Single, len(src), .Scan)
		run_query_case("sq_point_scan", prog, src, json.Spec.Json)
	}

	run_three_way("filter_proj_json", "sq_filter_proj_json", "jq_filter_proj_json", "sql_filter_proj_json", SQ_FILTER_LOGS, JQ_FILTER_LOGS, SQL_FILTER_LOGS, src, json.Spec.Json)
	run_three_way("count_json", "sq_count_json", "jq_count_json", "sql_count_json", SQ_COUNT_JSON, JQ_COUNT_JSON, SQL_COUNT_JSON, src, json.Spec.Json)
	run_three_way("sum_json", "sq_sum_json", "jq_sum_json", "sql_sum_json", SQ_SUM_JSON, JQ_SUM_JSON, SQL_SUM_JSON, src, json.Spec.Json)
	run_three_way("group_logs", "sq_group_logs", "jq_group_logs", "sql_group_logs", SQ_GROUP_LOGS, JQ_GROUP_LOGS, SQL_GROUP_LOGS, src, json.Spec.Json)

	if bench.selected("sq_join_logs", "jq_join_logs", "sql_join_logs") {
		aux_json := build_aux_services_json()
		defer delete(aux_json)
		aux_sources := [1]stury.Aux_Source{{name = "svcs", src = aux_json, spec = json.Spec.Json}}
		opts := stury.Query_Options{aux = aux_sources[:]}
		run_three_way("join_logs", "sq_join_logs", "jq_join_logs", "sql_join_logs", SQ_JOIN_LOGS, JQ_JOIN_LOGS, SQL_JOIN_LOGS, src, json.Spec.Json, opts, {variables = {"svcs"}}, {aux_names = {"svcs"}})
	}
}

@(private = "file")
run_logs_ndjson_block :: proc(fixtures: string) {
	names := [?]string{"sq_count_fold", "sq_filter_proj", "jq_filter_proj", "sql_filter_proj"}
	if !any_selected(names[:]) { return }
	src := read_fixture(fixtures, "logs.ndjson")
	defer delete(src)

	if bench.selected("sq_count_fold") {
		prog := must_sq_compile(`count(inputs)`)
		defer stury.sq_destroy(prog)
		expect_fold_hint("sq_count_fold", prog, query.Fold_Kind.Count)
		expect_route("sq_count_fold", prog, json.Spec.Json, .Lines, len(src), .Fold, slurp = true)
		run_query_case("sq_count_fold", prog, src, json.Spec.Json, {framing = .Lines, slurp = true})
	}

	run_three_way("filter_proj_ndjson", "sq_filter_proj", "jq_filter_proj", "sql_filter_proj", SQ_FILTER_NDJSON, JQ_FILTER_NDJSON, SQL_FILTER_NDJSON, src, json.Spec.Json, {framing = .Lines})
}

@(private = "file")
run_search_raw_block :: proc() {
	if !bench.selected("sq_search_raw") { return }
	src := build_search_text(SEARCH_LINES)
	defer delete(src)
	prog := must_sq_compile(`count(search(raw(input), ~r/ERROR svc=(?<svc>[a-z]+) msg=/))`)
	defer stury.sq_destroy(prog)
	if !stury.sq_program_raw_only(prog) {
		probe_fail("sq probe: sq_search_raw did not plan raw-only")
	}
	run_query_case("sq_search_raw", prog, src, json.Spec.Json)
}

@(private = "file")
run_csv_block :: proc(fixtures: string) {
	names := [?]string{"sq_filter_proj_csv", "jq_filter_proj_csv", "sql_filter_proj_csv"}
	if !any_selected(names[:]) { return }
	csv_full := read_fixture(fixtures, "table.csv")
	defer delete(csv_full)
	csv_src := slice_rows_prefix(csv_full, CSV_MAX_BYTES)
	opts := stury.Query_Options{read = {format = tape.Dsv_Options{infer = true}}, framing = .Lines}
	run_three_way("filter_proj_csv", "sq_filter_proj_csv", "jq_filter_proj_csv", "sql_filter_proj_csv", SQ_FILTER_CSV, JQ_FILTER_CSV, SQL_FILTER_CSV, csv_src, dsv.Spec.Csv, opts)
}

@(private = "file")
run_events_block :: proc() {
	need_ndjson := bench.selected("sq_sum_fold", "sq_first_break")
	need_json := bench.selected("sq_group_agg", "sq_join", "sq_filter_proj_array")
	if !need_ndjson && !need_json { return }
	events_ndjson, events_json := build_events_fixtures(SYNTH_ROWS)
	defer if events_ndjson != nil { delete(events_ndjson) }
	defer if events_json != nil { delete(events_json) }

	if bench.selected("sq_sum_fold") {
		prog := must_sq_compile(`sum(inputs[*].amount)`)
		defer stury.sq_destroy(prog)
		expect_fold_hint("sq_sum_fold", prog, query.Fold_Kind.Sum)
		expect_route("sq_sum_fold", prog, json.Spec.Json, .Lines, len(events_ndjson), .Fold, slurp = true)
		run_query_case("sq_sum_fold", prog, events_ndjson, json.Spec.Json, {framing = .Lines, slurp = true})
	}

	if bench.selected("sq_first_break") {
		prog := must_sq_compile(`first(for o in inputs { where o.id == 12345; yield o })`)
		defer stury.sq_destroy(prog)
		expect_fold_hint("sq_first_break", prog, query.Fold_Kind.First_If)
		expect_route("sq_first_break", prog, json.Spec.Json, .Lines, len(events_ndjson), .Fold, slurp = true)
		run_query_case("sq_first_break", prog, events_ndjson, json.Spec.Json, {framing = .Lines, slurp = true})
	}

	if bench.selected("sq_filter_proj_array") {
		prog := must_sq_compile(SQ_FILTER_ARRAY)
		defer stury.sq_destroy(prog)
		run_query_case("sq_filter_proj_array", prog, events_json, json.Spec.Json)
	}

	if bench.selected("sq_group_agg") {
		prog := must_sq_compile(`group o in input by k = o.region into rows { yield { k, n: count(rows), s: sum(rows[*].amount) } }`)
		defer stury.sq_destroy(prog)
		run_query_case("sq_group_agg", prog, events_json, json.Spec.Json)
	}

	if bench.selected("sq_join") {
		aux_json := build_aux_services_json()
		defer delete(aux_json)
		aux_sources := [1]stury.Aux_Source{{name = "svcs", src = aux_json, spec = json.Spec.Json}}
		opts := stury.Query_Options{aux = aux_sources[:]}
		prog := must_sq_compile(`for o in input { where o.status >= 450; left_join s in sources.svcs on o.service == s.name; yield { id: o.id, svc: o.service, owner: s.owner ?? 'none', tier: s.tier ?? 0 } }`)
		defer stury.sq_destroy(prog)
		plan := stury.sq_plan(prog)
		if len(plan.aux) == 0 {
			probe_fail("sq probe: sq_join did not plan auxiliary source demand")
		}
		run_query_case("sq_join", prog, events_json, json.Spec.Json, opts)
	}
}

@(private = "file")
run_update_block :: proc() {
	if !bench.selected("sq_update_commit") { return }
	src := build_update_jsonc(512)
	defer delete(src)
	prog := must_sq_compile(`update { set input.title = "updated"; set input.meta.count = 1 }`)
	defer stury.sq_destroy(prog)
	if !stury.sq_program_is_update(prog) {
		probe_fail("sq probe: sq_update_commit did not compile as update")
	}
	check_out, check_res := stury.sq_edit(prog, src, json.Spec.Jsonc)
	if check_res.err != .None {
		if check_out != nil { delete(check_out) }
		probe_fail("sq probe: sq_update_commit validation edit failed: %v %s", check_res.err, check_res.message)
	}
	check_text := string(check_out)
	if !strings.contains(check_text, "// header comment: keep") ||
	   !strings.contains(check_text, "/* inline keep */") ||
	   !strings.contains(check_text, "\"updated\"") {
		delete(check_out)
		probe_fail("sq probe: sq_update_commit lost comments or update")
	}
	delete(check_out)
	stury.query_result_destroy(&check_res)

	c := Update_Case{prog = prog, src = src, spec = json.Spec.Jsonc}
	bench.run_with("sq_update_commit", len(src), &c, bench_sq_edit, parity_sq_edit)
}

PEG_LOG_LINES :: 2000

PEG_NGINX_QUERY :: `
let nginx = ~peg##{
	%skip     := ([ \t\r\n] / '#' [^\n]*)+
	file      <- @[ stmt* ] !.
	stmt      <- block / directive
	block     <- { kind = 'block', name: ident, args: @[ arg* ], '{' body: @[ stmt* ] '}' }
	directive <- { kind = 'directive', name: ident, args: @[ arg+ ] ';' }
	ident     := [a-zA-Z_][a-zA-Z0-9_-]*
	arg       <- num / bool_kw / quoted / bare
	num       := [0-9]+ ![^ \t\r\n;{}#"] :int
	bool_kw   := ('on' / 'off') ![^ \t\r\n;{}#"] :bool
	quoted    := '"' <~r/(?:[^"\\]|\\.)*/> '"'
	bare      := [^ \t\r\n;{}#"]+
}##;
let cfg = parse(raw(input), nginx);
count(for srv in cfg[*] where srv.name == 'server' {
	for loc_blk in srv.body[*] where loc_blk.name == 'location' {
		for d in loc_blk.body[*] where d.name == 'proxy_pass' { yield d.args[0] }
	}
})
`

PEG_SEXP_QUERY :: `
let sexp = ~peg{
	%skip := ([ \t\r\n] / ';' [^\n]*)+
	expr  <- list / num / str / bool / sym
	list  <- '(' @[ expr* ] ')'
	num   := '-'? [0-9]+ ('.' [0-9]+)? :float
	str   := '"' <~r/(?:[^"\\]|\\.)*/> '"'
	bool  := ('#t' / '#f')
	sym   := [^() \t\r\n";]+
};
let tree = parse(raw(input), sexp);
count(tree)
`

PEG_LOG_GRAMMAR :: `
let log_g = ~peg{
	line  <- { ts: ts, ' ', level: level, ' svc=', svc: ident, ' region=', region: ident, ' status=', status: uint, ' bytes=', bytes: uint, ' ms=', ms: num }
	ts    := [0-9]{4} '-' [0-9]{2} '-' [0-9]{2} 'T' [0-9]{2} ':' [0-9]{2} ':' [0-9]{2} 'Z'
	level := 'INFO' / 'WARN' / 'ERROR'
	ident := [a-z][a-z0-9-]*
	uint  := [0-9]+ :int
	num   := [0-9]+ ('.' [0-9]+)? :float
};
`

PEG_LOG_MATCHES_QUERY :: PEG_LOG_GRAMMAR + `
count(for s in split(raw(input), "\n") where s != '' and matches(s, log_g) { yield 1 })
`

PEG_LOG_PARSE_QUERY :: PEG_LOG_GRAMMAR + `
sum(for s in split(raw(input), "\n") where s != '' { let p = parse(s, log_g); yield p.bytes })
`

@(private = "file")
build_peg_nginx_config :: proc() -> []u8 {
	sb := strings.builder_make(0, 4096)
	strings.write_string(&sb, "# Edge reverse-proxy configuration\n")
	for i in 0 ..< 8 {
		svc := SERVICES[i % len(SERVICES)]
		port := 8080 + i * 10
		fmt.sbprintf(&sb, "server {{\n")
		fmt.sbprintf(&sb, "    listen %d;\n", 80 + i)
		fmt.sbprintf(&sb, "    server_name %s.example.com;\n", svc)
		strings.write_string(&sb, "    gzip on;\n")
		strings.write_string(&sb, "    keepalive_timeout 65;\n")
		fmt.sbprintf(&sb, "    location /api/%s {{\n", svc)
		fmt.sbprintf(&sb, "        proxy_pass http://%s-upstream:%d;\n", svc, port)
		strings.write_string(&sb, "        proxy_set_header Host \"example.com\";\n")
		strings.write_string(&sb, "    }\n")
		fmt.sbprintf(&sb, "    location /static/%s {{\n", svc)
		fmt.sbprintf(&sb, "        root /var/www/%s;\n", svc)
		strings.write_string(&sb, "        autoindex off;\n")
		strings.write_string(&sb, "    }\n")
		strings.write_string(&sb, "}\n")
	}
	return transmute([]u8)strings.to_string(sb)
}

@(private = "file")
write_sexp_node :: proc(sb: ^strings.Builder, depth: int, seed: int) {
	if depth <= 0 {
		switch seed % 4 {
		case 0: fmt.sbprintf(sb, "%d", (seed * 17 + 3) % 997)
		case 1: fmt.sbprintf(sb, "%d.%d", (seed * 13 + 1) % 97, (seed * 7 + 5) % 100)
		case 2: fmt.sbprintf(sb, `"node-%d"`, seed)
		case 3: strings.write_string(sb, "#t" if (seed & 1) == 0 else "#f")
		}
		return
	}
	ops := [4]string{"add", "mul", "let", "seq"}
	fmt.sbprintf(sb, "(%s ", ops[seed % len(ops)])
	write_sexp_node(sb, depth - 1, seed * 3 + 1)
	strings.write_byte(sb, ' ')
	write_sexp_node(sb, depth - 1, seed * 3 + 2)
	strings.write_byte(sb, ')')
}

@(private = "file")
build_peg_sexp_tree :: proc() -> []u8 {
	sb := strings.builder_make(0, 4096)
	strings.write_string(&sb, "; Nested expression tree\n(program\n")
	for i in 0 ..< 6 {
		strings.write_string(&sb, "  ")
		write_sexp_node(&sb, 6, i + 1)
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, ")\n")
	return transmute([]u8)strings.to_string(sb)
}

@(private = "file")
build_peg_log_lines :: proc(count: int) -> []u8 {
	levels := [3]string{"INFO", "WARN", "ERROR"}
	sb := strings.builder_make(0, count * 88)
	for i in 0 ..< count {
		svc := SERVICES[i % len(SERVICES)]
		region := REGIONS[(i * 3 + i / 7) % len(REGIONS)]
		level := levels[0]
		status := 200
		if i % 29 == 0 {
			level = levels[2]
			status = 502
		} else if i % 11 == 0 {
			level = levels[1]
			status = 429
		}
		nbytes := 128 + (i * 197) % 4096
		ms_whole := 1 + (i * 13) % 250
		ms_frac := (i * 7) % 10
		fmt.sbprintf(
			&sb,
			"2026-10-03T04:%02d:%02dZ %s svc=%s region=%s status=%d bytes=%d ms=%d.%d\n",
			(i / 60) % 60, i % 60, level, svc, region, status, nbytes, ms_whole, ms_frac,
		)
	}
	return transmute([]u8)strings.to_string(sb)
}

@(private = "file")
run_peg_block :: proc() {
	names := [?]string{"peg_nginx_parse", "peg_sexp_parse", "peg_log_matches", "peg_log_parse"}
	if !any_selected(names[:]) { return }

	if bench.selected("peg_nginx_parse") {
		src := build_peg_nginx_config()
		defer delete(src)
		prog := must_sq_compile(PEG_NGINX_QUERY)
		defer stury.sq_destroy(prog)
		if !stury.sq_program_raw_only(prog) {
			probe_fail("sq probe: peg_nginx_parse did not plan raw-only")
		}
		run_query_case("peg_nginx_parse", prog, src, json.Spec.Json)
	}

	if bench.selected("peg_sexp_parse") {
		src := build_peg_sexp_tree()
		defer delete(src)
		prog := must_sq_compile(PEG_SEXP_QUERY)
		defer stury.sq_destroy(prog)
		if !stury.sq_program_raw_only(prog) {
			probe_fail("sq probe: peg_sexp_parse did not plan raw-only")
		}
		run_query_case("peg_sexp_parse", prog, src, json.Spec.Json)
	}

	if bench.selected("peg_log_matches", "peg_log_parse") {
		src := build_peg_log_lines(PEG_LOG_LINES)
		defer delete(src)
		if bench.selected("peg_log_matches") {
			prog := must_sq_compile(PEG_LOG_MATCHES_QUERY)
			defer stury.sq_destroy(prog)
			if !stury.sq_program_raw_only(prog) {
				probe_fail("sq probe: peg_log_matches did not plan raw-only")
			}
			run_query_case("peg_log_matches", prog, src, json.Spec.Json)
		}
		if bench.selected("peg_log_parse") {
			prog := must_sq_compile(PEG_LOG_PARSE_QUERY)
			defer stury.sq_destroy(prog)
			if !stury.sq_program_raw_only(prog) {
				probe_fail("sq probe: peg_log_parse did not plan raw-only")
			}
			run_query_case("peg_log_parse", prog, src, json.Spec.Json)
		}
	}
}

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"
	run_compile_block()
	run_logs_json_block(fixtures)
	run_logs_ndjson_block(fixtures)
	run_search_raw_block()
	run_csv_block(fixtures)
	run_events_block()
	run_update_block()
	run_peg_block()
}
