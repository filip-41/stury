package jq

import "core:math"
import "stury:lib/query"

// Series & streaming builtins: `windows/1`, `windows/2`, `moving_avg/1`, `moving_avg/2`,
// `deltas/0`, `deltas/1`. Array forms run as native `.Value` builtins; stream forms run
// as native VM generator frames with O(n) lazy ring buffers and O(1) incremental sums.

@(private)
Window_Frame :: struct {
	using frame: Frame,
	width:       int,
	head:        int,
	ring:        [dynamic]query.Value,
}

@(private = "file")
Moving_Avg_State :: struct {
	width:       int,
	float_count: int,
	steps_since: u32,
	sum_int:     i64,
	sum_f64:     f64,
	sum_exact:   query.Value,
	mode:        Moving_Sum_Mode,
}

@(private)
Moving_Avg_Frame :: struct {
	using frame: Frame,
	state:       Moving_Avg_State,
	head:        int,
	ring:        [dynamic]query.Value,
}

@(private)
Moving_Sum_Mode :: enum u8 {
	Int,
	Float,
	Exact,
}

@(private)
Series_Scan_Op :: enum u8 {
	Deltas,
	Cumsum,
	Cummin,
	Cummax,
	Pct_Change,
}

@(private)
Delta_Frame :: struct {
	using frame: Frame,
	op:          Series_Scan_Op,
	has_prev:    bool,
	prev:        query.Value,
}

@(private = "file")
is_finite_f64 :: #force_inline proc "contextless" (x: f64) -> bool {
	return !math.is_nan(x) && !math.is_inf(x, 0)
}

@(private = "file")
MOVING_AVG_REFRESH_EVERY :: 4096

@(private = "file")
parse_window_size :: proc(h: ^query.Heap, v: query.Value, detail: string) -> (n: int, ok: bool) {
	if w, wok := parse_int_arg(v, 1); wok {
		return w, true
	}
	_ = query.fail(h, .Range, .Aggregate, v, detail = detail)
	return 0, false
}

@(private = "file")
i64_add_checked :: #force_inline proc "contextless" (a, b: i64) -> (i64, bool) {
	if (b > 0 && a > max(i64) - b) || (b < 0 && a < min(i64) - b) {
		return 0, false
	}
	return a + b, true
}

@(private = "file")
i64_sub_checked :: #force_inline proc "contextless" (a, b: i64) -> (i64, bool) {
	if (b < 0 && a > max(i64) + b) || (b > 0 && a < min(i64) + b) {
		return 0, false
	}
	return a - b, true
}

// Recomputes the exact sum of `slice_v` into the tightest lossless mode (`.Int` if all elements
// are `.Int` and sum fits `i64`; `.Exact` otherwise).
@(private = "file")
recompute_exact_sum :: proc(h: ^query.Heap, slice_v: []query.Value) -> (mode: Moving_Sum_Mode, sum_i: i64, sum_ex: query.Value, st: query.Status) {
	all_int := true
	acc_i := i64(0)
	for it in slice_v {
		if it.kind == .Int {
			if nxt, ok := i64_add_checked(acc_i, it.i); ok {
				acc_i = nxt
				continue
			}
		}
		all_int = false
		break
	}
	if all_int {
		return .Int, acc_i, query.int_value(0), .Ok
	}
	acc := query.int_value(0)
	for it in slice_v {
		nxt, nst := query.num_add(h, acc, it)
		query.release(h, acc)
		if nst != .Ok {
			return .Exact, 0, query.NULL, nst
		}
		acc = nxt
	}
	return .Exact, 0, acc, .Ok
}

@(private = "file")
recompute_f64_sum :: proc(slice_v: []query.Value) -> f64 {
	s := 0.0
	for it in slice_v {
		s += query.as_f64(it)
	}
	return s
}

@(private = "file")
moving_avg_init :: proc "contextless" (st: ^Moving_Avg_State, width: int) {
	st^ = {width = width, sum_exact = query.int_value(0)}
}

@(private = "file")
moving_avg_destroy :: proc(h: ^query.Heap, st: ^Moving_Avg_State) {
	query.release(h, st.sum_exact)
	st.sum_exact = query.ABSENT
}

@(private = "file")
moving_avg_recompute :: proc(h: ^query.Heap, st: ^Moving_Avg_State, window: []query.Value) -> query.Status {
	nm, ni, ex, est := recompute_exact_sum(h, window)
	if est != .Ok {
		return est
	}
	query.release(h, st.sum_exact)
	st.mode = nm
	st.sum_int = ni
	st.sum_exact = ex
	st.steps_since = 0
	return .Ok
}

