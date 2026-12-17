package engine_tests

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:engine"
import "stury:host"
import "stury:lang/jq"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"
import "stury:formats/xml"

@(private)
Jq_Eval_State :: struct {
	prog:       ^jq.Program,
	h:          query.Heap,
	run:        jq.Run,
	hooks:      jq.Hooks,
	hook_data:  Eval_Hook_Data,
	eval_count: int,
	alloc:      runtime.Allocator,
}

@(private)
Eval_Hook_Data :: struct {
	meta: engine.Record_Meta,
}

@(private = "file")
hook_input_filename :: proc(data: rawptr, h: ^query.Heap) -> (query.Value, query.Status) {
	hd := (^Eval_Hook_Data)(data)
	return query.text_value(h, hd.meta.file_path)
}

@(private = "file")
hook_input_line_number :: proc(data: rawptr) -> i64 {
	hd := (^Eval_Hook_Data)(data)
	return i64(hd.meta.record_index) + 1
}

@(private)
eval_state_init :: proc(st: ^Jq_Eval_State, prog: ^jq.Program, alloc := context.allocator) {
	st^ = {
		prog      = prog,
		alloc     = alloc,
	}
	query.heap_init(&st.h, alloc)
	st.hooks = {
		data              = &st.hook_data,
		input_filename    = hook_input_filename,
		input_line_number = hook_input_line_number,
	}
	jq.run_init(&st.run, prog, &st.h, nil, &st.hooks)
}

@(private)
eval_state_destroy :: proc(st: ^Jq_Eval_State) {
	jq.run_destroy(&st.run)
	query.heap_destroy(&st.h)
	st^ = {}
}

@(private)
worker_eval_init :: proc(parent_ctx: rawptr, worker_idx: int, alloc: runtime.Allocator) -> rawptr {
	_ = worker_idx
	parent := (^Jq_Eval_State)(parent_ctx)
	ws := new(Jq_Eval_State, alloc)
	eval_state_init(ws, parent.prog, alloc)
	return ws
}

@(private)
worker_eval_fini :: proc(parent_ctx: rawptr, worker_idx: int, worker_ctx: rawptr) {
	_ = parent_ctx
	_ = worker_idx
	ws := (^Jq_Eval_State)(worker_ctx)
	if ws != nil {
		alloc := ws.alloc
		eval_state_destroy(ws)
		free(ws, alloc)
	}
}

@(private)
jq_run_emit :: proc(run: ^jq.Run, h: ^query.Heap, inp: query.Value, emit: engine.Emitter, alloc: runtime.Allocator) -> engine.Exec_Error {
	Out_Bridge :: struct {
		h:     ^query.Heap,
		emit:  engine.Emitter,
		buf:   [dynamic]u8,
		err:   engine.Exec_Error,
		alloc: runtime.Allocator,
	}
	on_val :: proc(data: rawptr, v: query.Value, hp: ^query.Heap) -> bool {
		b := (^Out_Bridge)(data)
		defer query.release(hp, v)
		clear(&b.buf)
		if query.write_json(hp, &b.buf, v) != .Ok {
			if hp.tainted {
				b.err = .Tainted
			} else {
				query.clear_error(hp)
				b.err = .Write_Error
			}
			return false
		}
		if !engine.emit_bytes(b.emit, b.buf[:]) {
			b.err = .Stopped
			return false
		}
		return true
	}

	br := Out_Bridge{
		h     = h,
		emit  = emit,
		buf   = make([dynamic]u8, 0, 128, alloc),
		alloc = alloc,
	}
	defer delete(br.buf)

	end := jq.run_value(run, inp, on_val, rawptr(&br))
	if br.err != .None {
		return br.err
	}
	if h.tainted || end == .Tainted {
		return .Tainted
	}
	switch end {
	case .Done:    return .None
	case .Stopped: return .Stopped
	case .Halted:  return .Halted
	case .Failed:  return .Failed
	case .Tainted: return .Tainted
	}
	return .None
}

@(private)
jq_doc_eval :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	st := (^Jq_Eval_State)(ctx)
	st.eval_count += 1
	st.hook_data.meta = meta
	st.h.tainted = false
	query.clear_error(&st.h)

	inp, status := query.document_value(&st.h, doc^, owned = false)
	if status != .Ok {
		return .Failed
	}
	return jq_run_emit(&st.run, &st.h, inp, emit, st.alloc)
}

@(private)
jq_doc_pred :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	st := (^Jq_Eval_State)(ctx)
	st.hook_data.meta = meta
	st.h.tainted = false
	query.clear_error(&st.h)

	inp, status := query.document_value(&st.h, doc^, owned = false)
	if status != .Ok {
		return false, .Failed
	}

	Pred_Cap :: struct {
		matched: bool,
	}
	on_pred :: proc(data: rawptr, v: query.Value, h: ^query.Heap) -> bool {
		p := (^Pred_Cap)(data)
		vt := query.type_of(v)
		if vt != .Null && vt != .False && vt != .Absent {
			p.matched = true
		}
		query.release(h, v)
		return !p.matched
	}

	pc: Pred_Cap
	end := jq.run_value(&st.run, inp, on_pred, rawptr(&pc))
	if st.h.tainted || end == .Tainted {
		return false, .Tainted
	}
	switch end {
	case .Done, .Stopped: return pc.matched, .None
	case .Halted:         return false, .Halted
	case .Failed:         return false, .Failed
	case .Tainted:        return false, .Tainted
	}
	return false, .None
}

@(private)
Lines_Buf :: struct {
	lines: [dynamic]string,
	alloc: runtime.Allocator,
}

@(private)
lines_emit :: proc(data: rawptr, bytes: []u8) -> bool {
	lb := (^Lines_Buf)(data)
	append(&lb.lines, strings.clone(string(bytes), lb.alloc))
	return true
}

@(private)
destroy_lines :: proc(lb: ^Lines_Buf) {
	for s in lb.lines {
		delete(s, lb.alloc)
	}
	delete(lb.lines)
}

@(private = "file")
run_jq_engine :: proc(
	t: ^testing.T,
	jq_src: string,
	spec: engine.Spec,
	framing: engine.Framing,
	input: []u8,
	route_opts := engine.Route_Options{},
	exec_opts := engine.Exec_Options{},
) -> (
	res: engine.Exec_Result,
	dec: engine.Decision,
	lines: Lines_Buf,
) {
	prog, errs := jq.compile(jq_src)
	testing.expectf(t, len(errs) == 0, "compile %q failed: %v", jq_src, errs)
	defer jq.destroy_program(prog)

	plan := jq.analyze(prog)
	defer jq.destroy_plan(&plan)

	dec = engine.decide(&plan.contract, spec, framing, route_opts)

	st := new(Jq_Eval_State)
	eval_state_init(st, prog)
	defer {
		eval_state_destroy(st)
		free(st)
	}

	lb := new(Lines_Buf)
	lb.alloc = context.allocator
	defer free(lb)
	eopts := exec_opts
	if eopts.eval == nil {
		eopts.eval = jq_doc_eval
		eopts.eval_ctx = st
	}
	eopts.emit = engine.Emitter{fn = lines_emit, data = lb}

	res = engine.execute(&plan.contract, &dec, input, eopts)
	return res, dec, lb^
}

@(test)
exec_scan_parity_facts_and_where :: proc(t: ^testing.T) {
	testkit.deadline(t)

	json_src := transmute([]u8)string("{\n  // note on a\n  \"a\": 10,\n  \"b\": {\"x\": 20, \"ignored\": [1,2,3]},\n  \"c\": \"secret\"\n}\n")

	for q in ([?]string{
		`.a + .b.x`,
		`(.a | type), (.b | length), has("c")`,
		`[(.b.x | where.line), .b.x]`,
		`.a.@comment`,
	}) {
		ro_base := engine.Route_Options{comments_out = true, where_mode = strings.contains(q, "where")}
		r_scan, dec_scan, l_scan := run_jq_engine(t, q, json.Spec.Jsonc, .Single, json_src, ro_base)
		defer destroy_lines(&l_scan)
		testing.expect_value(t, dec_scan.kind, engine.Route_Kind.Scan)
		testing.expect_value(t, r_scan.err, engine.Exec_Error.None)

		ro_whole := ro_base
		ro_whole.force_whole = true
		r_whole, dec_whole, l_whole := run_jq_engine(t, q, json.Spec.Jsonc, .Single, json_src, ro_whole)
		defer destroy_lines(&l_whole)
		testing.expect_value(t, dec_whole.kind, engine.Route_Kind.Whole)
		testing.expect_value(t, r_whole.err, engine.Exec_Error.None)

		testing.expect_value(t, len(l_scan.lines), len(l_whole.lines))
		for i in 0 ..< len(l_scan.lines) {
			testing.expectf(t, l_scan.lines[i] == l_whole.lines[i], "query %q line %d: scan=%q != whole=%q", q, i, l_scan.lines[i], l_whole.lines[i])
		}
	}
}

@(test)
exec_taint_guard_strict_contract :: proc(t: ^testing.T) {
	testkit.deadline(t)

	src := transmute([]u8)string(`{"keep": 1, "secret": 99}`)

	// Under-demanded plan (`plan` only demands `.keep`, while evaluator reads `.keep` or `.secret`).
	prog_keep, errs1 := jq.compile(`.keep`)
	testing.expect_value(t, len(errs1), 0)
	defer jq.destroy_program(prog_keep)
	under_plan := jq.analyze(prog_keep)
	defer jq.destroy_plan(&under_plan)

	prog_emit_zero_then_secret, errs2 := jq.compile(`.secret`)
	testing.expect_value(t, len(errs2), 0)
	defer jq.destroy_program(prog_emit_zero_then_secret)

	prog_emit_one_then_secret, errs3 := jq.compile(`.keep, .secret`)
	testing.expect_value(t, len(errs3), 0)
	defer jq.destroy_program(prog_emit_one_then_secret)

	// Force `.Scan` decision using `under_plan` (single field arithmetic makes it .Scan).
	dec := engine.Decision {
		kind        = .Scan,
		spec        = json.Spec.Json,
		entry       = engine.entry_of_id(engine.Format_Id.Json) or_else engine.Format_Entry{},
		framing     = .Single,
		demand_mode = .Partial,
	}

	// 1. 0 emits before taint, opt-out rerun -> aborts cleanly with `.Tainted`, zero corrupt emissions!
	{
		st: Jq_Eval_State
		eval_state_init(&st, prog_emit_zero_then_secret)
		defer eval_state_destroy(&st)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)

		res := engine.execute(&under_plan.contract, &dec, src, {
			eval     = jq_doc_eval,
			eval_ctx = &st,
			emit     = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.Tainted)
		testing.expect(t, res.tainted)
		testing.expect_value(t, res.emitted, u64(0))
		testing.expect(t, !res.reran_whole)
		testing.expect_value(t, len(lb.lines), 0)
	}

	// 2. 1+ emits before taint EVEN with `rerun_whole_on_taint = true` -> MUST NEVER replay mid-stream!
	{
		st: Jq_Eval_State
		eval_state_init(&st, prog_emit_one_then_secret)
		defer eval_state_destroy(&st)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)

		res := engine.execute(&under_plan.contract, &dec, src, {
			eval                 = jq_doc_eval,
			eval_ctx             = &st,
			emit                 = {fn = lines_emit, data = &lb},
			rerun_whole_on_taint = true,
		})
		testing.expect_value(t, res.err, engine.Exec_Error.Tainted)
		testing.expect(t, res.tainted)
		testing.expect_value(t, res.emitted, u64(1))
		testing.expect(t, !res.reran_whole)
		testing.expect_value(t, len(lb.lines), 1)
		testing.expect_value(t, lb.lines[0], "1")
	}

	// 3. 0 emits before taint + `rerun_whole_on_taint = true` -> single whole rerun succeeds!
	{
		st: Jq_Eval_State
		eval_state_init(&st, prog_emit_zero_then_secret)
		defer eval_state_destroy(&st)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)

		res := engine.execute(&under_plan.contract, &dec, src, {
			eval                 = jq_doc_eval,
			eval_ctx             = &st,
			emit                 = {fn = lines_emit, data = &lb},
			rerun_whole_on_taint = true,
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect(t, res.reran_whole)
		testing.expect(t, !res.tainted)
		testing.expect_value(t, len(lb.lines), 1)
		testing.expect_value(t, lb.lines[0], "99")
	}
}

