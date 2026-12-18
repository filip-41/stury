package sq

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/query"

// Execution-hint extraction for sq: `Fold_Hint`, `Per_Element_Split`,
// `.Single` `Projection_Template`, `Conditional_Whole`, and flat `Column_Pred` filters.

@(private)
sq_de_alias :: proc(a: ^Sq_Analyzer, e: ^Expr) -> ^Expr {
	cur := e
	for _ in 0 ..< MAX_SQ_ANALYSIS_DEPTH {
		if cur == nil || cur.kind != .Ident || cur.is_builtin || cur.is_param {
			return cur
		}
		b := sq_env_find(a.top_env, cur.slot, false)
		if b == nil || b.kind != .Alias || b.alias == nil || b.alias == cur {
			return cur
		}
		cur = b.alias
	}
	return cur
}

// Collects a static postfix path rooted at a lexical slot; leaf-first scan is reversed on success.
@(private)
sq_collect_slot_path :: proc(e: ^Expr, root_slot: int, steps: ^[dynamic]tape.Step) -> bool {
	if root_slot < 0 { return false }
	at := len(steps^)
	root, ok := sq_peel_postfix_steps(e, steps)
	if ok && sq_is_slot_ident(root, root_slot) { return true }
	resize(steps, at)
	return false
}

@(private)
sq_single_bind_slot :: proc(pat: ^Pattern) -> (int, bool) {
	if pat != nil && pat.kind == .Bind && pat.slot >= 0 {
		return pat.slot, true
	}
	return -1, false
}

// ---- Fold_Hint

@(private)
Sq_Seq_Source :: struct {
	records:       bool,
	slurp_only:    bool,
	prefix:        [dynamic]tape.Step,
	field:         [dynamic]tape.Step,
	has_field:     bool,
	has_for:       bool,
	for_block:     ^For_Block,
	pattern:       ^Pattern,
	row_slot:      int,
	where_exprs:   [dynamic]^Expr,
	terminal:      Terminal_Kind,
	terminal_expr: ^Expr,
}

@(private)
sq_seq_source_init :: proc(info: ^Sq_Seq_Source, scratch: runtime.Allocator) {
	info.prefix.allocator = scratch
	info.field.allocator = scratch
	info.where_exprs.allocator = scratch
	info.row_slot = -1
}

@(private)
Outer_Input_Scan :: struct {
	a:     ^Sq_Analyzer,
	depth: int,
}

@(private)
sq_host_input_visit :: proc(e: ^Expr, user: rawptr) -> Walk_Action {
	if sq_is_input_ident(e) || sq_is_host_ident(e, .Inputs) {
		return .Stop
	}
	sc := (^Outer_Input_Scan)(user)
	if sc == nil || sc.a == nil {
		return .Continue
	}
	if e.kind == .Ident && !e.is_builtin && !e.is_param {
		if b := sq_env_find(sc.a.top_env, e.slot, false); b != nil && b.kind == .Alias && b.alias != nil {
			if sc.depth >= MAX_SQ_ANALYSIS_DEPTH { return .Stop }
			sub := Outer_Input_Scan{a = sc.a, depth = sc.depth + 1}
			if expr_walk(b.alias, sq_host_input_visit, &sub, MAX_SQ_ANALYSIS_DEPTH) != .Done {
				return .Stop
			}
		}
	} else if e.kind == .Call && e.call_is_builtin {
		if (e.call_builtin == .Loc || e.call_builtin == .Source_Format) && len(e.args) == 0 {
			return .Stop
		}
	} else if e.kind == .Call && !e.call_is_builtin && e.call_def >= 0 {
		if def := sq_find_def_decl(sc.a.prog, e.call_def); def != nil && def.expr != nil {
			if sc.depth >= MAX_SQ_ANALYSIS_DEPTH { return .Stop }
			sub := Outer_Input_Scan{a = sc.a, depth = sc.depth + 1}
			if expr_walk(def.expr, sq_host_input_visit, &sub, MAX_SQ_ANALYSIS_DEPTH) != .Done {
				return .Stop
			}
		}
	}
	return .Continue
}

@(private)
sq_expr_uses_host_input :: proc(a: ^Sq_Analyzer, e: ^Expr) -> bool {
	sc := Outer_Input_Scan{a = a}
	return expr_walk(e, sq_host_input_visit, &sc, MAX_SQ_ANALYSIS_DEPTH) != .Done
}

