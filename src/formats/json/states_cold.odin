package json

import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Cold growth, stack-deepening, and fault-classification states of JSON's walk.

// The states that grow the hook's room for nodes after `emit` answered `Grow` for a token, and walk again from that
// token's value, key, or the `st_open` or `st_after` whose gap match gave the key. A growth refused stops the walk at
// `p`.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_grow_value :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	if !grow_room(w, &hs) {
		return stopped(w, hs, p)
	}
	return #must_tail go_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

@(private, cold, enable_target_feature = STATE_FEATURES)
st_grow_key :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	if !grow_room(w, &hs) {
		return stopped(w, hs, p)
	}
	return #must_tail go_key(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

@(private, cold, enable_target_feature = STATE_FEATURES)
st_grow_open :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	if !grow_room(w, &hs) {
		return stopped(w, hs, p)
	}
	return #must_tail go_open(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

@(private, cold, enable_target_feature = STATE_FEATURES)
st_grow_after :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	if !grow_room(w, &hs) {
		return stopped(w, hs, p)
	}
	return #must_tail go_after(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state at an open bracket past the levels the walk holds.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_deepen :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	if k := deepen(w, &hs, p, s2); k != 0 {
		return too_deep(w, hs, p, k)
	}
	return #must_tail go_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

@(private, cold, enable_target_feature = STATE_FEATURES)
st_deepen_run :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	if k := deepen(w, &hs, p, s2); k != 0 {
		return too_deep(w, hs, p, k)
	}
	return #must_tail st_open_run(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The fault of a literal that `literal` refused, at the first byte that breaks its word.
@(private = "file", cold)
literal_fault :: #force_no_inline proc "contextless" (p, end: [^]u8) -> (q: [^]u8, kind: tape.Fault_Kind) #no_bounds_check {
	word := "true" if p[0] == 't' else ("false" if p[0] == 'f' else "null")
	for i in 0 ..< len(word) {
		q = p[i:]
		if q >= end {
			return end, .Truncated
		}
		if q[0] != word[i] {
			return q, .Bad_Char
		}
	}
	return p[len(word):], .Bad_Char
}

@(private, cold, enable_target_feature = STATE_FEATURES)
st_bad_literal :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	q, kind := literal_fault(p, end)
	return fault(w, hook.Regs{s0, s1, s2}, q, kind, .Literal if kind == .Bad_Char else .None)
}

// `p` is where a value must start, at a byte that starts none. The fault's detail is chosen here, so the states that
// send a fault here compile none of that choice.

@(private, cold, enable_target_feature = STATE_FEATURES)
st_bad_value :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	when S != .Json5 {
		if .Non_Finite in w.tolerate && (p[0] == '+' || p[0] == 'I' || p[0] == 'N') {
			return #must_tail st_number5(p, end, d, ind, w, s0, s1, s2, m, on, T)
		}
	}
	kind := piece_short(w, p, end, .Bad_Char)
	return fault(w, hook.Regs{s0, s1, s2}, p, kind, value_detail(p, end, d) if kind == .Bad_Char else .None)
}

// `st_bad_value` where an object's key must start.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_bad_key :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return fault(w, hook.Regs{s0, s1, s2}, p, .Bad_Char, key_detail(p, end))
}

// `st_bad_value` after a value, at a byte that is no comma and no close of its container.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_bad_after :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return fault(w, hook.Regs{s0, s1, s2}, p, .Bad_Char, after_detail(p, d))
}
