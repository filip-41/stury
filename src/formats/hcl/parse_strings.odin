package hcl

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// HCL2 quoted strings, `${...}`/`%{...}` template interpolation spans, `<<`/`<<-` heredocs,
// and numeric literals. Uses an explicit `config.Frame_Stack` so arbitrarily nested templates
// never overflow the native call stack.

@(private = "file")
INLINE_STRING_FRAMES :: 32

@(private = "file")
String_Frame_Kind :: enum u8 {
	Quoted,
	Template,
	Heredoc,
}

@(private = "file")
String_Frame :: struct {
	kind:         String_Frame_Kind,
	has_decode:   bool,
	has_template: bool,
	is_ascii:     bool,
	indented:     bool,
	start:        int,
	body_lo:      int,
	line_hi:      int,
	cur:          int,
	brace_depth:  int,
	depth:        int,
	orig_len:     int, // saved `len(p.src)` while scanning template braces inside a heredoc body
}

@(private = "file")
note_comment_ascii :: #force_inline proc "contextless" (p: ^Parser, cm: Comment, ascii: ^bool) #no_bounds_check {
	if ascii^ {
		sl := p.src[cm.lo:][:cm.n]
		if kernel.ascii_prefix(sl) != len(sl) {
			ascii^ = false
		}
	}
}

@(private = "file")
step_non_ascii :: #force_inline proc "contextless" (p: ^Parser, is_ascii: ^bool) -> bool #no_bounds_check {
	n := len(p.src)
	base := raw_data(p.src)
	q, step := kernel.utf8_step(base[p.pos:], base[n:])
	switch step {
	case .Ok:
		p.pos = intrinsics.ptr_sub(q, base)
		is_ascii^ = false
		return true
	case .Truncated:
		p.fail = hook.bad(p.pos, .Truncated, Detail.Cut_Utf8)
		return false
	case .Ill:
		p.fail = hook.bad(p.pos, .Bad_Char, Detail.Invalid_Utf8)
		return false
	}
	return false
}

