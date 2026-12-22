// `simd` is unused when `kernel.NO_SIMD` is true.
#+vet !unused-imports
package dotenv

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Single-pass, zero-allocation streaming dotenv walk.
// Emits one flat root `.Object` whose members are `(Key, String)` pairs, plus `.Comment` and `.Comment_Inline` facts.
// All hot scans run on single-pass SIMD/SWAR primitives (`clean_bare_ascii`, `clean_lit_ascii`, `config.clean_quoted_ascii`).

// Set on dotenv `.String` value tokens that `write_dotenv_fast` can copy verbatim without re-scanning:
// no control bytes (`< 0x20`) or DEL (`0x7F`) on bare/double values, and no DEL (`0x7F`) on literal-quoted values.
@(private)
SPELLING_EXPORT :: u16(1) << 7 // key line carried an `export ` prefix
@(private)
SPELLING_CLEAN_VAL :: u16(1) << 14
#assert(SPELLING_EXPORT & (tape.SPELLING_SHARED | tape.TEXT_STYLE | tape.SPELLING_TEMPLATE | SPELLING_CLEAN_VAL) == 0)
#assert(SPELLING_CLEAN_VAL & (tape.SPELLING_SHARED | tape.TEXT_STYLE | tape.SPELLING_TEMPLATE) == 0)

@(private = "file", rodata)
BARE_ASCII_STOP: [256]bool = {
	0x00 ..< 0x20 = true,
	'#'           = true,
	0x7F ..= 0xFF = true,
}

@(private = "file", rodata)
SINGLE_QUOTE_STOP: [256]bool = {
	'\''          = true,
	0x7F ..= 0xFF = true,
}

@(private = "file", rodata)
BACKTICK_QUOTE_STOP: [256]bool = {
	'`'           = true,
	0x7F ..= 0xFF = true,
}

@(private = "file")
bare_hits16 :: #force_inline proc "contextless" (v: config.V16) -> bool {
	return kernel.any_lane16(simd.bit_or(kernel.control_or_high(v, true), simd.lanes_eq(v, config.V16('#'))))
}

@(private = "file")
bare_hits8 :: #force_inline proc "contextless" (w: u64) -> bool {
	return (w & kernel.SWAR_HIGH) != 0 || kernel.swar_has_less(w, 0x20) || kernel.swar_has_byte(w, '#') || kernel.swar_has_byte(w, 0x7F)
}

@(private = "file", require_results)
clean_bare_ascii :: #force_inline proc "contextless" (b: []u8) -> int {
	return config.clean_prefix_simd(b, &BARE_ASCII_STOP, bare_hits16, bare_hits8)
}

@(private = "file")
lit_hits16 :: #force_inline proc "contextless" (v: config.V16, $Q: u8) -> bool {
	hi := simd.lanes_ge(v, config.V16(0x80))
	q := simd.lanes_eq(v, config.V16(Q))
	del := simd.lanes_eq(v, config.V16(0x7F))
	return kernel.any_lane16(simd.bit_or(simd.bit_or(hi, q), del))
}

@(private = "file")
lit_hits8 :: #force_inline proc "contextless" (w: u64, $Q: u8) -> bool {
	return (w & kernel.SWAR_HIGH) != 0 || kernel.swar_has_byte(w, Q) || kernel.swar_has_byte(w, 0x7F)
}

@(private = "file", require_results)
clean_lit_ascii :: #force_inline proc "contextless" (b: []u8, $Q: u8) -> int {
	when Q == '\'' {
		return config.clean_prefix_simd(
			b,
			&SINGLE_QUOTE_STOP,
			proc "contextless" (v: config.V16) -> bool { return lit_hits16(v, '\'') },
			proc "contextless" (w: u64) -> bool { return lit_hits8(w, '\'') },
		)
	} else {
		return config.clean_prefix_simd(
			b,
			&BACKTICK_QUOTE_STOP,
			proc "contextless" (v: config.V16) -> bool { return lit_hits16(v, '`') },
			proc "contextless" (w: u64) -> bool { return lit_hits8(w, '`') },
		)
	}
}

@(private)
Scanned_Value :: struct {
	tok:         tape.Token,
	comment_lo:  int,
	comment_hi:  int, // > comment_lo when an inline comment is present
	next_pos:    int,
	end_pos:     int, // byte offset just past the value (including closing quote if quoted)
	tolerated:   bool,
}

