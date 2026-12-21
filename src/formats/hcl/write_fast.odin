package hcl

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Register-hoisted `(buf, p, limit)` emitter for native un-tolerated, comment-free HCL2 documents without
// `sort_keys` or `ascii`. Walks `doc.nodes` directly with stack frames (zero intermediate member/dup allocations)
// and emits idiomatic `STYLE_BLOCK` / `STYLE_IMPLICIT` blocks, literal objects/tuples, and clean scalars via bulk copies.

@(private = "file")
FAST_INLINE_FRAMES :: 64
@(private = "file")
FAST_INLINE_LABELS :: 16

@(private = "file")
Fast_Frame :: struct {
	cur:      tape.Node_Index,
	end:      tape.Node_Index,
	depth:    int,
	label_lo: int,
	kind:     Frame_Kind,
}

@(private = "file")
fast_put_indent :: #force_inline proc(out: ^write.Out, oom, buf0, p0, limit0: [^]u8, depth: int, tab: bool, unit: int) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	if depth <= 0 {
		return buf, p, limit, true
	}
	total := depth if tab else depth * unit
	if intrinsics.expect(total <= 64, true) {
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = write.fast_buf_grow(out, oom, buf, p, write.FAST_WRITE_SLOP)
			if out.err != nil {
				return buf, p, limit, false
			}
		}
		src_p := raw_data(INDENT_TABS) if tab else raw_data(INDENT_SPACES)
		intrinsics.mem_copy_non_overlapping(p, src_p, total)
		return buf, p[total:], limit, true
	}
	return fast_put_indent_wide(out, oom, buf, p, limit, total, tab)
}

@(private = "file", cold)
fast_put_indent_wide :: #force_no_inline proc(out: ^write.Out, oom, buf0, p0, limit0: [^]u8, total_in: int, tab: bool) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	src_p := raw_data(INDENT_TABS) if tab else raw_data(INDENT_SPACES)
	rem := total_in
	for rem > 0 {
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = write.fast_buf_grow(out, oom, buf, p, write.FAST_WRITE_SLOP)
			if out.err != nil {
				return buf, p, limit, false
			}
		}
		take := min(rem, 64)
		intrinsics.mem_copy_non_overlapping(p, src_p, take)
		p = p[take:]
		rem -= take
	}
	return buf, p, limit, true
}

@(private = "file")
fast_put_quoted_key :: #force_inline proc(
	doc: ^tape.Document,
	out: ^write.Out,
	oom: [^]u8,
	nodes: [^]tape.Node,
	src: [^]u8,
	key: tape.Node_Index,
	buf0, p0, limit0: [^]u8,
	allocator: runtime.Allocator,
) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	kn := &nodes[key]
	if intrinsics.expect((kn.spelling & SPELLING_CLEAN_QUOTED) != 0 && kn.n <= 200, true) {
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = write.fast_buf_grow(out, oom, buf, p, write.FAST_WRITE_SLOP)
			if out.err != nil {
				return buf, p, limit, false
			}
		}
		slen := int(kn.n) + 2
		intrinsics.mem_copy_non_overlapping(p, src[kn.lo - 1:], slen)
		return buf, p[slen:], limit, true
	}
	if intrinsics.expect((kn.spelling & (tape.SPELLING_DECODE | tape.SPELLING_QUOTED)) == 0 && (kn.spelling & tape.SPELLING_ASCII) != 0 && kn.n <= 200, true) {
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = write.fast_buf_grow(out, oom, buf, p, write.FAST_WRITE_SLOP)
			if out.err != nil {
				return buf, p, limit, false
			}
		}
		klen := int(kn.n)
		p[0] = '"'
		intrinsics.mem_copy_non_overlapping(p[1:], src[kn.lo:], klen)
		p[1 + klen] = '"'
		return buf, p[klen + 2:], limit, true
	}
	buf, p, limit, _, ok = fast_put_string_slow(doc, out, oom, key, false, 0, {}, buf, p, allocator)
	return buf, p, limit, ok
}

