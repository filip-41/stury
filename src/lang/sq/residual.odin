package sq

import "stury:lib/query"

// Residual subprogram metadata and entry points used by the shared engine driver for `.Fold`
// select/first-if and `.Spine_Parallel`/`.Conditional_Whole` per-element callbacks.

Residual_Subprog :: struct {
	expr:          ^Expr,
	proj_stop:     ^Expr,
	predicate:     ^Expr,
	loop:          ^For_Block,
	pattern:       ^Pattern,
	identity_emit: bool,
}

@(private = "file")
sq_resolve_top_alias :: proc(prog: ^Program, e: ^Expr) -> ^Expr {
	cur := e
	for _ in 0 ..< MAX_SQ_ANALYSIS_DEPTH {
		if cur == nil || cur.kind != .Ident || cur.is_builtin || cur.is_param {
			break
		}
		found: ^Expr
		for &d in prog.decls {
			if d.kind == .Let && d.slot == cur.slot {
				found = d.expr
				break
			}
		}
		if found == nil || found == cur { break }
		cur = found
	}
	return cur
}

@(private = "file")
sq_find_top_for :: proc(prog: ^Program) -> ^For_Block {
	if prog == nil || prog.body == nil { return nil }
	cur := sq_resolve_top_alias(prog, prog.body)
	if cur == nil { return nil }
	if cur.kind == .For { return cur.for_block }
	if cur.kind == .Call {
		for arg in cur.args {
			if resolved := sq_resolve_top_alias(prog, arg); resolved != nil && resolved.kind == .For {
				return resolved.for_block
			}
		}
	}
	return nil
}

@(private = "file")
bind_loop_info :: proc(info: ^Residual_Subprog, fb: ^For_Block, with_pred := true) {
	info.loop = fb
	info.pattern = fb.pattern
	info.expr = fb.terminal_expr
	if with_pred {
		for cl in fb.clauses {
			if cl.kind == .Where {
				info.predicate = cl.expr
				break
			}
		}
	}
}

@(private = "file")
sq_find_projection_stop :: proc(prog: ^Program) -> (top, stop: ^Expr) {
	top = sq_resolve_top_alias(prog, prog.body)
	if top == nil { return nil, nil }
	root, ok := sq_peel_postfix_steps(top, nil)
	if !ok || root == nil || root.kind != .Projection || root == top {
		return nil, nil
	}
	return top, root
}

// Extracts the AST pointers and metadata for the residual per-element expression,
// predicate, or loop body selected by the plan hints. The returned nodes are borrowed
// from `prog` and remain valid while `prog` is alive.
program_extract_each_subprog :: proc(prog: ^Program, plan: ^query.Plan) -> Residual_Subprog {
	info: Residual_Subprog
	if prog == nil || plan == nil { return info }
	fb := sq_find_top_for(prog)
	fold, split := &plan.hints.fold, &plan.hints.split

	if fold.kind == .First_If || fold.kind == .Count_If {
		if fb != nil { bind_loop_info(&info, fb) }
		return info
	}
	if fold.kind == .First || fold.kind == .Last || fold.kind == .Index {
		if fb != nil { bind_loop_info(&info, fb, with_pred = false) } else { info.identity_emit = true }
		return info
	}
	if split.kind == .Stream {
		if fb != nil {
			bind_loop_info(&info, fb)
		} else if top, stop := sq_find_projection_stop(prog); stop != nil {
			info.expr = top
			info.proj_stop = stop
		} else {
			info.identity_emit = true
		}
		return info
	}
	if plan.hints.conditional.active {
		if top := sq_resolve_top_alias(prog, prog.body); top != nil && top.kind == .If {
			info.predicate = top.cond
		}
	}
	return info
}

@(private = "file")
decls_host_dep_visit :: proc(e: ^Expr, _: rawptr) -> Walk_Action {
	if e.kind == .Ident && e.is_builtin { return .Stop }
	if e.kind == .Call && (!e.call_is_builtin || e.call_builtin == .Loc || e.call_builtin == .Source_Format || e.call_builtin == .Raw || e.call_builtin == .Uuid_V7) { return .Stop }
	return .Continue
}