@(test)
exec_projection_direct_hint2_zero_eval_and_csv :: proc(t: ^testing.T) {
	testkit.deadline(t)

	json_doc := transmute([]u8)string(`{"user":{"name":"ada","age":36},"scores":[10,20,30],"flag":true}`)
	ndjson := transmute([]u8)string("{\"user\":{\"name\":\"ada\"},\"scores\":[10]}\n{\"user\":{\"name\":\"lin\"},\"scores\":[20]}\n")
	csv_doc := transmute([]u8)string("name,age\nada,36\n\"bob, jr\",40\n")

	// Zero-evaluator test (`eval == nil` proves evaluator is never invoked!) across all 4 projection shapes!
	for q in ([?]string{
		`.user.name`,
		`.user.name, .scores[0]`,
		`[.user.name, .flag]`,
		`{who: .user.name, pts: .scores[0]}`,
	}) {
		prog, perrs := jq.compile(q)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		dec := engine.decide(&plan.contract, json.Spec.Json, .Single)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		lb_direct := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_direct)
		r_direct := engine.execute(&plan.contract, &dec, json_doc, {
			eval = nil, // ZERO evaluator!
			emit = {fn = lines_emit, data = &lb_direct},
		})
		testing.expect_value(t, r_direct.err, engine.Exec_Error.None)

		_, dec_whole, lb_whole := run_jq_engine(t, q, json.Spec.Json, .Single, json_doc, {force_whole = true})
		defer destroy_lines(&lb_whole)
		testing.expect_value(t, dec_whole.kind, engine.Route_Kind.Whole)
		testing.expect_value(t, len(lb_direct.lines), len(lb_whole.lines))
		for i in 0 ..< len(lb_direct.lines) {
			testing.expectf(t, lb_direct.lines[i] == lb_whole.lines[i], "proj %q line %d: %q != %q", q, i, lb_direct.lines[i], lb_whole.lines[i])
		}
	}

	// Framed NDJSON + CSV zero-evaluator projection & CSV output with header + quoting!
	{
		prog, perrs := jq.compile(`{n: .user.name, s: .scores[0]}`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Lines)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, ndjson, {
			eval = nil,
			emit = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 2)
		testing.expect_value(t, lb.lines[0], `{"n":"ada","s":10}`)
		testing.expect_value(t, lb.lines[1], `{"n":"lin","s":20}`)
	}
	{
		prog, perrs := jq.compile(`{who: .name, years: .age}`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, csv_doc, {
			eval              = nil,
			direct_out        = .Csv,
			direct_csv_header = true,
			emit              = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 3)
		testing.expect_value(t, lb.lines[0], "who,years")
		testing.expect_value(t, lb.lines[1], "ada,36")
		testing.expect_value(t, lb.lines[2], `"bob, jr",40`)
	}
	{
		// TSV direct output escaping tabs & backslashes without invoking evaluator.
		tsv_doc := transmute([]u8)string("name\tmsg\nada\thi\\\\there\n")
		prog, perrs := jq.compile(`{who: .name, note: .msg}`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, dsv.Spec.Tsv, .Lines)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, tsv_doc, {
			eval              = nil,
			direct_out        = .Tsv,
			direct_csv_header = true,
			emit              = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb.lines), 2)
		testing.expect_value(t, lb.lines[0], "who\tnote")
		testing.expect_value(t, lb.lines[1], "ada\thi\\\\there")
	}

	// Wrong_Kind fallback when `eval != nil` vs `.Failed` when `eval == nil`.
	{
		bad_shape := transmute([]u8)string(`{"a":5}`)
		prog, _ := jq.compile(`.a.b`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Single)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		r_no_eval := engine.execute(&plan.contract, &dec, bad_shape, {
			eval = nil,
			emit = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, r_no_eval.err, engine.Exec_Error.Failed)

		r_with_eval, _, l_eval := run_jq_engine(t, `.a.b`, json.Spec.Json, .Single, bad_shape)
		defer destroy_lines(&l_eval)
		testing.expect_value(t, r_with_eval.err, engine.Exec_Error.Failed)
	}
}

@(test)
exec_conditional_whole_hint3_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ndjson := transmute([]u8)string(
		"{\"status\":\"ok\",\"id\":1,\"payload\":[1,2]}\n" +
		"{\"status\":\"skip\",\"id\":2,\"payload\":[3,4]}\n" +
		"{\"status\":\"ok\",\"id\":3,\"payload\":[5,6]}\n",
	)
	csv_with_comments_and_bad := transmute([]u8)string(
		"# initial comment\n" +
		"status,qty\n" +
		"\"unclosed,999\n" +
		"ok,9500\n" +
		"skip,9999\n" +
		"ok,100\n",
	)

	// 1. Simple compare (`select(.status == "ok")`): `pred_eval == nil` works natively, and `eval` is called ONLY on matched rows!
	{
		prog, perrs := jq.compile(`select(.status == "ok")`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Lines)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)

		st: Jq_Eval_State
		eval_state_init(&st, prog)
		defer eval_state_destroy(&st)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)

		res := engine.execute(&plan.contract, &dec, ndjson, {
			eval      = jq_doc_eval,
			eval_ctx  = &st,
			pred_eval = nil,
			emit      = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(3))
		testing.expect_value(t, st.eval_count, 2) // skipped record #2!
		testing.expect_value(t, len(lb.lines), 2)
		testing.expect_value(t, lb.lines[0], `{"status":"ok","id":1,"payload":[1,2]}`)
		testing.expect_value(t, lb.lines[1], `{"status":"ok","id":3,"payload":[5,6]}`)

		// Parity with forced whole.
		_, _, l_whole := run_jq_engine(t, `select(.status == "ok")`, json.Spec.Json, .Lines, ndjson, {force_whole = true})
		defer destroy_lines(&l_whole)
		testing.expect_value(t, len(l_whole.lines), len(lb.lines))
		for i in 0 ..< len(lb.lines) {
			testing.expect_value(t, lb.lines[i], l_whole.lines[i])
		}
	}

	// 2. General predicate (`select(.qty | tonumber >= 9000)`) over CSV with `#` comments AND broken row #0!
	{
		prog, perrs := jq.compile(`select(.qty | tonumber >= 9000)`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)

		// Extract predicate-only program for `pred_eval` (or compile `.qty | tonumber >= 9000`!).
		pred_prog, pperrs := jq.compile(`.qty | tonumber >= 9000`)
		testing.expect_value(t, len(pperrs), 0)
		defer jq.destroy_program(pred_prog)

		eval_st, pred_st: Jq_Eval_State
		eval_state_init(&eval_st, prog)
		defer eval_state_destroy(&eval_st)
		eval_state_init(&pred_st, pred_prog)
		defer eval_state_destroy(&pred_st)

		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&plan.contract, &dec, csv_with_comments_and_bad, {
			eval      = jq_doc_eval,
			eval_ctx  = &eval_st,
			pred_eval = jq_doc_pred,
			pred_ctx  = &pred_st,
			skip_bad  = true,
			read      = {format = tape.Dsv_Options{comment = '#'}},
			emit      = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.bad_records, u64(1))
		testing.expect_value(t, eval_st.eval_count, 2) // row 3 (`ok,100`) filtered out!
		testing.expect_value(t, len(lb.lines), 2)
		testing.expect_value(t, lb.lines[0], `{"status":"ok","qty":"9500"}`)
		testing.expect_value(t, lb.lines[1], `{"status":"skip","qty":"9999"}`)
	}

	// 3. Single document Simple_Compare on `.Null` vs `.Wrong_Kind` matches jq `.Whole`.
	{
		null_doc := transmute([]u8)string(`{"a":null}`)
		res_cond, _, l_cond := run_jq_engine(t, `select(.a.b == null)`, json.Spec.Json, .Single, null_doc)
		defer destroy_lines(&l_cond)
		res_whole, _, l_whole := run_jq_engine(t, `select(.a.b == null)`, json.Spec.Json, .Single, null_doc, {force_whole = true})
		defer destroy_lines(&l_whole)
		testing.expect_value(t, res_cond.err, res_whole.err)
		testing.expect_value(t, len(l_cond.lines), len(l_whole.lines))
		testing.expect_value(t, l_cond.lines[0], l_whole.lines[0])
	}

	// 4. Parallel NDJSON `Conditional_Whole` (`select(.status == 503)`) matches 1T serial byte-for-byte
	//    across multiple chunks with both `fast_json` and worker-eval + `skip_bad`.
	{
		pool: host.Pool
		testing.expect(t, host.pool_init(&pool, 4) == nil)
		defer host.pool_destroy(&pool)
		runner := &pool.runner

		sb := strings.builder_make(0, 320 * 1024)
		defer strings.builder_destroy(&sb)
		for i in 0 ..< 4000 {
			if i == 1234 || i == 2777 {
				strings.write_string(&sb, "{broken json\n")
				continue
			}
			st_code := 503 if (i % 13) == 0 else 200
			fmt.sbprintf(&sb, "{{\"id\":%d,\"status\":%d,\"msg\":\"event-%d-payload-padding-for-multi-chunk\"}}\n", i, st_code, i)
		}
		big := transmute([]u8)strings.to_string(sb)

		prog, perrs := jq.compile(`select(.status == 503)`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		dec_1t := engine.decide(&plan.contract, json.Spec.Json, .Lines, {input_bytes = len(big)})
		dec_4t := engine.decide(&plan.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(big)})
		testing.expect_value(t, dec_1t.kind, engine.Route_Kind.Conditional_Whole)
		testing.expect_value(t, dec_1t.parallel, false)
		testing.expect_value(t, dec_4t.kind, engine.Route_Kind.Conditional_Whole)
		testing.expect_value(t, dec_4t.parallel, true)

		st_s: Jq_Eval_State
		eval_state_init(&st_s, prog)
		defer eval_state_destroy(&st_s)
		out_1t, out_4t_fast, out_4t_eval: Byte_Sink
		defer { delete(out_1t.buf); delete(out_4t_fast.buf); delete(out_4t_eval.buf) }

		res_1t := engine.execute(&plan.contract, &dec_1t, big, {
			eval          = jq_doc_eval_nl,
			eval_ctx      = &st_s,
			fast_json     = .None,
			coalesce_emit = true,
			skip_bad      = true,
			emit          = {fn = byte_sink_emit, data = &out_1t},
		})
		testing.expect_value(t, res_1t.err, engine.Exec_Error.None)
		testing.expect_value(t, res_1t.bad_records, u64(2))

		workers := engine.Worker_Hooks{
			init = proc(parent: rawptr, _: int, alloc: runtime.Allocator) -> rawptr {
				s, _ := new(Jq_Eval_State, alloc)
				eval_state_init(s, (^jq.Program)(parent), alloc)
				return s
			},
			fini = proc(_: rawptr, _: int, w: rawptr) {
				s := (^Jq_Eval_State)(w)
				a := s.h.allocator
				eval_state_destroy(s)
				free(s, a)
			},
		}

		res_4t_fast := engine.execute(&plan.contract, &dec_4t, big, {
			eval          = jq_doc_eval_nl,
			eval_ctx      = prog,
			workers       = workers,
			runner        = runner,
			fast_json     = .Compact,
			coalesce_emit = true,
			skip_bad      = true,
			emit          = {fn = byte_sink_emit, data = &out_4t_fast},
		})
		testing.expect_value(t, res_4t_fast.err, engine.Exec_Error.None)
		testing.expect_value(t, res_4t_fast.bad_records, res_1t.bad_records)
		testing.expect_value(t, res_4t_fast.records, res_1t.records)
		testing.expect_value(t, res_4t_fast.emitted, res_1t.emitted)
		testing.expect_value(t, string(out_4t_fast.buf[:]), string(out_1t.buf[:]))

		res_4t_eval := engine.execute(&plan.contract, &dec_4t, big, {
			eval          = jq_doc_eval_nl,
			eval_ctx      = prog,
			workers       = workers,
			runner        = runner,
			fast_json     = .None,
			coalesce_emit = true,
			skip_bad      = true,
			emit          = {fn = byte_sink_emit, data = &out_4t_eval},
		})
		testing.expect_value(t, res_4t_eval.err, engine.Exec_Error.None)
		testing.expect_value(t, res_4t_eval.bad_records, res_1t.bad_records)
		testing.expect_value(t, res_4t_eval.records, res_1t.records)
		testing.expect_value(t, res_4t_eval.emitted, res_1t.emitted)
		testing.expect_value(t, string(out_4t_eval.buf[:]), string(out_1t.buf[:]))
	}
}

@(test)
exec_records_serial_parallel_skip_bad_and_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// Build 120 NDJSON records to test parallel ordering across threads + serial parity.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 120 {
		fmt.sbprintf(&sb, "{{\"id\":%d,\"v\":%d}}\n", i, i * 3 + 1)
	}
	big_ndjson := transmute([]u8)strings.to_string(sb)

	wh := engine.Worker_Hooks{init = worker_eval_init, fini = worker_eval_fini}
	r_par, dec_par, l_par := run_jq_engine(
		t,
		`.id * 1000 + .v`,
		json.Spec.Json,
		.Lines,
		big_ndjson,
		{runner = runner, input_bytes = max(len(big_ndjson), int(engine.RECORDS_PARALLEL_FROM))},
		{runner = runner, workers = wh},
	)
	defer destroy_lines(&l_par)
	testing.expect_value(t, dec_par.kind, engine.Route_Kind.Records_Parallel)
	testing.expect_value(t, r_par.err, engine.Exec_Error.None)
	testing.expect_value(t, r_par.records, u64(120))
	testing.expect_value(t, len(l_par.lines), 120)

	r_ser, dec_ser, l_ser := run_jq_engine(t, `.id * 1000 + .v`, json.Spec.Json, .Lines, big_ndjson)
	defer destroy_lines(&l_ser)
	testing.expect_value(t, dec_ser.kind, engine.Route_Kind.Records_Serial)
	testing.expect_value(t, r_ser.err, engine.Exec_Error.None)
	for i in 0 ..< 120 {
		testing.expect_value(t, l_par.lines[i], l_ser.lines[i])
	}

	// RFC 7464 JSON `.Seq` and CBOR `.Concatenated`.
	seq_bytes := []u8{0x1E, '{', '"', 'x', '"', ':', '1', '}', '\n', 0x1E, '{', '"', 'x', '"', ':', '2', '}', '\n'}
	r_seq, d_seq, l_seq := run_jq_engine(t, `.x + 10`, json.Spec.Json, .Seq, seq_bytes, {runner = runner, input_bytes = len(seq_bytes)}, {runner = runner, workers = wh})
	defer destroy_lines(&l_seq)
	testing.expect_value(t, r_seq.err, engine.Exec_Error.None)
	_ = d_seq
	testing.expect_value(t, len(l_seq.lines), 2)
	testing.expect_value(t, l_seq.lines[0], "11")
	testing.expect_value(t, l_seq.lines[1], "12")

	cbor_seq := []u8{0xA1, 0x61, 'x', 0x05, 0xA1, 0x61, 'x', 0x09}
	r_cbor, _, l_cbor := run_jq_engine(t, `.x * 2`, cbor.Spec.Cbor, .Concatenated, cbor_seq)
	defer destroy_lines(&l_cbor)
	testing.expect_value(t, r_cbor.err, engine.Exec_Error.None)
	testing.expect_value(t, len(l_cbor.lines), 2)
	testing.expect_value(t, l_cbor.lines[0], "10")
	testing.expect_value(t, l_cbor.lines[1], "18")

	// Quarantine callback + `skip_bad` on malformed middle NDJSON line.
	bad_ndjson := transmute([]u8)string("{\"x\":1}\n{broken\n{\"x\":2}\n")
	seen_bad := 0
	on_bad :: proc(ctx: rawptr, bad: tape.Bad_Record) -> bool {
		cnt := (^int)(ctx)
		cnt^ += 1
		return len(bad.text) > 0
	}
	r_skip, _, l_skip := run_jq_engine(t, `.x`, json.Spec.Json, .Lines, bad_ndjson, {}, {skip_bad = true, on_bad_record = on_bad, bad_ctx = &seen_bad})
	defer destroy_lines(&l_skip)
	testing.expect_value(t, r_skip.err, engine.Exec_Error.None)
	testing.expect_value(t, r_skip.bad_records, u64(1))
	testing.expect_value(t, seen_bad, 1)
	testing.expect_value(t, len(l_skip.lines), 2)
	testing.expect_value(t, l_skip.lines[0], "1")
	testing.expect_value(t, l_skip.lines[1], "2")

	// Without `skip_bad`, aborts cleanly with `.Read_Error`.
	r_fail, _, l_fail := run_jq_engine(t, `.x`, json.Spec.Json, .Lines, bad_ndjson)
	defer destroy_lines(&l_fail)
	testing.expect_value(t, r_fail.err, engine.Exec_Error.Read_Error)
	testing.expect(t, r_fail.read_err != nil)

	// Per-record `Budget` enforcement (`steps = 2` fails nested record).
	deep_ndjson := transmute([]u8)string("{\"a\":{\"b\":{\"c\":{\"d\":1}}}}\n")
	r_bud, _, l_bud := run_jq_engine(t, `.a`, json.Spec.Json, .Lines, deep_ndjson, {}, {read = {budget = {steps = 2}}})
	defer destroy_lines(&l_bud)
	testing.expect_value(t, r_bud.err, engine.Exec_Error.Read_Error)
	testing.expect(t, r_bud.read_err != nil)
}

