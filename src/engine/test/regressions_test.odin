package engine_tests

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:engine"
import "stury:host"
import "stury:lang/jq"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/query"
import "stury:testkit"
import "stury:formats/xml"
import "stury:formats/yaml"

@(private = "file")
Stateful_Eval_Ctx :: struct {
	calls: int,
}

@(private = "file")
stateful_inc_eval :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	_ = doc
	_ = meta
	st := (^Stateful_Eval_Ctx)(ctx)
	// Non-atomic increment: TSan catches any unsynchronized concurrent execution immediately.
	st.calls += 1
	buf: [32]u8
	s := fmt.bprintf(buf[:], "%d", st.calls)
	if !engine.emit_bytes(emit, transmute([]u8)s) {
		return .Stopped
	}
	return .None
}

// Regression (Critical #1): unsynchronized `eval_ctx` without `workers.init` falls back to serial
// across `.Records_Parallel`, `.Spine_Parallel`, and `execute_files`; shared `read.scratch` is mutex-guarded.
@(test)
regression_parallel_unsync_ctx_and_shared_scratch_tsan :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. `.Records_Parallel` decision + non-nil stateful `eval_ctx` + `workers = {}` MUST NOT race under TSan.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		for i in 0 ..< 64 {
			fmt.sbprintf(&sb, "{{\"id\":%d}}\n", i)
		}
		ndjson := transmute([]u8)strings.to_string(sb)

		prog, perrs := jq.compile(`.id + 1`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		dec := engine.decide(&plan.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = max(len(ndjson), int(engine.RECORDS_PARALLEL_FROM))})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Records_Parallel)

		ctx: Stateful_Eval_Ctx
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, ndjson, {
			eval     = stateful_inc_eval,
			eval_ctx = &ctx,
			runner   = runner,
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, ctx.calls, 64)
		testing.expect_value(t, len(lb.lines), 64)
	}

	// 2. `.Spine_Parallel` with stateful `eval_each_ctx` + `workers = {}` MUST NOT race under TSan.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		pad_each := (int(engine.SPINE_PARALLEL_FROM) + 39) / 40
		pad_buf := make([]u8, pad_each)
		defer delete(pad_buf)
		for &ch in pad_buf {
			ch = 'x'
		}
		strings.write_string(&sb, `{"items":[`)
		for i in 0 ..< 40 {
			if i > 0 {
				strings.write_byte(&sb, ',')
			}
			if pad_each > 0 {
				fmt.sbprintf(&sb, "{{\"id\":%d,\"p\":\"%s\"}}", i, string(pad_buf))
			} else {
				fmt.sbprintf(&sb, "{{\"id\":%d}}", i)
			}
		}
		strings.write_string(&sb, `]}`)
		arr_json := transmute([]u8)strings.to_string(sb)

		prog, perrs := jq.compile(`.items[] | .id`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		dec := engine.decide(&plan.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(arr_json)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

		ctx: Stateful_Eval_Ctx
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, arr_json, {
			eval          = stateful_inc_eval,
			eval_ctx      = &ctx,
			eval_each     = stateful_inc_eval,
			eval_each_ctx = &ctx,
			runner        = runner,
			emit          = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, ctx.calls, 40)
	}

	// 3. `execute_files` with shared unsynchronized `eval_ctx` + `workers = {}` falls back safely.
	{
		prog, perrs := jq.compile(`.x + 1`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		files := [4]engine.File_Input {
			{"a.json", transmute([]u8)string(`{"x":1}`), json.Spec.Json, .Single},
			{"b.json", transmute([]u8)string(`{"x":2}`), json.Spec.Json, .Single},
			{"c.json", transmute([]u8)string(`{"x":3}`), json.Spec.Json, .Single},
			{"d.json", transmute([]u8)string(`{"x":4}`), json.Spec.Json, .Single},
		}
		ctx: Stateful_Eval_Ctx
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute_files(&plan.contract, files[:], {runner = runner}, {
			eval     = stateful_inc_eval,
			eval_ctx = &ctx,
			runner   = runner,
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, ctx.calls, 4)
		testing.expect_value(t, lb.lines[3], "4")
	}

	// 4. `execute_files` with shared non-thread-safe `mem.Arena` as `read.scratch` + deeply nested JSON -> race-free under TSan.
	{
		prog, perrs := jq.compile(`.root.leaf`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		// Deep nesting past FRAME_DEPTH (1024) forces scratch allocation inside every concurrent worker!
		dbuf := strings.builder_make()
		defer strings.builder_destroy(&dbuf)
		strings.write_string(&dbuf, `{"root":`)
		for _ in 0 ..< 1100 {
			strings.write_byte(&dbuf, '[')
		}
		strings.write_byte(&dbuf, '7')
		for _ in 0 ..< 1100 {
			strings.write_byte(&dbuf, ']')
		}
		strings.write_string(&dbuf, `,"leaf":1}`)
		deep_json := transmute([]u8)strings.to_string(dbuf)

		files: [6]engine.File_Input
		for i in 0 ..< len(files) {
			files[i] = {"deep.json", deep_json, json.Spec.Json, .Single}
		}

		scratch_mem := make([]u8, 256 * 1024)
		defer delete(scratch_mem)
		scratch_arena: mem.Arena
		mem.arena_init(&scratch_arena, scratch_mem)

		no_op_eval :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = doc
			_ = meta
			_ = engine.emit_bytes(emit, transmute([]u8)string("ok"))
			return .None
		}

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute_files(&plan.contract, files[:], {runner = runner}, {
			eval   = no_op_eval, // nil eval_ctx is thread-safe, exercising shared `read.scratch` concurrently
			read   = {budget = {depth = 1200}, scratch = mem.arena_allocator(&scratch_arena)},
			runner = runner,
			emit   = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.emitted, u64(6))
		testing.expect(t, scratch_arena.offset > 0)
	}
}

// Regression (Critical #2): `>256`-record batch taint guard must NEVER replay mid-stream on batch 1+,
// and Hint 1 `.Collect` mode must allow whole-doc taint fallback when 0 downstream outputs flushed.
@(test)
regression_taint_multibatch_and_collect :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. 300 NDJSON records (> 256 batch size): records 0..259 match `.keep`, record 260 triggers taint on `.secret`.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		for i in 0 ..< 300 {
			if i == 260 {
				fmt.sbprintf(&sb, "{{\"secret\":%d}}\n", i)
			} else {
				fmt.sbprintf(&sb, "{{\"keep\":%d}}\n", i)
			}
		}
		ndjson := transmute([]u8)strings.to_string(sb)

		prog_keep, _ := jq.compile(`.keep`)
		defer jq.destroy_program(prog_keep)
		under_plan := jq.analyze(prog_keep)
		defer jq.destroy_plan(&under_plan)

		prog_actual, _ := jq.compile(`if has("keep") then .keep else .secret end`)
		defer jq.destroy_program(prog_actual)

		dec := engine.Decision {
			kind        = .Records_Parallel,
			spec        = json.Spec.Json,
			entry       = engine.entry_of(engine.Format_Id.Json) or_else engine.Format_Entry{},
			framing     = .Lines,
			demand_mode = .Partial,
			parallel    = true,
		}

		parent_bs := Jq_Eval_State{prog = prog_actual}
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&under_plan.contract, &dec, ndjson, {
			eval                 = jq_doc_eval,
			eval_ctx             = &parent_bs,
			workers              = {init = worker_eval_init, fini = worker_eval_fini},
			runner               = runner,
			rerun_whole_on_taint = true,
			emit                 = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.Tainted)
		testing.expect(t, res.tainted)
		testing.expect(t, !res.reran_whole)
		testing.expect_value(t, res.emitted, u64(260))
		testing.expect_value(t, len(lb.lines), 260)
	}

	// 2. Hint 1 `.Collect` mode: items 0..3 buffer without flushing downstream; item 4 taints;
	// because 0 downstream outputs escaped, whole-doc fallback MUST recover cleanly when opted in!
	{
		sb_col := strings.builder_make()
		defer strings.builder_destroy(&sb_col)
		strings.write_string(&sb_col, `{"items":[{"v":1,"s":10},{"v":2,"s":20},{"v":3,"s":30},{"v":4,"s":40}]`)
		if pad_n := int(engine.SPINE_PARALLEL_FROM); pad_n > 0 {
			strings.write_string(&sb_col, `,"pad":"`)
			for _ in 0 ..< pad_n {
				strings.write_byte(&sb_col, 'p')
			}
			strings.write_byte(&sb_col, '"')
		}
		strings.write_byte(&sb_col, '}')
		arr_src := transmute([]u8)strings.to_string(sb_col)
		prog_col, _ := jq.compile(`[.items[] | .v] | add`)
		defer jq.destroy_program(prog_col)
		plan := jq.analyze(prog_col)
		defer jq.destroy_plan(&plan)

		dec := engine.Decision {
			kind        = .Spine_Parallel,
			active_hint = .Spine_Split,
			spec        = json.Spec.Json,
			entry       = engine.entry_of(engine.Format_Id.Json) or_else engine.Format_Entry{},
			framing     = .Single,
			parallel    = true,
		}

		each_taint_on_3 :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = doc
			if meta.record_index == 3 {
				return .Tainted
			}
			_ = engine.emit_bytes(emit, transmute([]u8)string("10"))
			return .None
		}
		whole_ok :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = doc
			_ = meta
			_ = engine.emit_bytes(emit, transmute([]u8)string("100"))
			return .None
		}
		noop_collect :: proc(ctx: rawptr, doc: ^tape.Document, item_outputs: [][]u8, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = doc
			_ = item_outputs
			_ = emit
			return .None
		}

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, arr_src, {
			eval                 = whole_ok,
			eval_each            = each_taint_on_3,
			spine_collect        = noop_collect,
			runner               = runner,
			rerun_whole_on_taint = true,
			emit                 = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect(t, res.reran_whole)
		testing.expect_value(t, len(lb.lines), 1)
		testing.expect_value(t, lb.lines[0], "100")
	}
}

// Regression (Critical #3): Hint 1 with `eval_each == nil` falls back to whole-doc `opts.eval`
// (never invokes `eval` on element sub-docs), and returns `.Failed` when `eval == nil`.
@(test)
regression_spine_nil_eval_each_fallback :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 2) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	src := transmute([]u8)string(`{"items":[{"id":1},{"id":2},{"id":3}]}`)
	prog, _ := jq.compile(`.items[] | .id`)
	defer jq.destroy_program(prog)
	plan := jq.analyze(prog)
	defer jq.destroy_plan(&plan)

	dec := engine.Decision {
		kind        = .Spine_Parallel,
		active_hint = .Spine_Split,
		spec        = json.Spec.Json,
		entry       = engine.entry_of(engine.Format_Id.Json) or_else engine.Format_Entry{},
		framing     = .Single,
		parallel    = true,
	}

	Whole_Probe :: struct {
		calls:    int,
		saw_root: bool,
	}
	probe_eval :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
		_ = meta
		p := (^Whole_Probe)(ctx)
		p.calls += 1
		_, pres := tape.member(tape.Reader{doc = doc}, tape.ROOT, "items")
		p.saw_root = pres == .Found
		_ = engine.emit_bytes(emit, transmute([]u8)string("whole"))
		return .None
	}

	probe: Whole_Probe
	lb := Lines_Buf{alloc = context.allocator}
	defer destroy_lines(&lb)
	res_ok := engine.execute(&plan.contract, &dec, src, {
		eval      = probe_eval,
		eval_ctx  = &probe,
		eval_each = nil,
		runner    = runner,
		emit      = {fn = lines_emit, data = &lb},
	})
	testing.expect_value(t, res_ok.err, engine.Exec_Error.None)
	testing.expect_value(t, probe.calls, 1)
	testing.expect(t, probe.saw_root)
	testing.expect_value(t, lb.lines[0], "whole")

	// When BOTH `eval_each == nil` AND `eval == nil`, must return `.Failed` (not emit raw document).
	lb_fail := Lines_Buf{alloc = context.allocator}
	defer destroy_lines(&lb_fail)
	res_fail := engine.execute(&plan.contract, &dec, src, {
		runner = runner,
		emit   = {fn = lines_emit, data = &lb_fail},
	})
	testing.expect_value(t, res_fail.err, engine.Exec_Error.Failed)
	testing.expect_value(t, len(lb_fail.lines), 0)
}

