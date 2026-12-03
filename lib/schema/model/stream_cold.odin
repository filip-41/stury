// Cold out-of-line helpers for the streaming loader: container close, duplicate handling, error reporting, and fallback scalars.
package model

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:mem"
import "core:strconv"
import "stury:lib/base/kernel"
import "stury:lib/base/regex"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/schema/rules"

@(private, cold)
stream_alloc_str_slow :: #force_no_inline proc "contextless" (h: ^Stream_Loader, dest: uintptr, src: [^]u8, n: int) -> bool #no_bounds_check {
	context = h.ctx
	raw, err := h.allocator.procedure(h.allocator.data, .Alloc_Non_Zeroed, n, 1, nil, 0)
	if err != nil || len(raw) < n || raw_data(raw) == nil { h.oom = true; return false }
	kernel.copy_short(raw_data(raw), src, n); (^runtime.Raw_String)(dest)^ = {raw_data(raw), n}; h.wrote_alloc = true; return true
}

@(private, cold)
stream_ensure_re :: proc(h: ^Stream_Loader) -> bool {
	if h.re_ready { return true }
	rerr: regex.Error; h.re_scratch, rerr = regex.scratch_make(regex.spill_allocator(h.re_spill))
	if rerr.kind != .None { h.oom = true; return false }
	h.re_ready = true; return true
}

@(private, cold)
stream_finish_action :: proc "contextless" (h: ^Stream_Loader, s: hook.Regs) -> (hook.Regs, hook.Action) {
	if stream_stopped(h) { return s, .Stop }
	if h.frames[h.sp - 1].kind == .Map { return stream_map_finish_entry(h, s) }
	return s, .Next
}

@(private, cold)
stream_finish_scalar :: proc(h: ^Stream_Loader, s: hook.Regs, sf: ^Stream_Field, dest: uintptr, at: u64, ok: bool) -> (hook.Regs, hook.Action) {
	if stream_stopped(h) { return s, .Stop }
	if ok && .Has_After in sf.flags && !stream_run_field_after(h, sf, dest, at) { return s, .Stop }
	if h.frames[h.sp - 1].kind == .Map { return stream_map_finish_entry(h, s) }
	return s, .Next
}

@(private, cold)
stream_decode_token_text :: proc(h: ^Stream_Loader, t: tape.Token, buf: []u8) -> (s: string, owned, ok: bool) {
	if t.spelling & tape.SPELLING_DECODE == 0 { return string(h.base[t.lo:][:t.n]), false, true }
	src := h.base[:h.src_len]
	if out, dok := h.format.decode(src, t, buf, nil); dok { return out, false, true }
	room := h.format.room(src, t, nil) if h.format.room != nil else int(t.n); if room <= 0 { return "", false, false }
	heap, err := make([]u8, room, h.scratch); if err != nil { h.oom = true; return "", false, false }
	out, dok := h.format.decode(src, t, heap, nil); if !dok { delete(heap, h.scratch); return "", false, false }
	return out, true, true
}

@(private, cold)
stream_key_miss :: #force_no_inline proc "contextless" (h: ^Stream_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx; f := &h.frames[h.sp - 1]; buf: [128]u8 = ---
	key, owned, ok := stream_decode_token_text(h, t, buf[:]); if !ok { return s, .Stop }
	if f.kind == .Map {
		if f.fflags & SF_KEY_OWNED != 0 { delete(f.cur_key, h.scratch); f.fflags &~= SF_KEY_OWNED }
		f.cur_key = ""
		if !owned && len(key) > 0 && uintptr(raw_data(key)) >= uintptr(&buf[0]) && uintptr(raw_data(key)) < uintptr(&buf[0]) + uintptr(len(buf)) {
			heap, herr := make([]u8, len(key), h.scratch)
			if herr != nil { h.oom = true; return s, .Stop }
			copy(heap, key)
			key, owned = string(heap), true
		} else if len(key) == 0 {
			key = ""
		}
		f.cur_key, f.key_at, f.start_fails = key, t.lo, h.fail_count; f.fflags &~= SF_KEY_VALID
		if owned { f.fflags |= SF_KEY_OWNED }
		tn := &h.plan.nodes[f.node_idx]; ktn, vtn := &h.plan.nodes[tn.key_node], &h.plan.nodes[tn.child]
		mem.zero(f.data, max(ktn.size, 1)); mem.zero(f.val_buf, max(vtn.size, 1)); f.count += 1
		if !stream_decode_map_key(h, ktn, key, f.data, t.lo) { return s, .Stop if stream_stopped(h) else .Skip }
		f.fflags |= SF_KEY_VALID; return s, .Next
	}
	defer if owned { delete(key, h.scratch) }
	si := f.si; fi := struct_find_field(si, key)
	if fi < 0 || .Read_Only in si.fields[fi].flags {
		if si.forbid_extra {
			if h.policy != .Refuse { h.fallback = true; return s, .Stop }
			if !stream_fail(h, .Not_Allowed, t.lo, "", {}, extra_step = tape.Step(tape.Name(key))) { return s, .Stop }
		}
		return s, .Skip
	}
	r := s; r.b = u64(uintptr(&si.stream_fields[fi]) + size_of(Stream_Field)); return r, .Next
}

