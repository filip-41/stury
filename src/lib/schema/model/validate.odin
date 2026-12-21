// Iterative in-memory validation and token-tape emission (`validate`, `val_run_judged`, `emit_node`)
// over compiled `Type_Plan` values, enforcing depth/budgets, applicators, and write refusals.
package model

import "base:runtime"
import "core:encoding/uuid"
import "core:math"
import "core:strconv"
import "core:time"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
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
	room: [VALIDATE_SCRATCH_ROOM]u8 = ---; spill: hook.Spill_Arena = ---; hook.spill_arena_init(&spill, room[:], sc.scratch)
	scratch := hook.spill_allocator(&spill)
	from := len(sink.entries) if sink != nil else 0

	w := Walk_State{mode = .Validate, track_steps = true, plan = plan, judging = judging, policy = policy, sink = sink, omit = omit, allocator = sc.out, scratch = scratch}
	if plan.has_patterns {
		rerr: regex.Error; w.re_scratch, rerr = regex.scratch_make(scratch)
		if rerr.kind != .None { return scratch_oom_error(&sc) }
	}
	defer if plan.has_patterns { regex.scratch_destroy(&w.re_scratch) }
	budget_init(&w.budget, opts.budget); w.steps.allocator = scratch
	if plan.has_validators { report_init(&w.rep, scratch) }
	defer if plan.has_validators { report_destroy(&w.rep) }
	walk_loop(&w, plan.root, val_ptr, nil, false)
	if sink != nil && judging != nil { order_sink(sink, from) }
	if w.budget.exceeded.kind != .None { error_destroy(w.first, sc.out); return tape.Error(w.budget.exceeded) }
	if w.oom { error_destroy(w.first, sc.out); return scratch_oom_error(&sc) }
	return w.first if w.first.kind != .None else nil
}

@(private)
emit_node :: proc(plan: ^Type_Plan, tt: ^write.Token_Tape, root_idx: i32, root_ptr: rawptr, omit: ^Omit_Hook, sink: ^Sink, allocator, scratch: runtime.Allocator, silent := false, redact := false, redact_mask := "", redact_paths: []string = nil, budget := tape.Budget{}, used: ^[2]u64 = nil) -> Error {
	w := Walk_State{mode = .Emit, track_steps = sink != nil || len(redact_paths) > 0 || plan.has_capture, plan = plan, sink = sink, omit = omit, silent = silent, redact = redact, redact_mask = resolve_redact_mask(redact_mask), redact_paths = redact_paths, allocator = allocator, scratch = scratch}
	if len(redact_paths) > 0 && redact_pointer_matches("", redact_paths) {
		if !walk_emit_tok(&w, tt, .String, w.redact_mask) {
			return runtime.Allocator_Error.Out_Of_Memory if w.oom else w.write_err
		}
		return nil
	}
	budget_init(&w.budget, budget); w.steps.allocator = scratch
	walk_loop(&w, root_idx, root_ptr, tt, true)
	if used != nil { used[0] = u64(w.budget.nodes); used[1] = w.budget.steps }
	if w.budget.exceeded.kind != .None { error_destroy(w.first, allocator); return tape.Error(w.budget.exceeded) }
	if w.oom { error_destroy(w.first, allocator); return runtime.Allocator_Error.Out_Of_Memory }
	if w.write_err != nil { error_destroy(w.first, allocator); return w.write_err }
	return w.first if w.first.kind != .None else nil
}

@(private)
Walk_Mode :: enum u8 { Validate, Emit }

@(private)
Walk_State :: struct {
	mode:               Walk_Mode,
	plan:               ^Type_Plan,
	judging:            ^Applied,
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
walk_emit_tok :: #force_inline proc(w: ^Walk_State, tt: ^write.Token_Tape, kind: write.Token_Kind, text: string) -> bool {
	werr := write.token_tape_take(tt, kind, text)
	if werr == nil { return true }
	if _, is_oom := werr.(runtime.Allocator_Error); is_oom { w.oom = true } else { w.write_err = werr }
	return false
}

@(private)
walk_stopped :: #force_inline proc "contextless" (w: ^Walk_State) -> bool {
	return w.oom || w.write_err != nil || w.budget.exceeded.kind != .None || ((w.mode == .Emit || w.sink == nil) && w.first.kind != .None)
}

// Shared after-validator runner used by validation and document loading.
@(private)
run_after_validators :: proc(
	afters: []Validator, val_ptr: rawptr, si: ^Struct_Info,
	rep: ^Report, steps: []tape.Step, at: u64, sink: ^Sink, first: ^Model_Error,
	oom: ^bool, fail_count: ^u64, allocator, scratch: runtime.Allocator, silent, secret: bool,
) {
	report_reset(rep)
	for av in afters { av.call(val_ptr, av.fn, rep) }
	if rep.failed || rep.oom {
		fail_count^ += 1
		_ = emit_report(rep, steps, at, si, sink, first, oom, allocator, scratch, silent, secret)
	}
}

