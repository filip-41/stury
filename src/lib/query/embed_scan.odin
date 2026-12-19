package query

import "stury:lib/base/peg"

// Zero-allocation, language-aware scanner for unquoted balanced embeds:
//   `~<lang>{ ... }`   (balanced braces, skipping strings/comments & nested `~<inner>{...}`)
//   `~<lang>#{ ... }#` (Rust-style raw delimiter with `k >= 1` hashes, zero inner interpretation)

Embed_Scan_Error :: enum u8 {
	None,
	Unterminated,
	Depth_Exceeded,
}

@(private)
Embed_Scan_Result :: struct {
	body_lo: int, // first byte inside `{ ... }`
	body_hi: int, // byte offset of closing `}`
	end_pos: int, // byte offset immediately after closing `}` (or `}###`)
	err:     Embed_Scan_Error,
}

is_embed_tag_start :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}

is_embed_tag_byte :: #force_inline proc "contextless" (c: u8) -> bool {
	return is_embed_tag_start(c) || (c >= '0' && c <= '9')
}

@(private = "file")
Scan_Profile :: enum u8 {
	Generic,
	Sql,
	Jq,
	Css,
	Jsonpath,
	Xpath,
	Sq,
	Peg,
}

@(private = "file")
scan_profile_of :: proc "contextless" (tag: string, case_insensitive: bool) -> Scan_Profile {
	lang, _, ok := embed_lang_from_tag(tag, case_insensitive)
	if !ok {
		return .Generic
	}
	switch lang {
	case .Sql:      return .Sql
	case .Jq:       return .Jq
	case .Css:      return .Css
	case .Jsonpath: return .Jsonpath
	case .Xpath:    return .Xpath
	case .Sq:       return .Sq
	case .Peg:      return .Peg
	}
	return .Generic
}

// Checks whether `src[open_pos:]` begins an immediately-adjacent `{` or `#+{` raw embed block
// for `tag`, and if so scans to its closing delimiter.
scan_embed_raw :: proc "contextless" (
	src: []u8,
	tag: string,
	open_pos: int,
	case_insensitive := false,
	max_depth: u8 = 0,
) -> (res: Embed_Scan_Result, matched: bool) {
	return scan_embed_raw_inner(src, tag, open_pos, case_insensitive, int(effective_embed_depth(max_depth)))
}

@(private = "file")
scan_embed_raw_inner :: proc "contextless" (
	src: []u8,
	tag: string,
	open_pos: int,
	case_insensitive: bool,
	depth_rem: int,
) -> (res: Embed_Scan_Result, matched: bool) {
	hashes := 0
	for open_pos + hashes < len(src) && src[open_pos + hashes] == '#' {
		hashes += 1
	}
	brace_pos := open_pos + hashes
	if brace_pos >= len(src) || src[brace_pos] != '{' {
		return {}, false
	}
	body_lo := brace_pos + 1
	if hashes > 0 {
		if body_hi, end_pos, ok := scan_raw_hash_close(src, body_lo, hashes); ok {
			return {body_lo = body_lo, body_hi = body_hi, end_pos = end_pos, err = .None}, true
		}
		return {body_lo = body_lo, body_hi = len(src), end_pos = len(src), err = .Unterminated}, true
	}

	profile := scan_profile_of(tag, case_insensitive)
	switch profile {
	case .Sql:
		return scan_balanced_sql(src, body_lo, depth_rem), true
	case .Jq:
		return scan_balanced_jq(src, body_lo, depth_rem), true
	case .Sq:
		return scan_balanced_sq(src, body_lo, depth_rem), true
	case .Peg:
		bhi, end, _, _, ok := scan_peg_balanced_body(string(src), body_lo)
		if ok {
			return {body_lo = body_lo, body_hi = bhi, end_pos = end, err = .None}, true
		}
		return {body_lo = body_lo, body_hi = len(src), end_pos = len(src), err = .Unterminated}, true
	case .Css:
		return scan_balanced_simple(src, body_lo, {.Quote_Escapes, .Outer_Escapes, .Block_Comments}), true
	case .Xpath:
		return scan_balanced_simple(src, body_lo, {}), true
	case .Jsonpath:
		r := scan_balanced_simple(src, body_lo, {.Quote_Escapes})
		if r.err == .None {
			r.body_lo, r.body_hi = trim_ascii_ws(src, r.body_lo, r.body_hi)
		}
		return r, true
	case .Generic:
		return scan_balanced_simple(src, body_lo, {.Quote_Escapes}), true
	}
	return scan_balanced_simple(src, body_lo, {.Quote_Escapes}), true
}

