package json

import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Tier-aware tail-call dispatchers for the walk's hot states. On `amd64` when `!LAX && T != STATE_TIER`, each jumps to
// the AVX2 `.V3` specialization in `states_v3_amd64.odin`; on all other targets and tiers, each jumps straight to the
// floor-tier state with zero extra codegen.

@(private)
go_value :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_value_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_value(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_key :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_key_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_key(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_colon :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_colon_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_colon(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_open :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_open_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_open(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_open_ws :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_open_ws_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_open_ws(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_after :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_after_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_after(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_after_ws :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_after_ws_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_after_ws(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_member_ws :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_member_ws_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_member_ws(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_after_number :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_after_number_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_after_number(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_member_run :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_member_run_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_member_run(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_after_unmatched :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_after_unmatched_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_after_unmatched(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_hit_string :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_hit_string_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_hit_string(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_hit_number :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_hit_number_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_hit_number(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_hit_literal :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_hit_literal_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_hit_literal(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_string :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_string_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_string(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_string_escaped :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_string_escaped_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_string_escaped(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_string_escaped_utf8 :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_string_escaped_utf8_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_string_escaped_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_string_utf8 :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_string_utf8_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_string_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_key_string :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_key_string_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_key_string(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_key_string_escaped :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_key_string_escaped_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_key_string_escaped(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_key_string_utf8 :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_key_string_utf8_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_key_string_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_skip_value :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_skip_value_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_skip_value(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_skip_string :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_skip_string_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_skip_string(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_skip_string_escaped :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_skip_string_escaped_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_skip_string_escaped(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_skip_string_escaped_utf8 :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_skip_string_escaped_utf8_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_skip_string_escaped_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}

@(private)
go_skip_string_utf8 :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when ODIN_ARCH == .amd64 && !LAX && T != STATE_TIER {
		return #must_tail st_skip_string_utf8_v3(p, end, d, ind, w, s0, s1, s2, m, on, T)
	} else {
		return #must_tail st_skip_string_utf8(p, end, d, ind, w, s0, s1, s2, m, on, T)
	}
}