@(private)
sq_for_uses_outer_input :: proc(a: ^Sq_Analyzer, fb: ^For_Block) -> bool {
	if fb == nil { return false }
	sc := Outer_Input_Scan{a = a}
	if expr_walk_clauses(fb.clauses, sq_host_input_visit, &sc, MAX_SQ_ANALYSIS_DEPTH) != .Done {
		return true
	}
	switch fb.terminal {
	case .Yield, .Break: return sq_expr_uses_host_input(a, fb.terminal_expr)
	case .Nested:        return sq_expr_uses_host_input(a, fb.nested)
	case .None:          return false
	}
	return false
}

@(private)
sq_parse_seq_container :: proc(a: ^Sq_Analyzer, expr: ^Expr, info: ^Sq_Seq_Source) -> bool {
	e := sq_de_alias(a, expr)
	if e == nil {
		return false
	}
	if sq_is_host_ident(e, .Input) {
		info.records = false
		info.slurp_only = false
		clear(&info.prefix)
		return true
	}
	if sq_is_host_ident(e, .Inputs) {
		info.records = true
		info.slurp_only = true
		clear(&info.prefix)
		return true
	}
	clear(&info.prefix)
	if sq_collect_input_path(e, &info.prefix, allow_slice = true) && len(info.prefix) > 0 {
		info.records = false
		info.slurp_only = false
		return true
	}
	clear(&info.prefix)
	return false
}

@(private)
sq_parse_seq_source :: proc(a: ^Sq_Analyzer, expr: ^Expr, info: ^Sq_Seq_Source, depth := 0) -> bool {
	if depth > MAX_SQ_ANALYSIS_DEPTH {
		return false
	}
	e := sq_de_alias(a, expr)
	if e == nil {
		return false
	}
	if e.kind == .For {
		fb := e.for_block
		if fb == nil || sq_for_uses_outer_input(a, fb) {
			return false
		}
		for cl in fb.clauses {
			if cl.kind != .Where {
				return false
			}
			append(&info.where_exprs, cl.expr)
		}
		if !sq_parse_seq_container(a, fb.source, info) {
			return false
		}
		slot, ok := sq_single_bind_slot(fb.pattern)
		if !ok {
			return false
		}
		info.has_for = true
		info.for_block = fb
		info.pattern = fb.pattern
		info.row_slot = slot
		info.terminal = fb.terminal
		info.terminal_expr = fb.terminal_expr
		if fb.terminal_expr == nil {
			info.has_field = false
			return true
		}
		if !sq_collect_slot_path(fb.terminal_expr, slot, &info.field) {
			return false
		}
		info.has_field = len(info.field) > 0
		return true
	}
	// Peel postfix steps above a projection: `input.items[*]` or `input.items[*].a.b`.
	clear(&info.field)
	if root, ok := sq_peel_postfix_steps(e, &info.field); ok && root != nil && root.kind == .Projection {
		info.has_field = len(info.field) > 0
		return sq_parse_seq_container(a, root.base, info)
	}
	clear(&info.field)
	info.has_field = false
	return sq_parse_seq_container(a, e, info)
}

@(private)
sq_fold_set_source :: proc(fold: ^query.Fold_Hint, info: ^Sq_Seq_Source, allocator: runtime.Allocator) -> bool {
	if info.records {
		fold.source = .Records
		fold.slurp_only = info.slurp_only
		fold.prefix = nil
		return true
	}
	fold.source = .Array_Prefix
	fold.slurp_only = false
	pfx, err := slice.clone(info.prefix[:], allocator)
	if err != nil { return false }
	fold.prefix = pfx
	return true
}

@(private)
sq_build_pred_need :: proc(scratch: runtime.Allocator, prog: ^Program, pattern: ^Pattern, preds: []^Expr) -> (query.Need, bool) {
	d: Sq_Analyzer
	sq_init_analyzer(&d, prog, scratch)
	d.dry_run = true
	frame := sq_new_env(&d, d.top_env)
	sq_add_pattern_flow(frame, pattern)
	acc: query.Need
	for pred in preds {
		acc = query.need_join(d.scratch, acc, sq_demand_cond(&d, pred, frame))
	}
	if !query.need_is_empty(d.main_need) || d.raw_input_used {
		return {}, false
	}
	root := sq_lift_pattern_need(&d, pattern, frame, nil)
	return query.need_join(d.scratch, root, acc), true
}

