// Direct-to-column `CHECK` predicate folding into `rules.Node` fields.
package ddl

import "base:runtime"
import "stury:lib/schema/rules"

@(private)
apply_column_check :: proc(c: ^Compiler, col_idx: int, node_idx: rules.Node_Index, root: Expr_Index, extras: ^[dynamic]rules.Node_Index, sql_checks: ^[dynamic]rules.Sql_Check) {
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

// Folds `edge` into `n`, cloning only a changed bound into `d.texts`, or reports that it could not.
@(private = "file")
merge_num_edge :: proc(c: ^Compiler, n: ^rules.Node, edge: rules.Rules) -> bool {
	if c.oom {
		return true
	}
	merged_r, refused := rules.merged(n, edge)
	if refused != "" {
		return false
	}
	if merged_r.minimum != n.rules.minimum {
		merged_r.minimum = c_keep(c, merged_r.minimum)
	}
	if merged_r.maximum != n.rules.maximum {
		merged_r.maximum = c_keep(c, merged_r.maximum)
	}
	if c.oom {
		return true
	}
	n.rules = merged_r
	return true
}

@(private)
Atom_Kind :: enum u8 {
	Unsupported, True_Noop, Is_Null, Is_Bool, Bool_Ident,
	Num_Range, Length_Range, Str_Non_Empty, Const, In_List, Like,
}

@(private)
Col_Atom :: struct {
	kind:     Atom_Kind,
	negated:  bool,
	between:  bool,
	bool_val: bool, // for `.True_Noop`: true = `IN (..., NULL)` (EVERY_KIND), false = `LENGTH <> -1`
	kinds:    rules.Kinds,
	op:       Cmp_Op,
	lit:      Literal,
	lo, hi:   Literal,
	err_msg:  string,
}

@(private)
classify_col_atom :: proc(c: ^Compiler, col_idx: int, e: Expr, non_null_k: rules.Kinds, top: bool) -> Col_Atom {
	col_name := c.tbl.columns[col_idx].name
	bad :: #force_inline proc "contextless" (msg: string) -> Col_Atom {
		return {kind = .Unsupported, err_msg = msg}
	}

	#partial switch e.kind {
	case .Unsupported:
		return bad("unsupported expression in CHECK constraint")

	case .Is_Null:
		lhs := c.parsed.exprs[e.lhs]
		if lhs.kind != .Ident || !expr_matches_col(c, lhs, col_name) {
			return bad("unsupported IS NULL target in CHECK")
		}
		return {kind = .Is_Null, negated = e.negated}

	case .Is_Bool:
		lhs := c.parsed.exprs[e.lhs]
		if lhs.kind != .Ident || !expr_matches_col(c, lhs, col_name) || .Bool not_in non_null_k {
			return bad("unsupported IS TRUE/FALSE target in CHECK")
		}
		return {kind = .Is_Bool, negated = e.negated, bool_val = e.lit.bool_val}

	case .Ident:
		if expr_matches_col(c, e, col_name) && .Bool in non_null_k {
			return {kind = .Bool_Ident}
		}
		return bad("unsupported identifier predicate in CHECK")

	case .Compare:
		target, op, lit, cok := normalize_compare(c, col_idx, e)
		if !cok {
			return bad("unsupported comparison in CHECK constraint")
		}
		if target.kind == .Length_Call {
			if .String not_in non_null_k {
				return bad("LENGTH comparison on non-string column in CHECK")
			}
			if lit.kind != .Integer {
				return bad("non-integer LENGTH comparison in CHECK")
			}
			if op == .Neq && lit.int_val < 0 {
				return {kind = .True_Noop}
			}
			return {kind = .Length_Range, op = op, negated = op == .Neq && lit.int_val > 0, lit = lit}
		}
		switch lit.kind {
		case .Integer, .Decimal:
			nk := non_null_k & {.Integer, .Number}
			if nk == {} {
				break
			}
			if op == .Eq || op == .Neq {
				return {kind = .Const, op = op, negated = op == .Neq, kinds = nk, lit = lit}
			}
			return {kind = .Num_Range, op = op, kinds = nk, lit = lit}
		case .String:
			if .String not_in non_null_k {
				break
			}
			if op == .Neq && lit.text == "" {
				return {kind = .Str_Non_Empty}
			}
			if op == .Eq || op == .Neq {
				return {kind = .Const, op = op, negated = op == .Neq, kinds = {.String}, lit = lit}
			}
		case .Bool:
			if .Bool not_in non_null_k {
				break
			}
			if op == .Eq || op == .Neq {
				return {kind = .Const, op = op, negated = op == .Neq, kinds = {.Bool}, lit = lit}
			}
		case .Null:
			return bad("comparison with NULL in CHECK (use IS [NOT] NULL)")
		}
		return bad("unsupported comparison operator/type in CHECK")

	case .Between:
		lhs, lo, hi := c.parsed.exprs[e.lhs], c.parsed.exprs[e.rhs], c.parsed.exprs[e.hi]
		if lo.kind != .Literal || hi.kind != .Literal || !expr_matches_col(c, lhs, col_name) {
			return bad("unsupported BETWEEN expression in CHECK")
		}
		if lhs.kind == .Length_Call && .String in non_null_k && lo.lit.kind == .Integer && hi.lit.kind == .Integer && hi.lit.int_val >= 0 {
			return {kind = .Length_Range, between = true, negated = e.negated, lo = lo.lit, hi = hi.lit}
		}
		if nk := non_null_k & {.Integer, .Number}; lhs.kind == .Ident && nk != {} && (lo.lit.kind == .Integer || lo.lit.kind == .Decimal) && (hi.lit.kind == .Integer || hi.lit.kind == .Decimal) {
			return {kind = .Num_Range, between = true, negated = e.negated, kinds = nk, lo = lo.lit, hi = hi.lit}
		}
		return bad("unsupported BETWEEN expression in CHECK")

	case .In_List:
		lhs := c.parsed.exprs[e.lhs]
		if lhs.kind != .Ident || !expr_matches_col(c, lhs, col_name) {
			return bad("unsupported IN target in CHECK")
		}
		if e.null_listed {
			if !top {
				return bad("IN list with NULL inside a CHECK expression")
			}
			if !e.negated {
				return {kind = .True_Noop, bool_val = true}
			}
		}
		return {kind = .In_List, negated = e.negated}

	case .Like:
		lhs := c.parsed.exprs[e.lhs]
		if lhs.kind != .Ident || !expr_matches_col(c, lhs, col_name) || .String not_in non_null_k {
			return bad("unsupported LIKE target in CHECK")
		}
		return {kind = .Like, negated = e.negated}
	}
	return bad("unsupported expression in CHECK constraint")
}

