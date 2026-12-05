package stury

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:jq"
import "stury:jsonpath"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/rules"
import schema_pkg "stury:lib/schema/schema"
import "stury:sql"

// Query frontend convenience wrappers (`jq`, RFC 9535 `jsonpath`, and stateless `sql`) and native multi-source joins routed through `stury:engine`.

// jq frontend compile/destroy entry points.
// Caches the analyzed `jq.Plan` at compile time so `jq_run` avoids re-analyzing the AST per invocation
// and can safely share a single `^Jq_Program` concurrently across threads.
Jq_Program :: struct {
	prog:      ^jq.Program,
	plan:      jq.Plan,
	has_plan:  bool,
	allocator: runtime.Allocator,
}

@(private = "file")
wrap_jq_program :: proc(inner: ^jq.Program, errors: []jq.Compile_Error, allocator: runtime.Allocator) -> (prog: ^Jq_Program, out_errors: []jq.Compile_Error) {
	if inner == nil {
		return nil, errors
	}
	w, err := new(Jq_Program, allocator)
	if err != nil {
		jq.destroy_program(inner)
		return nil, nil
	}
	w.prog = inner
	w.allocator = allocator
	if len(errors) == 0 {
		w.plan = jq.analyze(inner, {}, allocator)
		w.has_plan = true
	}
	return w, errors
}

// Builds the standard 4-language `query.Embed_Registry` (`~jq`, `~sql`, `~jsonpath`, `~css`).
embed_registry :: proc "contextless" () -> query.Embed_Registry {
	reg: query.Embed_Registry
	reg.providers[.Jq] = jq.embed_provider()
	reg.providers[.Sql] = sql.embed_provider()
	reg.providers[.Jsonpath] = jsonpath.embed_provider()
	reg.providers[.Css] = engine.css_embed_provider()
	return reg
}

jq_compile :: proc(src: string, opts: jq.Compile_Options = {}, allocator := context.allocator) -> (prog: ^Jq_Program, errors: []jq.Compile_Error) {
	eff := opts
	reg: query.Embed_Registry
	if eff.embed == nil {
		reg = embed_registry()
		eff.embed = &reg
	}
	inner, errs := jq.compile(src, eff, allocator)
	return wrap_jq_program(inner, errs, allocator)
}

jq_compile_with_joins :: proc(src: string, opts: jq.Compile_Options = {}, allocator := context.allocator) -> (prog: ^Jq_Program, errors: []jq.Compile_Error) {
	eff := opts
	reg: query.Embed_Registry
	if eff.embed == nil {
		reg = embed_registry()
		eff.embed = &reg
	}
	inner, errs := jq.compile_with_joins(src, eff, allocator)
	return wrap_jq_program(inner, errs, allocator)
}

jq_destroy :: proc(prog: ^Jq_Program) {
	if prog == nil {
		return
	}
	if prog.has_plan {
		jq.destroy_plan(&prog.plan)
	}
	jq.destroy_program(prog.prog)
	free(prog, prog.allocator)
}

// Native jq and query-heap relational hash-join helpers.
Join_Index_Mode :: jq.Join_Index_Mode

jq_join_lookup_object :: proc(
	h: ^query.Heap,
	right_collection: query.Value,
	key_prog: ^Jq_Program,
	mode := Join_Index_Mode.Last,
	hooks: ^jq.Hooks = nil,
	globals: []query.Value = nil,
	steps := 0,
) -> (res: query.Value, status: query.Status) {
	return jq.join_lookup_object(h, right_collection, key_prog.prog if key_prog != nil else nil, mode, hooks, globals, steps)
}

jq_join_hash_eval :: proc(
	h: ^query.Heap,
	left_collection: query.Value,
	right_idx: ^query.Hash_Index,
	left_key_prog: ^Jq_Program,
	kind := query.Join_Kind.Inner,
	combine := query.Join_Combine.Pair,
	hooks: ^jq.Hooks = nil,
	globals: []query.Value = nil,
	steps := 0,
) -> (res: query.Value, status: query.Status) {
	return jq.join_hash_eval(h, left_collection, right_idx, left_key_prog.prog if left_key_prog != nil else nil, kind, combine, hooks, globals, steps)
}

hash_join_fields :: query.hash_join_fields

// Multi-source auxiliary loading and streaming join execution over any format spec.
Aux_Source :: engine.Aux_Source
Aux_Set :: engine.Aux_Set
load_aux_sources :: engine.load_aux_sources
aux_binding_for :: engine.aux_binding_for
aux_binding_to_value :: engine.aux_binding_to_value
aux_binding_hash_index :: engine.aux_binding_hash_index
execute_with_sources :: engine.execute_with_sources

// JSONPath frontend compile/destroy entry points.
Jsonpath_Program :: jsonpath.Program
jsonpath_compile :: jsonpath.compile
jsonpath_destroy :: jsonpath.destroy_program

// Stateless SQL frontend compile/destroy entry points.
Sql_Program :: sql.Program
Sql_Compile_Options :: sql.Compile_Options
Sql_Compile_Error :: sql.Compile_Error
sql_destroy :: sql.destroy_program
sql_destroy_compile_error :: sql.destroy_compile_error

