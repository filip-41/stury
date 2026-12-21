package query

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:simd"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/base/stack"
import "stury:lib/core/tape"

// Values written as JSON text, with no recursion over their depth.

Json_Options :: struct {
	indent:    int, // values <= 0 are treated as compact (0) when `!tab`
	tab:       bool,
	sort_keys: bool,
	ascii:     bool,
	double:    proc(buf: []u8, f: f64) -> string,
	too_deep:  string,
}

@(private = "file")
Write_Frame :: struct {
	v:     Value,
	c:     Cursor,
	keys:  [dynamic]Value,
	i:     int,
	first: bool,
}

@(require_results)
write_json :: proc(h: ^Heap, out: ^[dynamic]u8, v: Value, opts: Json_Options = {}) -> Status {
	if t := type_of(v); t != .Array && t != .Object {
		return write_scalar(h, out, v, opts)
	}
	if v.kind == .Node {
		d := (^Doc_Block)(v.p)
		if can_write_node_direct(d, opts) {
			return write_node_json(h, out, d, tape.Node_Index(v.n), opts, 0)
		}
	}
	pretty := opts.indent > 0 || opts.tab
	compact_utf8 := !pretty && !opts.ascii
	if compact_utf8 && !opts.sort_keys && v.kind == .Object {
		if ob := (^Object_Block)(v.p); ob.flags & BLOCK_HAS_CONTAINER == 0 {
			return write_flat_built_object(h, out, ob, opts)
		}
	}
	st: stack.Small_Stack(Write_Frame, 8)
	defer stack.drain(&st, h, drop_write_frame)
	open_write(h, out, &st, retain(v), opts) or_return
	for stack.len(&st) > 0 {
		f := stack.top(&st)
		k, x: Value
		more: bool
		borrowed := false
		if f.keys != nil {
			if more = f.i < len(f.keys); more {
				k = retain(f.keys[f.i])
				ms: Status
				x, ms = member(h, f.v, text_of(k))
				if ms != .Ok {
					release(h, k)
					return ms
				}
				f.i += 1
			}
		} else if f.v.kind == .Array {
			items := items_of(f.v)
			if more = f.i < len(items); more {
				x = items[f.i]
				f.i += 1
				borrowed = true
			}
		} else if f.v.kind == .Object {
			entries := entries_of(f.v)
			if more = f.i < len(entries); more {
				e := entries[f.i]
				k, x = e.key, e.value
				f.i += 1
				borrowed = true
			}
		} else {
			k, x, more = cursor_next(h, &f.c) or_return
		}
		object := type_of(f.v) == .Object
		if !more {
			if !f.first && pretty {
				write_newline(h, out, opts, stack.len(&st) - 1) or_return
			}
			put_byte(h, out, '}' if object else ']') or_return
			drop_write_frame(h, f)
			stack.pop(&st)
			continue
		}
		s: Status
		if compact_utf8 && object {
			s = write_compact_key(h, out, text_of(k), !f.first)
			f.first = false
			if !borrowed {
				release(h, k)
			}
		} else {
			s = put_byte(h, out, ',') if !f.first else .Ok
			f.first = false
			if s == .Ok && pretty { s = write_newline(h, out, opts, stack.len(&st)) }
			if s == .Ok && object { s = write_text(h, out, text_of(k), opts.ascii) }
			if !borrowed {
				release(h, k)
			}
			if object {
				if s == .Ok { s = put_byte(h, out, ':') }
				if s == .Ok && (opts.indent > 0 || opts.tab) { s = put_byte(h, out, ' ') }
			}
		}
		if s != .Ok {
			if !borrowed {
				release(h, x)
			}
			return s
		}
		if t := type_of(x); t == .Array || t == .Object {
			if stack.len(&st) >= depth_limit(h) {
				if !borrowed {
					release(h, x)
				}
				if opts.too_deep == "" {
					return fail(h, .Depth, .To_Text)
				}
				put_bytes(h, out, opts.too_deep) or_return
				continue
			}
			if compact_utf8 && !opts.sort_keys && x.kind == .Object {
				if ob := (^Object_Block)(x.p); ob.flags & BLOCK_HAS_CONTAINER == 0 {
					fs := write_flat_built_object(h, out, ob, opts)
					if !borrowed {
						release(h, x)
					}
					fs or_return
					continue
				}
			}
			if x.kind == .Node {
				d := (^Doc_Block)(x.p)
				if can_write_node_direct(d, opts) {
					ns := write_node_json(h, out, d, tape.Node_Index(x.n), opts, stack.len(&st))
					if !borrowed {
						release(h, x)
					}
					ns or_return
					continue
				}
			}
			open_write(h, out, &st, retain(x) if borrowed else x, opts) or_return
			continue
		}
		s = write_scalar(h, out, x, opts)
		if !borrowed {
			release(h, x)
		}
		s or_return
	}
	return .Ok
}

