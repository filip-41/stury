package jq

import "base:runtime"
import "core:math"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/query"

// Plan hints: per-element splits, projection templates, and conditional predicates.

@(private)
extract_hints :: proc(a: ^Analyzer, body: ^Node, plan: ^Plan, materialize: bool, allocator: runtime.Allocator) {
	root := body
	for root != nil && root.kind == .Def {
		root = root.a
	}
	if root != nil {
		extract_split(a, root, plan, materialize, allocator)
		extract_projection(a, root, plan, allocator)
		extract_conditional(a, root, plan, allocator)
		extract_array_fold_hint(a, root, plan, allocator)
		extract_column_preds(root, plan, allocator)
	}
}

@(private = "file")
is_length_call :: proc "contextless" (n: ^Node) -> bool {
	return n != nil && n.kind == .Call && n.ref.kind == .None && n.builtin != nil && n.builtin.name == "length" && n.builtin.arity == 0
}

@(private = "file")
is_select_call :: proc "contextless" (n: ^Node) -> (pred: ^Node, ok: bool) {
	if n != nil && n.kind == .Call && n.ref.kind == .None && n.builtin != nil && n.builtin.op == .Select && len(n.args) == 1 && n.args[0] != nil {
		return n.args[0], true
	}
	return nil, false
}

@(private = "file")
is_prelude_call :: proc "contextless" (n: ^Node, name: string, arity: int) -> bool {
	return n != nil && n.kind == .Call && n.ref.kind == .Def && n.callee != nil && n.callee.prelude && n.callee.name == name && len(n.args) == arity
}

@(private = "file")
extract_literal_int :: proc "contextless" (n: ^Node) -> (i64, bool) {
	if n == nil {
		return 0, false
	}
	if n.kind == .Literal && n.value.kind == .Int {
		return n.value.i, true
	}
	if n.kind == .Neg && n.a != nil && n.a.kind == .Literal && n.a.value.kind == .Int && n.a.value.i != min(i64) {
		return -n.a.value.i, true
	}
	return 0, false
}

@(private = "file")
extract_array_map_select :: proc(lhs: ^Node, steps: ^[dynamic]tape.Step, allow_prefix: bool) -> (kind: query.Fold_Kind, pred: ^Node, ok: bool) {
	if lhs == nil {
		return .None, nil, false
	}
	if is_prelude_call(lhs, "map", 1) {
		arg := lhs.args[0]
		if arg != nil && arg.kind == .Identity {
			return .Count, nil, true
		}
		if p, sok := is_select_call(arg); sok && .Single in p.flags {
			return .Count_If, p, true
		}
		return .None, nil, false
	}
	if lhs.kind != .Array || lhs.a == nil {
		return .None, nil, false
	}
	match_iter_target :: proc(target: ^Node, steps: ^[dynamic]tape.Step, allow_prefix: bool) -> bool {
		if allow_prefix {
			return collect_static_steps(target, steps, .Nonneg_Idx)
		}
		return target != nil && target.kind == .Identity
	}
	if lhs.a.kind == .Iterate && (.Opt not_in lhs.a.flags) {
		if match_iter_target(lhs.a.a, steps, allow_prefix) {
			return .Count, nil, true
		}
		return .None, nil, false
	}
	if lhs.a.kind == .Pipe && lhs.a.a != nil && lhs.a.a.kind == .Iterate && (.Opt not_in lhs.a.a.flags) {
		at := len(steps) if steps != nil else 0
		if !match_iter_target(lhs.a.a.a, steps, allow_prefix) {
			return .None, nil, false
		}
		e := lhs.a.b
		if e != nil && e.kind == .Identity {
			return .Count, nil, true
		}
		if p, sok := is_select_call(e); sok && .Single in p.flags {
			return .Count_If, p, true
		}
		if steps != nil {
			resize(steps, at)
		}
	}
	return .None, nil, false
}

@(private = "file")
alloc_fold_pred :: proc(a: ^Analyzer, pred: ^Node, allocator: runtime.Allocator) -> (^query.Conditional_Whole, bool) {
	cw := build_conditional_whole(a, pred, allocator)
	cw_ptr, perr := new_clone(cw, allocator)
	if perr != nil {
		query.destroy_conditional_whole(&cw, allocator)
		return nil, false
	}
	return cw_ptr, true
}

