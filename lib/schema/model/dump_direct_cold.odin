// Cold out-of-line helpers for the direct model dumper: validation pre-check, lazy scratch arena,
// map entry collection, omission, path redaction, error pointer reconstruction, and wrapper unwrapping.
package model

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:strconv"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

@(private, cold, require_results)
dump_check_cold :: #force_no_inline proc(plan: ^Type_Plan, judging: ^Applied, v: rawptr, opts: Dump_Opts, sink: ^Sink, allocator: runtime.Allocator) -> Error {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator, block_size = 16 * 1024)
	defer mem.dynamic_arena_destroy(&arena)
	scr := mem.dynamic_arena_allocator(&arena)
	omit_state := Dump_Omit{plan = plan, opts = opts, scratch = scr}
	defer dump_omit_destroy(&omit_state)
	omit_hook := Omit_Hook{fn = dump_field_omitted, ctx = &omit_state}
	return dump_check_with_omit(plan, judging, v, sink, &omit_hook, opts.validators, allocator, scr)
}

// ---------------------------------------------------------------------------
// Lazy scratch arena & map entry helpers
// ---------------------------------------------------------------------------

@(private, cold, require_results)
dump_scratch_ensure :: #force_no_inline proc(scr: ^^Dump_Scratch, plan: ^Type_Plan, opts: Dump_Opts, allocator: runtime.Allocator) -> (^Dump_Scratch, runtime.Allocator_Error) {
	if scr^ != nil {
		return scr^, nil
	}
	if allocator.procedure == nil {
		return nil, .Out_Of_Memory
	}
	raw, err := runtime.mem_alloc(size_of(Dump_Scratch), align_of(Dump_Scratch), allocator)
	if err != nil || len(raw) < size_of(Dump_Scratch) || raw_data(raw) == nil {
		return nil, err if err != nil else .Out_Of_Memory
	}
	s := (^Dump_Scratch)(raw_data(raw))
	s.allocator = allocator
	mem.dynamic_arena_init(&s.arena, allocator, allocator, block_size = 16 * 1024)
	da := mem.dynamic_arena_allocator(&s.arena)
	s.omit = Dump_Omit{plan = plan, opts = opts, scratch = da}
	s.releases.allocator = da
	scr^ = s
	return s, nil
}

@(private, cold)
dump_scratch_vals :: #force_no_inline proc(s: ^Dump_Scratch) -> ^runtime.Arena {
	if !s.vals_ready {
		s.vals = {backing_allocator = mem.dynamic_arena_allocator(&s.arena), minimum_block_size = 16 << 10}
		s.vals_ready = true
	}
	return &s.vals
}

@(private, cold)
dump_scratch_destroy :: #force_no_inline proc(s: ^Dump_Scratch) {
	dump_omit_destroy(&s.omit)
	if s.vals_ready {
		runtime.arena_destroy(&s.vals)
	}
	mem.dynamic_arena_destroy(&s.arena)
	runtime.mem_free_with_size(s, size_of(Dump_Scratch), s.allocator)
}

@(private, cold)
dump_release_temps :: #force_no_inline proc(s: ^Dump_Scratch, count: int) {
	if s == nil {
		return
	}
	for _ in 0 ..< count {
		if len(s.releases) > 0 {
			runtime.arena_temp_end(pop(&s.releases))
		}
	}
}

@(private, cold, require_results)
dump_open_map_entries :: #force_no_inline proc(
	scr: ^^Dump_Scratch, plan: ^Type_Plan, tn: ^Type_Node, map_ptr: rawptr,
	opts: Dump_Opts, allocator: runtime.Allocator,
) -> (entries: []Sorted_Map_Entry, err: runtime.Allocator_Error) {
	s := dump_scratch_ensure(scr, plan, opts, allocator) or_return
	vals := dump_scratch_vals(s)
	temp := runtime.arena_temp_begin(vals)
	collected, merr := collect_sorted_map_entries(plan, tn, map_ptr, runtime.arena_allocator(vals))
	if merr != nil {
		runtime.arena_temp_end(temp)
		return nil, merr
	}
	if len(collected) == 0 {
		runtime.arena_temp_end(temp)
		return nil, nil
	}
	if _, rerr := append(&s.releases, temp); rerr != nil {
		runtime.arena_temp_end(temp)
		return nil, rerr
	}
	return collected, nil
}

// ---------------------------------------------------------------------------
// Fast omit, path redaction, and error pointer reconstruction
// ---------------------------------------------------------------------------

