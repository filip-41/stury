// Iterative in-memory validation and token-tape emission (`validate`, `val_run_judged`, `emit_node`)
// over compiled `Type_Plan` values, enforcing depth/budgets, applicators, and write refusals.
package model

import "base:runtime"
import "core:encoding/uuid"
import "core:math"
import "core:reflect"
import "core:sort"
import "core:strconv"
import "core:strings"
import "core:time"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/rules"

@(require_results)
validate :: proc(m: ^Model($T), v: ^T, sink: ^Sink = nil, opts := Load_Opts{}, allocator := context.allocator) -> Error {
	if m == nil || v == nil || len(m.plan.nodes) == 0 { return Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	return validate_inner(&m.plan, m.judging, rawptr(v), sink, opts, nil, allocator)
}

@(private)
Omit_Pred :: proc(ctx: rawptr, si: ^Struct_Info, fi: int, struct_ptr: rawptr) -> bool
@(private)
Omit_Hook :: struct { fn: Omit_Pred, ctx: rawptr }

// `validate_inner` stays within its own 4 KiB inline stack room (matching `Walk_Frame` stack depth without
// forcing an extra stack probe per call) while `w.vals` keeps a 16 KiB reusable arena block.
@(private = "file")
VALIDATE_SCRATCH_ROOM :: 4 << 10

@(private)
validate_inner :: proc(plan: ^Type_Plan, judging: ^Applied, val_ptr: rawptr, sink: ^Sink, opts: Load_Opts, omit: ^Omit_Hook, allocator: runtime.Allocator) -> Error {
	policy, ok := resolve_dups(opts.dups, nil)
	if !ok { return Model_Error{kind = .Bad_Option, want = {text = "dups"}} }
	sc: Scratch_Scope; scratch_begin(&sc, opts, allocator); defer scratch_end(&sc)
	room: [VALIDATE_SCRATCH_ROOM]u8 = ---; spill: regex.Spill_Arena = ---; regex.spill_arena_init(&spill, room[:], sc.scratch)
	scratch := regex.spill_allocator(&spill)
	from := len(sink.entries) if sink != nil else 0

	w := Walk_State{mode = .Validate, track_steps = true, plan = plan, judging = judging, validators = opts.validators, policy = policy, sink = sink, omit = omit, allocator = sc.out, scratch = scratch}
	rerr: regex.Error; w.re_scratch, rerr = regex.scratch_make(scratch)
	if rerr.kind != .None { return scratch_oom_error(&sc) }
	defer regex.scratch_destroy(&w.re_scratch)
	budget_init(&w.budget, opts.budget); w.steps.allocator = scratch; report_init(&w.rep, scratch); defer report_destroy(&w.rep)
	walk_loop(&w, plan.root, val_ptr, (^write.Token_Tape)(nil), write.token_tape_take)
	if sink != nil { order_sink(sink, from) }
	if w.budget.exceeded.kind != .None { error_destroy(w.first, sc.out); return tape.Error(w.budget.exceeded) }
	if w.oom { error_destroy(w.first, sc.out); return scratch_oom_error(&sc) }
	return w.first if w.first.kind != .None else nil
}

@(private)
emit_node :: proc(plan: ^Type_Plan, tt: ^write.Token_Tape, root_idx: i32, root_ptr: rawptr, omit: ^Omit_Hook, sink: ^Sink, allocator, scratch: runtime.Allocator, silent := false, redact := false, redact_mask := "", redact_paths: []string = nil) -> Error {
	return emit_node_to(plan, tt, write.token_tape_take, root_idx, root_ptr, omit, sink, allocator, scratch, silent, redact, redact_mask, redact_paths)
}

@(private)
emit_node_to :: proc(
	plan: ^Type_Plan, tok_ctx: ^$W, $take: proc(w: ^W, kind: write.Token_Kind, text: string) -> write.Error,
	root_idx: i32, root_ptr: rawptr, omit: ^Omit_Hook, sink: ^Sink, allocator, scratch: runtime.Allocator,
	silent := false, redact := false, redact_mask := "", redact_paths: []string = nil,
) -> Error {
	w := Walk_State{mode = .Emit, track_steps = sink != nil || len(redact_paths) > 0 || plan_has_capture(plan), plan = plan, sink = sink, omit = omit, silent = silent, redact = redact, redact_mask = resolve_redact_mask(redact_mask), redact_paths = redact_paths, allocator = allocator, scratch = scratch}
	budget_init(&w.budget, {}); w.steps.allocator = scratch
	walk_loop(&w, root_idx, root_ptr, tok_ctx, take)
	if w.budget.exceeded.kind != .None { error_destroy(w.first, allocator); return tape.Error(w.budget.exceeded) }
	if w.oom { error_destroy(w.first, allocator); return runtime.Allocator_Error.Out_Of_Memory }
	if w.write_err != nil { error_destroy(w.first, allocator); return w.write_err }
	return w.first if w.first.kind != .None else nil
}

// Whether a struct of `plan` takes unknown members into a map, whose duplicate-key failure names a path even on a dump with no sink.
@(private)
plan_has_capture :: proc "contextless" (plan: ^Type_Plan) -> bool {
	for &si in plan.structs { if si.capture_idx >= 0 { return true } }
	return false
}

@(private)
Walk_Mode :: enum u8 { Validate, Emit }

@(private)
Walk_State :: struct {
	mode:               Walk_Mode,
	plan:               ^Type_Plan,
	judging:            ^Applied,
	validators:         ^Validator_Registry,
	policy:             tape.Duplicates,
	sink:               ^Sink,
	omit:               ^Omit_Hook,
	first:              Model_Error,
	oom, silent, redact: bool,
	redact_mask:        string,
	redact_paths:       []string,
	secret_depth:       int,
	write_err:          write.Error,
	fail_count:         u64,
	budget:             Budget_Tracker,
	steps:              [dynamic]tape.Step,
	track_steps:        bool,
	vals:               runtime.Arena,
	rep:                Report,
	re_scratch:         regex.Scratch,
	allocator, scratch: runtime.Allocator,
}

@(private)
walk_fail :: proc(w: ^Walk_State, kind: Error_Kind, operand := "", want := Want{}) -> bool {
	w.fail_count += 1
	if w.mode == .Emit && w.sink == nil && kind != .Duplicate_Key { if w.first.kind == .None { w.first = {kind = kind, want = want} }; return false }
	return record_failure(w.sink, &w.first, &w.oom, w.allocator, kind, 0, w.steps[:], operand, want, w.silent, w.secret_depth > 0)
}

@(private)
walk_emit_tok :: #force_inline proc(w: ^Walk_State, tok_ctx: ^$W, $take: proc(w: ^W, kind: write.Token_Kind, text: string) -> write.Error, kind: write.Token_Kind, text: string) -> bool {
	werr := take(tok_ctx, kind, text)
	if werr == nil { return true }
	if _, is_oom := werr.(runtime.Allocator_Error); is_oom { w.oom = true } else { w.write_err = werr }
	return false
}

