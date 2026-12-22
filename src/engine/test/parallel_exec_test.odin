package engine_tests

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:formats/msgpack"
import "stury:formats/xml"
import "stury:host"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:testkit"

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

// Unsynchronized `eval_ctx`/`pred_ctx` without `workers.init` falls back to serial across
// `.Records_Parallel`, `.Spine_Parallel`, and `execute_files`; shared arenas for `read.scratch`
// and `allocator` are mutex-guarded.
@(test)
parallel_unsync_ctx_and_shared_scratch_tsan :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. `.Records_Parallel` decision + non-nil stateful `eval_ctx` + `workers = {}` must not race under TSan.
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

	// 2. `.Spine_Parallel` with stateful `eval_each_ctx` + `workers = {}` must not race under TSan.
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

	// 4. `execute_files` with shared non-thread-safe `mem.Arena` as `read.scratch` (and simultaneously as `allocator`)
	// on deeply nested JSON (> FRAME_DEPTH 1024) stays race-free under TSan.
	{
		prog, perrs := jq.compile(`.root.leaf`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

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

		no_op_eval :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = doc
			_ = meta
			_ = engine.emit_bytes(emit, transmute([]u8)string("ok"))
			return .None
		}

		// 4a. Distinct shared arena for `read.scratch`.
		scratch_mem := make([]u8, 256 * 1024)
		defer delete(scratch_mem)
		scratch_arena: mem.Arena
		mem.arena_init(&scratch_arena, scratch_mem)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute_files(&plan.contract, files[:], {runner = runner}, {
			eval   = no_op_eval,
			read   = {budget = {depth = 1200}, scratch = mem.arena_allocator(&scratch_arena)},
			runner = runner,
			emit   = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.emitted, u64(6))
		testing.expect(t, scratch_arena.offset > 0)

		// 4b. Same `mem.Arena` passed for both `allocator` and `read.scratch`.
		shared_mem := make([]u8, 2 * 1024 * 1024)
		defer delete(shared_mem)
		shared_arena: mem.Arena
		mem.arena_init(&shared_arena, shared_mem)
		shared_alloc := mem.arena_allocator(&shared_arena)

		lb2 := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb2)
		res2 := engine.execute_files(nil, files[:], {runner = runner}, {
			eval      = no_op_eval,
			runner    = runner,
			read      = {budget = {depth = 1200}, scratch = shared_alloc},
			allocator = shared_alloc,
			emit      = {fn = lines_emit, data = &lb2},
		})
		testing.expect_value(t, res2.err, engine.Exec_Error.None)
		testing.expect_value(t, res2.emitted, u64(6))
	}

	// 5. `execute_files` serializes cleanly under TSan when `pred_ctx` is unsynchronized,
	// even if `workers.init != nil` for `eval_ctx`.
	{
		prog, _ := jq.compile(`select(.ok == true)`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		for op in plan.contract.hints.conditional.pred_ops {
			delete(op.cmp.path, plan.contract.allocator)
		}
		delete(plan.contract.hints.conditional.pred_ops, plan.contract.allocator)
		plan.contract.hints.conditional.pred_ops = nil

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
			st.calls += 1 // non-atomic write: TSan fails immediately if concurrent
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
}

// `>256`-record batch taint guard must never replay mid-stream on batch 1+,
// and spine `.Collect` mode allows whole-doc taint fallback when 0 downstream outputs flushed.
@(test)
taint_multibatch_and_spine_collect_fallback :: proc(t: ^testing.T) {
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
			entry       = engine.entry_of_id(engine.Format_Id.Json) or_else engine.Format_Entry{},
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

	// 2. Spine `.Collect` mode: items 0..2 buffer without flushing downstream; item 3 taints;
	// because 0 downstream outputs escaped, whole-doc fallback recovers cleanly when opted in.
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
			kind     = .Spine_Parallel,
			spec     = json.Spec.Json,
			entry    = engine.entry_of_id(engine.Format_Id.Json) or_else engine.Format_Entry{},
			framing  = .Single,
			parallel = true,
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

// Spine `.Spine_Parallel` fallbacks and error handling:
// `eval_each == nil` falls back to whole-doc `opts.eval`, batch syntax errors preserve valid prefixes,
// and `.Collect` passes `doc == nil` unless `spine_collect_needs_doc` is set.
@(test)
spine_nil_eval_each_fallback_and_batch_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 2) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. `eval_each == nil` falls back to whole-doc `opts.eval`; both nil returns `.Failed`.
	{
		src := transmute([]u8)string(`{"items":[{"id":1},{"id":2},{"id":3}]}`)
		prog, _ := jq.compile(`.items[] | .id`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		dec := engine.Decision {
			kind     = .Spine_Parallel,
			spec     = json.Spec.Json,
			entry    = engine.entry_of_id(engine.Format_Id.Json) or_else engine.Format_Entry{},
			framing  = .Single,
			parallel = true,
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

		lb_fail := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_fail)
		res_fail := engine.execute(&plan.contract, &dec, src, {
			runner = runner,
			emit   = {fn = lines_emit, data = &lb_fail},
		})
		testing.expect_value(t, res_fail.err, engine.Exec_Error.Failed)
		testing.expect_value(t, len(lb_fail.lines), 0)
	}

	// 2. `.Spine_Parallel` batch with valid prefix 0..1 + syntax fault at element 2
	// preserves valid emissions before returning `.Read_Error`.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		pad_len := max(int(engine.SPINE_PARALLEL_FROM), 128)
		strings.write_string(&sb, `{"pad":"`)
		for _ in 0 ..< pad_len {
			strings.write_byte(&sb, 'a')
		}
		strings.write_string(&sb, `","items":[{"id":1},{"id":2},broken]}`)
		src := transmute([]u8)strings.to_string(sb)

		prog, _ := jq.compile(`.items[] | .id`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		dec := engine.Decision {
			kind     = .Spine_Parallel,
			spec     = json.Spec.Json,
			entry    = engine.entry_of_id(engine.Format_Id.Json) or_else engine.Format_Entry{},
			framing  = .Single,
			parallel = true,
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

	// 3. `.Collect` passes `doc == nil` (never rebuilds the whole document).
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
	}
}

// Sequential `Record_Meta.record_index` across coarse waves, accurate `res.records`
// across `skip_bad`/`Wrong_Kind`/`tainted_reran`, and `.Seq` `finish_serial_tail`.
@(test)
coarse_record_index_counts_and_seq_tail :: proc(t: ^testing.T) {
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

	// 1. `.Lines` coarse parallel with blank lines emits exact sequential `record_index` 0..N-1.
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

	// 2. `.Seq` coarse parallel: exact sequential `record_index` + `.Seq` `finish_serial_tail` advancing past `\n` to next `0x1e`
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
				return .None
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

	// 3. `.Spine_Parallel` coarse parallel (`exec_spine_coarse_parallel`) passes exact sequential `record_index` 0..M-1.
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

	// 4. `exec_direct_coarse_parallel` preserves exact `res.records` and `Wrong_Kind` `record_index` when `slot.events` is populated.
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
}

@(test)
exec_preserves_read_runner :: proc(t: ^testing.T) {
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
spine_coarse_parallel_json5_edges_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)

	// Build > 64 KiB JSON5 envelope with unquoted key, single/double/mixed quotes in the same
	// 64-byte block, escaped quotes, line comments ended by `\n`, `\r`, U+2028, U+2029,
	// block comments containing quotes/brackets, and a trailing comma.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "{\n  // header comment\n  logs: [\n")
	n_elems := 600
	pad_len := max(0, (int(engine.SPINE_PARALLEL_FROM) + n_elems - 1) / n_elems)
	pad_buf := make([]u8, pad_len, context.allocator)
	defer delete(pad_buf)
	for &ch in pad_buf { ch = ' ' }
	pad_str := string(pad_buf)
	for i in 0 ..< n_elems {
		strings.write_string(&sb, pad_str)
		switch i % 6 {
		case 0:
			// Pure single-quoted strings with embedded `"]},///*` and escaped `\'` / `\\`
			fmt.sbprintf(&sb, "    {{ id: 's-%d', msg: 'a\"]}}, // /* \\' \\\\ end' }},\n", i)
		case 1:
			// Mixed single and double quotes inside the same 64-byte block
			fmt.sbprintf(&sb, "    {{ \"id\": \"m-%d\", 'a': \"b'c\", \"d\": 'e\"f' }},\n", i)
		case 2:
			// Line comment ended by U+2028 (0xE2 0x80 0xA8) containing fake `]},`
			fmt.sbprintf(&sb, "    // u2028 ]}}, 'unclosed\xe2\x80\xa8    {{ id: 'u28-%d', v: 0x%x }},\n", i, i)
		case 3:
			// Line comment ended by U+2029 (0xE2 0x80 0xA9) and form-feed / NBSP whitespace
			fmt.sbprintf(&sb, "    // u2029 ]}}, \"unclosed\xe2\x80\xa9\x0c\xc2\xa0{{ id: 'u29-%d', v: +%d }},\n", i, i)
		case 4:
			// Block comment containing quotes and brackets
			fmt.sbprintf(&sb, "    /* 'fake' \"fake\" ]}}, */ {{ id: 'blk-%d', ok: true }},\n", i)
		case 5:
			// Pure double-quoted entry with escaped `\"`
			fmt.sbprintf(&sb, "    {{ \"id\": \"dq-%d\", \"txt\": \"x\\\"y[z]\" }},\n", i)
		}
	}
	strings.write_string(&sb, "  ],\n}\n")
	src := transmute([]u8)strings.to_string(sb)

	prog, perrs := jq.compile(`.logs[].id`)
	testing.expect_value(t, len(perrs), 0)
	defer jq.destroy_program(prog)
	plan := jq.analyze(prog, {materialize_each = true})
	defer jq.destroy_plan(&plan)

	prog_each, eerrs := jq.compile(`.id`)
	testing.expect_value(t, len(eerrs), 0)
	defer jq.destroy_program(prog_each)

	// 1T serial reference
	dec_1t := engine.decide(&plan.contract, json.Spec.Json5, .Single, {input_bytes = len(src)})
	st_1t: Jq_Eval_State
	eval_state_init(&st_1t, prog, context.allocator)
	defer eval_state_destroy(&st_1t)
	lb_1t := Lines_Buf{alloc = context.allocator}
	defer destroy_lines(&lb_1t)
	r1 := engine.execute(&plan.contract, &dec_1t, src, {
		eval     = jq_doc_eval,
		eval_ctx = &st_1t,
		emit     = {fn = lines_emit, data = &lb_1t},
	})
	testing.expect_value(t, r1.err, engine.Exec_Error.None)
	testing.expect_value(t, len(lb_1t.lines), n_elems)

	// Parallel coarse spine run
	dec_par := engine.decide(&plan.contract, json.Spec.Json5, .Single, {runner = &pool.runner, input_bytes = len(src)})
	testing.expect_value(t, dec_par.kind, engine.Route_Kind.Spine_Parallel)
	parent_each := Jq_Eval_State{prog = prog_each}
	lb_par := Lines_Buf{alloc = context.allocator}
	defer destroy_lines(&lb_par)
	rp := engine.execute(&plan.contract, &dec_par, src, {
		eval          = jq_doc_eval,
		eval_ctx      = &st_1t,
		eval_each     = jq_doc_eval,
		eval_each_ctx = &parent_each,
		workers       = {init = worker_eval_init, fini = worker_eval_fini},
		runner        = &pool.runner,
		emit          = {fn = lines_emit, data = &lb_par},
	})
	testing.expect_value(t, rp.err, engine.Exec_Error.None)
	testing.expect_value(t, rp.records, u64(n_elems))
	testing.expect_value(t, len(lb_par.lines), n_elems)
	for i in 0 ..< n_elems {
		testing.expectf(t, lb_par.lines[i] == lb_1t.lines[i], "json5 elem %d: got %q want %q", i, lb_par.lines[i], lb_1t.lines[i])
	}
}

@(test)
dsv_speculative_wave_multiline_and_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// Build a CSV exceeding `RECORDS_PARALLEL_FROM` with custom `;` delimiter, CRLF/LF,
	// escaped quotes, UTF-8, multi-line quoted cells at every stride (splitting chunk boundaries),
	// and a large multi-line cell spanning multiple chunks.
	giant := strings.repeat("nested_line\r\n", 1800)
	defer delete(giant)

	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "id;val;note\n")
	n_rows := 0
	for strings.builder_len(sb) < max(tape.PARALLEL_FROM, 256 * 1024) || n_rows < 3000 {
		if n_rows == 350 {
			fmt.sbprintf(&sb, "%d;%d;\"%s\"\r\n", n_rows, n_rows % 10, giant)
		} else if n_rows % 7 == 0 {
			fmt.sbprintf(&sb, "%d;%d;\"a\nb\r\n\"\"q\"\"_\xf0\x9f\x98\x80\"\r\n", n_rows, n_rows % 10)
		} else {
			fmt.sbprintf(&sb, "%d;%d;plain_payload_%d\n", n_rows, n_rows % 10, n_rows)
		}
		n_rows += 1
	}
	csv_src := transmute([]u8)strings.to_string(sb)

	ro_ser := tape.Options{format = tape.Dsv_Options{delimiter = ';'}}
	ro_par := tape.Options{format = tape.Dsv_Options{delimiter = ';'}, runner = runner}

	for expr in ([]string{`.`, `.id`, `select(.val == "3")`, `{id: .id, v: .val}`}) {
		prog, perrs := jq.compile(expr)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		st_ser: Jq_Eval_State
		eval_state_init(&st_ser, prog, context.allocator)
		defer eval_state_destroy(&st_ser)
		lb_ser := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_ser)
		dec_ser := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv_src)})
		r_ser := engine.execute(&plan.contract, &dec_ser, csv_src, {
			read     = ro_ser,
			eval     = jq_doc_eval,
			eval_ctx = &st_ser,
			emit     = {fn = lines_emit, data = &lb_ser},
		})
		testing.expectf(t, r_ser.err == .None, "expr %q serial err=%v", expr, r_ser.err)
		s_ser := strings.join(lb_ser.lines[:], "", context.allocator)
		defer delete(s_ser)

		dec_par := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = len(csv_src)})
		lb_par := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_par)
		parent_st: Jq_Eval_State
		eval_state_init(&parent_st, prog, context.allocator)
		defer eval_state_destroy(&parent_st)
		r_par := engine.execute(&plan.contract, &dec_par, csv_src, {
			read          = ro_par,
			eval          = jq_doc_eval,
			eval_ctx      = &parent_st,
			workers       = {init = worker_eval_init, fini = worker_eval_fini},
			runner        = runner,
			coalesce_emit = true,
			emit          = {fn = lines_emit, data = &lb_par},
		})
		testing.expectf(t, r_par.err == .None, "expr %q par err=%v", expr, r_par.err)
		testing.expectf(t, r_par.records == r_ser.records, "expr %q records %d != %d", expr, r_par.records, r_ser.records)
		testing.expectf(t, r_par.emitted == r_ser.emitted, "expr %q emitted %d != %d", expr, r_par.emitted, r_ser.emitted)
		s_par := strings.join(lb_par.lines[:], "", context.allocator)
		defer delete(s_par)
		testing.expectf(t, s_ser == s_par, "expr %q output mismatch", expr)

		if expr == "." || expr == `select(.val == "3")` {
			lb_fast := Lines_Buf{alloc = context.allocator}
			defer destroy_lines(&lb_fast)
			parent_fast: Jq_Eval_State
			eval_state_init(&parent_fast, prog, context.allocator)
			defer eval_state_destroy(&parent_fast)
			r_fast := engine.execute(&plan.contract, &dec_par, csv_src, {
				read          = ro_par,
				eval          = jq_doc_eval,
				eval_ctx      = &parent_fast,
				workers       = {init = worker_eval_init, fini = worker_eval_fini},
				runner        = runner,
				fast_json     = .Compact,
				coalesce_emit = true,
				emit          = {fn = lines_emit, data = &lb_fast},
			})
			testing.expectf(t, r_fast.err == .None, "fast_json par err=%v", r_fast.err)
			testing.expectf(t, r_fast.records == r_ser.records, "fast_json records %d != %d", r_fast.records, r_ser.records)
			testing.expectf(t, r_fast.emitted == r_ser.emitted, "fast_json emitted %d != %d", r_fast.emitted, r_ser.emitted)
			s_ser_lines := strings.join(lb_ser.lines[:], "\n", context.allocator)
			defer delete(s_ser_lines)
			s_fast := strings.join(lb_fast.lines[:], "", context.allocator)
			defer delete(s_fast)
			s_ser_nd := strings.concatenate({s_ser_lines, "\n"}, context.allocator)
			defer delete(s_ser_nd)
			testing.expect(t, s_ser_nd == s_fast, "fast_json output mismatch")
		}
	}

	// Faulty CSV with unclosed quote in the middle must match serial error & fault offset.
	plain_rel := strings.index(string(csv_src[len(csv_src) / 2:]), "plain_payload_")
	testing.expect(t, plain_rel >= 0)
	cut_off := len(csv_src) / 2 + plain_rel
	for cut_off < len(csv_src) && csv_src[cut_off - 1] != '\n' {
		cut_off += 1
	}
	bad_csv := make([]u8, cut_off + 32, context.allocator)
	defer delete(bad_csv)
	copy(bad_csv, csv_src[:cut_off])
	bad_tail := "99999;1;\"unclosed_at_mid\n"
	copy(bad_csv[cut_off:], bad_tail)
	bad_slice := bad_csv[:cut_off + len(bad_tail)]
	prog_id, _ := jq.compile(`.id`)
	defer jq.destroy_program(prog_id)
	plan_id := jq.analyze(prog_id)
	defer jq.destroy_plan(&plan_id)

	st_ser: Jq_Eval_State
	eval_state_init(&st_ser, prog_id, context.allocator)
	defer eval_state_destroy(&st_ser)
	lb_s := Lines_Buf{alloc = context.allocator}
	defer destroy_lines(&lb_s)
	dec_s := engine.decide(&plan_id.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(bad_slice)})
	rs := engine.execute(&plan_id.contract, &dec_s, bad_slice, {read = ro_ser, eval = jq_doc_eval, eval_ctx = &st_ser, emit = {fn = lines_emit, data = &lb_s}})

	lb_p := Lines_Buf{alloc = context.allocator}
	defer destroy_lines(&lb_p)
	dec_p := engine.decide(&plan_id.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = len(bad_slice)})
	parent_st: Jq_Eval_State
	eval_state_init(&parent_st, prog_id, context.allocator)
	defer eval_state_destroy(&parent_st)
	rp := engine.execute(&plan_id.contract, &dec_p, bad_slice, {
		read          = ro_par,
		eval          = jq_doc_eval,
		eval_ctx      = &parent_st,
		workers       = {init = worker_eval_init, fini = worker_eval_fini},
		runner        = runner,
		coalesce_emit = true,
		emit          = {fn = lines_emit, data = &lb_p},
	})
	testing.expect_value(t, rp.err, rs.err)
	testing.expect_value(t, rp.read_err, rs.read_err)
}

