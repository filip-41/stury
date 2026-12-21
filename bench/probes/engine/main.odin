package engine_probe

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import bench "bench:harness"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:engine"
import "stury:host"
import "stury:lang/jq"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:formats/msgpack"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"

// Benchmark probe for `stury:engine`: direct leaf/column projection (JSON, CSV, raw),
// parallel NDJSON record execution (1T & 6T, with and without record-index tracking),
// parallel JSON array spine splitting (stream & compact collect, 1T & 6T), single-doc scan,
// conditional-whole filtering, multi-source hash join, format conversion, diff, edit, explain,
// and parallel multi-file dispatch (`execute_files`, 1T & 6T over JSON and CSV batches).

PAR_THREADS      :: 6
NDJSON_ROWS      :: 24_000
SPINE_ROWS       :: 24_000
DSV_ROWS         :: 12_000
JOIN_ROWS        :: 6_000
AUX_SVCS         :: 64
MULTI_FILE_COUNT :: 48
MULTI_JSON_ROWS  :: 400
MULTI_CSV_ROWS   :: 800

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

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
fnv1a :: proc "contextless" (b: []u8) -> u64 #no_bounds_check {
	h := u64(14695981039346656037)
	for c in b {
		h = (h ~ u64(c)) * 1099511628211
	}
	return h
}

// ---------------------------------------------------------------------------
// Synthetic payload builders (self-contained, deterministic)
// ---------------------------------------------------------------------------

@(private = "file")
SERVICES := [8]string{
	"auth-gateway",
	"billing-core",
	"checkout-api",
	"search-index",
	"notify-queue",
	"profile-store",
	"metrics-ingest",
	"edge-router",
}

@(private = "file")
LEVELS := [4]string{"info", "warn", "error", "debug"}

@(private = "file")
build_ndjson :: proc(rows: int) -> []u8 {
	sb := strings.builder_make(0, rows * 136)
	for i in 0 ..< rows {
		svc := SERVICES[i & 7]
		lvl := LEVELS[(i >> 3) & 3]
		status := 200 if (i % 11) != 0 else (503 if (i % 22) == 0 else 429)
		lat := 5 + (i * 37) % 450
		bcount := 128 + (i * 131) % 8192
		msg_kind := i % 5
		if msg_kind == 0 {
			fmt.sbprintf(&sb, "{{\"id\":%d,\"service\":\"%s\",\"level\":\"%s\",\"status\":%d,\"latency_ms\":%d,\"bytes\":%d,\"msg\":\"ok, handled \\\"req\\\" #%d\",\"region\":\"us-east-%d\"}}\n", i, svc, lvl, status, lat, bcount, i, (i & 3) + 1)
		} else {
			fmt.sbprintf(&sb, "{{\"id\":%d,\"service\":\"%s\",\"level\":\"%s\",\"status\":%d,\"latency_ms\":%d,\"bytes\":%d,\"msg\":\"handled request %d cleanly\",\"region\":\"eu-west-%d\"}}\n", i, svc, lvl, status, lat, bcount, i, (i & 3) + 1)
		}
	}
	return transmute([]u8)strings.to_string(sb)
}

@(private = "file")
build_spine_array_json5 :: proc(rows: int) -> []u8 {
	sb := strings.builder_make(0, rows * 128 + 48)
	strings.write_string(&sb, "{\n  // JSON5 spine benchmark payload\n  meta: { version: 2, env: 'prod' },\n  items: [\n")
	for i in 0 ..< rows {
		svc := SERVICES[i & 7]
		lvl := LEVELS[(i >> 3) & 3]
		status := 200 if (i % 11) != 0 else (503 if (i % 22) == 0 else 429)
		lat := 5 + (i * 37) % 450
		bcount := 128 + (i * 131) % 8192
		fmt.sbprintf(&sb, "    {{ id: %d, service: '%s', level: '%s', status: 0x%x, latency_ms: +%d, bytes: %d, msg: 'req-%d' }},\n", i, svc, lvl, status, lat, bcount, i)
	}
	strings.write_string(&sb, "  ],\n}\n")
	return transmute([]u8)strings.to_string(sb)
}

@(private = "file")
build_spine_array :: proc(rows: int) -> []u8 {
	sb := strings.builder_make(0, rows * 128 + 32)
	strings.write_string(&sb, `{"meta":{"version":2,"env":"prod"},"items":[`)
	for i in 0 ..< rows {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		svc := SERVICES[i & 7]
		lvl := LEVELS[(i >> 3) & 3]
		status := 200 if (i % 9) != 0 else 500
		fmt.sbprintf(&sb, "{{\"id\":%d,\"service\":\"%s\",\"level\":\"%s\",\"status\":%d,\"bytes\":%d,\"msg\":\"event %d for %s\",\"tags\":[\"v1\",\"t%d\"]}}", i, svc, lvl, status, 256 + (i * 97) % 4096, i, svc, i & 15)
	}
	strings.write_string(&sb, "]}\n")
	return transmute([]u8)strings.to_string(sb)
}

@(private = "file")
build_dsv :: proc(rows: int) -> []u8 {
	sb := strings.builder_make(0, rows * 64)
	strings.write_string(&sb, "id,service,level,status,msg\n")
	for i in 0 ..< rows {
		svc := SERVICES[i & 7]
		lvl := LEVELS[(i >> 3) & 3]
		status := 200 if (i % 7) != 0 else 502
		if (i % 5) == 0 {
			fmt.sbprintf(&sb, "%d,%s,%s,%d,\"note, \"\"quoted\"\" #%d\"\n", i, svc, lvl, status, i)
		} else {
			fmt.sbprintf(&sb, "%d,%s,%s,%d,plain_msg_%d\n", i, svc, lvl, status, i)
		}
	}
	return transmute([]u8)strings.to_string(sb)
}

@(private = "file")
build_aux_services :: proc(n: int) -> []u8 {
	sb := strings.builder_make(0, n * 72)
	strings.write_byte(&sb, '[')
	for i in 0 ..< n {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		svc := SERVICES[i & 7] if i < len(SERVICES) else fmt.tprintf("svc-%d", i)
		fmt.sbprintf(&sb, "{{\"service\":\"%s\",\"owner\":\"team-%d\",\"tier\":%d}}", svc, i & 7, (i % 3) + 1)
	}
	strings.write_byte(&sb, ']')
	return transmute([]u8)strings.to_string(sb)
}

