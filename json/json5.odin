package json

import "base:intrinsics"
import "base:runtime"
import "core:unicode"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// JSON5 1.0.0's forms past JSON's, in a spec with `.Es5`: its numbers, strings and escapes, unquoted keys and white
// space. A token JSON spells alike is read by JSON's states, and a state here runs only where they refuse a byte.

// The length of the JSON5 white space character at `p` that JSON lacks: VT, FF, U+00A0, U+FEFF, U+2028, U+2029 and the
// rest of Zs, and 0 for any other.
@(private)
ws5_len :: proc "contextless" (p, end: [^]u8) -> int #no_bounds_check {
	room := intrinsics.ptr_sub(end, p)
	if room < 1 {
		return 0
	}
	switch p[0] {
	case 0x0b, 0x0c:
		return 1
	case 0xc2:
		if room >= 2 && p[1] == 0xa0 {
			return 2
		}
	case 0xe1:
		if room >= 3 && p[1] == 0x9a && p[2] == 0x80 {
			return 3
		}
	case 0xe2:
		if room >= 3 && (p[1] == 0x80 && (p[2] - 0x80 <= 0x0a || p[2] == 0xa8 || p[2] == 0xa9 || p[2] == 0xaf) || p[1] == 0x81 && p[2] == 0x9f) {
			return 3
		}
	case 0xe3:
		if room >= 3 && p[1] == 0x80 && p[2] == 0x80 {
			return 3
		}
	case 0xef:
		if room >= 3 && p[1] == 0xbb && p[2] == 0xbf {
			return 3
		}
	}
	return 0
}

// Whether `p` is at U+2028 or U+2029, which end a line in JSON5.
@(private)
line_sep5 :: #force_inline proc "contextless" (p, end: [^]u8) -> bool #no_bounds_check {
	return intrinsics.ptr_sub(end, p) >= 3 && p[0] == 0xe2 && p[1] == 0x80 && p[2] | 1 == 0xa9
}

// The number grammar a JSON5 number token's spelling records in its `tape.NUMBER_KIND` bits: JSON's, a decimal JSON
// does not allow (`+1`, `.5`, `5.`), hex, `Infinity` or `NaN`.
@(private)
Number_Spelling :: enum u16 {
	Json     = 0,
	Decimal  = 2,
	Hex      = 4,
	Infinity = 6,
	Nan      = 8,
}

#assert(u16(max(Number_Spelling)) <= tape.NUMBER_KIND)

// The spelling bit of a JSON5 string or key that holds an escape JSON lacks, which `text_decoded` decodes with `decode5`.
// It is one of the bits a format keeps for its own, above the text bits every format shares.
@(private)
SPELLING_JSON5 :: u16(1 << 11)

