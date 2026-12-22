package stury

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:strings"
import "stury:engine"
import "stury:lang/sq"
import ops_edit "stury:lib/ops/edit"
import "stury:lib/core/tape"
import "stury:lib/query"

// Stury Query (`sq`) facade over the shared `engine` routing/execution driver and lossless
// edit/check entry points.

Sq_Shadow_Policy :: sq.Shadow_Policy
Sq_Body_Kind :: sq.Body_Kind
Sq_Check_Finding :: sq.Check_Finding
Sq_Check_Severity :: sq.Check_Severity
Sq_Compile_Warning :: sq.Compile_Warning
Sq_Span :: sq.Span
Sq_Module_Resolve_Proc :: sq.Module_Resolve_Proc
Sq_Module_Resolver :: sq.Module_Resolver

Sq_Compile_Options :: struct {
	max_depth:     int,
	shadow_policy: Sq_Shadow_Policy,
	implicit_mode: Sq_Body_Kind,
	source_name:   string,
	resolver:      Sq_Module_Resolver,
}

Sq_Program :: struct {
	prog:      ^sq.Program,
	plan:      query.Plan,
	info:      sq.Residual_Subprog,
	allocator: runtime.Allocator,
	is_update: bool,
	is_check:  bool,
	raw_only:  bool,
}

sq_warnings :: proc "contextless" (p: ^Sq_Program) -> []Sq_Compile_Warning {
	return p.prog.warnings if (p != nil && p.prog != nil) else nil
}
sq_program_raw_only :: proc "contextless" (p: ^Sq_Program) -> bool { return p != nil && p.raw_only }
sq_program_is_update :: proc "contextless" (p: ^Sq_Program) -> bool { return p != nil && p.is_update }
sq_program_is_check :: proc "contextless" (p: ^Sq_Program) -> bool { return p != nil && p.is_check }
sq_plan :: proc(p: ^Sq_Program) -> ^query.Plan { return &p.plan if p != nil else nil }
sq_destroy_check_findings :: proc(findings: []Sq_Check_Finding, allocator := context.allocator) {
	sq.destroy_findings(findings, allocator)
}

sq_uses_inputs :: proc "contextless" (p: ^Sq_Program) -> bool {
	if p == nil { return false }
	if p.plan.hints.fold.kind != .None && p.plan.hints.fold.slurp_only { return true }
	for s in p.plan.serial_why {
		if s == query.SERIAL_WHY_INPUTS { return true }
	}
	return false
}

sq_uses_main_input :: proc "contextless" (p: ^Sq_Program) -> bool {
	if p == nil { return true }
	return p.plan.main.mode != .None || sq_uses_inputs(p)
}

sq_referenced_sources :: proc "contextless" (p: ^Sq_Program) -> []string {
	return p.prog.referenced_sources if (p != nil && p.prog != nil) else nil
}

sq_referenced_source_spans :: proc "contextless" (p: ^Sq_Program) -> []Sq_Span {
	return p.prog.referenced_source_spans if (p != nil && p.prog != nil) else nil
}

sq_source_for :: proc "contextless" (p: ^Sq_Program, span: Sq_Span) -> (name, text: string, ok: bool) {
	if p == nil || p.prog == nil { return "", "", false }
	sf, sok := sq.program_source_for(p.prog, span)
	return sf.name, sf.text, sok
}

sq_has_declared_source :: proc "contextless" (p: ^Sq_Program, name: string) -> bool {
	if p == nil || p.prog == nil { return false }
	for d in p.prog.decls {
		if d.kind == .Source && d.name == name { return true }
	}
	return false
}

sq_compile :: proc(src: string, opts := Sq_Compile_Options{}, allocator := context.allocator, err_offset: ^int = nil, err_span: ^Sq_Span = nil, err_file: ^string = nil, err_src: ^string = nil) -> (prog: ^Sq_Program, err: Query_Error, msg: string) {
	inner, errs := sq.compile(src, {
		max_depth     = opts.max_depth,
		shadow_policy = opts.shadow_policy,
		implicit_mode = opts.implicit_mode,
		source_name   = opts.source_name,
		resolver      = opts.resolver,
	}, allocator)
	if len(errs) > 0 {
		first := errs[0]
		if err_offset != nil { err_offset^ = first.offset }
		if err_span != nil { err_span^ = first.span }
		if err_file != nil && len(first.file) > 0 {
			err_file^ = strings.clone(first.file, allocator)
		}
		if err_src != nil && len(first.source) > 0 {
			err_src^ = strings.clone(first.source, allocator)
		}
		if err_offset != nil || err_span != nil || err_file != nil || err_src != nil {
			out_msg := strings.clone(first.message, allocator)
			sq.destroy_errors(errs, allocator)
			return nil, .Bad_Option, out_msg
		}
		sb := strings.builder_make(allocator)
		if first.span.file_id > 0 && len(first.file) > 0 {
			fmt.sbprintf(&sb, "%s:%d:%d: %s", first.file, first.line, first.col, first.message)
		} else {
			fmt.sbprintf(&sb, "%d:%d: %s", first.line, first.col, first.message)
		}
		sq.destroy_errors(errs, allocator)
		return nil, .Bad_Option, strings.to_string(sb)
	}
	if inner == nil { return nil, .No_Memory, strings.clone("out of memory", allocator) }
	p, perr := new(Sq_Program, allocator)
	if perr != nil || p == nil {
		sq.destroy_program(inner)
		return nil, .No_Memory, strings.clone("out of memory", allocator)
	}
	p^ = {
		prog      = inner,
		plan      = sq.analyze_plan(inner, allocator),
		allocator = allocator,
		is_update = inner.body_kind == .Update,
		is_check  = inner.body_kind == .Check,
		raw_only  = sq.program_raw_only(inner),
	}
	p.info = sq.program_extract_each_subprog(inner, &p.plan)
	return p, .None, ""
}