@(private)
Walk_Frame_Kind :: enum u8 { Node, Struct_Fields, Struct_Finish, Close, Field_After, List_Elems, Map_Entries, Run_Judged, Pop_Step, Leave_Depth, Release }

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

@(private = "file")
WALK_INLINE_FRAMES :: 16

@(private)
walk_loop :: proc(w: ^Walk_State, root_idx: i32, root_ptr: rawptr, tt: ^write.Token_Tape, $IS_EMIT: bool) {
	inline_frames: [WALK_INLINE_FRAMES]Walk_Frame = ---
	frames := raw_data(inline_frames[:])
	sp, cap_frames := 0, WALK_INLINE_FRAMES
	defer hook.free_stack(frames, cap_frames, WALK_INLINE_FRAMES, w.scratch)
	push_frame :: #force_inline proc(w: ^Walk_State, frames: ^[^]Walk_Frame, sp, cap_frames: ^int, f: Walk_Frame) -> bool {
		if sp^ == cap_frames^ {
			if hook.grow_stack(frames, cap_frames, WALK_INLINE_FRAMES, w.scratch) != nil { w.oom = true; return false }
		}
		frames^[sp^] = f
		sp^ += 1
		return true
	}
	pop_frame :: #force_inline proc "contextless" (frames: [^]Walk_Frame, sp: ^int) -> Walk_Frame {
		sp^ -= 1
		return frames[sp^]
	}

	w.vals = {backing_allocator = w.scratch, minimum_block_size = 16 << 10}
	defer if w.vals.curr_block != nil { runtime.arena_destroy(&w.vals) }
	if !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Node, node_idx = root_idx, ptr = root_ptr}) { return }

	is_emit :: IS_EMIT
	is_val :: !IS_EMIT
	has_redact_paths := len(w.redact_paths) > 0
	walk: for sp > 0 && !walk_stopped(w) {
		top := &frames[sp - 1]
		switch top.kind {
		case .Pop_Step:    f := pop_frame(frames, &sp); if .Pop_Secret in f.flags && w.secret_depth > 0 { w.secret_depth -= 1 }; pop_step(w)
		case .Leave_Depth: sp -= 1; budget_leave(&w.budget)
		case .Release:     f := pop_frame(frames, &sp); runtime.arena_temp_end(runtime.Arena_Temp{&w.vals, (^runtime.Memory_Block)(f.ptr), uint(f.idx)})
		case .Close:       sp -= 1; _ = walk_emit_tok(w, tt, .Close, ""); budget_leave(&w.budget)
		case .Run_Judged:
			f := pop_frame(frames, &sp)
			if !val_run_judged(w, &w.plan.nodes[f.node_idx], f.node_idx, .Unique in f.flags, f.ptr) { w.fail_count += 1 }
		case .Field_After:
			f := pop_frame(frames, &sp)
			if w.fail_count != f.start_fails { continue }
			fld := &f.si.fields[f.fi]
			run_after_validators(fld.afters, f.ptr, nil, &w.rep, w.steps[:], 0, w.sink, &w.first, &w.oom, &w.fail_count, w.allocator, w.scratch, false, w.secret_depth > 0)
		case .Struct_Finish:
			f := pop_frame(frames, &sp)
			tn := &w.plan.nodes[f.node_idx]
			if tn.judged && !val_run_judged(w, tn, f.node_idx, false, f.ptr) { w.fail_count += 1 }
			if walk_stopped(w) { budget_leave(&w.budget); return }
			if w.fail_count == f.start_fails && len(f.si.validators) > 0 {
				run_after_validators(f.si.validators, f.ptr, f.si, &w.rep, w.steps[:], 0, w.sink, &w.first, &w.oom, &w.fail_count, w.allocator, w.scratch, false, w.secret_depth > 0)
			}
			budget_leave(&w.budget)
		case .Struct_Fields:
			si := top.si
			// Leaf fields are judged/emitted in this loop; a nested node leaves it, as pushing may grow `frames`.
			for top.idx < len(si.fields) {
				fi := top.idx; top.idx += 1
				if is_val && w.omit == nil && .Plain_Leaf in si.stream_fields[fi].flags {
					sf := &si.stream_fields[fi]
					if !budget_node(&w.budget, 0) { return }
					if leaf_passes(w, sf.kind, sf.rule_idx, rawptr(uintptr(top.ptr) + uintptr(sf.offset)), .Not_Null in sf.flags) { continue }
					w.budget.nodes -= 1
				} else if is_emit && w.omit == nil && !w.redact && !has_redact_paths && si.stream_fields[fi].flags & {.Plain_Leaf, .Write_Only} == {.Plain_Leaf} {
					sf := &si.stream_fields[fi]
					p := rawptr(uintptr(top.ptr) + uintptr(sf.offset))
					#partial switch sf.kind {
					case .String:
						if !budget_node(&w.budget, 0) || !walk_emit_tok(w, tt, .Key, si.fields[fi].name) || !walk_emit_tok(w, tt, .String, (^string)(p)^) { return }
						continue
					case .I64:
						buf: [32]u8 = ---
						if !budget_node(&w.budget, 0) || !walk_emit_tok(w, tt, .Key, si.fields[fi].name) || !walk_emit_tok(w, tt, .Number, string(buf[:spell.put_i64(&buf[0], (^i64)(p)^)])) { return }
						continue
					case .Bool:
						if !budget_node(&w.budget, 0) || !walk_emit_tok(w, tt, .Key, si.fields[fi].name) || !walk_emit_tok(w, tt, .True if (^bool)(p)^ else .False, "") { return }
						continue
					case .F64:
						x := (^f64)(p)^
						if !math.is_nan(x) && !math.is_inf(x, 0) {
							buf: [64]u8 = ---
							end, _ := dump_put_f64(&buf[0], x)
							if !budget_node(&w.budget, 0) || !walk_emit_tok(w, tt, .Key, si.fields[fi].name) || !walk_emit_tok(w, tt, .Number, string(buf[:int(uintptr(end) - uintptr(&buf[0]))])) { return }
							continue
						}
					}
				}
				fld := &si.fields[fi]
				if (.Write_Only in fld.flags && (is_emit || w.omit != nil)) || (w.omit != nil && w.omit.fn(w.omit.ctx, si, fi, top.ptr)) { continue }
				if is_emit && !walk_emit_tok(w, tt, .Key, fld.name) { return }
				if !push_step(w, tape.Step(tape.Name(fld.name))) { return }
				if is_emit && ((w.redact && .Secret in fld.flags) || (has_redact_paths && redact_steps_match(w.steps[:], w.redact_paths))) { if !budget_node(&w.budget, 0) { return }; _ = walk_emit_tok(w, tt, .String, w.redact_mask); pop_step(w); continue }
				fdest, field_secret := rawptr(uintptr(top.ptr) + fld.offset), is_val && .Secret in fld.flags
				if field_secret { w.secret_depth += 1 }
				if ftn := leaf_node(w.plan, fld.node); ftn != nil {
					start_fails := w.fail_count
					if !walk_leaf(w, tt, fld.node, ftn, fdest, fld.rule_idx if fld.rule_idx > 0 else ftn.rule_idx, .Not_Null in fld.flags) { return }
					if is_val && w.fail_count == start_fails && len(fld.afters) > 0 {
						run_after_validators(fld.afters, fdest, nil, &w.rep, w.steps[:], 0, w.sink, &w.first, &w.oom, &w.fail_count, w.allocator, w.scratch, false, w.secret_depth > 0)
					}
					if field_secret { w.secret_depth -= 1 }
					if walk_stopped(w) { return }
					pop_step(w); continue
				}
				if w.track_steps && !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Pop_Step, flags = {.Pop_Secret} if field_secret else {}}) { return }
				if is_val && len(fld.afters) > 0 && !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Field_After, si = si, fi = u32(fi), ptr = fdest, start_fails = w.fail_count}) { return }
				if !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Node, node_idx = fld.node, ptr = fdest, field_rule_idx = fld.rule_idx, flags = frame_flags(.Has_Unique in fld.flags, .Not_Null in fld.flags)}) { return }
				continue walk
			}
			ptr := top.ptr; sp -= 1
			if si.capture_idx >= 0 {
				cap_tn := &w.plan.nodes[si.capture_node]
				temp := runtime.arena_temp_begin(&w.vals)
				entries, mbad, merr := collect_sorted_map_entries(w.plan, cap_tn, rawptr(uintptr(ptr) + si.capture_offset), runtime.arena_allocator(&w.vals))
				if mbad || merr != nil { if mbad { _ = walk_fail(w, .Not_A_Member) } else { w.oom = true }; return }
				if len(entries) == 0 { runtime.arena_temp_end(temp) } else if !push_frame(w, &frames, &sp, &cap_frames, release_frame(temp)) || !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Map_Entries, node_idx = cap_tn.child, si = si, entries = entries, flags = {.Capture}}) { return }
			}
		case .List_Elems:
			if top.idx >= top.count { sp -= 1; continue }
			i := top.idx; top.idx += 1
			eptr, etn := rawptr(top.base + uintptr(i) * top.stride), leaf_node(w.plan, top.node_idx)
			if is_val && etn != nil && !etn.judged {
				if !budget_node(&w.budget, 0) { return }
				if leaf_passes(w, etn.kind, etn.rule_idx, eptr, false) { continue }
				w.budget.nodes -= 1
			}
			if !push_step(w, tape.Step(tape.Index(i))) { return }
			if is_emit && has_redact_paths && redact_steps_match(w.steps[:], w.redact_paths) { if !budget_node(&w.budget, 0) { return }; _ = walk_emit_tok(w, tt, .String, w.redact_mask); pop_step(w); continue }
			if etn != nil {
				if !walk_leaf(w, tt, top.node_idx, etn, eptr, etn.rule_idx, false) { return }
				pop_step(w); continue
			}
			elem := Walk_Frame{kind = .Node, node_idx = top.node_idx, ptr = eptr}
			if w.track_steps && !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Pop_Step}) || !push_frame(w, &frames, &sp, &cap_frames, elem) { return }
		case .Map_Entries:
			if top.idx >= len(top.entries) { sp -= 1; continue }
			e := top.entries[top.idx]; top.idx += 1
			if !push_step(w, tape.Step(tape.Name(e.key_text))) { return }
			if .Capture in top.flags && struct_find_field(top.si, e.key_text) >= 0 { _ = walk_fail(w, .Duplicate_Key); pop_step(w); continue }
			if is_emit && !walk_emit_tok(w, tt, .Key, e.key_text) { pop_step(w); return }
			if is_emit && has_redact_paths && redact_steps_match(w.steps[:], w.redact_paths) { if !budget_node(&w.budget, 0) { return }; _ = walk_emit_tok(w, tt, .String, w.redact_mask); pop_step(w); continue }
			if etn := leaf_node(w.plan, top.node_idx); etn != nil {
				if !walk_leaf(w, tt, top.node_idx, etn, e.val_ptr, etn.rule_idx, false) { return }
				pop_step(w); continue
			}
			elem := Walk_Frame{kind = .Node, node_idx = top.node_idx, ptr = e.val_ptr}
			if w.track_steps && !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Pop_Step}) || !push_frame(w, &frames, &sp, &cap_frames, elem) { return }
		case .Node:
			f := pop_frame(frames, &sp); if !budget_node(&w.budget, 0) { return }
			tn := &w.plan.nodes[f.node_idx]; rule_idx := f.field_rule_idx if f.field_rule_idx > 0 else tn.rule_idx; has_unique := .Unique in f.flags || tn.has_unique; ptr := f.ptr
			#partial switch tn.kind {
			case .Maybe, .Ptr:
				inner := ptr if tn.kind == .Maybe else (^rawptr)(ptr)^
				set := maybe_is_set(tn, ptr) if tn.kind == .Maybe else inner != nil
				if !set { if is_emit { _ = walk_emit_tok(w, tt, .Null, "") } else if .Not_Null in f.flags { _ = walk_fail(w, .Wrong_Kind, "", {type = tn.type, text = "non-null"}) } } else {
					if tn.kind == .Ptr && (!budget_enter(&w.budget, 0) || !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Leave_Depth})) { return }
					if !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Node, node_idx = tn.child, ptr = inner, field_rule_idx = rule_idx, flags = frame_flags(has_unique, false), tag = f.tag, fi = f.fi}) { return }
				}
			case .Struct:
				if !budget_enter(&w.budget, 0) || !budget_step(&w.budget, 0) { return }
				si := &w.plan.structs[tn.struct_idx]
				if is_emit {
					if !walk_emit_tok(w, tt, .Object, "") || (f.tag != nil && (!walk_emit_tok(w, tt, .Key, f.tag.tag_key) || !walk_emit_tok(w, tt, .String, f.tag.arms[f.fi].name))) { budget_leave(&w.budget); return }
					if !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Close}) { return }
				} else if tn.judged || len(si.validators) > 0 {
					if !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Struct_Finish, node_idx = f.node_idx, ptr = ptr, si = si, start_fails = w.fail_count}) { return }
				} else if !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Leave_Depth}) { return }
				if !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Struct_Fields, si = si, ptr = ptr}) { return }
			case .Slice, .Dynamic, .Array, .Fixed_List:
				if !budget_enter(&w.budget, 0) || !budget_step(&w.budget, 0) { return }
				base, n := list_span(tn, ptr)
				if is_val {
					if !check_count_leaf(w.plan, rule_idx, u64(n), false, 0, w.steps[:], w.sink, &w.first, &w.oom, w.allocator, w.scratch, false, w.secret_depth > 0) { w.fail_count += 1; if walk_stopped(w) { budget_leave(&w.budget); return } }
					if !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Leave_Depth}) { return }
					if (has_unique || tn.judged) && !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Run_Judged, node_idx = f.node_idx, ptr = ptr, flags = frame_flags(has_unique, false)}) { return }
				} else if !walk_emit_tok(w, tt, .Array, "") { budget_leave(&w.budget); return } else if !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Close}) { return }
				if n > 0 && !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .List_Elems, node_idx = tn.child, base = base, count = n, stride = uintptr(w.plan.nodes[tn.child].size)}) { return }
			case .Map:
				if !budget_enter(&w.budget, 0) || !budget_step(&w.budget, 0) { return }
				rm := (^runtime.Raw_Map)(ptr)
				if is_val && !check_count_leaf(w.plan, rule_idx, u64(rm.len), true, 0, w.steps[:], w.sink, &w.first, &w.oom, w.allocator, w.scratch, false, w.secret_depth > 0) { w.fail_count += 1; if walk_stopped(w) { budget_leave(&w.budget); return } }
				entries: []Sorted_Map_Entry
				temp := runtime.arena_temp_begin(&w.vals)
				if rm.len > 0 { mbad: bool; merr: runtime.Allocator_Error; entries, mbad, merr = collect_sorted_map_entries(w.plan, tn, ptr, runtime.arena_allocator(&w.vals)); if mbad || merr != nil { budget_leave(&w.budget); if mbad { _ = walk_fail(w, .Not_A_Member) } else { w.oom = true }; return } }
				if len(entries) == 0 { runtime.arena_temp_end(temp) } else if !push_frame(w, &frames, &sp, &cap_frames, release_frame(temp)) { return }
				if is_val {
					if !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Leave_Depth}) { return }
					if tn.judged && !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Run_Judged, node_idx = f.node_idx, ptr = ptr}) { return }
				} else if !walk_emit_tok(w, tt, .Object, "") { budget_leave(&w.budget); return } else if !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Close}) { return }
				if len(entries) > 0 && !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Map_Entries, node_idx = tn.child, entries = entries}) { return }
			case .Bit_Set: walk_bit_set(w, tt, f.node_idx, tn, ptr, rule_idx)
			case .Union:
				u := &w.plan.unions[tn.union_idx]; arm_idx := int(read_union_tag(ptr, u.tag_offset, u.tag_size)) - (0 if u.no_nil else 1)
				if arm_idx < 0 {
					if is_emit {
						_ = walk_emit_tok(w, tt, .Null, "")
					} else if tn.judged && !val_run_judged(w, tn, f.node_idx, false, ptr) {
						w.fail_count += 1
					}
				} else if arm_idx >= len(u.arms) { _ = walk_fail(w, .No_Arm) } else {
					arm := u.arms[arm_idx]; tagged := is_emit && u.mode == .Tag && u.tag_key != "" && arm.is_struct && arm.name != ""
					if is_val && tn.judged && !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Run_Judged, node_idx = f.node_idx, ptr = ptr}) { return }
					if !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Node, node_idx = arm.node, ptr = ptr, field_rule_idx = rule_idx, tag = u if tagged else nil, fi = u32(arm_idx)}) { return }
				}
			case .Custom:
				c, ctn := &w.plan.customs[tn.custom_idx], &w.plan.nodes[tn.child]
				temp, vals := runtime.arena_temp_begin(&w.vals), runtime.arena_allocator(&w.vals)
				cbuf, cerr := runtime.mem_alloc(max(ctn.size, 1), ctn.align, vals); if cerr != nil { w.oom = true; return }
				if ck := c.convert_to(c.to, ptr, raw_data(cbuf), vals); ck != .None { _ = walk_fail(w, ck); runtime.arena_temp_end(temp); continue }
				if !push_frame(w, &frames, &sp, &cap_frames, release_frame(temp)) { return }
				if is_val && tn.judged && !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Run_Judged, node_idx = f.node_idx, ptr = ptr}) { return }
				if !push_frame(w, &frames, &sp, &cap_frames, Walk_Frame{kind = .Node, node_idx = tn.child, ptr = raw_data(cbuf), field_rule_idx = rule_idx, flags = frame_flags(has_unique, false), tag = f.tag, fi = f.fi}) { return }
			case: walk_scalar(w, tt, f.node_idx, tn, ptr, rule_idx, .Not_Null in f.flags)
			}
		}
	}
}

