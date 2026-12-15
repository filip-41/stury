package stury

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import ops_edit "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:lang/sql"
import "stury:lang/xpath"

// One-shot query execution facades (`jq_run`, `jsonpath_eval`, `sql_eval`, `xpath_eval`,
// `xpath_eval_doc`, `xinclude_xpointer_xpath`) routed through `Query_Session` and `stury:engine`.

Query_Error :: enum u8 {
	None,
	Stopped,
	Failed,
	Halted,
	Tainted,
	Read_Error,
	Write_Error,
	Exceeded,
	No_Memory,
	Bad_Option,
}

Jq_Run_Options :: struct {
	want_paths:      bool,
	read:            tape.Options,
	budget:          tape.Budget,
	framing:         engine.Framing,
	cancel:          ^u32, // optional external cancellation flag; non-zero aborts uncatchably (`err = .Stopped, cancelled = true`)
	budget_exceeded: ^i32,
	vars:            []Session_Var,
	pos:             []Session_Pos,
	aux:             []engine.Aux_Source,
	build_config:    string,
	hooks:           Session_Hooks,
	stats:           ^engine.Exec_Stats,
}

Jq_Run_Result :: struct {
	err:           Query_Error,
	emitted:       u64,
	read_err:      tape.Error,
	message:       string,
	message_owned: bool,
	cancelled:     bool,
	halt_code:     int,
	allocator:     runtime.Allocator,
}

jq_run_result_destroy :: proc(res: ^Jq_Run_Result) {
	if res == nil {
		return
	}
	if res.message_owned && len(res.message) > 0 {
		delete(res.message, res.allocator)
	}
	res^ = {}
}

Jsonpath_Eval_Options :: struct {
	want_paths:      bool,
	read:            tape.Options,
	budget:          tape.Budget,
	framing:         engine.Framing,
	cancel:          ^u32,
	budget_exceeded: ^i32,
	hooks:           Session_Hooks,
	stats:           ^engine.Exec_Stats,
}

Jsonpath_Eval_Result :: struct {
	err:      Query_Error,
	emitted:  u64,
	read_err: tape.Error,
}

Jq_Emit_Proc :: #type proc(ctx: rawptr, json_bytes: []u8) -> bool

Jsonpath_Emit_Proc :: #type proc(ctx: rawptr, json_bytes: []u8, norm_path: string) -> bool

Sql_Eval_Options :: struct {
	want_paths:      bool,
	read:            tape.Options,
	budget:          tape.Budget,
	framing:         engine.Framing,
	vars:            []Session_Var,
	aux:             []engine.Aux_Source,
	cancel:          ^u32,
	budget_exceeded: ^i32,
	embed_host:      ^query.Embed_Host,
	hooks:           Session_Hooks,
	stats:           ^engine.Exec_Stats,
}

Sql_Eval_Result :: struct {
	err:           Query_Error,
	emitted:       u64,
	read_err:      tape.Error,
	message:       string,
	message_owned: bool,
	allocator:     runtime.Allocator,
}

sql_eval_result_destroy :: proc(res: ^Sql_Eval_Result) {
	if res == nil {
		return
	}
	if res.message_owned && len(res.message) > 0 {
		delete(res.message, res.allocator)
	}
	res^ = {}
}

Sql_Emit_Proc :: #type proc(ctx: rawptr, json_bytes: []u8) -> bool

Xpath_Eval_Options :: struct {
	read:       tape.Options,
	budget:     tape.Budget,
	namespaces: []Xpath_Ns_Binding,
	fold:       bool,
	cancel:     ^u32,
}

Xpath_Eval_Result :: struct {
	err:           Query_Error,
	emitted:       u64,
	read_err:      tape.Error,
	message:       string,
	message_owned: bool,
	allocator:     runtime.Allocator,
}

xpath_eval_result_destroy :: proc(res: ^Xpath_Eval_Result) {
	if res == nil {
		return
	}
	if res.message_owned && len(res.message) > 0 {
		delete(res.message, res.allocator)
	}
	res^ = {}
}

Xpath_Emit_Proc :: #type proc(ctx: rawptr, json_bytes: []u8) -> bool

@(private)
merge_budget :: proc "contextless" (base, override: tape.Budget) -> tape.Budget {
	b := base
	if override.depth != 0 {
		b.depth = override.depth
	}
	if override.nodes != 0 {
		b.nodes = override.nodes
	}
	if override.memory != 0 {
		b.memory = override.memory
	}
	if override.steps != 0 {
		b.steps = override.steps
	}
	if override.expansion != 0 {
		b.expansion = override.expansion
	}
	return b
}

