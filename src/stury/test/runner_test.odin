package stury_tests

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "stury:formats/dsv"
import "stury:engine"
import "stury:host"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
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

@(test)
sql_parallel_algebraic_group_by_and_wave_limit_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)

	// Build a >256 KiB NDJSON dataset and >256 KiB CSV dataset with varied services, statuses, bytes, and NULLs.
	services := [7]string{"auth", "api", "web", "db", "cache", "billing", "rare"}
	nd_sb := strings.builder_make()
	defer strings.builder_destroy(&nd_sb)
	csv_sb := strings.builder_make()
	defer strings.builder_destroy(&csv_sb)
	strings.write_string(&csv_sb, "id,service,status,bytes,pad\n")

	for i in 0 ..< 4800 {
		svc := services[i % 6] if (i % 900 != 0) else "rare"
		status := 500 if (i % 5 == 0) else (404 if (i % 7 == 0) else 200)
		bval := ((i * 37) % 997) + 1
		if i % 41 == 0 {
			fmt.sbprintf(&nd_sb, "{{\"id\":%d,\"service\":\"%s\",\"status\":%d,\"bytes\":null,\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}}\n", i, svc, status)
			fmt.sbprintf(&csv_sb, "%d,%s,%d,,xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i, svc, status)
		} else {
			fmt.sbprintf(&nd_sb, "{{\"id\":%d,\"service\":\"%s\",\"status\":%d,\"bytes\":%d,\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}}\n", i, svc, status, bval)
			fmt.sbprintf(&csv_sb, "%d,%s,%d,%d,xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i, svc, status, bval)
		}
	}
	big_ndjson := transmute([]u8)strings.to_string(nd_sb)
	big_csv := transmute([]u8)strings.to_string(csv_sb)
	testing.expect(t, len(big_ndjson) >= int(engine.RECORDS_PARALLEL_FROM))
	testing.expect(t, len(big_csv) >= int(engine.RECORDS_PARALLEL_FROM))

	check_sql_parity :: proc(
		t: ^testing.T,
		pool: ^host.Pool,
		query_text: string,
		data: []u8,
		spec: engine.Spec,
		read_opts: tape.Options,
		expect_parallel: bool,
		label: string,
	) {
		prog, serr := stury.sql_compile(query_text)
		defer stury.sql_destroy_compile_error(&serr)
		testing.expectf(t, prog != nil && serr.kind == .None, "%s: compile failed: %s", label, serr.message)
		defer stury.sql_destroy(prog)

		ser_out, par_out: Collect_Lines
		defer collect_lines_destroy(&ser_out)
		defer collect_lines_destroy(&par_out)

		r_ser := stury.sql_eval(prog, data, spec, collect_jq_emit, &ser_out, {read = read_opts, framing = .Lines})
		defer stury.sql_eval_result_destroy(&r_ser)
		testing.expectf(t, r_ser.err == .None, "%s: serial err=%v msg=%s", label, r_ser.err, r_ser.message)

		spy: Spy_Runner
		runner := spy_runner_init(&spy, &pool.runner)
		par_read := read_opts
		par_read.runner = &runner
		r_par := stury.sql_eval(prog, data, spec, collect_jq_emit, &par_out, {read = par_read, framing = .Lines})
		defer stury.sql_eval_result_destroy(&r_par)
		testing.expectf(t, r_par.err == .None, "%s: parallel err=%v msg=%s", label, r_par.err, r_par.message)

		if expect_parallel {
			testing.expectf(t, spy.starts > 0, "%s: expected parallel runner starts > 0, got 0", label)
		} else {
			testing.expectf(t, spy.starts == 0, "%s: expected serial fallback starts == 0, got %d", label, spy.starts)
		}
		testing.expectf(t, r_par.emitted == r_ser.emitted, "%s: emitted par=%d ser=%d", label, r_par.emitted, r_ser.emitted)
		testing.expectf(t, len(par_out.lines) == len(ser_out.lines), "%s: rows par=%d ser=%d", label, len(par_out.lines), len(ser_out.lines))
		for i in 0 ..< min(len(ser_out.lines), len(par_out.lines)) {
			testing.expectf(t, par_out.lines[i] == ser_out.lines[i], "%s: row %d par=%s ser=%s", label, i, par_out.lines[i], ser_out.lines[i])
		}
	}

	csv_read := tape.Options{format = tape.Dsv_Options{infer = true}}

	// 1. Algebraic GROUP BY with COUNT/SUM/AVG/MIN/MAX + WHERE + HAVING + ORDER BY (NDJSON + CSV) and without ORDER BY (deterministic key insertion order!).
	q_group_ord := `SELECT service, COUNT(*) AS cnt, SUM(bytes) AS total, AVG(bytes) AS avg_b, MIN(bytes) AS lo, MAX(bytes) AS hi FROM input WHERE status >= 400 GROUP BY service HAVING COUNT(*) > 5 ORDER BY service`
	check_sql_parity(t, &pool, q_group_ord, big_ndjson, json.Spec.Json, {}, true, "group-by-ndjson-ordered")
	check_sql_parity(t, &pool, q_group_ord, big_csv, dsv.Spec.Csv, csv_read, true, "group-by-csv-ordered")

	q_group_unord := `SELECT service, COUNT(*) AS cnt, SUM(bytes) AS total, MIN(bytes) AS lo, MAX(bytes) AS hi FROM input WHERE status >= 400 GROUP BY service`
	check_sql_parity(t, &pool, q_group_unord, big_ndjson, json.Spec.Json, {}, true, "group-by-ndjson-insertion-order")

	// 2. Ungrouped aggregates (non-empty + empty match set returning 1 row with count=0, sum=null, min=null, max=null!).
	q_ungrouped := `SELECT COUNT(*) AS cnt, SUM(bytes) AS total, MIN(bytes) AS lo, MAX(bytes) AS hi FROM input`
	check_sql_parity(t, &pool, q_ungrouped, big_ndjson, json.Spec.Json, {}, true, "ungrouped-ndjson")
	check_sql_parity(t, &pool, q_ungrouped, big_csv, dsv.Spec.Csv, csv_read, true, "ungrouped-csv")

	q_empty_ungrouped := `SELECT COUNT(*) AS cnt, SUM(bytes) AS total, MIN(bytes) AS lo, MAX(bytes) AS hi FROM input WHERE status >= 9999`
	check_sql_parity(t, &pool, q_empty_ungrouped, big_ndjson, json.Spec.Json, {}, true, "ungrouped-empty-match")
	{
		prog, _ := stury.sql_compile(q_empty_ungrouped)
		defer stury.sql_destroy(prog)
		out: Collect_Lines
		defer collect_lines_destroy(&out)
		spy: Spy_Runner
		runner := spy_runner_init(&spy, &pool.runner)
		r := stury.sql_eval(prog, big_ndjson, json.Spec.Json, collect_jq_emit, &out, {read = {runner = &runner}, framing = .Lines})
		defer stury.sql_eval_result_destroy(&r)
		testing.expect_value(t, r.err, stury.Query_Error.None)
		testing.expect(t, spy.starts > 0)
		testing.expect_value(t, len(out.lines), 1)
		if len(out.lines) == 1 {
			testing.expect_value(t, out.lines[0], `{"cnt":0,"total":null,"lo":null,"hi":null}`)
		}
	}

	// Empty match set with GROUP BY returns 0 rows.
	q_empty_grouped := `SELECT service, COUNT(*) AS cnt FROM input WHERE status >= 9999 GROUP BY service`
	check_sql_parity(t, &pool, q_empty_grouped, big_ndjson, json.Spec.Json, {}, true, "grouped-empty-match")

	// 3. Wave-parallel WHERE ... LIMIT K OFFSET M (NDJSON + CSV, multi-wave early stop, plus caller early-stop returning .Stopped).
	q_limit := `SELECT service, bytes FROM input WHERE status >= 400 LIMIT 25 OFFSET 10`
	check_sql_parity(t, &pool, q_limit, big_ndjson, json.Spec.Json, {}, true, "wave-limit-ndjson")
	check_sql_parity(t, &pool, q_limit, big_csv, dsv.Spec.Csv, csv_read, true, "wave-limit-csv")
	check_sql_parity(t, &pool, `SELECT service, bytes FROM input WHERE status >= 400 LIMIT 25 OFFSET 50000`, big_ndjson, json.Spec.Json, {}, true, "wave-limit-offset-past-end")
	{
		// >4 MiB NDJSON spans 2 coarse waves; Wave 0 satisfies LIMIT 25 OFFSET 10 and stops before Wave 1 (`spy.starts == 1`).
		multi_sb := strings.builder_make(0, 5 << 20)
		defer strings.builder_destroy(&multi_sb)
		for len(multi_sb.buf) < (5 << 20) {
			strings.write_bytes(&multi_sb, big_ndjson)
		}
		multi_wave := transmute([]u8)strings.to_string(multi_sb)

		prog, _ := stury.sql_compile(q_limit)
		defer stury.sql_destroy(prog)
		ser_mw, par_mw: Collect_Lines
		defer collect_lines_destroy(&ser_mw)
		defer collect_lines_destroy(&par_mw)
		r_s := stury.sql_eval(prog, multi_wave, json.Spec.Json, collect_jq_emit, &ser_mw, {framing = .Lines})
		defer stury.sql_eval_result_destroy(&r_s)
		testing.expect_value(t, r_s.err, stury.Query_Error.None)

		spy_mw: Spy_Runner
		runner_mw := spy_runner_init(&spy_mw, &pool.runner)
		r_p := stury.sql_eval(prog, multi_wave, json.Spec.Json, collect_jq_emit, &par_mw, {read = {runner = &runner_mw}, framing = .Lines})
		defer stury.sql_eval_result_destroy(&r_p)
		testing.expect_value(t, r_p.err, stury.Query_Error.None)
		testing.expect_value(t, spy_mw.starts, 1)
		testing.expect_value(t, len(par_mw.lines), 25)
		testing.expect_value(t, len(par_mw.lines), len(ser_mw.lines))
		for i in 0 ..< min(len(ser_mw.lines), len(par_mw.lines)) {
			testing.expect_value(t, par_mw.lines[i], ser_mw.lines[i])
		}
	}
	{
		prog, _ := stury.sql_compile(q_limit)
		defer stury.sql_destroy(prog)
		Stop_N :: struct { n: int, lim: int }
		stop_cb :: proc(ctx: rawptr, _: []u8) -> bool {
			s := (^Stop_N)(ctx)
			s.n += 1
			return s.n < s.lim
		}
		sn := Stop_N{lim = 5}
		spy: Spy_Runner
		runner := spy_runner_init(&spy, &pool.runner)
		r := stury.sql_eval(prog, big_ndjson, json.Spec.Json, stop_cb, &sn, {read = {runner = &runner}, framing = .Lines})
		defer stury.sql_eval_result_destroy(&r)
		testing.expect(t, spy.starts > 0)
		testing.expect_value(t, r.err, stury.Query_Error.Stopped)
		testing.expect_value(t, sn.n, 5)
	}

	// 4. Fallback to serial for COUNT(DISTINCT ...), ARRAY_AGG(...), and STRING_AGG(...).
	check_sql_parity(t, &pool, `SELECT service, COUNT(DISTINCT bytes) AS d FROM input WHERE status >= 400 GROUP BY service ORDER BY service`, big_ndjson, json.Spec.Json, {}, false, "serial-count-distinct")
	check_sql_parity(t, &pool, `SELECT service, ARRAY_AGG(id) AS ids FROM input WHERE status >= 500 AND id < 50 GROUP BY service ORDER BY service`, big_ndjson, json.Spec.Json, {}, false, "serial-array-agg")
	check_sql_parity(t, &pool, `SELECT service, STRING_AGG(id, ',') AS ids FROM input WHERE status >= 500 AND id < 50 GROUP BY service ORDER BY service`, big_ndjson, json.Spec.Json, {}, false, "serial-string-agg")

	// 5. Multi-file parallel algebraic GROUP BY via `session_execute_files` + `session_finish_sql_pipeline`.
	{
		prog, serr := stury.sql_compile(q_group_ord)
		defer stury.sql_destroy_compile_error(&serr)
		testing.expect(t, prog != nil)
		defer stury.sql_destroy(prog)

		// Split `big_ndjson` cleanly at newline boundaries into 3 files.
		n := len(big_ndjson)
		cut1 := n / 3
		for cut1 < n && big_ndjson[cut1] != '\n' { cut1 += 1 }
		if cut1 < n { cut1 += 1 }
		cut2 := (2 * n) / 3
		for cut2 < n && big_ndjson[cut2] != '\n' { cut2 += 1 }
		if cut2 < n { cut2 += 1 }

		files := [3]engine.File_Input{
			{path = "part0.ndjson", src = big_ndjson[:cut1], spec = json.Spec.Json, framing = .Lines},
			{path = "part1.ndjson", src = big_ndjson[cut1:cut2], spec = json.Spec.Json, framing = .Lines},
			{path = "part2.ndjson", src = big_ndjson[cut2:], spec = json.Spec.Json, framing = .Lines},
		}

		ser_out, par_out: Collect_Lines
		defer collect_lines_destroy(&ser_out)
		defer collect_lines_destroy(&par_out)
		r_ser := stury.sql_eval(prog, big_ndjson, json.Spec.Json, collect_jq_emit, &ser_out, {framing = .Lines})
		defer stury.sql_eval_result_destroy(&r_ser)
		testing.expect_value(t, r_ser.err, stury.Query_Error.None)

		s: stury.Query_Session
		stury.session_init_sql(&s, prog, {}, context.allocator)
		defer stury.session_destroy(&s)
		w, wok := stury.session_new_worker(&s, context.allocator, true)
		testing.expect(t, wok)
		defer stury.session_free_worker(w)
		w.sql_framed = true

		spy: Spy_Runner
		runner := spy_runner_init(&spy, &pool.runner)
		plan := stury.sql_plan_for_framing(prog, true)
		fres := stury.session_execute_files(&s, w, plan, files[:], {runner = &runner}, {
			runner = &runner,
			emit   = {fn = collect_jq_emit, data = &par_out},
		})
		testing.expect_value(t, fres.err, engine.Exec_Error.None)
		testing.expect(t, spy.starts > 0, "multi-file algebraic GROUP BY did not dispatch to runner")
		_, fee := stury.session_finish_sql_pipeline(w, {fn = collect_jq_emit, data = &par_out})
		testing.expect_value(t, fee, engine.Exec_Error.None)
		testing.expect_value(t, len(par_out.lines), len(ser_out.lines))
		for i in 0 ..< min(len(ser_out.lines), len(par_out.lines)) {
			testing.expect_value(t, par_out.lines[i], ser_out.lines[i])
		}
	}
}

@(test)
sql_parallel_wave_fallback_offset_and_taint :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)

	// 1. Multi-wave CSV (>16 MiB) parallel GROUP BY with quoted-newline wave-1 fallback:
	//    Wave 1 `dsv_next_wave` fallback must resume at `ws.win_lo` (zero double-counting of Wave 0).
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "service,status,bytes\n")
		svcs := [4]string{"auth", "api", "pay", "edge"}
		wave0_rows := 0
		for strings.builder_len(sb) < (16 << 20) + 4096 {
			s := svcs[wave0_rows % len(svcs)]
			status := 500 if (wave0_rows % 3 == 0) else 200
			bytes_val := 100 + (wave0_rows % 50)
			fmt.sbprintf(&sb, "%s,%d,%d\n", s, status, bytes_val)
			wave0_rows += 1
		}
		// Quoted newline in Wave 1 triggers `dsv_next_wave` fallback after Wave 0 groups were merged.
		strings.write_string(&sb, "\"quoted\nnewline\",500,777\n")
		strings.write_string(&sb, "auth,502,333\n")
		strings.write_string(&sb, "pay,200,111\n")
		big_csv := transmute([]u8)strings.to_string(sb)

		prog, cerr := stury.sql_compile(`SELECT service, COUNT(*) AS n, SUM(bytes) AS total FROM input WHERE status >= 400 GROUP BY service ORDER BY service`)
		testing.expect(t, cerr.kind == .None)
		defer stury.sql_destroy(prog)

		ser_out, par_out: Collect_Lines
		defer collect_lines_destroy(&ser_out)
		defer collect_lines_destroy(&par_out)

		r_ser := stury.sql_eval(prog, big_csv, dsv.Spec.Csv, collect_jq_emit, &ser_out, {framing = .Lines})
		defer stury.sql_eval_result_destroy(&r_ser)
		testing.expect_value(t, r_ser.err, stury.Query_Error.None)

		spy: Spy_Runner
		runner := spy_runner_init(&spy, &pool.runner)
		r_par := stury.sql_eval(prog, big_csv, dsv.Spec.Csv, collect_jq_emit, &par_out, {
			framing = .Lines,
			read    = {runner = &runner},
		})
		defer stury.sql_eval_result_destroy(&r_par)
		testing.expect_value(t, r_par.err, stury.Query_Error.None)
		testing.expect(t, spy.starts > 0, "multi-wave CSV GROUP BY did not run in parallel")
		testing.expect_value(t, len(par_out.lines), len(ser_out.lines))
		for i in 0 ..< min(len(ser_out.lines), len(par_out.lines)) {
			testing.expect_value(t, par_out.lines[i], ser_out.lines[i])
		}
	}

	// 2. Fallible type-checked function (`LOWER`) under `LIMIT 1 OFFSET 1`:
	//    Row 0 (`{"name":123}`) is skipped by OFFSET 1 so `LOWER(123)` must never error; serial parity required.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "{\"name\":123}\n")
		strings.write_string(&sb, "{\"name\":\"Alice\"}\n")
		for strings.builder_len(sb) < engine.RECORDS_PARALLEL_FROM + 8192 {
			strings.write_string(&sb, "{\"name\":\"Bob\",\"pad\":\"0123456789abcdef0123456789abcdef\"}\n")
		}
		ndjson := transmute([]u8)strings.to_string(sb)

		prog, cerr := stury.sql_compile(`SELECT LOWER(name) FROM input LIMIT 1 OFFSET 1`)
		testing.expect(t, cerr.kind == .None)
		defer stury.sql_destroy(prog)

		ser_out, par_out: Collect_Lines
		defer collect_lines_destroy(&ser_out)
		defer collect_lines_destroy(&par_out)

		r_ser := stury.sql_eval(prog, ndjson, json.Spec.Json, collect_jq_emit, &ser_out, {framing = .Lines})
		defer stury.sql_eval_result_destroy(&r_ser)
		testing.expect_value(t, r_ser.err, stury.Query_Error.None)

		spy: Spy_Runner
		runner := spy_runner_init(&spy, &pool.runner)
		r_par := stury.sql_eval(prog, ndjson, json.Spec.Json, collect_jq_emit, &par_out, {
			framing = .Lines,
			read    = {runner = &runner},
		})
		defer stury.sql_eval_result_destroy(&r_par)
		testing.expect_value(t, r_par.err, stury.Query_Error.None)
		testing.expect_value(t, spy.starts, 0)
		testing.expect_value(t, len(ser_out.lines), 1)
		testing.expect_value(t, len(par_out.lines), 1)
		if len(par_out.lines) == 1 && len(ser_out.lines) == 1 {
			testing.expect_value(t, par_out.lines[0], `{"col1":"alice"}`)
			testing.expect_value(t, par_out.lines[0], ser_out.lines[0])
		}
	}

	// 3a. Single-document `.Scan` `LIMIT 2 OFFSET 1` hitting partial-scan taint after an OFFSET-skipped item:
	//     `is_par_lim` must stay off on `.Scan` so native serial `stream_limit` + `sql_reset_on_taint` reruns whole cleanly.
	{
		doc := transmute([]u8)string(`[{"ok":true,"flag":false,"v":10},{"ok":true,"flag":true,"v":20},{"ok":true,"flag":false,"v":30},{"ok":true,"flag":false,"v":40}]`)
		prog, cerr := stury.sql_compile(`SELECT CASE WHEN flag THEN v ELSE 0 END AS val FROM input WHERE ok LIMIT 2 OFFSET 1`)
		testing.expect(t, cerr.kind == .None)
		defer stury.sql_destroy(prog)

		ser_out, par_out: Collect_Lines
		defer collect_lines_destroy(&ser_out)
		defer collect_lines_destroy(&par_out)
		r_ser := stury.sql_eval(prog, doc, json.Spec.Json, collect_jq_emit, &ser_out, {framing = .Single})
		defer stury.sql_eval_result_destroy(&r_ser)
		testing.expect_value(t, r_ser.err, stury.Query_Error.None)

		// Pruned `.Partial` plan omits `"v"` so element 0 is skipped by OFFSET 1 and element 1 triggers real `.Tainted`.
		p_ok := [2]tape.Step{tape.All{}, tape.Name("ok")}
		p_flag := [2]tape.Step{tape.All{}, tape.Name("flag")}
		paths := [2]query.Demand_Path{
			{steps = p_ok[:], grain = .Whole},
			{steps = p_flag[:], grain = .Whole},
		}
		pruned := query.Plan{main = query.finalize_source_demand(paths[:], false, context.allocator)}
		defer query.destroy_source_demand(&pruned.main)
		testing.expect_value(t, pruned.main.mode, query.Demand_Mode.Partial)

		s: stury.Query_Session
		stury.session_init_sql(&s, prog, {}, context.allocator)
		defer stury.session_destroy(&s)
		w, wok := stury.session_new_worker(&s, context.allocator, true)
		testing.expect(t, wok)
		defer stury.session_free_worker(w)
		w.sql_framed = false
		w.sql_reset_on_taint = true

		dec := engine.decide(&pruned, json.Spec.Json, .Single, {runner = &pool.runner, allow_rerun_whole = true})
		testing.expect(t, dec.kind == .Scan)
		// Force `dec.parallel = true` to verify `.Scan` gating directly.
		dec.parallel = true
		res := stury.session_execute_bytes(&s, w, &pruned, &dec, doc, {
			runner = &pool.runner,
			emit   = {fn = collect_jq_emit, data = &par_out},
		})
		testing.expect(t, res.err == .None || res.err == .Stopped)
		testing.expect(t, res.reran_whole)
		testing.expect_value(t, len(par_out.lines), len(ser_out.lines))
		for i in 0 ..< min(len(ser_out.lines), len(par_out.lines)) {
			testing.expect_value(t, par_out.lines[i], ser_out.lines[i])
		}
	}

	// 3b. Framed NDJSON `Records_Parallel` `LIMIT 2 OFFSET 1` with `.Partial` plan:
	//     Forces whole-record reads so OFFSET-skipped rows never block taint rerun, while staying parallel.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "{\"ok\":true,\"flag\":false,\"v\":10}\n")
		strings.write_string(&sb, "{\"ok\":true,\"flag\":true,\"v\":20}\n")
		strings.write_string(&sb, "{\"ok\":true,\"flag\":false,\"v\":30}\n")
		for strings.builder_len(sb) < engine.RECORDS_PARALLEL_FROM + 8192 {
			strings.write_string(&sb, "{\"ok\":false,\"flag\":false,\"v\":99,\"pad\":\"0123456789abcdef0123456789abcdef\"}\n")
		}
		ndjson := transmute([]u8)strings.to_string(sb)

		prog, cerr := stury.sql_compile(`SELECT CASE WHEN flag THEN v ELSE 0 END AS val FROM input WHERE ok LIMIT 2 OFFSET 1`)
		testing.expect(t, cerr.kind == .None)
		defer stury.sql_destroy(prog)

		ser_out, par_out: Collect_Lines
		defer collect_lines_destroy(&ser_out)
		defer collect_lines_destroy(&par_out)
		r_ser := stury.sql_eval(prog, ndjson, json.Spec.Json, collect_jq_emit, &ser_out, {framing = .Lines})
		defer stury.sql_eval_result_destroy(&r_ser)
		testing.expect_value(t, r_ser.err, stury.Query_Error.None)

		p_ok := [1]tape.Step{tape.Name("ok")}
		p_flag := [1]tape.Step{tape.Name("flag")}
		paths := [2]query.Demand_Path{
			{steps = p_ok[:], grain = .Whole},
			{steps = p_flag[:], grain = .Whole},
		}
		pruned := query.Plan{main = query.finalize_source_demand(paths[:], false, context.allocator)}
		defer query.destroy_source_demand(&pruned.main)
		testing.expect_value(t, pruned.main.mode, query.Demand_Mode.Partial)

		s: stury.Query_Session
		stury.session_init_sql(&s, prog, {}, context.allocator)
		defer stury.session_destroy(&s)
		w, wok := stury.session_new_worker(&s, context.allocator, true)
		testing.expect(t, wok)
		defer stury.session_free_worker(w)
		w.sql_framed = true

		spy: Spy_Runner
		runner := spy_runner_init(&spy, &pool.runner)
		dec := engine.decide(&pruned, json.Spec.Json, .Lines, {runner = &runner, input_bytes = len(ndjson), allow_rerun_whole = true})
		testing.expect(t, dec.kind == .Records_Parallel)
		res := stury.session_execute_bytes(&s, w, &pruned, &dec, ndjson, {
			read   = {runner = &runner},
			runner = &runner,
			emit   = {fn = collect_jq_emit, data = &par_out},
		})
		testing.expect(t, res.err == .None || res.err == .Stopped)
		testing.expect(t, !res.tainted)
		testing.expect(t, spy.starts > 0, "Records_Parallel LIMIT OFFSET did not run in parallel")
		testing.expect_value(t, len(par_out.lines), len(ser_out.lines))
		for i in 0 ..< min(len(ser_out.lines), len(par_out.lines)) {
			testing.expect_value(t, par_out.lines[i], ser_out.lines[i])
		}
	}

	// 3c. Multi-file `.Single` JSON `execute_files_parallel` `LIMIT 2` hitting `.Tainted` before emit:
	//     `sql_reset_on_taint` preserves `parallel_limit_mode` & `parallel_limit_cap` cleanly across whole rerun.
	{
		f0 := transmute([]u8)string(`[{"flag":false,"v":10},{"flag":true,"v":20},{"flag":true,"v":21},{"flag":true,"v":22}]`)
		f1 := transmute([]u8)string(`[{"flag":true,"v":30},{"flag":true,"v":31}]`)
		f2 := transmute([]u8)string(`[{"flag":true,"v":40}]`)
		files := [3]engine.File_Input{
			{path = "a.json", src = f0, spec = json.Spec.Json, framing = .Single},
			{path = "b.json", src = f1, spec = json.Spec.Json, framing = .Single},
			{path = "c.json", src = f2, spec = json.Spec.Json, framing = .Single},
		}

		prog, cerr := stury.sql_compile(`SELECT v FROM input WHERE CASE WHEN flag THEN v > 0 ELSE false END LIMIT 2`)
		testing.expect(t, cerr.kind == .None)
		defer stury.sql_destroy(prog)

		p_flag := [2]tape.Step{tape.All{}, tape.Name("flag")}
		paths := [1]query.Demand_Path{{steps = p_flag[:], grain = .Whole}}
		pruned := query.Plan{main = query.finalize_source_demand(paths[:], false, context.allocator)}
		defer query.destroy_source_demand(&pruned.main)
		testing.expect_value(t, pruned.main.mode, query.Demand_Mode.Partial)

		s: stury.Query_Session
		stury.session_init_sql(&s, prog, {}, context.allocator)
		defer stury.session_destroy(&s)
		w, wok := stury.session_new_worker(&s, context.allocator, true)
		testing.expect(t, wok)
		defer stury.session_free_worker(w)
		w.sql_framed = false

		par_out: Collect_Lines
		defer collect_lines_destroy(&par_out)
		spy: Spy_Runner
		runner := spy_runner_init(&spy, &pool.runner)
		fres := stury.session_execute_files(&s, w, &pruned, files[:], {runner = &runner, allow_rerun_whole = true}, {
			runner = &runner,
			emit   = {fn = collect_jq_emit, data = &par_out},
		})
		testing.expect(t, fres.err == .None || fres.err == .Stopped)
		testing.expect(t, fres.reran_whole)
		testing.expect(t, spy.starts > 0)
		testing.expect_value(t, len(par_out.lines), 2)
		if len(par_out.lines) == 2 {
			testing.expect_value(t, par_out.lines[0], `{"v":20}`)
			testing.expect_value(t, par_out.lines[1], `{"v":21}`)
		}
	}

	// 4. Multi-file `.Single` JSON `execute_files_parallel` parallel `GROUP BY` hitting `.Tainted` mid-file:
	//    Child worker must have `sql_reset_on_taint = true` (`!p.sql_framed`) so element 0 is NOT double-counted on whole rerun.
	{
		f0 := transmute([]u8)string(`[{"k":"a","flag":false,"v":10},{"k":"b","flag":false,"v":5}]`)
		f1 := transmute([]u8)string(`[{"k":"a","flag":false,"v":10},{"k":"a","flag":true,"v":20},{"k":"b","flag":false,"v":5}]`)
		f2 := transmute([]u8)string(`[{"k":"a","flag":true,"v":30},{"k":"c","flag":true,"v":40}]`)
		files := [3]engine.File_Input{
			{path = "g0.json", src = f0, spec = json.Spec.Json, framing = .Single},
			{path = "g1.json", src = f1, spec = json.Spec.Json, framing = .Single},
			{path = "g2.json", src = f2, spec = json.Spec.Json, framing = .Single},
		}

		prog, cerr := stury.sql_compile(`SELECT k, COUNT(*) AS n, SUM(CASE WHEN flag THEN v ELSE 0 END) AS s FROM input GROUP BY k ORDER BY k`)
		testing.expect(t, cerr.kind == .None)
		defer stury.sql_destroy(prog)

		// Pruned `.Partial` plan omits `"v"` so element 0 (`flag=false`) accumulates into group `"a"`
		// BEFORE element 1 (`flag=true`) reads skipped `"v"` and triggers real `.Tainted`.
		p_k := [2]tape.Step{tape.All{}, tape.Name("k")}
		p_flag := [2]tape.Step{tape.All{}, tape.Name("flag")}
		paths := [2]query.Demand_Path{
			{steps = p_k[:], grain = .Whole},
			{steps = p_flag[:], grain = .Whole},
		}
		pruned := query.Plan{main = query.finalize_source_demand(paths[:], false, context.allocator)}
		defer query.destroy_source_demand(&pruned.main)
		testing.expect_value(t, pruned.main.mode, query.Demand_Mode.Partial)

		// Serial whole reference across the same 3 files.
		ser_out, par_out: Collect_Lines
		defer collect_lines_destroy(&ser_out)
		defer collect_lines_destroy(&par_out)
		{
			ss: stury.Query_Session
			stury.session_init_sql(&ss, prog, {}, context.allocator)
			defer stury.session_destroy(&ss)
			ws, wsok := stury.session_new_worker(&ss, context.allocator, true)
			testing.expect(t, wsok)
			defer stury.session_free_worker(ws)
			ws.sql_framed = false
			sres := stury.session_execute_files(&ss, ws, &pruned, files[:], {force_whole = true}, {
				disable_workers = true,
				emit            = {fn = collect_jq_emit, data = &ser_out},
			})
			testing.expect_value(t, sres.err, engine.Exec_Error.None)
			_, sfee := stury.session_finish_sql_pipeline(ws, {fn = collect_jq_emit, data = &ser_out})
			testing.expect_value(t, sfee, engine.Exec_Error.None)
		}

		s: stury.Query_Session
		stury.session_init_sql(&s, prog, {}, context.allocator)
		defer stury.session_destroy(&s)
		w, wok := stury.session_new_worker(&s, context.allocator, true)
		testing.expect(t, wok)
		defer stury.session_free_worker(w)
		w.sql_framed = false

		spy: Spy_Runner
		runner := spy_runner_init(&spy, &pool.runner)
		fres := stury.session_execute_files(&s, w, &pruned, files[:], {runner = &runner, allow_rerun_whole = true}, {
			runner = &runner,
			emit   = {fn = collect_jq_emit, data = &par_out},
		})
		testing.expect_value(t, fres.err, engine.Exec_Error.None)
		testing.expect(t, fres.reran_whole)
		testing.expect(t, spy.starts > 0, "multi-file single-doc GROUP BY did not run in parallel")
		_, fee := stury.session_finish_sql_pipeline(w, {fn = collect_jq_emit, data = &par_out})
		testing.expect_value(t, fee, engine.Exec_Error.None)
		testing.expect_value(t, len(par_out.lines), len(ser_out.lines))
		for i in 0 ..< min(len(ser_out.lines), len(par_out.lines)) {
			testing.expect_value(t, par_out.lines[i], ser_out.lines[i])
		}
	}
}

