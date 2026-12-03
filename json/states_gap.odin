package json

import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Gap-matched value states, gap learning, row lifecycle, and gap-retirement states of JSON's walk.

// The state that retires the row of the object whose key ends at `p` once the walk's misses pass their limit. Its
// members and the objects at its place in the tree match no more gaps, and an array holding it reads on without
// them, as its other objects are of that row. Other rows match on, against the limit less `GAP_MISS_FLOOR`.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_stop_gaps :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	stop_gaps(w, p, d)
	return #must_tail go_colon(p, end, d, ind, w, s0, s1, s2, GAP_OFF, on, T)
}

// `st_stop_gaps` after a key the hook answered `Skip` on.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_stop_gaps_skip :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	stop_gaps(w, p, d)
	return #must_tail st_skip_colon(p, end, d, ind, w, s0, s1, s2, GAP_OFF, on, T)
}

// Learns slot `m`'s gap around the key starting at `w.resume` and ending at `p`, then continues to its value, or
// retires the object's row when misses pass their limit.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_gap_learn :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	r := colon_fast(p, end)
	if gap_learn(w, m, w.resume, p, r) {
		stop_gaps(w, p, d)
		return #must_tail go_colon(p, end, d, ind, w, s0, s1, s2, GAP_OFF, on, T)
	}
	return #must_tail go_value(r, end, d, ind, w, s0, s1, s2, gap_next(m), on, T)
}

// `st_gap_learn` after a key the hook answered `Skip` on.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_gap_learn_skip :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	r := colon_fast(p, end)
	if gap_learn(w, m, w.resume, p, r) {
		stop_gaps(w, p, d)
		return #must_tail st_skip_colon(p, end, d, ind, w, s0, s1, s2, GAP_OFF, on, T)
	}
	return #must_tail go_skip_value(r, end, d, ind, w, s0, s1, s2, gap_next(m), on, T)
}

// Retires the row of the object `d` names, whose key ends at `p`, as `st_stop_gaps` does.
@(private)
stop_gaps :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), p: [^]u8, d: u64) {
	l := &w.stack[(d >> 1) - 1]
	if parent := u64(l^ >> 8); gaps_rows(parent) {
		w.gaps.child[parent & (GAP_DORMANT - 1)] = GAP_ROW_OFF
	}
	if u8(l^) == ']' {
		l^ = l^ & 0xFF | GAP_OFF << 8
	}
	w.gaps.misses = at(w, p) / GAP_MISS_BYTES
}

// The state at an object's open bracket whose parent slot has no row yet, the first object there, which reads its
// members on the row's dormant slots.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_open_new_row :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	row := gap_new_row(&w.gaps, m)
	return #must_tail go_open(p, end, d, ind, w, s0, s1, s2, GAP_DORMANT + row * GAP_MEMBERS, on, T)
}

// The state at an object's open bracket that is the second object at its parent slot's place, which reads its
// members on the row's dormant slots too, as a row learned from the second object pays only from the third.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_open_row_second :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	c := &w.gaps.child[m & (GAP_DORMANT - 1)]
	c^ -= GAP_DORMANT_MARK - GAP_SECOND_MARK
	return #must_tail go_open(p, end, d, ind, w, s0, s1, s2, GAP_DORMANT + u64(c^ - GAP_SECOND_MARK) * GAP_MEMBERS, on, T)
}

// The state at an object's open bracket that is the third object at its parent slot's place, whose row goes live:
// its slots are zeroed, the only write to them before a learn, and its members read on them.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_open_row_live :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail go_open(p, end, d, ind, w, s0, s1, s2, gap_row_live(&w.gaps, m), on, T)
}