@(private)
clamp_depth :: #force_inline proc "contextless" (d: u32) -> int {
	return int(min(u64(d), u64(max(int))))
}

@(private = "file")
query_route :: proc(
	plan: ^query.Plan,
	spec: Spec,
	framing: engine.Framing,
	read: tape.Options,
	budget: tape.Budget,
	src_len: int,
	disable_direct_extra := false,
	has_pred_cb := false,
	serial_eval_ctx := true,
	disable_spine_parallel := false,
	where_mode := false,
) -> (eff_read: tape.Options, dec: engine.Decision) {
	eff_read = read
	eff_read.budget = merge_budget(read.budget, budget)
	route_opts := engine.Route_Options {
		runner                    = eff_read.runner,
		dups                      = eff_read.dups,
		input_bytes               = src_len,
		where_mode                = where_mode,
		serial_eval_ctx           = serial_eval_ctx,
		allow_rerun_whole         = true,
		disable_projection_direct = disable_direct_extra || eff_read.budget.steps > 0 || eff_read.budget.memory > 0,
		disable_spine_parallel    = disable_spine_parallel,
		disable_conditional_whole = !has_pred_cb && plan != nil && !query.conditional_has_fast_pred(&plan.hints.conditional),
	}
	dec = engine.decide(plan, spec, framing, route_opts)
	return
}

@(private = "file")
extract_query_outcome :: proc(
	s: ^Query_Session,
	w: ^Query_Worker,
	eres: engine.Exec_Result,
	budget: tape.Budget,
	allocator: runtime.Allocator,
	want_msg := true,
) -> (qerr: Query_Error, read_err: tape.Error, msg: string, msg_owned: bool) {
	eff_res := eres
	if eff_res.read_err == nil && s.merge.read_err != nil {
		eff_res.read_err = s.merge.read_err
	}
	read_err = eff_res.read_err
	inner_kind := (s.merge.err_query_kind if s.merge.has_err else w.err_query_kind) if (eff_res.err == .Failed || eff_res.err == .Write_Error) else Query_Error.None
	qerr = map_exec_error(eff_res, inner_kind, budget)
	if want_msg && (eff_res.err == .Failed || eff_res.err == .Write_Error) {
		err_msg := s.merge.err_msg if s.merge.err_msg != "" else w.err_msg
		if len(err_msg) > 0 {
			if cl, cerr := strings.clone(err_msg, allocator); cerr == nil && len(cl) > 0 {
				msg, msg_owned = cl, true
			}
		}
	}
	return
}

