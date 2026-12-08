#+private
package regex

// Strict RFC 9485 I-Regexp validator and translator to Oniguruma syntax.
// I-Regexp is a portable subset of regular expressions (used by RFC 9535 JSONPath `search` and `match`):
// `.` excludes both `\n` and `\r`, `^`/`$` are literal characters, groups are non-capturing, and only
// single-character escapes and Unicode general-category escapes (`\p{...}` / `\P{...}`) are permitted.

import "core:strings"
import "core:unicode/utf8"

// Cap group nesting so the translated pattern stays under `MAX_PARSE_DEPTH` (Parser.depth adds 2 per
// `(?:...)` group, plus 2 for the root, 2 for `\A(?:...)\z`, and 1 per quantifier).
@(private = "file")
MAX_IREGEXP_DEPTH :: MAX_PARSE_DEPTH / 2 - 12

// Validates `pat` against RFC 9485 and writes the equivalent Oniguruma pattern into `out`.
// With `anchored`, wraps the output in `\A(?:...)\z` for whole-string matching (RFC 9535 `match`).
// `out` must be backed by a `gate_allocator`: write failures are detected via `gate_failed(out.buf.allocator)`.
@(require_results)
translate_iregexp :: proc(pat: string, anchored: bool, out: ^strings.Builder) -> bool {
	if anchored {
		strings.write_string(out, `\A(?:`)
	}
	i, n, paren_depth := 0, len(pat), 0
	can_quantify := false
	for i < n {
		if gate_failed(out.buf.allocator) {
			return false
		}
		c := pat[i]
		switch c {
		case '|':
			strings.write_byte(out, '|')
			i += 1
			can_quantify = false
		case '(':
			paren_depth += 1
			if paren_depth > MAX_IREGEXP_DEPTH {
				return false
			}
			strings.write_string(out, "(?:")
			i += 1
			can_quantify = false
		case ')':
			if paren_depth == 0 {
				return false
			}
			paren_depth -= 1
			strings.write_byte(out, ')')
			i += 1
			can_quantify = true
		case '*', '+', '?':
			if !can_quantify {
				return false
			}
			strings.write_byte(out, c)
			i += 1
			can_quantify = false
		case '{':
			if !can_quantify || !parse_iregexp_quantifier(pat, &i, out) {
				return false
			}
			can_quantify = false
		case '}', ']':
			return false
		case '.':
			strings.write_string(out, `[^\r\n]`)
			i += 1
			can_quantify = true
		case '[':
			if !parse_iregexp_class(pat, &i, out) {
				return false
			}
			can_quantify = true
		case '\\':
			if !parse_iregexp_escape(pat, &i, out) {
				return false
			}
			can_quantify = true
		case '^', '$':
			strings.write_byte(out, '\\')
			strings.write_byte(out, c)
			i += 1
			can_quantify = true
		case:
			if _, ok := copy_iregexp_rune(pat, &i, out); !ok {
				return false
			}
			can_quantify = true
		}
	}
	if paren_depth != 0 {
		return false
	}
	if anchored {
		strings.write_string(out, `)\z`)
	}
	return !gate_failed(out.buf.allocator)
}

// Parses `{n}`, `{n,}`, or `{n,m}` where `n <= m <= MAX_REPEAT`.
@(private = "file", require_results)
parse_iregexp_quantifier :: proc(pat: string, idx: ^int, out: ^strings.Builder) -> bool {
	i, n := idx^ + 1, len(pat)
	min_val, min_digits := number(pat, &i, MAX_REPEAT + 1)
	if min_digits == 0 || min_val > MAX_REPEAT || i >= n {
		return false
	}
	if pat[i] == ',' {
		i += 1
		if i < n && pat[i] != '}' {
			max_val, max_digits := number(pat, &i, MAX_REPEAT + 1)
			if max_digits == 0 || max_val > MAX_REPEAT || max_val < min_val {
				return false
			}
		}
	}
	if i >= n || pat[i] != '}' {
		return false
	}
	strings.write_string(out, pat[idx^:i + 1])
	idx^ = i + 1
	return true
}

