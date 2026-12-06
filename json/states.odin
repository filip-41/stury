package json

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// The walk's entry, key, colon, and container-open states, one procedure per place in the grammar. Each takes the
// cursor `p`, `end` one past the text, `d` the depth shifted left once with the open container's kind in bit 0 (1 for
// an object), `ind` the predicted indent (in `Walk.ind` on AMD64 via zero-sized `Indent_Arg`, live register elsewhere),
// `w` the rest of the walk, `s0`, `s1` and `s2` the hook's registers, `m` the open object's gap slot, dormant or past
// the table where it matches no gaps (members.odin), and `$T` the kernel tier. Post-value, string, gap, skip/keep, and
// cold states live in `states_after.odin`, `states_string.odin`, `states_gap.odin`, `states_skip.odin`, and `states_cold.odin`.

// The state at the start of a value, past white space.
@(private, enable_target_feature = STATE_FEATURES)
st_value :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_value(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_value :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	if p >= end {
		return fault(w, hs, end, .Truncated)
	}
	// Branches on the first byte's class, so `true`, `false` and `null` share a branch.
	#partial switch value_class(p[0]) {
	case .String:
		q, stop, ok, escaped := string_short(T, p, end, '"')
		if !ok {
			if escaped {
				w.resume = stop
				return #must_tail go_string_escaped(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
			// A byte past ASCII or a control byte, which `st_string` would only find again.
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
		return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	case .Number:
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
		if gaps_on(m) {
			if d & 1 != 0 {
				return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
		}
		return #must_tail go_after_number(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	case .Literal:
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
		return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	case .Map:
		if d >> 1 >= w.depth {
			return #must_tail st_deepen(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		w.stack[d >> 1] = level(d, m)
		a := emit(w, on, &hs, .Object, .Value, p, p[1:], 0)
		if a == .Stop {
			return stopped(w, hs, p[1:])
		}
		if grows(C, a) {
			return #must_tail st_grow_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		when .Skips in C {
			if a == .Skip {
				return #must_tail st_skip_open(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
			if a == .Rest {
				return #must_tail st_rest(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
			when .Keeps in C {
				if a == .Keep {
					return #must_tail st_keep_open(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
				}
				if a == .Keep_Stubs {
					return #must_tail st_keep_stubs_open(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
				}
			}
		}
		if gaps_rows(m) {
			c := gap_child(&w.gaps, m)
			if c == 0 {
				return #must_tail st_open_new_row(p[1:], end, (d | 1) + 2, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
			if c < GAP_ROWS {
				return #must_tail go_open(p[1:], end, (d | 1) + 2, ind, w, hs.a, hs.b, hs.c, u64(c) * GAP_MEMBERS, on, T)
			}
			if c < GAP_SECOND_MARK + GAP_ROWS {
				return #must_tail st_open_row_live(p[1:], end, (d | 1) + 2, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
			if c < GAP_DORMANT_MARK + GAP_ROWS {
				return #must_tail st_open_row_second(p[1:], end, (d | 1) + 2, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
			return #must_tail go_open(p[1:], end, (d | 1) + 2, ind, w, hs.a, hs.b, hs.c, GAP_OFF, on, T)
		} else {
			return #must_tail go_open(p[1:], end, (d | 1) + 2, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
	case .Array:
		if d >> 1 >= w.depth {
			return #must_tail st_deepen(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		w.stack[d >> 1] = level(d, m)
		a := emit(w, on, &hs, .Array, .Value, p, p[1:], 0)
		if a == .Stop {
			return stopped(w, hs, p[1:])
		}
		if grows(C, a) {
			return #must_tail st_grow_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		when .Skips in C {
			if a == .Skip {
				return #must_tail st_skip_open(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
			if a == .Rest {
				return #must_tail st_rest(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
			when .Keeps in C {
				if a == .Keep {
					return #must_tail st_keep_open(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
				}
			}
		}
		return #must_tail go_open(p[1:], end, (d | 1) + 1, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	when S == .Json5 {
		switch p[0] {
		case '\'':
			return #must_tail st_string5(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		case '+', '.', 'I', 'N':
			return #must_tail st_number5(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
	}
	when S != .Json {
		return #must_tail st_spec_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	return #must_tail st_bad_value(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state at an object's key, past white space, which reads on through the colon to the value.
@(private, enable_target_feature = STATE_FEATURES)
st_key :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_key(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_key :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	if p >= end {
		return fault(w, hs, end, .Truncated)
	}
	if p[0] != '"' {
		when S == .Json5 {
			return #must_tail st_key_ident(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		} else when S != .Json {
			return #must_tail st_spec_key(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		return #must_tail st_bad_key(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	// The key the hook expects is taken here as the hook would take it, with no token.
	q: [^]u8
	a := hook.Action.Next
	when .Expects in C {
		q = expected_at(hs.b, p, end)
	}
	if q != nil {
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
			// A byte past ASCII or a control byte, which `st_key_string` would only find again.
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
	if r := colon_fast(q, end); r != nil {
		if gaps_on(m) {
			w.resume = p
			when .Skips in C {
				if a == .Skip {
					return #must_tail st_gap_learn_skip(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
				}
			}
			return #must_tail st_gap_learn(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		when .Skips in C {
			if a == .Skip {
				return #must_tail go_skip_value(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
			}
		}
		return #must_tail go_value(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
	}
	// No gap is learned around a colon `colon_fast` refuses, so its member is a miss.
	if gaps_on(m) {
		if gap_miss(w, p) {
			when .Skips in C {
				if a == .Skip {
					return #must_tail st_stop_gaps_skip(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
				}
			}
			return #must_tail st_stop_gaps(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
	}
	when .Skips in C {
		if a == .Skip {
			return #must_tail st_skip_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
		}
	}
	return #must_tail go_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
}

// The start of a member's value when the colon after the key ending at `q` is flush against it or a pretty printer's
// `": "`, `" : "` or `" :"`, else nil, when `st_colon` must read the colon.
@(private, require_results)
colon_fast :: #force_inline proc "contextless" (q, end: [^]u8) -> [^]u8 {
	if intrinsics.ptr_sub(end, q) > 2 && q[0] == ':' {
		if q[1] > ' ' {
			return q[1:]
		}
		if q[1] == ' ' && q[2] > ' ' {
			return q[2:]
		}
	}
	if intrinsics.ptr_sub(end, q) > 3 && q[0] == ' ' && q[1] == ':' {
		if q[2] > ' ' {
			return q[2:]
		}
		if q[2] == ' ' && q[3] > ' ' {
			return q[3:]
		}
	}
	return nil
}

// The state right after a key.
@(private, enable_target_feature = STATE_FEATURES)
st_colon :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_colon(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_colon :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	if intrinsics.ptr_sub(end, p) > 2 && p[0] == ':' && p[1] == ' ' && p[2] > ' ' {
		return #must_tail go_value(p[2:], end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	q, kind := colon(T, p, end)
	if kind != .None {
		when S != .Json {
			if kind == .Bad_Char {
				return #must_tail st_spec_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
		}
		return fault(w, hs, q, kind, .Colon if kind == .Bad_Char else .None)
	}
	return #must_tail go_value(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The state right after an open bracket.
@(private, enable_target_feature = STATE_FEATURES)
st_open :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_open(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_open :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	ind := ind
	pind := indent_ptr(w, &ind)
	if gaps_on(m) {
		if d & 1 != 0 {
			if r, key, nl := gap_match(T, w, p, end, m); r != nil {
				a := gap_key(w, on, &hs, key, m)
				if a == .Stop {
					return stopped(w, hs, past_key(w, key))
				}
				if grows(C, a) {
					return #must_tail st_grow_open(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
				}
				if nl {
					// The members are a step deeper, as `indent_predicted` would have found at a line break.
					pind^ = pind^ &~ 0xffff_ff00 | ((pind^ >> 8 + pind^ >> 32) & 0xff_ffff) << 8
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
	q := indent_fast(T, p, end, pind, .Open)
	if q == nil {
		return #must_tail go_open_ws(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if q[0] == ']' | u8(d & 1) << 5 {
		return #must_tail st_close(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if d & 1 != 0 {
		return #must_tail go_key(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if q[0] == '[' {
		return #must_tail st_open_run(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	return #must_tail go_value(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The stack entry of a container opened in container `d`, whose gap slot is `m`.
@(private = "file", require_results)
level :: #force_inline proc "contextless" (d, m: u64) -> u32 {
	#assert(']' | 1 << 5 == '}')
	return u32(']' | (d & 1) << 5 | m << 8)
}

// One past the closing quote of the key token `key` a gap matched, where a stop at it ends the walk as one in the
// key's states does.
@(private, require_results)
past_key :: #force_inline proc "contextless" (w: ^Walk($S, $H, $LAX, $C), key: tape.Token) -> [^]u8 {
	return w.base[key.lo + u64(key.n) + 1:]
}

// The state at an array's first element when it is an array, which reads the run of open brackets.
// Caller guarantees `d & 1 == 0` (enclosing container is an array), so `level(0, m)` records an array level.
@(private, enable_target_feature = STATE_FEATURES)
st_open_run :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	p, d := p, d
	stack, depth := w.stack, w.depth
	when !LAX && H == build.Builder {
		if on == build.builder_hook || on == build.builder_hook_facts {
			base := w.base
			rooms := w.rooms
			h := w.hooks
			opens := raw_data(h.stack)
			idx := u64((uintptr(hs.a) - uintptr(raw_data(h.doc.nodes))) / size_of(tape.Node))
			lvl := level(0, m)
			dep := d >> 1
			for {
				if dep >= depth {
					return #must_tail st_deepen_run(p, end, dep << 1, ind, w, hs.a, hs.b, hs.c, m, on, T)
				}
				stack[dep] = lvl
				lo := u64(intrinsics.ptr_sub(p, base))
				if uintptr(hs.a) == rooms {
					w.grow = lo
					return #must_tail st_grow_value(p, end, dep << 1, ind, w, hs.a, hs.b, hs.c, m, on, T)
				}
				tok := tape.Token{lo, 1, .Array, .Value, 0}
				((^[2]u64)(uintptr(hs.a)))^ = transmute([2]u64)tok
				opens[hs.c] = hs.b + 1
				hs.c += 1
				hs.a += size_of(tape.Node)
				hs.b = idx << 32
				idx += 1
				dep += 1
				p = p[1:]
				if p >= end || p[0] != '[' {
					break
				}
			}
			return #must_tail go_open(p, end, dep << 1, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
	}
	for {
		if d >> 1 >= depth {
			return #must_tail st_deepen_run(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		stack[d >> 1] = level(0, m)
		d += 2
		p = p[1:]
		a := emit(w, on, &hs, .Array, .Value, p[-1:], p, 0)
		if a == .Stop {
			return stopped(w, hs, p)
		}
		if grows(C, a) {
			return #must_tail st_grow_value(p[-1:], end, d - 2, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
		when .Skips in C {
			if a == .Skip {
				return #must_tail st_skip_open(p[-1:], end, d - 2, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
			if a == .Rest {
				return #must_tail st_rest(p[-1:], end, d - 2, ind, w, hs.a, hs.b, hs.c, m, on, T)
			}
			when .Keeps in C {
				if a == .Keep {
					return #must_tail st_keep_open(p[-1:], end, d - 2, ind, w, hs.a, hs.b, hs.c, m, on, T)
				}
			}
		}
		if p >= end || p[0] != '[' {
			break
		}
	}
	return #must_tail go_open(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// `st_open` where white space follows the open bracket.
@(private, enable_target_feature = STATE_FEATURES)
st_open_ws :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	return #must_tail do_open_ws(p, end, d, ind, w, s0, s1, s2, m, on, T)
}

@(private)
do_open_ws :: #force_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	ind := ind
	pind := indent_ptr(w, &ind)
	q := skip_indent(T, p, end, pind, .Open)
	if q < end && q[0] == ']' | u8(d & 1) << 5 {
		return #must_tail st_close(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if d & 1 != 0 {
		return #must_tail go_key(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	return #must_tail go_value(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// `tape.number_scan` as the walk of hook `H` reads it: spelled unless `H` reads no hooks or no number's spelling.
@(private)
hook_number :: #force_inline proc "contextless" (p, end: [^]u8, $H: typeid, $C: hook.Capabilities, $S: Spec) -> (q: [^]u8, spelling: u16, kind: tape.Fault_Kind) {
	wide: u64
	q, wide, kind = tape.number_scan(p, end, H != hook.No_Hooks && .Unspelled not_in C, S == .Json5)
	return q, u16(wide), kind
}

@(private = "file")
TRUE_WORD :: u32('t') | u32('r') << 8 | u32('u') << 16 | u32('e') << 24
@(private = "file")
NULL_WORD :: u32('n') | u32('u') << 8 | u32('l') << 16 | u32('l') << 24
@(private = "file")
FALS_WORD :: u32('f') | u32('a') << 8 | u32('l') << 16 | u32('s') << 24

// One past the literal at `p`, whose first byte is `t`, `f` or `n`, and its kind, or nil for no literal.
@(private)
literal :: #force_inline proc "contextless" (p, end: [^]u8) -> (q: [^]u8, kind: tape.Kind) #no_bounds_check {
	if intrinsics.ptr_sub(end, p) < 5 {
		if intrinsics.ptr_sub(end, p) == 4 {
			switch u32(intrinsics.unaligned_load((^u32le)(p))) {
			case TRUE_WORD:
				return p[4:], .True
			case NULL_WORD:
				return p[4:], .Null
			}
		}
		return nil, .Null
	}
	w := u32(intrinsics.unaligned_load((^u32le)(p)))
	n := (u64(w == TRUE_WORD) | u64(w == NULL_WORD)) << 2 | (u64(w == FALS_WORD) & u64(p[4] == 'e')) * 5
	if n == 0 {
		return nil, .Null
	}
	c := p[0]
	return p[n:], .True if c == 't' else (.False if c == 'f' else .Null)
}

@(private)
Byte_Class :: enum u8 {
	Bad,
	String,
	Number,
	Literal,
	Map,
	Array,
}

@(private, rodata)
VALUE_CLASS := [256]Byte_Class {
	'"' = .String,
	'-' = .Number,
	'0' ..= '9' = .Number,
	't' = .Literal,
	'f' = .Literal,
	'n' = .Literal,
	'{' = .Map,
	'[' = .Array,
}

// Classifies a value's opening byte without an out-of-line bounds check across `.V3` target-feature boundaries.
@(private, require_results)
value_class :: #force_inline proc "contextless" (c: u8) -> Byte_Class #no_bounds_check {
	return VALUE_CLASS[c]
}