// The state at a JSON5 number that JSON's grammar refused, or that starts with `+`, `.`, `I` or `N`. In JSON and JSONC,
// a walk that tolerates `.Non_Finite` reads JSON5's non-finite numbers here.
@(private, enable_target_feature = STATE_FEATURES)
st_number5 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	when S == .Json5 {
		q, spelling, kind := number5(p, end)
	} else {
		q, spelling, kind := non_finite(p, end, w.tolerate, S)
		w.tolerated ||= kind == .None
		// A word of `.Non_Finite` the window cuts short may end in the next.
		if kind != .None && piece_more(w) && .Non_Finite in w.tolerate {
			if r, _, k := number5(p, end); k == .Truncated {
				q, kind = r, k
			}
		}
	}
	if kind != .None {
		// Outside JSON5 a byte that starts no number faults as `st_bad_value` refuses it.
		when S != .Json5 {
			if kind == .Bad_Char && q == p {
				return fault(w, hs, q, kind, value_detail(p, end, d))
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
	return #must_tail go_after(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
}

// The end and spelling of JSON5's `Infinity` or `NaN` at `p`, with an optional sign, in a JSON or JSONC text read with
// `.Non_Finite` in `tol`. Otherwise the fault JSON's grammar finds at `p`, so a tolerance changes no fault.
@(private, cold)
non_finite :: #force_no_inline proc "contextless" (p, end: [^]u8, tol: tape.Tolerances, $S: Spec) -> (q: [^]u8, spelling: u16, kind: tape.Fault_Kind) #no_bounds_check {
	if .Non_Finite in tol {
		r := p[1:] if p[0] == '-' || p[0] == '+' else p
		if r < end && (r[0] == 'I' || r[0] == 'N') {
			if q, spelling, kind = number5(p, end); kind == .None {
				return
			}
		}
	}
	if p[0] == '-' || p[0] - '0' < 10 {
		wide: u64
		q, wide, kind = tape.number_scan(p, end, false, S == .Json5)
		return q, u16(wide), kind
	}
	return p, 0, .Bad_Char
}

// The end and spelling of the JSON5 number at `p`, or the fault and the byte it is at. Past JSON's grammar it may start
// with `+`, be hex, `Infinity` or `NaN`, and have an empty integer or fraction part, but not both.
@(private)
number5 :: proc "contextless" (p, end: [^]u8) -> (q: [^]u8, spelling: u16, kind: tape.Fault_Kind) #no_bounds_check {
	q = p
	k := Number_Spelling.Json
	if q[0] == '-' || q[0] == '+' {
		if q[0] == '+' {
			k = .Decimal
		}
		q = q[1:]
		if q >= end {
			return end, 0, .Truncated
		}
	}
	switch q[0] {
	case 'I':
		q, kind = word5(q, end, "Infinity")
		return q, u16(Number_Spelling.Infinity), kind
	case 'N':
		q, kind = word5(q, end, "NaN")
		return q, u16(Number_Spelling.Nan), kind
	}
	if q[0] == '0' && intrinsics.ptr_sub(end, q) > 1 && q[1] | 0x20 == 'x' {
		r := spell.hex_digit_end(q[2:], end)
		if r == q[2:] {
			q, kind = tape.number_fault(r, end)
			return q, 0, kind
		}
		return r, u16(Number_Spelling.Hex), .None
	}
	int_at := q
	if q[0] == '0' {
		q = q[1:]
		if q < end && q[0] - '0' < 10 {
			return q, 0, .Bad_Number
		}
	} else {
		r := spell.digit_end(q, end)
		if r == q && q[0] != '.' {
			return q, 0, .Bad_Number
		}
		q = r
	}
	int_digits := u64(intrinsics.ptr_sub(q, int_at))
	frac_digits: u64
	if q >= end {
		return q, tape.number_spelling(u16(k), int_digits, 0), .None
	}
	c := q[0]
	if c == '.' {
		r := spell.digit_end(q[1:], end)
		if r == q[1:] || q == int_at {
			if r == q[1:] && q == int_at {
				q, kind = tape.number_fault(r, end)
				return q, 0, kind
			}
			k = .Decimal
			if r == q[1:] && (r >= end || r[0] | 0x20 != 'e') {
				return r, tape.number_spelling(u16(k), int_digits, 0) | tape.NUMBER_POINT, .None
			}
		}
		frac_digits = u64(intrinsics.ptr_sub(r, q[1:]))
		q = r
		if q >= end {
			return q, tape.number_spelling(u16(k), int_digits, frac_digits), .None
		}
		c = q[0]
	}
	if c | 0x20 == 'e' {
		q = q[1:]
		if q < end && (q[0] == '+' || q[0] == '-') {
			q = q[1:]
		}
		r := spell.digit_end(q, end)
		if r == q {
			q, kind = tape.number_fault(r, end)
			return q, 0, kind
		}
		return r, tape.number_spelling(u16(k), int_digits, frac_digits) | tape.NUMBER_EXP, .None
	}
	return q, tape.number_spelling(u16(k), int_digits, frac_digits), .None
}

// One past `word` at `p`, or the fault: `Bad_Number` at the first byte that differs, `Truncated` at the text's end.
@(private)
word5 :: proc "contextless" (p, end: [^]u8, word: string) -> (q: [^]u8, kind: tape.Fault_Kind) #no_bounds_check {
	for i in 0 ..< len(word) {
		q = p[i:]
		if q >= end {
			return end, .Truncated
		}
		if q[0] != word[i] {
			return q, .Bad_Number
		}
	}
	return p[len(word):], .None
}

