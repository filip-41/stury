package xsd

import "base:runtime"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

@(private = "file") XML_NAME_START_CLASS :: `A-Za-z_:`
@(private = "file") XML_NAME_CHAR_CLASS  :: `A-Za-z0-9._:\-`
@(private = "file") XML_WS_CLASS         :: ` \t\n\r`
@(private = "file") MAX_CLASS_SUB_DEPTH  :: 32
// Keeps translated group nesting safely under `lib/base/regex`'s `MAX_PARSE_DEPTH` (128 on wasm32 at 2/group).
@(private = "file") MAX_REGEX_PAREN_DEPTH :: 56
// Strictly below `lib/base/regex`'s `MAX_REPEAT` (100_000) so oversized quantifiers fail early in `compile_xsd`
// without importing `lib/base/regex` (preserving Wasm DCE).
@(private = "file") MAX_REGEX_REPEAT :: 99_999

@(private)
Regex_Status :: enum u8 {
	Ok,
	Invalid,
	Unsupported,
	Oom,
}

@(private)
Regex_Writer :: struct {
	sb:  strings.Builder,
	oom: bool,
}

@(private)
rw_byte :: proc(w: ^Regex_Writer, b: u8) {
	if w.oom { return }
	if _, err := strings.write_byte(&w.sb, b); err != nil { w.oom = true }
}

@(private)
rw_str :: proc(w: ^Regex_Writer, s: string) {
	if w.oom { return }
	if _, err := strings.write_string(&w.sb, s); err != nil { w.oom = true }
}

@(private)
rw_u64 :: proc(w: ^Regex_Writer, v: u64) {
	if w.oom { return }
	if _, err := strings.write_u64(&w.sb, v); err != nil { w.oom = true }
}

@(private)
write_regex_escaped :: proc(w: ^Regex_Writer, s: string) {
	for i in 0 ..< len(s) {
		switch s[i] {
		case '\\', '.', '^', '$', '*', '+', '?', '(', ')', '[', ']', '{', '}', '|', '/':
			rw_byte(w, '\\')
		}
		rw_byte(w, s[i])
	}
}

// ASCII character set plus `above_ascii` (whether all non-ASCII code points >= 0x80 are included).
@(private = "file")
Ascii_Class :: struct {
	bits:        u128,
	above_ascii: bool,
}

@(private = "file")
ac_range :: proc "contextless" (lo, hi: u8) -> u128 {
	// Inclusive bitmask over [lo..=hi] within 0..=127.
	cnt := u32(hi - lo) + 1
	mask := ~u128(0) if cnt == 128 else ((u128(1) << cnt) - 1)
	return mask << u32(lo)
}

@(private = "file")
ac_shorthand :: proc "contextless" (esc: u8) -> (c: Ascii_Class, ok: bool) {
	ws := (u128(1) << ' ') | (u128(1) << '\t') | (u128(1) << '\r') | (u128(1) << '\n')
	dig := ac_range('0', '9')
	alpha := ac_range('A', 'Z') | ac_range('a', 'z')
	word := alpha | dig | (u128(1) << '_')
	name_start := alpha | (u128(1) << '_') | (u128(1) << ':')
	name_char := name_start | dig | (u128(1) << '.') | (u128(1) << '-')
	switch esc {
	case 's': return {bits = ws}, true
	case 'S': return {bits = ~ws, above_ascii = true}, true
	case 'd': return {bits = dig}, true
	case 'D': return {bits = ~dig, above_ascii = true}, true
	case 'w': return {bits = word}, true
	case 'W': return {bits = ~word, above_ascii = true}, true
	case 'i': return {bits = name_start}, true
	case 'I': return {bits = ~name_start, above_ascii = true}, true
	case 'c': return {bits = name_char}, true
	case 'C': return {bits = ~name_char, above_ascii = true}, true
	}
	return {}, false
}