// Scans a `# ...` comment line starting at `hash_pos` (`src[hash_pos] == '#'`), validating UTF-8 unless `allow_invalid_utf8`.
// Returns the offset of `\n`/`\r`/EOF, whether tolerated invalid UTF-8 was seen, and any fault verdict.
@(private, require_results)
scan_comment :: #force_inline proc "contextless" (src: []u8, hash_pos: int, allow_invalid_utf8: bool) -> (end: int, tolerated: bool, v: hook.Walk_Result) #no_bounds_check {
	e, bad_at, truncated, tol, ok := config.scan_comment_line(src, hash_pos + 1, allow_invalid_utf8)
	if !ok {
		return e, false, hook.bad(len(src) if truncated else bad_at, .Truncated if truncated else .Bad_Char, Detail.Cut_Utf8 if truncated else .Invalid_Utf8)
	}
	return e, tol, 0
}

// Checks trailing characters after a closing quote at `after_quote`: allows optional hws and an optional `# inline comment`,
// followed by EOL or EOF; non-comment trailing bytes fault with `.After_Value`.
@(private = "file", require_results)
scan_after_quoted :: #force_inline proc "contextless" (src: []u8, after_quote: int, allow_invalid_utf8: bool) -> (comment_lo, comment_hi, next_pos: int, tolerated: bool, v: hook.Walk_Result) #no_bounds_check {
	tail := config.skip_hws(src, after_quote, len(src))
	if tail >= len(src) || src[tail] == '\n' || src[tail] == '\r' {
		return 0, 0, config.step_eol(src, tail), false, 0
	}
	if src[tail] == '#' {
		ce, ctol, cv := scan_comment(src, tail, allow_invalid_utf8)
		if cv != 0 {
			return 0, 0, ce, false, cv
		}
		return tail, ce, config.step_eol(src, ce), ctol, 0
	}
	return 0, 0, tail, false, hook.bad(tail, .Bad_Char, Detail.After_Value)
}

// Scans a dotenv value starting immediately after `=` at `eq_after`, plus any inline `#` comment and EOL.
@(private, require_results)
scan_value :: #force_inline proc "contextless" (src: []u8, eq_after: int, allow_invalid_utf8: bool) -> (res: Scanned_Value, v: hook.Walk_Result) #no_bounds_check {
	n := len(src)
	val_start := config.skip_hws(src, eq_after, n)
	empty_tok := tape.Token{
		lo       = u64(eq_after),
		kind     = .String,
		role     = .Value,
		spelling = tape.SPELLING_ASCII | SPELLING_CLEAN_VAL | tape.text_style_bits(.Plain),
	}
	if val_start >= n || src[val_start] == '\n' || src[val_start] == '\r' {
		res.tok = empty_tok
		res.end_pos = eq_after
		res.next_pos = config.step_eol(src, val_start)
		return res, 0
	}

	first := src[val_start]
	if first == '"' {
		return scan_double_quoted(src, val_start, allow_invalid_utf8)
	}
	if first == '\'' {
		return scan_literal_quoted(src, val_start, '\'', allow_invalid_utf8)
	}
	if first == '`' {
		return scan_literal_quoted(src, val_start, '`', allow_invalid_utf8)
	}
	// `KEY= # comment` (at least one hws between `=` and `#`) -> empty value + inline comment.
	// `COLOR=#ff0000` (`val_start == eq_after`) -> bare value `"#ff0000"`.
	if first == '#' && val_start > eq_after {
		ce, ctol, cv := scan_comment(src, val_start, allow_invalid_utf8)
		if cv != 0 {
			return {}, cv
		}
		res.tok = empty_tok
		res.comment_lo = val_start
		res.comment_hi = ce
		res.end_pos = eq_after
		res.next_pos = config.step_eol(src, ce)
		res.tolerated = ctol
		return res, 0
	}
	return scan_bare_value(src, val_start, allow_invalid_utf8)
}