// Runs compiled jq program `prog` against `src` in `spec` using `Query_Session` routing and emits compact JSON outputs to `emit`.
// Caller frees any owned error message with `jq_run_result_destroy(&res)`.
@(require_results)
jq_run :: proc(
	prog: ^Jq_Program,
	src: []u8,
	spec: Spec,
	emit: Jq_Emit_Proc,
	emit_ctx: rawptr = nil,
	opts := Jq_Run_Options{},
	allocator := context.allocator,
) -> (res: Jq_Run_Result) {
	res.allocator = allocator
	if prog == nil || prog.prog == nil || !prog.has_plan {
		res.err, res.message = .Bad_Option, "nil jq program"
		return res
	}
	if _, ok := engine.entry_of_spec(spec); !ok {
		res.err, res.message = .Bad_Option, "invalid format spec"
		return res
	}
	if opts.cancel != nil && intrinsics.atomic_load_explicit(opts.cancel, .Relaxed) != 0 {
		res.err, res.cancelled = .Stopped, true
		return res
	}

	track_stats := opts.stats != nil
	t_all := engine.stats_tick_now() if track_stats else {}
	merged_budget := merge_budget(opts.read.budget, opts.budget)
	t_read := engine.stats_tick_now() if track_stats else {}
	eff_src, _, owned_src, derr := engine.maybe_decompress(src, spec, {max_output = engine.decompress_limit(merged_budget)}, allocator)
	if derr != .None {
		res.err, res.read_err = decompress_query_err(derr)
		return res
	}
	defer if owned_src { delete(eff_src, allocator) }

	serial_eval := opts.want_paths || merged_budget.memory > 0 || merged_budget.steps > 0 || len(opts.vars) > 0 || len(opts.aux) > 0
	s: Query_Session
	session_init_jq(&s, prog.prog, &prog.plan, {
		budget          = merged_budget,
		budget_exceeded = opts.budget_exceeded,
		cancel          = opts.cancel,
		vars            = opts.vars,
		pos             = opts.pos,
		build_config    = opts.build_config,
		hooks           = opts.hooks,
		want_paths      = opts.want_paths,
		seed            = opts.read.seed,
	}, allocator)
	defer session_destroy(&s)

	if len(opts.aux) > 0 {
		aux_set, lres := engine.load_aux_sources(&prog.plan.contract, opts.aux, allocator)
		if lres.err != .None {
			res.err = map_exec_error({err = lres.err, read_err = lres.read_err}, .None, merged_budget)
			res.read_err = lres.read_err
			return res
		}
		s.aux_set, s.has_aux = aux_set, true
	}
	if track_stats {
		opts.stats.read_ms += engine.stats_tick_ms(t_read)
	}

	t_plan := engine.stats_tick_now() if track_stats else {}
	eff_read, dec := query_route(
		&prog.plan.contract,
		spec,
		opts.framing,
		opts.read,
		opts.budget,
		len(eff_src),
		disable_direct_extra = opts.want_paths || opts.cancel != nil || len(opts.vars) > 0 || len(opts.aux) > 0 || opts.hooks.value_emit != nil,
		has_pred_cb = s.pred_prog != nil,
		serial_eval_ctx = serial_eval,
		disable_spine_parallel = s.each_prog == nil,
		where_mode = opts.want_paths,
	)
	if track_stats {
		opts.stats.plan_ms += engine.stats_tick_ms(t_plan)
	}

	w, wok := session_new_worker(&s, s.locked_alloc, true)
	if !wok {
		res.err = .Exceeded if merged_budget.memory > 0 else .No_Memory
		return res
	}
	defer session_free_worker(w)

	eres := session_execute_bytes(&s, w, &prog.plan.contract, &dec, eff_src, {
		read            = eff_read,
		runner          = eff_read.runner,
		emit            = {fn = emit, data = emit_ctx},
		disable_workers = serial_eval,
		stats           = opts.stats,
	})
	if track_stats {
		opts.stats.elapsed_ms += engine.stats_tick_ms(t_all)
	}
	res.emitted = eres.emitted
	res.err, res.read_err, res.message, res.message_owned = extract_query_outcome(&s, w, eres, merged_budget, allocator)
	if res.err == .Halted {
		res.halt_code = s.merge.halt_code if (s.merge.has_err && s.merge.err_kind == .Halted) else w.halt_code
	}
	if eres.err == .Stopped {
		res.cancelled = (s.merge.cancelled || w.cancelled) && opts.cancel != nil && intrinsics.atomic_load_explicit(opts.cancel, .Relaxed) != 0
	}
	return res
}

@(private = "file")
Jp_Api_Emit_Ctx :: struct {
	fn:        Jsonpath_Emit_Proc,
	data:      rawptr,
	norm_path: string,
}

@(private = "file")
jp_api_bridge_emit :: proc(data: rawptr, bytes: []u8) -> bool {
	c := (^Jp_Api_Emit_Ctx)(data)
	return c.fn == nil || c.fn(c.data, bytes, c.norm_path)
}

@(private = "file")
jp_api_value_emit :: proc(ctx: rawptr, w: ^Query_Worker, v: query.Value, _: engine.Record_Meta, emit: engine.Emitter, norm_path: string, _: bool, _: bool) -> engine.Exec_Error {
	c := (^Jp_Api_Emit_Ctx)(ctx)
	c.norm_path = norm_path
	return emit_compact_json_value(w, v, emit)
}

