package jq_probe

import "core:fmt"
import "core:os"
import bench "bench:harness"
import "stury:lang/jq"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"

// Benchmark probe for `stury:jq`: compilation, query planning, streaming filters, chained field walks,
// map/project, reduce over arrays and ranges, sort_by/group_by, native updates, regex tests, and hash joins.
// Every group is guarded by `bench.selected(...)` so `--only` loads only the fixtures it needs.

@(private = "file", cold)
probe_fail :: proc(msg: string, args: ..any) -> ! {
	fmt.eprintfln(msg, ..args)
	os.exit(1)
}

@(private = "file")
read_fixture :: proc(fixtures, name: string) -> []u8 {
	path := fmt.tprintf("%s/%s", fixtures, name)
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {
		probe_fail("jq probe: cannot read %s: %v", path, err)
	}
	return data
}

@(private = "file")
build_json_doc :: proc(src: []u8) -> tape.Document {
	doc, err := json.build(src, .Json, {}, context.allocator)
	if err != nil {
		probe_fail("jq probe: json.build failed: %v", err)
	}
	return doc
}

@(private = "file")
must_compile :: proc(src: string) -> ^jq.Program {
	prog, errs := jq.compile(src)
	if len(errs) > 0 || prog == nil {
		probe_fail("jq probe: compile %q failed", src)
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
	case .Array, .Object:
		return u64(query.length_of(h, v)) * 2654435761 + 19
	}
	return 23
}

@(private = "file")
Sink_State :: struct {
	count: u64,
	sum:   u64,
}

@(private = "file")
sink_checksum :: proc(data: rawptr, v: query.Value, h: ^query.Heap) -> bool {
	s := (^Sink_State)(data)
	s.count += 1
	s.sum += checksum_value(h, v)
	query.release(h, v)
	return true
}

// ---------------------------------------------------------------------------
// Group 1: Compile & Plan
// ---------------------------------------------------------------------------

SIMPLE_PROG :: `.logs[] | select(.level == "error") | .service`

COMPLEX_PROG :: `def classify: if .status >= 500 then "err" elif .status >= 400 then "warn" else "ok" end;
[.logs[] | select(.duration_ms > 50 and .bytes > 0) | {svc: .service, cls: classify, label: "\(.service):\(.status)"}]
| group_by(.svc)
| map({svc: .[0].svc, n: length, errs: (reduce .[] as $x (0; . + (if $x.cls == "err" then 1 else 0 end)))})`

Compile_Case :: struct {
	src: string,
}

@(private = "file")
bench_compile :: proc(c: ^Compile_Case) -> u64 {
	prog, errs := jq.compile(c.src)
	if len(errs) > 0 || prog == nil {
		probe_fail("jq probe: compile failed")
	}
	n := u64(len(prog.funcs)) * 31 + u64(prog.body.height) * 17 + 1
	jq.destroy_program(prog)
	return n
}

@(private = "file")
parity_compile :: proc(c: ^Compile_Case) -> string {
	prog, errs := jq.compile(c.src)
	defer jq.destroy_program(prog)
	return fmt.tprintf("errs=%d funcs=%d height=%d", len(errs), len(prog.funcs) if prog != nil else 0, prog.body.height if prog != nil && prog.body != nil else 0)
}

Plan_Case :: struct {
	progs: [5]^jq.Program,
}

@(private = "file")
bench_plan_analyze :: proc(c: ^Plan_Case) -> u64 {
	sum: u64
	for p in c.progs {
		plan := jq.analyze(p)
		sum = sum * 31 + u64(plan.main.mode) + u64(plan.hints.split.kind) * 7 + u64(plan.hints.projection.shape) * 13 + u64(plan.hints.conditional.active) * 29 + 1
		jq.destroy_plan(&plan)
	}
	return sum
}

@(private = "file")
parity_plan_analyze :: proc(c: ^Plan_Case) -> string {
	return fmt.tprintf("sum=%d", bench_plan_analyze(c))
}

// ---------------------------------------------------------------------------
// Group 2: Filter Execution
// ---------------------------------------------------------------------------

