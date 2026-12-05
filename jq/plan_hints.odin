package jq

import "base:runtime"
import "core:math"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/query"

// ---- Serial, globals & facts scan over reachable AST

@(private = "file")
walk_reachable :: proc(prog: ^Program, alloc: runtime.Allocator, ctx: rawptr, visit: proc(ctx: rawptr, n: ^Node) -> bool) {
	if prog == nil || prog.body == nil {
		return
	}
	seen := make([dynamic]^Func, 0, 16, alloc)
	defer delete(seen)
	stack := make([dynamic]^Node, 0, 64, alloc)
	defer delete(stack)
	append(&stack, prog.body)
	for len(stack) > 0 {
		n := pop(&stack)
		if !visit(ctx, n) {
			return
		}
		if n.kind == .Call && n.ref.kind == .Def && n.callee != nil && !slice.contains(seen[:], n.callee) {
			append(&seen, n.callee)
			if n.callee.body != nil {
				append(&stack, n.callee.body)
			}
		}
		for i in 0 ..< child_count(n) {
			if c := child(n, i); c != nil {
				append(&stack, c)
			}
		}
	}
}

@(private)
collect_serial :: proc(prog: ^Program, alloc: runtime.Allocator) -> (why: Serial_Flags) {
	if prog == nil || prog.body == nil {
		return
	}
	Frame :: struct { n: ^Node, exit_fn: ^Func }
	on := make([dynamic]^Func, 0, 16, alloc)
	done := make([dynamic]^Func, 0, 16, alloc)
	stack := make([dynamic]Frame, 0, 64, alloc)
	append(&stack, Frame{n = prog.body})
	for len(stack) > 0 {
		fr := pop(&stack)
		if fr.exit_fn != nil {
			pop(&on)
			append(&done, fr.exit_fn)
			continue
		}
		n := fr.n
		if n == nil {
			continue
		}
		for i := child_count(n) - 1; i >= 0; i -= 1 {
			if c := child(n, i); c != nil {
				append(&stack, Frame{n = c})
			}
		}
		if n.kind != .Call {
			continue
		}
		if n.builtin != nil {
			#partial switch n.builtin.op {
			case .Input, .Inputs:    why += {.Inputs}
			case .Debug, .Stderr:    why += {.Messages}
			case .Halt, .Halt_Error: why += {.Halts}
			case .None:
				if n.builtin.name == "input_filename" || n.builtin.name == "input_line_number" {
					why += {.Position}
				}
			}
		}
		if n.ref.kind == .Def && n.callee != nil {
			f := n.callee
			if (f.prelude && f.name == "recurse" && len(n.args) > 0) || slice.contains(on[:], f) {
				why += {.Recurses}
			} else if !slice.contains(done[:], f) {
				append(&on, f)
				append(&stack, Frame{exit_fn = f})
				if f.body != nil {
					append(&stack, Frame{n = f.body})
				}
			}
		}
	}
	return
}

used_globals_of :: proc(prog: ^Program, allocator := context.allocator) -> []bool {
	if prog == nil || len(prog.globals) == 0 {
		return nil
	}
	used := make([]bool, len(prog.globals), allocator)
	visit :: proc(ctx: rawptr, n: ^Node) -> bool {
		c := (^struct { prog: ^Program, used: []bool })(ctx)
		if n.kind == .Var && n.ref.kind == .Global && int(n.ref.slot) < len(c.used) {
			c.used[n.ref.slot] = true
		} else if n.kind == .Call && n.builtin != nil && n.builtin.op == .Embed && int(n.slots) < len(c.prog.embeds) {
			for b in c.prog.embeds[n.slots].bindings {
				if b.ref.kind == .Global && int(b.ref.slot) < len(c.used) {
					c.used[b.ref.slot] = true
				}
			}
		}
		return true
	}
	vctx := struct { prog: ^Program, used: []bool }{prog = prog, used = used}
	walk_reachable(prog, allocator, &vctx, visit)
	return used
}

