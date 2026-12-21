package hcl

import "base:intrinsics"
import "base:runtime"
import "core:unicode"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// HCL2 parser building the canonical HCL2 JSON-spec tree (`Hcl_Tree`).
// Handles BOM stripping, `#`/`//`/`/* */` comments as facts, attributes, 0..N-label blocks with sibling merging
// and repeated-block array promotion, double-quoted strings with escapes & balanced `${...}`/`%{...}` templates,
// `<<` / `<<-` heredocs (zero-copy raw spans decoded on demand), tuples, objects, and full HCL2 expressions.

@(private)
Parser :: struct {
	src:       []u8,
	pos:       int,
	tree:      Hcl_Tree,
	labels:    [dynamic]Key_Span,
	fail:      Verdict,
	done:      bool,
	templates: bool, // a quoted string or heredoc held a live `${...}` / `%{...}` template
}

@(private)
parser_init :: proc(p: ^Parser, src: []u8, max_depth, max_nodes: u64, allocator: runtime.Allocator, pre_size := true) -> bool {
	when size_of(int) > size_of(u32) {
		if u64(len(src)) > u64(max(u32)) {
			return false
		}
	}
	p^ = {
		src = src,
		pos = spell.bom_length(src),
	}
	p.labels.allocator = allocator
	return tree_init(&p.tree, src, max_depth, max_nodes, allocator, pre_size)
}

@(private)
parser_destroy :: proc(p: ^Parser) {
	delete(p.labels)
	tree_destroy(&p.tree)
	p^ = {}
}

@(private)
parse_all :: proc(p: ^Parser, $VALIDATE: bool) -> bool {
	ok := parse_body(p, 0, true, 0, VALIDATE)
	p.done = true
	return ok
}

// Translates a `Tree_Refusal` at byte offset `at` into `p.fail`.
@(private = "file")
fail_tree :: proc "contextless" (p: ^Parser, at: int, ref: Tree_Refusal) -> bool {
	switch ref {
	case .None:
		return true
	case .Duplicate:
		p.fail = bad(at, .Duplicate_Key, .Duplicate_Key)
	case .Label_Arity:
		p.fail = bad(at, .Bad_Char, .Label_Arity)
	case .Too_Deep:
		p.fail = hook.walk_result(u64(at), hook.WALK_TOO_DEEP)
	case .Too_Many_Nodes:
		p.fail = hook.walk_result(u64(at), hook.WALK_NODES)
	case .No_Memory:
		p.fail = hook.walk_result(u64(at), hook.WALK_NO_MEMORY)
	}
	return false
}

// Steps past `\n` or `\r\n` at `pos` (does NOT treat bare `\r` as a line break).
@(private = "file")
is_line_break :: #force_inline proc "contextless" (src: []u8, pos: int) -> bool #no_bounds_check {
	if pos >= len(src) {
		return false
	}
	if src[pos] == '\n' {
		return true
	}
	return src[pos] == '\r' && pos + 1 < len(src) && src[pos + 1] == '\n'
}

@(private = "file")
step_line_break :: #force_inline proc "contextless" (src: []u8, pos: int) -> int #no_bounds_check {
	if pos >= len(src) {
		return pos
	}
	if src[pos] == '\n' {
		return pos + 1
	}
	if src[pos] == '\r' && pos + 1 < len(src) && src[pos + 1] == '\n' {
		return pos + 2
	}
	return pos
}

// Scans a `#` or `//` single-line comment starting at `p.pos`, validating UTF-8 and stopping before `\n` or `\r\n` or EOF.
@(private = "file")
scan_line_comment :: proc "contextless" (p: ^Parser, lead: u8) -> (c: Comment, ok: bool) #no_bounds_check {
	start := p.pos
	cur := start + int(lead)
	for cur < len(p.src) {
		end, bad_at, trunc, _, cok := config.scan_comment_line(p.src, cur, false)
		if !cok {
			p.fail = bad(bad_at, .Truncated if trunc else .Bad_Char, .Cut_Utf8 if trunc else .Invalid_Utf8)
			return {}, false
		}
		cur = end
		// Bare `\r` not followed by `\n` stays inside the comment line rather than splitting it.
		if cur < len(p.src) && p.src[cur] == '\r' && !(cur + 1 < len(p.src) && p.src[cur + 1] == '\n') {
			cur += 1
			continue
		}
		break
	}
	p.pos = cur
	return {lo = u64(start), n = u32(cur - start), spelling = tape.fact_spelling(lead, 0)}, true
}

// Scans a `/* ... */` block comment starting at `p.pos`, validating UTF-8 and rejecting unterminated comments.
@(private = "file")
scan_block_comment :: proc "contextless" (p: ^Parser) -> (c: Comment, ok: bool) #no_bounds_check {
	start := p.pos
	cur := start + 2
	n := len(p.src)
	for cur < n {
		rel := kernel.index_byte(p.src[cur:], '*')
		if rel < 0 {
			p.fail = bad(start, .Truncated, .Unterminated_Comment)
			return {}, false
		}
		cur += rel
		if cur + 1 < n && p.src[cur + 1] == '/' {
			if bad_at, trunc, uok := config.validate_utf8_range(p.src, start + 2, cur); !uok {
				p.fail = bad(bad_at, .Truncated if trunc else .Bad_Char, .Cut_Utf8 if trunc else .Invalid_Utf8)
				return {}, false
			}
			end := cur + 2
			p.pos = end
			return {lo = u64(start), n = u32(end - start), spelling = tape.fact_spelling(2, 2)}, true
		}
		cur += 1
	}
	p.fail = bad(start, .Truncated, .Unterminated_Comment)
	return {}, false
}

// Skips horizontal whitespace and inline `/* ... */` comments (which do NOT cross a line break when `single_line`).
@(private = "file")
skip_hws_comments :: proc(p: ^Parser, collect: bool) -> bool #no_bounds_check {
	n := len(p.src)
	for p.pos < n {
		p.pos = config.skip_hws(p.src, p.pos, n)
		if p.pos + 1 < n && p.src[p.pos] == '/' && p.src[p.pos + 1] == '*' {
			c, ok := scan_block_comment(p)
			if !ok {
				return false
			}
			if collect {
				if cnt, err := append(&p.tree.comments, c); err != nil || cnt == 0 {
					p.fail = hook.walk_result(c.lo, hook.WALK_NO_MEMORY)
					return false
				}
			}
			continue
		}
		break
	}
	return true
}

// Skips whitespace, line breaks, and comments, optionally recording comments into `p.tree.comments`
// and returning the contiguous range `[start, start + count)`.
@(private = "file")
skip_ws_and_comments :: proc(p: ^Parser, collect: bool) -> (start, count: u32, ok: bool) #no_bounds_check {
	start = u32(len(p.tree.comments))
	n := len(p.src)
	for p.pos < n {
		c := p.src[p.pos]
		if c == ' ' || c == '\t' || c == '\n' {
			p.pos += 1
			continue
		}
		if c == '\r' && p.pos + 1 < n && p.src[p.pos + 1] == '\n' {
			p.pos += 2
			continue
		}
		if c == '#' {
			cm, cok := scan_line_comment(p, 1)
			if !cok {
				return 0, 0, false
			}
			if collect {
				if cnt, err := append(&p.tree.comments, cm); err != nil || cnt == 0 {
					p.fail = hook.walk_result(cm.lo, hook.WALK_NO_MEMORY)
					return 0, 0, false
				}
				count += 1
			}
			continue
		}
		if c == '/' && p.pos + 1 < n {
			next := p.src[p.pos + 1]
			if next == '/' {
				cm, cok := scan_line_comment(p, 2)
				if !cok {
					return 0, 0, false
				}
				if collect {
					if cnt, err := append(&p.tree.comments, cm); err != nil || cnt == 0 {
						p.fail = hook.walk_result(cm.lo, hook.WALK_NO_MEMORY)
						return 0, 0, false
					}
					count += 1
				}
				continue
			}
			if next == '*' {
				cm, cok := scan_block_comment(p)
				if !cok {
					return 0, 0, false
				}
				if collect {
					if cnt, err := append(&p.tree.comments, cm); err != nil || cnt == 0 {
						p.fail = hook.walk_result(cm.lo, hook.WALK_NO_MEMORY)
						return 0, 0, false
					}
					count += 1
				}
				continue
			}
		}
		break
	}
	return start, count, true
}

// Consumes optional horizontal whitespace and an optional inline comment (`#`, `//`, or `/* */`) on the current line.
@(private = "file")
scan_trailing_inline_comment :: proc "contextless" (p: ^Parser) -> (cm: Comment, ok: bool) #no_bounds_check {
	n := len(p.src)
	p.pos = config.skip_hws(p.src, p.pos, n)
	if p.pos >= n {
		return {}, true
	}
	c := p.src[p.pos]
	if c == '#' {
		return scan_line_comment(p, 1)
	}
	if c == '/' && p.pos + 1 < n {
		if p.src[p.pos + 1] == '/' {
			return scan_line_comment(p, 2)
		}
		if p.src[p.pos + 1] == '*' {
			return scan_block_comment(p)
		}
	}
	return {}, true
}

// Scans an HCL2 identifier starting at `p.pos`, returning its `Key_Span` (`SPELLING_ASCII` when pure ASCII).
// Returns `found = false` (without setting `p.fail`) if `p.pos` does not start an identifier;
// sets `p.fail` and returns `found = false` on invalid UTF-8.
@(private = "file")
scan_ident :: proc(p: ^Parser) -> (k: Key_Span, found: bool) #no_bounds_check {
	n := len(p.src)
	if p.pos >= n {
		return {}, false
	}
	start := p.pos
	b := p.src[start]
	is_ascii := true
	if intrinsics.expect(b < 0x80, true) {
		if !IDENT_START[b] {
			return {}, false
		}
		p.pos += 1
	} else {
		base := raw_data(p.src)
		q, step := kernel.utf8_step(base[start:], base[n:])
		switch step {
		case .Ok:
			r, _ := utf8.decode_rune(p.src[start:n])
			if !unicode.is_letter(r) {
				return {}, false
			}
			p.pos = intrinsics.ptr_sub(q, base)
			is_ascii = false
		case .Truncated:
			p.fail = bad(start, .Truncated, .Cut_Utf8)
			return {}, false
		case .Ill:
			p.fail = bad(start, .Bad_Char, .Invalid_Utf8)
			return {}, false
		}
	}
	for p.pos < n && IDENT_CONT[p.src[p.pos]] {
		p.pos += 1
	}
	if intrinsics.expect(p.pos < n && p.src[p.pos] >= 0x80, false) {
		return scan_ident_utf8_tail(p, start, is_ascii)
	}
	return {lo = u64(start), n = u32(p.pos - start), spelling = tape.SPELLING_ASCII if is_ascii else 0}, true
}