@(private = "file", cold)
fast_decode_node_text :: #force_no_inline proc(
	doc: ^tape.Document,
	out: ^write.Out,
	node: tape.Node_Index,
	stack_buf: []u8,
	allocator: runtime.Allocator,
) -> (s: string, heap_buf: []u8, ok: bool) #no_bounds_check {
	room := tape.text_room(doc, node)
	if room <= 0 {
		s, ok = tape.node_text(doc, node, nil)
	} else if room <= len(stack_buf) {
		s, ok = tape.node_text(doc, node, stack_buf[:room])
	} else {
		err: runtime.Allocator_Error
		heap_buf, err = make([]u8, room, allocator)
		if err != nil {
			out.err = err
			return "", nil, false
		}
		s, ok = tape.node_text(doc, node, heap_buf)
	}
	if !ok {
		if len(heap_buf) > 0 {
			delete(heap_buf, allocator)
			heap_buf = nil
		}
		out.err = write.Refused{node, .No_Spelling}
		return "", nil, false
	}
	return s, heap_buf, true
}

@(private = "file", cold)
fast_put_string_slow :: #force_no_inline proc(
	doc: ^tape.Document,
	out: ^write.Out,
	oom: [^]u8,
	node: tape.Node_Index,
	allow_heredoc: bool,
	depth: int,
	opts: Write_Options,
	buf0, p0: [^]u8,
	allocator: runtime.Allocator,
) -> (buf, p, limit: [^]u8, ends_hd: bool, ok: bool) #no_bounds_check {
	write.fast_buf_sync(out, buf0, p0)
	stack_buf: [512]u8 = ---
	s, heap_buf, tok_ok := fast_decode_node_text(doc, out, node, stack_buf[:], allocator)
	if !tok_ok {
		return oom, oom, oom, false, false
	}
	defer if len(heap_buf) > 0 {
		delete(heap_buf, allocator)
	}
	if allow_heredoc && (doc.nodes[node].spelling & SPELLING_HEREDOC_MASK) != 0 {
		if write_heredoc(out, doc, opts, node, s, depth, .Literal, true) {
			buf, p, limit = write.fast_buf_reload(out, oom)
			return buf, p, limit, true, out.err == nil
		}
		if out.err != nil {
			return oom, oom, oom, false, false
		}
	}
	config.write_double_quoted(out, s, false, escape_hcl_templates = true)
	buf, p, limit = write.fast_buf_reload(out, oom)
	return buf, p, limit, false, out.err == nil
}

@(private = "file", cold)
fast_put_obj_key_slow :: #force_no_inline proc(
	doc: ^tape.Document,
	out: ^write.Out,
	oom: [^]u8,
	key: tape.Node_Index,
	buf0, p0: [^]u8,
	allocator: runtime.Allocator,
) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
	write.fast_buf_sync(out, buf0, p0)
	stack_buf: [512]u8 = ---
	s, heap_buf, tok_ok := fast_decode_node_text(doc, out, key, stack_buf[:], allocator)
	if !tok_ok {
		return oom, oom, oom, false
	}
	defer if len(heap_buf) > 0 {
		delete(heap_buf, allocator)
	}
	if is_hcl_ident(s) {
		write.put(out, transmute([]u8)s)
	} else {
		config.write_double_quoted(out, s, false, escape_hcl_templates = true)
	}
	buf, p, limit = write.fast_buf_reload(out, oom)
	return buf, p, limit, out.err == nil
}