@(private = "file")
write_class_char :: proc(w: ^Regex_Writer, c: u8) {
	switch c {
	case '\n': rw_str(w, `\n`); return
	case '\r': rw_str(w, `\r`); return
	case '\t': rw_str(w, `\t`); return
	case '\\', ']', '-', '^', '[':
		rw_byte(w, '\\'); rw_byte(w, c); return
	}
	if c < 0x20 || c == 0x7f {
		hex := "0123456789ABCDEF"
		rw_str(w, `\x`); rw_byte(w, hex[c >> 4]); rw_byte(w, hex[c & 0xF])
		return
	}
	rw_byte(w, c)
}

@(private = "file")
ac_emit :: proc(w: ^Regex_Writer, c: Ascii_Class) {
	neg := c.above_ascii
	bits := ~c.bits if neg else c.bits
	if bits == 0 {
		rw_str(w, `[\s\S]` if neg else `[^\s\S]`)
		return
	}
	rw_str(w, "[^" if neg else "[")
	for ch := u32(0); ch < 128; {
		if (bits & (u128(1) << ch)) == 0 { ch += 1; continue }
		lo := ch
		for ch + 1 < 128 && (bits & (u128(1) << (ch + 1))) != 0 { ch += 1 }
		write_class_char(w, u8(lo))
		if ch > lo + 1 { rw_byte(w, '-'); write_class_char(w, u8(ch)) } else if ch == lo + 1 { write_class_char(w, u8(ch)) }
		ch += 1
	}
	rw_byte(w, ']')
}

@(private = "file")
is_xsd_single_char_esc :: proc "contextless" (c: u8) -> bool {
	switch c {
	case 'n', 'r', 't', '\\', '|', '.', '-', '^', '?', '*', '+', '{', '}', '(', ')', '[', ']': return true
	}
	return false
}

@(private = "file")
xsd_single_esc_byte :: proc "contextless" (c: u8) -> u8 {
	switch c {
	case 'n': return '\n'
	case 'r': return '\r'
	case 't': return '\t'
	}
	return c
}

// Validates W3C XSD General Category names supported by ECMA-262 `\p{...}` / `\P{...}` (rejects `\p{Is...}` blocks).
@(private = "file")
is_valid_unicode_category :: proc "contextless" (cat: string) -> bool {
	switch cat {
	case "L", "Lu", "Ll", "Lt", "Lm", "Lo",
	     "M", "Mn", "Mc", "Me",
	     "N", "Nd", "Nl", "No",
	     "P", "Pc", "Pd", "Ps", "Pe", "Pi", "Pf", "Po",
	     "Z", "Zs", "Zl", "Zp",
	     "S", "Sm", "Sc", "Sk", "So",
	     "C", "Cc", "Cf", "Co", "Cn":
		return true
	}
	return false
}

@(private = "file")
parse_prop_escape :: proc "contextless" (pat: string, i: int) -> (cat: string, next_i: int, ok: bool) {
	if i >= len(pat) || pat[i] != '{' { return "", i, false }
	close := strings.index_byte(pat[i + 1:], '}')
	if close <= 0 { return "", i, false }
	cat = pat[i + 1 : i + 1 + close]
	if !is_valid_unicode_category(cat) { return "", i, false }
	return cat, i + 1 + close + 1, true
}

@(private = "file")
Class_Status :: enum u8 {
	Ok,
	Non_Ascii,
	Invalid,
	Unsupported,
}

