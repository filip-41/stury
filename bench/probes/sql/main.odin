package sql_probe

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:formats/dsv"
import "stury:engine"
import "stury:host"
import "stury:lang/jq"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lang/sql"

// Benchmark probe for `stury:sql`: compilation & planning, SELECT/WHERE filtering over JSON & CSV,
// GROUP BY + HAVING aggregation, ORDER BY + LIMIT, hash JOIN against auxiliary tables,
// embedded `FROM ~jq(...)` table queries, and parallel NDJSON execution via `stury:engine`.

PAR_THREADS :: 6
CSV_MAX_BYTES :: 3 << 20
AUX_SVC_COUNT :: 64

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
		probe_fail("sql probe: cannot read %s: %v", path, err)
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
must_compile :: proc(src: string, opts := sql.Compile_Options{}) -> ^sql.Program {
	prog, cerr := sql.compile(src, opts, context.allocator)
	if cerr.kind != .None || prog == nil {
		probe_fail("sql probe: compile failed (%v at %d): %s\nquery: %s", cerr.kind, cerr.offset, cerr.message, src)
	}
	return prog
}

@(private = "file")
checksum_value :: proc(h: ^query.Heap, v: query.Value) -> u64 {
	#partial switch query.type_of(v) {
	case .Null:
		return 1
	case .False:
		return 2
	case .True:
		return 3
	case .Number:
		if i, ok := query.as_i64(v); ok {
			return u64(i) * 1315423911 + 5
		}
		return u64(query.trunc_i64(v)) * 1315423911 + 7
	case .String:
		s := query.text_of(v)
		n := u64(len(s))
		if n == 0 {
			return 11
		}
		return n * 31 + u64(s[0]) * 17 + u64(s[n - 1]) + 13
	case .Array:
		return u64(query.length_of(h, v)) * 2654435761 + 19
	case .Object:
		acc := u64(query.length_of(h, v)) * 2654435761 + 23
		cur, st := query.cursor_open(h, v)
		if st != .Ok {
			return acc
		}
		defer query.cursor_close(&cur)
		for {
			k, fv, more, nst := query.cursor_next(h, &cur)
			if !more || nst != .Ok {
				break
			}
			ks := query.text_of(k)
			kh := u64(len(ks)) * 31 + (u64(ks[0]) if len(ks) > 0 else 0)
			acc = acc * 31 + kh * 7 + checksum_value(h, fv)
			query.release(h, k)
			query.release(h, fv)
		}
		return acc
	}
	return 29
}

@(private = "file")
Value_Sink :: struct {
	h:     ^query.Heap,
	count: u64,
	sum:   u64,
}

@(private = "file")
value_sink_emit :: proc(data: rawptr, v: query.Value) -> bool {
	s := (^Value_Sink)(data)
	s.count += 1
	s.sum = s.sum * 31 + checksum_value(s.h, v)
	query.release(s.h, v)
	return true
}

@(private = "file")
LOG_SERVICES := [8]string{
	"auth",
	"cart",
	"checkout",
	"inventory",
	"payments",
	"profile",
	"search",
	"shipping",
}

@(private = "file")
build_aux_services_json :: proc(n: int) -> []u8 {
	sb := strings.builder_make(0, n * 64)
	strings.write_byte(&sb, '[')
	for i in 0 ..< n {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		svc := LOG_SERVICES[i] if i < len(LOG_SERVICES) else fmt.tprintf("svc-%d", i)
		fmt.sbprintf(&sb, `{{"service":"%s","owner":"team-%d","tier":%d}}`, svc, i & 7, (i % 3) + 1)
	}
	strings.write_byte(&sb, ']')
	return transmute([]u8)strings.to_string(sb)
}

// ---------------------------------------------------------------------------
// Group 1: Compile & Plan
// ---------------------------------------------------------------------------

COMPILE_QUERIES := [6]string{
	`SELECT id, service, status, bytes FROM _.logs WHERE status >= 400 AND bytes > 10000`,
	`SELECT service, level, COUNT(*) AS n, SUM(bytes) AS total_bytes, AVG(duration_ms) AS avg_ms FROM _.logs GROUP BY service, level HAVING COUNT(*) > 10 ORDER BY total_bytes DESC`,
	`SELECT id, service, duration_ms, bytes FROM _.logs WHERE status >= 400 ORDER BY duration_ms DESC, id ASC LIMIT 100`,
	`SELECT l.id, l.service, s.owner, s.tier, l.bytes FROM _.logs l JOIN svcs s ON l.service = s.service WHERE l.status >= 400`,
	`WITH errs AS (SELECT service, bytes, duration_ms FROM _.logs WHERE status >= 500) SELECT service, COUNT(*) AS n, MAX(duration_ms) AS max_ms FROM errs GROUP BY service ORDER BY n DESC LIMIT 10`,
	`SELECT service, COUNT(*) AS n, SUM(bytes) AS total_bytes FROM ~jq('.logs[] | select(.status >= 400)') GROUP BY service ORDER BY total_bytes DESC`,
}