// Regression (High #4): Hint 2 `.Projection_Direct` deferred CSV header, `tape.Index` headers,
// JSON5 / `.Non_Finite` normalization & refusal, and TSV `\0` NUL escaping.
@(test)
regression_projection_direct_parity_and_headers :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Malformed / empty input must NEVER emit a stray CSV/TSV header!
	{
		prog, _ := jq.compile(`{who: .name, years: .age}`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		dec_json := engine.decide(&plan.contract, json.Spec.Json, .Single)
		lb1 := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb1)
		r1 := engine.execute(&plan.contract, &dec_json, transmute([]u8)string(`{broken`), {
			direct_out        = .Csv,
			direct_csv_header = true,
			emit              = {fn = lines_emit, data = &lb1},
		})
		testing.expect_value(t, r1.err, engine.Exec_Error.Read_Error)
		testing.expect_value(t, len(lb1.lines), 0)

		dec_csv := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines)
		lb2 := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb2)
		r2 := engine.execute(&plan.contract, &dec_csv, transmute([]u8)string("name,age\n"), {
			direct_out        = .Csv,
			direct_csv_header = true,
			emit              = {fn = lines_emit, data = &lb2},
		})
		testing.expect_value(t, r2.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb2.lines), 0)
	}

	// 2. Array projection (`[.[0], .[2]]`) emits headerless CSV rows even when `direct_csv_header` is set.
	{
		prog, _ := jq.compile(`[.[0], .[2]]`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Single)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, transmute([]u8)string(`[10, 20, 30]`), {
			direct_out        = .Csv,
			direct_csv_header = true,
			emit              = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 1)
		testing.expect_value(t, lb.lines[0], "10,30")
	}

	// 3. JSON5 finite numbers normalize in BOTH JSON and CSV; non-finite `NaN`/`Infinity` fail cleanly
	// in strict JSON & CSV (before emitting any CSV header!).
	{
		prog, _ := jq.compile(`{x: .x, y: .y}`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		j5_dec := engine.decide(&plan.contract, json.Spec.Json5, .Single)
		j5_src := transmute([]u8)string(`{x: 0x10, y: .5}`)

		lb_json := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_json)
		r_j := engine.execute(&plan.contract, &j5_dec, j5_src, {
			direct_out = .Json,
			emit       = {fn = lines_emit, data = &lb_json},
		})
		testing.expect_value(t, r_j.err, engine.Exec_Error.None)
		testing.expect_value(t, lb_json.lines[0], `{"x":16,"y":0.5}`)

		lb_csv := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_csv)
		r_c := engine.execute(&plan.contract, &j5_dec, j5_src, {
			direct_out        = .Csv,
			direct_csv_header = true,
			emit              = {fn = lines_emit, data = &lb_csv},
		})
		testing.expect_value(t, r_c.err, engine.Exec_Error.None)
		testing.expect_value(t, lb_csv.lines[0], "x,y")
		testing.expect_value(t, lb_csv.lines[1], "16,0.5")

		// Tolerant `.Non_Finite` (`NaN`) in `.Json` must NOT pass raw fast path into strict JSON or CSV!
		j_dec := engine.decide(&plan.contract, json.Spec.Json, .Single)
		nan_src := transmute([]u8)string(`{"x":NaN,"y":1}`)

		lb_nan_json := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_nan_json)
		r_nj := engine.execute(&plan.contract, &j_dec, nan_src, {
			direct_out = .Json,
			read       = {tolerate = {.Non_Finite}},
			emit       = {fn = lines_emit, data = &lb_nan_json},
		})
		testing.expect_value(t, r_nj.err, engine.Exec_Error.Write_Error)
		testing.expect_value(t, len(lb_nan_json.lines), 0)

		lb_nan_csv := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_nan_csv)
		r_nc := engine.execute(&plan.contract, &j_dec, nan_src, {
			direct_out        = .Csv,
			direct_csv_header = true,
			read              = {tolerate = {.Non_Finite}},
			emit              = {fn = lines_emit, data = &lb_nan_csv},
		})
		testing.expect_value(t, r_nc.err, engine.Exec_Error.Write_Error)
		testing.expect_value(t, len(lb_nan_csv.lines), 0) // no header leaked!
	}

	// 4. TSV escapes `\0` NUL byte cleanly.
	{
		prog, _ := jq.compile(`{s: .s}`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Single)

		src := transmute([]u8)string(`{"s":"a\u0000b"}`)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, src, {
			direct_out = .Tsv,
			emit       = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, lb.lines[0], `a\0b`)
	}
}

// Regression (High #5): Runtime execution under `dups = .All` and `dups = .Refuse` on JSON single & NDJSON.
@(test)
regression_exec_dups_all_and_refuse_framed :: proc(t: ^testing.T) {
	testkit.deadline(t)

	prog, _ := jq.compile(`.a`)
	defer jq.destroy_program(prog)
	plan := jq.analyze(prog)
	defer jq.destroy_plan(&plan)

	ndjson := transmute([]u8)string("{\"a\":1}\n{\"a\":2,\"a\":3}\n")

	// `dups = .Refuse` catches Duplicate_Key on record #1 instead of failing with `Bad_Option{"dups"}`!
	dec_ref := engine.decide(&plan.contract, json.Spec.Json, .Lines, {dups = .Refuse})
	lb_ref := Lines_Buf{alloc = context.allocator}
	defer destroy_lines(&lb_ref)
	res_ref := engine.execute(&plan.contract, &dec_ref, ndjson, {
		eval = nil,
		read = {dups = .Refuse},
		emit = {fn = lines_emit, data = &lb_ref},
	})
	testing.expect_value(t, res_ref.err, engine.Exec_Error.Read_Error)
	f_err, is_fault := res_ref.read_err.(tape.Fault)
	testing.expect(t, is_fault && f_err.kind == .Duplicate_Key)
	testing.expect_value(t, len(lb_ref.lines), 1)
	testing.expect_value(t, lb_ref.lines[0], `{"a":1}`)

	// `dups = .All` builds whole record preserving duplicate keys cleanly.
	dec_all := engine.decide(&plan.contract, json.Spec.Json, .Lines, {dups = .All})
	lb_all := Lines_Buf{alloc = context.allocator}
	defer destroy_lines(&lb_all)
	res_all := engine.execute(&plan.contract, &dec_all, ndjson, {
		eval = nil,
		read = {dups = .All},
		emit = {fn = lines_emit, data = &lb_all},
	})
	testing.expect_value(t, res_all.err, engine.Exec_Error.None)
	testing.expect_value(t, len(lb_all.lines), 2)
	testing.expect_value(t, lb_all.lines[1], `{"a":2,"a":3}`)

	// Parallel `exec_records_find_whole` under `dups = .All` (`runner != nil`, `eval_ctx_thread_safe = true`) matches serial parity.
	{
		pool: host.Pool
		testing.expect(t, host.pool_init(&pool, 2) == nil)
		defer host.pool_destroy(&pool)
		runner := &pool.runner

		par_ndjson := transmute([]u8)string("{\"a\":1,\"a\":2}\n{\"a\":3,\"a\":4}\n{\"a\":5,\"a\":6}\n")
		dec_par := engine.decide(&plan.contract, json.Spec.Json, .Lines, {dups = .All, runner = runner, input_bytes = max(len(par_ndjson), int(engine.RECORDS_PARALLEL_FROM))})
		testing.expect_value(t, dec_par.kind, engine.Route_Kind.Records_Parallel)

		emit_doc_compact :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = meta
			txt, _, werr := json.write(doc, .Json, {})
			if werr != nil {
				return .Write_Error
			}
			defer delete(txt)
			if !engine.emit_bytes(emit, txt) {
				return .Stopped
			}
			return .None
		}

		lb_par := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_par)
		res_par := engine.execute(&plan.contract, &dec_par, par_ndjson, {
			eval   = emit_doc_compact,
			runner = runner,
			read   = {dups = .All},
			emit   = {fn = lines_emit, data = &lb_par},
		})
		testing.expect_value(t, res_par.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb_par.lines), 3)
		testing.expect_value(t, lb_par.lines[0], `{"a":1,"a":2}`)
		testing.expect_value(t, lb_par.lines[2], `{"a":5,"a":6}`)
	}
}

// Regression (High #6): Hint 3 `.Conditional_Whole` single-doc `Wrong_Kind` with `eval == nil`,
// DSV taint rerun `reran_whole`, and `emit_raw_or_compact` forwarding `opts.read`.
@(test)
regression_conditional_whole_fixes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Single-doc Wrong_Kind with `eval == nil` returns `.Failed` (matching framed mode, NOT emitting raw input).
	{
		prog, _ := jq.compile(`select(.a.b == 1)`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Single)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, transmute([]u8)string(`{"a":5}`), {
			eval = nil,
			emit = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.Failed)
		testing.expect_value(t, len(lb.lines), 0)
	}

	// 2. Framed taint rerun sets `reran_whole = true` cleanly on JSON and DSV.
	{
		prog, _ := jq.compile(`select(.status == "ok")`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		// Craft `cw` with `pred_eval` returning `.Tainted` to exercise framed taint fallback on CSV.
		dec_csv := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines)
		testing.expect_value(t, dec_csv.kind, engine.Route_Kind.Conditional_Whole)

		plan.contract.hints.conditional.cmp.op = .None
		pred_taint :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (bool, engine.Exec_Error) {
			_ = ctx
			_ = doc
			_ = meta
			return false, .Tainted
		}
		eval_echo :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = meta
			txt, _, err := json.write(doc, .Json, {})
			if err != nil {
				return .Write_Error
			}
			defer delete(txt)
			_ = engine.emit_bytes(emit, txt)
			return .None
		}
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec_csv, transmute([]u8)string("status,n\nok,1\n"), {
			eval                 = eval_echo,
			pred_eval            = pred_taint,
			rerun_whole_on_taint = true,
			emit                 = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect(t, res.reran_whole)
		testing.expect_value(t, lb.lines[0], `{"status":"ok","n":"1"}`)
	}

	// 3. Framed XML/JSON matching without `eval` forwards `opts.read` (`Xml_Options{infer = true}`).
	{
		prog, _ := jq.compile(`select(.r.flag == true)`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.Decision {
			kind        = .Conditional_Whole,
			active_hint = .Conditional_Whole,
			spec        = xml.Spec.Xml,
			entry       = engine.entry_of(engine.Format_Id.Xml) or_else engine.Format_Entry{},
			framing     = .Concatenated,
		}
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, transmute([]u8)string(`<r><flag>true</flag></r>`), {
			eval = nil,
			read = {format = tape.Xml_Options{infer = true}},
			emit = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, lb.lines[0], `{"r":{"flag":true}}`)
	}
}

// Regression (High #7 & #8 & Medium #10): Hint 1 batch error prefix preservation,
// `.Collect` `doc == nil` by default, `Slot_Buffer` OOM safety, `skip_bad` refusing `Budget`,
// and `guard_emit_fn` `emitted` counting when downstream returns `false`.
@(test)
regression_spine_errors_oom_budget_and_emitted_counts :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 2) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. Hint 1 `.Spine_Parallel`: batch with valid prefix `0..1` + syntax fault at element `2`
	// preserves valid emissions before returning `.Read_Error`.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"items":[{"id":1},{"id":2},broken]}`)
		// Pad past `SPINE_PARALLEL_FROM` if needed? Force decision cleanly.
		src := transmute([]u8)strings.to_string(sb)
		prog, _ := jq.compile(`.items[] | .id`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		dec := engine.Decision {
			kind        = .Spine_Parallel,
			active_hint = .Spine_Split,
			spec        = json.Spec.Json,
			entry       = engine.entry_of(engine.Format_Id.Json) or_else engine.Format_Entry{},
			framing     = .Single,
			parallel    = true,
		}
		// Ensure `len(src) >= SPINE_PARALLEL_FROM` only if SPINE_PARALLEL_FROM is huge?
		// Wait: make padding array >= `engine.SPINE_PARALLEL_FROM` inside `"pad"` or use large array.
		if len(src) < engine.SPINE_PARALLEL_FROM {
			pad_len := max(int(engine.SPINE_PARALLEL_FROM), 128)
			strings.builder_reset(&sb)
			strings.write_string(&sb, `{"pad":"`)
			for _ in 0 ..< pad_len {
				strings.write_byte(&sb, 'a')
			}
			strings.write_string(&sb, `","items":[{"id":1},{"id":2},broken]}`)
			src = transmute([]u8)strings.to_string(sb)
		}

		each_fn :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = doc
			_ = meta
			_ = engine.emit_bytes(emit, transmute([]u8)string("item"))
			return .None
		}
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, src, {
			eval_each = each_fn,
			eval      = each_fn,
			runner    = runner,
			emit      = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.Read_Error)
		testing.expect_value(t, res.emitted, u64(2))
		testing.expect_value(t, len(lb.lines), 2)
	}

	// 2. Hint 1 `.Collect` passes `doc == nil` when `spine_collect_needs_doc == false`.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		pad_len := max(int(engine.SPINE_PARALLEL_FROM), 128)
		strings.write_string(&sb, `{"pad":"`)
		for _ in 0 ..< pad_len {
			strings.write_byte(&sb, 'b')
		}
		strings.write_string(&sb, `","items":[10,20,30]}`)
		src := transmute([]u8)strings.to_string(sb)

		prog, _ := jq.compile(`[.items[] | .] | add`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(src)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

		each_el :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = doc
			_ = meta
			_ = engine.emit_bytes(emit, transmute([]u8)string("x"))
			return .None
		}
		collect_check_nil :: proc(ctx: rawptr, doc: ^tape.Document, item_outputs: [][]u8, emit: engine.Emitter) -> engine.Exec_Error {
			saw_doc := (^bool)(ctx)
			saw_doc^ = doc != nil
			if len(item_outputs) == 3 {
				_ = engine.emit_bytes(emit, transmute([]u8)string("3"))
			}
			return .None
		}
		saw_doc := true
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, src, {
			eval          = each_el,
			eval_ctx      = &saw_doc,
			eval_each     = each_el,
			spine_collect = collect_check_nil,
			runner        = runner,
			emit          = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect(t, !saw_doc)
		testing.expect_value(t, lb.lines[0], "3")

		// Opt-in `spine_collect_needs_doc = true` passes non-nil root `doc`.
		saw_doc = false
		lb_doc := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_doc)
		res_doc := engine.execute(&plan.contract, &dec, src, {
			eval                    = each_el,
			eval_ctx                = &saw_doc,
			eval_each               = each_el,
			spine_collect           = collect_check_nil,
			spine_collect_needs_doc = true,
			runner                  = runner,
			emit                    = {fn = lines_emit, data = &lb_doc},
		})
		testing.expect_value(t, res_doc.err, engine.Exec_Error.None)
		testing.expect(t, saw_doc)
		testing.expect_value(t, lb_doc.lines[0], "3")
	}

	// 3. `skip_bad = true` NEVER skips `tape.Exceeded` (`Budget.steps`), only syntax `tape.Fault`!
	{
		ndjson := transmute([]u8)string("{\"a\":{\"b\":{\"c\":1}}}\n{\"a\":2}\n")
		prog, _ := jq.compile(`.a`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Lines)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, ndjson, {
			eval     = nil,
			skip_bad = true,
			read     = {budget = {steps = 2}},
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.Read_Error)
		_, is_ex := res.read_err.(tape.Exceeded)
		testing.expect(t, is_ex)
		testing.expect_value(t, len(lb.lines), 0)
	}

	// 4. `guard_emit_fn`: when downstream sink rejects emission (`return false`), `emitted` stays 0 and `.Stopped` is returned.
	{
		stop_immediately :: proc(ctx: rawptr, bytes: []u8) -> bool {
			_ = ctx
			_ = bytes
			return false
		}
		echo_eval :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = doc
			_ = meta
			if !engine.emit_bytes(emit, transmute([]u8)string("1")) {
				return .Stopped
			}
			return .None
		}
		dec := engine.Decision {
			kind    = .Whole,
			spec    = json.Spec.Json,
			entry   = engine.entry_of(engine.Format_Id.Json) or_else engine.Format_Entry{},
			framing = .Single,
		}
		res := engine.execute(nil, &dec, transmute([]u8)string(`{}`), {
			eval = echo_eval,
			emit = {fn = stop_immediately},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.Stopped)
		testing.expect_value(t, res.emitted, u64(0))
	}

	// 5. OOM inside `Slot_Buffer` append returns `.No_Memory` cleanly without out-of-bounds panic.
	{
		Fail_After :: struct {
			backing: runtime.Allocator,
			armed:   bool,
		}
		fail_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_ptr: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
			fa := (^Fail_After)(data)
			if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
				if sync.atomic_load(&fa.armed) {
					return nil, .Out_Of_Memory
				}
			}
			return fa.backing.procedure(fa.backing.data, mode, size, alignment, old_ptr, old_size, loc)
		}

		ndjson := transmute([]u8)string("{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n{\"a\":4}\n")
		dec := engine.Decision {
			kind        = .Records_Parallel,
			spec        = json.Spec.Json,
			entry       = engine.entry_of(engine.Format_Id.Json) or_else engine.Format_Entry{},
			framing     = .Lines,
			demand_mode = .Whole,
			parallel    = true,
		}
		emit_big_oom :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = doc
			_ = meta
			fa := (^Fail_After)(ctx)
			sync.atomic_store(&fa.armed, true)
			buf: [4096]u8
			for i in 0 ..< len(buf) {
				buf[i] = 'x'
			}
			if !engine.emit_bytes(emit, buf[:]) {
				return .Stopped
			}
			return .None
		}

		fa := Fail_After{backing = context.allocator}
		res := engine.execute(nil, &dec, ndjson, {
			eval                 = emit_big_oom,
			eval_ctx             = &fa,
			eval_ctx_thread_safe = true,
			runner               = runner,
			allocator            = runtime.Allocator{procedure = fail_alloc_proc, data = &fa},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.No_Memory)
	}
}

