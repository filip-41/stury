package jsonpath_probe

import "core:fmt"
import "core:os"
import bench "bench:harness"
import "stury:formats/json"
import "stury:lang/jsonpath"
import "stury:lib/query"

// Benchmark probe for `stury:jsonpath` over `bench/fixtures/logs.json`, `nested.json`, and `wide.json`.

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
		probe_fail("jsonpath probe: cannot read %s: %v", path, err)
	}
	return data
}

@(private = "file")
fnv1a_str :: proc "contextless" (h: u64, s: string) -> u64 {
	acc := h
	for i in 0 ..< len(s) {
		acc = (acc ~ u64(s[i])) * 1099511628211
	}
	return acc
}

@(private = "file")
Sink :: struct {
	h:     ^query.Heap,
	count: u64,
	hash:  u64,
}

@(private = "file")
sink_cb :: proc(data: rawptr, v: query.Value, norm_path: string) -> bool {
	s := (^Sink)(data)
	defer query.release(s.h, v)
	s.count += 1
	h := s.hash
	#partial switch query.type_of(v) {
	case .String:
		h = fnv1a_str(h, query.text_of(v))
	case .Number:
		if iv, ok := query.as_i64(v); ok {
			h = (h ~ u64(iv)) * 1099511628211
		} else {
			h = (h ~ transmute(u64)query.as_f64(v)) * 1099511628211
		}
	case .True:
		h = (h ~ 1) * 1099511628211
	case .False:
		h = (h ~ 2) * 1099511628211
	case .Null:
		h = (h ~ 3) * 1099511628211
	case:
		h = (h ~ u64(query.type_of(v))) * 1099511628211
	}
	if len(norm_path) > 0 {
		h = fnv1a_str(h, norm_path)
	}
	s.hash = h
	return true
}

// ---------------------------------------------------------------------------
// Compile & Plan cases
// ---------------------------------------------------------------------------

Compile_Case :: struct {
	queries: []string,
}

bench_compile :: proc(c: ^Compile_Case) -> u64 {
	acc: u64 = 1
	for q in c.queries {
		prog, err := jsonpath.compile(q)
		if err.kind != .None {
			probe_fail("jsonpath probe: compile %q failed: %s", q, err.message)
		}
		acc = acc * 31 + u64(len(prog.root.segments)) + u64(prog.plan.main.mode) * 7 + u64(len(prog.plan.main.paths)) * 13 + u64(prog.plan.hints.split.kind) * 17 + u64(prog.plan.hints.projection.shape) * 19
		jsonpath.destroy_program(prog)
	}
	return acc
}

parity_compile :: proc(c: ^Compile_Case) -> string {
	total_segs, total_paths, splits, projs: int
	for q in c.queries {
		prog, err := jsonpath.compile(q)
		if err.kind != .None {
			probe_fail("jsonpath probe: compile %q failed: %s", q, err.message)
		}
		total_segs += len(prog.root.segments)
		total_paths += len(prog.plan.main.paths)
		if prog.plan.hints.split.kind != .None {
			splits += 1
		}
		if prog.plan.hints.projection.shape != .None {
			projs += 1
		}
		jsonpath.destroy_program(prog)
	}
	return fmt.tprintf("segs=%d paths=%d splits=%d projs=%d", total_segs, total_paths, splits, projs)
}

// ---------------------------------------------------------------------------
// Eval cases
// ---------------------------------------------------------------------------

Eval_Case :: struct {
	h:    ^query.Heap,
	root: query.Value,
	prog: ^jsonpath.Program,
	run:  jsonpath.Run,
}

eval_case_init :: proc(c: ^Eval_Case, h: ^query.Heap, root: query.Value, qsrc: string, opts := jsonpath.Eval_Options{}) {
	prog, err := jsonpath.compile(qsrc)
	if err.kind != .None {
		probe_fail("jsonpath probe: compile %q failed: %s", qsrc, err.message)
	}
	c.h, c.root, c.prog = h, root, prog
	jsonpath.run_init(&c.run, prog, h, opts)
}

eval_case_destroy :: proc(c: ^Eval_Case) {
	jsonpath.run_destroy(&c.run)
	jsonpath.destroy_program(c.prog)
}

bench_eval :: proc(c: ^Eval_Case) -> u64 {
	s := Sink{h = c.h, hash = 14695981039346656037}
	end := jsonpath.run_value(&c.run, c.root, sink_cb, &s)
	if end != .Done {
		probe_fail("jsonpath probe: eval ended with %v", end)
	}
	return s.count * 31 + s.hash
}

parity_eval :: proc(c: ^Eval_Case) -> string {
	s := Sink{h = c.h, hash = 14695981039346656037}
	end := jsonpath.run_value(&c.run, c.root, sink_cb, &s)
	return fmt.tprintf("end=%v count=%d hash=%016x", end, s.count, s.hash)
}

Chain_Case :: struct {
	h:           ^query.Heap,
	logs_root:   query.Value,
	nested_root: query.Value,
	wide_root:   query.Value,
	progs:       [4]^jsonpath.Program,
	runs:        [4]jsonpath.Run,
}

bench_chain :: proc(c: ^Chain_Case) -> u64 {
	roots := [4]query.Value{c.logs_root, c.nested_root, c.nested_root, c.wide_root}
	s := Sink{h = c.h, hash = 14695981039346656037}
	for _ in 0 ..< 256 {
		for i in 0 ..< 4 {
			end := jsonpath.run_value(&c.runs[i], roots[i], sink_cb, &s)
			if end != .Done {
				probe_fail("jsonpath probe: child_chain[%d] ended with %v", i, end)
			}
		}
	}
	return s.count * 31 + s.hash
}

