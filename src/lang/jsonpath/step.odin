package jsonpath

import "core:strings"
import "stury:lib/query"

// Explicit-stack segment, slice, wildcard, filter, and descendant stepping.

// Delivers an owned `val` to `dest` (`Emit`, `Exists`, `Count`, or `Value`), popping the top frame when `pop_top` is true.
@(private = "file")
deliver_value :: proc(m: ^Machine, dest: Query_Dest, owner_idx: int, val: query.Value, path_str: string, pop_top: bool) {
	switch dest {
	case .Emit:
		if end := fast_emit(m.h, val, path_str, m.emit, m.emit_data, m.run.allow_partial_output); end != .Done {
			abort_run(m, end)
			return
		}
		if pop_top {
			pop_eval_frame(m)
		}
	case .Exists:
		query.release(m.h, val)
		m.run.frames[owner_idx].sub_bool = true
		unwind_subquery(m, owner_idx)
	case .Count:
		query.release(m.h, val)
		m.run.frames[owner_idx].sub_count += 1
		if pop_top {
			pop_eval_frame(m)
		}
	case .Value:
		owner := &m.run.frames[owner_idx]
		owner.sub_count += 1
		if owner.sub_count == 1 {
			owner.sub_val = val
			if pop_top {
				pop_eval_frame(m)
			}
		} else {
			query.release(m.h, val)
			query.release(m.h, owner.sub_val)
			owner.sub_val = query.ABSENT
			unwind_subquery(m, owner_idx)
		}
	}
}

// Records optional path step (taking `key` if `is_obj`) and pushes the next `.Seg_Step` or `.Descend` frame (taking `child`).
// Returns true if a new frame was pushed onto `m.run.frames`.
@(private = "file")
push_child_frame :: proc(m: ^Machine, f: ^Eval_Frame, kind: Eval_Frame_Kind, next_seg: int, child, key: query.Value, idx: i64, is_obj: bool) -> bool {
	if kind == .Seg_Step && (!m.want_paths || f.dest != .Emit) && !m.steps.active {
		query.release(m.h, key)
		segs, dest, owner_idx := f.segs, f.dest, f.owner_idx
		end_seg := next_seg
		for end_seg < len(segs) && is_static_seg(segs[end_seg]) {
			end_seg += 1
		}
		cur := child
		if end_seg > next_seg {
			found: bool
			hop_end: query.Run_End
			cur, found, hop_end = eval_static_chain(m.h, child, segs[next_seg:end_seg], true, nil, false)
			if hop_end != .Done {
				abort_run(m, hop_end)
				return false
			}
			if !found {
				return false
			}
		}
		if end_seg >= len(segs) {
			deliver_value(m, dest, owner_idx, cur, "", false)
			return false
		}
		return push_eval_frame(m, {kind = .Seg_Step, segs = segs, seg_idx = end_seg, val = cur, dest = dest, owner_idx = owner_idx, path_mark = len(m.run.path_segs)})
	}

	k := key
	mark := len(m.run.path_segs)
	if m.want_paths && f.dest == .Emit {
		seg := Path_Seg{kind = .Name, key_val = k} if is_obj else Path_Seg{kind = .Index, index = idx}
		if _, err := append(&m.run.path_segs, seg); err != nil {
			query.release(m.h, k)
			query.release(m.h, child)
			abort_run(m, .Exceeded)
			return false
		}
		if is_obj {
			k = query.ABSENT
		}
	}
	query.release(m.h, k)
	return push_eval_frame(m, {kind = kind, segs = f.segs, seg_idx = next_seg, val = child, dest = f.dest, owner_idx = f.owner_idx, path_mark = mark})
}

@(private = "file")
open_frame_cursor :: proc(m: ^Machine, f: ^Eval_Frame, next_stage: u8) -> bool {
	cur, st := query.cursor_open(m.h, f.val)
	if m.h.tainted || st != .Ok {
		query.cursor_close(&cur)
		abort_run(m, status_to_end(m.h))
		return false
	}
	f.cursor, f.cursor_open, f.cursor_idx, f.stage = cur, true, 0, next_stage
	return true
}

