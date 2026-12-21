package hcl

import "base:intrinsics"
import "base:runtime"
import "core:unicode"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// HCL2 expression lookahead and iterative expression validator (`skip_ign_raw`, `scan_ident_end`,
// `has_expr_continuation`, `looks_like_for_expr`, `scan_expr`, `scan_object_separator`, `scan_object_key`).

// Skips ASCII whitespace and `#` / `//` / `/* */` comments without allocating or collecting.
// Returns `ok = false` only on an unterminated `/*` block comment.
@(private)
skip_ign_raw :: proc "contextless" (src: []u8, pos: int) -> (next: int, crossed_nl: bool, ok: bool) #no_bounds_check {
	n := len(src)
	p := pos
	for p < n {
		c := src[p]
		if c == ' ' || c == '\t' {
			p += 1
			continue
		}
		if c == '\n' {
			crossed_nl = true
			p += 1
			continue
		}
		if c == '\r' && p + 1 < n && src[p + 1] == '\n' {
			crossed_nl = true
			p += 2
			continue
		}
		if c == '#' {
			for p < n && src[p] != '\n' {
				p += 1
			}
			continue
		}
		if c == '/' && p + 1 < n && src[p + 1] == '/' {
			p += 2
			for p < n && src[p] != '\n' {
				p += 1
			}
			continue
		}
		if c == '/' && p + 1 < n && src[p + 1] == '*' {
			p += 2
			for p + 1 < n && !(src[p] == '*' && src[p + 1] == '/') {
				if src[p] == '\n' {
					crossed_nl = true
				}
				p += 1
			}
			if p + 1 < n {
				p += 2
				continue
			}
			return n, crossed_nl, false
		}
		break
	}
	return p, crossed_nl, true
}

// Returns the byte offset just past the HCL2 identifier starting at `pos` (or `pos` if none).
@(private)
scan_ident_end :: proc "contextless" (src: []u8, pos: int) -> int #no_bounds_check {
	n := len(src)
	if pos >= n {
		return pos
	}
	p := pos
	if intrinsics.expect(src[p] < 0x80, true) {
		if !IDENT_START[src[p]] {
			return pos
		}
		p += 1
		for p < n && IDENT_CONT[src[p]] {
			p += 1
		}
		if intrinsics.expect(p < n && src[p] >= 0x80, false) {
			return scan_ident_end_utf8(src, p)
		}
		return p
	}
	return scan_ident_end_utf8_start(src, pos)
}

@(private = "file", cold)
scan_ident_end_utf8_start :: #force_no_inline proc "contextless" (src: []u8, pos: int) -> int #no_bounds_check {
	context = runtime.default_context()
	r, rn := utf8.decode_rune(src[pos:])
	if rn <= 0 || r == utf8.RUNE_ERROR || !unicode.is_letter(r) {
		return pos
	}
	return scan_ident_end_utf8(src, pos + rn)
}

@(private = "file", cold)
scan_ident_end_utf8 :: #force_no_inline proc "contextless" (src: []u8, pos: int) -> int #no_bounds_check {
	context = runtime.default_context()
	n := len(src)
	p := pos
	for p < n {
		if src[p] < 0x80 {
			if !IDENT_CONT[src[p]] {
				break
			}
			p += 1
		} else {
			r, rn := utf8.decode_rune(src[p:])
			if rn <= 0 || r == utf8.RUNE_ERROR || !(unicode.is_letter(r) || unicode.is_digit(r)) {
				break
			}
			p += rn
		}
	}
	return p
}

// Peeks past whitespace/comments to check whether an expression continues with a postfix operator,
// binary operator, or ternary `?`. When `stop_at_nl` is true, crossing a newline ends the expression (`G270-F06`).
@(private)
has_expr_continuation :: #force_inline proc "contextless" (src: []u8, pos: int, stop_at_nl: bool) -> bool #no_bounds_check {
	n := len(src)
	if pos >= n {
		return false
	}
	fc := src[pos]
	if intrinsics.expect(fc == ',' || fc == ']' || fc == '}' || fc == ')' || (stop_at_nl && fc == '\n'), true) {
		return false
	}
	return has_expr_continuation_slow(src, pos, stop_at_nl)
}