sq_destroy :: proc(p: ^Sq_Program) {
	if p == nil { return }
	a := p.allocator
	query.destroy_plan(&p.plan)
	sq.destroy_program(p.prog)
	free(p, a)
}

// ---- Shared helpers

@(private = "file")
sq_classify_eval_error :: proc(h: ^query.Heap, cancel: ^u32, mem_budget: u64, budget_hit: bool, allocator: runtime.Allocator) -> (qerr: Query_Error, exec_err: engine.Exec_Error, msg: string, cancelled: bool) {
	if cancel != nil && intrinsics.atomic_load_explicit(cancel, .Relaxed) != 0 {
		return .Stopped, .Stopped, "", true
	}
	if h.tainted {
		query.clear_error(h)
		return .Tainted, .Tainted, "", false
	}
	e := query.take_error(h)
	defer query.destroy_error(h, &e)
	qerr, exec_err = classify_query_heap_err(&e, mem_budget, budget_hit)
	if e.kind == .Memory || budget_hit { return qerr, exec_err, "", false }
	cl, cerr := strings.clone(query.error_summary(&e, "sq evaluation failed"), allocator)
	return qerr, exec_err, cl if cerr == nil else "", false
}

@(private = "file")
sq_fill_eval_error :: proc(h: ^query.Heap, cancel: ^u32, mem_budget: u64, budget_hit: bool, allocator: runtime.Allocator, res: ^Query_Result) {
	qerr, _, msg, cancelled := sq_classify_eval_error(h, cancel, mem_budget, budget_hit, allocator)
	res.err = qerr
	if cancelled { res.cancelled = true }
	if len(msg) > 0 { res.message, res.message_owned = msg, true }
}

@(private = "file")
sq_build_args_value :: proc(h: ^query.Heap, vars: []Session_Var) -> (val: query.Value, ok: bool) {
	obj, st := query.make_object(h, len(vars))
	if st != .Ok { return query.ABSENT, false }
	for pv in vars {
		v, vst := session_var_to_value(h, pv)
		if vst != .Ok { query.release(h, obj); return query.ABSENT, false }
		k, kst := query.text_value(h, pv.name)
		if kst != .Ok || query.object_put(h, &obj, k, v) != .Ok {
			if kst != .Ok { query.release(h, v) }
			query.release(h, obj)
			return query.ABSENT, false
		}
	}
	return obj, true
}

@(private = "file")
sq_build_sources_map :: proc(aux_set: ^engine.Aux_Set, h: ^query.Heap) -> (m: map[string]query.Value, files: map[string]string, ok: bool) {
	if aux_set == nil || len(aux_set.bindings) == 0 { return nil, nil, true }
	alloc := query.heap_allocator(h)
	mm, merr := make(map[string]query.Value, len(aux_set.bindings), alloc)
	if merr != nil { return nil, nil, false }
	fm, ferr := make(map[string]string, len(aux_set.bindings), alloc)
	if ferr != nil { delete(mm); return nil, nil, false }
	for &b in aux_set.bindings {
		v, st := engine.aux_binding_to_value(&b, h)
		if st != .Ok { sq_release_sources_map(&mm, &fm, h); return nil, nil, false }
		mm[b.name] = v
		if len(b.file_path) > 0 { fm[b.name] = b.file_path }
	}
	return mm, fm, true
}

@(private = "file")
sq_release_sources_map :: proc(m: ^map[string]query.Value, files: ^map[string]string, h: ^query.Heap) {
	if m != nil {
		for _, v in m^ { query.release(h, v) }
		delete(m^)
		m^ = nil
	}
	if files != nil { delete(files^); files^ = nil }
}

@(private = "file")
Sq_Capture_Ctx :: struct {
	h:     ^query.Heap,
	val:   query.Value,
	count: int,
}

@(private = "file")
sq_capture_sink :: proc(user: rawptr, v: query.Value) -> (bool, query.Status) {
	c := (^Sq_Capture_Ctx)(user)
	if c.count == 0 { c.val = v } else { query.release(c.h, v) }
	c.count += 1
	return false, .Ok
}