@(private)
sq_cond_path_steps :: proc(e: ^Expr, root_slot: int, root_is_input: bool, steps: ^[dynamic]tape.Step) -> bool {
	at := len(steps^)
	ok := sq_collect_input_path(e, steps) if root_is_input else sq_collect_slot_path(e, root_slot, steps)
	return ok && len(steps^) > at
}

// Fast engine comparisons only match `sq` semantics for `==`/`!=` against non-string,
// non-null scalars: ordered comparisons raise on mismatched types in `sq`, string literals
// diverge from temporal strings, and `.Truthy` uses jq truthiness instead of strict bools.
@(private)
sq_eq_compare_op :: proc "contextless" (op: Bin_Op) -> (query.Compare_Op, bool) {
	#partial switch op {
	case .Eq: return .Eq, true
	case .Ne: return .Ne, true
	}
	return .None, false
}

@(private)
sq_cond_literal_ok :: proc "contextless" (v: query.Value) -> bool {
	#partial switch v.kind {
	case .True, .False, .Int, .Double:
		return true
	}
	return false
}

@(private)
sq_extract_cond_op :: proc(
	scratch: runtime.Allocator,
	e: ^Expr,
	ops: ^[dynamic]query.Cond_Op,
	root_slot: int,
	root_is_input := false,
	depth := 0,
) -> (u16, bool) {
	if e == nil || depth > MAX_SQ_ANALYSIS_DEPTH || len(ops^) >= query.MAX_COND_OPS {
		return 0, false
	}
	if !root_is_input && root_slot < 0 {
		return 0, false
	}
	#partial switch e.kind {
	case .Binary:
		if e.op == .And || e.op == .Or {
			l, lok := sq_extract_cond_op(scratch, e.a, ops, root_slot, root_is_input, depth + 1)
			if !lok {
				return 0, false
			}
			r, rok := sq_extract_cond_op(scratch, e.b, ops, root_slot, root_is_input, depth + 1)
			if !rok || len(ops^) >= query.MAX_COND_OPS {
				return 0, false
			}
			append(ops, query.Cond_Op{kind = .And if e.op == .And else .Or, left = l, right = r})
			return u16(len(ops^) - 1), true
		}
		cmp_op, is_cmp := sq_eq_compare_op(e.op)
		if !is_cmp {
			return 0, false
		}
		steps: [dynamic]tape.Step
		steps.allocator = scratch
		if lit, lok := sq_static_literal_value(e.b); lok && sq_cond_literal_ok(lit) &&
			sq_cond_path_steps(e.a, root_slot, root_is_input, &steps) {
			append(ops, query.Cond_Op{kind = .Compare, cmp = query.Simple_Compare{
				path    = steps[:],
				op      = cmp_op,
				literal = lit,
			}})
			return u16(len(ops^) - 1), true
		}
		resize(&steps, 0)
		if lit, lok := sq_static_literal_value(e.a); lok && sq_cond_literal_ok(lit) &&
			sq_cond_path_steps(e.b, root_slot, root_is_input, &steps) {
			append(ops, query.Cond_Op{kind = .Compare, cmp = query.Simple_Compare{
				path    = steps[:],
				op      = cmp_op,
				literal = lit,
			}})
			return u16(len(ops^) - 1), true
		}
		return 0, false

	case .Unary:
		if e.unop != .Not {
			return 0, false
		}
		sub, sok := sq_extract_cond_op(scratch, e.a, ops, root_slot, root_is_input, depth + 1)
		if !sok || len(ops^) >= query.MAX_COND_OPS {
			return 0, false
		}
		append(ops, query.Cond_Op{kind = .Not, left = sub})
		return u16(len(ops^) - 1), true
	}
	return 0, false
}