@(private)
walk_stopped :: #force_inline proc "contextless" (w: ^Walk_State) -> bool {
	return w.oom || w.write_err != nil || w.budget.exceeded.kind != .None || ((w.mode == .Emit || w.sink == nil) && w.first.kind != .None)
}

// Shared after-validator runner used by both `validate.odin` and `load.odin`.
@(private)
run_after_validators :: proc(
	afters: []Validator, named: []Named_Validator_Ref, val_ptr: rawptr, ti: ^runtime.Type_Info, si: ^Struct_Info,
	vr: ^Validator_Registry, rep: ^Report, steps: []tape.Step, at: u64, sink: ^Sink, first: ^Model_Error,
	oom: ^bool, fail_count: ^u64, allocator, scratch: runtime.Allocator, silent, secret: bool,
) {
	report_reset(rep)
	run_field_validators(afters, named, val_ptr, ti, vr, rep)
	if rep.failed || rep.oom {
		fail_count^ += 1
		_ = emit_report(rep, steps, at, si, sink, first, oom, allocator, scratch, silent, secret)
	}
}

@(private)
Walk_Frame_Kind :: enum u8 { Node, Struct_Fields, Struct_Finish, Close, Field_After, Node_After, List_Elems, Map_Entries, Run_Judged, Pop_Step, Leave_Depth, Release }

@(private)
Walk_Frame_Flag :: enum u8 { Unique, Not_Null, Pop_Secret, Capture }
@(private)
Walk_Frame_Flags :: bit_set[Walk_Frame_Flag; u8]

// What a frame needs beyond the header depends on its kind: `start_fails` for the after-validator and struct-finish
// frames, `tag` (the union whose arm `fi` names, for a node written with a tag member) for a node, `list` for list
// elements and `entries` for map entries.
@(private)
Walk_Frame :: struct {
	node_idx, field_rule_idx: i32,
	kind:                     Walk_Frame_Kind,
	flags:                    Walk_Frame_Flags,
	fi:                       u32,
	ptr:                      rawptr,
	idx:                      int,
	si:                       ^Struct_Info,
	using _:                  struct #raw_union {
		start_fails: u64,
		tag:         ^Union_Info,
		entries:     []Sorted_Map_Entry,
		using list:  struct { base, stride: uintptr, count: int },
	},
}
#assert(size_of(Walk_Frame) <= 64)

@(private)
release_frame :: proc "contextless" (t: runtime.Arena_Temp) -> Walk_Frame { return {kind = .Release, ptr = t.block, idx = int(t.used)} }

@(private)
frame_flags :: proc "contextless" (unique, not_null: bool) -> Walk_Frame_Flags {
	fl: Walk_Frame_Flags
	if unique { fl += {.Unique} }
	if not_null { fl += {.Not_Null} }
	return fl
}

@(private)
push_step :: #force_inline proc(w: ^Walk_State, step: tape.Step) -> bool { return !w.track_steps || push_oom(&w.oom, &w.steps, step) }
@(private)
pop_step :: #force_inline proc(w: ^Walk_State) { if w.track_steps && len(w.steps) > 0 { pop(&w.steps) } }

