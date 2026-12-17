package jsonpath

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/query"

// Plan hints (`Per_Element_Split`, `Projection_Template`) and `~jsonpath(...)` plan composition.

@(private = "file")
static_selector_step :: proc "contextless" (sel: Selector) -> (tape.Step, bool) {
	if sel.kind == .Name {
		return tape.Name(sel.name), true
	}
	if sel.kind == .Index && fits_i32(sel.index) {
		return tape.Index(int(sel.index)), true
	}
	return {}, false
}

// Returns the number of leading single-selector static child segments in `segs` (`len(segs)` if all static).
@(private = "file")
static_prefix_len :: proc "contextless" (segs: []Segment) -> int {
	for seg, i in segs {
		if seg.kind != .Child || len(seg.selectors) != 1 {
			return i
		}
		if _, ok := static_selector_step(seg.selectors[0]); !ok {
			return i
		}
	}
	return len(segs)
}

@(private = "file")
fill_static_prefix :: proc "contextless" (dst: []tape.Step, segs: []Segment) {
	for seg, i in segs {
		st, _ := static_selector_step(seg.selectors[0])
		dst[i] = st
	}
}

@(private = "file")
alloc_static_prefix :: proc(segs: []Segment, allocator: runtime.Allocator) -> (out: []tape.Step, err: runtime.Allocator_Error) {
	if len(segs) == 0 {
		return nil, nil
	}
	out = make([]tape.Step, len(segs), allocator) or_return
	fill_static_prefix(out, segs)
	return out, nil
}

// Returns true when `pred` or any nested filter in `segs` references root `$`.
// Uses fixed stack buffers for common queries, spilling to `scratch` only past 16 items.
@(private = "file")
uses_root_ref :: proc(segs: []Segment, pred: ^Expr, scratch: runtime.Allocator) -> bool {
	STACK_CAP :: 16
	seg_stack: [STACK_CAP][]Segment = ---
	seg_n := 0
	seg_spill: [dynamic][]Segment
	seg_spill.allocator = scratch
	defer delete(seg_spill)

	expr_stack: [STACK_CAP]^Expr = ---
	expr_n := 0
	expr_spill: [dynamic]^Expr
	expr_spill.allocator = scratch
	defer delete(expr_spill)

	push_seg :: #force_inline proc(stk: ^[STACK_CAP][]Segment, n: ^int, spill: ^[dynamic][]Segment, s: []Segment) -> bool {
		if len(s) == 0 {
			return true
		}
		if n^ < STACK_CAP {
			stk[n^] = s
			n^ += 1
			return true
		}
		_, err := append(spill, s)
		return err == nil
	}
	push_expr :: #force_inline proc(stk: ^[STACK_CAP]^Expr, n: ^int, spill: ^[dynamic]^Expr, e: ^Expr) -> bool {
		if e == nil {
			return true
		}
		if n^ < STACK_CAP {
			stk[n^] = e
			n^ += 1
			return true
		}
		_, err := append(spill, e)
		return err == nil
	}

	if !push_seg(&seg_stack, &seg_n, &seg_spill, segs) || !push_expr(&expr_stack, &expr_n, &expr_spill, pred) {
		return true
	}

	for seg_n > 0 || len(seg_spill) > 0 || expr_n > 0 || len(expr_spill) > 0 {
		if seg_n > 0 || len(seg_spill) > 0 {
			cur: []Segment
			if len(seg_spill) > 0 {
				cur = pop(&seg_spill)
			} else {
				seg_n -= 1
				cur = seg_stack[seg_n]
			}
			for seg in cur {
				for sel in seg.selectors {
					if sel.kind == .Filter && sel.filter != nil {
						if !push_expr(&expr_stack, &expr_n, &expr_spill, sel.filter) {
							return true
						}
					}
				}
			}
			continue
		}
		e: ^Expr
		if len(expr_spill) > 0 {
			e = pop(&expr_spill)
		} else {
			expr_n -= 1
			e = expr_stack[expr_n]
		}
		switch e.kind {
		case .Literal:
		case .Query:
			if e.query.kind == .Root {
				return true
			}
			if !push_seg(&seg_stack, &seg_n, &seg_spill, e.query.segments) {
				return true
			}
		case .Or, .And, .Compare:
			if !push_expr(&expr_stack, &expr_n, &expr_spill, e.a) || !push_expr(&expr_stack, &expr_n, &expr_spill, e.b) {
				return true
			}
		case .Not, .Paren:
			if !push_expr(&expr_stack, &expr_n, &expr_spill, e.a) {
				return true
			}
		case .Func:
			for arg in e.args {
				if !push_expr(&expr_stack, &expr_n, &expr_spill, arg) {
					return true
				}
			}
		}
	}
	return false
}