@(private)
extract_slurp_fold_hint :: proc(a: ^Analyzer, body: ^Node, plan: ^Plan, allocator: runtime.Allocator) {
	root := body
	for root != nil && root.kind == .Def {
		root = root.a
	}
	if root == nil {
		return
	}
	if is_length_call(root) {
		plan.hints.fold = {kind = .Count, source = .Records}
		return
	}
	if is_prelude_call(root, "first", 0) {
		plan.hints.fold = {kind = .First, source = .Records}
		return
	}
	if is_prelude_call(root, "last", 0) {
		plan.hints.fold = {kind = .Last, source = .Records}
		return
	}
	if root.kind == .Index && (.Opt not_in root.flags) && root.a != nil && root.a.kind == .Identity {
		if idx, iok := extract_literal_int(root.b); iok {
			if idx == 0 {
				plan.hints.fold = {kind = .First, source = .Records}
				return
			}
			if idx == -1 {
				plan.hints.fold = {kind = .Last, source = .Records}
				return
			}
			if idx > 0 {
				plan.hints.fold = {kind = .Index, source = .Records, index = idx}
				return
			}
		}
		return
	}
	if root.kind == .Pipe && is_length_call(root.b) && root.a != nil {
		kind, pred, ok := extract_array_map_select(root.a, nil, allow_prefix = false)
		if !ok {
			return
		}
		if kind == .Count {
			plan.hints.fold = {kind = .Count, source = .Records}
			return
		}
		if kind == .Count_If {
			cw_ptr, cw_ok := alloc_fold_pred(a, pred, allocator)
			if !cw_ok {
				return
			}
			plan.hints.fold = {
				kind   = .Count_If,
				source = .Records,
				pred   = cw_ptr,
			}
			plan.pred_body = pred
		}
	}
}

@(private = "file")
extract_array_fold_hint :: proc(a: ^Analyzer, root: ^Node, plan: ^Plan, allocator: runtime.Allocator) {
	steps := make([dynamic]tape.Step, 0, 4, a.scratch)
	c := root
	for c != nil && c.kind == .Pipe && collect_static_steps(c.a, &steps, .Nonneg_Idx) {
		c = c.b
	}
	if is_length_call(c) {
		pfx: []tape.Step
		if len(steps) > 0 {
			cloned, cerr := slice.clone(steps[:], allocator)
			if cerr != nil {
				return
			}
			pfx = cloned
		}
		plan.hints.fold = {kind = .Count, source = .Array_Prefix, prefix = pfx}
		return
	}
	if c != nil && c.kind == .Pipe && is_length_call(c.b) && c.a != nil {
		kind, pred, ok := extract_array_map_select(c.a, &steps, allow_prefix = true)
		if !ok {
			return
		}
		pfx: []tape.Step
		if len(steps) > 0 {
			cloned, cerr := slice.clone(steps[:], allocator)
			if cerr != nil {
				return
			}
			pfx = cloned
		}
		if kind == .Count {
			plan.hints.fold = {kind = .Count, source = .Array_Prefix, prefix = pfx}
			return
		}
		if kind == .Count_If {
			cw_ptr, cw_ok := alloc_fold_pred(a, pred, allocator)
			if !cw_ok {
				delete(pfx, allocator)
				return
			}
			plan.hints.fold = {
				kind   = .Count_If,
				source = .Array_Prefix,
				prefix = pfx,
				pred   = cw_ptr,
			}
			plan.pred_body = pred
		}
	}
}

@(private = "file")
extract_split :: proc(a: ^Analyzer, body: ^Node, plan: ^Plan, materialize: bool, allocator: runtime.Allocator) {
	steps := make([dynamic]tape.Step, 0, 4, a.scratch)
	owned := &plan.owned_nodes if materialize else nil
	if is_length_call(body) {
		plan.hints.split = {kind = .Length}
		return
	}
	if body.kind == .Pipe && is_length_call(body.b) {
		if collect_static_steps(body.a, &steps, .Names) && len(steps) > 0 {
			prefix, perr := slice.clone(steps[:], allocator)
			if perr != nil {
				return
			}
			plan.hints.split = {kind = .Length, prefix = prefix}
			return
		}
		clear(&steps)
		if body.a.kind == .Array && body.a.a != nil {
			if each, borrowed, ok := split_iterate_prefix(a, body.a.a, &steps, owned, allocator); ok {
				prefix, perr := slice.clone(steps[:], allocator)
				if perr != nil {
					return
				}
				each_d := finalize_need(a, demand_node(a, each, {}, nil), allocator) if each != nil else query.Source_Demand{}
				plan.hints.split = {kind = .Length, prefix = prefix, each_demand = each_d, has_each = each != nil}
				plan.each_body = each if borrowed else nil
				return
			}
		}
	}
	clear(&steps)
	if body.kind == .Reduce && body.a.kind == .Iterate && (.Opt not_in body.a.flags) && collect_static_steps(body.a.a, &steps, .Names) {
		prefix, perr := slice.clone(steps[:], allocator)
		if perr != nil {
			return
		}
		frame := Var_Frame{slots = make([]Need, int(body.slots), a.scratch)}
		_ = demand_node(a, body.c, whole_need(.Whole_Op), &frame)
		_, pat_need := lift_patterns(a, body.patterns, frame.slots, &frame if len(body.patterns) > 1 else nil)
		plan.hints.split = {kind = .Reduce, prefix = prefix, each_demand = finalize_need(a, pat_need, allocator), has_each = true}
		plan.each_body = body.c
		return
	}
	clear(&steps)
	if each, tail, borrowed, ok := split_collect(a, body, &steps, owned, allocator); ok {
		prefix, perr := slice.clone(steps[:], allocator)
		if perr != nil {
			return
		}
		tail_elem := unwrap_container_need(a, demand_node(a, tail, whole_need(.Identity), nil), false, "") if tail != nil else whole_need(.Identity)
		each_need := demand_node(a, each, tail_elem, nil) if each != nil else tail_elem
		plan.hints.split = {kind = .Collect, prefix = prefix, each_demand = finalize_need(a, each_need, allocator), has_each = each != nil, has_tail = tail != nil}
		plan.each_body, plan.tail_body = each if borrowed else nil, tail
		return
	}
	clear(&steps)
	if each, borrowed, ok := split_iterate_prefix(a, body, &steps, owned, allocator); ok {
		prefix, perr := slice.clone(steps[:], allocator)
		if perr != nil {
			return
		}
		each_d := finalize_need(a, demand_node(a, each, whole_need(.Identity), nil), allocator) if each != nil else query.whole_demand(false, .Identity)
		plan.hints.split = {kind = .Stream, prefix = prefix, each_demand = each_d, has_each = each != nil}
		plan.each_body = each if borrowed else nil
	}
}