// Single-pass recursive parser for ASCII XSD `[...]` character classes (with `^`, ranges, shorthands, and nested `-[sub]`).
// Returns `.Non_Ascii` when the class contains non-ASCII UTF-8 bytes or `\p{...}`/`\P{...}` so the caller falls back to `translate_unicode_class`.
@(private = "file")
parse_ascii_class_expr :: proc "contextless" (pat: string, start, depth: int) -> (res: Ascii_Class, next_i: int, st: Class_Status) {
	n := len(pat)
	if depth > MAX_CLASS_SUB_DEPTH || start >= n || pat[start] != '[' { return {}, start, .Invalid }
	i := start + 1
	neg := false
	if i < n && pat[i] == '^' { neg = true; i += 1 }
	if i >= n || pat[i] == ']' { return {}, start, .Invalid } // reject empty `[]` / `[^]`
	has_any := false
	for i < n {
		c := pat[i]
		if c == ']' {
			if !has_any { return {}, start, .Invalid }
			if neg { res = {bits = ~res.bits, above_ascii = !res.above_ascii} }
			return res, i + 1, .Ok
		}
		if c == '-' && i + 1 < n && pat[i + 1] == '[' {
			if !has_any { return {}, start, .Invalid }
			if neg { res = {bits = ~res.bits, above_ascii = !res.above_ascii} }
			sub, after_sub, sst := parse_ascii_class_expr(pat, i + 1, depth + 1)
			if sst != .Ok { return {}, start, sst }
			if after_sub >= n || pat[after_sub] != ']' { return {}, start, .Invalid }
			return {bits = res.bits & ~sub.bits, above_ascii = res.above_ascii && !sub.above_ascii}, after_sub + 1, .Ok
		}
		if c == '[' { return {}, start, .Invalid }

		is_short := false
		atom_ch: u8 = 0
		short_cls: Ascii_Class
		if c == '\\' {
			if i + 1 >= n { return {}, start, .Invalid }
			nx := pat[i + 1]
			if nx == 'p' || nx == 'P' || nx >= 0x80 { return {}, start, .Non_Ascii }
			if sc, sc_ok := ac_shorthand(nx); sc_ok {
				is_short, short_cls = true, sc
				i += 2
			} else if is_xsd_single_char_esc(nx) {
				atom_ch = xsd_single_esc_byte(nx)
				i += 2
			} else {
				return {}, start, .Invalid
			}
		} else {
			if c >= 0x80 { return {}, start, .Non_Ascii }
			atom_ch = c
			i += 1
		}
		has_any = true

		if i < n && pat[i] == '-' && i + 1 < n && pat[i + 1] != ']' && pat[i + 1] != '[' {
			if is_short { return {}, start, .Invalid }
			i += 1
			hi_ch: u8 = 0
			if pat[i] == '\\' {
				if i + 1 >= n { return {}, start, .Invalid }
				if pat[i + 1] >= 0x80 { return {}, start, .Non_Ascii }
				if !is_xsd_single_char_esc(pat[i + 1]) { return {}, start, .Invalid }
				hi_ch = xsd_single_esc_byte(pat[i + 1])
				i += 2
			} else {
				if pat[i] >= 0x80 { return {}, start, .Non_Ascii }
				if pat[i] == '[' { return {}, start, .Invalid }
				hi_ch = pat[i]
				i += 1
			}
			if hi_ch < atom_ch { return {}, start, .Invalid }
			res.bits |= ac_range(atom_ch, hi_ch)
		} else if is_short {
			res = {bits = res.bits | short_cls.bits, above_ascii = res.above_ascii || short_cls.above_ascii}
		} else {
			res.bits |= u128(1) << u32(atom_ch)
		}
	}
	return {}, start, .Invalid
}

@(private = "file")
read_unicode_class_rune :: proc(pat: string, i: int, emit: bool, w: ^Regex_Writer) -> (r: rune, next_i: int, ok: bool) {
	if pat[i] == '\\' {
		if i + 1 >= len(pat) || !is_xsd_single_char_esc(pat[i + 1]) { return 0, i, false }
		if emit { rw_byte(w, '\\'); rw_byte(w, pat[i + 1]) }
		return rune(xsd_single_esc_byte(pat[i + 1])), i + 2, true
	}
	if pat[i] == '[' { return 0, i, false }
	dr, sz := utf8.decode_rune_in_string(pat[i:])
	if sz == 0 || (dr == utf8.RUNE_ERROR && sz == 1) { return 0, i, false }
	if emit { rw_str(w, pat[i : i + sz]) }
	return dr, i + sz, true
}

