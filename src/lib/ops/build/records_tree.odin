package build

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
		none: hook.No_Hooks
		none_regs: hook.Regs
		if _, e, _ := walk_none(r, &none, &none_regs, allocator, ctx); e != nil {
			r.err, r.at = e, .Done
			return
		}
		walked.res = record_refusal(err)
	}
	walked.hi = u64(len(r.src))
	walked.tolerated = tol
	walked.ok = true
	r.pos, r.at = walked.hi, .After
	return
}

// Walks tree `nodes` in pre-order (root at index 0) counting non-scalar containers against `left`.
// Returns `(at, true)` at the first container that exhausts `left`, or `(0, false)` when every container fits.
@(require_results)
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
@(require_results)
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

// Consumes the root step against `steps`, checks `Budget.steps` across `t.nodes` when `r.path` is non-empty,
// resolves `r.path`, validates the target container kind against `r.framing`, and sets `member`.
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
	if steps^ == 0 {
		r.err, r.at = tape.Exceeded{kind = .Steps}, .Done
		return false
	}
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

// Dispatches `records_find` for a format's `Records` struct embedding `using records: tape.Records`.
@(require_results)
records_find_tree :: #force_inline proc(
	r: ^$R,
	path: []tape.Step,
	out: []tape.Record,
	answers: []tape.Span_Answer,
	format: ^tape.Format,
	rules: ^tape.Rules,
	read: tape.Read_Options,
	caller: runtime.Allocator,
	respell: proc "contextless" (src: []u8, lo, hi: u64) -> u16,
	$frame_fn: proc(r: ^R, allocator: runtime.Allocator) -> (u64, u64, bool),
	$walk_fn: proc(r: ^R, h: ^Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> Record_Walk,
) -> int {
	frame :: #force_inline proc(base: ^tape.Records, a: runtime.Allocator) -> (u64, u64, bool) {
		return frame_fn(container_of(base, R, "records"), a)
	}
	walk :: #force_inline proc(base: ^tape.Records, lo, cut: u64, alone: bool, h: ^Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> Record_Walk {
		_, _, _ = lo, cut, alone
		return walk_fn(container_of(base, R, "records"), h, regs, a, ctx)
	}
	return records_find(r, path, out, answers, format, rules, read, caller, respell, nil, frame, walk)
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
	n := records_scan(r, demand, out, docs, format, rules, read, caller, nil, bound, frame, walk)
	for &doc in docs[:n] {
		doc, _ = post_doc(doc, nil)
	}
	return n
}