@(private, cold)
stream_skip_container :: proc "contextless" (h: ^Stream_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	if t.kind != .Object && t.kind != .Array { return s, .Next }
	if h.policy != .Refuse {
		if h.sp == h.room && !stream_frames_grow(h) { h.oom = true; return s, .Stop }
		f := &h.frames[h.sp]; h.sp += 1; f.a, f.b, f.c, f.kind, f.fflags, f.seen = s.a, s.b, s.c, .Skipped, 0, {}
	}
	return s, .Skip
}

@(private, cold)
stream_dup_field :: #force_no_inline proc "contextless" (h: ^Stream_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	if h.policy == .Last { h.fallback = true; return s, .Stop }
	return stream_skip_container(h, s, t)
}

@(private, cold)
stream_mark_seen_hi :: #force_no_inline proc "contextless" (h: ^Stream_Loader, f: ^Stream_Frame, fi: int) -> bool {
	if fields_set_has(f.seen, fi) { return false }
	context = h.ctx
	if fields_set_set(&f.seen, fi, len(f.si.fields), h.scratch) != nil { h.oom = true; return false }
	return true
}

@(private, cold)
stream_frames_grow :: #force_no_inline proc "contextless" (h: ^Stream_Loader) -> bool {
	context = h.ctx; next_cap := h.room * 2
	raw, err := runtime.mem_alloc_non_zeroed(next_cap * size_of(Stream_Frame), align_of(Stream_Frame), h.scratch)
	if err != nil || raw_data(raw) == nil { return false }
	grown := ([^]Stream_Frame)(raw_data(raw))
	intrinsics.mem_copy_non_overlapping(grown, h.frames, h.room * size_of(Stream_Frame))
	if h.frames != h.home { runtime.mem_free_with_size(h.frames, h.room * size_of(Stream_Frame), h.scratch) }
	h.frames, h.room = grown, next_cap; return true
}

@(private, cold)
stream_container_elem :: #force_no_inline proc "contextless" (h: ^Stream_Loader, s: ^hook.Regs, t: tape.Token, out_dest: ^uintptr) -> (bool, hook.Action) {
	context = h.ctx; f := &h.frames[h.sp - 1]
	#partial switch f.kind {
	case .Map:
		if f.fflags & SF_KEY_VALID == 0 { _, act := stream_skip_container(h, s^, t); return false, act }
		out_dest^ = uintptr(f.val_buf); return true, .Next
	case .Slice, .Dynamic:
		if f.count == f.cap {
			next_cap := max(4, f.cap * 2); ctn := &h.plan.nodes[h.plan.nodes[f.node_idx].child]
			raw, err := runtime.mem_alloc(next_cap * max(int(f.stride), 1), ctn.align, h.allocator)
			if err != nil { h.oom = true; return false, .Stop }
			if f.data != nil {
				if f.count > 0 && f.stride > 0 { intrinsics.mem_copy_non_overlapping(raw_data(raw), f.data, f.count * int(f.stride)) }
				runtime.mem_free(f.data, h.allocator)
			}
			f.data, f.cap, h.wrote_alloc = raw_data(raw), next_cap, true
		}
		out_dest^ = uintptr(f.data) + uintptr(f.count) * uintptr(f.stride); f.count += 1
		s.a, s.c = u64(uintptr(f.data)) + u64(f.cap) * u64(f.stride), u64(out_dest^) + u64(f.stride); return true, .Next
	case .Array, .Fixed_List:
		idx := f.count; f.count += 1
		if idx >= f.cap { _, act := stream_skip_container(h, s^, t); return false, act }
		out_dest^ = uintptr(f.data) + uintptr(idx) * uintptr(f.stride); return true, .Next
	}
	return false, .Stop
}

@(private, cold)
stream_map_finish_entry :: #force_no_inline proc "contextless" (h: ^Stream_Loader, s: hook.Regs) -> (hook.Regs, hook.Action) {
	context = h.ctx; f := &h.frames[h.sp - 1]
	if f.fflags & SF_KEY_VALID == 0 { return s, .Next }
	f.fflags &~= SF_KEY_VALID
	tn := &h.plan.nodes[f.node_idx]; ktn, vtn := &h.plan.nodes[tn.key_node], &h.plan.nodes[tn.child]
	if h.fail_count != f.start_fails || (h.first.kind != .None && !h.has_val) {
		free_value(f.data, ktn.ti, h.allocator); free_value(f.val_buf, vtn.ti, h.allocator); return s, .Next
	}
	m_info := runtime.type_info_base(tn.ti).variant.(^runtime.Type_Info_Map)
	rm := (^runtime.Raw_Map)(f.target); if rm.allocator.procedure == nil { rm.allocator = h.allocator }
	if rm.len > 0 {
		if existing := map_entry(rm, m_info^, f.data); existing != nil {
			free_value(f.data, ktn.ti, h.allocator); free_value(existing, vtn.ti, h.allocator)
			if vtn.size > 0 { mem.copy(existing, f.val_buf, vtn.size) }
			mem.zero(f.val_buf, max(vtn.size, 1)); h.wrote_alloc = true; return s, .Next
		}
	}
	if _, merr := typed.raw_map_set(rm, m_info.map_info, f.data, f.val_buf); merr != nil {
		free_value(f.data, ktn.ti, h.allocator); free_value(f.val_buf, vtn.ti, h.allocator); h.oom = true; return s, .Stop
	}
	mem.zero(f.data, max(ktn.size, 1)); mem.zero(f.val_buf, max(vtn.size, 1)); h.wrote_alloc = true; return s, .Next
}

