package yaml

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed writes: an Odin value written as YAML by the plan `plan_make` makes, matching `unmarshal` tags (`yaml`, else
// `stury`). Emits directly into the output buffer via `typed.marshal_direct` for Core, JSON, and YAML 1.1 dialects in
// both block and compact flow styles, falling back to the token writer for `.Failsafe` or non-root `opts.node`.

marshal :: proc(value: ^$T, spec := Spec.Yaml_1_2, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: Write_Error) {
	return marshal_run({}, value, T, spec, opts, plan, allocator)
}

marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Yaml_1_2, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, spec, opts, plan, allocator)
	return err
}

// Pre-encodes a plain-safe ASCII struct member key (`<= YAML_FAST_KEY_MAX` B) as `<name>: ` into `Plan.strings`.
// Valid for both block and flow YAML and both UTF-8 and ASCII modes.
@(private)
yaml_key :: proc "contextless" (name: string, dst: []u8) -> int #no_bounds_check {
	n := len(name)
	if n == 0 || n > YAML_FAST_KEY_MAX || !plainly_safe(name) || reads_as_other(name) {
		return 0
	}
	total := n + 2
	if dst == nil {
		return total
	}
	p := raw_data(dst)
	intrinsics.mem_copy_non_overlapping(p, raw_data(name), n)
	p[n] = ':'
	p[n + 1] = ' '
	return total
}

@(private = "file")
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	if err = write_check(u8(spec), opts); err != nil {
		return nil, err
	}
	if opts.node != tape.ROOT {
		return nil, tape.Bad_Option{"node"}
	}
	if write_dialect(opts) == .Failsafe {
		emit :: proc(w: ^write.Tape_Writer, v: rawptr, Ti: typeid, p: ^Plan, a: runtime.Allocator) -> (Write_Error, tape.Error) {
			return typed.marshal(v, Ti, TAG, p, w, write.tape_writer_take, a)
		}
		return write.marshal_via_tape_writer(u8(spec), opts, sink, allocator, write_out, value, T, plan, emit)
	}
	fy: Fast_Yaml
	oom_buf: [YAML_BLOCK_SLOP]u8 = ---
	scratch := write.fast_start(&fy.fast, &oom_buf[0], allocator, sink) or_return
	return write.fast_finish(&fy.fast, marshal_out(&fy, value, T, opts, plan, scratch))
}

@(private = "file")
marshal_out :: proc(fy: ^Fast_Yaml, value: rawptr, T: typeid, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> Write_Error {
	fast_yaml_init(fy, opts)
	pretty := !write.compact(opts)
	refusal: typed.Marshal_Refusal
	err: tape.Error
	if opts.sort_keys {
		refusal, err = marshal_sort(fy, value, T, plan, pretty, true, allocator)
	} else {
		refusal, err = marshal_sort(fy, value, T, plan, pretty, false, allocator)
	}
	if merr := write.fast_marshal_err(&fy.fast, err, refusal, typed.Marshal_Refusal.No_Spelling); merr != nil {
		return merr
	}
	if pretty && !fy.ended_nl {
		write.put_byte(&fy.out, '\n')
	}
	return fy.out.err
}

@(private = "file")
marshal_sort :: #force_inline proc(
	fy: ^Fast_Yaml, value: rawptr, T: typeid, plan: ^Plan,
	pretty: bool, $SORT_KEYS: bool, allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	if pretty {
		return marshal_mode(fy, value, T, plan, true, SORT_KEYS, allocator)
	}
	return marshal_mode(fy, value, T, plan, false, SORT_KEYS, allocator)
}