sql_compile :: proc(src: string, opts := Sql_Compile_Options{}, allocator := context.allocator) -> (prog: ^Sql_Program, err: Sql_Compile_Error) {
	eff := opts
	reg: query.Embed_Registry
	if eff.embed == nil {
		reg = embed_registry()
		eff.embed = &reg
	}
	return sql.compile(src, eff, allocator)
}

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
	read:    tape.Options,
	budget:  tape.Budget,
	framing: engine.Framing,
	cancel:  ^u32, // optional external cancellation flag; non-zero aborts uncatchably (`err = .Stopped, cancelled = true`)
}

Jq_Run_Result :: struct {
	err:           Query_Error,
	emitted:       u64,
	read_err:      tape.Error,
	message:       string,
	message_owned: bool,
	cancelled:     bool,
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
	want_paths: bool,
	read:       tape.Options,
	budget:     tape.Budget,
	framing:    engine.Framing,
}

Jsonpath_Eval_Result :: struct {
	err:      Query_Error,
	emitted:  u64,
	read_err: tape.Error,
}

Jq_Emit_Proc :: #type proc(ctx: rawptr, json_bytes: []u8) -> bool

Jsonpath_Emit_Proc :: #type proc(ctx: rawptr, json_bytes: []u8, norm_path: string) -> bool

Sql_Eval_Options :: struct {
	read:       tape.Options,
	budget:     tape.Budget,
	framing:    engine.Framing,
	aux:        []engine.Aux_Source,
	cancel:     ^u32,
	embed_host: ^query.Embed_Host,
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
memory_err_kind :: #force_inline proc "contextless" (budget: tape.Budget) -> Query_Error {
	return .Exceeded if budget.memory > 0 else .No_Memory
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
) -> (eff_read: tape.Options, dec: engine.Decision) {
	eff_read = read
	eff_read.budget = merge_budget(read.budget, budget)
	route_opts := engine.Route_Options {
		runner                    = eff_read.runner,
		dups                      = eff_read.dups,
		input_bytes               = src_len,
		serial_eval_ctx           = serial_eval_ctx,
		allow_rerun_whole         = true,
		disable_projection_direct = disable_direct_extra || eff_read.budget.steps > 0 || eff_read.budget.memory > 0,
		disable_spine_parallel    = disable_spine_parallel,
		disable_conditional_whole = !has_pred_cb && plan != nil && plan.hints.conditional.cmp.op == .None,
	}
	dec = engine.decide(plan, spec, framing, route_opts)
	return
}

@(private = "file")
classify_write_fail :: proc(h: ^query.Heap, budget: tape.Budget) -> (Query_Error, engine.Exec_Error) {
	e := query.take_error(h)
	defer query.destroy_error(h, &e)
	if e.kind == .Memory {
		k := memory_err_kind(budget)
		return k, .Failed if k == .Exceeded else .No_Memory
	}
	if e.kind == .Depth || e.kind == .Budget {
		return .Exceeded, .Failed
	}
	return .Write_Error, .Write_Error
}

@(private = "file")
Query_Eval_Base :: struct {
	budget:     tape.Budget,
	alloc:      runtime.Allocator,
	emit:       engine.Emitter,
	buf:        [dynamic]u8,
	err_kind:   Query_Error,
	write_fail: bool,
}

@(private = "file")
emit_query_value :: proc(base: ^Query_Eval_Base, h: ^query.Heap, v: query.Value) -> bool {
	defer query.release(h, v)
	clear(&base.buf)
	if query.write_json(h, &base.buf, v) != .Ok {
		base.write_fail = true
		return false
	}
	return engine.emit_bytes(base.emit, base.buf[:])
}

@(private = "file")
open_eval_doc :: proc(base: ^Query_Eval_Base, h: ^query.Heap, doc: ^tape.Document, emit: engine.Emitter) -> (val: query.Value, err: engine.Exec_Error) {
	base.emit, base.write_fail, base.err_kind = emit, false, .None
	h.tainted = false
	query.clear_error(h)
	v, status := query.document_value(h, doc^, owned = false)
	if status != .Ok {
		base.err_kind = memory_err_kind(base.budget)
		return {}, .Failed if base.err_kind == .Exceeded else .No_Memory
	}
	return v, .None
}

@(private = "file")
finish_stopped :: proc(base: ^Query_Eval_Base, h: ^query.Heap) -> engine.Exec_Error {
	if !base.write_fail {
		return .Stopped
	}
	k, ee := classify_write_fail(h, base.budget)
	base.err_kind = k
	return ee
}

@(private = "file")
Jq_Eval_State :: struct {
	base:           Query_Eval_Base,
	prog:           ^jq.Program,
	hooks:          jq.Hooks,
	h:              query.Heap,
	run:            jq.Run,
	ready:          bool,
	cancel:         ^u32,
	cancelled:      bool,
	err_msg:        string,
	err_owned:      bool,
	err_lock:       sync.Mutex,
	err_worker_idx: int,
}

@(private = "file")
jq_worker_init :: proc(parent_ctx: rawptr, _: int, alloc: runtime.Allocator) -> rawptr {
	parent := (^Jq_Eval_State)(parent_ctx)
	w, aerr := new(Jq_Eval_State, alloc)
	if aerr != nil {
		return nil
	}
	w.base = {budget = parent.base.budget, alloc = alloc}
	w.base.buf.allocator = alloc
	w.prog = parent.prog
	w.cancel = parent.cancel
	return rawptr(w)
}