@(private)
walk_loop :: proc(w: ^Walk_State, root_idx: i32, root_ptr: rawptr, tok_ctx: ^$W, $take: proc(w: ^W, kind: write.Token_Kind, text: string) -> write.Error) {
	EMIT_ONLY :: W != write.Token_Tape
	stack: [dynamic]Walk_Frame; stack.allocator = w.scratch
	if serr := non_zero_reserve(&stack, 32); serr != nil { w.oom = true; return }
	defer delete(stack)
	w.vals = {backing_allocator = w.scratch, minimum_block_size = 16 << 10}; defer runtime.arena_destroy(&w.vals)
	if !push_oom(&w.oom, &stack, Walk_Frame{kind = .Node, node_idx = root_idx, ptr = root_ptr}) { return }

	walk: for len(stack) > 0 && !walk_stopped(w) {
		is_emit := true when EMIT_ONLY else w.mode == .Emit
		is_val := false when EMIT_ONLY else w.mode == .Validate
		top := &stack[len(stack) - 1]
		switch top.kind {
		case .Pop_Step:    f := pop(&stack); if .Pop_Secret in f.flags && w.secret_depth > 0 { w.secret_depth -= 1 }; pop_step(w)
		case .Leave_Depth: pop(&stack); budget_leave(&w.budget)
		case .Release:     f := pop(&stack); runtime.arena_temp_end(runtime.Arena_Temp{&w.vals, (^runtime.Memory_Block)(f.ptr), uint(f.idx)})
		case .Close:       pop(&stack); _ = walk_emit_tok(w, tok_ctx, take, .Close, ""); budget_leave(&w.budget)
		case .Run_Judged:
			f := pop(&stack)
			when !EMIT_ONLY {
				if !val_run_judged(w, &w.plan.nodes[f.node_idx], f.node_idx, .Unique in f.flags, f.ptr) { w.fail_count += 1 }
			} else { _ = f }
		case .Field_After:
			f := pop(&stack)
			when !EMIT_ONLY {
				if w.fail_count != f.start_fails { continue }
				fld := &f.si.fields[f.fi]
				run_after_validators(fld.afters, fld.named_validators, f.ptr, w.plan.nodes[fld.node].ti, nil, w.validators, &w.rep, w.steps[:], 0, w.sink, &w.first, &w.oom, &w.fail_count, w.allocator, w.scratch, false, w.secret_depth > 0)
			} else { _ = f }
		case .Node_After:
			f := pop(&stack)
			when !EMIT_ONLY {
				if w.fail_count != f.start_fails { continue }
				tn := &w.plan.nodes[f.node_idx]
				if len(tn.named_validators) > 0 {
					run_after_validators(nil, tn.named_validators, f.ptr, tn.ti, nil, w.validators, &w.rep, w.steps[:], 0, w.sink, &w.first, &w.oom, &w.fail_count, w.allocator, w.scratch, false, w.secret_depth > 0)
				}
			} else { _ = f }
		case .Struct_Finish:
			f := pop(&stack)
			when !EMIT_ONLY {
				tn := &w.plan.nodes[f.node_idx]
				if tn.judged && !val_run_judged(w, tn, f.node_idx, false, f.ptr) { w.fail_count += 1 }
				if walk_stopped(w) { budget_leave(&w.budget); return }
				if w.fail_count == f.start_fails && len(f.si.validators) > 0 {
					run_after_validators(f.si.validators, nil, f.ptr, nil, f.si, w.validators, &w.rep, w.steps[:], 0, w.sink, &w.first, &w.oom, &w.fail_count, w.allocator, w.scratch, false, w.secret_depth > 0)
				}
				budget_leave(&w.budget)
			} else { _ = f }
		case .Struct_Fields:
			si := top.si
			// Leaf fields are judged in this loop, and a field holding a node leaves it, as its frames move `top`.
			for top.idx < len(si.fields) {
				fi := top.idx; top.idx += 1
				when !EMIT_ONLY {
					if is_val && w.omit == nil && .Plain_Leaf in si.stream_fields[fi].flags {
						sf := &si.stream_fields[fi]
						if !budget_node(&w.budget, 0) { return }
						if leaf_passes(w, sf.kind, sf.rule_idx, rawptr(uintptr(top.ptr) + uintptr(sf.offset)), .Not_Null in sf.flags) { continue }
						w.budget.nodes -= 1
					}
				}
				fld := &si.fields[fi]
				if (.Write_Only in fld.flags && (is_emit || w.omit != nil)) || (w.omit != nil && w.omit.fn(w.omit.ctx, si, fi, top.ptr)) { continue }
				if is_emit && !walk_emit_tok(w, tok_ctx, take, .Key, fld.name) { return }
				if !push_step(w, tape.Step(tape.Name(fld.name))) { return }
				if is_emit && ((w.redact && .Secret in fld.flags) || redact_steps_match(w.steps[:], w.redact_paths)) { _ = walk_emit_tok(w, tok_ctx, take, .String, w.redact_mask); pop_step(w); continue }
				fdest, field_secret := rawptr(uintptr(top.ptr) + fld.offset), is_val && .Secret in fld.flags
				if field_secret { w.secret_depth += 1 }
				if ftn := leaf_node(w.plan, fld.node); ftn != nil {
					start_fails := w.fail_count
					if !walk_leaf(w, tok_ctx, take, fld.node, ftn, fdest, fld.rule_idx if fld.rule_idx > 0 else ftn.rule_idx, .Not_Null in fld.flags) { return }
					when !EMIT_ONLY {
						if is_val && w.fail_count == start_fails && (len(fld.afters) > 0 || len(fld.named_validators) > 0) {
							run_after_validators(fld.afters, fld.named_validators, fdest, ftn.ti, nil, w.validators, &w.rep, w.steps[:], 0, w.sink, &w.first, &w.oom, &w.fail_count, w.allocator, w.scratch, false, w.secret_depth > 0)
						}
					} else { _ = start_fails }
					if field_secret { w.secret_depth -= 1 }
					if walk_stopped(w) { return }
					pop_step(w); continue
				}
				if w.track_steps && !push_oom(&w.oom, &stack, Walk_Frame{kind = .Pop_Step, flags = {.Pop_Secret} if field_secret else {}}) { return }
				when !EMIT_ONLY {
					if is_val && (len(fld.afters) > 0 || len(fld.named_validators) > 0) && !push_oom(&w.oom, &stack, Walk_Frame{kind = .Field_After, si = si, fi = u32(fi), ptr = fdest, start_fails = w.fail_count}) { return }
				}
				if !push_oom(&w.oom, &stack, Walk_Frame{kind = .Node, node_idx = fld.node, ptr = fdest, field_rule_idx = fld.rule_idx, flags = frame_flags(.Has_Unique in fld.flags, .Not_Null in fld.flags)}) { return }
				continue walk
			}
			ptr := top.ptr; pop(&stack)
			if si.capture_idx >= 0 {
				cap_tn := &w.plan.nodes[si.capture_node]
				temp := runtime.arena_temp_begin(&w.vals)
				entries, merr := collect_sorted_map_entries(cap_tn.ti, rawptr(uintptr(ptr) + si.capture_offset), runtime.arena_allocator(&w.vals))
				if merr != nil { w.oom = true; return }
				if len(entries) == 0 { runtime.arena_temp_end(temp) } else if !push_oom(&w.oom, &stack, release_frame(temp)) || !push_oom(&w.oom, &stack, Walk_Frame{kind = .Map_Entries, node_idx = cap_tn.child, si = si, entries = entries, flags = {.Capture}}) { return }
			}
		case .List_Elems:
			if top.idx >= top.count { pop(&stack); continue }
			i := top.idx; top.idx += 1
			eptr, etn := rawptr(top.base + uintptr(i) * top.stride), leaf_node(w.plan, top.node_idx)
			when !EMIT_ONLY {
				if is_val && etn != nil && !etn.judged {
					if !budget_node(&w.budget, 0) { return }
					if leaf_passes(w, etn.kind, etn.rule_idx, eptr, false) { continue }
					w.budget.nodes -= 1
				}
			}
			if !push_step(w, tape.Step(tape.Index(i))) { return }
			if is_emit && redact_steps_match(w.steps[:], w.redact_paths) { _ = walk_emit_tok(w, tok_ctx, take, .String, w.redact_mask); pop_step(w); continue }
			if etn != nil {
				if !walk_leaf(w, tok_ctx, take, top.node_idx, etn, eptr, etn.rule_idx, false) { return }
				pop_step(w); continue
			}
			elem := Walk_Frame{kind = .Node, node_idx = top.node_idx, ptr = eptr}
			if w.track_steps && !push_oom(&w.oom, &stack, Walk_Frame{kind = .Pop_Step}) || !push_oom(&w.oom, &stack, elem) { return }
		case .Map_Entries:
			if top.idx >= len(top.entries) { pop(&stack); continue }
			e := top.entries[top.idx]; top.idx += 1
			if !push_step(w, tape.Step(tape.Name(e.key_text))) { return }
			if .Capture in top.flags && struct_find_field(top.si, e.key_text) >= 0 { _ = walk_fail(w, .Duplicate_Key); pop_step(w); continue }
			if is_emit && !walk_emit_tok(w, tok_ctx, take, .Key, e.key_text) { pop_step(w); return }
			if is_emit && redact_steps_match(w.steps[:], w.redact_paths) { _ = walk_emit_tok(w, tok_ctx, take, .String, w.redact_mask); pop_step(w); continue }
			if etn := leaf_node(w.plan, top.node_idx); etn != nil {
				if !walk_leaf(w, tok_ctx, take, top.node_idx, etn, e.val_ptr, etn.rule_idx, false) { return }
				pop_step(w); continue
			}
			elem := Walk_Frame{kind = .Node, node_idx = top.node_idx, ptr = e.val_ptr}
			if w.track_steps && !push_oom(&w.oom, &stack, Walk_Frame{kind = .Pop_Step}) || !push_oom(&w.oom, &stack, elem) { return }
		case .Node:
			f := pop(&stack); if !budget_node(&w.budget, 0) { return }
			tn := &w.plan.nodes[f.node_idx]; rule_idx := f.field_rule_idx if f.field_rule_idx > 0 else tn.rule_idx; has_unique := .Unique in f.flags || tn.has_unique; ptr := f.ptr
			when !EMIT_ONLY {
				if is_val && len(tn.named_validators) > 0 && tn.kind != .Maybe && tn.kind != .Ptr {
					if !push_oom(&w.oom, &stack, Walk_Frame{kind = .Node_After, node_idx = f.node_idx, ptr = ptr, start_fails = w.fail_count}) { return }
				}
			}
			#partial switch tn.kind {
			case .Maybe, .Ptr:
				inner := ptr if tn.kind == .Maybe else (^rawptr)(ptr)^
				set := maybe_is_set(tn, ptr) if tn.kind == .Maybe else inner != nil
				if !set { if is_emit { _ = walk_emit_tok(w, tok_ctx, take, .Null, "") } else if .Not_Null in f.flags { _ = walk_fail(w, .Wrong_Kind, "", {type = tn.type, text = "non-null"}) } } else {
					if tn.kind == .Ptr && (!budget_enter(&w.budget, 0) || !push_oom(&w.oom, &stack, Walk_Frame{kind = .Leave_Depth})) { return }
					if !push_oom(&w.oom, &stack, Walk_Frame{kind = .Node, node_idx = tn.child, ptr = inner, field_rule_idx = rule_idx, flags = frame_flags(has_unique, false), tag = f.tag, fi = f.fi}) { return }
				}
			case .Struct:
				if !budget_enter(&w.budget, 0) || !budget_step(&w.budget, 0) { return }
				si := &w.plan.structs[tn.struct_idx]
				if is_emit {
					if !walk_emit_tok(w, tok_ctx, take, .Object, "") || (f.tag != nil && (!walk_emit_tok(w, tok_ctx, take, .Key, f.tag.tag_key) || !walk_emit_tok(w, tok_ctx, take, .String, f.tag.arms[f.fi].name))) { budget_leave(&w.budget); return }
					if !push_oom(&w.oom, &stack, Walk_Frame{kind = .Close}) { return }
				} else if !push_oom(&w.oom, &stack, Walk_Frame{kind = .Struct_Finish, node_idx = f.node_idx, ptr = ptr, si = si, start_fails = w.fail_count}) { return }
				if !push_oom(&w.oom, &stack, Walk_Frame{kind = .Struct_Fields, si = si, ptr = ptr}) { return }
			case .Slice, .Dynamic, .Array, .Fixed_List:
				if !budget_enter(&w.budget, 0) || !budget_step(&w.budget, 0) { return }
				base, n := list_span(tn, ptr)
				if is_val {
					when !EMIT_ONLY {
						if !check_count_leaf(w.plan, rule_idx, u64(n), false, 0, w.steps[:], w.sink, &w.first, &w.oom, w.allocator, w.scratch, false, w.secret_depth > 0) { w.fail_count += 1; if walk_stopped(w) { budget_leave(&w.budget); return } }
						if !push_oom(&w.oom, &stack, Walk_Frame{kind = .Leave_Depth}) { return }
						if (has_unique || tn.judged) && !push_oom(&w.oom, &stack, Walk_Frame{kind = .Run_Judged, node_idx = f.node_idx, ptr = ptr, flags = frame_flags(has_unique, false)}) { return }
					}
				} else if !walk_emit_tok(w, tok_ctx, take, .Array, "") { budget_leave(&w.budget); return } else if !push_oom(&w.oom, &stack, Walk_Frame{kind = .Close}) { return }
				if n > 0 && !push_oom(&w.oom, &stack, Walk_Frame{kind = .List_Elems, node_idx = tn.child, base = base, count = n, stride = uintptr(w.plan.nodes[tn.child].size)}) { return }
			case .Map:
				if !budget_enter(&w.budget, 0) || !budget_step(&w.budget, 0) { return }
				rm := (^runtime.Raw_Map)(ptr)
				when !EMIT_ONLY {
					if is_val && !check_count_leaf(w.plan, rule_idx, u64(rm.len), true, 0, w.steps[:], w.sink, &w.first, &w.oom, w.allocator, w.scratch, false, w.secret_depth > 0) { w.fail_count += 1; if walk_stopped(w) { budget_leave(&w.budget); return } }
				}
				entries: []Sorted_Map_Entry
				temp := runtime.arena_temp_begin(&w.vals)
				if rm.len > 0 { merr: runtime.Allocator_Error; entries, merr = collect_sorted_map_entries(tn.ti, ptr, runtime.arena_allocator(&w.vals)); if merr != nil { budget_leave(&w.budget); w.oom = true; return } }
				if len(entries) == 0 { runtime.arena_temp_end(temp) } else if !push_oom(&w.oom, &stack, release_frame(temp)) { return }
				if is_val {
					when !EMIT_ONLY {
						if !push_oom(&w.oom, &stack, Walk_Frame{kind = .Leave_Depth}) { return }
						if tn.judged && !push_oom(&w.oom, &stack, Walk_Frame{kind = .Run_Judged, node_idx = f.node_idx, ptr = ptr}) { return }
					}
				} else if !walk_emit_tok(w, tok_ctx, take, .Object, "") { budget_leave(&w.budget); return } else if !push_oom(&w.oom, &stack, Walk_Frame{kind = .Close}) { return }
				if len(entries) > 0 && !push_oom(&w.oom, &stack, Walk_Frame{kind = .Map_Entries, node_idx = tn.child, entries = entries}) { return }
			case .Bit_Set: walk_bit_set(w, tok_ctx, take, f.node_idx, tn, ptr, rule_idx)
			case .Union:
				u := &w.plan.unions[tn.union_idx]; arm_idx := int(read_union_tag(ptr, u.tag_offset, u.tag_size)) - (0 if u.no_nil else 1)
				if arm_idx < 0 {
					if is_emit {
						_ = walk_emit_tok(w, tok_ctx, take, .Null, "")
					} else {
						when !EMIT_ONLY {
							if tn.judged && !val_run_judged(w, tn, f.node_idx, false, ptr) { w.fail_count += 1 }
						}
					}
				} else if arm_idx >= len(u.arms) { _ = walk_fail(w, .No_Arm) } else {
					arm := u.arms[arm_idx]; tagged := is_emit && u.mode == .Tag && u.tag_key != "" && arm.is_struct && arm.name != ""
					when !EMIT_ONLY {
						if is_val && tn.judged && !push_oom(&w.oom, &stack, Walk_Frame{kind = .Run_Judged, node_idx = f.node_idx, ptr = ptr}) { return }
					}
					if !push_oom(&w.oom, &stack, Walk_Frame{kind = .Node, node_idx = arm.node, ptr = ptr, field_rule_idx = rule_idx, tag = u if tagged else nil, fi = u32(arm_idx)}) { return }
				}
			case .Custom:
				c, ctn := &w.plan.customs[tn.custom_idx], &w.plan.nodes[tn.child]
				temp, vals := runtime.arena_temp_begin(&w.vals), runtime.arena_allocator(&w.vals)
				cbuf, cerr := runtime.mem_alloc(max(ctn.size, 1), ctn.align, vals); if cerr != nil { w.oom = true; return }
				if ck := c.convert_to(c.to, ptr, raw_data(cbuf), vals); ck != .None { _ = walk_fail(w, ck); runtime.arena_temp_end(temp); continue }
				if !push_oom(&w.oom, &stack, release_frame(temp)) { return }
				when !EMIT_ONLY {
					if is_val && tn.judged && !push_oom(&w.oom, &stack, Walk_Frame{kind = .Run_Judged, node_idx = f.node_idx, ptr = ptr}) { return }
				}
				if !push_oom(&w.oom, &stack, Walk_Frame{kind = .Node, node_idx = tn.child, ptr = raw_data(cbuf), field_rule_idx = rule_idx, flags = frame_flags(has_unique, false), tag = f.tag, fi = f.fi}) { return }
			case: walk_scalar(w, tok_ctx, take, f.node_idx, tn, ptr, rule_idx, .Not_Null in f.flags)
			}
		}
	}
}