@(private)
sq_build_conditional_whole :: proc(
	a: ^Sq_Analyzer,
	prog: ^Program,
	pattern: ^Pattern,
	preds: []^Expr,
	allocator: runtime.Allocator,
) -> (cw: query.Conditional_Whole, ok: bool) {
	if len(preds) == 0 {
		return {}, false
	}
	need, ok_need := sq_build_pred_need(a.scratch, prog, pattern, preds)
	if !ok_need {
		return {}, false
	}
	cw.active = true
	cw.pred_demand = query.finalize_need(need, allocator, facts_only_whole = false)
	root_slot, _ := sq_single_bind_slot(pattern)
	ops := make([dynamic]query.Cond_Op, 0, 8, a.scratch)
	if ops == nil {
		return cw, true
	}
	ops_ok := true
	prev_root: u16
	have_root := false
	for pred in preds {
		idx, iok := sq_extract_cond_op(a.scratch, pred, &ops, root_slot)
		if !iok {
			ops_ok = false
			break
		}
		if !have_root {
			prev_root = idx
			have_root = true
		} else {
			if len(ops) >= query.MAX_COND_OPS {
				ops_ok = false
				break
			}
			append(&ops, query.Cond_Op{kind = .And, left = prev_root, right = idx})
			prev_root = u16(len(ops) - 1)
		}
	}
	if ops_ok && len(ops) > 0 {
		if cloned, cerr := query.clone_cond_ops(ops[:], allocator); cerr == nil {
			cw.pred_ops = cloned
		}
	}
	return cw, true
}

@(private)
sq_build_guard_conditional_whole :: proc(
	a: ^Sq_Analyzer,
	prog: ^Program,
	cond: ^Expr,
	allocator: runtime.Allocator,
) -> (cw: query.Conditional_Whole, ok: bool) {
	if cond == nil {
		return {}, false
	}
	d: Sq_Analyzer
	sq_init_analyzer(&d, prog, a.scratch)
	d.dry_run = true
	cond_need := sq_demand_cond(&d, cond, d.top_env)
	need := query.need_join(d.scratch, d.main_need, cond_need)
	cw.active = true
	cw.pred_demand = query.finalize_need(need, allocator, facts_only_whole = false)
	ops := make([dynamic]query.Cond_Op, 0, 8, a.scratch)
	if ops == nil {
		return cw, true
	}
	if _, iok := sq_extract_cond_op(a.scratch, cond, &ops, -1, true); iok && len(ops) > 0 {
		if cloned, cerr := query.clone_cond_ops(ops[:], allocator); cerr == nil {
			cw.pred_ops = cloned
		}
	}
	return cw, true
}

@(private)
sq_set_fold :: proc(
	plan: ^query.Plan,
	kind: query.Fold_Kind,
	info: ^Sq_Seq_Source,
	allocator: runtime.Allocator,
) -> bool {
	fh: query.Fold_Hint
	fh.kind = kind
	if !sq_fold_set_source(&fh, info, allocator) {
		return false
	}
	if len(info.field) > 0 {
		fp, err := slice.clone(info.field[:], allocator)
		if err != nil {
			delete(fh.prefix, allocator)
			return false
		}
		fh.field_path = fp
	}
	switch kind {
	case .First, .Last, .Index, .First_If:
		fh.absent_on_empty = true
	case .None, .Count, .Count_If, .Sum, .Avg, .Min, .Max:
	}
	plan.hints.fold = fh
	return true
}

@(private)
sq_set_fold_with_pred :: proc(
	a: ^Sq_Analyzer,
	prog: ^Program,
	plan: ^query.Plan,
	kind: query.Fold_Kind,
	info: ^Sq_Seq_Source,
	allocator: runtime.Allocator,
) {
	cw, ok := sq_build_conditional_whole(a, prog, info.pattern, info.where_exprs[:], allocator)
	if !ok { return }
	cw_ptr, cw_ok := query.alloc_fold_pred(cw, allocator)
	if !cw_ok { return }
	if !sq_set_fold(plan, kind, info, allocator) {
		query.destroy_conditional_whole(cw_ptr, allocator)
		free(cw_ptr, allocator)
		return
	}
	plan.hints.fold.pred = cw_ptr
}

