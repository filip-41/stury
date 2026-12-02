package query

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:simd"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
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
	if v.kind == .Node {
		d := (^Doc_Block)(v.p)
		if can_write_node_direct(d, opts) {
			return write_node_json(h, out, d, tape.Node_Index(v.n), opts, 0)
		}
	}
	pretty := opts.indent != 0 || opts.tab
	compact_utf8 := !pretty && !opts.ascii
	st: Small_Stack(Write_Frame, 8)
	defer {
		for k in 0 ..< st.sp {
			drop_write_frame(h, &st.buf[k])
		}
		for &f in st.dyn {
			drop_write_frame(h, &f)
		}
		delete(st.dyn)
	}
	open_write(h, out, &st, retain(v), opts) or_return
	for small_stack_len(&st) > 0 {
		f := small_stack_top(&st)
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
				write_newline(h, out, opts, small_stack_len(&st) - 1) or_return
			}
			put_byte(h, out, '}' if object else ']') or_return
			drop_write_frame(h, f)
			small_stack_pop(&st)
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
			if s == .Ok && pretty { s = write_newline(h, out, opts, small_stack_len(&st)) }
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
			if small_stack_len(&st) > depth_limit(h) {
				if !borrowed {
					release(h, x)
				}
				if opts.too_deep == "" {
					return fail(h, .Depth, .To_Text)
				}
				put_bytes(h, out, opts.too_deep) or_return
				continue
			}
			if x.kind == .Node {
				d := (^Doc_Block)(x.p)
				if can_write_node_direct(d, opts) {
					ns := write_node_json(h, out, d, tape.Node_Index(x.n), opts, small_stack_len(&st))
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
	want := max(len(out) + need, max(2 * cap(out), 64))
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

@(private = "file")
write_plain_quoted :: #force_inline proc(h: ^Heap, out: ^[dynamic]u8, s: string) -> Status #no_bounds_check {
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

@(private = "file")
write_compact_key :: #force_inline proc(h: ^Heap, out: ^[dynamic]u8, s: string, comma: bool) -> Status #no_bounds_check {
	if intrinsics.expect(plain_run_end(s, 0) == len(s), true) {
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
can_write_node_direct :: #force_inline proc "contextless" (d: ^Doc_Block, opts: Json_Options) -> bool {
	return !opts.sort_keys && d.doc.partial == nil && d.doc.ext == nil &&
		.Held not_in d.doc.flags && d.flags & BLOCK_GROUPS_NAMES == 0 &&
		(d.doc.format == nil || .Binary not_in d.doc.format.caps)
}

@(private = "file")
Node_Frame :: struct {
	c:            tape.Children,
	next, end:    tape.Node_Index,
	is_obj:       bool,
	first:        bool,
	use_children: bool,
}

@(private = "file")
write_node_json :: proc(h: ^Heap, out: ^[dynamic]u8, d: ^Doc_Block, root: tape.Node_Index, opts: Json_Options, base_depth: int) -> Status #no_bounds_check {
	nodes := raw_data(d.doc.nodes)
	src := d.doc.src
	pretty := opts.indent != 0 || opts.tab
	compact_utf8 := !pretty && !opts.ascii
	json_nums := d.doc.format != nil && .Json_Numbers in d.doc.format.caps
	max_depth := depth_limit(h)

	st: Small_Stack(Node_Frame, 8)
	defer {
		for k in 0 ..< st.sp {
			if st.buf[k].use_children {
				tape.destroy_children(&st.buf[k].c)
			}
		}
		for &f in st.dyn {
			if f.use_children {
				tape.destroy_children(&f.c)
			}
		}
		delete(st.dyn)
	}

	open_node :: #force_inline proc(
		h: ^Heap, out: ^[dynamic]u8, d: ^Doc_Block, nodes: [^]tape.Node, src: []u8,
		st: ^Small_Stack(Node_Frame, 8), at: tape.Node_Index,
		compact_utf8, json_nums: bool, opts: Json_Options, depth, max_depth: int,
	) -> Status #no_bounds_check {
		t := nodes[at]
		is_obj := t.kind == .Object
		if t.n <= 1 {
			return put_bytes(h, out, "{}" if is_obj else "[]")
		}
		if !is_obj {
			put_byte(h, out, '[') or_return
			return small_stack_push(h, st, Node_Frame{next = at + 1, end = at + tape.Node_Index(t.n), first = true})
		}
		c, p, cerr := tape.children(reader(d), at, h.allocator)
		if cerr != nil {
			return fail_memory(h)
		}
		note_presence(h, p)
		if p != .Found {
			tape.destroy_children(&c)
			return put_bytes(h, out, "{}")
		}
		if c.once && c.keys_n == 0 {
			if compact_utf8 && t.n == 1 + 2 * u32(t.spelling & tape.MAX_CHILDREN) {
				return write_flat_node_object(h, out, d, nodes, src, at, t, json_nums, opts, depth, max_depth)
			}
			put_byte(h, out, '{') or_return
			return small_stack_push(h, st, Node_Frame{next = at + 1, end = at + tape.Node_Index(t.n), is_obj = true, first = true})
		}
		if ps := put_byte(h, out, '{'); ps != .Ok {
			tape.destroy_children(&c)
			return ps
		}
		if ps := small_stack_push(h, st, Node_Frame{c = c, is_obj = true, first = true, use_children = true}); ps != .Ok {
			tape.destroy_children(&c)
			return ps
		}
		return .Ok
	}

	open_node(h, out, d, nodes, src, &st, root, compact_utf8, json_nums, opts, base_depth + 1, max_depth) or_return
	for small_stack_len(&st) > 0 {
		f := small_stack_top(&st)
		key_at, val_at: tape.Node_Index
		more: bool
		if !f.use_children {
			if more = f.next < f.end; more {
				if f.is_obj {
					key_at = f.next
					val_at = f.next + 1
				} else {
					val_at = f.next
				}
				vt := nodes[val_at]
				f.next = val_at + (tape.Node_Index(vt.n) if vt.kind > .Plain else 1)
			}
		} else {
			p: tape.Presence
			key_at, val_at, p = tape.next_child(reader(d), &f.c)
			if p == .Found {
				more = true
			} else {
				note_presence(h, p)
			}
		}
		if !more {
			if !f.first && pretty {
				write_newline(h, out, opts, base_depth + small_stack_len(&st) - 1) or_return
			}
			put_byte(h, out, '}' if f.is_obj else ']') or_return
			if f.use_children {
				tape.destroy_children(&f.c)
			}
			small_stack_pop(&st)
			continue
		}
		if compact_utf8 && f.is_obj {
			kt := nodes[key_at]
			if intrinsics.expect(kt.role == .Key && u8(kt.kind) - u8(tape.Kind.String) <= 1 && kt.spelling & tape.SPELLING_DECODE == 0, true) {
				write_compact_key(h, out, string(src[kt.lo:][:kt.n]), !f.first) or_return
			} else {
				if !f.first {
					put_byte(h, out, ',') or_return
				}
				write_node_decoded_string(h, out, d, kt, false) or_return
				put_byte(h, out, ':') or_return
			}
			f.first = false
		} else {
			if !f.first {
				put_byte(h, out, ',') or_return
			}
			f.first = false
			if pretty {
				write_newline(h, out, opts, base_depth + small_stack_len(&st)) or_return
			}
			if f.is_obj {
				kt := nodes[key_at]
				if intrinsics.expect(kt.role == .Key && u8(kt.kind) - u8(tape.Kind.String) <= 1 && kt.spelling & tape.SPELLING_DECODE == 0, true) {
					write_text(h, out, string(src[kt.lo:][:kt.n]), opts.ascii) or_return
				} else {
					write_node_decoded_string(h, out, d, kt, opts.ascii) or_return
				}
				put_byte(h, out, ':') or_return
				if opts.indent > 0 || opts.tab {
					put_byte(h, out, ' ') or_return
				}
			}
		}
		vt := nodes[val_at]
		if vt.kind >= .Array {
			cur_depth := base_depth + small_stack_len(&st)
			if cur_depth > max_depth {
				if opts.too_deep == "" {
					return fail(h, .Depth, .To_Text)
				}
				put_bytes(h, out, opts.too_deep) or_return
				continue
			}
			open_node(h, out, d, nodes, src, &st, val_at, compact_utf8, json_nums, opts, cur_depth + 1, max_depth) or_return
			continue
		}
		write_node_scalar(h, out, d, val_at, vt, json_nums, opts) or_return
	}
	return .Ok
}

