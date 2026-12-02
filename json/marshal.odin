package json

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed writes: an Odin value written as a JSON text, which JSONC and JSON5 read too, by the plan a typed read of its
// type is made by, so the names, enums and `-` of the tags are the ones a read takes and `unmarshal` returns the value.
// The plan of a call is made and freed with it when none is given.

// Writes `value`, of a type the plan takes, as a JSON text under `opts` in a buffer from `allocator` that the
// caller owns, with the tokens a `Writer` takes. `plan` is the plan of `T` that `plan_make` made, which a call that
// writes many values of one type makes once, else nil. A `Raw` member or a `time.Time` outside years 0 to 9999 is
// `Bad_Option` naming it, and a value with no JSON spelling, a non-finite float, is `Refused`.
marshal :: proc(value: ^$T, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: Write_Error) {
	return marshal_run({}, value, T, opts, plan, allocator)
}

// `marshal` into `sink`, through a buffer of `write.SINK_BYTES` from `allocator`. On a refusal or a failed sink the
// sink may hold a prefix of the text.
marshal_to :: proc(sink: io.Writer, value: ^$T, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, opts, plan, allocator)
	return err
}

@(private)
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	if err = check_write_opts(opts); err != nil {
		return nil, err
	}
	fj: Fast_Json
	oom_buf: [JSON_PRETTY_SLOP]u8 = ---
	fj.oom_scratch = &oom_buf[0]
	defer fj.oom_scratch = nil
	if e := write.out_start(&fj.out, allocator, sink, 0); e != nil {
		return nil, e
	}
	scratch := context.allocator
	if scratch.procedure == nil {
		scratch = allocator
	}
	if err = marshal_out(&fj, value, T, opts, plan, scratch); err != nil {
		write.out_drop(&fj.out)
		return nil, err
	}
	return write.out_finish(&fj.out)
}

@(private)
check_write_opts :: #force_inline proc "contextless" (opts: Write_Options) -> Write_Error {
	if opts.format != nil {
		return tape.Bad_Option{"format"}
	}
	if opts.grow_header || len(opts.header) > 0 {
		return tape.Bad_Option{"header" if len(opts.header) > 0 else "options"}
	}
	if opts.framing == .Lines && !write.compact(opts) {
		return tape.Bad_Option{"framing"}
	}
	return nil
}

// Bytes reserved ahead of the cursor for inline leaf values (numbers, short strings, booleans, null, RFC 3339).
@(private)
JSON_LEAF_ROOM :: 64
// Maximum indent bytes written in-line before falling back to `fast_put_line_long`.
@(private)
JSON_LINE_MAX :: 1024
// Room reserved per compact struct member (lead + pre-encoded key <= 255 B + 16 B copy pad + leaf).
@(private = "file")
JSON_MEMBER_ROOM :: 1 + 256 + 16 + JSON_LEAF_ROOM
// Room reserved in pretty mode: covers close indent + `}` + `,` + next-struct indent during list-of-structs frame reuse.
@(private = "file")
JSON_PRETTY_CLOSE_ROOM :: 2 * (1 + JSON_LINE_MAX) + 32
// Guaranteed free bytes ahead of `p` when `uintptr(p) <= uintptr(limit)`.
@(private)
JSON_COMPACT_SLOP :: JSON_MEMBER_ROOM
@(private)
JSON_PRETTY_SLOP :: JSON_PRETTY_CLOSE_ROOM

#assert(JSON_COMPACT_SLOP <= write.ROOM_MAX)
#assert(JSON_PRETTY_SLOP <= write.ROOM_MAX)

// Compact 24-byte sorted map key (`dec_len == 0` => `text.s`, `1..=20` => `dec.buf[:dec_len]`).
@(private = "file")
Json_Sort_Key :: struct #raw_union {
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
#assert(size_of(Json_Sort_Key) == 24)