@(private = "file")
build_convert_doc :: proc() -> []u8 {
	sb := strings.builder_make(0, 16 * 1024)
	strings.write_string(&sb, `{"cluster":{"name":"prod-west","active":true,"nodes":[`)
	for i in 0 ..< 128 {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		fmt.sbprintf(&sb, "{{\"id\":%d,\"host\":\"node-%d.internal\",\"cpu\":%d,\"healthy\":%s,\"role\":\"%s\"}}", i, i, 10 + (i * 13) % 85, "true" if (i & 3) != 0 else "false", SERVICES[i & 7])
	}
	strings.write_string(&sb, `]}}`)
	return transmute([]u8)strings.to_string(sb)
}

// ---------------------------------------------------------------------------
// jq evaluator glue for engine.execute
// ---------------------------------------------------------------------------

@(private = "file")
Jq_Eval_Parent :: struct {
	prog:      ^jq.Program,
	raw_out:   bool,
	append_nl: bool,
}

@(private = "file")
Jq_Eval_Worker :: struct {
	parent:  ^Jq_Eval_Parent,
	h:       query.Heap,
	run:     jq.Run,
	buf:     [dynamic]u8,
	alloc:   runtime.Allocator,
	emit:    engine.Emitter,
	stopped: bool,
}

@(private = "file")
jq_worker_init :: proc(parent_ctx: rawptr, _: int, alloc: runtime.Allocator) -> rawptr {
	p := (^Jq_Eval_Parent)(parent_ctx)
	w, err := new(Jq_Eval_Worker, alloc)
	if err != nil {
		return nil
	}
	w.parent = p
	w.alloc = alloc
	query.heap_init(&w.h, alloc)
	jq.run_init(&w.run, p.prog, &w.h, nil)
	w.buf = make([dynamic]u8, 0, 256, alloc)
	return w
}

@(private = "file")
jq_worker_fini :: proc(_: rawptr, _: int, worker_ctx: rawptr) {
	w := (^Jq_Eval_Worker)(worker_ctx)
	if w == nil {
		return
	}
	delete(w.buf)
	jq.run_destroy(&w.run)
	query.heap_destroy(&w.h)
	free(w, w.alloc)
}

@(private = "file")
jq_eval_doc :: proc(ctx: rawptr, doc: ^tape.Document, _: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Jq_Eval_Worker)(ctx)
	if w == nil {
		return .No_Memory
	}
	val, vs := query.document_value(&w.h, doc^, owned = false)
	if vs != .Ok {
		return .Failed
	}
	w.emit = emit
	w.stopped = false
	out_cb :: proc(data: rawptr, v: query.Value, h: ^query.Heap) -> bool {
		st := (^Jq_Eval_Worker)(data)
		defer query.release(h, v)
		clear(&st.buf)
		if st.parent.raw_out && query.type_of(v) == .String {
			append(&st.buf, query.text_of(v))
		} else {
			if query.write_json(h, &st.buf, v, {}) != .Ok {
				return false
			}
		}
		if st.parent.append_nl {
			append(&st.buf, '\n')
		}
		if !engine.emit_bytes(st.emit, st.buf[:]) {
			st.stopped = true
			return false
		}
		return true
	}
	end := jq.run_value(&w.run, val, out_cb, w)
	if w.stopped {
		return .Stopped
	}
	#partial switch end {
	case .Done:    return .None
	case .Tainted: return .Tainted
	case .Halted:  return .Halted
	}
	return .Failed
}

@(private = "file")
must_compile_plan :: proc(expr: string, opts := jq.Analyze_Options{}) -> (^jq.Program, jq.Plan) {
	prog, errs := jq.compile(expr)
	if len(errs) > 0 || prog == nil {
		probe_fail("engine probe: jq compile failed for %q", expr)
	}
	pl := jq.analyze(prog, opts)
	return prog, pl
}

// ---------------------------------------------------------------------------
// Group 1: Direct Projection (JSON, Raw, CSV, DSV)
// ---------------------------------------------------------------------------

Direct_Case :: struct {
	src:        []u8,
	spec:       engine.Spec,
	framing:    engine.Framing,
	pl:         jq.Plan,
	dec:        engine.Decision,
	parent:     Jq_Eval_Parent,
	serial_w:   ^Jq_Eval_Worker,
	runner:     ^tape.Runner,
	direct_out: engine.Direct_Output,
	header:     bool,
}

@(private = "file")
bench_direct :: proc(c: ^Direct_Case) -> u64 {
	sink := hash_sink_init()
	opts := engine.Exec_Options{
		eval              = jq_eval_doc if c.parent.prog != nil else nil,
		eval_ctx          = rawptr(&c.parent) if c.runner != nil else rawptr(c.serial_w),
		workers           = {init = jq_worker_init, fini = jq_worker_fini} if c.runner != nil else {},
		runner            = c.runner,
		direct_out        = c.direct_out,
		direct_csv_header = c.header,
		direct_append_nl  = true,
		coalesce_emit     = true,
		emit              = {fn = hash_emit_fn, data = &sink},
	}
	res := engine.execute(&c.pl.contract, &c.dec, c.src, opts)
	if res.err != .None {
		probe_fail("engine probe: direct failed: %v", res.err)
	}
	return sink.hash ~ (res.records * 31) ~ (res.emitted * 17)
}

@(private = "file")
parity_direct :: proc(c: ^Direct_Case) -> string {
	sink := hash_sink_init()
	opts := engine.Exec_Options{
		eval              = jq_eval_doc if c.parent.prog != nil else nil,
		eval_ctx          = rawptr(&c.parent) if c.runner != nil else rawptr(c.serial_w),
		workers           = {init = jq_worker_init, fini = jq_worker_fini} if c.runner != nil else {},
		runner            = c.runner,
		direct_out        = c.direct_out,
		direct_csv_header = c.header,
		direct_append_nl  = true,
		coalesce_emit     = true,
		emit              = {fn = hash_emit_fn, data = &sink},
	}
	res := engine.execute(&c.pl.contract, &c.dec, c.src, opts)
	return fmt.tprintf("err=%v recs=%d emit=%d bytes=%d hash=%x", res.err, res.records, res.emitted, sink.bytes, sink.hash)
}

// ---------------------------------------------------------------------------
// Group 2: Parallel Records Execution (NDJSON 1T & 6T, with & without position)
// ---------------------------------------------------------------------------