@(private = "file")
has_expr_continuation_slow :: #force_no_inline proc "contextless" (src: []u8, pos: int, stop_at_nl: bool) -> bool #no_bounds_check {
	cur, crossed_nl, ok := skip_ign_raw(src, pos)
	if !ok || cur >= len(src) || (stop_at_nl && crossed_nl) {
		return false
	}
	n := len(src)
	c := src[cur]
	switch c {
	case '?':
		return true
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

// Lookahead from `after_open` (just past `open_ch`, `[` or `{`) reporting whether it begins a `for` comprehension.
// In `[` context, any leading `for` keyword commits to `scan_for_expr` (`G270-F07`), while `{ for = 1 }` stays an object.
@(private)
looks_like_for_expr :: #force_inline proc "contextless" (src: []u8, after_open: int, open_ch: u8) -> bool #no_bounds_check {
	if after_open >= len(src) {
		return false
	}
	c := src[after_open]
	if c != 'f' && c != ' ' && c != '\t' && c != '\n' && c != '\r' && c != '#' && c != '/' {
		return false
	}
	return looks_like_for_expr_slow(src, after_open, open_ch)
}

@(private = "file")
looks_like_for_expr_slow :: #force_no_inline proc "contextless" (src: []u8, after_open: int, open_ch: u8) -> bool #no_bounds_check {
	p, _, _ := skip_ign_raw(src, after_open)
	e := scan_ident_end(src, p)
	if e - p != 3 || string(src[p:e]) != "for" {
		return false
	}
	if open_ch == '[' {
		return true
	}
	p, _, _ = skip_ign_raw(src, e)
	k1_end := scan_ident_end(src, p)
	if k1_end == p {
		return false
	}
	p, _, _ = skip_ign_raw(src, k1_end)
	if p < len(src) && src[p] == ',' {
		p, _, _ = skip_ign_raw(src, p + 1)
		k2_end := scan_ident_end(src, p)
		if k2_end == p {
			return false
		}
		p, _, _ = skip_ign_raw(src, k2_end)
	}
	in_end := scan_ident_end(src, p)
	return in_end - p == 2 && string(src[p:in_end]) == "in"
}

// Consumes `=` or `:` object entry separator, rejecting `==` and `=>` (`G270-F10`).
@(private)
scan_object_separator :: #force_inline proc "contextless" (p: ^Parser) -> bool #no_bounds_check {
	n := len(p.src)
	if p.pos >= n || (p.src[p.pos] != '=' && p.src[p.pos] != ':') {
		p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Separator)
		return false
	}
	if p.src[p.pos] == '=' && p.pos + 1 < n && (p.src[p.pos + 1] == '=' || p.src[p.pos + 1] == '>') {
		p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Separator)
		return false
	}
	p.pos += 1
	return true
}

// Scans one object key (identifier, double-quoted string, numeric literal, or HCL2 expression).
@(private)
scan_object_key :: proc(p: ^Parser, depth: int) -> (k: Key_Span, ok: bool) #no_bounds_check {
	n := len(p.src)
	if p.pos >= n {
		p.fail = hook.bad(p.pos, .Truncated, Detail.Expected_Key)
		return {}, false
	}
	start := p.pos
	c := p.src[start]
	if c == '(' || c == '-' || c == '!' || c == '[' || c == '{' || (c == '<' && start + 1 < n && p.src[start + 1] == '<') {
		end, pok := scan_expr(p, depth, true)
		if !pok {
			return {}, false
		}
		return {lo = u32(start), n = u32(end - start), spelling = SPELLING_EXPR_KEY}, true
	}
	is_ident_key := false
	if c == '"' {
		tok, sok := scan_quoted_string(p, depth)
		if !sok {
			return {}, false
		}
		k = {lo = u32(tok.lo), n = tok.n, spelling = tok.spelling}
	} else if c >= '0' && c <= '9' {
		tok, nok := scan_number_literal(p)
		if !nok {
			return {}, false
		}
		k = {lo = u32(tok.lo), n = tok.n, spelling = tape.SPELLING_ASCII}
	} else if ik, found := scan_ident(p); found {
		k = ik
		is_ident_key = true
	} else {
		if p.fail == 0 {
			p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Key)
		}
		return {}, false
	}
	if (is_ident_key && p.pos < n && p.src[p.pos] == '(') || has_expr_continuation(p.src, p.pos, true) {
		p.pos = start
		end, pok := scan_expr(p, depth, true)
		if !pok {
			return {}, false
		}
		return {lo = u32(start), n = u32(end - start), spelling = SPELLING_EXPR_KEY}, true
	}
	return k, true
}