@(private)
Fast_Json :: struct {
	out:         write.Out,
	line_fill:   JSON_V,
	fill:        u64,
	width:       int,
	oom_scratch: [^]u8,
}

@(private)
fast_init_pretty :: #force_inline proc "contextless" (fj: ^Fast_Json, opts: Write_Options) {
	fill_u64 := u64(0x0909_0909_0909_0909) if opts.tab else u64(0x2020_2020_2020_2020)
	fj.fill = fill_u64
	fj.line_fill = transmute(JSON_V)[2]u64{fill_u64, fill_u64}
	fj.width = 1 if opts.tab else int(opts.indent)
}

@(private)
marshal_out :: proc(fj: ^Fast_Json, value: rawptr, T: typeid, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> Write_Error {
	if opts.framing == .Seq {
		write.put_byte(&fj.out, RECORD_SEPARATOR)
	}
	fast_init_pretty(fj, opts)
	pretty := !write.compact(opts)
	refusal: typed.Marshal_Refusal
	err: tape.Error
	if opts.sort_keys {
		refusal, err = marshal_sort(fj, value, T, plan, pretty, opts.ascii, true, allocator)
	} else {
		refusal, err = marshal_sort(fj, value, T, plan, pretty, opts.ascii, false, allocator)
	}
	if fj.out.err != nil {
		return fj.out.err
	}
	if err != nil {
		return write.typed_error(err)
	}
	if refusal != .None {
		why := write.Refusal.No_Spelling if refusal == .No_Spelling else write.Refusal.Malformed
		return write.Refused{0, why}
	}
	if opts.framing != .None {
		write.put_byte(&fj.out, '\n')
	}
	return fj.out.err
}

@(private)
marshal_sort :: #force_inline proc(
	fj: ^Fast_Json, value: rawptr, T: typeid, plan: ^Plan,
	pretty, ascii: bool, $SORT_KEYS: bool, allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	switch {
	case !pretty && !ascii: return marshal_mode(fj, value, T, plan, false, false, SORT_KEYS, allocator)
	case pretty && !ascii:  return marshal_mode(fj, value, T, plan, true, false, SORT_KEYS, allocator)
	case !pretty && ascii:  return marshal_mode(fj, value, T, plan, false, true, SORT_KEYS, allocator)
	}
	return marshal_mode(fj, value, T, plan, true, true, SORT_KEYS, allocator)
}