@(private = "file", require_results)
is_truncated_u_escape :: proc "contextless" (base: [^]u8, room: int) -> bool #no_bounds_check {
	if room < 6 {
		for k in 2 ..< room {
			if spell.HEX_NIBBLE[base[k]] >= 16 {
				return false
			}
		}
		return true
	}
	if room < 12 {
		unit, ok := spell.hex4(base[2:])
		if !ok || !spell.high_surrogate(unit) || (room > 6 && base[6] != '\\') || (room > 7 && base[7] != 'u') {
			return false
		}
		for k in 8 ..< room {
			if spell.HEX_NIBBLE[base[k]] >= 16 {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "file", require_results)
scan_double_quoted :: proc "contextless" (src: []u8, quote_pos: int, allow_invalid_utf8: bool) -> (res: Scanned_Value, v: hook.Walk_Result) #no_bounds_check {
	n := len(src)
	base := raw_data(src)
	end_p := base[n:]
	pay_lo := quote_pos + 1
	p := pay_lo
	has_escape := false
	has_non_ascii := false
	has_lax := false
	has_ctrl := false
	for {
		if p >= n {
			return {}, hook.bad(n, .Truncated, Detail.Open_String)
		}
		p += config.clean_quoted_ascii(src[p:])
		if p >= n {
			return {}, hook.bad(n, .Truncated, Detail.Open_String)
		}
		b := src[p]
		if b == '"' {
			break
		}
		if b == '\\' {
			has_escape = true
			if p + 1 >= n {
				return {}, hook.bad(n, .Truncated, Detail.Open_String)
			}
			_, step := config.decode_escape(base[p:], n - p, .Dotenv)
			if step > 0 {
				p += step
				continue
			}
			if src[p + 1] == 'u' {
				if is_truncated_u_escape(base[p:], n - p) {
					return {}, hook.bad(n, .Truncated, Detail.Open_String)
				}
				return {}, hook.bad(p, .Bad_Escape, Detail.Bad_Escape)
			}
			// Non-ASCII byte right after `\`: validate UTF-8 step (matches `config.decode_quoted_into(..., .Dotenv)`).
			has_non_ascii = true
			p, v = config.step_utf8_verdict(base, end_p, p + 1, n, allow_invalid_utf8, &has_lax, Detail.Cut_Utf8, Detail.Invalid_Utf8, true)
			if v != 0 {
				return {}, v
			}
			continue
		}
		if b >= 0x80 {
			has_non_ascii = true
			p, v = config.step_utf8_verdict(base, end_p, p, n, allow_invalid_utf8, &has_lax, Detail.Cut_Utf8, Detail.Invalid_Utf8, true)
			if v != 0 {
				return {}, v
			}
			continue
		}
		// Control byte < 0x20 (including `\n`, `\r`, `\t`) or DEL (0x7F): legal inside double-quoted dotenv strings.
		has_ctrl = true
		p += 1
	}

	pay_hi := p
	after_quote := pay_hi + 1
	c_lo, c_hi, next_pos, c_tol, tail_v := scan_after_quoted(src, after_quote, allow_invalid_utf8)
	if tail_v != 0 {
		return {}, tail_v
	}

	sp := tape.SPELLING_QUOTED | tape.text_style_bits(.Double)
	if has_escape || has_lax {
		sp |= tape.SPELLING_DECODE
	}
	if has_lax {
		sp |= tape.SPELLING_LAX
	}
	if !has_non_ascii && !has_escape {
		sp |= tape.SPELLING_ASCII
	}
	if !has_ctrl {
		sp |= SPELLING_CLEAN_VAL
	}
	return {
		tok        = {lo = u64(pay_lo), n = u32(pay_hi - pay_lo), kind = .String, role = .Value, spelling = sp},
		comment_lo = c_lo,
		comment_hi = c_hi,
		next_pos   = next_pos,
		end_pos    = after_quote,
		tolerated  = has_lax || c_tol,
	}, 0
}

// Single-pass SIMD scan for single-quoted `'...'` and backtick `` `...` `` values.
@(private = "file", require_results)
scan_literal_quoted :: proc "contextless" (src: []u8, quote_pos: int, $QUOTE: u8, allow_invalid_utf8: bool) -> (res: Scanned_Value, v: hook.Walk_Result) #no_bounds_check {
	n := len(src)
	base := raw_data(src)
	end_p := base[n:]
	pay_lo := quote_pos + 1
	p := pay_lo
	is_ascii := true
	has_lax := false
	has_del := false

	for {
		if p >= n {
			return {}, hook.bad(n, .Truncated, Detail.Open_String)
		}
		p += clean_lit_ascii(src[p:], QUOTE)
		if p >= n {
			return {}, hook.bad(n, .Truncated, Detail.Open_String)
		}
		b := src[p]
		if b == QUOTE {
			break
		}
		if b == 0x7F {
			has_del = true
			p += 1
			continue
		}
		is_ascii = false
		p, v = config.step_utf8_verdict(base, end_p, p, n, allow_invalid_utf8, &has_lax, Detail.Cut_Utf8, Detail.Invalid_Utf8, true)
		if v != 0 {
			return {}, v
		}
	}

	pay_hi := p
	after_quote := pay_hi + 1
	c_lo, c_hi, next_pos, c_tol, tail_v := scan_after_quoted(src, after_quote, allow_invalid_utf8)
	if tail_v != 0 {
		return {}, tail_v
	}

	style := tape.Style.Single if QUOTE == '\'' else tape.Style.Literal
	sp := tape.SPELLING_QUOTED | tape.text_style_bits(style)
	if has_lax {
		sp |= tape.SPELLING_DECODE | tape.SPELLING_LAX
	}
	if is_ascii {
		sp |= tape.SPELLING_ASCII
	}
	if !has_del {
		sp |= SPELLING_CLEAN_VAL
	}
	return {
		tok        = {lo = u64(pay_lo), n = u32(pay_hi - pay_lo), kind = .String, role = .Value, spelling = sp},
		comment_lo = c_lo,
		comment_hi = c_hi,
		next_pos   = next_pos,
		end_pos    = after_quote,
		tolerated  = has_lax || c_tol,
	}, 0
}

