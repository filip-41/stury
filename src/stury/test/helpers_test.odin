package stury_tests

import "core:strings"
import "core:testing"
import "stury:host"
import "stury:lib/core/tape"
import "stury:stury"

@(private = "package")
Test_Collect :: struct {
	items: [dynamic]string,
	paths: [dynamic]string,
	limit: int,
}

@(private = "package")
test_emit :: proc(ctx: rawptr, b: []u8) -> bool {
	c := (^Test_Collect)(ctx)
	append(&c.items, strings.clone(string(b)))
	return c.limit <= 0 || len(c.items) < c.limit
}

@(private = "package")
test_jp_emit :: proc(ctx: rawptr, b: []u8, norm_path: string) -> bool {
	c := (^Test_Collect)(ctx)
	append(&c.items, strings.clone(string(b)))
	if len(norm_path) > 0 {
		append(&c.paths, strings.clone(norm_path))
	}
	return c.limit <= 0 || len(c.items) < c.limit
}

@(private = "package")
test_collect_destroy :: proc(c: ^Test_Collect) {
	for s in c.items {
		delete(s)
	}
	delete(c.items)
	for p in c.paths {
		delete(p)
	}
	delete(c.paths)
}

@(private = "package")
test_noop_emit :: proc(_: rawptr, _: []u8) -> bool {
	return true
}

@(private = "package")
test_stop_emit :: proc(_: rawptr, _: []u8) -> bool {
	return false
}

@(private = "package")
Stop_After :: struct {
	limit: int,
	count: int,
}

@(private = "package")
stop_after_emit :: proc(ctx: rawptr, _: []u8) -> bool {
	s := (^Stop_After)(ctx)
	s.count += 1
	return s.count < s.limit
}

@(private = "package")
Spy_Runner :: struct {
	inner:  ^tape.Runner,
	starts: int,
}

@(private = "package")
spy_runner_init :: proc(spy: ^Spy_Runner, inner: ^tape.Runner) -> tape.Runner {
	spy.inner = inner
	spy.starts = 0
	return {
		data    = spy,
		threads = inner.threads,
		start   = proc(data: rawptr, n: int, task: proc(arg: rawptr), arg: rawptr) {
			s := (^Spy_Runner)(data)
			s.starts += 1
			s.inner.start(s.inner.data, n, task, arg)
		},
		finish  = proc(data: rawptr) {
			s := (^Spy_Runner)(data)
			s.inner.finish(s.inner.data)
		},
	}
}

@(private = "package")
assert_items_equal :: proc(t: ^testing.T, got, want: []string, loc := #caller_location) {
	testing.expect_value(t, len(got), len(want), loc = loc)
	for i in 0 ..< min(len(got), len(want)) {
		testing.expect_value(t, got[i], want[i], loc = loc)
	}
}

@(private = "package")
check_framed_parallel_parity :: proc(
	t: ^testing.T,
	pool: ^host.Pool,
	kind: enum { Jq, Jsonpath, Sql },
	query_src: string,
	data: []u8,
	spec: stury.Spec,
	label: string,
	loc := #caller_location,
) {
	ser_out, par_out: Test_Collect
	defer test_collect_destroy(&ser_out)
	defer test_collect_destroy(&par_out)
	spy: Spy_Runner
	runner := spy_runner_init(&spy, &pool.runner)

	switch kind {
	case .Jq:
		prog, errs := stury.jq_compile(query_src)
		testing.expect_value(t, len(errs), 0, loc = loc)
		defer stury.destroy(prog)
		rs := stury.jq_run(prog, data, spec, test_emit, &ser_out, {framing = .Lines})
		defer stury.destroy(&rs)
		testing.expect_value(t, rs.err, stury.Query_Error.None, loc = loc)
		rp := stury.jq_run(prog, data, spec, test_emit, &par_out, {read = {runner = &runner}, framing = .Lines})
		defer stury.destroy(&rp)
		testing.expect_value(t, rp.err, stury.Query_Error.None, loc = loc)
	case .Jsonpath:
		prog, jerr := stury.jsonpath_compile(query_src)
		testing.expect(t, jerr.kind == .None && prog != nil, loc = loc)
		defer stury.destroy(prog)
		rs := stury.jsonpath_eval(prog, data, spec, test_jp_emit, &ser_out, {framing = .Lines})
		testing.expect_value(t, rs.err, stury.Query_Error.None, loc = loc)
		rp := stury.jsonpath_eval(prog, data, spec, test_jp_emit, &par_out, {read = {runner = &runner}, framing = .Lines})
		testing.expect_value(t, rp.err, stury.Query_Error.None, loc = loc)
	case .Sql:
		prog, serr := stury.sql_compile(query_src)
		defer stury.sql_destroy_compile_error(&serr)
		testing.expect(t, prog != nil, loc = loc)
		defer stury.sql_destroy(prog)
		rs := stury.sql_eval(prog, data, spec, test_emit, &ser_out, {framing = .Lines})
		defer stury.sql_eval_result_destroy(&rs)
		testing.expect_value(t, rs.err, stury.Query_Error.None, loc = loc)
		rp := stury.sql_eval(prog, data, spec, test_emit, &par_out, {read = {runner = &runner}, framing = .Lines})
		defer stury.sql_eval_result_destroy(&rp)
		testing.expect_value(t, rp.err, stury.Query_Error.None, loc = loc)
	}
	testing.expectf(t, spy.starts > 0, "%s did not invoke caller read.runner", label, loc = loc)
	assert_items_equal(t, par_out.items[:], ser_out.items[:], loc = loc)
}