@(private = "file")
sq_run_update_commit :: proc(
	prog: ^sq.Program, run: ^sq.Run, h: ^query.Heap, eo: sq.Eval_Options,
	target_spec: Spec, eopts: ops_edit.Options, merged_budget: tape.Budget,
	cancel: ^u32, budget_hit: bool, allocator: runtime.Allocator, res: ^Query_Result,
) -> (cres: ops_edit.Commit_Result, ok: bool) {
	cap_ctx := Sq_Capture_Ctx{h = h}
	defer if cap_ctx.count > 0 { query.release(h, cap_ctx.val) }
	status := sq.eval_with_run(run, h, eo, sq_capture_sink, &cap_ctx) if (run != nil && run.prog != nil) else sq.eval(prog, h, eo, sq_capture_sink, &cap_ctx)
	if status != .Ok {
		sq_fill_eval_error(h, cancel, merged_budget.memory, budget_hit, allocator, res)
		return {}, false
	}
	if cap_ctx.count != 1 {
		res.err, res.message = .Failed, "sq update must produce exactly 1 overlay"
		return {}, false
	}
	ov, _, ov_ok := query.overlay_handle(cap_ctx.val)
	if !ov_ok || ov == nil {
		res.err, res.message = .Failed, "sq update did not produce an overlay"
		return {}, false
	}
	eff_opts := eopts
	eff_opts.budget = tape.merge_budget(merged_budget, eopts.budget)
	cerr: ops_edit.Error
	cres, cerr = engine.edit_commit(ov, target_spec, eff_opts, allocator)
	if cerr != nil {
		res.edit_err = cerr
		switch _ in cerr {
		case tape.Exceeded:                               res.err = .Exceeded
		case runtime.Allocator_Error:                     res.err = .Exceeded if merged_budget.memory > 0 else .No_Memory
		case ops_edit.Refusal, tape.Fault, tape.Bad_Option: res.err = .Failed
		}
		res.message = ops_edit.format_error(cerr, allocator)
		res.message_owned = len(res.message) > 0
		ops_edit.destroy_commit_result(&cres)
		return {}, false
	}
	res.err = .None
	return cres, true
}

@(private = "file")
sq_run_check_with :: proc(
	prog: ^sq.Program, run: ^sq.Run, h: ^query.Heap, eo: sq.Eval_Options,
	mem_budget: u64, cancel: ^u32, budget_hit: bool, allocator: runtime.Allocator, res: ^Query_Result,
) -> []Sq_Check_Finding {
	f: []Sq_Check_Finding
	st: query.Status
	if run != nil && run.prog != nil {
		f, st = sq.eval_check_with_run(run, h, eo, allocator)
	} else {
		f, st = sq.eval_check(prog, h, eo, allocator)
	}
	if st != .Ok {
		if len(f) > 0 { sq.destroy_findings(f, allocator) }
		sq_fill_eval_error(h, cancel, mem_budget, budget_hit, allocator, res)
		return nil
	}
	res.err = .None
	return f
}

// Stack-resident one-shot document evaluation backing `sq_edit`, `sq_check`, and `sq_check_doc`
// (mutex- and worker-pool-free for minimal one-shot latency).
@(private = "file")
sq_eval_doc_inner :: proc(
	prog: ^Sq_Program, want_update: bool, src: []u8, spec: Spec,
	pre_doc: ^tape.Document, opts: Query_Options, allocator: runtime.Allocator,
) -> (out: []u8, findings: []Sq_Check_Finding, res: Query_Result) {
	res.allocator = allocator
	if prog == nil || prog.prog == nil || (prog.is_update if want_update else prog.is_check) == false {
		res.err = .Bad_Option
		res.message = "sq_edit requires an sq update program" if want_update else "sq_check requires an sq check program"
		return
	}

	eff_src: []u8
	owned_src, has_built := false, false
	merged_budget: tape.Budget
	built_doc: tape.Document
	defer {
		if has_built { tape.destroy_document(&built_doc) }
		if owned_src { delete(eff_src, allocator) }
	}
	doc_ptr := pre_doc
	if doc_ptr == nil {
		if _, spec_ok := engine.entry_of_spec(spec); !spec_ok {
			res.err, res.message = .Bad_Option, "invalid sq format spec"
			return
		}
		ok: bool
		eff_src, owned_src, merged_budget, ok = prepare_query_input(src, spec, opts, allocator, &res)
		if !ok { return }
		if want_update || !prog.raw_only {
			ro := opts.read
			ro.budget = merged_budget
			berr: tape.Error
			built_doc, berr = engine.build(eff_src, spec, ro, allocator)
			if berr != nil {
				res.read_err = berr
				res.err = map_exec_error({err = .Read_Error, read_err = berr}, .None, merged_budget)
				return
			}
			has_built, doc_ptr = true, &built_doc
		}
	} else {
		merged_budget = tape.merge_budget(opts.read.budget, opts.budget)
		eff_src = doc_ptr.src
	}

	h: query.Heap
	query.heap_init(&h, allocator, merged_budget.memory, clamp_depth(merged_budget.depth), opts.read.seed)
	defer query.heap_destroy(&h)

	inp := query.NULL
	has_inp := false
	if doc_ptr != nil && len(doc_ptr.nodes) > 0 {
		ist: query.Status
		inp, ist = query.document_value(&h, doc_ptr^, owned = false)
		if ist != .Ok { res.err = .Exceeded if merged_budget.memory > 0 else .No_Memory; return }
		has_inp = true
	}
	defer if has_inp { query.release(&h, inp) }

	args := query.ABSENT
	defer if args.kind != .Absent { query.release(&h, args) }
	if len(opts.vars) > 0 {
		av, aok := sq_build_args_value(&h, opts.vars)
		if !aok { res.err = .No_Memory; return }
		args = av
	}

	sources: map[string]query.Value
	source_files: map[string]string
	aux_set: engine.Aux_Set
	has_aux := false
	defer {
		sq_release_sources_map(&sources, &source_files, &h)
		if has_aux { engine.destroy_aux_set(&aux_set) }
	}
	if len(opts.aux) > 0 {
		lres: engine.Aux_Load_Result
		aux_set, lres = engine.load_aux_sources(&prog.plan, opts.aux, allocator)
		if lres.err != .None {
			res.read_err = lres.read_err
			res.err = map_exec_error({err = lres.err, read_err = lres.read_err}, .None, merged_budget)
			return
		}
		has_aux = true
		sok: bool
		sources, source_files, sok = sq_build_sources_map(&aux_set, &h)
		if !sok { res.err = .No_Memory; return }
	}

	sb := query.step_budget_init(merged_budget.steps, opts.cancel)
	host := default_embed_host(nil)
	eo := sq.Eval_Options{
		input = inp, inputs = inp if opts.slurp else query.ABSENT,
		args = args, sources = sources, source_files = source_files,
		host = &host, steps = &sb, max_nodes = merged_budget.nodes,
		raw_source = string(eff_src), has_raw_source = true, source_file = opts.source_file,
	}

	if want_update {
		out_spec := opts.target_spec if opts.target_spec != nil else spec
		cres, cok := sq_run_update_commit(prog.prog, nil, &h, eo, out_spec, opts.edit, merged_budget, opts.cancel, false, allocator, &res)
		if !cok { return }
		out = cres.bytes
		cres.bytes = nil
		ops_edit.destroy_commit_result(&cres)
		return
	}
	findings = sq_run_check_with(prog.prog, nil, &h, eo, merged_budget.memory, opts.cancel, false, allocator, &res)
	return
}