@(private = "file", cold)
scan_ident_utf8_tail :: #force_no_inline proc(p: ^Parser, start: int, is_ascii_in: bool) -> (k: Key_Span, found: bool) #no_bounds_check {
	n := len(p.src)
	is_ascii := is_ascii_in
	base := raw_data(p.src)
	end_ptr := base[n:]
	for p.pos < n {
		c := p.src[p.pos]
		if c < 0x80 {
			if !IDENT_CONT[c] {
				break
			}
			p.pos += 1
		} else {
			q, step := kernel.utf8_step(base[p.pos:], end_ptr)
			switch step {
			case .Ok:
				r, _ := utf8.decode_rune(p.src[p.pos:n])
				if !(unicode.is_letter(r) || unicode.is_digit(r)) {
					return {lo = u64(start), n = u32(p.pos - start), spelling = tape.SPELLING_ASCII if is_ascii else 0}, true
				}
				p.pos = intrinsics.ptr_sub(q, base)
				is_ascii = false
			case .Truncated:
				p.fail = bad(p.pos, .Truncated, .Cut_Utf8)
				return {}, false
			case .Ill:
				p.fail = bad(p.pos, .Bad_Char, .Invalid_Utf8)
				return {}, false
			}
		}
	}
	return {lo = u64(start), n = u32(p.pos - start), spelling = tape.SPELLING_ASCII if is_ascii else 0}, true
}

// Scans a double-quoted HCL2 string `"..."` with SIMD ASCII fast-path, escape validation via `config.decode_escape`,
// UTF-8 validation, and balanced `${...}` / `%{...}` template interpolation/directive scanning.
@(private = "file")
scan_quoted_string :: proc(p: ^Parser, depth: int) -> (tok: tape.Token, ok: bool) #no_bounds_check {
	n := len(p.src)
	quote_lo := p.pos
	p.pos += 1
	body_lo := p.pos

	// Fast path: 95%+ of HCL strings are pure clean ASCII terminated directly by `"`.
	if p.pos < n {
		p.pos += config.clean_hcl_quoted_ascii(p.src[p.pos:])
		if intrinsics.expect(p.pos < n && p.src[p.pos] == '"', true) {
			body_len := p.pos - body_lo
			p.pos += 1
			sp := tape.SPELLING_QUOTED | tape.text_style_bits(.Double) | tape.SPELLING_ASCII | SPELLING_CLEAN_QUOTED
			return {lo = u64(body_lo), n = u32(body_len), kind = .String, spelling = sp}, true
		}
	}

	has_decode := false
	has_template := false
	is_ascii := true
	base := raw_data(p.src)
	end_ptr := base[n:]

	for {
		if p.pos >= n {
			p.fail = bad(quote_lo, .Truncated, .Open_String)
			return {}, false
		}
		c := p.src[p.pos]
		switch c {
		case '"':
			body_len := p.pos - body_lo
			p.pos += 1
			sp := tape.SPELLING_QUOTED | tape.text_style_bits(.Double)
			if has_decode {
				sp |= tape.SPELLING_DECODE
			} else if is_ascii {
				sp |= tape.SPELLING_ASCII
			}
			if has_template {
				sp |= tape.SPELLING_TEMPLATE
			}
			return {lo = u64(body_lo), n = u32(body_len), kind = .String, spelling = sp}, true
		case '\\':
			r, step := config.decode_escape(base[p.pos:], n - p.pos, .Hcl)
			if step == 0 {
				p.fail = bad(p.pos, .Bad_Escape, .Bad_Escape)
				return {}, false
			}
			has_decode = true
			if r >= 0x80 {
				is_ascii = false
			}
			p.pos += step
		case '$', '%':
			if p.pos + 2 < n && p.src[p.pos + 1] == c && p.src[p.pos + 2] == '{' {
				has_decode = true
				p.pos += 3
			} else if p.pos + 1 < n && p.src[p.pos + 1] == '{' {
				tpl_ascii: bool
				if !scan_template_braces(p, depth + 1, &tpl_ascii) {
					return {}, false
				}
				has_template = true
				p.templates = true
				if !tpl_ascii {
					is_ascii = false
				}
			} else {
				p.pos += 1
			}
		case '\n', '\r':
			p.fail = bad(p.pos, .Bad_Char, .Line_End_In_String)
			return {}, false
		case '\t', 0x7F:
			p.pos += 1
		case 0x00 ..< 0x09, 0x0B ..< 0x0D, 0x0E ..< 0x20:
			p.fail = bad(p.pos, .Bad_Char, .Control_Char)
			return {}, false
		case:
			// >= 0x80 UTF-8 sequence.
			q, step := kernel.utf8_step(base[p.pos:], end_ptr)
			switch step {
			case .Ok:
				p.pos = intrinsics.ptr_sub(q, base)
				is_ascii = false
			case .Truncated:
				p.fail = bad(p.pos, .Truncated, .Cut_Utf8)
				return {}, false
			case .Ill:
				p.fail = bad(p.pos, .Bad_Char, .Invalid_Utf8)
				return {}, false
			}
		}
		if p.pos < n {
			p.pos += config.clean_hcl_quoted_ascii(p.src[p.pos:])
		}
	}
}

// Scans a balanced `${...}` or `%{...}` template block starting at `$` or `%`.
@(private = "file")
scan_template_braces :: proc(p: ^Parser, depth: int, out_ascii: ^bool) -> bool #no_bounds_check {
	if u64(depth) > p.tree.max_depth {
		p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
		return false
	}
	start := p.pos
	p.pos += 2 // past `${` or `%{`
	n := len(p.src)
	base := raw_data(p.src)
	end_ptr := base[n:]
	brace_depth := 1
	ascii := true

	for p.pos < n && brace_depth > 0 {
		c := p.src[p.pos]
		switch c {
		case '{':
			brace_depth += 1
			if u64(depth + brace_depth - 1) > p.tree.max_depth {
				p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
				return false
			}
			p.pos += 1
		case '}':
			brace_depth -= 1
			p.pos += 1
		case '"':
			tok, ok := scan_quoted_string(p, depth + brace_depth)
			if !ok {
				return false
			}
			if (tok.spelling & tape.SPELLING_ASCII) == 0 {
				ascii = false
			}
		case '#':
			cm, ok := scan_line_comment(p, 1)
			if !ok {
				return false
			}
			if ascii {
				sl := p.src[cm.lo:][:cm.n]
				if kernel.ascii_prefix(sl) != len(sl) {
					ascii = false
				}
			}
		case '/':
			if p.pos + 1 < n && p.src[p.pos + 1] == '/' {
				cm, ok := scan_line_comment(p, 2)
				if !ok {
					return false
				}
				if ascii {
					sl := p.src[cm.lo:][:cm.n]
					if kernel.ascii_prefix(sl) != len(sl) {
						ascii = false
					}
				}
			} else if p.pos + 1 < n && p.src[p.pos + 1] == '*' {
				cm, ok := scan_block_comment(p)
				if !ok {
					return false
				}
				if ascii {
					sl := p.src[cm.lo:][:cm.n]
					if kernel.ascii_prefix(sl) != len(sl) {
						ascii = false
					}
				}
			} else {
				p.pos += 1
			}
		case '<':
			if p.pos + 1 < n && p.src[p.pos + 1] == '<' {
				if _, ok := scan_heredoc(p, depth + brace_depth); !ok {
					return false
				}
				ascii = false
			} else {
				p.pos += 1
			}
		case:
			if c >= 0x80 {
				q, step := kernel.utf8_step(base[p.pos:], end_ptr)
				switch step {
				case .Ok:
					p.pos = intrinsics.ptr_sub(q, base)
					ascii = false
				case .Truncated:
					p.fail = bad(p.pos, .Truncated, .Cut_Utf8)
					return false
				case .Ill:
					p.fail = bad(p.pos, .Bad_Char, .Invalid_Utf8)
					return false
				}
			} else {
				p.pos += 1
			}
		}
	}
	if brace_depth != 0 {
		p.fail = bad(start, .Truncated, .Unterminated_Template)
		return false
	}
	out_ascii^ = ascii
	return true
}