// Regressions for Neon follow-up items:
// 1) DSV + `dups == .All` routes and executes cleanly without `Bad_Option{"dups"}`.
// 2) Same arena passed for BOTH `allocator` and `read.scratch` + stateful `pred_ctx` / `eval_each_ctx` in `execute_files` are race-free under TSan.
// 3) Direct / Conditional / Spine routes guard `opts.read.dups` fallback, and DSV cell OOM maps to `.No_Memory`.
@(test)
regression_dsv_dups_same_arena_ctx_gates_and_direct_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. DSV + `dups == .All` works through `decide` + `execute` and through direct `.Records_Serial` fallback.
	{
		csv_dups := transmute([]u8)string("a,a\n1,2\n")
		prog, _ := jq.compile(`.`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {dups = .All})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Whole)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, csv_dups, {
			eval = nil,
			read = {dups = .All},
			emit = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, lb.lines[0], `[{"a":"1","a":"2"}]`)

		// Forced `.Records_Serial` with `read.dups = .All` on CSV also falls back cleanly to `exec_whole`.
		dec_recs := engine.Decision {
			kind    = .Records_Serial,
			spec    = dsv.Spec.Csv,
			entry   = engine.entry_of(engine.Format_Id.Csv) or_else engine.Format_Entry{},
			framing = .Lines,
		}
		lb2 := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb2)
		res2 := engine.execute(&plan.contract, &dec_recs, csv_dups, {
			eval = nil,
			read = {dups = .All},
			emit = {fn = lines_emit, data = &lb2},
		})
		testing.expect_value(t, res2.err, engine.Exec_Error.None)
		testing.expect_value(t, lb2.lines[0], `[{"a":"1","a":"2"}]`)
	}

	// 2. Shared `mem.Arena` passed for BOTH `allocator` and `read.scratch` simultaneously across parallel `execute_files`.
	{
		dbuf := strings.builder_make()
		defer strings.builder_destroy(&dbuf)
		strings.write_string(&dbuf, `{"root":`)
		for _ in 0 ..< 1100 {
			strings.write_byte(&dbuf, '[')
		}
		strings.write_byte(&dbuf, '1')
		for _ in 0 ..< 1100 {
			strings.write_byte(&dbuf, ']')
		}
		strings.write_byte(&dbuf, '}')
		deep_json := transmute([]u8)strings.to_string(dbuf)

		files: [6]engine.File_Input
		for i in 0 ..< len(files) {
			files[i] = {"deep.json", deep_json, json.Spec.Json, .Single}
		}

		shared_mem := make([]u8, 2 * 1024 * 1024)
		defer delete(shared_mem)
		shared_arena: mem.Arena
		mem.arena_init(&shared_arena, shared_mem)
		shared_alloc := mem.arena_allocator(&shared_arena)

		emit_one :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = doc
			_ = meta
			_ = engine.emit_bytes(emit, transmute([]u8)string("ok"))
			return .None
		}

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute_files(nil, files[:], {runner = runner}, {
			eval      = emit_one,
			runner    = runner,
			read      = {budget = {depth = 1200}, scratch = shared_alloc},
			allocator = shared_alloc,
			emit      = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.emitted, u64(6))
	}

	// 3. `execute_files` serializes cleanly under TSan when `pred_ctx` or `eval_each_ctx` is unsynchronized,
	// even if `workers.init != nil` for `eval_ctx`!
	{
		prog, _ := jq.compile(`select(.ok == true)`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		plan.contract.hints.conditional.cmp.op = .None

		files := [4]engine.File_Input {
			{"0.json", transmute([]u8)string(`{"ok":true}`), json.Spec.Json, .Single},
			{"1.json", transmute([]u8)string(`{"ok":false}`), json.Spec.Json, .Single},
			{"2.json", transmute([]u8)string(`{"ok":true}`), json.Spec.Json, .Single},
			{"3.json", transmute([]u8)string(`{"ok":true}`), json.Spec.Json, .Single},
		}

		init_noop :: proc(parent: rawptr, idx: int, alloc: runtime.Allocator) -> rawptr {
			_ = parent
			_ = idx
			_ = alloc
			return nil
		}
		pred_inc :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (bool, engine.Exec_Error) {
			_ = doc
			_ = meta
			st := (^Stateful_Eval_Ctx)(ctx)
			st.calls += 1 // non-atomic write: TSan fails immediately if concurrent!
			return st.calls != 2, .None
		}
		pass_eval :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = doc
			_ = meta
			_ = engine.emit_bytes(emit, transmute([]u8)string("y"))
			return .None
		}

		pred_state: Stateful_Eval_Ctx
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute_files(&plan.contract, files[:], {runner = runner}, {
			eval      = pass_eval,
			pred_eval = pred_inc,
			pred_ctx  = &pred_state,
			workers   = {init = init_noop},
			runner    = runner,
			emit      = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, pred_state.calls, 4)
		testing.expect_value(t, len(lb.lines), 3)
	}

	// 4. `dups_needs_build` fallback guards inside `exec_projection_direct`, `exec_conditional_whole`, `exec_spine_parallel`
	// when caller passes `read.dups = .All` without updating `Decision`.
	{
		dup_json := transmute([]u8)string(`{"a":1,"a":2}`)
		emit_all_doc :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = meta
			txt, _, werr := json.write(doc, .Json, {})
			if werr != nil {
				return .Write_Error
			}
			defer delete(txt)
			_ = engine.emit_bytes(emit, txt)
			return .None
		}

		p_dir, _ := jq.compile(`.a`)
		defer jq.destroy_program(p_dir)
		pl_dir := jq.analyze(p_dir)
		defer jq.destroy_plan(&pl_dir)
		d_dir := engine.decide(&pl_dir.contract, json.Spec.Json, .Single)
		testing.expect_value(t, d_dir.kind, engine.Route_Kind.Projection_Direct)

		lb1 := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb1)
		r1 := engine.execute(&pl_dir.contract, &d_dir, dup_json, {
			eval = emit_all_doc,
			read = {dups = .All},
			emit = {fn = lines_emit, data = &lb1},
		})
		testing.expect_value(t, r1.err, engine.Exec_Error.None)
		testing.expect_value(t, lb1.lines[0], `{"a":1,"a":2}`)

		p_cw, _ := jq.compile(`select(.a == 1)`)
		defer jq.destroy_program(p_cw)
		pl_cw := jq.analyze(p_cw)
		defer jq.destroy_plan(&pl_cw)
		d_cw := engine.decide(&pl_cw.contract, json.Spec.Json, .Single)
		testing.expect_value(t, d_cw.kind, engine.Route_Kind.Conditional_Whole)

		lb2 := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb2)
		r2 := engine.execute(&pl_cw.contract, &d_cw, dup_json, {
			eval = emit_all_doc,
			read = {dups = .All},
			emit = {fn = lines_emit, data = &lb2},
		})
		testing.expect_value(t, r2.err, engine.Exec_Error.None)
		testing.expect_value(t, lb2.lines[0], `{"a":1,"a":2}`)

		p_sp, _ := jq.compile(`.items[] | .a`)
		defer jq.destroy_program(p_sp)
		pl_sp := jq.analyze(p_sp)
		defer jq.destroy_plan(&pl_sp)
		d_sp := engine.Decision {
			kind        = .Spine_Parallel,
			active_hint = .Spine_Split,
			spec        = json.Spec.Json,
			entry       = engine.entry_of(engine.Format_Id.Json) or_else engine.Format_Entry{},
			framing     = .Single,
			parallel    = true,
		}
		lb3 := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb3)
		r3 := engine.execute(&pl_sp.contract, &d_sp, transmute([]u8)string(`{"items":[{"a":1,"a":2}]}`), {
			eval      = emit_all_doc,
			eval_each = emit_all_doc,
			runner    = runner,
			read      = {dups = .All},
			emit      = {fn = lines_emit, data = &lb3},
		})
		testing.expect_value(t, r3.err, engine.Exec_Error.None)
		testing.expect_value(t, lb3.lines[0], `{"items":[{"a":1,"a":2}]}`)
	}

	// 5. DSV cell temp-buffer OOM in `exec_projection_direct` propagates as `.No_Memory` (not `.Write_Error`).
	{
		Fail_Size :: struct {
			backing: runtime.Allocator,
			target:  int,
		}
		fail_size_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_ptr: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
			fs := (^Fail_Size)(data)
			if (mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed) && size == fs.target {
				return nil, .Out_Of_Memory
			}
			return fs.backing.procedure(fs.backing.data, mode, size, alignment, old_ptr, old_size, loc)
		}

		// JSON string with `t.n == 303` raw bytes (`"a"` + `\n` (2) + 300 `'b'`s) spills past the 256B stack buffer and triggers scratch alloc in `append_node_dsv_cell`.
		payload := strings.builder_make()
		defer strings.builder_destroy(&payload)
		strings.write_string(&payload, `{"s":"a\n`)
		for _ in 0 ..< 300 {
			strings.write_byte(&payload, 'b')
		}
		strings.write_string(&payload, `"}`)

		prog, _ := jq.compile(`.s`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Single)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		fs := Fail_Size{backing = context.allocator, target = 303}
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, transmute([]u8)strings.to_string(payload), {
			direct_out = .Csv,
			allocator  = runtime.Allocator{procedure = fail_size_proc, data = &fs},
			emit       = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.No_Memory)
	}
}

@(test)
regression_fast_json_canonical_and_spine_coarse_fallbacks :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	pad_size := max(int(engine.SPINE_PARALLEL_FROM), int(engine.RECORDS_PARALLEL_FROM), 16 * 1024)

	eval_norm :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
		_ = ctx
		_ = meta
		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		v, s := query.document_value(&h, doc^, owned = false)
		if s != .Ok {
			return .Failed
		}
		defer query.release(&h, v)
		buf := make([dynamic]u8, context.allocator)
		defer delete(buf)
		if query.write_json(&h, &buf, v) != .Ok {
			return .Write_Error
		}
		return .None if engine.emit_bytes(emit, buf[:]) else .Stopped
	}

	// 1. Non-canonical JSON (`\/`, `\u0041`, `\x7f`) must bypass `fast_json` and match jq canonical formatter output.
	for bad_doc in ([]string{
		`{"s":"a\/b"}`,
		`{"s":"\u0041"}`,
		"{\"s\":\"a\x7fb\"}",
	}) {
		p, _ := jq.compile(`.`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single)

		st: Lines_Buf
		st = {alloc = context.allocator}
		defer destroy_lines(&st)

		res := engine.execute(&pl.contract, &dec, transmute([]u8)bad_doc, {
			eval      = eval_norm,
			fast_json = .Compact,
			emit      = {fn = lines_emit, data = &st},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(st.lines), 1)
		if strings.contains(bad_doc, `\/`) {
			testing.expect_value(t, st.lines[0], `{"s":"a/b"}`)
		} else if strings.contains(bad_doc, `\u0041`) {
			testing.expect_value(t, st.lines[0], `{"s":"A"}`)
		} else {
			testing.expect_value(t, st.lines[0], `{"s":"a\u007fb"}`)
		}
	}

	// 2. `exec_spine_coarse_parallel` malformed trailing shell after `]` falls back cleanly to `.Read_Error`.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"items":[`)
		for i := 0; strings.builder_len(sb) < pad_size || i < 200; i += 1 {
			if i > 0 {
				strings.write_byte(&sb, ',')
			}
			fmt.sbprintf(&sb, "{{\"id\":%d,\"msg\":\"ok_%d\"}}", i, i)
		}
		strings.write_string(&sb, `],"broken":}`)
		corrupt := transmute([]u8)strings.to_string(sb)

		p, _ := jq.compile(`.items[] | .id`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p, {materialize_each = true})
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(corrupt)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

		st: Lines_Buf = {alloc = context.allocator}
		defer destroy_lines(&st)
		res := engine.execute(&pl.contract, &dec, corrupt, {
			eval      = eval_norm,
			eval_each = eval_norm,
			runner    = runner,
			emit      = {fn = lines_emit, data = &st},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.Read_Error)
		testing.expect(t, len(st.lines) > 0)
	}
}

