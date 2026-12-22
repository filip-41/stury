package html

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Per-node streaming HTML5 emission helpers: frame closing, skipping, container opens, content/fact
// runs, element heads/attributes, and leaf elements.

@(private)
stream_frame_push :: #force_inline proc(sf: ^Stream_Frames, frame: Stream_Frame, allocator: runtime.Allocator) -> bool {
	if intrinsics.expect(sf.frame_len >= len(sf.frames), false) {
		if !stream_frame_grow(sf, allocator) {
			return false
		}
	}
	sf.frames[sf.frame_len] = frame
	sf.frame_len += 1
	return true
}

@(private = "file", cold)
stream_frame_grow :: #force_no_inline proc(sf: ^Stream_Frames, allocator: runtime.Allocator) -> bool {
	new_cap := max(len(sf.frames) * 2, STREAM_FRAMES_INLINE * 2)
	raw, err := runtime.mem_alloc_non_zeroed(new_cap * size_of(Stream_Frame), align_of(Stream_Frame), allocator)
	if err != nil {
		return false
	}
	grown := ([^]Stream_Frame)(raw_data(raw))[:new_cap]
	copy(grown, sf.frames[:sf.frame_len])
	if sf.frames_heap {
		runtime.mem_free_with_size(raw_data(sf.frames), len(sf.frames) * size_of(Stream_Frame), allocator)
	}
	sf.frames = grown
	sf.frames_heap = true
	return true
}

@(private)
stream_close_frame :: #force_inline proc(
	d: ^Stream_Driver($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	f: ^Stream_Frame,
	parent_node: ^Tree_Node,
	$EOF: bool,
) -> bool {
	CAN_SPLICE :: H == Build_Hook
	t := d.t
	e := &d.e
	parent := f.parent
	prev_child := f.prev_child
	was_foster := f.foster_hold
	top := d.top

	lo := u64(len(t.src)) if parent == top else parent_node.end
	tag := CONTAINER_ROOT if parent == top else u64(parent)
	_ = emit_close(e, on, tag, lo)
	if e.stopped {
		return false
	}
	if e.keep_state != nil && parent != top {
		if ko := &e.keep_state.open; len(ko) > 0 && ko[len(ko) - 1].tag == tag {
			entry := pop(ko)
			if _, err := append(&e.keep_state.ends, tape.Html_End{node = entry.node, end = lo}); err != nil {
				e.keep_state.oom = true
				e.no_memory = true
				e.stopped = true
				return false
			}
		}
	}
	when !EOF {
		if prev_child != 0 {
			parent_node.first = 0
			parent_node.last = 0
			reclaim_node(t, prev_child)
		}
	} else {
		_ = prev_child
	}
	d.sf.frame_len -= 1

	when CAN_SPLICE {
		if was_foster {
			hold := d.hold
			d.has_hold = false
			foster_splice(d, on, hold)
			if e.stopped {
				return false
			}
		}
	} else when H == Verify_Hook {
		if was_foster {
			hold := d.hold
			d.has_hold = false
			if !verify_table_hold_finish(d, hold, EOF) {
				return false
			}
		}
	} else {
		_ = was_foster
	}

	if d.sf.frame_len > 0 {
		gp := &d.sf.frames[d.sf.frame_len - 1]
		gp.prev_child = parent
		gp.prev = true
		gp.opening = false
	}
	return true
}

@(private, cold)
stream_skip_element :: #force_no_inline proc(
	d: ^Stream_Driver($H, $LAX),
	f: ^Stream_Frame,
	n: u32,
	node: ^Tree_Node,
	reclaim: bool,
) -> (descended, ok: bool) {
	t := d.t
	e := &d.e
	if !reclaim || !still_open(t, n, d.top, node) {
		when LAX {
			if .Has_Elem in node.flags {
				count_skipped_objects(e, n)
				if e.stopped {
					return false, false
				}
			}
		}
		if reclaim {
			reclaim_children(t, n, node)
			if node.b > 0 {
				stream_release_attrs(t, n, node, false)
			}
		}
		f.prev = true
		f.opening = false
		return false, true
	}
	when LAX {
		e.steps -= 1
		if e.steps == 0 {
			e.hi = node.lo
			e.stopped = true
			return false, false
		}
	}
	if reclaim && node.b > 0 {
		stream_release_attrs(t, n, node, true)
	}
	if !stream_frame_push(&d.sf, Stream_Frame{parent = n, opening = false, keeps = f.keeps || keeps_space_tag(node.ns, node.tag)}, t.ctx.allocator) {
		e.no_memory = true
		e.hi = node.lo
		e.stopped = true
		return false, false
	}
	return true, true
}

