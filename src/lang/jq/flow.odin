package jq

import "base:intrinsics"
import "core:math"
import "stury:lib/query"

// The machine's handling of steps, iteration, ranges, try, bindings, folds and operators.

// A path step's target and its key or bounds, which run on the step's input before the target.
@(private)
Step_Frame :: struct {
	using frame: Frame,
	n:           ^Node,
	key:         query.Value,
	from, to:    query.Value,
}

@(private)
eval_step :: proc(m: ^Machine, r: ^Regs) {
	h := m.h
	n := r.n
	if n.kind == .Index && .Native not_in n.b.flags || n.kind == .Slice && !native_bound(n.b) {
		key_frame(m, r, n, n.b, 0, query.ABSENT)
		return
	}
	key, from, to: query.Value
	s := query.Status.Ok
	found := true
	#partial switch n.kind {
	case .Index:
		key, found, s = eval_native(m, n.b, query.retain(r.input), r.env)
	case .Slice:
		from, found, s = bound_value(m, n.b, r.input, r.env)
		if s == .Ok && found && !native_bound(n.c) {
			key_frame(m, r, n, n.c, 1, from)
			return
		}
		if s == .Ok && found {
			to, found, s = bound_value(m, n.c, r.input, r.env)
		}
	}
	if s != .Ok || !found {
		query.release(h, key)
		query.release(h, from)
		finish(m, r, fail_status(s))
		return
	}
	step_on_target(m, r, n, key, from, to)
}

@(private)
native_bound :: #force_inline proc(b: ^Node) -> bool {
	return b == nil || .Native in b.flags
}

@(private)
bound_value :: proc(m: ^Machine, b: ^Node, input: query.Value, env: ^Env) -> (res: query.Value, found: bool, status: query.Status) {
	if b == nil {
		return query.NULL, true, .Ok
	}
	return eval_native(m, b, query.retain(input), env)
}

// Runs `b`, key `stage` of step `n` (0 an index or a slice's start, 1 its end), into a `Key` frame holding `before`.
@(private)
key_frame :: proc(m: ^Machine, r: ^Regs, n, b: ^Node, stage: int, before: query.Value) {
	f := push_or_fail(m, r, Input_Frame, .Key)
	if f == nil {
		query.release(m.h, before)
		return
	}
	f.n, f.env, f.input, f.path, f.i, f.v = n, env_retain(r.env), query.retain(r.input), query.retain(r.path), stage, before
	query.release(m.h, r.path)
	r.n, r.k, r.track, r.path = b, f, false, query.ABSENT
}

@(private)
emit_key :: proc(m: ^Machine, r: ^Regs, f: ^Input_Frame) {
	h := m.h
	query.release(h, r.vpath)
	x := r.v
	r.v, r.vpath = query.ABSENT, query.ABSENT
	n := f.n
	r.input, r.path, r.env, r.k, r.track, r.mode = query.retain(f.input), query.retain(f.path), env_retain(f.env), f.k, f.track, .Eval
	if n.kind == .Index {
		step_on_target(m, r, n, x, query.ABSENT, query.ABSENT)
		return
	}
	if f.i == 1 {
		step_on_target(m, r, n, query.ABSENT, query.retain(f.v), x)
		return
	}
	if !native_bound(n.c) {
		key_frame(m, r, n, n.c, 1, x)
		return
	}
	to, found, s := bound_value(m, n.c, r.input, r.env)
	if s != .Ok || !found {
		query.release(h, x)
		finish(m, r, fail_status(s))
		return
	}
	step_on_target(m, r, n, query.ABSENT, x, to)
}

// Runs step `n` with its key and bounds, which it takes, on its target.
@(private)
step_on_target :: proc(m: ^Machine, r: ^Regs, n: ^Node, key, from, to: query.Value) {
	if n.a.kind == .Identity {
		step_apply(m, r, n, r.input, r.path, key, from, to)
		r.input, r.path = query.ABSENT, query.ABSENT
		query.release(m.h, key)
		query.release(m.h, from)
		query.release(m.h, to)
		return
	}
	f, s := push(m, Step_Frame, .Step, r.k)
	if s != .Ok {
		query.release(m.h, key)
		query.release(m.h, from)
		query.release(m.h, to)
		finish(m, r, .Fail)
		return
	}
	f.track, f.n, f.key, f.from, f.to = r.track, n, key, from, to
	r.n, r.k, r.mode = n.a, f, .Eval
}