// Evaluates compiled RFC 9535 JSONPath `prog` against `src` in `spec` using `Query_Session` routing,
// emitting compact JSON values and optional normalized paths through `engine`'s guarded emitter to `emit`.
@(require_results)
jsonpath_eval :: proc(
	prog: ^Jsonpath_Program,
	src: []u8,
	spec: Spec,
	emit: Jsonpath_Emit_Proc,
	emit_ctx: rawptr = nil,
	opts := Jsonpath_Eval_Options{},
	allocator := context.allocator,
) -> (res: Jsonpath_Eval_Result) {
	if _, ok := engine.entry_of_spec(spec); prog == nil || !ok {
		res.err = .Bad_Option
		return res
	}
	if opts.cancel != nil && intrinsics.atomic_load_explicit(opts.cancel, .Relaxed) != 0 {
		res.err = .Stopped
		return res
	}

	track_stats := opts.stats != nil
	t_all := engine.stats_tick_now() if track_stats else {}
	merged_budget := merge_budget(opts.read.budget, opts.budget)
	t_read := engine.stats_tick_now() if track_stats else {}
	eff_src, _, owned_src, derr := engine.maybe_decompress(src, spec, {max_output = engine.decompress_limit(merged_budget)}, allocator)
	if derr != .None {
		res.err, res.read_err = decompress_query_err(derr)
		return res
	}
	defer if owned_src { delete(eff_src, allocator) }
	if track_stats {
		opts.stats.read_ms += engine.stats_tick_ms(t_read)
	}

	// Direct projection does not compute RFC 9535 normalized paths or enforce evaluator step/heap budgets.
	serial_eval := opts.want_paths || merged_budget.memory > 0 || merged_budget.steps > 0
	t_plan := engine.stats_tick_now() if track_stats else {}
	eff_read, dec := query_route(&prog.plan, spec, opts.framing, opts.read, opts.budget, len(eff_src), disable_direct_extra = opts.want_paths || opts.hooks.value_emit != nil, serial_eval_ctx = serial_eval, disable_spine_parallel = true, where_mode = opts.want_paths)
	if track_stats {
		opts.stats.plan_ms += engine.stats_tick_ms(t_plan)
	}

	jctx := Jp_Api_Emit_Ctx{fn = emit, data = emit_ctx}
	s: Query_Session
	hooks := Session_Hooks{ctx = &jctx, value_emit = jp_api_value_emit} if opts.want_paths else opts.hooks
	session_init_jsonpath(&s, prog, {
		budget          = merged_budget,
		budget_exceeded = opts.budget_exceeded,
		want_paths      = opts.want_paths,
		cancel          = opts.cancel,
		hooks           = hooks,
		seed            = opts.read.seed,
	}, allocator)
	defer session_destroy(&s)

	w, wok := session_new_worker(&s, s.locked_alloc, true)
	if !wok {
		res.err = .Exceeded if merged_budget.memory > 0 else .No_Memory
		return res
	}
	defer session_free_worker(w)

	eres := session_execute_bytes(&s, w, &prog.plan, &dec, eff_src, {
		read            = eff_read,
		runner          = eff_read.runner,
		emit            = {fn = jp_api_bridge_emit, data = &jctx},
		disable_workers = serial_eval,
		stats           = opts.stats,
	})
	if track_stats {
		opts.stats.elapsed_ms += engine.stats_tick_ms(t_all)
	}
	qerr, rerr, _, _ := extract_query_outcome(&s, w, eres, merged_budget, allocator, want_msg = false)
	return {err = qerr, emitted = eres.emitted, read_err = rerr}
}