@(private = "file")
Static_Step_Mode :: enum u8 { Names, Nonneg_Idx, Any_Idx }

@(private = "file")
collect_static_steps :: proc(n: ^Node, steps: ^[dynamic]tape.Step, mode: Static_Step_Mode) -> bool {
	at := len(steps)
	for cur := n; cur != nil && (.Opt not_in cur.flags); {
		#partial switch cur.kind {
		case .Identity:
			slice.reverse(steps[at:])
			return true
		case .Field:
			append(steps, tape.Name(cur.name))
			cur = cur.a
		case .Index:
			if mode == .Nonneg_Idx {
				if idx, ok := literal_nonneg_int(cur.b); ok {
					append(steps, tape.Index(idx))
					cur = cur.a
					continue
				}
			} else if mode == .Any_Idx && cur.b.kind == .Literal {
				if idx, ok := query.as_i64(cur.b.value); ok && idx >= -(1 << 30) && idx <= (1 << 30) {
					append(steps, tape.Index(int(idx)))
					cur = cur.a
					continue
				}
			}
			resize(steps, at)
			return false
		case:
			resize(steps, at)
			return false
		}
	}
	resize(steps, at)
	return false
}

@(private = "file")
is_const_literal_expr :: proc "contextless" (n: ^Node) -> bool {
	return n != nil && (n.kind == .Literal || (n.kind == .Neg && n.a != nil && n.a.kind == .Literal))
}

@(private = "file")
mk_plan_node :: proc(a: ^Analyzer, owned: ^[dynamic]^Node, val: Node, allocator: runtime.Allocator) -> ^Node {
	x: ^Node
	err: runtime.Allocator_Error
	if owned == nil {
		x, err = new_clone(val, a.scratch)
		if err != nil || x == nil {
			return nil
		}
	} else {
		if owned.allocator.procedure == nil {
			owned.allocator = allocator
		}
		x, err = new_clone(val, allocator)
		if err != nil || x == nil {
			return nil
		}
		if _, aerr := append(owned, x); aerr != nil {
			free(x, allocator)
			return nil
		}
	}
	a0, b0, c0 := x.a, x.b, x.c
	single := is_single(a0) && is_single(b0) && is_single(c0)
	nat := false
	h := max(int(a0.height) if a0 != nil else 0, int(b0.height) if b0 != nil else 0, int(c0.height) if c0 != nil else 0)
	x.height = u8(min(h + 1, 255))
	#partial switch x.kind {
	case .Identity, .Literal, .Var: single, nat = true, true
	case .Field, .Index, .Slice, .Pipe:
		nat = single && (a0 == nil || .Native in a0.flags) && (b0 == nil || .Native in b0.flags) && (c0 == nil || .Native in c0.flags) && int(x.height) <= NATIVE_HEIGHT
	case .Iterate: single, nat = false, false
	}
	x.flags = (x.flags + {.Single}) if single else (x.flags - {.Single})
	x.flags = (x.flags + {.Native}) if nat else (x.flags - {.Native})
	return x
}

