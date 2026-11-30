package query

import "base:intrinsics"
import "base:runtime"
import "core:encoding/base64"
import "core:math"
import "core:simd"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Values written as JSON text, with no recursion over their depth.

Json_Options :: struct {
	indent:    int,
	tab:       bool,
	sort_keys: bool,
	ascii:     bool,
	double:    proc(buf: []u8, f: f64) -> string,
	too_deep:  string,
}

@(private)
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
	pretty := opts.indent != 0 || opts.tab
	stack := make([dynamic]Write_Frame, 0, 8, h.allocator)
	defer {
		for &f in stack {
			drop_write_frame(h, &f)
		}
		delete(stack)
	}
	open_write(h, out, &stack, retain(v), opts) or_return
	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		k, x: Value
		more: bool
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
		} else {
			k, x, more = cursor_next(h, &f.c) or_return
		}
		object := type_of(f.v) == .Object
		if !more {
			if !f.first && pretty {
				write_newline(h, out, opts, len(stack) - 1) or_return
			}
			put_byte(h, out, '}' if object else ']') or_return
			drop_write_frame(h, f)
			pop(&stack)
			continue
		}
		s := put_byte(h, out, ',') if !f.first else .Ok
		f.first = false
		if s == .Ok && pretty { s = write_newline(h, out, opts, len(stack)) }
		if s == .Ok && object { s = write_text(h, out, text_of(k), opts.ascii) }
		release(h, k)
		if object {
			if s == .Ok { s = put_byte(h, out, ':') }
			if s == .Ok && (opts.indent > 0 || opts.tab) { s = put_byte(h, out, ' ') }
		}
		if s != .Ok {
			release(h, x)
			return s
		}
		if t := type_of(x); t == .Array || t == .Object {
			if len(stack) > depth_limit(h) {
				release(h, x)
				if opts.too_deep == "" {
					return fail(h, .Depth, .To_Text)
				}
				put_bytes(h, out, opts.too_deep) or_return
				continue
			}
			open_write(h, out, &stack, x, opts) or_return
			continue
		}
		s = write_scalar(h, out, x, opts)
		release(h, x)
		s or_return
	}
	return .Ok
}

@(private)
put_byte :: #force_inline proc(h: ^Heap, out: ^[dynamic]u8, c: u8) -> Status {
	_, err := append(out, c)
	return .Ok if err == nil else fail_memory(h)
}

@(private)
put_bytes :: #force_inline proc(h: ^Heap, out: ^[dynamic]u8, s: string) -> Status {
	if cap(out) - len(out) < len(s) {
		if reserve(out, len(out) + len(s)) != nil {
			return fail_memory(h)
		}
	}
	raw := (^runtime.Raw_Dynamic_Array)(out)
	intrinsics.mem_copy_non_overlapping(&([^]u8)(raw.data)[raw.len], raw_data(s), len(s))
	raw.len += len(s)
	return .Ok
}

@(private)
drop_write_frame :: proc(h: ^Heap, f: ^Write_Frame) {
	cursor_close(&f.c)
	drop_values(h, &f.keys)
	release(h, f.v)
	f^ = {}
}

@(private)
open_write :: proc(h: ^Heap, out: ^[dynamic]u8, stack: ^[dynamic]Write_Frame, v: Value, opts: Json_Options) -> Status {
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
	} else {
		c, s := cursor_open(h, v)
		if s != .Ok {
			release(h, v)
			return s
		}
		f.c = c
	}
	if _, err := append(stack, f); err != nil {
		drop_write_frame(h, &f)
		return fail_memory(h)
	}
	return .Ok
}

@(private)
write_newline :: #force_no_inline proc(h: ^Heap, out: ^[dynamic]u8, opts: Json_Options, depth: int) -> Status {
	put_byte(h, out, '\n') or_return
	ch: u8 = '\t' if opts.tab else ' '
	count := depth if opts.tab else depth * opts.indent
	for _ in 0 ..< count {
		put_byte(h, out, ch) or_return
	}
	return .Ok
}

@(private, require_results)
write_scalar :: proc(h: ^Heap, out: ^[dynamic]u8, v: Value, opts: Json_Options = {}) -> Status {
	#partial switch type_of(v) {
	case .Absent, .Null: return put_bytes(h, out, "null")
	case .False:         return put_bytes(h, out, "false")
	case .True:          return put_bytes(h, out, "true")
	case .String:        return write_text(h, out, text_of(v), opts.ascii)
	case .Bytes:         return write_bytes_base64(h, out, bytes_of(v))
	case .Number:
		if v.kind == .Overlay {
			if txt, ok := overlay_number_literal(v); ok && json_number_text(txt) {
				return put_bytes(h, out, string(txt))
			}
		} else if v.kind == .Node {
			d := (^Doc_Block)(v.p)
			if d.doc.format == nil || .Binary not_in d.doc.format.caps {
				if b := node_bytes(v); json_number_text(b) {
					return put_bytes(h, out, string(b))
				}
			}
		}
		return write_number(h, out, v, opts.double)
	}
	return .Ok
}