Exec_Case :: struct {
	h:     ^query.Heap,
	prog:  ^jq.Program,
	run:   jq.Run,
	input: query.Value,
	sink:  Sink_State,
}

@(private = "file")
bench_exec :: proc(c: ^Exec_Case) -> u64 {
	c.sink = {}
	end := jq.run_value(&c.run, query.retain(c.input), sink_checksum, &c.sink)
	if end != .Done {
		probe_fail("jq probe: run ended with %v", end)
	}
	return c.sink.count * 1000003 + c.sink.sum
}

@(private = "file")
parity_exec :: proc(c: ^Exec_Case) -> string {
	c.sink = {}
	end := jq.run_value(&c.run, query.retain(c.input), sink_checksum, &c.sink)
	return fmt.tprintf("end=%v count=%d sum=%d", end, c.sink.count, c.sink.sum)
}

@(private = "file")
run_exec_case :: proc(name: string, bytes: int, h: ^query.Heap, input: query.Value, expr: string) {
	if !bench.selected(name) {
		return
	}
	prog := must_compile(expr)
	defer jq.destroy_program(prog)
	c := Exec_Case{h = h, prog = prog, input = input}
	jq.run_init(&c.run, prog, h, nil)
	defer jq.run_destroy(&c.run)
	bench.run_with(name, bytes, &c, bench_exec, parity_exec)
}

// ---------------------------------------------------------------------------
// Group 3: Hash Join
// ---------------------------------------------------------------------------

Join_Case :: struct {
	h:        ^query.Heap,
	logs:     query.Value,
	services: query.Value,
	prog:     ^jq.Program,
}

@(private = "file")
bench_hash_join :: proc(c: ^Join_Case) -> u64 {
	Count :: struct {
		h: ^query.Heap,
		n: u64,
	}
	on_val :: proc(data: rawptr, v: query.Value, h: ^query.Heap) -> bool {
		st := (^Count)(data)
		st.n += u64(query.length_of(h, v))
		query.release(h, v)
		return true
	}
	globals := [3]query.Value{query.NULL, query.NULL, c.services}
	run: jq.Run
	jq.run_init(&run, c.prog, c.h, globals[:])
	defer jq.run_destroy(&run)
	st := Count{h = c.h}
	if jq.run_value(&run, query.retain(c.logs), on_val, &st) != .Done {
		probe_fail("jq probe: hash_join failed")
	}
	return st.n
}