// Translates a non-ASCII / `\p{...}` character class starting at `start` (`[`) directly into `w` in one pass,
// decoding full UTF-8 runes to reject inverted ranges and reporting `.Unsupported` on valid Unicode class subtraction.
@(private = "file")
translate_unicode_class :: proc(pat: string, start: int, w: ^Regex_Writer, depth := 0) -> (next_i: int, st: Class_Status) {
	n := len(pat)
	if depth > MAX_CLASS_SUB_DEPTH || start >= n || pat[start] != '[' { return start, .Invalid }
	i := start + 1
	emit := depth == 0
	if emit { rw_byte(w, '[') }
	if i < n && pat[i] == '^' {
		if emit { rw_byte(w, '^') }
		i += 1
	}
	if i >= n || pat[i] == ']' { return start, .Invalid }

	has_any, has_unsupported := false, false
	for i < n && !w.oom {
		c := pat[i]
		if c == ']' {
			if !has_any { return start, .Invalid }
			if emit { rw_byte(w, ']') }
			return i + 1, .Unsupported if has_unsupported else .Ok
		}
		if c == '-' && i + 1 < n && pat[i + 1] == '[' {
			if !has_any { return start, .Invalid }
			after_sub, sst := translate_unicode_class(pat, i + 1, w, depth + 1)
			if sst == .Invalid || after_sub >= n || pat[after_sub] != ']' { return start, .Invalid }
			return after_sub + 1, .Unsupported
		}

		is_short := false
		lo_r: rune = 0
		if c == '\\' {
			if i + 1 >= n { return start, .Invalid }
			nx := pat[i + 1]
			switch nx {
			case 's': if emit { rw_str(w, XML_WS_CLASS) }; is_short = true; i += 2
			case 'i': if emit { rw_str(w, XML_NAME_START_CLASS) }; is_short = true; i += 2
			case 'c': if emit { rw_str(w, XML_NAME_CHAR_CLASS) }; is_short = true; i += 2
			case 'd', 'w': if emit { rw_byte(w, '\\'); rw_byte(w, nx) }; is_short = true; i += 2
			case 'S', 'D', 'W', 'I', 'C': has_unsupported, is_short = true, true; i += 2
			case 'p', 'P':
				cat, after, pok := parse_prop_escape(pat, i + 2)
				if !pok { return start, .Invalid }
				if emit { rw_byte(w, '\\'); rw_byte(w, nx); rw_byte(w, '{'); rw_str(w, cat); rw_byte(w, '}') }
				is_short, i = true, after
			case:
				rok: bool
				lo_r, i, rok = read_unicode_class_rune(pat, i, emit, w)
				if !rok { return start, .Invalid }
			}
		} else {
			rok: bool
			lo_r, i, rok = read_unicode_class_rune(pat, i, emit, w)
			if !rok { return start, .Invalid }
		}
		has_any = true

		if i < n && pat[i] == '-' && i + 1 < n && pat[i + 1] != ']' && pat[i + 1] != '[' {
			if is_short { return start, .Invalid }
			if emit { rw_byte(w, '-') }
			hi_r, after_hi, hok := read_unicode_class_rune(pat, i + 1, emit, w)
			if !hok || hi_r < lo_r { return start, .Invalid }
			i = after_hi
		}
	}
	return start, .Invalid
}

@(private = "file")
parse_quantifier_brace :: proc(pat: string, start: int) -> (next_i: int, lo: u64, ok: bool) {
	n := len(pat)
	i := start + 1
	d1 := i
	for i < n && pat[i] >= '0' && pat[i] <= '9' { i += 1 }
	if i == d1 || i >= n { return start, 0, false }
	lo_v, lo_ok := strconv.parse_u64_of_base(pat[d1:i], 10)
	if !lo_ok || lo_v > MAX_REGEX_REPEAT { return start, 0, false }
	if pat[i] == '}' { return i + 1, lo_v, true }
	if pat[i] != ',' { return start, 0, false }
	i += 1
	if i < n && pat[i] == '}' { return i + 1, lo_v, true }
	d2 := i
	for i < n && pat[i] >= '0' && pat[i] <= '9' { i += 1 }
	if i == d2 || i >= n || pat[i] != '}' { return start, 0, false }
	hi_v, hi_ok := strconv.parse_u64_of_base(pat[d2:i], 10)
	if !hi_ok || hi_v < lo_v || hi_v > MAX_REGEX_REPEAT { return start, 0, false }
	return i + 1, lo_v, true
}