// Writes a compact, non-ASCII-escaped, unique-key flat document object without pushing a frame.
@(private = "file")
write_flat_node_object :: proc(
	h: ^Heap, out: ^[dynamic]u8, d: ^Doc_Block, nodes: [^]tape.Node, src: []u8,
	at: tape.Node_Index, t: tape.Node, json_nums: bool, opts: Json_Options, depth, max_depth: int,
) -> Status #no_bounds_check {
	put_byte(h, out, '{') or_return
	end := at + tape.Node_Index(t.n)
	first := true
	for p := at + 1; p < end; p += 2 {
		kt, vt := nodes[p], nodes[p + 1]
		if intrinsics.expect(kt.role == .Key && u8(kt.kind) - u8(tape.Kind.String) <= 1 && kt.spelling & tape.SPELLING_DECODE == 0, true) {
			write_compact_key(h, out, string(src[kt.lo:][:kt.n]), !first) or_return
		} else {
			if !first {
				put_byte(h, out, ',') or_return
			}
			write_node_decoded_string(h, out, d, kt, false) or_return
			put_byte(h, out, ':') or_return
		}
		first = false
		if intrinsics.expect(vt.kind < .Array, true) {
			write_node_scalar(h, out, d, p + 1, vt, json_nums, opts) or_return
		} else if depth > max_depth {
			if opts.too_deep == "" {
				return fail(h, .Depth, .To_Text)
			}
			put_bytes(h, out, opts.too_deep) or_return
		} else {
			put_bytes(h, out, "{}" if vt.kind == .Object else "[]") or_return
		}
	}
	return put_byte(h, out, '}')
}