@(private, cold, require_results)
dump_field_omitted_fast :: #force_no_inline proc(
	plan: ^Type_Plan, si: ^Struct_Info, df: ^Dump_Field, struct_ptr: rawptr,
	opts: Dump_Opts, scr: ^^Dump_Scratch, allocator: runtime.Allocator,
) -> bool {
	if df.flags & {.Omit_Unset, .Omit_Empty, .Optional} == {} {
		return false
	}
	field_ptr := rawptr(uintptr(struct_ptr) + uintptr(df.offset))
	ftn := &plan.nodes[df.node]
	omitted, check_default := field_omitted_non_default(plan, si, int(df.field_idx), df.flags, ftn, struct_ptr, field_ptr, opts)
	if omitted || !check_default {
		return omitted
	}
	s, serr := dump_scratch_ensure(scr, plan, opts, allocator)
	if serr != nil {
		return false
	}
	return dump_field_equals_default(&s.omit, &si.fields[df.field_idx], ftn, field_ptr)
}

@(private, cold, require_results)
dump_count_struct_fields :: #force_no_inline proc(
	plan: ^Type_Plan, si: ^Struct_Info, at: uintptr,
	opts: Dump_Opts, exclude_opt, has_tag: bool,
	scr: ^^Dump_Scratch, allocator: runtime.Allocator,
) -> u64 #no_bounds_check {
	cnt := u64(1) if has_tag else u64(0)
	if si.has_dump_omit || (si.has_optional && exclude_opt) {
		for &df in si.dump_fields[:len(si.dump_fields) - 1] {
			if !dump_field_omitted_fast(plan, si, &df, rawptr(at), opts, scr, allocator) {
				cnt += 1
			}
		}
	} else {
		cnt += u64(len(si.dump_fields) - 1)
	}
	if si.capture_idx >= 0 {
		cnt += u64(typed.raw_map_len((^runtime.Raw_Map)(at + si.capture_offset)^))
	}
	return cnt
}

@(private = "file")
Dump_Path_View :: struct {
	frames: []Dump_Frame,
	cur:    Dump_Frame,
}

@(private = "file")
dump_path_seg_eq :: proc(v: Dump_Path_View, i: int, seg: string) -> bool #no_bounds_check {
	f := v.frames[i] if i < len(v.frames) else v.cur
	#partial switch f.mode {
	case .Struct:
		prev_df := intrinsics.ptr_offset(f.df, -1)
		return pointer_segment_equals(seg, f.si.fields[prev_df.field_idx].name)
	case .List:
		buf: [24]u8 = ---
		return seg == strconv.write_int(buf[:], i64(f.idx - 1), 10)
	case .Map, .Capture_Map:
		entries := ([^]Sorted_Map_Entry)(f.at)
		return pointer_segment_equals(seg, entries[f.idx - 1].key_text)
	}
	return false
}

@(private, cold, require_results)
dump_redact_match :: #force_no_inline proc(frames: []Dump_Frame, cur: Dump_Frame, patterns: []string) -> bool {
	if cur.mode == .Root {
		return false
	}
	view := Dump_Path_View{frames = frames, cur = cur}
	return redact_match(patterns, view, len(frames) + 1, false, dump_path_seg_eq)
}

@(private)
dump_no_spelling :: proc "contextless" () -> Error {
	return write.Error(write.Refused{0, .No_Spelling})
}

@(private = "file", cold)
dump_frame_step :: #force_inline proc "contextless" (f: Dump_Frame) -> tape.Step #no_bounds_check {
	#partial switch f.mode {
	case .Struct:
		prev_df := intrinsics.ptr_offset(f.df, -1)
		return tape.Step(tape.Name(f.si.fields[prev_df.field_idx].name))
	case .List:
		return tape.Step(tape.Index(f.idx - 1))
	case .Map, .Capture_Map:
		entries := ([^]Sorted_Map_Entry)(f.at)
		return tape.Step(tape.Name(entries[f.idx - 1].key_text))
	}
	return tape.Step(tape.Index(0))
}

