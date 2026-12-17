package jsonpath

import "core:slice"
import "stury:lib/base/regex"
import "stury:lib/query"

// Filter expression parsing and RFC 9535 §2.4 well-typedness checking.

@(private)
step_logical_expr :: proc(p: ^Parser, f: ^Parse_Frame, $child: Frame_Kind, $op_ch: u8, $kind: Expr_Kind, $err_msg: string) {
	if f.stage == 0 {
		f.stage = 1
		push_frame(p, {kind = child, allow_bare_value = f.allow_bare_value})
		return
	}
	if f.stage == 1 {
		f.lhs = p.result_expr
	} else {
		node := alloc_expr(p, {kind = kind, type = .Logical, a = f.lhs, b = p.result_expr})
		if node == nil {
			return
		}
		f.lhs = node
	}
	saved := p.i
	skip_s(p)
	if p.i + 1 < len(p.src) && p.src[p.i] == op_ch && p.src[p.i + 1] == op_ch {
		if f.stage == 1 && (f.lhs == nil || (f.lhs.type != .Logical && f.lhs.type != .Nodes)) {
			fail(p, .Syntax if (f.lhs != nil && f.lhs.kind == .Literal) else .Semantic, saved, err_msg)
			return
		}
		p.i += 2
		skip_s(p)
		f.stage = 2
		push_frame(p, {kind = child, allow_bare_value = false})
		return
	}
	p.i = saved
	p.result_expr = f.lhs
	pop_frame(p)
}

@(private = "file")
try_start_compare :: proc(p: ^Parser, f: ^Parse_Frame, lhs: ^Expr, valid: bool, err_msg: string) -> bool {
	saved := p.i
	skip_s(p)
	if op, has_op := peek_and_consume_cmp(p); has_op {
		if !valid {
			fail(p, .Semantic, saved, err_msg)
			return true
		}
		skip_s(p)
		f.lhs, f.cmp_op, f.stage = lhs, op, 30
		push_frame(p, {kind = .Comparable})
		return true
	}
	p.i = saved
	return false
}

@(private)
step_basic_expr :: proc(p: ^Parser, f: ^Parse_Frame) {
	switch f.stage {
	case 0:
		if p.i >= len(p.src) {
			fail(p, .Syntax, p.i, "unexpected end of filter expression")
			return
		}
		if p.src[p.i] == '!' {
			p.i += 1
			skip_s(p)
			f.negated = true
			if p.i >= len(p.src) {
				fail(p, .Syntax, p.i, "unexpected end of filter expression after '!'")
				return
			}
		}
		c := p.src[p.i]
		if c == '(' {
			p.i += 1
			skip_s(p)
			f.stage = 10
			push_frame(p, {kind = .Or_Expr, allow_bare_value = false})
			return
		}
		if c == '$' || c == '@' {
			p.i += 1
			f.stage = 11 if f.negated else 20
			push_frame(p, {kind = .Query, query_kind = .Root if c == '$' else .Relative})
			return
		}
		if !f.negated && starts_literal(p) {
			lit_off := p.i
			lit_val, ok := parse_literal(p)
			if !ok {
				return
			}
			lit_node := alloc_expr(p, {kind = .Literal, type = .Value, literal = lit_val})
			if lit_node == nil || try_start_compare(p, f, lit_node, true, "") {
				return
			}
			if f.allow_bare_value {
				p.result_expr = lit_node
				pop_frame(p)
				return
			}
			fail(p, .Syntax, lit_off, "literal cannot be used as a test expression without comparison")
			return
		}
		if c >= 'a' && c <= 'z' && (!f.negated || !starts_bare_keyword_literal(p)) {
			f.stage = 12 if f.negated else 21
			push_frame(p, {kind = .Func_Call})
			return
		}
		fail(p, .Syntax, p.i, "expected '(', query, or function call after '!'" if f.negated else "unexpected token in filter expression")

	case 10:
		inner := p.result_expr
		skip_s(p)
		if p.i >= len(p.src) || p.src[p.i] != ')' {
			fail(p, .Syntax, p.i, "expected ')' to close parenthesized expression")
			return
		}
		p.i += 1
		node := alloc_expr(p, {kind = .Paren, type = .Logical, a = inner})
		if node == nil {
			return
		}
		if f.negated {
			node = alloc_expr(p, {kind = .Not, type = .Logical, a = node})
			if node == nil {
				return
			}
		}
		p.result_expr = node
		pop_frame(p)

	case 11, 12:
		inner := p.result_expr
		if f.stage == 11 {
			inner = alloc_expr(p, {kind = .Query, type = .Nodes, query = p.result_query})
			if inner == nil {
				return
			}
		} else if inner.type == .Value {
			fail(p, .Semantic, p.i, "ValueType function cannot be negated as a test expression")
			return
		}
		if node := alloc_expr(p, {kind = .Not, type = .Logical, a = inner}); node != nil {
			p.result_expr = node
			pop_frame(p)
		}

	case 20:
		q := p.result_query
		qnode := alloc_expr(p, {kind = .Query, type = .Nodes, query = q})
		if qnode == nil || try_start_compare(p, f, qnode, q.is_singular, "non-singular query is not allowed in comparison") {
			return
		}
		p.result_expr = qnode
		pop_frame(p)

	case 21:
		fn := p.result_expr
		if try_start_compare(p, f, fn, fn.type == .Value, "function in comparison must return ValueType") {
			return
		}
		if !f.allow_bare_value && fn.type == .Value {
			fail(p, .Semantic, p.i, "ValueType function cannot be used as a test expression")
			return
		}
		p.result_expr = fn
		pop_frame(p)

	case 30:
		if node := alloc_expr(p, {kind = .Compare, type = .Logical, op = f.cmp_op, a = f.lhs, b = p.result_expr}); node != nil {
			p.result_expr = node
			pop_frame(p)
		}
	}
}