// Evaluates compiled stateless SQL `prog` against `src` in `spec` using `Query_Session` routing,
// emitting compact JSON row objects to `emit`. Caller frees owned error text with `sql_eval_result_destroy(&res)`.
@(require_results)
sql_eval :: proc(
	prog: ^Sql_Program,
	src: []u8,
	spec: Spec,
	emit: Sql_Emit_Proc,
	emit_ctx: rawptr = nil,
	opts := Sql_Eval_Options{},
	allocator := context.allocator,
) -> (res: Sql_Eval_Result) {
	res.allocator = allocator
	if _, ok := engine.entry_of_spec(spec); prog == nil || !ok {
		res.err, res.message = .Bad_Option, "invalid sql program or format spec"
		return res
	}
	if opts.cancel != nil && intrinsics.atomic_load_explicit(opts.cancel, .Relaxed) != 0 {
		res.err = .Stopped
		return res
	}

	track_stats := opts.stats != nil
	t_all := engine.stats_tick_now() if track_stats else {}
	// `.Concatenated` intentionally stays unframed so single top-level arrays still unpack as SQL rows.
	is_framed := opts.framing == .Lines || opts.framing == .Seq || opts.framing == .Elements || opts.framing == .Members
	plan := sql.plan_for_framing(prog, is_framed)

	merged_budget := merge_budget(opts.read.budget, opts.budget)
	t_read := engine.stats_tick_now() if track_stats else {}
	eff_src, _, owned_src, derr := engine.maybe_decompress(src, spec, {max_output = engine.decompress_limit(merged_budget)}, allocator)
	if derr != .None {
		res.err, res.read_err = decompress_query_err(derr)
		return res
	}
	defer if owned_src { delete(eff_src, allocator) }

	s: Query_Session
	session_init_sql(&s, prog, {
		budget          = merged_budget,
		budget_exceeded = opts.budget_exceeded,
		vars            = opts.vars,
		cancel          = opts.cancel,
		embed_host      = opts.embed_host,
		hooks           = opts.hooks,
		want_paths      = opts.want_paths,
		seed            = opts.read.seed,
	}, allocator)
	defer session_destroy(&s)

	if len(opts.aux) > 0 {
		aux_set, lres := engine.load_aux_sources(plan, opts.aux, allocator)
		if lres.err != .None {
			res.err = map_exec_error({err = lres.err, read_err = lres.read_err}, .None, merged_budget)
			res.read_err = lres.read_err
			return res
		}
		s.aux_set, s.has_aux = aux_set, true
		if prog.exec_mode == .Row_Stream_With_Aux || sql_is_parallel_pipeline(prog) {
			session_build_sql_join_cache(&s, allocator)
		}
	}
	if track_stats {
		opts.stats.read_ms += engine.stats_tick_ms(t_read)
	}

	can_par_pipe := sql_is_parallel_pipeline(prog)
	serial_eval := opts.want_paths || (prog.exec_mode == .Pipeline && !can_par_pipe) || (s.has_aux && s.sql_shared_joins == nil) || opts.embed_host != nil || merged_budget.memory > 0 || merged_budget.steps > 0
	t_plan := engine.stats_tick_now() if track_stats else {}
	eff_read, dec := query_route(plan, spec, opts.framing, opts.read, opts.budget, len(eff_src), disable_direct_extra = opts.want_paths || opts.cancel != nil || opts.hooks.value_emit != nil, has_pred_cb = true, serial_eval_ctx = serial_eval, where_mode = opts.want_paths)
	if track_stats {
		opts.stats.plan_ms += engine.stats_tick_ms(t_plan)
	}

	w, wok := session_new_worker(&s, s.locked_alloc, true)
	if !wok {
		res.err = s.merge.err_query_kind if (s.merge.has_err && s.merge.err_query_kind != .None) else (.Exceeded if merged_budget.memory > 0 else .No_Memory)
		if s.merge.err_msg != "" {
			if cl, cerr := strings.clone(s.merge.err_msg, allocator); cerr == nil && len(cl) > 0 {
				res.message, res.message_owned = cl, true
			}
		}
		return res
	}
	defer session_free_worker(w)
	w.sql_framed = is_framed
	w.sql_reset_on_taint = dec.framing == .Single

	eres: engine.Exec_Result
	emitted: u64
	if !sql_uses_main_input(prog) {
		t_eval := engine.stats_tick_now() if track_stats else {}
		eres.err = session_eval_sql_value(w, query.NULL, false, {}, {fn = emit, data = emit_ctx})
		emitted = w.out_count
		if track_stats {
			opts.stats.eval_ms += engine.stats_tick_ms(t_eval)
			opts.stats.bytes_in = u64(len(eff_src))
			opts.stats.records_matched = emitted
		}
	} else {
		eres = session_execute_bytes(&s, w, plan, &dec, eff_src, {
			read            = eff_read,
			runner          = eff_read.runner,
			emit            = {fn = emit, data = emit_ctx},
			disable_workers = serial_eval,
			stats           = opts.stats,
		})
		emitted = eres.emitted
	}
	// Internal SQL LIMIT stops engine scanning early without representing a caller-initiated stop.
	if eres.err == .Stopped && w.sql_run.limit_reached && s.merge.err_query_kind != .Write_Error && w.err_query_kind != .Write_Error {
		eres.err = .None
	}
	if eres.err == .None && prog.exec_mode == .Pipeline {
		t_pipe := engine.stats_tick_now() if track_stats else {}
		extra, fee := session_finish_sql_pipeline(w, {fn = emit, data = emit_ctx})
		if track_stats {
			opts.stats.eval_ms += engine.stats_tick_ms(t_pipe)
		}
		emitted += extra
		if fee != .None {
			eres.err = fee
		}
	}
	if track_stats {
		opts.stats.elapsed_ms += engine.stats_tick_ms(t_all)
	}
	res.emitted = emitted
	res.err, res.read_err, res.message, res.message_owned = extract_query_outcome(&s, w, eres, merged_budget, allocator)
	return res
}

@(private = "file")
Xpath_Api_Bridge :: struct {
	h:       ^query.Heap,
	buf:     [dynamic]u8,
	emit:    Xpath_Emit_Proc,
	ctx:     rawptr,
	emitted: u64,
	werr:    Query_Error,
}

@(private = "file")
xpath_api_cb :: proc(data: rawptr, v: query.Value) -> bool {
	b := (^Xpath_Api_Bridge)(data)
	defer query.release(b.h, v)
	clear(&b.buf)
	if query.write_json(b.h, &b.buf, v) != .Ok {
		e := query.take_error(b.h)
		defer query.destroy_error(b.h, &e)
		if e.kind == .Memory {
			b.werr = .Exceeded if b.h.limit > 0 else .No_Memory
		} else if e.kind == .Depth || e.kind == .Budget {
			b.werr = .Exceeded
		} else {
			b.werr = .Write_Error
		}
		return false
	}
	if b.emit != nil && !b.emit(b.ctx, b.buf[:]) {
		return false
	}
	b.emitted += 1
	return true
}

