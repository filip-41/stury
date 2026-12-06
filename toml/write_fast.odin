package toml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Register-hoisted `(buf, p, limit)` emitter for native un-held TOML documents with no indent, no key sorting, and no
// explicit `.Tag` facts. Handles plain scalar lines, flat inline containers, and AoT headers via direct memory copies,
// delegating commented nodes, complex scalars, and nested inline/dotted containers to the general helpers.

// Guaranteed writable bytes ahead of `p` on the register-hoisted `write_tables_fast` path.
@(private)
WRITE_SLOP :: 512
#assert(WRITE_SLOP <= write.ROOM_MAX)

@(private = "file")
range_has_facts :: proc "contextless" (doc: ^tape.Document, lo, hi: tape.Node_Index) -> bool #no_bounds_check {
	facts := doc.facts
	l, r := 0, len(facts)
	for l < r {
		m := int(uint(l + r) >> 1)
		if facts[m].node < lo {
			l = m + 1
		} else {
			r = m
		}
	}
	return l < len(facts) && facts[l].node < hi
}

@(private)
fast_buf_reload :: #force_inline proc "contextless" (out: ^write.Out, oom: [^]u8) -> (buf, p, limit: [^]u8) #no_bounds_check {
	if intrinsics.expect(out.err != nil || out.buf == nil, false) {
		return oom, oom, oom
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - WRITE_SLOP, 0):]
}

@(private = "file")
fast_buf_grow :: #force_no_inline proc(out: ^write.Out, oom, buf, p: [^]u8, need: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	if intrinsics.expect(out.err != nil, false) {
		return oom, oom, oom
	}
	out.cursor = int(intrinsics.ptr_sub(p, buf))
	q := write.room(out, need)
	if intrinsics.expect(q == nil, false) {
		return oom, oom, oom
	}
	return out.buf, q, out.buf[max(out.size - WRITE_SLOP, 0):]
}

@(private)
fast_buf_sync :: #force_inline proc "contextless" (out: ^write.Out, buf, p: [^]u8) {
	if out.err == nil {
		out.cursor = int(intrinsics.ptr_sub(p, buf))
	}
}

@(private = "file")
is_flat_obj :: proc "contextless" (doc: ^tape.Document, nodes: [^]tape.Node, at: tape.Node_Index) -> bool #no_bounds_check {
	if nodes[at].spelling & tape.CONTAINER_PARTIAL != 0 {
		return false
	}
	end := at + tape.Node_Index(nodes[at].n)
	for k := at + 1; k < end; {
		val := tape.node_after(doc, k)
		if nodes[val].kind >= .Array {
			return false
		}
		k = tape.node_after(doc, val)
	}
	return true
}

@(private)
is_flat_array :: proc "contextless" (doc: ^tape.Document, nodes: [^]tape.Node, at: tape.Node_Index, $ALLOW_FLAT_OBJ: bool) -> bool #no_bounds_check {
	end := at + tape.Node_Index(nodes[at].n)
	for e := at + 1; e < end; e = tape.node_after(doc, e) {
		ek := nodes[e].kind
		when ALLOW_FLAT_OBJ {
			if ek >= .Array && (ek != .Object || !is_flat_obj(doc, nodes, e)) {
				return false
			}
		} else {
			if ek >= .Array {
				return false
			}
		}
	}
	return true
}

@(private = "file")
put_key_fast :: #force_inline proc(t: ^Writing, out: ^write.Out, oom: [^]u8, nodes: [^]tape.Node, src: [^]u8, key: tape.Node_Index, buf0, p0, limit0: [^]u8) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = fast_buf_grow(out, oom, buf, p, WRITE_SLOP)
		if out.err != nil {
			return buf, p, limit, false
		}
	}
	kn := &nodes[key]
	if intrinsics.expect(kn.kind <= .Plain && kn.spelling & tape.SPELLING_QUOTED == 0 && kn.n <= 200, true) {
		klen := int(kn.n)
		intrinsics.mem_copy_non_overlapping(p, src[kn.lo:], klen)
		p = p[klen:]
		p[0], p[1], p[2] = ' ', '=', ' '
		return buf, p[3:], limit, true
	}
	fast_buf_sync(out, buf, p)
	if !spell_key(t, key) {
		return buf, p, limit, false
	}
	write.put(out, t.key)
	put_str(t, " = ")
	buf, p, limit = fast_buf_reload(out, oom)
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = fast_buf_grow(out, oom, buf, p, WRITE_SLOP)
	}
	return buf, p, limit, out.err == nil && t.w.err == nil
}