@(private = "file")
next_cursor_item :: proc(m: ^Machine, f: ^Eval_Frame) -> (key, child: query.Value, idx: i64, more, ok: bool) {
	st: query.Status
	key, child, more, st = query.cursor_next(m.h, &f.cursor)
	if m.h.tainted || st != .Ok {
		query.release(m.h, key)
		query.release(m.h, child)
		abort_run(m, status_to_end(m.h))
		return query.ABSENT, query.ABSENT, 0, false, false
	}
	if more {
		idx = f.cursor_idx
		f.cursor_idx += 1
	}
	return key, child, idx, more, true
}

@(private = "file")
check_child_status :: proc(m: ^Machine, child: query.Value, st: query.Status) -> bool {
	if m.h.tainted || st != .Ok {
		query.release(m.h, child)
		abort_run(m, status_to_end(m.h))
		return false
	}
	return child.kind != .Absent
}

@(private = "file")
unwind_subquery :: proc(m: ^Machine, owner_idx: int) {
	for len(m.run.frames) - 1 > owner_idx {
		pop_eval_frame(m)
	}
}

// ---- Segment and descendant evaluation

@(private)
step_seg :: proc(m: ^Machine, f: ^Eval_Frame) {
	// Collapse consecutive static single-selector `.Name`/`.Index` chains in place when paths are not tracked.
	if f.stage == 0 && f.sel_idx == 0 && (!m.want_paths || f.dest != .Emit) {
		for f.seg_idx < len(f.segs) && is_static_seg(f.segs[f.seg_idx]) {
			if query.step_budget_take(&m.steps) != .Ok {
				abort_run(m, .Exceeded)
				return
			}
			next, _, ok, hop_end := step_static_once(m.h, f.val, f.segs[f.seg_idx].selectors[0])
			query.release(m.h, f.val)
			f.val = query.ABSENT
			if hop_end != .Done {
				abort_run(m, hop_end)
				return
			}
			if !ok {
				pop_eval_frame(m)
				return
			}
			f.val = next
			f.seg_idx += 1
		}
	}

	if f.seg_idx >= len(f.segs) {
		path_str := ""
		if m.want_paths && f.dest == .Emit {
			if format_norm_path(&m.run.path_buf, m.run.path_segs[:]) != nil {
				abort_run(m, .Exceeded)
				return
			}
			path_str = strings.to_string(m.run.path_buf)
		}
		val := f.val
		f.val = query.ABSENT
		deliver_value(m, f.dest, f.owner_idx, val, path_str, true)
		return
	}
	seg := f.segs[f.seg_idx]
	if seg.kind == .Descendant && !f.is_desc_inner {
		f.kind, f.stage = .Descend, 0
		return
	}
	if f.stage == 3 {
		child, key, idx, is_obj := f.pending_child, f.pending_key, f.pending_idx, f.pending_is_obj
		f.pending_child, f.pending_key, f.stage = query.ABSENT, query.ABSENT, 1
		if m.res_bool {
			push_child_frame(m, f, .Seg_Step, f.seg_idx + 1, child, key, idx, is_obj)
		} else {
			query.release(m.h, child)
			query.release(m.h, key)
		}
		return
	}
	if f.sel_idx >= len(seg.selectors) {
		pop_eval_frame(m)
		return
	}

	sel := seg.selectors[f.sel_idx]
	vtype := query.type_of(f.val)

	switch sel.kind {
	case .Name, .Index:
		f.sel_idx += 1
		child, norm_idx, found, hop_end := step_static_once(m.h, f.val, sel)
		if hop_end != .Done {
			abort_run(m, hop_end)
			return
		}
		if found {
			is_obj := sel.kind == .Name
			key := query.text_borrowed(sel.name) if is_obj else query.ABSENT
			push_child_frame(m, f, .Seg_Step, f.seg_idx + 1, child, key, norm_idx, is_obj)
		}
	case .Wildcard, .Filter:
		if f.stage == 0 {
			if vtype != .Array && vtype != .Object {
				f.sel_idx += 1
				return
			}
			if !open_frame_cursor(m, f, 1) {
				return
			}
		}
		key, child, idx, more, ok := next_cursor_item(m, f)
		if !ok {
			return
		}
		if !more {
			query.cursor_close(&f.cursor)
			f.cursor_open, f.stage = false, 0
			f.sel_idx += 1
			return
		}
		if sel.kind == .Wildcard {
			push_child_frame(m, f, .Seg_Step, f.seg_idx + 1, child, key, idx, vtype == .Object)
			return
		}
		if !m.steps.active && is_simple_bool_expr(sel.filter) {
			hit, eval_ok := eval_simple_bool(m, sel.filter, child)
			if eval_ok && hit {
				push_child_frame(m, f, .Seg_Step, f.seg_idx + 1, child, key, idx, vtype == .Object)
			} else {
				query.release(m.h, child)
				query.release(m.h, key)
			}
			return
		}
		f.pending_child, f.pending_key, f.pending_idx, f.pending_is_obj, f.stage = child, key, idx, vtype == .Object, 3
		push_eval_frame(m, {kind = .Expr, expr = sel.filter, current = query.retain(child), dest = .Exists})
	case .Slice:
		if f.stage == 0 {
			if sel.step == 0 || vtype != .Array {
				f.sel_idx += 1
				return
			}
			n := i64(query.length_of(m.h, f.val))
			if m.h.tainted || m.h.err.kind != .None {
				abort_run(m, status_to_end(m.h))
				return
			}
			f.slice_i, f.slice_bound = slice_bounds(sel, n)
			f.slice_step, f.stage = sel.step, 1
		}
		if (f.slice_i >= f.slice_bound) if f.slice_step > 0 else (f.slice_i <= f.slice_bound) {
			f.stage = 0
			f.sel_idx += 1
			return
		}
		idx := f.slice_i
		f.slice_i += f.slice_step
		child, st := query.element(m.h, f.val, int(idx))
		if check_child_status(m, child, st) {
			push_child_frame(m, f, .Seg_Step, f.seg_idx + 1, child, query.ABSENT, idx, false)
		}
	}
}

