// `typed` is referenced inside polymorphic `dump_direct_*` procs.
#+vet !unused-imports
// Cold container/wrapper dispatch, rare scalar emitters, carriers, bit_set, and `rules.Value` for `dump_direct_raw`.
package model

import "base:runtime"
import "core:encoding/uuid"
import "core:time"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"
import "stury:lib/schema/rules"

// Cold tail of `dump_direct_loop`: unwraps `.Maybe`/`.Ptr`/`.Union`/`.Custom`, opens containers, or emits rare scalars.
// Takes `cur` by value and returns the updated `Dump_Frame` so `dump_direct_loop` never takes `&cur`.
@(private, cold, require_results)
dump_direct_cold_value :: #force_no_inline proc(
	plan: ^Type_Plan,
	opts: Dump_Opts,
	sink: ^Sink,
	allocator: runtime.Allocator,
	w: ^$W,
	err_out: ^Error,
	vf_kind0: Type_Kind,
	vf_node0: i32,
	va0: uintptr,
	cur0: Dump_Frame,
	frames: ^[^]Dump_Frame,
	top, cap_frames: ^int,
	scr: ^^Dump_Scratch,
	buf0, p0, limit0: [^]u8,
	exclude_opt, has_redact_paths, has_keys: bool,
	$SLOP: int,
	$USE_ENCODED_SLAB: bool,
	$HAS_FEATURES: bool,
	$NEEDS_COUNT: bool,
	$sync_cursor: proc "contextless" (w: ^W, buf, p: [^]u8),
	$grow: proc(w: ^W, buf, p: [^]u8, need, slop: int) -> (new_buf, new_p, new_limit: [^]u8),
	$has_err: proc "contextless" (w: ^W) -> bool,
	$put_null: proc "contextless" (p: [^]u8) -> [^]u8,
	$put_bool: proc "contextless" (p: [^]u8, b: bool) -> [^]u8,
	$put_i64: proc "contextless" (p: [^]u8, val: i64) -> [^]u8,
	$put_u64: proc "contextless" (p: [^]u8, val: u64) -> [^]u8,
	$put_f64: proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool),
	$put_f32: proc "contextless" (p: [^]u8, f: f32) -> ([^]u8, bool),
	$put_raw_number: proc(w: ^W, buf, p, limit: [^]u8, text: string, slop: int) -> (new_buf, new_p, new_limit: [^]u8, ok: bool),
	$put_string_inline: proc "contextless" (p: [^]u8, s: string) -> int,
	$put_string_sync: proc(w: ^W, buf, p, limit: [^]u8, s: string, slop: int) -> (new_buf, new_p, new_limit: [^]u8, ok: bool),
	$open_container: proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> (np: [^]u8, init_aux: u32),
	$close_container: proc(w: ^W, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8),
	$put_sep: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool),
	$put_member_key: proc(w: ^W, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string) -> ([^]u8, [^]u8, [^]u8, bool),
) -> (cur: Dump_Frame, buf, p, limit: [^]u8, ret_val, done: bool) #no_bounds_check {
	cur, buf, p, limit = cur0, buf0, p0, limit0
	vf_kind, vf_node, va := vf_kind0, vf_node0, va0
	nodes, structs := raw_data(plan.nodes), raw_data(plan.structs)
	fail :: #force_inline proc(cur: Dump_Frame, w: ^W, buf, p, limit: [^]u8, err_out: ^Error, err: Error, scr: ^Dump_Scratch = nil, rels: int = 0) -> (Dump_Frame, [^]u8, [^]u8, [^]u8, bool, bool) {
		if rels > 0 { dump_release_temps(scr, rels) }
		sync_cursor(w, buf, p)
		err_out^ = err
		return cur, buf, p, limit, false, true
	}
	release :: #force_inline proc(scr: ^Dump_Scratch, rels: u8) {
		if rels > 0 { dump_release_temps(scr, int(rels)) }
	}

	cur_depth := 0 if cur.mode == .Root else top^ + 1
	pending_tag: ^Union_Info = nil
	pending_arm: u32 = 0
	pending_rels: u8 = 0
	if vf_kind == .Maybe || vf_kind == .Ptr || vf_kind == .Union || vf_kind == .Custom {
		is_null: bool
		uerr: Error
		vf_node, va, pending_tag, pending_arm, pending_rels, is_null, uerr = dump_unwrap_wrappers(
			plan, vf_node, va, cur_depth, scr, opts, frames^[:top^], cur, sink, allocator,
		)
		if uerr != nil {
			return fail(cur, w, buf, p, limit, err_out, uerr, scr^, int(pending_rels))
		}
		if is_null {
			release(scr^, pending_rels)
			p = put_null(p)
			return cur, buf, p, limit, false, false
		}
		vf_kind = nodes[vf_node].kind
	}

	#partial switch vf_kind {
	case .Struct:
		if cur_depth >= DUMP_DEPTH_LIMIT {
			return fail(cur, w, buf, p, limit, err_out, tape.Error(tape.Exceeded{kind = .Depth}), scr^, int(pending_rels))
		}
		si := &structs[nodes[vf_node].struct_idx]
		cnt, empty := u64(0), false
		when NEEDS_COUNT {
			when HAS_FEATURES {
				cerr: runtime.Allocator_Error
				cnt, cerr = dump_count_struct_fields(plan, si, va, opts, exclude_opt, pending_tag != nil, scr, allocator)
				if cerr != nil {
					return fail(cur, w, buf, p, limit, err_out, cerr, scr^, int(pending_rels))
				}
			} else {
				cnt = u64(len(si.dump_fields) - 1) + (1 if pending_tag != nil else 0)
			}
			empty = cnt == 0
		}
		if empty {
			p, _ = open_container(p, true, 0, true)
			release(scr^, pending_rels)
			return cur, buf, p, limit, false, false
		}
		if cur.mode != .Root && !dump_push_frame(frames, top, cap_frames, cur, allocator) {
			return fail(cur, w, buf, p, limit, err_out, runtime.Allocator_Error.Out_Of_Memory, scr^, int(pending_rels))
		}
		p, cur = dump_struct_frame(si, va, p, pending_rels, cnt, exclude_opt, opts.redact, has_keys, HAS_FEATURES, USE_ENCODED_SLAB, open_container)
		if pending_tag != nil {
			if uintptr(p) > uintptr(limit) {
				buf, p, limit = grow(w, buf, p, SLOP, SLOP)
				if has_err(w) {
					sync_cursor(w, buf, p)
					return cur, buf, p, limit, true, true
				}
			}
			ok: bool
			if buf, p, limit, ok = put_member_key(w, buf, p, limit, &cur.aux, top^ + 1, pending_tag.tag_key); !ok {
				return fail(cur, w, buf, p, limit, err_out, dump_no_spelling())
			}
			if buf, p, limit, ok = typed.direct_put_str(w, buf, p, limit, pending_tag.arms[pending_arm].name, SLOP, false, put_string_inline, put_string_sync, grow); !ok {
				return fail(cur, w, buf, p, limit, err_out, dump_no_spelling())
			}
		}
	case .Slice, .Dynamic, .Array, .Fixed_List:
		if cur_depth >= DUMP_DEPTH_LIMIT {
			return fail(cur, w, buf, p, limit, err_out, tape.Error(tape.Exceeded{kind = .Depth}), scr^, int(pending_rels))
		}
		tn := &nodes[vf_node]
		base, n := list_span(tn, rawptr(va))
		if n == 0 {
			p, _ = open_container(p, false, 0, true)
			release(scr^, pending_rels)
		} else {
			child := tn.child
			ctn := &nodes[child]
			prim_fast := (ctn.kind == .I64 || ctn.kind == .F64) && (true when !HAS_FEATURES else !has_redact_paths)
			if prim_fast {
				bad_idx: int
				if ctn.kind == .F64 {
					buf, p, limit, bad_idx = typed.direct_put_prim_list(
						f64, base, n, uintptr(ctn.size), cur_depth, w, buf, p, limit, SLOP,
						grow, has_err, open_container, close_container, put_sep, put_i64, put_f64,
					)
				} else {
					buf, p, limit, bad_idx = typed.direct_put_prim_list(
						i64, base, n, uintptr(ctn.size), cur_depth, w, buf, p, limit, SLOP,
						grow, has_err, open_container, close_container, put_sep, put_i64, put_f64,
					)
				}
				release(scr^, pending_rels)
				if bad_idx >= 0 {
					return fail(cur, w, buf, p, limit, err_out, dump_fail(frames^[:top^], cur, true, tape.Step(tape.Index(bad_idx)), sink, allocator, .Non_Finite))
				}
				if has_err(w) {
					sync_cursor(w, buf, p)
					return cur, buf, p, limit, true, true
				}
			} else {
				if cur.mode != .Root && !dump_push_frame(frames, top, cap_frames, cur, allocator) {
					return fail(cur, w, buf, p, limit, err_out, runtime.Allocator_Error.Out_Of_Memory, scr^, int(pending_rels))
				}
				p, _ = open_container(p, false, u64(n), false)
				cur = Dump_Frame{
					at        = base,
					idx       = 0,
					count     = n,
					node_idx  = child,
					stride    = u32(ctn.size),
					aux       = 0,
					mode      = .List,
					elem_kind = ctn.kind,
					rel_count = pending_rels,
				}
			}
		}
	case .Map:
		if cur_depth >= DUMP_DEPTH_LIMIT {
			return fail(cur, w, buf, p, limit, err_out, tape.Error(tape.Exceeded{kind = .Depth}), scr^, int(pending_rels))
		}
		tn := &nodes[vf_node]
		rm := (^runtime.Raw_Map)(va)
		if rm.len == 0 {
			p, _ = open_container(p, true, 0, true)
			release(scr^, pending_rels)
		} else {
			entries, mok := dump_open_map_entries(scr, plan, tn, rawptr(va), opts, allocator, pending_rels, err_out)
			if !mok {
				release(scr^, pending_rels)
				sync_cursor(w, buf, p)
				return cur, buf, p, limit, false, true
			}
			if len(entries) == 0 {
				p, _ = open_container(p, true, 0, true)
				release(scr^, pending_rels)
			} else {
				if cur.mode != .Root && !dump_push_frame(frames, top, cap_frames, cur, allocator) {
					return fail(cur, w, buf, p, limit, err_out, runtime.Allocator_Error.Out_Of_Memory, scr^, int(pending_rels) + 1)
				}
				init_aux: u32
				p, init_aux = open_container(p, true, u64(len(entries)), false)
				child := tn.child
				cur = Dump_Frame{
					at        = uintptr(raw_data(entries)),
					idx       = 0,
					count     = len(entries),
					node_idx  = child,
					aux       = init_aux,
					mode      = .Map,
					elem_kind = nodes[child].kind,
					rel_count = pending_rels + 1,
				}
			}
		}
	case:
		serr: Error
		buf, p, limit, serr = dump_put_cold_scalar(
			plan, vf_node, va, cur_depth, scr, opts, frames^[:top^], cur, sink, allocator,
			w, buf, p, limit, SLOP, NEEDS_COUNT,
			grow, has_err, put_null, put_bool, put_i64, put_u64, put_f64, put_f32, put_raw_number,
			put_string_inline, put_string_sync, open_container, close_container, put_sep, put_member_key,
		)
		release(scr^, pending_rels)
		if serr != nil {
			return fail(cur, w, buf, p, limit, err_out, serr)
		}
	}
	return cur, buf, p, limit, false, false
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
		if s, ok := format_carrier_bytes_stack(kind, b, stack_buf); ok {
			return s, {}, false, nil
		}
		sc, serr := dump_scratch_ensure(scr, plan, opts, allocator)
		if serr != nil {
			return "", {}, false, serr
		}
		s, t, has_t, ferr := format_carrier_bytes(kind, b, stack_buf, &sc.vals)
		return s, t, has_t, ferr if ferr != nil else nil
	}
	return "", {}, false, nil
}