// Scans a `<<MARKER` or `<<-MARKER` heredoc starting at `<<`, validates UTF-8 and `${...}`/`%{...}` templates,
// and stores the raw span zero-copy with `SPELLING_DECODE | SPELLING_HEREDOC[_INDENT]` for on-demand decoding.
@(private = "file")
scan_heredoc :: proc(p: ^Parser, depth: int) -> (tok: tape.Token, ok: bool) #no_bounds_check {
	n := len(p.src)
	start := p.pos
	p.pos += 2 // past `<<`
	indented := false
	if p.pos < n && p.src[p.pos] == '-' {
		indented = true
		p.pos += 1
	}
	mk, found := scan_ident(p)
	if !found {
		if p.fail == 0 {
			p.fail = bad(start, .Bad_Char, .Bad_Heredoc)
		}
		return {}, false
	}
	marker := p.src[mk.lo:][:mk.n]
	if !is_line_break(p.src, p.pos) {
		p.fail = bad(p.pos, .Bad_Char, .Bad_Heredoc)
		return {}, false
	}
	p.pos = step_line_break(p.src, p.pos)
	body_lo := p.pos

	for {
		if p.pos >= n {
			p.fail = bad(start, .Truncated, .Unterminated_Heredoc)
			return {}, false
		}
		line_lo := p.pos
		for p.pos < n {
			end, bad_at, trunc, _, cok := config.scan_comment_line(p.src, p.pos, false)
			if !cok {
				p.fail = bad(bad_at, .Truncated if trunc else .Bad_Char, .Cut_Utf8 if trunc else .Invalid_Utf8)
				return {}, false
			}
			p.pos = end
			if p.pos < n && p.src[p.pos] == '\r' && !(p.pos + 1 < n && p.src[p.pos + 1] == '\n') {
				p.pos += 1
				continue
			}
			break
		}
		line_hi := p.pos
		chk := line_lo
		if indented {
			for chk < line_hi && config.is_hws(p.src[chk]) {
				chk += 1
			}
		}
		if line_hi - chk == len(marker) && string(p.src[chk:line_hi]) == string(marker) {
			// Validate `${...}` and `%{...}` templates inside the heredoc body `[body_lo, line_lo)`.
			has_template := false
			cur := body_lo
			for cur < line_lo {
				ch := p.src[cur]
				if ch == '$' || ch == '%' {
					if cur + 2 < line_lo && p.src[cur + 1] == ch && p.src[cur + 2] == '{' {
						cur += 3
						continue
					}
					if cur + 1 < line_lo && p.src[cur + 1] == '{' {
						orig_src := p.src
						p.src = orig_src[:line_lo]
						p.pos = cur
						tpl_ascii: bool
						tok_ok := scan_template_braces(p, depth + 1, &tpl_ascii)
						p.src = orig_src
						if !tok_ok {
							return {}, false
						}
						has_template = true
						p.templates = true
						cur = p.pos
						continue
					}
				}
				cur += 1
			}
			// Leave `p.pos` at `line_hi` (just before `\r\n`, `\n`, or EOF) so the enclosing statement sees the EOL.
			p.pos = line_hi
			sp := tape.SPELLING_DECODE | tape.text_style_bits(.Literal) | (SPELLING_HEREDOC_INDENT if indented else SPELLING_HEREDOC)
			if has_template {
				sp |= tape.SPELLING_TEMPLATE
			}
			return {lo = u64(start), n = u32(line_hi - start), kind = .String, spelling = sp}, true
		}
		if !is_line_break(p.src, p.pos) {
			p.fail = bad(start, .Truncated, .Unterminated_Heredoc)
			return {}, false
		}
		p.pos = step_line_break(p.src, p.pos)
	}
}

// Scans a numeric literal starting at `p.pos` (optional leading `-` followed immediately by digit).
// Returns `ok = false` without setting `p.fail` if `p.pos` does not start a number;
// sets `p.fail` on malformed numbers (`01`, `1.`, `1e`, `123abc`).
@(private = "file")
scan_number_literal :: proc "contextless" (p: ^Parser) -> (tok: tape.Token, ok: bool) #no_bounds_check {
	n := len(p.src)
	start := p.pos
	cur := start
	if cur < n && p.src[cur] == '-' {
		cur += 1
	}
	if cur >= n || p.src[cur] < '0' || p.src[cur] > '9' {
		return {}, false
	}
	base := raw_data(p.src)
	end_ptr := base[n:]
	int_start := cur
	if p.src[cur] == '0' {
		cur += 1
		if cur < n && p.src[cur] >= '0' && p.src[cur] <= '9' {
			p.fail = bad(start, .Bad_Number, .Bad_Number)
			return {}, false
		}
	} else {
		cur = intrinsics.ptr_sub(spell.digit_end(base[cur:], end_ptr), base)
	}
	int_digits := u64(cur - int_start)
	frac_digits: u64
	if cur < n && p.src[cur] == '.' {
		cur += 1
		frac_start := cur
		if cur >= n || p.src[cur] < '0' || p.src[cur] > '9' {
			p.fail = bad(start, .Bad_Number, .Bad_Number)
			return {}, false
		}
		cur = intrinsics.ptr_sub(spell.digit_end(base[cur:], end_ptr), base)
		frac_digits = u64(cur - frac_start)
	}
	has_exp := false
	if cur < n && (p.src[cur] == 'e' || p.src[cur] == 'E') {
		has_exp = true
		cur += 1
		if cur < n && (p.src[cur] == '+' || p.src[cur] == '-') {
			cur += 1
		}
		if cur >= n || p.src[cur] < '0' || p.src[cur] > '9' {
			p.fail = bad(start, .Bad_Number, .Bad_Number)
			return {}, false
		}
		cur = intrinsics.ptr_sub(spell.digit_end(base[cur:], end_ptr), base)
	}
	// Reject numeric literal immediately glued to identifier characters (e.g. `123abc`, `0x10`).
	if cur < n && (p.src[cur] >= 0x80 || IDENT_START[p.src[cur]] || p.src[cur] == '.') {
		p.fail = bad(start, .Bad_Number, .Bad_Number)
		return {}, false
	}
	p.pos = cur
	spelling := tape.number_spelling(0, int_digits, frac_digits) | (tape.NUMBER_EXP if has_exp else 0)
	return {lo = u64(start), n = u32(cur - start), kind = .Number, spelling = spelling}, true
}

// Peeks past whitespace/comments (and newlines when `!stop_at_nl` or before `?`) to check whether
// an expression continues with a postfix operator (`.` / `[`), binary operator, or ternary `?`.
@(private = "file")
has_expr_continuation :: proc "contextless" (src: []u8, pos: int, stop_at_nl: bool) -> bool #no_bounds_check {
	n := len(src)
	cur := pos
	crossed_nl := false
	for cur < n {
		c := src[cur]
		if c == ' ' || c == '\t' {
			cur += 1
			continue
		}
		if c == '\n' {
			crossed_nl = true
			cur += 1
			continue
		}
		if c == '\r' && cur + 1 < n && src[cur + 1] == '\n' {
			crossed_nl = true
			cur += 2
			continue
		}
		if c == '#' {
			for cur < n && src[cur] != '\n' {
				cur += 1
			}
			continue
		}
		if c == '/' && cur + 1 < n && src[cur + 1] == '/' {
			cur += 2
			for cur < n && src[cur] != '\n' {
				cur += 1
			}
			continue
		}
		if c == '/' && cur + 1 < n && src[cur + 1] == '*' {
			cur += 2
			for cur + 1 < n && !(src[cur] == '*' && src[cur + 1] == '/') {
				if src[cur] == '\n' {
					crossed_nl = true
				}
				cur += 1
			}
			if cur + 1 < n {
				cur += 2
				continue
			}
			return false
		}
		break
	}
	if cur >= n {
		return false
	}
	c := src[cur]
	// Ternary `?` continues an expression even across a newline.
	if c == '?' {
		return true
	}
	if stop_at_nl && crossed_nl {
		return false
	}
	switch c {
	case '.':
		return !(cur + 2 < n && src[cur + 1] == '.' && src[cur + 2] == '.')
	case '[', '+', '-', '*', '/', '%':
		return true
	case '=':
		return cur + 1 < n && src[cur + 1] == '='
	case '!':
		return cur + 1 < n && src[cur + 1] == '='
	case '<', '>':
		return true
	case '&':
		return cur + 1 < n && src[cur + 1] == '&'
	case '|':
		return cur + 1 < n && src[cur + 1] == '|'
	}
	return false
}

// Lookahead from `after_open` (just past `[` or `{`) reporting whether it begins a `for` comprehension
// (`for <ident> [, <ident>] in ...`) as opposed to an object key (`{ for = 1 }`, `{ for : 1 }`) or tuple `[for]`.
@(private = "file")
looks_like_for_expr :: proc(src: []u8, after_open: int) -> bool #no_bounds_check {
	skip_ign :: proc "contextless" (s: []u8, pos: int) -> int #no_bounds_check {
		n := len(s)
		p := pos
		for p < n {
			c := s[p]
			if c == ' ' || c == '\t' || c == '\n' {
				p += 1
				continue
			}
			if c == '\r' && p + 1 < n && s[p + 1] == '\n' {
				p += 2
				continue
			}
			if c == '#' {
				for p < n && s[p] != '\n' { p += 1 }
				continue
			}
			if c == '/' && p + 1 < n && s[p + 1] == '/' {
				p += 2
				for p < n && s[p] != '\n' { p += 1 }
				continue
			}
			if c == '/' && p + 1 < n && s[p + 1] == '*' {
				p += 2
				for p + 1 < n && !(s[p] == '*' && s[p + 1] == '/') { p += 1 }
				if p + 1 < n { p += 2; continue }
				return n
			}
			break
		}
		return p
	}
	ident_end :: proc(s: []u8, pos: int) -> int #no_bounds_check {
		n := len(s)
		if pos >= n { return pos }
		p := pos
		if s[p] < 0x80 {
			if !IDENT_START[s[p]] { return pos }
			p += 1
		} else {
			r, rn := utf8.decode_rune(s[p:])
			if rn <= 0 || r == utf8.RUNE_ERROR || !unicode.is_letter(r) { return pos }
			p += rn
		}
		for p < n {
			if s[p] < 0x80 {
				if !IDENT_CONT[s[p]] { break }
				p += 1
			} else {
				r, rn := utf8.decode_rune(s[p:])
				if rn <= 0 || r == utf8.RUNE_ERROR || !(unicode.is_letter(r) || unicode.is_digit(r)) { break }
				p += rn
			}
		}
		return p
	}

	p := skip_ign(src, after_open)
	e := ident_end(src, p)
	if e - p != 3 || string(src[p:e]) != "for" {
		return false
	}
	p = skip_ign(src, e)
	// First loop variable identifier.
	k1_end := ident_end(src, p)
	if k1_end == p {
		return false
	}
	p = skip_ign(src, k1_end)
	// Optional `, <second_ident>`.
	if p < len(src) && src[p] == ',' {
		p = skip_ign(src, p + 1)
		k2_end := ident_end(src, p)
		if k2_end == p {
			return false
		}
		p = skip_ign(src, k2_end)
	}
	// Must be followed by exact keyword `in`.
	in_end := ident_end(src, p)
	return in_end - p == 2 && string(src[p:in_end]) == "in"
}