// Step `n` applied to target `t` at path `tpath`, both taken: an output, an iteration, or none.
@(private)
step_apply :: proc(m: ^Machine, r: ^Regs, n: ^Node, t, tpath: query.Value, key, from, to: query.Value) {
	h := m.h
	env_release(m, r.env)
	r.env = nil
	if r.track {
		if !is_path(tpath) || path_ends_in_fact(h, tpath) {
			s := invalid_step(m, n, t, tpath, key) if !is_path(tpath) else query.fail_fact_msg(h, "A comment step must be the last step of a path")
			query.release(h, t)
			query.release(h, tpath)
			r.sig, r.mode = fail_status(s), .Ret
			return
		}
	}
	if n.kind == .Iterate {
		iterate(m, r, n, t, tpath)
		return
	}
	defer {
		query.release(h, t)
		query.release(h, tpath)
	}
	v, found, s := apply_step(m, n, t, key, from, to)
	if s != .Ok || !found {
		r.sig, r.mode = fail_status(s), .Ret
		return
	}
	if r.track {
		step_key := n.value if n.kind == .Field else key
		if n.kind == .Slice {
			ks: query.Status
			step_key, ks = slice_key(m, from, to)
			if ks != .Ok {
				query.release(h, v)
				r.sig, r.mode = .Fail, .Ret
				return
			}
		}
		p, ps := path_append(m, tpath, step_key)
		if n.kind == .Slice {
			query.release(h, step_key)
		}
		if ps != .Ok {
			query.release(h, v)
			r.sig, r.mode = .Fail, .Ret
			return
		}
		r.vpath = p
	}
	r.v, r.mode = v, .Emit
}

// The key a slice's path holds: `{"start": from, "end": to}`.
@(private)
slice_key :: proc(m: ^Machine, from, to: query.Value) -> (res: query.Value, status: query.Status) {
	o := query.make_object(m.h, 2) or_return
	defer if status != .Ok {
		query.release(m.h, o)
	}
	query.object_put_fresh(m.h, &o, query.text_borrowed("start"), query.retain(from) if from.kind != .Absent else query.NULL) or_return
	query.object_put_fresh(m.h, &o, query.text_borrowed("end"), query.retain(to) if to.kind != .Absent else query.NULL) or_return
	return o, .Ok
}

// jq's error for a step on what a path expression made that is no path.
@(private)
invalid_step :: proc(m: ^Machine, n: ^Node, t, tpath, key: query.Value) -> query.Status {
	result := tpath
	result.mark = 0
	if n.kind == .Iterate {
		return raise_taken(m.h, path_error(m, "Invalid path expression near attempt to iterate through ", result, 30))
	}
	return raise_taken(m.h, step_path_error(m, result, n.value if n.kind == .Field else key))
}

// `.[]` of `t`, taken: its first child given now, the rest from an `Iter` frame.
@(private)
iterate :: proc(m: ^Machine, r: ^Regs, n: ^Node, t, tpath: query.Value) {
	h := m.h
	tt := query.type_of(t)
	if tt != .Array && tt != .Object {
		s := query.Status.Ok if .Opt in n.flags else query.fail(h, .Types, .Iterate, t)
		query.release(h, t)
		query.release(h, tpath)
		r.sig, r.mode = fail_status(s), .Ret
		return
	}
	count := -1
	if t.kind != .Node || (^query.Doc_Block)(t.p).doc.partial == nil {
		count = query.length_of(h, t)
		if count == 0 {
			query.release(h, t)
			query.release(h, tpath)
			r.sig, r.mode = .Go, .Ret
			return
		}
	}
	f, s := push(m, Iter_Frame, .Iter, r.k)
	if s != .Ok {
		query.release(h, t)
		query.release(h, tpath)
		r.sig, r.mode = .Fail, .Ret
		return
	}
	f.track, f.of, f.path, f.left = r.track, t, tpath, count
	c, cs := query.cursor_open(h, t)
	if cs != .Ok {
		drop_iter(m, f)
		pop_frame(m)
		r.sig, r.mode = .Fail, .Ret
		return
	}
	f.c = c
	next_child(m, r, f)
}

