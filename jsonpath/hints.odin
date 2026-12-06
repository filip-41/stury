package jsonpath

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/query"

// Plan hint extraction (Hint 1 `Per_Element_Split`, Hint 2 `Projection_Template`)
// and cross-language `~jsonpath(...)` composition (`compose_plan`, `output_prefix`).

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

// Collects the leading static single-selector child prefix into `prefix` and returns the first non-static segment index (-1 if all static).
@(private = "file")
collect_static_prefix :: proc(segs: []Segment, scratch: runtime.Allocator) -> (prefix: [dynamic]tape.Step, split_idx: int, err: runtime.Allocator_Error) {
	prefix = make([dynamic]tape.Step, 0, len(segs), scratch) or_return
	split_idx = -1
	for seg, i in segs {
		if seg.kind == .Child && len(seg.selectors) == 1 {
			if st, ok := static_selector_step(seg.selectors[0]); ok {
				append(&prefix, st) or_return
				continue
			}
		}
		split_idx = i
		break
	}
	return prefix, split_idx, nil
}

@(private)
extract_hints :: proc(prog: ^Program, plan: ^query.Plan, scratch, out_alloc: runtime.Allocator) -> runtime.Allocator_Error {
	segs := prog.root.segments
	if len(segs) == 0 {
		return nil
	}
	prefix, split_idx := collect_static_prefix(segs, scratch) or_return

	if split_idx < 0 {
		fields := make([]query.Projection_Field, 1, out_alloc) or_return
		cloned_prefix, cerr := slice.clone(prefix[:], out_alloc)
		if cerr != nil {
			delete(fields, out_alloc)
			return cerr
		}
		fields[0] = {path = cloned_prefix}
		plan.hints.projection = {shape = .Single, omit_absent = true, fields = fields}
		return nil
	}
	if split_idx == len(segs) - 1 && segs[split_idx].kind == .Child && len(segs[split_idx].selectors) > 1 {
		sels := segs[split_idx].selectors
		all_static := true
		for sel in sels {
			if _, ok := static_selector_step(sel); !ok {
				all_static = false
				break
			}
		}
		if all_static {
			fields := make([]query.Projection_Field, len(sels), out_alloc) or_return
			for sel, k in sels {
				p, perr := make([]tape.Step, len(prefix) + 1, out_alloc)
				if perr != nil {
					for j in 0 ..< k {
						delete(fields[j].path, out_alloc)
					}
					delete(fields, out_alloc)
					return perr
				}
				copy(p, prefix[:])
				p[len(prefix)], _ = static_selector_step(sel)
				fields[k] = {path = p}
			}
			plan.hints.projection = {shape = .Stream, omit_absent = true, fields = fields}
			return nil
		}
	}

	if segs[split_idx].kind != .Child || len(segs[split_idx].selectors) != 1 {
		return nil
	}
	split_sel := segs[split_idx].selectors[0]
	is_filter := split_sel.kind == .Filter && split_sel.filter != nil
	if split_sel.kind != .Wildcard && !is_filter {
		return nil
	}
	rest := segs[split_idx + 1:]
	pred := split_sel.filter if is_filter else nil
	if uses_root_ref(rest, pred, scratch) or_return {
		return nil
	}
	each_d := query.whole_demand(false, .Identity) if len(rest) == 0 else (collect_demand(pred, rest, .Whole, scratch, out_alloc) or_return)
	cloned_prefix, cerr := slice.clone(prefix[:], out_alloc)
	if cerr != nil {
		query.destroy_source_demand(&each_d)
		return cerr
	}
	plan.hints.split = {kind = .Stream, prefix = cloned_prefix, each_demand = each_d, has_each = is_filter || len(rest) > 0}
	return nil
}

