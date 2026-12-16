package hcl

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Framed record iteration over an HCL2 document:
// - `.Concatenated`: one record for the entire document (empty input yields 0 records).
// - `.Members`: each member of the root object (or container at `path`) with its key.
// - `.Elements` (with `path`): each element of the array at `path`.

Records :: struct {
	using records:  tape.Records,
	spec:           Spec,
	held:           ^Parser,
	member:         u32,
	steps:          u64,
	tree_allocator: runtime.Allocator,
	tree_budget:    hook.Memory_Budget,
}

records_open :: proc(src: []u8, framing := tape.Framing.Concatenated, spec := Spec.Hcl, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	r.spec, r.member, r.allocator = spec, NIL, context.allocator
	allowed := build.Framings{.Concatenated, .Members} if len(path) == 0 else build.Framings{.Concatenated, .Members, .Elements}
	_ = build.records_init_common(&r.records, src, framing, u8(spec), u8(max(Spec)), as(spec), opts, path, allowed, {.Concatenated}, records_close)
	return
}

@(private = "file")
records_close :: proc(records: ^tape.Records) {
	r := (^Records)(records)
	if r.held != nil {
		parser_destroy(r.held)
		free(r.held, r.tree_allocator)
		r.held = nil
	}
}

@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> (n: int) {
	if r.spec > max(Spec) {
		return 0
	}
	return records_validate_as(r, out, true, allocator) if r.opts.budget.steps != 0 else records_validate_as(r, out, false, allocator)
}

@(require_results)
records_find :: proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	if r.spec > max(Spec) {
		return 0
	}
	return records_find_as(r, path, out, answers, true, read, allocator) if r.opts.budget.steps != 0 else records_find_as(r, path, out, answers, false, read, allocator)
}

@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	if r.spec > max(Spec) {
		return 0
	}
	return records_scan_as(r, demand, out, docs, true, read, allocator) if r.opts.budget.steps != 0 else records_scan_as(r, demand, out, docs, false, read, allocator)
}

@(private = "file")
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $LAX: bool, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, .Hcl, LAX, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_validate_tree(r, out, &FORMATS[.Hcl], &RULES, caller, record_frame, walk)
}

@(private = "file")
records_find_as :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, .Hcl, LAX, h, regs, a, ctx, build.finder_key_skip_hook)
	}
	return build.records_find_tree(r, path, out, answers, &FORMATS[.Hcl], &RULES, read, caller, nil, record_frame, walk)
}

@(private = "file")
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, .Hcl, LAX, h, regs, a, ctx, build.scanner_key_skip_hook)
	}
	return build.records_scan_tree(r, demand, out, docs, &FORMATS[.Hcl], &RULES, read, caller, true, node_bound, record_frame, walk, spelled_present)
}

@(private = "file")
record_frame :: proc(r: ^Records, _: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
	if r.framing == .Concatenated {
		return build.record_frame_concat(&r.records)
	}
	if r.at == .Done || (r.at == .Start && !members_open(r)) {
		return
	}
	if r.member == NIL {
		r.at = .Done
		return
	}
	m := &r.held.tree.nodes[r.member]
	r.key = key_token(m) if r.framing == .Members else {}
	lo = m.value.lo
	if m.meta.kind == .Scalar {
		lo, _ = hcl_value_span(r.src, m.value)
	}
	return lo, u64(len(r.src)), true
}

