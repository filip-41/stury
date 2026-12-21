package build

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Shared `#force_inline` record-framing and tree-member helpers for tree-backed and config formats
// (`toml`, `hcl`, `ini`, `dotenv`). Zero hot-path overhead: every callback is compile-time specialized.

// Frames one `.Concatenated` record spanning the whole text: waits for the final window under `pieces`,
// skips a leading UTF-8 BOM, and ends with 0 records on empty input.
@(require_results)
record_frame_concat :: #force_inline proc "contextless" (r: ^tape.Records) -> (lo, cut: u64, ok: bool) {
	if r.at == .Done {
		return 0, 0, false
	}
	if p := r.opts.pieces; p != nil && !p.last {
		r.at, r.pos = .Open, 0
		return 0, 0, false
	}
	n := u64(len(r.src))
	if r.pos >= n {
		r.at = .Done
		return 0, 0, false
	}
	lo = u64(spell.bom_length(r.src)) if r.pos == 0 else r.pos
	return lo, n, true
}

// Walks one `.Concatenated` whole-text record through `$walk_one`, falling back to `$walk_none` when the hook
// refuses the text so syntax faults take precedence over hook refusals.
@(require_results)
record_walk_concat :: #force_inline proc(
	r: ^tape.Records,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	$walk_one: proc "contextless" (r: ^tape.Records, h: ^H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
	$walk_none: proc "contextless" (r: ^tape.Records, h: ^hook.No_Hooks, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
) -> (walked: Record_Walk) {
	_, err, tol := walk_one(r, h, regs, allocator, ctx)
	if err == nil {
		walked.res = hook.walk_result(u64(len(r.src)), 0)
	} else if fault, is_fault := err.(tape.Fault); is_fault {
		r.err, r.at = fault, .Done
		return
	} else {
		return record_refusal_fallback(r, err, u64(len(r.src)), .After, allocator, ctx, walk_none)
	}
	walked.hi = u64(len(r.src))
	walked.tolerated = tol
	walked.ok = true
	r.pos, r.at = walked.hi, .After
	return
}

// Re-walks a non-fault refusal with `No_Hooks` to distinguish real syntax faults from hook refusals.
@(require_results)
record_refusal_fallback :: #force_inline proc(
	r: ^tape.Records,
	err: tape.Error,
	hi: u64,
	next_at: tape.Records_At,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	$walk_none: proc "contextless" (r: ^tape.Records, h: ^hook.No_Hooks, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
) -> (walked: Record_Walk) {
	none: hook.No_Hooks
	none_regs: hook.Regs
	if _, e, _ := walk_none(r, &none, &none_regs, allocator, ctx); e != nil {
		r.err, r.at = e, .Done
		return
	}
	walked.res = record_refusal(err)
	walked.hi = hi
	walked.ok = true
	r.pos, r.at = hi, next_at
	return
}

// Walks tree `nodes` in pre-order (root at index 0) counting non-scalar containers against `left`.
// Preconditions: `len(nodes) > 0` and `left > 0`. Returns `(at, true)` at the first container that exhausts `left`.
@(private = "file", require_results)
tree_steps_past :: #force_inline proc "contextless" (
	nodes: []$N,
	left: u64,
	$NIL: u32,
	$is_container: proc "contextless" (nd: ^N) -> bool,
) -> (at: u64, past: bool) #no_bounds_check {
	rem := left
	id := nodes[0].first
	for id != NIL {
		nd := &nodes[id]
		if is_container(nd) {
			rem -= 1
			if rem == 0 {
				return nd.value.lo, true
			}
			if nd.first != NIL {
				id = nd.first
				continue
			}
		}
		for id != 0 && nodes[id].next == NIL {
			id = nodes[id].parent
		}
		if id == 0 {
			break
		}
		id = nodes[id].next
	}
	return 0, false
}

