// SQL `CHECK` expression analysis, 3-valued logic compilation, folding, and `LIKE` pattern lowering.
package ddl

import "base:runtime"
import "core:slice"
import "stury:lib/schema/rules"

// ============================================================================
// CHECK expression analysis & compilation (explicit stacks, zero recursion)
// ============================================================================

@(private)
check_single_column :: proc(c: ^Compiler, root: Expr_Index) -> (int, bool) {
	stack := make([dynamic]Expr_Index, c.scratch)
	if !c_push(c, &stack, root) {
		return -1, false
	}
	found := -1
	for len(stack) > 0 {
		idx := pop(&stack)
		if idx == NO_EXPR {
			continue
		}
		e := c.parsed.exprs[idx]
		#partial switch e.kind {
		case .Ident, .Length_Call:
			if e.table_qual != "" && !ascii_eq_fold(e.table_qual, c.tbl.name) {
				return -1, false
			}
			ci := c_find_col(c, e.ident)
			if ci < 0 || (found >= 0 && found != ci) {
				return -1, false
			}
			found = ci
		case .Compare, .And, .Or:
			if !c_push(c, &stack, e.lhs, e.rhs) { return -1, false }
		case .Between:
			if !c_push(c, &stack, e.lhs, e.rhs, e.hi) { return -1, false }
		case .In_List, .Is_Null, .Like, .Not:
			if !c_push(c, &stack, e.lhs) { return -1, false }
		}
	}
	return found, found >= 0
}

@(private = "file")
mark_uncompiled :: proc(c: ^Compiler, e: Expr, msg: string) {
	c.uncompiled += 1
	if c.opts.strict_checks && c.err.kind == .None {
		c.err = make_error(.Bad_Check, msg, c.allocator, c.parsed.src, e.offset, c.tbl.name)
	}
}