@(private, cold, require_results)
dump_fail :: #force_no_inline proc(
	frames: []Dump_Frame, cur: Dump_Frame, has_extra: bool, extra_step: tape.Step,
	sink: ^Sink, allocator: runtime.Allocator, kind: Error_Kind, operand := "", want := Want{},
) -> Error {
	if sink == nil && kind != .Duplicate_Key {
		return Model_Error{kind = kind, want = want}
	}
	base_n := 0 if cur.mode == .Root else len(frames) + 1
	total := base_n + (1 if has_extra else 0)
	inline_steps: [64]tape.Step = ---
	steps: []tape.Step
	heap_steps := false
	if total <= len(inline_steps) {
		steps = inline_steps[:total]
	} else {
		mem_steps, aerr := make([]tape.Step, total, allocator)
		if aerr != nil {
			return aerr
		}
		steps = mem_steps
		heap_steps = true
	}
	defer if heap_steps {
		delete(steps, allocator)
	}
	if cur.mode != .Root {
		for i in 0 ..< len(frames) {
			steps[i] = dump_frame_step(frames[i])
		}
		steps[len(frames)] = dump_frame_step(cur)
	}
	if has_extra {
		steps[base_n] = extra_step
	}
	first: Model_Error
	oom := false
	_ = record_failure(sink, &first, &oom, allocator, kind, 0, steps, operand, want, false, false)
	if oom {
		error_destroy(first, allocator)
		return runtime.Allocator_Error.Out_Of_Memory
	}
	return first
}

// ---------------------------------------------------------------------------
// Cold wrappers, scalars, bit_set, and rules.Value
// ---------------------------------------------------------------------------

@(private, cold, require_results)
dump_unwrap_wrappers :: #force_no_inline proc(
	plan: ^Type_Plan,
	node_idx: i32,
	va: uintptr,
	cur_depth: int,
	scr: ^^Dump_Scratch,
	opts: Dump_Opts,
	frames: []Dump_Frame,
	cur: Dump_Frame,
	sink: ^Sink,
	allocator: runtime.Allocator,
) -> (out_node: i32, out_va: uintptr, tag: ^Union_Info, arm: u32, rels: u8, is_null: bool, err: Error) #no_bounds_check {
	nodes := raw_data(plan.nodes)
	nidx := node_idx
	at := va
	ptr_hops := 0
	for _ in 0 ..< tape.DEFAULT_DEPTH {
		tn := &nodes[nidx]
		#partial switch tn.kind {
		case .Maybe:
			if !maybe_is_set(tn, rawptr(at)) {
				return nidx, at, tag, arm, rels, true, nil
			}
			nidx = tn.child
		case .Ptr:
			inner := (^rawptr)(at)^
			if inner == nil {
				return nidx, at, tag, arm, rels, true, nil
			}
			ptr_hops += 1
			if cur_depth + ptr_hops > tape.DEFAULT_DEPTH {
				return nidx, at, tag, arm, rels, false, tape.Error(tape.Exceeded{kind = .Depth})
			}
			nidx = tn.child
			at = uintptr(inner)
		case .Union:
			u := &plan.unions[tn.union_idx]
			arm_idx := int(read_union_tag(rawptr(at), u.tag_offset, u.tag_size)) - (0 if u.no_nil else 1)
			if arm_idx < 0 {
				return nidx, at, tag, arm, rels, true, nil
			}
			if arm_idx >= len(u.arms) {
				return nidx, at, tag, arm, rels, false, dump_fail(frames, cur, false, {}, sink, allocator, .No_Arm)
			}
			ua := u.arms[arm_idx]
			if u.mode == .Tag && u.tag_key != "" && ua.is_struct && ua.name != "" {
				tag = u
				arm = u32(arm_idx)
			} else {
				tag = nil
				arm = 0
			}
			nidx = ua.node
		case .Custom:
			c := &plan.customs[tn.custom_idx]
			ctn := &nodes[tn.child]
			s, serr := dump_scratch_ensure(scr, plan, opts, allocator)
			if serr != nil {
				return nidx, at, tag, arm, rels, false, serr
			}
			vals := dump_scratch_vals(s)
			temp := runtime.arena_temp_begin(vals)
			va_alloc := runtime.arena_allocator(vals)
			cbuf, cerr := runtime.mem_alloc(max(ctn.size, 1), ctn.align, va_alloc)
			if cerr != nil {
				runtime.arena_temp_end(temp)
				return nidx, at, tag, arm, rels, false, cerr
			}
			if ck := c.convert_to(c.to, rawptr(at), raw_data(cbuf), va_alloc); ck != .None {
				runtime.arena_temp_end(temp)
				return nidx, at, tag, arm, rels, false, dump_fail(frames, cur, false, {}, sink, allocator, ck)
			}
			if _, rerr := append(&s.releases, temp); rerr != nil {
				runtime.arena_temp_end(temp)
				return nidx, at, tag, arm, rels, false, rerr
			}
			rels += 1
			nidx = tn.child
			at = uintptr(raw_data(cbuf))
		case:
			return nidx, at, tag, arm, rels, false, nil
		}
	}
	return nidx, at, tag, arm, rels, false, tape.Error(tape.Exceeded{kind = .Depth})
}
