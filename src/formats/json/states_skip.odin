package json

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Skip, keep, and rest states of JSON's walk, entered when a hook with `.Skips` or `.Keeps` answers `Skip`, `Keep`,
// `Keep_Stubs`, or `Rest`.

// `st_colon` after a key the hook answered `Skip` on, whose value gives no token. Comments before the colon are given.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_skip_colon :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, kind := colon(STATE_TIER, p, end)
	when S != .Json {
		if kind == .Bad_Char && opens_run(q, end, S) {
			r, done, result := comments_before(w, on, &hs, q, end, 0, RUN_COLON)
			if done {
				return result
			}
			q, kind = colon(STATE_TIER, r, end)
		}
		if kind == .Bad_Char {
			kind = piece_short(w, q, end, .Bad_Char)
		}
	}
	if kind != .None {
		return fault(w, hs, q, kind, .Colon if kind == .Bad_Char else .None)
	}
	return #must_tail go_skip_value(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state at the open bracket `p` of a container a hook skips. Judges what it holds with no hooks, gives its `End`
// and goes on after it.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_skip_open :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	r := pass_over(w, p, end, d, ind, hs, m, true)
	if u8(r) != 0 {
		w.regs^ = hs
		return r
	}
	q := w.base[u64(r) >> 16:]
	if emit(w, on, &hs, .End, .Value, q[-1:], q, 0) == .Stop {
		return stopped(w, hs, q)
	}
	return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state at the value of a member whose key the hook answered `Skip`, past white space. Judges it with no token: a