// The node when it holds no children and no named validator, so a walk judges its value in place.
@(private)
leaf_node :: proc "contextless" (plan: ^Type_Plan, idx: i32) -> ^Type_Node {
	tn := &plan.nodes[idx]
	#partial switch tn.kind {
	case .Struct, .Slice, .Dynamic, .Array, .Fixed_List, .Map, .Bit_Set, .Maybe, .Ptr, .Union, .Custom: return nil
	}
	return tn if len(tn.named_validators) == 0 else nil
}

// Whether a validate's leaf of `kind` at `ptr` passes its rules, judged with no report. A failing value, or one of a kind
// judged only by `walk_scalar`, goes there, which names its failures.
@(private)
leaf_passes :: #force_inline proc(w: ^Walk_State, kind: Type_Kind, rule_idx: i32, ptr: rawptr, not_null: bool) -> bool {
	s: string; buf: [64]u8 = ---
	#partial switch kind {
	case .Bool, .Bool_Wide: return true
	case .String, .Email:   s = (^string)(ptr)^
	case .Cstring:          cs := (^cstring)(ptr)^; if cs == nil { return !not_null }; s = string(cs)
	case .I8 ..= .U64:
		if rule_idx <= 0 { return true }
		leaf := &w.plan.leaves[rule_idx - 1]; small: Maybe(i64); text: string
		if kind <= .I64 { small = read_signed_int(ptr, kind) } else if uv := read_unsigned_int(ptr, kind); uv <= u64(max(i64)) { small = i64(uv) }
		if !(small != nil && leaf.fast) { text = string(buf[:spell.put_i64(&buf[0], small.?)]) if small != nil else string(buf[:spell.put_u64(&buf[0], read_unsigned_int(ptr, kind))]) }
		return rules.judge_number(leaf, text, small) == {}
	case .F32, .F64:
		x := f64((^f32)(ptr)^) if kind == .F32 else (^f64)(ptr)^
		if math.is_nan(x) || math.is_inf(x, 0) { return false }
		if rule_idx <= 0 { return true }
		n: int
		if kind == .F32 { n, _ = spell.put_f32(&buf[0], f32(x)) } else { n, _ = spell.put_f64(&buf[0], x) }
		return rules.judge_number(&w.plan.leaves[rule_idx - 1], string(buf[:n]), nil) == {}
	case: return false
	}
	if rule_idx <= 0 { return true }
	leaf := &w.plan.leaves[rule_idx - 1]; fails, _ := rules.judge_string(leaf, s, &w.re_scratch if leaf.pattern != nil else nil, 0, w.scratch)
	return fails == {}
}