@(private = "file")
fast_put_obj_key :: #force_inline proc(
	doc: ^tape.Document,
	out: ^write.Out,
	oom: [^]u8,
	nodes: [^]tape.Node,
	src: [^]u8,
	key: tape.Node_Index,
	in_body: bool,
	buf0, p0, limit0: [^]u8,
	allocator: runtime.Allocator,
) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	kn := &nodes[key]
	if in_body || (kn.spelling & tape.SPELLING_DECODE) == 0 {
		raw := string(doc.src[kn.lo:][:kn.n])
		if in_body || is_hcl_ident(raw) || (kn.spelling & SPELLING_EXPR_KEY) != 0 {
			if intrinsics.expect(kn.n <= 200, true) {
				if uintptr(p) > uintptr(limit) {
					buf, p, limit = write.fast_buf_grow(out, oom, buf, p, write.FAST_WRITE_SLOP)
					if out.err != nil {
						return buf, p, limit, false
					}
				}
				klen := int(kn.n)
				intrinsics.mem_copy_non_overlapping(p, src[kn.lo:], klen)
				p = p[klen:]
			} else {
				write.fast_buf_sync(out, buf, p)
				write.put(out, doc.src[kn.lo:][:kn.n])
				buf, p, limit = write.fast_buf_reload(out, oom)
				if out.err != nil {
					return buf, p, limit, false
				}
			}
		} else {
			buf, p, limit, ok = fast_put_quoted_key(doc, out, oom, nodes, src, key, buf, p, limit, allocator)
			if !ok {
				return buf, p, limit, false
			}
		}
	} else {
		buf, p, limit, ok = fast_put_obj_key_slow(doc, out, oom, key, buf, p, allocator)
		if !ok {
			return buf, p, limit, false
		}
	}
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = write.fast_buf_grow(out, oom, buf, p, write.FAST_WRITE_SLOP)
		if out.err != nil {
			return buf, p, limit, false
		}
	}
	p[0], p[1], p[2] = ' ', '=', ' '
	return buf, p[3:], limit, true
}

@(private = "file")
fast_put_scalar :: #force_inline proc(
	doc: ^tape.Document,
	out: ^write.Out,
	oom: [^]u8,
	nodes: [^]tape.Node,
	src: [^]u8,
	val: tape.Node_Index,
	depth: int,
	opts: Write_Options,
	buf0, p0, limit0: [^]u8,
	allocator: runtime.Allocator,
) -> (buf, p, limit: [^]u8, ends_hd: bool, ok: bool) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = write.fast_buf_grow(out, oom, buf, p, write.FAST_WRITE_SLOP)
		if out.err != nil {
			return buf, p, limit, false, false
		}
	}
	vn := &nodes[val]
	switch vn.kind {
	case .String:
		if intrinsics.expect((vn.spelling & SPELLING_CLEAN_QUOTED) != 0 && vn.n <= 240, true) {
			slen := int(vn.n) + 2
			intrinsics.mem_copy_non_overlapping(p, src[vn.lo - 1:], slen)
			return buf, p[slen:], limit, false, true
		}
		return fast_put_string_slow(doc, out, oom, val, true, depth, opts, buf, p, allocator)
	case .Number:
		if intrinsics.expect(vn.n <= 64, true) {
			nlen := int(vn.n)
			intrinsics.mem_copy_non_overlapping(p, src[vn.lo:], nlen)
			return buf, p[nlen:], limit, false, true
		}
		write.fast_buf_sync(out, buf, p)
		write.put(out, doc.src[vn.lo:][:vn.n])
		buf, p, limit = write.fast_buf_reload(out, oom)
		return buf, p, limit, false, out.err == nil
	case .True:
		p[0], p[1], p[2], p[3] = 't', 'r', 'u', 'e'
		return buf, p[4:], limit, false, true
	case .False:
		p[0], p[1], p[2], p[3], p[4] = 'f', 'a', 'l', 's', 'e'
		return buf, p[5:], limit, false, true
	case .Null:
		p[0], p[1], p[2], p[3] = 'n', 'u', 'l', 'l'
		return buf, p[4:], limit, false, true
	case .Plain:
		raw := string(doc.src[vn.lo:][:vn.n])
		ends_hd = plain_ends_with_heredoc(raw)
		if vn.n <= 240 {
			plen := int(vn.n)
			intrinsics.mem_copy_non_overlapping(p, src[vn.lo:], plen)
			return buf, p[plen:], limit, ends_hd, true
		}
		write.fast_buf_sync(out, buf, p)
		write.put(out, doc.src[vn.lo:][:vn.n])
		buf, p, limit = write.fast_buf_reload(out, oom)
		return buf, p, limit, ends_hd, out.err == nil
	case .Bytes, .Array, .Object, .End:
		out.err = write.Refused{val, .No_Spelling}
		return oom, oom, oom, false, false
	}
	return buf, p, limit, false, true
}

