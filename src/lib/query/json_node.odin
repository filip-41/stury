package query

import "base:intrinsics"
import "stury:lib/core/tape"

// Direct JSON text writer over immutable `tape.Document` subtrees (`write_node_json`), bypassing `Value` materialization.

@(private)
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

@(private)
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
		c, p, cerr := tape.children(reader(d), at, heap_allocator(h))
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
	st: tape.Text_Decode_Status
	s, owned, st = tape.decode_text(&d.doc, t, buf, heap_allocator(h))
	switch st {
	case .Ok:            return s, owned, .Ok
	case .Out_Of_Memory: return "", nil, fail_memory(h)
	case .Undecodable:   return "", nil, fail(h, .Parse, .To_Text)
	}
	return "", nil, .Ok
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
	if d.doc.format == nil || .Binary not_in d.doc.format.caps || t.spelling & tape.BINARY_NUM_TEXT != 0 {
		if b := d.doc.src[t.lo:][:t.n]; tape.is_json_number(b) {
			return put_bytes(h, out, string(b))
		}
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
