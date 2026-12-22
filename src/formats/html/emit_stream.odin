package html

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Unified streaming & EOF HTML5 tree emitter: emits finalized subtrees directly into any hook
// (`Builder`, `Finder`, `Scanner`, `Checker`, `No_Hooks`, or user `walk` hook) as soon as nodes
// clear the WHATWG finality barriers (open elements, `frameset_ok`, active formatting elements,
// open `<select>`, `<head>` after-head reopening, and open `<table>` foster parenting), reclaiming
// finalized tree nodes, text pieces, and attribute slices as it goes.

@(private)
STREAM_FRAMES_INLINE :: 64

@(private)
Stream_Frame :: struct {
	parent:      u32,
	prev_child:  u32,
	prev:        bool,
	opening:     bool,
	foster_hold: bool,
	keeps:       bool,
}

@(private)
Stream_Frames :: struct {
	frames:      []Stream_Frame,
	frame_len:   int,
	frames_heap: bool,
}

@(private)
Stream_Driver :: struct($H: typeid, $LAX: bool) {
	t:                ^Html_Tree,
	e:                Emitter(H, LAX),
	sf:               Stream_Frames,
	hold:             Foster_Hold,
	late:             ^Late_Attrs,
	hold_exceeded_at: u64,
	top:              u32,
	flush_stride:     u32,
	blocked_on:       u32,
	hold_nodes_from:  tape.Node_Index,
	has_hold:         bool,
	hold_exceeded:    bool,
}

@(private = "file")
stream_driver_init :: #force_inline proc(
	d: ^Stream_Driver($H, $LAX),
	t: ^Html_Tree,
	frames_buf: []Stream_Frame,
	tree_spec: Tree_Spec,
	opts: Options,
	h: ^H,
	regs: hook.Regs,
	steps: u64,
	keep_state: ^Kept,
	late: ^Late_Attrs,
	allocator: runtime.Allocator,
) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	infer := false
	if xo, is_xml := opts.format.(tape.Xml_Options); is_xml {
		infer = xo.infer
	}
	d.t = t
	d.e = Emitter(H, LAX) {
		t          = t,
		h          = h,
		regs       = regs,
		spec       = tree_spec,
		keep_state = keep_state,
		steps      = steps,
		infer      = infer,
	}
	d.e.run.allocator = allocator
	d.sf.frames = frames_buf
	when .Levels in C {
		d.e.held_levels = hook.levels_held(h)
	}
	when .Rooms in C {
		d.e.rooms = hook.rooms_end(h)
	}
	d.late = late
	d.top = DOCUMENT if tree_spec == .Document else tree_node(t, DOCUMENT).first
	top_keeps := false
	if tree_spec == .Fragment {
		top_node := tree_node(t, d.top)
		top_keeps = keeps_space_tag(top_node.ns, top_node.tag)
	}
	d.sf.frames[0] = Stream_Frame{parent = d.top, opening = true, keeps = top_keeps}
	d.sf.frame_len = 1
}

@(private = "file")
stream_driver_result :: #force_inline proc "contextless" (d: ^Stream_Driver($H, $LAX)) -> hook.Walk_Result {
	if d.t.oom && !d.e.no_memory {
		d.e.no_memory = true
		d.e.hi = d.t.at
		d.e.stopped = true
	}
	if d.e.wide {
		return hook.walk_result(d.e.fault_at, u8(tape.Fault_Kind.Too_Wide))
	}
	if d.e.no_memory {
		return hook.walk_result(d.e.hi, hook.WALK_NO_MEMORY)
	}
	if d.e.stopped {
		return hook.steps_result(hook.walk_result(d.e.hi, hook.WALK_STOPPED), d.e.steps)
	}
	return hook.walk_result(u64(len(d.t.src)), 0)
}

@(private = "file")
stream_driver_free :: #force_inline proc(d: ^Stream_Driver($H, $LAX), allocator: runtime.Allocator) {
	delete(d.e.run)
	if d.sf.frames_heap {
		runtime.mem_free_with_size(raw_data(d.sf.frames), len(d.sf.frames) * size_of(Stream_Frame), allocator)
	}
}