// Judges a leaf and reports whether the walk goes on.
@(private)
walk_leaf :: proc(w: ^Walk_State, tok_ctx: ^$W, $take: proc(w: ^W, kind: write.Token_Kind, text: string) -> write.Error, node_idx: i32, tn: ^Type_Node, ptr: rawptr, rule_idx: i32, not_null: bool) -> bool {
	if !budget_node(&w.budget, 0) { return false }
	walk_scalar(w, tok_ctx, take, node_idx, tn, ptr, rule_idx, not_null)
	return !walk_stopped(w)
}

@(private)
walk_bit_set :: proc(w: ^Walk_State, tok_ctx: ^$W, $take: proc(w: ^W, kind: write.Token_Kind, text: string) -> write.Error, node_idx: i32, tn: ^Type_Node, ptr: rawptr, rule_idx: i32) {
	EMIT_ONLY :: W != write.Token_Tape
	is_emit := true when EMIT_ONLY else w.mode == .Emit
	if is_emit { if !budget_enter(&w.budget, 0) { return }; budget_leave(&w.budget); if !walk_emit_tok(w, tok_ctx, take, .Array, "") { return } }
	bytes, cnt := ([^]u8)(ptr)[:tn.size], u64(0); buf: [32]u8 = ---
	for bit in 0 ..< tn.count {
		if (bytes[bit / 8] >> uint(bit % 8)) & 1 == 0 { continue }
		cnt += 1; if !is_emit { continue }
		val, ok := tn.bit_lower + i64(bit), false
		if tn.enum_idx >= 0 {
			ei := &w.plan.enums[tn.enum_idx]
			for ev, i in ei.values { if ev == val { ok = walk_emit_tok(w, tok_ctx, take, .String, ei.names[i]) if ei.by_name else walk_emit_tok(w, tok_ctx, take, .Number, strconv.write_int(buf[:], val, 10)); break } }
		} else { ok = walk_emit_tok(w, tok_ctx, take, .Number, strconv.write_int(buf[:], val, 10)) }
		if !ok && walk_stopped(w) { return }
	}
	if is_emit { _ = walk_emit_tok(w, tok_ctx, take, .Close, ""); return }
	when !EMIT_ONLY {
		if !check_count_leaf(w.plan, rule_idx, cnt, false, 0, w.steps[:], w.sink, &w.first, &w.oom, w.allocator, w.scratch, false, w.secret_depth > 0) { w.fail_count += 1 }
		if !walk_stopped(w) && tn.judged && !val_run_judged(w, tn, node_idx, false, ptr) { w.fail_count += 1 }
	} else {
		_, _ = node_idx, rule_idx
	}
}