// One past the JSON5 escape at the backslash `e`, or the fault. Valid are `\0` before no digit, `\x` and two hex
// digits, a backslash before a line end (CR LF as one), a `\u` escape with its surrogate halves paired, and a backslash
// before any other character but a digit, which spells that character. A digit after `\0`, and `\1` to `\9`, fault
// `Bad_Escape` at the digit. `tol` and `lone` are those of `escape_exact`.
@(private)
escape5 :: #force_inline proc "contextless" (e, end: [^]u8, tol: tape.Tolerances) -> (q: [^]u8, kind: tape.Fault_Kind, lone: bool) #no_bounds_check {
	q = e[1:]
	if q >= end {
		return end, .Truncated, false
	}
	c := q[0]
	switch {
	case c == 'u':
		return escape_exact(e, end, tol)
	case c == 'x':
		_, q, kind = escape_digits(q[1:], end, 2)
		return q, kind, false
	case c == '0':
		if intrinsics.ptr_sub(end, q) > 1 && q[1] - '0' < 10 {
			return q[1:], .Bad_Escape, false
		}
		return q[1:], .None, false
	case c - '1' < 9:
		return q, .Bad_Escape, false
	case c == '\r':
		if intrinsics.ptr_sub(end, q) > 1 && q[1] == '\n' {
			return q[2:], .None, false
		}
		return q[1:], .None, false
	case c < 0x80:
		return q[1:], .None, false
	}
	q, kind = spell.utf8_char(q, end)
	return q, kind, false
}

// The state at a single-quoted JSON5 string value.
@(private, enable_target_feature = STATE_FEATURES)
st_string5 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q, stop, ok, _ := string_short(STATE_TIER, p, end, '\'')
	if !ok {
		w.resume = stop
		return #must_tail st_string5_long(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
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

// The state at a single-quoted JSON5 string that `string_short` refused, at the first byte it stopped at, `w.resume`,
// nil for none within 32 bytes.
@(private, enable_target_feature = STATE_FEATURES)
st_string5_long :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q: [^]u8
	ok: bool
	stop := w.resume
	if stop == nil {
		q, stop, ok, _ = string_lean(STATE_TIER, p[32:] if intrinsics.ptr_sub(end, p) > 32 else p, end, '\'')
	}
	spelling := tape.SPELLING_ASCII
	// The block readers take only JSON's escapes, so a first escape of JSON5's alone goes to `string_exact`.
	escaped := stop != nil && stop[0] == '\\'
	json_escape := !escaped || intrinsics.ptr_sub(end, stop) > 1 && (spell.ESCAPED[stop[1]] != 0 || stop[1] == 'u')
	if !ok && escaped && json_escape {
		q, ok = string_escaped(STATE_TIER, stop, end, '\'')
		spelling = tape.SPELLING_DECODE
	}
	if !ok && json_escape {
		q, spelling, ok = string_block(w, p, end, '\'')
	}
	if !ok {
		kind: tape.Fault_Kind
		if q, spelling, kind = string_exact_in(w, p, end); kind != .None {
			return fault(w, hs, q, kind)
		}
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

// The state at a JSON5 key that opens with no `"`. Reads a plain ASCII identifier through the colon to the value, and
// passes any other key to `st_spec_key`. No gap is learned around an unquoted key, so a walk with gaps counts its
// member as a miss.
@(private, enable_target_feature = STATE_FEATURES)
st_key_ident :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	q := ident_ascii(p, end)
	if q == nil {
		return #must_tail st_spec_key(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if too_wide(p, q) {
		return fault(w, hs, p, .Too_Wide)
	}
	a := emit(w, on, &hs, .String, .Key, p, q, 0)
	if a == .Stop {
		return stopped(w, hs, q)
	}
	if grows(C, a) {
		return #must_tail st_grow_key(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if gaps_on(m) {
		if gap_miss(w, p) {
			when .Skips in C {
				if a == .Skip {
					stop_gaps(w, q, d)
					return #must_tail st_skip_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, GAP_OFF, on, T)
				}
			}
			return #must_tail st_stop_gaps(q, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
		}
	}
	if r := colon_fast(q, end); r != nil {
		when .Skips in C {
			if a == .Skip {
				return #must_tail go_skip_value(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
			}
		}
		return #must_tail go_value(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
	}
	when .Skips in C {
		if a == .Skip {
			return #must_tail st_skip_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
		}
	}
	return #must_tail go_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
}

// One past the unquoted key at `p` when it is plain ASCII, a letter, `$` or `_` and then those or digits, and an ASCII
// byte other than `\` follows it, else nil when `ident5` must read it.
@(private)
ident_ascii :: #force_inline proc "contextless" (p, end: [^]u8) -> [^]u8 #no_bounds_check {
	if IDENT[p[0]] != IDENT_START {
		return nil
	}
	q := p[1:]
	for q < end && IDENT[q[0]] != 0 {
		q = q[1:]
	}
	if q >= end || q[0] >= 0x80 || q[0] == '\\' {
		return nil
	}
	return q
}