// Evaluates compiled `sq` program `prog` against `src` in `spec` using the shared `engine`
// routing/execution driver, emitting compact JSON outputs to `emit`.
@(require_results)
sq_eval :: proc(prog: ^Sq_Program, src: []u8, spec: Spec, emit: Query_Emit_Proc, emit_ctx: rawptr = nil, opts := Query_Options{}, allocator := context.allocator) -> (res: Query_Result) {
	res.allocator = allocator
	if prog == nil || prog.prog == nil { res.err, res.message = .Bad_Option, "nil sq program"; return }
	if _, spec_ok := engine.entry_of_spec(spec); !spec_ok { res.err, res.message = .Bad_Option, "invalid sq format spec"; return }
	if prog.is_update || prog.is_check { res.err, res.message = .Bad_Option, "sq_eval requires a query expression program"; return }
	t_all := engine.stats_tick_now() if opts.stats != nil else {}
	t_read := engine.stats_tick_now() if opts.stats != nil else {}
	eff_src, owned_src, merged_budget, ok := prepare_query_input(src, spec, opts, allocator, &res)
	if !ok { return res }
	defer if owned_src { delete(eff_src, allocator) }

	serial_eval := opts.want_paths || merged_budget.memory > 0 || merged_budget.steps > 0 || opts.hooks.value_emit != nil
	s: Query_Session
	session_init_sq(&s, prog, {
		budget = merged_budget, budget_exceeded = opts.budget_exceeded, vars = opts.vars, pos = opts.pos,
		cancel = opts.cancel, hooks = opts.hooks, want_paths = opts.want_paths,
		seed = opts.read.seed, sq_slurp = opts.slurp, sq_source_file = opts.source_file,
	}, allocator)
	defer session_destroy(&s)
	if s.init_oom { res.err = .Exceeded if merged_budget.memory > 0 else .No_Memory; return res }
	run_session_query(&s, {
		plan = &prog.plan, spec = spec, eff_src = eff_src, merged_budget = merged_budget,
		t_all = t_all, t_read = t_read, load_aux = true,
		disable_direct_extra = opts.want_paths || opts.hooks.value_emit != nil,
		serial_eval = serial_eval, emit = {fn = emit, data = emit_ctx},
	}, opts, allocator, &res)
	return res
}

// Runs a compiled `sq` `update { ... }` program over `src` in `spec`, committing the resulting
// overlay losslessly through `engine.edit_commit` and returning the patched bytes.
@(require_results)
sq_edit :: proc(prog: ^Sq_Program, src: []u8, spec: Spec, opts := Query_Options{}, allocator := context.allocator) -> (out: []u8, res: Query_Result) {
	out, _, res = sq_eval_doc_inner(prog, true, src, spec, nil, opts, allocator)
	return
}