@(private = "file")
jq_worker_fini :: proc(parent_ctx: rawptr, worker_idx: int, worker_ctx: rawptr) {
	if worker_ctx == nil {
		return
	}
	parent := (^Jq_Eval_State)(parent_ctx)
	w := (^Jq_Eval_State)(worker_ctx)
	if w.base.err_kind != .None || w.cancelled || len(w.err_msg) > 0 {
		sync.mutex_guard(&parent.err_lock)
		if worker_idx < parent.err_worker_idx {
			parent.err_worker_idx = worker_idx
			parent.base.err_kind = w.base.err_kind
			parent.base.write_fail = w.base.write_fail
			parent.cancelled = w.cancelled
			if parent.err_owned && len(parent.err_msg) > 0 {
				delete(parent.err_msg, w.base.alloc)
			}
			parent.err_msg, parent.err_owned = w.err_msg, w.err_owned
			w.err_msg, w.err_owned = "", false
		}
	}
	if w.err_owned && len(w.err_msg) > 0 {
		delete(w.err_msg, w.base.alloc)
	}
	if w.ready {
		jq.run_destroy(&w.run)
		query.heap_destroy(&w.h)
	}
	delete(w.base.buf)
	free(w, w.base.alloc)
}

@(private = "file")
jq_value_sink :: proc(data: rawptr, v: query.Value, h: ^query.Heap) -> bool {
	return emit_query_value(&((^Jq_Eval_State)(data)).base, h, v)
}

@(private = "file")
jq_eval_doc_cb :: proc(ctx: rawptr, doc: ^tape.Document, _: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	if ctx == nil {
		return .No_Memory
	}
	st := (^Jq_Eval_State)(ctx)
	if !st.ready {
		query.heap_init(&st.h, st.base.alloc, st.base.budget.memory, clamp_depth(st.base.budget.depth))
		st.hooks = jq.Hooks{markup = engine.markup_hook, parse_json = engine.parse_json_hook}
		steps := int(min(st.base.budget.steps, u64(max(int))))
		if st.cancel != nil {
			jq.run_init(&st.run, st.prog, &st.h, nil, &st.hooks, jq.Run_Options{steps = steps, cancel = st.cancel})
		} else {
			jq.run_init(&st.run, st.prog, &st.h, nil, &st.hooks, steps)
		}
		st.ready = true
	}
	input, open_err := open_eval_doc(&st.base, &st.h, doc, emit)
	if open_err != .None {
		return open_err
	}

	end := jq.run_value(&st.run, input, jq_value_sink, st)
	if jq.run_cancelled(&st.run) {
		st.cancelled = true
		st.base.err_kind = .Stopped
		return .Stopped
	}
	switch end {
	case .Done:
		return .None
	case .Stopped:
		return finish_stopped(&st.base, &st.h)
	case .Halted:
		st.base.err_kind = .Halted
		return .Halted
	case .Tainted:
		return .Tainted
	case .Failed:
		e := query.take_error(&st.h)
		defer query.destroy_error(&st.h, &e)
		switch e.kind {
		case .Memory:
			st.base.err_kind = memory_err_kind(st.base.budget)
		case .Budget, .Depth:
			st.base.err_kind = .Exceeded
		case .None, .Raised, .Zero_Divisor, .Types, .Range, .Parse, .Pattern:
			st.base.err_kind = .Failed
		}
		if st.err_owned && len(st.err_msg) > 0 {
			delete(st.err_msg, st.base.alloc)
			st.err_msg, st.err_owned = "", false
		}
		if msg := jq.error_message(&st.h, &e, st.base.alloc); len(msg) > 0 {
			st.err_msg, st.err_owned = msg, true
		}
		return .No_Memory if st.base.err_kind == .No_Memory else .Failed
	}
	return .None
}

// Runs compiled jq program `prog` against `src` in `spec` using `engine` routing and emits compact JSON outputs to `emit`.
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

	merged_budget := merge_budget(opts.read.budget, opts.budget)
	eff_src, _, owned_src, derr := engine.maybe_decompress(src, spec, {max_output = merged_budget.memory}, allocator)
	if derr != .None {
		res.err, res.read_err = decompress_query_err(derr)
		return res
	}
	defer if owned_src { delete(eff_src, allocator) }
	serial_eval := merged_budget.memory > 0 || merged_budget.steps > 0
	eff_read, dec := query_route(&prog.plan.contract, spec, opts.framing, opts.read, opts.budget, len(eff_src), disable_direct_extra = opts.cancel != nil, serial_eval_ctx = serial_eval, disable_spine_parallel = true)

	st := Jq_Eval_State {
		base           = {budget = eff_read.budget, alloc = allocator, buf = make([dynamic]u8, 0, 256, allocator)},
		prog           = prog.prog,
		cancel         = opts.cancel,
		err_worker_idx = max(int),
	}
	defer {
		if st.ready {
			jq.run_destroy(&st.run)
			query.heap_destroy(&st.h)
		}
		delete(st.base.buf)
	}

	wh := engine.Worker_Hooks{init = jq_worker_init, fini = jq_worker_fini} if !serial_eval else engine.Worker_Hooks{}
	eres := engine.execute(&prog.plan.contract, &dec, eff_src, {
		eval                 = jq_eval_doc_cb,
		eval_ctx             = rawptr(&st),
		workers              = wh,
		emit                 = {fn = emit, data = emit_ctx},
		read                 = eff_read,
		runner               = eff_read.runner,
		rerun_whole_on_taint = true,
		allocator            = allocator,
	})
	res.emitted, res.read_err = eres.emitted, eres.read_err
	res.err = map_exec_error(eres, st.base.err_kind)
	if eres.err == .Failed || eres.err == .Write_Error {
		res.message, res.message_owned = st.err_msg, st.err_owned
	} else if st.err_owned && len(st.err_msg) > 0 {
		delete(st.err_msg, allocator)
	}
	if eres.err == .Stopped {
		res.cancelled = st.cancelled && opts.cancel != nil && intrinsics.atomic_load_explicit(opts.cancel, .Relaxed) != 0
	}
	return res
}