// Extracts `(tag_lo, tag_hi, body_lo, body_hi)` from a validated `~<lang>{...}` or `~<lang>#{...}#` span `src[lo:hi]`.
embed_raw_parts :: proc "contextless" (
	src: []u8,
	lo, hi: int,
	case_insensitive := false,
) -> (tag_lo, tag_hi, body_lo, body_hi: int) {
	tag_lo = lo + 1
	tag_hi = tag_lo
	for tag_hi < hi && is_embed_tag_byte(src[tag_hi]) {
		tag_hi += 1
	}
	hashes := 0
	for tag_hi + hashes < hi && src[tag_hi + hashes] == '#' {
		hashes += 1
	}
	body_lo = tag_hi + hashes + 1
	body_hi = hi - 1 - hashes
	if hashes == 0 && scan_profile_of(string(src[tag_lo:tag_hi]), case_insensitive) == .Jsonpath {
		body_lo, body_hi = trim_ascii_ws(src, body_lo, body_hi)
	}
	return
}

// RFC 9535 forbids leading/trailing whitespace on JSONPath queries; trim padding inside balanced `~jsonpath{ ... }`
// while keeping `body_lo` exact for error-offset remapping.
@(private = "file")
trim_ascii_ws :: proc "contextless" (src: []u8, lo, hi: int) -> (int, int) {
	a, b := lo, hi
	for a < b && (src[a] == ' ' || src[a] == '\t' || src[a] == '\r' || src[a] == '\n') {
		a += 1
	}
	for b > a && (src[b - 1] == ' ' || src[b - 1] == '\t' || src[b - 1] == '\r' || src[b - 1] == '\n') {
		b -= 1
	}
	return a, b
}

// Attempts to scan a nested `~<inner>{...}` or `~<inner>#{...}#` starting at `src[tilde_pos] == '~'`.
@(private = "file")
try_scan_nested_embed :: proc "contextless" (
	src: []u8,
	tilde_pos: int,
	case_insensitive: bool,
	depth_rem: int,
) -> (end_pos: int, err: Embed_Scan_Error, matched: bool) {
	tag_lo := tilde_pos + 1
	if tag_lo >= len(src) || !is_embed_tag_start(src[tag_lo]) {
		return 0, .None, false
	}
	tag_hi := tag_lo + 1
	for tag_hi < len(src) && is_embed_tag_byte(src[tag_hi]) {
		tag_hi += 1
	}
	// Quick check for adjacent `{` or `#+{` before consuming depth budget.
	h := 0
	for tag_hi + h < len(src) && src[tag_hi + h] == '#' {
		h += 1
	}
	if tag_hi + h >= len(src) || src[tag_hi + h] != '{' {
		return 0, .None, false
	}
	if depth_rem <= 0 {
		return tag_hi + h + 1, .Depth_Exceeded, true
	}
	sub, _ := scan_embed_raw_inner(src, string(src[tag_lo:tag_hi]), tag_hi, case_insensitive, depth_rem - 1)
	return sub.end_pos, sub.err, true
}

// SQL profile: `'...'`, `"..."`, `` `...` `` with doubled-quote escaping (no `\`), `--` line comments,
// nested `/* ... */` block comments, and recursive nested embeds.
@(private = "file")
scan_balanced_sql :: proc "contextless" (src: []u8, body_lo: int, depth_rem: int) -> Embed_Scan_Result {
	i := body_lo
	brace_depth := 1
	for i < len(src) {
		c := src[i]
		switch c {
		case '{':
			brace_depth += 1
			i += 1
		case '}':
			brace_depth -= 1
			if brace_depth == 0 {
				return {body_lo = body_lo, body_hi = i, end_pos = i + 1, err = .None}
			}
			i += 1
		case '\'', '"', '`':
			i += 1
			closed := false
			for i < len(src) {
				if src[i] == c {
					i += 1
					if i < len(src) && src[i] == c {
						i += 1
						continue
					}
					closed = true
					break
				}
				i += 1
			}
			if !closed {
				return {body_lo = body_lo, body_hi = len(src), end_pos = len(src), err = .Unterminated}
			}
		case '-':
			if i + 1 < len(src) && src[i + 1] == '-' {
				i += 2
				for i < len(src) && src[i] != '\n' {
					i += 1
				}
			} else {
				i += 1
			}
		case '/':
			if i + 1 < len(src) && src[i + 1] == '*' {
				i += 2
				cdepth := 1
				for i < len(src) && cdepth > 0 {
					if i + 1 < len(src) && src[i] == '/' && src[i + 1] == '*' {
						cdepth += 1
						i += 2
					} else if i + 1 < len(src) && src[i] == '*' && src[i + 1] == '/' {
						cdepth -= 1
						i += 2
					} else {
						i += 1
					}
				}
				if cdepth > 0 {
					return {body_lo = body_lo, body_hi = len(src), end_pos = len(src), err = .Unterminated}
				}
			} else {
				i += 1
			}
		case '~':
			if next_i, serr, matched := try_scan_nested_embed(src, i, case_insensitive = true, depth_rem = depth_rem); matched {
				if serr != .None {
					return {body_lo = body_lo, body_hi = next_i, end_pos = next_i, err = serr}
				}
				i = next_i
			} else {
				i += 1
			}
		case:
			i += 1
		}
	}
	return {body_lo = body_lo, body_hi = len(src), end_pos = len(src), err = .Unterminated}
}