// Scans and validates a complete HCL2 expression (including unary/binary/ternary/postfix/calls/`for`/parens)
// starting at `p.pos`, returning `expr_end` (the last non-whitespace/non-comment byte + 1 of the expression).
@(private = "file")
scan_expr :: proc(p: ^Parser, depth: int, stop_at_nl: bool) -> (expr_end: int, ok: bool) #no_bounds_check {
	if u64(depth) > p.tree.max_depth {
		p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
		return 0, false
	}
	end := scan_binary_expr(p, depth, stop_at_nl) or_return
	// Optional conditional ternary `? true_expr : false_expr` (may cross newlines and comments).
	saved := p.pos
	if _, _, ws_ok := skip_ws_and_comments(p, false); !ws_ok {
		return 0, false
	}
	if p.pos < len(p.src) && p.src[p.pos] == '?' {
		p.pos += 1
		if _, _, ws2_ok := skip_ws_and_comments(p, false); !ws2_ok {
			return 0, false
		}
		_ = scan_expr(p, depth + 1, false) or_return
		if _, _, ws3_ok := skip_ws_and_comments(p, false); !ws3_ok {
			return 0, false
		}
		if p.pos >= len(p.src) || p.src[p.pos] != ':' {
			p.fail = bad(p.pos, .Bad_Char, .Expected_Colon)
			return 0, false
		}
		p.pos += 1
		if _, _, ws4_ok := skip_ws_and_comments(p, false); !ws4_ok {
			return 0, false
		}
		end = scan_expr(p, depth + 1, stop_at_nl) or_return
		return end, true
	}
	p.pos = saved
	return end, true
}

@(private = "file")
scan_binary_expr :: proc(p: ^Parser, depth: int, stop_at_nl: bool) -> (expr_end: int, ok: bool) #no_bounds_check {
	end := scan_unary_expr(p, depth) or_return
	return scan_binary_tail(p, end, depth, stop_at_nl)
}

@(private = "file")
scan_binary_tail :: proc(p: ^Parser, first_end: int, depth: int, stop_at_nl: bool) -> (expr_end: int, ok: bool) #no_bounds_check {
	end := first_end
	n := len(p.src)
	for {
		// Postfix operators: `.attr`, `.0`, `.*`, `[idx]`, `[*]`.
		for {
			saved_post := p.pos
			if !stop_at_nl {
				if _, _, wok := skip_ws_and_comments(p, false); !wok {
					return 0, false
				}
			} else {
				if !skip_hws_comments(p, false) {
					return 0, false
				}
			}
			if p.pos >= n {
				p.pos = saved_post
				break
			}
			c := p.src[p.pos]
			if c == '.' {
				if p.pos + 2 < n && p.src[p.pos + 1] == '.' && p.src[p.pos + 2] == '.' {
					p.pos = saved_post
					break
				}
				p.pos += 1
				if !skip_hws_comments(p, false) {
					return 0, false
				}
				if p.pos >= n {
					p.fail = bad(p.pos, .Truncated, .Expected_Ident)
					return 0, false
				}
				if p.src[p.pos] == '*' {
					p.pos += 1
					end = p.pos
					continue
				}
				if p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
					base := raw_data(p.src)
					p.pos = intrinsics.ptr_sub(spell.digit_end(base[p.pos:], base[n:]), base)
					end = p.pos
					continue
				}
				if _, found := scan_ident(p); found {
					end = p.pos
					continue
				}
				if p.fail == 0 {
					p.fail = bad(p.pos, .Bad_Char, .Expected_Ident)
				}
				return 0, false
			}
			if c == '[' {
				if u64(depth + 1) > p.tree.max_depth {
					p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
					return 0, false
				}
				open_at := p.pos
				p.pos += 1
				if _, _, wok := skip_ws_and_comments(p, false); !wok {
					return 0, false
				}
				if p.pos < n && p.src[p.pos] == '*' {
					p.pos += 1
					if _, _, wok2 := skip_ws_and_comments(p, false); !wok2 {
						return 0, false
					}
					if p.pos >= n || p.src[p.pos] != ']' {
						p.fail = bad(open_at, .Truncated if p.pos >= n else .Bad_Char, .Expected_Close)
						return 0, false
					}
					p.pos += 1
					end = p.pos
					continue
				}
				_ = scan_expr(p, depth + 1, false) or_return
				if _, _, wok3 := skip_ws_and_comments(p, false); !wok3 {
					return 0, false
				}
				if p.pos >= n || p.src[p.pos] != ']' {
					p.fail = bad(open_at, .Truncated if p.pos >= n else .Bad_Char, .Expected_Close)
					return 0, false
				}
				p.pos += 1
				end = p.pos
				continue
			}
			p.pos = saved_post
			break
		}

		// Binary operator check.
		saved_op := p.pos
		if !stop_at_nl {
			if _, _, wok := skip_ws_and_comments(p, false); !wok {
				return 0, false
			}
		} else {
			if !skip_hws_comments(p, false) {
				return 0, false
			}
		}
		if p.pos >= n {
			p.pos = saved_op
			return end, true
		}
		op_len := 0
		c := p.src[p.pos]
		switch c {
		case '+', '-', '*', '%':
			op_len = 1
		case '/':
			if !(p.pos + 1 < n && (p.src[p.pos + 1] == '/' || p.src[p.pos + 1] == '*')) {
				op_len = 1
			}
		case '=':
			if p.pos + 1 < n && p.src[p.pos + 1] == '=' {
				op_len = 2
			}
		case '!':
			if p.pos + 1 < n && p.src[p.pos + 1] == '=' {
				op_len = 2
			}
		case '<':
			if p.pos + 1 < n && p.src[p.pos + 1] == '<' {
				p.fail = bad(p.pos, .Bad_Char, .Invalid_Operator)
				return 0, false
			}
			op_len = 2 if (p.pos + 1 < n && p.src[p.pos + 1] == '=') else 1
		case '>':
			op_len = 2 if (p.pos + 1 < n && p.src[p.pos + 1] == '=') else 1
		case '&':
			if p.pos + 1 < n && p.src[p.pos + 1] == '&' {
				op_len = 2
			} else {
				p.fail = bad(p.pos, .Bad_Char, .Invalid_Operator)
				return 0, false
			}
		case '|':
			if p.pos + 1 < n && p.src[p.pos + 1] == '|' {
				op_len = 2
			} else {
				p.fail = bad(p.pos, .Bad_Char, .Invalid_Operator)
				return 0, false
			}
		}
		if op_len == 0 {
			p.pos = saved_op
			return end, true
		}
		p.pos += op_len
		// After a binary operator, newlines and comments are permitted before the RHS operand.
		if _, _, wok := skip_ws_and_comments(p, false); !wok {
			return 0, false
		}
		end = scan_unary_expr(p, depth) or_return
	}
}

@(private = "file")
scan_unary_expr :: proc(p: ^Parser, depth: int) -> (expr_end: int, ok: bool) #no_bounds_check {
	n := len(p.src)
	unary_count := 0
	for p.pos < n {
		c := p.src[p.pos]
		if c == '-' || c == '!' {
			unary_count += 1
			if u64(depth + unary_count) > p.tree.max_depth {
				p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
				return 0, false
			}
			p.pos += 1
			if !skip_hws_comments(p, false) {
				return 0, false
			}
			continue
		}
		if c == '+' {
			// Unary `+` is invalid in HCL2 (also rejects `1 +++ 2` and `+var.x`).
			p.fail = bad(p.pos, .Bad_Char, .Invalid_Operator)
			return 0, false
		}
		break
	}
	return scan_primary_expr(p, depth + unary_count)
}

@(private = "file")
scan_primary_expr :: proc(p: ^Parser, depth: int) -> (expr_end: int, ok: bool) #no_bounds_check {
	if u64(depth) > p.tree.max_depth {
		p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
		return 0, false
	}
	n := len(p.src)
	if p.pos >= n {
		p.fail = bad(p.pos, .Truncated, .Expected_Value)
		return 0, false
	}
	c := p.src[p.pos]
	switch c {
	case '"':
		_, ok = scan_quoted_string(p, depth)
		return p.pos, ok
	case '<':
		if p.pos + 1 < n && p.src[p.pos + 1] == '<' {
			_, ok = scan_heredoc(p, depth)
			return p.pos, ok
		}
		p.fail = bad(p.pos, .Bad_Char, .Expected_Value)
		return 0, false
	case '0' ..= '9':
		_, ok = scan_number_literal(p)
		return p.pos, ok
	case '(':
		open_at := p.pos
		p.pos += 1
		if _, _, wok := skip_ws_and_comments(p, false); !wok {
			return 0, false
		}
		_ = scan_expr(p, depth + 1, false) or_return
		if _, _, wok2 := skip_ws_and_comments(p, false); !wok2 {
			return 0, false
		}
		if p.pos >= n || p.src[p.pos] != ')' {
			p.fail = bad(open_at, .Truncated if p.pos >= n else .Bad_Char, .Expected_Close)
			return 0, false
		}
		p.pos += 1
		return p.pos, true
	case '[':
		return scan_bracket_expr(p, depth + 1)
	case '{':
		return scan_brace_expr(p, depth + 1)
	}

	// Identifier, provider-scoped call (`provider::aws::fn(...)`), or function call `fn(...)`.
	if _, found := scan_ident(p); found {
		for p.pos + 1 < n && p.src[p.pos] == ':' && p.src[p.pos + 1] == ':' {
			p.pos += 2
			if _, ok2 := scan_ident(p); !ok2 {
				if p.fail == 0 {
					p.fail = bad(p.pos, .Bad_Char, .Expected_Ident)
				}
				return 0, false
			}
		}
		saved := p.pos
		if !skip_hws_comments(p, false) {
			return 0, false
		}
		if p.pos < n && p.src[p.pos] == '(' {
			return scan_call_args(p, depth + 1)
		}
		p.pos = saved
		return p.pos, true
	}
	if p.fail == 0 {
		p.fail = bad(p.pos, .Bad_Char, .Expected_Value)
	}
	return 0, false
}