// Evaluates a compiled `sq` `update { ... }` program against the current state of `ov`
// and updates `ov` in place with all resulting mutations and fact edits.
@(require_results)
overlay_apply_sq :: proc(
	ov: ^ops_edit.Overlay,
	prog: ^Sq_Program,
	budget := tape.Budget{},
	allocator := context.allocator,
) -> (res: Query_Result) {
	res.allocator = allocator
	if ov == nil || ov.base == nil {
		res.err, res.message = .Bad_Option, "overlay_apply_sq requires an initialized overlay"
		return res
	}
	if prog == nil || prog.prog == nil || !prog.is_update {
		res.err, res.message = .Bad_Option, "overlay_apply_sq requires a compiled sq update program"
		return res
	}
	orig_base := ov.base
	if len(orig_base.nodes) == 0 {
		res.err, res.message = .Failed, "overlay base document is empty"
		return res
	}
	orig_index := ov.index if (ov.index != nil && ov.index != &ov.own_index) else nil

	h: query.Heap
	query.heap_init(&h, allocator, budget.memory, clamp_depth(budget.depth))
	defer query.heap_destroy(&h)

	ov_val, _, ost := query.overlay_from_existing(&h, ov)
	if ost != .Ok {
		e := query.take_error(&h)
		defer query.destroy_error(&h, &e)
		res.err = .Exceeded if (e.kind == .Memory && budget.memory > 0) else (.No_Memory if e.kind == .Memory else .Failed)
		return res
	}
	defer query.release(&h, ov_val)

	sb := query.step_budget_init(budget.steps, nil)
	host := default_embed_host(nil)
	eo := sq.Eval_Options{
		input          = ov_val,
		inputs         = query.ABSENT,
		args           = query.ABSENT,
		host           = &host,
		steps          = &sb,
		max_nodes      = budget.nodes,
		raw_source     = string(orig_base.src),
		has_raw_source = true,
	}

	cap_ctx := Sq_Capture_Ctx{h = &h}
	defer if cap_ctx.count > 0 { query.release(&h, cap_ctx.val) }
	status := sq.eval(prog.prog, &h, eo, sq_capture_sink, &cap_ctx)
	if status != .Ok {
		sq_fill_eval_error(&h, nil, budget.memory, false, allocator, &res)
		return res
	}
	if cap_ctx.count != 1 {
		res.err, res.message = .Failed, "sq update must produce exactly 1 overlay"
		return res
	}
	new_ov, _, vok := query.overlay_handle(cap_ctx.val)
	if !vok || new_ov == nil {
		res.err, res.message = .Failed, "sq update did not produce an overlay"
		return res
	}

	cloned, cerr := ops_edit.clone_overlay(new_ov, nil, ov.allocator)
	if cerr != nil {
		res.edit_err = cerr
		return res
	}
	cloned.base = orig_base
	cloned.index = orig_index
	ops_edit.destroy(ov)
	ov^ = cloned
	return res
}

// Runs a compiled `sq` `check { ... }` program over `src` in `spec`, returning all findings
// with source-location provenance. Free `findings` with `sq_destroy_check_findings`.
@(require_results)
sq_check :: proc(prog: ^Sq_Program, src: []u8, spec: Spec, opts := Query_Options{}, allocator := context.allocator) -> (findings: []Sq_Check_Finding, res: Query_Result) {
	_, findings, res = sq_eval_doc_inner(prog, false, src, spec, nil, opts, allocator)
	return
}

// Runs a compiled `sq` `check { ... }` program against an already-built `doc`. Caller keeps ownership of `doc`.
@(require_results)
sq_check_doc :: proc(prog: ^Sq_Program, doc: ^tape.Document, opts := Query_Options{}, allocator := context.allocator) -> (findings: []Sq_Check_Finding, res: Query_Result) {
	if doc == nil { return nil, {err = .Bad_Option, message = "sq_check_doc requires an sq check program and document", allocator = allocator} }
	_, findings, res = sq_eval_doc_inner(prog, false, nil, nil, doc, opts, allocator)
	return
}

// ---- Query_Session integration (`.Sq`)

@(private = "file")
sq_eval_opts_for :: proc(w: ^Query_Worker, input, inputs: query.Value, raw_source: string, meta: engine.Record_Meta, has_raw_source := false) -> sq.Eval_Options {
	s := w.session
	steps: ^query.Step_Budget
	if s != nil && (s.budget.steps > 0 || s.cancel != nil) {
		steps = &w.sq_steps
	}
	file_path := meta.file_path if meta.file_path != "" else (s.sq_source_file if s != nil else "")
	return {
		input = input, inputs = inputs,
		args = w.sq_args if w.sq_args.kind != .Absent else query.ABSENT,
		sources = w.sq_sources, source_files = w.sq_source_files,
		host = &w.embed_host, steps = steps,
		max_nodes = s.budget.nodes if s != nil else 0,
		raw_source = raw_source, has_raw_source = has_raw_source || len(raw_source) > 0,
		source_file = file_path,
	}
}

@(private = "file")
sq_open_worker_doc_input :: proc(w: ^Query_Worker, doc: ^tape.Document, node: tape.Node_Index, res: ^Query_Result) -> (inp: query.Value, release_inp, ok: bool) {
	w.h.tainted = false
	query.clear_error(&w.h)
	session_reset_worker_errs(w)
	if len(doc.nodes) == 0 { return query.NULL, false, true }
	root_v, ist := query.document_value(&w.h, doc^, owned = false)
	if ist != .Ok {
		res.err = .Exceeded if w.session.budget.memory > 0 else .No_Memory
		return query.NULL, false, false
	}
	if node != tape.ROOT && root_v.kind == .Node {
		nv, nst := query.node_at(&w.h, (^query.Doc_Block)(root_v.p), node)
		query.release(&w.h, root_v)
		if nst != .Ok {
			res.err = .Exceeded if w.session.budget.memory > 0 else .No_Memory
			return query.NULL, false, false
		}
		return nv, true, true
	}
	return root_v, true, true
}