Records_Case :: struct {
	src:       []u8,
	pl:        jq.Plan,
	dec:       engine.Decision,
	parent:    Jq_Eval_Parent,
	serial_w:  ^Jq_Eval_Worker,
	runner:    ^tape.Runner,
	need_pos:  bool,
	fast_json: engine.Fast_Json_Mode,
}

@(private = "file")
bench_records :: proc(c: ^Records_Case) -> u64 {
	sink := hash_sink_init()
	opts := engine.Exec_Options{
		eval              = jq_eval_doc,
		eval_ctx          = rawptr(&c.parent) if c.runner != nil else rawptr(c.serial_w),
		workers           = {init = jq_worker_init, fini = jq_worker_fini} if c.runner != nil else {},
		runner            = c.runner,
		fast_json         = c.fast_json,
		coalesce_emit     = true,
		need_record_index = c.need_pos,
		emit              = {fn = hash_emit_fn, data = &sink},
	}
	res := engine.execute(&c.pl.contract, &c.dec, c.src, opts)
	if res.err != .None {
		probe_fail("engine probe: records failed: %v", res.err)
	}
	return sink.hash ~ (res.records * 31) ~ (res.emitted * 17)
}

@(private = "file")
parity_records :: proc(c: ^Records_Case) -> string {
	sink := hash_sink_init()
	opts := engine.Exec_Options{
		eval              = jq_eval_doc,
		eval_ctx          = rawptr(&c.parent) if c.runner != nil else rawptr(c.serial_w),
		workers           = {init = jq_worker_init, fini = jq_worker_fini} if c.runner != nil else {},
		runner            = c.runner,
		fast_json         = c.fast_json,
		coalesce_emit     = true,
		need_record_index = c.need_pos,
		emit              = {fn = hash_emit_fn, data = &sink},
	}
	res := engine.execute(&c.pl.contract, &c.dec, c.src, opts)
	return fmt.tprintf("err=%v recs=%d emit=%d bytes=%d hash=%x", res.err, res.records, res.emitted, sink.bytes, sink.hash)
}

// ---------------------------------------------------------------------------
// Group 3: Parallel Spine Execution (Large JSON Array 1T & 6T)
// ---------------------------------------------------------------------------

@(private = "file")
spine_emit_total :: proc(_: rawptr, total: u64, emit: engine.Emitter) -> engine.Exec_Error {
	buf: [32]u8 = ---
	s := fmt.bprintf(buf[:], "%d\n", total)
	return .None if engine.emit_bytes(emit, transmute([]u8)s) else .Stopped
}

Spine_Case :: struct {
	src:             []u8,
	pl:              jq.Plan,
	dec:             engine.Decision,
	parent_full:     Jq_Eval_Parent,
	parent_each:     Jq_Eval_Parent,
	serial_full:     ^Jq_Eval_Worker,
	runner:          ^tape.Runner,
	collect_compact: bool,
	fast_json_each:  engine.Fast_Json_Mode,
	emit_total:      bool,
}

@(private = "file")
bench_spine :: proc(c: ^Spine_Case) -> u64 {
	sink := hash_sink_init()
	opts := engine.Exec_Options{
		eval                  = jq_eval_doc,
		eval_ctx              = rawptr(c.serial_full),
		eval_each             = jq_eval_doc,
		eval_each_ctx         = rawptr(&c.parent_each),
		workers               = {init = jq_worker_init, fini = jq_worker_fini},
		runner                = c.runner,
		coalesce_emit         = true,
		spine_collect_compact = c.collect_compact,
		fast_json_each        = c.fast_json_each,
		emit_total            = spine_emit_total if c.emit_total else nil,
		emit                  = {fn = hash_emit_fn, data = &sink},
	}
	res := engine.execute(&c.pl.contract, &c.dec, c.src, opts)
	if res.err != .None {
		probe_fail("engine probe: spine failed: %v", res.err)
	}
	return sink.hash ~ (res.emitted * 17)
}

@(private = "file")
parity_spine :: proc(c: ^Spine_Case) -> string {
	sink := hash_sink_init()
	opts := engine.Exec_Options{
		eval                  = jq_eval_doc,
		eval_ctx              = rawptr(c.serial_full),
		eval_each             = jq_eval_doc,
		eval_each_ctx         = rawptr(&c.parent_each),
		workers               = {init = jq_worker_init, fini = jq_worker_fini},
		runner                = c.runner,
		coalesce_emit         = true,
		spine_collect_compact = c.collect_compact,
		fast_json_each        = c.fast_json_each,
		emit_total            = spine_emit_total if c.emit_total else nil,
		emit                  = {fn = hash_emit_fn, data = &sink},
	}
	res := engine.execute(&c.pl.contract, &c.dec, c.src, opts)
	return fmt.tprintf("err=%v emit=%d bytes=%d hash=%x", res.err, res.emitted, sink.bytes, sink.hash)
}

// ---------------------------------------------------------------------------
// Group 4: Single-Doc Scan & Conditional Whole
// ---------------------------------------------------------------------------

Single_Exec_Case :: struct {
	src:      []u8,
	pl:       jq.Plan,
	dec:      engine.Decision,
	serial_w: ^Jq_Eval_Worker,
}

@(private = "file")
bench_single_exec :: proc(c: ^Single_Exec_Case) -> u64 {
	sink := hash_sink_init()
	res := engine.execute(&c.pl.contract, &c.dec, c.src, {
		eval     = jq_eval_doc,
		eval_ctx = rawptr(c.serial_w),
		emit     = {fn = hash_emit_fn, data = &sink},
	})
	if res.err != .None {
		probe_fail("engine probe: single exec failed: %v", res.err)
	}
	return sink.hash ~ (res.emitted * 17)
}

@(private = "file")
parity_single_exec :: proc(c: ^Single_Exec_Case) -> string {
	sink := hash_sink_init()
	res := engine.execute(&c.pl.contract, &c.dec, c.src, {
		eval     = jq_eval_doc,
		eval_ctx = rawptr(c.serial_w),
		emit     = {fn = hash_emit_fn, data = &sink},
	})
	return fmt.tprintf("err=%v recs=%d emit=%d bytes=%d hash=%x", res.err, res.records, res.emitted, sink.bytes, sink.hash)
}

// ---------------------------------------------------------------------------
// Group 5: Multi-Source Join
// ---------------------------------------------------------------------------