// Scans a double-quoted string `"..."`, heredoc `<<...`, or `${...}`/`%{...}` template iteratively.
// When `quoted_resume_at > 0`, the caller (`scan_quoted_string`) already ran `clean_hcl_quoted_ascii`
// starting at `p.pos + 1` and stopped at `quoted_resume_at`.
@(private = "file")
scan_string_or_heredoc :: proc(p: ^Parser, depth: int, initial_kind: String_Frame_Kind, quoted_resume_at := 0) -> (tok: tape.Token, ok: bool) #no_bounds_check {
	max_tpl_depth := min(p.tree.max_depth, u64(config.TEMPLATE_STACK_CAP))
	frames_buf: [INLINE_STRING_FRAMES]String_Frame = ---
	fs := config.frame_stack_inline(frames_buf[:], p.tree.allocator)
	defer config.frame_stack_destroy(&fs)

	push_tpl :: #force_inline proc(p: ^Parser, fs: ^config.Frame_Stack(String_Frame), start, depth: int, max_tpl_depth: u64, orig_len := 0) -> bool {
		if u64(depth) > max_tpl_depth {
			p.fail = hook.walk_result(u64(start), hook.WALK_TOO_DEEP)
			return false
		}
		if !config.frame_push(fs, String_Frame{kind = .Template, is_ascii = true, start = start, brace_depth = 1, depth = depth, orig_len = orig_len}) {
			p.fail = hook.walk_result(u64(start), hook.WALK_NO_MEMORY)
			return false
		}
		return true
	}

	push_quoted :: proc(p: ^Parser, fs: ^config.Frame_Stack(String_Frame), depth: int) -> (done_tok: tape.Token, fast: bool, ok: bool) #no_bounds_check {
		n := len(p.src)
		quote_lo := p.pos
		body_lo := quote_lo + 1
		p.pos = body_lo
		if p.pos < n {
			p.pos += config.clean_hcl_quoted_ascii(p.src[p.pos:])
			if intrinsics.expect(p.pos < n && p.src[p.pos] == '"', true) {
				body_len := p.pos - body_lo
				p.pos += 1
				sp := tape.SPELLING_QUOTED | tape.text_style_bits(.Double) | tape.SPELLING_ASCII | SPELLING_CLEAN_QUOTED
				return {lo = u64(body_lo), n = u32(body_len), kind = .String, spelling = sp}, true, true
			}
		}
		if !config.frame_push(fs, String_Frame{kind = .Quoted, is_ascii = true, start = quote_lo, body_lo = body_lo, depth = depth}) {
			p.fail = hook.walk_result(u64(quote_lo), hook.WALK_NO_MEMORY)
			return {}, false, false
		}
		return {}, false, true
	}

	push_heredoc :: proc(p: ^Parser, fs: ^config.Frame_Stack(String_Frame), depth: int) -> bool #no_bounds_check {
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
				p.fail = hook.bad(start, .Bad_Char, Detail.Bad_Heredoc)
			}
			return false
		}
		marker := p.src[mk.lo:][:mk.n]
		if !is_line_break(p.src, p.pos) {
			p.fail = hook.bad(p.pos, .Bad_Char, Detail.Bad_Heredoc)
			return false
		}
		p.pos = config.step_eol(p.src, p.pos, false)
		body_lo := p.pos
		for {
			if p.pos >= n {
				p.fail = hook.bad(start, .Truncated, Detail.Unterminated_Heredoc)
				return false
			}
			line_lo := p.pos
			for p.pos < n {
				end, bad_at, trunc, _, cok := config.scan_comment_line(p.src, p.pos, false)
				if !cok {
					p.fail = hook.bad(bad_at, .Truncated if trunc else .Bad_Char, Detail.Cut_Utf8 if trunc else Detail.Invalid_Utf8)
					return false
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
			trim_hi := line_hi
			if indented {
				for chk < trim_hi && config.is_hws(p.src[chk]) {
					chk += 1
				}
			}
			// `G270-F05`: trim trailing horizontal whitespace before comparing marker,
			// and require a line break after the closing marker line.
			for trim_hi > chk && config.is_hws(p.src[trim_hi - 1]) {
				trim_hi -= 1
			}
			if trim_hi - chk == len(marker) && string(p.src[chk:trim_hi]) == string(marker) {
				if !is_line_break(p.src, line_hi) {
					p.fail = hook.bad(start, .Truncated, Detail.Unterminated_Heredoc)
					return false
				}
				if !config.frame_push(fs, String_Frame{
					kind     = .Heredoc,
					indented = indented,
					start    = start,
					body_lo  = line_lo, // store body_lo as heredoc end limit for template scanning
					line_hi  = line_hi,
					cur      = body_lo,
					depth    = depth,
					orig_len = n,
				}) {
					p.fail = hook.walk_result(u64(start), hook.WALK_NO_MEMORY)
					return false
				}
				return true
			}
			if !is_line_break(p.src, p.pos) {
				p.fail = hook.bad(start, .Truncated, Detail.Unterminated_Heredoc)
				return false
			}
			p.pos = config.step_eol(p.src, p.pos, false)
		}
	}

	orig_src := p.src
	defer p.src = orig_src

	if initial_kind == .Quoted {
		if quoted_resume_at > 0 {
			quote_lo := p.pos
			p.pos = quoted_resume_at
			if !config.frame_push(&fs, String_Frame{kind = .Quoted, is_ascii = true, start = quote_lo, body_lo = quote_lo + 1, depth = depth}) {
				p.fail = hook.walk_result(u64(quote_lo), hook.WALK_NO_MEMORY)
				return {}, false
			}
		} else {
			dt, fast, pok := push_quoted(p, &fs, depth)
			if !pok { return {}, false }
			if fast { return dt, true }
		}
	} else if !push_heredoc(p, &fs, depth) {
		return {}, false
	}

	for fs.len > 0 {
		f := &fs.data[fs.len - 1]
		switch f.kind {
		case .Quoted:
			n := len(p.src)
			if p.pos >= n {
				p.fail = hook.bad(f.start, .Truncated, Detail.Open_String)
				return {}, false
			}
			c := p.src[p.pos]
			switch c {
			case '"':
				body_len := p.pos - f.body_lo
				p.pos += 1
				sp := tape.SPELLING_QUOTED | tape.text_style_bits(.Double)
				if f.has_decode {
					sp |= tape.SPELLING_DECODE
				} else if f.is_ascii {
					sp |= tape.SPELLING_ASCII
				}
				if f.has_template {
					sp |= tape.SPELLING_TEMPLATE
				}
				res := tape.Token{lo = u64(f.body_lo), n = u32(body_len), kind = .String, spelling = sp}
				fs.len -= 1
				if fs.len == 0 {
					return res, true
				}
				parent := &fs.data[fs.len - 1]
				if parent.kind == .Quoted {
					parent.has_template = true
				}
				if (parent.kind == .Template || parent.kind == .Quoted) && (res.spelling & tape.SPELLING_ASCII) == 0 {
					parent.is_ascii = false
				}
				continue
			case '\\':
				r, step := config.decode_escape(raw_data(p.src)[p.pos:], n - p.pos, .Hcl)
				if step == 0 {
					p.fail = hook.bad(p.pos, .Bad_Escape, Detail.Bad_Escape)
					return {}, false
				}
				f.has_decode = true
				if r >= 0x80 { f.is_ascii = false }
				p.pos += step
			case '$', '%':
				if p.pos + 2 < n && p.src[p.pos + 1] == c && p.src[p.pos + 2] == '{' {
					f.has_decode = true
					p.pos += 3
				} else if p.pos + 1 < n && p.src[p.pos + 1] == '{' {
					tpl_start := p.pos
					p.pos += 2
					f.has_template = true
					if !push_tpl(p, &fs, tpl_start, f.depth + 1, max_tpl_depth) { return {}, false }
					continue
				} else {
					p.pos += 1
				}
			case '\n', '\r':
				p.fail = hook.bad(p.pos, .Bad_Char, Detail.Line_End_In_String)
				return {}, false
			case '\t', 0x7F:
				p.pos += 1
			case 0x00 ..< 0x09, 0x0B ..< 0x0D, 0x0E ..< 0x20:
				p.fail = hook.bad(p.pos, .Bad_Char, Detail.Control_Char)
				return {}, false
			case:
				if c >= 0x80 {
					if !step_non_ascii(p, &f.is_ascii) { return {}, false }
				} else {
					p.pos += 1
				}
			}
			if p.pos < n {
				p.pos += config.clean_hcl_quoted_ascii(p.src[p.pos:])
			}

		case .Template:
			n := len(p.src)
			if p.pos >= n {
				p.fail = hook.bad(f.start, .Truncated, Detail.Unterminated_Template)
				return {}, false
			}
			c := p.src[p.pos]
			switch c {
			case '{':
				f.brace_depth += 1
				if u64(f.depth + f.brace_depth - 1) > max_tpl_depth {
					p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
					return {}, false
				}
				p.pos += 1
			case '}':
				f.brace_depth -= 1
				p.pos += 1
				if f.brace_depth == 0 {
					t_ascii, orig_len := f.is_ascii, f.orig_len
					fs.len -= 1
					if orig_len > 0 { p.src = orig_src[:orig_len] }
					if fs.len > 0 {
						parent := &fs.data[fs.len - 1]
						if parent.kind == .Heredoc {
							parent.cur = p.pos
						} else if !t_ascii {
							parent.is_ascii = false
						}
					}
				}
			case '"':
				dt, fast, pok := push_quoted(p, &fs, f.depth + f.brace_depth)
				if !pok { return {}, false }
				if fast && (dt.spelling & tape.SPELLING_ASCII) == 0 {
					f.is_ascii = false
				}
			case '#', '/':
				cm: Comment
				cok: bool
				if c == '#' {
					cm, cok = scan_line_comment(p, 1)
				} else if p.pos + 1 < n && p.src[p.pos + 1] == '/' {
					cm, cok = scan_line_comment(p, 2)
				} else if p.pos + 1 < n && p.src[p.pos + 1] == '*' {
					cm, cok = scan_block_comment(p)
				} else {
					p.pos += 1
					continue
				}
				if !cok { return {}, false }
				note_comment_ascii(p, cm, &f.is_ascii)
			case '<':
				if p.pos + 1 < n && p.src[p.pos + 1] == '<' {
					if !push_heredoc(p, &fs, f.depth + f.brace_depth) { return {}, false }
					continue
				}
				p.pos += 1
			case:
				if c >= 0x80 {
					if !step_non_ascii(p, &f.is_ascii) { return {}, false }
				} else {
					p.pos += 1
				}
			}

		case .Heredoc:
			body_end := f.body_lo
			cur := f.cur
			found_tpl := false
			for cur < body_end {
				ch := p.src[cur]
				if ch == '$' || ch == '%' {
					if cur + 2 < body_end && p.src[cur + 1] == ch && p.src[cur + 2] == '{' {
						cur += 3
						continue
					}
					if cur + 1 < body_end && p.src[cur + 1] == '{' {
						f.has_template = true
						f.cur = cur + 2
						saved_len := len(p.src)
						p.src = orig_src[:body_end]
						p.pos = cur + 2
						if !push_tpl(p, &fs, cur, f.depth + 1, max_tpl_depth, saved_len) { return {}, false }
						found_tpl = true
						break
					}
				}
				cur += 1
			}
			if found_tpl {
				continue
			}
			p.pos = f.line_hi
			sp := tape.SPELLING_DECODE | tape.text_style_bits(.Literal) | (SPELLING_HEREDOC_INDENT if f.indented else SPELLING_HEREDOC)
			if f.has_template {
				sp |= tape.SPELLING_TEMPLATE
			}
			res := tape.Token{lo = u64(f.start), n = u32(f.line_hi - f.start), kind = .String, spelling = sp}
			fs.len -= 1
			if fs.len == 0 {
				return res, true
			}
			parent := &fs.data[fs.len - 1]
			if parent.kind == .Template && parent.is_ascii {
				sl := orig_src[res.lo:][:res.n]
				if kernel.ascii_prefix(sl) != len(sl) {
					parent.is_ascii = false
				}
			}
		}
	}
	return {}, false
}

