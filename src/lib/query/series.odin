package query

import "base:intrinsics"
import "core:math"

// Shared time-series and sliding-window operations over `Value`:
// `windows`, `moving_avg`, `cumsum`, `cummin`, `cummax`, `deltas`, `pct_change`,
// plus incremental step state (`Moving_Avg_State`, `series_scan_step`) reused by streaming evaluators.

Moving_Sum_Mode :: enum u8 {
	Int,
	Float,
	Exact,
}

Moving_Avg_State :: struct {
	width:       int,
	float_count: int,
	sum_int:     i64,
	sum_f64:     f64,
	sum_exact:   Value,
	steps_since: u32,
	mode:        Moving_Sum_Mode,
}

Series_Scan_Op :: enum u8 {
	Deltas,
	Cumsum,
	Cummin,
	Cummax,
	Pct_Change,
}

// Optional per-element budget/cancellation callback; return false to abort with `.Error`
// (the callback is responsible for recording the budget/cancellation error on the heap).
Series_Tick :: #type proc(data: rawptr) -> bool

@(private = "file")
MOVING_AVG_REFRESH_EVERY :: 4096

@(private = "file")
is_finite_f64 :: #force_inline proc "contextless" (x: f64) -> bool {
	return !math.is_nan(x) && !math.is_inf(x, 0)
}

// Recomputes the exact sum of `slice_v` into the tightest lossless mode (`.Int` if all elements
// are `.Int` and sum fits `i64`; `.Exact` otherwise).
@(private = "file")
recompute_exact_sum :: proc(h: ^Heap, slice_v: []Value) -> (mode: Moving_Sum_Mode, sum_i: i64, sum_ex: Value, st: Status) {
	all_int := true
	acc_i := i64(0)
	for it in slice_v {
		if it.kind == .Int {
			if nxt, over := intrinsics.overflow_add(acc_i, it.i); !over {
				acc_i = nxt
				continue
			}
		}
		all_int = false
		break
	}
	if all_int {
		return .Int, acc_i, int_value(0), .Ok
	}
	acc := int_value(0)
	for it in slice_v {
		nxt, nst := num_add(h, acc, it)
		release(h, acc)
		if nst != .Ok {
			return .Exact, 0, NULL, nst
		}
		acc = nxt
	}
	return .Exact, 0, acc, .Ok
}

@(private = "file")
recompute_f64_sum :: proc(slice_v: []Value) -> f64 {
	s := 0.0
	for it in slice_v {
		s += as_f64(it)
	}
	return s
}

moving_avg_init :: proc "contextless" (st: ^Moving_Avg_State, width: int) {
	st^ = {width = width, sum_exact = int_value(0)}
}

moving_avg_destroy :: proc(h: ^Heap, st: ^Moving_Avg_State) {
	release(h, st.sum_exact)
	st.sum_exact = ABSENT
}

@(private = "file")
moving_avg_recompute :: proc(h: ^Heap, st: ^Moving_Avg_State, window: []Value) -> Status {
	nm, ni, ex, est := recompute_exact_sum(h, window)
	if est != .Ok {
		return est
	}
	release(h, st.sum_exact)
	st.mode = nm
	st.sum_int = ni
	st.sum_exact = ex
	st.steps_since = 0
	return .Ok
}