// short string, a number or a literal here, a longer, escaped or UTF-8 string in `st_skip_string*`, and any other value
// via `st_skip_pass` (`pass_over`). Kept free of non-tail calls so every fast path runs with a zero-byte stack frame.
@(private, enable_target_feature = STATE_FEATURES)
st_skip_value :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_skip_value(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_skip_value :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	if p >= end {
		return fault(w, hs, end, .Truncated)
	}
	when S != .Json {
		if opens_run(p, end, S) {
			return #must_tail st_skip_comments(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
	}
	#partial switch value_class(p[0]) {
	case .String:
		q, stop, ok, escaped := string_short(T, p, end, '"')
		if !ok {
			if escaped {
				w.resume = stop
				return #must_tail go_skip_string_escaped(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
			// A byte past ASCII or a control byte, which `st_skip_string` would only find again.
			if stop != nil {
				return #must_tail go_skip_string_utf8(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
			return #must_tail go_skip_string(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		when LAX {
			if !take_node(w, at(w, p[1:])) {
				return stopped(w, hs, q)
			}
		}
		// While values repeat a length this branch is predicted, so the next state starts on `guess` without waiting on the load.
		guess := p[w.skip_len:]
		if q == guess {
			return #must_tail go_after(guess, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		w.skip_len = u64(intrinsics.ptr_sub(q, p))
		return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	case .Number:
		if q, _, kind := tape.number_scan(p, end, false, S == .Json5); kind == .None && !too_wide(p, q) {
			when LAX {
				if !take_node(w, at(w, p)) {
					return stopped(w, hs, q)
				}
			}
			if gaps_on(m) {
				return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
			return #must_tail go_after_number(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
	case .Literal:
		if q, _ := literal(p, end); q != nil {
			when LAX {
				if !take_node(w, at(w, p)) {
					return stopped(w, hs, q)
				}
			}
			return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
	case .Map, .Array:
		return #must_tail st_skip_pass(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	case:
		// The bytes past JSON's that open a value of JSON5 or of `.Non_Finite`.
		switch p[0] {
		case '\'', '+', '.', 'I', 'N':
		case:
			return #must_tail go_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
	}
	return #must_tail st_skip_pass(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// Reads the comment and white-space run before a skipped value out of line so `st_skip_value` keeps a zero-byte frame.
@(private = "file", cold, enable_target_feature = STATE_FEATURES)
st_skip_comments :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, done, result := comments_before(w, on, &hs, p, end, 0, RUN_VALUE)
	if done {
		return result
	}
	return #must_tail go_skip_value(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// Passes a skipped container or unrecognized scalar to `pass_over` out of line so `st_skip_value` keeps a zero-byte frame.
@(private = "file", enable_target_feature = STATE_FEATURES)
st_skip_pass :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	r := pass_over(w, p, end, d, ind, hs, m, false)
	if u8(r) != 0 {
		w.regs^ = hs
		return r
	}
	return #must_tail go_after(w.base[u64(r) >> 16:], end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The skipped-string counterpart of `st_string`, judging the string without emitting a token or storing a stack frame.
@(private, enable_target_feature = STATE_FEATURES)
st_skip_string :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_skip_string(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_skip_string :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, escape, ok, escaped := string_lean(T, p[32:] if intrinsics.ptr_sub(end, p) > 32 else p, end, '"')
	if !ok {
		if escaped {
			w.resume = escape
			return #must_tail go_skip_string_escaped(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		return #must_tail st_skip_string_long(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if too_wide(p, q) {
		return fault(w, hs, p, .Too_Wide)
	}
	when LAX {
		if !take_node(w, at(w, p[1:])) {
			return stopped(w, hs, q)
		}
	}
	return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The skipped-string counterpart of `st_string_escaped`, judging escapes from `w.resume` with no stack frame.
@(private, enable_target_feature = STATE_FEATURES)
st_skip_string_escaped :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_skip_string_escaped(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_skip_string_escaped :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q: [^]u8
	ok, utf8_tail: bool
	when S == .Json5 {
		if w.refused < BLOCK_RETIRE {
			q, ok, utf8_tail = string_escaped_scan(T, w.resume, end, '"', true)
		}
	} else {
		q, ok, utf8_tail = string_escaped_scan(T, w.resume, end, '"', true)
	}
	if !ok {
		when !NO_SIMD {
			if utf8_tail {
				return #must_tail go_skip_string_escaped_utf8(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
		}
		return #must_tail st_skip_string_long(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if too_wide(p, q) {
		return fault(w, hs, p, .Too_Wide)
	}
	when LAX {
		if !take_node(w, at(w, p[1:])) {
			return stopped(w, hs, q)
		}
	}
	return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The skipped-string counterpart of `st_string_escaped_utf8`.
@(private, enable_target_feature = STATE_FEATURES)
st_skip_string_escaped_utf8 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_skip_string_escaped_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_skip_string_escaped_utf8 :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	when !NO_SIMD {
		q, ok := string_escaped_utf8(T, w.resume)
		if !ok {
			return #must_tail st_skip_string_long(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		if too_wide(p, q) {
			return fault(w, hs, p, .Too_Wide)
		}
		when LAX {
			if !take_node(w, at(w, p[1:])) {
				return stopped(w, hs, q)
			}
		}
		return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	} else {
		return #must_tail st_skip_string_long(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
}

// The skipped-string counterpart of `st_string_utf8`.
@(private, enable_target_feature = STATE_FEATURES)
st_skip_string_utf8 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_skip_string_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_skip_string_utf8 :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, ok := string_utf8(T, p)
	if !ok {
		return #must_tail st_skip_string_long(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	when LAX {
		if !take_node(w, at(w, p[1:])) {
			return stopped(w, hs, q)
		}
	}
	return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The skipped-string counterpart of `st_string_long`.
@(private = "file", enable_target_feature = STATE_FEATURES)
st_skip_string_long :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, _, kind := string_long(w, p, end)
	if kind != .None {
		return fault(w, hs, q, kind)
	}
	if too_wide(p, q) {
		return fault(w, hs, p, .Too_Wide)
	}
	when LAX {
		if !take_node(w, at(w, p[1:])) {
			return stopped(w, hs, q)
		}
	}
	return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state at the open bracket `p` of a container a scan keeps whole. The scanner's builder stores the container,
// and the hook is given its `End`.
@(private, enable_target_feature = STATE_FEATURES)
st_keep_open :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	r := keep_over(w, p, end, d, ind, &hs, m, false)
	if u8(r) != 0 {
		return r
	}
	q := w.base[u64(r) >> 16:]
	if emit(w, on, &hs, .End, .Value, q[-1:], q, 0) == .Stop {
		return stopped(w, hs, q)
	}
	return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// `st_keep_open` for an object a scan keeps as its members, each container value as one node.
@(private, enable_target_feature = STATE_FEATURES)
st_keep_stubs_open :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	r := keep_over(w, p, end, d, ind, &hs, m, true)
	if u8(r) != 0 {
		return r
	}
	q := w.base[u64(r) >> 16:]
	if emit(w, on, &hs, .End, .Value, q[-1:], q, 0) == .Stop {
		return stopped(w, hs, q)
	}
	return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state at the open bracket `p` of a container once a hook wants no more tokens. Judges the rest of the text in
// the same walk with no hooks.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_rest :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	// A walk's hooks are behind a pointer, so a walk with `No_Hooks` has the same layout, its stack and gaps included.
	#assert(size_of(Walk(S, H, LAX, C)) == size_of(Walk(S, hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS)))
	when LAX {
		w.steps[0] += 1 // the container's step, taken again as its bracket is read again
		w.nodes[0] += 1 // the container's node, taken again as its bracket is read again
	}
	w.rested = true
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return st_value_v3(p, end, d, ind, (^Walk(S, hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS))(w), s0, s1, s2, m, hook.no_hook, T)
	} else {
		return st_value(p, end, d, ind, (^Walk(S, hook.No_Hooks, LAX, hook.NO_HOOKS_CAPS))(w), s0, s1, s2, m, hook.no_hook, T)
	}
}
