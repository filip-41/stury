package hcl

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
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
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Hcl:
		return records_validate_as(r, out, .Hcl, true, allocator) if lax else records_validate_as(r, out, .Hcl, false, allocator)
	}
	return
}

@(require_results)
records_find :: proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Hcl:
		return records_find_as(r, path, out, answers, .Hcl, true, read, allocator) if lax else records_find_as(r, path, out, answers, .Hcl, false, read, allocator)
	}
	return
}

@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Hcl:
		return records_scan_as(r, demand, out, docs, .Hcl, true, read, allocator) if lax else records_scan_as(r, demand, out, docs, .Hcl, false, read, allocator)
	}
	return
}

@(private = "file")
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^tape.Records, _: runtime.Allocator) -> (u64, u64, bool) {
		return record_frame(container_of(r, Records, "records"))
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		_, _, _ = lo, cut, alone
		return record_walk(container_of(r, Records, "records"), S, LAX, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_validate(r, out, &FORMATS[S], &RULES, caller, frame, walk)
}

@(private = "file")
records_find_as :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^tape.Records, _: runtime.Allocator) -> (u64, u64, bool) {
		return record_frame(container_of(r, Records, "records"))
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		_, _, _ = lo, cut, alone
		return record_walk(container_of(r, Records, "records"), S, LAX, h, regs, a, ctx, build.finder_key_skip_hook)
	}
	return build.records_find(r, path, out, answers, &FORMATS[S], &RULES, read, caller, nil, nil, frame, walk)
}

@(private = "file")
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^tape.Records, _: runtime.Allocator) -> (u64, u64, bool) {
		return record_frame(container_of(r, Records, "records"))
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		_, _, _ = lo, cut, alone
		h.scattered = true
		return record_walk(container_of(r, Records, "records"), S, LAX, h, regs, a, ctx, build.scanner_key_skip_hook)
	}
	n := build.records_scan(r, demand, out, docs, &FORMATS[S], &RULES, read, caller, nil, node_bound, frame, walk)
	for &doc in docs[:n] {
		doc, _ = spelled_present(doc, nil)
	}
	return n
}

@(private = "file")
record_frame :: proc(r: ^Records) -> (lo, cut: u64, ok: bool) {
	n := u64(len(r.src))
	if r.at == .Done {
		return
	}
	if r.framing == .Concatenated {
		if p := r.opts.pieces; p != nil && !p.last {
			r.at, r.pos = .Open, 0
			return
		}
		if r.pos >= n {
			r.at = .Done
			return
		}
		bom := u64(spell.bom_length(r.src))
		start := r.pos if r.pos >= bom else bom
		return start, n, true
	}
	if r.at == .Start && !members_open(r) {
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
	return lo, n, true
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
	r.steps -= 1
	if r.steps == 0 {
		r.err, r.at = tape.Exceeded{kind = .Steps}, .Done
		return false
	}
	if len(r.path) > 0 && r.opts.budget.steps != 0 {
		if at, past := steps_past(&p.tree, r.steps); past {
			r.err, r.at = tape.Exceeded{at = at, kind = .Steps}, .Done
			return false
		}
	}
	at := path_node(&p.tree, r.path)
	want_kind := Node_Kind.Object if r.framing == .Members else Node_Kind.Array
	if at == NIL || p.tree.nodes[at].meta.kind != want_kind {
		if at != NIL {
			r.err = tape.Bad_Option{"framing"}
		}
		r.at = .Done
		return false
	}
	r.member = p.tree.nodes[at].first
	return true
}

@(private = "file")
steps_past :: proc "contextless" (t: ^Hcl_Tree, left: u64) -> (at: u64, past: bool) #no_bounds_check {
	rem := left
	id := t.nodes[0].first
	for id != NIL {
		nd := &t.nodes[id]
		if nd.meta.kind != .Scalar {
			rem -= 1
			if rem == 0 {
				return nd.value.lo, true
			}
			if nd.first != NIL {
				id = nd.first
				continue
			}
		}
		for id != 0 && t.nodes[id].next == NIL {
			id = t.nodes[id].parent
		}
		if id == 0 {
			break
		}
		id = t.nodes[id].next
	}
	return 0, false
}

@(private = "file")
path_node :: proc(t: ^Hcl_Tree, path: []tape.Step) -> u32 #no_bounds_check {
	at := u32(0)
	for step in path {
		#partial switch s in step {
		case tape.Name:
			if t.nodes[at].meta.kind != .Object {
				return NIL
			}
			at = find_child_str(t, at, string(s))
		case tape.Index:
			if t.nodes[at].meta.kind != .Array {
				return NIL
			}
			at = t.nodes[at].first
			for i := 0; i < int(s) && at != NIL; i += 1 {
				at = t.nodes[at].next
			}
		}
		if at == NIL {
			return NIL
		}
	}
	return at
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
	_, err, _ := walk_text(r.src, S, LAX, r.opts, h, regs, allocator, ctx, on)
	if err == nil {
		walked.res = hook.walk_result(u64(len(r.src)), 0)
	} else if fault, is_fault := err.(tape.Fault); is_fault {
		r.err, r.at = fault, .Done
		return
	} else {
		none: hook.No_Hooks
		none_regs: hook.Regs
		if _, e, _ := walk_text(r.src, S, LAX, r.opts, &none, &none_regs, allocator, ctx, hook.no_hook); e != nil {
			r.err, r.at = e, .Done
			return
		}
		walked.res = record_refusal(err)
	}
	walked.hi, walked.ok = u64(len(r.src)), true
	r.pos, r.at = walked.hi, .After
	return
}

@(private = "file")
record_refusal :: proc "contextless" (err: tape.Error) -> hook.Walk_Result {
	#partial switch e in err {
	case tape.Exceeded:
		#partial switch e.kind {
		case .Depth:
			return hook.walk_result(e.at, hook.WALK_TOO_DEEP)
		case .Steps:
			return hook.walk_result(e.at, hook.WALK_STEPS)
		case .Nodes:
			return hook.walk_result(e.at, hook.WALK_NODES)
		}
	}
	return hook.walk_result(0, hook.WALK_NO_MEMORY)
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
	if u8(res) == hook.WALK_STOPPED {
		when LAX {
			if w.steps[0] == 0 {
				r.err, r.at = tape.Exceeded{at = u64(res) >> 16, kind = .Steps}, .Done
				return
			}
		}
		if mem_err := hook.memory_budget_error(&local, runtime.Allocator_Error.Out_Of_Memory); mem_err != runtime.Allocator_Error.Out_Of_Memory {
			r.err, r.at = mem_err, .Done
			return
		}
		res = hook.walk_result(u64(res) >> 16, hook.WALK_NO_MEMORY)
	}
	when LAX {
		r.steps = w.steps[0]
	}
	walked.res, walked.hi, walked.ok = res, u64(res) >> 16, true
	if u8(res) != 0 {
		walked.hi = u64(len(r.src))
	}
	r.member = p.tree.nodes[id].next
	r.pos, r.at = walked.hi, .After
	return
}