@(private)
walk_scalar :: proc(w: ^Walk_State, tok_ctx: ^$W, $take: proc(w: ^W, kind: write.Token_Kind, text: string) -> write.Error, node_idx: i32, tn: ^Type_Node, ptr: rawptr, rule_idx: i32, not_null: bool) {
	EMIT_ONLY :: W != write.Token_Tape
	is_emit := true when EMIT_ONLY else w.mode == .Emit
	leaf_ok := true
	// A passing leaf reports nothing, so its judging stays here and only a failure goes to `emit_leaf_fails`.
	check_s :: #force_inline proc(w: ^Walk_State, tok_ctx: ^W, rule_idx: i32, s: string) -> bool {
		when EMIT_ONLY {
			_ = rule_idx
			return walk_emit_tok(w, tok_ctx, take, .String, s)
		} else {
			if w.mode == .Emit { return walk_emit_tok(w, tok_ctx, take, .String, s) }
			if rule_idx <= 0 { return true }
			leaf := &w.plan.leaves[rule_idx - 1]; fails, _ := rules.judge_string(leaf, s, &w.re_scratch if leaf.pattern != nil else nil, 0, w.scratch)
			return fails == {} || emit_leaf_fails(leaf, fails, false, 0, w.steps[:], w.sink, &w.first, &w.oom, w.allocator, w.scratch, false, w.secret_depth > 0)
		}
	}
	check_n :: #force_inline proc(w: ^Walk_State, tok_ctx: ^W, rule_idx: i32, s: string, small: Maybe(i64)) -> bool {
		when EMIT_ONLY {
			_, _ = rule_idx, small
			return walk_emit_tok(w, tok_ctx, take, .Number, s)
		} else {
			if w.mode == .Emit { return walk_emit_tok(w, tok_ctx, take, .Number, s) }
			if rule_idx <= 0 { return true }
			leaf := &w.plan.leaves[rule_idx - 1]; fails := rules.judge_number(leaf, s, small)
			return fails == {} || emit_leaf_fails(leaf, fails, false, 0, w.steps[:], w.sink, &w.first, &w.oom, w.allocator, w.scratch, false, w.secret_depth > 0)
		}
	}
	buf: [64]u8 = ---
	#partial switch tn.kind {
	case .Enum:
		ei, ev := &w.plan.enums[tn.enum_idx], read_enum_value(ptr, tn.size, w.plan.enums[tn.enum_idx].ti); found := false
		for val, i in ei.values {
			if val == ev {
				found = true
				if is_emit { leaf_ok = walk_emit_tok(w, tok_ctx, take, .String, ei.names[i]) if ei.by_name else walk_emit_tok(w, tok_ctx, take, .Number, strconv.write_uint(buf[:], u64(ev), 10) if ei.is_unsigned else strconv.write_int(buf[:], ev, 10)) }
				break
			}
		}
		if !found { leaf_ok = false; _ = walk_fail(w, .Not_A_Member) }
	case .String, .Email: leaf_ok = check_s(w, tok_ctx, rule_idx, (^string)(ptr)^)
	case .Cstring:
		if cs := (^cstring)(ptr)^; cs == nil { if is_emit { _ = walk_emit_tok(w, tok_ctx, take, .Null, "") } else if not_null { leaf_ok = false; _ = walk_fail(w, .Wrong_Kind, "", {type = tn.type, text = "string"}) } } else { leaf_ok = check_s(w, tok_ctx, rule_idx, string(cs)) }
	case .Bytes, .Base64, .Hex:
		temp, vals := runtime.arena_temp_begin(&w.vals), runtime.arena_allocator(&w.vals)
		enc: string; err: runtime.Allocator_Error
		if tn.kind == .Hex { enc, err = encode_hex((^Hex)(ptr)^, vals) } else { enc, err = encode_base64((^[]u8)(ptr)^, vals) }
		if err != nil { w.oom = true; return }
		leaf_ok = check_s(w, tok_ctx, rule_idx, enc)
		runtime.arena_temp_end(temp)
	case .Bool, .Bool_Wide:
		if is_emit { _ = walk_emit_tok(w, tok_ctx, take, .True if ((^bool)(ptr)^ if tn.kind == .Bool else read_wide_bool(ptr, tn.size)) else .False, "") }
	case .I8 ..= .U64:
		// A fast leaf judges a small integer by its value alone, so its text is never spelled.
		small: Maybe(i64); text: string
		if tn.kind <= .I64 { small = read_signed_int(ptr, tn.kind) } else if uv := read_unsigned_int(ptr, tn.kind); uv <= u64(max(i64)) { small = i64(uv) }
		if is_emit || rule_idx > 0 && !(small != nil && w.plan.leaves[rule_idx - 1].fast) {
			text = string(buf[:spell.put_i64(&buf[0], small.?)]) if small != nil else string(buf[:spell.put_u64(&buf[0], read_unsigned_int(ptr, tn.kind))])
		}
		leaf_ok = check_n(w, tok_ctx, rule_idx, text, small)
	case .F32, .F64:
		x := f64((^f32)(ptr)^) if tn.kind == .F32 else (^f64)(ptr)^
		if math.is_nan(x) || math.is_inf(x, 0) { leaf_ok = false; _ = walk_fail(w, .Non_Finite) } else if is_emit {
			n: int
			if tn.kind == .F32 { n, _ = spell.put_f32(&buf[0], f32(x)) } else { n, _ = spell.put_f64(&buf[0], x) }
			if n >= 2 && buf[n - 2] == '.' && buf[n - 1] == '0' { n -= 2 }
			leaf_ok = walk_emit_tok(w, tok_ctx, take, .Number, string(buf[:n]))
		} else if rule_idx > 0 {
			n: int
			if tn.kind == .F32 { n, _ = spell.put_f32(&buf[0], f32(x)) } else { n, _ = spell.put_f64(&buf[0], x) }
			leaf_ok = check_n(w, tok_ctx, rule_idx, string(buf[:n]), nil)
		}
	case .Number_Text:
		if nt := (^Number_Text)(ptr)^; nt.text == "" { if is_emit { _ = walk_emit_tok(w, tok_ctx, take, .Null, "") } else if not_null { leaf_ok = false; _ = walk_fail(w, .Wrong_Kind, "", {type = tn.type, text = "number"}) } } else { leaf_ok = check_n(w, tok_ctx, rule_idx, nt.text, nil) }
	case .Time:
		if s, ok := format_rfc3339_utc((^time.Time)(ptr)^, (^[40]u8)(&buf)); !ok { leaf_ok = false; _ = walk_fail(w, .Bad_Format) } else { leaf_ok = check_s(w, tok_ctx, rule_idx, s) }
	case .Uuid: leaf_ok = check_s(w, tok_ctx, rule_idx, format_uuid((^uuid.Identifier)(ptr)^, (^[36]u8)(&buf)))
	case .Decimal:
		d := (^Decimal)(ptr)^; text := d.text if d.text != "" else "0"
		if is_emit { _ = walk_emit_tok(w, tok_ctx, take, .Number, text) } else if !rules.valid_decimal_text(text) { leaf_ok = false; _ = walk_fail(w, .No_Match) } else { leaf_ok = check_n(w, tok_ctx, rule_idx, text, nil) }
	case .Value:
		if is_emit {
			eerr: Error
			when W == write.Token_Tape {
				eerr = emit_rules_value_tokens(tok_ctx, (^rules.Value)(ptr)^, w.scratch)
			} else {
				eerr = emit_rules_value_to(tok_ctx, take, (^rules.Value)(ptr)^, w.scratch)
			}
			if eerr != nil {
				switch e in eerr {
				case runtime.Allocator_Error: w.oom = true
				case write.Error: if _, is_oom := e.(runtime.Allocator_Error); is_oom { w.oom = true } else { w.write_err = e }
				case Model_Error: _ = walk_fail(w, e.kind, e.operand, e.want); error_destroy(e, w.scratch)
				case tape.Error:  w.oom = true
				}
			}
		}
	case .Raw: if is_emit { _ = walk_fail(w, .Unsupported, want = {text = "Raw"}) }
	case:      if is_emit { _ = walk_fail(w, .Unsupported) }
	}
	if !leaf_ok { w.fail_count += 1 }
	when !EMIT_ONLY {
		if w.mode == .Validate && !walk_stopped(w) && tn.judged && !val_run_judged(w, tn, node_idx, false, ptr) { w.fail_count += 1 }
	} else {
		_, _ = node_idx, not_null
	}
}