@(private = "file")
INLINE_EXPR_FRAMES :: 32

@(private = "file")
Expr_Frame_Kind :: enum u8 {
	Expr_Tail,   // after operand of an expression: postfix -> binary -> ternary
	Ternary_T,   // after `? true_expr`, expecting `: false_expr`
	Ternary_F,   // after `: false_expr`, propagate `end`
	Paren,       // inside `(...)`
	Index,       // inside `a[...]`
	Delim,       // inside `(...)` call args or `[...]` tuple
	Brace_Val,   // inside `{ key = val ... }`
	For_Coll,    // after `for k [, v] in <coll>`, expecting `:`
	For_Elem,    // after `: <elem>`, expecting `=>` (if `}`) or optional `if` + close
	For_Val,     // after `=> <val>`, optional `...`, optional `if`, + close
	For_Cond,    // after `if <cond>`, expecting close
	Key_Expr,    // inside `{ <expr_key> = ... }`
}

@(private = "file")
Expr_Frame :: struct {
	kind:         Expr_Frame_Kind,
	close_ch:     u8,
	stop_at_nl:   bool,
	allow_expand: bool,
	open_at:      int,
	depth:        int,
	end:          int,
}

// Fast straight-line path for simple expressions (ident/number/string + optional `.attr`/`.0`/`.*`
// traversals with no `(`, `[`, `{`, `?`, binary op, unary prefix, or heredoc).
// Falls back to the full iterative `config.Frame_Stack` engine (`scan_expr_iter`) for everything else.
@(private)
scan_expr :: proc(p: ^Parser, init_depth: int, init_stop_at_nl: bool) -> (expr_end: int, ok: bool) #no_bounds_check {
	if u64(init_depth) > p.tree.max_depth {
		p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
		return 0, false
	}
	n := len(p.src)
	if p.pos >= n {
		p.fail = hook.bad(p.pos, .Truncated, Detail.Expected_Value)
		return 0, false
	}
	start := p.pos
	c := p.src[start]
	if intrinsics.expect(c < 0x80 && IDENT_START[c], true) {
		if _, found := scan_ident(p); found {
			end := p.pos
			for {
				saved := p.pos
				if p.pos < n && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t') {
					p.pos = config.skip_hws(p.src, p.pos, n)
				}
				if p.pos < n && p.src[p.pos] == '.' && !(p.pos + 2 < n && p.src[p.pos + 1] == '.' && p.src[p.pos + 2] == '.') {
					p.pos += 1
					if p.pos < n && p.src[p.pos] < 0x80 && IDENT_START[p.src[p.pos]] {
						p.pos += 1
						for p.pos < n && IDENT_CONT[p.src[p.pos]] {
							p.pos += 1
						}
						if p.pos < n && p.src[p.pos] >= 0x80 {
							p.pos = start
							return scan_expr_iter(p, init_depth, init_stop_at_nl)
						}
						end = p.pos
						continue
					}
					p.pos = start
					return scan_expr_iter(p, init_depth, init_stop_at_nl)
				}
				if p.pos < n {
					nc := p.src[p.pos]
					// If terminated cleanly by newline/comma/close/comment-start/EOF, return fast!
					if nc == '\n' || nc == '\r' || nc == ',' || nc == '}' || nc == ']' || nc == ')' || nc == '#' {
						p.pos = saved
						return end, true
					}
					// Any operator, call, index, ternary, `::`, or comment falls back to `scan_expr_iter`.
					p.pos = start
					return scan_expr_iter(p, init_depth, init_stop_at_nl)
				}
				p.pos = saved
				return end, true
			}
		}
		p.pos = start
	}
	return scan_expr_iter(p, init_depth, init_stop_at_nl)
}

