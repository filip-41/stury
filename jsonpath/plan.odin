package jsonpath

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/query"

// Query planning for compiled RFC 9535 JSONPath programs:
// exact `query.Demand_Path` extraction into `prog.plan.main` and `static_paths` for `check --filter`.

@(private = "file")
MAX_PLAN_DEPTH :: 32
@(private = "file")
MAX_PLAN_RAW_PATHS :: query.MAX_DEMAND_PATHS * 4

@(private = "file")
Seg_Work :: struct {
	segs:      []Segment,
	seg_idx:   int,
	prefix:    []tape.Step,
	end_grain: tape.Grain,
	root_only: bool,
	is_tail:   bool,
}

@(private = "file")
Expr_Work :: struct {
	expr:       ^Expr,
	at_prefix:  []tape.Step,
	need_grain: tape.Grain,
	root_only:  bool,
}

@(private = "file")
Demand_Collector :: struct {
	scratch:      runtime.Allocator,
	paths:        [dynamic]query.Demand_Path,
	suffixes:     []query.Demand_Path,
	seg_work:     [dynamic]Seg_Work,
	expr_work:    [dynamic]Expr_Work,
	err:          runtime.Allocator_Error,
	whole_reason: query.Whole_Reason,
	tail_none:    bool,
	whole:        bool,
	truncated:    bool,
}

@(private)
build_plan :: proc(prog: ^Program, scratch: runtime.Allocator) -> runtime.Allocator_Error {
	plan := query.Plan{allocator = prog.backing}
	ok := false
	defer if !ok {
		query.destroy_plan(&plan)
	}
	plan.main = collect_demand(nil, prog.root.segments, .Whole, scratch, prog.backing) or_return
	extract_hints(prog, &plan, scratch, prog.backing) or_return
	prog.plan = plan
	ok = true
	return nil
}

// Extracts deduplicated static root-access paths from `prog` for `check --filter`, without collapsing
// on whole-document cost rules or subsumption (so `$[*]`, `$[?@.typo == 1]`, and wide projections are preserved).
// Caller frees the returned slice with `query.destroy_demand_paths(paths, allocator)`.
@(require_results)
static_paths :: proc(prog: ^Program, allocator := context.allocator, truncated: ^bool = nil) -> (paths: []query.Demand_Path, err: runtime.Allocator_Error) {
	if truncated != nil {
		truncated^ = false
	}
	if prog == nil || len(prog.root.segments) == 0 {
		return nil, nil
	}
	scratch_buf: [4096]u8 = ---
	scratch_state := Compile_Scratch{buf = scratch_buf[:], backing = allocator}
	defer compile_scratch_destroy(&scratch_state)
	scratch := compile_scratch_allocator(&scratch_state)

	c := Demand_Collector {
		scratch   = scratch,
		paths     = make([dynamic]query.Demand_Path, 0, 16, scratch) or_return,
		seg_work  = make([dynamic]Seg_Work, 0, 16, scratch) or_return,
		expr_work = make([dynamic]Expr_Work, 0, 16, scratch) or_return,
	}
	push_work(&c, &c.seg_work, Seg_Work{segs = prog.root.segments, end_grain = .Whole})
	for c.err == nil && (len(c.seg_work) > 0 || len(c.expr_work) > 0) {
		if len(c.seg_work) > 0 {
			process_static_seg(&c, pop(&c.seg_work))
		} else {
			process_expr_work(&c, pop(&c.expr_work))
		}
	}
	if c.err != nil {
		return nil, c.err
	}
	if truncated != nil {
		truncated^ = c.truncated
	}
	if len(c.paths) == 0 {
		return nil, nil
	}
	// Deduplicate exact step sequences without subsumption so filter-body paths like `[All{}, Name("typo")]` survive.
	kept := make([dynamic]query.Demand_Path, 0, len(c.paths), scratch) or_return
	for p in c.paths {
		if len(p.steps) == 0 {
			continue
		}
		dup := false
		for k in kept {
			if tape.steps_equal(k.steps, p.steps) {
				dup = true
				break
			}
		}
		if !dup {
			append(&kept, p) or_return
		}
	}
	if len(kept) == 0 {
		return nil, nil
	}
	out := make([]query.Demand_Path, len(kept), allocator) or_return
	for p, i in kept {
		cloned, cerr := slice.clone(p.steps, allocator)
		if cerr != nil {
			for j in 0 ..< i {
				delete(out[j].steps, allocator)
			}
			delete(out, allocator)
			return nil, cerr
		}
		out[i] = {steps = cloned, grain = p.grain}
	}
	return out, nil
}