// Resolves `path` from the root (index 0) of tree `t`, each `tape.Name` an object child and each `tape.Index`
// an array element, returning `NIL` when any step fails.
@(private = "file", require_results)
tree_path_node :: #force_inline proc "contextless" (
	t: ^$T,
	path: []tape.Step,
	$NIL: u32,
	$is_object: proc "contextless" (t: ^T, id: u32) -> bool,
	$is_array: proc "contextless" (t: ^T, id: u32) -> bool,
	$find_child: proc "contextless" (t: ^T, id: u32, name: string) -> u32,
) -> u32 #no_bounds_check {
	at := u32(0)
	for step in path {
		#partial switch s in step {
		case tape.Name:
			if !is_object(t, at) {
				return NIL
			}
			at = find_child(t, at, string(s))
		case tape.Index:
			if !is_array(t, at) {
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

// Consumes the root step against `steps` (must be initialized with `tape.read_steps(r.opts)`), checks `Budget.steps`
// across `t.nodes` when `r.path` is non-empty, resolves `r.path`, validates framing, and sets `member`.
@(require_results)
tree_members_select :: #force_inline proc "contextless" (
	r: ^tape.Records,
	t: ^$T,
	steps: ^u64,
	member: ^u32,
	$NIL: u32,
	$is_object: proc "contextless" (t: ^T, id: u32) -> bool,
	$is_array: proc "contextless" (t: ^T, id: u32) -> bool,
	$find_child: proc "contextless" (t: ^T, id: u32, name: string) -> u32,
) -> bool #no_bounds_check {
	steps^ -= 1
	if len(r.path) > 0 && r.opts.budget.steps != 0 {
		is_cont :: #force_inline proc "contextless" (nd: ^type_of(t.nodes[0])) -> bool {
			return nd.meta.kind != .Scalar
		}
		if at, past := tree_steps_past(t.nodes[:], steps^, NIL, is_cont); past {
			r.err, r.at = tape.Exceeded{at = at, kind = .Steps}, .Done
			return false
		}
	}
	at := tree_path_node(t, r.path, NIL, is_object, is_array, find_child)
	if at == NIL {
		r.at = .Done
		return false
	}
	want_ok := is_object(t, at) if r.framing == .Members else is_array(t, at)
	if !want_ok {
		r.err, r.at = tape.Bad_Option{"framing"}, .Done
		return false
	}
	member^ = t.nodes[at].first
	return true
}

// Finalizes a tree-based `.Members`/`.Elements` walk result: resolves `WALK_STOPPED` (step exhaustion under
// `LAX`, memory budget exhaustion when `local != nil`, else `WALK_NO_MEMORY`), updates `steps`, advances `member`,
// and updates `r.pos`/`r.at`.
@(require_results)
member_walk_finish :: #force_inline proc "contextless" (
	r: ^tape.Records,
	res: hook.Walk_Result,
	$LAX: bool,
	walk_steps: u64,
	steps: ^u64,
	local: ^hook.Memory_Budget,
	member: ^u32,
	next_member: u32,
) -> (walked: Record_Walk) {
	res := res
	if u8(res) == hook.WALK_STOPPED {
		when LAX {
			if walk_steps == 0 {
				r.err, r.at = tape.Exceeded{at = u64(res) >> 16, kind = .Steps}, .Done
				return
			}
		}
		if local != nil {
			if mem_err := hook.memory_budget_error(local, runtime.Allocator_Error.Out_Of_Memory); mem_err != runtime.Allocator_Error.Out_Of_Memory {
				r.err, r.at = mem_err, .Done
				return
			}
		}
		res = hook.walk_result(u64(res) >> 16, hook.WALK_NO_MEMORY)
	}
	when LAX {
		steps^ = walk_steps
	}
	walked.res, walked.hi, walked.ok = res, u64(res) >> 16, true
	if u8(res) != 0 {
		walked.hi = u64(len(r.src))
	}
	member^ = next_member
	r.pos, r.at = walked.hi, .After
	return
}

// Dispatches `records_validate` for a format's `Records` struct embedding `using records: tape.Records`.
@(require_results)
records_validate_tree :: #force_inline proc(
	r: ^$R,
	out: []tape.Record,
	format: ^tape.Format,
	rules: ^tape.Rules,
	caller: runtime.Allocator,
	$frame_fn: proc(r: ^R, allocator: runtime.Allocator) -> (u64, u64, bool),
	$walk_fn: proc(r: ^R, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> Record_Walk,
) -> int {
	frame :: #force_inline proc(base: ^tape.Records, a: runtime.Allocator) -> (u64, u64, bool) {
		return frame_fn(container_of(base, R, "records"), a)
	}
	walk :: #force_inline proc(base: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> Record_Walk {
		_, _, _ = lo, cut, alone
		return walk_fn(container_of(base, R, "records"), h, regs, a, ctx)
	}
	return records_validate(r, out, format, rules, caller, frame, walk)
}