// Updates running window sum when `entering` joins and (if `has_leaving`) `leaving` leaves.
// `window` holds the current window elements (including `entering`, excluding `leaving`) for exact recomputation.
@(private = "file")
moving_avg_step :: proc(
	h: ^query.Heap,
	st: ^Moving_Avg_State,
	entering: query.Value,
	has_leaving: bool,
	leaving: query.Value,
	window: []query.Value,
) -> query.Status {
	if has_leaving && leaving.kind == .Double { st.float_count -= 1 }
	if entering.kind == .Double { st.float_count += 1 }
	switch st.mode {
	case .Int:
		if entering.kind == .Int {
			cur_i := st.sum_int
			ok1 := true
			if has_leaving {
				cur_i, ok1 = i64_sub_checked(cur_i, leaving.i)
			}
			if ok1 {
				if nxt, ok2 := i64_add_checked(cur_i, entering.i); ok2 {
					st.sum_int = nxt
					return .Ok
				}
			}
			return moving_avg_recompute(h, st, window)
		}
		if entering.kind == .Double {
			if has_leaving {
				// Subtract `leaving.i` in exact `i64` before casting to `f64` to prevent >2^53 cancellation.
				if tmp, ok1 := i64_sub_checked(st.sum_int, leaving.i); ok1 {
					st.sum_f64 = f64(tmp) + entering.f
				} else {
					st.sum_f64 = recompute_f64_sum(window)
				}
			} else {
				st.sum_f64 = f64(st.sum_int) + entering.f
			}
			st.mode = .Float
			st.steps_since = 0
			return .Ok
		}
		return moving_avg_recompute(h, st, window)
	case .Float:
		if st.float_count == 0 || entering.kind == .Big {
			// All floats left the window (or a Big entered): revert to exact sum.
			return moving_avg_recompute(h, st, window)
		}
		lv := query.as_f64(leaving) if has_leaving else 0.0
		ev := query.as_f64(entering)
		st.steps_since += 1
		if st.steps_since >= MOVING_AVG_REFRESH_EVERY || (has_leaving && !is_finite_f64(lv)) || !is_finite_f64(st.sum_f64) {
			st.sum_f64 = recompute_f64_sum(window)
			st.steps_since = 0
		} else {
			st.sum_f64 = st.sum_f64 - lv + ev
		}
		return .Ok
	case .Exact:
		st.steps_since += 1
		need_recomp := (has_leaving && st.float_count == 0 && leaving.kind == .Double) ||
			(has_leaving && leaving.kind == .Double && !is_finite_f64(leaving.f)) ||
			(st.sum_exact.kind == .Double && (!is_finite_f64(st.sum_exact.f) || st.steps_since >= MOVING_AVG_REFRESH_EVERY))
		if need_recomp {
			return moving_avg_recompute(h, st, window)
		}
		cur := query.retain(st.sum_exact)
		if has_leaving {
			tmp, st1 := query.num_sub(h, cur, leaving)
			query.release(h, cur)
			if st1 != .Ok { return st1 }
			cur = tmp
		}
		nxt, st2 := query.num_add(h, cur, entering)
		query.release(h, cur)
		if st2 != .Ok { return st2 }
		query.release(h, st.sum_exact)
		st.sum_exact = nxt
		return .Ok
	}
	return .Ok
}

@(private = "file", require_results)
moving_avg_emit :: proc(h: ^query.Heap, st: ^Moving_Avg_State) -> (query.Value, query.Status) {
	w := st.width
	switch st.mode {
	case .Int:
		if st.sum_int % i64(w) == 0 {
			return query.int_value(st.sum_int / i64(w)), .Ok
		}
		return query.double_value(f64(st.sum_int) / f64(w)), .Ok
	case .Float:
		return query.double_value(st.sum_f64 / f64(w)), .Ok
	case .Exact:
		return query.num_div(h, st.sum_exact, query.int_value(i64(w)))
	}
	return query.NULL, .Ok
}

// ---- Array Value_Fn builtins (`windows/1`, `moving_avg/1`, `deltas/0`)

@(private)
v_series :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	switch b.name {
	case "windows":
		return array_windows(m, x, args[0])
	case "moving_avg":
		return array_moving_avg(m, x, args[0])
	case "deltas":
		return array_scan_op(m, x, .Deltas)
	case "cumsum":
		return array_scan_op(m, x, .Cumsum)
	case "cummin":
		return array_scan_op(m, x, .Cummin)
	case "cummax":
		return array_scan_op(m, x, .Cummax)
	case "pct_change":
		return array_scan_op(m, x, .Pct_Change)
	}
	return query.NULL, .Ok
}