@(private)
split_iterate_prefix :: proc(a: ^Analyzer, n: ^Node, steps: ^[dynamic]tape.Step, owned: ^[dynamic]^Node, allocator: runtime.Allocator) -> (each: ^Node, borrowed, ok: bool) {
	at := len(steps)
	stages := make([dynamic]^Node, 0, 4, a.scratch)
	cur := n
	for cur != nil && cur.kind == .Pipe {
		append(&stages, cur.b)
		cur = cur.a
	}
	append(&stages, cur)
	i := len(stages) - 1
	for i > 0 && collect_static_steps(stages[i], steps, .Nonneg_Idx) {
		i -= 1
	}
	head := stages[i]
	wraps := make([dynamic]^Node, 0, 4, a.scratch)
	for head != nil {
		if head.kind == .Iterate && (.Opt not_in head.flags) && collect_static_steps(head.a, steps, .Nonneg_Idx) {
			break
		}
		valid := false
		#partial switch head.kind {
		case .Field, .Iterate: valid = true
		case .Index:           valid = is_const_literal_expr(head.b)
		case .Slice:           valid = (head.b == nil || is_const_literal_expr(head.b)) && (head.c == nil || is_const_literal_expr(head.c))
		}
		if !valid {
			resize(steps, at)
			return nil, false, false
		}
		append(&wraps, head)
		head = head.a
	}
	if head == nil || head.kind != .Iterate || (.Opt in head.flags) {
		resize(steps, at)
		return nil, false, false
	}
	each_head: ^Node
	if len(wraps) > 0 {
		each_head = mk_plan_node(a, owned, Node{kind = .Identity}, allocator)
		if each_head == nil {
			resize(steps, at)
			return nil, false, false
		}
		#reverse for w in wraps {
			clone := w^
			clone.a = each_head
			each_head = mk_plan_node(a, owned, clone, allocator)
			if each_head == nil {
				resize(steps, at)
				return nil, false, false
			}
		}
	}
	if i == 0 {
		return each_head, each_head == nil || owned != nil, true
	}
	if each_head == nil && i == 1 {
		return stages[0], true, true
	}
	tail := each_head if each_head != nil else stages[i - 1]
	for j := (i - 1) if each_head != nil else (i - 2); j >= 0; j -= 1 {
		tail = mk_plan_node(a, owned, Node{kind = .Pipe, a = tail, b = stages[j]}, allocator)
		if tail == nil {
			resize(steps, at)
			return nil, false, false
		}
	}
	return tail, owned != nil, true
}

@(private = "file")
split_collect :: proc(a: ^Analyzer, n: ^Node, steps: ^[dynamic]tape.Step, owned: ^[dynamic]^Node, allocator: runtime.Allocator) -> (each, tail: ^Node, borrowed, ok: bool) {
	at := len(steps)
	c := n
	for c != nil && c.kind == .Pipe && collect_static_steps(c.a, steps, .Nonneg_Idx) {
		c = c.b
	}
	if c != nil && c.kind == .Pipe {
		c, tail = c.a, c.b
	}
	if c != nil {
		if c.kind == .Call && c.ref.kind == .Def && c.callee != nil && c.callee.prelude && c.callee.name == "map" && len(c.args) == 1 {
			return c.args[0], tail, true, true
		}
		if c.kind == .Array && c.a != nil {
			if e, e_borrowed, matched := split_iterate_prefix(a, c.a, steps, owned, allocator); matched {
				return e, tail, e_borrowed, true
			}
		}
	}
	resize(steps, at)
	return nil, nil, false, false
}

@(private = "file")
extract_projection :: proc(a: ^Analyzer, body: ^Node, plan: ^Plan, allocator: runtime.Allocator) {
	fields := make([dynamic]query.Projection_Field, 0, 4, a.scratch)
	shape := query.Projection_Shape.None
	#partial switch body.kind {
	case .Object:
		if len(body.args) == 0 {
			return
		}
		for i := 0; i < len(body.args); i += 2 {
			k, v := body.args[i], body.args[i + 1]
			steps := make([dynamic]tape.Step, 0, 4, a.scratch)
			if k.kind != .Literal || k.value.kind != .String || v == nil || !collect_static_steps(v, &steps, .Any_Idx) || len(steps) == 0 {
				return
			}
			key := query.text_of(k.value)
			for f in fields {
				if f.key == key {
					return
				}
			}
			append(&fields, query.Projection_Field{key = key, path = steps[:]})
		}
		shape = .Object
	case .Array, .Comma:
		root := body.a if body.kind == .Array else body
		if root == nil || !collect_path_comma(a, root, &fields) || len(fields) == 0 {
			return
		}
		shape = .Array if body.kind == .Array else .Stream
	case .Field, .Index:
		steps := make([dynamic]tape.Step, 0, 4, a.scratch)
		if !collect_static_steps(body, &steps, .Any_Idx) || len(steps) == 0 {
			return
		}
		append(&fields, query.Projection_Field{path = steps[:]})
		shape = .Single
	}
	if shape != .None {
		out, oerr := make([]query.Projection_Field, len(fields), allocator)
		if oerr != nil {
			return
		}
		for f, i in fields {
			cloned, cerr := slice.clone(f.path, allocator)
			if cerr != nil {
				for j in 0 ..< i {
					delete(out[j].path, allocator)
				}
				delete(out, allocator)
				return
			}
			out[i] = {key = f.key, path = cloned}
		}
		plan.hints.projection = {shape = shape, fields = out}
	}
}