@(private)
apply_column_check :: proc(c: ^Compiler, col_idx: int, node_idx: rules.Node_Index, root: Expr_Index, extras: ^[dynamic]rules.Node_Index) {
	work := make([dynamic]Expr_Index, c.scratch)
	conjuncts := make([dynamic]Expr_Index, c.scratch)
	flatten_and(c, root, &work, &conjuncts)
	non_null_k := c.col_non_null_k[col_idx]

	for idx in conjuncts {
		if c_failed(c) {
			return
		}
		not_null := c.col_not_null[col_idx]
		if try_fold_direct_col_pred(c, col_idx, node_idx, idx, not_null) || c_failed(c) {
			continue
		}
		sub, compiled, null_eval := compile_bool_expr(c, idx, col_idx, non_null_k)
		if c_failed(c) || !compiled || sub == rules.NONE {
			continue
		}
		if !not_null && null_eval != .False {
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
	if verr != nil {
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
			n.kinds = {.Null}
		}
		return true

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

@(private = "file")
make_literal_values :: proc(c: ^Compiler, lits: []Literal, add_null: bool) -> ([]rules.Value, bool) {
	extra := 1 if add_null else 0
	vals, verr := make([]rules.Value, len(lits) + extra, c.allocator)
	if verr != nil {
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
	if err != nil {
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

@(private = "file")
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

@(private = "file")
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

@(private)
Null_Eval :: enum u8 { False, Unknown, True }

@(private = "file")
is_pure_null :: proc "contextless" (n: ^rules.Node) -> bool {
	return n.kinds == {.Null} && is_bare_node(n) && len(n.all_of) == 0 && len(n.any_of) == 0 && n.not == nil
}

@(private = "file")
wrap_allow_null :: proc(c: ^Compiler, raw_node: rules.Node_Index) -> (rules.Node_Index, bool) {
	rn := &c.d.nodes[raw_node]
	if is_pure_null(rn) {
		return raw_node, true
	}
	if rn.not != nil && rn.kinds == rules.EVERY_KIND && is_bare_node(rn) && len(rn.all_of) == 0 && len(rn.any_of) == 0 {
		not_target := &c.d.nodes[rn.not.?]
		if .Null not_in not_target.kinds || not_target.const_of != nil || not_target.has_enum {
			return raw_node, true
		}
	}
	if is_pure_any_of(rn) {
		for arm in rn.any_of {
			if is_pure_null(&c.d.nodes[arm]) {
				return raw_node, true
			}
		}
	}
	null_arm := c_scalar(c, rules.Node{kinds = {.Null}})
	if c.oom {
		return rules.NONE, false
	}
	rn = &c.d.nodes[raw_node]
	if is_pure_any_of(rn) {
		arms, aerr := make([]rules.Node_Index, len(rn.any_of) + 1, c.allocator)
		if aerr != nil {
			c.oom = true
			return rules.NONE, false
		}
		copy(arms, rn.any_of)
		arms[len(rn.any_of)] = null_arm
		delete(rn.any_of, c.allocator)
		rn.any_of = arms
		return raw_node, true
	}
	arms, aerr := make([]rules.Node_Index, 2, c.allocator)
	if aerr != nil {
		c.oom = true
		return rules.NONE, false
	}
	arms[0], arms[1] = raw_node, null_arm
	wrap := c_scalar(c, rules.Node{kinds = rules.EVERY_KIND, any_of = arms})
	return wrap, !c.oom
}

@(private = "file")
Eval_Frame :: struct {
	expr:        Expr_Index,
	visited:     bool,
	strict_true: bool,
}

@(private = "file")
Eval_Result :: struct {
	node:      rules.Node_Index,
	ok:        bool,
	null_eval: Null_Eval,
}

// Unified explicit-stack post-order compiler for both single-column (`col_idx >= 0`) and
// multi-column table-level (`col_idx < 0`) boolean CHECK expressions under SQL 3-valued logic.
@(private)
compile_bool_expr :: proc(
	c: ^Compiler,
	root: Expr_Index,
	col_idx: int,
	non_null_k: rules.Kinds,
) -> (rules.Node_Index, bool, Null_Eval) {
	is_table := col_idx < 0
	stack := make([dynamic]Eval_Frame, c.scratch)
	results := make([dynamic]Eval_Result, c.scratch)
	if !c_push(c, &stack, Eval_Frame{expr = root}) {
		return rules.NONE, false, .Unknown
	}

	for len(stack) > 0 && !c_failed(c) {
		fr := pop(&stack)
		if fr.expr == NO_EXPR {
			_ = c_push(c, &results, Eval_Result{node = rules.NONE, null_eval = .Unknown})
			continue
		}
		e := c.parsed.exprs[fr.expr]
		if !fr.visited && (e.kind == .And || e.kind == .Or || e.kind == .Not) {
			_ = c_push(c, &stack, Eval_Frame{expr = fr.expr, visited = true, strict_true = fr.strict_true})
			if e.kind == .Not {
				_ = c_push(c, &stack, Eval_Frame{expr = e.lhs, strict_true = !fr.strict_true})
			} else {
				_ = c_push(c, &stack, Eval_Frame{expr = e.rhs, strict_true = fr.strict_true}, Eval_Frame{expr = e.lhs, strict_true = fr.strict_true})
			}
			continue
		}

		#partial switch e.kind {
		case .Not:
			child := pop(&results)
			ne: Null_Eval = .True if child.null_eval == .False else (.False if child.null_eval == .True else .Unknown)
			if !child.ok || child.node == rules.NONE {
				_ = c_push(c, &results, Eval_Result{node = rules.NONE, null_eval = ne})
			} else {
				nid := c_not(c, child.node, {.Object} if is_table else rules.EVERY_KIND)
				_ = c_push(c, &results, Eval_Result{node = nid, ok = !c.oom, null_eval = ne})
			}

		case .And, .Or:
			r_res, l_res := pop(&results), pop(&results)
			ne: Null_Eval = .Unknown
			if e.kind == .And {
				if l_res.null_eval == .False || r_res.null_eval == .False { ne = .False } else if l_res.null_eval == .True && r_res.null_eval == .True { ne = .True }
			} else {
				if l_res.null_eval == .True || r_res.null_eval == .True { ne = .True } else if l_res.null_eval == .False && r_res.null_eval == .False { ne = .False }
			}
			if !l_res.ok || !r_res.ok {
				_ = c_push(c, &results, Eval_Result{node = rules.NONE, null_eval = ne})
			} else {
				nid := combine_logic(c, l_res.node, r_res.node, e.kind == .And)
				_ = c_push(c, &results, Eval_Result{node = nid, ok = !c.oom, null_eval = ne})
			}

		case:
			if !is_table {
				atom, aok, ane := compile_col_atom(c, col_idx, e, non_null_k, fr.expr == root)
				_ = c_push(c, &results, Eval_Result{node = atom, ok = aok, null_eval = ane})
			} else {
				res := compile_table_leaf(c, fr.expr, e, fr.strict_true, fr.expr == root)
				_ = c_push(c, &results, res)
			}
		}
	}

	if c_failed(c) || len(results) == 0 {
		return rules.NONE, false, .Unknown
	}
	res := results[len(results) - 1]
	return res.node, res.ok, res.null_eval
}

@(private = "file")
compile_table_leaf :: proc(c: ^Compiler, expr_idx: Expr_Index, e: Expr, strict_true, top: bool) -> Eval_Result {
	ci, is_single := check_single_column(c, expr_idx)
	if !is_single {
		mark_uncompiled(c, e, "cross-column CHECK predicate cannot be represented in rules.Description")
		return {node = rules.NONE}
	}
	col_pred, pok, atom_ne := compile_col_atom(c, ci, e, c.col_non_null_k[ci], top)
	if !pok || col_pred == rules.NONE {
		return {node = rules.NONE}
	}
	// An absent column the database fills in is no absent value.
	req := atom_ne != .True && !(c.default_optional && c.tbl.columns[ci].has_default)
	if atom_ne == .Unknown && !c.col_not_null[ci] {
		if !strict_true {
			req = false
			wok: bool
			col_pred, wok = wrap_allow_null(c, col_pred)
			if !wok {
				return {node = rules.NONE}
			}
		} else if .Null in c.d.nodes[col_pred].kinds {
			not_null_node := c_scalar(c, rules.Node{kinds = c.col_non_null_k[ci]})
			col_pred = combine_logic(c, not_null_node, col_pred, true)
			if c.oom {
				return {node = rules.NONE}
			}
		}
	}
	mems, merr := make([]rules.Member, 1, c.allocator)
	if merr != nil {
		c.oom = true
		return {node = rules.NONE}
	}
	mems[0] = {name = c_keep(c, c.tbl.columns[ci].name), node = col_pred, required = req}
	if c.oom {
		delete(mems, c.allocator)
		return {node = rules.NONE}
	}
	oid := c_add_object(c, rules.Object{members = mems, additional = rules.NONE, keys = rules.NONE})
	if c.oom {
		return {node = rules.NONE}
	}
	return {node = c_add_node(c, rules.Node{kinds = {.Object}, array = -1, object = oid}), ok = !c.oom}
}

@(private = "file")
compile_col_atom :: proc(c: ^Compiler, col_idx: int, e: Expr, non_null_k: rules.Kinds, top: bool) -> (rules.Node_Index, bool, Null_Eval) {
	col_name := c.tbl.columns[col_idx].name

	#partial switch e.kind {
	case .Is_Null:
		lhs := c.parsed.exprs[e.lhs]
		if lhs.kind != .Ident || !expr_matches_col(c, lhs, col_name) {
			mark_uncompiled(c, e, "unsupported IS NULL target in CHECK")
			return rules.NONE, false, .Unknown
		}
		k := rules.EVERY_KIND - {.Null} if e.negated else rules.Kinds{.Null}
		return c_scalar(c, rules.Node{kinds = k}), !c.oom, .False if e.negated else .True

	case .Ident:
		if expr_matches_col(c, e, col_name) && .Bool in non_null_k {
			return c_scalar(c, rules.Node{kinds = {.Bool}, const_of = rules.Value(true)}), !c.oom, .Unknown
		}
		mark_uncompiled(c, e, "unsupported identifier predicate in CHECK")
		return rules.NONE, false, .Unknown

	case .Compare:
		target, op, lit, cok := normalize_compare(c, col_idx, e)
		if !cok {
			mark_uncompiled(c, e, "unsupported comparison in CHECK constraint")
			return rules.NONE, false, .Unknown
		}
		if target.kind == .Length_Call {
			if lit.kind != .Integer {
				mark_uncompiled(c, e, "non-integer LENGTH comparison in CHECK")
				return rules.NONE, false, .Unknown
			}
			if op == .Neq && lit.int_val > 0 {
				eq_n := c_scalar(c, rules.Node{kinds = {.String}, rules = {min_length = u64(lit.int_val), max_length = u64(lit.int_val)}})
				return c_maybe_not(c, eq_n, true)
			}
			n := rules.Node{kinds = {.String}}
			if !apply_length_cmp(&n.rules, op, lit.int_val) {
				mark_uncompiled(c, e, "unsatisfiable LENGTH comparison in CHECK")
				return rules.NONE, false, .Unknown
			}
			return c_scalar(c, n), !c.oom, .Unknown
		}
		switch lit.kind {
		case .Integer, .Decimal:
			nk := non_null_k & {.Integer, .Number}
			if nk == {} {
				break
			}
			#partial switch op {
			case .Gte, .Gt: return c_scalar(c, rules.Node{kinds = nk, rules = {minimum = c_keep(c, lit.text), exclusive_minimum = op == .Gt}}), !c.oom, .Unknown
			case .Lte, .Lt: return c_scalar(c, rules.Node{kinds = nk, rules = {maximum = c_keep(c, lit.text), exclusive_maximum = op == .Lt}}), !c.oom, .Unknown
			case .Eq, .Neq:
				v, vok := literal_to_value(c, lit)
				if !vok { return rules.NONE, false, .Unknown }
				return c_maybe_not(c, c_scalar(c, rules.Node{kinds = nk, const_of = v}), op == .Neq)
			}
		case .String:
			if op == .Neq && lit.text == "" {
				return c_scalar(c, rules.Node{kinds = {.String}, rules = {min_length = 1}}), !c.oom, .Unknown
			}
			if op == .Eq || op == .Neq {
				v, vok := literal_to_value(c, lit)
				if !vok { return rules.NONE, false, .Unknown }
				return c_maybe_not(c, c_scalar(c, rules.Node{kinds = {.String}, const_of = v}), op == .Neq)
			}
		case .Bool:
			if op == .Eq || op == .Neq {
				return c_scalar(c, rules.Node{kinds = {.Bool}, const_of = rules.Value(lit.bool_val if op == .Eq else !lit.bool_val)}), !c.oom, .Unknown
			}
		case .Null:
			mark_uncompiled(c, e, "comparison with NULL in CHECK (use IS [NOT] NULL)")
			return rules.NONE, false, .Unknown
		}
		mark_uncompiled(c, e, "unsupported comparison operator/type in CHECK")
		return rules.NONE, false, .Unknown

	case .Between:
		lhs, lo, hi := c.parsed.exprs[e.lhs], c.parsed.exprs[e.rhs], c.parsed.exprs[e.hi]
		if lo.kind != .Literal || hi.kind != .Literal || !expr_matches_col(c, lhs, col_name) {
			mark_uncompiled(c, e, "unsupported BETWEEN expression in CHECK")
			return rules.NONE, false, .Unknown
		}
		if lhs.kind == .Length_Call && lo.lit.kind == .Integer && hi.lit.kind == .Integer && hi.lit.int_val >= 0 {
			inner := c_scalar(c, rules.Node{kinds = {.String}, rules = {min_length = u64(max(lo.lit.int_val, 0)), max_length = u64(hi.lit.int_val)}})
			return c_maybe_not(c, inner, e.negated)
		}
		if nk := non_null_k & {.Integer, .Number}; lhs.kind == .Ident && nk != {} && (lo.lit.kind == .Integer || lo.lit.kind == .Decimal) && (hi.lit.kind == .Integer || hi.lit.kind == .Decimal) {
			inner := c_scalar(c, rules.Node{kinds = nk, rules = {minimum = c_keep(c, lo.lit.text), maximum = c_keep(c, hi.lit.text)}})
			return c_maybe_not(c, inner, e.negated)
		}
		mark_uncompiled(c, e, "unsupported BETWEEN expression in CHECK")
		return rules.NONE, false, .Unknown

	case .In_List:
		lhs := c.parsed.exprs[e.lhs]
		if lhs.kind != .Ident || !expr_matches_col(c, lhs, col_name) {
			mark_uncompiled(c, e, "unsupported IN target in CHECK")
			return rules.NONE, false, .Unknown
		}
		// A listed NULL makes the answer unknown where it would be false, or true where it would be unknown. Alone in a
		// check, `NOT IN` then fails only on a listed value and `IN` never fails. Inside an expression it is not modelled.
		if e.null_listed {
			if !top {
				mark_uncompiled(c, e, "IN list with NULL inside a CHECK expression")
				return rules.NONE, false, .Unknown
			}
			if !e.negated {
				return c_scalar(c, rules.Node{kinds = rules.EVERY_KIND}), !c.oom, .Unknown
			}
		}
		vals, vok := make_literal_values(c, e.literals, false)
		if !vok {
			return rules.NONE, false, .Unknown
		}
		return c_maybe_not(c, c_scalar(c, rules.Node{kinds = non_null_k, has_enum = true, enum_of = vals}), e.negated)

	case .Like:
		lhs := c.parsed.exprs[e.lhs]
		if lhs.kind != .Ident || !expr_matches_col(c, lhs, col_name) {
			mark_uncompiled(c, e, "unsupported LIKE target in CHECK")
			return rules.NONE, false, .Unknown
		}
		pat := like_to_ecma(c, e.pattern, e.escape)
		if c.oom {
			return rules.NONE, false, .Unknown
		}
		return c_maybe_not(c, c_scalar(c, rules.Node{kinds = {.String}, rules = {pattern = pat}}), e.negated)
	}

	mark_uncompiled(c, e, "unsupported expression in CHECK constraint")
	return rules.NONE, false, .Unknown
}

@(private = "file")
combine_logic :: proc(c: ^Compiler, a, b: rules.Node_Index, is_all: bool) -> rules.Node_Index {
	na, nb := &c.d.nodes[a], &c.d.nodes[b]
	a_flat := is_pure_all_of(na) if is_all else is_pure_any_of(na)
	b_flat := is_pure_all_of(nb) if is_all else is_pure_any_of(nb)
	a_list := na.all_of if is_all else na.any_of
	b_list := nb.all_of if is_all else nb.any_of
	list, err := make([]rules.Node_Index, (len(a_list) if a_flat else 1) + (len(b_list) if b_flat else 1), c.allocator)
	if err != nil {
		c.oom = true
		return rules.NONE
	}
	pos := 0
	if a_flat {
		copy(list[pos:], a_list)
		pos += len(a_list)
	} else {
		list[pos] = a
		pos += 1
	}
	if b_flat {
		copy(list[pos:], b_list)
	} else {
		list[pos] = b
	}
	node := rules.Node{kinds = rules.EVERY_KIND}
	if is_all { node.all_of = list } else { node.any_of = list }
	return c_scalar(c, node)
}

@(private = "file")
is_bare_node :: proc "contextless" (n: ^rules.Node) -> bool {
	return n.rules == {} && n.array < 0 && n.object < 0 && !n.has_enum && n.const_of == nil && len(n.one_of) == 0
}

@(private = "file")
is_pure_all_of :: proc "contextless" (n: ^rules.Node) -> bool {
	return len(n.all_of) > 0 && n.kinds == rules.EVERY_KIND && is_bare_node(n) && len(n.any_of) == 0 && n.not == nil
}

@(private = "file")
is_pure_any_of :: proc "contextless" (n: ^rules.Node) -> bool {
	return len(n.any_of) > 0 && n.kinds == rules.EVERY_KIND && is_bare_node(n) && len(n.all_of) == 0 && n.not == nil
}

@(private)
can_inline_single_all_of :: proc "contextless" (dst, src: ^rules.Node) -> bool {
	if src.kinds != rules.EVERY_KIND || !is_bare_node(src) || len(src.all_of) > 0 {
		return false
	}
	return (len(src.any_of) > 0 && len(dst.any_of) == 0 && src.not == nil) ||
		(src.not != nil && dst.not == nil && len(src.any_of) == 0)
}

@(private)
inline_into :: proc(dst, src: ^rules.Node, allocator: runtime.Allocator, oom: ^bool) {
	if len(src.any_of) > 0 {
		if cl, err := slice.clone(src.any_of, allocator); err != nil {
			oom^ = true
		} else {
			dst.any_of = cl
		}
	} else if src.not != nil {
		dst.not = src.not
	}
}

@(private = "file")
like_to_ecma :: proc(c: ^Compiler, pat: string, esc: u8) -> string {
	buf := make([dynamic]u8, 0, len(pat) * 2 + 2, c.scratch)
	push_esc :: proc(c: ^Compiler, buf: ^[dynamic]u8, ch: u8) {
		switch ch {
		case '.', '^', '$', '*', '+', '?', '(', ')', '[', ']', '{', '}', '|', '\\', '/':
			_ = c_push(c, buf, '\\')
		}
		_ = c_push(c, buf, ch)
	}
	_ = c_push(c, &buf, '^')
	for i := 0; i < len(pat) && !c.oom; i += 1 {
		ch := pat[i]
		if esc != 0 && ch == esc && i + 1 < len(pat) {
			i += 1
			push_esc(c, &buf, pat[i])
		} else if ch == '%' {
			_ = c_push(c, &buf, '[', '\\', 's', '\\', 'S', ']', '*')
		} else if ch == '_' {
			_ = c_push(c, &buf, '[', '\\', 's', '\\', 'S', ']')
		} else {
			push_esc(c, &buf, ch)
		}
	}
	_ = c_push(c, &buf, '$')
	if c.oom {
		return ""
	}
	return c_keep(c, string(buf[:]))
}
