package json

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Post-value, close, and scalar/member run states of JSON's walk.

// The state right after a value, which reads a comma and the next member, the container's close, or the root's end.
@(private, enable_target_feature = STATE_FEATURES)
st_after :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_after(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
after_delim :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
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

@(private)
do_after :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	if d < 2 {
		return done(w, hs, p)
	}
	if gaps_on(m) {
		if d & 1 != 0 {
			if r, key, _ := gap_match(T, w, p, end, m); r != nil {
				a := gap_key(w, on, &hs, key, m)
				if a == .Stop {
					return stopped(w, hs, past_key(w, key))
				}
				if grows(C, a) {
					return #must_tail st_grow_after(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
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
			w.gap_lo = at(w, p)
		}
	}
	return #must_tail after_delim(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// `st_after` where white space follows the value.
@(private, enable_target_feature = STATE_FEATURES)
st_after_ws :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_after_ws(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_after_ws :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	ind := ind
	pind := indent_ptr(w, &ind)
	q := skip_indent(T, p, end, pind, .Close)
	if q >= end {
		return fault(w, hs, end, .Truncated)
	}
	if q[0] == ',' {
		return #must_tail go_member_ws(q[1:], end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if q[0] == ']' | u8(d & 1) << 5 {
		return #must_tail st_close(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	when S != .Json {
		return #must_tail st_spec_after(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	return #must_tail st_bad_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state right after a comma, at white space or the text's end.
@(private, enable_target_feature = STATE_FEATURES)
st_member_ws :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_member_ws(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_member_ws :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	ind := ind
	pind := indent_ptr(w, &ind)
	q := skip_indent(T, p, end, pind, .Member)
	if d & 1 != 0 {
		return #must_tail go_key(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	return #must_tail go_value(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state at the close bracket of container `d`, which reads the run of closes after it too.
@(private, enable_target_feature = STATE_FEATURES)
st_close :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	p := p
	// The depth is carried apart from the kind bit, so the next close does not wait on the stack's load.
	depth := d >> 1
	stack := w.stack
	when !LAX && H == build.Builder {
		if on == build.builder_hook || on == build.builder_hook_facts {
			h := w.hooks
			nodes := raw_data(h.doc.nodes)
			opens := raw_data(h.stack)
			cur := u32((uintptr(hs.a) - uintptr(nodes)) / size_of(tape.Node))
			last_open: tape.Node_Index
			for {
				open := u32(hs.b >> 32)
				count := u32(hs.b)
				last_open = tape.Node_Index(open)
				n := &nodes[open]
				n.n = cur - open
				n.spelling = u16(min(count, u32(tape.MAX_CHILDREN)))
				if intrinsics.expect(count >= u32(tape.MAX_CHILDREN), false) {
					counts := (^runtime.Raw_Dynamic_Array)(&h.counts)
					cn := counts.len
					([^]tape.Child_Count)(counts.data)[cn] = {tape.Node_Index(open), count}
					counts.len = cn + 1
				}
				hs.c -= 1
				hs.b = opens[hs.c]
				depth -= 1
				p = p[1:]
				if depth == 0 || p >= end || u32(p[0]) != stack[depth] & 0xFF {
					break
				}
			}
			if on == build.builder_hook_facts {
				h.closed = last_open
			}
			top := stack[depth]
			return #must_tail go_after(p, end, depth << 1 | u64(top >> 5 & 1), ind, w, hs.a, hs.b, hs.c, u64(top >> 8), on, T)
		}
	}
	for {
		if emit(w, on, &hs, .End, .Value, p, p[1:], 0) == .Stop {
			return stopped(w, hs, p[1:])
		}
		depth -= 1
		p = p[1:]
		if depth == 0 || p >= end || u32(p[0]) != stack[depth] & 0xFF {
			break
		}
	}
	top := stack[depth]
	return #must_tail go_after(p, end, depth << 1 | u64(top >> 5 & 1), ind, w, hs.a, hs.b, hs.c, u64(top >> 8), on, T)
}

// The state right after a number in an array, or without gap matching in an object. Runs of numbers in an array go on
// in `st_number_run`, and runs of flush members with number values in `st_member_run`.
@(private, enable_target_feature = STATE_FEATURES)
st_after_number :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_after_number(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_after_number :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	ind := ind
	pind := indent_ptr(w, &ind)
	if d < 2 {
		return done(w, hs, p)
	}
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
			if !gaps_on(m) {
				// The run is faster when a member follows its comma flush. An indented member is faster through
				// `st_key`.
				if r == q[1:] {
					return #must_tail go_member_run(r, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
				}
			}
			return #must_tail go_key(r, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		if r[0] == '-' || r[0] - '0' < 10 {
			return #must_tail st_number_run(r, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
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

// The state at a number after a comma in an array, which reads numbers while each is followed by a comma and, after at
// most one space, another number. Requires `d >= 2 && d & 1 == 0` (inside an array), relied on when entering
// `st_number_blocks` on `q[0] == ']'`.
@(private, enable_target_feature = STATE_FEATURES)
st_number_run :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	p := p
	q: [^]u8
	for {
		spelling: u16
		kind: tape.Fault_Kind
		q, spelling, kind = hook_number(p, end, H, C, S)
		if kind != .None {
			if number_allows_non_finite(w) {
				return #must_tail st_number5(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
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
		if intrinsics.ptr_sub(end, q) <= 2 || q[0] != ',' {
			// No_Hooks skips token/budget/piece hooks, so it enters blocks only when !LAX.
			when .Number_Blocks in C && (H != hook.No_Hooks || !LAX) {
				if intrinsics.ptr_sub(end, q) >= 64 && q[2] == '[' && q[0] == ']' && q[1] == ',' {
					return #must_tail st_number_blocks(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
				}
			}
			break
		}
		r := q[1:]
		if r[0] == ' ' {
			r = r[1:]
		}
		if r[0] != '-' && r[0] - '0' >= 10 {
			break
		}
		p = r
	}
	return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state at a key flush after a comma, which reads flush members with number values. A walk with gaps matches them
// in `st_after` instead.
@(private, enable_target_feature = STATE_FEATURES)
st_member_run :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_member_run(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_member_run :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	p, m := p, m
	// The slot advances by one a member up to its row's last slot, so it is the run's start plus the members read,
	// clamped where the run leaves.
	last := m | (GAP_MEMBERS - 1)
	run := m
	for {
		m = min(run, last)
		if p >= end || p[0] != '"' {
			return #must_tail go_key(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		q: [^]u8
		a := hook.Action.Next
		when .Expects in C {
			q = expected_at(hs.b, p, end)
		}
		if q != nil {
			when LAX {
				if !take_node(w, at(w, p[1:])) {
					return stopped(w, hs, q)
				}
			}
			hs.b += hook.EXPECTED_STRIDE
		} else {
			stop: [^]u8
			ok, escaped: bool
			q, stop, ok, escaped = string_probe(T, p, end)
			if !ok {
				if escaped {
					w.resume = stop
					return #must_tail go_key_string_escaped(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
				}
				if stop != nil {
					return #must_tail go_key_string_utf8(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
				}
				return #must_tail go_key_string(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
			a = emit_string(w, on, &hs, .Key, p, q, tape.SPELLING_ASCII)
			if a == .Stop {
				return stopped(w, hs, q)
			}
			if grows(C, a) {
				return #must_tail st_grow_key(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
		}
		// The value's slot, the next, so a dormant row stays in step with the slots its later objects match.
		value := min(run + 1, last)
		r := colon_fast(q, end)
		if r == nil {
			when .Skips in C {
				if a == .Skip {
					return #must_tail st_skip_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, value, on, T)
				}
			}
			return #must_tail go_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, value, on, T)
		}
		// A number the hook skips at its key is judged in the run with no token.
		skip := false
		when .Skips in C {
			skip = a == .Skip
		}
		if r[0] != '-' && r[0] - '0' >= 10 {
			if skip {
				return #must_tail go_skip_value(r, end, d, ind, w, hs.a, hs.b, hs.c, value, on, T)
			}
			return #must_tail go_value(r, end, d, ind, w, hs.a, hs.b, hs.c, value, on, T)
		}
		n, spelling, kind := hook_number(r, end, H, C, S)
		if kind != .None {
			if skip {
				return #must_tail go_skip_value(r, end, d, ind, w, hs.a, hs.b, hs.c, value, on, T)
			}
			if number_allows_non_finite(w) {
				return #must_tail st_number5(r, end, d, ind, w, hs.a, hs.b, hs.c, value, on, T)
			}
			return fault(w, hs, n, kind)
		}
		if too_wide(r, n) {
			return fault(w, hs, r, .Too_Wide)
		}
		if !skip {
			a = emit(w, on, &hs, .Number, .Value, r, n, spelling)
			if a == .Stop {
				return stopped(w, hs, n)
			}
			if grows(C, a) {
				return #must_tail st_grow_value(r, end, d, ind, w, hs.a, hs.b, hs.c, value, on, T)
			}
		} else {
			when LAX {
				if !take_node(w, at(w, r)) {
					return stopped(w, hs, n)
				}
			}
		}
		if n >= end || n[0] != ',' {
			return #must_tail go_after_number(n, end, d, ind, w, hs.a, hs.b, hs.c, value, on, T)
		}
		next := n[1:]
		if next >= end || next[0] <= ' ' {
			return #must_tail go_member_ws(next, end, d, ind, w, hs.a, hs.b, hs.c, value, on, T)
		}
		p = next
		run += 1
	}
}