@(private = "file")
scan_call_args :: proc(p: ^Parser, depth: int) -> (expr_end: int, ok: bool) #no_bounds_check {
	if u64(depth) > p.tree.max_depth {
		p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
		return 0, false
	}
	n := len(p.src)
	open_at := p.pos
	p.pos += 1 // past `(`
	for {
		if _, _, wok := skip_ws_and_comments(p, false); !wok {
			return 0, false
		}
		if p.pos >= n {
			p.fail = bad(open_at, .Truncated, .Expected_Close)
			return 0, false
		}
		if p.src[p.pos] == ')' {
			p.pos += 1
			return p.pos, true
		}
		_ = scan_expr(p, depth, false) or_return
		if _, _, wok2 := skip_ws_and_comments(p, false); !wok2 {
			return 0, false
		}
		// Optional argument expansion `...`.
		if p.pos + 2 < n && p.src[p.pos] == '.' && p.src[p.pos + 1] == '.' && p.src[p.pos + 2] == '.' {
			p.pos += 3
			if _, _, wok3 := skip_ws_and_comments(p, false); !wok3 {
				return 0, false
			}
		}
		if p.pos >= n {
			p.fail = bad(open_at, .Truncated, .Expected_Close)
			return 0, false
		}
		if p.src[p.pos] == ',' {
			p.pos += 1
			continue
		}
		if p.src[p.pos] == ')' {
			p.pos += 1
			return p.pos, true
		}
		p.fail = bad(p.pos, .Bad_Char, .Expected_Comma)
		return 0, false
	}
}

// Scans `[ ... ]` (tuple or `[for ...]`) inside a symbolic expression.
@(private = "file")
scan_bracket_expr :: proc(p: ^Parser, depth: int) -> (expr_end: int, ok: bool) #no_bounds_check {
	if u64(depth) > p.tree.max_depth {
		p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
		return 0, false
	}
	n := len(p.src)
	open_at := p.pos
	p.pos += 1 // past `[`
	if looks_like_for_expr(p.src, p.pos) {
		return scan_for_expr(p, open_at, ']', depth)
	}
	for {
		if _, _, wok := skip_ws_and_comments(p, false); !wok {
			return 0, false
		}
		if p.pos >= n {
			p.fail = bad(open_at, .Truncated, .Expected_Close)
			return 0, false
		}
		if p.src[p.pos] == ']' {
			p.pos += 1
			return p.pos, true
		}
		_ = scan_expr(p, depth, false) or_return
		if _, _, wok2 := skip_ws_and_comments(p, false); !wok2 {
			return 0, false
		}
		if p.pos >= n {
			p.fail = bad(open_at, .Truncated, .Expected_Close)
			return 0, false
		}
		if p.src[p.pos] == ',' {
			p.pos += 1
			continue
		}
		if p.src[p.pos] == ']' {
			p.pos += 1
			return p.pos, true
		}
		p.fail = bad(p.pos, .Bad_Char, .Expected_Comma)
		return 0, false
	}
}

// Scans `{ ... }` (object or `{for ...}`) inside a symbolic expression.
@(private = "file")
scan_brace_expr :: proc(p: ^Parser, depth: int) -> (expr_end: int, ok: bool) #no_bounds_check {
	if u64(depth) > p.tree.max_depth {
		p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
		return 0, false
	}
	n := len(p.src)
	open_at := p.pos
	p.pos += 1 // past `{`
	if looks_like_for_expr(p.src, p.pos) {
		return scan_for_expr(p, open_at, '}', depth)
	}
	for {
		if _, _, wok := skip_ws_and_comments(p, false); !wok {
			return 0, false
		}
		if p.pos >= n {
			p.fail = bad(open_at, .Truncated, .Expected_Close)
			return 0, false
		}
		if p.src[p.pos] == '}' {
			p.pos += 1
			return p.pos, true
		}
		// Object key expression (ident, quoted, number, or `(expr)`).
		if _, kok := scan_object_key(p, depth); !kok {
			return 0, false
		}
		if !skip_hws_comments(p, false) {
			return 0, false
		}
		if p.pos >= n || (p.src[p.pos] != '=' && p.src[p.pos] != ':') {
			p.fail = bad(p.pos, .Bad_Char, .Expected_Separator)
			return 0, false
		}
		if p.src[p.pos] == '=' && p.pos + 1 < n && (p.src[p.pos + 1] == '=' || p.src[p.pos + 1] == '>') {
			p.fail = bad(p.pos, .Bad_Char, .Expected_Separator)
			return 0, false
		}
		p.pos += 1
		if _, _, wok2 := skip_ws_and_comments(p, false); !wok2 {
			return 0, false
		}
		_ = scan_expr(p, depth, true) or_return
		if !skip_hws_comments(p, false) {
			return 0, false
		}
		if _, cok := scan_trailing_inline_comment(p); !cok {
			return 0, false
		}
		if p.pos >= n {
			p.fail = bad(open_at, .Truncated, .Expected_Close)
			return 0, false
		}
		if p.src[p.pos] == ',' {
			p.pos += 1
			continue
		}
		if is_line_break(p.src, p.pos) {
			p.pos = step_line_break(p.src, p.pos)
			continue
		}
		if p.src[p.pos] == '}' {
			p.pos += 1
			return p.pos, true
		}
		p.fail = bad(p.pos, .Bad_Char, .Expected_Comma)
		return 0, false
	}
}

// Scans `[for ...]` or `{for ...}` after the opening `[` or `{`.
@(private = "file")
scan_for_expr :: proc(p: ^Parser, open_at: int, close_ch: u8, depth: int) -> (expr_end: int, ok: bool) #no_bounds_check {
	n := len(p.src)
	if _, _, wok := skip_ws_and_comments(p, false); !wok { return 0, false }
	// `for`
	_, _ = scan_ident(p)
	if _, _, wok := skip_ws_and_comments(p, false); !wok { return 0, false }
	// `<k>`
	if _, found := scan_ident(p); !found {
		if p.fail == 0 { p.fail = bad(p.pos, .Bad_Char, .Expected_Ident) }
		return 0, false
	}
	if _, _, wok := skip_ws_and_comments(p, false); !wok { return 0, false }
	if p.pos < n && p.src[p.pos] == ',' {
		p.pos += 1
		if _, _, wok2 := skip_ws_and_comments(p, false); !wok2 { return 0, false }
		if _, found := scan_ident(p); !found {
			if p.fail == 0 { p.fail = bad(p.pos, .Bad_Char, .Expected_Ident) }
			return 0, false
		}
		if _, _, wok3 := skip_ws_and_comments(p, false); !wok3 { return 0, false }
	}
	// `in`
	in_k, in_found := scan_ident(p)
	if !in_found || in_k.n != 2 || string(p.src[in_k.lo:][:2]) != "in" {
		if p.fail == 0 { p.fail = bad(p.pos, .Bad_Char, .Expected_Ident) }
		return 0, false
	}
	if _, _, wok := skip_ws_and_comments(p, false); !wok { return 0, false }
	// Collection expression.
	_ = scan_expr(p, depth, false) or_return
	if _, _, wok := skip_ws_and_comments(p, false); !wok { return 0, false }
	if p.pos >= n || p.src[p.pos] != ':' {
		p.fail = bad(p.pos, .Bad_Char, .Expected_Colon)
		return 0, false
	}
	p.pos += 1
	if _, _, wok := skip_ws_and_comments(p, false); !wok { return 0, false }
	// Key (for `{for}`) or value (for `[for]`).
	_ = scan_expr(p, depth, false) or_return
	if _, _, wok := skip_ws_and_comments(p, false); !wok { return 0, false }
	if close_ch == '}' {
		if p.pos + 1 >= n || p.src[p.pos] != '=' || p.src[p.pos + 1] != '>' {
			p.fail = bad(p.pos, .Bad_Char, .Expected_Separator)
			return 0, false
		}
		p.pos += 2
		if _, _, wok := skip_ws_and_comments(p, false); !wok { return 0, false }
		_ = scan_expr(p, depth, false) or_return
		if _, _, wok2 := skip_ws_and_comments(p, false); !wok2 { return 0, false }
		// Optional grouping ellipsis `...`.
		if p.pos + 2 < n && p.src[p.pos] == '.' && p.src[p.pos + 1] == '.' && p.src[p.pos + 2] == '.' {
			p.pos += 3
			if _, _, wok3 := skip_ws_and_comments(p, false); !wok3 { return 0, false }
		}
	}
	// Optional `if <cond>` clause.
	saved_if := p.pos
	if if_k, if_found := scan_ident(p); if_found {
		if if_k.n == 2 && string(p.src[if_k.lo:][:2]) == "if" {
			if _, _, wok := skip_ws_and_comments(p, false); !wok { return 0, false }
			_ = scan_expr(p, depth, false) or_return
			if _, _, wok2 := skip_ws_and_comments(p, false); !wok2 { return 0, false }
		} else {
			p.pos = saved_if
		}
	} else if p.fail != 0 {
		return 0, false
	}
	if p.pos >= n || p.src[p.pos] != close_ch {
		p.fail = bad(open_at, .Truncated if p.pos >= n else .Bad_Char, .Expected_Close)
		return 0, false
	}
	p.pos += 1
	return p.pos, true
}

// Scans one object key (identifier, double-quoted string, numeric literal, or HCL2 expression).
@(private = "file")
scan_object_key :: proc(p: ^Parser, depth: int) -> (k: Key_Span, ok: bool) #no_bounds_check {
	n := len(p.src)
	if p.pos >= n {
		p.fail = bad(p.pos, .Truncated, .Expected_Key)
		return {}, false
	}
	c := p.src[p.pos]
	if c == '"' {
		tok, sok := scan_quoted_string(p, depth)
		if !sok {
			return {}, false
		}
		return {lo = tok.lo, n = tok.n, spelling = tok.spelling}, true
	}
	if c == '(' || c == '-' || c == '!' {
		start := p.pos
		end, pok := scan_expr(p, depth, true)
		if !pok {
			return {}, false
		}
		return {lo = u64(start), n = u32(end - start), spelling = SPELLING_EXPR_KEY}, true
	}
	if c >= '0' && c <= '9' {
		tok, nok := scan_number_literal(p)
		if !nok {
			return {}, false
		}
		return {lo = tok.lo, n = tok.n, spelling = tape.SPELLING_ASCII}, true
	}
	if ik, found := scan_ident(p); found {
		if p.pos < n && (p.src[p.pos] == '.' || p.src[p.pos] == '(' || p.src[p.pos] == '[') {
			p.pos = int(ik.lo)
			end, pok := scan_expr(p, depth, true)
			if !pok {
				return {}, false
			}
			return {lo = ik.lo, n = u32(end - int(ik.lo)), spelling = SPELLING_EXPR_KEY}, true
		}
		return ik, true
	}
	if p.fail == 0 {
		p.fail = bad(p.pos, .Bad_Char, .Expected_Key)
	}
	return {}, false
}