@(private = "file")
parity_hash_join :: proc(c: ^Join_Case) -> string {
	return fmt.tprintf("rows=%d", bench_hash_join(c))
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
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"

	// Compile & Plan cases (no fixture I/O).
	if bench.selected("compile_simple") {
		c := Compile_Case{src = SIMPLE_PROG}
		bench.run_with("compile_simple", len(c.src), &c, bench_compile, parity_compile)
	}
	if bench.selected("compile_complex") {
		c := Compile_Case{src = COMPLEX_PROG}
		bench.run_with("compile_complex", len(c.src), &c, bench_compile, parity_compile)
	}
	if bench.selected("plan_analyze") {
		pc := Plan_Case{
			progs = {
				must_compile(`.logs[] | select(.level == "error") | {id: .id, svc: .service}`),
				must_compile(`[.logs[] | select(.status >= 500)] | length`),
				must_compile(`reduce .logs[] as $x (0; . + $x.bytes)`),
				must_compile(`{id: .id, svc: .meta.service, st: .status}`),
				must_compile(`select(.status == 500)`),
			},
		}
		defer for p in pc.progs {
			jq.destroy_program(p)
		}
		bench.run_with("plan_analyze", 5, &pc, bench_plan_analyze, parity_plan_analyze)
	}

	// Synthetic range reduce (no fixture I/O).
	if bench.selected("reduce_range_100k") {
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		run_exec_case("reduce_range_100k", 100_000 * 8, &h, query.NULL, `reduce range(100000) as $i (0; . + $i)`)
	}

	// `logs.json` cases.
	logs_names := [?]string{
		"stream_field_logs",
		"stream_select_str_logs",
		"stream_select_num_logs",
		"stream_project_obj_logs",
		"stream_count_logs",
		"map_project_logs",
		"reduce_sum_logs",
		"sort_by_logs",
		"group_by_logs",
		"update_field_logs",
		"regex_test_logs",
		"hash_join_logs",
	}
	if any_selected(logs_names[:]) {
		src := read_fixture(fixtures, "logs.json")
		defer delete(src)
		doc := build_json_doc(src)
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		logs_doc, ds := query.document_value(&h, doc, true)
		if ds != .Ok {
			probe_fail("jq probe: document_value failed")
		}
		defer query.release(&h, logs_doc)
		bytes := len(src)

		run_exec_case("stream_field_logs", bytes, &h, logs_doc, `.logs[] | .service`)
		run_exec_case("stream_select_str_logs", bytes, &h, logs_doc, `.logs[] | select(.level == "error")`)
		run_exec_case("stream_select_num_logs", bytes, &h, logs_doc, `.logs[] | select(.status >= 400)`)
		run_exec_case("stream_project_obj_logs", bytes, &h, logs_doc, `.logs[] | {id: .id, svc: .service, st: .status}`)
		run_exec_case("stream_count_logs", bytes, &h, logs_doc, `[.logs[] | select(.level == "error")] | length`)
		run_exec_case("map_project_logs", bytes, &h, logs_doc, `[.logs[] | {id: .id, st: .status}]`)
		run_exec_case("reduce_sum_logs", bytes, &h, logs_doc, `reduce .logs[] as $x (0; . + $x.bytes)`)
		run_exec_case("sort_by_logs", bytes, &h, logs_doc, `.logs | sort_by(.duration_ms)`)
		run_exec_case("group_by_logs", bytes, &h, logs_doc, `.logs | group_by(.service)`)
		run_exec_case("update_field_logs", bytes, &h, logs_doc, `[.logs[] | .status = 200]`)
		run_exec_case("regex_test_logs", bytes, &h, logs_doc, `[.logs[] | select(.msg | test("time(out)?|refused"))] | length`)

		if bench.selected("hash_join_logs") {
			logs_arr, ls := query.member(&h, logs_doc, "logs")
			if ls != .Ok {
				probe_fail("jq probe: .logs member failed")
			}
			defer query.release(&h, logs_arr)
			svc_prog := must_compile(`unique_by(.service)`)
			defer jq.destroy_program(svc_prog)
			Svc_Out :: struct {
				val:   query.Value,
				found: bool,
			}
			on_svc :: proc(data: rawptr, v: query.Value, _: ^query.Heap) -> bool {
				o := (^Svc_Out)(data)
				o.val, o.found = v, true
				return false
			}
			svc_run: jq.Run
			jq.run_init(&svc_run, svc_prog, &h, nil)
			svc_out: Svc_Out
			if jq.run_value(&svc_run, query.retain(logs_arr), on_svc, &svc_out) == .Failed || !svc_out.found {
				jq.run_destroy(&svc_run)
				probe_fail("jq probe: services extraction failed")
			}
			jq.run_destroy(&svc_run)
			defer query.release(&h, svc_out.val)
			join_prog, jerrs := jq.compile(`hash_join($services; .service; .service)`, {variables = {"services"}})
			if len(jerrs) != 0 {
				probe_fail("jq probe: hash_join compile failed")
			}
			defer jq.destroy_program(join_prog)
			jc := Join_Case{h = &h, logs = logs_arr, services = svc_out.val, prog = join_prog}
			bench.run_with("hash_join_logs", bytes, &jc, bench_hash_join, parity_hash_join)
		}
	}

	// `nested.json` cases.
	if bench.selected("stream_deep_field_nested") {
		src := read_fixture(fixtures, "nested.json")
		defer delete(src)
		doc := build_json_doc(src)
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		nested_doc, ds := query.document_value(&h, doc, true)
		if ds != .Ok {
			probe_fail("jq probe: nested document_value failed")
		}
		defer query.release(&h, nested_doc)
		run_exec_case("stream_deep_field_nested", len(src), &h, nested_doc, `.[] | .nested.b.c`)
	}
}