Join_Probe_Case :: struct {
	main_src: []u8,
	aux_src:  []u8,
	pl:       jq.Plan,
}

@(private = "file")
Join_Eval_Ctx :: struct {
	h:   query.Heap,
	idx: query.Hash_Index,
	buf: [dynamic]u8,
}

@(private = "file")
join_eval_cb :: proc(ctx: rawptr, doc: ^tape.Document, _: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	jc := (^Join_Eval_Ctx)(ctx)
	row, rs := query.document_value(&jc.h, doc^, owned = false)
	if rs != .Ok {
		return .Failed
	}
	defer query.release(&jc.h, row)
	key, ks := query.member(&jc.h, row, "service")
	if ks != .Ok {
		return .Failed
	}
	defer query.release(&jc.h, key)
	matches, _ := query.hash_index_lookup(&jc.idx, key)
	if len(matches) > 0 {
		clear(&jc.buf)
		if query.write_json(&jc.h, &jc.buf, matches[0], {}) != .Ok {
			return .Failed
		}
		append(&jc.buf, '\n')
		if !engine.emit_bytes(emit, jc.buf[:]) {
			return .Stopped
		}
	}
	return .None
}

@(private = "file")
bench_join :: proc(c: ^Join_Probe_Case) -> u64 {
	sink := hash_sink_init()
	aux_sources := [1]engine.Aux_Source{{name = "svcs", src = c.aux_src, spec = json.Spec.Json, framing = .Single}}
	aux_set, lres := engine.load_aux_sources(&c.pl.contract, aux_sources[:])
	if lres.err != .None {
		probe_fail("engine probe: load_aux_sources failed: %v", lres.err)
	}
	defer engine.destroy_aux_set(&aux_set)

	jc: Join_Eval_Ctx
	query.heap_init(&jc.h, context.allocator)
	jc.buf = make([dynamic]u8, 0, 128)
	defer {
		delete(jc.buf)
		query.heap_destroy(&jc.h)
	}
	b, ok := engine.aux_binding_for(&aux_set, "svcs")
	if !ok {
		probe_fail("engine probe: missing svcs aux binding")
	}
	aux_val, avs := engine.aux_binding_to_value(b, &jc.h)
	if avs != .Ok {
		probe_fail("engine probe: aux_binding_to_value failed")
	}
	defer query.release(&jc.h, aux_val)
	field_service_key :: proc(_: rawptr, h: ^query.Heap, row: query.Value) -> (key: query.Value, ok: bool, status: query.Status) {
		if query.type_of(row) != .Object { return query.ABSENT, false, .Ok }
		v := query.member(h, row, "service") or_return
		return v, v.kind != .Absent, .Ok
	}
	idx, ist := query.hash_index_build(&jc.h, aux_val, field_service_key)
	if ist != .Ok {
		probe_fail("engine probe: hash_index_build failed")
	}
	defer query.hash_index_destroy(&idx)
	jc.idx = idx

	dec := engine.decide(&c.pl.contract, json.Spec.Json, .Lines, {input_bytes = len(c.main_src), serial_eval_ctx = true})
	res := engine.execute(&c.pl.contract, &dec, c.main_src, {
		emit     = {fn = hash_emit_fn, data = &sink},
		eval     = join_eval_cb,
		eval_ctx = &jc,
	})
	if res.err != .None {
		probe_fail("engine probe: join failed: %v", res.err)
	}
	return sink.hash ~ (res.emitted * 17)
}

@(private = "file")
parity_join :: proc(c: ^Join_Probe_Case) -> string {
	return fmt.tprintf("hash=%x", bench_join(c))
}

// ---------------------------------------------------------------------------
// Group 6: Convert, Diff, Edit, Route & Explain
// ---------------------------------------------------------------------------

Convert_Case :: struct {
	json_doc:  []u8,
	rows_json: []u8,
}

@(private = "file")
bench_convert :: proc(c: ^Convert_Case) -> u64 {
	targets := [5]engine.Spec{yaml.Spec.Yaml_1_2, toml.Spec.Toml_1_0, cbor.Spec.Cbor, msgpack.Spec.Msgpack, xml.Spec.Xml}
	acc := u64(1)
	for tgt in targets {
		out, _, err := engine.format(c.json_doc, json.Spec.Json, tgt)
		if err != nil {
			probe_fail("engine probe: format to %v failed: %v", tgt, err)
		}
		acc = acc * 31 ~ fnv1a(out)
		delete(out)
	}
	csv_out, _, cerr := engine.format(c.rows_json, json.Spec.Json, dsv.Spec.Csv)
	if cerr != nil {
		probe_fail("engine probe: format to csv failed: %v", cerr)
	}
	acc = acc * 31 ~ fnv1a(csv_out)
	delete(csv_out)
	return acc
}

@(private = "file")
parity_convert :: proc(c: ^Convert_Case) -> string {
	return fmt.tprintf("hash=%x", bench_convert(c))
}

Diff_Case :: struct {
	src_a: []u8,
	src_b: []u8,
}

@(private = "file")
bench_diff :: proc(c: ^Diff_Case) -> u64 {
	res, err := engine.diff_bytes(c.src_a, json.Spec.Json, c.src_b, json.Spec.Json)
	if err != nil {
		probe_fail("engine probe: diff failed: %v", err)
	}
	defer engine.destroy_diff_result(&res)
	return u64(len(res.changes)) * 2654435761 + 1
}

@(private = "file")
parity_diff :: proc(c: ^Diff_Case) -> string {
	res, err := engine.diff_bytes(c.src_a, json.Spec.Json, c.src_b, json.Spec.Json)
	if err != nil {
		return fmt.tprintf("err=%v", err)
	}
	defer engine.destroy_diff_result(&res)
	return fmt.tprintf("changes=%d", len(res.changes))
}

Edit_Case :: struct {
	src: []u8,
}