// Rollback checkpoint for structured tuple/object literals that turn out to be followed by postfix/binary/ternary ops.
@(private = "file")
Tree_Mark :: struct {
	nodes_len:    int,
	keyed:        int,
	comments_len: int,
	notes_len:    int,
	indexed:      int,
	deepest:      u32,
	p_first:      u32,
	p_last:       u32,
	p_bloom:      u64,
	p_count:      u8,
	p_indexed:    bool,
}

@(private = "file")
save_tree_mark :: proc(t: ^Hcl_Tree, parent_id: u32) -> Tree_Mark #no_bounds_check {
	p := &t.nodes[parent_id]
	return {
		nodes_len    = len(t.nodes),
		keyed        = t.keyed,
		comments_len = len(t.comments),
		notes_len    = len(t.notes),
		indexed      = t.indexed,
		deepest      = t.deepest,
		p_first      = p.first,
		p_last       = p.last,
		p_bloom      = p.bloom,
		p_count      = p.count,
		p_indexed    = p.meta.indexed,
	}
}

@(private = "file")
restore_tree_mark :: proc(t: ^Hcl_Tree, parent_id: u32, m: Tree_Mark) #no_bounds_check {
	(^runtime.Raw_Dynamic_Array)(&t.nodes).len = m.nodes_len
	t.keyed = m.keyed
	(^runtime.Raw_Dynamic_Array)(&t.comments).len = m.comments_len
	(^runtime.Raw_Dynamic_Array)(&t.notes).len = m.notes_len
	t.deepest = m.deepest
	p := &t.nodes[parent_id]
	p.first = m.p_first
	p.last = m.p_last
	p.bloom = m.p_bloom
	p.count = m.p_count
	p.meta.indexed = m.p_indexed
	if p.last != NIL {
		t.nodes[p.last].next = NIL
	}
	if t.indexed != m.indexed {
		tree_rebuild_index_before(t, u32(m.nodes_len))
	}
}

// Fast-path EOL check after a scalar literal in a newline-terminated statement:
// true iff `src[pos] == '\n'` followed by optional horizontal whitespace and a byte that cannot start
// a ternary `?`, comment (`#`/`/`), or blank line (which could precede `?`).
@(private = "file")
fast_eol :: #force_inline proc "contextless" (src: []u8, pos: int, stop_at_nl: bool) -> bool #no_bounds_check {
	if !stop_at_nl || pos >= len(src) || src[pos] != '\n' {
		return false
	}
	q := pos + 1
	for q < len(src) && (src[q] == ' ' || src[q] == '\t') {
		q += 1
	}
	if q >= len(src) {
		return true
	}
	ch := src[q]
	return ch != '?' && ch != '#' && ch != '/' && ch != '\n' && ch != '\r'
}

// Parses one HCL2 expression value and attaches it under `parent_id` (as keyed member if `has_key`, else array element).
// `parent_depth` is the container depth of `parent_id`; scalar literals at `parent_depth == max_depth` succeed while
// entering a container, template, or nested expression increments depth and enforces `max_depth`.
@(private = "file")
parse_value :: proc(
	p: ^Parser,
	parent_id: u32,
	has_key: bool,
	key: Key_Span,
	parent_depth: int,
	stop_at_nl: bool,
	head_lo, head_n: u32,
	$VALIDATE: bool,
) -> (id: u32, fast_done: bool, ok: bool) #no_bounds_check {
	n := len(p.src)
	if p.pos >= n {
		p.fail = bad(p.pos, .Truncated, .Expected_Value)
		return NIL, false, false
	}

	insert_scalar :: #force_inline proc(p: ^Parser, parent_id: u32, has_key: bool, key: Key_Span, tok: tape.Token, head_lo, head_n: u32, $VAL: bool) -> (u32, bool) {
		nid: u32
		ref: Tree_Refusal
		if has_key {
			nid, ref = insert_member(&p.tree, parent_id, key, tok, .Scalar)
		} else {
			nid, ref = insert_element(&p.tree, parent_id, tok, .Scalar)
		}
		if ref != .None {
			return NIL, fail_tree(p, int(key.lo if has_key else tok.lo), ref)
		}
		when !VAL {
			if head_n != 0 && !attach_heads(&p.tree, nid, head_lo, head_n) {
				p.fail = hook.walk_result(tok.lo, hook.WALK_NO_MEMORY)
				return NIL, false
			}
		} else {
			_, _ = head_lo, head_n
		}
		return nid, true
	}

	expr_lo := p.pos
	c := p.src[expr_lo]

	// 1. Double-quoted string literal (unless followed by postfix/binary/ternary operator).
	if c == '"' {
		tok, sok := scan_quoted_string(p, parent_depth)
		if !sok {
			return NIL, false, false
		}
		if fast_eol(p.src, p.pos, stop_at_nl) {
			nid, iok := insert_scalar(p, parent_id, has_key, key, tok, head_lo, head_n, VALIDATE)
			return nid, true, iok
		}
		if !has_expr_continuation(p.src, p.pos, stop_at_nl) {
			nid, iok := insert_scalar(p, parent_id, has_key, key, tok, head_lo, head_n, VALIDATE)
			return nid, false, iok
		}
		p.pos = expr_lo
		nid, pok := parse_plain_expr(p, parent_id, has_key, key, parent_depth, stop_at_nl, head_lo, head_n, VALIDATE)
		return nid, false, pok
	}

	// 2. Heredoc literal `<<EOF` / `<<-EOF` (unless followed by continuation).
	if c == '<' && expr_lo + 1 < n && p.src[expr_lo + 1] == '<' {
		tok, hok := scan_heredoc(p, parent_depth)
		if !hok {
			return NIL, false, false
		}
		if fast_eol(p.src, p.pos, stop_at_nl) {
			nid, iok := insert_scalar(p, parent_id, has_key, key, tok, head_lo, head_n, VALIDATE)
			return nid, true, iok
		}
		if !has_expr_continuation(p.src, p.pos, stop_at_nl) {
			nid, iok := insert_scalar(p, parent_id, has_key, key, tok, head_lo, head_n, VALIDATE)
			return nid, false, iok
		}
		p.pos = expr_lo
		nid, pok := parse_plain_expr(p, parent_id, has_key, key, parent_depth, stop_at_nl, head_lo, head_n, VALIDATE)
		return nid, false, pok
	}

	// 3. Number literal (including unary `-42`, `-3.14` when not followed by continuation).
	if (c >= '0' && c <= '9') || (c == '-' && expr_lo + 1 < n && p.src[expr_lo + 1] >= '0' && p.src[expr_lo + 1] <= '9') {
		tok, nok := scan_number_literal(p)
		if nok {
			if fast_eol(p.src, p.pos, stop_at_nl) {
				nid, iok := insert_scalar(p, parent_id, has_key, key, tok, head_lo, head_n, VALIDATE)
				return nid, true, iok
			}
			if !has_expr_continuation(p.src, p.pos, stop_at_nl) {
				nid, iok := insert_scalar(p, parent_id, has_key, key, tok, head_lo, head_n, VALIDATE)
				return nid, false, iok
			}
		} else if p.fail != 0 {
			return NIL, false, false
		}
		p.pos = expr_lo
		nid, pok := parse_plain_expr(p, parent_id, has_key, key, parent_depth, stop_at_nl, head_lo, head_n, VALIDATE)
		return nid, false, pok
	}

	// 4. Keyword literals: `true`, `false`, `null`.
	if c == 't' || c == 'f' || c == 'n' {
		if ik, found := scan_ident(p); found {
			kw := string(p.src[ik.lo:][:ik.n])
			kind := tape.Kind.Plain
			if kw == "true" {
				kind = .True
			} else if kw == "false" {
				kind = .False
			} else if kw == "null" {
				kind = .Null
			}
			if kind != .Plain {
				if fast_eol(p.src, p.pos, stop_at_nl) {
					nid, iok := insert_scalar(p, parent_id, has_key, key, {lo = ik.lo, n = ik.n, kind = kind}, head_lo, head_n, VALIDATE)
					return nid, true, iok
				}
				if !has_expr_continuation(p.src, p.pos, stop_at_nl) {
					nid, iok := insert_scalar(p, parent_id, has_key, key, {lo = ik.lo, n = ik.n, kind = kind}, head_lo, head_n, VALIDATE)
					return nid, false, iok
				}
			}
		} else if p.fail != 0 {
			return NIL, false, false
		}
		p.pos = expr_lo
		nid, pok := parse_plain_expr(p, parent_id, has_key, key, parent_depth, stop_at_nl, head_lo, head_n, VALIDATE)
		return nid, false, pok
	}

	// 5. Tuple literal `[ ... ]` (unless `[for ...]` or followed by continuation).
	if c == '[' {
		if !looks_like_for_expr(p.src, expr_lo + 1) {
			mark := save_tree_mark(&p.tree, parent_id)
			tok := tape.Token{lo = u64(expr_lo), kind = .Array, spelling = STYLE_LITERAL}
			aid: u32
			ref: Tree_Refusal
			if has_key {
				aid, ref = insert_member(&p.tree, parent_id, key, tok, .Array)
			} else {
				aid, ref = insert_element(&p.tree, parent_id, tok, .Array)
			}
			if ref != .None {
				return NIL, false, fail_tree(p, int(key.lo if has_key else u64(expr_lo)), ref)
			}
			when !VALIDATE {
				if head_n != 0 && !attach_heads(&p.tree, aid, head_lo, head_n) {
					p.fail = hook.walk_result(u64(expr_lo), hook.WALK_NO_MEMORY)
					return NIL, false, false
				}
			}
			p.pos = expr_lo + 1
			if !parse_tuple_body(p, aid, expr_lo, parent_depth + 1, VALIDATE) {
				return NIL, false, false
			}
			if fast_eol(p.src, p.pos, stop_at_nl) {
				return aid, true, true
			}
			if !has_expr_continuation(p.src, p.pos, stop_at_nl) {
				return aid, false, true
			}
			restore_tree_mark(&p.tree, parent_id, mark)
			p.pos = expr_lo
		}
		nid, pok := parse_plain_expr(p, parent_id, has_key, key, parent_depth, stop_at_nl, head_lo, head_n, VALIDATE)
		return nid, false, pok
	}

	// 6. Object literal `{ ... }` (unless `{for ...}` or followed by continuation).
	if c == '{' {
		if !looks_like_for_expr(p.src, expr_lo + 1) {
			mark := save_tree_mark(&p.tree, parent_id)
			tok := tape.Token{lo = u64(expr_lo), kind = .Object, spelling = STYLE_LITERAL}
			oid: u32
			ref: Tree_Refusal
			if has_key {
				oid, ref = insert_member(&p.tree, parent_id, key, tok, .Object)
			} else {
				oid, ref = insert_element(&p.tree, parent_id, tok, .Object)
			}
			if ref != .None {
				return NIL, false, fail_tree(p, int(key.lo if has_key else u64(expr_lo)), ref)
			}
			when !VALIDATE {
				if head_n != 0 && !attach_heads(&p.tree, oid, head_lo, head_n) {
					p.fail = hook.walk_result(u64(expr_lo), hook.WALK_NO_MEMORY)
					return NIL, false, false
				}
			}
			p.pos = expr_lo + 1
			if !parse_object_body(p, oid, expr_lo, parent_depth + 1, VALIDATE) {
				return NIL, false, false
			}
			if fast_eol(p.src, p.pos, stop_at_nl) {
				return oid, true, true
			}
			if !has_expr_continuation(p.src, p.pos, stop_at_nl) {
				return oid, false, true
			}
			restore_tree_mark(&p.tree, parent_id, mark)
			p.pos = expr_lo
		}
		nid, pok := parse_plain_expr(p, parent_id, has_key, key, parent_depth, stop_at_nl, head_lo, head_n, VALIDATE)
		return nid, false, pok
	}

	// 7. Symbolic HCL2 expression -> `.Plain` zero-copy slice into `src`.
	nid, pok := parse_plain_expr(p, parent_id, has_key, key, parent_depth, stop_at_nl, head_lo, head_n, VALIDATE)
	return nid, false, pok
}