@(private)
marshal_mode :: #force_no_inline proc(
	fj: ^Fast_Json,
	value: rawptr,
	T: typeid,
	plan: ^Plan,
	$PRETTY, $ASCII, $SORT_KEYS: bool,
	allocator: runtime.Allocator,
) -> (typed.Marshal_Refusal, tape.Error) {
	SLOP :: JSON_PRETTY_SLOP when PRETTY else JSON_COMPACT_SLOP
	ORDER :: typed.Key_Order.Text when SORT_KEYS else typed.Key_Order.None

	put_string_sync :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		when ASCII {
			return fast_put_string_ascii_sync(fj, buf, p, limit, s, slop)
		} else {
			return fast_put_string_utf8_sync(fj, buf, p, limit, s, slop)
		}
	}
	close_container :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		buf, p, limit := buf, p, limit
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = fast_grow(fj, buf, p, SLOP, SLOP)
		}
		if is_obj {
			if aux == '{' {
				p[0], p[1] = '{', '}'
				return buf, p[2:], limit
			}
			when PRETTY {
				buf, p, limit, _ = fast_put_line(fj, buf, p, limit, depth, SLOP)
			}
			p[0] = '}'
			return buf, p[1:], limit
		}
		when PRETTY {
			if aux != 0 {
				buf, p, limit, _ = fast_put_line(fj, buf, p, limit, depth, SLOP)
			}
		}
		p[0] = ']'
		return buf, p[1:], limit
	}
	put_sep :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		p := p
		p[0] = ','
		p = p[aux^:]
		aux^ = 1
		when PRETTY {
			return fast_put_line(fj, buf, p, limit, depth, SLOP)
		} else {
			return buf, p, limit, false
		}
	}
	put_key_lead :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		p[0] = u8(aux^)
		aux^ = ','
		when PRETTY {
			return fast_put_line(fj, buf, p[1:], limit, depth, SLOP)
		} else {
			return buf, p[1:], limit, false
		}
	}
	put_key_after :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
		return json_put_key_after(p, PRETTY)
	}
	put_fast_key :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		buf, p, limit := buf, p, limit
		p[0] = u8(aux^)
		aux^ = ','
		p = p[1:]
		when PRETTY {
			buf, p, limit, _ = fast_put_line(fj, buf, p, limit, depth, SLOP)
		}
		p = p[typed.put_fast_bytes(p, src, size):]
		when PRETTY {
			p[0] = ' '
			return buf, p[1:], limit
		} else {
			return buf, p, limit
		}
	}
	put_member_key :: #force_inline proc(fj: ^Fast_Json, pv: struct{}, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, member_id: u32) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		_ = pv
		_ = member_id
		buf, p, limit := buf, p, limit
		buf, p, limit, _ = put_key_lead(fj, buf, p, limit, aux, depth)
		if wrote := fast_put_string_inline(p, name); wrote > 0 {
			return buf, json_put_key_after(p[wrote:], PRETTY), limit, true
		}
		ok: bool
		buf, p, limit, ok = put_string_sync(fj, buf, p, limit, name, SLOP)
		if !ok {
			return buf, p, limit, false
		}
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = fast_grow(fj, buf, p, SLOP, SLOP)
		}
		return buf, json_put_key_after(p, PRETTY), limit, true
	}
	put_sort_key :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^Json_Sort_Key) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		kstr := k.text.s if k.text.dec_len == 0 else string(k.dec.buf[:k.dec.dec_len])
		return put_member_key(fj, {}, buf, p, limit, aux, depth, kstr, 0)
	}
	noop_prep :: #force_inline proc(_: ^Fast_Json, _: ^Plan, _: runtime.Allocator) -> (struct{}, [^]u32, runtime.Allocator_Error) {
		return {}, nil, nil
	}
	noop_unprep :: #force_inline proc(_: ^Fast_Json) {}
	noop_order :: #force_inline proc "contextless" (_: struct{}, _: u32) -> u32 {
		return 0
	}

	return typed.marshal_direct(
		value, T, TAG, plan, fj,
		SLOP, ORDER, false, true, false,
		fast_buf_state, fast_sync_cursor, fast_grow, fast_has_err,
		json_put_null, json_put_bool, json_put_i64, json_put_f64, json_put_rare,
		fast_put_string_inline, put_string_sync,
		json_open_container, close_container, put_sep, put_key_lead, put_key_after,
		put_fast_key, put_member_key,
		noop_prep, noop_unprep, noop_order,
		json_make_sort_key, json_sort_key_less, put_sort_key,
		allocator,
		keys = typed.quoted_key,
	)
}

@(private)
json_put_key_after :: #force_inline proc "contextless" (p: [^]u8, $PRETTY: bool) -> [^]u8 #no_bounds_check {
	when PRETTY {
		p[0], p[1] = ':', ' '
		return p[2:]
	} else {
		p[0] = ':'
		return p[1:]
	}
}

// Invariant: caller guarantees >= 4 writable bytes at `p`.
@(private)
json_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	intrinsics.unaligned_store((^u32le)(p), NULL_TEXT)
	return p[4:]
}

// Invariant: caller guarantees >= 8 writable bytes at `p` (the `false` branch writes 8 bytes via `u64le` and advances 5).
@(private)
json_put_bool :: #force_inline proc "contextless" (p: [^]u8, b: bool) -> [^]u8 #no_bounds_check {
	if b {
		intrinsics.unaligned_store((^u32le)(p), TRUE_TEXT)
		return p[4:]
	}
	intrinsics.unaligned_store((^u64le)(p), FALSE_TEXT)
	return p[5:]
}

