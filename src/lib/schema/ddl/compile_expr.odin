// Explicit-stack SQL `CHECK` boolean expression compiler under SQL 3-valued logic and `LIKE` pattern lowering.
package ddl

import "base:runtime"
import "core:slice"
import "stury:lib/schema/rules"

@(private)
check_single_column :: proc(c: ^Compiler, root: Expr_Index) -> (int, bool) {
	clear(&c.single_stack)
	if !c_push(c, &c.single_stack, root) {
		return -1, false
	}
	found := -1
	for len(c.single_stack) > 0 {
		idx := pop(&c.single_stack)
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
			if !c_push(c, &c.single_stack, e.lhs, e.rhs) { return -1, false }
		case .Between:
			if !c_push(c, &c.single_stack, e.lhs, e.rhs, e.hi) { return -1, false }
		case .In_List, .Is_Null, .Is_Bool, .Like, .Not:
			if !c_push(c, &c.single_stack, e.lhs) { return -1, false }
		}
	}
	return found, found >= 0
}

@(private)
try_compile_cross_col_check :: proc(c: ^Compiler, idx: Expr_Index) -> (rules.Sql_Check, bool) {
	if idx == NO_EXPR {
		return {}, false
	}
	e := c.parsed.exprs[idx]
	negated := false
	for e.kind == .Not && e.lhs != NO_EXPR {
		negated = !negated
		e = c.parsed.exprs[e.lhs]
	}
	if e.kind != .Compare || e.lhs == NO_EXPR || e.rhs == NO_EXPR {
		return {}, false
	}
	lhs, rhs := c.parsed.exprs[e.lhs], c.parsed.exprs[e.rhs]
	if lhs.kind != .Ident || rhs.kind != .Ident {
		return {}, false
	}
	if lhs.table_qual != "" && !ascii_eq_fold(lhs.table_qual, c.tbl.name) {
		return {}, false
	}
	if rhs.table_qual != "" && !ascii_eq_fold(rhs.table_qual, c.tbl.name) {
		return {}, false
	}
	li := c_find_col(c, lhs.ident)
	ri := c_find_col(c, rhs.ident)
	if li < 0 || ri < 0 || li == ri {
		return {}, false
	}
	op: rules.Sql_Cmp_Op
	switch e.cmp {
	case .Eq:  op = .Neq if negated else .Eq
	case .Neq: op = .Eq if negated else .Neq
	case .Lt:  op = .Gte if negated else .Lt
	case .Lte: op = .Gt if negated else .Lte
	case .Gt:  op = .Lte if negated else .Gt
	case .Gte: op = .Lt if negated else .Gte
	}
	lhs_name := c_keep(c, c.tbl.columns[li].name)
	rhs_name := c_keep(c, c.tbl.columns[ri].name)
	if c.oom {
		return {}, false
	}
	return rules.Sql_Check{lhs = lhs_name, rhs = rhs_name, op = op}, true
}

@(private)
mark_uncompiled :: proc(c: ^Compiler, e: Expr, msg: string) {
	c.uncompiled += 1
	if c.opts.strict_checks && c.err.kind == .None {
		c.err = make_error(.Bad_Check, msg, c.allocator, c.parsed.src, e.offset, c.tbl.name)
	}
}

@(private)
Null_Eval :: enum u8 { False, Unknown, True }

@(private = "file")
is_pure_null :: proc "contextless" (n: ^rules.Node) -> bool {
	return n.kinds == {.Null} && is_bare_node(n) && len(n.all_of) == 0 && len(n.any_of) == 0 && n.not == nil
}

@(private)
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
		want := len(rn.any_of) + 1
		arms, aerr := make([]rules.Node_Index, want, c.allocator)
		if aerr != nil || len(arms) < want {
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
	if aerr != nil || len(arms) < 2 {
		c.oom = true
		return rules.NONE, false
	}
	arms[0], arms[1] = raw_node, null_arm
	wrap := c_scalar(c, rules.Node{kinds = rules.EVERY_KIND, any_of = arms})
	return wrap, !c.oom
}

@(private)
Eval_Frame :: struct {
	expr:        Expr_Index,
	visited:     bool,
	strict_true: bool,
}