@(private = "file")
collect_path_comma :: proc(a: ^Analyzer, root: ^Node, fields: ^[dynamic]query.Projection_Field) -> bool {
	stack := make([dynamic]^Node, 0, 8, a.scratch)
	append(&stack, root)
	for len(stack) > 0 {
		n := pop(&stack)
		if n == nil {
			return false
		}
		if n.kind == .Comma {
			append(&stack, n.b, n.a)
			continue
		}
		steps := make([dynamic]tape.Step, 0, 4, a.scratch)
		if !collect_static_steps(n, &steps, .Any_Idx) || len(steps) == 0 {
			return false
		}
		append(fields, query.Projection_Field{path = steps[:]})
	}
	return true
}

@(private = "file")
flip_compare_op :: proc "contextless" (op: query.Compare_Op) -> query.Compare_Op {
	#partial switch op {
	case .Lt: return .Gt
	case .Le: return .Ge
	case .Gt: return .Lt
	case .Ge: return .Le
	}
	return op
}

@(private = "file")
is_tonumber_call :: proc "contextless" (n: ^Node) -> bool {
	return n != nil && n.kind == .Call && n.ref.kind == .None && n.builtin != nil && n.builtin.name == "tonumber" && n.builtin.arity == 0
}

@(private = "file")
single_root_field :: proc "contextless" (n: ^Node) -> (name: string, ok: bool) {
	if n == nil || (.Opt in n.flags) || n.a == nil || n.a.kind != .Identity {
		return "", false
	}
	if n.kind == .Field && len(n.name) > 0 {
		return n.name, true
	}
	if n.kind == .Index && n.b != nil && n.b.kind == .Literal && n.b.value.kind == .String {
		s := query.text_of(n.b.value)
		return s, len(s) > 0
	}
	return "", false
}

@(private = "file")
extract_const_number :: proc "contextless" (n: ^Node) -> (iv: i64, fv: f64, is_int, ok: bool) {
	if n == nil {
		return
	}
	neg := false
	lit := n
	if n.kind == .Neg {
		if n.a == nil || n.a.kind != .Literal {
			return
		}
		neg = true
		lit = n.a
	} else if n.kind != .Literal {
		return
	}
	#partial switch lit.value.kind {
	case .Int:
		v := lit.value.i
		if neg {
			if v == min(i64) {
				return
			}
			v = -v
		}
		return v, f64(v), true, true
	case .Double:
		v := -lit.value.f if neg else lit.value.f
		if math.is_nan(v) || math.is_inf(v, 0) {
			return
		}
		return 0, v, false, true
	}
	return
}

// Recognizes `select(.field | tonumber <op> <num>)` and `select((.field | tonumber) <op> <num>)`
// (including quoted field keys, comments, `-f` files, negative/float literals, and flipped operands).
@(private = "file")
extract_numeric_pred :: proc "contextless" (pred: ^Node) -> query.Numeric_Pred {
	if pred == nil {
		return {}
	}
	field := ""
	cmp_op := query.Compare_Op.None
	num_node: ^Node

	if pred.kind == .Pipe && pred.b != nil && pred.b.kind == .Binary && pred.b.op >= .Eq && pred.b.op <= .Ge {
		f, fok := single_root_field(pred.a)
		if !fok {
			return {}
		}
		op := query.Compare_Op(int(pred.b.op) - int(Op.Eq) + int(query.Compare_Op.Eq))
		if is_tonumber_call(pred.b.a) {
			field, cmp_op, num_node = f, op, pred.b.b
		} else if is_tonumber_call(pred.b.b) {
			field, cmp_op, num_node = f, flip_compare_op(op), pred.b.a
		}
	} else if pred.kind == .Binary && pred.op >= .Eq && pred.op <= .Ge {
		op := query.Compare_Op(int(pred.op) - int(Op.Eq) + int(query.Compare_Op.Eq))
		if pred.a != nil && pred.a.kind == .Pipe && is_tonumber_call(pred.a.b) {
			if f, fok := single_root_field(pred.a.a); fok {
				field, cmp_op, num_node = f, op, pred.b
			}
		} else if pred.b != nil && pred.b.kind == .Pipe && is_tonumber_call(pred.b.b) {
			if f, fok := single_root_field(pred.b.a); fok {
				field, cmp_op, num_node = f, flip_compare_op(op), pred.a
			}
		}
	}

	if cmp_op == .None || num_node == nil {
		return {}
	}
	iv, fv, is_int, nok := extract_const_number(num_node)
	if !nok {
		return {}
	}
	return {
		active     = true,
		field      = field,
		op         = cmp_op,
		rhs_i64    = iv,
		rhs_f64    = fv,
		rhs_is_int = is_int,
	}
}