@(private)
emit_rules_value_to :: proc(tok_ctx: ^$W, $take: proc(w: ^W, kind: write.Token_Kind, text: string) -> write.Error, v: rules.Value, scratch: runtime.Allocator) -> Error {
	Frame :: struct { kind: enum u8 { Val, Key, Close }, val: rules.Value, key: string }
	stack := make([dynamic]Frame, 0, 16, scratch) or_return; defer delete(stack)
	append(&stack, Frame{kind = .Val, val = v}) or_return
	emit :: #force_inline proc(tok_ctx: ^W, k: write.Token_Kind, t: string) -> Error { werr := take(tok_ctx, k, t); return werr if werr != nil else nil }
	buf: [128]u8 = ---
	for len(stack) > 0 {
		f := pop(&stack)
		switch f.kind {
		case .Key:   emit(tok_ctx, .Key, f.key) or_return; continue
		case .Close: emit(tok_ctx, .Close, "") or_return; continue
		case .Val:
		}
		switch x in f.val {
		case rules.Null, nil: emit(tok_ctx, .Null, "") or_return
		case bool:            emit(tok_ctx, .True if x else .False, "") or_return
		case i64, u64, f64, rules.Number_Text:
			if fv, is_f64 := x.(f64); is_f64 && (math.is_nan(fv) || math.is_inf(fv, 0)) { return Model_Error{kind = .Non_Finite} }
			s, owned, ok := rules.value_number_text(f.val, buf[:], scratch); defer if owned { delete(s, scratch) }
			if !ok { return Model_Error{kind = .Non_Finite} }
			emit(tok_ctx, .Number, s) or_return
		case string: emit(tok_ctx, .String, x) or_return
		case []rules.Value:
			emit(tok_ctx, .Array, "") or_return; append(&stack, Frame{kind = .Close}) or_return
			for i := len(x) - 1; i >= 0; i -= 1 { append(&stack, Frame{kind = .Val, val = x[i]}) or_return }
		case []rules.Member_Value:
			emit(tok_ctx, .Object, "") or_return; append(&stack, Frame{kind = .Close}) or_return
			for i := len(x) - 1; i >= 0; i -= 1 { append(&stack, Frame{kind = .Val, val = x[i].value}, Frame{kind = .Key, key = x[i].key}) or_return }
		case rules.Node_Ref:
			if x.doc == nil || int(x.node) >= len(x.doc.nodes) { emit(tok_ctx, .Null, "") or_return } else if werr := write.tokens_of(x.doc, x.node, tok_ctx, take, scratch); werr != nil { return werr }
		}
	}
	return nil
}

