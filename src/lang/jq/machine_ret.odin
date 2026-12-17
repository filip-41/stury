package jq

import "base:intrinsics"
import "stury:lib/query"

// What the top frame does with signal `r.sig` from what ran above it.
@(private)
step_ret :: #force_inline proc(m: ^Machine, r: ^Regs, steps: ^int) {
	h := m.h
	f := m.stack.top
	sig := r.sig
	switch f.kind {
	case .Pipe, .If, .Bin_R, .Bin_L, .Neg, .Truth, .Select, .Path, .Update, .Key, .Format, .Reduce, .Foreach_Update:
		drop_frame(m, f)
		pop_frame(m)
	case .Comma:
		p := (^Comma_Frame)(f)
		if sig != .Go {
			env_release(m, p.env)
			query.release(h, p.input)
			path_release(m, p.path)
			pop_frame(m)
			return
		}
		r.n, r.input, r.path, r.env, r.k, r.track = p.n, p.input, p.path, p.env, p.k, p.track
		pop_frame(m)
		r.mode = .Eval
	case .Collect:
		c := (^Collect_Frame)(f)
		arr, k, track := c.arr, c.k, c.track
		pop_frame(m)
		if sig != .Go {
			query.release(h, arr)
			return
		}
		r.v, r.vpath, r.k, r.mode = arr, not_path_marker(m, arr) if track else query.ABSENT, k, .Emit
	case .Tally:
		count, k := (^Count_Frame)(f).left, f.k
		pop_frame(m)
		if sig == .Go {
			r.v, r.k, r.mode = query.int_value(count), k, .Emit
		}
	case .Iter:
		if sig == .Go && intrinsics.expect(steps^ >= 0, false) {
			if steps^ == 0 && !step_refill(m, steps) {
				over_budget(m, r)
				return
			}
			steps^ -= 1
		}
		resume_iter(m, r, (^Iter_Frame)(f))
	case .Range:
		if sig == .Go && intrinsics.expect(steps^ >= 0, false) {
			if steps^ == 0 && !step_refill(m, steps) {
				over_budget(m, r)
				return
			}
			steps^ -= 1
		}
		resume_range(m, r, (^Range_Frame)(f))
	case .Step:
		p := (^Step_Frame)(f)
		query.release(h, p.key)
		query.release(h, p.from)
		query.release(h, p.to)
		pop_frame(m)
	case .Alt:
		p := (^Input_Frame)(f)
		if sig != .Go || p.got {
			drop_frame(m, f)
			pop_frame(m)
			return
		}
		r.n, r.input, r.path, r.env, r.k, r.track = p.n.b, p.input, p.path, p.env, p.k, p.track
		pop_frame(m)
		r.mode = .Eval
	case .Try:
		resume_try(m, r, (^Input_Frame)(f))
	case .Out:
		o := (^Input_Frame)(f)
		if sig == .Fail && m.through == nil {
			m.through = o.owner
		}
		pop_frame(m)
	case .Label:
		label_id := (^Input_Frame)(f).i
		pop_frame(m)
		if sig == .Fail && is_label_break(h, label_id) {
			query.clear_error(h)
			r.sig = .Go
		}
	case .Limit:
		pop_frame(m)
		if sig == .Break && m.brk == f {
			r.sig = .Go
		}
	case .Skip, .Arg:
		pop_frame(m)
	case .Origin:
		of := (^Origin_Frame)(f)
		query.release(h, m.origin)
		m.origin = of.prev
		pop_frame(m)
	case .Gen:
		if sig == .Go && intrinsics.expect(steps^ >= 0, false) {
			if steps^ == 0 && !step_refill(m, steps) {
				over_budget(m, r)
				return
			}
			steps^ -= 1
		}
		resume_gen(m, r, f)
	case .Css:
		if sig == .Go && intrinsics.expect(steps^ >= 0, false) {
			if steps^ == 0 && !step_refill(m, steps) {
				over_budget(m, r)
				return
			}
			steps^ -= 1
		}
		resume_css(m, r, (^Css_Frame)(f))
	case .Embed:
		if sig == .Go && intrinsics.expect(steps^ >= 0, false) {
			if steps^ == 0 && !step_refill(m, steps) {
				over_budget(m, r)
				return
			}
			steps^ -= 1
		}
		resume_embed(m, r, (^Embed_Frame)(f))
	case .Cut:
		c := (^Input_Frame)(f)
		target := c.owner
		pop_frame(m)
		if sig == .Go {
			m.brk = target
			r.sig = .Break
		}
	case .Isempty:
		k, track := f.k, f.track
		pop_frame(m)
		if sig == .Go || sig == .Break && m.brk == f {
			v := query.bool_value(sig == .Go)
			r.v, r.vpath, r.k, r.mode = v, not_path_marker(m, v) if track else query.ABSENT, k, .Emit
		}
	case .Bind:
		resume_bind(m, r, (^Input_Frame)(f))
	case .Alternative:
		resume_alternative(m, r, (^Input_Frame)(f))
	case .Destruct:
		drop_destruct(m, (^Destruct_Frame)(f))
		pop_frame(m)
	case .Reduce_Update:
		pop_frame(m)
	case .Foreach:
		resume_fold(m, r, (^Input_Frame)(f))
	case .Args:
		drop_args(m, (^Args_Frame)(f))
		pop_frame(m)
	case .Update_Each:
		if steps^ >= 0 {
			m.steps = steps^
		}
		resume_update_each(m, r, (^Update_Frame)(f))
		if steps^ >= 0 {
			steps^ = m.steps
		}
	case .Last:
		p := (^Input_Frame)(f)
		v, vp, got, k := p.v, p.vpath, p.got, p.k
		pop_frame(m)
		if sig == .Go && got {
			r.v, r.vpath, r.k, r.mode = v, vp, k, .Emit
		} else {
			query.release(h, v)
			path_release(m, vp)
		}
	case .Windows:
		drop_windows_frame(m, (^Window_Frame)(f))
		pop_frame(m)
	case .Moving_Avg:
		drop_moving_avg_frame(m, (^Moving_Avg_Frame)(f))
		pop_frame(m)
	case .Deltas:
		drop_deltas_frame(m, (^Delta_Frame)(f))
		pop_frame(m)
	case .Join_Emit:
		resume_join_emit(m, r, (^Join_Emit_Frame)(f), steps)
	case .Tostream:
		if sig == .Go && intrinsics.expect(steps^ >= 0, false) {
			if steps^ == 0 && !step_refill(m, steps) {
				over_budget(m, r)
				return
			}
			steps^ -= 1
		}
		resume_tostream(m, r, (^Tostream_Frame)(f), steps)
	}
}