// Worker-backed `sq` `update { ... }` evaluation over an already-built `doc`, reusing `w`'s
// heap, prebuilt args/sources, embed host, and `sq.Run`, committing via `engine.edit_commit`.
@(require_results)
session_sq_edit_doc :: proc(
	w: ^Query_Worker, doc: ^tape.Document, target_spec: Spec, eopts: ops_edit.Options,
	source_file := "", raw_source := "", allocator := context.allocator,
) -> (cres: ops_edit.Commit_Result, res: Query_Result) {
	res.allocator = allocator
	if w == nil || w.session == nil || w.session.sq_prog == nil || w.session.sq_prog.prog == nil || !w.session.sq_prog.is_update || doc == nil {
		res.err, res.message = .Bad_Option, "session_sq_edit_doc requires an sq update worker and document"
		return
	}
	s := w.session
	inp, release_inp, ok := sq_open_worker_doc_input(w, doc, tape.ROOT, &res)
	if !ok { return }
	defer if release_inp { query.release(&w.h, inp) }
	raw := raw_source if len(raw_source) > 0 else string(doc.src)
	eo := sq_eval_opts_for(w, inp, inp if s.sq_slurp else query.ABSENT, raw, {file_path = source_file}, has_raw_source = true)
	cres, _ = sq_run_update_commit(s.sq_prog.prog, &w.sq_run, &w.h, eo, target_spec, eopts, s.budget, s.cancel, is_budget_exceeded(s), allocator, &res)
	return
}

// Worker-backed `sq` `check { ... }` evaluation over an already-built `doc` (or sub-node `node`),
// reusing `w`'s heap, prebuilt args/sources, and embed host. Free `findings` with `sq_destroy_check_findings`.
@(require_results)
session_sq_check_doc :: proc(
	w: ^Query_Worker, doc: ^tape.Document, source_file := "", raw_source := "",
	slurp := false, node := tape.ROOT, allocator := context.allocator,
) -> (findings: []Sq_Check_Finding, res: Query_Result) {
	res.allocator = allocator
	if w == nil || w.session == nil || w.session.sq_prog == nil || w.session.sq_prog.prog == nil || !w.session.sq_prog.is_check || doc == nil {
		res.err, res.message = .Bad_Option, "session_sq_check_doc requires an sq check worker and document"
		return
	}
	s := w.session
	inp, release_inp, ok := sq_open_worker_doc_input(w, doc, node, &res)
	if !ok { return }
	defer if release_inp { query.release(&w.h, inp) }
	raw := raw_source if len(raw_source) > 0 else string(doc.src)
	eo := sq_eval_opts_for(w, inp, inp if (slurp || s.sq_slurp) else query.ABSENT, raw, {file_path = source_file}, has_raw_source = true)
	findings = sq_run_check_with(s.sq_prog.prog, &w.sq_run, &w.h, eo, s.budget.memory, s.cancel, is_budget_exceeded(s), allocator, &res)
	return
}

// Worker-backed `sq` `check { ... }` evaluation over raw text bytes (used for raw-only
// `raw(input)` checks and `-R` raw-input checks without building a format DOM).
@(require_results)
session_sq_check_raw :: proc(
	w: ^Query_Worker, raw_source: string, source_file := "",
	as_string := false, slurp := false, allocator := context.allocator,
) -> (findings: []Sq_Check_Finding, res: Query_Result) {
	res.allocator = allocator
	if w == nil || w.session == nil || w.session.sq_prog == nil || w.session.sq_prog.prog == nil || !w.session.sq_prog.is_check {
		res.err, res.message = .Bad_Option, "session_sq_check_raw requires an sq check worker"
		return
	}
	s := w.session
	w.h.tainted = false
	query.clear_error(&w.h)
	session_reset_worker_errs(w)
	inp := query.NULL
	release_inp := false
	if as_string {
		sv, sst := query.text_value(&w.h, raw_source)
		if sst != .Ok {
			res.err = .Exceeded if s.budget.memory > 0 else .No_Memory
			return
		}
		inp, release_inp = sv, true
	}
	defer if release_inp { query.release(&w.h, inp) }
	eo := sq_eval_opts_for(w, inp, inp if (as_string && (slurp || s.sq_slurp)) else query.ABSENT, raw_source, {file_path = source_file}, has_raw_source = true)
	findings = sq_run_check_with(s.sq_prog.prog, &w.sq_run, &w.h, eo, s.budget.memory, s.cancel, is_budget_exceeded(s), allocator, &res)
	return
}

@(private = "file")
sq_status_to_exec :: proc(w: ^Query_Worker, status: query.Status, cancel: ^u32) -> engine.Exec_Error {
	if status == .Ok { return .Tainted if w.h.tainted else .None }
	s := w.session
	mem_budget := s.budget.memory if s != nil else 0
	qerr, exec_err, msg, cancelled := sq_classify_eval_error(&w.h, cancel, mem_budget, is_budget_exceeded(s), w.alloc)
	if cancelled { w.cancelled = true }
	if exec_err != .Tainted { w.err_query_kind = qerr }
	if len(msg) > 0 {
		if w.err_msg != "" { delete(w.err_msg, w.alloc) }
		w.err_msg = msg
	}
	return exec_err
}

