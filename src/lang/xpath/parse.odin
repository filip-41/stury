package xpath

import "base:runtime"
import "core:math"
import "core:strconv"
import "core:strings"
import "stury:lib/query"

// W3C XPath 1.0 recursive-descent parser and compiler (`compile`).

@(private = "file")
Parser :: struct {
	lex:            Lexer,
	cur:            Token,
	peek_tok:       Token,
	has_peek:       bool,
	uses_namespace: bool,
	depth:          int,
	max_depth:      int,
	exprs:          [dynamic]Expr,
	steps:          [dynamic]Step,
	preds:          [dynamic]Expr_Id,
	args:           [dynamic]Expr_Id,
	err:            query.Compile_Error,
	alloc:          runtime.Allocator,
}

@(private = "file")
seal_slice :: proc(d: ^[dynamic]$T, alloc: runtime.Allocator) -> (out: []T, err: runtime.Allocator_Error) {
	if len(d^) == 0 {
		return nil, nil
	}
	out = make([]T, len(d^), alloc) or_return
	copy(out, d^[:])
	return out, nil
}

@(require_results)
compile :: proc(src: string, opts := Compile_Options{}, allocator := context.allocator) -> (prog: ^Program, err: query.Compile_Error) {
	max_d := min(opts.max_depth, MAX_COMPILE_DEPTH) if opts.max_depth > 0 else DEFAULT_MAX_DEPTH
	src_clone, serr := strings.clone(src, allocator)
	if serr != nil {
		return nil, {kind = .Memory, message = "out of memory"}
	}

	p := Parser {
		lex       = {src = src_clone},
		max_depth = max_d,
		alloc     = allocator,
	}
	p.exprs.allocator = allocator
	p.steps.allocator = allocator
	p.preds.allocator = allocator
	p.args.allocator = allocator

	defer {
		delete(p.exprs)
		delete(p.steps)
		delete(p.preds)
		delete(p.args)
		if err.kind != .None {
			delete(src_clone, allocator)
		}
	}

	advance(&p)
	if p.err.kind != .None {
		return nil, p.err
	}
	if p.cur.kind == .Eof {
		err = {kind = .Syntax, offset = 0, message = "empty XPath expression"}
		return nil, err
	}

	root_id := parse_expr(&p)
	if p.err.kind != .None {
		return nil, p.err
	}
	if p.cur.kind != .Eof {
		err = {kind = .Syntax, offset = p.cur.start, message = "unexpected trailing token in XPath expression"}
		return nil, err
	}

	// Clone static namespace bindings.
	ns_copy: []Ns_Binding
	if len(opts.namespaces) > 0 {
		ns_slice, nerr := make([]Ns_Binding, len(opts.namespaces), allocator)
		if nerr != nil {
			err = {kind = .Memory, message = "out of memory"}
			return nil, err
		}
		for b, i in opts.namespaces {
			pc, pe := strings.clone(b.prefix, allocator)
			uc, ue := strings.clone(b.uri, allocator)
			if pe != nil || ue != nil {
				delete(pc, allocator)
				delete(uc, allocator)
				for j in 0 ..< i {
					delete(ns_slice[j].prefix, allocator)
					delete(ns_slice[j].uri, allocator)
				}
				delete(ns_slice, allocator)
				err = {kind = .Memory, message = "out of memory"}
				return nil, err
			}
			ns_slice[i] = {prefix = pc, uri = uc}
		}
		ns_copy = ns_slice
	}

	exprs_s, e1 := seal_slice(&p.exprs, allocator)
	steps_s, e2 := seal_slice(&p.steps, allocator)
	preds_s, e3 := seal_slice(&p.preds, allocator)
	args_s, e4 := seal_slice(&p.args, allocator)
	box, berr := new(Program, allocator)
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil || berr != nil {
		free(box, allocator)
		delete(args_s, allocator)
		delete(preds_s, allocator)
		delete(steps_s, allocator)
		delete(exprs_s, allocator)
		for b in ns_copy {
			delete(b.prefix, allocator)
			delete(b.uri, allocator)
		}
		delete(ns_copy, allocator)
		err = {kind = .Memory, message = "out of memory"}
		return nil, err
	}

	box^ = {
		src                 = src_clone,
		exprs               = exprs_s,
		steps               = steps_s,
		preds               = preds_s,
		args                = args_s,
		namespaces          = ns_copy,
		root                = root_id,
		uses_namespace_axis = p.uses_namespace,
		allocator           = allocator,
	}
	return box, {}
}