// Single-pass SIMD scan for unquoted bare values (`KEY=value # optional inline comment`).
@(private = "file", require_results)
scan_bare_value :: proc "contextless" (src: []u8, val_start: int, allow_invalid_utf8: bool) -> (res: Scanned_Value, v: hook.Walk_Result) #no_bounds_check {
	n := len(src)
	base := raw_data(src)
	end_p := base[n:]
	p := val_start
	is_ascii := true
	val_lax := false
	has_ctrl := false
	c_lo, c_hi := 0, 0
	line_end := n
	c_tol := false

	for p < n {
		p += clean_bare_ascii(src[p:])
		if p >= n {
			line_end = n
			break
		}
		b := src[p]
		if b == '\n' || b == '\r' {
			line_end = p
			break
		}
		if b == '#' {
			// `#` preceded by horizontal whitespace starts an inline comment; `COLOR=#ff0000` stays part of the value.
			if p > val_start && config.is_hws(src[p - 1]) {
				ce, ct, cv := scan_comment(src, p, allow_invalid_utf8)
				if cv != 0 {
					return {}, cv
				}
				c_lo = p
				c_hi = ce
				line_end = ce
				c_tol = ct
				break
			}
			p += 1
			continue
		}
		if b >= 0x80 {
			is_ascii = false
			p, v = config.step_utf8_verdict(base, end_p, p, n, allow_invalid_utf8, &val_lax, Detail.Cut_Utf8, Detail.Invalid_Utf8, true)
			if v != 0 {
				return {}, v
			}
			continue
		}
		// Control byte `< 0x20` (excluding `\n`/`\r`) or DEL (`0x7F`).
		has_ctrl = true
		p += 1
	}

	val_hi := config.trim_right_hws(src, val_start, c_lo if c_hi > c_lo else line_end)
	sp := tape.text_style_bits(.Plain)
	if val_lax {
		sp |= tape.SPELLING_DECODE | tape.SPELLING_LAX
	}
	if is_ascii {
		sp |= tape.SPELLING_ASCII
	}
	if !has_ctrl {
		sp |= SPELLING_CLEAN_VAL
	}
	return {
		tok        = {lo = u64(val_start), n = u32(val_hi - val_start), kind = .String, role = .Value, spelling = sp},
		comment_lo = c_lo,
		comment_hi = c_hi,
		next_pos   = config.step_eol(src, line_end),
		end_pos    = val_hi,
		tolerated  = val_lax || c_tol,
	}, 0
}