// Regressions (B2/B3/B4): sequential `Record_Meta.record_index` across coarse waves, accurate `res.records`
// across `skip_bad`/`Wrong_Kind`/`tainted_reran`, `.Seq` `finish_serial_tail`, `can_use_spine_parallel` guards,
// and `can_fast_json_doc` excluding `dups = .All`.
@(test)
regression_coarse_record_index_counts_seq_tail_and_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	pad_size := max(int(engine.RECORDS_PARALLEL_FROM), int(engine.SPINE_PARALLEL_FROM), 16 * 1024)

	emit_rec_index :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
		_ = ctx
		_ = doc
		buf: [32]u8
		s := fmt.bprintf(buf[:], "%d", meta.record_index)
		return .None if engine.emit_bytes(emit, transmute([]u8)s) else .Stopped
	}

	// 1. B2: `.Lines` coarse parallel with blank lines emits exact sequential `record_index` 0..N-1.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		n_recs := 0
		for strings.builder_len(sb) < pad_size || n_recs < 300 {
			if n_recs % 17 == 5 {
				strings.write_byte(&sb, '\n')
			}
			fmt.sbprintf(&sb, "{{\"id\":%d,\"msg\":\"row_%d_padding_bytes_0123456789\"}}\n", n_recs, n_recs)
			n_recs += 1
		}
		nd := transmute([]u8)strings.to_string(sb)

		p, _ := jq.compile(`.id + 0`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(nd)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Records_Parallel)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&pl.contract, &dec, nd, {
			eval              = emit_rec_index,
			runner            = runner,
			need_record_index = true,
			emit              = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(n_recs))
		testing.expect_value(t, len(lb.lines), n_recs)
		for i in 0 ..< n_recs {
			want_buf: [32]u8
			want := fmt.bprintf(want_buf[:], "%d", i)
			testing.expectf(t, lb.lines[i] == want, "line %d: got %q, want %q", i, lb.lines[i], want)
		}
	}

	// 2. B2: `.Seq` coarse parallel: exact sequential `record_index` + `.Seq` `finish_serial_tail` advancing past `\n` to next `0x1e`
	// and exact `res.records` when earlier records in the tainted chunk emitted nothing (`empty`).
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		n_recs := 0
		for strings.builder_len(sb) < pad_size || n_recs < 300 {
			strings.write_byte(&sb, 0x1e)
			fmt.sbprintf(&sb, "{{\"id\":%d,\"msg\":\"seq_row_%d_padding_0123456789\"}}\n", n_recs, n_recs)
			n_recs += 1
		}
		seq_src := transmute([]u8)strings.to_string(sb)

		p, _ := jq.compile(`.id + 0`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Seq, {runner = runner, input_bytes = len(seq_src)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Records_Parallel)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&pl.contract, &dec, seq_src, {
			eval              = emit_rec_index,
			runner            = runner,
			need_record_index = true,
			emit              = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(n_recs))
		testing.expect_value(t, len(lb.lines), n_recs)
		for i in 0 ..< n_recs {
			want_buf: [32]u8
			want := fmt.bprintf(want_buf[:], "%d", i)
			testing.expect_value(t, lb.lines[i], want)
		}

		// Record 0 emits nothing, Record 1 taints with partial document (`emitted_items == 0`), Record 2..N follow `\n\x1e`:
		// triggers `.Tainted_Rec` + `finish_serial_tail` on chunk 0, verifying zero tail corruption and exact `res.records`.
		eval_seq_taint :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			if meta.record_index == 0 {
				return .None // valid record emitting 0 items before tainted record
			}
			if meta.record_index == 1 && doc.partial != nil {
				return .Tainted
			}
			buf: [32]u8
			s := fmt.bprintf(buf[:], "%d", meta.record_index)
			return .None if engine.emit_bytes(emit, transmute([]u8)s) else .Stopped
		}

		lb_t := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_t)
		res_t := engine.execute(&pl.contract, &dec, seq_src, {
			eval                 = eval_seq_taint,
			runner               = runner,
			need_record_index    = true,
			rerun_whole_on_taint = true,
			emit                 = {fn = lines_emit, data = &lb_t},
		})
		testing.expect_value(t, res_t.err, engine.Exec_Error.None)
		testing.expect(t, res_t.reran_whole)
		testing.expect_value(t, res_t.records, u64(n_recs))
		testing.expect_value(t, len(lb_t.lines), n_recs - 1)
		for i in 0 ..< len(lb_t.lines) {
			want_buf: [32]u8
			want := fmt.bprintf(want_buf[:], "%d", i + 1)
			testing.expect_value(t, lb_t.lines[i], want)
		}
	}

	// 3. B2: `.Spine_Parallel` coarse parallel (`exec_spine_coarse_parallel`) passes exact sequential `record_index` 0..M-1.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"items":[`)
		n_elems := 0
		for strings.builder_len(sb) < pad_size || n_elems < 350 {
			if n_elems > 0 {
				strings.write_byte(&sb, ',')
			}
			fmt.sbprintf(&sb, "{{\"id\":%d,\"msg\":\"elem_%d_padding_0123456789\"}}", n_elems, n_elems)
			n_elems += 1
		}
		strings.write_string(&sb, `]}`)
		sp_src := transmute([]u8)strings.to_string(sb)

		p, _ := jq.compile(`.items[] | .id`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p, {materialize_each = true})
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(sp_src)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&pl.contract, &dec, sp_src, {
			eval      = emit_rec_index,
			eval_each = emit_rec_index,
			runner    = runner,
			emit      = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(n_elems))
		testing.expect_value(t, len(lb.lines), n_elems)
		for i in 0 ..< n_elems {
			want_buf: [32]u8
			want := fmt.bprintf(want_buf[:], "%d", i)
			testing.expectf(t, lb.lines[i] == want, "spine elem %d: got %q, want %q", i, lb.lines[i], want)
		}
	}

	// 4. B2: `exec_direct_coarse_parallel` preserves exact `res.records` and `Wrong_Kind` `record_index` when `slot.events` is populated.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		valid_rows := 0
		wrong_idx := 0
		for strings.builder_len(sb) < pad_size || valid_rows < 300 {
			if valid_rows == 150 {
				strings.write_string(&sb, "{bad\n") // syntax fault skipped under `skip_bad`
			} else if valid_rows == 200 {
				wrong_idx = valid_rows + 1 // +1 for skipped bad record in serial count parity
				strings.write_string(&sb, "42\n") // Wrong_Kind fallback (`eval` inspects `meta.record_index`)
			}
			fmt.sbprintf(&sb, "{{\"id\":%d,\"pad\":\"direct_row_%d_0123456789\"}}\n", valid_rows, valid_rows)
			valid_rows += 1
		}
		dir_src := transmute([]u8)strings.to_string(sb)

		p, _ := jq.compile(`.id`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(dir_src)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		Wrong_Ctx :: struct {
			saw_idx: u64,
			called:  int,
		}
		eval_wrong :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = doc
			w := (^Wrong_Ctx)(ctx)
			w.saw_idx = meta.record_index
			w.called += 1
			return .None if engine.emit_bytes(emit, transmute([]u8)string("wrong_ok")) else .Stopped
		}
		bad_skip :: proc(ctx: rawptr, bad: tape.Bad_Record) -> bool {
			_ = ctx
			_ = bad
			return true
		}

		wc := Wrong_Ctx{}
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&pl.contract, &dec, dir_src, {
			eval          = eval_wrong,
			eval_ctx      = &wc,
			skip_bad      = true,
			on_bad_record = bad_skip,
			runner        = runner,
			emit          = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.bad_records, u64(1))
		testing.expect_value(t, wc.called, 1)
		testing.expect_value(t, wc.saw_idx, u64(wrong_idx))
		testing.expect_value(t, res.records, u64(valid_rows + 2))
		testing.expect_value(t, len(lb.lines), valid_rows + 1)
	}

	// 5. B3: `can_use_spine_parallel` rejects `where_mode = true` and `plan.serial != {}`.
	{
		p_wh, _ := jq.compile(`.logs[] | .a`)
		defer jq.destroy_program(p_wh)
		pl_wh := jq.analyze(p_wh)
		defer jq.destroy_plan(&pl_wh)
		dw := engine.decide(&pl_wh.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = 1 << 20, where_mode = true})
		testing.expect(t, dw.kind != .Spine_Parallel)
		testing.expect_value(t, dw.kind, engine.Route_Kind.Scan)

		p_ln, _ := jq.compile(`.logs[] | input_line_number`)
		defer jq.destroy_program(p_ln)
		pl_ln := jq.analyze(p_ln)
		defer jq.destroy_plan(&pl_ln)
		dl := engine.decide(&pl_ln.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = 1 << 20})
		testing.expect(t, dl.kind != .Spine_Parallel)
	}

	// 6. B4: `can_fast_json_doc` refuses `opts.read.dups == .All` so evaluator deduplication runs consistently.
	{
		p_id, _ := jq.compile(`.`)
		defer jq.destroy_program(p_id)
		pl_id := jq.analyze(p_id)
		defer jq.destroy_plan(&pl_id)
		dec := engine.decide(&pl_id.contract, json.Spec.Json, .Single, {dups = .All})

		eval_jq_ident :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = meta
			h: query.Heap
			query.heap_init(&h, context.allocator)
			defer query.heap_destroy(&h)
			v, s := query.document_value(&h, doc^, owned = false)
			if s != .Ok {
				return .Failed
			}
			defer query.release(&h, v)
			buf := make([dynamic]u8, context.allocator)
			defer delete(buf)
			if query.write_json(&h, &buf, v) != .Ok {
				return .Write_Error
			}
			return .None if engine.emit_bytes(emit, buf[:]) else .Stopped
		}

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&pl_id.contract, &dec, transmute([]u8)string(`{"a":1,"a":2}`), {
			eval      = eval_jq_ident,
			fast_json = .Compact,
			read      = {dups = .All},
			emit      = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 1)
		testing.expect_value(t, lb.lines[0], `{"a":2}`)
	}
}

@(private = "file")
Byte_Sink :: struct {
	buf:   [dynamic]u8,
	alloc: runtime.Allocator,
}

@(private = "file")
byte_sink_emit :: proc(data: rawptr, bytes: []u8) -> bool {
	s := (^Byte_Sink)(data)
	if s.buf.allocator.procedure == nil {
		s.buf.allocator = s.alloc
	}
	append(&s.buf, ..bytes)
	return true
}

@(private = "file")
eval_doc_jq_compact :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	_ = meta
	prog := (^jq.Program)(ctx)
	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)
	v, s := query.document_value(&h, doc^, owned = false)
	if s != .Ok {
		return .Failed
	}
	if prog == nil {
		defer query.release(&h, v)
		buf := make([dynamic]u8, context.allocator)
		defer delete(buf)
		if query.write_json(&h, &buf, v) != .Ok {
			return .Write_Error
		}
		append(&buf, '\n')
		return .None if engine.emit_bytes(emit, buf[:]) else .Stopped
	}
	run: jq.Run
	jq.run_init(&run, prog, &h, nil)
	defer jq.run_destroy(&run)
	Ctx :: struct {
		emit:    engine.Emitter,
		stopped: bool,
	}
	cx := Ctx{emit = emit}
	on_val :: proc(data: rawptr, out: query.Value, hp: ^query.Heap) -> bool {
		c := (^Ctx)(data)
		defer query.release(hp, out)
		buf := make([dynamic]u8, context.allocator)
		defer delete(buf)
		if query.write_json(hp, &buf, out) != .Ok {
			return false
		}
		append(&buf, '\n')
		if !engine.emit_bytes(c.emit, buf[:]) {
			c.stopped = true
			return false
		}
		return true
	}
	end := jq.run_value(&run, v, on_val, &cx)
	if cx.stopped {
		return .Stopped
	}
	#partial switch end {
	case .Done:    return .None
	case .Tainted: return .Tainted
	case .Halted:  return .Halted
	}
	return .Failed
}