@(private = "file")
Jsonpath_Eval_State :: struct {
	base:           Query_Eval_Base,
	prog:           ^jsonpath.Program,
	h:              query.Heap,
	ready:          bool,
	want_paths:     bool,
	user_emit:      Jsonpath_Emit_Proc,
	user_ctx:       rawptr,
	cur_norm_path:  string,
	err_lock:       sync.Mutex,
	err_worker_idx: int,
}

@(private = "file")
jsonpath_worker_init :: proc(parent_ctx: rawptr, _: int, alloc: runtime.Allocator) -> rawptr {
	parent := (^Jsonpath_Eval_State)(parent_ctx)
	w, aerr := new(Jsonpath_Eval_State, alloc)
	if aerr != nil {
		return nil
	}
	w.base = {budget = parent.base.budget, alloc = alloc}
	w.base.buf.allocator = alloc
	w.prog = parent.prog
	w.want_paths = parent.want_paths
	return rawptr(w)
}

@(private = "file")
jsonpath_worker_fini :: proc(parent_ctx: rawptr, worker_idx: int, worker_ctx: rawptr) {
	if worker_ctx == nil {
		return
	}
	parent := (^Jsonpath_Eval_State)(parent_ctx)
	w := (^Jsonpath_Eval_State)(worker_ctx)
	if w.base.err_kind != .None {
		sync.mutex_guard(&parent.err_lock)
		if worker_idx < parent.err_worker_idx {
			parent.err_worker_idx = worker_idx
			parent.base.err_kind = w.base.err_kind
			parent.base.write_fail = w.base.write_fail
		}
	}
	if w.ready {
		query.heap_destroy(&w.h)
	}
	delete(w.base.buf)
	free(w, w.base.alloc)
}

@(private = "file")
jsonpath_bridge_emit :: proc(data: rawptr, bytes: []u8) -> bool {
	st := (^Jsonpath_Eval_State)(data)
	return st.user_emit == nil || st.user_emit(st.user_ctx, bytes, st.cur_norm_path)
}

@(private = "file")
jsonpath_value_sink :: proc(data: rawptr, v: query.Value, norm_path: string) -> bool {
	st := (^Jsonpath_Eval_State)(data)
	st.cur_norm_path = norm_path
	return emit_query_value(&st.base, &st.h, v)
}

@(private = "file")
jsonpath_eval_doc_cb :: proc(ctx: rawptr, doc: ^tape.Document, _: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	if ctx == nil {
		return .No_Memory
	}
	st := (^Jsonpath_Eval_State)(ctx)
	st.cur_norm_path = ""
	if !st.ready {
		query.heap_init(&st.h, st.base.alloc, st.base.budget.memory, clamp_depth(st.base.budget.depth))
		st.ready = true
	}
	root, open_err := open_eval_doc(&st.base, &st.h, doc, emit)
	if open_err != .None {
		return open_err
	}
	defer query.release(&st.h, root)

	switch jsonpath.eval(st.prog, &st.h, root, jsonpath_value_sink, st, {want_paths = st.want_paths, budget = st.base.budget}) {
	case .Done:
		return .None
	case .Stopped:
		return finish_stopped(&st.base, &st.h)
	case .Tainted:
		return .Tainted
	case .Exceeded:
		st.base.err_kind = .Exceeded
		return .Failed
	case .Failed:
		e := query.take_error(&st.h)
		defer query.destroy_error(&st.h, &e)
		if e.kind == .Memory {
			st.base.err_kind = memory_err_kind(st.base.budget)
			return .Failed if st.base.err_kind == .Exceeded else .No_Memory
		}
		st.base.err_kind = .Failed
		return .Failed
	}
	return .None
}