@(private = "file", require_results)
array_windows :: proc(m: ^Machine, v, width_v: query.Value) -> (res: query.Value, status: query.Status) {
	h := m.h
	w, wok := parse_window_size(h, width_v, "windows")
	if !wok {
		return query.NULL, .Error
	}
	if query.type_of(v) != .Array {
		return query.NULL, query.fail(h, .Types, .Iterate, v)
	}
	xs := query.built(h, v) or_return
	defer query.release(h, xs)
	items := query.items_of(xs)
	n := len(items)
	if n < w {
		return query.make_array(h, 0)
	}
	count := n - w + 1
	out := query.make_array(h, count) or_return
	for i in 0 ..< count {
		if !step_tick(m) {
			query.release(h, out)
			return query.NULL, .Error
		}
		win, wst := query.make_array(h, w)
		if wst != .Ok {
			query.release(h, out)
			return query.NULL, wst
		}
		for j in 0 ..< w {
			if (j & 63) == 63 && !step_tick(m) {
				query.release(h, win)
				query.release(h, out)
				return query.NULL, .Error
			}
			if ast := query.append_owned(h, &win, query.retain(items[i + j])); ast != .Ok {
				query.release(h, win)
				query.release(h, out)
				return query.NULL, ast
			}
		}
		if ast := query.append_owned(h, &out, win); ast != .Ok {
			query.release(h, out)
			return query.NULL, ast
		}
	}
	return out, .Ok
}

@(private = "file", require_results)
array_moving_avg :: proc(m: ^Machine, v, width_v: query.Value) -> (res: query.Value, status: query.Status) {
	h := m.h
	w, wok := parse_window_size(h, width_v, "moving_avg")
	if !wok {
		return query.NULL, .Error
	}
	xs := numbers_in(h, v) or_return
	if w == 1 {
		// Fast path: moving_avg(1) is the validated numeric array itself (zero precision loss).
		return xs, .Ok
	}
	defer query.release(h, xs)
	items := query.items_of(xs)
	n := len(items)
	if n < w {
		return query.make_array(h, 0)
	}
	count := n - w + 1
	out := query.make_array(h, count) or_return
	defer if status != .Ok { query.release(h, out) }

	st: Moving_Avg_State
	moving_avg_init(&st, w)
	defer moving_avg_destroy(h, &st)

	// Build initial window `[0 ..< w]`.
	for j in 0 ..< w {
		moving_avg_step(h, &st, items[j], false, query.ABSENT, items[:j + 1]) or_return
	}

	for i in 0 ..< count {
		if !step_tick(m) {
			return query.NULL, .Error
		}
		if i > 0 {
			moving_avg_step(h, &st, items[i + w - 1], true, items[i - 1], items[i:i + w]) or_return
		}
		avg_v := moving_avg_emit(h, &st) or_return
		query.append_owned(h, &out, avg_v) or_return
	}
	return out, .Ok
}

// Single-step update shared by array and streaming forms of `cumsum`, `cummin`, `cummax`, `pct_change`, and `deltas`.
@(private = "file")
series_scan_step :: #force_inline proc(
	h: ^query.Heap,
	op: Series_Scan_Op,
	has_prev: ^bool,
	prev: ^query.Value,
	nv: query.Value, // takes ownership of `nv`
) -> (emitted: query.Value, has_out: bool, status: query.Status) {
	if !has_prev^ {
		prev^ = nv
		has_prev^ = true
		switch op {
		case .Deltas, .Pct_Change:
			return query.ABSENT, false, .Ok
		case .Cumsum, .Cummin, .Cummax:
			return query.retain(nv), true, .Ok
		}
	}

	p := prev^
	switch op {
	case .Deltas:
		diff: query.Value
		if nv.kind == .Int && p.kind == .Int {
			if d, ok := i64_sub_checked(nv.i, p.i); ok {
				diff = query.int_value(d)
			} else {
				dv, dst := query.num_sub(h, nv, p)
				if dst != .Ok {
					query.release(h, nv)
					return query.ABSENT, false, dst
				}
				diff = dv
			}
		} else if nv.kind == .Double && p.kind == .Double {
			diff = query.double_value(nv.f - p.f)
		} else {
			dv, dst := query.num_sub(h, nv, p)
			if dst != .Ok {
				query.release(h, nv)
				return query.ABSENT, false, dst
			}
			diff = dv
		}
		query.release(h, p)
		prev^ = nv
		return diff, true, .Ok

	case .Pct_Change:
		pf := query.as_f64(p)
		nf := query.as_f64(nv)
		out_v := query.NULL if pf == 0 else query.double_value((nf - pf) / pf)
		query.release(h, p)
		prev^ = nv
		return out_v, true, .Ok

	case .Cumsum:
		next: query.Value
		if nv.kind == .Int && p.kind == .Int {
			if s, ok := i64_add_checked(p.i, nv.i); ok {
				next = query.int_value(s)
			} else {
				sv, sst := query.num_add(h, p, nv)
				if sst != .Ok {
					query.release(h, nv)
					return query.ABSENT, false, sst
				}
				next = sv
			}
		} else if nv.kind == .Double && p.kind == .Double {
			next = query.double_value(p.f + nv.f)
		} else {
			sv, sst := query.num_add(h, p, nv)
			if sst != .Ok {
				query.release(h, nv)
				return query.ABSENT, false, sst
			}
			next = sv
		}
		query.release(h, p)
		query.release(h, nv)
		prev^ = next
		return query.retain(next), true, .Ok

	case .Cummin:
		cmp := query.compare_numbers(h, nv, p)
		if h.err.kind != .None {
			query.release(h, nv)
			return query.ABSENT, false, .Error
		}
		if cmp < 0 {
			query.release(h, p)
			prev^ = nv
		} else {
			query.release(h, nv)
		}
		return query.retain(prev^), true, .Ok

	case .Cummax:
		cmp := query.compare_numbers(h, nv, p)
		if h.err.kind != .None {
			query.release(h, nv)
			return query.ABSENT, false, .Error
		}
		if cmp > 0 {
			query.release(h, p)
			prev^ = nv
		} else {
			query.release(h, nv)
		}
		return query.retain(prev^), true, .Ok
	}
	query.release(h, nv)
	return query.ABSENT, false, .Ok
}