@(test)
regression_fast_paths_deduplicate_last :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. Whole-doc fast JSON (`exec_whole`, `.Compact` & `.Pretty2`) deduplicates duplicate keys to `.Last`.
	{
		p, _ := jq.compile(`.`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single)

		for mode in ([?]engine.Fast_Json_Mode{.Compact, .Pretty2}) {
			lb := Lines_Buf{alloc = context.allocator}
			defer destroy_lines(&lb)
			res := engine.execute(&pl.contract, &dec, transmute([]u8)string(`{"k":[1,2],"k":0,"n":{"a":1,"a":2}}`), {
				eval      = eval_doc_jq_compact,
				fast_json = mode,
				emit      = {fn = lines_emit, data = &lb},
			})
			testing.expect_value(t, res.err, engine.Exec_Error.None)
			testing.expect_value(t, len(lb.lines), 1)
			testing.expect_value(t, lb.lines[0], "{\"k\":0,\"n\":{\"a\":2}}\n")
		}
	}

	// 2. Serial & coarse-parallel NDJSON fast JSON deduplicates duplicate-key records while keeping clean records fast.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		for i in 0 ..< 400 {
			if i % 25 == 0 {
				fmt.sbprintf(&sb, "{{\"id\":%d,\"a\":1,\"a\":2,\"pad\":\"record_payload_%d\"}}\n", i, i)
			} else {
				fmt.sbprintf(&sb, "{{\"id\":%d,\"a\":2,\"pad\":\"record_payload_%d\"}}\n", i, i)
			}
		}
		src := transmute([]u8)strings.to_string(sb)
		p, _ := jq.compile(`.`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)

		for r in ([?]^tape.Runner{nil, runner}) {
			dec := engine.decide(&pl.contract, json.Spec.Json, .Lines, {runner = r, input_bytes = len(src)})
			out := Byte_Sink{alloc = context.allocator}
			defer delete(out.buf)
			res := engine.execute(&pl.contract, &dec, src, {
				eval                 = eval_doc_jq_compact,
				eval_ctx_thread_safe = true,
				fast_json            = .Compact,
				runner               = r,
				coalesce_emit        = true,
				emit                 = {fn = byte_sink_emit, data = &out},
			})
			testing.expect_value(t, res.err, engine.Exec_Error.None)
			testing.expect_value(t, res.records, u64(400))
			got := string(out.buf[:])
			testing.expect(t, !strings.contains(got, `"a":1,"a":2`))
			testing.expect(t, strings.contains(got, `{"id":0,"a":2,"pad":"record_payload_0"}`))
		}
	}

	// 3. Coarse-parallel JSON array spine (`fast_json_each`) deduplicates duplicate keys inside elements.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		pad_each := (int(engine.SPINE_PARALLEL_FROM) + 399) / 400
		pad_buf := make([]u8, pad_each)
		defer delete(pad_buf)
		for &ch in pad_buf {
			ch = 'z'
		}
		strings.write_byte(&sb, '[')
		for i in 0 ..< 400 {
			if i > 0 {
				strings.write_byte(&sb, ',')
			}
			if i % 20 == 0 {
				if pad_each > 0 && i > 0 {
					fmt.sbprintf(&sb, "{{\"id\":%d,\"k\":1,\"k\":2,\"pad\":\"spine_payload_%d_%s\"}}", i, i, string(pad_buf))
				} else {
					fmt.sbprintf(&sb, "{{\"id\":%d,\"k\":1,\"k\":2,\"pad\":\"spine_payload_%d\"}}", i, i)
				}
			} else if pad_each > 0 {
				fmt.sbprintf(&sb, "{{\"id\":%d,\"k\":2,\"pad\":\"spine_payload_%d_%s\"}}", i, i, string(pad_buf))
			} else {
				fmt.sbprintf(&sb, "{{\"id\":%d,\"k\":2,\"pad\":\"spine_payload_%d\"}}", i, i)
			}
		}
		strings.write_byte(&sb, ']')
		src := transmute([]u8)strings.to_string(sb)

		p, _ := jq.compile(`.[]`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(src)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

		out := Byte_Sink{alloc = context.allocator}
		defer delete(out.buf)
		res := engine.execute(&pl.contract, &dec, src, {
			eval                 = eval_doc_jq_compact,
			eval_ctx             = p,
			eval_each            = eval_doc_jq_compact,
			eval_ctx_thread_safe = true,
			fast_json_each       = .Compact,
			runner               = runner,
			coalesce_emit        = true,
			emit                 = {fn = byte_sink_emit, data = &out},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.emitted, u64(400))
		got := string(out.buf[:])
		testing.expect(t, !strings.contains(got, `"k":1,"k":2`))
		testing.expect(t, strings.contains(got, `{"id":0,"k":2,"pad":"spine_payload_0"}`))
	}

	// 4. `Projection_Direct` deduplicates projected containers and routes duplicate-key object literals off direct path.
	{
		p, _ := jq.compile(`.a`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&pl.contract, &dec, transmute([]u8)string(`{"a":[{"x":1,"x":2},{"y":3,"y":4}]}`), {
			direct_out = .Json,
			emit       = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 1)
		testing.expect_value(t, lb.lines[0], `[{"x":2},{"y":4}]`)

		p_dup, _ := jq.compile(`{a: .x, a: .y}`)
		defer jq.destroy_program(p_dup)
		pl_dup := jq.analyze(p_dup)
		defer jq.destroy_plan(&pl_dup)
		dec_dup := engine.decide(&pl_dup.contract, json.Spec.Json, .Single)
		testing.expect(t, dec_dup.kind != .Projection_Direct)
	}

	// 5. `Conditional_Whole` respects `read.dups = .First` vs `.Last` in `eval_simple_compare_fast`.
	{
		p, _ := jq.compile(`select(.a == 1)`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		src := transmute([]u8)string(`{"a":1,"a":2}`)

		dec_last := engine.decide(&pl.contract, json.Spec.Json, .Single, {dups = .Last})
		lb_last := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_last)
		r_last := engine.execute(&pl.contract, &dec_last, src, {
			eval = eval_doc_jq_compact,
			read = {dups = .Last},
			emit = {fn = lines_emit, data = &lb_last},
		})
		testing.expect_value(t, r_last.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb_last.lines), 0)

		dec_first := engine.decide(&pl.contract, json.Spec.Json, .Single, {dups = .First})
		lb_first := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_first)
		r_first := engine.execute(&pl.contract, &dec_first, src, {
			eval = eval_doc_jq_compact,
			read = {dups = .First},
			emit = {fn = lines_emit, data = &lb_first},
		})
		testing.expect_value(t, r_first.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb_first.lines), 1)
	}
}

@(test)
regression_projection_direct_dsv_laws_and_exit_status :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	run_proj :: proc(
		t: ^testing.T,
		expr: string,
		src: string,
		spec: engine.Spec,
		framing: engine.Framing,
		out_mode: engine.Direct_Output,
		header: bool,
		read_opts := tape.Options{},
		r: ^tape.Runner = nil,
	) -> (
		string,
		engine.Exec_Result,
	) {
		prog, _ := jq.compile(expr)
		defer jq.destroy_program(prog)
		pl := jq.analyze(prog)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, spec, framing, {runner = r, input_bytes = len(src), dups = read_opts.dups})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		sink := Byte_Sink{alloc = context.allocator}
		res := engine.execute(&pl.contract, &dec, transmute([]u8)src, {
			direct_out        = out_mode,
			direct_csv_header = header,
			direct_append_nl  = true,
			coalesce_emit     = true,
			read              = read_opts,
			runner            = r,
			emit              = {fn = byte_sink_emit, data = &sink},
		})
		return string(sink.buf[:]), res
	}

	// 1. Header rules: only `.Object` emits a CSV/TSV header; `.Single`, `.Array`, and `.Stream` never do.
	{
		src := "{\"id\":1,\"msg\":\"hi\"}\n"
		o1, r1 := run_proj(t, `.id`, src, json.Spec.Json, .Lines, .Csv, true)
		defer delete(o1)
		testing.expectf(t, r1.err == .None && o1 == "1\n", "single: %v %q", r1.err, o1)

		o2, r2 := run_proj(t, `[.msg, .id]`, src, json.Spec.Json, .Lines, .Csv, true)
		defer delete(o2)
		testing.expectf(t, r2.err == .None && o2 == "hi,1\n", "array: %v %q", r2.err, o2)

		o3, r3 := run_proj(t, `.id, .msg`, src, json.Spec.Json, .Lines, .Csv, true)
		defer delete(o3)
		testing.expectf(t, r3.err == .None && o3 == "1\nhi\n", "stream csv: %v %q", r3.err, o3)

		o4, r4 := run_proj(t, `{id, m: .msg}`, src, json.Spec.Json, .Lines, .Csv, true)
		defer delete(o4)
		testing.expectf(t, r4.err == .None && o4 == "id,m\n1,hi\n", "object csv: %v %q", r4.err, o4)
	}

	// 2. `.Stream` emits field 0 before failing on lone-null field 1; lone-null `{id}` fails with no header.
	{
		o_st, r_st := run_proj(t, `.id, .msg`, "{\"id\":1,\"msg\":null}\n", json.Spec.Json, .Lines, .Csv, true)
		defer delete(o_st)
		ref_st, ok_st := r_st.write_err.(write.Refused)
		testing.expectf(t, r_st.err == .Write_Error && ok_st && ref_st.why == .No_Spelling && o_st == "1\n", "stream nul: %v %v %q", r_st.err, r_st.write_err, o_st)

		o_obj, r_obj := run_proj(t, `{id}`, "{\"id\":null}\n", json.Spec.Json, .Lines, .Csv, true)
		defer delete(o_obj)
		ref_obj, ok_obj := r_obj.write_err.(write.Refused)
		testing.expectf(t, r_obj.err == .Write_Error && ok_obj && ref_obj.why == .No_Spelling && o_obj == "", "obj nul: %v %v %q", r_obj.err, r_obj.write_err, o_obj)
	}

	// 3. Empty string quoting (CSV) vs refusal (TSV), BOM handling, and non-scalar refusal.
	{
		o_ec, r_ec := run_proj(t, `{a: .a, b: .b}`, "{\"a\":\"\",\"b\":\"x\"}\n", json.Spec.Json, .Lines, .Csv, true)
		defer delete(o_ec)
		testing.expectf(t, r_ec.err == .None && o_ec == "a,b\n\"\",x\n", "csv empty: %v %q", r_ec.err, o_ec)

		o_et, r_et := run_proj(t, `{a: .a, b: .b}`, "{\"a\":\"\",\"b\":\"x\"}\n", json.Spec.Json, .Lines, .Tsv, true)
		defer delete(o_et)
		ref_et, ok_et := r_et.write_err.(write.Refused)
		testing.expectf(t, r_et.err == .Write_Error && ok_et && ref_et.why == .No_Spelling, "tsv empty: %v %v", r_et.err, r_et.write_err)

		bom_src := "{\"a\":\"\xef\xbb\xbfhi\"}\n"
		o_bc, r_bc := run_proj(t, `.a`, bom_src, json.Spec.Json, .Lines, .Csv, false)
		defer delete(o_bc)
		testing.expectf(t, r_bc.err == .None && o_bc == "\"\xef\xbb\xbfhi\"\n", "csv bom: %v %q", r_bc.err, o_bc)

		o_bt, r_bt := run_proj(t, `.a`, bom_src, json.Spec.Json, .Lines, .Tsv, false)
		defer delete(o_bt)
		ref_bt, ok_bt := r_bt.write_err.(write.Refused)
		testing.expectf(t, r_bt.err == .Write_Error && ok_bt && ref_bt.why == .No_Spelling, "tsv bom: %v %v", r_bt.err, r_bt.write_err)

		// After header, BOM is not at byte 0 of output so TSV allows it and CSV leaves it unquoted.
		o_bh, r_bh := run_proj(t, `{a}`, bom_src, json.Spec.Json, .Lines, .Tsv, true)
		defer delete(o_bh)
		testing.expectf(t, r_bh.err == .None && o_bh == "a\n\xef\xbb\xbfhi\n", "tsv bom after header: %v %q", r_bh.err, o_bh)

		// Non-scalar cell is refused with `.Not_A_Table`.
		o_ns, r_ns := run_proj(t, `{id}`, "{\"id\":[1]}\n", json.Spec.Json, .Lines, .Csv, true)
		defer delete(o_ns)
		ref_ns, ok_ns := r_ns.write_err.(write.Refused)
		testing.expectf(t, r_ns.err == .Write_Error && ok_ns && ref_ns.why == .Not_A_Table, "non-scalar: %v %v", r_ns.err, r_ns.write_err)
	}

	// 4. `Exec_Result.has_last` / `last_falsy` tracking (serial & parallel NDJSON and parallel DSV).
	{
		o_f, r_f := run_proj(t, `.v`, "{\"v\":true}\n{\"v\":false}\n", json.Spec.Json, .Lines, .Json, false)
		defer delete(o_f)
		testing.expect(t, r_f.err == .None && r_f.has_last && r_f.last_falsy)

		o_t, r_t := run_proj(t, `.v`, "{\"v\":false}\n{\"v\":1}\n", json.Spec.Json, .Lines, .Json, false)
		defer delete(o_t)
		testing.expect(t, r_t.err == .None && r_t.has_last && !r_t.last_falsy)

		o_obj, r_obj := run_proj(t, `{v}`, "{\"v\":false}\n", json.Spec.Json, .Lines, .Csv, true)
		defer delete(o_obj)
		testing.expect(t, r_obj.err == .None && r_obj.has_last && !r_obj.last_falsy)

		// Parallel DSV: `.id, .msg` emits 2 separate lines per row, no header, and tracks `has_last`/`last_falsy`.
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "id,msg,pad\n")
		for i in 0 ..< 400 {
			fmt.sbprintf(&sb, "%d,m%d,padding_bytes_%d\n", i, i, i)
		}
		o_pd, r_pd := run_proj(t, `.id, .msg`, strings.to_string(sb), dsv.Spec.Csv, .Lines, .Csv, true, {}, runner)
		defer delete(o_pd)
		testing.expectf(t, r_pd.err == .None && r_pd.emitted == 800 && r_pd.has_last && !r_pd.last_falsy && strings.has_prefix(o_pd, "0\nm0\n1\nm1\n"),
			"par dsv stream: err=%v emit=%d has_last=%v falsy=%v", r_pd.err, r_pd.emitted, r_pd.has_last, r_pd.last_falsy)
	}
}