@(test)
exec_spine_parallel_hint1_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	pad_each := (int(engine.SPINE_PARALLEL_FROM) + 39) / 40
	pad_buf := make([]u8, pad_each)
	defer delete(pad_buf)
	for &ch in pad_buf {
		ch = 'p'
	}
	strings.write_string(&sb, `{"items":[`)
	for i in 0 ..< 40 {
		if i > 0 {
			strings.write_byte(&sb, ',')
		}
		if pad_each > 0 {
			fmt.sbprintf(&sb, "{{\"id\":%d,\"val\":%d,\"p\":\"%s\"}}", i, i + 10, string(pad_buf))
		} else {
			fmt.sbprintf(&sb, "{{\"id\":%d,\"val\":%d}}", i, i + 10)
		}
	}
	strings.write_string(&sb, `]}`)
	doc_bytes := transmute([]u8)strings.to_string(sb)

	// 1. `.Stream` Hint 1 (`items[] | .id`): parallel element split preserves strict element order vs `.Whole`.
	{
		prog_full, e1 := jq.compile(`.items[] | .id * 3`)
		testing.expect_value(t, len(e1), 0)
		defer jq.destroy_program(prog_full)
		plan := jq.analyze(prog_full)
		defer jq.destroy_plan(&plan)

		prog_each, e2 := jq.compile(`.id * 3`)
		testing.expect_value(t, len(e2), 0)
		defer jq.destroy_program(prog_each)

		dec := engine.decide(&plan.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(doc_bytes)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

		each_st, full_st: Jq_Eval_State
		eval_state_init(&each_st, prog_each)
		defer eval_state_destroy(&each_st)
		eval_state_init(&full_st, prog_full)
		defer eval_state_destroy(&full_st)

		lb_sp := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_sp)
		res_sp := engine.execute(&plan.contract, &dec, doc_bytes, {
			eval          = jq_doc_eval,
			eval_ctx      = &full_st,
			eval_each     = jq_doc_eval,
			eval_each_ctx = &each_st,
			workers       = {init = worker_eval_init, fini = worker_eval_fini},
			runner        = runner,
			emit          = {fn = lines_emit, data = &lb_sp},
		})
		testing.expect_value(t, res_sp.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb_sp.lines), 40)

		_, _, lb_w := run_jq_engine(t, `.items[] | .id * 3`, json.Spec.Json, .Single, doc_bytes, {force_whole = true})
		defer destroy_lines(&lb_w)
		testing.expect_value(t, len(lb_sp.lines), len(lb_w.lines))
		for i in 0 ..< len(lb_sp.lines) {
			testing.expect_value(t, lb_sp.lines[i], lb_w.lines[i])
		}
	}

	// 2. `.Collect` Hint 1 (`[.items[] | .val] | add`) via `spine_collect` tail combiner!
	{
		prog_full, e1 := jq.compile(`[.items[] | .val] | add`)
		testing.expect_value(t, len(e1), 0)
		defer jq.destroy_program(prog_full)
		plan := jq.analyze(prog_full)
		defer jq.destroy_plan(&plan)

		prog_each, e2 := jq.compile(`.val`)
		testing.expect_value(t, len(e2), 0)
		defer jq.destroy_program(prog_each)

		dec := engine.decide(&plan.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(doc_bytes)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

		collect_add :: proc(ctx: rawptr, doc: ^tape.Document, item_outputs: [][]u8, emit: engine.Emitter) -> engine.Exec_Error {
			_ = ctx
			_ = doc
			// Build JSON array from collected item bytes and run `add` via jq!
			ab := strings.builder_make()
			defer strings.builder_destroy(&ab)
			strings.write_byte(&ab, '[')
			for item, idx in item_outputs {
				if idx > 0 {
					strings.write_byte(&ab, ',')
				}
				strings.write_bytes(&ab, item)
			}
			strings.write_byte(&ab, ']')

			adoc, berr := json.build(transmute([]u8)strings.to_string(ab), .Json)
			if berr != nil {
				return .Read_Error
			}
			defer tape.destroy(&adoc)

			p_add, _ := jq.compile(`add`)
			defer jq.destroy_program(p_add)
			ast: Jq_Eval_State
			eval_state_init(&ast, p_add)
			defer eval_state_destroy(&ast)
			return jq_doc_eval(&ast, &adoc, {}, emit)
		}

		each_st, full_st: Jq_Eval_State
		eval_state_init(&each_st, prog_each)
		defer eval_state_destroy(&each_st)
		eval_state_init(&full_st, prog_full)
		defer eval_state_destroy(&full_st)

		lb_col := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_col)
		res_col := engine.execute(&plan.contract, &dec, doc_bytes, {
			eval          = jq_doc_eval,
			eval_ctx      = &full_st,
			eval_each     = jq_doc_eval,
			eval_each_ctx = &each_st,
			spine_collect = collect_add,
			workers       = {init = worker_eval_init, fini = worker_eval_fini},
			runner        = runner,
			emit          = {fn = lines_emit, data = &lb_col},
		})
		testing.expect_value(t, res_col.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb_col.lines), 1)
		testing.expect_value(t, lb_col.lines[0], "1180")
	}

	// 3. Hint 1 fallback when `prefix` resolves to non-array matches `.Whole` error parity cleanly.
	{
		bad_arr := transmute([]u8)string(`{"items": 123}`)
		r_sp, dec_sp, l_sp := run_jq_engine(t, `.items[] | .id`, json.Spec.Json, .Single, bad_arr, {runner = runner, input_bytes = len(bad_arr)}, {runner = runner})
		defer destroy_lines(&l_sp)
		_ = dec_sp
		r_wh, _, l_wh := run_jq_engine(t, `.items[] | .id`, json.Spec.Json, .Single, bad_arr, {force_whole = true})
		defer destroy_lines(&l_wh)
		testing.expect_value(t, r_sp.err, r_wh.err)
		testing.expect_value(t, r_sp.err, engine.Exec_Error.Failed)
	}
}

@(test)
exec_spine_parallel_hint1_reduce_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	reduce_items_with_jq :: proc(reduce_expr: string, item_outputs: [][]u8, emit: engine.Emitter) -> engine.Exec_Error {
		ab := strings.builder_make()
		defer strings.builder_destroy(&ab)
		strings.write_byte(&ab, '[')
		for item, idx in item_outputs {
			if idx > 0 {
				strings.write_byte(&ab, ',')
			}
			strings.write_bytes(&ab, item)
		}
		strings.write_byte(&ab, ']')

		adoc, berr := json.build(transmute([]u8)strings.to_string(ab), .Json)
		if berr != nil {
			return .Read_Error
		}
		defer tape.destroy(&adoc)

		p_red, errs := jq.compile(reduce_expr)
		if len(errs) != 0 {
			return .Failed
		}
		defer jq.destroy_program(p_red)
		st: Jq_Eval_State
		eval_state_init(&st, p_red)
		defer eval_state_destroy(&st)
		return jq_doc_eval(&st, &adoc, {}, emit)
	}

	reduce_sum_cb :: proc(_: rawptr, _: ^tape.Document, item_outputs: [][]u8, emit: engine.Emitter) -> engine.Exec_Error {
		return reduce_items_with_jq(`reduce .[] as $x (0; . + $x)`, item_outputs, emit)
	}
	reduce_ordered_cb :: proc(_: rawptr, _: ^tape.Document, item_outputs: [][]u8, emit: engine.Emitter) -> engine.Exec_Error {
		return reduce_items_with_jq(`reduce .[] as $x (0; (. * 7 + $x) % 1000003)`, item_outputs, emit)
	}

	// Build both a small JSON document (batch path) and a large JSON document (>= 4 KiB coarse 3-wave SIMD path).
	sb_small := strings.builder_make()
	defer strings.builder_destroy(&sb_small)
	strings.write_string(&sb_small, `{"items":[`)
	for i in 0 ..< 40 {
		if i > 0 {
			strings.write_byte(&sb_small, ',')
		}
		fmt.sbprintf(&sb_small, "{{\"id\":%d,\"pad\":\"x\"}}", i)
	}
	strings.write_string(&sb_small, `]}`)
	small_bytes := transmute([]u8)strings.to_string(sb_small)

	min_big := max(int(engine.SPINE_PARALLEL_FROM), 32 * 1024)
	sb_big := strings.builder_make()
	defer strings.builder_destroy(&sb_big)
	strings.write_string(&sb_big, `{"items":[`)
	for i := 0; strings.builder_len(sb_big) < min_big || i < 400; i += 1 {
		if i > 0 {
			strings.write_byte(&sb_big, ',')
		}
		fmt.sbprintf(&sb_big, "{{\"id\":%d,\"payload\":\"row_%d_padding_0123456789abcdef\"}}", i, i)
	}
	strings.write_string(&sb_big, `]}`)
	big_bytes := transmute([]u8)strings.to_string(sb_big)

	prog_sum, e1 := jq.compile(`reduce .items[] as $x (0; . + $x.id)`)
	testing.expect_value(t, len(e1), 0)
	defer jq.destroy_program(prog_sum)
	plan_sum := jq.analyze(prog_sum)
	defer jq.destroy_plan(&plan_sum)
	testing.expect_value(t, plan_sum.hints.split.kind, query.Split_Kind.Reduce)

	prog_each, e2 := jq.compile(`.id`)
	testing.expect_value(t, len(e2), 0)
	defer jq.destroy_program(prog_each)

	each_st, full_st: Jq_Eval_State
	eval_state_init(&each_st, prog_each)
	defer eval_state_destroy(&each_st)
	eval_state_init(&full_st, prog_sum)
	defer eval_state_destroy(&full_st)

	// 1. Small & large JSON (`reduce .items[] as $x (0; . + $x.id)`) route through `.Spine_Parallel` and match `.Whole`.
	for input in ([?][]u8{small_bytes, big_bytes}) {
		dec := engine.decide(&plan_sum.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = max(len(input), int(engine.SPINE_PARALLEL_FROM))})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

		lb_sp := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_sp)
		res_sp := engine.execute(&plan_sum.contract, &dec, input, {
			eval          = jq_doc_eval,
			eval_ctx      = &full_st,
			eval_each     = jq_doc_eval,
			eval_each_ctx = &each_st,
			spine_collect = reduce_sum_cb,
			workers       = {init = worker_eval_init, fini = worker_eval_fini},
			runner        = runner,
			emit          = {fn = lines_emit, data = &lb_sp},
		})
		testing.expect_value(t, res_sp.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb_sp.lines), 1)

		_, _, lb_w := run_jq_engine(t, `reduce .items[] as $x (0; . + $x.id)`, json.Spec.Json, .Single, input, {force_whole = true})
		defer destroy_lines(&lb_w)
		testing.expect_value(t, len(lb_w.lines), 1)
		testing.expect_value(t, lb_sp.lines[0], lb_w.lines[0])
	}

	// 2. Order-sensitive non-associative reduce on large JSON preserves exact single-thread determinism.
	{
		q_ord := `reduce .items[] as $x (0; (. * 7 + $x.id) % 1000003)`
		prog_ord, eo := jq.compile(q_ord)
		testing.expect_value(t, len(eo), 0)
		defer jq.destroy_program(prog_ord)
		plan_ord := jq.analyze(prog_ord)
		defer jq.destroy_plan(&plan_ord)
		testing.expect_value(t, plan_ord.hints.split.kind, query.Split_Kind.Reduce)

		ord_full_st: Jq_Eval_State
		eval_state_init(&ord_full_st, prog_ord)
		defer eval_state_destroy(&ord_full_st)

		dec := engine.decide(&plan_ord.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(big_bytes)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

		lb_sp := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_sp)
		res_sp := engine.execute(&plan_ord.contract, &dec, big_bytes, {
			eval          = jq_doc_eval,
			eval_ctx      = &ord_full_st,
			eval_each     = jq_doc_eval,
			eval_each_ctx = &each_st,
			spine_collect = reduce_ordered_cb,
			workers       = {init = worker_eval_init, fini = worker_eval_fini},
			runner        = runner,
			emit          = {fn = lines_emit, data = &lb_sp},
		})
		testing.expect_value(t, res_sp.err, engine.Exec_Error.None)

		_, _, lb_w := run_jq_engine(t, q_ord, json.Spec.Json, .Single, big_bytes, {force_whole = true})
		defer destroy_lines(&lb_w)
		testing.expect_value(t, len(lb_sp.lines), 1)
		testing.expect_value(t, lb_sp.lines[0], lb_w.lines[0])
	}

	// 3. Empty array returns init (`0`), non-array matches `.Whole` error, and nil `spine_reduce` falls back cleanly.
	{
		empty_arr := transmute([]u8)string(`{"items":[]}`)
		dec := engine.decide(&plan_sum.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = max(len(empty_arr), int(engine.SPINE_PARALLEL_FROM))})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

		lb_empty := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_empty)
		r_empty := engine.execute(&plan_sum.contract, &dec, empty_arr, {
			eval          = jq_doc_eval,
			eval_ctx      = &full_st,
			eval_each     = jq_doc_eval,
			eval_each_ctx = &each_st,
			spine_collect = reduce_sum_cb,
			workers       = {init = worker_eval_init, fini = worker_eval_fini},
			runner        = runner,
			emit          = {fn = lines_emit, data = &lb_empty},
		})
		testing.expect_value(t, r_empty.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb_empty.lines), 1)
		testing.expect_value(t, lb_empty.lines[0], "0")

		bad_arr := transmute([]u8)string(`{"items":123}`)
		dec_bad := engine.decide(&plan_sum.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(bad_arr)})
		lb_bad := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_bad)
		r_bad := engine.execute(&plan_sum.contract, &dec_bad, bad_arr, {
			eval          = jq_doc_eval,
			eval_ctx      = &full_st,
			eval_each     = jq_doc_eval,
			eval_each_ctx = &each_st,
			spine_collect = reduce_sum_cb,
			workers       = {init = worker_eval_init, fini = worker_eval_fini},
			runner        = runner,
			emit          = {fn = lines_emit, data = &lb_bad},
		})
		testing.expect_value(t, r_bad.err, engine.Exec_Error.Failed)

		// Without `spine_reduce`/`spine_collect`, engine falls back cleanly to `opts.eval` and matches `780`.
		dec_fb := engine.decide(&plan_sum.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(small_bytes)})
		lb_fb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_fb)
		r_fb := engine.execute(&plan_sum.contract, &dec_fb, small_bytes, {
			eval          = jq_doc_eval,
			eval_ctx      = &full_st,
			eval_each     = jq_doc_eval,
			eval_each_ctx = &each_st,
			runner        = runner,
			emit          = {fn = lines_emit, data = &lb_fb},
		})
		testing.expect_value(t, r_fb.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lb_fb.lines), 1)
		testing.expect_value(t, lb_fb.lines[0], "780")
	}
}