// Evaluates compiled RFC 9535 JSONPath `prog` against `src` in `spec` using `engine` routing,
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

	// Direct projection does not compute RFC 9535 normalized paths or enforce evaluator step/heap budgets.
	merged_budget := merge_budget(opts.read.budget, opts.budget)
	eff_src, _, owned_src, derr := engine.maybe_decompress(src, spec, {max_output = merged_budget.memory}, allocator)
	if derr != .None {
		res.err, res.read_err = decompress_query_err(derr)
		return res
	}
	defer if owned_src { delete(eff_src, allocator) }
	serial_eval := opts.want_paths || merged_budget.memory > 0 || merged_budget.steps > 0
	eff_read, dec := query_route(&prog.plan, spec, opts.framing, opts.read, opts.budget, len(eff_src), disable_direct_extra = opts.want_paths, serial_eval_ctx = serial_eval, disable_spine_parallel = true)

	st := Jsonpath_Eval_State {
		base           = {budget = eff_read.budget, alloc = allocator, buf = make([dynamic]u8, 0, 256, allocator)},
		prog           = prog,
		want_paths     = opts.want_paths,
		user_emit      = emit,
		user_ctx       = emit_ctx,
		err_worker_idx = max(int),
	}
	defer {
		if st.ready {
			query.heap_destroy(&st.h)
		}
		delete(st.base.buf)
	}

	wh := engine.Worker_Hooks{init = jsonpath_worker_init, fini = jsonpath_worker_fini} if !serial_eval else engine.Worker_Hooks{}
	eres := engine.execute(&prog.plan, &dec, eff_src, {
		eval                 = jsonpath_eval_doc_cb,
		eval_ctx             = rawptr(&st),
		workers              = wh,
		emit                 = {fn = jsonpath_bridge_emit, data = rawptr(&st)},
		read                 = eff_read,
		runner               = eff_read.runner,
		rerun_whole_on_taint = true,
		allocator            = allocator,
	})
	return {err = map_exec_error(eres, st.base.err_kind), emitted = eres.emitted, read_err = eres.read_err}
}

@(private = "file")
Sql_Eval_State :: struct {
	base:           Query_Eval_Base,
	prog:           ^sql.Program,
	h:              query.Heap,
	run:            sql.Run,
	aux_set:        ^engine.Aux_Set,
	aux_tables:     []sql.Aux_Table,
	ready:          bool,
	framed:         bool,
	reset_on_taint: bool,
	cancel:         ^u32,
	embed_host:     query.Embed_Host,
	has_host:       bool,
	err_msg:        string,
	err_owned:      bool,
	err_lock:       sync.Mutex,
	err_worker_idx: int,
}

@(private = "file")
sql_worker_init :: proc(parent_ctx: rawptr, _: int, alloc: runtime.Allocator) -> rawptr {
	parent := (^Sql_Eval_State)(parent_ctx)
	w, aerr := new(Sql_Eval_State, alloc)
	if aerr != nil {
		return nil
	}
	w.base = {budget = parent.base.budget, alloc = alloc}
	w.base.buf.allocator = alloc
	w.prog = parent.prog
	w.framed = parent.framed
	w.reset_on_taint = parent.reset_on_taint
	w.cancel = parent.cancel
	w.embed_host = parent.embed_host
	w.has_host = parent.has_host
	return rawptr(w)
}

@(private = "file")
sql_worker_fini :: proc(parent_ctx: rawptr, worker_idx: int, worker_ctx: rawptr) {
	if worker_ctx == nil {
		return
	}
	parent := (^Sql_Eval_State)(parent_ctx)
	w := (^Sql_Eval_State)(worker_ctx)
	if w.base.err_kind != .None || len(w.err_msg) > 0 {
		sync.mutex_guard(&parent.err_lock)
		if worker_idx < parent.err_worker_idx {
			parent.err_worker_idx = worker_idx
			parent.base.err_kind = w.base.err_kind
			parent.base.write_fail = w.base.write_fail
			if parent.err_owned && len(parent.err_msg) > 0 {
				delete(parent.err_msg, w.base.alloc)
			}
			parent.err_msg, parent.err_owned = w.err_msg, w.err_owned
			w.err_msg, w.err_owned = "", false
		}
	}
	if w.err_owned && len(w.err_msg) > 0 {
		delete(w.err_msg, w.base.alloc)
	}
	if w.ready {
		sql.run_destroy(&w.run)
		for a in w.aux_tables { query.release(&w.h, a.value) }
		delete(w.aux_tables, w.base.alloc)
		query.heap_destroy(&w.h)
	}
	delete(w.base.buf)
	free(w, w.base.alloc)
}

@(private = "file")
sql_value_sink :: proc(data: rawptr, v: query.Value) -> bool {
	st := (^Sql_Eval_State)(data)
	return emit_query_value(&st.base, &st.h, v)
}

@(private = "file")
sql_state_ensure_ready :: proc(st: ^Sql_Eval_State) -> engine.Exec_Error {
	if st.ready {
		return .None
	}
	query.heap_init(&st.h, st.base.alloc, st.base.budget.memory, clamp_depth(st.base.budget.depth))
	if st.aux_set != nil && len(st.aux_set.bindings) > 0 {
		tbls, terr := make([]sql.Aux_Table, len(st.aux_set.bindings), st.base.alloc)
		if terr != nil {
			query.heap_destroy(&st.h)
			st.base.err_kind = memory_err_kind(st.base.budget)
			return .Failed if st.base.err_kind == .Exceeded else .No_Memory
		}
		for &b, i in st.aux_set.bindings {
			v, vs := engine.aux_binding_to_value(&b, &st.h)
			if vs != .Ok {
				for j in 0 ..< i { query.release(&st.h, tbls[j].value) }
				delete(tbls, st.base.alloc)
				query.heap_destroy(&st.h)
				st.base.err_kind = memory_err_kind(st.base.budget)
				return .Failed if st.base.err_kind == .Exceeded else .No_Memory
			}
			tbls[i] = {name = b.name, value = v}
		}
		st.aux_tables = tbls
	}
	host_ptr := &st.embed_host if st.has_host else nil
	if end := sql.run_init(&st.run, st.prog, &st.h, st.aux_tables, {budget = st.base.budget, cancel = st.cancel, embed_host = host_ptr}); end != .Done {
		sql_set_err_msg(st, sql.run_error_message(&st.run))
		sql.run_destroy(&st.run)
		for a in st.aux_tables { query.release(&st.h, a.value) }
		delete(st.aux_tables, st.base.alloc)
		st.aux_tables = nil
		query.heap_destroy(&st.h)
		st.base.err_kind = .Exceeded if end == .Exceeded else .Failed
		return .Failed
	}
	st.ready = true
	return .None
}