@(private = "file")
fail :: proc "contextless" (p: ^Parser, kind: query.Compile_Error_Kind, offset: int, msg: string) -> Expr_Id {
	if p.err.kind == .None {
		p.err = {kind = kind, offset = offset, message = msg}
	}
	return NO_EXPR
}

@(private = "file")
advance :: proc "contextless" (p: ^Parser) {
	if p.has_peek {
		p.cur = p.peek_tok
		p.has_peek = false
	} else {
		p.cur = lex_next(&p.lex)
	}
	if p.cur.kind == .Error && p.err.kind == .None {
		p.err = {kind = .Syntax, offset = p.cur.start, message = p.cur.err}
	}
}

@(private = "file")
peek :: proc "contextless" (p: ^Parser) -> Token {
	if !p.has_peek {
		p.peek_tok = lex_next(&p.lex)
		p.has_peek = true
	}
	return p.peek_tok
}

@(private = "file")
add_expr :: proc(p: ^Parser, e: Expr) -> Expr_Id {
	if len(p.exprs) >= int(max(i32)) {
		return fail(p, .Memory, p.cur.start, "XPath expression too large")
	}
	id := Expr_Id(len(p.exprs))
	if _, err := append(&p.exprs, e); err != nil {
		return fail(p, .Memory, p.cur.start, "out of memory")
	}
	return id
}

@(private = "file")
enter_depth :: proc "contextless" (p: ^Parser) -> bool {
	if p.depth >= p.max_depth {
		_ = fail(p, .Depth, p.cur.start, "XPath expression nested too deeply")
		return false
	}
	p.depth += 1
	return true
}

@(private = "file")
parse_expr :: proc(p: ^Parser) -> Expr_Id {
	return parse_or(p)
}

@(private = "file")
parse_or :: proc(p: ^Parser) -> Expr_Id {
	if !enter_depth(p) { return NO_EXPR }
	defer p.depth -= 1

	lhs := parse_and(p)
	for p.err.kind == .None && p.cur.kind == .Op_Or {
		advance(p)
		rhs := parse_and(p)
		if p.err.kind != .None { return NO_EXPR }
		lhs = add_expr(p, {kind = .Or, bin = {left = lhs, right = rhs}})
	}
	return lhs
}

@(private = "file")
parse_and :: proc(p: ^Parser) -> Expr_Id {
	lhs := parse_equality(p)
	for p.err.kind == .None && p.cur.kind == .Op_And {
		advance(p)
		rhs := parse_equality(p)
		if p.err.kind != .None { return NO_EXPR }
		lhs = add_expr(p, {kind = .And, bin = {left = lhs, right = rhs}})
	}
	return lhs
}

@(private = "file")
parse_equality :: proc(p: ^Parser) -> Expr_Id {
	lhs := parse_relational(p)
	for p.err.kind == .None && (p.cur.kind == .Eq || p.cur.kind == .Neq) {
		ek := Expr_Kind.Eq if p.cur.kind == .Eq else Expr_Kind.Neq
		advance(p)
		rhs := parse_relational(p)
		if p.err.kind != .None { return NO_EXPR }
		lhs = add_expr(p, {kind = ek, bin = {left = lhs, right = rhs}})
	}
	return lhs
}

@(private = "file")
parse_relational :: proc(p: ^Parser) -> Expr_Id {
	lhs := parse_additive(p)
	for p.err.kind == .None {
		ek: Expr_Kind
		#partial switch p.cur.kind {
		case .Lt: ek = .Lt
		case .Le: ek = .Le
		case .Gt: ek = .Gt
		case .Ge: ek = .Ge
		case:     return lhs
		}
		advance(p)
		rhs := parse_additive(p)
		if p.err.kind != .None { return NO_EXPR }
		lhs = add_expr(p, {kind = ek, bin = {left = lhs, right = rhs}})
	}
	return lhs
}

