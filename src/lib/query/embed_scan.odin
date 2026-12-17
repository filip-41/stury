package query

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
		// Raw `#`-delimited form: scan raw bytes until `}` followed immediately by `hashes` `#` bytes.
		i := body_lo
		for i < len(src) {
			if src[i] == '}' && i + hashes < len(src) {
				ok := true
				for k in 1 ..= hashes {
					if src[i + k] != '#' {
						ok = false
						break
					}
				}
				if ok {
					return {body_lo = body_lo, body_hi = i, end_pos = i + 1 + hashes, err = .None}, true
				}
			}
			i += 1
		}
		return {body_lo = body_lo, body_hi = len(src), end_pos = len(src), err = .Unterminated}, true
	}

	profile := scan_profile_of(tag, case_insensitive)
	switch profile {
	case .Sql:
		return scan_balanced_sql(src, body_lo, depth_rem), true
	case .Jq:
		return scan_balanced_jq(src, body_lo, depth_rem), true
	case .Css:
		return scan_balanced_css(src, body_lo), true
	case .Xpath:
		return scan_balanced_xpath(src, body_lo), true
	case .Jsonpath:
		r := scan_balanced_escaped(src, body_lo)
		if r.err == .None {
			r.body_lo, r.body_hi = trim_ascii_ws(src, r.body_lo, r.body_hi)
		}
		return r, true
	case .Generic:
		return scan_balanced_escaped(src, body_lo), true
	}
	return scan_balanced_escaped(src, body_lo), true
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
		case '"':
			next_i, serr := scan_jq_string(src, i, depth_rem, interp_rem = 64)
			if serr != .None {
				return {body_lo = body_lo, body_hi = next_i, end_pos = next_i, err = serr}
			}
			i = next_i
		case '#':
			i = skip_jq_comment(src, i)
		case '~':
			if next_i, serr, matched := try_scan_nested_embed(src, i, case_insensitive = false, depth_rem = depth_rem); matched {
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
				next_i, serr := scan_jq_interp(src, i + 2, depth_rem, interp_rem - 1)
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

@(private = "file")
scan_jq_interp :: proc "contextless" (src: []u8, start_pos: int, depth_rem: int, interp_rem: int) -> (int, Embed_Scan_Error) {
	i := start_pos
	paren_depth := 1
	for i < len(src) {
		c := src[i]
		switch c {
		case '(':
			paren_depth += 1
			i += 1
		case ')':
			paren_depth -= 1
			if paren_depth == 0 {
				return i + 1, .None
			}
			i += 1
		case '"':
			next_i, serr := scan_jq_string(src, i, depth_rem, interp_rem)
			if serr != .None {
				return next_i, serr
			}
			i = next_i
		case '#':
			i = skip_jq_comment(src, i)
		case '~':
			if next_i, serr, matched := try_scan_nested_embed(src, i, case_insensitive = false, depth_rem = depth_rem); matched {
				if serr != .None {
					return next_i, serr
				}
				i = next_i
			} else {
				i += 1
			}
		case:
			i += 1
		}
	}
	return len(src), .Unterminated
}

// CSS profile: `"..."` / `'...'` with `\` escapes, `/*...*/` comments, and `\`-pair escapes (`\\`, `\}`).
@(private = "file")
scan_balanced_css :: proc "contextless" (src: []u8, body_lo: int) -> Embed_Scan_Result {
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
			i += 2 if i + 1 < len(src) else 1
		case '"', '\'':
			i += 1
			closed := false
			for i < len(src) {
				if src[i] == '\\' {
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
			if i + 1 < len(src) && src[i + 1] == '*' {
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

// XPath 1.0 profile: `"..."` and `'...'` raw strings (no backslash escapes).
@(private = "file")
scan_balanced_xpath :: proc "contextless" (src: []u8, body_lo: int) -> Embed_Scan_Result {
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
		case '"', '\'':
			i += 1
			closed := false
			for i < len(src) {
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
		case:
			i += 1
		}
	}
	return {body_lo = body_lo, body_hi = len(src), end_pos = len(src), err = .Unterminated}
}

// JSONPath & fallback profile: `"..."` and `'...'` with backslash escapes.
@(private = "file")
scan_balanced_escaped :: proc "contextless" (src: []u8, body_lo: int) -> Embed_Scan_Result {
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
		case '"', '\'':
			i += 1
			closed := false
			for i < len(src) {
				if src[i] == '\\' {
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
		case:
			i += 1
		}
	}
	return {body_lo = body_lo, body_hi = len(src), end_pos = len(src), err = .Unterminated}
}
