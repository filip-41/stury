package jsonpath

import "core:strings"
import "stury:lib/query"

// Explicit-stack segment, slice, wildcard, filter, and descendant stepping.

// Delivers an owned value `val` without needing a dedicated leaf `Eval_Frame`.
@(private = "file")
deliver_inline :: proc(m: ^Machine, dest: Query_Dest, owner_idx: int, val: query.Value) {
	switch dest {
	case .Emit:
		if end := fast_emit(m.h, val, "", m.emit, m.emit_data); end != .Done {
			abort_run(m, end)
		}
	case .Exists:
		query.release(m.h, val)
		m.run.frames[owner_idx].sub_bool = true
		unwind_subquery(m, owner_idx)
	case .Count:
		query.release(m.h, val)
		m.run.frames[owner_idx].sub_count += 1
	case .Value:
		owner := &m.run.frames[owner_idx]
		owner.sub_count += 1
		if owner.sub_count == 1 {
			owner.sub_val = val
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
	if kind == .Seg_Step && (!m.want_paths || f.dest != .Emit) && !m.has_steps {
		if key.kind != .Absent {
			query.release(m.h, key)
		}
		segs, dest, owner_idx := f.segs, f.dest, f.owner_idx
		cur := child
		seg_i := next_seg
		for seg_i < len(segs) && is_static_seg(segs[seg_i]) {
			next, ok, hop_end := step_static_once(m.h, cur, segs[seg_i].selectors[0])
			query.release(m.h, cur)
			if hop_end != .Done {
				abort_run(m, hop_end)
				return false
			}
			if !ok {
				return false
			}
			cur = next
			seg_i += 1
		}
		if seg_i >= len(segs) {
			deliver_inline(m, dest, owner_idx, cur)
			return false
		}
		return push_eval_frame(m, {kind = .Seg_Step, segs = segs, seg_idx = seg_i, val = cur, dest = dest, owner_idx = owner_idx, path_mark = len(m.run.path_segs)})
	}

	k := key
	mark := len(m.run.path_segs)
	if m.want_paths && f.dest == .Emit {
		seg := Path_Seg{kind = .Name, key_val = k} if is_obj else Path_Seg{kind = .Index, index = idx}
		if _, err := append(&m.run.path_segs, seg); err != nil {
			if k.kind != .Absent {
				query.release(m.h, k)
			}
			query.release(m.h, child)
			abort_run(m, .Exceeded)
			return false
		}
		if is_obj {
			k = query.ABSENT
		}
	}
	if k.kind != .Absent {
		query.release(m.h, k)
	}
	return push_eval_frame(m, {kind = kind, segs = f.segs, seg_idx = next_seg, val = child, dest = f.dest, owner_idx = f.owner_idx, path_mark = mark})
}

@(private = "file")
open_frame_cursor :: proc(m: ^Machine, f: ^Eval_Frame, next_stage: u8) -> bool {
	cur, st := query.cursor_open(m.h, f.val)
	if m.h.tainted || st != .Ok {
		query.cursor_close(&cur)
		abort_run(m, .Tainted if m.h.tainted else status_to_end(m.h))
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
		abort_run(m, .Tainted if m.h.tainted else status_to_end(m.h))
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
		abort_run(m, .Tainted if m.h.tainted else status_to_end(m.h))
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

@(private = "file")
deliver_node :: proc(m: ^Machine, f: ^Eval_Frame) {
	switch f.dest {
	case .Emit:
		if m.h.tainted || query.value_has_partial(f.val) {
			m.h.tainted = true
			abort_run(m, .Tainted)
			return
		}
		path_str := ""
		if m.want_paths {
			if format_norm_path(&m.run.path_buf, m.run.path_segs[:]) != nil {
				abort_run(m, .Exceeded)
				return
			}
			path_str = strings.to_string(m.run.path_buf)
		}
		val := f.val
		f.val = query.ABSENT
		cont := m.emit(m.emit_data, val, path_str)
		if m.h.tainted {
			abort_run(m, .Tainted)
			return
		}
		if !cont {
			abort_run(m, .Stopped)
			return
		}
		pop_eval_frame(m)
	case .Exists:
		m.run.frames[f.owner_idx].sub_bool = true
		unwind_subquery(m, f.owner_idx)
	case .Count:
		m.run.frames[f.owner_idx].sub_count += 1
		pop_eval_frame(m)
	case .Value:
		owner := &m.run.frames[f.owner_idx]
		owner.sub_count += 1
		if owner.sub_count == 1 {
			owner.sub_val = f.val
			f.val = query.ABSENT
			pop_eval_frame(m)
		} else {
			query.release(m.h, owner.sub_val)
			owner.sub_val = query.ABSENT
			unwind_subquery(m, f.owner_idx)
		}
	}
}

// ---- Segment & Descendant Evaluation ----

@(private)
step_seg :: proc(m: ^Machine, f: ^Eval_Frame) {
	// Collapse consecutive static single-selector `.Name`/`.Index` chains in place when paths are not tracked.
	if f.stage == 0 && f.sel_idx == 0 && (!m.want_paths || f.dest != .Emit) {
		for f.seg_idx < len(f.segs) && is_static_seg(f.segs[f.seg_idx]) {
			if m.has_steps {
				if m.steps_left == 0 && !refill_steps(m) {
					abort_run(m, .Exceeded)
					return
				}
				m.steps_left -= 1
			}
			next, ok, hop_end := step_static_once(m.h, f.val, f.segs[f.seg_idx].selectors[0])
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
		deliver_node(m, f)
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
	if m.h.tainted {
		abort_run(m, .Tainted)
		return
	}

	switch sel.kind {
	case .Name:
		f.sel_idx += 1
		if vtype != .Object {
			return
		}
		child, st := query.member(m.h, f.val, sel.name)
		if check_child_status(m, child, st) {
			push_child_frame(m, f, .Seg_Step, f.seg_idx + 1, child, query.text_borrowed(sel.name), 0, true)
		}
	case .Index:
		f.sel_idx += 1
		if vtype != .Array {
			return
		}
		norm_idx := sel.index
		if sel.index < 0 {
			arr_len := i64(query.length_of(m.h, f.val))
			if m.h.tainted || m.h.err.kind != .None {
				abort_run(m, status_to_end(m.h))
				return
			}
			norm_idx = arr_len + sel.index
			if norm_idx < 0 || norm_idx >= arr_len {
				return
			}
		} else if sel.index > i64(max(int)) {
			return
		}
		child, st := query.element(m.h, f.val, int(norm_idx))
		if check_child_status(m, child, st) {
			push_child_frame(m, f, .Seg_Step, f.seg_idx + 1, child, query.ABSENT, norm_idx, false)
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
		if !m.has_steps && is_simple_bool_expr(sel.filter) {
			hit, eval_ok := eval_simple_bool(m, sel.filter, child)
			if !eval_ok {
				query.release(m.h, child)
				if key.kind != .Absent {
					query.release(m.h, key)
				}
				return
			}
			if hit {
				push_child_frame(m, f, .Seg_Step, f.seg_idx + 1, child, key, idx, vtype == .Object)
			} else {
				query.release(m.h, child)
				if key.kind != .Absent {
					query.release(m.h, key)
				}
			}
			return
		}
		f.pending_child, f.pending_key, f.pending_idx, f.pending_is_obj, f.stage = child, key, idx, vtype == .Object, 3
		push_eval_frame(m, {kind = .Expr, expr = sel.filter, current = query.retain(child), dest = .Exists, owner_idx = -1, path_mark = len(m.run.path_segs)})
	case .Slice:
		if f.stage == 0 {
			step_v := sel.step if sel.has_step else i64(1)
			if step_v == 0 || vtype != .Array {
				f.sel_idx += 1
				return
			}
			n := i64(query.length_of(m.h, f.val))
			if m.h.tainted || m.h.err.kind != .None {
				abort_run(m, status_to_end(m.h))
				return
			}
			raw_start := sel.start if sel.has_start else (i64(0) if step_v >= 0 else n - 1)
			raw_end := sel.end if sel.has_end else (n if step_v >= 0 else -n - 1)
			n_start := raw_start if raw_start >= 0 else n + raw_start
			n_end := raw_end if raw_end >= 0 else n + raw_end
			lo_lim := i64(0) if step_v > 0 else i64(-1)
			hi_lim := n if step_v > 0 else n - 1
			f.slice_i, f.slice_bound, f.slice_step, f.stage = clamp(n_start, lo_lim, hi_lim), clamp(n_end, lo_lim, hi_lim), step_v, 1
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
	if m.h.tainted {
		abort_run(m, .Tainted)
		return
	}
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
		if m.h.tainted {
			if is_obj {
				query.release(m.h, key)
			}
			query.release(m.h, child)
			abort_run(m, .Tainted)
			return
		}
		// No RFC 9535 selector matches a scalar and scalars have no descendants; skip pushing a `.Descend` frame.
		if ct != .Array && ct != .Object {
			if is_obj {
				query.release(m.h, key)
			}
			query.release(m.h, child)
			if m.has_steps {
				if m.steps_left == 0 && !refill_steps(m) {
					abort_run(m, .Exceeded)
					return
				}
				m.steps_left -= 1
			}
			continue
		}
		push_child_frame(m, f, .Descend, f.seg_idx, child, key, idx, is_obj)
		return
	}
}