// Gives up what frame `f` owns, as it is popped with nothing taken out of it.
@(private)
drop_frame :: proc(m: ^Machine, f: ^Frame) {
	h := m.h
	#partial switch f.kind {
	case .Comma:
		p := (^Comma_Frame)(f)
		env_release(m, p.env)
		query.release(h, p.input)
		path_release(m, p.path)
	case .Pipe, .If, .Bin_R, .Bin_L, .Truth, .Neg, .Format, .Key, .Alt, .Try, .Bind, .Alternative, .Reduce, .Foreach,
	     .Foreach_Update, .Reduce_Update, .Path, .Last, .Select, .Update:
		p := (^Input_Frame)(f)
		env_release(m, p.env)
		query.release(h, p.input)
		path_release(m, p.path)
		query.release(h, p.v)
		path_release(m, p.vpath)
	case .Collect:
		query.release(h, (^Collect_Frame)(f).arr)
	case .Destruct:
		drop_destruct(m, (^Destruct_Frame)(f))
	case .Css:
		drop_css(m, (^Css_Frame)(f))
	case .Embed:
		drop_embed(m, (^Embed_Frame)(f))
	case .Origin:
		of := (^Origin_Frame)(f)
		query.release(h, of.prev)
	case .Windows:
		drop_windows_frame(m, (^Window_Frame)(f))
	case .Moving_Avg:
		drop_moving_avg_frame(m, (^Moving_Avg_Frame)(f))
	case .Deltas:
		drop_deltas_frame(m, (^Delta_Frame)(f))
	case .Join_Emit:
		drop_join_emit(m, (^Join_Emit_Frame)(f))
	case .Tostream:
		drop_tostream(m, (^Tostream_Frame)(f))
	}
}

@(private = "file")
is_label_break :: proc(h: ^query.Heap, id: int) -> bool {
	if h.err.kind != .Raised || h.err.detail != "" {
		return false
	}
	v := h.err.a
	if v.kind == .Object {
		es := query.entries_of(v)
		if len(es) != 1 || query.text_of(es[0].key) != "__jq" {
			return false
		}
		n, ok := query.as_i64(es[0].value)
		return ok && n == i64(id)
	}
	if query.type_of(v) != .Object || query.length_of(h, v) != 1 {
		return false
	}
	saved := query.take_error(h)
	mv, s := query.member(h, saved.a, "__jq")
	if s != .Ok || mv.kind == .Absent {
		query.clear_error(h)
		h.err = saved
		return false
	}
	n, ok := query.as_i64(mv)
	query.release(h, mv)
	h.err = saved
	return ok && n == i64(id)
}