@(private = "file")
put_val_fast :: #force_inline proc(t: ^Writing, out: ^write.Out, oom: [^]u8, nodes: [^]tape.Node, src: [^]u8, val: tape.Node_Index, buf0, p0, limit0: [^]u8) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = fast_buf_grow(out, oom, buf, p, WRITE_SLOP)
		if out.err != nil {
			return buf, p, limit, false
		}
	}
	vn := &nodes[val]
	vkind := vn.kind
	if vkind == .String && (vn.spelling & SPELLING_CLEAN_QUOTED) == SPELLING_CLEAN_QUOTED && vn.n <= 240 {
		slen := int(vn.n) + 2
		intrinsics.mem_copy_non_overlapping(p, src[vn.lo - 1:], slen)
		return buf, p[slen:], limit, true
	}
	if vkind == .String && (vn.spelling & tape.TEXT_STYLE) == tape.STYLE_DATED && vn.n <= 64 {
		if t.v11 || vn.n == 10 || (vn.n > 16 && src[vn.lo + 16] == ':') {
			dlen := int(vn.n)
			intrinsics.mem_copy_non_overlapping(p, src[vn.lo:], dlen)
			return buf, p[dlen:], limit, true
		}
	}
	if vkind == .Number && (vn.spelling & tape.NUMBER_KIND) == u16(Number_Spelling.Plain) && vn.n <= 64 {
		nlen := int(vn.n)
		intrinsics.mem_copy_non_overlapping(p, src[vn.lo:], nlen)
		return buf, p[nlen:], limit, true
	}
	if vkind == .True {
		p[0], p[1], p[2], p[3] = 't', 'r', 'u', 'e'
		return buf, p[4:], limit, true
	}
	if vkind == .False {
		p[0], p[1], p[2], p[3], p[4] = 'f', 'a', 'l', 's', 'e'
		return buf, p[5:], limit, true
	}
	fast_buf_sync(out, buf, p)
	if !put_scalar(t, val) {
		return buf, p, limit, false
	}
	buf, p, limit = fast_buf_reload(out, oom)
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = fast_buf_grow(out, oom, buf, p, WRITE_SLOP)
	}
	return buf, p, limit, out.err == nil && t.w.err == nil
}

@(private = "file")
put_flat_obj_fast :: #force_inline proc(t: ^Writing, out: ^write.Out, oom: [^]u8, doc: ^tape.Document, nodes: [^]tape.Node, src: [^]u8, at: tape.Node_Index, buf0, p0, limit0: [^]u8) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = fast_buf_grow(out, oom, buf, p, WRITE_SLOP)
		if out.err != nil {
			return buf, p, limit, false
		}
	}
	p[0] = '{'
	p = p[1:]
	end := at + tape.Node_Index(nodes[at].n)
	first := true
	for k := at + 1; k < end; {
		key := k
		val := tape.node_after(doc, key)
		k = tape.node_after(doc, val)
		if !first {
			p[0], p[1] = ',', ' '
			p = p[2:]
		}
		first = false
		buf, p, limit, ok = put_key_fast(t, out, oom, nodes, src, key, buf, p, limit)
		if !ok {
			return buf, p, limit, false
		}
		buf, p, limit, ok = put_val_fast(t, out, oom, nodes, src, val, buf, p, limit)
		if !ok {
			return buf, p, limit, false
		}
	}
	p[0] = '}'
	return buf, p[1:], limit, true
}

@(private)
put_flat_array_fast :: #force_inline proc(t: ^Writing, out: ^write.Out, oom: [^]u8, doc: ^tape.Document, nodes: [^]tape.Node, src: [^]u8, at: tape.Node_Index, buf0, p0, limit0: [^]u8, $ALLOW_FLAT_OBJ: bool) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	if uintptr(p) > uintptr(limit) {
		buf, p, limit = fast_buf_grow(out, oom, buf, p, WRITE_SLOP)
		if out.err != nil {
			return buf, p, limit, false
		}
	}
	p[0] = '['
	p = p[1:]
	end := at + tape.Node_Index(nodes[at].n)
	first := true
	for e := at + 1; e < end; e = tape.node_after(doc, e) {
		if !first {
			p[0], p[1] = ',', ' '
			p = p[2:]
		}
		first = false
		when ALLOW_FLAT_OBJ {
			if nodes[e].kind < .Array {
				buf, p, limit, ok = put_val_fast(t, out, oom, nodes, src, e, buf, p, limit)
			} else {
				buf, p, limit, ok = put_flat_obj_fast(t, out, oom, doc, nodes, src, e, buf, p, limit)
			}
		} else {
			buf, p, limit, ok = put_val_fast(t, out, oom, nodes, src, e, buf, p, limit)
		}
		if !ok {
			return buf, p, limit, false
		}
	}
	p[0] = ']'
	return buf, p[1:], limit, true
}