@(private)
stream_close :: #force_no_inline proc "contextless" (h: ^Stream_Loader, f: ^Stream_Frame, t: tape.Token) -> (hook.Regs, hook.Action) {
	context = h.ctx; ret := hook.Regs{f.a, f.b, f.c}
	if f.kind != .Skipped { h.budget.depth -= 1 + u32(f.fflags >> 3) }
	#partial switch f.kind {
	case .Struct:
		defer if len(f.seen.wide) > 0 { delete(f.seen.wide, h.scratch); f.seen.wide = nil }
		si := f.si
		if si.has_fields_set && (h.first.kind == .None || h.has_val) {
			fs := (^Fields_Set)(uintptr(f.target) + si.fields_set_offset); fs.bits = f.seen.bits
			if len(f.seen.wide) > 0 {
				wcopy, werr := make([]u64, len(f.seen.wide), h.allocator); if werr != nil { h.oom = true; return ret, .Stop }
				copy(wcopy, f.seen.wide); fs.wide = wcopy; h.wrote_alloc = true
			}
		}
		close_at := t.lo + 1
		for miss_def := si.def_mask0 & ~f.seen.bits[0]; miss_def != 0; miss_def &= miss_def - 1 {
			if h.first.kind == .None || h.has_val {
				fld := &si.fields[intrinsics.count_trailing_zeros(miss_def)]
				if fld.make_default(rawptr(uintptr(f.target) + fld.offset), fld.default_data, h.allocator) != nil { h.oom = true; return ret, .Stop }
				h.wrote_alloc = true
			}
		}
		for miss_req := si.req_mask0 & ~f.seen.bits[0]; miss_req != 0; miss_req &= miss_req - 1 {
			_ = stream_fail_at_depth(h, h.sp + 1, .Missing_Field, close_at, "", {}, extra_step = tape.Step(tape.Name(si.fields[intrinsics.count_trailing_zeros(miss_req)].name)))
			if stream_stopped(h) { return ret, .Stop }
		}
		if si.has_req_hi || si.has_def_hi {
			for fi in 64 ..< len(si.fields) {
				fld := &si.fields[fi]; if fields_set_has(f.seen, fi) || .Read_Only in fld.flags { continue }
				if .Has_Default in fld.flags {
					if h.first.kind == .None || h.has_val {
						if fld.make_default(rawptr(uintptr(f.target) + fld.offset), fld.default_data, h.allocator) != nil { h.oom = true; return ret, .Stop }
						h.wrote_alloc = true
					}
				} else if .Required in fld.flags {
					_ = stream_fail_at_depth(h, h.sp + 1, .Missing_Field, close_at, "", {}, extra_step = tape.Step(tape.Name(fld.name)))
					if stream_stopped(h) { return ret, .Stop }
				}
			}
		}
		if len(si.validators) > 0 && h.fail_count == f.start_fails {
			stream_ensure_report(h); for sv in si.validators { sv.call(f.target, sv.fn, &h.rep) }
			if !stream_emit_report(h, h.sp + 1, f.open_at, si) { return ret, .Stop }
		}
	case .Slice, .Dynamic, .Array, .Fixed_List:
		tn := &h.plan.nodes[f.node_idx]
		#partial switch f.kind {
		case .Slice:
			if f.count > 0 && f.count < f.cap && f.stride > 0 {
				if exact, err := runtime.mem_alloc_non_zeroed(f.count * int(f.stride), h.plan.nodes[tn.child].align, h.allocator); err == nil {
					intrinsics.mem_copy_non_overlapping(raw_data(exact), f.data, f.count * int(f.stride)); runtime.mem_free(f.data, h.allocator); f.data = raw_data(exact)
				}
			}
			(^runtime.Raw_Slice)(f.target)^ = {f.data, f.count}; f.data = nil
		case .Dynamic:    (^runtime.Raw_Dynamic_Array)(f.target)^ = {f.data, f.count, f.cap, h.allocator}; f.data = nil
		case .Fixed_List: (^int)(uintptr(f.target) + tn.len_offset)^ = min(f.count, tn.count)
		}
		if (tn.kind == .Array && f.count < tn.count) || ((tn.kind == .Array || tn.kind == .Fixed_List) && f.count > tn.count) {
			_ = stream_fail_at_depth(h, h.sp + 1, .Too_Few if f.count < tn.count else .Too_Many, f.open_at)
			if stream_stopped(h) { return ret, .Stop }
		} else if !stream_check_count_leaf(h, h.sp + 1, f.rule_idx, u64(f.count), false, f.open_at) && stream_stopped(h) { return ret, .Stop }
	case .Map:
		if f.fflags & SF_KEY_OWNED != 0 { delete(f.cur_key, h.scratch); f.fflags &~= SF_KEY_OWNED }
		if f.data != nil { runtime.mem_free(f.data, h.scratch); f.data = nil }
		if f.val_buf != nil { runtime.mem_free(f.val_buf, h.scratch); f.val_buf = nil }
		if !stream_check_count_leaf(h, h.sp + 1, f.rule_idx, u64(f.count), true, f.open_at) && stream_stopped(h) { return ret, .Stop }
	}
	if f.fflags & SF_HAS_AFTER != 0 && h.fail_count == f.start_fails {
		if pf := &h.frames[h.sp - 1]; pf.kind == .Struct {
			stream_ensure_report(h); fld := &pf.si.fields[f.parent_fi]; field_ptr := rawptr(uintptr(pf.target) + fld.offset)
			run_field_validators(fld.afters, fld.named_validators, field_ptr, h.plan.nodes[fld.node].ti, h.validators, &h.rep)
			if !stream_emit_report(h, h.sp + 1, f.open_at, nil) { return ret, .Stop }
		}
	}
	if h.frames[h.sp - 1].kind == .Map { return stream_map_finish_entry(h, ret) }
	return ret, .Next
}