// Evaluates compiled XPath 1.0 `prog` against `src` in `spec`, emitting compact JSON values to `emit`.
// Caller frees any owned error message with `xpath_eval_result_destroy(&res)`.
@(require_results)
xpath_eval :: proc(
	prog: ^Xpath_Program,
	src: []u8,
	spec: Spec,
	emit: Xpath_Emit_Proc,
	emit_ctx: rawptr = nil,
	opts := Xpath_Eval_Options{},
	allocator := context.allocator,
) -> (res: Xpath_Eval_Result) {
	res.allocator = allocator
	if _, ok := engine.entry_of_spec(spec); prog == nil || !ok {
		res.err, res.message = .Bad_Option, "invalid xpath program or format spec"
		return res
	}
	if opts.cancel != nil && intrinsics.atomic_load_explicit(opts.cancel, .Relaxed) != 0 {
		res.err = .Stopped
		return res
	}

	merged_budget := merge_budget(opts.read.budget, opts.budget)
	eff_src, _, owned_src, derr := engine.maybe_decompress(src, spec, {max_output = engine.decompress_limit(merged_budget)}, allocator)
	if derr != .None {
		res.err, res.read_err = decompress_query_err(derr)
		return res
	}
	defer if owned_src { delete(eff_src, allocator) }

	eff_read := opts.read
	eff_read.budget = merged_budget
	doc, berr := engine.build(eff_src, spec, eff_read, allocator)
	if berr != nil {
		res.read_err = berr
		_, is_exc := berr.(tape.Exceeded)
		_, is_mem := berr.(runtime.Allocator_Error)
		if is_exc {
			res.err = .Exceeded
		} else if is_mem {
			res.err = .Exceeded if merged_budget.memory > 0 else .No_Memory
		} else {
			res.err = .Read_Error
		}
		return res
	}
	defer tape.destroy_document(&doc)

	h: query.Heap
	query.heap_init(&h, allocator, merged_budget.memory, clamp_depth(merged_budget.depth), opts.read.seed)
	defer query.heap_destroy(&h)

	doc_val, dst := query.document_value(&h, doc, owned = false)
	if dst != .Ok {
		res.err = .Exceeded if merged_budget.memory > 0 else .No_Memory
		return res
	}
	defer query.release(&h, doc_val)

	d_block: ^query.Doc_Block
	if doc_val.kind == .Node {
		d_block = (^query.Doc_Block)(doc_val.p)
	}

	bridge := Xpath_Api_Bridge{h = &h, emit = emit, ctx = emit_ctx}
	bridge.buf.allocator = query.heap_allocator(&h)
	defer delete(bridge.buf)

	end, emsg := xpath.eval(prog, &h, &doc, d_block, tape.ROOT, xpath_api_cb, &bridge, {
		fold       = opts.fold,
		namespaces = opts.namespaces,
		budget     = merged_budget,
		cancel     = opts.cancel,
	})
	res.emitted = bridge.emitted
	if bridge.werr != .None {
		res.err = bridge.werr
		return res
	}
	switch end {
	case .Done:    res.err = .None
	case .Stopped: res.err = .Stopped
	case .Tainted: res.err = .Tainted
	case .Exceeded:
		if (h.err.kind == .Memory || emsg == "out of memory") && merged_budget.memory == 0 {
			res.err = .No_Memory
		} else {
			res.err = .Exceeded
		}
		if len(emsg) > 0 {
			if cl, cerr := strings.clone(emsg, allocator); cerr == nil && len(cl) > 0 {
				res.message, res.message_owned = cl, true
			}
		}
	case .Failed:
		res.err = .Failed
		if len(emsg) > 0 {
			if cl, cerr := strings.clone(emsg, allocator); cerr == nil && len(cl) > 0 {
				res.message, res.message_owned = cl, true
			}
		}
	}
	return res
}

// Evaluates compiled XPath 1.0 `prog` against an already-built `doc` on caller-owned `h`,
// invoking `emit(emit_ctx, v)` for each result value (callback owns `v` and must release it).
// `opts.read` is ignored because `doc` is already built.
Xpath_Value_Emit_Proc :: #type proc(ctx: rawptr, v: query.Value) -> bool