@(private = "file")
fast_put_block_header :: proc(
	doc: ^tape.Document,
	out: ^write.Out,
	oom: [^]u8,
	nodes: [^]tape.Node,
	src: [^]u8,
	labels: [^]tape.Node_Index,
	label_lo, label_hi: int,
	extra_label: tape.Node_Index,
	depth: int,
	tab: bool,
	unit: int,
	is_empty: bool,
	buf0, p0, limit0: [^]u8,
	allocator: runtime.Allocator,
) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
	buf, p, limit, ok = fast_put_indent(out, oom, buf0, p0, limit0, depth, tab, unit)
	if !ok {
		return buf, p, limit, false
	}
	// Block type identifier (`labels[label_lo]`).
	tk := &nodes[labels[label_lo]]
	if intrinsics.expect(tk.n <= 200, true) {
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = write.fast_buf_grow(out, oom, buf, p, write.FAST_WRITE_SLOP)
			if out.err != nil {
				return buf, p, limit, false
			}
		}
		tlen := int(tk.n)
		intrinsics.mem_copy_non_overlapping(p, src[tk.lo:], tlen)
		p = p[tlen:]
	} else {
		write.fast_buf_sync(out, buf, p)
		write.put(out, doc.src[tk.lo:][:tk.n])
		buf, p, limit = write.fast_buf_reload(out, oom)
		if out.err != nil {
			return buf, p, limit, false
		}
	}
	// Intermediate labels `labels[label_lo + 1 ..< label_hi]`.
	for li := label_lo + 1; li < label_hi; li += 1 {
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = write.fast_buf_grow(out, oom, buf, p, write.FAST_WRITE_SLOP)
			if out.err != nil {
				return buf, p, limit, false
			}
		}
		p[0] = ' '
		p = p[1:]
		buf, p, limit, ok = fast_put_quoted_key(doc, out, oom, nodes, src, labels[li], buf, p, limit, allocator)
		if !ok {
			return buf, p, limit, false
		}
	}
	if extra_label != tape.NO_NODE {
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = write.fast_buf_grow(out, oom, buf, p, write.FAST_WRITE_SLOP)
			if out.err != nil {
				return buf, p, limit, false
			}
		}
		p[0] = ' '
		p = p[1:]
		buf, p, limit, ok = fast_put_quoted_key(doc, out, oom, nodes, src, extra_label, buf, p, limit, allocator)
		if !ok {
			return buf, p, limit, false
		}
	}
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = write.fast_buf_grow(out, oom, buf, p, write.FAST_WRITE_SLOP)
		if out.err != nil {
			return buf, p, limit, false
		}
	}
	if is_empty {
		p[0], p[1], p[2], p[3] = ' ', '{', '}', '\n'
		return buf, p[4:], limit, true
	}
	p[0], p[1], p[2] = ' ', '{', '\n'
	return buf, p[3:], limit, true
}