@(private = "file")
parse_plain_expr :: proc(
	p: ^Parser,
	parent_id: u32,
	has_key: bool,
	key: Key_Span,
	depth: int,
	stop_at_nl: bool,
	head_lo, head_n: u32,
	$VALIDATE: bool,
) -> (id: u32, ok: bool) #no_bounds_check {
	expr_lo := p.pos
	expr_end, eok := scan_expr(p, depth, stop_at_nl)
	if !eok {
		return NIL, false
	}
	trimmed_hi := config.trim_right_hws(p.src, expr_lo, expr_end)
	raw := p.src[expr_lo:trimmed_hi]
	sp := tape.SPELLING_ASCII if kernel.ascii_prefix(raw) == len(raw) else u16(0)
	tok := tape.Token{lo = u64(expr_lo), n = u32(trimmed_hi - expr_lo), kind = .Plain, spelling = sp}
	nid: u32
	ref: Tree_Refusal
	if has_key {
		nid, ref = insert_member(&p.tree, parent_id, key, tok, .Scalar)
	} else {
		nid, ref = insert_element(&p.tree, parent_id, tok, .Scalar)
	}
	if ref != .None {
		return NIL, fail_tree(p, int(key.lo if has_key else u64(expr_lo)), ref)
	}
	when !VALIDATE {
		if head_n != 0 && !attach_heads(&p.tree, nid, head_lo, head_n) {
			p.fail = hook.walk_result(u64(expr_lo), hook.WALK_NO_MEMORY)
			return NIL, false
		}
	} else {
		_, _ = head_lo, head_n
	}
	return nid, true
}

// Parses tuple elements after `[` up to matching `]`.
@(private = "file")
parse_tuple_body :: proc(p: ^Parser, arr_id: u32, open_at: int, depth: int, $VALIDATE: bool) -> bool #no_bounds_check {
	n := len(p.src)
	carry_lo, carry_n: u32
	for {
		c_lo, c_n, wok := skip_ws_and_comments(p, !VALIDATE)
		if !wok {
			return false
		}
		when !VALIDATE {
			if carry_n != 0 {
				c_lo = carry_lo
				c_n += carry_n
				carry_lo, carry_n = 0, 0
			}
		} else {
			_, _ = carry_lo, carry_n
		}
		if p.pos >= n {
			p.fail = bad(open_at, .Truncated, .Expected_Close)
			return false
		}
		if p.src[p.pos] == ']' {
			when !VALIDATE {
				if c_n != 0 && !attach_foots(&p.tree, arr_id, c_lo, c_n) {
					p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
					return false
				}
			}
			p.tree.nodes[arr_id].value.n = u32(p.pos - open_at)
			p.pos += 1
			return true
		}
		eid, _, vok := parse_value(p, arr_id, false, {}, depth, false, c_lo, c_n, VALIDATE)
		if !vok {
			return false
		}
		p.pos = config.skip_hws(p.src, p.pos, n)
		ic: Comment
		if p.pos + 1 < n && p.src[p.pos] == '/' && p.src[p.pos + 1] == '*' {
			bc, bok := scan_block_comment(p)
			if !bok {
				return false
			}
			ic = bc
			p.pos = config.skip_hws(p.src, p.pos, n)
		}
		// Optional comma before inline comment or closing `]`.
		saw_comma := false
		if p.pos < n && p.src[p.pos] == ',' {
			saw_comma = true
			p.pos += 1
		}
		ic2, cok := scan_trailing_inline_comment(p)
		if !cok {
			return false
		}
		if ic.n == 0 {
			ic = ic2
		}
		when !VALIDATE {
			if ic.n != 0 && !attach_inline(&p.tree, eid, ic) {
				p.fail = hook.walk_result(ic.lo, hook.WALK_NO_MEMORY)
				return false
			}
		} else {
			_ = eid
		}
		if saw_comma {
			continue
		}
		// Without comma on same line, skip whitespace/comments and require `,` or `]`.
		f_lo, f_n, wok2 := skip_ws_and_comments(p, !VALIDATE)
		if !wok2 {
			return false
		}
		if p.pos >= n {
			p.fail = bad(open_at, .Truncated, .Expected_Close)
			return false
		}
		if p.src[p.pos] == ',' {
			when !VALIDATE {
				carry_lo, carry_n = f_lo, f_n
			} else {
				_, _ = f_lo, f_n
			}
			p.pos += 1
			continue
		}
		if p.src[p.pos] == ']' {
			when !VALIDATE {
				if f_n != 0 && !attach_foots(&p.tree, arr_id, f_lo, f_n) {
					p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
					return false
				}
			} else {
				_, _ = f_lo, f_n
			}
			p.tree.nodes[arr_id].value.n = u32(p.pos - open_at)
			p.pos += 1
			return true
		}
		p.fail = bad(p.pos, .Bad_Char, .Expected_Comma)
		return false
	}
}

// Parses object entries after `{` up to matching `}`.
@(private = "file")
parse_object_body :: proc(p: ^Parser, obj_id: u32, open_at: int, depth: int, $VALIDATE: bool) -> bool #no_bounds_check {
	n := len(p.src)
	for {
		c_lo, c_n, wok := skip_ws_and_comments(p, !VALIDATE)
		if !wok {
			return false
		}
		if p.pos >= n {
			p.fail = bad(open_at, .Truncated, .Expected_Close)
			return false
		}
		if p.src[p.pos] == '}' {
			when !VALIDATE {
				if c_n != 0 && !attach_foots(&p.tree, obj_id, c_lo, c_n) {
					p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
					return false
				}
			}
			p.tree.nodes[obj_id].value.n = u32(p.pos - open_at)
			p.pos += 1
			return true
		}
		k, kok := scan_object_key(p, depth)
		if !kok {
			return false
		}
		if !skip_hws_comments(p, false) {
			return false
		}
		if p.pos >= n || (p.src[p.pos] != '=' && p.src[p.pos] != ':') {
			p.fail = bad(p.pos, .Bad_Char, .Expected_Separator)
			return false
		}
		if p.src[p.pos] == '=' && p.pos + 1 < n && (p.src[p.pos + 1] == '=' || p.src[p.pos + 1] == '>') {
			p.fail = bad(p.pos, .Bad_Char, .Expected_Separator)
			return false
		}
		p.pos += 1
		if _, _, wok2 := skip_ws_and_comments(p, false); !wok2 {
			return false
		}
		vid, fast_done, vok := parse_value(p, obj_id, true, k, depth, true, c_lo, c_n, VALIDATE)
		if !vok {
			return false
		}
		if fast_done {
			p.pos += 1
			continue
		}
		p.pos = config.skip_hws(p.src, p.pos, n)
		ic: Comment
		if p.pos + 1 < n && p.src[p.pos] == '/' && p.src[p.pos + 1] == '*' {
			bc, bok := scan_block_comment(p)
			if !bok {
				return false
			}
			ic = bc
			p.pos = config.skip_hws(p.src, p.pos, n)
		}
		saw_comma := false
		if p.pos < n && p.src[p.pos] == ',' {
			saw_comma = true
			p.pos += 1
		}
		ic2, cok := scan_trailing_inline_comment(p)
		if !cok {
			return false
		}
		if ic.n == 0 {
			ic = ic2
		}
		when !VALIDATE {
			if ic.n != 0 && !attach_inline(&p.tree, vid, ic) {
				p.fail = hook.walk_result(ic.lo, hook.WALK_NO_MEMORY)
				return false
			}
		} else {
			_ = vid
		}
		if saw_comma {
			continue
		}
		if !skip_hws_comments(p, false) {
			return false
		}
		if p.pos >= n {
			p.fail = bad(open_at, .Truncated, .Expected_Close)
			return false
		}
		if is_line_break(p.src, p.pos) {
			p.pos = step_line_break(p.src, p.pos)
			continue
		}
		if p.src[p.pos] == '}' {
			p.tree.nodes[obj_id].value.n = u32(p.pos - open_at)
			p.pos += 1
			return true
		}
		p.fail = bad(p.pos, .Bad_Char, .Expected_Comma)
		return false
	}
}