@(private = "file")
extract_scalar_literal :: proc "contextless" (n: ^Node) -> (v: query.Value, ok: bool) {
	if n == nil {
		return
	}
	if n.kind == .Literal {
		t := query.type_of(n.value)
		if t != .Array && t != .Object {
			return n.value, true
		}
		return
	}
	if n.kind == .Neg {
		iv, fv, is_int, nok := extract_const_number(n)
		if nok {
			return query.int_value(iv) if is_int else query.double_value(fv), true
		}
	}
	return
}

@(private = "file")
is_builtin_fn :: proc "contextless" (n: ^Node, fn: Value_Fn, arity: int) -> bool {
	return n != nil && n.kind == .Call && n.ref.kind == .None && n.builtin != nil && n.builtin.fn == fn && len(n.args) == arity
}

// Extracts a compound boolean predicate into post-order `ops` (in `scratch`), returning root index.
@(private = "file")
extract_cond_op :: proc(n: ^Node, ops: ^[dynamic]query.Cond_Op, scratch: runtime.Allocator) -> (idx: u16, ok: bool) {
	if n == nil || len(ops) >= query.MAX_COND_OPS {
		return 0, false
	}
	#partial switch n.kind {
	case .And, .Or:
		l, lok := extract_cond_op(n.a, ops, scratch)
		if !lok {
			return 0, false
		}
		r, rok := extract_cond_op(n.b, ops, scratch)
		if !rok || len(ops) >= query.MAX_COND_OPS {
			return 0, false
		}
		append(ops, query.Cond_Op{kind = .And if n.kind == .And else .Or, left = l, right = r})
		return u16(len(ops) - 1), true
	case .Pipe:
		if is_builtin_fn(n.b, v_not, 0) {
			sub, sok := extract_cond_op(n.a, ops, scratch)
			if !sok || len(ops) >= query.MAX_COND_OPS {
				return 0, false
			}
			append(ops, query.Cond_Op{kind = .Not, left = sub})
			return u16(len(ops) - 1), true
		}
		if is_builtin_fn(n.b, v_contains, 1) && n.b.args[0] != nil && n.b.args[0].kind == .Literal && query.type_of(n.b.args[0].value) == .String {
			steps := make([dynamic]tape.Step, 0, 4, scratch)
			if collect_static_steps(n.a, &steps, .Any_Idx) {
				append(ops, query.Cond_Op{kind = .Contains, cmp = {path = steps[:] if len(steps) > 0 else nil, literal = n.b.args[0].value}})
				return u16(len(ops) - 1), true
			}
		}
		return 0, false
	case .Call:
		if is_builtin_fn(n, v_contains, 1) && n.args[0] != nil && n.args[0].kind == .Literal && query.type_of(n.args[0].value) == .String {
			append(ops, query.Cond_Op{kind = .Contains, cmp = {literal = n.args[0].value}})
			return u16(len(ops) - 1), true
		}
		if is_builtin_fn(n, v_not, 0) && len(ops) + 2 <= query.MAX_COND_OPS {
			append(ops, query.Cond_Op{kind = .Truthy})
			t_idx := u16(len(ops) - 1)
			append(ops, query.Cond_Op{kind = .Not, left = t_idx})
			return u16(len(ops) - 1), true
		}
		return 0, false
	case .Binary:
		if n.op < .Eq || n.op > .Ge {
			return 0, false
		}
		cmp_op := query.Compare_Op(int(n.op) - int(Op.Eq) + int(query.Compare_Op.Eq))
		steps := make([dynamic]tape.Step, 0, 4, scratch)
		if lit, lok := extract_scalar_literal(n.b); lok && collect_static_steps(n.a, &steps, .Any_Idx) {
			append(ops, query.Cond_Op{kind = .Compare, cmp = {path = steps[:] if len(steps) > 0 else nil, op = cmp_op, literal = lit}})
			return u16(len(ops) - 1), true
		}
		clear(&steps)
		if lit, lok := extract_scalar_literal(n.a); lok && collect_static_steps(n.b, &steps, .Any_Idx) {
			append(ops, query.Cond_Op{kind = .Compare, cmp = {path = steps[:] if len(steps) > 0 else nil, op = flip_compare_op(cmp_op), literal = lit}})
			return u16(len(ops) - 1), true
		}
		return 0, false
	case .Field, .Index:
		steps := make([dynamic]tape.Step, 0, 4, scratch)
		if collect_static_steps(n, &steps, .Any_Idx) && len(steps) > 0 {
			append(ops, query.Cond_Op{kind = .Truthy, cmp = {path = steps[:]}})
			return u16(len(ops) - 1), true
		}
		return 0, false
	}
	return 0, false
}

