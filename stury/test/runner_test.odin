package stury_tests

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "stury:dsv"
import "stury:engine"
import "stury:host"
import "stury:json"
import "stury:lib/core/tape"
import "stury:stury"
import "stury:testkit"

@(private = "file")
Spy_Runner :: struct {
	inner:  ^tape.Runner,
	starts: int,
}

@(private = "file")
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

@(private = "file")
Collect_Lines :: struct {
	lines: [dynamic]string,
}

@(private = "file")
collect_lines_destroy :: proc(c: ^Collect_Lines) {
	for l in c.lines {
		delete(l)
	}
	delete(c.lines)
}

@(private = "file")
collect_jq_emit :: proc(ctx: rawptr, b: []u8) -> bool {
	c := (^Collect_Lines)(ctx)
	append(&c.lines, strings.clone(string(b)))
	return true
}

@(private = "file")
collect_jp_emit :: proc(ctx: rawptr, b: []u8, _: string) -> bool {
	c := (^Collect_Lines)(ctx)
	append(&c.lines, strings.clone(string(b)))
	return true
}

@(test)
library_query_uses_caller_read_runner :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)

	// Build NDJSON large enough to cross `RECORDS_PARALLEL_FROM` (256 KiB).
	nd_sb := strings.builder_make()
	defer strings.builder_destroy(&nd_sb)
	for i in 0 ..< 4500 {
		fmt.sbprintf(&nd_sb, "{{\"id\":%d,\"name\":\"user_%05d\",\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}}\n", i, i)
	}
	big_ndjson := transmute([]u8)strings.to_string(nd_sb)
	testing.expect(t, len(big_ndjson) >= int(engine.RECORDS_PARALLEL_FROM))

	// Build CSV large enough to cross `RECORDS_PARALLEL_FROM`.
	csv_sb := strings.builder_make()
	defer strings.builder_destroy(&csv_sb)
	strings.write_string(&csv_sb, "id,name,pad\n")
	for i in 0 ..< 5500 {
		fmt.sbprintf(&csv_sb, "%d,user_%05d,xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i, i)
	}
	big_csv := transmute([]u8)strings.to_string(csv_sb)
	testing.expect(t, len(big_csv) >= int(engine.RECORDS_PARALLEL_FROM))

	// 1. `stury.jq_run`: `.Records_Parallel` (NDJSON expression) dispatches to `read.runner` and matches serial.
	{
		prog, errs := stury.jq_compile(`.id * 3 + 1`)
		testing.expect_value(t, len(errs), 0)
		defer stury.destroy(prog)

		ser_out, par_out: Collect_Lines
		defer collect_lines_destroy(&ser_out)
		defer collect_lines_destroy(&par_out)

		r_ser := stury.jq_run(prog, big_ndjson, json.Spec.Json, collect_jq_emit, &ser_out, {framing = .Lines})
		defer stury.destroy(&r_ser)
		testing.expect_value(t, r_ser.err, stury.Query_Error.None)

		spy: Spy_Runner
		runner := spy_runner_init(&spy, &pool.runner)
		r_par := stury.jq_run(prog, big_ndjson, json.Spec.Json, collect_jq_emit, &par_out, {
			read    = {runner = &runner},
			framing = .Lines,
		})
		defer stury.destroy(&r_par)
		testing.expect_value(t, r_par.err, stury.Query_Error.None)
		testing.expect(t, spy.starts > 0, "jq_run (.Records_Parallel) did not invoke caller read.runner")
		testing.expect_value(t, len(par_out.lines), len(ser_out.lines))
		for i in 0 ..< len(ser_out.lines) {
			testing.expect_value(t, par_out.lines[i], ser_out.lines[i])
		}
	}

	// 2. `stury.jq_run`: `.Projection_Direct` (NDJSON & CSV) dispatches to `read.runner` and matches serial.
	{
		prog, errs := stury.jq_compile(`.id`)
		testing.expect_value(t, len(errs), 0)
		defer stury.destroy(prog)

		// NDJSON direct projection.
		ser_out, par_out: Collect_Lines
		defer collect_lines_destroy(&ser_out)
		defer collect_lines_destroy(&par_out)

		r_ser := stury.jq_run(prog, big_ndjson, json.Spec.Json, collect_jq_emit, &ser_out, {framing = .Lines})
		defer stury.destroy(&r_ser)
		testing.expect_value(t, r_ser.err, stury.Query_Error.None)

		spy: Spy_Runner
		runner := spy_runner_init(&spy, &pool.runner)
		r_par := stury.jq_run(prog, big_ndjson, json.Spec.Json, collect_jq_emit, &par_out, {
			read    = {runner = &runner},
			framing = .Lines,
		})
		defer stury.destroy(&r_par)
		testing.expect_value(t, r_par.err, stury.Query_Error.None)
		testing.expect(t, spy.starts > 0, "jq_run (.Projection_Direct NDJSON) did not invoke caller read.runner")
		testing.expect_value(t, len(par_out.lines), len(ser_out.lines))
		for i in 0 ..< len(ser_out.lines) {
			testing.expect_value(t, par_out.lines[i], ser_out.lines[i])
		}

		// CSV direct projection.
		ser_csv, par_csv: Collect_Lines
		defer collect_lines_destroy(&ser_csv)
		defer collect_lines_destroy(&par_csv)

		rc_ser := stury.jq_run(prog, big_csv, dsv.Spec.Csv, collect_jq_emit, &ser_csv, {framing = .Lines})
		defer stury.destroy(&rc_ser)
		testing.expect_value(t, rc_ser.err, stury.Query_Error.None)

		spy_csv: Spy_Runner
		runner_csv := spy_runner_init(&spy_csv, &pool.runner)
		rc_par := stury.jq_run(prog, big_csv, dsv.Spec.Csv, collect_jq_emit, &par_csv, {
			read    = {runner = &runner_csv},
			framing = .Lines,
		})
		defer stury.destroy(&rc_par)
		testing.expect_value(t, rc_par.err, stury.Query_Error.None)
		testing.expect(t, spy_csv.starts > 0, "jq_run (.Projection_Direct CSV) did not invoke caller read.runner")
		testing.expect_value(t, len(par_csv.lines), len(ser_csv.lines))
		for i in 0 ..< len(ser_csv.lines) {
			testing.expect_value(t, par_csv.lines[i], ser_csv.lines[i])
		}
	}

	// 3. `stury.jsonpath_eval`: dispatches to `read.runner` and matches serial.
	{
		prog, jerr := stury.jsonpath_compile(`$[?@.id > 4400].name`)
		testing.expect(t, jerr.kind == .None)
		testing.expect(t, prog != nil)
		defer stury.destroy(prog)

		ser_out, par_out: Collect_Lines
		defer collect_lines_destroy(&ser_out)
		defer collect_lines_destroy(&par_out)

		r_ser := stury.jsonpath_eval(prog, big_ndjson, json.Spec.Json, collect_jp_emit, &ser_out, {framing = .Lines})
		testing.expect_value(t, r_ser.err, stury.Query_Error.None)

		spy: Spy_Runner
		runner := spy_runner_init(&spy, &pool.runner)
		r_par := stury.jsonpath_eval(prog, big_ndjson, json.Spec.Json, collect_jp_emit, &par_out, {
			read    = {runner = &runner},
			framing = .Lines,
		})
		testing.expect_value(t, r_par.err, stury.Query_Error.None)
		testing.expect(t, spy.starts > 0, "jsonpath_eval did not invoke caller read.runner")
		testing.expect_value(t, len(par_out.lines), len(ser_out.lines))
		for i in 0 ..< len(ser_out.lines) {
			testing.expect_value(t, par_out.lines[i], ser_out.lines[i])
		}
	}

	// 4. `stury.sql_eval`: stateless filter over framed NDJSON dispatches to `read.runner` and matches serial.
	{
		prog, serr := stury.sql_compile(`SELECT id, name FROM input WHERE id > 4400`)
		defer stury.sql_destroy_compile_error(&serr)
		testing.expect(t, prog != nil)
		defer stury.sql_destroy(prog)

		ser_out, par_out: Collect_Lines
		defer collect_lines_destroy(&ser_out)
		defer collect_lines_destroy(&par_out)

		r_ser := stury.sql_eval(prog, big_ndjson, json.Spec.Json, collect_jq_emit, &ser_out, {framing = .Lines})
		defer stury.sql_eval_result_destroy(&r_ser)
		testing.expect_value(t, r_ser.err, stury.Query_Error.None)

		spy: Spy_Runner
		runner := spy_runner_init(&spy, &pool.runner)
		r_par := stury.sql_eval(prog, big_ndjson, json.Spec.Json, collect_jq_emit, &par_out, {
			read    = {runner = &runner},
			framing = .Lines,
		})
		defer stury.sql_eval_result_destroy(&r_par)
		testing.expect_value(t, r_par.err, stury.Query_Error.None)
		testing.expect(t, spy.starts > 0, "sql_eval did not invoke caller read.runner")
		testing.expect_value(t, len(par_out.lines), len(ser_out.lines))
		for i in 0 ..< len(ser_out.lines) {
			testing.expect_value(t, par_out.lines[i], ser_out.lines[i])
		}
	}

	// 5. `stury.jq_run`: runtime error on a middle record under parallel execution reports exact error cleanly.
	{
		err_sb := strings.builder_make()
		defer strings.builder_destroy(&err_sb)
		for i in 0 ..< 4500 {
			if i == 2200 {
				strings.write_string(&err_sb, "{\"id\":5,\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}\n")
			} else {
				fmt.sbprintf(&err_sb, "{{\"id\":{{\"x\":%d}},\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}}\n", i)
			}
		}
		err_ndjson := transmute([]u8)strings.to_string(err_sb)

		prog, errs := stury.jq_compile(`.id.x + 1`)
		testing.expect_value(t, len(errs), 0)
		defer stury.destroy(prog)

		ser_out, par_out: Collect_Lines
		defer collect_lines_destroy(&ser_out)
		defer collect_lines_destroy(&par_out)

		r_ser := stury.jq_run(prog, err_ndjson, json.Spec.Json, collect_jq_emit, &ser_out, {framing = .Lines})
		defer stury.destroy(&r_ser)
		testing.expect_value(t, r_ser.err, stury.Query_Error.Failed)

		spy: Spy_Runner
		runner := spy_runner_init(&spy, &pool.runner)
		r_par := stury.jq_run(prog, err_ndjson, json.Spec.Json, collect_jq_emit, &par_out, {
			read    = {runner = &runner},
			framing = .Lines,
		})
		defer stury.destroy(&r_par)
		testing.expect_value(t, r_par.err, r_ser.err)
		testing.expect(t, spy.starts > 0, "jq_run (error middle record) did not invoke caller read.runner")
		testing.expect_value(t, r_par.message, r_ser.message)
		testing.expect_value(t, len(par_out.lines), len(ser_out.lines))
	}

	// 6. Parallel worker errors on later chunks must not poison early-stop (`.Stopped`) or earlier `.Read_Error`.
	{
		Stop_After :: struct {
			limit: int,
			count: int,
		}
		stop_emit :: proc(ctx: rawptr, _: []u8) -> bool {
			s := (^Stop_After)(ctx)
			s.count += 1
			return s.count < s.limit
		}

		// 6a: Early-stop on chunk 0 while a later chunk hits a jq runtime error -> `.Stopped`, empty message, 0 leaks.
		sb_stop := strings.builder_make()
		defer strings.builder_destroy(&sb_stop)
		for i in 0 ..< 4500 {
			if i == 4000 {
				strings.write_string(&sb_stop, "{\"id\":5,\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}\n")
			} else {
				fmt.sbprintf(&sb_stop, "{{\"id\":{{\"x\":%d}},\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}}\n", i)
			}
		}
		stop_ndjson := transmute([]u8)strings.to_string(sb_stop)

		prog, errs := stury.jq_compile(`.id.x + 1`)
		testing.expect_value(t, len(errs), 0)
		defer stury.destroy(prog)

		spy_stop: Spy_Runner
		runner_stop := spy_runner_init(&spy_stop, &pool.runner)
		sa := Stop_After{limit = 5}
		r_stop := stury.jq_run(prog, stop_ndjson, json.Spec.Json, stop_emit, &sa, {
			read    = {runner = &runner_stop},
			framing = .Lines,
		})
		defer stury.destroy(&r_stop)
		testing.expect(t, spy_stop.starts > 0, "jq_run early-stop did not invoke caller read.runner")
		testing.expect_value(t, r_stop.err, stury.Query_Error.Stopped)
		testing.expect_value(t, r_stop.message, "")
		testing.expect_value(t, r_stop.message_owned, false)
		testing.expect_value(t, r_stop.cancelled, false)

		// 6b: Syntax `.Read_Error` on an earlier chunk while a later chunk hits a jq runtime error -> `.Read_Error`, empty message, 0 leaks.
		sb_read := strings.builder_make()
		defer strings.builder_destroy(&sb_read)
		for i in 0 ..< 4500 {
			if i == 10 {
				strings.write_string(&sb_read, "{BAD JSON LINE\n")
			} else if i == 4000 {
				strings.write_string(&sb_read, "{\"id\":5,\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}\n")
			} else {
				fmt.sbprintf(&sb_read, "{{\"id\":{{\"x\":%d}},\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}}\n", i)
			}
		}
		read_ndjson := transmute([]u8)strings.to_string(sb_read)

		out_read: Collect_Lines
		defer collect_lines_destroy(&out_read)
		spy_read: Spy_Runner
		runner_read := spy_runner_init(&spy_read, &pool.runner)
		r_read := stury.jq_run(prog, read_ndjson, json.Spec.Json, collect_jq_emit, &out_read, {
			read    = {runner = &runner_read},
			framing = .Lines,
		})
		defer stury.destroy(&r_read)
		testing.expect(t, spy_read.starts > 0, "jq_run earlier Read_Error did not invoke caller read.runner")
		testing.expect_value(t, r_read.err, stury.Query_Error.Read_Error)
		testing.expect(t, r_read.read_err != nil)
		testing.expect_value(t, r_read.message, "")
		testing.expect_value(t, r_read.message_owned, false)
		testing.expect_value(t, r_read.cancelled, false)

		// 6c: Same early-stop and earlier `.Read_Error` invariants on `stury.sql_eval`.
		sql_prog, serr := stury.sql_compile(`SELECT id.x + 1 AS v FROM input`)
		defer stury.sql_destroy_compile_error(&serr)
		testing.expect(t, sql_prog != nil)
		defer stury.sql_destroy(sql_prog)

		sa_sql := Stop_After{limit = 5}
		spy_sql_stop: Spy_Runner
		runner_sql_stop := spy_runner_init(&spy_sql_stop, &pool.runner)
		rs_stop := stury.sql_eval(sql_prog, stop_ndjson, json.Spec.Json, stop_emit, &sa_sql, {
			read    = {runner = &runner_sql_stop},
			framing = .Lines,
		})
		defer stury.sql_eval_result_destroy(&rs_stop)
		testing.expect(t, spy_sql_stop.starts > 0, "sql_eval early-stop did not invoke caller read.runner")
		testing.expect_value(t, rs_stop.err, stury.Query_Error.Stopped)
		testing.expect_value(t, rs_stop.message, "")
		testing.expect_value(t, rs_stop.message_owned, false)

		out_sql_read: Collect_Lines
		defer collect_lines_destroy(&out_sql_read)
		spy_sql_read: Spy_Runner
		runner_sql_read := spy_runner_init(&spy_sql_read, &pool.runner)
		rs_read := stury.sql_eval(sql_prog, read_ndjson, json.Spec.Json, collect_jq_emit, &out_sql_read, {
			read    = {runner = &runner_sql_read},
			framing = .Lines,
		})
		defer stury.sql_eval_result_destroy(&rs_read)
		testing.expect(t, spy_sql_read.starts > 0, "sql_eval earlier Read_Error did not invoke caller read.runner")
		testing.expect_value(t, rs_read.err, stury.Query_Error.Read_Error)
		testing.expect_value(t, rs_read.message, "")
		testing.expect_value(t, rs_read.message_owned, false)

		// 6d: `stury.sql_eval` `.Pipeline` early-stop in emit callback returns `.Stopped` (never `.None`).
		pipe_prog, perr := stury.sql_compile(`SELECT id FROM input ORDER BY id`)
		defer stury.sql_destroy_compile_error(&perr)
		testing.expect(t, pipe_prog != nil)
		defer stury.sql_destroy(pipe_prog)

		sa_pipe := Stop_After{limit = 1}
		rs_pipe := stury.sql_eval(pipe_prog, transmute([]u8)string("{\"id\":3}\n{\"id\":1}\n{\"id\":2}\n"), json.Spec.Json, stop_emit, &sa_pipe, {framing = .Lines})
		defer stury.sql_eval_result_destroy(&rs_pipe)
		testing.expect_value(t, rs_pipe.err, stury.Query_Error.Stopped)

		// 6e: `stury.jq_run` `.Conditional_Whole` predicate honors external `cancel`.
		cond_prog, cerrs := stury.jq_compile(`select((.id | tostring | length) > 0)`)
		testing.expect_value(t, len(cerrs), 0)
		defer stury.destroy(cond_prog)
		cancel_flag: u32 = 0
		Cancel_Ctx :: struct {
			flag: ^u32,
			seen: int,
		}
		cctx := Cancel_Ctx{flag = &cancel_flag}
		rc := stury.jq_run(cond_prog, big_ndjson, json.Spec.Json, proc(ctx: rawptr, _: []u8) -> bool {
			cc := (^Cancel_Ctx)(ctx)
			cc.seen += 1
			if cc.seen >= 1 {
				sync.atomic_store(cc.flag, 1)
			}
			return true
		}, &cctx, {framing = .Lines, cancel = &cancel_flag})
		defer stury.destroy(&rc)
		testing.expect_value(t, rc.err, stury.Query_Error.Stopped)
		testing.expect(t, rc.cancelled)
	}
}
