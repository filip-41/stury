// Cold out-of-line helpers for the direct model dumper: validation pre-check, lazy scratch arena,
// map entry collection, omission, path redaction, wrapper unwrapping, rare scalars, and `rules.Value`.
package model

import "base:intrinsics"
import "base:runtime"
import "core:encoding/uuid"
import "core:mem"
import "core:strconv"
import "core:time"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"
import "stury:lib/schema/rules"

@(private = "file", rodata)
DUMP_HEX_DIGITS := [16]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f'}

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

@(private = "file", cold, require_results)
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

@(private = "file", cold)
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
	collected, merr := collect_sorted_map_entries(tn.ti, map_ptr, runtime.arena_allocator(vals))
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

@(private = "file", cold, require_results)
dump_format_carrier :: #force_no_inline proc(
	kind: Type_Kind, ptr: rawptr, stack_buf: ^[512]u8,
	scr: ^^Dump_Scratch, plan: ^Type_Plan, opts: Dump_Opts,
	frames: []Dump_Frame, cur: Dump_Frame, sink: ^Sink, allocator: runtime.Allocator,
) -> (text: string, temp: runtime.Arena_Temp, has_temp: bool, err: Error) {
	#partial switch kind {
	case .Time:
		s, ok := format_rfc3339_utc((^time.Time)(ptr)^, (^[40]u8)(stack_buf))
		if !ok {
			return "", {}, false, dump_fail(frames, cur, false, {}, sink, allocator, .Bad_Format)
		}
		return s, {}, false, nil
	case .Uuid:
		return format_uuid((^uuid.Identifier)(ptr)^, (^[36]u8)(stack_buf)), {}, false, nil
	case .Bytes, .Base64, .Hex:
		b := (^[]u8)(ptr)^
		if len(b) == 0 {
			return "", {}, false, nil
		}
		if kind == .Hex {
			if len(b) <= 256 {
				for x, i in b {
					stack_buf[2 * i] = DUMP_HEX_DIGITS[x >> 4]
					stack_buf[2 * i + 1] = DUMP_HEX_DIGITS[x & 0xF]
				}
				return string(stack_buf[:2 * len(b)]), {}, false, nil
			}
		} else if room, _ := spell.base64_room(len(b)); room <= len(stack_buf) {
			return string(spell.base64_encode(stack_buf[:room], b)), {}, false, nil
		}
		s, serr := dump_scratch_ensure(scr, plan, opts, allocator)
		if serr != nil {
			return "", {}, false, serr
		}
		vals := dump_scratch_vals(s)
		t := runtime.arena_temp_begin(vals)
		va_alloc := runtime.arena_allocator(vals)
		enc: string
		eerr: runtime.Allocator_Error
		if kind == .Hex {
			enc, eerr = encode_hex((^Hex)(ptr)^, va_alloc)
		} else {
			enc, eerr = encode_base64(b, va_alloc)
		}
		if eerr != nil {
			runtime.arena_temp_end(t)
			return "", {}, false, eerr
		}
		return enc, t, true, nil
	}
	return "", {}, false, nil
}