@(test)
exec_files_parallel_order_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	prog, perrs := jq.compile(`input_filename + ":" + .v`)
	// Note: using `input_filename` would mark `.Serial.Position`, so test parallel fan-out with pure `.id + ":" + .v` AND test serial multi-file with `input_filename`!
	jq.destroy_program(prog)
	testing.expect_value(t, len(perrs), 0)

	// 1. Parallel across 6 heterogeneous files (JSON, JSONC, CSV, NDJSON, CBOR): strict deterministic output order!
	prog_par, ep := jq.compile(`[.name, .val]`)
	testing.expect_value(t, len(ep), 0)
	defer jq.destroy_program(prog_par)
	plan_par := jq.analyze(prog_par)
	defer jq.destroy_plan(&plan_par)

	files := [?]engine.File_Input {
		{"f0.json", transmute([]u8)string(`{"name":"a","val":1}`), json.Spec.Json, .Single},
		{"f1.jsonc", transmute([]u8)string("// c\n{\"name\":\"b\",\"val\":2}"), json.Spec.Jsonc, .Single},
		{"f2.csv", transmute([]u8)string("name,val\nc,3\nd,4\n"), dsv.Spec.Csv, .Lines},
		{"f3.ndjson", transmute([]u8)string("{\"name\":\"e\",\"val\":5}\n"), json.Spec.Json, .Lines},
		{"f4.cbor", []u8{0xA2, 0x64, 'n', 'a', 'm', 'e', 0x61, 'f', 0x63, 'v', 'a', 'l', 0x06}, cbor.Spec.Cbor, .Single},
		{"f5.xml", transmute([]u8)string(`<root><name>g</name><val>7</val></root>`), xml.Spec.Xml, .Single},
	}

	st_par: Jq_Eval_State
	eval_state_init(&st_par, prog_par)
	defer eval_state_destroy(&st_par)

	lb_par := Lines_Buf{alloc = context.allocator}
	defer destroy_lines(&lb_par)
	res_par := engine.execute_files(
		&plan_par.contract,
		files[:],
		{runner = runner},
		{
			eval     = jq_doc_eval,
			eval_ctx = &st_par,
			workers  = {init = worker_eval_init, fini = worker_eval_fini},
			runner   = runner,
			emit     = {fn = lines_emit, data = &lb_par},
		},
	)
	testing.expect_value(t, res_par.err, engine.Exec_Error.None)

	lb_ser := Lines_Buf{alloc = context.allocator}
	defer destroy_lines(&lb_ser)
	res_ser := engine.execute_files(
		&plan_par.contract,
		files[:],
		{},
		{
			eval     = jq_doc_eval,
			eval_ctx = &st_par,
			emit     = {fn = lines_emit, data = &lb_ser},
		},
	)
	testing.expect_value(t, res_ser.err, engine.Exec_Error.None)
	testing.expect_value(t, len(lb_par.lines), len(lb_ser.lines))
	for i in 0 ..< len(lb_par.lines) {
		testing.expect_value(t, lb_par.lines[i], lb_ser.lines[i])
	}

	// 2. Deterministic first-error order when middle file is malformed.
	bad_files := [?]engine.File_Input {
		{"ok.json", transmute([]u8)string(`{"name":"ok","val":1}`), json.Spec.Json, .Single},
		{"bad.json", transmute([]u8)string(`{broken`), json.Spec.Json, .Single},
		{"after.json", transmute([]u8)string(`{"name":"after","val":2}`), json.Spec.Json, .Single},
	}
	lb_bad := Lines_Buf{alloc = context.allocator}
	defer destroy_lines(&lb_bad)
	res_bad := engine.execute_files(
		&plan_par.contract,
		bad_files[:],
		{runner = runner},
		{
			eval     = jq_doc_eval,
			eval_ctx = &st_par,
			workers  = {init = worker_eval_init, fini = worker_eval_fini},
			runner   = runner,
			emit     = {fn = lines_emit, data = &lb_bad},
		},
	)
	testing.expect_value(t, res_bad.err, engine.Exec_Error.Read_Error)
	testing.expect_value(t, len(lb_bad.lines), 1)
	testing.expect_value(t, lb_bad.lines[0], `["ok",1]`)
}

@(test)
exec_coarse_parallel_paths_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	min_bytes := max(int(engine.RECORDS_PARALLEL_FROM), int(engine.SPINE_PARALLEL_FROM), 32 * 1024)

	// 1. `exec_direct_coarse_parallel` on large NDJSON (`.Emit_Slice`, `.Wrong_Kind` fallback via `null`, and error parity).
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		for idx := 0; strings.builder_len(sb) < min_bytes || idx < 400; idx += 1 {
			if idx == 150 {
				strings.write_string(&sb, "{\"v\":null,\"pad\":\"zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz\"}\n")
			} else {
				fmt.sbprintf(&sb, "{{\"v\":{{\"x\":%d}},\"pad\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}\n", idx)
			}
		}
		nd := transmute([]u8)strings.to_string(sb)

		r_par, d_par, l_par := run_jq_engine(
			t,
			`.v.x`,
			json.Spec.Json,
			.Lines,
			nd,
			{runner = runner, input_bytes = len(nd)},
			{runner = runner, coalesce_emit = true, direct_append_nl = true},
		)
		defer destroy_lines(&l_par)
		testing.expect_value(t, d_par.kind, engine.Route_Kind.Projection_Direct)
		testing.expect(t, d_par.parallel)
		testing.expect_value(t, r_par.err, engine.Exec_Error.None)

		r_ser, _, l_ser := run_jq_engine(t, `.v.x`, json.Spec.Json, .Lines, nd)
		defer destroy_lines(&l_ser)
		testing.expect_value(t, r_ser.err, engine.Exec_Error.None)

		par_cat := strings.concatenate(l_par.lines[:])
		defer delete(par_cat)
		ser_cat := make_joined_lines(l_ser.lines[:])
		defer delete(ser_cat)
		testing.expect_value(t, par_cat, ser_cat)

		// Non-object `.v` (number `1`) also preserves `.Failed` parity between coarse parallel and serial.
		sb_bad := strings.builder_make()
		defer strings.builder_destroy(&sb_bad)
		for idx := 0; strings.builder_len(sb_bad) < min_bytes || idx < 400; idx += 1 {
			if idx == 150 {
				strings.write_string(&sb_bad, "{\"v\":1,\"pad\":\"zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz\"}\n")
			} else {
				fmt.sbprintf(&sb_bad, "{{\"v\":{{\"x\":%d}},\"pad\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}\n", idx)
			}
		}
		nd_bad := transmute([]u8)strings.to_string(sb_bad)
		rp_b, _, lp_b := run_jq_engine(t, `.v.x`, json.Spec.Json, .Lines, nd_bad, {runner = runner, input_bytes = len(nd_bad)}, {runner = runner, coalesce_emit = true, direct_append_nl = true})
		defer destroy_lines(&lp_b)
		rs_b, _, ls_b := run_jq_engine(t, `.v.x`, json.Spec.Json, .Lines, nd_bad)
		defer destroy_lines(&ls_b)
		testing.expect_value(t, rp_b.err, engine.Exec_Error.Failed)
		testing.expect_value(t, rs_b.err, engine.Exec_Error.Failed)
	}

	// 2. `exec_records_coarse_parallel` on large NDJSON (`.Compact` fast_json + general evaluator + non-canonical fallback).
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		for idx := 0; strings.builder_len(sb) < min_bytes || idx < 400; idx += 1 {
			if idx == 77 {
				strings.write_string(&sb, "{\"s\":\"a\\/b\\u0041\",\"n\":77}\n")
			} else {
				fmt.sbprintf(&sb, "{{\"s\":\"row_%d_payload_0123456789abcdef\",\"n\":%d}}\n", idx, idx)
			}
		}
		nd := transmute([]u8)strings.to_string(sb)

		prog, perrs := jq.compile(`.`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		st: Jq_Eval_State
		eval_state_init(&st, prog)
		defer eval_state_destroy(&st)

		dec_par := engine.decide(&plan.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(nd)})
		testing.expect_value(t, dec_par.kind, engine.Route_Kind.Records_Parallel)

		acc_par := strings.builder_make()
		defer strings.builder_destroy(&acc_par)
		res_par := engine.execute(&plan.contract, &dec_par, nd, {
			eval          = jq_doc_eval_nl,
			eval_ctx      = &st,
			workers       = {init = worker_eval_init, fini = worker_eval_fini},
			runner        = runner,
			fast_json     = .Compact,
			coalesce_emit = true,
			emit          = {fn = sb_emit, data = &acc_par},
		})
		testing.expect_value(t, res_par.err, engine.Exec_Error.None)

		dec_ser := engine.decide(&plan.contract, json.Spec.Json, .Lines)
		acc_ser := strings.builder_make()
		defer strings.builder_destroy(&acc_ser)
		res_ser := engine.execute(&plan.contract, &dec_ser, nd, {
			eval     = jq_doc_eval_nl,
			eval_ctx = &st,
			emit     = {fn = sb_emit, data = &acc_ser},
		})
		testing.expect_value(t, res_ser.err, engine.Exec_Error.None)
		testing.expect_value(t, strings.to_string(acc_par), strings.to_string(acc_ser))
	}

	// 3. `exec_spine_coarse_parallel`: `.Stream` (quoted string crossing chunk boundary + `.Pretty2`), `.Collect` compact, and `.Length` with `eval_each_count`.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"items":[`)
		for idx := 0; strings.builder_len(sb) < min_bytes || idx < 450; idx += 1 {
			if idx > 0 {
				strings.write_byte(&sb, ',')
			}
			fmt.sbprintf(&sb, "{{\"id\":%d,\"msg\":\"alpha beta gamma_%d\"}}", idx, idx)
		}
		// Add a trailing long quoted string right before closing `]` so `close_chunk.entry_quoted == true` can occur.
		strings.write_string(&sb, `,{"id":999999,"msg":"`)
		for _ in 0 ..< 4096 {
			strings.write_byte(&sb, 'q')
		}
		strings.write_string(&sb, `"}]}`)
		doc_bytes := transmute([]u8)strings.to_string(sb)

		// 3a. `.Stream` `.Compact` identity (`fast_json_each = .Compact` + `coalesce_emit`)
		{
			p_full, _ := jq.compile(`.items[]`)
			defer jq.destroy_program(p_full)
			pl := jq.analyze(p_full, {materialize_each = true})
			defer jq.destroy_plan(&pl)
			p_id, _ := jq.compile(`.`)
			defer jq.destroy_program(p_id)

			st_full, st_each: Jq_Eval_State
			eval_state_init(&st_full, p_full)
			defer eval_state_destroy(&st_full)
			eval_state_init(&st_each, p_id)
			defer eval_state_destroy(&st_each)

			dec := engine.decide(&pl.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(doc_bytes)})
			testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

			acc_s := strings.builder_make()
			defer strings.builder_destroy(&acc_s)
			r_s := engine.execute(&pl.contract, &dec, doc_bytes, {
				eval           = jq_doc_eval_nl,
				eval_ctx       = &st_full,
				eval_each      = jq_doc_eval_nl,
				eval_each_ctx  = &st_each,
				workers        = {init = worker_eval_init, fini = worker_eval_fini},
				runner         = runner,
				fast_json_each = .Compact,
				coalesce_emit  = true,
				emit           = {fn = sb_emit, data = &acc_s},
			})
			testing.expect_value(t, r_s.err, engine.Exec_Error.None)

			_, _, l_w := run_jq_engine(t, `.items[]`, json.Spec.Json, .Single, doc_bytes, {force_whole = true})
			defer destroy_lines(&l_w)
			want_s := make_joined_lines(l_w.lines[:])
			defer delete(want_s)
			testing.expect_value(t, strings.to_string(acc_s), want_s)
		}

		// 3b. `.Collect` compact (`[.items[] | {id}]` -> `spine_collect_compact = true`)
		{
			p_full, _ := jq.compile(`.items | map({id})`)
			defer jq.destroy_program(p_full)
			pl := jq.analyze(p_full, {materialize_each = true})
			defer jq.destroy_plan(&pl)

			p_each := p_full^
			p_each.body = pl.each_body

			st_full, st_each: Jq_Eval_State
			eval_state_init(&st_full, p_full)
			defer eval_state_destroy(&st_full)
			eval_state_init(&st_each, &p_each)
			defer eval_state_destroy(&st_each)

			dec := engine.decide(&pl.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(doc_bytes)})
			testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

			acc_c := strings.builder_make()
			defer strings.builder_destroy(&acc_c)
			r_c := engine.execute(&pl.contract, &dec, doc_bytes, {
				eval                  = jq_doc_eval_nl,
				eval_ctx              = &st_full,
				eval_each             = jq_doc_eval,
				eval_each_ctx         = &st_each,
				workers               = {init = worker_eval_init, fini = worker_eval_fini},
				runner                = runner,
				spine_collect_compact = true,
				emit                  = {fn = sb_emit, data = &acc_c},
			})
			testing.expect_value(t, r_c.err, engine.Exec_Error.None)

			_, _, l_w := run_jq_engine(t, `.items | map({id})`, json.Spec.Json, .Single, doc_bytes, {force_whole = true})
			defer destroy_lines(&l_w)
			want := fmt.aprintf("%s\n", l_w.lines[0])
			defer delete(want)
			testing.expect_value(t, strings.to_string(acc_c), want)
		}

		// 3c. `.Length` with `eval_each_count` + `emit_spine_length`
		{
			p_full, _ := jq.compile(`[.items[].msg | splits(" +")] | length`)
			defer jq.destroy_program(p_full)
			pl := jq.analyze(p_full, {materialize_each = true})
			defer jq.destroy_plan(&pl)

			p_each := p_full^
			p_each.body = pl.each_body

			st_full, st_each: Jq_Eval_State
			eval_state_init(&st_full, p_full)
			defer eval_state_destroy(&st_full)
			eval_state_init(&st_each, &p_each)
			defer eval_state_destroy(&st_each)

			dec := engine.decide(&pl.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(doc_bytes)})
			testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)

			count_each :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (u64, engine.Exec_Error) {
				_ = meta
				st := (^Jq_Eval_State)(ctx)
				st.h.tainted = false
				query.clear_error(&st.h)
				inp, s := query.document_value(&st.h, doc^, owned = false)
				if s != .Ok {
					return 0, .Failed
				}
				c, end := jq.run_count(&st.run, inp)
				if st.h.tainted || end == .Tainted {
					return 0, .Tainted
				}
				if end != .Done {
					return 0, .Failed
				}
				return c, .None
			}
			lb_cnt := Lines_Buf{alloc = context.allocator}
			defer destroy_lines(&lb_cnt)
			r_cnt := engine.execute(&pl.contract, &dec, doc_bytes, {
				eval              = jq_doc_eval,
				eval_ctx          = &st_full,
				eval_each         = jq_doc_eval,
				eval_each_ctx     = &st_each,
				eval_each_count   = count_each,
				emit_spine_length = emit_spine_total,
				workers           = {init = worker_eval_init, fini = worker_eval_fini},
				runner            = runner,
				emit              = {fn = lines_emit, data = &lb_cnt},
			})
			testing.expect_value(t, r_cnt.err, engine.Exec_Error.None)

			_, _, lb_w := run_jq_engine(t, `[.items[].msg | splits(" +")] | length`, json.Spec.Json, .Single, doc_bytes, {force_whole = true})
			defer destroy_lines(&lb_w)
			testing.expect_value(t, len(lb_cnt.lines), 1)
			testing.expect_value(t, lb_cnt.lines[0], lb_w.lines[0])
		}
	}
}