@(private = "file")
emit_static_path :: proc(c: ^Demand_Collector, steps: []tape.Step) {
	if c.err != nil || len(steps) == 0 {
		return
	}
	if len(c.paths) >= MAX_PLAN_RAW_PATHS {
		c.truncated = true
		return
	}
	if _, err := append(&c.paths, query.Demand_Path{steps = steps, grain = .Whole}); err != nil {
		c.err = err
	}
}

@(private = "file")
process_static_seg :: proc(c: ^Demand_Collector, w: Seg_Work) {
	if w.seg_idx >= len(w.segs) {
		if !w.root_only {
			emit_static_path(c, w.prefix)
		}
		return
	}
	seg := w.segs[w.seg_idx]
	if seg.kind == .Descendant {
		if !w.root_only {
			emit_static_path(c, w.prefix)
		}
		for s in w.segs[w.seg_idx:] {
			for sel in s.selectors {
				if sel.kind == .Filter && sel.filter != nil {
					push_work(c, &c.expr_work, Expr_Work{expr = sel.filter, need_grain = .Exists, root_only = true})
				}
			}
		}
		return
	}
	for sel in seg.selectors {
		if c.err != nil {
			return
		}
		if sel.kind == .Slice && sel.has_step && sel.step == 0 {
			if !w.root_only {
				emit_static_path(c, w.prefix)
			}
			continue
		}
		if w.root_only {
			if sel.kind == .Filter && sel.filter != nil {
				push_work(c, &c.expr_work, Expr_Work{expr = sel.filter, need_grain = .Exists, root_only = true})
			}
			push_work(c, &c.seg_work, Seg_Work{segs = w.segs, seg_idx = w.seg_idx + 1, root_only = true})
			continue
		}
		step: tape.Step = tape.All{}
		switch sel.kind {
		case .Name:
			step = tape.Name(sel.name)
		case .Index:
			if fits_i32(sel.index) {
				step = tape.Index(int(sel.index))
			} else if sel.index < 0 {
				step = tape.Index(-1)
			} else {
				step = tape.Index(int(max(i32)))
			}
		case .Wildcard, .Filter:
			step = tape.All{}
		case .Slice:
			lo := i32(sel.start) if (sel.has_start && fits_i32(sel.start)) else i32(0)
			hi := Maybe(i32)(i32(sel.end)) if (sel.has_end && fits_i32(sel.end)) else nil
			step = tape.Slice{lo = lo, hi = hi}
		}
		if len(w.prefix) + 1 > MAX_PLAN_DEPTH {
			c.truncated = true
			emit_static_path(c, w.prefix)
			continue
		}
		next_p, ok := append_step(c, w.prefix, step)
		if !ok {
			return
		}
		if sel.kind == .Filter && sel.filter != nil {
			push_work(c, &c.expr_work, Expr_Work{expr = sel.filter, at_prefix = next_p, need_grain = .Exists})
		}
		push_work(c, &c.seg_work, Seg_Work{segs = w.segs, seg_idx = w.seg_idx + 1, prefix = next_p, end_grain = w.end_grain, is_tail = w.is_tail})
	}
}