Compile_Case :: struct {
	reg:       query.Embed_Registry,
	aux_names: [1]string,
}

@(private = "file")
bench_compile :: proc(c: ^Compile_Case) -> u64 {
	acc := u64(1)
	for q, i in COMPILE_QUERIES {
		opts := sql.Compile_Options{
			aux_names = c.aux_names[:] if i == 3 else nil,
			embed     = &c.reg if i == 5 else nil,
		}
		prog, cerr := sql.compile(q, opts, context.allocator)
		if cerr.kind != .None || prog == nil {
			query.destroy_compile_error(&cerr)
			probe_fail("sql probe: compile_queries[%d] failed", i)
		}
		acc = acc * 31 + u64(prog.exec_mode) * 17 + u64(len(prog.doc_plan.main.paths)) * 7 + u64(len(prog.embeds)) + 1
		sql.destroy_program(prog)
	}
	return acc
}

@(private = "file")
parity_compile :: proc(c: ^Compile_Case) -> string {
	return fmt.tprintf("queries=%d sum=%016x", len(COMPILE_QUERIES), bench_compile(c))
}

// ---------------------------------------------------------------------------
// Group 2: In-Memory SQL Execution (`sql.Run`)
// ---------------------------------------------------------------------------

Eval_Case :: struct {
	h:    ^query.Heap,
	prog: ^sql.Program,
	root: query.Value,
	aux:  []sql.Aux_Table,
}

@(private = "file")
eval_sql_once :: proc(c: ^Eval_Case, sink: ^Value_Sink) -> query.Run_End {
	run: sql.Run
	end := sql.run_init(&run, c.prog, c.h, c.aux)
	defer sql.run_destroy(&run)
	if end == .Done {
		end = sql.run_doc(&run, c.root, is_framed_row = false, emit = value_sink_emit, data = sink)
		if end == .Done || (end == .Stopped && run.limit_reached) {
			end = sql.run_finish(&run, value_sink_emit, sink)
		}
	}
	return end
}

@(private = "file")
bench_eval :: proc(c: ^Eval_Case) -> u64 {
	sink := Value_Sink{h = c.h}
	end := eval_sql_once(c, &sink)
	if end != .Done {
		probe_fail("sql probe: eval ended with %v", end)
	}
	return sink.count * 1000003 + sink.sum
}

@(private = "file")
parity_eval :: proc(c: ^Eval_Case) -> string {
	sink := Value_Sink{h = c.h}
	end := eval_sql_once(c, &sink)
	return fmt.tprintf("end=%v count=%d sum=%016x", end, sink.count, sink.sum)
}

@(private = "file")
run_eval_case :: proc(
	name: string,
	bytes: int,
	h: ^query.Heap,
	root: query.Value,
	query_src: string,
	opts := sql.Compile_Options{},
	aux: []sql.Aux_Table = nil,
) {
	if !bench.selected(name) {
		return
	}
	prog := must_compile(query_src, opts)
	defer sql.destroy_program(prog)
	c := Eval_Case{h = h, prog = prog, root = root, aux = aux}
	bench.run_with(name, bytes, &c, bench_eval, parity_eval)
}

// ---------------------------------------------------------------------------
// Group 3: Parallel NDJSON Execution via `stury:engine` + `sql.run_doc`
// ---------------------------------------------------------------------------

@(private = "file")
Hash_Sink :: struct {
	hash:  u64,
	bytes: u64,
	calls: u64,
}

@(private = "file")
hash_sink_init :: proc "contextless" () -> Hash_Sink {
	return {hash = 14695981039346656037}
}

@(private = "file")
hash_emit_fn :: proc(data: rawptr, b: []u8) -> bool #no_bounds_check {
	s := (^Hash_Sink)(data)
	h := s.hash
	for c in b {
		h = (h ~ u64(c)) * 1099511628211
	}
	s.hash = h
	s.bytes += u64(len(b))
	s.calls += 1
	return true
}

@(private = "file")
Sql_Worker :: struct {
	prog:    ^sql.Program,
	h:       query.Heap,
	run:     sql.Run,
	buf:     [dynamic]u8,
	alloc:   runtime.Allocator,
	emit:    engine.Emitter,
	stopped: bool,
	failed:  bool,
}