@(private = "file")
ensure_room :: #force_inline proc(h: ^Heap, out: ^[dynamic]u8, need: int) -> Status {
	if cap(out) - len(out) >= need {
		return .Ok
	}
	return grow_out(h, out, need)
}

@(private = "file", cold)
grow_out :: #force_no_inline proc(h: ^Heap, out: ^[dynamic]u8, need: int) -> Status {
	if need < 0 || need > max(int) - len(out) {
		return fail_memory(h)
	}
	min_want := len(out) + need
	doubled := 2 * cap(out) if cap(out) <= max(int) / 2 else max(int)
	want := max(min_want, max(doubled, 64))
	if h.limit > 0 && u64(want) > h.limit {
		want = min_want
		if u64(want) > h.limit {
			return fail_memory(h)
		}
	}
	if reserve(out, want) != nil {
		return fail_memory(h)
	}
	return .Ok
}

@(private)
put_byte :: #force_inline proc(h: ^Heap, out: ^[dynamic]u8, c: u8) -> Status #no_bounds_check {
	ensure_room(h, out, 1) or_return
	raw := (^runtime.Raw_Dynamic_Array)(out)
	([^]u8)(raw.data)[raw.len] = c
	raw.len += 1
	return .Ok
}

@(private)
put_bytes :: #force_inline proc(h: ^Heap, out: ^[dynamic]u8, s: string) -> Status #no_bounds_check {
	ensure_room(h, out, len(s)) or_return
	raw := (^runtime.Raw_Dynamic_Array)(out)
	intrinsics.mem_copy_non_overlapping(&([^]u8)(raw.data)[raw.len], raw_data(s), len(s))
	raw.len += len(s)
	return .Ok
}

@(private)
write_plain_quoted :: #force_inline proc(h: ^Heap, out: ^[dynamic]u8, s: string) -> Status #no_bounds_check {
	when size_of(int) < 8 {
		if len(s) > max(int) - 2 {
			return fail_memory(h)
		}
	}
	need := len(s) + 2
	ensure_room(h, out, need) or_return
	raw := (^runtime.Raw_Dynamic_Array)(out)
	dst := ([^]u8)(raw.data)[raw.len:]
	dst[0] = '"'
	intrinsics.mem_copy_non_overlapping(&dst[1], raw_data(s), len(s))
	dst[need - 1] = '"'
	raw.len += need
	return .Ok
}

@(private)
write_compact_key :: #force_inline proc(h: ^Heap, out: ^[dynamic]u8, s: string, comma: bool) -> Status #no_bounds_check {
	if intrinsics.expect(plain_run_end(s, 0) == len(s), true) {
		when size_of(int) < 8 {
			if len(s) > max(int) - (3 + int(comma)) {
				return fail_memory(h)
			}
		}
		need := len(s) + 3 + int(comma)
		ensure_room(h, out, need) or_return
		raw := (^runtime.Raw_Dynamic_Array)(out)
		dst := ([^]u8)(raw.data)[raw.len:]
		off := 0
		if comma {
			dst[0] = ','
			off = 1
		}
		dst[off] = '"'
		intrinsics.mem_copy_non_overlapping(&dst[off + 1], raw_data(s), len(s))
		dst[off + 1 + len(s)] = '"'
		dst[off + 2 + len(s)] = ':'
		raw.len += need
		return .Ok
	}
	return write_compact_key_slow(h, out, s, comma)
}

@(private = "file", cold)
write_compact_key_slow :: #force_no_inline proc(h: ^Heap, out: ^[dynamic]u8, s: string, comma: bool) -> Status {
	if comma {
		put_byte(h, out, ',') or_return
	}
	write_text(h, out, s, false) or_return
	return put_byte(h, out, ':')
}

@(private = "file")
drop_write_frame :: proc(h: ^Heap, f: ^Write_Frame) {
	cursor_close(&f.c)
	drop_values(h, &f.keys)
	release(h, f.v)
	f^ = {}
}