@(private)
extract_hints :: proc(prog: ^Program, plan: ^query.Plan, scratch, out_alloc: runtime.Allocator) -> runtime.Allocator_Error {
	segs := prog.root.segments
	if len(segs) == 0 {
		return nil
	}
	prefix_n := static_prefix_len(segs)

	if prefix_n == len(segs) {
		fields := make([]query.Projection_Field, 1, out_alloc) or_return
		cloned_prefix, cerr := alloc_static_prefix(segs, out_alloc)
		if cerr != nil {
			delete(fields, out_alloc)
			return cerr
		}
		fields[0] = {path = cloned_prefix}
		plan.hints.projection = {shape = .Single, omit_absent = true, fields = fields}
		return nil
	}
	if prefix_n == len(segs) - 1 && segs[prefix_n].kind == .Child && len(segs[prefix_n].selectors) > 1 {
		sels := segs[prefix_n].selectors
		tail_steps := make([]tape.Step, len(sels), scratch) or_return
		all_static := true
		for sel, k in sels {
			st, ok := static_selector_step(sel)
			if !ok {
				all_static = false
				break
			}
			tail_steps[k] = st
		}
		if all_static {
			fields := make([]query.Projection_Field, len(sels), out_alloc) or_return
			for st, k in tail_steps {
				p, perr := make([]tape.Step, prefix_n + 1, out_alloc)
				if perr != nil {
					for j in 0 ..< k {
						delete(fields[j].path, out_alloc)
					}
					delete(fields, out_alloc)
					return perr
				}
				fill_static_prefix(p[:prefix_n], segs[:prefix_n])
				p[prefix_n] = st
				fields[k] = {path = p}
			}
			plan.hints.projection = {shape = .Stream, omit_absent = true, fields = fields}
			return nil
		}
	}

	if prefix_n < len(segs) && segs[prefix_n].kind == .Child && len(segs[prefix_n].selectors) == 1 {
		sel := segs[prefix_n].selectors[0]
		if sel.kind == .Wildcard || sel.kind == .Filter {
			pred := sel.filter if sel.kind == .Filter else nil
			rest := segs[prefix_n + 1:]
			if !uses_root_ref(rest, pred, scratch) {
				each_d := collect_demand(pred, rest, .Whole, scratch, out_alloc) or_return
				cloned_prefix, cerr := alloc_static_prefix(segs[:prefix_n], out_alloc)
				if cerr != nil {
					query.destroy_source_demand(&each_d)
					return cerr
				}
				plan.hints.split = {
					kind        = .Stream,
					prefix      = cloned_prefix,
					each_demand = each_d,
					has_each    = sel.kind == .Filter || len(rest) > 0,
				}
			}
		}
	}
	return nil
}

// Composes `prog` with a downstream `out_need` for `~jsonpath(...)` embedding:
// pushes downstream `Demand_Path` suffixes through `prog`'s segments and inherits `Per_Element_Split`.
@(private)
compose_plan :: proc(prog: ^Program, out_need: query.Source_Demand, allocator: runtime.Allocator) -> (plan: query.Plan, ok: bool) {
	if prog == nil {
		return {}, false
	}
	scratch_buf: [4096]u8 = ---
	scratch_state: Compile_Scratch = ---
	scratch := compile_scratch_init(&scratch_state, scratch_buf[:], allocator)
	defer compile_scratch_destroy(&scratch_state)

	main_d, merr := collect_demand(nil, prog.root.segments, .Whole, scratch, allocator, out_need)
	if merr != nil {
		return {}, false
	}
	plan = query.Plan{allocator = allocator, main = main_d}

	// Propagate `Per_Element_Split` only for pure `$.prefix[*]` (no filter, no trailing segments)
	// so outer `Spine_Parallel` never bypasses JSONPath filters or nested steps.
	segs := prog.root.segments
	prefix_n := static_prefix_len(segs)
	if prefix_n == len(segs) - 1 && segs[prefix_n].kind == .Child && len(segs[prefix_n].selectors) == 1 && segs[prefix_n].selectors[0].kind == .Wildcard {
		each_d: query.Source_Demand
		eok := true
		if out_need.mode == .None {
			eerr: runtime.Allocator_Error
			each_d, eerr = collect_demand(nil, nil, .Whole, scratch, allocator, out_need)
			eok = eerr == nil
		} else {
			each_d = query.clone_source_demand(out_need, allocator)
		}
		if eok {
			if cloned_prefix, cerr := alloc_static_prefix(segs[:prefix_n], allocator); cerr == nil {
				plan.hints.split = {kind = .Stream, prefix = cloned_prefix, each_demand = each_d, has_each = true}
			} else {
				query.destroy_source_demand(&each_d)
			}
		}
	}
	return plan, true
}

// Exact static output prefix of `prog` when every segment is a single-selector child step
// (name, index, wildcard, or filter), for `check --filter` composition across `~jsonpath(...)`.
@(private)
output_prefix :: proc(prog: ^Program, allocator: runtime.Allocator) -> (steps: []tape.Step, exact: bool, err: runtime.Allocator_Error) {
	if prog == nil {
		return nil, false, nil
	}
	segs := prog.root.segments
	if len(segs) == 0 {
		return nil, true, nil
	}
	out := make([]tape.Step, len(segs), allocator) or_return
	ok := false
	defer if !ok {
		delete(out, allocator)
	}
	for seg, i in segs {
		if seg.kind != .Child || len(seg.selectors) != 1 {
			return nil, false, nil
		}
		sel := seg.selectors[0]
		if st, sok := static_selector_step(sel); sok {
			out[i] = st
		} else if sel.kind == .Wildcard || sel.kind == .Filter {
			out[i] = tape.All{}
		} else {
			return nil, false, nil
		}
	}
	ok = true
	return out, true, nil
}