@(private, cold)
stream_ensure_report :: proc(h: ^Stream_Loader) {
	if !h.rep_ready { report_init(&h.rep, h.scratch); h.rep_ready = true } else { report_reset(&h.rep) }
}

@(private, cold)
stream_is_secret :: proc "contextless" (h: ^Stream_Loader, sp: int, sf: ^Stream_Field = nil) -> bool {
	if !h.plan.has_secrets { return false }
	if sf != nil && .Secret in sf.flags { return true }
	for i in 1 ..< sp { if parent := &h.frames[i - 1]; parent.kind == .Struct && .Secret in parent.si.fields[h.frames[i].parent_fi].flags { return true } }
	return false
}

@(private, cold)
stream_emit_report :: proc(h: ^Stream_Loader, sp: int, at: u64, si: ^Struct_Info, sf: ^Stream_Field = nil) -> bool {
	if !h.rep.failed && !h.rep.oom { return true }
	h.fail_count += 1; steps_buf: [32]tape.Step = ---
	steps, owned := stream_build_steps(h, sp, steps_buf[:], sf); defer if owned { delete(steps, h.scratch) }
	_ = emit_report(&h.rep, steps, at, si, h.sink, &h.first, &h.oom, h.allocator, h.scratch, false, stream_is_secret(h, sp, sf))
	return !stream_stopped(h)
}

@(private, cold)
stream_emit_leaf_fails :: proc(h: ^Stream_Loader, sp: int, leaf: ^rules.Leaf, fails: bit_set[rules.Error_Kind; u64], members: bool, at: u64, sf: ^Stream_Field) -> bool {
	h.fail_count += 1; steps_buf: [32]tape.Step = ---
	steps, owned := stream_build_steps(h, sp, steps_buf[:], sf); defer if owned { delete(steps, h.scratch) }
	_ = emit_leaf_fails(leaf, fails, members, at, steps, h.sink, &h.first, &h.oom, h.allocator, h.scratch, false, stream_is_secret(h, sp, sf))
	return false
}

@(private, cold)
stream_check_count_leaf :: proc(h: ^Stream_Loader, sp: int, rule_idx: i32, n: u64, members: bool, at: u64) -> bool {
	if rule_idx <= 0 { return true }
	leaf := &h.plan.leaves[rule_idx - 1]
	fails := rules.judge_count(n, leaf.min_members if members else leaf.min_items, leaf.max_members if members else leaf.max_items)
	return true if fails == {} else stream_emit_leaf_fails(h, sp, leaf, fails, members, at, nil)
}

@(private, cold)
stream_check_num_leaf :: proc(h: ^Stream_Loader, rule_idx: i32, text: string, small: Maybe(i64), at: u64, sf: ^Stream_Field) -> bool {
	if rule_idx <= 0 { return true }
	leaf := &h.plan.leaves[rule_idx - 1]; fails := rules.judge_number(leaf, text, small)
	return true if fails == {} else stream_emit_leaf_fails(h, h.sp, leaf, fails, false, at, sf)
}