// `st_after` once no gap matches, which reads a comma and the next member or the container's close. Only the states of
// a member whose gap matched enter it, so it is never at the root and has no root's end to read.
@(private, enable_target_feature = STATE_FEATURES)
st_after_unmatched :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_after_unmatched(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_after_unmatched :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	ind := ind
	pind := indent_ptr(w, &ind)
	q := indent_fast(T, p, end, pind, .Close)
	if q == nil {
		return #must_tail go_after_ws(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if q[0] == ',' {
		r := indent_fast(T, q[1:], end, pind, .Member)
		if r == nil {
			return #must_tail go_member_ws(q[1:], end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		if d & 1 != 0 {
			return #must_tail go_key(r, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		return #must_tail go_value(r, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if q[0] == ']' | u8(d & 1) << 5 {
		return #must_tail st_close(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	when S != .Json {
		return #must_tail st_spec_after(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	return #must_tail st_bad_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state at a string value whose member's gap matched, which matches the gap after it too.
@(private, enable_target_feature = STATE_FEATURES)
st_hit_string :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_hit_string(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_hit_string :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, stop, ok, escaped := string_short(T, p, end, '"')
	if !ok {
		if escaped {
			w.resume = stop
			return #must_tail go_string_escaped(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		if stop != nil {
			return #must_tail go_string_utf8(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		return #must_tail go_string(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	a := emit_string(w, on, &hs, .Value, p, q, tape.SPELLING_ASCII)
	if a == .Stop {
		return stopped(w, hs, q)
	}
	if grows(C, a) {
		return #must_tail st_grow_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	r, key, _ := gap_match(T, w, q, end, m)
	if r == nil {
		w.gap_lo = at(w, q)
		return #must_tail go_after_unmatched(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	a = gap_key(w, on, &hs, key, m)
	if a == .Stop {
		return stopped(w, hs, past_key(w, key))
	}
	if grows(C, a) {
		return #must_tail st_grow_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	when .Skips in C {
		if a == .Skip {
			return #must_tail go_skip_value(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
		}
	}
	#partial switch value_class(r[0]) {
	case .String:
		return #must_tail go_hit_string(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
	case .Number:
		return #must_tail go_hit_number(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
	case .Literal:
		return #must_tail go_hit_literal(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
	}
	return #must_tail go_value(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
}

// The state at a number value whose member's gap matched, which matches the gap after it too.
@(private, enable_target_feature = STATE_FEATURES)
st_hit_number :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_hit_number(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_hit_number :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, spelling, kind := hook_number(p, end, H, C, S)
	if kind != .None {
		when S == .Json5 {
			return #must_tail st_number5(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		} else {
			if .Non_Finite in w.tolerate {
				return #must_tail st_number5(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
		}
		return fault(w, hs, q, kind)
	}
	if too_wide(p, q) {
		return fault(w, hs, p, .Too_Wide)
	}
	a := emit(w, on, &hs, .Number, .Value, p, q, spelling)
	if a == .Stop {
		return stopped(w, hs, q)
	}
	if grows(C, a) {
		return #must_tail st_grow_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	r, key, _ := gap_match(T, w, q, end, m)
	if r == nil {
		w.gap_lo = at(w, q)
		return #must_tail go_after_unmatched(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	a = gap_key(w, on, &hs, key, m)
	if a == .Stop {
		return stopped(w, hs, past_key(w, key))
	}
	if grows(C, a) {
		return #must_tail st_grow_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	when .Skips in C {
		if a == .Skip {
			return #must_tail go_skip_value(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
		}
	}
	#partial switch value_class(r[0]) {
	case .String:
		return #must_tail go_hit_string(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
	case .Number:
		return #must_tail go_hit_number(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
	case .Literal:
		return #must_tail go_hit_literal(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
	}
	return #must_tail go_value(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
}

// The state at a literal value whose member's gap matched, which matches the gap after it too.
@(private, enable_target_feature = STATE_FEATURES)
st_hit_literal :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_hit_literal(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_hit_literal :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, k := literal(p, end)
	if q == nil {
		return #must_tail st_bad_literal(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	a := emit(w, on, &hs, k, .Value, p, q, 0)
	if a == .Stop {
		return stopped(w, hs, q)
	}
	if grows(C, a) {
		return #must_tail st_grow_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	r, key, _ := gap_match(T, w, q, end, m)
	if r == nil {
		w.gap_lo = at(w, q)
		return #must_tail go_after_unmatched(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	a = gap_key(w, on, &hs, key, m)
	if a == .Stop {
		return stopped(w, hs, past_key(w, key))
	}
	if grows(C, a) {
		return #must_tail st_grow_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	when .Skips in C {
		if a == .Skip {
			return #must_tail go_skip_value(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
		}
	}
	#partial switch value_class(r[0]) {
	case .String:
		return #must_tail go_hit_string(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
	case .Number:
		return #must_tail go_hit_number(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
	case .Literal:
		return #must_tail go_hit_literal(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
	}
	return #must_tail go_value(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
}
