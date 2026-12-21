package xsd

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/regex"
import "stury:lib/base/spell"

@(private = "file") XML_NAME_START_CLASS :: `A-Za-z_:`
@(private = "file") XML_NAME_CHAR_CLASS  :: `A-Za-z0-9._:\-`
@(private = "file") XML_WS_CLASS         :: ` \t\n\r`
@(private = "file") MAX_CLASS_SUB_DEPTH  :: 32
// Keeps translated group nesting safely under `lib/base/regex`'s `MAX_PARSE_DEPTH` (128 on wasm32 at 2/group).
@(private) MAX_REGEX_PAREN_DEPTH :: 48
// Below `lib/base/regex`'s `MAX_REPEAT` (100_000) so oversized quantifiers fail early in `compile_xsd`.
@(private) MAX_REGEX_REPEAT :: 99_999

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
		rw_str(w, `\x`); rw_byte(w, spell.HEX_UPPER[c >> 4]); rw_byte(w, spell.HEX_UPPER[c & 0xF])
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
Class_Status :: enum u8 {
	Ok,
	Non_Ascii,
	Invalid,
	Unsupported,
}

@(private = "file")
read_ascii_byte :: proc "contextless" (pat: string, i: int) -> (ch: u8, next_i: int, st: Class_Status) {
	if pat[i] == '\\' {
		if i + 1 >= len(pat) { return 0, i, .Invalid }
		if pat[i + 1] >= 0x80 { return 0, i, .Non_Ascii }
		b, ok := regex.single_char_esc(pat[i + 1])
		if !ok { return 0, i, .Invalid }
		return b, i + 2, .Ok
	}
	if pat[i] >= 0x80 { return 0, i, .Non_Ascii }
	return pat[i], i + 1, .Ok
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
			if nx == 'p' || nx == 'P' || nx >= 0x80 || (depth == 0 && (nx == 'd' || nx == 'D' || nx == 'W')) { return {}, start, .Non_Ascii }
			if sc, sc_ok := ac_shorthand(nx); sc_ok {
				is_short, short_cls = true, sc
				i += 2
			}
		}
		if !is_short {
			rst: Class_Status
			atom_ch, i, rst = read_ascii_byte(pat, i)
			if rst != .Ok { return {}, start, rst }
		}
		has_any = true

		if i < n && pat[i] == '-' && i + 1 < n && pat[i + 1] != ']' && pat[i + 1] != '[' {
			if is_short { return {}, start, .Invalid }
			hi_ch: u8
			rst: Class_Status
			hi_ch, i, rst = read_ascii_byte(pat, i + 1)
			if rst != .Ok { return {}, start, rst }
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
		if i + 1 >= len(pat) { return 0, i, false }
		b, bok := regex.single_char_esc(pat[i + 1])
		if !bok { return 0, i, false }
		if emit { rw_byte(w, '\\'); rw_byte(w, pat[i + 1]) }
		return rune(b), i + 2, true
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
			case 'd': if emit { rw_str(w, `\p{Nd}`) }; is_short = true; i += 2
			case 'D': if emit { rw_str(w, `\P{Nd}`) }; is_short = true; i += 2
			case 'W': if emit { rw_str(w, `\p{P}\p{Z}\p{C}`) }; is_short = true; i += 2
			case 'S', 'w', 'I', 'C': has_unsupported, is_short = true, true; i += 2
			case 'p', 'P':
				cat, after, pok := regex.parse_prop_escape(pat, i + 2)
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

// Translates a single W3C XSD regular expression into an unanchored ECMA-262 fragment into `w`
// and reports whether the pattern matches the empty string `""`.
@(private = "file")
translate_xsd_body :: proc(pat: string, w: ^Regex_Writer) -> (st: Regex_Status, nullable: bool) {
	frames: [MAX_REGEX_PAREN_DEPTH + 1]struct{alt, seq: bool}
	frames[0].seq = true
	paren_depth := 0
	can_quantify, has_atom, atom_nullable := false, false, false
	commit := #force_inline proc "contextless" (f: ^struct{alt, seq: bool}, has_atom, atom_nullable: ^bool) {
		if has_atom^ { f.seq &&= atom_nullable^; has_atom^, atom_nullable^ = false, false }
	}
	i := 0
	n := len(pat)
	for i < n && !w.oom {
		c := pat[i]
		switch c {
		case '\\':
			commit(&frames[paren_depth], &has_atom, &atom_nullable)
			if i + 1 >= n { return .Invalid, false }
			nx := pat[i + 1]
			switch nx {
			case '-': rw_byte(w, '-') // `\-` outside `[...]` is illegal in ECMA-262 `u` mode
			case 's': rw_str(w, `[` + XML_WS_CLASS + `]`)
			case 'S': rw_str(w, `[^` + XML_WS_CLASS + `]`)
			case 'i': rw_str(w, `[` + XML_NAME_START_CLASS + `]`)
			case 'I': rw_str(w, `[^` + XML_NAME_START_CLASS + `]`)
			case 'c': rw_str(w, `[` + XML_NAME_CHAR_CLASS + `]`)
			case 'C': rw_str(w, `[^` + XML_NAME_CHAR_CLASS + `]`)
			case 'd': rw_str(w, `\p{Nd}`)
			case 'D': rw_str(w, `\P{Nd}`)
			case 'w': rw_str(w, `[^\p{P}\p{Z}\p{C}]`)
			case 'W': rw_str(w, `[\p{P}\p{Z}\p{C}]`)
			case 'p', 'P':
				cat, after, pok := regex.parse_prop_escape(pat, i + 2)
				if !pok { return .Invalid, false }
				rw_byte(w, '\\'); rw_byte(w, nx); rw_byte(w, '{'); rw_str(w, cat); rw_byte(w, '}')
				has_atom, can_quantify = true, true
				i = after
				continue
			case:
				if _, ok := regex.single_char_esc(nx); !ok { return .Invalid, false }
				rw_byte(w, '\\'); rw_byte(w, nx)
			}
			has_atom, can_quantify = true, true
			i += 2

		case '^', '$':
			commit(&frames[paren_depth], &has_atom, &atom_nullable)
			rw_byte(w, '\\'); rw_byte(w, c)
			has_atom, can_quantify = true, true
			i += 1

		case '.':
			commit(&frames[paren_depth], &has_atom, &atom_nullable)
			// W3C XSD `.` matches any character except `\r` and `\n` (unlike ECMA-262 `.`, it matches `\u2028`/`\u2029`).
			rw_str(w, `[^\r\n]`)
			has_atom, can_quantify = true, true
			i += 1

		case '(':
			commit(&frames[paren_depth], &has_atom, &atom_nullable)
			paren_depth += 1
			if paren_depth > MAX_REGEX_PAREN_DEPTH { return .Invalid, false }
			frames[paren_depth] = {seq = true}
			// Non-capturing group: XSD regex has no backreferences and ECMA `MAX_CAPTURES` caps capturing groups at 32,767.
			rw_str(w, "(?:")
			can_quantify = false
			i += 1

		case ')':
			if paren_depth == 0 { return .Invalid, false }
			commit(&frames[paren_depth], &has_atom, &atom_nullable)
			grp := frames[paren_depth].alt || frames[paren_depth].seq
			paren_depth -= 1
			rw_byte(w, ')')
			atom_nullable, has_atom, can_quantify = grp, true, true
			i += 1

		case '|':
			f := &frames[paren_depth]
			commit(f, &has_atom, &atom_nullable)
			f.alt ||= f.seq
			f.seq = true
			rw_byte(w, '|')
			can_quantify = false
			i += 1

		case '*', '+', '?':
			if !can_quantify { return .Invalid, false }
			if c != '+' { atom_nullable = true }
			rw_byte(w, c)
			can_quantify = false
			i += 1

		case '{':
			if !can_quantify { return .Invalid, false }
			after, lo, qok := regex.parse_quantifier_brace(pat, i, MAX_REGEX_REPEAT)
			if !qok { return .Invalid, false }
			if lo == 0 { atom_nullable = true }
			rw_str(w, pat[i:after])
			can_quantify = false
			i = after

		case '}', ']':
			return .Invalid, false

		case '[':
			commit(&frames[paren_depth], &has_atom, &atom_nullable)
			cls, after, cst := parse_ascii_class_expr(pat, i, 0)
			#partial switch cst {
			case .Ok:
				ac_emit(w, cls)
				i = after
			case .Non_Ascii:
				u_after, ust := translate_unicode_class(pat, i, w)
				if w.oom { return .Oom, false }
				if ust == .Unsupported { return .Unsupported, false }
				if ust != .Ok { return .Invalid, false }
				i = u_after
			case .Invalid:     return .Invalid, false
			}
			has_atom, can_quantify = true, true

		case:
			commit(&frames[paren_depth], &has_atom, &atom_nullable)
			if c >= 0x80 {
				dr, sz := utf8.decode_rune_in_string(pat[i:])
				if sz == 0 || (dr == utf8.RUNE_ERROR && sz == 1) { return .Invalid, false }
				rw_str(w, pat[i : i + sz])
				i += sz
			} else {
				rw_byte(w, c)
				i += 1
			}
			has_atom, can_quantify = true, true
		}
	}
	if w.oom { return .Oom, false }
	if paren_depth != 0 { return .Invalid, false }
	commit(&frames[0], &has_atom, &atom_nullable)
	return .Ok, frames[0].alt || frames[0].seq
}

// Translates one or more XSD `<xs:pattern>` facets (OR'd within a single restriction step per W3C XSD)
// into an anchored ECMA-262 regular expression (or unanchored fragment when `anchored == false`).
@(private)
compile_xsd_patterns :: proc(pats: []string, scratch: runtime.Allocator, anchored := true) -> (ecma: string, st: Regex_Status, any_nullable: bool) {
	if len(pats) == 0 { return "", .Ok, false }
	w := Regex_Writer{sb = strings.builder_make(0, 64, scratch)}
	if anchored { rw_str(&w, "^(?:") }
	for p, idx in pats {
		if idx > 0 { rw_byte(&w, '|') }
		bst, nul := translate_xsd_body(p, &w)
		if bst != .Ok { return "", bst, false }
		any_nullable ||= nul
	}
	if anchored { rw_str(&w, ")$") }
	if w.oom { return "", .Oom, false }
	return strings.to_string(w.sb), .Ok, any_nullable
}