@(private = "file")
bench_edit :: proc(c: ^Edit_Case) -> u64 {
	doc, berr := engine.build(c.src, json.Spec.Json)
	if berr != nil {
		probe_fail("engine probe: edit build failed: %v", berr)
	}
	defer tape.destroy(&doc)
	ov: edit.Overlay
	if oerr := edit.init(&ov, &doc); oerr != nil {
		probe_fail("engine probe: edit init failed: %v", oerr)
	}
	defer edit.destroy(&ov)
	root_h, rerr := edit.ensure_root(&ov)
	if rerr != nil {
		probe_fail("engine probe: edit ensure_root failed: %v", rerr)
	}
	if _, serr := edit.set_member(&ov, root_h, "revision", edit.val_int(42)); serr != nil {
		probe_fail("engine probe: edit set revision failed: %v", serr)
	}
	if _, aerr := edit.set_member(&ov, root_h, "region", edit.val_string("prod-east")); aerr != nil {
		probe_fail("engine probe: edit set region failed: %v", aerr)
	}
	cres, cerr := engine.edit_commit(&ov)
	if cerr != nil {
		probe_fail("engine probe: edit commit failed: %v", cerr)
	}
	defer engine.destroy_commit_result(&cres)
	return fnv1a(cres.bytes)
}

@(private = "file")
parity_edit :: proc(c: ^Edit_Case) -> string {
	return fmt.tprintf("hash=%x", bench_edit(c))
}

Explain_Case :: struct {
	plans:  [4]jq.Plan,
	runner: ^tape.Runner,
}

@(private = "file")
bench_explain :: proc(c: ^Explain_Case) -> u64 {
	acc := u64(1)
	for &pl, i in c.plans {
		fr := engine.Framing.Lines if i < 2 else engine.Framing.Single
		dec := engine.decide(&pl.contract, json.Spec.Json, fr, {runner = c.runner, input_bytes = 2 << 20})
		sb := strings.builder_make_len_cap(0, 256)
		engine.explain_to(&sb, &pl.contract, &dec)
		acc = acc * 31 ~ fnv1a(transmute([]u8)strings.to_string(sb))
		strings.builder_destroy(&sb)
	}
	return acc
}

@(private = "file")
parity_explain :: proc(c: ^Explain_Case) -> string {
	return fmt.tprintf("hash=%x", bench_explain(c))
}

// ---------------------------------------------------------------------------
// Group 7: Multi-File Execution (`execute_files`, 1T & 6T)
// ---------------------------------------------------------------------------

Multi_Files_Case :: struct {
	files:    []engine.File_Input,
	pl:       jq.Plan,
	parent:   Jq_Eval_Parent,
	serial_w: ^Jq_Eval_Worker,
	runner:   ^tape.Runner,
}

@(private = "file")
build_multi_json_file :: proc(file_idx, rows: int) -> []u8 {
	sb := strings.builder_make(0, rows * 124 + 48)
	fmt.sbprintf(&sb, `{{"shard":%d,"env":"prod","items":[`, file_idx)
	base_id := file_idx * rows
	for i in 0 ..< rows {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		g := base_id + i
		svc := SERVICES[g & 7]
		lvl := LEVELS[(g >> 3) & 3]
		status := 200 if (g % 9) != 0 else (503 if (g % 18) == 0 else 500)
		fmt.sbprintf(
			&sb,
			`{{"id":%d,"service":"%s","level":"%s","status":%d,"bytes":%d,"msg":"event %d shard %d"}}`,
			g, svc, lvl, status, 256 + (g * 97) % 4096, g, file_idx,
		)
	}
	strings.write_string(&sb, "]}\n")
	return transmute([]u8)strings.to_string(sb)
}

@(private = "file")
build_multi_csv_file :: proc(file_idx, rows: int) -> []u8 {
	sb := strings.builder_make(0, rows * 56 + 32)
	strings.write_string(&sb, "id,service,level,status,msg\n")
	base_id := file_idx * rows
	for i in 0 ..< rows {
		g := base_id + i
		svc := SERVICES[g & 7]
		lvl := LEVELS[(g >> 3) & 3]
		status := 200 if (g % 7) != 0 else 502
		if (g % 5) == 0 {
			fmt.sbprintf(&sb, "%d,%s,%s,%d,\"note, \"\"quoted\"\" #%d\"\n", g, svc, lvl, status, g)
		} else {
			fmt.sbprintf(&sb, "%d,%s,%s,%d,plain_msg_%d\n", g, svc, lvl, status, g)
		}
	}
	return transmute([]u8)strings.to_string(sb)
}

@(private = "file")
destroy_file_inputs :: proc(files: []engine.File_Input) {
	for f in files {
		delete(f.path)
		delete(f.src)
	}
	delete(files)
}

@(private = "file")
bench_multi_files :: proc(c: ^Multi_Files_Case) -> u64 {
	sink := hash_sink_init()
	r_opts := engine.Route_Options{runner = c.runner}
	opts := engine.Exec_Options{
		eval          = jq_eval_doc,
		eval_ctx      = rawptr(&c.parent) if c.runner != nil else rawptr(c.serial_w),
		workers       = {init = jq_worker_init, fini = jq_worker_fini} if c.runner != nil else {},
		runner        = c.runner,
		coalesce_emit = true,
		emit          = {fn = hash_emit_fn, data = &sink},
	}
	res := engine.execute_files(&c.pl.contract, c.files, r_opts, opts)
	if res.err != .None {
		probe_fail("engine probe: execute_files failed: %v", res.err)
	}
	return sink.hash ~ (res.records * 31) ~ (res.emitted * 17)
}

@(private = "file")
parity_multi_files :: proc(c: ^Multi_Files_Case) -> string {
	sink := hash_sink_init()
	r_opts := engine.Route_Options{runner = c.runner}
	opts := engine.Exec_Options{
		eval          = jq_eval_doc,
		eval_ctx      = rawptr(&c.parent) if c.runner != nil else rawptr(c.serial_w),
		workers       = {init = jq_worker_init, fini = jq_worker_fini} if c.runner != nil else {},
		runner        = c.runner,
		coalesce_emit = true,
		emit          = {fn = hash_emit_fn, data = &sink},
	}
	res := engine.execute_files(&c.pl.contract, c.files, r_opts, opts)
	return fmt.tprintf("err=%v recs=%d emit=%d bytes=%d hash=%x", res.err, res.records, res.emitted, sink.bytes, sink.hash)
}

// ---------------------------------------------------------------------------
// Entry Point
// ---------------------------------------------------------------------------

@(private = "file")
any_selected :: proc(names: []string) -> bool {
	for n in names {
		if bench.selected(n) {
			return true
		}
	}
	return false
}