@(private = "file")
members_open :: proc(r: ^Records) -> bool {
	when size_of(int) > size_of(u32) {
		if u64(len(r.src)) > u64(max(u32)) {
			r.err, r.at = runtime.Allocator_Error.Out_Of_Memory, .Done
			return false
		}
	}
	tree_allocator := hook.scratch(r.opts, r.allocator, &r.tree_budget)
	r.tree_allocator = tree_allocator
	context.allocator = tree_allocator
	r.at = .Open
	r.steps = tape.read_steps(r.opts)
	p, err := new(Parser, tree_allocator)
	if err != nil || p == nil {
		r.err, r.at = hook.memory_budget_error(&r.tree_budget, err if err != nil else .Out_Of_Memory), .Done
		return false
	}
	r.held = p
	if !parser_init(p, r.src, tape.read_depth(r.opts), u64(r.opts.budget.nodes), tree_allocator, pre_size = (r.opts.budget.memory == 0)) {
		r.err, r.at = hook.memory_budget_error(&r.tree_budget, runtime.Allocator_Error.Out_Of_Memory), .Done
		return false
	}
	if !parse_all(p, false) {
		_, walk_err, _ := hook.walk_error(p.fail, &RULES)
		r.err, r.at = hook.memory_budget_error(&r.tree_budget, walk_err), .Done
		return false
	}
	is_obj :: #force_inline proc "contextless" (t: ^Hcl_Tree, id: u32) -> bool { return t.nodes[id].meta.kind == .Object }
	is_arr :: #force_inline proc "contextless" (t: ^Hcl_Tree, id: u32) -> bool { return t.nodes[id].meta.kind == .Array }
	return build.tree_members_select(&r.records, &p.tree, &r.steps, &r.member, NIL, is_obj, is_arr, find_child_str)
}

@(private = "file")
record_walk :: proc(
	r: ^Records,
	$S: Spec,
	$LAX: bool,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (walked: build.Record_Walk) {
	if r.framing != .Concatenated {
		return member_walk(r, LAX, h, regs, allocator, on)
	}
	walk_one :: #force_inline proc "contextless" (rec: ^tape.Records, hh: ^H, rg: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(rec.src, S, LAX, rec.opts, hh, rg, a, c, on)
	}
	walk_none :: #force_inline proc "contextless" (rec: ^tape.Records, hh: ^hook.No_Hooks, rg: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(rec.src, S, LAX, rec.opts, hh, rg, a, c, hook.no_hook)
	}
	return build.record_walk_concat(&r.records, h, regs, allocator, ctx, walk_one, walk_none)
}

@(private = "file")
member_walk :: proc(
	r: ^Records,
	$LAX: bool,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (walked: build.Record_Walk) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	context.allocator = allocator
	p := r.held
	id := r.member
	m := &p.tree.nodes[id]
	local: hook.Memory_Budget
	frames_buf: [INLINE_WALK_FRAMES]Walk_Frame = ---
	frames := frame_stack_inline(frames_buf[:], hook.scratch(r.opts, allocator, &local))
	defer frame_stack_destroy(&frames)
	w := Walk(H, LAX, C){
		p      = p,
		hooks  = h,
		frames = &frames,
		levels = int(regs.c) + int(p.tree.deepest) + 1,
	}
	when LAX {
		w.steps[0] = r.steps
	}
	when .Rooms in C {
		w.rooms = hook.rooms_end(h)
	}
	hs := regs^
	res: hook.Walk_Result
	if m.meta.kind == .Scalar {
		_, end := hcl_value_span(p.src, m.value)
		res = hook.walk_result(end, 0)
		if give(&w, &hs, m.value, on) == .Stop {
			res = stopped(end)
		}
	} else {
		t := tape.Token{lo = m.value.lo, kind = m.value.kind, spelling = m.value.spelling}
		a := give(&w, &hs, t, on)
		if !frame_push(&frames, Walk_Frame{node = id, last = NIL, end = t.lo}) {
			w.failed = true
			res = stopped(t.lo)
		} else if a != .Next {
			res, _ = enter(&w, &hs, a, t, false, on)
		} else {
			res, _ = run(&w, 0, &hs, on)
		}
	}
	regs^ = hs
	spelled_into(&w)
	walk_steps := w.steps[0] when LAX else u64(0)
	return build.member_walk_finish(&r.records, res, LAX, walk_steps, &r.steps, &local, &r.member, p.tree.nodes[id].next)
}