@(require_results)
xpath_eval_doc :: proc(
	prog: ^Xpath_Program,
	h: ^query.Heap,
	doc: ^tape.Document,
	d_block: ^query.Doc_Block,
	emit: Xpath_Value_Emit_Proc,
	emit_ctx: rawptr = nil,
	opts := Xpath_Eval_Options{},
) -> (err: Query_Error, msg: string) {
	if prog == nil || h == nil || doc == nil {
		return .Bad_Option, "invalid xpath evaluation arguments"
	}
	end, emsg := xpath.eval(prog, h, doc, d_block, tape.ROOT, emit, emit_ctx, {
		fold       = opts.fold,
		namespaces = opts.namespaces,
		budget     = opts.budget,
		cancel     = opts.cancel,
	})
	switch end {
	case .Done:    return .None, ""
	case .Stopped: return .Stopped, ""
	case .Tainted: return .Tainted, ""
	case .Exceeded:
		if (h.err.kind == .Memory || emsg == "out of memory") && opts.budget.memory == 0 && h.limit == 0 {
			return .No_Memory, emsg
		}
		return .Exceeded, emsg
	case .Failed:  return .Failed, emsg
	}
	return .Failed, emsg
}

// XPath 1.0 callback matching `xml.Xinclude_Xpointer_Proc` for evaluating `xpointer(...)` schemes in XInclude.
@(require_results)
xinclude_xpointer_xpath :: proc(
	_: rawptr,
	doc: ^tape.Document,
	expr: string,
	allocator: runtime.Allocator,
) -> (
	nodes: []tape.Node_Index,
	ok: bool,
) {
	prog, cerr := xpath.compile(expr, {}, allocator)
	if cerr.kind != .None || prog == nil {
		if prog != nil {
			xpath.destroy_program(prog)
		}
		return nil, false
	}
	defer xpath.destroy_program(prog)
	ns, end, _ := xpath.eval_nodes(prog, doc, tape.ROOT, {}, allocator)
	if end != .Done {
		delete(ns, allocator)
		return nil, false
	}
	return ns, true
}

@(private = "file")
decompress_query_err :: proc "contextless" (err: engine.Decompress_Error) -> (qerr: Query_Error, rerr: tape.Error) {
	switch err {
	case .None:           return .None, nil
	case .Limit_Exceeded: return .Exceeded, tape.Exceeded{at = 0, kind = .Memory}
	case .Out_Of_Memory:  return .No_Memory, runtime.Allocator_Error.Out_Of_Memory
	case .Unsupported:    return .Bad_Option, tape.Bad_Option{"compression"}
	case .Invalid:        return .Read_Error, tape.Fault{at = 0, kind = .Bad_Char}
	}
	return .Read_Error, tape.Fault{at = 0, kind = .Bad_Char}
}

@(private = "file")
map_exec_error :: proc "contextless" (eres: engine.Exec_Result, inner: Query_Error, budget: tape.Budget) -> Query_Error {
	switch eres.err {
	case .None:        return .None
	case .Stopped:     return .Stopped
	case .Halted:      return .Halted
	case .Tainted:     return .Tainted
	case .No_Memory:   return .Exceeded if budget.memory > 0 else .No_Memory
	case .Unsupported: return .Bad_Option
	case .Read_Error:
		_, is_exc := eres.read_err.(tape.Exceeded)
		return .Exceeded if is_exc else .Read_Error
	case .Failed:
		return inner if (inner != .None && inner != .Stopped) else .Failed
	case .Write_Error:
		return inner if (inner != .None && inner != .Stopped) else .Write_Error
	}
	return .Failed
}

Overlay_Apply_Jq_Result :: struct {
	qerr:          Query_Error,
	edit_err:      ops_edit.Error,
	message:       string,
	message_owned: bool,
	allocator:     runtime.Allocator,
}

overlay_apply_jq_result_destroy :: proc(res: ^Overlay_Apply_Jq_Result) {
	if res == nil {
		return
	}
	if res.message_owned && len(res.message) > 0 {
		delete(res.message, res.allocator)
	}
	res^ = {}
}