@(test)
regression_ndjson_write_normalizes_indent :: proc(t: ^testing.T) {
	testkit.deadline(t)
	doc, derr := engine.build(transmute([]u8)string(`[{"a":1},{"b":2}]`), json.Spec.Json)
	defer tape.destroy(&doc)
	testing.expect_value(t, derr, nil)

	wopts := write.Options{framing = .Lines, indent = 2, tab = true}

	text, _, werr := engine.write(&doc, json.Spec.Json, wopts)
	defer delete(text)
	testing.expect_value(t, werr, nil)
	testing.expect_value(t, string(text), "[{\"a\":1},{\"b\":2}]\n")

	var_buf: bytes.Buffer
	bytes.buffer_init_allocator(&var_buf, 0, 64)
	defer bytes.buffer_destroy(&var_buf)
	_, wterr := engine.write_to(bytes.buffer_to_stream(&var_buf), &doc, json.Spec.Json, wopts)
	testing.expect_value(t, wterr, nil)
	testing.expect_value(t, bytes.buffer_to_string(&var_buf), "[{\"a\":1},{\"b\":2}]\n")

	Row :: struct {
		a: int,
	}
	rows := []Row{{a = 1}, {a = 2}}
	m_out, merr := engine.marshal(&rows, json.Spec.Json, wopts)
	defer delete(m_out)
	testing.expect_value(t, merr, nil)
	testing.expect_value(t, string(m_out), "[{\"a\":1},{\"a\":2}]\n")

	bytes.buffer_reset(&var_buf)
	mterr := engine.marshal_to(bytes.buffer_to_stream(&var_buf), &rows, json.Spec.Json, wopts)
	testing.expect_value(t, mterr, nil)
	testing.expect_value(t, bytes.buffer_to_string(&var_buf), "[{\"a\":1},{\"a\":2}]\n")
}

@(test)
regression_dsv_comments_infer_and_del_escape :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. `.@comment` on CSV preserves root and per-row comments (`keep_facts` with `.None` demand + `dsv.records_scan`).
	{
		p, _ := jq.compile(`.@comment`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)

		src := transmute([]u8)string("#top note\na,b\n#row0 note\n1,2\n3,4\n")
		dec_lines := engine.decide(&pl.contract, dsv.Spec.Csv, .Lines)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&pl.contract, &dec_lines, src, {
			eval = eval_doc_jq_compact,
			eval_ctx = p,
			read = {format = tape.Dsv_Options{comment = '#'}},
			emit = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 2)
		testing.expect_value(t, lb.lines[0], "[\"row0 note\"]\n")
		testing.expect_value(t, lb.lines[1], "null\n")

		dec_single := engine.decide(&pl.contract, dsv.Spec.Csv, .Single)
		lb_s := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_s)
		res_s := engine.execute(&pl.contract, &dec_single, src, {
			eval = eval_doc_jq_compact,
			eval_ctx = p,
			read = {format = tape.Dsv_Options{comment = '#'}},
			emit = {fn = lines_emit, data = &lb_s},
		})
		testing.expect_value(t, res_s.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb_s.lines), 1)
		testing.expect_value(t, lb_s.lines[0], "[\"top note\"]\n")
	}

	// 2. `Projection_Direct` with `Dsv_Options{infer = true}` quotes typed-looking strings in CSV and refuses them in TSV.
	{
		p, _ := jq.compile(`{a, b}`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, dsv.Spec.Csv, .Lines)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		src := transmute([]u8)string("a,b\n\"1\",\"true\"\n2,false\n")
		sink := Byte_Sink{alloc = context.allocator}
		defer delete(sink.buf)
		res := engine.execute(&pl.contract, &dec, src, {
			direct_out        = .Csv,
			direct_csv_header = true,
			direct_append_nl  = true,
			read              = {format = tape.Dsv_Options{infer = true}},
			emit              = {fn = byte_sink_emit, data = &sink},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, string(sink.buf[:]), "a,b\n\"1\",\"true\"\n2,false\n")

		sink_tsv := Byte_Sink{alloc = context.allocator}
		defer delete(sink_tsv.buf)
		res_tsv := engine.execute(&pl.contract, &dec, src, {
			direct_out        = .Tsv,
			direct_csv_header = true,
			direct_append_nl  = true,
			read              = {format = tape.Dsv_Options{infer = true}},
			emit              = {fn = byte_sink_emit, data = &sink_tsv},
		})
		ref, ok := res_tsv.write_err.(write.Refused)
		testing.expectf(t, res_tsv.err == .Write_Error && ok && ref.why == .No_Spelling, "tsv infer: %v %v", res_tsv.err, res_tsv.write_err)
	}

	// 3. `Projection_Direct` escapes both literal 0x7F and `\u007f` as `\u007f` in JSON output.
	{
		p, _ := jq.compile(`.s`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Single)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		for src in ([?]string{"{\"s\":\"a\x7fb\"}", "{\"s\":\"a\\u007fb\"}"}) {
			lb := Lines_Buf{alloc = context.allocator}
			defer destroy_lines(&lb)
			res := engine.execute(&pl.contract, &dec, transmute([]u8)src, {
				direct_out = .Json,
				emit       = {fn = lines_emit, data = &lb},
			})
			testing.expect_value(t, res.err, engine.Exec_Error.None)
			testing.expect_value(t, len(lb.lines), 1)
			testing.expect_value(t, lb.lines[0], `"a\u007fb"`)
		}
	}

	// 4. Parallel DSV `Projection_Direct` respects `dups = .First` vs `.Last` on duplicate headers.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "k,k,pad\n")
		for i in 0 ..< 400 {
			fmt.sbprintf(&sb, "first_%d,last_%d,padding_bytes_%d\n", i, i, i)
		}
		src := transmute([]u8)strings.to_string(sb)
		p, _ := jq.compile(`.k`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)

		for dups, want_prefix in ([2]struct {
			d: tape.Duplicates,
			p: string,
		}{{.First, "first_0\nfirst_1\n"}, {.Last, "last_0\nlast_1\n"}}) {
			_ = want_prefix
			dec := engine.decide(&pl.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = len(src), dups = dups.d})
			sink := Byte_Sink{alloc = context.allocator}
			defer delete(sink.buf)
			res := engine.execute(&pl.contract, &dec, src, {
				direct_out       = .Raw,
				direct_append_nl = true,
				coalesce_emit    = true,
				read             = {dups = dups.d},
				runner           = runner,
				emit             = {fn = byte_sink_emit, data = &sink},
			})
			testing.expectf(t, res.err == .None && strings.has_prefix(string(sink.buf[:]), dups.p),
				"dups=%v: err=%v prefix=%q", dups.d, res.err, string(sink.buf[:min(len(sink.buf), 32)]))
		}
	}
}

@(test)
regression_dsv_1t_cond_infer_and_value_doc_facts :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. M13: CSV conditional direct-emit fast path runs single-threaded (`runner = nil`) without invoking `eval`.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "id,qty,name\n")
		for i in 0 ..< 1000 {
			qty := 8500 + (i % 1000)
			fmt.sbprintf(&sb, "%d,%d,item_%d\n", i, qty, i)
		}
		src := transmute([]u8)strings.to_string(sb)

		p, _ := jq.compile(`select(.qty | tonumber >= 9000)`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)

		dec_1t := engine.decide(&pl.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(src)})
		testing.expect_value(t, dec_1t.kind, engine.Route_Kind.Conditional_Whole)

		sink_1t := Byte_Sink{alloc = context.allocator}
		defer delete(sink_1t.buf)
		res_1t := engine.execute(&pl.contract, &dec_1t, src, {
			direct_num_pred     = {active = true, field = "qty", op = .Ge, rhs_i64 = 9000, rhs_f64 = 9000, rhs_is_int = true},
			direct_tabular_cond = true,
			direct_out          = .Csv,
			direct_csv_header   = true,
			direct_append_nl    = true,
			coalesce_emit       = true,
			emit                = {fn = byte_sink_emit, data = &sink_1t},
		})
		testing.expect_value(t, res_1t.err, engine.Exec_Error.None)
		testing.expect_value(t, res_1t.records, u64(1000))
		testing.expect(t, strings.has_prefix(string(sink_1t.buf[:]), "id,qty,name\n500,9000,item_500\n"))

		dec_mt := engine.decide(&pl.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = max(len(src), int(engine.RECORDS_PARALLEL_FROM))})
		sink_mt := Byte_Sink{alloc = context.allocator}
		defer delete(sink_mt.buf)
		res_mt := engine.execute(&pl.contract, &dec_mt, src, {
			direct_num_pred     = {active = true, field = "qty", op = .Ge, rhs_i64 = 9000, rhs_f64 = 9000, rhs_is_int = true},
			direct_tabular_cond = true,
			direct_out          = .Csv,
			direct_csv_header   = true,
			direct_append_nl    = true,
			coalesce_emit       = true,
			runner              = runner,
			emit                = {fn = byte_sink_emit, data = &sink_mt},
		})
		testing.expect_value(t, res_mt.err, engine.Exec_Error.None)
		testing.expect_value(t, string(sink_1t.buf[:]), string(sink_mt.buf[:]))
	}

	// 2. M14: CSV -> JSON with `--infer` handles numbers, bools, nulls, quoted strings, and leading zeros identically in 1T & MT.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "a,b,c,d,e\n")
		for i in 0 ..< 2000 {
			if i % 2 == 0 {
				fmt.sbprintf(&sb, "%d,true,01,\"123\",\n", i)
			} else {
				fmt.sbprintf(&sb, "-0,false,3.0,\"true\",hello\n")
			}
		}
		src := transmute([]u8)strings.to_string(sb)
		p, _ := jq.compile(`.`)
		defer jq.destroy_program(p)
		pl := jq.analyze(p)
		defer jq.destroy_plan(&pl)

		dec_1t := engine.decide(&pl.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(src)})
		sink_1t := Byte_Sink{alloc = context.allocator}
		defer delete(sink_1t.buf)
		res_1t := engine.execute(&pl.contract, &dec_1t, src, {
			fast_json     = .Compact,
			coalesce_emit = true,
			read          = {format = tape.Dsv_Options{infer = true}},
			emit          = {fn = byte_sink_emit, data = &sink_1t},
		})
		testing.expect_value(t, res_1t.err, engine.Exec_Error.None)
		testing.expect_value(t, res_1t.records, u64(2000))
		want_prefix := "{\"a\":0,\"b\":true,\"c\":\"01\",\"d\":\"123\",\"e\":null}\n{\"a\":-0,\"b\":false,\"c\":3.0,\"d\":\"true\",\"e\":\"hello\"}\n"
		testing.expectf(t, strings.has_prefix(string(sink_1t.buf[:]), want_prefix), "1T infer prefix=%q", string(sink_1t.buf[:min(len(sink_1t.buf), len(want_prefix))]))

		dec_mt := engine.decide(&pl.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = max(len(src), int(engine.RECORDS_PARALLEL_FROM))})
		sink_mt := Byte_Sink{alloc = context.allocator}
		defer delete(sink_mt.buf)
		res_mt := engine.execute(&pl.contract, &dec_mt, src, {
			eval                 = eval_doc_jq_compact,
			eval_ctx             = p,
			eval_ctx_thread_safe = true,
			fast_json            = .Compact,
			coalesce_emit        = true,
			read                 = {format = tape.Dsv_Options{infer = true}},
			runner               = runner,
			emit                 = {fn = byte_sink_emit, data = &sink_mt},
		})
		testing.expect_value(t, res_mt.err, engine.Exec_Error.None)
		testing.expect_value(t, string(sink_1t.buf[:]), string(sink_mt.buf[:]))
	}

	// 3. Repeated XML element attribute edit preserves both the new attribute and existing base attributes.
	{
		xsrc := transmute([]u8)string(`<r><e keep="a"><c>1</c></e><e keep="b"><c>2</c></e></r>`)
		xdoc, xerr := xml.build(xsrc, .Xml, {}, context.allocator)
		testing.expect(t, xerr == nil)
		defer tape.destroy_document(&xdoc)

		prog, errs := jq.compile(`(.r.e[1].&id = "3") | [.r.e[1].&id, .r.e[1].&keep, .r.e[1].c]`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		ov_val, _, ost := query.overlay_from_doc(&h, xdoc, doc_owned = false)
		testing.expect_value(t, ost, query.Status.Ok)

		run: jq.Run
		jq.run_init(&run, prog, &h, nil)
		defer jq.run_destroy(&run)

		out_buf := make([dynamic]u8, context.allocator)
		defer delete(out_buf)
		end := jq.run_value(&run, ov_val, proc(data: rawptr, v: query.Value, h: ^query.Heap) -> bool {
			buf := (^[dynamic]u8)(data)
			_ = query.write_json(h, buf, v)
			query.release(h, v)
			return true
		}, &out_buf)
		testing.expect_value(t, end, jq.Run_End.Done)
		testing.expect_value(t, string(out_buf[:]), `["3","b","2"]`)
	}

	// 4. `value_to_document` preserves overlay facts (attributes -> XML, comments -> JSON5).
	{
		jsrc := transmute([]u8)string(`{"r":{"a":1}}`)
		jdoc, jerr := json.build(jsrc, .Json, {}, context.allocator)
		testing.expect(t, jerr == nil)
		defer tape.destroy_document(&jdoc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)

		// Add attribute `.r.&x = "1"` and materialize to XML.
		p_xml, e1 := jq.compile(`.r.&x = "1"`)
		testing.expect_value(t, len(e1), 0)
		defer jq.destroy_program(p_xml)
		r_xml: jq.Run
		jq.run_init(&r_xml, p_xml, &h, nil)
		defer jq.run_destroy(&r_xml)

		ov1, _, os1 := query.overlay_from_doc(&h, jdoc, doc_owned = false)
		testing.expect_value(t, os1, query.Status.Ok)
		Cap_Val :: struct {
			v: query.Value,
		}
		cap1: Cap_Val
		end1 := jq.run_value(&r_xml, ov1, proc(data: rawptr, v: query.Value, h: ^query.Heap) -> bool {
			_ = h
			(^Cap_Val)(data).v = v
			return true
		}, &cap1)
		testing.expect_value(t, end1, jq.Run_End.Done)
		defer query.release(&h, cap1.v)

		mat_xml, merr1 := engine.value_to_document(&h, cap1.v, false, 0, nil, context.allocator)
		testing.expect(t, merr1 == nil)
		defer tape.destroy_document(&mat_xml)
		xml_bytes, _, xwerr := xml.write(&mat_xml, .Xml, {}, context.allocator)
		testing.expect(t, xwerr == nil)
		defer delete(xml_bytes)
		testing.expect_value(t, string(xml_bytes), `<r x="1"><a>1</a></r>`)

		// Add comment `.r.a.@comment = "hi"` and materialize to JSON5.
		p_j5, e2 := jq.compile(`.r.a.@comment = "hi"`)
		testing.expect_value(t, len(e2), 0)
		defer jq.destroy_program(p_j5)
		r_j5: jq.Run
		jq.run_init(&r_j5, p_j5, &h, nil)
		defer jq.run_destroy(&r_j5)

		ov2, _, os2 := query.overlay_from_doc(&h, jdoc, doc_owned = false)
		testing.expect_value(t, os2, query.Status.Ok)
		cap2: Cap_Val
		end2 := jq.run_value(&r_j5, ov2, proc(data: rawptr, v: query.Value, h: ^query.Heap) -> bool {
			_ = h
			(^Cap_Val)(data).v = v
			return true
		}, &cap2)
		testing.expect_value(t, end2, jq.Run_End.Done)
		defer query.release(&h, cap2.v)

		mat_j5, merr2 := engine.value_to_document(&h, cap2.v, false, 0, nil, context.allocator)
		testing.expect(t, merr2 == nil)
		defer tape.destroy_document(&mat_j5)
		j5_bytes, _, jwerr := json.write(&mat_j5, .Json5, {indent = 2}, context.allocator)
		testing.expect(t, jwerr == nil)
		defer delete(j5_bytes)
		testing.expectf(t, strings.contains(string(j5_bytes), "// hi"), "expected JSON5 comment, got %q", string(j5_bytes))
	}
}

