#+build amd64
package json

import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// AVX2 / BMI2 (`.V3`) specializations of the walk's hot states, entered once at `enter` / `enter_member` when
// `!LAX && w.tier == .V3`. Each is a thin `#force_no_inline` wrapper carrying `kernel.FEATURES[.V3]` around the shared
// `#force_inline` `do_*` body, matching `tier_check.py`'s `json::(?:\[[^\]]+\]::)?\w+_v3(?::|$)` root pattern.

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_value_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_value(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_key_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_key(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_colon_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_colon(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_open_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_open(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_open_ws_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_open_ws(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_after_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_after(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_after_ws_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_after_ws(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_member_ws_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_member_ws(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_after_number_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_after_number(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_member_run_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_member_run(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_after_unmatched_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_after_unmatched(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_hit_string_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_hit_string(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_hit_number_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_hit_number(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_hit_literal_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_hit_literal(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_string_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_string(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_string_escaped_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_string_escaped(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_string_escaped_utf8_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_string_escaped_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_string_utf8_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_string_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_key_string_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_key_string(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_key_string_escaped_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_key_string_escaped(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_key_string_utf8_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_key_string_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_skip_value_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_skip_value(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_skip_string_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_skip_string(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_skip_string_escaped_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_skip_string_escaped(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_skip_string_escaped_utf8_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_skip_string_escaped_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private, enable_target_feature = kernel.FEATURES[.V3])
st_skip_string_utf8_v3 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_skip_string_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
}