@(private)
step_descend :: proc(m: ^Machine, f: ^Eval_Frame) {
	vtype := query.type_of(f.val)
	if f.stage == 0 {
		if vtype != .Array && vtype != .Object {
			pop_eval_frame(m)
			return
		}
		f.stage = 1
		seg := f.segs[f.seg_idx]
		if len(seg.selectors) == 1 && seg.selectors[0].kind == .Name {
			if vtype == .Object {
				sel := seg.selectors[0]
				child, st := query.member(m.h, f.val, sel.name)
				if check_child_status(m, child, st) {
					if push_child_frame(m, f, .Seg_Step, f.seg_idx + 1, child, query.text_borrowed(sel.name), 0, true) || m.abort {
						return
					}
					// Inline delivery may have unwound a subquery (e.g. `.Exists`), invalidating `f`.
					if len(m.run.frames) == 0 || &m.run.frames[len(m.run.frames) - 1] != f {
						return
					}
				} else if m.abort {
					return
				}
			}
			// Fall through directly to open the descent cursor.
		} else {
			push_eval_frame(m, {kind = .Seg_Step, segs = f.segs, seg_idx = f.seg_idx, val = query.retain(f.val), dest = f.dest, owner_idx = f.owner_idx, path_mark = len(m.run.path_segs), is_desc_inner = true})
			return
		}
	}
	if f.stage == 1 {
		if !open_frame_cursor(m, f, 2) {
			return
		}
	}
	is_obj := vtype == .Object
	for {
		key, child, idx, more, ok := next_cursor_item(m, f)
		if !ok {
			return
		}
		if !more {
			pop_eval_frame(m)
			return
		}
		ct := query.type_of(child)
		// No RFC 9535 selector matches a scalar and scalars have no descendants; skip pushing a `.Descend` frame.
		if ct != .Array && ct != .Object {
			query.release(m.h, key)
			query.release(m.h, child)
			if query.step_budget_take(&m.steps) != .Ok {
				abort_run(m, .Exceeded)
				return
			}
			continue
		}
		push_child_frame(m, f, .Descend, f.seg_idx, child, key, idx, is_obj)
		return
	}
}