@(private)
write_hcl_fast :: proc(out: ^write.Out, doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> write.Error #no_bounds_check {
	oom_buf: [write.FAST_WRITE_SLOP]u8 = ---
	oom := &oom_buf[0]
	nodes := raw_data(doc.nodes)
	src := raw_data(doc.src)
	tab := opts.tab
	unit := int(opts.indent) if opts.indent > 0 else 2

	inline_frames: [FAST_INLINE_FRAMES]Fast_Frame = ---
	frames := raw_data(inline_frames[:])
	f_cap := FAST_INLINE_FRAMES
	f_heap := false
	defer if f_heap {
		delete(frames[:f_cap], allocator)
	}

	inline_labels: [FAST_INLINE_LABELS]tape.Node_Index = ---
	labels := raw_data(inline_labels[:])
	l_cap := FAST_INLINE_LABELS
	l_heap := false
	defer if l_heap {
		delete(labels[:l_cap], allocator)
	}
	l_sp := 0

	push_inline :: #force_inline proc(arr: ^[^]$T, sp, cap_n: ^int, heap: ^bool, elem: T, a: runtime.Allocator) -> runtime.Allocator_Error #no_bounds_check {
		if intrinsics.expect(sp^ < cap_n^, true) {
			arr^[sp^] = elem
			sp^ += 1
			return nil
		}
		new_cap := cap_n^ * 2
		grown := make([]T, new_cap, a) or_return
		intrinsics.mem_copy_non_overlapping(raw_data(grown), arr^, sp^ * size_of(T))
		if heap^ {
			delete(arr^[:cap_n^], a)
		}
		arr^, cap_n^, heap^ = raw_data(grown), new_cap, true
		arr^[sp^] = elem
		sp^ += 1
		return nil
	}

	fast_open_block :: #force_inline proc(
		doc: ^tape.Document, out: ^write.Out, oom: [^]u8, nodes: [^]tape.Node, src: [^]u8,
		labels: [^]tape.Node_Index, llo, l_hi: int, extra_label: tape.Node_Index,
		val: tape.Node_Index, vn: ^tape.Node, cur_depth: int, tab: bool, unit: int,
		frames: ^[^]Fast_Frame, f_sp, f_cap: ^int, f_heap: ^bool,
		buf0, p0, limit0: [^]u8, a: runtime.Allocator,
	) -> (buf, p, limit: [^]u8, err: write.Error, ok: bool) #no_bounds_check {
		is_empty := vn.n <= 1
		buf, p, limit, ok = fast_put_block_header(doc, out, oom, nodes, src, labels, llo, l_hi, extra_label, cur_depth, tab, unit, is_empty, buf0, p0, limit0, a)
		if !ok {
			return buf, p, limit, nil, false
		}
		if !is_empty {
			if perr := push_inline(frames, f_sp, f_cap, f_heap, Fast_Frame{
				cur   = val + 1,
				end   = val + tape.Node_Index(vn.n),
				depth = cur_depth + 1,
				kind  = .Body,
			}, a); perr != nil {
				write.fast_buf_sync(out, buf, p)
				return buf, p, limit, perr, false
			}
		}
		return buf, p, limit, nil, true
	}

	fast_push_implicit :: #force_inline proc(
		out: ^write.Out, key, val: tape.Node_Index, vn: ^tape.Node, cur_depth, llo: int,
		labels: ^[^]tape.Node_Index, l_sp, l_cap: ^int, l_heap: ^bool,
		frames: ^[^]Fast_Frame, f_sp, f_cap: ^int, f_heap: ^bool,
		buf, p: [^]u8, a: runtime.Allocator,
	) -> write.Error #no_bounds_check {
		if perr := push_inline(labels, l_sp, l_cap, l_heap, key, a); perr != nil {
			write.fast_buf_sync(out, buf, p)
			return perr
		}
		next_kind := Frame_Kind.Implicit_Labels if vn.kind == .Object else .Implicit_Array
		if perr := push_inline(frames, f_sp, f_cap, f_heap, Fast_Frame{
			cur      = val + 1,
			end      = val + tape.Node_Index(vn.n),
			depth    = cur_depth,
			label_lo = llo,
			kind     = next_kind,
		}, a); perr != nil {
			write.fast_buf_sync(out, buf, p)
			return perr
		}
		return nil
	}

	root := opts.node
	rn := &nodes[root]
	if rn.spelling & tape.CONTAINER_PARTIAL != 0 {
		return write.Refused{root, .Partial}
	}
	frames[0] = {
		cur   = root + 1,
		end   = root + tape.Node_Index(rn.n),
		depth = 0,
		kind  = .Body,
	}
	f_sp := 1

	buf, p, limit := write.fast_buf_reload(out, oom)
	ok: bool

	for f_sp > 0 && out.err == nil {
		f := &frames[f_sp - 1]
		if f.cur >= f.end {
			closed_kind := f.kind
			closed_depth := f.depth
			f_sp -= 1
			if closed_kind == .Implicit_Labels || closed_kind == .Implicit_Array {
				l_sp -= 1
				continue
			}
			if closed_depth == 0 {
				break
			}
			buf, p, limit, ok = fast_put_indent(out, oom, buf, p, limit, closed_depth - 1, tab, unit)
			if !ok {
				break
			}
			if uintptr(p) > uintptr(limit) {
				buf, p, limit = write.fast_buf_grow(out, oom, buf, p, write.FAST_WRITE_SLOP)
				if out.err != nil {
					break
				}
			}
			p[0] = ']' if closed_kind == .Literal_Array else '}'
			p = p[1:]
			if f_sp > 0 {
				parent := &frames[f_sp - 1]
				if parent.kind == .Literal_Array && parent.cur < parent.end {
					p[0] = ','
					p = p[1:]
				}
			}
			p[0] = '\n'
			p = p[1:]
			continue
		}

		cur_kind := f.kind
		cur_depth := f.depth

		if cur_kind == .Implicit_Array {
			elem := f.cur
			f.cur = tape.node_after(doc, elem)
			en := &nodes[elem]
			if en.spelling & tape.CONTAINER_PARTIAL != 0 {
				write.fast_buf_sync(out, buf, p)
				return write.Refused{elem, .Partial}
			}
			perr: write.Error
			buf, p, limit, perr, ok = fast_open_block(doc, out, oom, nodes, src, labels, f.label_lo, l_sp, tape.NO_NODE, elem, en, cur_depth, tab, unit, &frames, &f_sp, &f_cap, &f_heap, buf, p, limit, allocator)
			if perr != nil {
				return perr
			}
			if !ok {
				break
			}
			continue
		}

		if cur_kind == .Implicit_Labels {
			key := f.cur
			val := tape.node_after(doc, key)
			f.cur = tape.node_after(doc, val)
			vn := &nodes[val]
			if vn.spelling & tape.CONTAINER_PARTIAL != 0 {
				write.fast_buf_sync(out, buf, p)
				return write.Refused{val, .Partial}
			}
			st := vn.spelling & tape.CONTAINER_STYLE
			if vn.kind == .Object && st == STYLE_BLOCK {
				perr: write.Error
				buf, p, limit, perr, ok = fast_open_block(doc, out, oom, nodes, src, labels, f.label_lo, l_sp, key, val, vn, cur_depth, tab, unit, &frames, &f_sp, &f_cap, &f_heap, buf, p, limit, allocator)
				if perr != nil {
					return perr
				}
				if !ok {
					break
				}
				continue
			}
			// Nested implicit label map or promoted block array.
			if perr := fast_push_implicit(out, key, val, vn, cur_depth, f.label_lo, &labels, &l_sp, &l_cap, &l_heap, &frames, &f_sp, &f_cap, &f_heap, buf, p, allocator); perr != nil {
				return perr
			}
			continue
		}

		is_obj := cur_kind != .Literal_Array
		key := tape.NO_NODE
		val: tape.Node_Index
		if is_obj {
			key = f.cur
			val = tape.node_after(doc, key)
			f.cur = tape.node_after(doc, val)
		} else {
			val = f.cur
			f.cur = tape.node_after(doc, val)
		}
		is_last := f.cur >= f.end
		vn := &nodes[val]

		// Inside a body (root or block body), emit `STYLE_BLOCK` / `STYLE_IMPLICIT` using real HCL block syntax.
		if cur_kind == .Body && vn.kind >= .Array {
			if vn.spelling & tape.CONTAINER_PARTIAL != 0 {
				write.fast_buf_sync(out, buf, p)
				return write.Refused{val, .Partial}
			}
			st := vn.spelling & tape.CONTAINER_STYLE
			if vn.kind == .Object && st == STYLE_BLOCK {
				llo := l_sp
				if err := push_inline(&labels, &l_sp, &l_cap, &l_heap, key, allocator); err != nil {
					write.fast_buf_sync(out, buf, p)
					return err
				}
				perr: write.Error
				buf, p, limit, perr, ok = fast_open_block(doc, out, oom, nodes, src, labels, llo, l_sp, tape.NO_NODE, val, vn, cur_depth, tab, unit, &frames, &f_sp, &f_cap, &f_heap, buf, p, limit, allocator)
				l_sp = llo
				if perr != nil {
					return perr
				}
				if !ok {
					break
				}
				continue
			}
			if st == STYLE_IMPLICIT {
				if perr := fast_push_implicit(out, key, val, vn, cur_depth, l_sp, &labels, &l_sp, &l_cap, &l_heap, &frames, &f_sp, &f_cap, &f_heap, buf, p, allocator); perr != nil {
					return perr
				}
				continue
			}
		}

		// Attribute, literal object entry, or tuple element.
		buf, p, limit, ok = fast_put_indent(out, oom, buf, p, limit, cur_depth, tab, unit)
		if !ok {
			break
		}
		if is_obj {
			buf, p, limit, ok = fast_put_obj_key(doc, out, oom, nodes, src, key, cur_kind == .Body, buf, p, limit, allocator)
			if !ok {
				break
			}
		}

		if intrinsics.expect(vn.kind <= .Plain, true) {
			ends_hd: bool
			buf, p, limit, ends_hd, ok = fast_put_scalar(doc, out, oom, nodes, src, val, cur_depth, opts, buf, p, limit, allocator)
			if !ok {
				break
			}
			if uintptr(p) > uintptr(limit) {
				buf, p, limit = write.fast_buf_grow(out, oom, buf, p, write.FAST_WRITE_SLOP)
				if out.err != nil {
					break
				}
			}
			if !is_obj && !is_last {
				if ends_hd {
					p[0] = '\n'
					p = p[1:]
				}
				p[0] = ','
				p = p[1:]
			}
			p[0] = '\n'
			p = p[1:]
			continue
		}

		// Literal container (`STYLE_LITERAL` object or tuple).
		if vn.spelling & tape.CONTAINER_PARTIAL != 0 {
			write.fast_buf_sync(out, buf, p)
			return write.Refused{val, .Partial}
		}
		child_is_obj := vn.kind == .Object
		if uintptr(p) > uintptr(limit) {
			buf, p, limit = write.fast_buf_grow(out, oom, buf, p, write.FAST_WRITE_SLOP)
			if out.err != nil {
				break
			}
		}
		if vn.n <= 1 {
			if child_is_obj {
				p[0], p[1] = '{', '}'
			} else {
				p[0], p[1] = '[', ']'
			}
			p = p[2:]
			if !is_obj && !is_last {
				p[0] = ','
				p = p[1:]
			}
			p[0] = '\n'
			p = p[1:]
			continue
		}
		p[0] = '{' if child_is_obj else '['
		p[1] = '\n'
		p = p[2:]
		if err := push_inline(&frames, &f_sp, &f_cap, &f_heap, Fast_Frame{
			cur   = val + 1,
			end   = val + tape.Node_Index(vn.n),
			depth = cur_depth + 1,
			kind  = .Literal_Object if child_is_obj else .Literal_Array,
		}, allocator); err != nil {
			write.fast_buf_sync(out, buf, p)
			return err
		}
	}

	write.fast_buf_sync(out, buf, p)
	return out.err
}