// Scans the optional `export ` prefix, key token, and `=` starting at `line_pos` (past leading hws, not blank or `#`).
@(private, require_results)
scan_key_and_eq :: #force_inline proc "contextless" (src: []u8, line_pos: int) -> (key_tok: tape.Token, eq_after: int, v: hook.Walk_Result) #no_bounds_check {
	n := len(src)
	pos := line_pos
	has_export := false
	// Recognize `export` prefix ONLY when followed by horizontal whitespace (`' '` or `'\t'`) and NOT followed by `=`.
	if pos + 6 < n &&
		src[pos] == 'e' && src[pos + 1] == 'x' && src[pos + 2] == 'p' &&
		src[pos + 3] == 'o' && src[pos + 4] == 'r' && src[pos + 5] == 't' &&
		config.is_hws(src[pos + 6]) {
		next := config.skip_hws(src, pos + 6, n)
		if next >= n || src[next] != '=' {
			pos = next
			has_export = true
		}
	}
	if pos >= n || !KEY_START[src[pos]] {
		return {}, pos, hook.bad(pos, .Bad_Char, Detail.Expected_Key)
	}
	key_lo := pos
	pos += 1
	for pos < n && KEY_CONT[src[pos]] {
		pos += 1
	}
	key_hi := pos
	eq_pos := config.skip_hws(src, key_hi, n)
	if eq_pos >= n || src[eq_pos] != '=' {
		if eq_pos == key_hi && eq_pos < n && src[eq_pos] != '\n' && src[eq_pos] != '\r' && src[eq_pos] != '#' {
			return {}, eq_pos, hook.bad(eq_pos, .Bad_Char, Detail.Invalid_Key)
		}
		return {}, eq_pos, hook.bad(eq_pos, .Bad_Char, Detail.Expected_Equals)
	}
	sp := tape.SPELLING_ASCII | (SPELLING_EXPORT if has_export else 0)
	return {lo = u64(key_lo), n = u32(key_hi - key_lo), kind = .String, role = .Key, spelling = sp}, eq_pos + 1, 0
}