@(private = "file")
make_joined_lines :: proc(lines: []string) -> string {
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for l in lines {
		strings.write_string(&sb, l)
		strings.write_byte(&sb, '\n')
	}
	return strings.clone(strings.to_string(sb))
}

@(private = "file")
jq_doc_eval_nl :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	Emit_NL :: struct {
		inner: engine.Emitter,
		buf:   [dynamic]u8,
	}
	nl_fn :: proc(d: rawptr, bytes: []u8) -> bool {
		en := (^Emit_NL)(d)
		clear(&en.buf)
		append(&en.buf, ..bytes)
		append(&en.buf, '\n')
		return engine.emit_bytes(en.inner, en.buf[:])
	}
	en := Emit_NL{inner = emit, buf = make([dynamic]u8, 0, 128, context.allocator)}
	defer delete(en.buf)
	return jq_doc_eval(ctx, doc, meta, engine.Emitter{fn = nl_fn, data = &en})
}

@(test)
exec_direct_raw_simd_waves_and_zero_copy_spine :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 2) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. Direct `.Raw` output on single doc, NDJSON serial, and NDJSON parallel (strings, escapes, scalars, missing, long >64B).
	{
		long_plain := "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_tail"
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		expected := strings.builder_make()
		defer strings.builder_destroy(&expected)
		for i in 0 ..< 1600 {
			switch i % 4 {
			case 0:
				fmt.sbprintf(&sb, "{{\"v\":\"%s_%d\",\"n\":%d}}\n", long_plain, i, i)
				fmt.sbprintf(&expected, "%s_%d\n", long_plain, i)
			case 1:
				fmt.sbprintf(&sb, "{{\"v\":\"line1\\n\\\"quoted\\\"\\t%s_%d\",\"n\":%d}}\n", long_plain, i, i)
				fmt.sbprintf(&expected, "line1\n\"quoted\"\t%s_%d\n", long_plain, i)
			case 2:
				fmt.sbprintf(&sb, "{{\"v\":%d,\"n\":%d}}\n", i * 3, i)
				fmt.sbprintf(&expected, "%d\n", i * 3)
			case 3:
				fmt.sbprintf(&sb, "{{\"n\":%d,\"pad\":\"%s\"}}\n", i, long_plain)
				strings.write_string(&expected, "null\n")
			}
		}
		nd := transmute([]u8)strings.to_string(sb)
		want := strings.to_string(expected)

		prog, perrs := jq.compile(`.v`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		pl := jq.analyze(prog)
		defer jq.destroy_plan(&pl)

		// Serial direct `.Raw`
		dec_s := engine.decide(&pl.contract, json.Spec.Json, .Lines, {input_bytes = len(nd)})
		testing.expect_value(t, dec_s.kind, engine.Route_Kind.Projection_Direct)
		out_s := strings.builder_make()
		defer strings.builder_destroy(&out_s)
		rs := engine.execute(&pl.contract, &dec_s, nd, {
			direct_out       = .Raw,
			direct_append_nl = true,
			emit             = {fn = sb_emit, data = &out_s},
		})
		testing.expect_value(t, rs.err, engine.Exec_Error.None)
		testing.expect_value(t, rs.records, u64(1600))
		testing.expect_value(t, strings.to_string(out_s), want)

		// Parallel wave-bounded direct `.Raw`
		dec_p := engine.decide(&pl.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(nd)})
		testing.expect_value(t, dec_p.kind, engine.Route_Kind.Projection_Direct)
		testing.expect(t, dec_p.parallel)
		out_p := strings.builder_make()
		defer strings.builder_destroy(&out_p)
		rp := engine.execute(&pl.contract, &dec_p, nd, {
			runner           = runner,
			direct_out       = .Raw,
			direct_append_nl = true,
			coalesce_emit    = true,
			emit             = {fn = sb_emit, data = &out_p},
		})
		testing.expect_value(t, rp.err, engine.Exec_Error.None)
		testing.expect_value(t, rp.records, u64(1600))
		testing.expect_value(t, strings.to_string(out_p), want)

		// CSV + TSV SIMD escaping on >64B strings with commas, quotes, tabs, newlines
		prog_obj, oerrs := jq.compile(`{v: .v, n: .n}`)
		testing.expect_value(t, len(oerrs), 0)
		defer jq.destroy_program(prog_obj)
		pl_obj := jq.analyze(prog_obj)
		defer jq.destroy_plan(&pl_obj)
		dec_csv := engine.decide(&pl_obj.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(nd)})
		out_csv := strings.builder_make()
		defer strings.builder_destroy(&out_csv)
		rcsv := engine.execute(&pl_obj.contract, &dec_csv, nd, {
			runner            = runner,
			direct_out        = .Csv,
			direct_csv_header = true,
			direct_append_nl  = true,
			coalesce_emit     = true,
			emit              = {fn = sb_emit, data = &out_csv},
		})
		testing.expect_value(t, rcsv.err, engine.Exec_Error.None)
		testing.expect_value(t, rcsv.records, u64(1600))
		testing.expect(t, strings.has_prefix(strings.to_string(out_csv), "v,n\n"))
		testing.expect(t, strings.contains(strings.to_string(out_csv), "\"\"quoted\"\""))

		out_tsv := strings.builder_make()
		defer strings.builder_destroy(&out_tsv)
		rtsv := engine.execute(&pl_obj.contract, &dec_csv, nd, {
			runner           = runner,
			direct_out       = .Tsv,
			direct_append_nl = true,
			coalesce_emit    = true,
			emit             = {fn = sb_emit, data = &out_tsv},
		})
		testing.expect_value(t, rtsv.err, engine.Exec_Error.None)
		testing.expect(t, strings.contains(strings.to_string(out_tsv), "\\t"))
	}

	// 2. Coarse parallel records without pass-1 (`need_record_index = false`) + wave streaming across > 2*threads chunks.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		n_recs := 2000
		for i in 0 ..< n_recs {
			fmt.sbprintf(&sb, "{{\"id\":%d,\"payload\":\"wave_stream_padding_0123456789_0123456789_0123456789_%d\"}}\n", i, i)
		}
		nd := transmute([]u8)strings.to_string(sb)

		prog, perrs := jq.compile(`.id + 1`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog)
		pl := jq.analyze(prog)
		defer jq.destroy_plan(&pl)
		dec := engine.decide(&pl.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(nd)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Records_Parallel)

		st: Jq_Eval_State
		eval_state_init(&st, prog)
		defer eval_state_destroy(&st)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&pl.contract, &dec, nd, {
			eval              = jq_doc_eval,
			eval_ctx          = &st,
			workers           = {init = worker_eval_init, fini = worker_eval_fini},
			runner            = runner,
			need_record_index = false,
			emit              = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(n_recs))
		testing.expect_value(t, len(lb.lines), n_recs)
		testing.expect_value(t, lb.lines[0], "1")
		testing.expect_value(t, lb.lines[n_recs - 1], fmt.tprintf("%d", n_recs))
	}

	// 3. Zero-copy spine parallel over compact scalar array `[0,1,2,...]` (no trailing ws before comma) + trailing comma fault fallback.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '[')
		n_elems := 12_000
		pad_spaces := max(0, (int(engine.SPINE_PARALLEL_FROM) + n_elems - 1) / n_elems)
		sp_buf := make([]u8, pad_spaces)
		defer delete(sp_buf)
		for &ch in sp_buf {
			ch = ' '
		}
		for i in 0 ..< n_elems {
			if i > 0 {
				strings.write_byte(&sb, ',')
			}
			if pad_spaces > 0 {
				strings.write_bytes(&sb, sp_buf)
			}
			fmt.sbprintf(&sb, "%d", i)
		}
		strings.write_byte(&sb, ']')
		arr := transmute([]u8)strings.to_string(sb)

		prog_full, perrs := jq.compile(`.[] | . + 10`)
		testing.expect_value(t, len(perrs), 0)
		defer jq.destroy_program(prog_full)
		pl := jq.analyze(prog_full, {materialize_each = true})
		defer jq.destroy_plan(&pl)
		prog_each, eerrs := jq.compile(`. + 10`)
		testing.expect_value(t, len(eerrs), 0)
		defer jq.destroy_program(prog_each)

		st_full, st_each: Jq_Eval_State
		eval_state_init(&st_full, prog_full)
		eval_state_init(&st_each, prog_each)
		defer eval_state_destroy(&st_full)
		defer eval_state_destroy(&st_each)

		dec := engine.decide(&pl.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(arr)})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)
		lb := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb)
		res := engine.execute(&pl.contract, &dec, arr, {
			eval          = jq_doc_eval,
			eval_ctx      = &st_full,
			eval_each     = jq_doc_eval,
			eval_each_ctx = &st_each,
			workers       = {init = worker_eval_init, fini = worker_eval_fini},
			runner        = runner,
			emit          = {fn = lines_emit, data = &lb},
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(n_elems))
		testing.expect_value(t, len(lb.lines), n_elems)
		testing.expect_value(t, lb.lines[0], "10")
		testing.expect_value(t, lb.lines[n_elems - 1], fmt.tprintf("%d", n_elems - 1 + 10))

		// Malformed double-comma inside a later chunk must report `.Read_Error`, never silently succeed.
		bad_arr := make([]u8, len(arr) + 1)
		defer delete(bad_arr)
		mid := len(arr) / 2
		for mid < len(arr) && arr[mid] != ',' {
			mid += 1
		}
		copy(bad_arr[:mid + 1], arr[:mid + 1])
		bad_arr[mid + 1] = ','
		copy(bad_arr[mid + 2:], arr[mid + 1:])
		lb_bad := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_bad)
		r_bad := engine.execute(&pl.contract, &dec, bad_arr, {
			eval          = jq_doc_eval,
			eval_ctx      = &st_full,
			eval_each     = jq_doc_eval,
			eval_each_ctx = &st_each,
			workers       = {init = worker_eval_init, fini = worker_eval_fini},
			runner        = runner,
			emit          = {fn = lines_emit, data = &lb_bad},
		})
		testing.expect_value(t, r_bad.err, engine.Exec_Error.Read_Error)
	}

	// 4. Multi-wave streaming (> 6 MiB payload, 2+ waves) across direct, records, and spine coarse parallel paths.
	{
		pad_bytes := make([]u8, 28 * 1024)
		defer delete(pad_bytes)
		for &c in pad_bytes {
			c = 'p'
		}
		pad := string(pad_bytes)
		n_recs := 240 // ~6.7 MiB total -> crosses COARSE_WAVE_BYTES * 1.5 (6 MiB) into 2 waves

		nd_sb := strings.builder_make()
		defer strings.builder_destroy(&nd_sb)
		arr_sb := strings.builder_make()
		defer strings.builder_destroy(&arr_sb)
		strings.write_byte(&arr_sb, '[')
		for i in 0 ..< n_recs {
			fmt.sbprintf(&nd_sb, "{{\"id\":%d,\"pad\":\"%s\"}}\n", i, pad)
			if i > 0 {
				strings.write_byte(&arr_sb, ',')
			}
			fmt.sbprintf(&arr_sb, "{{\"id\":%d,\"pad\":\"%s\"}}", i, pad)
		}
		strings.write_byte(&arr_sb, ']')
		nd_big := transmute([]u8)strings.to_string(nd_sb)
		arr_big := transmute([]u8)strings.to_string(arr_sb)

		// 4a. Multi-wave direct `.Raw`
		{
			p, perrs := jq.compile(`.id`)
			testing.expect_value(t, len(perrs), 0)
			defer jq.destroy_program(p)
			pl := jq.analyze(p)
			defer jq.destroy_plan(&pl)
			dec := engine.decide(&pl.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(nd_big)})
			testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)
			testing.expect(t, dec.parallel)
			out := strings.builder_make()
			defer strings.builder_destroy(&out)
			r := engine.execute(&pl.contract, &dec, nd_big, {
				runner           = runner,
				direct_out       = .Raw,
				direct_append_nl = true,
				coalesce_emit    = true,
				emit             = {fn = sb_emit, data = &out},
			})
			testing.expect_value(t, r.err, engine.Exec_Error.None)
			testing.expect_value(t, r.records, u64(n_recs))
			testing.expect(t, strings.has_prefix(strings.to_string(out), "0\n1\n2\n"))
			testing.expect(t, strings.has_suffix(strings.to_string(out), "238\n239\n"))
		}

		// 4b. Multi-wave records coarse parallel (with & without pass-1 record indexing)
		{
			p, perrs := jq.compile(`.id + 1`)
			testing.expect_value(t, len(perrs), 0)
			defer jq.destroy_program(p)
			pl := jq.analyze(p)
			defer jq.destroy_plan(&pl)
			dec := engine.decide(&pl.contract, json.Spec.Json, .Lines, {runner = runner, input_bytes = len(nd_big)})
			testing.expect_value(t, dec.kind, engine.Route_Kind.Records_Parallel)
			st: Jq_Eval_State
			eval_state_init(&st, p)
			defer eval_state_destroy(&st)
			for need_idx in ([?]bool{false, true}) {
				lb := Lines_Buf{alloc = context.allocator}
				defer destroy_lines(&lb)
				r := engine.execute(&pl.contract, &dec, nd_big, {
					eval              = jq_doc_eval,
					eval_ctx          = &st,
					workers           = {init = worker_eval_init, fini = worker_eval_fini},
					runner            = runner,
					need_record_index = need_idx,
					emit              = {fn = lines_emit, data = &lb},
				})
				testing.expect_value(t, r.err, engine.Exec_Error.None)
				testing.expect_value(t, r.records, u64(n_recs))
				testing.expect_value(t, len(lb.lines), n_recs)
				testing.expect_value(t, lb.lines[0], "1")
				testing.expect_value(t, lb.lines[n_recs - 1], "240")
			}
		}

		// 4c. Multi-wave zero-copy spine coarse parallel
		{
			p_full, perrs := jq.compile(`.[] | .id + 2`)
			testing.expect_value(t, len(perrs), 0)
			defer jq.destroy_program(p_full)
			pl := jq.analyze(p_full, {materialize_each = true})
			defer jq.destroy_plan(&pl)
			p_each, eerrs := jq.compile(`.id + 2`)
			testing.expect_value(t, len(eerrs), 0)
			defer jq.destroy_program(p_each)
			st_full, st_each: Jq_Eval_State
			eval_state_init(&st_full, p_full)
			eval_state_init(&st_each, p_each)
			defer eval_state_destroy(&st_full)
			defer eval_state_destroy(&st_each)
			dec := engine.decide(&pl.contract, json.Spec.Json, .Single, {runner = runner, input_bytes = len(arr_big)})
			testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)
			lb := Lines_Buf{alloc = context.allocator}
			defer destroy_lines(&lb)
			r := engine.execute(&pl.contract, &dec, arr_big, {
				eval          = jq_doc_eval,
				eval_ctx      = &st_full,
				eval_each     = jq_doc_eval,
				eval_each_ctx = &st_each,
				workers       = {init = worker_eval_init, fini = worker_eval_fini},
				runner        = runner,
				emit          = {fn = lines_emit, data = &lb},
			})
			testing.expect_value(t, r.err, engine.Exec_Error.None)
			testing.expect_value(t, r.records, u64(n_recs))
			testing.expect_value(t, len(lb.lines), n_recs)
			testing.expect_value(t, lb.lines[0], "2")
			testing.expect_value(t, lb.lines[n_recs - 1], "241")
		}
	}
}

