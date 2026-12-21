package jq

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "stury:lib/query"

// Series & streaming builtins: `windows/1`, `windows/2`, `moving_avg/1`, `moving_avg/2`,
// `deltas/0`, `deltas/1`, `cumsum/0`, `cumsum/1`, `cummin/0`, `cummin/1`, `cummax/0`, `cummax/1`,
// `pct_change/0`, `pct_change/1`. Array forms delegate to `stury:lib/query`; stream forms run as
// native VM generator frames sharing `query.Moving_Avg_State` and `query.series_scan_step`.

@(private)
Window_Frame :: struct {
	using frame: Frame,
	width:       int,
	head:        int,
	ring:        [dynamic]query.Value,
}

@(private)
Moving_Avg_Frame :: struct {
	using frame: Frame,
	state:       query.Moving_Avg_State,
	head:        int,
	ring:        [dynamic]query.Value,
}

@(private)
Delta_Frame :: struct {
	using frame: Frame,
	op:          query.Series_Scan_Op,
	has_prev:    bool,
	prev:        query.Value,
}

@(private = "file")
parse_window_size :: proc(h: ^query.Heap, v: query.Value, detail: string) -> (n: int, ok: bool) {
	if w, wok := parse_int_arg(v, 1); wok {
		return w, true
	}
	_ = query.fail(h, .Range, .Aggregate, v, detail = detail)
	return 0, false
}

@(private = "file")
jq_series_tick :: proc(raw: rawptr) -> bool {
	return step_tick((^Machine)(raw))
}

// ---- Array Value_Fn builtins (`windows/1`, `moving_avg/1`, `deltas/0`, `cumsum/0`, `cummin/0`, `cummax/0`, `pct_change/0`)

@(private)
v_series :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	tick: query.Series_Tick = jq_series_tick if m.steps >= 0 else nil
	tick_data: rawptr = m if m.steps >= 0 else nil
	switch b.name {
	case "windows":
		w, wok := parse_window_size(m.h, args[0], "windows")
		if !wok { return query.NULL, .Error }
		return query.windows(m.h, x, w, tick, tick_data)
	case "moving_avg":
		w, wok := parse_window_size(m.h, args[0], "moving_avg")
		if !wok { return query.NULL, .Error }
		return query.moving_avg(m.h, x, w, tick, tick_data)
	case "deltas":
		return query.deltas(m.h, x, tick, tick_data)
	case "cumsum":
		return query.cumsum(m.h, x, tick, tick_data)
	case "cummin":
		return query.cummin(m.h, x, tick, tick_data)
	case "cummax":
		return query.cummax(m.h, x, tick, tick_data)
	case "pct_change":
		return query.pct_change(m.h, x, tick, tick_data)
	}
	unreachable()
}

// ---- Native streaming generator builtins (`windows/2`, `moving_avg/2`, `deltas/1`, `cumsum/1`, `cummin/1`, `cummax/1`, `pct_change/1`)

@(private)
start_windows_stream :: proc(m: ^Machine, r: ^Regs, n: ^Node, width_v: query.Value) {
	w, ok := parse_window_size(m.h, width_v, "windows")
	if !ok {
		finish(m, r, .Fail)
		return
	}
	if f := push_or_fail(m, r, Window_Frame, .Windows); f != nil {
		f.width = w
		f.ring.allocator = query.heap_allocator(m.h)
		path_release(m, r.path)
		r.path, r.track = query.ABSENT, false
		r.n, r.k = n.args[1], f
	}
}

@(private)
start_moving_avg_stream :: proc(m: ^Machine, r: ^Regs, n: ^Node, width_v: query.Value) {
	w, ok := parse_window_size(m.h, width_v, "moving_avg")
	if !ok {
		finish(m, r, .Fail)
		return
	}
	if f := push_or_fail(m, r, Moving_Avg_Frame, .Moving_Avg); f != nil {
		query.moving_avg_init(&f.state, w)
		f.ring.allocator = query.heap_allocator(m.h)
		path_release(m, r.path)
		r.path, r.track = query.ABSENT, false
		r.n, r.k = n.args[1], f
	}
}

