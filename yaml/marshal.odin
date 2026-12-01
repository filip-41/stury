package yaml

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed writes: an Odin value written as YAML by the plan `plan_make` makes, matching `unmarshal` tags (`yaml`, else
// `stury`). Emits directly into the output buffer via `typed.marshal_direct` for Core and JSON dialects in both block
// and compact flow styles, falling back to the token writer for `.Failsafe` or non-root `opts.node`.

marshal :: proc(value: ^$T, spec := Spec.Yaml_1_2, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: Write_Error) {
	return marshal_run({}, value, T, spec, opts, plan, allocator)
}

marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Yaml_1_2, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return Bad_Option{"sink"}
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
Yaml_Sort_Key :: struct #raw_union {
	text: struct {
		s:       string,
		pad:     [23 - size_of(string)]u8,
		dec_len: u8,
	},
	dec:  struct {
		buf:     [23]u8,
		dec_len: u8,
	},
}
#assert(size_of(Yaml_Sort_Key) == 24)

@(private = "file")
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	if err = write_check(u8(spec), opts); err != nil {
		return nil, err
	}
	if opts.node != tape.ROOT || write_dialect(opts) == .Failsafe {
		return marshal_via_writer(sink, value, T, spec, opts, plan, allocator)
	}
	fy: Fast_Yaml
	oom_buf: [YAML_BLOCK_SLOP]u8 = ---
	fy.oom_scratch = &oom_buf[0]
	defer fy.oom_scratch = nil
	if e := write.out_start(&fy.out, allocator, sink, 0); e != nil {
		return nil, e
	}
	scratch := context.allocator
	if scratch.procedure == nil {
		scratch = allocator
	}
	if err = marshal_out(&fy, value, T, opts, plan, scratch); err != nil {
		write.out_drop(&fy.out)
		return nil, err
	}
	return write.out_finish(&fy.out)
}

@(private = "file")
marshal_via_writer :: proc(sink: io.Writer, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	w: Writer
	if err = writer_start(&w, spec, opts, sink, allocator); err != nil {
		return nil, err
	}
	werr, terr := typed.marshal(value, T, TAG, plan, &w, token, allocator)
	if werr != nil {
		writer_drop(&w)
		return nil, werr
	}
	if terr != nil {
		writer_drop(&w)
		return nil, write.typed_error(terr)
	}
	return writer_end(&w)
}

@(private = "file")
marshal_out :: proc(fy: ^Fast_Yaml, value: rawptr, T: typeid, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> Write_Error {
	fast_yaml_init(fy, opts)
	pretty := !write.compact(opts)
	refusal: typed.Marshal_Refusal
	err: tape.Error
	if opts.sort_keys {
		refusal, err = marshal_sort(fy, value, T, plan, pretty, opts.ascii, true, allocator)
	} else {
		refusal, err = marshal_sort(fy, value, T, plan, pretty, opts.ascii, false, allocator)
	}
	if fy.out.err != nil {
		return fy.out.err
	}
	if err != nil {
		return write.typed_error(err)
	}
	if refusal != .None {
		why := write.Refusal.No_Spelling if refusal == .No_Spelling else write.Refusal.Malformed
		return write.Refused{0, why}
	}
	if pretty && !fy.ended_nl {
		write.put_byte(&fy.out, '\n')
	}
	return fy.out.err
}

@(private = "file")
marshal_sort :: #force_inline proc(
	fy: ^Fast_Yaml, value: rawptr, T: typeid, plan: ^Plan,
	pretty, ascii: bool, $SORT_KEYS: bool, allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	switch {
	case pretty && !ascii:  return marshal_mode(fy, value, T, plan, true, false, SORT_KEYS, allocator)
	case !pretty && !ascii: return marshal_mode(fy, value, T, plan, false, false, SORT_KEYS, allocator)
	case pretty && ascii:   return marshal_mode(fy, value, T, plan, true, true, SORT_KEYS, allocator)
	}
	return marshal_mode(fy, value, T, plan, false, true, SORT_KEYS, allocator)
}