// jq profile: `"..."` strings with `\"`/`\\` and recursive `\(` ... `)` interpolation,
// `#...\n` comments respecting `\` line continuations, and recursive nested embeds.
@(private = "file")
scan_balanced_jq :: proc "contextless" (src: []u8, body_lo: int, depth_rem: int) -> Embed_Scan_Result {
	close_pos, end_pos, err := scan_jq_delim(src, body_lo, '{', '}', depth_rem, interp_rem = 64)
	return {body_lo = body_lo, body_hi = close_pos, end_pos = end_pos, err = err}
}

@(private = "file")
scan_jq_delim :: proc "contextless" (src: []u8, start_pos: int, open_ch, close_ch: u8, depth_rem, interp_rem: int) -> (close_pos, end_pos: int, err: Embed_Scan_Error) {
	i := start_pos
	depth := 1
	for i < len(src) {
		c := src[i]
		if c == open_ch {
			depth += 1
			i += 1
		} else if c == close_ch {
			depth -= 1
			if depth == 0 {
				return i, i + 1, .None
			}
			i += 1
		} else {
			switch c {
			case '"':
				next_i, serr := scan_jq_string(src, i, depth_rem, interp_rem)
				if serr != .None {
					return next_i, next_i, serr
				}
				i = next_i
			case '#':
				i = skip_jq_comment(src, i)
			case '~':
				if next_i, serr, matched := try_scan_nested_embed(src, i, case_insensitive = false, depth_rem = depth_rem); matched {
					if serr != .None {
						return next_i, next_i, serr
					}
					i = next_i
				} else {
					i += 1
				}
			case:
				i += 1
			}
		}
	}
	return len(src), len(src), .Unterminated
}

@(private = "file")
skip_jq_comment :: proc "contextless" (src: []u8, pos: int) -> int {
	i := pos + 1
	for i < len(src) {
		if src[i] == '\n' {
			return i + 1
		}
		if src[i] == '\r' && i + 1 < len(src) && src[i + 1] == '\n' {
			return i + 2
		}
		if src[i] == '\\' && i + 1 < len(src) {
			if src[i + 1] == '\\' || src[i + 1] == '\n' {
				i += 2
				continue
			}
			if src[i + 1] == '\r' && i + 2 < len(src) && src[i + 2] == '\n' {
				i += 3
				continue
			}
		}
		i += 1
	}
	return i
}

@(private = "file")
scan_jq_string :: proc "contextless" (src: []u8, quote_pos: int, depth_rem: int, interp_rem: int) -> (int, Embed_Scan_Error) {
	i := quote_pos + 1
	for i < len(src) {
		c := src[i]
		if c == '"' {
			return i + 1, .None
		}
		if c == '\\' {
			if i + 1 >= len(src) {
				return len(src), .Unterminated
			}
			if src[i + 1] == '(' {
				if interp_rem <= 0 {
					return i + 2, .Depth_Exceeded
				}
				_, next_i, serr := scan_jq_delim(src, i + 2, '(', ')', depth_rem, interp_rem - 1)
				if serr != .None {
					return next_i, serr
				}
				i = next_i
				continue
			}
			i += 2
			continue
		}
		i += 1
	}
	return len(src), .Unterminated
}

