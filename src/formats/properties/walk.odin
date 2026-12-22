package properties

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Single-pass, zero-allocation streaming Java `.properties` walk.
// Emits one flat root `.Object` whose members are `(Key, String)` pairs, plus `#`/`!` `.Comment` facts.

@(private)
Scanned_Entry :: struct {
	key_tok:   tape.Token,
	val_tok:   tape.Token,
	line_end:  int, // end of value bytes (before EOL)
	next_pos:  int, // offset after EOL
	tolerated: bool,
}

// Advances past blank lines (containing only `' '`, `'\t'`, `'\f'`, `\r`, `\n`).
// Returns the first non-blank byte's offset and value, or `eof = true`.
@(private, require_results)
scan_next_line_start :: proc "contextless" (src: []u8, pos, n: int) -> (out_pos: int, b: u8, eof: bool) #no_bounds_check {
	p := pos
	for p < n {
		c := src[p]
		if is_prop_ws(c) || c == '\n' || c == '\r' {
			p += 1
			continue
		}
		return p, c, false
	}
	return n, 0, true
}

// Scans a `#` or `!` comment line starting at `marker_pos` (comment lines NEVER continue even when ending with `\`).
@(private, require_results)
scan_comment :: #force_inline proc "contextless" (src: []u8, marker_pos: int, allow_invalid_utf8: bool) -> (end: int, tolerated: bool, v: hook.Walk_Result) #no_bounds_check {
	e, bad_at, truncated, tol, ok := config.scan_comment_line(src, marker_pos + 1, allow_invalid_utf8)
	if !ok {
		return e, false, hook.bad(len(src) if truncated else bad_at, .Truncated if truncated else .Bad_Char, Detail.Cut_Utf8 if truncated else .Invalid_Utf8)
	}
	return e, tol, 0
}

// Scans a key (`IS_KEY = true`, stopping at unescaped `=`, `:`, `' '`, `'\t'`, `'\f'`, EOL, or EOF)
// or value (`IS_KEY = false`, stopping at unescaped EOL or EOF), handling `\` continuations, escapes, and UTF-8.
@(private, require_results)
scan_prop_text :: proc "contextless" (src: []u8, pos: int, allow_invalid_utf8: bool, $IS_KEY: bool) -> (tok: tape.Token, end_pos: int, next_pos: int, tolerated: bool, v: hook.Walk_Result) #no_bounds_check {
	n := len(src)
	base := raw_data(src)
	end_p := base[n:]
	p := pos
	has_escape := false
	has_lax := false
	has_non_ascii := false
	for p < n {
		when !IS_KEY {
			run := config.clean_line_ascii(src[p:])
			if run > 0 {
				bs_at := -1
				for k in 0 ..< run {
					if src[p + k] == '\\' {
						bs_at = k
						break
					}
				}
				if bs_at < 0 {
					p += run
					continue
				}
				p += bs_at
			}
		}
		if p >= n {
			break
		}
		b := src[p]
		if b == '\\' {
			has_escape = true
			if p + 1 >= n {
				p = n
				break
			}
			next_b := src[p + 1]
			if next_b == '\n' || next_b == '\r' {
				p = config.step_eol(src, p + 1)
				for p < n && is_prop_ws(src[p]) {
					p += 1
				}
				continue
			}
			if next_b == 'u' {
				_, step := spell.string_escape(base[p:], n - p)
				if step == 0 {
					if is_truncated_u_escape(base[p:], n - p) {
						return {}, p, p, false, hook.bad(n, .Truncated, Detail.Cut_Escape)
					}
					return {}, p, p, false, hook.bad(p, .Bad_Escape, Detail.Bad_Escape)
				}
				p += step
				continue
			}
			if next_b < 0x80 {
				p += 2
				continue
			}
			has_non_ascii = true
			p, v = config.step_utf8_verdict(base, end_p, p + 1, n, allow_invalid_utf8, &has_lax, Detail.Cut_Utf8, Detail.Invalid_Utf8, true)
			if v != 0 {
				return {}, p, p, false, v
			}
			continue
		}
		when IS_KEY {
			if is_prop_delim(b) || b == '\n' || b == '\r' {
				break
			}
		} else {
			if b == '\n' || b == '\r' {
				break
			}
		}
		if b >= 0x80 {
			has_non_ascii = true
			p, v = config.step_utf8_verdict(base, end_p, p, n, allow_invalid_utf8, &has_lax, Detail.Cut_Utf8, Detail.Invalid_Utf8, true)
			if v != 0 {
				return {}, p, p, false, v
			}
			continue
		}
		p += 1
	}
	sp := tape.text_style_bits(.Plain)
	if has_escape {
		sp |= tape.SPELLING_DECODE
	}
	if has_lax {
		sp |= tape.SPELLING_LAX
	}
	if !has_non_ascii && !has_escape {
		sp |= tape.SPELLING_ASCII
	}
	tok = tape.Token{lo = u64(pos), n = u32(p - pos), kind = .String, role = .Key if IS_KEY else .Value, spelling = sp}
	np := p when IS_KEY else config.step_eol(src, p)
	return tok, p, np, has_lax, 0
}