// The node when it holds no children, so a walk judges its value in place.
@(private)
leaf_node :: proc "contextless" (plan: ^Type_Plan, idx: i32) -> ^Type_Node {
	tn := &plan.nodes[idx]
	#partial switch tn.kind {
	case .Struct, .Slice, .Dynamic, .Array, .Fixed_List, .Map, .Bit_Set, .Maybe, .Ptr, .Union, .Custom: return nil
	}
	return tn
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
		if v, is_small := small.?; is_small && .Fast in leaf.flags {
			return (!leaf.minimum.set || (v > leaf.minimum.int if leaf.minimum.exclusive else v >= leaf.minimum.int)) &&
			       (!leaf.maximum.set || (v < leaf.maximum.int if leaf.maximum.exclusive else v <= leaf.maximum.int))
		}
		text = string(buf[:spell.put_i64(&buf[0], small.?)]) if small != nil else string(buf[:spell.put_u64(&buf[0], read_unsigned_int(ptr, kind))])
		return rules.judge_number(leaf, text, small) == {}
	case .F32, .F64:
		x := f64((^f32)(ptr)^) if kind == .F32 else (^f64)(ptr)^
		if math.is_nan(x) || math.is_inf(x, 0) { return false }
		if rule_idx <= 0 { return true }
		leaf := &w.plan.leaves[rule_idx - 1]
		if .Fast in leaf.flags && (!leaf.minimum.set || (leaf.minimum.int >= -F64_EXACT_INT_MAX && leaf.minimum.int <= F64_EXACT_INT_MAX)) &&
		   (!leaf.maximum.set || (leaf.maximum.int >= -F64_EXACT_INT_MAX && leaf.maximum.int <= F64_EXACT_INT_MAX)) {
			return (!leaf.minimum.set || (x > f64(leaf.minimum.int) if leaf.minimum.exclusive else x >= f64(leaf.minimum.int))) &&
			       (!leaf.maximum.set || (x < f64(leaf.maximum.int) if leaf.maximum.exclusive else x <= f64(leaf.maximum.int)))
		}
		n: int
		if kind == .F32 { n, _ = spell.put_f32(&buf[0], f32(x)) } else { n, _ = spell.put_f64(&buf[0], x) }
		return rules.judge_number(leaf, string(buf[:n]), nil) == {}
	case: return false
	}
	if rule_idx <= 0 { return true }
	leaf := &w.plan.leaves[rule_idx - 1]
	if leaf.pattern == nil && leaf.formats == {} {
		if n := u64(len(s)); leaf.min_length <= 1 && n >= leaf.min_length && n <= leaf.max_length { return true }
	}
	fails, _ := rules.judge_string(leaf, s, &w.re_scratch if leaf.pattern != nil else nil, 0, w.scratch)
	return fails == {}
}