@(private = "file")
sql_set_err_msg :: proc(st: ^Sql_Eval_State, msg: string) {
	if msg == "" {
		return
	}
	if st.err_owned && len(st.err_msg) > 0 {
		delete(st.err_msg, st.base.alloc)
	}
	st.err_msg = ""
	st.err_owned = false
	if cl, cerr := strings.clone(msg, st.base.alloc); cerr == nil {
		st.err_msg = cl
		st.err_owned = true
	}
}

@(private = "file")
sql_finish_end :: proc(st: ^Sql_Eval_State, end: sql.Run_End) -> engine.Exec_Error {
	switch end {
	case .Done:
		return .None
	case .Stopped:
		return finish_stopped(&st.base, &st.h)
	case .Tainted:
		// Only reset pipeline state on single-document whole-file reruns (`reset_on_taint`);
		// framed record reruns retry just the single tainted record without wiping earlier rows.
		if st.reset_on_taint && st.prog.exec_mode == .Pipeline {
			sql.run_destroy(&st.run)
			host_ptr := &st.embed_host if st.has_host else nil
			if iend := sql.run_init(&st.run, st.prog, &st.h, st.aux_tables, {budget = st.base.budget, cancel = st.cancel, embed_host = host_ptr}); iend != .Done {
				sql_set_err_msg(st, sql.run_error_message(&st.run))
				sql.run_destroy(&st.run)
				st.base.err_kind = .Exceeded if iend == .Exceeded else .Failed
				return .No_Memory if iend == .Exceeded else .Failed
			}
		}
		return .Tainted
	case .Exceeded:
		st.base.err_kind = .Exceeded
		sql_set_err_msg(st, sql.run_error_message(&st.run))
		return .Failed
	case .Failed:
		st.base.err_kind = .Failed
		sql_set_err_msg(st, sql.run_error_message(&st.run))
		return .Failed
	}
	return .None
}

@(private = "file")
sql_open_eval_doc :: proc(st: ^Sql_Eval_State, doc: ^tape.Document, emit: engine.Emitter) -> (val: query.Value, err: engine.Exec_Error) {
	if st.prog != nil && st.prog.exec_mode == .Pipeline && (st.prog.uses_facts || st.prog.plan.main.facts || st.prog.doc_plan.main.facts) {
		st.base.emit, st.base.write_fail, st.base.err_kind = emit, false, .None
		st.h.tainted = false
		query.clear_error(&st.h)
		tmp := doc^
		tmp.flags -= {.Borrowed}
		tmp.flags += {.Owns_Src}
		cloned, cerr := tape.clone_document(&tmp, query.heap_allocator(&st.h))
		if cerr != nil {
			st.base.err_kind = memory_err_kind(st.base.budget)
			return {}, .Failed if st.base.err_kind == .Exceeded else .No_Memory
		}
		v, status := query.document_value(&st.h, cloned, owned = true)
		if status != .Ok {
			tape.destroy_document(&cloned)
			st.base.err_kind = memory_err_kind(st.base.budget)
			return {}, .Failed if st.base.err_kind == .Exceeded else .No_Memory
		}
		return v, .None
	}
	return open_eval_doc(&st.base, &st.h, doc, emit)
}

@(private = "file")
sql_eval_doc_cb :: proc(ctx: rawptr, doc: ^tape.Document, _: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	if ctx == nil {
		return .No_Memory
	}
	st := (^Sql_Eval_State)(ctx)
	if rerr := sql_state_ensure_ready(st); rerr != .None {
		return rerr
	}
	root, open_err := sql_open_eval_doc(st, doc, emit)
	if open_err != .None {
		return open_err
	}
	defer query.release(&st.h, root)
	end := sql.run_doc(&st.run, root, st.framed, sql_value_sink, st)
	return sql_finish_end(st, end)
}

@(private = "file")
sql_eval_each_cb :: proc(ctx: rawptr, doc: ^tape.Document, _: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	if ctx == nil {
		return .No_Memory
	}
	st := (^Sql_Eval_State)(ctx)
	if rerr := sql_state_ensure_ready(st); rerr != .None {
		return rerr
	}
	row, open_err := sql_open_eval_doc(st, doc, emit)
	if open_err != .None {
		return open_err
	}
	defer query.release(&st.h, row)
	end := sql.run_row(&st.run, row, sql_value_sink, st)
	return sql_finish_end(st, end)
}