@(test)
parallel_spine_collect_and_sql_pred_tsan :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. Parallel spine-collect (`[.[] | .v + 1]`) exercises single-alloc `session_eval_spine_collect`.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		pad_each := (int(engine.SPINE_PARALLEL_FROM) + 39) / 40
		pad := make([]u8, pad_each)
		defer delete(pad)
		for &b in pad { b = 'p' }
		strings.write_byte(&sb, '[')
		for i in 0 ..< 40 {
			if i > 0 { strings.write_byte(&sb, ',') }
			fmt.sbprintf(&sb, "{{\"v\":%d,\"pad\":\"%s\"}}", i, string(pad))
		}
		strings.write_byte(&sb, ']')
		arr_src := transmute([]u8)strings.to_string(sb)

		jp, jerrs := stury.jq_compile(`[.[] | .v + 1]`)
		testing.expect_value(t, len(jerrs), 0)
		defer stury.jq_destroy(jp)

		col: Collect_Lines
		defer collect_lines_destroy(&col)
		res := stury.jq_run(jp, arr_src, json.Spec.Json, collect_jq_emit, &col, {
			read = {runner = runner},
		})
		defer stury.jq_run_result_destroy(&res)
		testing.expect_value(t, res.err, stury.Query_Error.None)
		testing.expect_value(t, len(col.lines), 1)
		if len(col.lines) == 1 {
			testing.expect(t, strings.has_prefix(col.lines[0], "[1,2,3,4,5,"))
			testing.expect(t, strings.has_suffix(col.lines[0], ",39,40]"))
		}

		// Tight node budget during spine-collect propagates `.Exceeded` (via `s.merge.read_err`), not `.Read_Error`.
		col2: Collect_Lines
		defer collect_lines_destroy(&col2)
		res_exc := stury.jq_run(jp, arr_src, json.Spec.Json, collect_jq_emit, &col2, {
			read   = {runner = runner},
			budget = {nodes = 5},
		})
		defer stury.jq_run_result_destroy(&res_exc)
		testing.expect_value(t, res_exc.err, stury.Query_Error.Exceeded)
	}

	// 2. Parallel SQL `WHERE` complex predicate (`session_eval_sql_pred`) + pooled worker reuse under TSan.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		pad := strings.repeat("z", 128)
		defer delete(pad)
		n_rows := (int(engine.RECORDS_PARALLEL_FROM) / 140) + 32
		for i in 0 ..< n_rows {
			fmt.sbprintf(&sb, "{{\"id\":%d,\"a\":%d,\"b\":%d,\"p\":\"%s\"}}\n", i, i % 10, (i + 3) % 10, pad)
		}
		ndjson := transmute([]u8)strings.to_string(sb)

		// `a + b = 11` triggers `.Conditional_Whole` `pred_eval` (`session_eval_sql_pred`) across parallel workers.
		sp, serr := stury.sql_compile(`SELECT id FROM _ WHERE a + b = 11`)
		testing.expect(t, serr.kind == .None)
		defer stury.sql_destroy(sp)

		col: Collect_Lines
		defer collect_lines_destroy(&col)
		sres := stury.sql_eval(sp, ndjson, json.Spec.Json, collect_jq_emit, &col, {
			read    = {runner = runner},
			framing = .Lines,
		})
		defer stury.sql_eval_result_destroy(&sres)
		testing.expect_value(t, sres.err, stury.Query_Error.None)

		want := 0
		for i in 0 ..< n_rows {
			if (i % 10) + ((i + 3) % 10) == 11 {
				want += 1
			}
		}
		testing.expect_value(t, len(col.lines), want)

		// 3. Parallel jq `select(.a + .b == 11)` uses chunk-scoped `pred_eval_worker` across parallel workers.
		jp, jerrs := stury.jq_compile(`select(.a + .b == 11)`)
		testing.expect_value(t, len(jerrs), 0)
		defer stury.jq_destroy(jp)

		jcol: Collect_Lines
		defer collect_lines_destroy(&jcol)
		jres := stury.jq_run(jp, ndjson, json.Spec.Json, collect_jq_emit, &jcol, {
			read    = {runner = runner},
			framing = .Lines,
		})
		defer stury.jq_run_result_destroy(&jres)
		testing.expect_value(t, jres.err, stury.Query_Error.None)
		testing.expect_value(t, len(jcol.lines), want)
	}
}