@(private)
stream_give_open :: #force_inline proc(
	d: ^Stream_Driver($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	parent, end: u32,
) -> bool {
	e := &d.e
	when H == Build_Hook || H == Scan_Hook {
		prev_c := e.regs.c
		prev_cursor := stream_open_cursor(e.h, e.regs)
	}
	if !give_open(e, on, parent, end, d.top) {
		return false
	}
	when H == Build_Hook || H == Scan_Hook {
		if d.late != nil && parent != d.top {
			if intrinsics.expect(parent == d.late.targets[0].tree_node || parent == d.late.targets[1].tree_node, false) {
				val := stream_open_val(e.h, e.regs, prev_c, prev_cursor)
				late_attrs_note_open(d.late, parent, val)
				if d.t.merged_attrs {
					fault_at, wide, oom := late_attrs_drain(d.t, d.late)
					if wide {
						e.fault_at, e.wide, e.stopped = fault_at, true, true
						return false
					}
					if oom {
						e.hi, e.no_memory, e.stopped = fault_at, true, true
						return false
					}
				}
			}
		}
	}
	return true
}

@(private)
stream_emit_content :: proc(
	d: ^Stream_Driver($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	parent, from, end: u32,
	prev, opening, keeps: bool,
) -> (shut: bool) {
	EMITS_FACTS :: H != hook.No_Hooks
	t := d.t
	e := &d.e
	top := d.top
	if from == end {
		if opening {
			if !stream_give_open(d, on, parent, end) {
				return true
			}
		}
		return false
	}
	inline_ws := !keeps && prev && end != 0 && parent != top && is_inline_ws_parent(tree_node(t, parent))
	last_text := u32(0)
	inline_ws_last := u32(0)
	inline_ws_ok := inline_ws
	for k := from; k != end; k = tree_node(t, k).next {
		if tree_node(t, k).kind == .Text {
			if keeps {
				if text_has_bytes(t, k) {
					last_text = k
				}
			} else if has_char(t, k) {
				last_text = k
			} else if intrinsics.expect(t.oom, false) {
				e.no_memory = true
				e.hi = tree_node(t, k).lo
				e.stopped = true
				return true
			} else if inline_ws_ok {
				if text_has_newline(t, k) {
					inline_ws_ok = false
					inline_ws_last = 0
				} else if intrinsics.expect(t.oom, false) {
					e.no_memory = true
					e.hi = tree_node(t, k).lo
					e.stopped = true
					return true
				} else if text_has_bytes(t, k) {
					inline_ws_last = k
				}
			}
		}
	}
	if last_text == 0 && inline_ws_ok {
		last_text = inline_ws_last
	}
	when EMITS_FACTS {
		if opening && parent != top && end != 0 {
			if !stream_give_open(d, on, parent, end) {
				return true
			}
			if e.mute != 0 {
				return false
			}
		}
		lead := head_end(e, from, end) if opening && parent == top else max(u32)
		seen := last_text == 0
		text_seen := false
		next_line := !prev
		for k := from; k != end; k = tree_node(t, k).next {
			if k == lead {
				if !stream_give_open(d, on, parent, end) {
					return true
				}
				if e.mute != 0 {
					return false
				}
			}
			n := tree_node(t, k)
			switch n.kind {
			case .Text:
				if k == last_text {
					seen = true
					text_seen = true
				} else if !text_seen && last_text != 0 {
					if text_is_significant(t, k, keeps, inline_ws_ok) {
						text_seen = true
					} else if intrinsics.expect(t.oom, false) {
						e.no_memory = true
						e.hi = n.lo
						e.stopped = true
						return true
					}
				}
			case .Comment:
				foot := end == 0 && seen && !opening
				role := tape.Role.Comment_Foot if foot else .Comment
				if prev && !text_seen {
					if !next_line && newline_before(t.src, n.lo) {
						next_line = true
					}
					if !next_line {
						role = .Comment_Inline
					}
				}
				if !stream_misc_fact(e, on, t, n, role) {
					return true
				}
				if has_newline(t.src[n.lo:node_hi(n)]) {
					next_line = true
				}
			case .Instruction:
				foot := end == 0 && seen && !opening
				role := tape.Role.Instruction_Foot if foot else .Instruction
				if !stream_misc_fact(e, on, t, n, role) {
					return true
				}
			case .Doctype:
				if give(e, on, .Plain, .Doctype, n.lo, node_hi(n) - n.lo) == .Stop {
					return true
				}
			case .Document, .Element:
			}
		}
		if lead == end {
			if !stream_give_open(d, on, parent, end) {
				return true
			}
			if e.mute != 0 {
				return false
			}
		}
	} else {
		_ = prev
		if opening && (parent == top || end != 0) {
			if !stream_give_open(d, on, parent, end) {
				return true
			}
			if e.mute != 0 {
				return false
			}
		}
	}
	if last_text != 0 {
		if give(e, on, .String, .Key, tree_node(t, last_text).lo, 0, tape.SPELLING_DECODE | tape.SPELLING_TEXT_KEY) == .Stop {
			return true
		}
		pnode := tree_node(t, parent)
		limit := pnode.end if (parent != top && .Open not_in pnode.flags) else max(u64)
		if !text_value(e, on, from, end, 0, limit) {
			return true
		}
	}
	return false
}

// Emits element `n`'s key, attributes, and namespace fact; releases dead attributes immediately.
@(private)
stream_emit_element_head :: #force_inline proc(
	d: ^Stream_Driver($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	n: u32,
	node: ^Tree_Node,
	at_root: bool,
	parent_ns: Namespace,
	$EOF: bool,
) -> bool {
	EMITS_FACTS :: H != hook.No_Hooks
	t := d.t
	e := &d.e
	key := key_of(t, node)
	_ = give(e, on, key.kind, key.role, key.lo, u64(key.n), key.spelling)
	if e.stopped {
		return false
	}
	when EMITS_FACTS {
		has_xmlns := false
		if node.b > 0 {
			for a in t.attrs[node.a:][:node.b] {
				if !has_xmlns && a.name.n == 5 && t.src[a.name.lo] == 'x' && string(t.src[a.name.lo:][:5]) == "xmlns" {
					has_xmlns = true
				}
				tok, aok := attribute_token_of(t.src, node.ns, a)
				if !aok {
					e.fault_at = a.name.lo
					e.wide = true
					e.stopped = true
					return false
				}
				if give(e, on, tok.kind, tok.role, tok.lo, u64(tok.n), tok.spelling) == .Stop {
					return false
				}
			}
		}
		emitted_ns := false
		if at_root || node.ns != parent_ns || has_xmlns || (node.tag == .Other && name_has_colon(t, node)) {
			emitted_ns = true
			if give(e, on, .Plain, .Namespace, node.lo, 0, u16(node.ns)) == .Stop {
				return false
			}
		}
		when !EOF && (H == Build_Hook || H == Scan_Hook) {
			if intrinsics.expect(.Open in node.flags && d.late != nil, false) {
				late_attrs_note_head(d.late, t, n, node, emitted_ns)
			}
		} else {
			_ = emitted_ns
		}
	} else {
		_ = at_root
		_ = parent_ns
		if intrinsics.expect(node.b > 0 && u64(len(t.src)) > u64(tape.ATTRIBUTE_NAME_MAX), false) {
			for a in t.attrs[node.a:][:node.b] {
				if intrinsics.expect(a.name.n > tape.ATTRIBUTE_NAME_MAX || u64(len(t.src)) > u64(max(u32)), false) {
					if _, aok := attribute_token_of(t.src, node.ns, a); !aok {
						e.fault_at = a.name.lo
						e.wide = true
						e.stopped = true
						return false
					}
				}
			}
		}
	}
	when !EOF {
		if node.b > 0 {
			stream_release_attrs(t, n, node, .Open in node.flags)
		}
	}
	return true
}

@(private)
stream_emit_element :: #force_inline proc(
	d: ^Stream_Driver($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	f: ^Stream_Frame,
	parent_node: ^Tree_Node,
	n: u32,
	node: ^Tree_Node,
	$EOF: bool,
) -> (descended, ok: bool) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	t := d.t
	e := &d.e
	if !stream_emit_element_head(d, on, n, node, f.parent == d.top, parent_node.ns, EOF) {
		return false, false
	}
	if .Has_Elem in node.flags {
		when .Skips in C {
			if e.skip_value {
				e.skip_value = false
				if EOF || !still_open(t, n, d.top, node) {
					when LAX {
						count_skipped_objects(e, n)
						if e.stopped {
							return false, false
						}
					}
					when !EOF {
						reclaim_children(t, n, node)
					}
					return false, true
				}
				when LAX {
					e.steps -= 1
					if e.steps == 0 {
						e.hi = node.lo
						e.stopped = true
						return false, false
					}
				}
				e.mute = u64(n)
				e.mute_end = true
				if !stream_frame_push(&d.sf, Stream_Frame{parent = n, opening = false, keeps = f.keeps || keeps_space_tag(node.ns, node.tag)}, t.ctx.allocator) {
					e.no_memory = true
					e.hi = node.lo
					e.stopped = true
					return false, false
				}
				return true, true
			}
		}
		if !stream_frame_push(&d.sf, Stream_Frame{parent = n, opening = true, keeps = f.keeps || keeps_space_tag(node.ns, node.tag)}, t.ctx.allocator) {
			e.no_memory = true
			e.hi = node.lo
			e.stopped = true
			return false, false
		}
		return true, true
	}

	// Leaf element (`elem_barrier` only passes closed leaves).
	if node.first == 0 {
		when .Skips in C {
			if e.skip_value {
				e.skip_value = false
				return false, true
			}
		}
		empty_at := node.lo if .Implied in node.flags else node_hi(node)
		_ = give(e, on, .Null, .Value, empty_at, 0, 0)
		return false, !e.stopped
	}
	first := tree_node(t, node.first)
	if intrinsics.expect(first.kind == .Text && first.next == 0 && first.a == first.b, true) {
		when .Skips in C {
			if e.skip_value {
				e.skip_value = false
				when !EOF {
					reclaim_single_text(t, node, first)
				}
				return false, true
			}
		}
		_ = emit_single_text(e, on, first)
		when !EOF {
			reclaim_single_text(t, node, first)
		}
		return false, !e.stopped
	}
	return false, stream_emit_leaf_multi(d, on, n, node, !EOF)
}