@(private = "file")
sql_pred_doc_cb :: proc(ctx: rawptr, doc: ^tape.Document, _: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	if ctx == nil {
		return false, .No_Memory
	}
	st := (^Sql_Eval_State)(ctx)
	if rerr := sql_state_ensure_ready(st); rerr != .None {
		return false, rerr
	}
	st.h.tainted = false
	query.clear_error(&st.h)
	row, status := query.document_value(&st.h, doc^, owned = false)
	if status != .Ok {
		st.base.err_kind = memory_err_kind(st.base.budget)
		return false, .Failed if st.base.err_kind == .Exceeded else .No_Memory
	}
	defer query.release(&st.h, row)
	host_ptr := &st.embed_host if st.has_host else nil
	m, end := sql.eval_where(st.prog, &st.h, row, {budget = st.base.budget, cancel = st.cancel, embed_host = host_ptr})
	if end != .Done {
		return false, sql_finish_end(st, end)
	}
	return m, .None
}

// Evaluates compiled stateless SQL `prog` against `src` in `spec` using `engine` routing,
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

	is_framed := opts.framing == .Lines || opts.framing == .Seq || opts.framing == .Elements || opts.framing == .Members
	plan := sql.plan_for_framing(prog, is_framed)

	aux_set: engine.Aux_Set
	has_aux := false
	if len(opts.aux) > 0 {
		lres: engine.Aux_Load_Result
		aux_set, lres = engine.load_aux_sources(plan, opts.aux, allocator)
		if lres.err != .None {
			res.err = map_exec_error({err = lres.err, read_err = lres.read_err}, .None)
			res.read_err = lres.read_err
			return res
		}
		has_aux = true
	}
	defer if has_aux {
		engine.destroy_aux_set(&aux_set)
	}

	merged_budget := merge_budget(opts.read.budget, opts.budget)
	eff_src, _, owned_src, derr := engine.maybe_decompress(src, spec, {max_output = merged_budget.memory}, allocator)
	if derr != .None {
		res.err, res.read_err = decompress_query_err(derr)
		return res
	}
	defer if owned_src { delete(eff_src, allocator) }
	serial_eval := prog.exec_mode == .Pipeline || has_aux || opts.embed_host != nil || merged_budget.memory > 0 || merged_budget.steps > 0
	eff_read, dec := query_route(plan, spec, opts.framing, opts.read, opts.budget, len(eff_src), disable_direct_extra = opts.cancel != nil, has_pred_cb = true, serial_eval_ctx = serial_eval)

	st := Sql_Eval_State{
		base           = {budget = eff_read.budget, alloc = allocator, buf = make([dynamic]u8, 0, 256, allocator)},
		prog           = prog,
		aux_set        = &aux_set if has_aux else nil,
		framed         = is_framed,
		reset_on_taint = dec.framing == .Single,
		cancel         = opts.cancel,
		embed_host     = opts.embed_host^ if opts.embed_host != nil else {parse_json = engine.parse_json_hook},
		has_host       = true,
		err_worker_idx = max(int),
	}
	defer {
		if st.ready {
			sql.run_destroy(&st.run)
			for a in st.aux_tables { query.release(&st.h, a.value) }
			delete(st.aux_tables, allocator)
			query.heap_destroy(&st.h)
		}
		delete(st.base.buf)
	}

	wh := engine.Worker_Hooks{init = sql_worker_init, fini = sql_worker_fini} if !serial_eval else engine.Worker_Hooks{}
	eres := engine.execute(plan, &dec, eff_src, {
		eval                 = sql_eval_doc_cb,
		eval_ctx             = rawptr(&st),
		eval_each            = sql_eval_each_cb,
		eval_each_ctx        = rawptr(&st),
		pred_eval            = sql_pred_doc_cb,
		pred_ctx             = rawptr(&st),
		workers              = wh,
		emit                 = {fn = emit, data = emit_ctx},
		read                 = eff_read,
		runner               = eff_read.runner,
		rerun_whole_on_taint = true,
		allocator            = allocator,
	})
	emitted := eres.emitted
	// Internal SQL LIMIT stops engine scanning early without representing a caller-initiated stop.
	if eres.err == .Stopped && st.ready && st.run.limit_reached && !st.base.write_fail {
		eres.err = .None
	}
	if (eres.err == .None || eres.err == .Stopped) && prog.exec_mode == .Pipeline {
		if !st.ready {
			if rerr := sql_state_ensure_ready(&st); rerr != .None {
				eres.err = rerr
			}
		}
		if st.ready && !st.run.finished && (eres.err == .None || eres.err == .Stopped) {
			st.base.emit = {fn = emit, data = emit_ctx}
			st.base.write_fail = false
			Count_Ctx :: struct {
				st:    ^Sql_Eval_State,
				count: u64,
			}
			cctx := Count_Ctx{st = &st}
			fend := sql.run_finish(&st.run, proc(d: rawptr, v: query.Value) -> bool {
				c := (^Count_Ctx)(d)
				ok := emit_query_value(&c.st.base, &c.st.h, v)
				if ok { c.count += 1 }
				return ok
			}, &cctx)
			emitted += cctx.count
			if fend == .Stopped && st.run.limit_reached && !st.base.write_fail {
				fend = .Done
			}
			if fee := sql_finish_end(&st, fend); fee != .None && fee != .Stopped {
				eres.err = fee
			}
		}
	}
	res.emitted, res.read_err = emitted, eres.read_err
	res.err = map_exec_error(eres, st.base.err_kind)
	if eres.err == .Failed || eres.err == .Write_Error {
		res.message, res.message_owned = st.err_msg, st.err_owned
	} else if st.err_owned && len(st.err_msg) > 0 {
		delete(st.err_msg, allocator)
	}
	return res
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
map_exec_error :: proc "contextless" (eres: engine.Exec_Result, inner: Query_Error) -> Query_Error {
	switch eres.err {
	case .None:        return .None
	case .Stopped:     return .Stopped
	case .Halted:      return .Halted
	case .Tainted:     return .Tainted
	case .No_Memory:   return .No_Memory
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

// Formats compile errors from `jq_compile` into a single diagnostic string owned by `allocator`.
jq_compile_error_message :: proc(errors: []jq.Compile_Error, allocator := context.allocator) -> string {
	if len(errors) == 0 {
		return ""
	}
	b := strings.builder_make(allocator)
	for e, i in errors {
		if i > 0 {
			strings.write_string(&b, "; ")
		}
		strings.write_string(&b, e.msg)
	}
	return strings.to_string(b)
}

// Static filter-against-schema checking (jq and RFC 9535 JSONPath over JSON Schema and SQL DDL).
Filter_Lang :: engine.Filter_Lang
Filter_Check_Options :: engine.Filter_Check_Options
Filter_Check_Result :: engine.Filter_Check_Result

check_filter_error_message :: engine.check_filter_error_message
filter_check_result_destroy :: engine.filter_check_result_destroy

@(private = "file", require_results)
finish_check_filter_paths :: proc(
	paths: []query.Demand_Path,
	trunc: bool,
	desc: ^rules.Description,
	lang: Filter_Lang,
	opts: Filter_Check_Options,
	allocator: runtime.Allocator,
) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	defer query.destroy_demand_paths(paths, allocator)
	o := opts
	o.lang = lang
	res, err = engine.check_filter_paths(paths, desc, o, allocator)
	if err == nil && trunc {
		res.truncated = true
	}
	return res, err
}

// Statically checks compiled jq program `prog` against compiled schema `compiled`.
@(require_results)
check_jq_filter :: proc(
	prog: ^Jq_Program,
	compiled: ^schema_pkg.Compiled,
	opts := Filter_Check_Options{},
	allocator := context.allocator,
) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	if prog == nil || prog.prog == nil || compiled == nil {
		return {valid = true, allocator = allocator}, nil
	}
	return check_jq_filter_description(prog, compiled.description, opts, allocator)
}