@(private = "file", cold, require_results)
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
		when ODIN_ENDIAN != .Little {
			#panic("bit_set byte indexing requires little-endian")
		}
		if depth >= DUMP_DEPTH_LIMIT {
			return buf, p, limit, tape.Error(tape.Exceeded{kind = .Depth})
		}
		bytes := ([^]u8)(ptr)[:tn.size]
		ei := &plan.enums[tn.enum_idx] if tn.enum_idx >= 0 else nil
		bit_match :: #force_inline proc "contextless" (bytes: []u8, bit: int, bit_lower: i64, ei: ^Enum_Info) -> (val: i64, slot: int, ok: bool) #no_bounds_check {
			if (bytes[bit / 8] >> uint(bit % 8)) & 1 == 0 {
				return 0, -1, false
			}
			val = bit_lower + i64(bit)
			if ei == nil {
				return val, -1, true
			}
			for ev, i in ei.values {
				if ev == val {
					return val, i, true
				}
			}
			return 0, -1, false
		}
		n := u64(0)
		when NEEDS_COUNT {
			for bit in 0 ..< tn.count {
				if _, _, ok := bit_match(bytes, bit, tn.bit_lower, ei); ok {
					n += 1
				}
			}
			if n == 0 {
				p, _ = open_container(p, false, 0, true)
				return buf, p, limit, nil
			}
		}
		p, _ = open_container(p, false, n, false)
		aux := u32(0)
		for bit in 0 ..< tn.count {
			val, slot, ok := bit_match(bytes, bit, tn.bit_lower, ei)
			if !ok {
				continue
			}
			if uintptr(p) > uintptr(limit) {
				buf, p, limit = grow(w, buf, p, slop, slop)
				if has_err(w) {
					return buf, p, limit, nil
				}
			}
			grew: bool
			buf, p, limit, grew = put_sep(w, buf, p, limit, &aux, depth + 1)
			if grew && has_err(w) {
				return buf, p, limit, nil
			}
			if ei != nil && ei.by_name {
				err: Error
				buf, p, limit, err = emit_str(w, buf, p, limit, ei.names[slot], slop)
				if err != nil {
					return buf, p, limit, err
				}
			} else {
				p = put_i64(p, val)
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
	vals := &s.vals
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
		base_depth:     int,
		slop:           int,
		levels:         [dynamic]Val_Level,
		depth_exceeded: bool,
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
					grew: bool
					ad.buf, ad.p, ad.lim, grew = put_sep(ad.w, ad.buf, ad.p, ad.lim, &lvl.aux, ad.base_depth + len(ad.levels))
					if grew && has_err(ad.w) {
						return nil
					}
				}
			}
			switch kind {
			case .Object, .Array:
				if ad.base_depth + len(ad.levels) >= DUMP_DEPTH_LIMIT {
					ad.depth_exceeded = true
					return write.Refused{0, .No_Spelling}
				}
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
		if ad.depth_exceeded {
			return ad.buf, ad.p, ad.lim, tape.Error(tape.Exceeded{kind = .Depth})
		}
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