@(private = "file")
marshal_mode :: #force_no_inline proc(
	fy: ^Fast_Yaml, value: rawptr, T: typeid, plan: ^Plan,
	$PRETTY, $ASCII, $SORT_KEYS: bool, allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	if fy.json_dialect {
		return marshal_mode_dialect(fy, value, T, plan, PRETTY, ASCII, SORT_KEYS, true, allocator)
	}
	return marshal_mode_dialect(fy, value, T, plan, PRETTY, ASCII, SORT_KEYS, false, allocator)
}

@(private = "file")
marshal_mode_dialect :: #force_no_inline proc(
	fy: ^Fast_Yaml, value: rawptr, T: typeid, plan: ^Plan,
	$PRETTY, $ASCII, $SORT_KEYS, $JSON_DIALECT: bool, allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	SLOP :: YAML_BLOCK_SLOP when PRETTY else YAML_FLOW_SLOP
	ORDER :: typed.Key_Order.Text when SORT_KEYS else typed.Key_Order.None

	grow :: #force_inline proc(fy: ^Fast_Yaml, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		when PRETTY {
			return fast_grow_block(fy, buf, p, need, slop)
		} else {
			return fast_grow_flow(fy, buf, p, need, slop)
		}
	}
	put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
		return yaml_put_f64(p, f, JSON_DIALECT)
	}
	put_rare :: #force_inline proc "contextless" (p: [^]u8, s: typed.Direct_Scalar) -> ([^]u8, bool) #no_bounds_check {
		return yaml_put_rare(p, s, JSON_DIALECT)
	}
	put_string_inline :: #force_inline proc "contextless" (p: [^]u8, s: string) -> int #no_bounds_check {
		return yaml_put_string_inline(p, s, !PRETTY)
	}
	put_string_sync :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		return fast_put_string_sync(fy, buf, p, limit, s, slop, PRETTY, ASCII)
	}
	open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) #no_bounds_check {
		_ = count
		when PRETTY {
			return yaml_open_block(p, is_obj, empty)
		} else {
			return yaml_open_flow(p, is_obj, empty)
		}
	}
	close_container :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		_ = depth
		when PRETTY {
			return fast_close_block(fy, buf, p, limit, is_obj, aux, SLOP)
		} else {
			return fast_close_flow(fy, buf, p, limit, is_obj, aux, SLOP)
		}
	}
	put_sep :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		when PRETTY {
			return fast_put_block_sep(fy, buf, p, limit, aux, depth, SLOP)
		} else {
			return fast_put_flow_sep(buf, p, limit, aux)
		}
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
			nb, np, nl, _ := fast_put_block_key_lead(fy, buf, p, limit, aux, depth, SLOP)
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
		return fast_put_member_key(fy, buf, p, limit, aux, depth, name, SLOP, PRETTY, ASCII)
	}
	put_sort_key :: #force_inline proc(fy: ^Fast_Yaml, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^Yaml_Sort_Key) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		kstr := k.text.s if k.text.dec_len == 0 else string(k.dec.buf[:k.dec.dec_len])
		return fast_put_member_key(fy, buf, p, limit, aux, depth, kstr, SLOP, PRETTY, ASCII)
	}
	noop_prep :: #force_inline proc(_: ^Fast_Yaml, _: ^Plan, _: runtime.Allocator) -> (struct{}, [^]u32, runtime.Allocator_Error) {
		return {}, nil, nil
	}
	noop_unprep :: #force_inline proc(_: ^Fast_Yaml) {}
	noop_order :: #force_inline proc "contextless" (_: struct{}, _: u32) -> u32 {
		return 0
	}

	return typed.marshal_direct(
		value, T, TAG, plan, fy,
		SLOP, ORDER, false, true, false,
		fast_buf_state, fast_sync_cursor, grow, fast_has_err,
		yaml_put_null, yaml_put_bool, yaml_put_i64, put_f64, put_rare,
		put_string_inline, put_string_sync,
		open_container, close_container, put_sep, put_key_lead, put_key_after,
		put_fast_key, put_member_key,
		noop_prep, noop_unprep, noop_order,
		yaml_make_sort_key, yaml_sort_key_less, put_sort_key,
		allocator,
		keys = yaml_key,
	)
}