// The next child of iteration `f`, given to its `k`, the frame popped before its last.
@(private)
next_child :: proc(m: ^Machine, r: ^Regs, f: ^Iter_Frame) {
	h := m.h
	key, v, more, s := query.cursor_next(h, &f.c)
	if s != .Ok || !more {
		drop_iter(m, f)
		pop_frame(m)
		r.sig, r.mode = fail_status(s), .Ret
		return
	}
	k := f.k
	r.vpath = query.ABSENT
	if f.track {
		p, ps := path_append(m, f.path, key if key.kind != .Absent else query.int_value(f.i))
		if ps != .Ok {
			query.release(h, key)
			query.release(h, v)
			drop_iter(m, f)
			pop_frame(m)
			r.sig, r.mode = .Fail, .Ret
			return
		}
		r.vpath = p
	}
	query.release(h, key)
	f.i += 1
	if f.left > 0 {
		f.left -= 1
		if f.left == 0 {
			drop_iter(m, f)
			pop_frame(m)
		}
	}
	r.v, r.k, r.mode = v, k, .Emit
}

@(private)
drop_iter :: proc(m: ^Machine, f: ^Iter_Frame) {
	query.cursor_close(&f.c)
	query.release(m.h, f.of)
	query.release(m.h, f.path)
	f.of, f.path = query.ABSENT, query.ABSENT
}

@(private)
resume_iter :: proc(m: ^Machine, r: ^Regs, f: ^Iter_Frame) {
	if r.sig != .Go {
		drop_iter(m, f)
		pop_frame(m)
		return
	}
	next_child(m, r, f)
}

@(private)
resume_range :: proc(m: ^Machine, r: ^Regs, f: ^Range_Frame) {
	h := m.h
	if r.sig != .Go {
		drop_range(m, f)
		return
	}
	x, track, k := f.at, f.track, f.k
	if x.kind == .Int && f.to.kind == .Int && (f.by.kind == .Absent || f.by.kind == .Int) {
		by := f.by.i if f.by.kind == .Int else 1
		if next, overflow := intrinsics.overflow_add(x.i, by); !overflow {
			f.at = query.int_value(next)
			if !(by > 0 && next < f.to.i || by < 0 && next > f.to.i) {
				pop_frame(m)
			}
			r.v, r.vpath, r.k, r.mode = x, not_path_marker(m, x) if track else query.ABSENT, k, .Emit
			return
		}
	}
	step := f.by if f.by.kind != .Absent else query.int_value(1)
	if f.to.kind == .Absent {
		next, s := add_values(h, x, step)
		query.release(h, next)
		drop_range(m, f)
		r.sig = fail_status(s)
		return
	}
	next, s := add_values(h, x, step)
	if s != .Ok && h.err.kind != .Types {
		drop_range(m, f)
		r.sig = .Fail
		return
	}
	if s != .Ok {
		query.clear_error(h)
		query.release(h, f.to)
		f.to = query.ABSENT
		x = query.retain(x)
	} else {
		f.at = next
		go, gs := range_goes_on(m, f.at, f.to, f.by)
		if gs != .Ok {
			query.release(h, x)
			drop_range(m, f)
			r.sig = .Fail
			return
		}
		if !go {
			drop_range(m, f)
		}
	}
	r.v, r.vpath, r.k, r.mode = x, not_path_marker(m, x) if track else query.ABSENT, k, .Emit
}

@(private)
is_nan_number :: proc(v: query.Value) -> bool {
	return query.type_of(v) == .Number && math.is_nan(query.as_f64(v))
}

@(private)
drop_range :: proc(m: ^Machine, f: ^Range_Frame) {
	query.release(m.h, f.at)
	query.release(m.h, f.to)
	query.release(m.h, f.by)
	pop_frame(m)
}

@(private)
range_goes_on :: proc(m: ^Machine, at, to, by: query.Value) -> (go: bool, status: query.Status) {
	if at.kind == .Int && to.kind == .Int {
		if by.kind == .Int {
			return by.i > 0 && at.i < to.i || by.i < 0 && at.i > to.i, .Ok
		}
		if by.kind == .Absent {
			return at.i < to.i, .Ok
		}
	}
	if by.kind == .Absent {
		if is_nan_number(at) || is_nan_number(to) {
			return true, .Ok
		}
		before := query.compare_numbers(m.h, at, to) < 0
		if m.h.err.kind != .None {
			return false, .Error
		}
		return before, .Ok
	}
	up := query.compare(m.h, by, query.int_value(0)) or_return
	if up == 0 {
		return false, .Ok
	}
	c := query.compare(m.h, at, to) or_return
	return (c < 0 || is_nan_number(at)) if up > 0 else c > 0, .Ok
}