@(private)
start_series_scan_stream :: proc(m: ^Machine, r: ^Regs, n: ^Node, op: query.Series_Scan_Op) {
	if f := push_or_fail(m, r, Delta_Frame, .Deltas); f != nil {
		f.op = op
		path_release(m, r.path)
		r.path, r.track = query.ABSENT, false
		r.n, r.k = n.args[0], f
	}
}

@(private)
emit_windows_stream :: proc(m: ^Machine, r: ^Regs, f: ^Window_Frame) {
	h := m.h
	path_release(m, r.vpath)
	r.vpath = query.ABSENT
	item := r.v
	r.v = query.ABSENT

	w := f.width
	if len(f.ring) < w {
		if _, aerr := append(&f.ring, item); aerr != nil {
			query.release(h, item)
			_ = query.fail_memory(h)
			r.sig, r.mode = .Fail, .Ret
			return
		}
		if len(f.ring) < w {
			r.sig, r.mode = .Go, .Ret
			return
		}
	} else {
		query.release(h, f.ring[f.head])
		f.ring[f.head] = item
		f.head += 1
		if f.head == w {
			f.head = 0
		}
	}

	out, ost := query.make_array(h, w)
	if ost != .Ok {
		r.sig, r.mode = .Taint if h.tainted else .Fail, .Ret
		return
	}
	for i in 0 ..< w {
		idx := f.head + i
		if idx >= w { idx -= w }
		if ast := query.append_owned(h, &out, query.retain(f.ring[idx])); ast != .Ok {
			query.release(h, out)
			r.sig, r.mode = .Taint if h.tainted else .Fail, .Ret
			return
		}
	}
	r.v = out
	r.vpath = not_path_marker(m, out) if f.track else query.ABSENT
	r.k = f.k
}

@(private = "file")
MOVING_AVG_REFRESH_LIMIT :: 4096

@(private = "file")
is_finite_f64 :: #force_inline proc "contextless" (x: f64) -> bool {
	return !math.is_nan(x) && !math.is_inf(x, 0)
}

@(private = "file")
moving_avg_needs_window :: proc(st: ^query.Moving_Avg_State, entering: query.Value, has_leaving: bool, leaving: query.Value) -> bool {
	fc := st.float_count
	if has_leaving && leaving.kind == .Double { fc -= 1 }
	if entering.kind == .Double { fc += 1 }
	switch st.mode {
	case .Int:
		if entering.kind != .Int && entering.kind != .Double {
			return true
		}
		if has_leaving {
			tmp, over := intrinsics.overflow_sub(st.sum_int, leaving.i)
			if over { return true }
			if entering.kind == .Int {
				_, over2 := intrinsics.overflow_add(tmp, entering.i)
				return over2
			}
			return false
		}
		if entering.kind == .Int {
			_, over2 := intrinsics.overflow_add(st.sum_int, entering.i)
			return over2
		}
		return false
	case .Float:
		return fc == 0 || entering.kind == .Big || st.steps_since + 1 >= MOVING_AVG_REFRESH_LIMIT || (has_leaving && !is_finite_f64(query.as_f64(leaving))) || !is_finite_f64(st.sum_f64)
	case .Exact:
		return (has_leaving && fc == 0 && leaving.kind == .Double) ||
			(has_leaving && leaving.kind == .Double && !is_finite_f64(leaving.f)) ||
			(has_leaving && leaving.kind == .Big && st.sum_exact.kind != .Big) ||
			(st.sum_exact.kind == .Double && (!is_finite_f64(st.sum_exact.f) || st.steps_since + 1 >= MOVING_AVG_REFRESH_LIMIT))
	}
	return false
}