// Collects `query.Source_Demand` for optional `@`-relative `pred` combined with `segs` and optional downstream `out_need`.
@(private)
collect_demand :: proc(
	pred: ^Expr,
	segs: []Segment,
	end_grain: tape.Grain,
	scratch, out_alloc: runtime.Allocator,
	out_need := query.Source_Demand{mode = .Whole},
) -> (res: query.Source_Demand, err: runtime.Allocator_Error) {
	c := Demand_Collector {
		scratch   = scratch,
		paths     = make([dynamic]query.Demand_Path, 0, 16, scratch) or_return,
		suffixes  = out_need.paths if out_need.mode == .Partial else nil,
		tail_none = out_need.mode == .None,
		seg_work  = make([dynamic]Seg_Work, 0, 16, scratch) or_return,
		expr_work = make([dynamic]Expr_Work, 0, 16, scratch) or_return,
	}
	if pred != nil {
		push_work(&c, &c.expr_work, Expr_Work{expr = pred, need_grain = .Exists})
	}
	push_work(&c, &c.seg_work, Seg_Work{segs = segs, end_grain = end_grain, is_tail = true})
	for !c.whole && c.err == nil && (len(c.seg_work) > 0 || len(c.expr_work) > 0) {
		if len(c.seg_work) > 0 {
			process_seg_work(&c, pop(&c.seg_work))
		} else {
			process_expr_work(&c, pop(&c.expr_work))
		}
	}
	if c.err != nil {
		return {}, c.err
	}
	if c.whole {
		return query.whole_demand(out_need.facts, c.whole_reason if c.whole_reason != .None else .Identity), nil
	}
	return query.finalize_source_demand(c.paths[:], out_need.facts, out_alloc), nil
}

@(private = "file")
push_work :: #force_inline proc(c: ^Demand_Collector, dst: ^[dynamic]$T, w: T) {
	if c.err == nil && !c.whole {
		if _, err := append(dst, w); err != nil {
			c.err = err
		}
	}
}

@(private = "file")
emit_path :: proc(c: ^Demand_Collector, steps: []tape.Step, grain: tape.Grain) {
	if c.whole || c.err != nil {
		return
	}
	if len(steps) == 0 && grain == .Whole {
		c.whole, c.whole_reason = true, .Identity
		return
	}
	if len(c.paths) >= MAX_PLAN_RAW_PATHS {
		c.whole, c.whole_reason = true, .Too_Wide
		return
	}
	if _, err := append(&c.paths, query.Demand_Path{steps = steps, grain = grain}); err != nil {
		c.err = err
	}
}

@(private = "file")
append_step :: proc(c: ^Demand_Collector, prefix: []tape.Step, step: tape.Step) -> ([]tape.Step, bool) {
	if c.err != nil {
		return nil, false
	}
	if len(prefix) + 1 > MAX_PLAN_DEPTH {
		c.whole, c.whole_reason = true, .Analysis_Cap
		return nil, false
	}
	out, err := make([]tape.Step, len(prefix) + 1, c.scratch)
	if err != nil {
		c.err = err
		return nil, false
	}
	copy(out, prefix)
	out[len(prefix)] = step
	return out, true
}

@(private)
fits_i32 :: #force_inline proc "contextless" (v: i64) -> bool {
	return v >= i64(min(i32)) && v <= i64(max(i32))
}

@(private = "file")
process_seg_work :: proc(c: ^Demand_Collector, w: Seg_Work) {
	if w.seg_idx >= len(w.segs) {
		if !w.root_only {
			if w.is_tail && len(c.suffixes) > 0 {
				for suf in c.suffixes {
					if c.whole || c.err != nil {
						return
					}
					if len(w.prefix) + len(suf.steps) > MAX_PLAN_DEPTH {
						c.whole, c.whole_reason = true, .Analysis_Cap
						return
					}
					comb, cerr := make([]tape.Step, len(w.prefix) + len(suf.steps), c.scratch)
					if cerr != nil {
						c.err = cerr
						return
					}
					copy(comb, w.prefix)
					copy(comb[len(w.prefix):], suf.steps)
					emit_path(c, comb, suf.grain)
				}
			} else if w.is_tail && c.tail_none {
				emit_path(c, w.prefix, .Exists)
			} else {
				emit_path(c, w.prefix, w.end_grain)
			}
		}
		return
	}
	seg := w.segs[w.seg_idx]
	if seg.kind == .Descendant {
		if !w.root_only {
			if len(w.prefix) == 0 {
				c.whole, c.whole_reason = true, .Whole_Op
				return
			}
			emit_path(c, w.prefix, .Whole)
		}
		for s in w.segs[w.seg_idx:] {
			for sel in s.selectors {
				if sel.kind == .Filter && sel.filter != nil {
					push_work(c, &c.expr_work, Expr_Work{expr = sel.filter, need_grain = .Exists, root_only = true})
				}
			}
		}
		return
	}

	for sel in seg.selectors {
		if c.whole || c.err != nil {
			return
		}
		if sel.kind == .Slice && sel.has_step && sel.step == 0 {
			if !w.root_only {
				emit_path(c, w.prefix, .Exists)
			}
			continue
		}
		if w.root_only {
			if sel.kind == .Filter && sel.filter != nil {
				push_work(c, &c.expr_work, Expr_Work{expr = sel.filter, need_grain = .Exists, root_only = true})
			}
			push_work(c, &c.seg_work, Seg_Work{segs = w.segs, seg_idx = w.seg_idx + 1, root_only = true})
			continue
		}
		step: tape.Step = tape.All{}
		switch sel.kind {
		case .Name:
			step = tape.Name(sel.name)
		case .Index:
			if sel.index < 0 {
				emit_path(c, w.prefix, .Keys)
			}
			if fits_i32(sel.index) {
				step = tape.Index(int(sel.index))
			}
		case .Wildcard, .Filter:
		case .Slice:
			emit_path(c, w.prefix, .Keys)
			step_val := sel.step if sel.has_step else i64(1)
			if step_val > 0 && (!sel.has_start || fits_i32(sel.start)) && (!sel.has_end || fits_i32(sel.end)) {
				step = tape.Slice{lo = i32(sel.start) if sel.has_start else 0, hi = i32(sel.end) if sel.has_end else nil}
			}
		}
		next_p, ok := append_step(c, w.prefix, step)
		if !ok {
			return
		}
		if sel.kind == .Filter && sel.filter != nil {
			push_work(c, &c.expr_work, Expr_Work{expr = sel.filter, at_prefix = next_p, need_grain = .Exists})
		}
		push_work(c, &c.seg_work, Seg_Work{segs = w.segs, seg_idx = w.seg_idx + 1, prefix = next_p, end_grain = w.end_grain, is_tail = w.is_tail})
	}
}