// The state at a JSON5 key that JSON refused, a single-quoted string or an ECMAScript 5.1 IdentifierName, which reads on
// through the colon to the value. A byte that starts no key faults `Bad_Char`.
@(private, cold, enable_target_feature = STATE_FEATURES)
st_key5 :: #force_no_inline proc "preserve/none" (p, end: [^]u8, d: u64, ind: Indent_Arg, w: ^Walk($S, $H, $LAX, $C), s0, s1, s2, m: u64, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $T: kernel.Tier) -> hook.Walk_Result {
	hs := hook.Regs{s0, s1, s2}
	quoted := p[0] == '\''
	q: [^]u8
	spelling: u16
	kind: tape.Fault_Kind
	if quoted {
		q, spelling, kind = string_exact_in(w, p, end)
	} else {
		esc: bool
		q, esc, kind = ident5(p, end)
		spelling = tape.SPELLING_DECODE if esc else 0
		when LAX {
			if kind == .Truncated && piece_more(w) {
				piece_cut_ident(w, p, end)
			}
		}
	}
	if kind != .None {
		return fault(w, hs, q, kind)
	}
	if q == p {
		return fault(w, hs, p, .Bad_Char, .Identifier)
	}
	if too_wide(p, q) {
		return fault(w, hs, p, .Too_Wide)
	}
	a: hook.Action
	if quoted {
		a = emit_string(w, on, &hs, .Key, p, q, spelling)
	} else {
		// An unquoted key's token is its bare span, with `SPELLING_QUOTED` clear.
		a = emit(w, on, &hs, .String, .Key, p, q, spelling)
	}
	if a == .Stop {
		return stopped(w, hs, q)
	}
	if grows(C, a) {
		return #must_tail st_grow_key(p, end, d, ind, w, hs.a, hs.b, hs.c, m, on, T)
	}
	if r := colon_fast(q, end); r != nil {
		when .Skips in C {
			if a == .Skip {
				return #must_tail go_skip_value(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
			}
		}
		return #must_tail go_value(r, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
	}
	when .Skips in C {
		if a == .Skip {
			return #must_tail st_skip_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
		}
	}
	return #must_tail go_colon(q, end, d, ind, w, hs.a, hs.b, hs.c, gap_next(m), on, T)
}

// The character of an identifier at `q` that is no ASCII identifier byte, a `\u` escape or a UTF-8 character, which
// `r` steps past, and whether it is an escape, or the fault. `r` is `q` for a character that ends the identifier.
@(private, cold)
ident5_char :: #force_no_inline proc "contextless" (q, end: [^]u8, start: bool) -> (r: [^]u8, esc: bool, kind: tape.Fault_Kind) #no_bounds_check {
	if q[0] == '\\' {
		if intrinsics.ptr_sub(end, q) < 2 {
			return end, false, .Truncated
		}
		if q[1] != 'u' {
			return q[1:], false, .Bad_Escape
		}
		unit: u32
		if unit, r, kind = escape_digits(q[2:], end, 4); kind != .None {
			return r, false, kind
		}
		if !ident_char(rune(unit), start) {
			return q, false, .Bad_Escape
		}
		return r, true, .None
	}
	r, kind = spell.utf8_char(q, end)
	if kind != .None {
		return r, false, kind
	}
	ch, _ := utf8.decode_rune_in_bytes(q[:intrinsics.ptr_sub(r, q)])
	if !ident_char(ch, start) {
		return q, false, .None
	}
	return r, false, .None
}