@(private = "file")
put_inline_container_fast :: #force_no_inline proc(t: ^Writing, out: ^write.Out, oom: [^]u8, doc: ^tape.Document, nodes: [^]tape.Node, src: [^]u8, key, val, max_fact: tape.Node_Index, buf0, p0, limit0: [^]u8, $COMMENTS: bool) -> (buf, p, limit: [^]u8, ok: bool) #no_bounds_check {
	buf, p, limit = buf0, p0, limit0
	vn := &nodes[val]
	no_comments := true
	when COMMENTS {
		if val <= max_fact && range_has_facts(doc, val, val + tape.Node_Index(vn.n)) {
			no_comments = false
		}
	} else {
		_ = max_fact
	}
	if no_comments && vn.spelling & tape.CONTAINER_PARTIAL == 0 {
		if vn.kind == .Object && (!t.styled || tape.style(doc, val) != .Dotted) && is_flat_obj(doc, nodes, val) {
			buf, p, limit, ok = put_key_fast(t, out, oom, nodes, src, key, buf, p, limit)
			if !ok {
				return buf, p, limit, false
			}
			buf, p, limit, ok = put_flat_obj_fast(t, out, oom, doc, nodes, src, val, buf, p, limit)
			if !ok {
				return buf, p, limit, false
			}
			p[0] = '\n'
			t.wrote = true
			return buf, p[1:], limit, true
		}
		if vn.kind == .Array && is_flat_array(doc, nodes, val, true) {
			buf, p, limit, ok = put_key_fast(t, out, oom, nodes, src, key, buf, p, limit)
			if !ok {
				return buf, p, limit, false
			}
			buf, p, limit, ok = put_flat_array_fast(t, out, oom, doc, nodes, src, val, buf, p, limit, true)
			if !ok {
				return buf, p, limit, false
			}
			p[0] = '\n'
			t.wrote = true
			return buf, p[1:], limit, true
		}
	}
	fast_buf_sync(out, buf, p)
	if !put_member(t, Member{key = key, value = val}, 0) {
		return buf, p, limit, false
	}
	buf, p, limit = fast_buf_reload(out, oom)
	return buf, p, limit, out.err == nil && t.w.err == nil
}

@(private = "file")
Fast_Ctx :: struct {
	out:      ^write.Out,
	oom:      [^]u8,
	doc:      ^tape.Document,
	nodes:    [^]tape.Node,
	src:      [^]u8,
	buf:      [^]u8,
	p:        [^]u8,
	limit:    [^]u8,
	max_fact: tape.Node_Index,
}

@(private = "file")
push_table_frame :: #force_no_inline proc(t: ^Writing, stack: ^[dynamic]Table_Frame, f: Table_Frame) -> bool {
	return push_val(t, stack, f)
}

@(private = "file")
put_table_fast :: proc(t: ^Writing, fc: ^Fast_Ctx, at: tape.Node_Index, stack: ^[dynamic]Table_Frame, $COMMENTS: bool) -> (ok: bool) #no_bounds_check {
	out, oom, doc, nodes, src, max_fact := fc.out, fc.oom, fc.doc, fc.nodes, fc.src, fc.max_fact
	buf, p, limit := fc.buf, fc.p, fc.limit
	path_to, first, via_to := len(t.path), len(t.pending), len(t.via)
	at_n := &nodes[at]
	if intrinsics.expect(at_n.kind != .Object || at_n.spelling & tape.CONTAINER_PARTIAL != 0, false) {
		fast_buf_sync(out, buf, p)
		ok = put_table(t, at, stack, 0)
		fc.buf, fc.p, fc.limit = fast_buf_reload(out, oom)
		return ok
	}
	end := at + tape.Node_Index(at_n.n)
	for k := at + 1; k < end; {
		key := k
		val := tape.node_after(doc, key)
		k = tape.node_after(doc, val)
		if intrinsics.expect(nodes[val].kind < .Array, true) {
			when COMMENTS {
				if intrinsics.expect(val <= max_fact && len(tape.facts_of(doc, val)) > 0, false) {
					fast_buf_sync(out, buf, p)
					if !put_member(t, Member{key = key, value = val}, 0) {
						fc.buf, fc.p, fc.limit = buf, p, limit
						return false
					}
					buf, p, limit = fast_buf_reload(out, oom)
					continue
				}
			}
			buf, p, limit, ok = put_key_fast(t, out, oom, nodes, src, key, buf, p, limit)
			if !ok {
				fc.buf, fc.p, fc.limit = buf, p, limit
				return false
			}
			buf, p, limit, ok = put_val_fast(t, out, oom, nodes, src, val, buf, p, limit)
			if !ok {
				fc.buf, fc.p, fc.limit = buf, p, limit
				return false
			}
			p[0] = '\n'
			p = p[1:]
			t.wrote = true
			continue
		}
		// Container value: inline array/table, dotted table, or deferred section/AoT.
		deferred, listed := defer_table(t, Member{key = key, value = val})
		if !listed {
			fast_buf_sync(out, buf, p)
			fc.buf, fc.p, fc.limit = buf, p, limit
			return false
		}
		if deferred {
			continue
		}
		buf, p, limit, ok = put_inline_container_fast(t, out, oom, doc, nodes, src, key, val, max_fact, buf, p, limit, COMMENTS)
		if !ok {
			fc.buf, fc.p, fc.limit = buf, p, limit
			return false
		}
	}
	when COMMENTS {
		if at != t.root && intrinsics.expect(at <= max_fact && len(tape.facts_of(doc, at)) > 0, false) {
			fast_buf_sync(out, buf, p)
			put_comments(t, at, .Comment_Foot, 0)
			buf, p, limit = fast_buf_reload(out, oom)
		}
	}
	fc.buf, fc.p, fc.limit = buf, p, limit
	if len(t.pending) == first {
		return true
	}
	if !push_table_frame(t, stack, Table_Frame{lo = first, cursor = first, end = len(t.pending), path_to = path_to, via_to = via_to}) {
		fast_buf_sync(out, buf, p)
		return false
	}
	return true
}

