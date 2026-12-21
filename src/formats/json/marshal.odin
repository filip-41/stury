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
// caller owns. `plan` is the plan of `T` that `plan_make` made, which a call that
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

@(private = "file")
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	if err = check_marshal_opts(opts); err != nil {
		return nil, err
	}
	fj: Fast_Json
	oom_buf: [JSON_PRETTY_SLOP]u8 = ---
	scratch := write.fast_start(&fj.fast, &oom_buf[0], allocator, sink) or_return
	return write.fast_finish(&fj.fast, marshal_out(&fj, value, T, opts, plan, scratch))
}

@(private)
check_write_opts :: #force_inline proc "contextless" (opts: Write_Options) -> Write_Error {
	if err := write.check_options(0, 0, opts, {.Indent, .Sort_Keys, .Ascii, .Framing, .Node, .Jcs}); err != nil {
		return err
	}
	if opts.jcs && (!write.compact(opts) || opts.ascii || opts.framing != .None) {
		return tape.Bad_Option{"options"}
	}
	return nil
}

@(private)
check_marshal_opts :: #force_inline proc "contextless" (opts: Write_Options) -> Write_Error {
	return write.check_options(0, 0, opts, {.Indent, .Sort_Keys, .Ascii, .Framing})
}

// Bytes reserved ahead of the cursor for inline leaf values (numbers, short strings, booleans, null, RFC 3339).
@(private = "file")
JSON_LEAF_ROOM :: 64
// Maximum indent bytes written in-line before falling back to `fast_put_line_long`.
@(private = "file")
JSON_LINE_MAX :: 1024
// Room reserved per compact struct member (lead + pre-encoded key <= 255 B + 16 B copy pad + leaf).
@(private = "file")
JSON_MEMBER_ROOM :: 1 + 256 + 16 + JSON_LEAF_ROOM
// Room reserved in pretty mode: covers close indent + `}` + `,` + next-struct indent during list-of-structs frame reuse.
@(private = "file")
JSON_PRETTY_CLOSE_ROOM :: 2 * (1 + JSON_LINE_MAX) + 32
// Free bytes ahead of `p` when `uintptr(p) <= uintptr(limit)`.
@(private)
JSON_COMPACT_SLOP :: JSON_MEMBER_ROOM
@(private)
JSON_PRETTY_SLOP :: JSON_PRETTY_CLOSE_ROOM

#assert(JSON_COMPACT_SLOP <= write.ROOM_MAX)
#assert(JSON_PRETTY_SLOP <= write.ROOM_MAX)

@(private)
Fast_Json :: struct {
	using fast: write.Fast_Out,
	line_fill:  JSON_V,
	fill:       u64,
	width:      int,
}

@(private)
fast_init_pretty :: #force_inline proc "contextless" (fj: ^Fast_Json, opts: Write_Options) {
	fill_u64 := u64(0x0909_0909_0909_0909) if opts.tab else u64(0x2020_2020_2020_2020)
	fj.fill = fill_u64
	fj.line_fill = transmute(JSON_V)[2]u64{fill_u64, fill_u64}
	fj.width = 1 if opts.tab else int(opts.indent)
}

@(private = "file")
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
	if merr := write.fast_marshal_err(&fj.fast, err, refusal, typed.Marshal_Refusal.No_Spelling); merr != nil {
		return merr
	}
	if opts.framing != .None {
		write.put_byte(&fj.out, '\n')
	}
	return fj.out.err
}

@(private = "file")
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

@(private = "file")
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
		return json_put_string_sync(fj, buf, p, limit, s, slop, ASCII)
	}
	close_container :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
		return json_close_container(fj, buf, p, limit, is_obj, aux, depth, PRETTY, SLOP)
	}
	put_sep :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		return json_put_sep(fj, buf, p, limit, aux, depth, PRETTY, SLOP)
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
		return json_put_fast_key(fj, buf, p, limit, aux, depth, src, size, PRETTY, SLOP)
	}
	put_member_key :: #force_inline proc(fj: ^Fast_Json, pv: struct{}, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, member_id: u32) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		_ = pv
		_ = member_id
		return json_put_member_key(fj, buf, p, limit, aux, depth, name, PRETTY, ASCII, SLOP)
	}
	put_sort_key :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int, k: ^typed.Text_Sort_Key) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
		return json_put_member_key(fj, buf, p, limit, aux, depth, typed.text_sort_key_str(k), PRETTY, ASCII, SLOP)
	}
	noop_prep :: #force_inline proc(_: ^Fast_Json, _: ^Plan, _: runtime.Allocator) -> (struct{}, [^]u32, runtime.Allocator_Error) {
		return {}, nil, nil
	}
	noop_unprep :: #force_inline proc(_: ^Fast_Json) {}

	return typed.marshal_direct(
		value, T, TAG, plan, fj,
		SLOP, ORDER, false, true, false, false,
		fast_buf_state, fast_sync_cursor, fast_grow, fast_has_err,
		write.fast_put_null, write.fast_put_bool, write.fast_put_i64, write.fast_put_f64, json_put_rare,
		fast_put_string_inline, put_string_sync,
		json_open_container, close_container, put_sep, put_key_lead, put_key_after,
		put_fast_key, put_member_key,
		noop_prep, noop_unprep, typed.marshal_noop_order,
		typed.make_text_sort_key, typed.text_sort_key_less, put_sort_key,
		allocator,
		keys = quoted_key,
	)
}