@(private = "file")
sq_session_sink :: proc(user: rawptr, v: query.Value) -> (bool, query.Status) {
	c := (^Eval_Bridge)(user)
	defer query.release(&c.w.h, v)
	if c.w.h.tainted || query.value_has_partial(v) {
		c.w.h.tainted = true
		c.err = .Tainted
		return false, .Ok
	}
	if err := emit_bridge_value(c.w, v, c.meta, c.emit); err != .None {
		c.err = err
		return false, .Ok
	}
	if c.w.h.tainted { c.err = .Tainted; return false, .Ok }
	return true, .Ok
}

@(private = "file")
sq_run_with_worker :: proc(w: ^Query_Worker, inp, inputs: query.Value, raw: string, meta: engine.Record_Meta, emit: engine.Emitter, use_each: bool, has_raw_source := false) -> engine.Exec_Error {
	s := w.session
	was_unwritten := s.hooks.pre_eval_mark(s.hooks.ctx, w) if s.hooks.pre_eval_mark != nil else false
	eo := sq_eval_opts_for(w, inp, inputs, raw, meta, has_raw_source = has_raw_source)
	sink := Eval_Bridge{w = w, meta = meta, emit = emit}
	status: query.Status
	if use_each {
		status = sq.residual_eval_each_with_run(&w.sq_run, &s.sq_prog.info, &w.h, inp, eo, sq_session_sink, &sink)
	} else if w.sq_run.prog != nil {
		status = sq.eval_with_run(&w.sq_run, &w.h, eo, sq_session_sink, &sink)
	} else {
		status = sq.eval(s.sq_prog.prog, &w.h, eo, sq_session_sink, &sink)
	}
	ret := sink.err if sink.err != .None else sq_status_to_exec(w, status, s.cancel)
	if s.hooks.post_eval != nil { s.hooks.post_eval(s.hooks.ctx, w, was_unwritten, &ret) }
	record_eval_outcome(s, w, meta, ret, true)
	return ret
}

// When framed/parallel execution slices `doc.src` from the full file buffer (e.g. `records_parallel`
// chunk slices or whole-record slices), attaches file-absolute `Origin` via `w.sq_doc_ext` with
// zero per-record heap allocation and O(1) per-chunk caching.
@(private = "file", cold)
sq_rebase_chunk_doc :: proc(w: ^Query_Worker, doc: ^tape.Document, meta: engine.Record_Meta, doc_copy: ^tape.Document) -> ^tape.Document {
	if doc == nil || len(doc.src) == 0 || (doc.format != nil && .Binary in doc.format.caps) || .Held in doc.flags {
		return doc
	}
	if doc.ext != nil && (doc.ext.origin.byte != 0 || doc.ext.origin.line != 0 || doc.ext.origin.col != 0) {
		return doc
	}
	orig_ctx := &w.sq_origin
	if !orig_ctx.active { return doc }
	full_src: []u8
	if len(orig_ctx.src) > 0 && meta.file_index == orig_ctx.file_idx {
		full_src = orig_ctx.src
	} else if meta.file_index >= 0 && meta.file_index < len(orig_ctx.finputs) {
		full_src = orig_ctx.finputs[meta.file_index].src
	} else {
		return doc
	}
	if len(full_src) == 0 { return doc }
	full_base := uintptr(raw_data(full_src))
	doc_base := uintptr(raw_data(doc.src))
	if doc_base < full_base || doc_base + uintptr(len(doc.src)) > full_base + uintptr(len(full_src)) {
		return doc
	}
	chunk_byte := u64(doc_base - full_base)
	if chunk_byte == 0 { return doc }

	orig: tape.Origin
	if w.sq_chunk_gen == orig_ctx.gen && w.sq_chunk_file_idx == meta.file_index &&
	   w.sq_chunk_ptr == rawptr(raw_data(doc.src)) && w.sq_chunk_len == len(doc.src) {
		orig = w.sq_chunk_origin
	} else {
		if w.sq_chunk_gen != orig_ctx.gen || w.sq_chunk_file_idx != meta.file_index {
			tape.destroy_line_index(&w.sq_src_lines)
		}
		pl := tape.offset_place(full_src, &w.sq_src_lines, chunk_byte, 0, 1, w.alloc)
		if !pl.ok { return doc }
		orig = tape.Origin{
			byte = pl.byte,
			line = pl.line - 1 if pl.line > 0 else 0,
			col  = pl.col - 1 if pl.col > 0 else 0,
		}
		w.sq_chunk_gen = orig_ctx.gen
		w.sq_chunk_file_idx = meta.file_index
		w.sq_chunk_ptr = rawptr(raw_data(doc.src))
		w.sq_chunk_len = len(doc.src)
		w.sq_chunk_origin = orig
	}

	w.sq_doc_ext = doc.ext^ if doc.ext != nil else {}
	w.sq_doc_ext.origin = orig
	doc_copy^ = doc^
	doc_copy.ext = &w.sq_doc_ext
	return doc_copy
}