@(private)
write_tables_fast :: proc(t: ^Writing, root: tape.Node_Index, allocator: runtime.Allocator, $COMMENTS: bool) #no_bounds_check {
	oom_buf: [WRITE_SLOP]u8 = ---
	oom_ptr := &oom_buf[0]
	out := t.out
	doc := t.w.doc
	nodes := t.w.nodes
	src := raw_data(doc.src)
	max_fact_node: tape.Node_Index
	when COMMENTS {
		if len(doc.facts) > 0 {
			max_fact_node = doc.facts[len(doc.facts) - 1].node
		}
	}

	stack: [dynamic]Table_Frame
	stack.allocator = allocator
	defer delete(stack)

	when COMMENTS {
		if put_comments(t, root, .Comment, 0) {
			write.put_byte(out, '\n')
		}
	}
	buf, p, limit := fast_buf_reload(out, oom_ptr)
	fc := Fast_Ctx{out = out, oom = oom_ptr, doc = doc, nodes = nodes, src = src, buf = buf, p = p, limit = limit, max_fact = max_fact_node}
	if !put_table_fast(t, &fc, root, &stack, COMMENTS) {
		return
	}
	buf, p, limit = fc.buf, fc.p, fc.limit
	for t.w.err == nil && out.err == nil {
		elem_node, arr_node, _, is_elem, implicit_skip, has_next, pok := next_pending_table(t, &stack)
		if !pok {
			fast_buf_sync(out, buf, p)
			return
		}
		if !has_next {
			break
		}
		if !implicit_skip {
			header_commented := false
			when COMMENTS {
				if (arr_node != tape.NO_NODE && arr_node <= max_fact_node && len(tape.facts_of(doc, arr_node)) > 0) || (elem_node <= max_fact_node && len(tape.facts_of(doc, elem_node)) > 0) {
					header_commented = true
				}
			}
			if !header_commented && len(t.path) <= 240 {
				if uintptr(p) > uintptr(limit) {
					buf, p, limit = fast_buf_grow(out, oom_ptr, buf, p, WRITE_SLOP)
					if out.err != nil {
						return
					}
				}
				if t.wrote {
					p[0] = '\n'
					p = p[1:]
				}
				p[0] = '['
				p = p[1:]
				if is_elem {
					p[0] = '['
					p = p[1:]
				}
				plen := len(t.path)
				intrinsics.mem_copy_non_overlapping(p, raw_data(t.path), plen)
				p = p[plen:]
				p[0] = ']'
				p = p[1:]
				if is_elem {
					p[0] = ']'
					p = p[1:]
				}
				p[0] = '\n'
				p = p[1:]
			} else {
				fast_buf_sync(out, buf, p)
				put_table_header(t, elem_node, arr_node, 0, is_elem)
				buf, p, limit = fast_buf_reload(out, oom_ptr)
			}
			t.wrote = true
		}
		fc.buf, fc.p, fc.limit = buf, p, limit
		if !put_table_fast(t, &fc, elem_node, &stack, COMMENTS) {
			return
		}
		buf, p, limit = fc.buf, fc.p, fc.limit
	}
	fast_buf_sync(out, buf, p)
	when COMMENTS {
		if t.w.err == nil && out.err == nil {
			put_comments(t, root, .Comment_Foot, 0)
		}
	}
}