@(private, cold)
stream_run_field_after :: #force_no_inline proc "contextless" (h: ^Stream_Loader, sf: ^Stream_Field, dest: uintptr, at: u64) -> bool {
	context = h.ctx; pf := &h.frames[h.sp - 1]; if pf.kind != .Struct { return true }
	stream_ensure_report(h); fld := &pf.si.fields[sf.field_idx]
	run_field_validators(fld.afters, fld.named_validators, rawptr(dest), h.plan.nodes[fld.node].ti, h.validators, &h.rep)
	return stream_emit_report(h, h.sp, at, nil, sf)
}

@(private, cold)
stream_build_steps :: proc(h: ^Stream_Loader, sp: int, buf: []tape.Step, leaf_sf: ^Stream_Field = nil, extra_step: Maybe(tape.Step) = nil) -> (steps: []tape.Step, owned: bool) {
	n := 0; dyn: [dynamic]tape.Step
	push :: proc(h: ^Stream_Loader, buf: []tape.Step, n: ^int, dyn: ^[dynamic]tape.Step, owned: ^bool, st: tape.Step) {
		if !owned^ {
			if n^ < len(buf) { buf[n^] = st; n^ += 1; return }
			dyn^ = make([dynamic]tape.Step, 0, len(buf) * 2, h.scratch); append(dyn, ..buf[:n^]); owned^ = true
		}
		_, _ = append(dyn, st)
	}
	frame_step :: proc(f: ^Stream_Frame, field_idx: u16) -> (tape.Step, bool) {
		#partial switch f.kind {
		case .Struct:                                return tape.Name(f.si.fields[field_idx].name), true
		case .Slice, .Dynamic, .Array, .Fixed_List:  return tape.Index(f.count - 1), true
		case .Map:                                   return tape.Name(f.cur_key), true
		}
		return {}, false
	}
	for i in 1 ..< sp { if st, ok := frame_step(&h.frames[i - 1], h.frames[i].parent_fi); ok { push(h, buf, &n, &dyn, &owned, st) } }
	if sp > 0 && leaf_sf != nil {
		if top := &h.frames[sp - 1]; top.kind != .Struct || .Is_Root not_in leaf_sf.flags {
			if st, ok := frame_step(top, leaf_sf.field_idx); ok { push(h, buf, &n, &dyn, &owned, st) }
		}
	}
	if ex, has_ex := extra_step.?; has_ex { push(h, buf, &n, &dyn, &owned, ex) }
	return dyn[:] if owned else buf[:n], owned
}

@(private, cold)
stream_fail :: #force_no_inline proc(h: ^Stream_Loader, kind: Error_Kind, at: u64, operand := "", want := Want{}, sf: ^Stream_Field = nil, extra_step: Maybe(tape.Step) = nil) -> bool {
	return stream_fail_at_depth(h, h.sp, kind, at, operand, want, sf, extra_step)
}

@(private, cold)
stream_fail_at_depth :: proc(h: ^Stream_Loader, sp: int, kind: Error_Kind, at: u64, operand := "", want := Want{}, sf: ^Stream_Field = nil, extra_step: Maybe(tape.Step) = nil) -> bool {
	h.fail_count += 1; buf: [32]tape.Step = ---
	steps, owned := stream_build_steps(h, sp, buf[:], sf, extra_step); defer if owned { delete(steps, h.scratch) }
	sec := stream_is_secret(h, sp, sf)
	if !sec && h.plan.has_secrets {
		if ex, has_ex := extra_step.?; has_ex {
			if nm, is_nm := ex.(tape.Name); is_nm && sp > 0 && h.frames[sp - 1].kind == .Struct {
				if fi := struct_find_field(h.frames[sp - 1].si, string(nm)); fi >= 0 { sec = .Secret in h.frames[sp - 1].si.fields[fi].flags }
			}
		}
	}
	return record_failure(h.sink, &h.first, &h.oom, h.allocator, kind, at, steps, operand, want, false, sec)
}

@(private, cold)
stream_check_string_report :: #force_no_inline proc "contextless" (h: ^Stream_Loader, sf: ^Stream_Field, leaf: ^rules.Leaf, s: string, init_fails: rules.Failures, at: u64) -> bool {
	context = h.ctx; fails := init_fails
	if leaf.formats != {} {
		fmt_leaf := rules.Leaf{formats = leaf.formats, max_length = max(u64)}
		fmt_fails, _ := rules.judge_string(&fmt_leaf, s, nil, 0, h.scratch)
		if .No_Memory in fmt_fails { h.oom = true; return false }
		fails += fmt_fails
	}
	return true if fails == {} else stream_emit_leaf_fails(h, h.sp, leaf, fails, false, at, sf)
}

@(private, cold)
stream_scalar_env :: proc(h: ^Stream_Loader, sf: ^Stream_Field) -> Scalar_Env {
	return {plan = h.plan, re_scratch = &h.re_scratch, stream = h, stream_sf = sf, sink = h.sink, first = &h.first, oom = &h.oom, fail_count = &h.fail_count, allocator = h.allocator, scratch = h.scratch, has_val = h.has_val}
}