// Parses RFC 9485 `charClassExpr = "[" [ "^" ] ( "-" / CCE1 ) *CCE1 [ "-" ] "]"`.
@(private = "file", require_results)
parse_iregexp_class :: proc(pat: string, idx: ^int, out: ^strings.Builder) -> bool {
	i, n := idx^ + 1, len(pat)
	strings.write_byte(out, '[')
	if i < n && pat[i] == '^' {
		strings.write_byte(out, '^')
		i += 1
	}
	if i >= n || pat[i] == ']' {
		return false
	}
	if pat[i] == '-' {
		strings.write_string(out, `\-`)
		i += 1
	}
	for i < n && pat[i] != ']' {
		if gate_failed(out.buf.allocator) {
			return false
		}
		if pat[i] == '-' {
			if i + 1 < n && pat[i + 1] == ']' {
				strings.write_string(out, `\-`)
				i += 1
				break
			}
			return false
		}
		if pat[i] == '\\' && i + 1 < n && (pat[i + 1] == 'p' || pat[i + 1] == 'P') {
			if !parse_iregexp_prop(pat, &i, out) {
				return false
			}
			continue
		}
		r1, ok1 := parse_iregexp_ccchar(pat, &i, out)
		if !ok1 {
			return false
		}
		if i + 1 < n && pat[i] == '-' && pat[i + 1] != ']' {
			i += 1
			strings.write_byte(out, '-')
			r2, ok2 := parse_iregexp_ccchar(pat, &i, out)
			if !ok2 || r1 > r2 {
				return false
			}
		}
	}
	if i >= n || pat[i] != ']' {
		return false
	}
	strings.write_byte(out, ']')
	idx^ = i + 1
	return true
}

@(private = "file", require_results)
parse_iregexp_ccchar :: proc(pat: string, idx: ^int, out: ^strings.Builder) -> (rune, bool) {
	i := idx^
	if i >= len(pat) {
		return 0, false
	}
	c := pat[i]
	if c == '[' || c == ']' || c == '-' {
		return 0, false
	}
	if c == '\\' {
		return parse_iregexp_single_char_esc(pat, idx, out)
	}
	return copy_iregexp_rune(pat, idx, out)
}

@(private = "file", require_results)
copy_iregexp_rune :: proc(pat: string, idx: ^int, out: ^strings.Builder) -> (rune, bool) {
	i := idx^
	if c := pat[i]; c < 0x80 {
		strings.write_byte(out, c)
		idx^ = i + 1
		return rune(c), true
	}
	r, w := utf8.decode_rune_in_string(pat[i:])
	if r == utf8.RUNE_ERROR && w == 1 {
		return 0, false
	}
	strings.write_string(out, pat[i:i + w])
	idx^ = i + w
	return r, true
}

@(private = "file", require_results)
parse_iregexp_escape :: proc(pat: string, idx: ^int, out: ^strings.Builder) -> bool {
	if idx^ + 1 >= len(pat) {
		return false
	}
	if next := pat[idx^ + 1]; next == 'p' || next == 'P' {
		return parse_iregexp_prop(pat, idx, out)
	}
	_, ok := parse_iregexp_single_char_esc(pat, idx, out)
	return ok
}

@(private = "file", require_results)
parse_iregexp_single_char_esc :: proc(pat: string, idx: ^int, out: ^strings.Builder) -> (r: rune, ok: bool) {
	i := idx^
	if i + 1 >= len(pat) {
		return 0, false
	}
	c := pat[i + 1]
	switch c {
	case '(', ')', '*', '+', '-', '.', '?', '[', '\\', ']', '^', '{', '|', '}':
		r = rune(c)
	case 'n':
		r = '\n'
	case 'r':
		r = '\r'
	case 't':
		r = '\t'
	case:
		return 0, false
	}
	strings.write_byte(out, '\\')
	strings.write_byte(out, c)
	idx^ = i + 2
	return r, true
}

@(private = "file", require_results)
parse_iregexp_prop :: proc(pat: string, idx: ^int, out: ^strings.Builder) -> bool {
	i := idx^
	if i + 3 >= len(pat) || pat[i + 2] != '{' {
		return false
	}
	close_idx := strings.index_byte(pat[i + 3:min(len(pat), i + 6)], '}')
	if close_idx <= 0 || !is_iregexp_category(pat[i + 3:i + 3 + close_idx]) {
		return false
	}
	end := i + 3 + close_idx + 1
	strings.write_string(out, pat[i:end])
	idx^ = end
	return true
}

@(private = "file", require_results)
is_iregexp_category :: proc "contextless" (name: string) -> bool {
	switch name {
	case "L", "Lu", "Ll", "Lt", "Lm", "Lo",
		"M", "Mn", "Mc", "Me",
		"N", "Nd", "Nl", "No",
		"P", "Pc", "Pd", "Ps", "Pe", "Pi", "Pf", "Po",
		"S", "Sm", "Sc", "Sk", "So",
		"Z", "Zs", "Zl", "Zp",
		"C", "Cc", "Cf", "Co", "Cn":
		return true
	}
	return false
}