@(test)
exec_dsv_coarse_parallel_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	min_bytes := max(int(engine.RECORDS_PARALLEL_FROM), 160 * 1024)

	// Build a large CSV with quotes, doubled quotes, commas, embedded newlines, UTF-8, empty and quoted-empty cells.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "id,qty,tag,quote,note\n")
	n_rows := 0
	for strings.builder_len(sb) < min_bytes || n_rows < 600 {
		qty := 8000 + (n_rows * 17) % 2000
		tag := "hot" if n_rows % 7 == 0 else "cold"
		switch n_rows % 6 {
		case 0:
			fmt.sbprintf(&sb, "%d,%d,%s,\"line one \"\"quoted\"\"\nline two, Müller\",plain_%d\n", n_rows, qty, tag, n_rows)
		case 1:
			fmt.sbprintf(&sb, "%d,%d,%s,\"plain_unnecessary\",Zürich_%d\n", n_rows, qty, tag, n_rows)
		case 2:
			fmt.sbprintf(&sb, "%d,%d,%s,,\"has,comma_%d\"\n", n_rows, qty, tag, n_rows)
		case 3:
			fmt.sbprintf(&sb, "%d,%d,%s,\"\",empty_quoted_%d\n", n_rows, qty, tag, n_rows)
		case 4:
			fmt.sbprintf(&sb, "%d,%d,%s,\"with \\\\ backslash and\ttab\",n_%d\n", n_rows, qty, tag, n_rows)
		case:
			fmt.sbprintf(&sb, "%d,%d,%s,simple text row %d,ok\n", n_rows, qty, tag, n_rows)
		}
		n_rows += 1
	}
	csv_bytes := transmute([]u8)strings.to_string(sb)

	// 1. Parallel `Projection_Direct` CSV -> CSV (`{id, quote}`) == serial.
	{
		prog, errs := jq.compile(`{id, quote}`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		dec_s := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv_bytes)})
		dec_p := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = len(csv_bytes)})
		testing.expect_value(t, dec_p.kind, engine.Route_Kind.Projection_Direct)
		testing.expect(t, dec_p.parallel)

		out_s, out_p: Byte_Sink
		defer { delete(out_s.buf); delete(out_p.buf) }

		rs := engine.execute(&plan.contract, &dec_s, csv_bytes, {
			direct_out        = .Csv,
			direct_csv_header = true,
			direct_append_nl  = true,
			coalesce_emit     = true,
			emit              = {fn = byte_sink_emit, data = &out_s},
		})
		rp := engine.execute(&plan.contract, &dec_p, csv_bytes, {
			runner            = runner,
			direct_out        = .Csv,
			direct_csv_header = true,
			direct_append_nl  = true,
			coalesce_emit     = true,
			emit              = {fn = byte_sink_emit, data = &out_p},
		})
		testing.expect_value(t, rs.err, engine.Exec_Error.None)
		testing.expect_value(t, rp.err, engine.Exec_Error.None)
		testing.expect_value(t, rp.records, u64(n_rows))
		testing.expect_value(t, string(out_p.buf[:]), string(out_s.buf[:]))
	}

	// 2. Parallel `Records_Parallel` fast JSON (`.`) == serial jq eval.
	{
		prog, errs := jq.compile(`.`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		st: Jq_Eval_State
		eval_state_init(&st, prog)
		defer eval_state_destroy(&st)

		dec_s := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv_bytes)})
		dec_p := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = len(csv_bytes)})
		testing.expect_value(t, dec_p.kind, engine.Route_Kind.Records_Parallel)
		testing.expect(t, dec_p.parallel)

		lb_s := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_s)
		out_p: Byte_Sink
		defer delete(out_p.buf)

		rs := engine.execute(&plan.contract, &dec_s, csv_bytes, {
			eval     = jq_doc_eval,
			eval_ctx = &st,
			emit     = {fn = lines_emit, data = &lb_s},
		})
		rp := engine.execute(&plan.contract, &dec_p, csv_bytes, {
			eval          = jq_doc_eval,
			eval_ctx      = &st,
			workers       = {init = worker_eval_init, fini = worker_eval_fini},
			runner        = runner,
			fast_json     = .Compact,
			coalesce_emit = true,
			emit          = {fn = byte_sink_emit, data = &out_p},
		})
		testing.expect_value(t, rs.err, engine.Exec_Error.None)
		testing.expect_value(t, rp.err, engine.Exec_Error.None)
		testing.expect_value(t, rp.records, u64(n_rows))
		testing.expect_value(t, len(lb_s.lines), n_rows)

		expected := strings.builder_make()
		defer strings.builder_destroy(&expected)
		for line in lb_s.lines {
			strings.write_string(&expected, line)
			strings.write_byte(&expected, '\n')
		}
		testing.expect_value(t, string(out_p.buf[:]), strings.to_string(expected))
	}

	// 3. Parallel `Conditional_Whole` CSV -> CSV with numeric `tonumber` predicate and 0-match threshold.
	{
		prog, errs := jq.compile(`select(.qty | tonumber >= 9500)`)
		testing.expect_value(t, len(errs), 0)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)

		dec_p := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {runner = runner, input_bytes = len(csv_bytes)})
		testing.expect_value(t, dec_p.kind, engine.Route_Kind.Conditional_Whole)
		testing.expect(t, dec_p.parallel)

		out_hit, out_zero: Byte_Sink
		defer { delete(out_hit.buf); delete(out_zero.buf) }

		r_hit := engine.execute(&plan.contract, &dec_p, csv_bytes, {
			runner              = runner,
			direct_out          = .Csv,
			direct_csv_header   = true,
			direct_append_nl    = true,
			direct_tabular_cond = true,
			coalesce_emit       = true,
			emit                = {fn = byte_sink_emit, data = &out_hit},
		})
		testing.expect_value(t, r_hit.err, engine.Exec_Error.None)
		testing.expect_value(t, r_hit.records, u64(n_rows))
		testing.expect(t, strings.has_prefix(string(out_hit.buf[:]), "id,qty,tag,quote,note\n"))

		plan_zero := plan.contract
		plan_zero.hints.conditional.num_pred.rhs_i64 = 999999
		plan_zero.hints.conditional.num_pred.rhs_f64 = 999999
		r_zero := engine.execute(&plan_zero, &dec_p, csv_bytes, {
			runner              = runner,
			direct_out          = .Csv,
			direct_csv_header   = true,
			direct_append_nl    = true,
			direct_tabular_cond = true,
			coalesce_emit       = true,
			emit                = {fn = byte_sink_emit, data = &out_zero},
		})
		testing.expect_value(t, r_zero.err, engine.Exec_Error.None)
		testing.expect_value(t, len(out_zero.buf), 0)

		// 4. Serial 1T direct DSV `Conditional_Whole` (CSV + compact JSON) matches parallel byte-for-byte.
		dec_s := engine.decide(&plan.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(csv_bytes)})
		testing.expect_value(t, dec_s.kind, engine.Route_Kind.Conditional_Whole)
		testing.expect(t, !dec_s.parallel)

		out_s_hit: Byte_Sink
		defer delete(out_s_hit.buf)
		rs_hit := engine.execute(&plan.contract, &dec_s, csv_bytes, {
			direct_out          = .Csv,
			direct_csv_header   = true,
			direct_append_nl    = true,
			direct_tabular_cond = true,
			coalesce_emit       = true,
			emit                = {fn = byte_sink_emit, data = &out_s_hit},
		})
		testing.expect_value(t, rs_hit.err, engine.Exec_Error.None)
		testing.expect_value(t, rs_hit.records, u64(n_rows))
		testing.expect_value(t, string(out_s_hit.buf[:]), string(out_hit.buf[:]))
	}

	// 5. Serial 1T multi-chunk (> 256 KiB) direct DSV projection, fast_json, and mid-stream error fallback match non-coalesced serial oracle.
	{
		big := strings.builder_make()
		defer strings.builder_destroy(&big)
		strings.write_string(&big, "id,qty,note\n")
		for i := 0; strings.builder_len(big) < 320 * 1024; i += 1 {
			if i % 4 == 0 {
				fmt.sbprintf(&big, "%d,%d,\"multi\nline \"\"q\"\" %d\"\n", i, 8500 + (i * 19) % 1500, i)
			} else {
				fmt.sbprintf(&big, "%d,%d,plain_%d\n", i, 8500 + (i * 19) % 1500, i)
			}
		}
		big_ok := transmute([]u8)strings.to_string(big)

		// 5a. Projection_Direct 1T coalesced vs non-coalesced oracle.
		p_proj, errs_p := jq.compile(`{id, note}`)
		testing.expect_value(t, len(errs_p), 0)
		defer jq.destroy_program(p_proj)
		pl_proj := jq.analyze(p_proj)
		defer jq.destroy_plan(&pl_proj)
		dec_proj := engine.decide(&pl_proj.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(big_ok)})

		out_ref, out_fast: Byte_Sink
		defer { delete(out_ref.buf); delete(out_fast.buf) }
		r_ref := engine.execute(&pl_proj.contract, &dec_proj, big_ok, {
			direct_out        = .Csv,
			direct_csv_header = true,
			direct_append_nl  = true,
			coalesce_emit     = false,
			emit              = {fn = byte_sink_emit, data = &out_ref},
		})
		r_fast := engine.execute(&pl_proj.contract, &dec_proj, big_ok, {
			direct_out        = .Csv,
			direct_csv_header = true,
			direct_append_nl  = true,
			coalesce_emit     = true,
			emit              = {fn = byte_sink_emit, data = &out_fast},
		})
		testing.expect_value(t, r_ref.err, engine.Exec_Error.None)
		testing.expect_value(t, r_fast.err, engine.Exec_Error.None)
		testing.expect_value(t, r_fast.records, r_ref.records)
		testing.expect_value(t, r_fast.emitted, r_ref.emitted)
		testing.expect_value(t, string(out_fast.buf[:]), string(out_ref.buf[:]))

		// 5b. Mid-stream invalid UTF-8 and ragged row after chunk 0 flushed: exact prefix + Read_Error parity.
		for bad_tail in ([2]string{"999999,9000,bad_\xff_utf8\n", "999999,only_two_cols\n"}) {
			bad_sb := strings.builder_make()
			defer strings.builder_destroy(&bad_sb)
			strings.write_bytes(&bad_sb, big_ok)
			strings.write_string(&bad_sb, bad_tail)
			bad_bytes := transmute([]u8)strings.to_string(bad_sb)

			b_ref, b_fast: Byte_Sink
			defer { delete(b_ref.buf); delete(b_fast.buf) }
			er_ref := engine.execute(&pl_proj.contract, &dec_proj, bad_bytes, {
				direct_out        = .Csv,
				direct_csv_header = true,
				direct_append_nl  = true,
				coalesce_emit     = false,
				emit              = {fn = byte_sink_emit, data = &b_ref},
			})
			er_fast := engine.execute(&pl_proj.contract, &dec_proj, bad_bytes, {
				direct_out        = .Csv,
				direct_csv_header = true,
				direct_append_nl  = true,
				coalesce_emit     = true,
				emit              = {fn = byte_sink_emit, data = &b_fast},
			})
			testing.expect_value(t, er_ref.err, engine.Exec_Error.Read_Error)
			testing.expect_value(t, er_fast.err, engine.Exec_Error.Read_Error)
			testing.expect_value(t, er_fast.read_err, er_ref.read_err)
			testing.expect_value(t, string(b_fast.buf[:]), string(b_ref.buf[:]))
		}

		// 5c. Serial 1T fast_json (`.`) matches non-fast jq eval byte-for-byte.
		p_id, errs_id := jq.compile(`.`)
		testing.expect_value(t, len(errs_id), 0)
		defer jq.destroy_program(p_id)
		pl_id := jq.analyze(p_id)
		defer jq.destroy_plan(&pl_id)
		st_id: Jq_Eval_State
		eval_state_init(&st_id, p_id)
		defer eval_state_destroy(&st_id)
		dec_id := engine.decide(&pl_id.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(big_ok)})

		lb_ref := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_ref)
		j_fast: Byte_Sink
		defer delete(j_fast.buf)
		rj_ref := engine.execute(&pl_id.contract, &dec_id, big_ok, {
			eval     = jq_doc_eval,
			eval_ctx = &st_id,
			emit     = {fn = lines_emit, data = &lb_ref},
		})
		rj_fast := engine.execute(&pl_id.contract, &dec_id, big_ok, {
			eval          = jq_doc_eval,
			eval_ctx      = &st_id,
			fast_json     = .Compact,
			coalesce_emit = true,
			emit          = {fn = byte_sink_emit, data = &j_fast},
		})
		testing.expect_value(t, rj_ref.err, engine.Exec_Error.None)
		testing.expect_value(t, rj_fast.err, engine.Exec_Error.None)
		testing.expect_value(t, rj_fast.records, rj_ref.records)
		exp_j := strings.builder_make()
		defer strings.builder_destroy(&exp_j)
		for line in lb_ref.lines {
			strings.write_string(&exp_j, line)
			strings.write_byte(&exp_j, '\n')
		}
		testing.expect_value(t, string(j_fast.buf[:]), strings.to_string(exp_j))

		// 5d. Complex `Conditional_Whole` predicate exercises batched `dsv.records_scan` + `Dsv_Row_Rebuilder`
		// across many matching rows and matches non-conditional `Records_Serial` line-for-line.
		p_cpx, errs_cpx := jq.compile(`select((.id | tonumber) + (.qty | tonumber) > 10000)`)
		testing.expect_value(t, len(errs_cpx), 0)
		defer jq.destroy_program(p_cpx)
		pl_cpx := jq.analyze(p_cpx)
		defer jq.destroy_plan(&pl_cpx)
		p_cpx_pred, errs_cp := jq.compile(`(.id | tonumber) + (.qty | tonumber) > 10000`)
		testing.expect_value(t, len(errs_cp), 0)
		defer jq.destroy_program(p_cpx_pred)

		dec_cpx := engine.decide(&pl_cpx.contract, dsv.Spec.Csv, .Lines, {input_bytes = len(big_ok)})
		testing.expect_value(t, dec_cpx.kind, engine.Route_Kind.Conditional_Whole)

		cpx_eval_st, cpx_pred_st, cpx_ref_st: Jq_Eval_State
		eval_state_init(&cpx_eval_st, p_cpx)
		defer eval_state_destroy(&cpx_eval_st)
		eval_state_init(&cpx_pred_st, p_cpx_pred)
		defer eval_state_destroy(&cpx_pred_st)
		eval_state_init(&cpx_ref_st, p_cpx)
		defer eval_state_destroy(&cpx_ref_st)

		lb_cpx := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_cpx)
		r_cpx := engine.execute(&pl_cpx.contract, &dec_cpx, big_ok, {
			eval      = jq_doc_eval,
			eval_ctx  = &cpx_eval_st,
			pred_eval = jq_doc_pred,
			pred_ctx  = &cpx_pred_st,
			emit      = {fn = lines_emit, data = &lb_cpx},
		})
		testing.expect_value(t, r_cpx.err, engine.Exec_Error.None)

		dec_cpx_ref := dec_cpx
		dec_cpx_ref.kind = .Records_Serial
		lb_cpx_ref := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_cpx_ref)
		r_cpx_ref := engine.execute(&pl_cpx.contract, &dec_cpx_ref, big_ok, {
			eval     = jq_doc_eval,
			eval_ctx = &cpx_ref_st,
			emit     = {fn = lines_emit, data = &lb_cpx_ref},
		})
		testing.expect_value(t, r_cpx_ref.err, engine.Exec_Error.None)
		testing.expect(t, len(lb_cpx.lines) > 100)
		testing.expect_value(t, len(lb_cpx.lines), len(lb_cpx_ref.lines))
		for i in 0 ..< min(len(lb_cpx.lines), len(lb_cpx_ref.lines)) {
			testing.expect_value(t, lb_cpx.lines[i], lb_cpx_ref.lines[i])
		}
	}
}