@(private)
sq_extract_fold_hint :: proc(a: ^Sq_Analyzer, prog: ^Program, plan: ^query.Plan, allocator: runtime.Allocator) {
	if prog.body == nil || plan.main.facts {
		return
	}
	top := sq_de_alias(a, prog.body)
	if top == nil {
		return
	}

	// Direct constant indexing: `input[0]`, `input[3]`, `input.items[2]`.
	if top.kind == .Index || top.kind == .Opt_Index {
		iv, iok := sq_static_int_expr(top.lo)
		if !iok || iv < 0 || iv > (1 << 30) { return }
		base := sq_de_alias(a, top.base)
		if base == nil { return }
		info: Sq_Seq_Source
		sq_seq_source_init(&info, a.scratch)
		if !sq_parse_seq_container(a, base, &info) { return }
		if info.records || info.slurp_only { return }
		fh := query.Fold_Hint{
			kind            = .First if iv == 0 else .Index,
			index           = iv if iv > 0 else 0,
			absent_on_empty = true,
		}
		if sq_fold_set_source(&fh, &info, allocator) {
			plan.hints.fold = fh
		}
		return
	}

	if top.kind == .For {
		fb := top.for_block
		if fb == nil || fb.terminal != .Break { return }
		info: Sq_Seq_Source
		sq_seq_source_init(&info, a.scratch)
		if !sq_parse_seq_source(a, top, &info) { return }
		if info.has_field || len(info.where_exprs) == 0 || !sq_is_slot_ident(fb.terminal_expr, info.row_slot) {
			return
		}
		sq_set_fold_with_pred(a, prog, plan, .First_If, &info, allocator)
		return
	}

	if top.kind != .Call || !top.call_is_builtin || len(top.args) == 0 || top.args[0] == nil {
		return
	}
	#partial switch top.call_builtin {
	case .Count, .Sum, .Avg, .Min, .Max, .First, .Last:
	case:
		return
	}
	info: Sq_Seq_Source
	sq_seq_source_init(&info, a.scratch)
	if !sq_parse_seq_source(a, top.args[0], &info) {
		return
	}
	#partial switch top.call_builtin {
	case .Count:
		if info.has_field { return }
		if info.has_for {
			if info.terminal != .Yield || !sq_is_slot_ident(info.terminal_expr, info.row_slot) {
				return
			}
			if len(info.where_exprs) > 0 {
				sq_set_fold_with_pred(a, prog, plan, .Count_If, &info, allocator)
				return
			}
		}
		_ = sq_set_fold(plan, .Count, &info, allocator)

	case .Sum, .Avg, .Min, .Max:
		if len(info.where_exprs) > 0 || (info.has_for && info.terminal != .Yield) {
			return
		}
		kind: query.Fold_Kind
		#partial switch top.call_builtin {
		case .Sum: kind = .Sum
		case .Avg: kind = .Avg
		case .Min: kind = .Min
		case .Max: kind = .Max
		}
		_ = sq_set_fold(plan, kind, &info, allocator)

	case .First, .Last:
		if info.has_field { return }
		if top.call_builtin == .First && info.has_for && info.terminal == .Yield && len(info.where_exprs) > 0 {
			if sq_is_slot_ident(info.terminal_expr, info.row_slot) {
				sq_set_fold_with_pred(a, prog, plan, .First_If, &info, allocator)
			}
			return
		}
		if len(info.where_exprs) > 0 || (info.has_for && info.terminal != .Yield) {
			return
		}
		_ = sq_set_fold(plan, .First if top.call_builtin == .First else .Last, &info, allocator)
	}
}

// ---- Per_Element_Split

@(private)
sq_split_each_demand :: proc(
	a: ^Sq_Analyzer,
	prog: ^Program,
	fb: ^For_Block,
	allocator: runtime.Allocator,
) -> query.Source_Demand {
	d: Sq_Analyzer
	sq_init_analyzer(&d, prog, a.scratch)
	d.dry_run = true
	frame := sq_new_env(&d, d.top_env)
	sq_add_pattern_flow(frame, fb.pattern)
	acc := sq_demand_clauses(&d, fb.clauses, fb.terminal, fb.terminal_expr, query.whole_need(.Identity), frame, d.top_env, allow_join = false)
	root := query.need_join(d.scratch, sq_lift_pattern_need(&d, fb.pattern, frame, nil), acc)
	return query.finalize_need(root, allocator, facts_only_whole = false)
}