@(private = "file")
stream_misc_fact :: #force_inline proc(
	e: ^Emitter($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	t: ^Html_Tree,
	n: ^Tree_Node,
	role: tape.Role,
) -> bool {
	n_hi := node_hi(n)
	nm := node_name(n)
	body_end := nm.lo + u64(nm.n)
	if n.kind == .Instruction {
		if data := t.pieces[n.a].span; data.n > 0 {
			body_end = data.lo + u64(data.n)
		}
	}
	return give(e, on, .Plain, role, n.lo, n_hi - n.lo, markers(n.lo, n_hi, nm.lo, body_end)) != .Stop
}

@(private = "file", cold)
stream_emit_leaf_multi :: #force_no_inline proc(
	d: ^Stream_Driver($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	n: u32,
	node: ^Tree_Node,
	reclaim: bool,
) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	EMITS_FACTS :: H != hook.No_Hooks
	t := d.t
	e := &d.e
	when EMITS_FACTS {
		for c := node.first; c != 0; c = tree_node(t, c).next {
			child := tree_node(t, c)
			#partial switch child.kind {
			case .Comment, .Instruction:
				role := tape.Role.Comment_Foot if child.kind == .Comment else .Instruction_Foot
				if !stream_misc_fact(e, on, t, child, role) {
					return false
				}
			}
		}
	}
	when .Skips in C {
		if e.skip_value {
			e.skip_value = false
			if reclaim {
				reclaim_children(t, n, node)
			}
			return true
		}
	}
	empty_at := node.lo if .Implied in node.flags else node_hi(node)
	_ = text_value(e, on, node.first, 0, empty_at, node.end)
	if reclaim {
		reclaim_children(t, n, node)
	}
	return !e.stopped
}