@(private)
step_comparable :: proc(p: ^Parser, f: ^Parse_Frame) {
	switch f.stage {
	case 0:
		if p.i >= len(p.src) {
			fail(p, .Syntax, p.i, "expected comparable expression after comparison operator")
			return
		}
		c := p.src[p.i]
		if c == '$' || c == '@' {
			p.i += 1
			f.stage = 1
			push_frame(p, {kind = .Query, query_kind = .Root if c == '$' else .Relative})
			return
		}
		if starts_literal(p) {
			lit_val, ok := parse_literal(p)
			if !ok {
				return
			}
			if node := alloc_expr(p, {kind = .Literal, type = .Value, literal = lit_val}); node != nil {
				p.result_expr = node
				pop_frame(p)
			}
			return
		}
		if c >= 'a' && c <= 'z' {
			f.stage = 2
			push_frame(p, {kind = .Func_Call})
			return
		}
		fail(p, .Syntax, p.i, "expected literal, singular query, or ValueType function in comparison")
	case 1:
		q := p.result_query
		if !q.is_singular {
			fail(p, .Semantic, p.i, "non-singular query is not allowed in comparison")
			return
		}
		if node := alloc_expr(p, {kind = .Query, type = .Nodes, query = q}); node != nil {
			p.result_expr = node
			pop_frame(p)
		}
	case 2:
		if p.result_expr.type != .Value {
			fail(p, .Semantic, p.i, "function in comparison must return ValueType")
			return
		}
		pop_frame(p)
	}
}

// ---- Function calls and RFC 9535 §2.4 type checking

@(private = "file")
Func_Sig :: struct {
	name:       string,
	ret:        Expr_Type,
	arity:      int,
	param_type: [2]Expr_Type,
}

@(private = "file", rodata)
FUNC_SIGS := [Func_Kind]Func_Sig {
	.Length = {"length", .Value, 1, {.Value, .Value}},
	.Count  = {"count", .Value, 1, {.Nodes, .Nodes}},
	.Match  = {"match", .Logical, 2, {.Value, .Value}},
	.Search = {"search", .Logical, 2, {.Value, .Value}},
	.Value  = {"value", .Value, 1, {.Nodes, .Nodes}},
}