// Emits a finished `Html_Tree` in one EOF pass.
@(private)
stream_emit_eof :: #force_no_inline proc(
	t: ^Html_Tree,
	tree_spec: Tree_Spec,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	steps: u64,
	keep_state: ^Kept,
	$LAX: bool,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Walk_Result {
	frames_buf: [STREAM_FRAMES_INLINE]Stream_Frame = ---
	d: Stream_Driver(H, LAX)
	stream_driver_init(&d, t, frames_buf[:], tree_spec, opts, h, regs^, steps, keep_state, nil, t.ctx.allocator)
	defer stream_driver_free(&d, t.ctx.allocator)
	defer regs^ = d.e.regs
	stream_flush(&d, on, true)
	return stream_driver_result(&d)
}

@(private)
stream_tree_walk :: #force_no_inline proc(
	src: []u8,
	tree_spec: Tree_Spec,
	opts: Options,
	fopts: Fragment_Options,
	lo: u64,
	h: ^$H,
	regs: ^hook.Regs,
	steps: u64,
	keep_state: ^Kept,
	late: ^Late_Attrs,
	stop_early: bool,
	$LAX: bool,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	allocator: runtime.Allocator,
	out_merged: ^bool = nil,
) -> (
	res: hook.Walk_Result,
	terr: tape.Error,
) {
	tree: Html_Tree
	from, start, ierr := tree_start_sniff(&tree, src, tree_spec, opts, fopts, lo, .None, allocator, streaming = true, stop_early = stop_early)
	if ierr != nil {
		return 0, ierr
	}
	defer tree_destroy(&tree)

	frames_buf: [STREAM_FRAMES_INLINE]Stream_Frame = ---
	d: Stream_Driver(H, LAX)
	stream_driver_init(&d, &tree, frames_buf[:], tree_spec, opts, h, regs^, steps, keep_state, late, allocator)
	defer stream_driver_free(&d, allocator)
	defer regs^ = d.e.regs

	if stop_early {
		d.flush_stride = 1
	} else {
		d.flush_stride = STREAM_BATCH_BUDGET if opts.budget.memory != 0 else STREAM_BATCH_DEFAULT
	}
	tree.flush_ctx = &d
	tree.flush_cb = proc "contextless" (ctx: rawptr) -> bool {
		return stream_checkpoint((^Stream_Driver(H, LAX))(ctx), on)
	}
	tree.flush_at = d.flush_stride

	tok_err := tokenize(src, &tree, on_token, start, from = from, in_foreign = tree.in_foreign, allocator = allocator, ctx = &tree.ctx)

	if !d.e.stopped {
		if ferr := tree_finish(&tree, u64(len(src)), tok_err); ferr != nil {
			return 0, ferr
		}
		when H == Build_Hook && LAX {
			if intrinsics.expect(d.hold_exceeded, false) {
				foster_resolve_exceeded(&d)
			} else {
				stream_flush(&d, on, true)
				if intrinsics.expect(d.has_hold && d.e.stopped && d.e.steps == 0 && !d.e.no_memory && !d.e.wide, false) {
					foster_capture_exceeded(&d)
					foster_resolve_exceeded(&d)
				}
			}
		} else {
			stream_flush(&d, on, true)
		}
	}
	if out_merged != nil {
		out_merged^ = tree.merged_attrs
	}
	return stream_driver_result(&d), nil
}