@(private = "file")
parse_additive :: proc(p: ^Parser) -> Expr_Id {
	lhs := parse_multiplicative(p)
	for p.err.kind == .None && (p.cur.kind == .Plus || p.cur.kind == .Minus) {
		ek := Expr_Kind.Add if p.cur.kind == .Plus else Expr_Kind.Sub
		advance(p)
		rhs := parse_multiplicative(p)
		if p.err.kind != .None { return NO_EXPR }
		lhs = add_expr(p, {kind = ek, bin = {left = lhs, right = rhs}})
	}
	return lhs
}

@(private = "file")
parse_multiplicative :: proc(p: ^Parser) -> Expr_Id {
	lhs := parse_unary(p)
	for p.err.kind == .None {
		ek: Expr_Kind
		#partial switch p.cur.kind {
		case .Star_Mul: ek = .Mul
		case .Op_Div:   ek = .Div
		case .Op_Mod:   ek = .Mod
		case:           return lhs
		}
		advance(p)
		rhs := parse_unary(p)
		if p.err.kind != .None { return NO_EXPR }
		lhs = add_expr(p, {kind = ek, bin = {left = lhs, right = rhs}})
	}
	return lhs
}

@(private = "file")
parse_unary :: proc(p: ^Parser) -> Expr_Id {
	if p.cur.kind == .Minus {
		if !enter_depth(p) { return NO_EXPR }
		defer p.depth -= 1
		advance(p)
		op := parse_unary(p)
		if p.err.kind != .None { return NO_EXPR }
		return add_expr(p, {kind = .Neg, bin = {left = op}})
	}
	return parse_union(p)
}

@(private = "file")
parse_union :: proc(p: ^Parser) -> Expr_Id {
	lhs := parse_path_expr(p)
	for p.err.kind == .None && p.cur.kind == .Pipe {
		advance(p)
		rhs := parse_path_expr(p)
		if p.err.kind != .None { return NO_EXPR }
		lhs = add_expr(p, {kind = .Union, bin = {left = lhs, right = rhs}})
	}
	return lhs
}

@(private = "file")
is_node_type_name :: proc "contextless" (name: string) -> bool {
	return name == "node" || name == "text" || name == "comment" || name == "processing-instruction"
}

@(private = "file")
starts_filter_expr :: proc "contextless" (p: ^Parser) -> bool {
	#partial switch p.cur.kind {
	case .Var, .LParen, .String, .Number:
		return true
	case .Name:
		if len(p.cur.prefix) == 0 && !is_node_type_name(p.cur.local) {
			return peek(p).kind == .LParen
		}
		if len(p.cur.prefix) > 0 && p.cur.local != "*" {
			return peek(p).kind == .LParen
		}
	}
	return false
}

@(private = "file")
parse_path_expr :: proc(p: ^Parser) -> Expr_Id {
	if starts_filter_expr(p) {
		primary := parse_primary(p)
		if p.err.kind != .None { return NO_EXPR }

		// Parse optional predicates `[...]`.
		pred_lo, pred_n := parse_predicates(p)
		if p.err.kind != .None { return NO_EXPR }

		// Parse optional trailing `/rel` or `//rel`.
		step_lo := u32(0)
		step_n := u32(0)
		if p.cur.kind == .Slash || p.cur.kind == .Dbl_Slash {
			local_steps: [dynamic]Step
			local_steps.allocator = p.alloc
			defer delete(local_steps)

			if p.cur.kind == .Dbl_Slash {
				if _, err := append(&local_steps, Step{axis = .Descendant_Or_Self, test_kind = .Node}); err != nil {
					return fail(p, .Memory, p.cur.start, "out of memory")
				}
			}
			advance(p)
			if !parse_relative_steps(p, &local_steps) {
				return NO_EXPR
			}
			if u64(len(p.steps)) + u64(len(local_steps)) > u64(max(u32)) {
				return fail(p, .Memory, p.cur.start, "XPath expression too large")
			}
			step_lo = u32(len(p.steps))
			step_n = u32(len(local_steps))
			if _, err := append(&p.steps, ..local_steps[:]); err != nil {
				return fail(p, .Memory, p.cur.start, "out of memory")
			}
		}

		if pred_n == 0 && step_n == 0 {
			return primary
		}
		return add_expr(p, {
			kind   = .Filter,
			filter = {
				left    = primary,
				pred_lo = pred_lo,
				pred_n  = pred_n,
				step_lo = step_lo,
				step_n  = step_n,
			},
		})
	}

	return parse_location_path(p)
}