// One past the unquoted key at `p`, an ECMAScript 5.1 IdentifierName, and whether it holds a `\u` escape, or `p` when
// no identifier starts there. It ends before the first character that cannot continue it. A malformed `\u` escape, or
// one that writes a character not allowed there, faults `Bad_Escape`, and malformed UTF-8 faults as in a string.
@(private)
ident5 :: proc "contextless" (p, end: [^]u8) -> (q: [^]u8, esc: bool, kind: tape.Fault_Kind) {
	return ident5_on(p, p, end, false)
}

// `ident5` read on from `from`, a character's first byte in the identifier that starts at `p`, with `escaped` for an
// escape before it. Only `from == p` reads `p`.
@(private)
ident5_on :: #force_inline proc "contextless" (p, from, end: [^]u8, escaped: bool) -> (q: [^]u8, esc: bool, kind: tape.Fault_Kind) #no_bounds_check {
	q, esc = from, escaped
	// A digit may not be the first character.
	if q == p && q < end && q[0] - '0' < 10 {
		return
	}
	for q < end {
		c := q[0]
		if c < 0x80 && c != '\\' {
			if IDENT[c] == 0 {
				return q, esc, .None
			}
			q = q[1:]
			continue
		}
		r, e, k := ident5_char(q, end, q == p)
		if k != .None {
			return r, esc, k
		}
		if r == q {
			return q, esc, .None
		}
		q, esc = r, esc || e
	}
	return
}

// Whether `r` may be in an identifier. As the first character it is a letter (Lu, Ll, Lt, Lm, Lo, Nl), `$` or `_`.
// Later it may also be a mark (Mn, Mc), a decimal digit (Nd), a connector (Pc), ZWNJ or ZWJ.
@(private, cold)
ident_char :: #force_no_inline proc "contextless" (r: rune, start: bool) -> bool {
	context = runtime.default_context()
	if r == '$' || r == '_' || unicode.is_letter(r) || unicode.in_range(r, unicode.nl_ranges) {
		return true
	}
	if start {
		return false
	}
	if r == 0x200c || r == 0x200d {
		return true
	}
	return unicode.in_range(r, unicode.mn_ranges) || unicode.in_range(r, unicode.mc_ranges) || unicode.in_range(r, unicode.nd_ranges) || unicode.in_range(r, unicode.pc_ranges)
}

// The ASCII bytes an identifier may hold: `IDENT_START` for one it may start with (a letter, `$` or `_`), 2 for a
// digit and 0 for any other byte.
@(private, rodata)
IDENT := [256]u8 {
	'a' ..= 'z' = IDENT_START,
	'A' ..= 'Z' = IDENT_START,
	'$' = IDENT_START,
	'_' = IDENT_START,
	'0' ..= '9' = 2,
}

@(private)
IDENT_START :: 1

// Maximum hex digits fitting in `u64`, and maximum hex digits respelled to decimal (bounds quadratic limb conversion).
@(private = "file")
MAX_HEX_DIGITS_U64 :: 16
@(private = "file")
MAX_HEX_DIGITS :: 4096

// Start of significant hex digits in `b` (past optional sign, `0x`, and leading zeros, retaining one digit if all zero), or -1.
@(private = "file")
hex5_digits_start :: proc "contextless" (b: []u8) -> int #no_bounds_check {
	if len(b) == 0 {
		return -1
	}
	prefix := 3 if b[0] == '+' || b[0] == '-' else 2
	if len(b) <= prefix || b[prefix - 2] != '0' || b[prefix - 1] | 0x20 != 'x' {
		return -1
	}
	at := prefix
	for at + 1 < len(b) && b[at] == '0' {
		at += 1
	}
	return at
}

// Buffer bytes required by `number5_text` to respell JSON5 number `t` as RFC 8259 decimal, or 0 if unspellable.
@(private)
number5_room :: proc "contextless" (src: []u8, t: tape.Node) -> int #no_bounds_check {
	#partial switch Number_Spelling(t.spelling & tape.NUMBER_KIND) {
	case .Json:
		return int(t.n)
	case .Decimal:
		return int(t.n) + 2 if int(t.n) <= max(int) - 2 else 0
	case .Hex:
		b := src[t.lo:][:t.n]
		at := hex5_digits_start(b)
		if at < 0 {
			return 0
		}
		digits := len(b) - at
		if digits <= MAX_HEX_DIGITS_U64 {
			return 24
		}
		if digits <= MAX_HEX_DIGITS {
			return digits * 5 / 4 + 4
		}
	}
	return 0
}