@(private)
scan_quoted_string :: #force_inline proc(p: ^Parser, depth: int) -> (tok: tape.Token, ok: bool) #no_bounds_check {
	n := len(p.src)
	quote_lo := p.pos
	resume_at := quote_lo + 1
	if resume_at < n {
		end := resume_at + config.clean_hcl_quoted_ascii(p.src[resume_at:])
		if intrinsics.expect(end < n && p.src[end] == '"', true) {
			p.pos = end + 1
			sp := tape.SPELLING_QUOTED | tape.text_style_bits(.Double) | tape.SPELLING_ASCII | SPELLING_CLEAN_QUOTED
			return {lo = u64(resume_at), n = u32(end - resume_at), kind = .String, spelling = sp}, true
		}
		resume_at = end
	}
	return scan_string_or_heredoc(p, depth, .Quoted, resume_at)
}

@(private)
scan_heredoc :: #force_inline proc(p: ^Parser, depth: int) -> (tok: tape.Token, ok: bool) {
	return scan_string_or_heredoc(p, depth, .Heredoc)
}

// Scans a numeric literal starting at `p.pos` (optional leading `-` followed immediately by digit).
// Returns `ok = false` without setting `p.fail` if `p.pos` does not start a number;
// sets `p.fail` on malformed numbers (`1e`, `123abc`). Allows leading zeros (`G270-F04`)
// and leaves `.` alone when not followed by a digit (`G270-F03`: `f(1...)`, `1.foo`, `1.5e3.foo`).
@(private)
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
	cur = intrinsics.ptr_sub(spell.digit_end(base[cur:], end_ptr), base)
	int_digits := u64(cur - int_start)
	frac_digits: u64
	if cur + 1 < n && p.src[cur] == '.' && p.src[cur + 1] >= '0' && p.src[cur + 1] <= '9' {
		cur += 1
		frac_start := cur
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
			p.fail = hook.bad(start, .Bad_Number, Detail.Bad_Number)
			return {}, false
		}
		cur = intrinsics.ptr_sub(spell.digit_end(base[cur:], end_ptr), base)
	}
	// Reject numeric literal immediately glued to identifier characters (e.g. `123abc`, `0x10`)
	// or a bare trailing dot not starting `...` or traversal (`.ident`/`.utf8`/`.*`).
	if cur < n {
		ch := p.src[cur]
		if ch >= 0x80 || IDENT_START[ch] {
			p.fail = hook.bad(start, .Bad_Number, Detail.Bad_Number)
			return {}, false
		}
		if ch == '.' {
			is_ellipsis := cur + 2 < n && p.src[cur + 1] == '.' && p.src[cur + 2] == '.'
			is_trav := cur + 1 < n && (p.src[cur + 1] >= 0x80 || IDENT_START[p.src[cur + 1]] || p.src[cur + 1] == '*')
			if !is_ellipsis && !is_trav {
				p.fail = hook.bad(start, .Bad_Number, Detail.Bad_Number)
				return {}, false
			}
		}
	}
	p.pos = cur
	// Leading-zero literals (e.g. `08`, `-007`) are valid in HCL2 but not RFC 8259 JSON;
	// non-zero NUMBER_KIND forces `write.number_text` through `hcl_number` normalization.
	leading_zero := int_digits > 1 && p.src[int_start] == '0'
	spelling := tape.number_spelling(1 if leading_zero else 0, int_digits, frac_digits) | (tape.NUMBER_EXP if has_exp else 0)
	return {lo = u64(start), n = u32(cur - start), kind = .Number, spelling = spelling}, true
}