@(private)
sq_for_splittable :: proc(fb: ^For_Block) -> bool {
	if fb == nil || fb.terminal != .Yield {
		return false
	}
	for cl in fb.clauses {
		#partial switch cl.kind {
		case .Let, .Where:
		case .Join, .Order, .Limit, .Offset:
			return false
		}
	}
	return true
}

@(private)
sq_extract_split_hint :: proc(a: ^Sq_Analyzer, prog: ^Program, plan: ^query.Plan, allocator: runtime.Allocator) {
	if prog.body == nil || plan.main.facts {
		return
	}
	top := sq_de_alias(a, prog.body)
	if top == nil {
		return
	}
	if top.kind == .For {
		fb := top.for_block
		if !sq_for_splittable(fb) {
			return
		}
		prefix: [dynamic]tape.Step
		prefix.allocator = a.scratch
		src := sq_de_alias(a, fb.source)
		if !sq_collect_input_path(src, &prefix, allow_slice = true) {
			return
		}
		if sq_for_uses_outer_input(a, fb) || !query.steps_static_nonneg(prefix[:]) {
			return
		}
		cloned, cerr := slice.clone(prefix[:], allocator)
		if cerr != nil { return }
		each_d := sq_split_each_demand(a, prog, fb, allocator)
		plan.hints.split = {
			kind        = .Stream,
			prefix      = cloned,
			each_demand = each_d,
			has_each    = true,
		}
		return
	}
	// Projection chain over an input path: `input.items[*]` or `input.items[*].email`.
	steps: [dynamic]tape.Step
	steps.allocator = a.scratch
	cur, peel_ok := sq_peel_postfix_steps(top, &steps)
	if !peel_ok || cur == nil || cur.kind != .Projection {
		return
	}
	container: [dynamic]tape.Step
	container.allocator = a.scratch
	if !sq_collect_input_path(cur.base, &container, allow_slice = true) {
		return
	}
	if !query.steps_static_nonneg(container[:]) || !query.steps_static_nonneg(steps[:]) {
		return
	}
	prefix, perr := slice.clone(container[:], allocator)
	if perr != nil { return }
	need: query.Need
	if len(steps) > 0 {
		ps := make([]query.Demand_Path, 1, a.scratch)
		if ps == nil {
			delete(prefix, allocator)
			return
		}
		ps[0] = {steps = steps[:], grain = .Whole}
		need = {paths = ps}
	} else {
		need = query.whole_need(.Identity)
	}
	each_d := query.finalize_need(need, allocator, facts_only_whole = false)
	plan.hints.split = {
		kind        = .Stream,
		prefix      = prefix,
		each_demand = each_d,
		has_each    = len(steps) > 0,
	}
}

// ---- Projection_Template (`.Single` only; `.Object` omits-absent rules diverge from direct projection)

@(private)
sq_extract_projection_hint :: proc(a: ^Sq_Analyzer, prog: ^Program, plan: ^query.Plan, allocator: runtime.Allocator) {
	if prog.body == nil || plan.main.facts {
		return
	}
	top := sq_de_alias(a, prog.body)
	if top == nil {
		return
	}
	if top.kind == .Member || top.kind == .Opt_Member || top.kind == .Index || top.kind == .Opt_Index {
		steps: [dynamic]tape.Step
		steps.allocator = a.scratch
		if sq_collect_input_path(top, &steps) && len(steps) > 0 {
			f := [1]query.Projection_Field{{path = steps[:]}}
			if out, cerr := query.clone_projection_fields(f[:], allocator); cerr == nil {
				plan.hints.projection = {shape = .Single, omit_absent = true, fields = out}
			}
		}
	}
}

// ---- Conditional_Whole

@(private)
sq_extract_conditional_hint :: proc(a: ^Sq_Analyzer, prog: ^Program, plan: ^query.Plan, allocator: runtime.Allocator) {
	if prog.body == nil || plan.main.mode != .Whole {
		return
	}
	top := sq_de_alias(a, prog.body)
	if top == nil {
		return
	}
	// Conditional_Whole accelerates single-record guards (`if cond then input`),
	// never root-array comprehensions (`for r in input { where ... }`), whose
	// predicate paths are row-relative instead of document-relative.
	else_is_absent := !top.has_else || (top.else_expr != nil && top.else_expr.kind == .Absent)
	if top.kind != .If || !else_is_absent || top.cond == nil || !sq_is_input_ident(top.then_expr) {
		return
	}
	cw, ok := sq_build_guard_conditional_whole(a, prog, top.cond, allocator)
	if !ok {
		return
	}
	if cw.pred_demand.mode == .Partial {
		plan.hints.conditional = cw
	} else {
		query.destroy_conditional_whole(&cw, allocator)
	}
}

