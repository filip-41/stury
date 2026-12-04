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
	blocked:          bool,
}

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
	d.sf.frames[0] = Stream_Frame{parent = d.top, opening = true}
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

// Emits an already-finished `Html_Tree` in a single EOF pass (used by `pieces.odin` and reference builds).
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
	defer delete(d.e.run)
	defer if d.sf.frames_heap {
		runtime.mem_free_with_size(raw_data(d.sf.frames), len(d.sf.frames) * size_of(Stream_Frame), t.ctx.allocator)
	}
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
	defer delete(d.e.run)
	defer if d.sf.frames_heap {
		runtime.mem_free_with_size(raw_data(d.sf.frames), len(d.sf.frames) * size_of(Stream_Frame), allocator)
	}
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

	_, tok_err, _ := tokenize(src, &tree, on_token, start, from = from, in_foreign = tree.in_foreign, allocator = allocator, ctx = &tree.ctx)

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
		blocked, _ := elem_barrier_state(t, d.blocked_on, bn, CAN_SPLICE && !d.has_hold, d.e.mute != 0, false)
		if blocked {
			return false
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
	d.blocked = false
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

		from: u32
		need_scan := true
		if f.prev_child != 0 {
			prev_node := tree_node(t, f.prev_child)
			nxt := prev_node.next
			if nxt == 0 {
				when !EOF {
					if still_open(t, parent, top, parent_node) {
						break outer
					}
				}
				need_scan = false
			} else {
				when !EOF {
					parent_node.first = nxt
					tree_node(t, nxt).prev = 0
					reclaim_elem_slot(t, f.prev_child, prev_node)
				}
				f.prev_child = 0
				from = nxt
			}
		} else {
			from = parent_node.first
		}

		// Tight sibling loop inside `parent`; `break` closes `parent`, `continue outer` descends, `break outer` pauses.
		if need_scan {
			for !e.stopped {
				end := from
				end_node: ^Tree_Node
				for end != 0 {
					en := tree_node(t, end)
					if en.kind == .Element {
						end_node = en
						break
					}
					end = en.next
				}

				if end == 0 {
					when !EOF {
						if still_open(t, parent, top, parent_node) {
							break outer
						}
					}
					when .Skips in C {
						if intrinsics.expect(e.mute != 0, false) {
							when !EOF {
								if from != 0 {
									reclaim_range(t, from, 0)
									parent_node.first = 0
									parent_node.last = 0
								}
							}
							break
						}
					}
					shut := stream_emit_content(d, on, parent, from, 0, f.prev, f.opening)
					if e.stopped {
						return
					}
					when !EOF {
						if from != 0 {
							reclaim_range(t, from, 0)
							parent_node.first = 0
							parent_node.last = 0
						}
					}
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
					blocked, foster_hold := elem_barrier(t, end, end_node, CAN_SPLICE && !d.has_hold, muted, root_prec)
					if intrinsics.expect(blocked, false) {
						d.blocked = true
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
					} else {
						_ = foster_hold
					}
				}

				when .Skips in C {
					if intrinsics.expect(e.mute != 0, false) {
						when !EOF {
							if from != end {
								reclaim_range(t, from, end)
								parent_node.first = end
								end_node.prev = 0
							}
						}
						descended, ok := stream_skip_element(d, f, end, end_node, !EOF)
						if !ok {
							return
						}
						if descended {
							continue outer
						}
						nxt := end_node.next
						if nxt != 0 {
							when !EOF {
								parent_node.first = nxt
								tree_node(t, nxt).prev = 0
								reclaim_elem_slot(t, end, end_node)
							}
							from = nxt
							continue
						}
						f.prev_child = end
						when !EOF {
							if still_open(t, parent, top, parent_node) {
								break outer
							}
						}
						break
					}
				}

				if from != end {
					shut := stream_emit_content(d, on, parent, from, end, f.prev, f.opening)
					if e.stopped {
						return
					}
					when !EOF {
						reclaim_range(t, from, end)
						parent_node.first = end
						end_node.prev = 0
					}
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
				nxt := end_node.next
				if nxt != 0 {
					when !EOF {
						parent_node.first = nxt
						tree_node(t, nxt).prev = 0
						reclaim_elem_slot(t, end, end_node)
					}
					from = nxt
					continue
				}
				f.prev_child = end
				when !EOF {
					if still_open(t, parent, top, parent_node) {
						break outer
					}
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
		if !e.stopped && len(t.attrs) >= int(t.attrs_trunc_at) && !d.blocked {
			tree_truncate_attrs(t, true)
		}
	}
}

@(private = "file")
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

@(private = "file", cold)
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
	if !stream_frame_push(&d.sf, Stream_Frame{parent = n, opening = false}, t.ctx.allocator) {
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
				_ = late_attrs_note_open(d.late, parent, val)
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
	prev, opening: bool,
) -> (shut: bool) {
	EMITS_FACTS :: H != Find_Hook && H != hook.No_Hooks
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
	last_text := u32(0)
	for k := from; k != end; k = tree_node(t, k).next {
		if tree_node(t, k).kind == .Text {
			if has_char(t, k) {
				last_text = k
			} else if intrinsics.expect(t.oom, false) {
				e.no_memory = true
				e.hi = tree_node(t, k).lo
				e.stopped = true
				return true
			}
		}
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
					if has_char(t, k) {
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
				n_hi := node_hi(n)
				nm := node_name(n)
				if give_fact(e, on, .Plain, role, n.lo, n_hi - n.lo, markers(n.lo, n_hi, nm.lo, nm.lo + u64(nm.n))) == .Stop {
					return true
				}
				if has_newline(t.src[n.lo:n_hi]) {
					next_line = true
				}
			case .Instruction:
				foot := end == 0 && seen && !opening
				role := tape.Role.Instruction_Foot if foot else .Instruction
				data := t.pieces[n.a].span
				n_hi := node_hi(n)
				nm := node_name(n)
				body_end := data.lo + u64(data.n) if data.n > 0 else nm.lo + u64(nm.n)
				if give_fact(e, on, .Plain, role, n.lo, n_hi - n.lo, markers(n.lo, n_hi, nm.lo, body_end)) == .Stop {
					return true
				}
			case .Doctype:
				if give_fact(e, on, .Plain, .Doctype, n.lo, node_hi(n) - n.lo) == .Stop {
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
	EMITS_FACTS :: H != Find_Hook && H != hook.No_Hooks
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
				if !has_xmlns && a.name.n == 5 && string(t.src[a.name.lo:][:5]) == "xmlns" {
					has_xmlns = true
				}
				tok, aok := attribute_token_of(t.src, node.ns, a)
				if !aok {
					e.fault_at = a.name.lo
					e.wide = true
					e.stopped = true
					return false
				}
				if give_fact(e, on, tok.kind, tok.role, tok.lo, u64(tok.n), tok.spelling) == .Stop {
					return false
				}
			}
		}
		emitted_ns := false
		if at_root || node.ns != parent_ns || has_xmlns || name_has_colon(t, node) {
			emitted_ns = true
			if give_fact(e, on, .Plain, .Namespace, node.lo, 0, u16(node.ns)) == .Stop {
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
				if !stream_frame_push(&d.sf, Stream_Frame{parent = n, opening = false}, t.ctx.allocator) {
					e.no_memory = true
					e.hi = node.lo
					e.stopped = true
					return false, false
				}
				return true, true
			}
		}
		if !stream_frame_push(&d.sf, Stream_Frame{parent = n, opening = true}, t.ctx.allocator) {
			e.no_memory = true
			e.hi = node.lo
			e.stopped = true
			return false, false
		}
		return true, true
	}

	// Leaf element (guaranteed closed by `elem_barrier`).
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

@(private = "file", cold)
stream_emit_leaf_multi :: #force_no_inline proc(
	d: ^Stream_Driver($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	n: u32,
	node: ^Tree_Node,
	reclaim: bool,
) -> bool {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	EMITS_FACTS :: H != Find_Hook && H != hook.No_Hooks
	t := d.t
	e := &d.e
	when EMITS_FACTS {
		for c := node.first; c != 0; c = tree_node(t, c).next {
			child := tree_node(t, c)
			#partial switch child.kind {
			case .Comment:
				c_hi := node_hi(child)
				cn := node_name(child)
				if give_fact(e, on, .Plain, .Comment_Foot, child.lo, c_hi - child.lo, markers(child.lo, c_hi, cn.lo, cn.lo + u64(cn.n))) == .Stop {
					return false
				}
			case .Instruction:
				data := t.pieces[child.a].span
				c_hi := node_hi(child)
				cn := node_name(child)
				body_end := data.lo + u64(data.n) if data.n > 0 else cn.lo + u64(cn.n)
				if give_fact(e, on, .Plain, .Instruction_Foot, child.lo, c_hi - child.lo, markers(child.lo, c_hi, cn.lo, body_end)) == .Stop {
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