// Single-pass cursor scan specialized per `$op`: zero intermediate array allocation on `.Node` arrays.
@(private = "file", require_results)
array_scan_op :: proc(m: ^Machine, v: query.Value, $op: Series_Scan_Op) -> (res: query.Value, status: query.Status) {
	h := m.h
	if query.type_of(v) != .Array {
		return query.NULL, query.fail(h, .Types, .Iterate, v)
	}
	n := query.length_of(h, v)
	if h.tainted {
		return query.NULL, .Error
	}
	cur := query.cursor_open(h, v) or_return
	defer query.cursor_close(&cur)

	out_cap := max(0, n - 1) when (op == .Deltas || op == .Pct_Change) else n
	out := query.make_array(h, out_cap) or_return
	defer if status != .Ok { query.release(h, out) }

	has_prev := false
	prev := query.ABSENT
	defer if has_prev { query.release(h, prev) }

	for {
		k, raw, more := query.cursor_next(h, &cur) or_return
		query.release(h, k)
		if !more {
			break
		}
		if !step_tick(m) {
			query.release(h, raw)
			return query.NULL, .Error
		}
		if !query.is_number(raw) {
			err_st := query.fail(h, .Types, .Aggregate, raw)
			query.release(h, raw)
			return query.NULL, err_st
		}
		nv, nst := query.number_of(h, raw)
		query.release(h, raw)
		if nst != .Ok {
			return query.NULL, nst
		}
		ev, has_out := series_scan_step(h, op, &has_prev, &prev, nv) or_return
		if has_out {
			query.append_owned(h, &out, ev) or_return
		}
	}
	return out, .Ok
}

// ---- Native streaming generator builtins (`windows/2`, `moving_avg/2`, `deltas/1`)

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
		moving_avg_init(&f.state, w)
		f.ring.allocator = query.heap_allocator(m.h)
		path_release(m, r.path)
		r.path, r.track = query.ABSENT, false
		r.n, r.k = n.args[1], f
	}
}

@(private)
start_series_scan_stream :: proc(m: ^Machine, r: ^Regs, n: ^Node, op: Series_Scan_Op) {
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

	if moving_avg_step(h, &f.state, nv, has_leaving, leaving, f.ring[:]) != .Ok {
		r.sig, r.mode = .Taint if h.tainted else .Fail, .Ret
		return
	}
	if len(f.ring) < w {
		r.sig, r.mode = .Go, .Ret
		return
	}
	avg_v, dst := moving_avg_emit(h, &f.state)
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

	ev, has_out, sst := series_scan_step(h, f.op, &f.has_prev, &f.prev, nv)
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

@(private)
drop_windows_frame :: proc(m: ^Machine, f: ^Window_Frame) {
	for it in f.ring {
		query.release(m.h, it)
	}
	delete(f.ring)
}

@(private)
drop_moving_avg_frame :: proc(m: ^Machine, f: ^Moving_Avg_Frame) {
	for it in f.ring {
		query.release(m.h, it)
	}
	delete(f.ring)
	moving_avg_destroy(m.h, &f.state)
}

@(private)
drop_deltas_frame :: proc(m: ^Machine, f: ^Delta_Frame) {
	if f.has_prev {
		query.release(m.h, f.prev)
		f.has_prev = false
	}
}