// Engine routes (`Scan` for `length`, `Projection_Direct` for `.[0]`, and `Spine_Parallel` for `.[]` /
// `[.[] | select(. > 0)] | length`) enforce `budget.nodes` across flat arrays (small and >256 KiB parallel)
// and succeed when `budget.nodes == 0`.
@(test)
exec_budget_nodes_enforced_on_flat_arrays :: proc(t: ^testing.T) {
	testkit.deadline(t)

	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 2) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	build_flat_array :: proc(n: int, alloc := context.temp_allocator) -> []u8 {
		sb := strings.builder_make(alloc)
		strings.write_byte(&sb, '[')
		for i in 0 ..< n {
			if i > 0 {
				strings.write_byte(&sb, ',')
			}
			fmt.sbprintf(&sb, "%d", i)
		}
		strings.write_byte(&sb, ']')
		return transmute([]u8)strings.to_string(sb)
	}

	small := build_flat_array(2500)
	big := build_flat_array(100_000)
	testing.expect(t, len(big) > tape.PARALLEL_FROM)

	expect_nodes_exceeded :: proc(t: ^testing.T, res: engine.Exec_Result, label: string, loc := #caller_location) {
		ex, is_ex := res.read_err.(tape.Exceeded)
		testing.expectf(t, res.err == .Read_Error && is_ex && ex.kind == .Nodes, "%s: got err=%v read_err=%v", label, res.err, res.read_err, loc = loc)
	}

	// 1. Small flat array: `length` (`.Scan`), `.[0]` (`.Projection_Direct`), `.[]` (`.Whole`).
	{
		r_len, d_len, l_len := run_jq_engine(t, `length`, json.Spec.Json, .Single, small, {}, {read = {budget = {nodes = 1000}}})
		defer destroy_lines(&l_len)
		testing.expect_value(t, d_len.kind, engine.Route_Kind.Scan)
		expect_nodes_exceeded(t, r_len, "small length")

		r_idx, d_idx, l_idx := run_jq_engine(t, `.[0]`, json.Spec.Json, .Single, small, {}, {read = {budget = {nodes = 1000}}})
		defer destroy_lines(&l_idx)
		testing.expect_value(t, d_idx.kind, engine.Route_Kind.Projection_Direct)
		expect_nodes_exceeded(t, r_idx, "small .[0]")

		r_ok, _, l_ok := run_jq_engine(t, `length`, json.Spec.Json, .Single, small)
		defer destroy_lines(&l_ok)
		testing.expect_value(t, r_ok.err, engine.Exec_Error.None)
		testing.expect_value(t, len(l_ok.lines), 1)
		testing.expect_value(t, l_ok.lines[0], "2500")
	}

	// 2. Large (>256 KiB) flat array with parallel runner: `length`, `.[0]`, `.[]`, and `[.[] | select(. > 0)] | length`.
	{
		ro := engine.Route_Options{runner = runner, input_bytes = len(big)}
		eo := engine.Exec_Options{runner = runner, read = {budget = {nodes = 1000}}}

		r_len, d_len, l_len := run_jq_engine(t, `length`, json.Spec.Json, .Single, big, ro, eo)
		defer destroy_lines(&l_len)
		testing.expect_value(t, d_len.kind, engine.Route_Kind.Spine_Parallel)
		expect_nodes_exceeded(t, r_len, "big length")

		r_idx, d_idx, l_idx := run_jq_engine(t, `.[0]`, json.Spec.Json, .Single, big, ro, eo)
		defer destroy_lines(&l_idx)
		testing.expect_value(t, d_idx.kind, engine.Route_Kind.Projection_Direct)
		expect_nodes_exceeded(t, r_idx, "big .[0]")

		// `.[]` and `[.[] | select(. > 0)] | length` route to `.Spine_Parallel` when runner + >256 KiB.
		p_stream, errs_s := jq.compile(`.[]`)
		testing.expect_value(t, len(errs_s), 0)
		defer jq.destroy_program(p_stream)
		pl_stream := jq.analyze(p_stream, {materialize_each = true})
		defer jq.destroy_plan(&pl_stream)
		dec_stream := engine.decide(&pl_stream.contract, json.Spec.Json, .Single, ro)
		testing.expect_value(t, dec_stream.kind, engine.Route_Kind.Spine_Parallel)

		p_each := p_stream^
		p_each.body = pl_stream.each_body
		st_full, st_each: Jq_Eval_State
		eval_state_init(&st_full, p_stream)
		defer eval_state_destroy(&st_full)
		eval_state_init(&st_each, &p_each)
		defer eval_state_destroy(&st_each)
		lb_s := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_s)
		r_stream := engine.execute(&pl_stream.contract, &dec_stream, big, {
			eval          = jq_doc_eval,
			eval_ctx      = &st_full,
			eval_each     = jq_doc_eval,
			eval_each_ctx = &st_each,
			workers       = {init = worker_eval_init, fini = worker_eval_fini},
			runner        = runner,
			read          = {budget = {nodes = 1000}},
			emit          = {fn = lines_emit, data = &lb_s},
		})
		expect_nodes_exceeded(t, r_stream, "big spine .[]")

		// `[.[] | select(. > 0)] | length` routes to `.Spine_Parallel` with `.Length` split kind.
		p_sl, errs_sl := jq.compile(`[.[] | select(. > 0)] | length`)
		testing.expect_value(t, len(errs_sl), 0)
		defer jq.destroy_program(p_sl)
		pl_sl := jq.analyze(p_sl, {materialize_each = true})
		defer jq.destroy_plan(&pl_sl)
		dec_sl := engine.decide(&pl_sl.contract, json.Spec.Json, .Single, ro)
		testing.expect_value(t, dec_sl.kind, engine.Route_Kind.Spine_Parallel)

		p_sl_each := p_sl^
		p_sl_each.body = pl_sl.each_body
		st_sl, st_sle: Jq_Eval_State
		eval_state_init(&st_sl, p_sl)
		defer eval_state_destroy(&st_sl)
		eval_state_init(&st_sle, &p_sl_each)
		defer eval_state_destroy(&st_sle)

		count_each :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (u64, engine.Exec_Error) {
			_ = meta
			st := (^Jq_Eval_State)(ctx)
			st.h.tainted = false
			query.clear_error(&st.h)
			inp, s := query.document_value(&st.h, doc^, owned = false)
			if s != .Ok {
				return 0, .Failed
			}
			c, end := jq.run_count(&st.run, inp)
			if st.h.tainted || end == .Tainted {
				return 0, .Tainted
			}
			return c, .None if end == .Done else .Failed
		}
		lb_sl := Lines_Buf{alloc = context.allocator}
		defer destroy_lines(&lb_sl)
		r_sl := engine.execute(&pl_sl.contract, &dec_sl, big, {
			eval              = jq_doc_eval,
			eval_ctx          = &st_sl,
			eval_each         = jq_doc_eval,
			eval_each_ctx     = &st_sle,
			eval_each_count   = count_each,
			emit_spine_length = emit_spine_total,
			workers           = {init = worker_eval_init, fini = worker_eval_fini},
			runner            = runner,
			read              = {budget = {nodes = 1000}},
			emit              = {fn = lines_emit, data = &lb_sl},
		})
		expect_nodes_exceeded(t, r_sl, "big spine length")

		// Unlimited (`budget.nodes == 0`) still succeeds on >256 KiB flat array.
		r_len_ok, _, l_len_ok := run_jq_engine(t, `length`, json.Spec.Json, .Single, big, ro, {runner = runner})
		defer destroy_lines(&l_len_ok)
		testing.expect_value(t, r_len_ok.err, engine.Exec_Error.None)
		testing.expect_value(t, len(l_len_ok.lines), 1)
		testing.expect_value(t, l_len_ok.lines[0], "100000")

		r_idx_ok, _, l_idx_ok := run_jq_engine(t, `.[0]`, json.Spec.Json, .Single, big, ro, {runner = runner})
		defer destroy_lines(&l_idx_ok)
		testing.expect_value(t, r_idx_ok.err, engine.Exec_Error.None)
		testing.expect_value(t, len(l_idx_ok.lines), 1)
		testing.expect_value(t, l_idx_ok.lines[0], "0")
	}
}

