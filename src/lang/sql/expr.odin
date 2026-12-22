package sql

import "core:math"
import "stury:lib/core/tape"
import "stury:lib/query"

// Core expression evaluator: `Eval_Ctx`, step/cancel budget, 3-valued Kleene logic (`eval_predicate`),
// `eval_expr` dispatch, and binary operators (`eval_binary`).

@(private)
Tri_Bool :: enum u8 {
	False,
	True,
	Unknown,
}

@(private)
Tab_Col_Cache :: struct {
	name_ptr: rawptr,
	name_len: int,
	ci:       bool,
	col_idx:  i32, // >= 0: header column offset, -1: missing, -2: slow fallback
}

@(private)
Eval_Ctx :: struct {
	prog:            ^Program,
	run:             ^Run,
	h:               ^query.Heap,
	rows:            []query.Value,
	outer_rows:      []query.Value,
	ctes:            []Cte_Table,
	params:          []query.Embed_Var,
	aux:             []Aux_Table,
	agg_vals:        []query.Value,
	win_vals:        []query.Value,
	select_vals:     []query.Value,
	select_stmt:     ^Select_Stmt,
	tab_doc:         ^query.Doc_Block,
	tab_tbl:         tape.Table,
	tab_end:         tape.Node_Index,
	tab_cache:       [16]Tab_Col_Cache,
	tab_cache_n:     int,
	steps:           query.Step_Budget,
	join_expanded:   u64,
	depth:           int,
	max_depth:       int,
	embed_depth:     u8,
	max_embed_depth: u8,
	keep_origins:    bool,
	permissive:      bool,
	saw_str_num_cmp:    bool,
	has_str_param:      bool,
	param_str_num_mask: u64,
	embed_host:      ^query.Embed_Host,
	end:             query.Run_End,
	err_msg:         string,
	err_msg_owned:   bool,
}

@(private)
eval_ctx_init :: proc(ec: ^Eval_Ctx, prog: ^Program, h: ^query.Heap, opts: Eval_Options, aux: []Aux_Table = nil) {
	raw_depth := int(opts.budget.depth) if opts.budget.depth > 0 else query.depth_limit(h)
	has_str_param := false
	for pv in opts.params {
		if query.type_of(pv.value) == .String {
			has_str_param = true
			break
		}
	}
	ec^ = {
		prog            = prog,
		h               = h,
		params          = opts.params,
		aux             = aux,
		steps           = query.step_budget_init(opts.budget.steps, opts.cancel),
		max_depth       = max(raw_depth, 8),
		embed_depth     = opts.embed_depth,
		max_embed_depth = opts.max_embed_depth,
		keep_origins    = opts.keep_origins,
		permissive      = prog != nil && prog.permissive,
		has_str_param   = has_str_param,
		embed_host      = opts.embed_host,
		end             = .Done,
	}
}

@(private)
eval_ctx_destroy_err :: proc(ec: ^Eval_Ctx) {
	if ec.err_msg_owned && len(ec.err_msg) > 0 && ec.h != nil {
		delete(ec.err_msg, query.heap_allocator(ec.h))
	}
	ec.err_msg = ""
	ec.err_msg_owned = false
}

@(private)
ec_total_steps_left :: #force_inline proc "contextless" (ec: ^Eval_Ctx) -> (rem: u64, limited: bool) {
	return query.step_budget_remaining(&ec.steps)
}

@(private)
ec_restore_steps_left :: #force_inline proc "contextless" (ec: ^Eval_Ctx, rem: u64) {
	query.step_budget_restore(&ec.steps, rem)
}

@(private)
tick_step :: #force_inline proc(ec: ^Eval_Ctx) -> bool {
	if ec.h.tainted {
		ec.end = .Tainted
		return false
	}
	if query.step_budget_take(&ec.steps) != .Ok {
		eval_ctx_destroy_err(ec)
		ec.end = .Exceeded
		ec.err_msg = "step budget or cancellation limit exceeded"
		return false
	}
	return true
}

@(private)
ec_fail_heap :: proc(ec: ^Eval_Ctx) -> (query.Value, bool) {
	if ec.h.tainted {
		ec.end = .Tainted
		return query.ABSENT, false
	}
	k := ec.h.err.kind
	if k == .Memory || k == .Budget || k == .Depth {
		eval_ctx_destroy_err(ec)
		ec.end = .Exceeded
		ec.err_msg = "memory or depth budget exceeded"
	} else {
		ec.end = .Failed
		if ec.err_msg == "" {
			eval_ctx_destroy_err(ec)
			switch k {
			case .Zero_Divisor: ec.err_msg = "division by zero"
			case .Types:        ec.err_msg = "type error in SQL expression"
			case .Range:        ec.err_msg = "value out of range"
			case .Parse:        ec.err_msg = "parse error in SQL CAST"
			case .None, .Raised, .Pattern, .Memory, .Budget, .Depth:
				ec.err_msg = "SQL evaluation error"
			}
		}
	}
	return query.ABSENT, false
}