@(private = "file")
process_expr_work :: proc(c: ^Demand_Collector, ew: Expr_Work) {
	e := ew.expr
	if e == nil || c.err != nil {
		return
	}
	switch e.kind {
	case .Literal:
	case .Or, .And:
		push_work(c, &c.expr_work, Expr_Work{expr = e.a, at_prefix = ew.at_prefix, need_grain = .Exists, root_only = ew.root_only})
		push_work(c, &c.expr_work, Expr_Work{expr = e.b, at_prefix = ew.at_prefix, need_grain = .Exists, root_only = ew.root_only})
	case .Not, .Paren:
		push_work(c, &c.expr_work, Expr_Work{expr = e.a, at_prefix = ew.at_prefix, need_grain = .Exists, root_only = ew.root_only})
	case .Compare:
		g := tape.Grain.Whole if (e.op != .Lt && e.op != .Gt && e.a.kind != .Literal && e.b.kind != .Literal) else .Exists
		push_work(c, &c.expr_work, Expr_Work{expr = e.a, at_prefix = ew.at_prefix, need_grain = g, root_only = ew.root_only})
		push_work(c, &c.expr_work, Expr_Work{expr = e.b, at_prefix = ew.at_prefix, need_grain = g, root_only = ew.root_only})
	case .Query:
		is_root := e.query.kind == .Root
		push_work(c, &c.seg_work, Seg_Work{
			segs      = e.query.segments,
			prefix    = nil if (is_root || ew.root_only) else ew.at_prefix,
			end_grain = ew.need_grain,
			root_only = !is_root && ew.root_only,
		})
	case .Func:
		switch e.func {
		case .Length:
			push_work(c, &c.expr_work, Expr_Work{expr = e.args[0], at_prefix = ew.at_prefix, need_grain = .Keys, root_only = ew.root_only})
		case .Count:
			push_work(c, &c.expr_work, Expr_Work{expr = e.args[0], at_prefix = ew.at_prefix, need_grain = .Exists, root_only = ew.root_only})
		case .Match, .Search:
			push_work(c, &c.expr_work, Expr_Work{expr = e.args[0], at_prefix = ew.at_prefix, need_grain = .Exists, root_only = ew.root_only})
			push_work(c, &c.expr_work, Expr_Work{expr = e.args[1], at_prefix = ew.at_prefix, need_grain = .Exists, root_only = ew.root_only})
		case .Value:
			push_work(c, &c.expr_work, Expr_Work{expr = e.args[0], at_prefix = ew.at_prefix, need_grain = ew.need_grain, root_only = ew.root_only})
		}
	}
}