// ---- Flat column predicates

@(private)
sq_flat_column_name :: proc "contextless" (e: ^Expr, bind_slot: int) -> (string, bool) {
	if e == nil || !sq_is_slot_ident(e.base, bind_slot) {
		return "", false
	}
	if e.kind == .Member || e.kind == .Opt_Member {
		return e.name, e.name != ""
	}
	if e.kind == .Index || e.kind == .Opt_Index {
		if v, ok := sq_static_literal_value(e.lo); ok && v.kind == .String {
			name := query.text_of(v)
			return name, name != ""
		}
	}
	return "", false
}

@(private)
sq_collect_column_preds_expr :: proc(
	e: ^Expr,
	bind_slot: int,
	out: ^[dynamic]query.Column_Pred,
	depth := 0,
) -> bool {
	if e == nil || depth > MAX_SQ_ANALYSIS_DEPTH {
		return false
	}
	if e.kind == .Binary && e.op == .And {
		return sq_collect_column_preds_expr(e.a, bind_slot, out, depth + 1) &&
			sq_collect_column_preds_expr(e.b, bind_slot, out, depth + 1)
	}
	if e.kind != .Binary {
		return false
	}
	op, ok := sq_eq_compare_op(e.op)
	if !ok {
		return false
	}
	if name, nok := sq_flat_column_name(e.a, bind_slot); nok {
		if lit, lok := sq_static_literal_value(e.b); lok && sq_cond_literal_ok(lit) {
			append(out, query.Column_Pred{column = name, op = op, literal = lit})
			return true
		}
	}
	if name, nok := sq_flat_column_name(e.b, bind_slot); nok {
		if lit, lok := sq_static_literal_value(e.a); lok && sq_cond_literal_ok(lit) {
			append(out, query.Column_Pred{column = name, op = op, literal = lit})
			return true
		}
	}
	return false
}

@(private)
sq_is_singleton_input_array :: proc(a: ^Sq_Analyzer, e: ^Expr) -> bool {
	src := sq_de_alias(a, e)
	if src == nil || src.kind != .Array || len(src.items) != 1 || src.items[0].spread {
		return false
	}
	return sq_is_input_ident(sq_de_alias(a, src.items[0].expr))
}

@(private)
sq_extract_column_hints :: proc(a: ^Sq_Analyzer, prog: ^Program, plan: ^query.Plan, allocator: runtime.Allocator) {
	if prog.body == nil || plan.main.facts {
		return
	}
	top := sq_de_alias(a, prog.body)
	if top == nil || top.kind != .For {
		return
	}
	fb := top.for_block
	if fb == nil || fb.terminal != .Yield || !sq_is_singleton_input_array(a, fb.source) {
		return
	}
	if sq_for_uses_outer_input(a, fb) {
		return
	}
	bind_slot, ok := sq_single_bind_slot(fb.pattern)
	if !ok {
		return
	}
	preds: [dynamic]query.Column_Pred
	preds.allocator = a.scratch
	for cl in fb.clauses {
		if cl.kind != .Where {
			return
		}
		if !sq_collect_column_preds_expr(cl.expr, bind_slot, &preds) {
			return
		}
	}
	if len(preds) > 0 {
		if cp, cerr := slice.clone(preds[:], allocator); cerr == nil {
			plan.hints.column_preds = cp
		}
	}
}

@(private)
sq_extract_hints :: proc(a: ^Sq_Analyzer, prog: ^Program, plan: ^query.Plan) {
	if prog == nil || plan == nil || prog.body_kind != .Expr {
		return
	}
	allocator := plan.allocator
	sq_extract_fold_hint(a, prog, plan, allocator)
	sq_extract_split_hint(a, prog, plan, allocator)
	sq_extract_projection_hint(a, prog, plan, allocator)
	sq_extract_conditional_hint(a, prog, plan, allocator)
	sq_extract_column_hints(a, prog, plan, allocator)
}