@(private = "file")
write_node_scalar :: #force_inline proc(h: ^Heap, out: ^[dynamic]u8, d: ^Doc_Block, at: tape.Node_Index, t: tape.Node, json_nums: bool, opts: Json_Options) -> Status #no_bounds_check {
	#partial switch t.kind {
	case .String, .Plain:
		if intrinsics.expect(t.spelling & tape.SPELLING_DECODE == 0, true) {
			s := string(d.doc.src[t.lo:][:t.n])
			if intrinsics.expect(!opts.ascii && plain_run_end(s, 0) == len(s), true) {
				return write_plain_quoted(h, out, s)
			}
			return write_text(h, out, s, opts.ascii)
		}
		return write_node_decoded_string(h, out, d, t, opts.ascii)
	case .Number:
		if intrinsics.expect(json_nums && t.spelling & tape.NUMBER_KIND == 0, true) {
			return put_bytes(h, out, string(d.doc.src[t.lo:][:t.n]))
		}
		return write_node_number_slow(h, out, d, at, t, opts.double)
	case .Null:
		return put_bytes(h, out, "null")
	case .False:
		return put_bytes(h, out, "false")
	case .True:
		return put_bytes(h, out, "true")
	case .Bytes:
		return write_node_bytes_slow(h, out, d, t)
	}
	return .Ok
}

@(private = "file", cold)
decode_node_text :: #force_no_inline proc(h: ^Heap, d: ^Doc_Block, t: tape.Node, buf: []u8) -> (s: string, owned: []u8, status: Status) {
	room := tape.text_room(&d.doc, t)
	if room == 0 {
		return string(tape.span_bytes(&d.doc, t.lo, t.n)), nil, .Ok
	}
	dst: []u8
	if room <= len(buf) {
		dst = buf[:room]
	} else {
		owned = make([]u8, room, heap_allocator(h))
		if owned == nil {
			return "", nil, fail_memory(h)
		}
		dst = owned
	}
	ok: bool
	s, ok = tape.node_text(&d.doc, t, dst)
	if !ok {
		delete(owned, heap_allocator(h))
		return "", nil, fail(h, .Parse, .To_Text)
	}
	return s, owned, .Ok
}

@(private = "file", cold)
write_node_decoded_string :: #force_no_inline proc(h: ^Heap, out: ^[dynamic]u8, d: ^Doc_Block, t: tape.Node, ascii: bool) -> Status {
	buf: [512]u8
	s, owned := decode_node_text(h, d, t, buf[:]) or_return
	defer delete(owned, heap_allocator(h))
	return write_text(h, out, s, ascii)
}

@(private = "file", cold)
write_node_number_slow :: #force_no_inline proc(h: ^Heap, out: ^[dynamic]u8, d: ^Doc_Block, at: tape.Node_Index, t: tape.Node, double: proc(buf: []u8, f: f64) -> string) -> Status {
	if b := d.doc.src[t.lo:][:t.n]; tape.is_json_number(b) {
		return put_bytes(h, out, string(b))
	}
	return write_number(h, out, Value{p = d, n = u32(at), kind = .Node}, double)
}

@(private = "file", cold)
write_node_bytes_slow :: #force_no_inline proc(h: ^Heap, out: ^[dynamic]u8, d: ^Doc_Block, t: tape.Node) -> Status {
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return write_bytes_base64(h, out, d.doc.src[t.lo:][:t.n])
	}
	buf: [512]u8
	s, owned := decode_node_text(h, d, t, buf[:]) or_return
	defer delete(owned, heap_allocator(h))
	return write_bytes_base64(h, out, transmute([]u8)s)
}

@(private)
drop_write_frame :: proc(h: ^Heap, f: ^Write_Frame) {
	cursor_close(&f.c)
	drop_values(h, &f.keys)
	release(h, f.v)
	f^ = {}
}

@(private)
open_write :: proc(h: ^Heap, out: ^[dynamic]u8, st: ^Small_Stack(Write_Frame, 8), v: Value, opts: Json_Options) -> Status {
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
			if txt, ok := overlay_number_literal(v); ok && tape.is_json_number(txt) {
				return put_bytes(h, out, string(txt))
			}
		} else if v.kind == .Node {
			d := (^Doc_Block)(v.p)
			if d.doc.format == nil || .Binary not_in d.doc.format.caps {
				if b := node_bytes(v); tape.is_json_number(b) {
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
	count, point := spell.shortest_digits(f, &digits)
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

// Writes raw bytes `data` as a quoted RFC 4648 standard base64 JSON string directly into `out`.
@(require_results)
write_bytes_base64 :: proc(h: ^Heap, out: ^[dynamic]u8, data: []u8) -> Status {
	enc_len := (len(data) + 2) / 3 * 4
	old_len := len(out)
	if aerr := resize(out, old_len + enc_len + 2); aerr != nil {
		return fail_memory(h)
	}
	out[old_len] = '"'
	_ = spell.base64_encode(out[old_len + 1 : old_len + 1 + enc_len], data)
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
		return write_plain_quoted(h, out, s)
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