@(private = "file")
stream_checkpoint :: #force_no_inline proc "contextless" (
	d: ^Stream_Driver($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> bool {
	CAN_SPLICE :: H == Build_Hook
	t := d.t
	if d.flush_stride == STREAM_BATCH_DEFAULT && t.at + 256 >= u64(len(t.src)) {
		t.flush_at = max(u32)
		return false
	}
	t.flush_at = t.close_gen + d.flush_stride
	when H == Build_Hook && LAX {
		if intrinsics.expect(d.hold_exceeded, false) {
			tbl_node := tree_node(t, d.hold.table_node)
			if .Open in tbl_node.flags {
				reclaim_open_table_subtree(t, d.hold.table_node)
				return false
			}
			foster_resolve_exceeded(d)
			return true
		}
	}
	if d.blocked_on != 0 && !(t.merged_attrs && d.late != nil) {
		bn := tree_node(t, d.blocked_on)
		allow_table := CAN_SPLICE && !d.has_hold
		when H == Verify_Hook {
			if !d.has_hold && is_html(bn, .Table) {
				context = t.ctx
				p_keeps := d.sf.frame_len > 0 && d.sf.frames[d.sf.frame_len - 1].keeps
				p_prev := d.sf.frame_len > 0 && d.sf.frames[d.sf.frame_len - 1].prev
				p_inline := !p_keeps && p_prev && bn.parent != d.top && bn.parent != 0 && is_inline_ws_parent(tree_node(t, bn.parent))
				allow_table = bn.prev == 0 || (bn.parent != 0 && !has_non_ws_or_misc(t, tree_node(t, bn.parent).first, d.blocked_on, p_keeps, p_inline))
			}
		}
		blocked, _ := elem_barrier_state(t, d.blocked_on, bn, allow_table, d.e.mute != 0, false)
		if blocked {
			return t.oom
		}
		d.blocked_on = 0
	}
	context = t.ctx
	stream_flush(d, on, false)
	when H == Build_Hook && LAX {
		if intrinsics.expect(d.has_hold && d.e.stopped && d.e.steps == 0 && !d.e.no_memory && !d.e.wide, false) {
			foster_capture_exceeded(d)
			tbl_node := tree_node(t, d.hold.table_node)
			if .Open not_in tbl_node.flags {
				foster_resolve_exceeded(d)
				return true
			}
			reclaim_open_table_subtree(t, d.hold.table_node)
			return false
		}
	}
	return d.e.stopped
}

@(private)
still_open :: #force_inline proc "contextless" (t: ^Html_Tree, n, top: u32, node: ^Tree_Node) -> bool {
	if n == top || .Open in node.flags {
		return true
	}
	return !t.head_done && n == t.head
}

// Non-generic WHATWG finality barrier check for element `n`.
// Shared by `stream_flush` and `stream_checkpoint` so barrier rules live in one place.
@(private)
elem_barrier_state :: #force_no_inline proc "contextless" (
	t: ^Html_Tree,
	n: u32,
	node: ^Tree_Node,
	allow_splice, muted, root_preceded: bool,
) -> (blocked, foster_hold: bool) {
	if .Open not_in node.flags {
		if !t.head_done && n == t.head && .Has_Elem not_in node.flags {
			return true, false
		}
		return false, false
	}
	// While `frameset_ok` is set, `<frameset>` can unlink `body` (`t.stack[1]`).
	if intrinsics.expect(t.frameset_ok, false) && len(t.stack) > 1 && n == t.stack[1] && is_html(node, .Body) {
		return true, false
	}
	// Adoption agency can reparent subtrees rooted inside an open active formatting element.
	if .In_Active in node.flags {
		return true, false
	}
	// Open `<select>` runs `show_selected_option` across descendants into `<selectedcontent>`.
	if is_html(node, .Select) {
		return true, false
	}
	// Open `<table>` may foster-parent into its parent before `table`; splice only the outermost table (O(N)).
	if is_html(node, .Table) {
		if allow_splice && !muted && .Has_Elem in node.flags && !root_preceded {
			return false, true
		}
		return true, false
	}
	// An open element can only be entered once `.Has_Elem` proves it is an `.Object` container.
	if .Has_Elem not_in node.flags {
		return true, false
	}
	return false, false
}