@(private = "file")
yaml_put_nonfinite :: #force_inline proc "contextless" (p: [^]u8, f: f64, $JSON_DIALECT: bool) -> ([^]u8, bool) #no_bounds_check {
	when JSON_DIALECT {
		return p, false
	} else {
		if f != f {
			intrinsics.unaligned_store((^u32le)(p), YAML_NAN_TEXT)
			return p[4:], true
		}
		if f < 0 {
			intrinsics.unaligned_store((^u64le)(p), YAML_NINF_TEXT)
			return p[5:], true
		}
		intrinsics.unaligned_store((^u32le)(p), YAML_INF_TEXT)
		return p[4:], true
	}
}

@(private = "file")
yaml_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64, $JSON_DIALECT: bool) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f64(p, f)
	if intrinsics.expect(ok, true) {
		return p[n:], true
	}
	return yaml_put_nonfinite(p, f, JSON_DIALECT)
}

@(private = "file")
yaml_put_rare :: #force_inline proc "contextless" (p: [^]u8, s: typed.Direct_Scalar, $JSON_DIALECT: bool) -> ([^]u8, bool) #no_bounds_check {
	switch s.kind {
	case .U64:
		return p[spell.put_u64(p, s.raw):], true
	case .F32:
		f := transmute(f32)u32(s.raw)
		n, ok := spell.put_f32(p, f)
		if intrinsics.expect(ok, true) {
			return p[n:], true
		}
		return yaml_put_nonfinite(p, f64(f), JSON_DIALECT)
	case .Time:
		p[0] = '\''
		intrinsics.mem_copy_non_overlapping(p[1:], raw_data(s.text), len(s.text))
		p[1 + len(s.text)] = '\''
		return p[len(s.text) + 2:], true
	case .Key_Int:
		p[0] = '\''
		n := spell.put_i64(p[1:], i64(s.raw))
		p[1 + n] = '\''
		return p[n + 2:], true
	case .Key_Uint:
		p[0] = '\''
		n := spell.put_u64(p[1:], s.raw)
		p[1 + n] = '\''
		return p[n + 2:], true
	}
	return p, false
}

@(private = "file")
yaml_make_sort_key :: #force_inline proc "contextless" (dk: typed.Direct_Key) -> (k: Yaml_Sort_Key, ok: bool) #no_bounds_check {
	switch dk.kind {
	case .Text:
		k.text.s = dk.text
		k.text.dec_len = 0
	case .Int:
		tmp: [24]u8 = ---
		n := spell.put_i64(&tmp[0], i64(dk.raw))
		intrinsics.mem_copy_non_overlapping(&k.dec.buf[0], &tmp[0], n)
		k.dec.dec_len = u8(n)
	case .Uint:
		tmp: [24]u8 = ---
		n := spell.put_u64(&tmp[0], dk.raw)
		intrinsics.mem_copy_non_overlapping(&k.dec.buf[0], &tmp[0], n)
		k.dec.dec_len = u8(n)
	}
	return k, true
}

@(private = "file")
yaml_sort_key_less :: #force_inline proc "contextless" (a, b: ^Yaml_Sort_Key) -> bool #no_bounds_check {
	sa := a.text.s if a.text.dec_len == 0 else string(a.dec.buf[:a.dec.dec_len])
	sb := b.text.s if b.text.dec_len == 0 else string(b.dec.buf[:b.dec.dec_len])
	return sa < sb
}