@(private = "file")
residual_prepare_decls :: proc(ctx: ^Eval_Ctx, run: ^Run) -> query.Status {
	prog := run.prog
	if !run.decls_checked {
		run.decls_checked = true
		pure := true
		for &d in prog.decls {
			if d.kind == .Source { pure = false; break }
			if d.kind == .Let && expr_walk(d.expr, decls_host_dep_visit, nil, DEFAULT_MAX_DEPTH) != .Done { pure = false; break }
		}
		run.decls_pure = pure
	}
	if !run.decls_pure { return eval_declarations(ctx) }
	if !run.decls_cached {
		if st := eval_declarations(ctx); st != .Ok { return st }
		if prog.slot_count > 0 {
			ds, derr := make([]query.Value, prog.slot_count, run.allocator)
			dq, qerr := make([]^Expr, prog.slot_count, run.allocator)
			if derr != nil || qerr != nil {
				delete(ds, run.allocator)
				delete(dq, run.allocator)
				return .Ok
			}
			for v, i in ctx.slots {
				if v.kind != .Absent { ds[i] = query.retain(v) }
			}
			copy(dq, ctx.seq_exprs)
			run.decls_slots, run.decls_seq, run.decls_cached = ds, dq, true
		}
		return .Ok
	}
	for v, i in run.decls_slots {
		if v.kind != .Absent { ctx.slots[i] = query.retain(v) }
	}
	copy(ctx.seq_exprs, run.decls_seq)
	return .Ok
}

@(private = "file")
residual_open :: proc(
	ctx: ^Eval_Ctx,
	run: ^Run,
	h: ^query.Heap,
	opts: Eval_Options,
	elem: query.Value,
	info: ^Residual_Subprog,
) -> query.Status {
	o := opts
	o.input = elem
	if st := ctx_init_run(ctx, run, h, o); st != .Ok { return st }
	if len(run.prog.decls) > 0 {
		if st := residual_prepare_decls(ctx, run); st != .Ok { return st }
	}
	if info != nil && info.loop != nil && info.pattern != nil {
		if info.pattern.kind == .Bind {
			if info.pattern.slot >= 0 {
				ctx_set_slot(ctx, info.pattern.slot, query.retain(elem))
			}
		} else {
			ok, mst := match_pattern(ctx, info.pattern, elem, 0, true)
			if mst != .Ok { return mst }
			if !ok { return ctx_raise(ctx, "residual pattern did not match value") }
		}
	}
	return .Ok
}

@(private = "file")
residual_eval_proj_chain :: proc(ctx: ^Eval_Ctx, e, stop: ^Expr, elem: query.Value) -> (query.Value, query.Status) {
	if e == stop { return query.retain(elem), .Ok }
	if st := ctx_enter(ctx); st != .Ok { return query.ABSENT, st }
	defer ctx.depth -= 1
	base, bst := residual_eval_proj_chain(ctx, e.base, stop, elem)
	if bst != .Ok { return query.ABSENT, bst }
	aa, ast := eval_access_args(ctx, e)
	if ast != .Ok {
		query.release(ctx.h, base)
		return query.ABSENT, ast
	}
	defer release_access_args(ctx, &aa)
	prev := ctx.cur_offset
	ctx.cur_offset = e.offset
	defer ctx.cur_offset = prev
	return apply_access_value(ctx, e, base, aa)
}

@(private = "file")
residual_eval_clauses :: proc(ctx: ^Eval_Ctx, info: ^Residual_Subprog) -> (passed, saw_where: bool, status: query.Status) {
	if info == nil || info.loop == nil { return true, false, .Ok }
	for &cl in info.loop.clauses {
		switch cl.kind {
		case .Let:
			if st := eval_let_clause(ctx, &cl); st != .Ok { return false, saw_where, st }
		case .Where:
			saw_where = true
			cond, cst := eval_condition_value(ctx, cl.expr)
			if cst != .Ok { return false, saw_where, cst }
			if !cond { return false, saw_where, .Ok }
		case .Join, .Order, .Limit, .Offset:
		}
	}
	return true, saw_where, .Ok
}