// Judges a leaf and reports whether the walk goes on.
@(private)
walk_leaf :: proc(w: ^Walk_State, tt: ^write.Token_Tape, node_idx: i32, tn: ^Type_Node, ptr: rawptr, rule_idx: i32, not_null: bool) -> bool {
	if !budget_node(&w.budget, 0) { return false }
	walk_scalar(w, tt, node_idx, tn, ptr, rule_idx, not_null)
	return !walk_stopped(w)
}

@(private)
walk_bit_set :: proc(w: ^Walk_State, tt: ^write.Token_Tape, node_idx: i32, tn: ^Type_Node, ptr: rawptr, rule_idx: i32) {
	is_emit := w.mode == .Emit
	if is_emit { if !budget_enter(&w.budget, 0) { return }; budget_leave(&w.budget); if !walk_emit_tok(w, tt, .Array, "") { return } }
	bytes, cnt := ([^]u8)(ptr)[:tn.size], u64(0); buf: [32]u8 = ---
	for bit in 0 ..< tn.count {
		if (bytes[bit / 8] >> uint(bit % 8)) & 1 == 0 { continue }
		cnt += 1; if !is_emit { continue }
		val, ok := tn.bit_lower + i64(bit), false
		if tn.enum_idx >= 0 {
			ei := &w.plan.enums[tn.enum_idx]
			for ev, i in ei.values { if ev == val { ok = walk_emit_tok(w, tt, .String, ei.names[i]) if ei.by_name else walk_emit_tok(w, tt, .Number, strconv.write_int(buf[:], val, 10)); break } }
		} else { ok = walk_emit_tok(w, tt, .Number, strconv.write_int(buf[:], val, 10)) }
		if !ok && walk_stopped(w) { return }
	}
	if is_emit { _ = walk_emit_tok(w, tt, .Close, ""); return }
	if !check_count_leaf(w.plan, rule_idx, cnt, false, 0, w.steps[:], w.sink, &w.first, &w.oom, w.allocator, w.scratch, false, w.secret_depth > 0) { w.fail_count += 1 }
	if !walk_stopped(w) && tn.judged && !val_run_judged(w, tn, node_idx, false, ptr) { w.fail_count += 1 }
}