// Streams `src` in a single zero-allocation pass into hook `h` (`on`).
// Parameterized on `$LAX` (`opts.budget.steps != 0 || opts.budget.nodes != 0`) so budget checks compile out on the hot path.
// Skips horizontal whitespace and blank lines starting at `pos`, returning EOF, `'#'` comment start, or key start.
@(private)
scan_next_entry_start :: #force_inline proc "contextless" (src: []u8, pos, n: int) -> (next_pos: int, b: u8, eof: bool) #no_bounds_check {
	p := pos
	for p < n {
		p = config.skip_hws(src, p, n)
		if p >= n {
			return p, 0, true
		}
		ch := src[p]
		if ch == '\n' || ch == '\r' {
			p = config.step_eol(src, p)
			continue
		}
		return p, ch, false
	}
	return p, 0, true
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
	n := len(src)
	pos := spell.bom_length(src)
	s := regs^
	defer regs^ = s

	rooms_end := uintptr(0)
	when .Rooms in C {
		rooms_end = hook.rooms_end(h)
	}
	keep_mode: u8 = 0 // 0 = outer, 1 = Keep, 2 = Keep_Stubs
	inner_rooms_end := uintptr(0)
	when .Keeps in C {
		K :: intrinsics.type_polymorphic_record_parameter_value(P, 3)
		Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
		IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
	}

	when LAX {
		steps := tape.read_steps(opts)
		nodes_cap := u64(opts.budget.nodes)
		nodes_used: u64 = 0
		steps -= 1
		if steps == 0 {
			return 0, tape.Exceeded{at = u64(pos), kind = .Steps}, false
		}
		if nodes_cap != 0 {
			nodes_used += 1
			if nodes_used > nodes_cap {
				return 0, tape.Exceeded{at = u64(pos), kind = .Nodes}, false
			}
		}
	}

	when .Levels in C {
		if hook.levels_held(h) < 1 {
			if !hook.levels_grow(h, 1, &s, u64(pos)) {
				return 0, nil, false
			}
			when .Rooms in C {
				rooms_end = hook.rooms_end(h)
			}
		}
	}

	open_tok := tape.Token{lo = u64(pos), kind = .Object, role = .Value}
	when .Rooms in C {
		if uintptr(s.a) >= rooms_end {
			if !hook.rooms_grow(h, &s, open_tok.lo) {
				return 0, nil, false
			}
			rooms_end = hook.rooms_end(h)
		}
	}

	a: hook.Action
	s, a = on(h, s, open_tok)
	if a == .Grow {
		when .Rooms in C {
			if !hook.rooms_grow(h, &s, open_tok.lo) {
				return 0, nil, false
			}
			rooms_end = hook.rooms_end(h)
			s, a = on(h, s, open_tok)
		}
	}
	skip_root := false
	rest_only := false
	switch a {
	case .Next, .Grow:
	case .Stop:
		return u64(pos), nil, false
	case .Skip:
		when .Skips in C {
			skip_root = true
		}
	case .Rest:
		when .Skips in C {
			rest_only = true
		}
	case .Keep, .Keep_Stubs:
		when .Keeps in C {
			stubs := a == .Keep_Stubs
			keep_mode = 2 if stubs else 1
			inner := (^Inner)(hook.keeps_inner(h))
			when .Levels in IC {
				if hook.levels_held(inner) < 1 && !hook.levels_grow(inner, 1, &s, open_tok.lo) {
					return 0, nil, false
				}
			}
			when .Rooms in IC {
				inner_rooms_end = hook.rooms_end(inner)
			}
			if _, kok := hook.kept_emit(h, &s, open_tok, stubs, &inner_rooms_end); !kok {
				return u64(pos), nil, tolerated
			}
		}
	}

	emit_token :: #force_inline proc "contextless" (
		h: ^H,
		s: ^hook.Regs,
		t: tape.Token,
		rooms_end: ^uintptr,
		keep_mode: u8,
		inner_rooms_end: ^uintptr,
		$on_fn: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	) -> (act: hook.Action, ok: bool) {
		when .Keeps in C {
			if keep_mode != 0 {
				return hook.kept_emit(h, s, t, keep_mode == 2, inner_rooms_end)
			}
		}
		if !hook.room_ensure(h, s, t, rooms_end) {
			return .Stop, false
		}
		s^, act = on_fn(h, s^, t)
		if act == .Grow {
			when .Rooms in C {
				if !hook.rooms_grow(h, s, t.lo) {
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
		pos, b, eof = scan_next_entry_start(src, pos, n)
		if eof {
			break
		}
		if b == '#' {
			ce, ctol, cv := scan_comment(src, pos, allow_invalid_utf8)
			if cv != 0 {
				_, ferr, _ := hook.walk_error(cv, &RULES)
				return 0, ferr, tolerated
			}
			tolerated ||= ctol
			if !skip_root && !rest_only {
				ctok := tape.Token{lo = u64(pos), n = u32(ce - pos), kind = .Plain, role = .Comment, spelling = tape.fact_spelling(1, 0)}
				_, ok := emit_token(h, &s, ctok, &rooms_end, keep_mode, &inner_rooms_end, on)
				if !ok {
					return u64(ce), nil, tolerated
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

		key_tok, eq_after, kv := scan_key_and_eq(src, pos)
		if kv != 0 {
			_, ferr, _ := hook.walk_error(kv, &RULES)
			return 0, ferr, tolerated
		}

		when LAX {
			if nodes_cap != 0 {
				nodes_used += 1
				if nodes_used > nodes_cap {
					return 0, tape.Exceeded{at = key_tok.lo, kind = .Nodes}, tolerated
				}
			}
		}

		skip_val := skip_root || rest_only
		if !skip_val {
			kact, kok := emit_token(h, &s, key_tok, &rooms_end, keep_mode, &inner_rooms_end, on)
			if !kok {
				return u64(eq_after), nil, tolerated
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

		sv, vv := scan_value(src, eq_after, allow_invalid_utf8)
		if vv != 0 {
			_, ferr, _ := hook.walk_error(vv, &RULES)
			return 0, ferr, tolerated
		}
		tolerated ||= sv.tolerated

		when LAX {
			if nodes_cap != 0 {
				nodes_used += 1
				if nodes_used > nodes_cap {
					return 0, tape.Exceeded{at = sv.tok.lo, kind = .Nodes}, tolerated
				}
			}
		}

		if !skip_val {
			vact, vok := emit_token(h, &s, sv.tok, &rooms_end, keep_mode, &inner_rooms_end, on)
			if !vok {
				return u64(sv.end_pos), nil, tolerated
			}
			when .Skips in C {
				if vact == .Rest {
					rest_only = true
				}
			} else {
				_ = vact
			}
			if !rest_only && sv.comment_hi > sv.comment_lo {
				ctok := tape.Token{lo = u64(sv.comment_lo), n = u32(sv.comment_hi - sv.comment_lo), kind = .Plain, role = .Comment_Inline, spelling = tape.fact_spelling(1, 0)}
				_, cok := emit_token(h, &s, ctok, &rooms_end, keep_mode, &inner_rooms_end, on)
				if !cok {
					return u64(sv.comment_hi), nil, tolerated
				}
			}
		}
		pos = sv.next_pos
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