@(private)
collect_ext_reachable :: proc(a: ^Analyzer) {
	visit :: proc(ctx: rawptr, n: ^Node) -> bool {
		an := (^Analyzer)(ctx)
		if n.kind == .Var && n.ref.kind == .Global && int(n.ref.slot) < len(an.global_to_ext) {
			if ext_i := an.global_to_ext[n.ref.slot]; ext_i >= 0 {
				an.ext_reachable[ext_i], an.has_reachable_ext = true, true
			}
		} else if n.kind == .Call && n.builtin != nil && n.builtin.op == .Embed && int(n.slots) < len(an.prog.embeds) {
			for b in an.prog.embeds[n.slots].bindings {
				if b.ref.kind == .Global && int(b.ref.slot) < len(an.global_to_ext) {
					if ext_i := an.global_to_ext[b.ref.slot]; ext_i >= 0 {
						an.ext_reachable[ext_i], an.has_reachable_ext = true, true
					}
				}
			}
		}
		return true
	}
	walk_reachable(a.prog, a.scratch, a, visit)
}

@(private)
needs_facts :: proc(prog: ^Program, alloc: runtime.Allocator) -> bool {
	Ctx :: struct { prog: ^Program, found: bool }
	vctx := Ctx{prog = prog}
	visit :: proc(ctx: rawptr, n: ^Node) -> bool {
		c := (^Ctx)(ctx)
		if n.kind == .Index && n.b.kind == .Literal {
			if _, _, is_fact := query.fact_step_literal(n.b.value); is_fact {
				c.found = true
				return false
			}
		}
		if n.kind == .Call && n.builtin != nil && (n.builtin.op == .Css || n.builtin.fn == v_fact_step || n.builtin.fn == v_attribute_step) {
			c.found = true
			return false
		}
		if n.kind == .Call && n.builtin != nil && n.builtin.op == .Embed && int(n.slots) < len(c.prog.embeds) && c.prog.embeds[n.slots].prog.uses_facts {
			c.found = true
			return false
		}
		return true
	}
	walk_reachable(prog, alloc, &vctx, visit)
	return vctx.found
}

// ---- Plan Hints extraction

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
	}
}

@(private = "file")
extract_split :: proc(a: ^Analyzer, body: ^Node, plan: ^Plan, materialize: bool, allocator: runtime.Allocator) {
	steps := make([dynamic]tape.Step, 0, 4, a.scratch)
	owned := &plan.owned_nodes if materialize else nil
	is_len :: proc "contextless" (n: ^Node) -> bool {
		return n != nil && n.kind == .Call && n.ref.kind == .None && n.builtin != nil && n.builtin.name == "length" && n.builtin.arity == 0
	}
	if is_len(body) {
		plan.hints.split = {kind = .Length}
		return
	}
	if body.kind == .Pipe && is_len(body.b) {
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
extract_conditional :: proc(a: ^Analyzer, body: ^Node, plan: ^Plan, allocator: runtime.Allocator) {
	if body.kind != .Call || body.ref.kind != .None || body.builtin == nil || body.builtin.op != .Select || len(body.args) != 1 {
		return
	}
	pred := body.args[0]
	plan.hints.conditional.active = true
	plan.hints.conditional.pred_demand = finalize_need(a, demand_node(a, pred, grain_need(a, .Exists), nil), allocator)
	plan.pred_body = pred
	if pred.kind == .Binary && pred.op >= .Eq && pred.op <= .Ge && pred.b.kind == .Literal {
		if t := query.type_of(pred.b.value); t != .Array && t != .Object {
			steps := make([dynamic]tape.Step, 0, 4, a.scratch)
			if collect_static_steps(pred.a, &steps, .Any_Idx) && len(steps) > 0 {
				if cloned, cerr := slice.clone(steps[:], allocator); cerr == nil {
					plan.hints.conditional.cmp = {
						path    = cloned,
						op      = query.Compare_Op(int(pred.op) - int(Op.Eq) + int(query.Compare_Op.Eq)),
						literal = pred.b.value,
					}
				}
			}
		}
	}
	if plan.hints.conditional.cmp.op == .None {
		plan.hints.conditional.num_pred = extract_numeric_pred(pred)
	}
}