@(test)
dsv_speculative_wave_cross_16m_boundary :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	pad_block := strings.repeat("1,a,ok_payload_padding_0123456789abcdef\n", 100)
	defer delete(pad_block)
	cross_pad := strings.repeat("nested_cross_wave_line\n", 120)
	defer delete(cross_pad)

	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.builder_grow(&sb, (17 << 20))
	strings.write_string(&sb, "id,val,note\n")
	for strings.builder_len(sb) < (16 << 20) - 512 {
		strings.write_string(&sb, pad_block)
	}
	// Straddle the 16 MiB wave boundary with internal newlines both before and after `16 << 20`.
	fmt.sbprintf(&sb, "999999,hit,\"before1\nbefore2\n%s\"\n", cross_pad)
	for _ in 0 ..< 800 {
		strings.write_string(&sb, "888888,tail,ok_after_wave\n")
	}
	csv_src := transmute([]u8)strings.to_string(sb)

	Raw_Buf :: struct {
		bytes: [dynamic]u8,
	}
	raw_emit :: proc(data: rawptr, bytes: []u8) -> bool {
		rb := (^Raw_Buf)(data)
		append(&rb.bytes, ..bytes)
		return true
	}

	prog, perrs := jq.compile(`.id`)
	testing.expect_value(t, len(perrs), 0)
	defer jq.destroy_program(prog)
	plan := jq.analyze(prog)
	defer jq.destroy_plan(&plan)

	ser_buf: Raw_Buf
	ser_buf.bytes.allocator = context.allocator
	defer delete(ser_buf.bytes)
	st_ser: Jq_Eval_State
	eval_state_init(&st_ser, prog, context.allocator)
	defer eval_state_destroy(&st_ser)
	dec_ser := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv_src)})
	r_ser := engine.execute(&plan.contract, &dec_ser, csv_src, {
		eval          = jq_doc_eval,
		eval_ctx      = &st_ser,
		fast_json     = .Compact,
		coalesce_emit = true,
		emit          = {fn = raw_emit, data = &ser_buf},
	})
	testing.expect_value(t, r_ser.err, engine.Exec_Error.None)

	par_buf: Raw_Buf
	par_buf.bytes.allocator = context.allocator
	defer delete(par_buf.bytes)
	parent_st: Jq_Eval_State
	eval_state_init(&parent_st, prog, context.allocator)
	defer eval_state_destroy(&parent_st)
	stats: engine.Exec_Stats
	dec_par := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = len(csv_src)})
	r_par := engine.execute(&plan.contract, &dec_par, csv_src, {
		eval          = jq_doc_eval,
		eval_ctx      = &parent_st,
		workers       = {init = worker_eval_init, fini = worker_eval_fini},
		runner        = runner,
		fast_json     = .Compact,
		coalesce_emit = true,
		stats         = &stats,
		emit          = {fn = raw_emit, data = &par_buf},
	})
	testing.expect_value(t, r_par.err, engine.Exec_Error.None)
	testing.expect_value(t, r_par.records, r_ser.records)
	testing.expect_value(t, r_par.emitted, r_ser.emitted)
	testing.expect_value(t, stats.fallback_reason, "")
	testing.expect(t, string(par_buf.bytes[:]) == string(ser_buf.bytes[:]))
}