@(private = "file")
build_conditional_whole :: proc(a: ^Analyzer, pred: ^Node, allocator: runtime.Allocator) -> query.Conditional_Whole {
	cw := query.Conditional_Whole {
		active      = true,
		pred_demand = finalize_need(a, demand_node(a, pred, grain_need(a, .Exists), nil), allocator),
	}
	ops := make([dynamic]query.Cond_Op, 0, 8, a.scratch)
	if _, ok := extract_cond_op(pred, &ops, a.scratch); ok && len(ops) > 0 {
		if len(ops) == 1 && ops[0].kind == .Compare && len(ops[0].cmp.path) > 0 {
			if cloned, cerr := slice.clone(ops[0].cmp.path, allocator); cerr == nil {
				cw.cmp = ops[0].cmp
				cw.cmp.path = cloned
			}
		} else if out, oerr := make([]query.Cond_Op, len(ops), allocator); oerr == nil {
			cloned_ok := true
			for op, i in ops {
				out[i] = op
				if len(op.cmp.path) > 0 {
					cloned, cerr := slice.clone(op.cmp.path, allocator)
					if cerr != nil {
						for j in 0 ..< i {
							delete(out[j].cmp.path, allocator)
						}
						delete(out, allocator)
						cloned_ok = false
						break
					}
					out[i].cmp.path = cloned
				} else {
					out[i].cmp.path = nil
				}
			}
			if cloned_ok {
				cw.pred_ops = out
			}
		}
	}
	if !query.conditional_has_fast_pred(&cw) {
		cw.num_pred = extract_numeric_pred(pred)
	}
	return cw
}

@(private = "file")
extract_conditional :: proc(a: ^Analyzer, body: ^Node, plan: ^Plan, allocator: runtime.Allocator) {
	pred, ok := is_select_call(body)
	if !ok {
		return
	}
	plan.hints.conditional = build_conditional_whole(a, pred, allocator)
	plan.pred_body = pred
}

// Reports whether `n` is guaranteed pure, single-output, and error-free on any object row.
@(private = "file")
is_pure_row_expr :: proc "contextless" (n: ^Node, depth := 0) -> bool {
	if n == nil || depth > 32 {
		return false
	}
	#partial switch n.kind {
	case .Identity, .Literal:
		return true
	case .Neg:
		_, _, _, ok := extract_const_number(n)
		return ok
	case .Field:
		return n.a != nil && n.a.kind == .Identity && (.Opt not_in n.a.flags)
	case .Index:
		return n.a != nil && n.a.kind == .Identity && (.Opt not_in n.a.flags) &&
			n.b != nil && n.b.kind == .Literal && query.type_of(n.b.value) == .String
	case .Binary:
		if n.op < .Eq || n.op > .Ge {
			return false
		}
		return is_pure_row_expr(n.a, depth + 1) && is_pure_row_expr(n.b, depth + 1)
	case .And, .Or:
		return is_pure_row_expr(n.a, depth + 1) && is_pure_row_expr(n.b, depth + 1)
	case .Pipe:
		return is_builtin_fn(n.b, v_not, 0) && is_pure_row_expr(n.a, depth + 1)
	case .Call:
		return is_builtin_fn(n, v_not, 0)
	}
	return false
}

// Walks an `and` tree strictly left-to-right, collecting pushable `.col <op> literal` conjuncts.
// Returns `pure == true` iff `pred` is guaranteed pure and error-free on any object row; once a
// potentially-erroring or side-effecting conjunct is encountered, stops pushing anything to its
// right so column pre-filtering cannot suppress errors or side effects (`error`, `debug`, `halt`, ...).
@(private = "file")
collect_jq_column_preds :: proc "contextless" (pred: ^Node, out: []query.Column_Pred, n_out: ^int, depth := 0) -> (pure: bool) {
	if pred == nil || depth > 32 {
		return false
	}
	if pred.kind == .And {
		if !collect_jq_column_preds(pred.a, out, n_out, depth + 1) {
			return false
		}
		return collect_jq_column_preds(pred.b, out, n_out, depth + 1)
	}
	if n_out^ < len(out) && pred.kind == .Binary && pred.op >= .Eq && pred.op <= .Ge && pred.b != nil && pred.b.kind == .Literal {
		// Under jq JSON_ORDER (`null < false < true < number < string < array < object`),
		// `Eq`, `Gt`, and `Ge` against a number or string literal are guaranteed false on `null`.
		op := query.Compare_Op(int(pred.op) - int(Op.Eq) + int(query.Compare_Op.Eq))
		lt := query.type_of(pred.b.value)
		lhs := pred.a
		if (op == .Eq || op == .Gt || op == .Ge) && (lt == .Number || lt == .String) &&
			lhs != nil && lhs.kind == .Field && (.Opt not_in lhs.flags) &&
			lhs.a != nil && lhs.a.kind == .Identity && (.Opt not_in lhs.a.flags) {
			out[n_out^] = query.Column_Pred{
				column    = lhs.name,
				op        = op,
				sql_nulls = false,
				literal   = pred.b.value,
			}
			n_out^ += 1
			return true
		}
	}
	return is_pure_row_expr(pred, depth)
}