@(private = "file")
skip_ws_ok :: #force_inline proc(p: ^Parser) -> bool {
	_, _, ok := skip_ws_and_comments(p, false)
	return ok
}

@(private = "file")
skip_hws_ok :: #force_inline proc(p: ^Parser) -> bool {
	_, ok := skip_hws_comments(p, false)
	return ok
}

@(private = "file")
push_expr_frame :: #force_inline proc(p: ^Parser, fs: ^config.Frame_Stack(Expr_Frame), frame: Expr_Frame) -> bool {
	if !config.frame_push(fs, frame) {
		p.fail = hook.walk_result(u64(frame.open_at), hook.WALK_NO_MEMORY)
		return false
	}
	return true
}

@(private = "file")
expect_close :: #force_inline proc(p: ^Parser, open_at: int, close_ch: u8) -> bool #no_bounds_check {
	if p.pos >= len(p.src) || p.src[p.pos] != close_ch {
		p.fail = hook.bad(open_at, .Truncated if p.pos >= len(p.src) else .Bad_Char, Detail.Expected_Close)
		return false
	}
	p.pos += 1
	return true
}

// Scans and validates a complete HCL2 expression iteratively using `config.Frame_Stack`,
// returning `expr_end` (the last non-whitespace/non-comment byte + 1 of the expression).
@(private = "file")
scan_expr_iter :: #force_no_inline proc(p: ^Parser, init_depth: int, init_stop_at_nl: bool) -> (expr_end: int, ok: bool) #no_bounds_check {
	frames_buf: [INLINE_EXPR_FRAMES]Expr_Frame = ---
	fs := config.frame_stack_inline(frames_buf[:], p.tree.allocator)
	defer config.frame_stack_destroy(&fs)

	n := len(p.src)

	skip_expr_ws :: #force_inline proc(p: ^Parser, stop_at_nl: bool) -> bool {
		return skip_hws_ok(p) if stop_at_nl else skip_ws_ok(p)
	}

	cur_depth := init_depth
	cur_stop := init_stop_at_nl
	last_end := 0
	need_operand := true

	for {
		if need_operand {
			if u64(cur_depth) > p.tree.max_depth {
				p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
				return 0, false
			}
			// Unary prefix chain `-` / `!`.
			unary_count := 0
			for p.pos < n {
				c := p.src[p.pos]
				if c == '-' || c == '!' {
					unary_count += 1
					if u64(cur_depth + unary_count) > p.tree.max_depth {
						p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
						return 0, false
					}
					p.pos += 1
					if !skip_hws_ok(p) { return 0, false }
					continue
				}
				if c == '+' {
					p.fail = hook.bad(p.pos, .Bad_Char, Detail.Invalid_Operator)
					return 0, false
				}
				break
			}
			prim_depth := cur_depth + unary_count
			if u64(prim_depth) > p.tree.max_depth {
				p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
				return 0, false
			}
			if p.pos >= n {
				p.fail = hook.bad(p.pos, .Truncated, Detail.Expected_Value)
				return 0, false
			}
			if !push_expr_frame(p, &fs, {kind = .Expr_Tail, open_at = p.pos, depth = cur_depth, stop_at_nl = cur_stop}) {
				return 0, false
			}
			c := p.src[p.pos]
			switch c {
			case '"':
				if _, sok := scan_quoted_string(p, prim_depth); !sok { return 0, false }
				last_end, need_operand = p.pos, false
				continue
			case '<':
				if p.pos + 1 < n && p.src[p.pos + 1] == '<' {
					if _, hok := scan_heredoc(p, prim_depth); !hok { return 0, false }
					last_end, need_operand = p.pos, false
					continue
				}
				p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Value)
				return 0, false
			case '0' ..= '9':
				if _, nok := scan_number_literal(p); !nok { return 0, false }
				last_end, need_operand = p.pos, false
				continue
			case '(':
				open_at := p.pos
				p.pos += 1
				if !skip_ws_ok(p) { return 0, false }
				if !push_expr_frame(p, &fs, {kind = .Paren, close_ch = ')', open_at = open_at, depth = prim_depth + 1}) { return 0, false }
				cur_depth, cur_stop = prim_depth + 1, false
				continue
			case '[':
				open_at := p.pos
				next_d := prim_depth + 1
				if u64(next_d) > p.tree.max_depth {
					p.fail = hook.walk_result(u64(open_at), hook.WALK_TOO_DEEP)
					return 0, false
				}
				p.pos += 1
				if looks_like_for_expr(p.src, p.pos, '[') {
					if !push_for_header(p, &fs, open_at, ']', next_d) { return 0, false }
					cur_depth, cur_stop = next_d, false
					continue
				}
				if !skip_ws_ok(p) { return 0, false }
				if p.pos >= n {
					p.fail = hook.bad(open_at, .Truncated, Detail.Expected_Close)
					return 0, false
				}
				if p.src[p.pos] == ']' {
					p.pos += 1
					last_end, need_operand = p.pos, false
					continue
				}
				if !push_expr_frame(p, &fs, {kind = .Delim, close_ch = ']', open_at = open_at, depth = next_d}) { return 0, false }
				cur_depth, cur_stop = next_d, false
				continue
			case '{':
				open_at := p.pos
				next_d := prim_depth + 1
				if u64(next_d) > p.tree.max_depth {
					p.fail = hook.walk_result(u64(open_at), hook.WALK_TOO_DEEP)
					return 0, false
				}
				p.pos += 1
				if looks_like_for_expr(p.src, p.pos, '{') {
					if !push_for_header(p, &fs, open_at, '}', next_d) { return 0, false }
					cur_depth, cur_stop = next_d, false
					continue
				}
				if !advance_brace_entry(p, &fs, open_at, next_d, &last_end, &cur_depth, &cur_stop, &need_operand) { return 0, false }
				continue
			}

			// Identifier, provider-scoped call (`provider::aws::fn(...)`), or function call `fn(...)`.
			if _, found := scan_ident(p); found {
				scoped := false
				for p.pos + 1 < n && p.src[p.pos] == ':' && p.src[p.pos + 1] == ':' {
					scoped = true
					p.pos += 2
					if _, ok2 := scan_ident(p); !ok2 {
						if p.fail == 0 { p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Ident) }
						return 0, false
					}
				}
				saved := p.pos
				if !skip_hws_ok(p) { return 0, false }
				if p.pos < n && p.src[p.pos] == '(' {
					open_at := p.pos
					next_d := prim_depth + 1
					if u64(next_d) > p.tree.max_depth {
						p.fail = hook.walk_result(u64(open_at), hook.WALK_TOO_DEEP)
						return 0, false
					}
					p.pos += 1
					if !skip_ws_ok(p) { return 0, false }
					if p.pos >= n {
						p.fail = hook.bad(open_at, .Truncated, Detail.Expected_Close)
						return 0, false
					}
					if p.src[p.pos] == ')' {
						p.pos += 1
						last_end, need_operand = p.pos, false
						continue
					}
					if !push_expr_frame(p, &fs, {kind = .Delim, close_ch = ')', allow_expand = true, open_at = open_at, depth = next_d}) { return 0, false }
					cur_depth, cur_stop = next_d, false
					continue
				}
				// `R1-C10`: bare `provider::aws::fn` without `(...)` is invalid.
				if scoped {
					p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Close)
					return 0, false
				}
				p.pos = saved
				last_end, need_operand = p.pos, false
				continue
			}
			if p.fail == 0 {
				p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Value)
			}
			return 0, false
		}

		// Finished an operand/sub-expression ending at `last_end`.
		if fs.len == 0 {
			return last_end, true
		}
		f := fs.data[fs.len - 1]
		switch f.kind {
		case .Expr_Tail:
			// Postfix operators: `.attr`, `.0`, `.*`, `[idx]`, `[*]`.
			entered_index := false
			for {
				saved_post := p.pos
				if !skip_expr_ws(p, f.stop_at_nl) { return 0, false }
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
					if !skip_hws_ok(p) { return 0, false }
					if p.pos >= n {
						p.fail = hook.bad(p.pos, .Truncated, Detail.Expected_Ident)
						return 0, false
					}
					if p.src[p.pos] == '*' {
						p.pos += 1
						last_end = p.pos
						continue
					}
					if p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
						base := raw_data(p.src)
						p.pos = intrinsics.ptr_sub(spell.digit_end(base[p.pos:], base[n:]), base)
						last_end = p.pos
						continue
					}
					if _, found := scan_ident(p); found {
						last_end = p.pos
						continue
					}
					if p.fail == 0 { p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Ident) }
					return 0, false
				}
				if c == '[' {
					if u64(f.depth + 1) > p.tree.max_depth {
						p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
						return 0, false
					}
					open_at := p.pos
					p.pos += 1
					if !skip_ws_ok(p) { return 0, false }
					if p.pos < n && p.src[p.pos] == '*' {
						p.pos += 1
						if !skip_ws_ok(p) || !expect_close(p, open_at, ']') { return 0, false }
						last_end = p.pos
						continue
					}
					if !push_expr_frame(p, &fs, {kind = .Index, close_ch = ']', open_at = open_at, depth = f.depth + 1}) { return 0, false }
					cur_depth, cur_stop, need_operand = f.depth + 1, false, true
					entered_index = true
					break
				}
				p.pos = saved_post
				break
			}
			if entered_index {
				continue
			}

			// Binary operator check.
			saved_op := p.pos
			if !skip_expr_ws(p, f.stop_at_nl) { return 0, false }
			op_len := 0
			if p.pos < n {
				c := p.src[p.pos]
				next_c := p.src[p.pos + 1] if p.pos + 1 < n else u8(0)
				switch c {
				case '+', '-', '*', '%':
					op_len = 1
				case '/':
					if next_c != '/' && next_c != '*' { op_len = 1 }
				case '=', '!':
					if next_c == '=' { op_len = 2 }
				case '<':
					if next_c == '<' {
						p.fail = hook.bad(p.pos, .Bad_Char, Detail.Invalid_Operator)
						return 0, false
					}
					op_len = 2 if next_c == '=' else 1
				case '>':
					op_len = 2 if next_c == '=' else 1
				case '&', '|':
					if next_c == c {
						op_len = 2
					} else {
						p.fail = hook.bad(p.pos, .Bad_Char, Detail.Invalid_Operator)
						return 0, false
					}
				}
			}
			if op_len != 0 {
				p.pos += op_len
				// `G270-F06`: honor `stop_at_nl` after binary operator too.
				if !skip_expr_ws(p, f.stop_at_nl) { return 0, false }
				fs.len -= 1
				cur_depth, cur_stop, need_operand = f.depth, f.stop_at_nl, true
				continue
			}

			// Optional conditional ternary `? true_expr : false_expr` (`G270-F06`: honor `stop_at_nl`).
			if p.pos < n && p.src[p.pos] == '?' {
				p.pos += 1
				if !skip_expr_ws(p, f.stop_at_nl) { return 0, false }
				fs.data[fs.len - 1].kind = .Ternary_T
				cur_depth, cur_stop, need_operand = f.depth + 1, f.stop_at_nl, true
				continue
			}
			p.pos = saved_op
			fs.len -= 1

		case .Ternary_T:
			if !skip_expr_ws(p, f.stop_at_nl) { return 0, false }
			if p.pos >= n || p.src[p.pos] != ':' {
				p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Colon)
				return 0, false
			}
			p.pos += 1
			if !skip_expr_ws(p, f.stop_at_nl) { return 0, false }
			fs.data[fs.len - 1].kind = .Ternary_F
			cur_depth, cur_stop, need_operand = f.depth, f.stop_at_nl, true

		case .Ternary_F:
			fs.len -= 1

		case .Paren, .Index, .For_Cond:
			if !skip_ws_ok(p) || !expect_close(p, f.open_at, f.close_ch) { return 0, false }
			last_end = p.pos
			fs.len -= 1

		case .Delim:
			if !skip_ws_ok(p) { return 0, false }
			if f.allow_expand && p.pos + 2 < n && p.src[p.pos] == '.' && p.src[p.pos + 1] == '.' && p.src[p.pos + 2] == '.' {
				p.pos += 3
				if !skip_ws_ok(p) { return 0, false }
			}
			if p.pos >= n {
				p.fail = hook.bad(f.open_at, .Truncated, Detail.Expected_Close)
				return 0, false
			}
			if p.src[p.pos] == ',' {
				p.pos += 1
				if !skip_ws_ok(p) { return 0, false }
				if p.pos >= n {
					p.fail = hook.bad(f.open_at, .Truncated, Detail.Expected_Close)
					return 0, false
				}
				if p.src[p.pos] != f.close_ch {
					cur_depth, cur_stop, need_operand = f.depth, false, true
					continue
				}
			}
			if p.src[p.pos] == f.close_ch {
				p.pos += 1
				last_end = p.pos
				fs.len -= 1
				continue
			}
			p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Comma)
			return 0, false

		case .Key_Expr:
			if !skip_hws_ok(p) || !scan_object_separator(p) || !skip_hws_ok(p) { return 0, false }
			fs.data[fs.len - 1].kind = .Brace_Val
			cur_depth, cur_stop, need_operand = f.depth, true, true

		case .Brace_Val:
			if !skip_hws_ok(p) { return 0, false }
			if _, cok := scan_trailing_inline_comment(p); !cok { return 0, false }
			if p.pos >= n {
				p.fail = hook.bad(f.open_at, .Truncated, Detail.Expected_Close)
				return 0, false
			}
			if p.src[p.pos] == ',' {
				p.pos += 1
			} else if is_line_break(p.src, p.pos) {
				p.pos = config.step_eol(p.src, p.pos, false)
			} else if p.src[p.pos] == '}' {
				p.pos += 1
				last_end = p.pos
				fs.len -= 1
				continue
			} else {
				p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Comma)
				return 0, false
			}
			fs.len -= 1
			if !advance_brace_entry(p, &fs, f.open_at, f.depth, &last_end, &cur_depth, &cur_stop, &need_operand) { return 0, false }

		case .For_Coll:
			if !skip_ws_ok(p) { return 0, false }
			if p.pos >= n || p.src[p.pos] != ':' {
				p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Colon)
				return 0, false
			}
			p.pos += 1
			if !skip_ws_ok(p) { return 0, false }
			fs.data[fs.len - 1].kind = .For_Elem
			cur_depth, cur_stop, need_operand = f.depth, false, true

		case .For_Elem:
			if !skip_ws_ok(p) { return 0, false }
			if f.close_ch == '}' {
				if p.pos + 1 >= n || p.src[p.pos] != '=' || p.src[p.pos + 1] != '>' {
					p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Separator)
					return 0, false
				}
				p.pos += 2
				if !skip_ws_ok(p) { return 0, false }
				fs.data[fs.len - 1].kind = .For_Val
				cur_depth, cur_stop, need_operand = f.depth, false, true
				continue
			}
			if !finish_for_if_or_close(p, &fs, f, &last_end, &cur_depth, &cur_stop, &need_operand) { return 0, false }

		case .For_Val:
			if !skip_ws_ok(p) { return 0, false }
			if p.pos + 2 < n && p.src[p.pos] == '.' && p.src[p.pos + 1] == '.' && p.src[p.pos + 2] == '.' {
				p.pos += 3
				if !skip_ws_ok(p) { return 0, false }
			}
			if !finish_for_if_or_close(p, &fs, f, &last_end, &cur_depth, &cur_stop, &need_operand) { return 0, false }
		}
	}
}