// Parses an HCL2 body (root file when `is_root`, or block `{ ... }` body when `!is_root`).
@(private = "file")
parse_body :: proc(p: ^Parser, body_id: u32, is_root: bool, open_blocks: u32, $VALIDATE: bool) -> bool #no_bounds_check {
	n := len(p.src)
	body_depth := int(p.tree.nodes[body_id].depth)
	open_at := int(p.tree.nodes[body_id].value.lo)

	for {
		// Fast-skip common ASCII whitespace (`' '`, `'\t'`, `'\n'`); only call comment scanner on `#`, `/`, or `\r`.
		for p.pos < n && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t' || p.src[p.pos] == '\n') {
			p.pos += 1
		}
		c_lo, c_n: u32
		if p.pos < n {
			ch := p.src[p.pos]
			if ch == '#' || ch == '/' || ch == '\r' {
				wok: bool
				c_lo, c_n, wok = skip_ws_and_comments(p, !VALIDATE)
				if !wok {
					return false
				}
			}
		}
		if p.pos >= n {
			if !is_root {
				p.fail = bad(open_at, .Truncated, .Unterminated_Block)
				return false
			}
			when !VALIDATE {
				if c_n != 0 && !attach_foots(&p.tree, body_id, c_lo, c_n) {
					p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
					return false
				}
			}
			return true
		}
		if p.src[p.pos] == '}' {
			if is_root {
				p.fail = bad(p.pos, .Bad_Char, .Unexpected_Close)
				return false
			}
			when !VALIDATE {
				if c_n != 0 && !attach_foots(&p.tree, body_id, c_lo, c_n) {
					p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
					return false
				}
			}
			p.tree.nodes[body_id].value.n = u32(p.pos - open_at)
			p.pos += 1
			return true
		}

		// Statement starts with an identifier (either attribute name or block type).
		name_at := p.pos
		name_k, found := scan_ident(p)
		if !found {
			if p.fail == 0 {
				p.fail = bad(name_at, .Bad_Char, .Expected_Ident)
			}
			return false
		}
		for p.pos < n && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t') {
			p.pos += 1
		}
		if p.pos + 1 < n && p.src[p.pos] == '/' && p.src[p.pos + 1] == '*' {
			if !skip_hws_comments(p, false) {
				return false
			}
		}
		if p.pos >= n {
			p.fail = bad(p.pos, .Truncated, .Expected_Equals)
			return false
		}

		// Attribute: `ident = expr`
		if p.src[p.pos] == '=' {
			if p.pos + 1 < n && (p.src[p.pos + 1] == '=' || p.src[p.pos + 1] == '>') {
				p.fail = bad(p.pos, .Bad_Char, .Expected_Equals)
				return false
			}
			p.pos += 1
			for p.pos < n && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t') {
				p.pos += 1
			}
			if p.pos + 1 < n && p.src[p.pos] == '/' && p.src[p.pos + 1] == '*' {
				if !skip_hws_comments(p, false) {
					return false
				}
			}
			if p.pos >= n || is_line_break(p.src, p.pos) {
				p.fail = bad(p.pos, .Truncated if p.pos >= n else .Bad_Char, .Expected_Value)
				return false
			}
			vid, fast_done, vok := parse_value(p, body_id, true, name_k, body_depth, true, c_lo, c_n, VALIDATE)
			if !vok {
				return false
			}
			if fast_done {
				p.pos += 1
				continue
			}
			ic, cok := scan_trailing_inline_comment(p)
			if !cok {
				return false
			}
			when !VALIDATE {
				if ic.n != 0 && !attach_inline(&p.tree, vid, ic) {
					p.fail = hook.walk_result(ic.lo, hook.WALK_NO_MEMORY)
					return false
				}
			} else {
				_, _ = vid, ic
			}
			if !skip_hws_comments(p, false) {
				return false
			}
			if p.pos >= n {
				continue
			}
			if is_line_break(p.src, p.pos) {
				p.pos = step_line_break(p.src, p.pos)
				continue
			}
			if !is_root && p.src[p.pos] == '}' {
				// Single-line block `block { a = 1 }`: leave `}` for the loop head to close the block.
				continue
			}
			p.fail = bad(p.pos, .Bad_Char, .Expected_Line_End)
			return false
		}

		// Block: `type [label1 [label2 ...]] { body }`
		// Enforce `depth` budget BEFORE collecting each label to prevent unbounded label allocation DoS!
		if u64(body_depth) + 1 > p.tree.max_depth {
			p.fail = hook.walk_result(u64(name_at), hook.WALK_TOO_DEEP)
			return false
		}
		inline_labels: [4]Key_Span = ---
		label_cnt := 0
		using_dyn := false
		for p.pos < n && p.src[p.pos] != '{' {
			if is_line_break(p.src, p.pos) {
				p.fail = bad(p.pos, .Bad_Char, .Expected_Equals)
				return false
			}
			next_cnt := len(p.labels) + 1 if using_dyn else label_cnt + 1
			if u64(body_depth) + 1 + u64(next_cnt) > p.tree.max_depth {
				p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
				return false
			}
			lbl: Key_Span
			if p.src[p.pos] == '"' {
				tok, sok := scan_quoted_string(p, body_depth + 1)
				if !sok {
					return false
				}
				lbl = {lo = tok.lo, n = tok.n, spelling = tok.spelling}
			} else if ik, ik_found := scan_ident(p); ik_found {
				lbl = ik
			} else {
				if p.fail == 0 {
					p.fail = bad(p.pos, .Bad_Char, .Expected_Equals)
				}
				return false
			}
			if !using_dyn {
				if label_cnt < len(inline_labels) {
					inline_labels[label_cnt] = lbl
					label_cnt += 1
				} else {
					clear(&p.labels)
					if cnt, err := append(&p.labels, ..inline_labels[:]); err != nil || cnt == 0 {
						p.fail = hook.walk_result(lbl.lo, hook.WALK_NO_MEMORY)
						return false
					}
					if cnt, err := append(&p.labels, lbl); err != nil || cnt == 0 {
						p.fail = hook.walk_result(lbl.lo, hook.WALK_NO_MEMORY)
						return false
					}
					using_dyn = true
				}
			} else {
				if cnt, err := append(&p.labels, lbl); err != nil || cnt == 0 {
					p.fail = hook.walk_result(lbl.lo, hook.WALK_NO_MEMORY)
					return false
				}
			}
			for p.pos < n && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t') {
				p.pos += 1
			}
			if p.pos + 1 < n && p.src[p.pos] == '/' && p.src[p.pos + 1] == '*' {
				if !skip_hws_comments(p, false) {
					return false
				}
			}
		}
		if p.pos >= n || p.src[p.pos] != '{' {
			p.fail = bad(p.pos, .Truncated if p.pos >= n else .Bad_Char, .Expected_Equals)
			return false
		}
		brace_lo := p.pos
		p.pos += 1 // consume `{`

		labels_slice := p.labels[:] if using_dyn else inline_labels[:label_cnt]
		bid, bref := insert_block(&p.tree, body_id, name_k, labels_slice, u64(brace_lo))
		if bref != .None {
			return fail_tree(p, name_at, bref)
		}
		when !VALIDATE {
			if c_n != 0 && !attach_heads(&p.tree, bid, c_lo, c_n) {
				p.fail = hook.walk_result(u64(name_at), hook.WALK_NO_MEMORY)
				return false
			}
		}
		when VALIDATE {
			mark_nodes := len(p.tree.nodes)
			mark_indexed := p.tree.indexed
		}
		child_open := open_blocks + 1
		if !parse_body(p, bid, false, child_open, VALIDATE) {
			return false
		}
		when VALIDATE {
			// Reclaim completed closed block body's children from `p.tree.nodes` when `t.index` did not grow,
			// no node budget is active, and future array-promotion depth bumps on `bid` and all enclosing open blocks
			// (`child_open` total) cannot exceed `max_depth`.
			if p.tree.max_nodes == 0 && p.tree.indexed == mark_indexed && u64(p.tree.deepest) + u64(child_open) <= p.tree.max_depth {
				(^runtime.Raw_Dynamic_Array)(&p.tree.nodes).len = mark_nodes
				bn := &p.tree.nodes[bid]
				bn.first = NIL
				bn.last = NIL
				bn.count = 0
				bn.bloom = 0
			}
		}

		// Fast EOL shortcut after block's closing `}`.
		if p.pos < n && p.src[p.pos] == '\n' {
			p.pos += 1
			continue
		}
		// Trailing inline comment and end-of-line after block's closing `}`.
		ic, cok := scan_trailing_inline_comment(p)
		if !cok {
			return false
		}
		when !VALIDATE {
			if ic.n != 0 && !attach_inline(&p.tree, bid, ic) {
				p.fail = hook.walk_result(ic.lo, hook.WALK_NO_MEMORY)
				return false
			}
		} else {
			_ = ic
		}
		if !skip_hws_comments(p, false) {
			return false
		}
		if p.pos >= n {
			continue
		}
		if is_line_break(p.src, p.pos) {
			p.pos = step_line_break(p.src, p.pos)
			continue
		}
		if !is_root && p.src[p.pos] == '}' {
			continue
		}
		p.fail = bad(p.pos, .Bad_Char, .Expected_Line_End)
		return false
	}
}