@(private = "file")
extract_column_preds :: proc(body: ^Node, plan: ^Plan, allocator: runtime.Allocator) {
	if plan.serial & {.Inputs, .Position, .Messages, .Halts} != {} {
		return
	}
	first := body.a if body.kind == .Pipe else body
	if first == nil || first.kind != .Call || first.ref.kind != .None || first.builtin == nil || first.builtin.op != .Select || len(first.args) != 1 {
		return
	}
	preds: [16]query.Column_Pred = ---
	n := 0
	cur := body
	for cur != nil {
		cand := cur
		next: ^Node
		if cur.kind == .Pipe {
			cand = cur.a
			next = cur.b
		}
		if cand != nil && cand.kind == .Call && cand.ref.kind == .None && cand.builtin != nil && cand.builtin.op == .Select && len(cand.args) == 1 {
			if !collect_jq_column_preds(cand.args[0], preds[:], &n) {
				break
			}
			cur = next
			continue
		}
		break
	}
	if n > 0 {
		if cloned, cerr := slice.clone(preds[:n], allocator); cerr == nil {
			plan.hints.column_preds = cloned
		}
	}
}

@(private = "file")
is_direct_field_expr :: proc "contextless" (n: ^Node) -> bool {
	if n == nil {
		return false
	}
	if n.kind == .Field {
		return n.a != nil && n.a.kind == .Identity
	}
	if n.kind == .Index && n.a != nil && n.a.kind == .Identity && n.b != nil && n.b.kind == .Literal {
		return query.type_of(n.b.value) == .String
	}
	return false
}

@(private = "file")
pipe_preserves_raw_row :: proc "contextless" (lhs: ^Node) -> bool {
	if lhs == nil {
		return false
	}
	#partial switch lhs.kind {
	case .Identity, .Iterate:
		return true
	case .Call:
		if lhs.builtin != nil {
			#partial switch lhs.builtin.op {
			case .Select, .Kind_Filter, .Limit, .Skip, .First, .Last, .Inputs, .Input, .Debug, .Stderr:
				return true
			}
		}
	}
	return false
}

@(private = "file")
node_has_field_num_cmp :: proc "contextless" (n: ^Node, depth := 0) -> bool {
	if n == nil || depth > 64 {
		return false
	}
	if n.kind == .Pipe {
		if node_has_field_num_cmp(n.a, depth + 1) { return true }
		if pipe_preserves_raw_row(n.a) {
			return node_has_field_num_cmp(n.b, depth + 1)
		}
		return false
	}
	if n.kind == .Binary && n.op >= .Eq && n.op <= .Ge {
		if _, _, _, ok := extract_const_number(n.b); ok && is_direct_field_expr(n.a) {
			return true
		}
		if _, _, _, ok := extract_const_number(n.a); ok && is_direct_field_expr(n.b) {
			return true
		}
	}
	if node_has_field_num_cmp(n.a, depth + 1) { return true }
	if node_has_field_num_cmp(n.b, depth + 1) { return true }
	if node_has_field_num_cmp(n.c, depth + 1) { return true }
	if node_has_field_num_cmp(n.d, depth + 1) { return true }
	for arg in n.args {
		if node_has_field_num_cmp(arg, depth + 1) { return true }
	}
	for k in n.keys {
		if node_has_field_num_cmp(k, depth + 1) { return true }
	}
	return false
}

// True when any user-written expression in `p` compares a direct field access (`.x` / `.["x"]`)
// against a numeric literal without converting via `tonumber`. Used for CSV `--infer` hints.
program_has_field_num_cmp :: proc "contextless" (p: ^Program) -> bool {
	if p == nil {
		return false
	}
	if node_has_field_num_cmp(p.body) {
		return true
	}
	for f in p.funcs {
		if f.prelude {
			continue
		}
		if node_has_field_num_cmp(f.body) {
			return true
		}
	}
	return false
}