// Dispatches `records_next` for a format's `Records` struct embedding `using records: tape.Records`.
@(require_results)
records_next_tree :: #force_inline proc(
	r: ^$R,
	out: []tape.Record,
	format: ^tape.Format,
	rules: ^tape.Rules,
	caller: runtime.Allocator,
	$frame_fn: proc(r: ^R, allocator: runtime.Allocator) -> (u64, u64, bool),
	$walk_fn: proc(r: ^R, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> Record_Walk,
) -> int {
	frame :: #force_inline proc(base: ^tape.Records, a: runtime.Allocator) -> (u64, u64, bool) {
		return frame_fn(container_of(base, R, "records"), a)
	}
	walk :: #force_inline proc(base: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> Record_Walk {
		_, _, _ = lo, cut, alone
		return walk_fn(container_of(base, R, "records"), h, regs, a, ctx)
	}
	return records_next(r, out, format, rules, caller, frame, walk)
}

// Dispatches `records_scan` for a format's `Records` struct embedding `using records: tape.Records`,
// marking `h.scattered` when `SCATTERED` is true and finalizing each document with `post_doc`.
@(require_results)
records_scan_tree :: #force_inline proc(
	r: ^$R,
	demand: ^tape.Demand,
	out: []tape.Record,
	docs: []tape.Document,
	format: ^tape.Format,
	rules: ^tape.Rules,
	read: tape.Read_Options,
	caller: runtime.Allocator,
	$SCATTERED: bool,
	$bound: proc "contextless" (src: []u8, depth: u64) -> u64,
	$frame_fn: proc(r: ^R, allocator: runtime.Allocator) -> (u64, u64, bool),
	$walk_fn: proc(r: ^R, h: ^Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> Record_Walk,
	$post_doc: proc "contextless" (doc: tape.Document, err: tape.Error) -> (tape.Document, tape.Error),
	held_bytes: proc "contextless" (r: ^tape.Records) -> u64 = nil,
) -> int {
	frame :: #force_inline proc(base: ^tape.Records, a: runtime.Allocator) -> (u64, u64, bool) {
		return frame_fn(container_of(base, R, "records"), a)
	}
	walk :: #force_inline proc(base: ^tape.Records, lo, cut: u64, alone: bool, h: ^Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> Record_Walk {
		_, _, _ = lo, cut, alone
		when SCATTERED {
			h.scattered = true
		}
		return walk_fn(container_of(base, R, "records"), h, regs, a, ctx)
	}
	n := records_scan(r, demand, out, docs, format, rules, read, caller, nil, bound, frame, walk, held_bytes = held_bytes)
	for &doc in docs[:n] {
		doc, _ = post_doc(doc, nil)
	}
	return n
}

// Frees the held parser tree on a tree-backed `Records` struct.
tree_records_close :: #force_inline proc(records: ^tape.Records, $R: typeid, $destroy_fn: proc(p: ^$P)) {
	r := (^R)(records)
	if r.held != nil {
		destroy_fn(r.held)
		free(r.held, r.tree_allocator)
		r.held = nil
	}
}

// Frames the next record of a tree-backed `Records` (`.Concatenated`, `.Members`, or `.Elements`).
@(require_results)
tree_record_frame :: #force_inline proc(
	r: ^$R,
	$NIL: u32,
	$members_open_fn: proc(r: ^R) -> bool,
	$key_token_fn: proc "contextless" (m: ^$N) -> tape.Token,
	$scalar_lo_fn: proc "contextless" (src: []u8, v: tape.Token) -> u64,
) -> (lo, cut: u64, ok: bool) #no_bounds_check {
	if r.framing == .Concatenated {
		return record_frame_concat(&r.records)
	}
	if r.at == .Done || (r.at == .Start && !members_open_fn(r)) {
		return
	}
	if r.member == NIL {
		r.at = .Done
		return
	}
	m := &r.held.tree.nodes[r.member]
	r.key = key_token_fn(m) if r.framing == .Members else {}
	lo = scalar_lo_fn(r.src, m.value) if m.meta.kind == .Scalar else m.value.lo
	return lo, u64(len(r.src)), true
}

