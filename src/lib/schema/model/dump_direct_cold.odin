// Cold paths for the direct model dumper: validation pre-check, lazy scratch arena,
// map entry collection, omission, path redaction, error pointer reconstruction, and wrapper unwrapping.
package model

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

@(private, cold, require_results)
dump_check_cold :: #force_no_inline proc(plan: ^Type_Plan, judging: ^Applied, v: rawptr, opts: Dump_Opts, sink: ^Sink, allocator: runtime.Allocator) -> Error {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator, block_size = 16 * 1024)
	defer mem.dynamic_arena_destroy(&arena)
	return dump_check_run(plan, judging, v, opts, sink, allocator, mem.dynamic_arena_allocator(&arena))
}

// Lazy scratch arena and map entry helpers.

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
	s.vals = {backing_allocator = allocator, minimum_block_size = 16 << 10}
	s.omit = Dump_Omit{plan = plan, opts = opts, scratch = allocator}
	s.releases.allocator = allocator
	scr^ = s
	return s, nil
}

@(private, cold)
dump_scratch_destroy :: #force_no_inline proc(s: ^Dump_Scratch) {
	delete(s.releases)
	dump_omit_destroy(&s.omit)
	runtime.arena_destroy(&s.vals)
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
	opts: Dump_Opts, allocator: runtime.Allocator, rels: u8, err_out: ^Error,
) -> (entries: []Sorted_Map_Entry, ok: bool) {
	if rels == max(u8) {
		err_out^ = tape.Error(tape.Exceeded{kind = .Depth})
		return nil, false
	}
	s, serr := dump_scratch_ensure(scr, plan, opts, allocator)
	if serr != nil {
		err_out^ = serr
		return nil, false
	}
	vals := &s.vals
	temp := runtime.arena_temp_begin(vals)
	collected, mbad, merr := collect_sorted_map_entries(plan, tn, map_ptr, runtime.arena_allocator(vals))
	if mbad || merr != nil {
		runtime.arena_temp_end(temp)
		err_out^ = Model_Error{kind = .Not_A_Member} if mbad else merr
		return nil, false
	}
	if len(collected) == 0 {
		runtime.arena_temp_end(temp)
		return nil, true
	}
	if _, rerr := append(&s.releases, temp); rerr != nil {
		runtime.arena_temp_end(temp)
		err_out^ = rerr
		return nil, false
	}
	return collected, true
}

// Fast omit, path redaction, and error pointer reconstruction.

@(private, cold, require_results)
dump_field_omitted_fast :: #force_no_inline proc(
	plan: ^Type_Plan, si: ^Struct_Info, df: ^Dump_Field, struct_ptr: rawptr,
	opts: Dump_Opts, scr: ^^Dump_Scratch, allocator: runtime.Allocator,
) -> (omitted: bool, err: runtime.Allocator_Error) {
	if df.flags & {.Omit_Unset, .Omit_Empty, .Optional} == {} {
		return false, nil
	}
	field_ptr := rawptr(uintptr(struct_ptr) + uintptr(df.offset))
	ftn := &plan.nodes[df.node]
	check_default: bool
	omitted, check_default = field_omitted_non_default(plan, si, int(df.field_idx), df.flags, ftn, struct_ptr, field_ptr, opts)
	if omitted || !check_default {
		return omitted, nil
	}
	s, serr := dump_scratch_ensure(scr, plan, opts, allocator)
	if serr != nil {
		return false, serr
	}
	omitted = dump_field_equals_default(&s.omit, &si.fields[df.field_idx], ftn, field_ptr)
	if s.omit.oom {
		return false, .Out_Of_Memory
	}
	return omitted, nil
}

@(private, cold, require_results)
dump_count_struct_fields :: #force_no_inline proc(
	plan: ^Type_Plan, si: ^Struct_Info, at: uintptr,
	opts: Dump_Opts, exclude_opt, has_tag: bool,
	scr: ^^Dump_Scratch, allocator: runtime.Allocator,
) -> (u64, runtime.Allocator_Error) #no_bounds_check {
	cnt := u64(1) if has_tag else u64(0)
	if si.has_dump_omit || (si.has_optional && exclude_opt) {
		for &df in si.dump_fields[:len(si.dump_fields) - 1] {
			omitted, err := dump_field_omitted_fast(plan, si, &df, rawptr(at), opts, scr, allocator)
			if err != nil {
				return 0, err
			}
			if !omitted {
				cnt += 1
			}
		}
	} else {
		cnt += u64(len(si.dump_fields) - 1)
	}
	if si.capture_idx >= 0 {
		cnt += u64(typed.raw_map_len((^runtime.Raw_Map)(at + si.capture_offset)^))
	}
	return cnt, nil
}

@(private = "file")
Dump_Path_View :: struct {
	frames: []Dump_Frame,
	cur:    Dump_Frame,
}

@(private = "file")
dump_path_seg_eq :: proc(v: Dump_Path_View, i: int, seg: string) -> bool #no_bounds_check {
	f := v.frames[i] if i < len(v.frames) else v.cur
	return step_seg_eq(dump_frame_step(f), seg)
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

@(private = "file", cold)
frames_have_secret :: proc "contextless" (frames: []Dump_Frame, cur: Dump_Frame) -> bool #no_bounds_check {
	if cur.mode == .Root {
		return false
	}
	for f in frames {
		if f.mode == .Struct && f.si.has_secret && .Secret in intrinsics.ptr_offset(f.df, -1).flags {
			return true
		}
	}
	return cur.mode == .Struct && cur.si.has_secret && .Secret in intrinsics.ptr_offset(cur.df, -1).flags
}

@(private, cold, require_results)
dump_fail :: #force_no_inline proc(
	frames: []Dump_Frame, cur: Dump_Frame, has_extra: bool, extra_step: tape.Step,
	sink: ^Sink, allocator: runtime.Allocator, kind: Error_Kind, operand := "", want := Want{},
) -> Error {
	secret := frames_have_secret(frames, cur)
	if sink == nil && kind != .Duplicate_Key {
		return Model_Error{kind = kind, want = want, secret = secret}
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
	_ = record_failure(sink, &first, &oom, allocator, kind, 0, steps, operand, want, false, secret)
	if oom {
		error_destroy(first, allocator)
		return runtime.Allocator_Error.Out_Of_Memory
	}
	return first
}

// Cold wrappers, scalars, bit_set, and rules.Value.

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
			raw_tag := typed.read_size(at + u.tag_offset, u.tag_size)
			if !u.no_nil && raw_tag == 0 {
				return nidx, at, tag, arm, rels, true, nil
			}
			off := u64(0) if u.no_nil else u64(1)
			if raw_tag >= u64(len(u.arms)) + off {
				return nidx, at, tag, arm, rels, false, dump_fail(frames, cur, false, {}, sink, allocator, .No_Arm)
			}
			arm_idx := int(raw_tag - off)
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
			vals := &s.vals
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
			if rels == max(u8) {
				runtime.arena_temp_end(temp)
				return nidx, at, tag, arm, rels, false, tape.Error(tape.Exceeded{kind = .Depth})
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