// Invariant: caller guarantees >= 24 writable bytes at `p`.
@(private)
json_put_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> [^]u8 #no_bounds_check {
	return p[spell.put_i64(p, v):]
}

// Invariant: caller guarantees >= 32 writable bytes at `p`.
@(private = "file")
json_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f64(p, f)
	return p[n:], ok
}

// Invariant: caller guarantees >= JSON_LEAF_ROOM (64) writable bytes at `p`.
@(private = "file")
json_put_rare :: #force_inline proc "contextless" (p: [^]u8, s: typed.Direct_Scalar) -> ([^]u8, bool) #no_bounds_check {
	switch s.kind {
	case .U64:
		return p[spell.put_u64(p, s.raw):], true
	case .F32:
		n, ok := spell.put_f32(p, transmute(f32)u32(s.raw))
		return p[n:], ok
	case .Time:
		p[0] = '"'
		intrinsics.mem_copy_non_overlapping(p[1:], raw_data(s.text), len(s.text))
		p[1 + len(s.text)] = '"'
		return p[len(s.text) + 2:], true
	case .Key_Int:
		p[0] = '"'
		n := spell.put_i64(p[1:], i64(s.raw))
		p[1 + n] = '"'
		return p[n + 2:], true
	case .Key_Uint:
		p[0] = '"'
		n := spell.put_u64(p[1:], s.raw)
		p[1 + n] = '"'
		return p[n + 2:], true
	}
	return p, false
}

// Invariant: caller guarantees >= 2 writable bytes at `p`. Objects defer `{` in `init_aux` so empty/all-omitted structs close as `{}`.
@(private)
json_open_container :: #force_inline proc "contextless" (p: [^]u8, is_obj: bool, count: u64, empty: bool) -> ([^]u8, u32) #no_bounds_check {
	_ = count
	if is_obj {
		if empty {
			p[0], p[1] = '{', '}'
			return p[2:], 0
		}
		return p, '{'
	}
	if empty {
		p[0], p[1] = '[', ']'
		return p[2:], 0
	}
	p[0] = '['
	return p[1:], 0
}

@(private = "file")
json_make_sort_key :: #force_inline proc "contextless" (dk: typed.Direct_Key) -> (k: Json_Sort_Key, ok: bool) #no_bounds_check {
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

@(private = "file", require_results)
json_str_less :: #force_inline proc "contextless" (a, b: string) -> bool #no_bounds_check {
	na, nb := len(a), len(b)
	n := min(na, nb)
	pa, pb := raw_data(a), raw_data(b)
	if n >= 8 {
		for i := 0; i + 8 < n; i += 8 {
			wa := u64(intrinsics.unaligned_load((^u64be)(pa[i:])))
			wb := u64(intrinsics.unaligned_load((^u64be)(pb[i:])))
			if wa != wb {
				return wa < wb
			}
		}
		wa := u64(intrinsics.unaligned_load((^u64be)(pa[n - 8:])))
		wb := u64(intrinsics.unaligned_load((^u64be)(pb[n - 8:])))
		if wa != wb {
			return wa < wb
		}
		return na < nb
	}
	for i in 0 ..< n {
		if pa[i] != pb[i] {
			return pa[i] < pb[i]
		}
	}
	return na < nb
}

@(private = "file")
json_sort_key_less :: #force_inline proc "contextless" (a, b: ^Json_Sort_Key) -> bool #no_bounds_check {
	if (a.text.dec_len | b.text.dec_len) == 0 {
		return json_str_less(a.text.s, b.text.s)
	}
	sa := a.text.s if a.text.dec_len == 0 else string(a.dec.buf[:a.dec.dec_len])
	sb := b.text.s if b.text.dec_len == 0 else string(b.dec.buf[:b.dec.dec_len])
	return json_str_less(sa, sb)
}

@(private)
fast_buf_state :: #force_inline proc "contextless" (fj: ^Fast_Json, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	out := &fj.out
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
}