// Sq profile: `#` line comments, `"..."` (`\"`/`\\` escapes), `'...'` raw strings (`''` escape),
// `f"..."` / `f'...'` interpolated strings with recursive `{...}` interpolation, `~r/.../flags` and `~g/.../`
// pattern literals, and recursive nested embeds.
@(private = "file")
scan_balanced_sq :: proc "contextless" (src: []u8, body_lo: int, depth_rem: int) -> Embed_Scan_Result {
	close_pos, end_pos, err := scan_sq_braced(src, body_lo, depth_rem, interp_rem = 65)
	return {body_lo = body_lo, body_hi = close_pos, end_pos = end_pos, err = err}
}

@(private = "file")
scan_sq_braced :: proc "contextless" (src: []u8, start_pos: int, depth_rem: int, interp_rem: int) -> (close_pos: int, end_pos: int, err: Embed_Scan_Error) {
	i := start_pos
	brace_depth := 1
	for i < len(src) {
		c := src[i]
		switch c {
		case '{':
			brace_depth += 1
			i += 1
		case '}':
			brace_depth -= 1
			if brace_depth == 0 {
				return i, i + 1, .None
			}
			i += 1
		case '#':
			i = skip_sq_comment(src, i)
		case '"':
			next_i, serr := scan_sq_double_string(src, i)
			if serr != .None {
				return next_i, next_i, serr
			}
			i = next_i
		case '\'':
			next_i, serr := scan_sq_raw_string(src, i)
			if serr != .None {
				return next_i, next_i, serr
			}
			i = next_i
		case 'f':
			if i + 1 < len(src) && (src[i + 1] == '"' || src[i + 1] == '\'') &&
			   (i == start_pos || !is_embed_tag_byte(src[i - 1])) {
				if interp_rem <= 0 {
					return i + 2, i + 2, .Depth_Exceeded
				}
				next_i, serr := scan_sq_fstring(src, i + 1, depth_rem, interp_rem - 1)
				if serr != .None {
					return next_i, next_i, serr
				}
				i = next_i
			} else {
				i += 1
			}
		case '~':
			if p_next, p_err, p_ok := try_scan_sq_pattern(src, i, depth_rem, interp_rem); p_ok {
				if p_err != .None {
					return p_next, p_next, p_err
				}
				i = p_next
			} else if e_next, e_err, e_ok := try_scan_nested_embed(src, i, case_insensitive = false, depth_rem = depth_rem); e_ok {
				if e_err != .None {
					return e_next, e_next, e_err
				}
				i = e_next
			} else {
				i += 1
			}
		case:
			i += 1
		}
	}
	return len(src), len(src), .Unterminated
}

@(private = "file")
skip_sq_comment :: proc "contextless" (src: []u8, pos: int) -> int {
	i := pos + 1
	for i < len(src) {
		if src[i] == '\n' {
			return i + 1
		}
		if src[i] == '\r' && i + 1 < len(src) && src[i + 1] == '\n' {
			return i + 2
		}
		i += 1
	}
	return i
}

@(private = "file")
scan_sq_double_string :: proc "contextless" (src: []u8, quote_pos: int) -> (int, Embed_Scan_Error) {
	i := quote_pos + 1
	for i < len(src) {
		c := src[i]
		if c == '"' {
			return i + 1, .None
		}
		if c == '\\' {
			if i + 1 >= len(src) {
				return len(src), .Unterminated
			}
			i += 2
			continue
		}
		i += 1
	}
	return len(src), .Unterminated
}

@(private = "file")
scan_sq_raw_string :: proc "contextless" (src: []u8, quote_pos: int) -> (int, Embed_Scan_Error) {
	i := quote_pos + 1
	for i < len(src) {
		if src[i] == '\'' {
			if i + 1 < len(src) && src[i + 1] == '\'' {
				i += 2
				continue
			}
			return i + 1, .None
		}
		i += 1
	}
	return len(src), .Unterminated
}