@(private)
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
	clear(&c.eval_stack)
	clear(&c.eval_results)
	if !c_push(c, &c.eval_stack, Eval_Frame{expr = root}) {
		return rules.NONE, false, .Unknown
	}

	for len(c.eval_stack) > 0 && !c_failed(c) {
		fr := pop(&c.eval_stack)
		if fr.expr == NO_EXPR {
			_ = c_push(c, &c.eval_results, Eval_Result{node = rules.NONE, null_eval = .Unknown})
			continue
		}
		e := c.parsed.exprs[fr.expr]
		if !fr.visited && (e.kind == .And || e.kind == .Or || e.kind == .Not) {
			_ = c_push(c, &c.eval_stack, Eval_Frame{expr = fr.expr, visited = true, strict_true = fr.strict_true})
			if e.kind == .Not {
				_ = c_push(c, &c.eval_stack, Eval_Frame{expr = e.lhs, strict_true = !fr.strict_true})
			} else {
				_ = c_push(c, &c.eval_stack, Eval_Frame{expr = e.rhs, strict_true = fr.strict_true}, Eval_Frame{expr = e.lhs, strict_true = fr.strict_true})
			}
			continue
		}

		#partial switch e.kind {
		case .Not:
			child := pop(&c.eval_results)
			ne: Null_Eval = .True if child.null_eval == .False else (.False if child.null_eval == .True else .Unknown)
			if !child.ok || child.node == rules.NONE {
				_ = c_push(c, &c.eval_results, Eval_Result{node = rules.NONE, null_eval = ne})
			} else {
				nid := c_not(c, child.node, {.Object} if is_table else rules.EVERY_KIND)
				_ = c_push(c, &c.eval_results, Eval_Result{node = nid, ok = !c.oom, null_eval = ne})
			}

		case .And, .Or:
			r_res, l_res := pop(&c.eval_results), pop(&c.eval_results)
			ne: Null_Eval = .Unknown
			if e.kind == .And {
				if l_res.null_eval == .False || r_res.null_eval == .False { ne = .False } else if l_res.null_eval == .True && r_res.null_eval == .True { ne = .True }
			} else {
				if l_res.null_eval == .True || r_res.null_eval == .True { ne = .True } else if l_res.null_eval == .False && r_res.null_eval == .False { ne = .False }
			}
			if !l_res.ok || !r_res.ok {
				_ = c_push(c, &c.eval_results, Eval_Result{node = rules.NONE, null_eval = ne})
			} else {
				nid := combine_logic(c, l_res.node, r_res.node, e.kind == .And)
				_ = c_push(c, &c.eval_results, Eval_Result{node = nid, ok = !c.oom, null_eval = ne})
			}

		case:
			if !is_table {
				atom, aok, ane := compile_col_atom(c, col_idx, e, non_null_k, fr.expr == root)
				_ = c_push(c, &c.eval_results, Eval_Result{node = atom, ok = aok, null_eval = ane})
			} else {
				res := compile_table_leaf(c, fr.expr, e, fr.strict_true, fr.expr == root)
				_ = c_push(c, &c.eval_results, res)
			}
		}
	}

	if c_failed(c) || len(c.eval_results) == 0 {
		return rules.NONE, false, .Unknown
	}
	res := c.eval_results[len(c.eval_results) - 1]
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
	// An absent column the database fills in is no absent value in positive context;
	// under `NOT` (`strict_true`), require presence so an omitted defaulted column is not falsely rejected.
	req := atom_ne != .True && (strict_true || !(c.default_optional && c.tbl.columns[ci].has_default))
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
	if merr != nil || len(mems) < 1 {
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

	case .Is_Bool:
		lhs := c.parsed.exprs[e.lhs]
		if lhs.kind != .Ident || !expr_matches_col(c, lhs, col_name) || .Bool not_in non_null_k {
			mark_uncompiled(c, e, "unsupported IS TRUE/FALSE target in CHECK")
			return rules.NONE, false, .Unknown
		}
		inner := c_scalar(c, rules.Node{kinds = {.Bool}, const_of = rules.Value(e.lit.bool_val)})
		if !e.negated {
			return inner, !c.oom, .False
		}
		return c_not(c, inner), !c.oom, .True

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
	want := (len(a_list) if a_flat else 1) + (len(b_list) if b_flat else 1)
	list, err := make([]rules.Node_Index, want, c.allocator)
	if err != nil || len(list) < want {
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
		if cl, err := slice.clone(src.any_of, allocator); err != nil || len(cl) < len(src.any_of) {
			delete(cl, allocator)
			oom^ = true
		} else {
			dst.any_of = cl
		}
	} else if src.not != nil {
		dst.not = src.not
	}
}

@(private)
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