@(private = "file")
sql_worker_init :: proc(parent_ctx: rawptr, _: int, alloc: runtime.Allocator) -> rawptr {
	prog := (^sql.Program)(parent_ctx)
	w, err := new(Sql_Worker, alloc)
	if err != nil {
		return nil
	}
	w.prog = prog
	w.alloc = alloc
	query.heap_init(&w.h, alloc)
	if sql.run_init(&w.run, prog, &w.h) != .Done {
		sql.run_destroy(&w.run)
		query.heap_destroy(&w.h)
		free(w, alloc)
		return nil
	}
	w.buf = make([dynamic]u8, 0, 256, alloc)
	return w
}

@(private = "file")
sql_worker_fini :: proc(_: rawptr, _: int, worker_ctx: rawptr) {
	w := (^Sql_Worker)(worker_ctx)
	if w == nil {
		return
	}
	delete(w.buf)
	sql.run_destroy(&w.run)
	query.heap_destroy(&w.h)
	free(w, w.alloc)
}

@(private = "file")
sql_eval_doc :: proc(ctx: rawptr, doc: ^tape.Document, _: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Sql_Worker)(ctx)
	if w == nil {
		return .No_Memory
	}
	val, vs := query.document_value(&w.h, doc^, owned = false)
	if vs != .Ok {
		return .Failed
	}
	defer query.release(&w.h, val)
	w.emit = emit
	w.stopped = false
	w.failed = false
	out_cb :: proc(data: rawptr, v: query.Value) -> bool {
		st := (^Sql_Worker)(data)
		defer query.release(&st.h, v)
		clear(&st.buf)
		if query.write_json(&st.h, &st.buf, v, {}) != .Ok {
			st.failed = true
			return false
		}
		append(&st.buf, '\n')
		if !engine.emit_bytes(st.emit, st.buf[:]) {
			st.stopped = true
			return false
		}
		return true
	}
	end := sql.run_doc(&w.run, val, is_framed_row = true, emit = out_cb, data = w)
	if w.stopped {
		return .Stopped
	}
	if w.failed {
		return .Failed
	}
	#partial switch end {
	case .Done:    return .None
	case .Tainted: return .Tainted
	}
	return .Failed
}

Engine_Ndjson_Case :: struct {
	src:    []u8,
	prog:   ^sql.Program,
	plan:   ^query.Plan,
	dec:    engine.Decision,
	runner: ^tape.Runner,
}

@(private = "file")
bench_engine_ndjson :: proc(c: ^Engine_Ndjson_Case) -> u64 {
	sink := hash_sink_init()
	res := engine.execute(c.plan, &c.dec, c.src, {
		eval          = sql_eval_doc,
		eval_ctx      = rawptr(c.prog),
		workers       = {init = sql_worker_init, fini = sql_worker_fini},
		runner        = c.runner,
		coalesce_emit = true,
		emit          = {fn = hash_emit_fn, data = &sink},
	})
	if res.err != .None {
		probe_fail("sql probe: engine ndjson failed: %v", res.err)
	}
	return sink.hash ~ (res.records * 31) ~ (res.emitted * 17)
}

@(private = "file")
parity_engine_ndjson :: proc(c: ^Engine_Ndjson_Case) -> string {
	sink := hash_sink_init()
	res := engine.execute(c.plan, &c.dec, c.src, {
		eval          = sql_eval_doc,
		eval_ctx      = rawptr(c.prog),
		workers       = {init = sql_worker_init, fini = sql_worker_fini},
		runner        = c.runner,
		coalesce_emit = true,
		emit          = {fn = hash_emit_fn, data = &sink},
	})
	return fmt.tprintf("err=%v recs=%d emit=%d bytes=%d hash=%016x", res.err, res.records, res.emitted, sink.bytes, sink.hash)
}

