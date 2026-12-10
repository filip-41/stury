// Direct-to-column `CHECK` predicate folding into `rules.Node` fields.
package ddl

import "base:runtime"
import "stury:lib/schema/rules"

@(private)
apply_column_check :: proc(c: ^Compiler, col_idx: int, node_idx: rules.Node_Index, root: Expr_Index, extras: ^[dynamic]rules.Node_Index, sql_checks: ^[dynamic]rules.Sql_Check = nil) {
	flatten_and(c, root, &c.work, &c.col_conjuncts)
	non_null_k := c.col_non_null_k[col_idx]

	for idx in c.col_conjuncts {
		if c_failed(c) {
			return
		}
		not_null := c.col_not_null[col_idx]
		if try_fold_direct_col_pred(c, col_idx, node_idx, idx, not_null) || c_failed(c) {
			continue
		}
		if sql_checks != nil {
			if sql_chk, is_cross := try_compile_cross_col_check(c, idx); is_cross {
				_ = c_push(c, sql_checks, sql_chk)
				continue
			}
			if c_failed(c) {
				return
			}
		}
		sub, compiled, null_eval := compile_bool_expr(c, idx, col_idx, non_null_k)
		if c_failed(c) || !compiled || sub == rules.NONE {
			continue
		}
		if null_eval == .False {
			c.col_not_null[col_idx] = true
		} else if !not_null {
			wok: bool
			sub, wok = wrap_allow_null(c, sub)
			if !wok {
				return
			}
		}
		_ = c_push(c, extras, sub)
	}
}

@(private = "file")
set_const_or_nullable_enum :: proc(c: ^Compiler, n: ^rules.Node, val: rules.Value, not_null: bool) -> bool {
	if n.has_enum || n.const_of != nil {
		return false
	}
	if not_null {
		n.const_of = val
		return true
	}
	vals, verr := make([]rules.Value, 2, c.allocator)
	if verr != nil || len(vals) < 2 {
		c.oom = true
		return true
	}
	vals[0], vals[1] = val, rules.Null{}
	n.enum_of = vals
	n.has_enum = true
	return true
}

// Folds `edge` into `n`, or reports that it could not, so the check compiles as its own node.
@(private = "file")
merge_num_edge :: proc(c: ^Compiler, n: ^rules.Node, edge: rules.Rules) -> bool {
	if c.oom {
		return true
	}
	merged_r, refused := rules.merged(n, edge)
	if refused != "" {
		return false
	}
	n.rules = merged_r
	return true
}

@(private = "file")
try_fold_direct_col_pred :: proc(c: ^Compiler, col_idx: int, node_idx: rules.Node_Index, idx: Expr_Index, not_null: bool) -> bool {
	e := c.parsed.exprs[idx]
	n := &c.d.nodes[node_idx]
	col_name := c.tbl.columns[col_idx].name

	#partial switch e.kind {
	case .Unsupported:
		mark_uncompiled(c, e, "unsupported expression in CHECK constraint")
		return true

	case .Is_Null:
		lhs := c.parsed.exprs[e.lhs]
		if lhs.kind != .Ident || !expr_matches_col(c, lhs, col_name) {
			return false
		}
		if e.negated {
			n.kinds -= {.Null}
			c.col_not_null[col_idx] = true
			if n.has_enum {
				strip_null_from_enum(n, c.allocator, &c.oom)
			}
		} else {
			n.kinds &= {.Null}
		}
		return true

	case .Is_Bool:
		lhs := c.parsed.exprs[e.lhs]
		if lhs.kind != .Ident || !expr_matches_col(c, lhs, col_name) || .Bool not_in n.kinds {
			return false
		}
		if !e.negated {
			// `x IS TRUE` / `x IS FALSE`: rejects NULL and forces exact boolean value.
			if n.has_enum || n.const_of != nil {
				return false
			}
			n.kinds -= {.Null}
			c.col_not_null[col_idx] = true
			n.const_of = rules.Value(e.lit.bool_val)
			return true
		}
		// `x IS NOT TRUE` / `x IS NOT FALSE`: admits NULL and `!val`.
		return set_const_or_nullable_enum(c, n, rules.Value(!e.lit.bool_val), not_null)

	case .Compare:
		return try_fold_compare(c, col_idx, n, e, not_null)

	case .Between:
		return !e.negated && try_fold_between(c, col_idx, n, e)

	case .In_List:
		// `x IN (..., NULL)` is true or unknown, so a check of it alone always passes.
		if e.null_listed && !e.negated {
			return true
		}
		if e.negated || n.has_enum || n.const_of != nil {
			return false
		}
		lhs := c.parsed.exprs[e.lhs]
		if lhs.kind != .Ident || !expr_matches_col(c, lhs, col_name) {
			return false
		}
		vals, vok := make_literal_values(c, e.literals, !not_null)
		if !vok {
			return true
		}
		n.enum_of = vals
		n.has_enum = true
		return true

	case .Like:
		if e.negated || n.rules.pattern != "" {
			return false
		}
		lhs := c.parsed.exprs[e.lhs]
		if lhs.kind != .Ident || !expr_matches_col(c, lhs, col_name) {
			return false
		}
		pat := like_to_ecma(c, e.pattern, e.escape)
		if !c.oom {
			n.rules.pattern = pat
		}
		return true
	}
	return false
}