// Updates running window sum when `entering` joins and (if `has_leaving`) `leaving` leaves.
// `window` holds the current window elements (including `entering`, excluding `leaving`) for exact recomputation.
moving_avg_step :: proc(
	h: ^Heap,
	st: ^Moving_Avg_State,
	entering: Value,
	has_leaving: bool,
	leaving: Value,
	window: []Value,
) -> Status {
	if has_leaving && leaving.kind == .Double { st.float_count -= 1 }
	if entering.kind == .Double { st.float_count += 1 }
	switch st.mode {
	case .Int:
		if entering.kind == .Int {
			cur_i := st.sum_int
			ok1 := true
			if has_leaving {
				tmp, over := intrinsics.overflow_sub(cur_i, leaving.i)
				cur_i, ok1 = tmp, !over
			}
			if ok1 {
				if nxt, over2 := intrinsics.overflow_add(cur_i, entering.i); !over2 {
					st.sum_int = nxt
					return .Ok
				}
			}
			return moving_avg_recompute(h, st, window)
		}
		if entering.kind == .Double {
			if has_leaving {
				// Subtract `leaving.i` in exact `i64` before casting to `f64` to prevent >2^53 cancellation.
				if tmp, over := intrinsics.overflow_sub(st.sum_int, leaving.i); !over {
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
		lv := as_f64(leaving) if has_leaving else 0.0
		ev := as_f64(entering)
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
			(has_leaving && leaving.kind == .Big && st.sum_exact.kind != .Big) ||
			(st.sum_exact.kind == .Double && (!is_finite_f64(st.sum_exact.f) || st.steps_since >= MOVING_AVG_REFRESH_EVERY))
		if need_recomp {
			return moving_avg_recompute(h, st, window)
		}
		cur := retain(st.sum_exact)
		if has_leaving {
			tmp, st1 := num_sub(h, cur, leaving)
			release(h, cur)
			if st1 != .Ok { return st1 }
			cur = tmp
		}
		nxt, st2 := num_add(h, cur, entering)
		release(h, cur)
		if st2 != .Ok { return st2 }
		release(h, st.sum_exact)
		st.sum_exact = nxt
		return .Ok
	}
	return .Ok
}

@(require_results)
moving_avg_emit :: proc(h: ^Heap, st: ^Moving_Avg_State) -> (Value, Status) {
	if st.width < 1 {
		return NULL, fail(h, .Range, .Aggregate, int_value(i64(st.width)), detail = "moving_avg")
	}
	w := st.width
	switch st.mode {
	case .Int:
		if st.sum_int % i64(w) == 0 {
			return int_value(st.sum_int / i64(w)), .Ok
		}
		return double_value(f64(st.sum_int) / f64(w)), .Ok
	case .Float:
		return double_value(st.sum_f64 / f64(w)), .Ok
	case .Exact:
		return num_div(h, st.sum_exact, int_value(i64(w)))
	}
	return NULL, .Ok
}

// Single-step update shared by array and streaming forms of `cumsum`, `cummin`, `cummax`, `pct_change`, and `deltas`.
// Takes ownership of `nv`.
series_scan_step :: proc(
	h: ^Heap,
	op: Series_Scan_Op,
	has_prev: ^bool,
	prev: ^Value,
	nv: Value,
) -> (emitted: Value, has_out: bool, status: Status) {
	if !has_prev^ {
		prev^ = nv
		has_prev^ = true
		switch op {
		case .Deltas, .Pct_Change:
			return ABSENT, false, .Ok
		case .Cumsum, .Cummin, .Cummax:
			return retain(nv), true, .Ok
		}
	}

	p := prev^
	switch op {
	case .Deltas:
		diff: Value
		if nv.kind == .Int && p.kind == .Int {
			if d, over := intrinsics.overflow_sub(nv.i, p.i); !over {
				diff = int_value(d)
			} else {
				dv, dst := num_sub(h, nv, p)
				if dst != .Ok {
					release(h, nv)
					return ABSENT, false, dst
				}
				diff = dv
			}
		} else if nv.kind == .Double && p.kind == .Double {
			diff = double_value(nv.f - p.f)
		} else {
			dv, dst := num_sub(h, nv, p)
			if dst != .Ok {
				release(h, nv)
				return ABSENT, false, dst
			}
			diff = dv
		}
		release(h, p)
		prev^ = nv
		return diff, true, .Ok

	case .Pct_Change:
		out_v: Value
		if nv.kind == .Double && p.kind == .Double {
			out_v = NULL if p.f == 0 else double_value((nv.f - p.f) / p.f)
		} else if (p.kind == .Int && p.i == 0) || (p.kind == .Double && p.f == 0) {
			out_v = NULL
		} else {
			diff: Value
			if nv.kind == .Int && p.kind == .Int {
				if d, over := intrinsics.overflow_sub(nv.i, p.i); !over {
					diff = int_value(d)
				} else {
					dv, dst := num_sub(h, nv, p)
					if dst != .Ok {
						release(h, nv)
						return ABSENT, false, dst
					}
					diff = dv
				}
			} else {
				dv, dst := num_sub(h, nv, p)
				if dst != .Ok {
					release(h, nv)
					return ABSENT, false, dst
				}
				diff = dv
			}
			qv, qst := num_div(h, diff, p)
			release(h, diff)
			if qst != .Ok {
				release(h, nv)
				return ABSENT, false, qst
			}
			out_v = qv
		}
		release(h, p)
		prev^ = nv
		return out_v, true, .Ok

	case .Cumsum:
		next: Value
		if nv.kind == .Int && p.kind == .Int {
			if s, over := intrinsics.overflow_add(p.i, nv.i); !over {
				next = int_value(s)
			} else {
				sv, sst := num_add(h, p, nv)
				if sst != .Ok {
					release(h, nv)
					return ABSENT, false, sst
				}
				next = sv
			}
		} else if nv.kind == .Double && p.kind == .Double {
			next = double_value(p.f + nv.f)
		} else {
			sv, sst := num_add(h, p, nv)
			if sst != .Ok {
				release(h, nv)
				return ABSENT, false, sst
			}
			next = sv
		}
		release(h, p)
		release(h, nv)
		prev^ = next
		return retain(next), true, .Ok

	case .Cummin:
		cmp := compare_numbers(h, nv, p)
		if h.err.kind == .Memory {
			release(h, nv)
			return ABSENT, false, .Error
		}
		if cmp < 0 {
			release(h, p)
			prev^ = nv
		} else {
			release(h, nv)
		}
		return retain(prev^), true, .Ok

	case .Cummax:
		cmp := compare_numbers(h, nv, p)
		if h.err.kind == .Memory {
			release(h, nv)
			return ABSENT, false, .Error
		}
		if cmp > 0 {
			release(h, p)
			prev^ = nv
		} else {
			release(h, nv)
		}
		return retain(prev^), true, .Ok
	}
	release(h, nv)
	return ABSENT, false, .Ok
}

// Sliding sub-arrays of width `w >= 1` advancing by 1 over array `v`.
@(require_results)
windows :: proc(h: ^Heap, v: Value, width: int, tick: Series_Tick = nil, tick_data: rawptr = nil) -> (res: Value, status: Status) {
	if width < 1 {
		return NULL, fail(h, .Range, .Aggregate, int_value(i64(width)), detail = "windows")
	}
	if type_of(v) != .Array {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	xs := built(h, v) or_return
	defer release(h, xs)
	items := items_of(xs)
	n := len(items)
	if n < width {
		return make_array(h, 0)
	}
	count := n - width + 1
	out := make_array(h, count) or_return
	defer if status != .Ok { release(h, out) }
	src_blk := (^Array_Block)(xs.p)
	for i in 0 ..< count {
		if tick != nil && !tick(tick_data) {
			return NULL, .Error
		}
		win := make_array(h, width) or_return
		wblk := (^Array_Block)(win.p)
		wdst := ([^]Value)(uintptr(wblk) + size_of(Array_Block))
		for j in 0 ..< width {
			if (j & 63) == 63 && tick != nil && !tick(tick_data) {
				wblk.len = u32(j)
				wblk.flags = src_blk.flags
				release(h, win)
				return NULL, .Error
			}
			wdst[j] = retain(items[i + j])
		}
		wblk.len = u32(width)
		wblk.flags = src_blk.flags
		append_owned(h, &out, win) or_return
	}
	return out, .Ok
}

// O(n) simple moving average of width `w >= 1` over numeric array `v`.
@(require_results)
moving_avg :: proc(h: ^Heap, v: Value, width: int, tick: Series_Tick = nil, tick_data: rawptr = nil) -> (res: Value, status: Status) {
	if width < 1 {
		return NULL, fail(h, .Range, .Aggregate, int_value(i64(width)), detail = "moving_avg")
	}
	xs := numbers_in(h, v) or_return
	if width == 1 {
		if tick != nil {
			for _ in 0 ..< length_of(h, xs) {
				if !tick(tick_data) {
					release(h, xs)
					return NULL, .Error
				}
			}
		}
		// Fast path: moving_avg(1) is the validated numeric array itself (zero precision loss).
		return xs, .Ok
	}
	defer release(h, xs)
	items := items_of(xs)
	n := len(items)
	if n < width {
		return make_array(h, 0)
	}
	count := n - width + 1
	out := make_array(h, count) or_return
	defer if status != .Ok { release(h, out) }

	st: Moving_Avg_State
	moving_avg_init(&st, width)
	defer moving_avg_destroy(h, &st)

	// Build initial window `[0 ..< width]`.
	for j in 0 ..< width {
		if tick != nil && !tick(tick_data) {
			return NULL, .Error
		}
		moving_avg_step(h, &st, items[j], false, ABSENT, items[:j + 1]) or_return
	}

	for i in 0 ..< count {
		if tick != nil && !tick(tick_data) {
			return NULL, .Error
		}
		if i > 0 {
			moving_avg_step(h, &st, items[i + width - 1], true, items[i - 1], items[i:i + width]) or_return
		}
		avg_v := moving_avg_emit(h, &st) or_return
		append_owned(h, &out, avg_v) or_return
	}
	return out, .Ok
}

// Single-pass cursor scan specialized per `$op`: zero intermediate array allocation on `.Node` arrays.
@(private = "file", require_results)
series_scan :: proc(h: ^Heap, v: Value, $op: Series_Scan_Op, tick: Series_Tick = nil, tick_data: rawptr = nil) -> (res: Value, status: Status) {
	if type_of(v) != .Array {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	n := length_of(h, v)
	if h.tainted {
		return NULL, .Error
	}
	cur := cursor_open(h, v) or_return
	defer cursor_close(&cur)

	out_cap := max(0, n - 1) when (op == .Deltas || op == .Pct_Change) else n
	out := make_array(h, out_cap) or_return
	defer if status != .Ok { release(h, out) }

	has_prev := false
	prev := ABSENT
	defer if has_prev { release(h, prev) }

	for {
		k, raw, more := cursor_next(h, &cur) or_return
		release(h, k)
		if !more {
			break
		}
		if tick != nil && !tick(tick_data) {
			release(h, raw)
			return NULL, .Error
		}
		if !is_number(raw) {
			err_st := fail(h, .Types, .Aggregate, raw)
			release(h, raw)
			return NULL, err_st
		}
		nv, nst := number_of(h, raw)
		release(h, raw)
		if nst != .Ok {
			return NULL, nst
		}
		ev, has_out := series_scan_step(h, op, &has_prev, &prev, nv) or_return
		if has_out {
			append_owned(h, &out, ev) or_return
		}
	}
	return out, .Ok
}

@(require_results)
cumsum :: proc(h: ^Heap, v: Value, tick: Series_Tick = nil, tick_data: rawptr = nil) -> (Value, Status) {
	return series_scan(h, v, .Cumsum, tick, tick_data)
}

@(require_results)
cummin :: proc(h: ^Heap, v: Value, tick: Series_Tick = nil, tick_data: rawptr = nil) -> (Value, Status) {
	return series_scan(h, v, .Cummin, tick, tick_data)
}

@(require_results)
cummax :: proc(h: ^Heap, v: Value, tick: Series_Tick = nil, tick_data: rawptr = nil) -> (Value, Status) {
	return series_scan(h, v, .Cummax, tick, tick_data)
}

@(require_results)
deltas :: proc(h: ^Heap, v: Value, tick: Series_Tick = nil, tick_data: rawptr = nil) -> (Value, Status) {
	return series_scan(h, v, .Deltas, tick, tick_data)
}

@(require_results)
pct_change :: proc(h: ^Heap, v: Value, tick: Series_Tick = nil, tick_data: rawptr = nil) -> (Value, Status) {
	return series_scan(h, v, .Pct_Change, tick, tick_data)
}