@(private, cold)
stream_string_decoded :: #force_no_inline proc "contextless" (h: ^Stream_Loader, s: hook.Regs, t: tape.Token, sf: ^Stream_Field, dest: uintptr) -> (hook.Regs, hook.Action) {
	context = h.ctx; buf: [256]u8 = ---
	text, owned, dok := stream_decode_token_text(h, t, buf[:]); if !dok { return s, .Stop }
	defer if owned { delete(text, h.scratch) }
	env := stream_scalar_env(h, sf)
	ok := decode_scalar_common(&env, &h.plan.nodes[sf.node], rawptr(dest), sf.rule_idx, .Not_Null in sf.flags, t.lo, .String, text)
	h.wrote_alloc ||= env.wrote
	return stream_finish_scalar(h, s, sf, dest, t.lo, ok)
}

@(private, cold)
stream_number_fail :: #force_no_inline proc "contextless" (h: ^Stream_Loader, s: hook.Regs, t: tape.Token, sf: ^Stream_Field, v: i64) -> (hook.Regs, hook.Action) {
	context = h.ctx; leaf := &h.plan.leaves[sf.rule_idx - 1]; fails: rules.Failures
	if leaf.minimum.set && (v < leaf.minimum.int || (v == leaf.minimum.int && leaf.minimum.exclusive)) { fails += {.Below_Minimum} }
	if leaf.maximum.set && (v > leaf.maximum.int || (v == leaf.maximum.int && leaf.maximum.exclusive)) { fails += {.Above_Maximum} }
	_ = stream_emit_leaf_fails(h, h.sp, leaf, fails, false, t.lo, sf)
	return stream_finish_action(h, s)
}

@(private, cold)
stream_number_text :: proc(h: ^Stream_Loader, t: tape.Token, buf: []u8) -> (s: string, owned, ok, non_finite: bool) {
	raw := string(h.base[t.lo:][:t.n])
	if t.spelling == 0 && rules.valid_decimal_text(raw) { return raw, false, true, false }
	if h.format.number != nil {
		num := h.format.number(h.base[:h.src_len], t)
		#partial switch num.kind {
		case .Int:   return ("-0" if (num.bits == 0 && len(raw) > 0 && raw[0] == '-') else strconv.write_int(buf, i64(num.bits), 10)), false, true, false
		case .Uint:  return strconv.write_uint(buf, num.bits, 10), false, true, false
		case .Float: if f := transmute(f64)num.bits; math.is_nan(f) || math.is_inf(f, 0) { return "", false, false, true }
		}
	}
	if rules.valid_decimal_text(raw) { return raw, false, true, false }
	Noted_Alloc :: struct { backing: runtime.Allocator, refused: bool }
	noted_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, align: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
		n := (^Noted_Alloc)(data)
		out, err := n.backing.procedure(n.backing.data, mode, size, align, old, old_size, loc)
		if err == .Out_Of_Memory { n.refused = true }
		return out, err
	}
	na := Noted_Alloc{backing = h.scratch}
	ns, nown, nok := rules.normalize_decimal_text(raw, buf, {noted_proc, &na})
	if !nok && na.refused { h.oom = true }
	return ns if nok else "", nown if nok else false, nok, false
}

@(private, cold)
stream_finish_num_leaf_cold :: proc(h: ^Stream_Loader, s: hook.Regs, t: tape.Token, sf: ^Stream_Field, small: Maybe(i64)) -> (hook.Regs, hook.Action) {
	nbuf: [64]u8 = ---; ns, nown, nok, nf := stream_number_text(h, t, nbuf[:]); defer if nown { delete(ns, h.scratch) }
	if h.oom { return s, .Stop }
	ok := false
	if nf { _ = stream_fail(h, .Non_Finite, t.lo, sf = sf) } else if nok { ok = stream_check_num_leaf(h, sf.rule_idx, ns, small, t.lo, sf) }
	return stream_finish_scalar(h, s, sf, uintptr(s.c) + uintptr(sf.offset), t.lo, ok)
}

@(private, cold)
stream_number_leaf_cold :: #force_no_inline proc "contextless" (h: ^Stream_Loader, s: hook.Regs, t: tape.Token, sf: ^Stream_Field, v: i64) -> (hook.Regs, hook.Action) {
	context = h.ctx; return stream_finish_num_leaf_cold(h, s, t, sf, v)
}