@(private = "file")
try_fold_direct_col_pred :: proc(c: ^Compiler, col_idx: int, node_idx: rules.Node_Index, idx: Expr_Index, not_null: bool) -> bool {
	e := c.parsed.exprs[idx]
	n := &c.d.nodes[node_idx]
	non_null_k := c.col_non_null_k[col_idx]
	a := classify_col_atom(c, col_idx, e, non_null_k, true)

	switch a.kind {
	case .Unsupported:
		if e.kind == .Unsupported {
			mark_uncompiled(c, e, a.err_msg)
			return true
		}
		return false

	case .True_Noop:
		return true

	case .Is_Null:
		if a.negated {
			n.kinds -= {.Null}
			c.col_not_null[col_idx] = true
			if n.has_enum {
				strip_null_from_enum(n, c.allocator, &c.oom)
			}
		} else {
			n.kinds &= {.Null}
			if n.default_of != nil {
				if _, is_n := n.default_of.(rules.Null); !is_n {
					n.default_of = nil
				}
			}
		}
		return true

	case .Is_Bool:
		if !a.negated {
			if n.has_enum || n.const_of != nil {
				return false
			}
			n.kinds -= {.Null}
			c.col_not_null[col_idx] = true
			n.const_of = rules.Value(a.bool_val)
			return true
		}
		return non_null_k == {.Bool} && set_const_or_nullable_enum(c, n, rules.Value(!a.bool_val), not_null)

	case .Bool_Ident:
		return false

	case .Str_Non_Empty:
		n.rules.min_length = max(n.rules.min_length, 1)
		return true

	case .Const:
		if a.op == .Eq {
			if n.has_enum || n.const_of != nil { return false }
			v, vok := literal_to_value(c, a.lit)
			return !vok || set_const_or_nullable_enum(c, n, v, not_null)
		}
		if a.op == .Neq && a.lit.kind == .Bool && non_null_k == {.Bool} {
			return set_const_or_nullable_enum(c, n, rules.Value(!a.lit.bool_val), not_null)
		}
		return false

	case .Num_Range:
		if a.negated {
			return false
		}
		if a.between {
			return merge_num_edge(c, n, {minimum = a.lo.text, maximum = a.hi.text})
		}
		#partial switch a.op {
		case .Gte, .Gt: return merge_num_edge(c, n, {minimum = a.lit.text, exclusive_minimum = a.op == .Gt})
		case .Lte, .Lt: return merge_num_edge(c, n, {maximum = a.lit.text, exclusive_maximum = a.op == .Lt})
		}
		return false

	case .Length_Range:
		if a.negated {
			return false
		}
		if a.between {
			_ = apply_length_cmp(&n.rules, .Gte, a.lo.int_val)
			return apply_length_cmp(&n.rules, .Lte, a.hi.int_val)
		}
		return apply_length_cmp(&n.rules, a.op, a.lit.int_val)

	case .In_List:
		if a.negated || n.has_enum || n.const_of != nil {
			return false
		}
		vals, vok := build_value_slice(c, nil, e.literals, !not_null)
		if !vok {
			return true
		}
		n.enum_of = vals
		n.has_enum = true
		return true

	case .Like:
		if a.negated || n.rules.pattern != "" {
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
		if val < 0 {
			return true
		}
		if val == 0 {
			r.min_length = max(r.min_length, 1)
			return true
		}
	}
	return false
}