main :: proc() {
	pool: host.Pool
	if perr := host.pool_init(&pool, PAR_THREADS); perr != nil {
		probe_fail("engine probe: pool_init failed: %v", perr)
	}
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// Group 1 & 2: NDJSON direct projection + coarse parallel records + conditional whole
	ndjson_names := [?]string{
		"direct_json_ndjson_1t",
		"direct_json_ndjson_6t",
		"direct_raw_ndjson_1t",
		"direct_raw_ndjson_6t",
		"direct_csv_ndjson_1t",
		"direct_csv_ndjson_6t",
		"records_par_1t_no_pos",
		"records_par_6t_no_pos",
		"records_par_6t_pos",
		"records_par_6t_json5",
		"exec_cond_whole_ndjson",
		"exec_cond_whole_ndjson_strcmp",
		"exec_cond_whole_ndjson_float",
	}
	if any_selected(ndjson_names[:]) {
		nd := build_ndjson(NDJSON_ROWS)
		defer delete(nd)

		if any_selected({"direct_json_ndjson_1t", "direct_json_ndjson_6t", "direct_csv_ndjson_1t", "direct_csv_ndjson_6t"}) {
			prog, pl := must_compile_plan(`{id: .id, service: .service, msg: .msg}`)
			defer jq.destroy_program(prog)
			defer jq.destroy_plan(&pl)

			if bench.selected("direct_json_ndjson_1t") {
				c := Direct_Case{src = nd, spec = json.Spec.Json, framing = .Lines, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Lines, {input_bytes = len(nd)}), direct_out = .Json}
				bench.run_with("direct_json_ndjson_1t", len(nd), &c, bench_direct, parity_direct)
			}
			if bench.selected("direct_json_ndjson_6t") {
				c := Direct_Case{src = nd, spec = json.Spec.Json, framing = .Lines, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(nd)}), runner = runner, direct_out = .Json}
				bench.run_with("direct_json_ndjson_6t", len(nd), &c, bench_direct, parity_direct)
			}
			if bench.selected("direct_csv_ndjson_1t") {
				c := Direct_Case{src = nd, spec = json.Spec.Json, framing = .Lines, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Lines, {input_bytes = len(nd)}), direct_out = .Csv, header = true}
				bench.run_with("direct_csv_ndjson_1t", len(nd), &c, bench_direct, parity_direct)
			}
			if bench.selected("direct_csv_ndjson_6t") {
				c := Direct_Case{src = nd, spec = json.Spec.Json, framing = .Lines, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(nd)}), runner = runner, direct_out = .Csv, header = true}
				bench.run_with("direct_csv_ndjson_6t", len(nd), &c, bench_direct, parity_direct)
			}
		}

		if any_selected({"direct_raw_ndjson_1t", "direct_raw_ndjson_6t"}) {
			prog, pl := must_compile_plan(`.msg`)
			defer jq.destroy_program(prog)
			defer jq.destroy_plan(&pl)
			parent := Jq_Eval_Parent{prog = prog, raw_out = true, append_nl = true}
			sw := (^Jq_Eval_Worker)(jq_worker_init(&parent, 0, context.allocator))
			defer jq_worker_fini(&parent, 0, sw)

			if bench.selected("direct_raw_ndjson_1t") {
				c := Direct_Case{src = nd, spec = json.Spec.Json, framing = .Lines, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Lines, {input_bytes = len(nd)}), parent = parent, serial_w = sw, direct_out = .Raw}
				bench.run_with("direct_raw_ndjson_1t", len(nd), &c, bench_direct, parity_direct)
			}
			if bench.selected("direct_raw_ndjson_6t") {
				c := Direct_Case{src = nd, spec = json.Spec.Json, framing = .Lines, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(nd)}), parent = parent, runner = runner, direct_out = .Raw}
				bench.run_with("direct_raw_ndjson_6t", len(nd), &c, bench_direct, parity_direct)
			}
		}

		if any_selected({"records_par_1t_no_pos", "records_par_6t_no_pos", "records_par_6t_pos", "records_par_6t_json5"}) {
			prog, pl := must_compile_plan(`select(.status >= 400) | {id: .id, service: .service, status: .status}`)
			defer jq.destroy_program(prog)
			defer jq.destroy_plan(&pl)
			parent := Jq_Eval_Parent{prog = prog, append_nl = true}
			sw := (^Jq_Eval_Worker)(jq_worker_init(&parent, 0, context.allocator))
			defer jq_worker_fini(&parent, 0, sw)

			if bench.selected("records_par_1t_no_pos") {
				c := Records_Case{src = nd, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Lines, {input_bytes = len(nd)}), parent = parent, serial_w = sw}
				bench.run_with("records_par_1t_no_pos", len(nd), &c, bench_records, parity_records)
			}
			if bench.selected("records_par_6t_no_pos") {
				c := Records_Case{src = nd, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(nd)}), parent = parent, runner = runner, need_pos = false}
				bench.run_with("records_par_6t_no_pos", len(nd), &c, bench_records, parity_records)
			}
			if bench.selected("records_par_6t_pos") {
				c := Records_Case{src = nd, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(nd)}), parent = parent, runner = runner, need_pos = true}
				bench.run_with("records_par_6t_pos", len(nd), &c, bench_records, parity_records)
			}
			if bench.selected("records_par_6t_json5") {
				c := Records_Case{src = nd, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json5, .Lines, {runner = runner, input_bytes = len(nd)}), parent = parent, runner = runner, need_pos = false}
				bench.run_with("records_par_6t_json5", len(nd), &c, bench_records, parity_records)
			}
		}

		Cond_Case_Def :: struct {
			name, filter: string,
		}
		cond_cases := [?]Cond_Case_Def{
			{"exec_cond_whole_ndjson", `select(.status == 503)`},
			{"exec_cond_whole_ndjson_strcmp", `select(.service >= "search-index")`},
			{"exec_cond_whole_ndjson_float", `select(.latency_ms > 450.5)`},
		}
		for cc in cond_cases {
			if !bench.selected(cc.name) { continue }
			prog, pl := must_compile_plan(cc.filter)
			defer jq.destroy_program(prog)
			defer jq.destroy_plan(&pl)
			parent := Jq_Eval_Parent{prog = prog, append_nl = true}
			sw := (^Jq_Eval_Worker)(jq_worker_init(&parent, 0, context.allocator))
			defer jq_worker_fini(&parent, 0, sw)
			c := Single_Exec_Case{src = nd, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Lines, {input_bytes = len(nd)}), serial_w = sw}
			bench.run_with(cc.name, len(nd), &c, bench_single_exec, parity_single_exec)
		}
	}

	// DSV direct projection
	if bench.selected("direct_dsv_json_1t") {
		csv_src := build_dsv(DSV_ROWS)
		defer delete(csv_src)
		prog, pl := must_compile_plan(`{id: .id, service: .service, msg: .msg}`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&pl)
		c := Direct_Case{src = csv_src, spec = dsv.Spec.Csv, framing = .Lines, pl = pl, dec = engine.decide(&pl.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv_src)}), direct_out = .Json}
		bench.run_with("direct_dsv_json_1t", len(csv_src), &c, bench_direct, parity_direct)
	}

	// Group 3 & 4: Large JSON/JSON5 array spine parallel + single-doc partial scan
	spine_names := [?]string{"spine_par_1t", "spine_par_6t", "spine_par_6t_collect", "spine_json5_1t", "spine_json5_6t", "exec_single_scan", "spine_par_6t_length"}
	if any_selected(spine_names[:]) {
		arr := build_spine_array(SPINE_ROWS)
		defer delete(arr)

		if bench.selected("spine_par_6t_length") {
			prog, pl := must_compile_plan(`.items | length`)
			defer jq.destroy_program(prog)
			defer jq.destroy_plan(&pl)
			p_full := Jq_Eval_Parent{prog = prog, append_nl = true}
			p_each := Jq_Eval_Parent{prog = prog, append_nl = true}
			sw_full := (^Jq_Eval_Worker)(jq_worker_init(&p_full, 0, context.allocator))
			defer jq_worker_fini(&p_full, 0, sw_full)
			c := Spine_Case{src = arr, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(arr)}), parent_full = p_full, parent_each = p_each, serial_full = sw_full, runner = runner, emit_total = true}
			bench.run_with("spine_par_6t_length", len(arr), &c, bench_spine, parity_spine)
		}

		if any_selected({"spine_par_1t", "spine_par_6t"}) {
			prog_full, pl := must_compile_plan(`.items[] | select(.status >= 500) | {id: .id, svc: .service}`, {materialize_each = true})
			defer jq.destroy_program(prog_full)
			defer jq.destroy_plan(&pl)
			prog_each, errs_e := jq.compile(`select(.status >= 500) | {id: .id, svc: .service}`)
			if len(errs_e) > 0 || prog_each == nil {
				probe_fail("engine probe: each compile failed")
			}
			defer jq.destroy_program(prog_each)

			p_full := Jq_Eval_Parent{prog = prog_full, append_nl = true}
			p_each := Jq_Eval_Parent{prog = prog_each, append_nl = true}
			sw_full := (^Jq_Eval_Worker)(jq_worker_init(&p_full, 0, context.allocator))
			defer jq_worker_fini(&p_full, 0, sw_full)

			if bench.selected("spine_par_1t") {
				c := Spine_Case{src = arr, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Single, {input_bytes = len(arr)}), parent_full = p_full, parent_each = p_each, serial_full = sw_full}
				bench.run_with("spine_par_1t", len(arr), &c, bench_spine, parity_spine)
			}
			if bench.selected("spine_par_6t") {
				c := Spine_Case{src = arr, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(arr)}), parent_full = p_full, parent_each = p_each, serial_full = sw_full, runner = runner}
				bench.run_with("spine_par_6t", len(arr), &c, bench_spine, parity_spine)
			}
		}

		if any_selected({"spine_json5_1t", "spine_json5_6t"}) {
			arr5 := build_spine_array_json5(SPINE_ROWS)
			defer delete(arr5)
			prog_full, pl := must_compile_plan(`.items[] | select(.status >= 500) | {id: .id, svc: .service}`, {materialize_each = true})
			defer jq.destroy_program(prog_full)
			defer jq.destroy_plan(&pl)
			prog_each, errs_e := jq.compile(`select(.status >= 500) | {id: .id, svc: .service}`)
			if len(errs_e) > 0 || prog_each == nil {
				probe_fail("engine probe: json5 each compile failed")
			}
			defer jq.destroy_program(prog_each)

			p_full := Jq_Eval_Parent{prog = prog_full, append_nl = true}
			p_each := Jq_Eval_Parent{prog = prog_each, append_nl = true}
			sw_full := (^Jq_Eval_Worker)(jq_worker_init(&p_full, 0, context.allocator))
			defer jq_worker_fini(&p_full, 0, sw_full)

			if bench.selected("spine_json5_1t") {
				c := Spine_Case{src = arr5, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json5, .Single, {input_bytes = len(arr5)}), parent_full = p_full, parent_each = p_each, serial_full = sw_full}
				bench.run_with("spine_json5_1t", len(arr5), &c, bench_spine, parity_spine)
			}
			if bench.selected("spine_json5_6t") {
				c := Spine_Case{src = arr5, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json5, .Single, {runner = runner, input_bytes = len(arr5)}), parent_full = p_full, parent_each = p_each, serial_full = sw_full, runner = runner}
				bench.run_with("spine_json5_6t", len(arr5), &c, bench_spine, parity_spine)
			}
		}

		if bench.selected("spine_par_6t_collect") {
			prog_full, pl := must_compile_plan(`[.items[] | {id: .id, svc: .service, st: .status}]`, {materialize_each = true})
			defer jq.destroy_program(prog_full)
			defer jq.destroy_plan(&pl)
			prog_each, errs_e := jq.compile(`{id: .id, svc: .service, st: .status}`)
			if len(errs_e) > 0 || prog_each == nil {
				probe_fail("engine probe: collect each compile failed")
			}
			defer jq.destroy_program(prog_each)
			p_full := Jq_Eval_Parent{prog = prog_full, append_nl = true}
			p_each := Jq_Eval_Parent{prog = prog_each, append_nl = true}
			sw_full := (^Jq_Eval_Worker)(jq_worker_init(&p_full, 0, context.allocator))
			defer jq_worker_fini(&p_full, 0, sw_full)
			c := Spine_Case{src = arr, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(arr)}), parent_full = p_full, parent_each = p_each, serial_full = sw_full, runner = runner, collect_compact = true}
			bench.run_with("spine_par_6t_collect", len(arr), &c, bench_spine, parity_spine)
		}

		if bench.selected("exec_single_scan") {
			prog, pl := must_compile_plan(`{ver: .meta.version, env: .meta.env, first: .items[0].service}`)
			defer jq.destroy_program(prog)
			defer jq.destroy_plan(&pl)
			parent := Jq_Eval_Parent{prog = prog, append_nl = true}
			sw := (^Jq_Eval_Worker)(jq_worker_init(&parent, 0, context.allocator))
			defer jq_worker_fini(&parent, 0, sw)
			c := Single_Exec_Case{src = arr, pl = pl, dec = engine.decide(&pl.contract, json.Spec.Json, .Single, {input_bytes = len(arr)}), serial_w = sw}
			bench.run_with("exec_single_scan", len(arr), &c, bench_single_exec, parity_single_exec)
		}
	}

	// Group 5: Multi-source join
	if bench.selected("join_ndjson_aux") {
		main_nd := build_ndjson(JOIN_ROWS)
		defer delete(main_nd)
		aux_svcs := build_aux_services(AUX_SVCS)
		defer delete(aux_svcs)
		prog, pl := must_compile_plan(`.service`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&pl)
		c := Join_Probe_Case{main_src = main_nd, aux_src = aux_svcs, pl = pl}
		bench.run_with("join_ndjson_aux", len(main_nd) + len(aux_svcs), &c, bench_join, parity_join)
	}

	// Group 6: Convert, Diff, Edit, Route & Explain
	if any_selected({"convert_json_formats", "diff_json_docs", "edit_json_commit"}) {
		doc_src := build_convert_doc()
		defer delete(doc_src)
		if bench.selected("convert_json_formats") {
			rows_src := build_aux_services(256)
			defer delete(rows_src)
			c := Convert_Case{json_doc = doc_src, rows_json = rows_src}
			bench.run_with("convert_json_formats", len(doc_src) * 5 + len(rows_src), &c, bench_convert, parity_convert)
		}
		if bench.selected("diff_json_docs") {
			doc_b := strings.clone(string(doc_src))
			defer delete(doc_b)
			doc_b_mod, was_alloc := strings.replace(doc_b, `"prod-west"`, `"prod-east"`, 1)
			defer if was_alloc { delete(doc_b_mod) }
			c := Diff_Case{src_a = doc_src, src_b = transmute([]u8)doc_b_mod}
			bench.run_with("diff_json_docs", len(doc_src) * 2, &c, bench_diff, parity_diff)
		}
		if bench.selected("edit_json_commit") {
			c := Edit_Case{src = doc_src}
			bench.run_with("edit_json_commit", len(doc_src), &c, bench_edit, parity_edit)
		}
	}

	if bench.selected("route_and_explain") {
		p0, pl0 := must_compile_plan(`{id: .id, svc: .service}`)
		defer jq.destroy_program(p0); defer jq.destroy_plan(&pl0)
		p1, pl1 := must_compile_plan(`select(.status == 503)`)
		defer jq.destroy_program(p1); defer jq.destroy_plan(&pl1)
		p2, pl2 := must_compile_plan(`.items[] | .service`, {materialize_each = true})
		defer jq.destroy_program(p2); defer jq.destroy_plan(&pl2)
		p3, pl3 := must_compile_plan(`.meta.env`)
		defer jq.destroy_program(p3); defer jq.destroy_plan(&pl3)
		c := Explain_Case{plans = {pl0, pl1, pl2, pl3}, runner = runner}
		bench.run_with("route_and_explain", 4, &c, bench_explain, parity_explain)
	}

	// Group 7: Multi-file parallel dispatch (48 JSON / CSV files, 1T & 6T)
	if any_selected({"multi_file_json_1t", "multi_file_json_6t"}) {
		files := make([]engine.File_Input, MULTI_FILE_COUNT)
		total_bytes := 0
		for i in 0 ..< MULTI_FILE_COUNT {
			src := build_multi_json_file(i, MULTI_JSON_ROWS)
			total_bytes += len(src)
			files[i] = {
				path    = fmt.aprintf("shard_%02d.json", i),
				src     = src,
				spec    = json.Spec.Json,
				framing = .Single,
			}
		}
		defer destroy_file_inputs(files)

		prog, pl := must_compile_plan(`.items[] | select(.status >= 500) | {id: .id, svc: .service, st: .status}`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&pl)
		parent := Jq_Eval_Parent{prog = prog, append_nl = true}
		sw := (^Jq_Eval_Worker)(jq_worker_init(&parent, 0, context.allocator))
		defer jq_worker_fini(&parent, 0, sw)

		if bench.selected("multi_file_json_1t") {
			c := Multi_Files_Case{files = files, pl = pl, parent = parent, serial_w = sw}
			bench.run_with("multi_file_json_1t", total_bytes, &c, bench_multi_files, parity_multi_files)
		}
		if bench.selected("multi_file_json_6t") {
			c := Multi_Files_Case{files = files, pl = pl, parent = parent, runner = runner}
			bench.run_with("multi_file_json_6t", total_bytes, &c, bench_multi_files, parity_multi_files)
		}
	}

	if any_selected({"multi_file_csv_1t", "multi_file_csv_6t"}) {
		files := make([]engine.File_Input, MULTI_FILE_COUNT)
		total_bytes := 0
		for i in 0 ..< MULTI_FILE_COUNT {
			src := build_multi_csv_file(i, MULTI_CSV_ROWS)
			total_bytes += len(src)
			files[i] = {
				path    = fmt.aprintf("table_%02d.csv", i),
				src     = src,
				spec    = dsv.Spec.Csv,
				framing = .Lines,
			}
		}
		defer destroy_file_inputs(files)

		prog, pl := must_compile_plan(`select(.status == "502") | {id: .id, svc: .service}`)
		defer jq.destroy_program(prog)
		defer jq.destroy_plan(&pl)
		parent := Jq_Eval_Parent{prog = prog, append_nl = true}
		sw := (^Jq_Eval_Worker)(jq_worker_init(&parent, 0, context.allocator))
		defer jq_worker_fini(&parent, 0, sw)

		if bench.selected("multi_file_csv_1t") {
			c := Multi_Files_Case{files = files, pl = pl, parent = parent, serial_w = sw}
			bench.run_with("multi_file_csv_1t", total_bytes, &c, bench_multi_files, parity_multi_files)
		}
		if bench.selected("multi_file_csv_6t") {
			c := Multi_Files_Case{files = files, pl = pl, parent = parent, runner = runner}
			bench.run_with("multi_file_csv_6t", total_bytes, &c, bench_multi_files, parity_multi_files)
		}
	}
}