@(private)
make_literal_values :: proc(c: ^Compiler, lits: []Literal, add_null: bool) -> ([]rules.Value, bool) {
	extra := 1 if add_null else 0
	total := len(lits) + extra
	vals, verr := make([]rules.Value, total, c.allocator)
	if verr != nil || len(vals) < total {
		c.oom = true
		return nil, false
	}
	for lit, i in lits {
		v, vok := literal_to_value(c, lit)
		if !vok {
			delete(vals, c.allocator)
			return nil, false
		}
		vals[i] = v
	}
	if add_null {
		vals[len(lits)] = rules.Null{}
	}
	return vals, true
}

@(private = "file")
strip_null_from_enum :: proc(n: ^rules.Node, allocator: runtime.Allocator, oom: ^bool) {
	kept := 0
	for v in n.enum_of {
		if _, is_null := v.(rules.Null); !is_null {
			kept += 1
		}
	}
	if kept == len(n.enum_of) {
		return
	}
	fresh, err := make([]rules.Value, kept, allocator)
	if err != nil || len(fresh) < kept {
		oom^ = true
		return
	}
	j := 0
	for v in n.enum_of {
		if _, is_null := v.(rules.Null); !is_null {
			fresh[j] = v
			j += 1
		}
	}
	delete(n.enum_of, allocator)
	n.enum_of = fresh
}

@(private = "file")
flip_cmp :: proc "contextless" (op: Cmp_Op) -> Cmp_Op {
	switch op {
	case .Eq:  return .Eq
	case .Neq: return .Neq
	case .Lt:  return .Gt
	case .Lte: return .Gte
	case .Gt:  return .Lt
	case .Gte: return .Lte
	}
	return op
}

@(private)
normalize_compare :: proc(c: ^Compiler, col_idx: int, e: Expr) -> (Expr, Cmp_Op, Literal, bool) {
	lhs, rhs := c.parsed.exprs[e.lhs], c.parsed.exprs[e.rhs]
	col_name := c.tbl.columns[col_idx].name
	if (lhs.kind == .Ident || lhs.kind == .Length_Call) && expr_matches_col(c, lhs, col_name) && rhs.kind == .Literal {
		return lhs, e.cmp, rhs.lit, true
	}
	if (rhs.kind == .Ident || rhs.kind == .Length_Call) && expr_matches_col(c, rhs, col_name) && lhs.kind == .Literal {
		return rhs, flip_cmp(e.cmp), lhs.lit, true
	}
	return {}, .Eq, {}, false
}