// Fast inline wrapper: closed non-`<head>` elements (the common case in a batch) return immediately.
@(private)
elem_barrier :: #force_inline proc "contextless" (
	t: ^Html_Tree,
	n: u32,
	node: ^Tree_Node,
	allow_splice, muted, root_preceded: bool,
) -> (blocked, foster_hold: bool) {
	if intrinsics.expect(.Open not_in node.flags, true) {
		if intrinsics.expect(!t.head_done && n == t.head, false) && .Has_Elem not_in node.flags {
			return true, false
		}
		return false, false
	}
	return elem_barrier_state(t, n, node, allow_splice, muted, root_preceded)
}

@(private)
stream_frame_begin :: #force_inline proc "contextless" (
	t: ^Html_Tree, f: ^Stream_Frame, parent: u32, parent_node: ^Tree_Node, top: u32, $EOF: bool,
) -> (from: u32, need_scan, pause: bool) {
	if f.prev_child == 0 {
		return parent_node.first, true, false
	}
	prev_node := tree_node(t, f.prev_child)
	nxt := prev_node.next
	if nxt == 0 {
		when !EOF {
			if still_open(t, parent, top, parent_node) {
				return 0, false, true
			}
		}
		return 0, false, false
	}
	when !EOF {
		parent_node.first = nxt
		tree_node(t, nxt).prev = 0
		dec_elem_count(t, parent, parent_node, false)
		reclaim_elem_slot(t, f.prev_child, prev_node)
	}
	f.prev_child = 0
	return nxt, true, false
}

@(private)
stream_find_elem :: #force_inline proc "contextless" (t: ^Html_Tree, from: u32) -> (end: u32, end_node: ^Tree_Node) {
	end = from
	for end != 0 {
		en := tree_node(t, end)
		if en.kind == .Element {
			return end, en
		}
		end = en.next
	}
	return 0, nil
}

@(private)
stream_reclaim_before :: #force_inline proc "contextless" (t: ^Html_Tree, parent_node: ^Tree_Node, from, end: u32, end_node: ^Tree_Node) {
	if from != end {
		reclaim_range(t, from, end)
		parent_node.first = end
		if end_node != nil {
			end_node.prev = 0
		} else {
			parent_node.last = 0
		}
	}
}

@(private)
stream_leaf_advance :: #force_inline proc "contextless" (
	t: ^Html_Tree, f: ^Stream_Frame, parent: u32, parent_node: ^Tree_Node, end: u32, end_node: ^Tree_Node, top: u32, $EOF: bool,
) -> (next_from: u32, has_next, pause: bool) {
	nxt := end_node.next
	if nxt != 0 {
		when !EOF {
			parent_node.first = nxt
			tree_node(t, nxt).prev = 0
			dec_elem_count(t, parent, parent_node, false)
			reclaim_elem_slot(t, end, end_node)
		}
		return nxt, true, false
	}
	f.prev_child = end
	when !EOF {
		if still_open(t, parent, top, parent_node) {
			return 0, false, true
		}
	}
	return 0, false, false
}