@(test)
exec_pipeline_release_input_early_stop_and_pred_worker :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pool: host.Pool
	if perr := host.pool_init(&pool, 4); perr != nil {
		testing.fail(t)
		return
	}
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// Build a ~9.5 MiB NDJSON stream (> 8 MiB release_input step and > 4 MiB pipeline threshold).
	pad := strings.repeat("x", 960)
	defer delete(pad)
	n_recs :: 9800
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.builder_grow(&sb, n_recs * 1024)
	for i in 0 ..< n_recs {
		fmt.sbprintf(&sb, "{{\"id\":%d,\"k\":%d,\"p\":\"%s\"}}\n", i, i % 10, pad)
	}
	big := transmute([]u8)strings.to_string(sb)

	Rel_Track :: struct {
		calls: int,
		last:  u64,
		bad:   bool,
		limit: u64,
	}
	on_rel :: proc(ctx: rawptr, upto: u64) {
		rt := (^Rel_Track)(ctx)
		if upto <= rt.last || upto > rt.limit {
			rt.bad = true
		}
		rt.last = upto
		rt.calls += 1
	}

	// 1. `.Projection_Direct` pipelined NDJSON invokes `release_input` monotonically and emits every row.
	{
		prog, _ := jq.compile(`.id`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Lines, {input_bytes = len(big), runner = runner})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Projection_Direct)

		ce: Count_Lines_Emit
		rt := Rel_Track{limit = u64(len(big))}
		res := engine.execute(&plan.contract, &dec, big, {
			runner            = runner,
			direct_out        = .Json,
			direct_append_nl  = true,
			coalesce_emit     = true,
			emit              = {fn = count_lines_emit, data = &ce},
			release_input     = on_rel,
			release_input_ctx = &rt,
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(n_recs))
		testing.expect_value(t, ce.lines, u64(n_recs))
		testing.expect(t, rt.calls >= 1 && !rt.bad)
	}

	// 2. `.Conditional_Whole` pipelined NDJSON: `pred_eval_worker` uses chunk-scoped `wctx` (not per-record `pred_eval`),
	//    fires `release_input`, and cleanly stops early when emitter returns false.
	{
		prog, _ := jq.compile(`select(.k + 0 == 3)`)
		defer jq.destroy_program(prog)
		plan := jq.analyze(prog)
		defer jq.destroy_plan(&plan)
		dec := engine.decide(&plan.contract, json.Spec.Json, .Lines, {input_bytes = len(big), runner = runner})
		testing.expect_value(t, dec.kind, engine.Route_Kind.Conditional_Whole)

		PW_Ctx :: struct {
			init_calls:        int,
			fini_calls:        int,
			fallback_pred_hit: int,
			worker_pred_hit:   int,
		}
		pw_init :: proc(pctx: rawptr, _: int, _: runtime.Allocator) -> rawptr {
			c := (^PW_Ctx)(pctx)
			intrinsics.atomic_add_explicit(&c.init_calls, 1, .Relaxed)
			return pctx
		}
		pw_fini :: proc(pctx: rawptr, _: int, _: rawptr) {
			c := (^PW_Ctx)(pctx)
			intrinsics.atomic_add_explicit(&c.fini_calls, 1, .Relaxed)
		}
		pw_pred_fallback :: proc(ctx: rawptr, _: ^tape.Document, _: engine.Record_Meta) -> (bool, engine.Exec_Error) {
			c := (^PW_Ctx)(ctx)
			intrinsics.atomic_add_explicit(&c.fallback_pred_hit, 1, .Relaxed)
			return false, .None
		}
		pw_pred_worker :: proc(ctx: rawptr, doc: ^tape.Document, _: engine.Record_Meta) -> (bool, engine.Exec_Error) {
			c := (^PW_Ctx)(ctx)
			intrinsics.atomic_add_explicit(&c.worker_pred_hit, 1, .Relaxed)
			r := tape.Reader{doc = doc}
			kn, kp := tape.member(r, tape.ROOT, "k")
			if kp != .Found { return false, .None }
			num, ok := tape.node_number(doc, kn)
			return ok && num.kind == .Int && i64(num.bits) == 3, .None
		}
		pw_eval :: proc(_: rawptr, _: ^tape.Document, _: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
			return .None if engine.emit_bytes(emit, transmute([]u8)string("1\n")) else .Stopped
		}

		pw: PW_Ctx
		rt := Rel_Track{limit = u64(len(big))}
		ce: Count_Lines_Emit
		res := engine.execute(&plan.contract, &dec, big, {
			eval                 = pw_eval,
			eval_ctx             = &pw,
			pred_eval            = pw_pred_fallback,
			pred_ctx             = &pw,
			pred_eval_worker     = pw_pred_worker,
			workers              = {init = pw_init, fini = pw_fini},
			eval_ctx_thread_safe = true,
			runner               = runner,
			coalesce_emit        = true,
			emit                 = {fn = count_lines_emit, data = &ce},
			release_input        = on_rel,
			release_input_ctx    = &rt,
		})
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, res.records, u64(n_recs))
		testing.expect_value(t, ce.lines, u64(n_recs / 10))
		testing.expect_value(t, pw.fallback_pred_hit, 0)
		testing.expect_value(t, pw.worker_pred_hit, n_recs)
		testing.expect(t, pw.init_calls > 0 && pw.init_calls == pw.fini_calls && pw.init_calls < 128)
		testing.expect(t, rt.calls >= 1 && !rt.bad)

		// Early stop after 5 emits must not hang, leak, or fail.
		Stop_Emit :: struct {
			emits: int,
		}
		stop_fn :: proc(ctx: rawptr, _: []u8) -> bool {
			se := (^Stop_Emit)(ctx)
			if se.emits >= 5 { return false }
			se.emits += 1
			return true
		}
		se: Stop_Emit
		pw2: PW_Ctx
		res_stop := engine.execute(&plan.contract, &dec, big, {
			eval                 = pw_eval,
			eval_ctx             = &pw2,
			pred_eval            = pw_pred_fallback,
			pred_ctx             = &pw2,
			pred_eval_worker     = pw_pred_worker,
			workers              = {init = pw_init, fini = pw_fini},
			eval_ctx_thread_safe = true,
			runner               = runner,
			coalesce_emit        = false,
			emit                 = {fn = stop_fn, data = &se},
		})
		testing.expect_value(t, res_stop.err, engine.Exec_Error.Stopped)
		testing.expect_value(t, se.emits, 5)
		testing.expect_value(t, pw2.init_calls, pw2.fini_calls)
	}
}

@(test)
exec_length_compare_and_json5_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	pool: host.Pool
	testing.expect(t, host.pool_init(&pool, 4) == nil)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	emit_total :: proc(_: rawptr, total: u64, emit: engine.Emitter) -> engine.Exec_Error {
		buf: [32]u8 = ---
		s := fmt.bprintf(buf[:], "%d", total)
		return .None if engine.emit_bytes(emit, transmute([]u8)s) else .Stopped
	}

	// 1. Parallel `length` on a >256 KiB JSON array counts accurately AND rejects a strict-JSON trailing comma.
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		strings.write_string(&b, `{"items":[`)
		n_items := 20000
		for i in 0 ..< n_items {
			if i > 0 { strings.write_byte(&b, ',') }
			fmt.sbprintf(&b, `{{"id":%d,"tag":"item-%d"}}`, i, i)
		}
		strings.write_string(&b, `]}`)
		valid_arr := transmute([]u8)strings.to_string(b)

		ro := engine.Route_Options{runner = runner, input_bytes = len(valid_arr)}
		eo := engine.Exec_Options{runner = runner, emit_spine_length = emit_total}
		res, dec, lines := run_jq_engine(t, `.items | length`, json.Spec.Json, .Single, valid_arr, ro, eo)
		defer destroy_lines(&lines)
		testing.expect_value(t, dec.kind, engine.Route_Kind.Spine_Parallel)
		testing.expect_value(t, res.err, engine.Exec_Error.None)
		testing.expect_value(t, len(lines.lines), 1)
		testing.expect_value(t, lines.lines[0], "20000")

		// Trailing comma in strict JSON must still fail even on the coarse parallel length route.
		bad_arr := make([]u8, len(valid_arr) + 1)
		defer delete(bad_arr)
		cut := len(valid_arr) - 2 // before `]}`
		copy(bad_arr[:cut], valid_arr[:cut])
		bad_arr[cut] = ','
		copy(bad_arr[cut + 1:], valid_arr[cut:])

		ro_bad := engine.Route_Options{runner = runner, input_bytes = len(bad_arr)}
		res_bad, _, lines_bad := run_jq_engine(t, `.items | length`, json.Spec.Json, .Single, bad_arr, ro_bad, eo)
		defer destroy_lines(&lines_bad)
		testing.expect_value(t, res_bad.err, engine.Exec_Error.Read_Error)
	}

	// 2. Conditional compare fast paths: exact big-int vs float, escaped/unescaped strings, and float ordering.
	{
		nd := transmute([]u8)string(
			"{\"x\":18446744073709551617,\"s\":\"b\\nc\",\"v\":450.75}\n" +
			"{\"x\":18446744073709551616,\"s\":\"a\\tb\",\"v\":450.25}\n" +
			"{\"x\":42,\"s\":\"z\",\"v\":1000.0}\n",
		)
		// 18446744073709551617 rounds to 18446744073709551616.0 as f64; equality must stay exact (1 match, not 2).
		r_eq, d_eq, l_eq := run_jq_engine(t, `select(.x == 18446744073709551616.0)`, json.Spec.Json, .Lines, nd)
		defer destroy_lines(&l_eq)
		testing.expect_value(t, d_eq.kind, engine.Route_Kind.Conditional_Whole)
		testing.expect_value(t, r_eq.err, engine.Exec_Error.None)
		testing.expect_value(t, len(l_eq.lines), 1)
		testing.expect(t, strings.contains(l_eq.lines[0], "450.25"))

		r_gt, d_gt, l_gt := run_jq_engine(t, `select(.x > 18446744073709551616.0)`, json.Spec.Json, .Lines, nd)
		defer destroy_lines(&l_gt)
		testing.expect_value(t, d_gt.kind, engine.Route_Kind.Conditional_Whole)
		testing.expect_value(t, r_gt.err, engine.Exec_Error.None)
		testing.expect_value(t, len(l_gt.lines), 1)
		testing.expect(t, strings.contains(l_gt.lines[0], "450.75"))

		r_str, d_str, l_str := run_jq_engine(t, `select(.s >= "b\nc")`, json.Spec.Json, .Lines, nd)
		defer destroy_lines(&l_str)
		testing.expect_value(t, d_str.kind, engine.Route_Kind.Conditional_Whole)
		testing.expect_value(t, r_str.err, engine.Exec_Error.None)
		testing.expect_value(t, len(l_str.lines), 2)

		r_esc, d_esc, l_esc := run_jq_engine(t, `select(.s == "a\tb")`, json.Spec.Json, .Lines, nd)
		defer destroy_lines(&l_esc)
		testing.expect_value(t, d_esc.kind, engine.Route_Kind.Conditional_Whole)
		testing.expect_value(t, r_esc.err, engine.Exec_Error.None)
		testing.expect_value(t, len(l_esc.lines), 1)
		testing.expect(t, strings.contains(l_esc.lines[0], "450.25"))

		r_flt, d_flt, l_flt := run_jq_engine(t, `select(.v > 450.5)`, json.Spec.Json, .Lines, nd)
		defer destroy_lines(&l_flt)
		testing.expect_value(t, d_flt.kind, engine.Route_Kind.Conditional_Whole)
		testing.expect_value(t, r_flt.err, engine.Exec_Error.None)
		testing.expect_value(t, len(l_flt.lines), 2)
	}

	// 3. Coarse parallel JSON5 `.Lines` records with comments and trailing commas.
	{
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		n_recs := 6000
		for i in 0 ..< n_recs {
			fmt.sbprintf(&b, "{{id:%d,status:%d,}} // row %d\n", i, 500 if i % 10 == 0 else 200, i)
		}
		j5 := transmute([]u8)strings.to_string(b)
		ro := engine.Route_Options{runner = runner, input_bytes = len(j5)}
		eo := engine.Exec_Options{runner = runner}
		r5, d5, l5 := run_jq_engine(t, `select(.status >= 500) | .id`, json.Spec.Json5, .Lines, j5, ro, eo)
		defer destroy_lines(&l5)
		testing.expect(t, d5.parallel)
		testing.expect_value(t, r5.err, engine.Exec_Error.None)
		testing.expect_value(t, r5.records, u64(n_recs))
		testing.expect_value(t, len(l5.lines), n_recs / 10)
	}

	// 4. DSV conditional fast path under `--infer`: float cell compared against integer literal
	// must compare against `f64(lit_i)` (never `0.0`) and stay exact on large integers.
	{
		csv_data := transmute([]u8)string("id,val\na,10.5\nb,0.0\nc,50.5\nd,50.0\ne,50\nf,-5.5\n")
		ro := engine.Exec_Options{read = {format = tape.Dsv_Options{infer = true}}}

		r_gt, d_gt, l_gt := run_jq_engine(t, `select(.val > 50)`, dsv.Spec.Csv, .Lines, csv_data, {}, ro)
		defer destroy_lines(&l_gt)
		testing.expect_value(t, d_gt.kind, engine.Route_Kind.Conditional_Whole)
		testing.expect_value(t, r_gt.err, engine.Exec_Error.None)
		testing.expect_value(t, len(l_gt.lines), 1)
		testing.expect(t, strings.contains(l_gt.lines[0], `"c"`))

		r_eq, d_eq, l_eq := run_jq_engine(t, `select(.val == 50)`, dsv.Spec.Csv, .Lines, csv_data, {}, ro)
		defer destroy_lines(&l_eq)
		testing.expect_value(t, d_eq.kind, engine.Route_Kind.Conditional_Whole)
		testing.expect_value(t, r_eq.err, engine.Exec_Error.None)
		testing.expect_value(t, len(l_eq.lines), 2)
		testing.expect(t, strings.contains(l_eq.lines[0], `"d"`))
		testing.expect(t, strings.contains(l_eq.lines[1], `"e"`))

		r_lt, d_lt, l_lt := run_jq_engine(t, `select(.val < 50)`, dsv.Spec.Csv, .Lines, csv_data, {}, ro)
		defer destroy_lines(&l_lt)
		testing.expect_value(t, d_lt.kind, engine.Route_Kind.Conditional_Whole)
		testing.expect_value(t, r_lt.err, engine.Exec_Error.None)
		testing.expect_value(t, len(l_lt.lines), 3)
		testing.expect(t, strings.contains(l_lt.lines[0], `"a"`))
		testing.expect(t, strings.contains(l_lt.lines[1], `"b"`))
		testing.expect(t, strings.contains(l_lt.lines[2], `"f"`))
	}
}