@(private, cold, require_results)
dump_put_cold_scalar :: #force_no_inline proc(
	plan: ^Type_Plan,
	node_idx: i32,
	va: uintptr,
	depth: int,
	scr: ^^Dump_Scratch,
	opts: Dump_Opts,
	frames: []Dump_Frame,
	cur: Dump_Frame,
	sink: ^Sink,
	allocator: runtime.Allocator,
	w: ^$W,
	buf0, p0, limit0: [^]u8,
	slop: int,
	$NEEDS_COUNT: bool,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$put_null: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_bool: proc "contextless" (p: [^]u8, b: bool) -> [^]u8,
	$put_i64: proc "contextless" (p: [^]u8, val: i64) -> [^]u8,
	$put_u64: proc "contextless" (p: [^]u8, val: u64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
	$put_f32: proc "contextless" (p: [^]u8, f: f32) -> ([^]u8, bool),
	$put_raw_number: proc(w: ^W, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_member_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool),
) -> ([^]u8, [^]u8, [^]u8, Error) #no_bounds_check {
	buf, p, limit := buf0, p0, limit0
	tn := &plan.nodes[node_idx]
	ptr := rawptr(va)

	emit_str :: #force_inline proc(
		w: ^W, buf, p, limit: [^]u8, s: string, slop: int,
	) -> ([^]u8, [^]u8, [^]u8, Error) #no_bounds_check {
		nb, np, nl, ok := typed.direct_put_str(w, buf, p, limit, s, slop, false, put_string_inline, put_string_sync, grow)
		return nb, np, nl, nil if ok else dump_no_spelling()
	}

	#partial switch tn.kind {
	case .String, .Email:
		return emit_str(w, buf, p, limit, (^string)(ptr)^, slop)
	case .Cstring:
		cs := (^cstring)(ptr)^
		if cs == nil {
			return buf, put_null(p), limit, nil
		}
		return emit_str(w, buf, p, limit, string(cs), slop)
	case .Bool:
		return buf, put_bool(p, (^bool)(ptr)^), limit, nil
	case .Bool_Wide:
		return buf, put_bool(p, read_wide_bool(ptr, tn.size)), limit, nil
	case .I8 ..= .I64:
		return buf, put_i64(p, read_signed_int(ptr, tn.kind)), limit, nil
	case .U8 ..= .U64:
		return buf, put_u64(p, read_unsigned_int(ptr, tn.kind)), limit, nil
	case .F32:
		ok: bool
		if p, ok = put_f32(p, (^f32)(ptr)^); !ok {
			return buf, p, limit, dump_fail(frames, cur, false, {}, sink, allocator, .Non_Finite)
		}
		return buf, p, limit, nil
	case .F64:
		ok: bool
		if p, ok = put_f64(p, (^f64)(ptr)^); !ok {
			return buf, p, limit, dump_fail(frames, cur, false, {}, sink, allocator, .Non_Finite)
		}
		return buf, p, limit, nil
	case .Enum:
		ei := &plan.enums[tn.enum_idx]
		ev := read_enum_value(ptr, tn.size, ei.ti)
		for val, i in ei.values {
			if val == ev {
				if ei.by_name {
					return emit_str(w, buf, p, limit, ei.names[i], slop)
				}
				if ei.is_unsigned {
					return buf, put_u64(p, u64(ev)), limit, nil
				}
				return buf, put_i64(p, ev), limit, nil
			}
		}
		return buf, p, limit, dump_fail(frames, cur, false, {}, sink, allocator, .Not_A_Member)
	case .Time, .Uuid, .Bytes, .Base64, .Hex:
		stack_buf: [512]u8 = ---
		s, temp, has_temp, ferr := dump_format_carrier(tn.kind, ptr, &stack_buf, scr, plan, opts, frames, cur, sink, allocator)
		defer if has_temp {
			runtime.arena_temp_end(temp)
		}
		if ferr != nil {
			return buf, p, limit, ferr
		}
		return emit_str(w, buf, p, limit, s, slop)
	case .Number_Text, .Decimal:
		text := (^Number_Text)(ptr)^.text if tn.kind == .Number_Text else (^Decimal)(ptr)^.text
		if text == "" {
			if tn.kind == .Number_Text {
				return buf, put_null(p), limit, nil
			}
			text = "0"
		}
		ok: bool
		buf, p, limit, ok = put_raw_number(w, buf, p, limit, text, slop)
		return buf, p, limit, nil if ok else dump_no_spelling()
	case .Bit_Set:
		if depth >= tape.DEFAULT_DEPTH {
			return buf, p, limit, tape.Error(tape.Exceeded{kind = .Depth})
		}
		bytes := ([^]u8)(ptr)[:tn.size]
		Bit_Item :: struct {
			val:  i64,
			slot: i32,
		}
		items: [128]Bit_Item = ---
		n := 0
		ei := &plan.enums[tn.enum_idx] if tn.enum_idx >= 0 else nil
		for bit in 0 ..< min(tn.count, len(items)) {
			if (bytes[bit / 8] >> uint(bit % 8)) & 1 == 0 {
				continue
			}
			val := tn.bit_lower + i64(bit)
			slot := i32(-1)
			if ei != nil {
				for ev, i in ei.values {
					if ev == val {
						slot = i32(i)
						break
					}
				}
				if slot < 0 {
					continue
				}
			}
			items[n] = {val, slot}
			n += 1
		}
		when NEEDS_COUNT {
			if n == 0 {
				p, _ = open_container(p, false, 0, true)
				return buf, p, limit, nil
			}
		}
		p, _ = open_container(p, false, u64(n), false)
		aux := u32(0)
		for it in items[:n] {
			if uintptr(p) > uintptr(limit) {
				buf, p, limit = grow(w, buf, p, slop, slop)
				if has_err(w) {
					return buf, p, limit, nil
				}
			}
			buf, p, limit, _ = put_sep(w, buf, p, limit, &aux, depth + 1)
			if ei != nil && ei.by_name {
				err: Error
				buf, p, limit, err = emit_str(w, buf, p, limit, ei.names[it.slot], slop)
				if err != nil {
					return buf, p, limit, err
				}
			} else {
				p = put_i64(p, it.val)
			}
		}
		buf, p, limit = close_container(w, buf, p, limit, false, aux, depth)
		return buf, p, limit, nil
	case .Value:
		return dump_rules_value(
			(^rules.Value)(ptr)^, depth, scr, plan, opts, frames, cur, sink, allocator,
			w, buf, p, limit, slop, NEEDS_COUNT,
			grow, has_err, put_null, put_bool, put_raw_number,
			put_string_inline, put_string_sync, open_container, close_container, put_sep, put_member_key,
		)
	case .Raw:
		return buf, p, limit, dump_fail(frames, cur, false, {}, sink, allocator, .Unsupported, want = {text = "Raw"})
	case:
		return buf, p, limit, dump_fail(frames, cur, false, {}, sink, allocator, .Unsupported)
	}
}