@(test)
cbor_integer_key_map_overlay_to_entries_yaml_and_deterministic_cbor :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Right-aligned CBOR key decode for {"": 1, 65535: 2} through overlay (`to_entries` -> YAML and `.` -> CBOR deterministic).
	src := []u8{0xa2, 0x60, 0x01, 0x19, 0xff, 0xff, 0x02}
	cdoc, cerr := cbor.build(src, .Cbor)
	testing.expect_value(t, cerr, nil)
	defer cbor.destroy(&cdoc)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	Cap_Val :: struct { v: query.Value }
	cap_cb :: proc(data: rawptr, v: query.Value, hp: ^query.Heap) -> bool {
		_ = hp
		(^Cap_Val)(data).v = v
		return true
	}

	// 1. `to_entries` over CBOR overlay -> YAML must emit key "65535" and value 2 (never NUL bytes).
	{
		prog, perr := jq.compile(`to_entries`)
		testing.expect_value(t, len(perr), 0)
		defer jq.destroy_program(prog)
		r: jq.Run
		jq.run_init(&r, prog, &h, nil)
		defer jq.run_destroy(&r)

		ov, _, os := query.overlay_from_doc(&h, cdoc, doc_owned = false)
		testing.expect_value(t, os, query.Status.Ok)
		cap_v: Cap_Val
		testing.expect_value(t, jq.run_value(&r, ov, cap_cb, &cap_v), jq.Run_End.Done)
		defer query.release(&h, cap_v.v)

		mat, merr := engine.value_to_document(&h, cap_v.v, false, 0, nil, context.allocator)
		testing.expect_value(t, merr, nil)
		defer tape.destroy_document(&mat)
		ybytes, _, ywerr := yaml.write(&mat, .Yaml_1_2, {indent = 2}, context.allocator)
		testing.expect_value(t, ywerr, nil)
		defer delete(ybytes)
		ys := string(ybytes)
		testing.expectf(t, !strings.contains_any(ys, "\x00"), "NUL corruption in YAML output: %q", ys)
		testing.expectf(t, strings.contains(ys, "'65535'") && strings.contains(ys, "value: 2"), "unexpected YAML output: %q", ys)
	}

	// 2. Identity `.` over CBOR overlay -> `value_to_document` -> `cbor:deterministic` emits text key "65535" (`65 36 35 35 33 35`), never NULs.
	{
		prog, perr := jq.compile(`.`)
		testing.expect_value(t, len(perr), 0)
		defer jq.destroy_program(prog)
		r: jq.Run
		jq.run_init(&r, prog, &h, nil)
		defer jq.run_destroy(&r)

		ov, _, os := query.overlay_from_doc(&h, cdoc, doc_owned = false)
		testing.expect_value(t, os, query.Status.Ok)
		cap_v: Cap_Val
		testing.expect_value(t, jq.run_value(&r, ov, cap_cb, &cap_v), jq.Run_End.Done)
		defer query.release(&h, cap_v.v)

		mat, merr := engine.value_to_document(&h, cap_v.v, false, 0, nil, context.allocator)
		testing.expect_value(t, merr, nil)
		defer tape.destroy_document(&mat)
		cbytes, _, cwerr := cbor.write(&mat, .Deterministic, {}, context.allocator)
		testing.expect_value(t, cwerr, nil)
		defer delete(cbytes)
		want := []u8{0xa2, 0x60, 0x01, 0x65, '6', '5', '5', '3', '5', 0x02}
		testing.expectf(t, bytes.equal(cbytes, want), "got % x, want % x", cbytes, want)
		testing.expect_value(t, cbor.validate(cbytes, .Deterministic), nil)
	}
}

@(test)
regression_exec_preserves_read_runner :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)

	Spy :: struct {
		inner:  ^tape.Runner,
		starts: int,
	}
	spy := Spy{inner = &pool.runner}
	runner := tape.Runner{
		data    = &spy,
		threads = pool.runner.threads,
		start   = proc(data: rawptr, n: int, task: proc(arg: rawptr), arg: rawptr) {
			s := (^Spy)(data)
			s.starts += 1
			s.inner.start(s.inner.data, n, task, arg)
		},
		finish  = proc(data: rawptr) {
			s := (^Spy)(data)
			s.inner.finish(s.inner.data)
		},
	}

	// Build an NDJSON payload above `RECORDS_PARALLEL_FROM`.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 4500 {
		fmt.sbprintf(&sb, "{{\"id\":%d,\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}}\n", i)
	}
	ndjson := transmute([]u8)strings.to_string(sb)

	prog, perrs := jq.compile(`.id`)
	testing.expect_value(t, len(perrs), 0)
	defer jq.destroy_program(prog)
	plan := jq.analyze(prog)
	defer jq.destroy_plan(&plan)

	// Pass runner exclusively via `Exec_Options.read.runner` (leaving `Exec_Options.runner == nil`).
	dec := engine.decide(&plan.contract, json.Spec.Json, .Lines, {runner = &runner, input_bytes = len(ndjson)})
	testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)
	testing.expect(t, dec.parallel)

	lb := Lines_Buf{alloc = context.allocator}
	defer destroy_lines(&lb)
	res := engine.execute(&plan.contract, &dec, ndjson, {
		read = {runner = &runner},
		emit = {fn = lines_emit, data = &lb},
	})
	testing.expect_value(t, res.err, engine.Exec_Error.None)
	testing.expect_value(t, len(lb.lines), 4500)
	testing.expect(t, spy.starts > 0, "engine.execute dropped read.runner when Exec_Options.runner was nil")

	// Also verify `execute_files` inherits `opts.read.runner` without recursing inside workers.
	spy.starts = 0
	files := [2]engine.File_Input{
		{path = "a.json", src = transmute([]u8)string(`{"id":1}`), spec = json.Spec.Json, framing = .Single},
		{path = "b.json", src = transmute([]u8)string(`{"id":2}`), spec = json.Spec.Json, framing = .Single},
	}
	lb2 := Lines_Buf{alloc = context.allocator}
	defer destroy_lines(&lb2)
	fres := engine.execute_files(&plan.contract, files[:], {}, {
		read = {runner = &runner},
		emit = {fn = lines_emit, data = &lb2},
	})
	testing.expect_value(t, fres.err, engine.Exec_Error.None)
	testing.expect_value(t, len(lb2.lines), 2)
	testing.expect(t, spy.starts > 0, "engine.execute_files dropped read.runner")
}

@(test)
regression_dsv_projection_direct_fallback :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Fallback_Spy :: struct {
		calls:   int,
		los:     [dynamic]u64,
		keys_ok: bool,
	}
	fallback_eval :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
		_ = emit
		sp := (^Fallback_Spy)(ctx)
		sp.calls += 1
		append(&sp.los, meta.lo)
		// Verify rebuilt DSV row document is a real object (or array for no_header) with valid root.
		if len(doc.nodes) > 0 && (doc.nodes[0].kind == .Object || doc.nodes[0].kind == .Array) {
			if doc.nodes[0].kind == .Object {
				if _, pres := tape.member(tape.Reader{doc = doc}, tape.ROOT, "b"); pres == .Found {
					sp.keys_ok = true
				}
			} else {
				sp.keys_ok = true
			}
		}
		return .None
	}

	prog, perrs := jq.compile(`.a.x`)
	testing.expect_value(t, len(perrs), 0)
	defer jq.destroy_program(prog)
	plan := jq.analyze(prog)
	defer jq.destroy_plan(&plan)

	csv_src := transmute([]u8)string("a,b\n,1\n5,2\n,3\n")
	tsv_src := transmute([]u8)string("a\tb\n\t1\n5\t2\n\t3\n")

	// 1. CSV with `infer = true`: row 1 -> null, row 2 (`5,2` at offset 7) -> eval fallback, row 3 -> null.
	{
		dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv_src)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		spy: Fallback_Spy
		defer delete(spy.los)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)

		res := engine.execute(&plan.contract, &dec, csv_src, {
			eval     = fallback_eval,
			eval_ctx = &spy,
			read     = {format = tape.Dsv_Options{infer = true}},
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(3))
		testing.expect_value(t, spy.calls, 1)
		testing.expect(t, spy.keys_ok)
		testing.expect_value(t, len(spy.los), 1)
		testing.expect_value(t, spy.los[0], u64(7))
		testing.expect_value(t, len(lb.lines), 2)
		testing.expect_value(t, lb.lines[0], "null")
		testing.expect_value(t, lb.lines[1], "null")
	}

	// 2. CSV without `infer`: empty cells are null, non-empty string cells fall back per row with exact offsets.
	{
		all_str := transmute([]u8)string("a,b\nx,1\ny,2\nz,3\n")
		dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(all_str)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		spy: Fallback_Spy
		defer delete(spy.los)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)

		res := engine.execute(&plan.contract, &dec, all_str, {
			eval     = fallback_eval,
			eval_ctx = &spy,
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(3))
		testing.expect_value(t, spy.calls, 3)
		testing.expect(t, spy.keys_ok)
		testing.expect_value(t, len(spy.los), 3)
		testing.expect_value(t, spy.los[0], u64(4))
		testing.expect_value(t, spy.los[1], u64(8))
		testing.expect_value(t, spy.los[2], u64(12))
	}

	// 3. TSV with `infer = true` matches CSV behavior.
	{
		dec := engine.decide(&plan.contract, dsv.Spec.Tsv, .Lines, {input_bytes = len(tsv_src)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		spy: Fallback_Spy
		defer delete(spy.los)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)

		res := engine.execute(&plan.contract, &dec, tsv_src, {
			eval     = fallback_eval,
			eval_ctx = &spy,
			read     = {format = tape.Dsv_Options{infer = true}},
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(3))
		testing.expect_value(t, spy.calls, 1)
		testing.expect(t, spy.keys_ok)
		testing.expect_value(t, len(lb.lines), 2)
		testing.expect_value(t, lb.lines[0], "null")
		testing.expect_value(t, lb.lines[1], "null")
	}

	// 4. CSV with `no_header = true`: rows are arrays, so `.a.x` falls back per row via raw buffer path.
	{
		nohdr := transmute([]u8)string("1,2\n3,4\n")
		dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(nohdr)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		spy: Fallback_Spy
		defer delete(spy.los)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)

		res := engine.execute(&plan.contract, &dec, nohdr, {
			eval     = fallback_eval,
			eval_ctx = &spy,
			read     = {format = tape.Dsv_Options{no_header = true}},
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(2))
		testing.expect_value(t, spy.calls, 2)
		testing.expect(t, spy.keys_ok)
	}

	// 5. Large CSV with parallel runner (`dec.parallel = true`) and middle error row falls back cleanly without dropping tail rows.
	{
		pool: host.Pool
		testing.expect(t, host.pool_init(&pool, 2) == nil)
		defer host.pool_destroy(&pool)

		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "a,b,pad\n")
		bad_row := 3000
		bad_lo := u64(0)
		for i in 0 ..< 6000 {
			if i == bad_row {
				bad_lo = u64(strings.builder_len(sb))
				fmt.sbprintf(&sb, "5,%d,xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i)
			} else {
				fmt.sbprintf(&sb, ",%d,xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i)
			}
		}
		big_csv := transmute([]u8)strings.to_string(sb)
		testing.expect(t, len(big_csv) >= int(engine.RECORDS_PARALLEL_FROM))

		dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {runner = &pool.runner, input_bytes = len(big_csv)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)
		testing.expect(t, dec.parallel)

		spy: Fallback_Spy
		defer delete(spy.los)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)

		res := engine.execute(&plan.contract, &dec, big_csv, {
			eval     = fallback_eval,
			eval_ctx = &spy,
			runner   = &pool.runner,
			read     = {format = tape.Dsv_Options{infer = true}},
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(6000))
		testing.expect_value(t, spy.calls, 1)
		testing.expect(t, spy.keys_ok)
		testing.expect_value(t, len(spy.los), 1)
		testing.expect_value(t, spy.los[0], bad_lo)
		testing.expect_value(t, len(lb.lines), 5999)
	}
}

@(private = "file")
Fail_After_Alloc :: struct {
	backing: runtime.Allocator,
	rem:     int,
}

@(private = "file")
fail_after_alloc_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	st := (^Fail_After_Alloc)(allocator_data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if st.rem <= 0 {
			return nil, .Out_Of_Memory
		}
		st.rem -= 1
	}
	return st.backing.procedure(st.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(test)
regression_review_oom_nil_and_failing_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `value_to_document` with `mem.nil_allocator()` and failing allocator returns OOM cleanly without leaks.
	{
		// CBOR map: {"payload": h'deadbeef010203', "items": [42, "hello"]}
		cbor_raw := [?]u8{
			0xa2,
			0x67, 'p', 'a', 'y', 'l', 'o', 'a', 'd', 0x47, 0xde, 0xad, 0xbe, 0xef, 0x01, 0x02, 0x03,
			0x65, 'i', 't', 'e', 'm', 's', 0x82, 0x18, 0x2a, 0x65, 'h', 'e', 'l', 'l', 'o',
		}
		cdoc, cberr := engine.build(cbor_raw[:], cbor.Spec.Cbor)
		testing.expect_value(t, cberr, tape.Error(nil))
		defer tape.destroy(&cdoc)

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer query.heap_destroy(&h)
		obj, qst := query.document_value(&h, cdoc, owned = false)
		testing.expect_value(t, qst, query.Status.Ok)
		defer query.release(&h, obj)

		doc_nil, err_nil := engine.value_to_document(&h, obj, preserve_bytes = false, allocator = mem.nil_allocator())
		testing.expect_value(t, err_nil, write.Error(runtime.Allocator_Error.Out_Of_Memory))
		tape.destroy(&doc_nil)

		for limit in 0 ..< 16 {
			fa := Fail_After_Alloc{backing = context.allocator, rem = limit}
			falloc := runtime.Allocator{procedure = fail_after_alloc_proc, data = &fa}
			doc, err := engine.value_to_document(&h, obj, preserve_bytes = false, allocator = falloc)
			if err == nil {
				tape.destroy(&doc)
			} else {
				testing.expect_value(t, err, write.Error(runtime.Allocator_Error.Out_Of_Memory))
			}
		}
	}

	// 2. Direct projection (JSON + CSV) under failing allocator exercises `append_quoted_raw` & `buf_ensure` OOM without crash/leak.
	{
		prog, perrs := jq.compile(`{a: .a, b: .b}`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		ndjson := transmute([]u8)string("{\"a\":\"hello \\\"world\\\" 0123456789abcdefghijklmnopqrstuvwxyz\",\"b\":\"long_value_0123456789abcdefghijklmnopqrstuvwxyz\"}\n")
		csv := transmute([]u8)string("a,b\n\"hello \"\"world\"\" 0123456789abcdefghijklmnopqrstuvwxyz\",\"long_value_0123456789abcdefghijklmnopqrstuvwxyz\"\n")

		dec_j := engine.decide(&plan.contract, json.Spec.Json, .Lines, {input_bytes = len(ndjson)})
		testing.expect_value(t, dec_j.kind, engine.Route_Kind.Projection_Direct)
		dec_c := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv)})
		testing.expect_value(t, dec_c.kind, engine.Route_Kind.Projection_Direct)

		sink :: proc(_: rawptr, _: []u8) -> bool { return true }
		for limit in 0 ..< 24 {
			fa := Fail_After_Alloc{backing = context.allocator, rem = limit}
			falloc := runtime.Allocator{procedure = fail_after_alloc_proc, data = &fa}
			rj := engine.execute(&plan.contract, &dec_j, ndjson, {
				direct_out = .Json,
				allocator  = falloc,
				emit       = {fn = sink},
			})
			testing.expect(t, rj.err == .None || rj.err == .No_Memory)

			fa2 := Fail_After_Alloc{backing = context.allocator, rem = limit}
			falloc2 := runtime.Allocator{procedure = fail_after_alloc_proc, data = &fa2}
			rc := engine.execute(&plan.contract, &dec_c, csv, {
				direct_out = .Json,
				allocator  = falloc2,
				emit       = {fn = sink},
			})
			testing.expect(t, rc.err == .None || rc.err == .No_Memory)
		}
	}
}