@(private)
stream_flush :: proc(
	d: ^Stream_Driver($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	$EOF: bool,
	stop_depth := 0,
) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	CAN_SPLICE :: H == Build_Hook
	t := d.t
	e := &d.e
	when !EOF {
		top := d.top
	}
	d.blocked_on = 0

	when H == Build_Hook || H == Scan_Hook {
		if intrinsics.expect(t.merged_attrs && d.late != nil, false) {
			fault_at, wide, oom := late_attrs_drain(t, d.late)
			if wide {
				e.fault_at, e.wide, e.stopped = fault_at, true, true
				return
			}
			if oom {
				e.hi, e.no_memory, e.stopped = fault_at, true, true
				return
			}
		}
	}

	outer: for !e.stopped && d.sf.frame_len > stop_depth {
		when EOF && !LAX && .Skips in C {
			if e.mute == max(u64) {
				flush_kept_open(e)
				return
			}
		}
		f := &d.sf.frames[d.sf.frame_len - 1]
		parent := f.parent
		parent_node := tree_node(t, parent)

		from, need_scan, pause := stream_frame_begin(t, f, parent, parent_node, d.top, EOF)
		if pause {
			break outer
		}

		// Tight sibling loop inside `parent`; `break` closes `parent`, `continue outer` descends, `break outer` pauses.
		if need_scan {
			for !e.stopped {
				end, end_node := stream_find_elem(t, from)

				if end == 0 {
					when !EOF {
						if still_open(t, parent, top, parent_node) {
							break outer
						}
					}
					when .Skips in C {
						if intrinsics.expect(e.mute != 0, false) {
							when !EOF { stream_reclaim_before(t, parent_node, from, 0, nil) }
							break
						}
					}
					shut := stream_emit_content(d, on, parent, from, 0, f.prev, f.opening, f.keeps)
					if e.stopped {
						return
					}
					when !EOF { stream_reclaim_before(t, parent_node, from, 0, nil) }
					if shut {
						return
					}
					break
				}

				when !EOF {
					muted := false
					when .Skips in C {
						muted = e.mute != 0
					}
					root_prec := parent == top && f.opening && from != end
					allow_table := false
					when CAN_SPLICE || H == Verify_Hook {
						allow_table = !d.has_hold
					}
					blocked, foster_hold := elem_barrier(t, end, end_node, allow_table, muted, root_prec)
					if intrinsics.expect(blocked, false) {
						d.blocked_on = end
						break outer
					}
					when CAN_SPLICE {
						if intrinsics.expect(foster_hold, false) {
							if !foster_hold_begin(d, on, f, end, end_node) {
								return
							}
							continue outer
						}
					} else when H == Verify_Hook {
						if intrinsics.expect(foster_hold, false) {
							inline_ws := !f.keeps && f.prev && parent != top && is_inline_ws_parent(parent_node)
							if from != end && has_non_ws_or_misc(t, from, end, f.keeps, inline_ws) {
								if t.oom {
									e.no_memory = true
									e.stopped = true
									return
								}
								d.blocked_on = end
								break outer
							}
							if !foster_hold_begin(d, on, f, end, end_node) {
								return
							}
							continue outer
						}
					} else {
						_ = foster_hold
					}
				}

				when .Skips in C {
					if intrinsics.expect(e.mute != 0, false) {
						when !EOF { stream_reclaim_before(t, parent_node, from, end, end_node) }
						descended, ok := stream_skip_element(d, f, end, end_node, !EOF)
						if !ok {
							return
						}
						if descended {
							continue outer
						}
						nxt, has_next, lp := stream_leaf_advance(t, f, parent, parent_node, end, end_node, d.top, EOF)
						if has_next {
							from = nxt
							continue
						}
						if lp {
							break outer
						}
						break
					}
				}

				if from != end {
					shut := stream_emit_content(d, on, parent, from, end, f.prev, f.opening, f.keeps)
					if e.stopped {
						return
					}
					when !EOF { stream_reclaim_before(t, parent_node, from, end, end_node) }
					f.opening = false
					if shut {
						return
					}
					when .Skips in C {
						if intrinsics.expect(e.mute != 0, false) {
							from = end
							continue
						}
					}
				} else if f.opening {
					if !stream_give_open(d, on, parent, end) {
						return
					}
					f.opening = false
					when .Skips in C {
						if intrinsics.expect(e.mute != 0, false) {
							from = end
							continue
						}
					}
				}

				descended, ok := stream_emit_element(d, on, f, parent_node, end, end_node, EOF)
				if !ok {
					return
				}
				if descended {
					continue outer
				}

				// Closed leaf (or skipped closed container) finished: advance immediately to next sibling in `parent`.
				f.prev = true
				f.opening = false
				nxt, has_next, lp := stream_leaf_advance(t, f, parent, parent_node, end, end_node, d.top, EOF)
				if has_next {
					from = nxt
					continue
				}
				if lp {
					break outer
				}
				break
			}
		}

		if e.stopped {
			return
		}
		if !stream_close_frame(d, on, f, parent_node, EOF) {
			return
		}
	}

	when !EOF {
		if !e.stopped && len(t.attrs) >= int(t.attrs_trunc_at) && d.blocked_on == 0 {
			tree_truncate_attrs(t, true)
		}
	}
}