// Evaluates compiled jq update program `prog` against the current state of `ov` (preserving document-origin
// provenance) and reconciles the single resulting value back onto `ov`.
@(require_results)
overlay_apply_jq :: proc(
	ov: ^ops_edit.Overlay,
	prog: ^Jq_Program,
	budget := tape.Budget{},
	allocator := context.allocator,
) -> (res: Overlay_Apply_Jq_Result) {
	res.allocator = allocator
	if ov == nil || ov.base == nil {
		res.qerr, res.message = .Bad_Option, "overlay_apply_jq requires an initialized overlay"
		return res
	}
	if prog == nil || prog.prog == nil {
		res.qerr, res.message = .Bad_Option, "nil jq program"
		return res
	}

	h: query.Heap
	query.heap_init(&h, allocator, budget.memory, clamp_depth(budget.depth))
	defer query.heap_destroy(&h)

	orig_base := ov.base
	if len(orig_base.nodes) == 0 {
		res.qerr, res.message = .Failed, "overlay base document is empty"
		return res
	}

	// Build an evaluation view backed by a heap `Doc_Block` copy of `ov.base^` and keep that
	// `Doc_Block` alive through `reconcile_overlay`. Binding `ov.base = reconcile_base` for the
	// reconciliation call preserves base-document provenance (`&db.doc == ov.base`) for untouched
	// nodes (Excel formulas, scalar formatting, YAML comments, and array LCS anchors).
	reconcile_base: ^tape.Document
	inp: query.Value
	keep_ref := query.ABSENT
	defer if keep_ref.kind != .Absent { query.release(&h, keep_ref) }

	if ov.dirty {
		ov_val, bdoc, ost := query.overlay_from_existing(&h, ov)
		if ost != .Ok {
			e := query.take_error(&h)
			defer query.destroy_error(&h, &e)
			res.qerr = .Exceeded if (e.kind == .Memory && budget.memory > 0) else (.No_Memory if e.kind == .Memory else .Failed)
			return res
		}
		db_keep, dok := query.overlay_base_root(ov_val)
		if !dok {
			query.release(&h, ov_val)
			res.qerr, res.message = .Failed, "failed to prepare overlay evaluation view"
			return res
		}
		keep_ref = db_keep
		inp = ov_val
		reconcile_base = bdoc
	} else {
		ov_val, tmp_ov, ost := query.overlay_from_doc(&h, orig_base^, doc_owned = false)
		if ost != .Ok {
			res.qerr = .Exceeded if budget.memory > 0 else .No_Memory
			return res
		}
		keep_ref = ov_val
		doc_inp, dok := query.overlay_base_root(ov_val)
		if !dok {
			res.qerr, res.message = .Failed, "failed to prepare base document view"
			return res
		}
		inp = doc_inp
		reconcile_base = tmp_ov.base
	}

	Collect_Ctx :: struct {
		outs: [dynamic]query.Value,
		oom:  bool,
	}
	cctx := Collect_Ctx{outs = make([dynamic]query.Value, 0, 2, allocator)}
	defer {
		for v in cctx.outs { query.release(&h, v) }
		delete(cctx.outs)
	}

	collect_cb :: proc(data: rawptr, v: query.Value, heap: ^query.Heap) -> bool {
		c := (^Collect_Ctx)(data)
		if len(c.outs) >= 2 {
			query.release(heap, v)
			return false
		}
		if _, aerr := append(&c.outs, v); aerr != nil {
			query.release(heap, v)
			c.oom = true
			return false
		}
		return true
	}

	run: jq.Run
	steps := int(min(budget.steps, u64(max(int)))) if budget.steps > 0 else 0
	jq.run_init(&run, prog.prog, &h, nil, jq.Run_Options{steps = steps, keep_origins = true})
	defer jq.run_destroy(&run)

	end := jq.run_value(&run, inp, collect_cb, &cctx)
	if cctx.oom {
		res.qerr = .No_Memory
		return res
	}
	switch end {
	case .Done:
	case .Stopped:
		if len(cctx.outs) > 1 {
			res.qerr, res.message = .Failed, "jq update filter must produce exactly 1 output"
			return res
		}
		res.qerr = .Stopped
		return res
	case .Halted:
		res.qerr = .Halted
		hs := jq.run_halt(&run)
		if msg := session_format_halt_text(&h, hs, allocator); len(msg) > 0 {
			res.message, res.message_owned = msg, true
		} else {
			res.message = "jq update program halted"
		}
		return res
	case .Tainted:
		res.qerr, res.message = .Tainted, "partial document read miss"
		return res
	case .Failed:
		e := query.take_error(&h)
		defer query.destroy_error(&h, &e)
		if e.kind == .Budget || e.kind == .Depth || (e.kind == .Memory && budget.memory > 0) {
			res.qerr = .Exceeded
		} else if e.kind == .Memory {
			res.qerr = .No_Memory
		} else {
			res.qerr = .Failed
		}
		if msg := jq.error_message(&h, &e, allocator); len(msg) > 0 {
			res.message, res.message_owned = msg, true
		} else if len(e.detail) > 0 {
			if cl, cerr := strings.clone(e.detail, allocator); cerr == nil && len(cl) > 0 {
				res.message, res.message_owned = cl, true
			}
		}
		return res
	}

	if len(cctx.outs) != 1 {
		res.qerr, res.message = .Failed, "jq update filter must produce exactly 1 output"
		return res
	}
	ov.base = reconcile_base
	defer ov.base = orig_base
	if rerr := query.reconcile_overlay(&h, ov, cctx.outs[0]); rerr != nil {
		res.edit_err = rerr
		return res
	}
	return res
}