@(test)
regression_review_dsv_53bit_int_vs_float_and_has_last :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. >53-bit integer cell vs float RHS (`9007199254740993` vs `9007199254740992.0`) falls back cleanly instead of rounding equal.
	{
		prog, perrs := jq.compile(`select((.id | tonumber) == 9007199254740992.0)`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		testing.expect(t, plan.hints.conditional.active)
		testing.expect(t, plan.hints.conditional.num_pred.active)
		testing.expect(t, !plan.hints.conditional.num_pred.rhs_is_int)

		csv := transmute([]u8)string("id,tag\n9007199254740992,exact\n9007199254740993,plus1\n")
		dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)

		Eval_Ctx :: struct {
			prog: ^jq.Program,
		}
		eval_fn :: proc(ctx: rawptr, doc: ^tape.Document, _: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			ec := (^Eval_Ctx)(ctx)
			h: query.Heap
			query.heap_init(&h, context.allocator)
			defer query.heap_destroy(&h)
			dv, vs := query.document_value(&h, doc^, owned = false)
			if vs != .Ok {
				return .Failed
			}
			defer query.release(&h, dv)
			run: jq.Run
			jq.run_init(&run, ec.prog, &h, nil)
			defer jq.run_destroy(&run)
			Ctx :: struct {
				emit: engine.Emitter,
				buf:  [dynamic]u8,
			}
			c := Ctx{emit = emit, buf = make([dynamic]u8, 0, 64, context.allocator)}
			defer delete(c.buf)
			cb :: proc(d: rawptr, v: query.Value, h: ^query.Heap) -> bool {
				cc := (^Ctx)(d)
				defer query.release(h, v)
				clear(&cc.buf)
				if query.write_json(h, &cc.buf, v, {}) != .Ok {
					return false
				}
				append(&cc.buf, '\n')
				return engine.emit_bytes(cc.emit, cc.buf[:])
			}
			end := jq.run_value(&run, dv, cb, &c)
			return .None if end == .Done else .Failed
		}

		ectx := Eval_Ctx{prog = prog}
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, csv, {
			eval          = eval_fn,
			eval_ctx      = &ectx,
			fast_json     = .Compact,
			coalesce_emit = true,
			emit          = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 1)
		testing.expect(t, strings.contains(lb.lines[0], "exact"))
		testing.expect(t, !strings.contains(lb.lines[0], "plus1"))
	}

	// 2. `has_last` / `last_falsy` tracking on `exec_dsv_fast_json_parallel`, `exec_dsv_conditional_parallel` (`direct_json`),
	//    `emit_fast_json_doc`, and `eval_serial_batch` (`fast_json`).
	{
		pool: host.Pool
		testing.expect(t, host.pool_init(&pool, 2) == nil)
		defer host.pool_destroy(&pool)

		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "id,pad\n")
		for i in 0 ..< 4500 {
			fmt.sbprintf(&sb, "%d,xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i)
		}
		big_csv := transmute([]u8)strings.to_string(sb)
		testing.expect(t, len(big_csv) >= int(engine.RECORDS_PARALLEL_FROM))

		noop_eval :: proc(_: rawptr, _: ^tape.Document, _: engine.Record_Meta, _: engine.Emitter) -> engine.Exec_Error {
			return .None
		}
		sink :: proc(_: rawptr, _: []u8) -> bool { return true }

		// 2a. `exec_dsv_fast_json_parallel`
		prog_id, perrs_id := jq.compile(`.`)
		testing.expect_value(t, len(perrs_id), 0)
		defer jq.destroy_program(prog_id)
		plan_id := jq.analyze(prog_id)
		defer jq.destroy_plan(&plan_id)

		dec_id := engine.decide(&plan_id.contract, dsv.Spec.Csv, .Lines, {runner = &pool.runner, input_bytes = len(big_csv)})
		r_fj := engine.execute(&plan_id.contract, &dec_id, big_csv, {
			eval          = noop_eval,
			runner        = &pool.runner,
			fast_json     = .Compact,
			coalesce_emit = true,
			emit          = {fn = sink},
		})
		testing.expect_value(t, r_fj.err, engine.Exec_Error.None)
		testing.expect(t, r_fj.has_last && !r_fj.last_falsy)

		// 2b. `exec_dsv_conditional_parallel` (`direct_json`)
		prog_cond, perrs_c := jq.compile(`select(.id == "1")`)
		testing.expect_value(t, len(perrs_c), 0)
		defer jq.destroy_program(prog_cond)
		plan_cond := jq.analyze(prog_cond)
		defer jq.destroy_plan(&plan_cond)

		dec_c := engine.decide(&plan_cond.contract, dsv.Spec.Csv, .Lines, {runner = &pool.runner, input_bytes = len(big_csv)})
		r_cond := engine.execute(&plan_cond.contract, &dec_c, big_csv, {
			eval          = noop_eval,
			runner        = &pool.runner,
			fast_json     = .Compact,
			coalesce_emit = true,
			emit          = {fn = sink},
		})
		testing.expect_value(t, r_cond.err, engine.Exec_Error.None)
		testing.expect_value(t, r_cond.emitted, u64(1))
		testing.expect(t, r_cond.has_last && !r_cond.last_falsy)

		// 2c. `emit_fast_json_doc` (single doc container fast_json)
		dec_whole := engine.decide(&plan_id.contract, json.Spec.Json, .Single, {})
		r_true := engine.execute(&plan_id.contract, &dec_whole, transmute([]u8)string(`{"a":1}`), {
			eval      = noop_eval,
			fast_json = .Compact,
			emit      = {fn = sink},
		})
		testing.expect(t, r_true.err == .None && r_true.has_last && !r_true.last_falsy)

		// 2d. `eval_serial_batch` (`fast_json` on NDJSON containers)
		dec_nd := engine.decide(&plan_id.contract, json.Spec.Json, .Lines, {})
		r_nd := engine.execute(&plan_id.contract, &dec_nd, transmute([]u8)string("{\"a\":1}\n[2,3]\n"), {
			eval      = noop_eval,
			fast_json = .Compact,
			emit      = {fn = sink},
		})
		testing.expect(t, r_nd.err == .None && r_nd.emitted == 2 && r_nd.has_last && !r_nd.last_falsy)
	}
}

@(test)
regression_review_nil_plan_and_iterative_explain_embeds :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `execute(nil, &dec, ...)` falls back safely for `.Conditional_Whole`, `.Projection_Direct`, `.Spine_Parallel`.
	{
		src := transmute([]u8)string(`{"x":1}`)
		noop_eval :: proc(_: rawptr, _: ^tape.Document, _: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = engine.emit_bytes(emit, transmute([]u8)string("ok\n"))
			return .None
		}
		for kind in ([3]engine.Route_Kind{.Conditional_Whole, .Projection_Direct, .Spine_Parallel}) {
			dec := engine.decide(nil, json.Spec.Json, .Single, {})
			dec.kind = kind
			lb := Lines_Buf{alloc = context.allocator}
			defer destroy_lines(&lb)
			res := engine.execute(nil, &dec, src, {
				eval = noop_eval,
				emit = {fn = lines_emit, data = &lb},
			})
			testing.expect_value(t, res.err, engine.Exec_Error.None)
			testing.expect_value(t, len(lb.lines), 1)
		}
	}

	// 2. `explain_to` formats nested `Embed_Plan_Summary` chains iteratively without native recursion.
	{
		DEPTH :: 16
		nodes: [DEPTH]query.Embed_Plan_Summary
		names: [DEPTH]string
		for i := DEPTH - 1; i >= 0; i -= 1 {
			names[i] = fmt.aprintf("lvl_%d", i)
			nodes[i] = query.Embed_Plan_Summary{
				role      = .Transform,
				lang      = .Jq,
				target    = names[i],
				src_brief = names[i],
				demand    = {mode = .Whole},
				children  = nodes[i + 1 : i + 2] if i + 1 < DEPTH else nil,
			}
		}
		defer for s in names {
			delete(s)
		}
		p := query.Plan{
			main   = {mode = .Whole},
			embeds = nodes[0:1],
		}
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		dec := engine.decide(&p, json.Spec.Json, .Single, {})
		engine.explain_to(&sb, &p, &dec)
		out := strings.to_string(sb)
		testing.expect(t, strings.contains(out, "embed [transform lvl_0]"))
		testing.expect(t, strings.contains(out, "  embed [transform lvl_1]"))
		testing.expect(t, strings.contains(out, "embed [transform lvl_15]"))
	}
}

@(test)
dsv_projection_direct_repeated_wide_column_does_not_overflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "a,b\n")
	wide := strings.repeat("x", 5000)
	defer delete(wide)
	for _ in 0 ..< 25 {
		strings.write_string(&sb, wide)
		strings.write_string(&sb, ",y\n")
	}
	csv_bytes := transmute([]u8)strings.to_string(sb)

	prog, perrs := jq.compile(`[.a, .a, .a, .a]`)
	testing.expect_value(t, len(perrs), 0)
	defer jq.destroy_program(prog)
	plan := jq.analyze(prog)
	defer jq.destroy_plan(&plan)

	dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv_bytes)})
	testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

	out_buf := make([dynamic]u8)
	defer delete(out_buf)
	append_emit :: proc(ctx: rawptr, b: []u8) -> bool {
		dst := (^[dynamic]u8)(ctx)
		append(dst, ..b)
		return true
	}
	res := engine.execute(&plan.contract, &dec, csv_bytes, {
		direct_out       = .Csv,
		direct_append_nl = true,
		coalesce_emit    = true,
		emit             = {fn = append_emit, data = &out_buf},
	})
	testing.expect_value(t, res.err, engine.Exec_Error.None)
	testing.expect_value(t, res.emitted, u64(25))
	expected_row_len := 4 * 5000 + 3 + 1
	testing.expect_value(t, len(out_buf), 25 * expected_row_len)
}