@(private = "file")
parse_primary :: proc(p: ^Parser) -> Expr_Id {
	#partial switch p.cur.kind {
	case .Var:
		tok := p.cur
		advance(p)
		return add_expr(p, {kind = .Var_Ref, lit = {prefix = tok.prefix, str = tok.local}})
	case .LParen:
		advance(p)
		inner := parse_expr(p)
		if p.err.kind != .None { return NO_EXPR }
		if p.cur.kind != .RParen {
			return fail(p, .Syntax, p.cur.start, "expected ')'")
		}
		advance(p)
		return inner
	case .String:
		tok := p.cur
		advance(p)
		return add_expr(p, {kind = .Literal_String, lit = {str = tok.text}})
	case .Number:
		tok := p.cur
		advance(p)
		txt := tok.text[:len(tok.text) - 1] if len(tok.text) > 1 && tok.text[len(tok.text) - 1] == '.' else tok.text
		v, ok := strconv.parse_f64(txt)
		if !ok && !math.is_inf(v, 0) {
			return fail(p, .Syntax, tok.start, "invalid number literal")
		}
		return add_expr(p, {kind = .Literal_Number, num = v})
	case .Name:
		return parse_func_call(p)
	}
	return fail(p, .Syntax, p.cur.start, "expected expression")
}

@(private = "file")
lookup_func :: proc "contextless" (name: string) -> (id: Func_Id, min_args, max_args: int, ok: bool) {
	switch name {
	case "last":             return .Last, 0, 0, true
	case "position":         return .Position, 0, 0, true
	case "count":            return .Count, 1, 1, true
	case "id":               return .Id, 1, 1, true
	case "local-name":       return .Local_Name, 0, 1, true
	case "namespace-uri":    return .Namespace_Uri, 0, 1, true
	case "name":             return .Name, 0, 1, true
	case "string":           return .String, 0, 1, true
	case "concat":           return .Concat, 2, max(int), true
	case "starts-with":      return .Starts_With, 2, 2, true
	case "contains":         return .Contains, 2, 2, true
	case "substring-before": return .Substring_Before, 2, 2, true
	case "substring-after":  return .Substring_After, 2, 2, true
	case "substring":        return .Substring, 2, 3, true
	case "string-length":    return .String_Length, 0, 1, true
	case "normalize-space":  return .Normalize_Space, 0, 1, true
	case "translate":        return .Translate, 3, 3, true
	case "boolean":          return .Boolean, 1, 1, true
	case "not":              return .Not, 1, 1, true
	case "true":             return .True, 0, 0, true
	case "false":            return .False, 0, 0, true
	case "lang":             return .Lang, 1, 1, true
	case "number":           return .Number, 0, 1, true
	case "sum":              return .Sum, 1, 1, true
	case "floor":            return .Floor, 1, 1, true
	case "ceiling":          return .Ceiling, 1, 1, true
	case "round":            return .Round, 1, 1, true
	}
	return {}, 0, 0, false
}