@(private = "file")
uses_root_ref :: proc(segs: []Segment, expr: ^Expr, scratch: runtime.Allocator) -> (res: bool, err: runtime.Allocator_Error) {
	sstack := make([dynamic][]Segment, 0, 8, scratch) or_return
	estack := make([dynamic]^Expr, 0, 8, scratch) or_return
	if len(segs) > 0 {
		append(&sstack, segs) or_return
	}
	if expr != nil {
		append(&estack, expr) or_return
	}
	for len(sstack) > 0 || len(estack) > 0 {
		if len(sstack) > 0 {
			for seg in pop(&sstack) {
				for sel in seg.selectors {
					if sel.kind == .Filter && sel.filter != nil {
						append(&estack, sel.filter) or_return
					}
				}
			}
			continue
		}
		e := pop(&estack)
		if e == nil {
			continue
		}
		switch e.kind {
		case .Literal:
		case .Query:
			if e.query.kind == .Root {
				return true, nil
			}
			append(&sstack, e.query.segments) or_return
		case .Or, .And, .Compare:
			append(&estack, e.a) or_return
			append(&estack, e.b) or_return
		case .Not, .Paren:
			append(&estack, e.a) or_return
		case .Func:
			for arg in e.args {
				append(&estack, arg) or_return
			}
		}
	}
	return false, nil
}

// Composes `prog` with a downstream `out_need` for cross-language `~jsonpath(...)` embedding:
// pushes downstream `Demand_Path` suffixes through `prog`'s segments and inherits Hint 1 `Per_Element_Split`.
@(private)
compose_plan :: proc(prog: ^Program, out_need: query.Source_Demand, allocator: runtime.Allocator) -> (plan: query.Plan, ok: bool) {
	if prog == nil {
		return {}, false
	}
	scratch_buf: [4096]u8 = ---
	scratch_state := Compile_Scratch{buf = scratch_buf[:], backing = allocator}
	defer compile_scratch_destroy(&scratch_state)
	scratch := compile_scratch_allocator(&scratch_state)

	plan = query.Plan{allocator = allocator}
	done := false
	defer if !done {
		query.destroy_plan(&plan)
	}
	main_d, merr := collect_demand(nil, prog.root.segments, .Whole, scratch, allocator, out_need)
	if merr != nil {
		return {}, false
	}
	plan.main = main_d

	// Extract Hint 1 (`Per_Element_Split`) with composed `each_demand` so e.g. `SELECT id FROM ~jsonpath('$.orders[*]')`
	// inherits `Spine_Parallel` with `each=partial [.id]`.
	segs := prog.root.segments
	if len(segs) > 0 {
		prefix, split_idx, perr := collect_static_prefix(segs, scratch)
		if perr == nil && split_idx >= 0 && segs[split_idx].kind == .Child && len(segs[split_idx].selectors) == 1 {
			split_sel := segs[split_idx].selectors[0]
			rest := segs[split_idx + 1:]
			// Inherit Hint 1 `Per_Element_Split` ONLY for pure `$.prefix[*]` (no filter, no trailing segments)
			// so outer `Spine_Parallel` never bypasses JSONPath filters or nested steps.
			if split_sel.kind == .Wildcard && len(rest) == 0 {
				each_d, eerr := collect_demand(nil, nil, .Whole, scratch, allocator, out_need)
				if eerr == nil {
					cloned_prefix, cerr := slice.clone(prefix[:], allocator)
					if cerr == nil {
						plan.hints.split = {
							kind        = .Stream,
							prefix      = cloned_prefix,
							each_demand = each_d,
							has_each    = true,
						}
					} else {
						query.destroy_source_demand(&each_d)
					}
				}
			}
		}
	}

	done = true
	return plan, true
}

// Returns the exact static output prefix of `prog` when every segment is a single-selector child step
// (name, index, wildcard, or filter), enabling `check --filter` composition across `~jsonpath(...)`.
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
		switch sel.kind {
		case .Name:
			out[i] = tape.Name(sel.name)
		case .Index:
			if !fits_i32(sel.index) {
				return nil, false, nil
			}
			out[i] = tape.Index(int(sel.index))
		case .Wildcard, .Filter:
			out[i] = tape.All{}
		case .Slice:
			return nil, false, nil
		}
	}
	ok = true
	return out, true, nil
}