@(private)
ec_fail :: proc(ec: ^Eval_Ctx, end: query.Run_End, msg: string) -> (query.Value, bool) {
	eval_ctx_destroy_err(ec)
	ec.end = end
	ec.err_msg = msg
	return query.ABSENT, false
}

@(private = "file")
to_tri_bool :: proc(h: ^query.Heap, v: query.Value) -> Tri_Bool {
	switch query.type_of(v) {
	case .Absent, .Null:
		return .Unknown
	case .True:
		return .True
	case .False:
		return .False
	case .Number:
		if iv, ok := query.as_i64(v); ok {
			return .True if iv != 0 else .False
		}
		f := query.as_f64(v)
		if math.is_nan(f) {
			return .Unknown
		}
		return .True if f != 0 else .False
	case .String, .Bytes, .Array, .Object:
		return .Unknown
	}
	return .Unknown
}

@(private)
tri_to_value :: #force_inline proc "contextless" (tb: Tri_Bool) -> query.Value {
	switch tb {
	case .True:    return query.TRUE
	case .False:   return query.FALSE
	case .Unknown: return query.NULL
	}
	return query.NULL
}

@(private)
tri_not :: #force_inline proc "contextless" (a: Tri_Bool) -> Tri_Bool {
	switch a {
	case .True:    return .False
	case .False:   return .True
	case .Unknown: return .Unknown
	}
	return .Unknown
}

// Evaluates `e` into a 3-valued boolean (`.True`, `.False`, `.Unknown`).
@(private)
eval_predicate :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (tb: Tri_Bool, ok: bool) {
	if e == nil {
		return .True, true
	}
	if e.kind == .Binary {
		#partial switch e.binary_op {
		case .And, .Or, .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
			if !tick_step(ec) {
				return .False, false
			}
			ec.depth += 1
			if ec.depth > ec.max_depth {
				ec.depth -= 1
				_, _ = ec_fail(ec, .Exceeded, "maximum evaluation depth exceeded")
				return .False, false
			}
			defer ec.depth -= 1

			#partial switch e.binary_op {
			case .And:
				return kleene_eval(ec, e.a, e.b, .False, .True)

			case .Or:
				return kleene_eval(ec, e.a, e.b, .True, .False)

			case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
				h := ec.h
				lv := eval_operand_borrowed(ec, e.a) or_return
				defer if lv.held { query.release(h, lv) }
				rv := eval_operand_borrowed(ec, e.b) or_return
				defer if rv.held { query.release(h, rv) }
				if is_sql_null(lv) || is_sql_null(rv) {
					return .Unknown, true
				}
				if ec.has_str_param && (e.a.kind == .Param || e.b.kind == .Param) {
					note_param_str_num_cmp(ec, e.a, e.b, lv, rv)
				}
				if e.binary_op == .Eq || e.binary_op == .Ne {
					eq, est := sql_equal(h, lv, rv, &ec.saw_str_num_cmp)
					if est != .Ok {
						_, _ = ec_fail_heap(ec)
						return .False, false
					}
					return (.True if (eq if e.binary_op == .Eq else !eq) else .False), true
				}
				cmp, valid, cst := sql_compare_non_null(h, lv, rv, &ec.saw_str_num_cmp)
				if cst != .Ok {
					_, _ = ec_fail_heap(ec)
					return .False, false
				}
				if !valid {
					return .Unknown, true
				}
				return (.True if cmp_matched(e.binary_op, cmp) else .False), true
			}
		}
	}
	v, vok := eval_expr(ec, e)
	if !vok {
		return .False, false
	}
	defer query.release(ec.h, v)
	if ec.h.tainted {
		ec.end = .Tainted
		return .False, false
	}
	return to_tri_bool(ec.h, v), true
}

@(private)
note_param_str_num_cmp :: proc "contextless" (ec: ^Eval_Ctx, a, b: ^Expr, lv, rv: query.Value) {
	mark :: proc "contextless" (ec: ^Eval_Ctx, name: string) {
		for pv, i in ec.params {
			if !pv.is_aux && pv.name == name {
				if i < 64 { ec.param_str_num_mask |= u64(1) << u64(i) }
				return
			}
		}
		for pv, i in ec.params {
			if pv.is_aux && pv.name == name {
				if i < 64 { ec.param_str_num_mask |= u64(1) << u64(i) }
				return
			}
		}
	}
	ta, tb := query.type_of(lv), query.type_of(rv)
	if ta == .String && tb == .Number && a != nil && a.kind == .Param {
		mark(ec, a.param_name)
	} else if tb == .String && ta == .Number && b != nil && b.kind == .Param {
		mark(ec, b.param_name)
	}
}