@(private = "file", cold, require_results)
dump_rules_value :: #force_no_inline proc(
	root_val: rules.Value,
	base_depth: int,
	scr: ^^Dump_Scratch,
	plan: ^Type_Plan,
	opts: Dump_Opts,
	frames: []Dump_Frame,
	cur: Dump_Frame,
	sink: ^Sink,
	allocator: runtime.Allocator,
	w: ^$W,
	buf0, p0, limit0: [^]u8,
	slop: int,
	$NEEDS_COUNT: bool,
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$put_null: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_bool: proc "contextless" (p: [^]u8, b: bool) -> [^]u8,
	$put_raw_number: proc(w: ^W, buf, p, limit: [^]u8, text: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_member_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool),
) -> ([^]u8, [^]u8, [^]u8, Error) {
	s, serr := dump_scratch_ensure(scr, plan, opts, allocator)
	if serr != nil {
		return buf0, p0, limit0, serr
	}
	vals := dump_scratch_vals(s)
	temp := runtime.arena_temp_begin(vals)
	defer runtime.arena_temp_end(temp)
	va_alloc := runtime.arena_allocator(vals)

	Val_Level :: struct {
		is_obj: bool,
		empty:  bool,
		aux:    u32,
	}
	Tok_Adapter :: struct {
		w:           ^W,
		buf, p, lim: [^]u8,
		base_depth:  int,
		slop:        int,
		levels:      [dynamic]Val_Level,
	}
	take_tok :: proc(ad: ^Tok_Adapter, kind: write.Token_Kind, text: string, count: u64) -> write.Error {
		if has_err(ad.w) {
			return nil
		}
		if uintptr(ad.p) > uintptr(ad.lim) {
			ad.buf, ad.p, ad.lim = grow(ad.w, ad.buf, ad.p, ad.slop, ad.slop)
			if has_err(ad.w) {
				return nil
			}
		}
		switch kind {
		case .Key:
			lvl := &ad.levels[len(ad.levels) - 1]
			ok: bool
			ad.buf, ad.p, ad.lim, ok = put_member_key(ad.w, ad.buf, ad.p, ad.lim, &lvl.aux, ad.base_depth + len(ad.levels), text)
			return nil if ok else write.Refused{0, .No_Spelling}
		case .Close:
			lvl := pop(&ad.levels)
			when NEEDS_COUNT {
				if lvl.empty {
					return nil
				}
			}
			ad.buf, ad.p, ad.lim = close_container(ad.w, ad.buf, ad.p, ad.lim, lvl.is_obj, lvl.aux, ad.base_depth + len(ad.levels))
			return nil
		case .Object, .Array, .String, .Number, .True, .False, .Null:
			if len(ad.levels) > 0 {
				lvl := &ad.levels[len(ad.levels) - 1]
				if !lvl.is_obj {
					ad.buf, ad.p, ad.lim, _ = put_sep(ad.w, ad.buf, ad.p, ad.lim, &lvl.aux, ad.base_depth + len(ad.levels))
				}
			}
			switch kind {
			case .Object, .Array:
				is_obj := kind == .Object
				empty := count == 0 when NEEDS_COUNT else false
				init_aux: u32
				ad.p, init_aux = open_container(ad.p, is_obj, count when NEEDS_COUNT else 0, empty)
				if _, aerr := append(&ad.levels, Val_Level{is_obj = is_obj, empty = empty, aux = init_aux}); aerr != nil {
					return aerr
				}
			case .String:
				ok: bool
				ad.buf, ad.p, ad.lim, ok = typed.direct_put_str(ad.w, ad.buf, ad.p, ad.lim, text, ad.slop, false, put_string_inline, put_string_sync, grow)
				return nil if ok else write.Refused{0, .No_Spelling}
			case .Number:
				ok: bool
				ad.buf, ad.p, ad.lim, ok = put_raw_number(ad.w, ad.buf, ad.p, ad.lim, text, ad.slop)
				return nil if ok else write.Refused{0, .No_Spelling}
			case .True:
				ad.p = put_bool(ad.p, true)
			case .False:
				ad.p = put_bool(ad.p, false)
			case .Null:
				ad.p = put_null(ad.p)
			case .Key, .Close:
			}
		}
		return nil
	}

	ad := Tok_Adapter{
		w          = w,
		buf        = buf0,
		p          = p0,
		lim        = limit0,
		base_depth = base_depth,
		slop       = slop,
	}
	ad.levels.allocator = va_alloc

	if eerr := emit_rules_value_tokens_counted(&ad, take_tok, root_val, va_alloc, NEEDS_COUNT); eerr != nil {
		if me, is_me := eerr.(Model_Error); is_me && me.kind == .Non_Finite {
			return ad.buf, ad.p, ad.lim, dump_fail(frames, cur, false, {}, sink, allocator, .Non_Finite)
		}
		if werr, is_werr := eerr.(write.Error); is_werr {
			if aerr, is_oom := werr.(runtime.Allocator_Error); is_oom {
				return ad.buf, ad.p, ad.lim, aerr
			}
		}
		return ad.buf, ad.p, ad.lim, eerr
	}
	return ad.buf, ad.p, ad.lim, nil
}