@(private)
val_run_judged :: proc(w: ^Walk_State, tn: ^Type_Node, node_idx: i32, unique: bool, ptr: rawptr) -> bool {
	if w.judging == nil || node_idx < 0 { return true }
	j := judged_of(w.judging, tn.type, unique); if j == nil && unique { j = judged_of(w.judging, tn.type, false) }; if j == nil { return true }
	tt: write.Token_Tape
	if write.token_tape_start(&tt, false, 0, w.scratch) != nil { w.oom = true; return false }
	defer write.token_tape_drop(&tt)
	if eerr := emit_node(w.plan, &tt, node_idx, ptr, nil, nil, w.scratch, w.scratch, silent = true); eerr != nil {
		switch e in eerr {
		case runtime.Allocator_Error: w.oom = true; return false
		case tape.Error: if exc, ok := e.(tape.Exceeded); ok { w.budget.exceeded = exc } else { w.oom = true }; return false
		case write.Error: if _, is_oom := e.(runtime.Allocator_Error); is_oom { w.oom = true; return false }; return true
		case Model_Error: error_destroy(e, w.scratch); return true
		}
	}
	sub_doc, terr := write.token_tape_document(&tt); if terr != nil { w.oom = true; return false }
	return run_judged_on_subdoc(j, &sub_doc, w.policy, w.budget.limit, w.steps[:], w.sink, &w.first, &w.oom, &w.budget.exceeded, w.allocator, w.scratch, false, w.secret_depth > 0)
}

@(private)
list_span :: proc "contextless" (tn: ^Type_Node, ptr: rawptr) -> (uintptr, int) {
	#partial switch tn.kind {
	case .Slice:      rs := (^runtime.Raw_Slice)(ptr); return uintptr(rs.data), rs.len
	case .Dynamic:    rd := (^runtime.Raw_Dynamic_Array)(ptr); return uintptr(rd.data), rd.len
	case .Array:      return uintptr(ptr), tn.count
	case .Fixed_List: return uintptr(ptr), (^int)(uintptr(ptr) + tn.len_offset)^
	}
	return 0, 0
}

@(private)
read_u64_size :: proc "contextless" (ptr: rawptr, size: int) -> u64 {
	switch size {
	case 1: return u64((^u8)(ptr)^)
	case 2: return u64((^u16)(ptr)^)
	case 4: return u64((^u32)(ptr)^)
	case 8: return (^u64)(ptr)^
	}
	return 0
}

@(private)
read_i64_size :: proc "contextless" (ptr: rawptr, size: int) -> i64 {
	switch size {
	case 1: return i64((^i8)(ptr)^)
	case 2: return i64((^i16)(ptr)^)
	case 4: return i64((^i32)(ptr)^)
	case 8: return (^i64)(ptr)^
	}
	return 0
}

// The integer readers take the width from the distance to the first kind of their run.
#assert(int(Type_Kind.I16) == int(Type_Kind.I8) + 1 && int(Type_Kind.I32) == int(Type_Kind.I8) + 2 && int(Type_Kind.I64) == int(Type_Kind.I8) + 3)
#assert(int(Type_Kind.U16) == int(Type_Kind.U8) + 1 && int(Type_Kind.U32) == int(Type_Kind.U8) + 2 && int(Type_Kind.U64) == int(Type_Kind.U8) + 3)

@(private)
read_wide_bool :: proc "contextless" (ptr: rawptr, size: int) -> bool { return read_u64_size(ptr, size) != 0 }
@(private)
read_signed_int :: proc "contextless" (ptr: rawptr, kind: Type_Kind) -> i64 { return read_i64_size(ptr, 1 << uint(int(kind) - int(Type_Kind.I8))) }
@(private)
read_unsigned_int :: proc "contextless" (ptr: rawptr, kind: Type_Kind) -> u64 { return read_u64_size(ptr, 1 << uint(int(kind) - int(Type_Kind.U8))) }
@(private)
read_enum_value :: proc(ptr: rawptr, size: int, ei: ^runtime.Type_Info_Enum) -> i64 {
	iv, _ := runtime.type_info_base(ei.base).variant.(^runtime.Type_Info_Integer)
	return read_i64_size(ptr, size) if iv.signed else i64(read_u64_size(ptr, size))
}
@(private)
read_union_tag :: proc "contextless" (ptr: rawptr, offset: uintptr, size: int) -> i64 { return i64(read_u64_size(rawptr(uintptr(ptr) + offset), size)) }

@(private)
Sorted_Map_Entry :: struct { key_text: string, val_ptr: rawptr }

// Entries sort by their key text, so integer keys come in text order (10 before 9).
@(private)
collect_sorted_map_entries :: proc(ti: ^runtime.Type_Info, map_ptr: rawptr, scratch: runtime.Allocator) -> (res: []Sorted_Map_Entry, err: runtime.Allocator_Error) {
	rm := (^runtime.Raw_Map)(map_ptr)
	if rm.len == 0 { return nil, nil }
	out := make([dynamic]Sorted_Map_Entry, 0, rm.len, scratch) or_return
	it := 0
	for k, val in reflect.iterate_map(any{map_ptr, ti.id}, &it) { append(&out, Sorted_Map_Entry{format_map_key(k, scratch) or_return, val.data}) or_return }
	sort.quick_sort_proc(out[:], proc(a, b: Sorted_Map_Entry) -> int { return strings.compare(a.key_text, b.key_text) })
	return out[:], nil
}

@(private)
format_map_key :: proc(k: any, scratch: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	base := runtime.type_info_base(type_info_of(k.id))
	#partial switch v in base.variant {
	case ^runtime.Type_Info_String:
		if v.is_cstring { cs := (^cstring)(k.data)^; return string(cs) if cs != nil else "", nil }
		return (^string)(k.data)^, nil
	case ^runtime.Type_Info_Integer:
		buf: [32]u8 = ---
		if v.signed { iv, _ := reflect.as_i64(k); return strings.clone(strconv.write_int(buf[:], iv, 10), scratch) }
		uv, _ := reflect.as_u64(k); return strings.clone(strconv.write_uint(buf[:], uv, 10), scratch)
	case ^runtime.Type_Info_Enum:
		ev := read_enum_value(k.data, base.size, v)
		for val, i in v.values { if i64(val) == ev { return v.names[i], nil } }
		buf: [32]u8 = ---
		return strings.clone(strconv.write_int(buf[:], ev, 10), scratch)
	}
	return "", nil
}