// Allocates, initializes, parses, and selects the `.Members`/`.Elements` target container for a tree-backed `Records`.
// Cleans up partial allocations on init/parse failure to avoid double-frees or retained trees.
@(require_results)
tree_members_open :: #force_inline proc(
	r: ^$R,
	rules: ^tape.Rules,
	$NIL: u32,
	$P: typeid,
	$close_fn: proc(records: ^tape.Records),
	$init_fn: proc(r: ^R, p: ^P, tree_allocator: runtime.Allocator) -> bool,
	$parse_fn: proc(p: ^P) -> bool,
	$is_object: proc "contextless" (t: ^$T, id: u32) -> bool,
	$is_array: proc "contextless" (t: ^T, id: u32) -> bool,
	$find_child: proc "contextless" (t: ^T, id: u32, name: string) -> u32,
) -> bool {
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
	p, err := new(P, tree_allocator)
	if err != nil || p == nil {
		r.err, r.at = hook.memory_budget_error(&r.tree_budget, err if err != nil else .Out_Of_Memory), .Done
		return false
	}
	r.held = p
	if !init_fn(r, p, tree_allocator) {
		free(p, tree_allocator)
		r.held = nil
		r.err, r.at = hook.memory_budget_error(&r.tree_budget, runtime.Allocator_Error.Out_Of_Memory), .Done
		return false
	}
	if !parse_fn(p) {
		_, walk_err, _ := hook.walk_error(p.fail, rules)
		r.err, r.at = hook.memory_budget_error(&r.tree_budget, walk_err), .Done
		close_fn(&r.records)
		return false
	}
	return tree_members_select(&r.records, &p.tree, &r.steps, &r.member, NIL, is_object, is_array, find_child)
}

// Walks one `.Members`/`.Elements` node from a tree-backed `Records` with a peered `local` frame-stack budget.
@(require_results)
tree_member_walk :: #force_inline proc(
	r: ^$R,
	$LAX: bool,
	$INLINE_FRAMES: int,
	$F: typeid,
	$W: typeid,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	$stack_init: proc "contextless" (buf: []F, a: runtime.Allocator) -> $FS,
	$stack_destroy: proc(fs: ^FS),
	$scalar_end: proc "contextless" (src: []u8, v: tape.Token) -> u64,
	$frame_root: proc "contextless" (t: ^$T, id: u32, lo: u64) -> F,
	$give_fn: proc(w: ^W, hs: ^hook.Regs, tok: tape.Token) -> hook.Action,
	$enter_fn: proc(w: ^W, hs: ^hook.Regs, a: hook.Action, tok: tape.Token) -> (hook.Walk_Result, bool),
	$run_fn: proc(w: ^W, floor: int, hs: ^hook.Regs) -> (hook.Walk_Result, tape.Token),
) -> Record_Walk #no_bounds_check {
	context.allocator = allocator
	p := r.held
	id := r.member
	m := &p.tree.nodes[id]
	local: hook.Memory_Budget
	frames_alloc: runtime.Allocator
	if r.opts.budget.memory != 0 && r.tree_budget.limit != 0 {
		backing := r.opts.scratch if r.opts.scratch.procedure != nil else allocator
		local = {backing = backing, limit = r.opts.budget.memory, peer = &r.tree_budget}
		frames_alloc = hook.memory_budget(&local)
	} else {
		frames_alloc = hook.scratch(r.opts, allocator, &local)
	}
	frames_buf: [INLINE_FRAMES]F = ---
	frames := stack_init(frames_buf[:], frames_alloc)
	defer stack_destroy(&frames)
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	w := W{
		p      = p,
		hooks  = h,
		frames = &frames,
		levels = int(regs.c) + int(p.tree.deepest) + 1,
	}
	when .Rooms in C {
		w.rooms = hook.rooms_end(h)
	}
	when LAX {
		w.steps[0] = r.steps
	}
	hs := regs^
	res: hook.Walk_Result
	if m.meta.kind == .Scalar {
		end := scalar_end(p.src, m.value)
		res = hook.walk_result(end, 0)
		if give_fn(&w, &hs, m.value) == .Stop {
			res = hook.walk_result(end, hook.WALK_STOPPED)
		}
	} else {
		t := tape.Token{lo = m.value.lo, kind = m.value.kind, spelling = m.value.spelling}
		a := give_fn(&w, &hs, t)
		frames.data[0] = frame_root(&p.tree, id, t.lo)
		frames.len = 1
		if a != .Next {
			res, _ = enter_fn(&w, &hs, a, t)
		} else {
			res, _ = run_fn(&w, 0, &hs)
		}
	}
	regs^ = hs
	walk_steps := w.steps[0] when LAX else u64(0)
	return member_walk_finish(&r.records, res, LAX, walk_steps, &r.steps, &local, &r.member, p.tree.nodes[id].next)
}