@(private = "file")
push_for_header :: proc(p: ^Parser, fs: ^config.Frame_Stack(Expr_Frame), open_at: int, close_ch: u8, depth: int) -> bool #no_bounds_check {
	n := len(p.src)
	if !skip_ws_ok(p) { return false }
	_, _ = scan_ident(p) // `for`
	if !skip_ws_ok(p) { return false }
	if _, found := scan_ident(p); !found {
		if p.fail == 0 { p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Ident) }
		return false
	}
	if !skip_ws_ok(p) { return false }
	if p.pos < n && p.src[p.pos] == ',' {
		p.pos += 1
		if !skip_ws_ok(p) { return false }
		if _, found := scan_ident(p); !found {
			if p.fail == 0 { p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Ident) }
			return false
		}
		if !skip_ws_ok(p) { return false }
	}
	in_k, in_found := scan_ident(p)
	if !in_found || in_k.n != 2 || string(p.src[in_k.lo:][:2]) != "in" {
		if p.fail == 0 { p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Ident) }
		return false
	}
	return skip_ws_ok(p) && push_expr_frame(p, fs, {kind = .For_Coll, close_ch = close_ch, open_at = open_at, depth = depth})
}

@(private = "file")
finish_for_if_or_close :: proc(
	p: ^Parser,
	fs: ^config.Frame_Stack(Expr_Frame),
	f: Expr_Frame,
	last_end: ^int,
	cur_depth: ^int,
	cur_stop: ^bool,
	need_operand: ^bool,
) -> bool #no_bounds_check {
	saved_if := p.pos
	if if_k, if_found := scan_ident(p); if_found {
		if if_k.n == 2 && string(p.src[if_k.lo:][:2]) == "if" {
			if !skip_ws_ok(p) { return false }
			fs.data[fs.len - 1].kind = .For_Cond
			cur_depth^, cur_stop^, need_operand^ = f.depth, false, true
			return true
		}
		p.pos = saved_if
	} else if p.fail != 0 {
		return false
	}
	if !expect_close(p, f.open_at, f.close_ch) { return false }
	last_end^ = p.pos
	fs.len -= 1
	return true
}