// Evaluates `e` and returns an owned `query.Value` (caller MUST release).
@(private)
eval_expr :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (res: query.Value, ok: bool) {
	if e == nil {
		return query.NULL, true
	}
	if !tick_step(ec) {
		return query.ABSENT, false
	}
	ec.depth += 1
	if ec.depth > ec.max_depth {
		ec.depth -= 1
		return ec_fail(ec, .Exceeded, "maximum evaluation depth exceeded")
	}
	defer ec.depth -= 1

	h := ec.h
	switch e.kind {
	case .Literal:
		if e.lit_num_raw != "" {
			v, pok, st := query.parse_number(h, e.lit_num_raw)
			if st != .Ok {
				return ec_fail_heap(ec)
			}
			if !pok {
				return ec_fail(ec, .Failed, "invalid wide numeric literal")
			}
			return v, true
		}
		return e.literal, true

	case .Interval:
		return ec_fail(ec, .Failed, "INTERVAL literal is only valid in date arithmetic or DATE_ADD/DATE_SUB")

	case .Param:
		// Prefer explicit `$param` / arg-2 bindings (`!pv.is_aux`) over `--with` / URI aux tables.
		for pv in ec.params {
			if !pv.is_aux && pv.name == e.param_name {
				if pv.value.kind == .Absent {
					return query.NULL, true
				}
				return query.retain(pv.value), true
			}
		}
		for pv in ec.params {
			if pv.is_aux && pv.name == e.param_name {
				if pv.value.kind == .Absent {
					return query.NULL, true
				}
				return query.retain(pv.value), true
			}
		}
		return ec_fail_unbound_param(ec, e.param_name)

	case .Path:
		return eval_path(ec, e)

	case .Unary:
		val, vok := eval_expr(ec, e.a)
		if !vok {
			return query.ABSENT, false
		}
		defer query.release(h, val)
		switch e.unary_op {
		case .Not:
			return tri_to_value(tri_not(to_tri_bool(h, val))), true
		case .Pos:
			if is_sql_null(val) {
				return query.NULL, true
			}
			if query.type_of(val) != .Number {
				return ec_fail(ec, .Failed, "unary '+' requires a numeric operand")
			}
			return query.retain(val), true
		case .Neg:
			if is_sql_null(val) {
				return query.NULL, true
			}
			if query.type_of(val) != .Number {
				return ec_fail(ec, .Failed, "unary '-' requires a numeric operand")
			}
			neg, st := query.num_neg(h, val)
			if st != .Ok {
				return ec_fail_heap(ec)
			}
			return neg, true
		}

	case .Binary:
		return eval_binary(ec, e)

	case .Is_Null:
		val, vok := eval_expr(ec, e.a)
		if !vok {
			return query.ABSENT, false
		}
		defer query.release(h, val)
		is_n := is_sql_null(val)
		return query.bool_value(!is_n if e.negated else is_n), true

	case .Is_Bool:
		val, vok := eval_expr(ec, e.a)
		if !vok {
			return query.ABSENT, false
		}
		defer query.release(h, val)
		tb := to_tri_bool(h, val)
		want: Tri_Bool = .True if e.bool_target else .False
		matched := tb == want
		return query.bool_value(!matched if e.negated else matched), true

	case .In_List:
		return eval_in_list(ec, e)

	case .Between:
		return eval_between(ec, e)

	case .Like:
		return eval_like(ec, e)

	case .Case:
		return eval_case(ec, e)

	case .Cast:
		return eval_cast(ec, e)

	case .Call:
		if e.over != nil {
			if e.win_idx >= 0 && e.win_idx < len(ec.win_vals) {
				return query.retain(ec.win_vals[e.win_idx]), true
			}
			return query.NULL, true
		}
		if is_agg_func(e.func_kind) {
			if e.agg_idx >= 0 && e.agg_idx < len(ec.agg_vals) {
				return query.retain(ec.agg_vals[e.agg_idx]), true
			}
			return query.NULL, true
		}
		return eval_scalar_call(ec, e)

	case .Embed, .Array_Embed, .Exists_Embed:
		return eval_embed_expr(ec, e)

	case .Subquery, .In_Subquery, .Exists_Subquery:
		return eval_subquery_expr(ec, e)
	}
	return query.NULL, true
}