// Scans one complete key/value entry starting at `pos` (first non-ws, non-comment byte of a logical line).
@(private, require_results)
scan_entry :: proc "contextless" (src: []u8, pos: int, allow_invalid_utf8: bool) -> (e: Scanned_Entry, v: hook.Walk_Result) #no_bounds_check {
	n := len(src)
	kt, after_key, _, ktol, kv := scan_prop_text(src, pos, allow_invalid_utf8, true)
	if kv != 0 {
		return {}, kv
	}
	p := after_key
	for p < n {
		if is_prop_ws(src[p]) {
			p += 1
			continue
		}
		if src[p] == '\\' && p + 1 < n && (src[p + 1] == '\n' || src[p + 1] == '\r') {
			p = config.step_eol(src, p + 1)
			continue
		}
		break
	}
	if p < n && (src[p] == '=' || src[p] == ':') {
		p += 1
		for p < n {
			if is_prop_ws(src[p]) {
				p += 1
				continue
			}
			if src[p] == '\\' && p + 1 < n && (src[p + 1] == '\n' || src[p + 1] == '\r') {
				p = config.step_eol(src, p + 1)
				continue
			}
			break
		}
	}
	vt, vend, next_p, vtol, vv := scan_prop_text(src, p, allow_invalid_utf8, false)
	if vv != 0 {
		return {}, vv
	}
	return {
		key_tok   = kt,
		val_tok   = vt,
		line_end  = vend,
		next_pos  = next_p,
		tolerated = ktol || vtol,
	}, 0
}