@(private)
emit_moving_avg_stream :: proc(m: ^Machine, r: ^Regs, f: ^Moving_Avg_Frame) {
	h := m.h
	path_release(m, r.vpath)
	r.vpath = query.ABSENT
	raw := r.v
	r.v = query.ABSENT

	if !query.is_number(raw) {
		_ = query.fail(h, .Types, .Aggregate, raw)
		query.release(h, raw)
		r.sig, r.mode = .Taint if h.tainted else .Fail, .Ret
		return
	}
	nv, nst := query.number_of(h, raw)
	query.release(h, raw)
	if nst != .Ok {
		r.sig, r.mode = .Taint if h.tainted else .Fail, .Ret
		return
	}

	w := f.state.width
	if w == 1 {
		r.v = nv
		r.vpath = not_path_marker(m, nv) if f.track else query.ABSENT
		r.k = f.k
		return
	}

	leaving := query.ABSENT
	has_leaving := false
	if len(f.ring) < w {
		if _, aerr := append(&f.ring, nv); aerr != nil {
			query.release(h, nv)
			_ = query.fail_memory(h)
			r.sig, r.mode = .Fail, .Ret
			return
		}
	} else {
		leaving = f.ring[f.head]
		has_leaving = true
		f.ring[f.head] = nv
		f.head += 1
		if f.head == w {
			f.head = 0
		}
	}
	defer if has_leaving { query.release(h, leaving) }

	window := f.ring[:]
	tmp_win: []query.Value
	if f.head != 0 && moving_avg_needs_window(&f.state, nv, has_leaving, leaving) {
		aerr: runtime.Allocator_Error
		tmp_win, aerr = make([]query.Value, len(f.ring), h.allocator)
		if aerr != nil {
			_ = query.fail_memory(h)
			r.sig, r.mode = .Fail, .Ret
			return
		}
		copy(tmp_win, f.ring[f.head:])
		copy(tmp_win[len(f.ring) - f.head:], f.ring[:f.head])
		window = tmp_win
	}
	defer if tmp_win != nil { delete(tmp_win, h.allocator) }

	if query.moving_avg_step(h, &f.state, nv, has_leaving, leaving, window) != .Ok {
		r.sig, r.mode = .Taint if h.tainted else .Fail, .Ret
		return
	}
	if len(f.ring) < w {
		r.sig, r.mode = .Go, .Ret
		return
	}
	avg_v, dst := query.moving_avg_emit(h, &f.state)
	if dst != .Ok {
		r.sig, r.mode = .Taint if h.tainted else .Fail, .Ret
		return
	}
	r.v = avg_v
	r.vpath = not_path_marker(m, avg_v) if f.track else query.ABSENT
	r.k = f.k
}

@(private)
emit_deltas_stream :: proc(m: ^Machine, r: ^Regs, f: ^Delta_Frame) {
	h := m.h
	path_release(m, r.vpath)
	r.vpath = query.ABSENT
	raw := r.v
	r.v = query.ABSENT

	if !query.is_number(raw) {
		_ = query.fail(h, .Types, .Aggregate, raw)
		query.release(h, raw)
		r.sig, r.mode = .Taint if h.tainted else .Fail, .Ret
		return
	}
	nv, nst := query.number_of(h, raw)
	query.release(h, raw)
	if nst != .Ok {
		r.sig, r.mode = .Taint if h.tainted else .Fail, .Ret
		return
	}

	ev, has_out, sst := query.series_scan_step(h, f.op, &f.has_prev, &f.prev, nv)
	if sst != .Ok {
		r.sig, r.mode = .Taint if h.tainted else .Fail, .Ret
		return
	}
	if !has_out {
		r.sig, r.mode = .Go, .Ret
		return
	}
	r.v = ev
	r.vpath = not_path_marker(m, ev) if f.track else query.ABSENT
	r.k = f.k
}

@(private = "file")
release_ring :: proc(h: ^query.Heap, ring: ^[dynamic]query.Value) {
	for it in ring {
		query.release(h, it)
	}
	delete(ring^)
}

@(private)
drop_windows_frame :: proc(m: ^Machine, f: ^Window_Frame) {
	release_ring(m.h, &f.ring)
}

@(private)
drop_moving_avg_frame :: proc(m: ^Machine, f: ^Moving_Avg_Frame) {
	release_ring(m.h, &f.ring)
	query.moving_avg_destroy(m.h, &f.state)
}

@(private)
drop_deltas_frame :: proc(m: ^Machine, f: ^Delta_Frame) {
	if f.has_prev {
		query.release(m.h, f.prev)
		f.has_prev = false
	}
}