@(private = "file")
scan_sq_fstring :: proc "contextless" (src: []u8, quote_pos: int, depth_rem: int, interp_rem: int) -> (int, Embed_Scan_Error) {
	quote := src[quote_pos]
	i := quote_pos + 1
	for i < len(src) {
		c := src[i]
		if quote == '"' && c == '\\' {
			if i + 1 >= len(src) {
				return len(src), .Unterminated
			}
			i += 2
			continue
		}
		if c == quote {
			if quote == '\'' && i + 1 < len(src) && src[i + 1] == '\'' {
				i += 2
				continue
			}
			return i + 1, .None
		}
		if c == '{' {
			if i + 1 < len(src) && src[i + 1] == '{' {
				i += 2
				continue
			}
			if interp_rem <= 0 {
				return i + 1, .Depth_Exceeded
			}
			_, next_i, serr := scan_sq_braced(src, i + 1, depth_rem, interp_rem - 1)
			if serr != .None {
				return next_i, serr
			}
			i = next_i
			continue
		}
		if c == '}' && i + 1 < len(src) && src[i + 1] == '}' {
			i += 2
			continue
		}
		i += 1
	}
	return len(src), .Unterminated
}

// `~r/.../flags` regex, `~g/.../` glob, `~p{...}` structural pattern, and `~peg{...}` / `~peg#+{...}#` grammar literals.
@(private = "file")
try_scan_sq_pattern :: proc "contextless" (src: []u8, tilde_pos, depth_rem, interp_rem: int) -> (end_pos: int, err: Embed_Scan_Error, matched: bool) {
	if tilde_pos + 2 >= len(src) {
		return 0, .None, false
	}
	kind := src[tilde_pos + 1]
	if kind == 'p' {
		if src[tilde_pos + 2] == '{' {
			if interp_rem <= 0 {
				return tilde_pos + 3, .Depth_Exceeded, true
			}
			_, end, serr := scan_sq_braced(src, tilde_pos + 3, depth_rem, interp_rem - 1)
			return end, serr, true
		}
		if tilde_pos + 4 < len(src) && src[tilde_pos + 2] == 'e' && src[tilde_pos + 3] == 'g' {
			_, _, end, _, err_msg, ok := scan_peg_literal(string(src), tilde_pos)
			if !ok {
				return 0, .None, false
			}
			return end, .Unterminated if len(err_msg) > 0 else .None, true
		}
		return 0, .None, false
	}
	if (kind != 'r' && kind != 'g') || src[tilde_pos + 2] != '/' {
		return 0, .None, false
	}
	if kind == 'r' {
		_, _, _, _, rx_end, ok := peg.scan_regex_literal(string(src), tilde_pos)
		return rx_end, .None if ok else .Unterminated, true
	}
	i := tilde_pos + 3
	for i < len(src) {
		c := src[i]
		if c == '\\' {
			if i + 1 >= len(src) {
				return len(src), .Unterminated, true
			}
			i += 2
			continue
		}
		if c == '/' {
			return i + 1, .None, true
		}
		i += 1
	}
	return len(src), .Unterminated, true
}

@(private = "file")
scan_raw_hash_close :: proc "contextless" (src: []u8, body_lo, hashes: int) -> (body_hi, end_pos: int, ok: bool) {
	for i := body_lo; i + hashes < len(src); i += 1 {
		if src[i] != '}' { continue }
		matched := true
		for k in 1 ..= hashes {
			if src[i + k] != '#' { matched = false; break }
		}
		if matched { return i, i + 1 + hashes, true }
	}
	return len(src), len(src), false
}

@(private = "file")
scan_peg_balanced_body :: proc "contextless" (src: string, body_lo: int) -> (body_hi, end_pos, err_pos: int, err: string, ok: bool) {
	n := len(src)
	i, depth := body_lo, 1
	for i < n {
		switch c := src[i]; c {
		case '{':
			depth += 1; i += 1
		case '}':
			depth -= 1
			if depth == 0 { return i, i + 1, 0, "", true }
			i += 1
		case '#':
			i += 1
			for i < n && src[i] != '\n' { i += 1 }
		case '\'', '"':
			str_start := i
			i += 1
			closed := false
			for i < n {
				ch := src[i]
				if ch == '\\' {
					if i + 1 >= n { break }
					i += 2; continue
				}
				if ch == c {
					if c == '\'' && i + 1 < n && src[i + 1] == '\'' { i += 2; continue }
					i += 1; closed = true; break
				}
				i += 1
			}
			if !closed { return n, n, str_start, "unterminated string literal in ~peg", false }
		case '@':
			i += 2 if (i + 1 < n && src[i + 1] == '[') else 1
		case '[':
			cls_start := i
			i += 1
			if i < n && src[i] == '^' { i += 1 }
			closed := false
			for i < n {
				ch := src[i]
				if ch == '\\' {
					if i + 1 >= n { break }
					i += 2; continue
				}
				if ch == ']' { i += 1; closed = true; break }
				i += 1
			}
			if !closed { return n, n, cls_start, "unterminated character class in ~peg", false }
		case '~':
			if i + 2 >= n || src[i + 1] != 'r' || src[i + 2] != '/' { i += 1; continue }
			_, _, _, _, rx_end, rx_ok := peg.scan_regex_literal(src, i)
			if !rx_ok { return n, n, i, "unterminated regex literal in ~peg", false }
			i = rx_end
		case:
			i += 1
		}
	}
	return n, n, -1, "unterminated ~peg literal (expected '}' to close grammar; use ~peg#{ ... }# for grammars containing literal braces)", false
}