@(require_results)
write_number :: proc(h: ^Heap, out: ^[dynamic]u8, v: Value, double: proc(buf: []u8, f: f64) -> string = nil) -> Status {
	x := number_of(h, v) or_return
	defer release(h, x)
	if x.kind != .Double {
		return write_integer(h, out, x)
	}
	buf: [32]u8
	if double != nil {
		return put_bytes(h, out, double(buf[:], x.f))
	}
	if math.is_nan(x.f) || math.is_inf(x.f) {
		return put_bytes(h, out, "null")
	}
	return put_bytes(h, out, shortest_double(buf[:], x.f))
}

@(private)
shortest_double :: proc(buf: []u8, f: f64) -> string {
	n := 0
	if math.sign_bit(f) && f != 0 {
		buf[0] = '-'
		n = 1
	}
	if f == 0 {
		buf[n] = '0'
		return string(buf[:n + 1])
	}
	digits: [17]u8
	count, point := double_digits(abs(f), &digits)
	if point > -5 && point <= 17 {
		if point <= 0 {
			buf[n], buf[n + 1] = '0', '.'
			n += 2
			for _ in 0 ..< -point {
				buf[n] = '0'
				n += 1
			}
			copy(buf[n:], digits[:count])
			return string(buf[:n + count])
		}
		for i in 0 ..< max(count, point) {
			if i == point {
				buf[n] = '.'
				n += 1
			}
			buf[n] = digits[i] if i < count else '0'
			n += 1
		}
		return string(buf[:n])
	}
	buf[n] = digits[0]
	n += 1
	if count > 1 {
		buf[n] = '.'
		n += 1
		copy(buf[n:], digits[1:count])
		n += count - 1
	}
	e := point - 1
	buf[n], buf[n + 1] = 'e', '-' if e < 0 else '+'
	n += 2
	e = abs(e)
	tmp: [4]u8
	k := 0
	for {
		tmp[k], k, e = u8('0' + e % 10), k + 1, e / 10
		if e == 0 {
			break
		}
	}
	for k > 0 {
		k -= 1
		buf[n] = tmp[k]
		n += 1
	}
	return string(buf[:n])
}

@(private)
json_number_text :: #force_inline proc "contextless" (b: []u8) -> bool #no_bounds_check {
	if len(b) == 0 || (b[0] != '-' && b[0] - '0' >= 10) {
		return false
	}
	p := raw_data(b)
	end := intrinsics.ptr_offset(p, len(b))
	q, _, kind := tape.number_scan(p, end, false, false)
	return kind == .None && q == end
}

// Writes raw bytes `data` as a quoted RFC 4648 standard base64 JSON string directly into `out`.
@(require_results)
write_bytes_base64 :: proc(h: ^Heap, out: ^[dynamic]u8, data: []u8) -> Status {
	enc_len := base64.encoded_len(data, base64.Encode_Options{})
	old_len := len(out)
	if aerr := resize(out, old_len + enc_len + 2); aerr != nil {
		return fail_memory(h)
	}
	out[old_len] = '"'
	if enc_len > 0 {
		if _, err := base64.encode_into_buf(out[old_len + 1 : old_len + 1 + enc_len], data, options = base64.Encode_Options{}); err != nil {
			resize(out, old_len)
			return fail_memory(h)
		}
	}
	out[old_len + 1 + enc_len] = '"'
	return .Ok
}

@(private)
V16 :: #simd[16]u8

// Lanes of `v` that are not plain: below 0x20, a quote, a backslash, 0x7F or above.
@(private)
not_plain16 :: #force_inline proc "contextless" (v: V16) -> V16 {
	return simd.bit_or(
		kernel.control_or_high16(v, true),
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

@(private)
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
	HEX := "0123456789abcdef"
	if plain_run_end(s, 0) == len(s) {
		need := len(s) + 2
		if cap(out) - len(out) < need {
			if reserve(out, len(out) + need) != nil {
				return fail_memory(h)
			}
		}
		raw := (^runtime.Raw_Dynamic_Array)(out)
		dst := ([^]u8)(raw.data)[raw.len:]
		dst[0] = '"'
		intrinsics.mem_copy_non_overlapping(&dst[1], raw_data(s), len(s))
		dst[need - 1] = '"'
		raw.len += need
		return .Ok
	}
	put_byte(h, out, '"') or_return
	run := 0
	for i := 0; i < len(s); {
		i = plain_run_end(s, i)
		if i >= len(s) {
			break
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
			esc := [6]u8{'\\', 'u', '0', '0', HEX[c >> 4], HEX[c & 15]}
			put_bytes(h, out, string(esc[:])) or_return
		}
		i += 1
		run = i
	}
	put_bytes(h, out, s[run:]) or_return
	return put_byte(h, out, '"')
}

@(private)
write_unicode_escape :: proc(h: ^Heap, out: ^[dynamic]u8, r: rune) -> Status {
	unit :: proc(h: ^Heap, out: ^[dynamic]u8, u: u32) -> Status {
		HEX := "0123456789abcdef"
		esc := [6]u8{'\\', 'u', HEX[u >> 12 & 15], HEX[u >> 8 & 15], HEX[u >> 4 & 15], HEX[u & 15]}
		return put_bytes(h, out, string(esc[:]))
	}
	if r < 0x10000 {
		return unit(h, out, u32(r))
	}
	x := u32(r) - 0x10000
	unit(h, out, 0xD800 + (x >> 10)) or_return
	return unit(h, out, 0xDC00 + (x & 0x3FF))
}