@(private, cold)
stream_f64_leaf_cold :: #force_no_inline proc "contextless" (h: ^Stream_Loader, s: hook.Regs, t: tape.Token, sf: ^Stream_Field, fv: f64) -> (hook.Regs, hook.Action) {
	context = h.ctx; leaf := &h.plan.leaves[sf.rule_idx - 1]
	if leaf.fast && leaf.minimum.int >= -F64_EXACT_INT_MAX && leaf.minimum.int <= F64_EXACT_INT_MAX && leaf.maximum.int >= -F64_EXACT_INT_MAX && leaf.maximum.int <= F64_EXACT_INT_MAX {
		if !(leaf.minimum.set && fv == f64(leaf.minimum.int)) && !(leaf.maximum.set && fv == f64(leaf.maximum.int)) {
			fails: rules.Failures
			if leaf.minimum.set && fv < f64(leaf.minimum.int) { fails += {.Below_Minimum} }
			if leaf.maximum.set && fv > f64(leaf.maximum.int) { fails += {.Above_Maximum} }
			if fails != {} { _ = stream_emit_leaf_fails(h, h.sp, leaf, fails, false, t.lo, sf); return stream_finish_action(h, s) }
		}
	}
	return stream_finish_num_leaf_cold(h, s, t, sf, nil)
}

@(private, cold)
stream_number_cold :: #force_no_inline proc "contextless" (h: ^Stream_Loader, s: hook.Regs, t: tape.Token, sf: ^Stream_Field, dest: uintptr) -> (hook.Regs, hook.Action) {
	context = h.ctx; nbuf: [64]u8 = ---; ns, nown, nok, nf := stream_number_text(h, t, nbuf[:]); defer if nown { delete(ns, h.scratch) }
	if h.oom { return s, .Stop }
	env := stream_scalar_env(h, sf)
	ok := decode_scalar_common(&env, &h.plan.nodes[sf.node], rawptr(dest), sf.rule_idx, .Not_Null in sf.flags, t.lo, .Non_Finite if nf else (.Number if nok else .Wrong), ns)
	return stream_finish_scalar(h, s, sf, dest, t.lo, ok)
}

@(private, cold)
stream_decode_map_key :: proc(h: ^Stream_Loader, ktn: ^Type_Node, text: string, dest: rawptr, at: u64) -> bool {
	k := parse_map_key_text(h.plan, ktn, text, dest, h.allocator)
	if k == .None { return true }
	if k == .No_Memory { h.oom = true; return false }
	return stream_fail(h, k, at, "", {ktn.type, type_name_short(ktn.ti)} if (k == .Wrong_Kind && ktn.kind >= .I8 && ktn.kind <= .U64) else {}, extra_step = tape.Step(tape.Name(text)))
}