@(private = "file")
open_write :: proc(h: ^Heap, out: ^[dynamic]u8, st: ^stack.Small_Stack(Write_Frame, 8), v: Value, opts: Json_Options) -> Status {
	object := type_of(v) == .Object
	if length_of(h, v) == 0 {
		release(h, v)
		return put_bytes(h, out, "{}" if object else "[]")
	}
	if s := put_byte(h, out, '{' if object else '['); s != .Ok {
		release(h, v)
		return s
	}
	f := Write_Frame{v = v, first = true}
	if object && opts.sort_keys {
		keys, s := sorted_keys(h, v)
		if s != .Ok {
			release(h, v)
			return s
		}
		f.keys = keys
	} else if v.kind != .Array && v.kind != .Object {
		c, s := cursor_open(h, v)
		if s != .Ok {
			release(h, v)
			return s
		}
		f.c = c
	}
	if ps := small_stack_push(h, st, f); ps != .Ok {
		drop_write_frame(h, &f)
		return ps
	}
	return .Ok
}

@(private)
write_newline :: #force_no_inline proc(h: ^Heap, out: ^[dynamic]u8, opts: Json_Options, depth: int) -> Status #no_bounds_check {
	count := max(depth, 0) if opts.tab else 0
	if !opts.tab && opts.indent > 0 && depth > 0 {
		if depth > (max(int) - 1) / opts.indent { return fail_memory(h) }
		count = depth * opts.indent
	}
	ensure_room(h, out, 1 + count) or_return
	raw := (^runtime.Raw_Dynamic_Array)(out)
	dst := ([^]u8)(raw.data)[raw.len:]
	dst[0] = '\n'
	if count > 0 { runtime.memset(&dst[1], '\t' if opts.tab else ' ', count) }
	raw.len += 1 + count
	return .Ok
}

// Compact UTF-8 JSON emitter for flat built objects (`BLOCK_HAS_CONTAINER == 0`), avoiding `Write_Frame` push/pop.
@(private = "file", require_results)
write_flat_built_object :: proc(h: ^Heap, out: ^[dynamic]u8, ob: ^Object_Block, opts: Json_Options) -> Status #no_bounds_check {
	entries := object_entries(ob)
	if len(entries) == 0 {
		return put_bytes(h, out, "{}")
	}
	put_byte(h, out, '{') or_return
	for e, i in entries {
		write_compact_key(h, out, text_of(e.key), i > 0) or_return
		write_scalar(h, out, e.value, opts) or_return
	}
	return put_byte(h, out, '}')
}

@(private, require_results)
write_scalar :: proc(h: ^Heap, out: ^[dynamic]u8, v: Value, opts: Json_Options) -> Status #no_bounds_check {
	if v.kind == .Int {
		ensure_room(h, out, 24) or_return
		raw := (^runtime.Raw_Dynamic_Array)(out)
		raw.len += spell.put_i64(&([^]u8)(raw.data)[raw.len], v.i)
		return .Ok
	}
	#partial switch type_of(v) {
	case .Absent, .Null: return put_bytes(h, out, "null")
	case .False:         return put_bytes(h, out, "false")
	case .True:          return put_bytes(h, out, "true")
	case .String:        return write_text(h, out, text_of(v), opts.ascii)
	case .Bytes:         return write_bytes_base64(h, out, bytes_of(v))
	case .Number:
		if v.kind == .Overlay {
			if txt, ok := overlay_number_literal(v); ok && tape.is_json_number(txt) {
				return put_bytes(h, out, string(txt))
			}
		} else if v.kind == .Node {
			d := (^Doc_Block)(v.p)
			if d.doc.format == nil || .Binary not_in d.doc.format.caps || d.doc.nodes[v.n].spelling & tape.BINARY_NUM_TEXT != 0 {
				if b := node_bytes(v); tape.is_json_number(b) {
					return put_bytes(h, out, string(b))
				}
			}
		}
		return write_number(h, out, v, opts.double)
	}
	return .Ok
}

@(private, require_results)
write_number :: proc(h: ^Heap, out: ^[dynamic]u8, v: Value, double: proc(buf: []u8, f: f64) -> string) -> Status {
	x := number_of(h, v) or_return
	defer release(h, x)
	if x.kind != .Double {
		return write_integer(h, out, x)
	}
	buf: [40]u8
	if double != nil {
		return put_bytes(h, out, double(buf[:], x.f))
	}
	if math.is_nan(x.f) || math.is_inf(x.f) {
		return put_bytes(h, out, "null")
	}
	s, _ := spell.format_f64_layout(x.f, buf[:], {min_plain_point = -4, max_plain_point = 17, min_exp_digits = 1})
	return put_bytes(h, out, s)
}

// Writes raw bytes `data` as a quoted RFC 4648 standard base64 JSON string directly into `out`.
@(require_results)
write_bytes_base64 :: proc(h: ^Heap, out: ^[dynamic]u8, data: []u8) -> Status {
	enc_len, ok := spell.base64_room(len(data))
	if !ok || enc_len > max(int) - 2 {
		return fail_memory(h)
	}
	need := enc_len + 2
	ensure_room(h, out, need) or_return
	raw := (^runtime.Raw_Dynamic_Array)(out)
	dst := ([^]u8)(raw.data)[raw.len:]
	dst[0] = '"'
	_ = spell.base64_encode(dst[1:1 + enc_len], data)
	dst[1 + enc_len] = '"'
	raw.len += need
	return .Ok
}