@(test)
incomplete_runner_falls_back_single_threaded :: proc(t: ^testing.T) {
	testkit.deadline(t)

	no_start := tape.Runner{threads = 4, finish = proc(_: rawptr) {}}
	no_finish := tape.Runner{threads = 4, start = proc(_: rawptr, _: int, _: proc(_: rawptr), _: rawptr) {}}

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

	bads := [2]tape.Runner{no_start, no_finish}
	for &bad in bads {
		dec := engine.decide(&plan.contract, json.Spec.Json, .Lines, {runner = &bad, input_bytes = len(ndjson)})
		testing.expect(t, !dec.parallel)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, ndjson, {
			runner = &bad,
			emit   = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 4500)

		// Format entry points also ignore incomplete runners safely.
		testing.expect_value(t, json.validate(transmute([]u8)string(`{"a":1}`), .Json, {runner = &bad}), nil)
		testing.expect_value(t, dsv.validate(transmute([]u8)string("a,b\n1,2\n"), .Csv, {runner = &bad}), nil)
		cbor_doc, cerr := cbor.build([]u8{0x01}, .Cbor, {runner = &bad})
		testing.expect_value(t, cerr, nil)
		tape.destroy(&cbor_doc)
		mp_doc, merr := msgpack.build([]u8{0x01}, .Msgpack, {runner = &bad})
		testing.expect_value(t, merr, nil)
		tape.destroy(&mp_doc)
		xml_doc, xerr := xml.build(transmute([]u8)string("<r/>"), .Xml, {runner = &bad})
		testing.expect_value(t, xerr, nil)
		tape.destroy(&xml_doc)
	}
}