// Statically checks compiled JSONPath program `prog` against compiled schema `compiled`.
@(require_results)
check_jsonpath_filter :: proc(
	prog: ^Jsonpath_Program,
	compiled: ^schema_pkg.Compiled,
	opts := Filter_Check_Options{},
	allocator := context.allocator,
) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	if prog == nil || compiled == nil {
		return {valid = true, allocator = allocator}, nil
	}
	return check_jsonpath_filter_description(prog, compiled.description, opts, allocator)
}

// Statically checks compiled jq program `prog` against a raw `rules.Description`.
@(require_results)
check_jq_filter_description :: proc(
	prog: ^Jq_Program,
	desc: ^rules.Description,
	opts := Filter_Check_Options{},
	allocator := context.allocator,
) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	if prog == nil || prog.prog == nil {
		return {valid = true, allocator = allocator}, nil
	}
	trunc := false
	paths := jq.static_paths(prog.prog, allocator, &trunc) or_return
	return finish_check_filter_paths(paths, trunc, desc, .Jq, opts, allocator)
}

// Statically checks compiled JSONPath program `prog` against a raw `rules.Description`.
@(require_results)
check_jsonpath_filter_description :: proc(
	prog: ^Jsonpath_Program,
	desc: ^rules.Description,
	opts := Filter_Check_Options{},
	allocator := context.allocator,
) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	if prog == nil {
		return {valid = true, allocator = allocator}, nil
	}
	trunc := false
	paths := jsonpath.static_paths(prog, allocator, &trunc) or_return
	return finish_check_filter_paths(paths, trunc, desc, .Jsonpath, opts, allocator)
}

// Statically checks compiled SQL program `prog` against compiled schema `compiled`.
@(require_results)
check_sql_filter :: proc(
	prog: ^Sql_Program,
	compiled: ^schema_pkg.Compiled,
	opts := Filter_Check_Options{},
	allocator := context.allocator,
) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	if prog == nil || compiled == nil {
		return {valid = true, allocator = allocator}, nil
	}
	return check_sql_filter_description(prog, compiled.description, opts, allocator)
}

// Statically checks compiled SQL program `prog` against a raw `rules.Description` (JSON Schema or SQL DDL).
@(require_results)
check_sql_filter_description :: proc(
	prog: ^Sql_Program,
	desc: ^rules.Description,
	opts := Filter_Check_Options{},
	allocator := context.allocator,
) -> (res: Filter_Check_Result, err: runtime.Allocator_Error) {
	if prog == nil {
		return {valid = true, allocator = allocator}, nil
	}
	paths := sql.static_paths(prog, allocator) or_return
	return finish_check_filter_paths(paths, false, desc, .Sql, opts, allocator)
}