@(private)
step_func_call :: proc(p: ^Parser, f: ^Parse_Frame) {
	if f.stage == 0 {
		f.func_offset = p.i
		start := p.i
		for p.i += 1; p.i < len(p.src) && is_func_name_char(p.src[p.i]); p.i += 1 {}
		name := p.src[start:p.i]
		if p.i >= len(p.src) || p.src[p.i] != '(' {
			fail(p, .Syntax, p.i, "expected '(' immediately after function name")
			return
		}
		p.i += 1
		found := false
		for sig, kind in FUNC_SIGS {
			if sig.name == name {
				f.func_kind, found = kind, true
				break
			}
		}
		if !found {
			fail(p, .Semantic, start, "unknown JSONPath function extension")
			return
		}
		skip_s(p)
		if p.i < len(p.src) && p.src[p.i] == ')' {
			p.i += 1
			finish_func_call(p, f)
			return
		}
		f.stage = 1
		push_frame(p, {kind = .Or_Expr, allow_bare_value = true})
		return
	}
	if _, err := append(&p.args, p.result_expr); err != nil {
		fail(p, .Memory, p.i, "out of memory appending function argument")
		return
	}
	skip_s(p)
	if p.i >= len(p.src) {
		fail(p, .Syntax, p.i, "unclosed '(' in function call")
		return
	}
	if p.src[p.i] == ',' {
		p.i += 1
		skip_s(p)
		push_frame(p, {kind = .Or_Expr, allow_bare_value = true})
		return
	}
	if p.src[p.i] == ')' {
		p.i += 1
		finish_func_call(p, f)
		return
	}
	fail(p, .Syntax, p.i, "expected ',' or ')' after function argument")
}

@(private = "file")
finish_func_call :: proc(p: ^Parser, f: ^Parse_Frame) {
	sig := FUNC_SIGS[f.func_kind]
	args := p.args[f.mark:]
	if len(args) != sig.arity {
		fail(p, .Semantic, f.func_offset, "wrong number of arguments to JSONPath function")
		return
	}
	for arg, idx in args {
		if !arg_matches_param(arg, sig.param_type[idx]) {
			fail(p, .Semantic, f.func_offset, "argument type does not match RFC 9535 function parameter type")
			return
		}
	}
	args_out, cerr := slice.clone(args, p.arena)
	if cerr != nil {
		fail(p, .Memory, p.i, "out of memory cloning function arguments")
		return
	}
	node := alloc_expr(p, {kind = .Func, type = sig.ret, func = f.func_kind, args = args_out})
	if node == nil {
		return
	}
	if (f.func_kind == .Match || f.func_kind == .Search) && args_out[1].kind == .Literal {
		if query.type_of(args_out[1].literal) == .String {
			syntax: regex.Syntax = .I_Regexp_Anchored if f.func_kind == .Match else .I_Regexp
			compiled, rerr := regex.compile(query.text_of(args_out[1].literal), syntax, {}, p.arena, p.scratch, automaton = true, spans = false)
			if rerr.kind != .None {
				if rerr.kind == .Memory {
					fail(p, .Memory, f.func_offset, "out of memory compiling I-Regexp literal")
					return
				}
				node.pat_state = .Invalid
			} else {
				ptr, aerr := new_clone(compiled, p.arena)
				if aerr != nil {
					fail(p, .Memory, f.func_offset, "out of memory compiling I-Regexp literal")
					return
				}
				node.pat_state, node.compiled_re = .Valid, ptr
			}
		} else {
			node.pat_state = .Invalid
		}
	}
	p.result_expr = node
	pop_frame(p)
}

@(private = "file")
arg_matches_param :: proc "contextless" (arg: ^Expr, want: Expr_Type) -> bool {
	if want == .Nodes {
		return arg.kind == .Query
	}
	return arg.kind == .Literal || (arg.kind == .Query && arg.query.is_singular) || (arg.kind == .Func && arg.type == .Value)
}