// Evaluates a residual per-element expression (`info.expr`) after binding the loop pattern
// and applying leading `let`/`where` clauses. Where clauses that fail simply skip the element.
@(require_results)
residual_eval_each_with_run :: proc(
	run: ^Run,
	info: ^Residual_Subprog,
	h: ^query.Heap,
	elem: query.Value,
	opts: Eval_Options,
	emit: Emit_Proc,
	user: rawptr,
) -> query.Status {
	if run == nil || run.prog == nil || h == nil { return .Error }
	ctx: Eval_Ctx
	if st := residual_open(&ctx, run, h, opts, elem, info); st != .Ok {
		ctx_destroy(&ctx)
		return st
	}
	defer ctx_destroy(&ctx)
	passed, _, cst := residual_eval_clauses(&ctx, info)
	if cst != .Ok || !passed { return cst }
	if info == nil { return .Ok }
	if info.identity_emit {
		if emit == nil { return .Ok }
		_, est := emit(user, query.retain(elem))
		return est
	}
	if info.proj_stop != nil && info.expr != nil {
		v, vst := residual_eval_proj_chain(&ctx, info.expr, info.proj_stop, elem)
		if vst != .Ok { return vst }
		if v.kind == .Absent { return .Ok }
		if emit != nil {
			_, est := emit(user, v)
			return est
		}
		query.release(ctx.h, v)
		return .Ok
	}
	if info.expr != nil {
		return eval_root_expr(&ctx, info.expr, emit, user)
	}
	return .Ok
}

@(require_results)
residual_eval_each :: proc(
	prog: ^Program,
	info: ^Residual_Subprog,
	h: ^query.Heap,
	elem: query.Value,
	opts: Eval_Options,
	emit: Emit_Proc,
	user: rawptr,
) -> query.Status {
	if prog == nil || h == nil { return .Error }
	run: Run
	if !run_init(&run, prog, query.heap_allocator(h)) {
		_ = query.fail_memory(h)
		return .Error
	}
	defer run_destroy(&run)
	return residual_eval_each_with_run(&run, info, h, elem, opts, emit, user)
}

// Evaluates a residual per-element predicate after binding the loop pattern and applying
// `let`/`where` clauses in source order.
@(require_results)
residual_eval_pred_with_run :: proc(
	run: ^Run,
	info: ^Residual_Subprog,
	h: ^query.Heap,
	elem: query.Value,
	opts: Eval_Options,
) -> (matched: bool, status: query.Status) {
	if run == nil || run.prog == nil || h == nil { return false, .Error }
	ctx: Eval_Ctx
	if st := residual_open(&ctx, run, h, opts, elem, info); st != .Ok {
		ctx_destroy(&ctx)
		return false, st
	}
	defer ctx_destroy(&ctx)
	passed, saw_where, cst := residual_eval_clauses(&ctx, info)
	if cst != .Ok || !passed { return false, cst }
	if saw_where { return true, .Ok }
	if info != nil && info.predicate != nil {
		return eval_condition_value(&ctx, info.predicate)
	}
	return true, .Ok
}

@(require_results)
residual_eval_pred :: proc(
	prog: ^Program,
	info: ^Residual_Subprog,
	h: ^query.Heap,
	elem: query.Value,
	opts: Eval_Options,
) -> (matched: bool, status: query.Status) {
	if prog == nil || h == nil { return false, .Error }
	run: Run
	if !run_init(&run, prog, query.heap_allocator(h)) {
		_ = query.fail_memory(h)
		return false, .Error
	}
	defer run_destroy(&run)
	return residual_eval_pred_with_run(&run, info, h, elem, opts)
}