@(private = "file")
parse_func_call :: proc(p: ^Parser) -> Expr_Id {
	tok := p.cur
	if len(tok.prefix) > 0 {
		return fail(p, .Semantic, tok.start, "unknown namespaced XPath function")
	}
	fid, min_a, max_a, ok := lookup_func(tok.local)
	if !ok {
		return fail(p, .Semantic, tok.start, "unknown XPath function")
	}
	advance(p) // name
	if p.cur.kind != .LParen {
		return fail(p, .Syntax, p.cur.start, "expected '(' after function name")
	}
	advance(p) // `(`

	local_args: [dynamic]Expr_Id
	local_args.allocator = p.alloc
	defer delete(local_args)

	if p.cur.kind != .RParen {
		for {
			arg := parse_expr(p)
			if p.err.kind != .None { return NO_EXPR }
			if _, err := append(&local_args, arg); err != nil {
				return fail(p, .Memory, p.cur.start, "out of memory")
			}
			if p.cur.kind != .Comma {
				break
			}
			advance(p)
		}
	}
	if p.cur.kind != .RParen {
		return fail(p, .Syntax, p.cur.start, "expected ')' after function arguments")
	}
	advance(p)

	if len(local_args) < min_a || len(local_args) > max_a {
		return fail(p, .Semantic, tok.start, "wrong number of arguments to XPath function")
	}
	if u64(len(p.args)) + u64(len(local_args)) > u64(max(u32)) {
		return fail(p, .Memory, tok.start, "XPath expression too large")
	}
	arg_lo := u32(len(p.args))
	arg_n := u32(len(local_args))
	if arg_n > 0 {
		if _, err := append(&p.args, ..local_args[:]); err != nil {
			return fail(p, .Memory, tok.start, "out of memory")
		}
	}
	return add_expr(p, {kind = .Func_Call, call = {func = fid, arg_lo = arg_lo, arg_n = arg_n}})
}

@(private = "file")
starts_step :: proc "contextless" (tok: Token) -> bool {
	#partial switch tok.kind {
	case .Dot, .Dot_Dot, .At, .Star_Wild, .Name:
		return true
	}
	return false
}

@(private = "file")
parse_location_path :: proc(p: ^Parser) -> Expr_Id {
	local_steps: [dynamic]Step
	local_steps.allocator = p.alloc
	defer delete(local_steps)

	absolute := false
	if p.cur.kind == .Slash {
		absolute = true
		advance(p)
		if starts_step(p.cur) {
			if !parse_relative_steps(p, &local_steps) {
				return NO_EXPR
			}
		}
	} else if p.cur.kind == .Dbl_Slash {
		absolute = true
		advance(p)
		if _, err := append(&local_steps, Step{axis = .Descendant_Or_Self, test_kind = .Node}); err != nil {
			return fail(p, .Memory, p.cur.start, "out of memory")
		}
		if !parse_relative_steps(p, &local_steps) {
			return NO_EXPR
		}
	} else {
		if !parse_relative_steps(p, &local_steps) {
			return NO_EXPR
		}
	}

	if u64(len(p.steps)) + u64(len(local_steps)) > u64(max(u32)) {
		return fail(p, .Memory, p.cur.start, "XPath expression too large")
	}
	step_lo := u32(len(p.steps))
	step_n := u32(len(local_steps))
	if step_n > 0 {
		if _, err := append(&p.steps, ..local_steps[:]); err != nil {
			return fail(p, .Memory, p.cur.start, "out of memory")
		}
	}
	return add_expr(p, {kind = .Path, path = {absolute = absolute, step_lo = step_lo, step_n = step_n}})
}

@(private = "file")
parse_relative_steps :: proc(p: ^Parser, out: ^[dynamic]Step) -> bool {
	step, ok := parse_step(p)
	if !ok { return false }
	if _, err := append(out, step); err != nil {
		_ = fail(p, .Memory, p.cur.start, "out of memory")
		return false
	}
	for p.err.kind == .None && (p.cur.kind == .Slash || p.cur.kind == .Dbl_Slash) {
		if p.cur.kind == .Dbl_Slash {
			if _, err := append(out, Step{axis = .Descendant_Or_Self, test_kind = .Node}); err != nil {
				_ = fail(p, .Memory, p.cur.start, "out of memory")
				return false
			}
		}
		advance(p)
		s2, ok2 := parse_step(p)
		if !ok2 { return false }
		if _, err := append(out, s2); err != nil {
			_ = fail(p, .Memory, p.cur.start, "out of memory")
			return false
		}
	}
	return p.err.kind == .None
}

@(private = "file")
lookup_axis :: proc "contextless" (name: string) -> (axis: Axis, ok: bool) {
	switch name {
	case "child":              return .Child, true
	case "descendant":         return .Descendant, true
	case "descendant-or-self": return .Descendant_Or_Self, true
	case "parent":             return .Parent, true
	case "ancestor":           return .Ancestor, true
	case "ancestor-or-self":   return .Ancestor_Or_Self, true
	case "following-sibling":  return .Following_Sibling, true
	case "preceding-sibling":  return .Preceding_Sibling, true
	case "following":          return .Following, true
	case "preceding":          return .Preceding, true
	case "attribute":          return .Attribute, true
	case "namespace":          return .Namespace, true
	case "self":               return .Self, true
	}
	return {}, false
}