@(private = "file")
try_fold_compare :: proc(c: ^Compiler, col_idx: int, n: ^rules.Node, e: Expr, not_null: bool) -> bool {
	target, op, lit, ok := normalize_compare(c, col_idx, e)
	if !ok {
		return false
	}
	if target.kind == .Length_Call {
		return lit.kind == .Integer && apply_length_cmp(&n.rules, op, lit.int_val)
	}
	switch lit.kind {
	case .Integer, .Decimal:
		if n.kinds & {.Integer, .Number} == {} {
			return false
		}
		#partial switch op {
		case .Gte, .Gt: return merge_num_edge(c, n, {minimum = c_keep(c, lit.text), exclusive_minimum = op == .Gt})
		case .Lte, .Lt: return merge_num_edge(c, n, {maximum = c_keep(c, lit.text), exclusive_maximum = op == .Lt})
		case .Eq:
			if n.has_enum || n.const_of != nil { return false }
			v, vok := literal_to_value(c, lit)
			return !vok || set_const_or_nullable_enum(c, n, v, not_null)
		}
	case .String:
		if op == .Eq {
			if n.has_enum || n.const_of != nil { return false }
			v, vok := literal_to_value(c, lit)
			return !vok || set_const_or_nullable_enum(c, n, v, not_null)
		}
		if op == .Neq && lit.text == "" {
			n.rules.min_length = max(n.rules.min_length, 1)
			return true
		}
	case .Bool:
		if op == .Eq || op == .Neq {
			return set_const_or_nullable_enum(c, n, rules.Value(lit.bool_val if op == .Eq else !lit.bool_val), not_null)
		}
	case .Null:
	}
	return false
}

@(private)
apply_length_cmp :: proc "contextless" (r: ^rules.Rules, op: Cmp_Op, val: i64) -> bool {
	tighten :: proc "contextless" (slot: ^Maybe(u64), limit: u64) {
		if cur, has := slot^.(u64); has {
			slot^ = min(cur, limit)
		} else {
			slot^ = limit
		}
	}
	switch op {
	case .Gte:
		if val > 0 { r.min_length = max(r.min_length, u64(val)) }
		return true
	case .Gt:
		if val >= 0 { r.min_length = max(r.min_length, u64(val) + 1) }
		return true
	case .Lte:
		if val < 0 { return false }
		tighten(&r.max_length, u64(val))
		return true
	case .Lt:
		if val <= 0 { return false }
		tighten(&r.max_length, u64(val - 1))
		return true
	case .Eq:
		if val < 0 { return false }
		r.min_length = max(r.min_length, u64(val))
		tighten(&r.max_length, u64(val))
		return true
	case .Neq:
		if val == 0 {
			r.min_length = max(r.min_length, 1)
			return true
		}
	}
	return false
}

@(private = "file")
try_fold_between :: proc(c: ^Compiler, col_idx: int, n: ^rules.Node, e: Expr) -> bool {
	lhs, lo, hi := c.parsed.exprs[e.lhs], c.parsed.exprs[e.rhs], c.parsed.exprs[e.hi]
	col_name := c.tbl.columns[col_idx].name
	if lo.kind != .Literal || hi.kind != .Literal || !expr_matches_col(c, lhs, col_name) {
		return false
	}
	if lhs.kind == .Length_Call && lo.lit.kind == .Integer && hi.lit.kind == .Integer && hi.lit.int_val >= 0 {
		_ = apply_length_cmp(&n.rules, .Gte, lo.lit.int_val)
		return apply_length_cmp(&n.rules, .Lte, hi.lit.int_val)
	}
	if lhs.kind == .Ident && n.kinds & {.Integer, .Number} != {} && (lo.lit.kind == .Integer || lo.lit.kind == .Decimal) && (hi.lit.kind == .Integer || hi.lit.kind == .Decimal) {
		return merge_num_edge(c, n, {minimum = c_keep(c, lo.lit.text), maximum = c_keep(c, hi.lit.text)})
	}
	return false
}