// ---------------------------------------------------------------------------
// Entry Point
// ---------------------------------------------------------------------------

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"

	// Group 1: Compile & Plan (no fixture I/O).
	if bench.selected("compile_queries") {
		c := Compile_Case{aux_names = {"svcs"}}
		c.reg.providers[.Jq] = jq.embed_provider()
		total_bytes := 0
		for q in COMPILE_QUERIES {
			total_bytes += len(q)
		}
		bench.run_with("compile_queries", total_bytes, &c, bench_compile, parity_compile)
	}

	// Group 2: `logs.json` cases.
	if bench.selected(
		"select_where_logs",
		"group_by_agg_logs",
		"order_limit_logs",
		"hash_join_logs",
		"embed_jq_from_logs",
	) {
		src := read_fixture(fixtures, "logs.json")
		defer delete(src)
		doc, jerr := json.build(src, .Json, {}, context.allocator)
		if jerr != nil {
			probe_fail("sql probe: json.build logs.json failed: %v", jerr)
		}
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		logs_val, ds := query.document_value(&h, doc, true)
		if ds != .Ok {
			probe_fail("sql probe: document_value logs failed")
		}
		defer query.release(&h, logs_val)
		nbytes := len(src)

		run_eval_case(
			"select_where_logs",
			nbytes,
			&h,
			logs_val,
			`SELECT id, service, status, bytes FROM _.logs WHERE status >= 400 AND bytes > 10000`,
		)
		run_eval_case(
			"group_by_agg_logs",
			nbytes,
			&h,
			logs_val,
			`SELECT service, level, COUNT(*) AS n, SUM(bytes) AS total_bytes, AVG(duration_ms) AS avg_ms FROM _.logs GROUP BY service, level HAVING COUNT(*) > 10 ORDER BY total_bytes DESC`,
		)
		run_eval_case(
			"order_limit_logs",
			nbytes,
			&h,
			logs_val,
			`SELECT id, service, duration_ms, bytes FROM _.logs WHERE status >= 400 ORDER BY duration_ms DESC, id ASC LIMIT 100`,
		)

		if bench.selected("hash_join_logs") {
			aux_json := build_aux_services_json(AUX_SVC_COUNT)
			defer delete(aux_json)
			aux_doc, aerr := json.build(aux_json, .Json, {}, context.allocator)
			if aerr != nil {
				probe_fail("sql probe: json.build aux services failed: %v", aerr)
			}
			aux_val, avs := query.document_value(&h, aux_doc, true)
			if avs != .Ok {
				probe_fail("sql probe: document_value aux failed")
			}
			defer query.release(&h, aux_val)

			aux_names := [1]string{"svcs"}
			aux_tables := [1]sql.Aux_Table{{name = "svcs", value = aux_val}}
			run_eval_case(
				"hash_join_logs",
				nbytes + len(aux_json),
				&h,
				logs_val,
				`SELECT l.id, l.service, s.owner, s.tier, l.bytes FROM _.logs l JOIN svcs s ON l.service = s.service WHERE l.status >= 400`,
				{aux_names = aux_names[:]},
				aux_tables[:],
			)
		}

		if bench.selected("embed_jq_from_logs") {
			reg: query.Embed_Registry
			reg.providers[.Jq] = jq.embed_provider()
			run_eval_case(
				"embed_jq_from_logs",
				nbytes,
				&h,
				logs_val,
				`SELECT service, COUNT(*) AS n, SUM(bytes) AS total_bytes FROM ~jq('.logs[] | select(.status >= 400)') GROUP BY service ORDER BY total_bytes DESC`,
				{embed = &reg},
			)
		}
	}

	// Group 3: `table.csv` (inferred prefix).
	if bench.selected("select_where_csv") {
		csv_full := read_fixture(fixtures, "table.csv")
		defer delete(csv_full)
		csv_slice := slice_rows_prefix(csv_full, CSV_MAX_BYTES)
		csv_doc, cerr := dsv.build(csv_slice, .Csv, {format = tape.Dsv_Options{infer = true}}, context.allocator)
		if cerr != nil {
			probe_fail("sql probe: dsv.build table.csv failed: %v", cerr)
		}
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		csv_val, vs := query.document_value(&h, csv_doc, true)
		if vs != .Ok {
			probe_fail("sql probe: document_value csv failed")
		}
		defer query.release(&h, csv_val)

		run_eval_case(
			"select_where_csv",
			len(csv_slice),
			&h,
			csv_val,
			`SELECT id, code, price FROM _ WHERE qty > 5000 AND ok = true`,
		)
	}

	// Group 4: Parallel NDJSON execution via `engine.execute` + `sql.run_doc`.
	if bench.selected("select_where_ndjson_6t") {
		nd := read_fixture(fixtures, "logs.ndjson")
		defer delete(nd)
		pool: host.Pool
		if perr := host.pool_init(&pool, PAR_THREADS); perr != nil {
			probe_fail("sql probe: pool_init failed: %v", perr)
		}
		defer host.pool_destroy(&pool)
		runner := &pool.runner

		prog := must_compile(`SELECT id, service, status, bytes FROM _ WHERE status >= 400 AND bytes > 10000`)
		defer sql.destroy_program(prog)
		plan := sql.plan_for_framing(prog, true)
		dec := engine.decide(plan, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(nd)})
		c := Engine_Ndjson_Case{src = nd, prog = prog, plan = plan, dec = dec, runner = runner}
		bench.run_with("select_where_ndjson_6t", len(nd), &c, bench_engine_ndjson, parity_engine_ndjson)
	}
}