@(private, cold)
stream_indirect :: #force_no_inline proc "contextless" (h: ^Stream_Loader, s: hook.Regs, t: tape.Token, orig_sf: ^Stream_Field, orig_dest: uintptr) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx
	cur_node, cur_rule, not_null, dest, ptr_depth, opened := orig_sf.node, orig_sf.rule_idx, .Not_Null in orig_sf.flags, orig_dest, u32(0), false
	defer if !opened { h.budget.depth -= ptr_depth }

	for {
		tn := &h.plan.nodes[cur_node]; if tn.kind != .Maybe && tn.kind != .Ptr { break }
		if t.kind == .Null {
			if not_null { _ = stream_fail(h, .Wrong_Kind, t.lo, "", {tn.type, "non-null"}, sf = orig_sf) }
			return stream_finish_scalar(h, s, orig_sf, orig_dest, t.lo, !not_null)
		}
		if tn.kind == .Maybe {
			if !tn.pure_maybe && tn.tag_size > 0 { one := u64(1); mem.copy(rawptr(dest + tn.tag_offset), &one, tn.tag_size) }
		} else {
			if ptr_depth >= 31 { h.fallback = true; return s, .Stop }
			if h.budget.depth + 1 > h.budget.max_depth { h.budget.exceeded = {at = t.lo, kind = .Depth}; return s, .Stop }
			h.budget.depth += 1; ptr_depth += 1; ctn := &h.plan.nodes[tn.child]
			raw, aerr := runtime.mem_alloc(max(ctn.size, 1), ctn.align, h.allocator); if aerr != nil { h.oom = true; return s, .Stop }
			(^rawptr)(dest)^ = raw_data(raw); h.wrote_alloc = true; dest = uintptr(raw_data(raw))
		}
		cur_node = tn.child; if cur_rule <= 0 { cur_rule = h.plan.nodes[cur_node].rule_idx }; not_null = false
	}

	tn := &h.plan.nodes[cur_node]
	open_flags := (SF_HAS_AFTER if .Has_After in orig_sf.flags else 0) | u8(ptr_depth << 3)
	skip_wrong :: proc(h: ^Stream_Loader, s: hook.Regs, t: tape.Token, sf: ^Stream_Field, want: Want) -> (hook.Regs, hook.Action) {
		_ = stream_fail(h, .Wrong_Kind, t.lo, "", want, sf = sf)
		if stream_stopped(h) { return s, .Stop }
		if t.kind == .Object || t.kind == .Array { return stream_skip_container(h, s, t) }
		return stream_finish_action(h, s)
	}
	prepare_frame :: proc(h: ^Stream_Loader, s: hook.Regs, t: tape.Token, kind: Stream_Frame_Kind, cur_node, cur_rule: i32, dest: uintptr, open_flags: u8, pfi: u16, opened: ^bool) -> (^Stream_Frame, bool) {
		if h.budget.depth + 1 > h.budget.max_depth { h.budget.exceeded = {at = t.lo, kind = .Depth}; return nil, false }
		if h.sp == h.room && !stream_frames_grow(h) { h.oom = true; return nil, false }
		h.budget.depth += 1; opened^ = true; f := &h.frames[h.sp]; h.sp += 1
		f^ = {a = s.a, b = s.b, c = s.c, kind = kind, node_idx = cur_node, rule_idx = cur_rule, target = rawptr(dest), open_at = t.lo, start_fails = h.fail_count, fflags = open_flags, parent_fi = pfi}
		return f, true
	}

	#partial switch tn.kind {
	case .Struct:
		if t.kind != .Object { return skip_wrong(h, s, t, orig_sf, {tn.type, "object"}) }
		f, pok := prepare_frame(h, s, t, .Struct, cur_node, cur_rule, dest, open_flags, orig_sf.field_idx, &opened); if !pok { return s, .Stop }
		si := &h.plan.structs[tn.struct_idx]; f.si = si
		return {STREAM_NO_LIMIT, u64(uintptr(raw_data(si.stream_fields))), u64(dest)}, .Next
	case .Slice, .Dynamic, .Array, .Fixed_List:
		if t.kind != .Array { return skip_wrong(h, s, t, orig_sf, {tn.type, "array"}) }
		fk := Stream_Frame_Kind.Slice if tn.kind == .Slice else (.Dynamic if tn.kind == .Dynamic else (.Array if tn.kind == .Array else .Fixed_List))
		f, pok := prepare_frame(h, s, t, fk, cur_node, cur_rule, dest, open_flags, orig_sf.field_idx, &opened); if !pok { return s, .Stop }
		f.stride = u32(h.plan.nodes[tn.child].size); r := hook.Regs{0, u64(uintptr(&h.plan.elem_fields[tn.elem_field_idx]) + size_of(Stream_Field)), 0}
		if tn.kind == .Array || tn.kind == .Fixed_List { f.data, f.cap = rawptr(dest), tn.count; r.a, r.c = u64(dest) + u64(tn.count) * u64(f.stride), u64(dest) }
		return r, .Next
	case .Map:
		if t.kind != .Object { return skip_wrong(h, s, t, orig_sf, {tn.type, "object"}) }
		if h.policy != .Refuse { h.fallback = true; return s, .Stop }
		ktn, vtn := &h.plan.nodes[tn.key_node], &h.plan.nodes[tn.child]
		kbuf, kerr := runtime.mem_alloc(max(ktn.size, 1), ktn.align, h.scratch)
		vbuf, verr := runtime.mem_alloc(max(vtn.size, 1), vtn.align, h.scratch)
		if kerr != nil || verr != nil {
			if raw_data(kbuf) != nil { runtime.mem_free(raw_data(kbuf), h.scratch) }
			if raw_data(vbuf) != nil { runtime.mem_free(raw_data(vbuf), h.scratch) }
			h.oom = true; return s, .Stop
		}
		f, pok := prepare_frame(h, s, t, .Map, cur_node, cur_rule, dest, open_flags, orig_sf.field_idx, &opened)
		if !pok { runtime.mem_free(raw_data(kbuf), h.scratch); runtime.mem_free(raw_data(vbuf), h.scratch); return s, .Stop }
		(^runtime.Raw_Map)(dest).allocator = h.allocator; f.data, f.val_buf = raw_data(kbuf), raw_data(vbuf)
		return {0, u64(uintptr(&h.plan.elem_fields[tn.elem_field_idx]) + size_of(Stream_Field)), 0}, .Next
	}

	env := stream_scalar_env(h, orig_sf); buf: [256]u8 = ---; sk := Scalar_Kind.Wrong; text, owned := "", false
	#partial switch t.kind {
	case .Null:  sk = .Null
	case .True:  sk = .True
	case .False: sk = .False
	case .String: dok: bool; text, owned, dok = stream_decode_token_text(h, t, buf[:]); if !dok { return s, .Stop }; sk = .String; env.opt_sec = (t.spelling & tape.TEXT_STYLE) == tape.STYLE_DATED
	case .Number: nok, nf: bool; text, owned, nok, nf = stream_number_text(h, t, buf[:64]); if h.oom { return s, .Stop }; sk = .Non_Finite if nf else (.Number if nok else .Wrong)
	}
	defer if owned { delete(text, h.scratch) }
	ok := decode_scalar_common(&env, tn, rawptr(dest), cur_rule, not_null, t.lo, sk, text)
	h.wrote_alloc ||= env.wrote
	if stream_stopped(h) { return s, .Stop }
	if !ok && (t.kind == .Object || t.kind == .Array) { return stream_skip_container(h, s, t) }
	return stream_finish_scalar(h, s, orig_sf, orig_dest, t.lo, ok)
}