parity_chain :: proc(c: ^Chain_Case) -> string {
	roots := [4]query.Value{c.logs_root, c.nested_root, c.nested_root, c.wide_root}
	s := Sink{h = c.h, hash = 14695981039346656037}
	for i in 0 ..< 4 {
		end := jsonpath.run_value(&c.runs[i], roots[i], sink_cb, &s)
		if end != .Done {
			probe_fail("jsonpath probe: parity child_chain[%d] ended with %v", i, end)
		}
	}
	return fmt.tprintf("count=%d hash=%016x", s.count, s.hash)
}

@(private = "file")
load_doc :: proc(h: ^query.Heap, fixtures, rel: string) -> (src: []u8, val: query.Value) {
	src = read_fixture(fixtures, rel)
	doc, err := json.build(src, .Json)
	if err != nil {
		probe_fail("jsonpath probe: build %s failed: %v", rel, err)
	}
	st: query.Status
	val, st = query.document_value(h, doc, true)
	if st != .Ok {
		probe_fail("jsonpath probe: document_value %s failed: %v", rel, st)
	}
	return src, val
}

main :: proc() {
	fixtures := os.args[1] if len(os.args) > 1 else "bench/fixtures"

	if bench.selected("compile_filter") {
		qs := [?]string{`$.logs[?@.status >= 500 && (@.service == "payments" || search(@.msg, "refused|timeout"))].id`}
		c := Compile_Case{queries = qs[:]}
		bench.run_with("compile_filter", len(qs[0]), &c, bench_compile, parity_compile)
	}

	if bench.selected("plan_compile") {
		qs := [?]string{
			`$.a.b[0].c`,
			`$.logs[*].id`,
			`$.logs[?@.status >= 500].id`,
			`$.logs[?@.status <= $.limit].service`,
			`$.user['id', 'name', 'role']`,
			`$.meta..deep`,
		}
		bytes := 0
		for q in qs {
			bytes += len(q)
		}
		c := Compile_Case{queries = qs[:]}
		bench.run_with("plan_compile", bytes, &c, bench_compile, parity_compile)
	}

	if bench.selected("child_chain") {
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)

		logs_src, logs_root := load_doc(&h, fixtures, "logs.json")
		nested_src, nested_root := load_doc(&h, fixtures, "nested.json")
		wide_src, wide_root := load_doc(&h, fixtures, "wide.json")
		defer {
			query.release(&h, wide_root)
			query.release(&h, nested_root)
			query.release(&h, logs_root)
			delete(wide_src)
			delete(nested_src)
			delete(logs_src)
		}

		qsrcs := [4]string{
			`$.logs[12345].service`,
			`$[12345].nested.b.c`,
			`$[50000].nested.a[2]`,
			`$.field170000`,
		}
		cc := Chain_Case{h = &h, logs_root = logs_root, nested_root = nested_root, wide_root = wide_root}
		for q, i in qsrcs {
			p, err := jsonpath.compile(q)
			if err.kind != .None {
				probe_fail("jsonpath probe: compile %q failed: %s", q, err.message)
			}
			cc.progs[i] = p
			jsonpath.run_init(&cc.runs[i], p, &h)
		}
		defer for i in 0 ..< 4 {
			jsonpath.run_destroy(&cc.runs[i])
			jsonpath.destroy_program(cc.progs[i])
		}
		bench.run_with("child_chain", 256 * 4, &cc, bench_chain, parity_chain)
	}

	if bench.selected("wildcard_field_paths", "filter_eq_str", "filter_cmp_num", "filter_regex_lit") {
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)

		src, root := load_doc(&h, fixtures, "logs.json")
		defer {
			query.release(&h, root)
			delete(src)
		}

		run_one :: proc(name: string, bytes: int, h: ^query.Heap, root: query.Value, qsrc: string, opts := jsonpath.Eval_Options{}) {
			if !bench.selected(name) {
				return
			}
			c: Eval_Case
			eval_case_init(&c, h, root, qsrc, opts)
			defer eval_case_destroy(&c)
			bench.run_with(name, bytes, &c, bench_eval, parity_eval)
		}

		run_one("wildcard_field_paths", len(src), &h, root, `$.logs[*].service`, {want_paths = true})
		run_one("filter_eq_str", len(src), &h, root, `$.logs[?@.service == "payments"].id`)
		run_one("filter_cmp_num", len(src), &h, root, `$.logs[?@.status >= 400].duration_ms`)
		run_one("filter_regex_lit", len(src), &h, root, `$.logs[?search(@.msg, "refused|timeout")].id`)
	}

	if bench.selected("wildcard_field", "slice_stride", "descendant_name", "func_length_count") {
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)

		src, root := load_doc(&h, fixtures, "nested.json")
		defer {
			query.release(&h, root)
			delete(src)
		}

		run_one :: proc(name: string, bytes: int, h: ^query.Heap, root: query.Value, qsrc: string, opts := jsonpath.Eval_Options{}) {
			if !bench.selected(name) {
				return
			}
			c: Eval_Case
			eval_case_init(&c, h, root, qsrc, opts)
			defer eval_case_destroy(&c)
			bench.run_with(name, bytes, &c, bench_eval, parity_eval)
		}

		run_one("wildcard_field", len(src), &h, root, `$[*].nested.b.c`)
		run_one("slice_stride", len(src), &h, root, `$[0:80000:7].id`)
		run_one("descendant_name", len(src), &h, root, `$..c`)
		run_one("func_length_count", len(src), &h, root, `$[?length(@.name) > 20 && count(@.tags[*]) == 6].id`)
	}
}