// Respells JSON5 number `t` (`+1`, `.5`, `5.`, `0x1F`, wide hex) into `buf` as an RFC 8259 number; false if unspellable.
@(private, cold)
number5_text :: #force_no_inline proc "contextless" (src: []u8, t: tape.Node, buf: []u8) -> (string, bool) #no_bounds_check {
	b := src[t.lo:][:t.n]
	#partial switch Number_Spelling(t.spelling & tape.NUMBER_KIND) {
	case .Json:
		return string(b), true
	case .Decimal:
		if len(b) == 0 || len(b) > max(int) - 2 || len(buf) < len(b) + 2 {
			return "", false
		}
		return string(buf[:respell_decimal5(buf, b)]), true
	case .Hex:
		at := hex5_digits_start(b)
		if at < 0 {
			return "", false
		}
		digits := len(b) - at
		if digits <= MAX_HEX_DIGITS_U64 {
			if len(buf) < 24 {
				return "", false
			}
			return hex5_u64_text(buf, b, at), true
		}
		if digits <= MAX_HEX_DIGITS && len(buf) >= digits * 5 / 4 + 4 {
			return string(buf[:decimal_of_hex5(buf, b, at)]), true
		}
	}
	return "", false
}

// Writes JSON5 decimal `b` (`+1`, `.5`, `5.`, `+.5e3`) as RFC 8259 decimal at `dst`. Invariant: `len(dst) >= len(b) + 2`.
@(private = "file")
respell_decimal5 :: proc "contextless" (dst, b: []u8) -> int #no_bounds_check {
	n, i := 0, 0
	if b[0] == '+' || b[0] == '-' {
		if b[0] == '-' {
			dst[0] = '-'
			n = 1
		}
		i = 1
	}
	if i < len(b) && b[i] == '.' {
		dst[n] = '0'
		n += 1
	}
	for ; i < len(b); i += 1 {
		dst[n] = b[i]
		n += 1
		if b[i] == '.' && (i + 1 == len(b) || b[i + 1] - '0' >= 10) {
			dst[n] = '0'
			n += 1
		}
	}
	return n
}

// Formats hex integer `b[at:]` (<= 16 digits) into `dst`. Invariant: `len(dst) >= 24`, `at < len(b)`.
@(private = "file")
hex5_u64_text :: proc "contextless" (dst, b: []u8, at: int) -> string #no_bounds_check {
	v: u64
	for c in b[at:] {
		v = v << 4 | u64(spell.HEX_NIBBLE[c])
	}
	if b[0] == '-' && v != 0 {
		dst[0] = '-'
		return string(dst[:1 + spell.put_u64(&dst[1], v)])
	}
	return string(dst[:spell.put_u64(&dst[0], v)])
}

// Converts hex integer `b[at:]` (<= `MAX_HEX_DIGITS`) to decimal limbs in `dst`. Invariant: `len(dst) >= (len(b) - at) * 5 / 4 + 4`.
@(private = "file")
decimal_of_hex5 :: proc "contextless" (dst, b: []u8, at: int) -> int #no_bounds_check {
	LIMB :: 1_000_000_000
	limbs: [MAX_HEX_DIGITS / 7 + 2]u32 = ---
	held := 1
	limbs[0] = 0
	for i := at; i < len(b); i += 1 {
		carry := u64(spell.HEX_NIBBLE[b[i]])
		for k in 0 ..< held {
			v := u64(limbs[k]) * 16 + carry
			limbs[k], carry = u32(v % LIMB), v / LIMB
		}
		if carry != 0 {
			limbs[held] = u32(carry)
			held += 1
		}
	}
	n := 0
	if b[0] == '-' && (held > 1 || limbs[0] != 0) {
		dst[0] = '-'
		n = 1
	}
	for k := held - 1; k >= 0; k -= 1 {
		digits: [9]u8 = ---
		v := limbs[k]
		d := len(digits)
		for {
			d -= 1
			digits[d] = '0' + u8(v % 10)
			v /= 10
			if v == 0 && (k == held - 1 || d == 0) {
				break
			}
		}
		n += copy(dst[n:], digits[d:])
	}
	return n
}