@(private = "file")
advance_brace_entry :: proc(
	p: ^Parser,
	fs: ^config.Frame_Stack(Expr_Frame),
	open_at: int,
	depth: int,
	last_end: ^int,
	cur_depth: ^int,
	cur_stop: ^bool,
	need_operand: ^bool,
) -> bool #no_bounds_check {
	n := len(p.src)
	if !skip_ws_ok(p) { return false }
	if p.pos >= n {
		p.fail = hook.bad(open_at, .Truncated, Detail.Expected_Close)
		return false
	}
	if p.src[p.pos] == '}' {
		p.pos += 1
		last_end^, need_operand^ = p.pos, false
		return true
	}
	start := p.pos
	c := p.src[start]
	// Expression-led keys (`(`, `-`, `!`, `[`, `{`, `<<`) push `.Key_Expr` to stay stack-safe.
	if c == '(' || c == '-' || c == '!' || c == '[' || c == '{' || (c == '<' && start + 1 < n && p.src[start + 1] == '<') {
		if !push_expr_frame(p, fs, {kind = .Key_Expr, open_at = open_at, depth = depth}) { return false }
		cur_depth^, cur_stop^, need_operand^ = depth, true, true
		return true
	}
	// Simple key (quoted/number/ident). If followed by continuation (`R1-C8`), push `.Key_Expr`.
	is_ident_key := false
	if c == '"' {
		if _, sok := scan_quoted_string(p, depth); !sok { return false }
	} else if c >= '0' && c <= '9' {
		if _, nok := scan_number_literal(p); !nok { return false }
	} else if _, found := scan_ident(p); !found {
		if p.fail == 0 { p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Key) }
		return false
	} else {
		is_ident_key = true
	}
	if (is_ident_key && p.pos < n && p.src[p.pos] == '(') || has_expr_continuation(p.src, p.pos, true) {
		p.pos = start
		if !push_expr_frame(p, fs, {kind = .Key_Expr, open_at = open_at, depth = depth}) { return false }
		cur_depth^, cur_stop^, need_operand^ = depth, true, true
		return true
	}
	if !skip_hws_ok(p) || !scan_object_separator(p) || !skip_hws_ok(p) { return false }
	if !push_expr_frame(p, fs, {kind = .Brace_Val, open_at = open_at, depth = depth}) { return false }
	cur_depth^, cur_stop^, need_operand^ = depth, true, true
	return true
}
