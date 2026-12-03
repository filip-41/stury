package json

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// String value and key states of JSON's walk, entered from `st_value` and `st_key` when the short inline probe misses.

// The state at a value string that `string_short` refused, with no backslash in its first 32 bytes. `string_lean` is
// inlined, so a plain ASCII string makes no call. It reads on past those 32 bytes, which `string_short` judged, when the
// text holds them: that is the only way it is entered, a probe that is short of the text's end returns at once without
// judging a byte.
@(private, enable_target_feature = STATE_FEATURES)
st_string :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_string(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_string :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, escape, ok, escaped := string_lean(T, p[32:] if intrinsics.ptr_sub(end, p) > 32 else p, end, '"')
	if !ok {
		if escaped {
			w.resume = escape
			return #must_tail go_string_escaped(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		return #must_tail st_string_long(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if too_wide(p, q) {
		return fault(w, hs, p, .Too_Wide)
	}
	a := emit_string(w, on, &hs, .Value, p, q, tape.SPELLING_ASCII)
	if a == .Stop {
		return stopped(w, hs, q)
	}
	if grows(C, a) {
		return #must_tail st_grow_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state at a value string whose first escape is at `w.resume`.
@(private, enable_target_feature = STATE_FEATURES)
st_string_escaped :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_string_escaped(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_string_escaped :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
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
				return #must_tail go_string_escaped_utf8(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
		}
		return #must_tail st_string_long(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if too_wide(p, q) {
		return fault(w, hs, p, .Too_Wide)
	}
	a := emit_string(w, on, &hs, .Value, p, q, tape.SPELLING_DECODE)
	if a == .Stop {
		return stopped(w, hs, q)
	}
	if grows(C, a) {
		return #must_tail st_grow_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state at a value string whose first 64-byte escaped block from `w.resume` had valid escapes and a closing quote
// but failed `ctl` on non-ASCII bytes. Kept as a separate tail-called state so `st_string_escaped` stays 0-frame.
@(private, enable_target_feature = STATE_FEATURES)
st_string_escaped_utf8 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_string_escaped_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_string_escaped_utf8 :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	when !NO_SIMD {
		q, ok := string_escaped_utf8(T, w.resume)
		if !ok {
			return #must_tail st_string_long(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		if too_wide(p, q) {
			return fault(w, hs, p, .Too_Wide)
		}
		a := emit_string(w, on, &hs, .Value, p, q, tape.SPELLING_DECODE)
		if a == .Stop {
			return stopped(w, hs, q)
		}
		if grows(C, a) {
			return #must_tail st_grow_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	} else {
		return #must_tail st_string_long(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
}

// The state at a value string whose first byte past printable ASCII is no backslash, within 32 bytes.
// Caller guarantees `ptr_sub(end, p) > 32` so `string_utf8` may load 32 bytes unchecked from `p[1:]`.
@(private, enable_target_feature = STATE_FEATURES)
st_string_utf8 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_string_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_string_utf8 :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, ok := string_utf8(T, p)
	if !ok {
		return #must_tail st_string_long(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	a := emit_string(w, on, &hs, .Value, p, q, 0)
	if a == .Stop {
		return stopped(w, hs, q)
	}
	if grows(C, a) {
		return #must_tail st_grow_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state at a value string past ASCII, or one the faster readers refused.
@(private, enable_target_feature = STATE_FEATURES)
st_string_long :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, spelling, kind := string_long(w, p, end)
	if kind != .None {
		return fault(w, hs, q, kind)
	}
	if too_wide(p, q) {
		return fault(w, hs, p, .Too_Wide)
	}
	a := emit_string(w, on, &hs, .Value, p, q, spelling)
	if a == .Stop {
		return stopped(w, hs, q)
	}
	if grows(C, a) {
		return #must_tail st_grow_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state at a key `string_probe` refused, longer than `PROBE_MAX` or past printable ASCII. It reads on past the
// `PROBE_MAX` bytes the probe judged, as `st_string` does for `string_short`'s.
@(private, enable_target_feature = STATE_FEATURES)
st_key_string :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_key_string(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_key_string :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, escape, ok, escaped := string_lean(T, p[PROBE_MAX:] if intrinsics.ptr_sub(end, p) > PROBE_MAX else p, end, '"')
	if !ok {
		if escaped {
			w.resume = escape
			return #must_tail go_key_string_escaped(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		return #must_tail st_key_string_long(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if too_wide(p, q) {
		return fault(w, hs, p, .Too_Wide)
	}
	a := emit_string(w, on, &hs, .Key, p, q, tape.SPELLING_ASCII)
	if a == .Stop {
		return stopped(w, hs, q)
	}
	if grows(C, a) {
		return #must_tail st_grow_key(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	when .Skips in C {
		if a == .Skip {
			return #must_tail st_skip_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
		}
	}
	return #must_tail go_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
}

// The state at a key whose first escape is at `w.resume`.
@(private, enable_target_feature = STATE_FEATURES)
st_key_string_escaped :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_key_string_escaped(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_key_string_escaped :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, at, credit, ok := key_escaped_head(w.resume, end)
	if !ok {
		q, ok = string_escaped(T, at, end, '"')
	}
	if !ok {
		return #must_tail st_key_string_long(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if too_wide(p, q) {
		return fault(w, hs, p, .Too_Wide)
	}
	when .Credits in C {
		#assert(PROBE_MAX <= int(max(u8)))
		w.hooks.credit = u8(credit)
	} else {
		_ = credit
	}
	a := emit_string(w, on, &hs, .Key, p, q, tape.SPELLING_DECODE)
	when .Credits in C {
		w.hooks.credit = 0
	}
	if a == .Stop {
		return stopped(w, hs, q)
	}
	if grows(C, a) {
		return #must_tail st_grow_key(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	when .Skips in C {
		if a == .Skip {
			return #must_tail st_skip_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
		}
	}
	return #must_tail go_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
}

// The state at a key whose first byte past printable ASCII is no backslash, within `PROBE_MAX` bytes.
// Caller guarantees `ptr_sub(end, p) > 32` (enforced by `string_probe` since `PROBE_MAX >= 32`) so `string_utf8` may
// load 32 bytes unchecked from `p[1:]`.
#assert(PROBE_MAX >= 32)
@(private, enable_target_feature = STATE_FEATURES)
st_key_string_utf8 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_key_string_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_key_string_utf8 :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, ok := string_utf8(T, p)
	if !ok {
		return #must_tail st_key_string_long(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	a := emit_string(w, on, &hs, .Key, p, q, 0)
	if a == .Stop {
		return stopped(w, hs, q)
	}
	if grows(C, a) {
		return #must_tail st_grow_key(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	when .Skips in C {
		if a == .Skip {
			return #must_tail st_skip_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
		}
	}
	return #must_tail go_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
}

// The state at a key past ASCII, or one the faster readers refused.
@(private, enable_target_feature = STATE_FEATURES)
st_key_string_long :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, spelling, kind := string_long(w, p, end)
	if kind != .None {
		return fault(w, hs, q, kind)
	}
	if too_wide(p, q) {
		return fault(w, hs, p, .Too_Wide)
	}
	a := emit_string(w, on, &hs, .Key, p, q, spelling)
	if a == .Stop {
		return stopped(w, hs, q)
	}
	if grows(C, a) {
		return #must_tail st_grow_key(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	when .Skips in C {
		if a == .Skip {
			return #must_tail st_skip_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
		}
	}
	return #must_tail go_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
}