// Translates a single W3C XSD regular expression into an unanchored ECMA-262 fragment into `w`.
@(private = "file")
translate_xsd_body :: proc(pat: string, w: ^Regex_Writer) -> Regex_Status {
	paren_depth := 0
	can_quantify := false
	i := 0
	n := len(pat)
	for i < n && !w.oom {
		c := pat[i]
		switch c {
		case '\\':
			if i + 1 >= n { return .Invalid }
			nx := pat[i + 1]
			switch nx {
			case '-': rw_byte(w, '-') // `\-` outside `[...]` is illegal in ECMA-262 `u` mode
			case 's': rw_str(w, `[` + XML_WS_CLASS + `]`)
			case 'S': rw_str(w, `[^` + XML_WS_CLASS + `]`)
			case 'i': rw_str(w, `[` + XML_NAME_START_CLASS + `]`)
			case 'I': rw_str(w, `[^` + XML_NAME_START_CLASS + `]`)
			case 'c': rw_str(w, `[` + XML_NAME_CHAR_CLASS + `]`)
			case 'C': rw_str(w, `[^` + XML_NAME_CHAR_CLASS + `]`)
			case 'd', 'D', 'w', 'W': rw_byte(w, '\\'); rw_byte(w, nx)
			case 'p', 'P':
				cat, after, pok := parse_prop_escape(pat, i + 2)
				if !pok { return .Invalid }
				rw_byte(w, '\\'); rw_byte(w, nx); rw_byte(w, '{'); rw_str(w, cat); rw_byte(w, '}')
				can_quantify = true
				i = after
				continue
			case:
				if !is_xsd_single_char_esc(nx) { return .Invalid }
				rw_byte(w, '\\'); rw_byte(w, nx)
			}
			can_quantify = true
			i += 2

		case '^', '$':
			rw_byte(w, '\\'); rw_byte(w, c)
			can_quantify = true
			i += 1

		case '.':
			// W3C XSD `.` matches any character except `\r` and `\n` (unlike ECMA-262 `.`, it matches `\u2028`/`\u2029`).
			rw_str(w, `[^\r\n]`)
			can_quantify = true
			i += 1

		case '(':
			paren_depth += 1
			if paren_depth > MAX_REGEX_PAREN_DEPTH { return .Invalid }
			// Non-capturing group: XSD regex has no backreferences and ECMA `MAX_CAPTURES` caps capturing groups at 32,767.
			rw_str(w, "(?:")
			can_quantify = false
			i += 1

		case ')':
			if paren_depth == 0 { return .Invalid }
			paren_depth -= 1
			rw_byte(w, ')')
			can_quantify = true
			i += 1

		case '|':
			rw_byte(w, '|')
			can_quantify = false
			i += 1

		case '*', '+', '?':
			if !can_quantify { return .Invalid }
			rw_byte(w, c)
			can_quantify = false
			i += 1

		case '{':
			if !can_quantify { return .Invalid }
			after, _, qok := parse_quantifier_brace(pat, i)
			if !qok { return .Invalid }
			rw_str(w, pat[i:after])
			can_quantify = false
			i = after

		case '}', ']':
			return .Invalid

		case '[':
			cls, after, cst := parse_ascii_class_expr(pat, i, 0)
			switch cst {
			case .Ok:
				ac_emit(w, cls)
				i = after
			case .Non_Ascii:
				u_after, ust := translate_unicode_class(pat, i, w)
				if w.oom { return .Oom }
				if ust == .Unsupported { return .Unsupported }
				if ust != .Ok { return .Invalid }
				i = u_after
			case .Unsupported: return .Unsupported
			case .Invalid:     return .Invalid
			}
			can_quantify = true

		case:
			rw_byte(w, c)
			can_quantify = true
			i += 1
		}
	}
	if w.oom { return .Oom }
	return .Ok if paren_depth == 0 else .Invalid
}