@(private = "file")
V16 :: #simd[16]u8

// Lanes of `v` that are not plain: below 0x20, a quote, a backslash, 0x7F or above.
@(private = "file")
not_plain16 :: #force_inline proc "contextless" (v: V16) -> V16 {
	return simd.bit_or(
		kernel.control_or_high(v, true),
		simd.bit_or(simd.lanes_eq(v, V16('"')), simd.lanes_eq(v, V16('\\'))),
	)
}

// Index of the first byte at or after `from` that may need an escape, len(s) if none.
@(private)
plain_run_end :: #force_inline proc "contextless" (s: string, from: int) -> int #no_bounds_check {
	i := from
	p := raw_data(s)
	for ; i + 16 <= len(s); i += 16 {
		if kernel.any_lane16(not_plain16(kernel.load16(p[i:]))) {
			return plain_scalar(s, i)
		}
	}
	if n := len(s) - i; n > 0 {
		if len(s) >= 16 {
			if kernel.any_lane16(not_plain16(kernel.load16(p[len(s) - 16:]))) {
				return plain_scalar(s, i)
			}
			return len(s)
		}
		if v, live, ok := kernel.head16(p[i:], n); ok {
			if kernel.any_lane16(simd.bit_and(not_plain16(v), live)) {
				return plain_scalar(s, i)
			}
			return len(s)
		}
		return plain_scalar(s, i)
	}
	return len(s)
}

@(private = "file")
plain_scalar :: proc "contextless" (s: string, from: int) -> int #no_bounds_check {
	i := from
	for ; i < len(s); i += 1 {
		c := s[i]
		if c < 0x20 || c == '"' || c == '\\' || c >= 0x7F {
			break
		}
	}
	return i
}

@(require_results)
write_text :: proc(h: ^Heap, out: ^[dynamic]u8, s: string, ascii := false) -> Status {
	hex := spell.HEX_LOWER
	first := plain_run_end(s, 0)
	if first == len(s) {
		return write_plain_quoted(h, out, s)
	}
	put_byte(h, out, '"') or_return
	run := 0
	for i := first; i < len(s); {
		if i != first {
			i = plain_run_end(s, i)
			if i >= len(s) {
				break
			}
		}
		c := s[i]
		if c >= 0x80 {
			r, w := utf8.decode_rune_in_string(s[i:])
			ok := r != utf8.RUNE_ERROR || w != 1
			if !ok {
				_, w, _ = utf8_sequence(s, i)
			}
			if !ascii && ok {
				i += w
				continue
			}
			put_bytes(h, out, s[run:i]) or_return
			if ascii {
				write_unicode_escape(h, out, r) or_return
			} else {
				put_bytes(h, out, "\uFFFD") or_return
			}
			i += w
			run = i
			continue
		}
		put_bytes(h, out, s[run:i]) or_return
		switch c {
		case '"':  put_bytes(h, out, `\"`) or_return
		case '\\': put_bytes(h, out, `\\`) or_return
		case '\n': put_bytes(h, out, `\n`) or_return
		case '\t': put_bytes(h, out, `\t`) or_return
		case '\r': put_bytes(h, out, `\r`) or_return
		case '\b': put_bytes(h, out, `\b`) or_return
		case '\f': put_bytes(h, out, `\f`) or_return
		case:
			esc := [6]u8{'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]}
			put_bytes(h, out, string(esc[:])) or_return
		}
		i += 1
		run = i
	}
	put_bytes(h, out, s[run:]) or_return
	return put_byte(h, out, '"')
}

@(private = "file")
write_unicode_escape :: proc(h: ^Heap, out: ^[dynamic]u8, r: rune) -> Status {
	hex := spell.HEX_LOWER
	x := u32(r)
	units := [2]u32{x, 0} if x < 0x10000 else {0xD800 + (x - 0x10000) >> 10, 0xDC00 + (x - 0x10000) & 0x3FF}
	n := 1 if x < 0x10000 else 2
	buf: [12]u8
	for u, i in units[:n] {
		o := i * 6
		buf[o], buf[o+1], buf[o+2], buf[o+3], buf[o+4], buf[o+5] = '\\', 'u', hex[u >> 12 & 15], hex[u >> 8 & 15], hex[u >> 4 & 15], hex[u & 15]
	}
	return put_bytes(h, out, string(buf[:n * 6]))
}