@(private = "file")
marshal_mode :: #force_no_inline proc(
	fy: ^Fast_Yaml, value: rawptr, T: typeid, plan: ^Plan,
	$PRETTY, $SORT_KEYS: bool, allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	SLOP :: YAML_BLOCK_SLOP when PRETTY else YAML_FLOW_SLOP
	ORDER :: typed.Key_Order.Text when SORT_KEYS else typed.Key_Order.None
	when PRETTY {
		indents_buf: [tape.DEFAULT_DEPTH + 4]int = ---
		indents_buf[0] = 0
		indents_buf[1] = 0
		fy.indents = &indents_buf[0]
		defer fy.indents = nil
	}

	grow :: #force_inline proc(fy: ^Fast_Yaml, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		return fast_grow_mode(fy, buf, p, need, slop, PRETTY)
	}
	put_string_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int #no_bounds_check {
		return yaml_put_string_inline(p, s, !PRETTY)
	}
	put_string_sync :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		return fast_put_string_sync(fy, buf, p, limit, s, slop, PRETTY)
	}
	open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) #no_bounds_check {
		return fast_open_container_mode(p, is_obj, count, empty, PRETTY)
	}
	close_container :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		return fast_close_container_mode(fy, buf, p, limit, is_obj, aux, depth, PRETTY, SLOP)
	}
	put_sep :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		return fast_put_sep_mode(fy, buf, p, limit, aux, depth, PRETTY, SLOP)
	}
	put_key_lead :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		when PRETTY {
			nb, np, nl, grew := fast_put_block_key_lead(fy, buf, p, limit, aux, depth, SLOP)
			fy.expect_key = true
			fy.key_lead_cur = int(intrinsics.ptr_sub(np, nb))
			return nb, np, nl, grew
		} else {
			nb, np, nl := fast_put_flow_key_lead(buf, p, limit, aux)
			fy.expect_key = true
			fy.key_lead_cur = int(intrinsics.ptr_sub(np, nb))
			return nb, np, nl, false
		}
	}
	put_key_after :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
		p[0], p[1] = ':', ' '
		return p[2:]
	}
	put_fast_key :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		when PRETTY {
			nb, np, nl, grew := fast_put_block_key_lead(fy, buf, p, limit, aux, depth, SLOP)
			if grew && fy.out.err != nil {
				return nb, np, nl
			}
			np = np[typed.put_fast_bytes(np, src, size):]
			return nb, np, nl
		} else {
			nb, np, nl := fast_put_flow_key_lead(buf, p, limit, aux)
			np = np[typed.put_fast_bytes(np, src, size):]
			return nb, np, nl
		}
	}
	put_member_key :: #force_inline proc(fy: ^Fast_Yaml, pv: struct{}, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, member_id: u32) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		_ = pv
		_ = member_id
		return fast_put_member_key(fy, buf, p, limit, aux, depth, name, SLOP, PRETTY)
	}
	put_sort_key :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^typed.Text_Sort_Key) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		return fast_put_member_key(fy, buf, p, limit, aux, depth, typed.text_sort_key_str(k), SLOP, PRETTY)
	}

	return typed.marshal_direct(
		value, T, TAG, plan, fy,
		SLOP, ORDER, false, true, false, false,
		fast_buf_state, fast_sync_cursor, grow, fast_has_err,
		write.fast_put_null, write.fast_put_bool, write.fast_put_i64, yaml_put_f64, yaml_put_rare,
		put_string_inline, put_string_sync,
		open_container, close_container, put_sep, put_key_lead, put_key_after,
		put_fast_key, put_member_key,
		typed.marshal_noop_prep, typed.marshal_noop_unprep, typed.marshal_noop_order,
		typed.make_text_sort_key, typed.text_sort_key_less, put_sort_key,
		allocator,
		keys = yaml_key,
		put_nonfinite = yaml_put_nonfinite_w,
	)
}

@(private = "file", cold)
yaml_put_nonfinite_w :: #force_no_inline proc "contextless" (fy: ^Fast_Yaml, p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	if fy.json_dialect {
		return p, false
	}
	txt := yaml_nonfinite_text(f)
	intrinsics.mem_copy_non_overlapping(p, raw_data(txt), len(txt))
	return p[len(txt):], true
}

@(private = "file")
yaml_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f64(p, f)
	return p[n:], ok
}

@(private = "file")
yaml_put_rare :: #force_inline proc "contextless" (p: [^]u8, s: typed.Direct_Scalar) -> ([^]u8, bool) #no_bounds_check {
	switch s.kind {
	case .U64:
		return p[spell.put_u64(p, s.raw):], true
	case .F32:
		n, ok := spell.put_f32(p, transmute(f32)u32(s.raw))
		return p[n:], ok
	case .Time, .Key_Int, .Key_Uint:
		return typed.put_quoted_rare(p, s, '\'')
	}
	return p, false
}