@(private)
resume_try :: proc(m: ^Machine, r: ^Regs, f: ^Input_Frame) {
	h := m.h
	if r.sig != .Fail || m.through != nil || is_fatal_error(h) {
		if m.through == f {
			m.through = nil
		}
		drop_frame(m, f)
		pop_frame(m)
		return
	}
	n := f.n
	if n.b == nil {
		query.clear_error(h)
		drop_frame(m, f)
		pop_frame(m)
		r.sig = .Go
		return
	}
	caught, s := error_value(m)
	r.n, r.input, r.path, r.env, r.k, r.track = n.b, caught, not_path_marker(m, caught) if f.track else query.ABSENT, f.env, f.k, f.track
	f.env = nil
	drop_frame(m, f)
	pop_frame(m)
	if s != .Ok {
		finish(m, r, .Fail)
		return
	}
	r.mode = .Eval
}

// `a op b` of the left output `r.v` and the right one the frame keeps, or `a and b`, `a or b` once the left decides.
@(private)
emit_binary :: proc(m: ^Machine, r: ^Regs, f: ^Input_Frame) {
	h := m.h
	n := f.n
	tail := (^Frame)(f) == m.stack.top
	l := r.v
	r.v = query.ABSENT
	query.release(h, r.vpath)
	r.vpath = query.ABSENT
	if n.kind == .And || n.kind == .Or {
		t := truthy(l)
		query.release(h, l)
		if n.kind == .And && !t || n.kind == .Or && t {
			give_or_keep_path(m, r, f, query.bool_value(t))
			if tail {
				drop_frame(m, f)
				pop_frame(m)
			}
			return
		}
		if tail {
			f.kind = .Truth
			penv := f.env
			f.env = nil
			pin := query.retain(f.input) if f.track else f.input
			if !f.track {
				f.input = query.ABSENT
			}
			r.n, r.input, r.path, r.env, r.k, r.track, r.mode = n.b, pin, query.ABSENT, penv, f, false, .Eval
			return
		}
		g, s := push(m, Input_Frame, .Truth, f.k)
		if s != .Ok {
			r.sig, r.mode = .Fail, .Ret
			return
		}
		g.track, g.path, g.input = f.track, query.retain(f.path), query.retain(f.input)
		r.n, r.input, r.path, r.env, r.k, r.track, r.mode = n.b, query.retain(f.input), query.ABSENT, env_retain(f.env), g, false, .Eval
		return
	}
	v, s := binary_owned(h, n.op, l, f.v)
	if s != .Ok {
		r.sig, r.mode = .Fail, .Ret
		return
	}
	give_or_keep_path(m, r, f, v)
	if tail {
		drop_frame(m, f)
		pop_frame(m)
	}
}

@(private)
give_or_keep_path :: proc(m: ^Machine, r: ^Regs, f: ^Input_Frame, v: query.Value) {
	if f.track && is_path(f.path) && identical(v, f.input) {
		r.vpath = query.retain(f.path)
	} else {
		r.vpath = not_path_marker(m, v, f.path) if f.track else query.ABSENT
	}
	r.v, r.k, r.mode = v, f.k, .Emit
}

@(private)
give_value :: proc(m: ^Machine, r: ^Regs, f: ^Frame, v: query.Value) {
	r.vpath = not_path_marker(m, v) if f.track else query.ABSENT
	r.v, r.k, r.mode = v, f.k, .Emit
}


@(private)
emit_limit :: proc(m: ^Machine, r: ^Regs, f: ^Count_Frame) {
	f.left -= 1
	if f.left > 0 {
		r.k = f.k
		return
	}
	c, s := push(m, Input_Frame, .Cut, nil)
	if s != .Ok {
		query.release(m.h, r.v)
		query.release(m.h, r.vpath)
		r.v, r.vpath = query.ABSENT, query.ABSENT
		r.sig, r.mode = .Fail, .Ret
		return
	}
	c.owner = f
	r.k = f.k
}