// Scans a `~peg{...}` (balanced braces matching `lib/base/peg/parse.odin` lexical rules) or
// `~peg#+{...}#` (raw `#`-delimited) grammar literal starting at `src[tilde_pos] == '~'`.
scan_peg_literal :: proc "contextless" (src: string, tilde_pos: int) -> (body_lo, body_hi, end_pos, err_pos: int, err: string, matched: bool) {
	n := len(src)
	if tilde_pos < 0 || tilde_pos + 4 >= n || src[tilde_pos:tilde_pos + 4] != "~peg" {
		return 0, 0, 0, 0, "", false
	}
	hashes := 0
	for tilde_pos + 4 + hashes < n && src[tilde_pos + 4 + hashes] == '#' { hashes += 1 }
	brace_pos := tilde_pos + 4 + hashes
	if brace_pos >= n || src[brace_pos] != '{' { return 0, 0, 0, 0, "", false }
	body_lo = brace_pos + 1
	if hashes > 0 {
		if bhi, end, ok := scan_raw_hash_close(transmute([]u8)src, body_lo, hashes); ok {
			return body_lo, bhi, end, 0, "", true
		}
		return body_lo, n, n, tilde_pos, "unterminated ~peg literal (expected closing '}#' delimiter)", true
	}

	bhi, end, epos, emsg, ok := scan_peg_balanced_body(src, body_lo)
	if ok {
		return body_lo, bhi, end, 0, "", true
	}
	return body_lo, bhi, end, tilde_pos if epos < 0 else epos, emsg, true
}

@(private = "file")
Simple_Scan_Flag :: enum u8 {
	Quote_Escapes,  // `\` escapes next byte inside `"..."` / `'...'`
	Outer_Escapes,  // `\` escapes next byte outside quotes (CSS `\}`, `\\`)
	Block_Comments, // non-nested `/* ... */` block comments (CSS)
}

@(private = "file")
Simple_Scan_Flags :: bit_set[Simple_Scan_Flag; u8]

// Shared balanced-brace scanner for CSS, XPath, JSONPath, and generic fallback embeds.
@(private = "file")
scan_balanced_simple :: proc "contextless" (src: []u8, body_lo: int, flags: Simple_Scan_Flags) -> Embed_Scan_Result {
	i := body_lo
	brace_depth := 1
	for i < len(src) {
		c := src[i]
		switch c {
		case '{':
			brace_depth += 1
			i += 1
		case '}':
			brace_depth -= 1
			if brace_depth == 0 {
				return {body_lo = body_lo, body_hi = i, end_pos = i + 1, err = .None}
			}
			i += 1
		case '\\':
			i += 2 if (.Outer_Escapes in flags && i + 1 < len(src)) else 1
		case '"', '\'':
			i += 1
			closed := false
			for i < len(src) {
				if .Quote_Escapes in flags && src[i] == '\\' {
					i += 2 if i + 1 < len(src) else 1
					continue
				}
				if src[i] == c {
					i += 1
					closed = true
					break
				}
				i += 1
			}
			if !closed {
				return {body_lo = body_lo, body_hi = len(src), end_pos = len(src), err = .Unterminated}
			}
		case '/':
			if .Block_Comments in flags && i + 1 < len(src) && src[i + 1] == '*' {
				i += 2
				closed := false
				for i + 1 < len(src) {
					if src[i] == '*' && src[i + 1] == '/' {
						i += 2
						closed = true
						break
					}
					i += 1
				}
				if !closed {
					return {body_lo = body_lo, body_hi = len(src), end_pos = len(src), err = .Unterminated}
				}
			} else {
				i += 1
			}
		case:
			i += 1
		}
	}
	return {body_lo = body_lo, body_hi = len(src), end_pos = len(src), err = .Unterminated}
}