@(private)
fast_sync_cursor :: #force_inline proc "contextless" (fj: ^Fast_Json, buf, p: [^]u8) {
	fj.out.cursor = int(intrinsics.ptr_sub(p, buf))
}

@(private, cold)
fast_grow :: #force_no_inline proc(fj: ^Fast_Json, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	fj.out.cursor = int(intrinsics.ptr_sub(p, buf))
	q := write.room(&fj.out, need)
	out := &fj.out
	if intrinsics.expect(q == nil, false) {
		s := fj.oom_scratch
		return s, s, s
	}
	return out.buf, q, out.buf[max(out.size - slop, 0):]
}

@(private)
fast_has_err :: #force_inline proc "contextless" (fj: ^Fast_Json) -> bool {
	return fj.out.err != nil
}

// Writes `'\n'` + `depth * fj.width` indent bytes inline when `<= JSON_LINE_MAX`, else delegates to `fast_put_line_long`.
// Returns `grew = true` only when `fast_put_line_long` ran.
@(private)
fast_put_line :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, depth, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	n := depth * fj.width
	if n > JSON_LINE_MAX {
		nbuf, np, nlimit := fast_put_line_long(fj, buf, p, n, slop)
		return nbuf, np, nlimit, true
	}
	p[0] = '\n'
	fill := fj.line_fill
	kernel.store16(p[1:], fill)
	if n > 16 {
		for k := 16; k < n; k += 16 {
			kernel.store16(p[1 + k:], fill)
		}
	}
	return buf, p[n + 1:], limit, false
}

@(private, cold)
fast_put_line_long :: #force_no_inline proc(fj: ^Fast_Json, buf, p: [^]u8, n, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	fj.out.cursor = int(intrinsics.ptr_sub(p, buf))
	write.line_indent(&fj.out, 1, fj.fill, n)
	q := write.room(&fj.out, slop)
	out := &fj.out
	if intrinsics.expect(q == nil, false) {
		s := fj.oom_scratch
		return s, s, s
	}
	return out.buf, q, out.buf[max(out.size - slop, 0):]
}

@(private, require_results)
fast_resync_fail :: #force_inline proc "contextless" (fj: ^Fast_Json) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	out := &fj.out
	if intrinsics.expect(out.buf == nil, false) {
		sc := fj.oom_scratch
		return sc, sc, sc, false
	}
	return out.buf, out.buf[out.cursor:], out.buf, false
}

@(private, require_results)
fast_resync_room :: #force_inline proc(fj: ^Fast_Json, slop: int, check_room: bool) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	out := &fj.out
	if check_room && out.size - out.cursor < slop {
		if out.err == nil {
			_ = write.room(out, slop)
		}
		if intrinsics.expect(out.buf == nil, false) {
			sc := fj.oom_scratch
			return sc, sc, sc, true
		}
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):], true
}

@(private)
fast_put_string_sync :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, s: string, slop: int, $ASCII: bool) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	when !kernel.NO_SIMD && ODIN_ENDIAN == .Little {
		n := len(s)
		if n >= 16 && uintptr(n + 18) <= uintptr(limit) - uintptr(p) && uintptr(p) <= uintptr(limit) && fj.out.err == nil {
			if clean, _ := put_clean_ascii_mid(p, s); clean {
				return buf, p[n + 2:], limit, true
			}
		}
	}
	fj.out.cursor = int(intrinsics.ptr_sub(p, buf))
	if !put_string_long_fast(&fj.out, s, ASCII, true) {
		return fast_resync_fail(fj)
	}
	return fast_resync_room(fj, slop, true)
}

@(private)
fast_put_string_utf8_sync :: #force_no_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	return fast_put_string_sync(fj, buf, p, limit, s, slop, false)
}

@(private)
fast_put_string_ascii_sync :: #force_no_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	return fast_put_string_sync(fj, buf, p, limit, s, slop, true)
}