@(private)
walk_scalar :: proc(w: ^Walk_State, tt: ^write.Token_Tape, node_idx: i32, tn: ^Type_Node, ptr: rawptr, rule_idx: i32, not_null: bool) {
	is_emit := w.mode == .Emit
	leaf_ok := true
	// A passing leaf reports nothing, so its judging stays here and only a failure goes to `emit_leaf_fails`.
	check_s :: #force_inline proc(w: ^Walk_State, tt: ^write.Token_Tape, rule_idx: i32, s: string) -> bool {
		if w.mode == .Emit { return walk_emit_tok(w, tt, .String, s) }
		if rule_idx <= 0 { return true }
		leaf := &w.plan.leaves[rule_idx - 1]; fails, _ := rules.judge_string(leaf, s, &w.re_scratch if leaf.pattern != nil else nil, 0, w.scratch)
		return fails == {} || emit_leaf_fails(leaf, fails, false, 0, w.steps[:], w.sink, &w.first, &w.oom, w.allocator, w.scratch, false, w.secret_depth > 0)
	}
	check_n :: #force_inline proc(w: ^Walk_State, tt: ^write.Token_Tape, rule_idx: i32, s: string, small: Maybe(i64)) -> bool {
		if w.mode == .Emit { return walk_emit_tok(w, tt, .Number, s) }
		if rule_idx <= 0 { return true }
		leaf := &w.plan.leaves[rule_idx - 1]; fails := rules.judge_number(leaf, s, small)
		return fails == {} || emit_leaf_fails(leaf, fails, false, 0, w.steps[:], w.sink, &w.first, &w.oom, w.allocator, w.scratch, false, w.secret_depth > 0)
	}
	buf: [64]u8 = ---
	#partial switch tn.kind {
	case .Enum:
		ei, ev := &w.plan.enums[tn.enum_idx], read_enum_value(ptr, tn.size, w.plan.enums[tn.enum_idx].ti); found := false
		for val, i in ei.values {
			if val == ev {
				found = true
				if is_emit { leaf_ok = walk_emit_tok(w, tt, .String, ei.names[i]) if ei.by_name else walk_emit_tok(w, tt, .Number, strconv.write_uint(buf[:], u64(ev), 10) if ei.is_unsigned else strconv.write_int(buf[:], ev, 10)) }
				break
			}
		}
		if !found { leaf_ok = false; _ = walk_fail(w, .Not_A_Member) }
	case .String, .Email: leaf_ok = check_s(w, tt, rule_idx, (^string)(ptr)^)
	case .Cstring:
		if cs := (^cstring)(ptr)^; cs == nil { if is_emit { _ = walk_emit_tok(w, tt, .Null, "") } else if not_null { leaf_ok = false; _ = walk_fail(w, .Wrong_Kind, "", {type = tn.type, text = "string"}) } } else { leaf_ok = check_s(w, tt, rule_idx, string(cs)) }
	case .Bytes:
		if !is_emit && rule_idx <= 0 { break }
		raw := (^[]u8)(ptr)^
		need_enc := is_emit
		if !is_emit {
			leaf := &w.plan.leaves[rule_idx - 1]
			if bf := rules.judge_bytes(leaf, raw); bf != {} {
				leaf_ok = emit_leaf_fails(leaf, bf, false, 0, w.steps[:], w.sink, &w.first, &w.oom, w.allocator, w.scratch, false, w.secret_depth > 0)
			}
			need_enc = leaf.pattern != nil || leaf.formats != {}
		}
		if need_enc {
			temp, vals := runtime.arena_temp_begin(&w.vals), runtime.arena_allocator(&w.vals)
			enc, err := encode_base64(raw, vals); if err != nil { w.oom = true; return }
			if is_emit {
				leaf_ok = walk_emit_tok(w, tt, .String, enc)
			} else {
				leaf := &w.plan.leaves[rule_idx - 1]
				fails, _ := rules.judge_string(leaf, enc, &w.re_scratch if leaf.pattern != nil else nil, 0, w.scratch)
				if fails -= {.Too_Short, .Too_Long}; fails != {} {
					leaf_ok = emit_leaf_fails(leaf, fails, false, 0, w.steps[:], w.sink, &w.first, &w.oom, w.allocator, w.scratch, false, w.secret_depth > 0) && leaf_ok
				}
			}
			runtime.arena_temp_end(temp)
		}
	case .Base64, .Hex:
		if !is_emit && rule_idx <= 0 { break }
		temp, vals := runtime.arena_temp_begin(&w.vals), runtime.arena_allocator(&w.vals)
		enc: string; err: runtime.Allocator_Error
		if tn.kind == .Hex { enc, err = encode_hex((^Hex)(ptr)^, vals) } else { enc, err = encode_base64((^[]u8)(ptr)^, vals) }
		if err != nil { w.oom = true; return }
		leaf_ok = check_s(w, tt, rule_idx, enc)
		runtime.arena_temp_end(temp)
	case .Bool, .Bool_Wide:
		if is_emit { _ = walk_emit_tok(w, tt, .True if ((^bool)(ptr)^ if tn.kind == .Bool else read_wide_bool(ptr, tn.size)) else .False, "") }
	case .I8 ..= .U64:
		// A fast leaf judges a small integer by its value alone, so its text is never spelled.
		small: Maybe(i64); text: string
		if tn.kind <= .I64 { small = read_signed_int(ptr, tn.kind) } else if uv := read_unsigned_int(ptr, tn.kind); uv <= u64(max(i64)) { small = i64(uv) }
		if is_emit || rule_idx > 0 && !(small != nil && .Fast in w.plan.leaves[rule_idx - 1].flags) {
			text = string(buf[:spell.put_i64(&buf[0], small.?)]) if small != nil else string(buf[:spell.put_u64(&buf[0], read_unsigned_int(ptr, tn.kind))])
		}
		leaf_ok = check_n(w, tt, rule_idx, text, small)
	case .F32, .F64:
		x := f64((^f32)(ptr)^) if tn.kind == .F32 else (^f64)(ptr)^
		if math.is_nan(x) || math.is_inf(x, 0) { leaf_ok = false; _ = walk_fail(w, .Non_Finite) } else if is_emit || rule_idx > 0 {
			end: [^]u8
			if tn.kind == .F32 { end, _ = dump_put_f32(&buf[0], f32(x)) } else { end, _ = dump_put_f64(&buf[0], x) }
			text := string(buf[:int(uintptr(end) - uintptr(&buf[0]))])
			leaf_ok = walk_emit_tok(w, tt, .Number, text) if is_emit else check_n(w, tt, rule_idx, text, nil)
		}
	case .Number_Text:
		if nt := (^Number_Text)(ptr)^; nt.text == "" { if is_emit { _ = walk_emit_tok(w, tt, .Null, "") } else if not_null { leaf_ok = false; _ = walk_fail(w, .Wrong_Kind, "", {type = tn.type, text = "number"}) } } else { leaf_ok = check_n(w, tt, rule_idx, nt.text, nil) }
	case .Time:
		if s, ok := format_rfc3339_utc((^time.Time)(ptr)^, (^[40]u8)(&buf)); !ok { leaf_ok = false; _ = walk_fail(w, .Bad_Format) } else { leaf_ok = check_s(w, tt, rule_idx, s) }
	case .Uuid:
		if is_emit || rule_idx > 0 { leaf_ok = check_s(w, tt, rule_idx, format_uuid((^uuid.Identifier)(ptr)^, (^[36]u8)(&buf))) }
	case .Decimal:
		d := (^Decimal)(ptr)^; text := d.text if d.text != "" else "0"
		if is_emit { _ = walk_emit_tok(w, tt, .Number, text) } else if !spell.valid_decimal_text(text) { leaf_ok = false; _ = walk_fail(w, .No_Match) } else { leaf_ok = check_n(w, tt, rule_idx, text, nil) }
	case .Value:
		if is_emit {
			if eerr := emit_rules_value_tokens(tt, write.token_tape_take, (^rules.Value)(ptr)^, w.scratch); eerr != nil {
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
	if w.mode == .Validate && !walk_stopped(w) && tn.judged && !val_run_judged(w, tn, node_idx, false, ptr) { w.fail_count += 1 }
}

@(private = "file")
remaining_budget :: proc "contextless" (b: ^Budget_Tracker) -> (rem: tape.Budget, ok: bool) {
	rem = b.limit
	if b.depth >= b.max_depth { b.exceeded = {0, .Depth}; return {}, false }
	rem.depth = b.max_depth - b.depth
	if b.limit.nodes > 0 {
		if b.nodes >= b.limit.nodes { b.exceeded = {0, .Nodes}; return {}, false }
		rem.nodes = b.limit.nodes - b.nodes
	}
	if b.limit.steps > 0 {
		if b.steps >= b.limit.steps { b.exceeded = {0, .Steps}; return {}, false }
		rem.steps = b.limit.steps - b.steps
	}
	return rem, true
}

@(private)
val_run_judged :: proc(w: ^Walk_State, tn: ^Type_Node, node_idx: i32, unique: bool, ptr: rawptr) -> bool {
	if w.judging == nil || node_idx < 0 { return true }
	j := judged_of(w.judging, tn.type, unique, fallback = true); if j == nil { return true }
	rem, rok := remaining_budget(&w.budget); if !rok { return false }
	tt: write.Token_Tape
	if write.token_tape_start(&tt, false, 0, w.scratch) != nil { w.oom = true; return false }
	defer write.token_tape_drop(&tt)
	used: [2]u64
	if eerr := emit_node(w.plan, &tt, node_idx, ptr, nil, nil, w.scratch, w.scratch, silent = true, budget = rem, used = &used); eerr != nil {
		switch e in eerr {
		case runtime.Allocator_Error: w.oom = true; return false
		case tape.Error: if exc, ok := e.(tape.Exceeded); ok { w.budget.exceeded = exc } else { w.oom = true }; return false
		case write.Error: if _, is_oom := e.(runtime.Allocator_Error); is_oom { w.oom = true; return false }; return true
		case Model_Error: error_destroy(e, w.scratch); return true
		}
	}
	w.budget.nodes += u32(used[0]); w.budget.steps += used[1]
	rem, rok = remaining_budget(&w.budget); if !rok { return false }
	sub_doc, terr := write.token_tape_document(&tt); if terr != nil { w.oom = true; return false }
	return run_judged_on_doc(j, &sub_doc, tape.ROOT, w.policy, rem, w.steps[:], w.sink, &w.first, &w.oom, &w.budget.exceeded, w.allocator, w.scratch, false, w.secret_depth > 0)
}