@(private = "file")
eval_sq_with :: proc(w: ^Query_Worker, use_each: bool, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	if w == nil || w.session == nil || w.session.sq_prog == nil { return .Unsupported }
	s := w.session
	doc_copy: tape.Document = ---
	eff_doc := doc
	if intrinsics.expect(w.sq_origin.active, false) {
		eff_doc = sq_rebase_chunk_doc(w, doc, meta, &doc_copy)
	}
	inp, release_inp, oerr := open_worker_doc(w, eff_doc, meta, true)
	if oerr != .None { return oerr }
	defer if release_inp { query.release(&w.h, inp) }
	raw := string(doc.src) if doc != nil else ""
	return sq_run_with_worker(w, inp, inp if (s.sq_slurp && !use_each) else query.ABSENT, raw, meta, emit, use_each, has_raw_source = doc != nil)
}

@(private)
session_eval_sq_doc :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	return eval_sq_with(w, false, doc, meta, emit) if w != nil else .No_Memory
}

@(private)
session_eval_sq_each :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	return eval_sq_with(w, true, doc, meta, emit) if w != nil else .No_Memory
}

@(private = "file")
sq_eval_pred_with :: proc(w: ^Query_Worker, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	if w == nil || w.session == nil || w.session.sq_prog == nil { return false, .Unsupported }
	s := w.session
	doc_copy: tape.Document = ---
	eff_doc := doc
	if intrinsics.expect(w.sq_origin.active, false) {
		eff_doc = sq_rebase_chunk_doc(w, doc, meta, &doc_copy)
	}
	inp, release_inp, oerr := open_worker_doc(w, eff_doc, meta, false)
	if oerr != .None { return false, oerr }
	defer if release_inp { query.release(&w.h, inp) }
	raw := string(doc.src) if doc != nil else ""
	eo := sq_eval_opts_for(w, inp, query.ABSENT, raw, meta, has_raw_source = doc != nil)
	ok, status := sq.residual_eval_pred_with_run(&w.sq_run, &s.sq_prog.info, &w.h, inp, eo)
	if status == .Ok {
		if w.h.tainted { return false, .Tainted }
		return ok, .None
	}
	ee := sq_status_to_exec(w, status, s.cancel)
	session_merge_outcome(s, w, order_key_of(meta), ee, false)
	return false, ee
}

@(private)
session_eval_sq_pred :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	s := (^Query_Session)(ctx)
	return run_session_pred(s, s != nil && s.sq_prog != nil, doc, meta, sq_eval_pred_with)
}

@(private)
session_eval_sq_pred_worker :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	return sq_eval_pred_with((^Query_Worker)(ctx), doc, meta)
}

// Streaming/residual evaluation entry used by CLI streaming paths and raw-only queries.
session_eval_sq_value :: proc(cur_w: ^Query_Worker, val: query.Value, is_framed: bool, meta: engine.Record_Meta, emit: engine.Emitter, raw_source := "", has_raw_source := false) -> engine.Exec_Error {
	_ = is_framed
	session_reset_worker_errs(cur_w)
	s := cur_w.session
	if s == nil || s.sq_prog == nil { return .Unsupported }
	return sq_run_with_worker(cur_w, val, val if s.sq_slurp else query.ABSENT, raw_source, meta, emit, false, has_raw_source = has_raw_source)
}

// Reports whether `p` is the bare identity program (`input` with no declarations or input type
// validation), where the engine may serialize the document directly (`fast_json`).
@(private)
sq_program_is_identity :: proc "contextless" (p: ^Sq_Program) -> bool {
	if p == nil || p.prog == nil { return false }
	prog := p.prog
	if prog.body_kind != .Expr || prog.body == nil || prog.input_type != nil || len(prog.decls) > 0 { return false }
	return prog.body.kind == .Ident && prog.body.is_builtin && prog.body.host == .Input
}

@(private)
init_sq_worker :: proc(w: ^Query_Worker, s: ^Query_Session) -> bool {
	ok := false
	defer if !ok { free_sq_worker(w) }
	if len(s.vars) > 0 {
		av, aok := sq_build_args_value(&w.h, s.vars)
		if !aok { return false }
		w.sq_args = av
	}
	if s.has_aux {
		sm, sfm, sok := sq_build_sources_map(&s.aux_set, &w.h)
		if !sok { return false }
		w.sq_sources, w.sq_source_files = sm, sfm
	}
	if s.sq_prog != nil && s.sq_prog.prog != nil {
		if !sq.run_init(&w.sq_run, s.sq_prog.prog, query.heap_allocator(&w.h)) { return false }
	}
	w.sq_steps = query.step_budget_init(s.budget.steps, s.cancel)
	ok = true
	return true
}

@(private)
free_sq_worker :: proc(w: ^Query_Worker) {
	if w == nil { return }
	tape.destroy_line_index(&w.sq_src_lines)
	sq.run_destroy(&w.sq_run)
	if w.sq_args.kind != .Absent {
		query.release(&w.h, w.sq_args)
		w.sq_args = query.ABSENT
	}
	sq_release_sources_map(&w.sq_sources, &w.sq_source_files, &w.h)
}