// A JSON-style key, `"name":`, for a name of printable ASCII that needs no escape (identical in UTF-8 and
// `\u`-escaped ASCII modes). Only validates bytes on the measure pass (`dst == nil`).
@(private)
quoted_key :: proc "contextless" (name: string, dst: []u8) -> int {
	if dst == nil {
		for c in transmute([]u8)name {
			if c < 0x20 || c >= 0x80 || c == '"' || c == '\\' {
				return 0
			}
		}
	} else {
		dst[0] = '"'
		copy(dst[1:], name)
		dst[len(name) + 1], dst[len(name) + 2] = '"', ':'
	}
	return len(name) + 3
}

@(private)
json_put_string_sync :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, s: string, slop: int, $ASCII: bool) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	when ASCII {
		return fast_put_string_ascii_sync(fj, buf, p, limit, s, slop)
	} else {
		return fast_put_string_utf8_sync(fj, buf, p, limit, s, slop)
	}
}

@(private)
json_close_container :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int, $PRETTY: bool, $SLOP: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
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

@(private)
json_put_sep :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int, $PRETTY: bool, $SLOP: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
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

@(private)
json_put_fast_key :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int, src: [^]u8, size: int, $PRETTY: bool, $SLOP: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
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

@(private)
json_put_member_key :: #force_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, aux: ^u32, depth: int, name: string, $PRETTY, $ASCII: bool, $SLOP: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	buf, p, limit := buf, p, limit
	p[0] = u8(aux^)
	aux^ = ','
	p = p[1:]
	when PRETTY {
		buf, p, limit, _ = fast_put_line(fj, buf, p, limit, depth, SLOP)
	}
	if wrote := fast_put_string_inline(p, name); wrote > 0 {
		return buf, json_put_key_after(p[wrote:], PRETTY), limit, true
	}
	ok: bool
	buf, p, limit, ok = json_put_string_sync(fj, buf, p, limit, name, SLOP, ASCII)
	if !ok {
		return buf, p, limit, false
	}
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = fast_grow(fj, buf, p, SLOP, SLOP)
	}
	return buf, json_put_key_after(p, PRETTY), limit, true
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

// Needs >= `JSON_LEAF_ROOM` (64) writable bytes at `p`.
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

// Needs >= 2 writable bytes at `p`. Objects defer `{` in `init_aux` so empty or all-omitted structs close as `{}`.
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

@(private)
fast_buf_state :: #force_inline proc "contextless" (fj: ^Fast_Json, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	return write.fast_buf_state(&fj.fast, slop)
}

@(private)
fast_sync_cursor :: #force_inline proc "contextless" (fj: ^Fast_Json, buf, p: [^]u8) {
	write.fast_sync_cursor(&fj.fast, buf, p)
}

@(private, cold)
fast_grow :: #force_inline proc(fj: ^Fast_Json, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	return write.fast_grow(&fj.fast, buf, p, need, slop)
}

@(private)
fast_has_err :: #force_inline proc "contextless" (fj: ^Fast_Json) -> bool {
	return write.fast_has_err(&fj.fast)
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

@(private = "file", cold)
fast_put_line_long :: #force_no_inline proc(fj: ^Fast_Json, buf, p: [^]u8, n, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	fj.out.cursor = int(intrinsics.ptr_sub(p, buf))
	if !write.fast_ensure_heap(&fj.fast, n + slop + 16) {
		s := fj.oom_scratch
		return s, s, s
	}
	write.line_indent(&fj.out, 1, fj.fill, n)
	nb, np, nl, _ := write.fast_resync_room(&fj.fast, slop)
	return nb, np, nl
}

@(private = "file")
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
	if fj.on_stack {
		avail := fj.out.size - fj.out.cursor
		if len(s) > JSON_SEGMENT || 6 * len(s) + 116 + slop > avail {
			if !write.fast_spill_to_heap(&fj.fast, max(len(s) + 18 + slop, write.ROOM_MAX)) {
				sc := fj.oom_scratch
				return sc, sc, sc, true
			}
		}
	}
	if !put_string_long_fast(&fj.out, s, ASCII, true) {
		return write.fast_resync_fail(&fj.fast)
	}
	return write.fast_resync_room(&fj.fast, slop)
}

@(private = "file")
fast_put_string_utf8_sync :: #force_no_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	return fast_put_string_sync(fj, buf, p, limit, s, slop, false)
}

@(private = "file")
fast_put_string_ascii_sync :: #force_no_inline proc(fj: ^Fast_Json, buf, p, limit: [^]u8, s: string, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	return fast_put_string_sync(fj, buf, p, limit, s, slop, true)
}