@(private = "file")
parse_step :: proc(p: ^Parser) -> (step: Step, ok: bool) {
	// Abbreviated steps `.` and `..` (no predicates in strict XPath 1.0 grammar).
	if p.cur.kind == .Dot {
		advance(p)
		return {axis = .Self, test_kind = .Node}, true
	}
	if p.cur.kind == .Dot_Dot {
		advance(p)
		return {axis = .Parent, test_kind = .Node}, true
	}

	axis := Axis.Child
	if p.cur.kind == .At {
		axis = .Attribute
		advance(p)
	} else if p.cur.kind == .Name && len(p.cur.prefix) == 0 && peek(p).kind == .Dbl_Colon {
		a, aok := lookup_axis(p.cur.local)
		if !aok {
			_ = fail(p, .Syntax, p.cur.start, "unknown XPath axis")
			return {}, false
		}
		axis = a
		if axis == .Namespace {
			p.uses_namespace = true
		}
		advance(p) // axis name
		advance(p) // `::`
	}

	// NodeTest
	test_kind: Node_Test_Kind
	prefix: string
	name: string

	if p.cur.kind == .Star_Wild {
		test_kind = .Any
		advance(p)
	} else if p.cur.kind == .Name {
		tok := p.cur
		if len(tok.prefix) == 0 && is_node_type_name(tok.local) && peek(p).kind == .LParen {
			advance(p) // node type name
			advance(p) // `(`
			switch tok.local {
			case "node":
				test_kind = .Node
			case "text":
				test_kind = .Text
			case "comment":
				test_kind = .Comment
			case "processing-instruction":
				if p.cur.kind == .String {
					test_kind = .Pi_Target
					name = p.cur.text
					advance(p)
				} else {
					test_kind = .Pi
				}
			}
			if p.cur.kind != .RParen {
				_ = fail(p, .Syntax, p.cur.start, "expected ')' in node type test")
				return {}, false
			}
			advance(p)
		} else if len(tok.prefix) > 0 && tok.local == "*" {
			test_kind = .Prefix_Wild
			prefix = tok.prefix
			advance(p)
		} else {
			test_kind = .Name
			prefix = tok.prefix
			name = tok.local
			advance(p)
		}
	} else {
		_ = fail(p, .Syntax, p.cur.start, "expected node test in XPath step")
		return {}, false
	}

	pred_lo, pred_n := parse_predicates(p)
	if p.err.kind != .None {
		return {}, false
	}

	return {
		prefix    = prefix,
		name      = name,
		pred_lo   = pred_lo,
		pred_n    = pred_n,
		axis      = axis,
		test_kind = test_kind,
	}, true
}

@(private = "file")
parse_predicates :: proc(p: ^Parser) -> (lo, n: u32) {
	if p.cur.kind != .LBracket {
		return 0, 0
	}
	local_preds: [dynamic]Expr_Id
	local_preds.allocator = p.alloc
	defer delete(local_preds)

	for p.err.kind == .None && p.cur.kind == .LBracket {
		advance(p) // `[`
		pe := parse_expr(p)
		if p.err.kind != .None { return 0, 0 }
		if p.cur.kind != .RBracket {
			_ = fail(p, .Syntax, p.cur.start, "expected ']' after predicate")
			return 0, 0
		}
		advance(p) // `]`
		if _, err := append(&local_preds, pe); err != nil {
			_ = fail(p, .Memory, p.cur.start, "out of memory")
			return 0, 0
		}
	}
	if u64(len(p.preds)) + u64(len(local_preds)) > u64(max(u32)) {
		_ = fail(p, .Memory, p.cur.start, "XPath expression too large")
		return 0, 0
	}
	lo = u32(len(p.preds))
	n = u32(len(local_preds))
	if _, err := append(&p.preds, ..local_preds[:]); err != nil {
		_ = fail(p, .Memory, p.cur.start, "out of memory")
		return 0, 0
	}
	return lo, n
}