@(private = "file")
skip_xsd_class :: proc "contextless" (pat: string, start: int) -> int {
	cd, j, n := 1, start + 1, len(pat)
	for j < n && cd > 0 {
		if pat[j] == '\\' { j += 2; continue }
		if pat[j] == '-' && j + 1 < n && pat[j + 1] == '[' { cd += 1; j += 2; continue }
		if pat[j] == ']' { cd -= 1 }
		j += 1
	}
	return j
}

// Reports whether a valid W3C XSD regular expression matches the empty string `""`.
@(private)
xsd_pattern_matches_empty :: proc(pat: string, depth := 0) -> bool {
	if depth > MAX_REGEX_PAREN_DEPTH { return false }
	n := len(pat)
	if n == 0 { return true }
	branch_nullable := true
	for i := 0; i < n; {
		c := pat[i]
		if c == '|' {
			if branch_nullable { return true }
			branch_nullable = true
			i += 1
			continue
		}
		atom_nullable := false
		switch c {
		case '(':
			d, j := 1, i + 1
			for j < n && d > 0 {
				switch pat[j] {
				case '\\': j += 2
				case '[':  j = skip_xsd_class(pat, j)
				case '(':  d += 1; j += 1
				case ')':  d -= 1; j += 1
				case:      j += 1
				}
			}
			atom_nullable = xsd_pattern_matches_empty(pat[i + 1 : j - 1], depth + 1)
			i = j
		case '[':
			i = skip_xsd_class(pat, i)
		case '\\':
			if i + 1 < n && (pat[i + 1] == 'p' || pat[i + 1] == 'P') {
				if _, after, pok := parse_prop_escape(pat, i + 2); pok { i = after } else { i += 2 }
			} else {
				i += 2
			}
		case:
			_, sz := utf8.decode_rune_in_string(pat[i:])
			i += max(sz, 1)
		}
		if i < n {
			switch pat[i] {
			case '*', '?': atom_nullable = true; i += 1
			case '+':      i += 1
			case '{':
				if after, lo, qok := parse_quantifier_brace(pat, i); qok {
					if lo == 0 { atom_nullable = true }
					i = after
				}
			}
		}
		if !atom_nullable { branch_nullable = false }
	}
	return branch_nullable
}

// Translates one or more XSD `<xs:pattern>` facets (OR'd within a single restriction step per W3C XSD)
// into an anchored ECMA-262 regular expression without depending on `lib/base/regex`.
@(private)
compile_xsd_patterns :: proc(pats: []string, scratch: runtime.Allocator) -> (ecma: string, st: Regex_Status) {
	if len(pats) == 0 { return "", .Ok }
	w := Regex_Writer{sb = strings.builder_make(0, 64, scratch)}
	rw_str(&w, "^(?:")
	for p, idx in pats {
		if idx > 0 { rw_byte(&w, '|') }
		if len(pats) > 1 { rw_str(&w, "(?:") }
		bst := translate_xsd_body(p, &w)
		if bst != .Ok { return "", bst }
		if len(pats) > 1 { rw_byte(&w, ')') }
	}
	rw_str(&w, ")$")
	if w.oom { return "", .Oom }
	return strings.to_string(w.sb), .Ok
}

// Translates a single XSD `<xs:pattern>` into an unanchored ECMA-262 fragment (for `xs:list` itemTypes).
@(private)
compile_xsd_fragment :: proc(pat: string, scratch: runtime.Allocator) -> (ecma: string, st: Regex_Status) {
	w := Regex_Writer{sb = strings.builder_make(0, len(pat) + 8, scratch)}
	bst := translate_xsd_body(pat, &w)
	if bst != .Ok { return "", bst }
	return strings.to_string(w.sb), .Ok
}