@(private)
walk_text :: proc "contextless" (
	src: []u8,
	$LAX: bool,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	_: runtime.Allocator,
	_: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (root_close: u64, err: tape.Error, tolerated: bool) #no_bounds_check {
	hook.check(H)
	P :: intrinsics.type_field_type(H, hook.PROTOCOL_FIELD)
	C :: intrinsics.type_polymorphic_record_parameter_value(P, 0)
	when size_of(int) > size_of(u32) {
		if len(src) > int(max(u32)) {
			return 0, runtime.Allocator_Error.Out_Of_Memory, false
		}
	}
	allow_invalid_utf8 := .Invalid_Utf8 in opts.tolerate
	s := regs^
	defer regs^ = s

	rooms_end := uintptr(0)
	when .Rooms in C {
		rooms_end = hook.rooms_end(h)
	}
	steps := tape.read_steps(opts) when LAX else u64(0)
	nodes_cap := u64(opts.budget.nodes) when LAX else u64(0)
	nodes_used := u64(0) when LAX else u64(0)
	when !LAX {
		_ = steps
		_ = nodes_cap
		_ = nodes_used
	}

	n := len(src)
	pos := spell.bom_length(src)

	when .Levels in C {
		if hook.levels_held(h) <= int(s.c) {
			if !hook.levels_grow(h, int(s.c) + 1, &s, u64(pos)) {
				return u64(pos), runtime.Allocator_Error.Out_Of_Memory, tolerated
			}
			when .Rooms in C {
				rooms_end = hook.rooms_end(h)
			}
		}
	}
	when LAX {
		steps -= 1
		if steps == 0 {
			return u64(pos), tape.Exceeded{at = u64(pos), kind = .Steps}, tolerated
		}
		if nodes_cap != 0 {
			nodes_used += 1
			if nodes_used > nodes_cap {
				return u64(pos), tape.Exceeded{at = u64(pos), kind = .Nodes}, tolerated
			}
		}
	}

	open_tok := tape.Token{lo = u64(pos), kind = .Object}
	if !hook.room_ensure(h, &s, open_tok, &rooms_end) {
		return u64(pos), runtime.Allocator_Error.Out_Of_Memory, tolerated
	}
	open_act: hook.Action
	s, open_act = on(h, s, open_tok)
	if open_act == .Grow {
		when .Rooms in C {
			if !hook.rooms_grow(h, &s, open_tok.lo) {
				return u64(pos), runtime.Allocator_Error.Out_Of_Memory, tolerated
			}
			rooms_end = hook.rooms_end(h)
			s, open_act = on(h, s, open_tok)
		}
	}
	if open_act == .Stop {
		return u64(pos), nil, tolerated
	}

	skip_root := false
	rest_only := false
	keep_mode := u8(0)
	inner_rooms_end := uintptr(0)
	when .Skips in C {
		#partial switch open_act {
		case .Skip:       skip_root = true
		case .Rest:       rest_only = true
		case .Keep:       keep_mode = 1
		case .Keep_Stubs: keep_mode = 2
		}
	}
	when .Keeps in C {
		if keep_mode != 0 {
			K :: intrinsics.type_polymorphic_record_parameter_value(P, 3)
			Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
			IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
			stubs := keep_mode == 2
			inner := (^Inner)(hook.keeps_inner(h))
			when .Levels in IC {
				if hook.levels_held(inner) < 1 && !hook.levels_grow(inner, 1, &s, open_tok.lo) {
					return u64(pos), runtime.Allocator_Error.Out_Of_Memory, tolerated
				}
			}
			when .Rooms in IC {
				inner_rooms_end = hook.rooms_end(inner)
			}
			if _, kok := hook.kept_emit(h, &s, open_tok, stubs, &inner_rooms_end); !kok {
				return u64(pos), runtime.Allocator_Error.Out_Of_Memory, tolerated
			}
		}
	}

	walk_err: tape.Error
	emit_token :: #force_inline proc "contextless" (
		h: ^H,
		s: ^hook.Regs,
		t: tape.Token,
		rooms_end: ^uintptr,
		keep_mode: u8,
		inner_rooms_end: ^uintptr,
		walk_err: ^tape.Error,
		$on_fn: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	) -> (act: hook.Action, ok: bool) {
		when .Keeps in C {
			if keep_mode != 0 {
				a, kok := hook.kept_emit(h, s, t, keep_mode == 2, inner_rooms_end)
				if !kok && walk_err^ == nil {
					walk_err^ = runtime.Allocator_Error.Out_Of_Memory
				}
				return a, kok
			}
		}
		if !hook.room_ensure(h, s, t, rooms_end) {
			walk_err^ = runtime.Allocator_Error.Out_Of_Memory
			return .Stop, false
		}
		s^, act = on_fn(h, s^, t)
		if act == .Grow {
			when .Rooms in C {
				if !hook.rooms_grow(h, s, t.lo) {
					walk_err^ = runtime.Allocator_Error.Out_Of_Memory
					return .Stop, false
				}
				rooms_end^ = hook.rooms_end(h)
				s^, act = on_fn(h, s^, t)
			}
		}
		return act, act != .Stop
	}

	for {
		b: u8
		eof: bool
		pos, b, eof = scan_next_line_start(src, pos, n)
		if eof {
			break
		}
		if b == '#' || b == '!' {
			ce, ctol, cv := scan_comment(src, pos, allow_invalid_utf8)
			if cv != 0 {
				_, ferr, _ := hook.walk_error(cv, &RULES)
				return 0, ferr, tolerated
			}
			tolerated ||= ctol
			when H != hook.No_Hooks {
				if !skip_root && !rest_only {
					ctok := tape.Token{lo = u64(pos), n = u32(ce - pos), kind = .Plain, role = .Comment, spelling = tape.fact_spelling(1, 0)}
					_, ok := emit_token(h, &s, ctok, &rooms_end, keep_mode, &inner_rooms_end, &walk_err, on)
					if !ok {
						return u64(ce), walk_err, tolerated
					}
				}
			}
			pos = config.step_eol(src, ce)
			continue
		}

		when LAX {
			steps -= 1
			if steps == 0 {
				return 0, tape.Exceeded{at = u64(pos), kind = .Steps}, tolerated
			}
		}

		e, ev := scan_entry(src, pos, allow_invalid_utf8)
		if ev != 0 {
			_, ferr, _ := hook.walk_error(ev, &RULES)
			return 0, ferr, tolerated
		}
		tolerated ||= e.tolerated

		when LAX {
			if nodes_cap != 0 {
				nodes_used += 1
				if nodes_used > nodes_cap {
					return 0, tape.Exceeded{at = e.key_tok.lo, kind = .Nodes}, tolerated
				}
			}
		}

		skip_val := skip_root || rest_only
		if !skip_val {
			kact, kok := emit_token(h, &s, e.key_tok, &rooms_end, keep_mode, &inner_rooms_end, &walk_err, on)
			if !kok {
				return e.key_tok.lo + u64(e.key_tok.n), walk_err, tolerated
			}
			when .Skips in C {
				if kact == .Skip {
					skip_val = true
				} else if kact == .Rest {
					rest_only = true
					skip_val = true
				}
			} else {
				_ = kact
			}
		}

		when LAX {
			if nodes_cap != 0 {
				nodes_used += 1
				if nodes_used > nodes_cap {
					return 0, tape.Exceeded{at = e.val_tok.lo, kind = .Nodes}, tolerated
				}
			}
		}

		if !skip_val {
			vact, vok := emit_token(h, &s, e.val_tok, &rooms_end, keep_mode, &inner_rooms_end, &walk_err, on)
			if !vok {
				return u64(e.line_end), walk_err, tolerated
			}
			when .Skips in C {
				if vact == .Rest {
					rest_only = true
				}
			} else {
				_ = vact
			}
		}
		pos = e.next_pos
	}

	if !rest_only {
		close_tok := tape.Token{lo = u64(n), kind = .End, role = .Value}
		when .Keeps in C {
			if keep_mode != 0 {
				ia: hook.Action
				s, ia = hook.keeps_give_dyn(h, s, close_tok, keep_mode == 2)
				if ia == .Stop {
					return u64(n), nil, tolerated
				}
			}
		}
		s, _ = on(h, s, close_tok)
	}
	return u64(n), nil, tolerated
}
