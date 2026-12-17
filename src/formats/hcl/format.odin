package hcl

import "core:unicode"
import "core:unicode/utf8"
import "stury:lib/codec/config"
import "stury:lib/core/tape"

// HCL2 token spelling flags, on-demand string/heredoc decoding, identifier checks, and container close offsets.

// Re-exports of HCL template/heredoc lexers for format-range tooling without breaking `engine` layer rules.
skip_template_span :: config.skip_hcl_template_span
skip_heredoc :: config.skip_hcl_heredoc

// Private HCL string/heredoc/key spelling flags stored in format-defined bits of `tape.Token.spelling`.
@(private)
SPELLING_CLEAN_QUOTED :: u16(1 << 5) // `"..."` string with pure clean ASCII (no `\`, `$`, `%`, control/DEL, or non-ASCII)
@(private)
SPELLING_EXPR_KEY :: u16(1 << 7) // computed object key expression (`(var.region)`, `local.k`, `fn()`, `-a`, `!a`)
@(private)
SPELLING_HEREDOC :: u16(1 << 14)
@(private)
SPELLING_HEREDOC_INDENT :: u16(1 << 15)
@(private)
SPELLING_HEREDOC_MASK :: SPELLING_HEREDOC | SPELLING_HEREDOC_INDENT

#assert(SPELLING_CLEAN_QUOTED & tape.SPELLING_SHARED == 0)
#assert(SPELLING_CLEAN_QUOTED & tape.TEXT_STYLE == 0)
#assert(SPELLING_CLEAN_QUOTED & SPELLING_HEREDOC_MASK == 0)
#assert(SPELLING_EXPR_KEY & tape.SPELLING_SHARED == 0)
#assert(SPELLING_EXPR_KEY & tape.SPELLING_TEMPLATE == 0)
#assert(SPELLING_EXPR_KEY & tape.TEXT_STYLE == 0)
#assert(SPELLING_EXPR_KEY & SPELLING_CLEAN_QUOTED == 0)
#assert(SPELLING_EXPR_KEY & SPELLING_HEREDOC_MASK == 0)
#assert(SPELLING_HEREDOC_MASK & tape.SPELLING_SHARED == 0)
#assert(SPELLING_HEREDOC_MASK & tape.TEXT_STYLE == 0)

// Container syntax styles stored in `tape.CONTAINER_STYLE` (bits 13..14 on container tokens),
// aligned with `tape.spelled_style` (`0 -> .Block`, `1 -> .Flow`, `3 -> .Implicit`).
@(private)
STYLE_BLOCK :: u16(0) << 13 // `type [labels...] { ... }` block body -> `tape.Style.Block`
@(private)
STYLE_LITERAL :: u16(1) << 13 // `[...]` tuple or `{...}` object expression -> `tape.Style.Flow`
@(private)
STYLE_IMPLICIT :: u16(3) << 13 // implicit label-map wrapper or promoted block array -> `tape.Style.Implicit`
#assert(STYLE_IMPLICIT == tape.CONTAINER_STYLE)

// ASCII identifier lookup tables (HCL2 identifiers allow `-` after the first character).
@(private, rodata)
IDENT_START: [256]bool = {
	'A' ..= 'Z' = true,
	'a' ..= 'z' = true,
	'_'         = true,
}

@(private, rodata)
IDENT_CONT: [256]bool = {
	'A' ..= 'Z' = true,
	'a' ..= 'z' = true,
	'0' ..= '9' = true,
	'_'         = true,
	'-'         = true,
}

// Reports whether `s` is a valid HCL2 identifier (`[A-Za-z_][A-Za-z0-9_-]*` or Unicode letter start + letters/digits).
@(private, require_results)
is_hcl_ident :: proc(s: string) -> bool #no_bounds_check {
	if len(s) == 0 {
		return false
	}
	b := transmute([]u8)s
	i := 0
	if b[0] < 0x80 {
		if !IDENT_START[b[0]] {
			return false
		}
		i = 1
	} else {
		r, n := utf8.decode_rune(b)
		if n <= 0 || r == utf8.RUNE_ERROR || !unicode.is_letter(r) {
			return false
		}
		i = n
	}
	for i < len(b) {
		c := b[i]
		if c < 0x80 {
			if !IDENT_CONT[c] {
				return false
			}
			i += 1
		} else {
			r, n := utf8.decode_rune(b[i:])
			if n <= 0 || r == utf8.RUNE_ERROR || !(unicode.is_letter(r) || unicode.is_digit(r)) {
				return false
			}
			i += n
		}
	}
	return true
}

// Leading and trailing delimiter byte counts around a scalar token's payload (`"` for quoted strings).
@(private)
bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (head, tail: u8) {
	_ = src
	if t.kind == .String && (t.spelling & tape.SPELLING_QUOTED) != 0 {
		return 1, 1
	}
	return 0, 0
}

// Full authored source byte span `[lo, hi)` of scalar token `t`.
@(private, require_results)
hcl_value_span :: proc "contextless" (src: []u8, t: tape.Token) -> (lo, hi: u64) {
	head, tail := bounds(src, t)
	lo = t.lo - u64(head) if t.lo >= u64(head) else 0
	hi = t.lo + u64(t.n) + u64(tail)
	if hi > u64(len(src)) {
		hi = u64(len(src))
	}
	return lo, hi
}

// Upper bound in bytes required to decode scalar `t` into a caller buffer.
@(private)
decode_room :: proc "contextless" (src: []u8, t: tape.Node, ext: ^tape.Format_Ext) -> int {
	_, _ = src, ext
	if t.kind == .String && (t.spelling & tape.SPELLING_DECODE) != 0 {
		return int(t.n)
	}
	return 0
}

// On-demand allocation-free decoder for HCL2 double-quoted strings and `<<` / `<<-` heredocs.
@(private)
text_decoded :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, ext: ^tape.Format_Ext) -> (s: string, ok: bool) #no_bounds_check {
	_ = ext
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return "", false
	}
	raw := src[t.lo:][:t.n]
	if (t.spelling & SPELLING_HEREDOC_MASK) != 0 {
		return decode_heredoc_into(raw, buf, (t.spelling & SPELLING_HEREDOC_INDENT) != 0)
	}
	return config.decode_quoted_into(raw, buf, .Hcl)
}

// Extracts the body slice (between opening marker's `\n` and closing marker's preceding `\n`)
// and computes the minimum leading ASCII space indentation for `<<-` heredocs.
@(private, require_results)
heredoc_body_and_indent :: proc "contextless" (raw: []u8, indented: bool) -> (body: []u8, min_indent: int, ok: bool) #no_bounds_check {
	n := len(raw)
	first_nl := -1
	for i in 0 ..< n {
		if raw[i] == '\n' {
			first_nl = i
			break
		}
	}
	if first_nl < 0 {
		return nil, 0, false
	}
	last_nl := -1
	for i := n - 1; i >= first_nl; i -= 1 {
		if raw[i] == '\n' {
			last_nl = i
			break
		}
	}
	if last_nl <= first_nl {
		return nil, 0, true
	}
	body = raw[first_nl + 1 : last_nl + 1]
	if !indented {
		return body, 0, true
	}
	found := false
	min_spaces := max(int)
	p := 0
	for p < len(body) {
		line_lo := p
		for p < len(body) && body[p] != '\n' {
			p += 1
		}
		line_nl := p
		if p < len(body) {
			p += 1
		}
		content_hi := line_nl - 1 if (line_nl > line_lo && body[line_nl - 1] == '\r') else line_nl
		if content_hi == line_lo {
			continue
		}
		spaces := 0
		for line_lo + spaces < content_hi && body[line_lo + spaces] == ' ' {
			spaces += 1
		}
		if line_lo + spaces == content_hi {
			continue
		}
		if !found || spaces < min_spaces {
			min_spaces = spaces
			found = true
			if min_spaces == 0 {
				break
			}
		}
	}
	return body, min_spaces if found else 0, true
}

// Allocation-free streaming decoder for HCL2 raw spans, quoted strings, and `<<`/`<<-` heredocs.
@(private = "file")
Hcl_Stream :: struct {
	kind:          u8, // 0 = raw slice, 1 = double-quoted, 2 = heredoc
	qs:            config.Quoted_Stream,
	body:          []u8,
	pos:           int,
	tpl_end:       int, // > 0 while streaming a balanced `${...}`/`%{...}` span inside a heredoc
	min_indent:    int,
	at_line_start: bool,
	lit:           [2]u8,
}

@(private = "file")
hcl_stream_init :: proc "contextless" (src: []u8, t: tape.Token) -> Hcl_Stream #no_bounds_check {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return {}
	}
	if !tape.text_decodes(t) {
		return {kind = 0, body = src[t.lo:][:t.n]}
	}
	if (t.spelling & SPELLING_HEREDOC_MASK) == 0 {
		return {kind = 1, qs = config.quoted_stream_init(src, t, .Hcl)}
	}
	body, min_indent, ok := heredoc_body_and_indent(src[t.lo:][:t.n], (t.spelling & SPELLING_HEREDOC_INDENT) != 0)
	if !ok {
		return {}
	}
	return {kind = 2, body = body, min_indent = min_indent, at_line_start = true}
}

@(private = "file", require_results)
hcl_stream_next :: proc "contextless" (r: ^Hcl_Stream) -> (piece: []u8, ok: bool) #no_bounds_check {
	if r.kind == 0 {
		if r.pos >= len(r.body) {
			return nil, false
		}
		r.pos = len(r.body)
		return r.body, true
	}
	if r.kind == 1 {
		return config.quoted_stream_next(&r.qs)
	}
	body := r.body
	n := len(body)
	for {
		if r.tpl_end > 0 {
			end := r.tpl_end
			if r.pos >= end {
				r.tpl_end = 0
				continue
			}
			i := r.pos
			if r.at_line_start {
				if r.min_indent > 0 {
					strip := 0
					for strip < r.min_indent && i + strip < end && body[i + strip] == ' ' {
						strip += 1
					}
					i += strip
				}
				r.at_line_start = false
				r.pos = i
				if i >= end {
					r.tpl_end = 0
					continue
				}
			}
			if body[i] == '\r' && i + 1 < end && body[i + 1] == '\n' {
				r.lit[0] = '\n'
				r.pos = i + 2
				r.at_line_start = true
				return r.lit[:1], true
			}
			if body[i] == '\n' {
				r.lit[0] = '\n'
				r.pos = i + 1
				r.at_line_start = true
				return r.lit[:1], true
			}
			seg := i
			i += 1
			for i < end && body[i] != '\n' && body[i] != '\r' {
				i += 1
			}
			r.pos = i
			return body[seg:i], true
		}

		i := r.pos
		if i >= n {
			return nil, false
		}
		if r.at_line_start {
			if r.min_indent > 0 {
				strip := 0
				for strip < r.min_indent && i + strip < n && body[i + strip] == ' ' {
					strip += 1
				}
				i += strip
			}
			r.at_line_start = false
			r.pos = i
			if i >= n {
				return nil, false
			}
		}
		ch := body[i]
		if ch == '\r' && i + 1 < n && body[i + 1] == '\n' {
			r.lit[0] = '\n'
			r.pos = i + 2
			r.at_line_start = true
			return r.lit[:1], true
		}
		if ch == '\n' {
			r.lit[0] = '\n'
			r.pos = i + 1
			r.at_line_start = true
			return r.lit[:1], true
		}
		if (ch == '$' || ch == '%') && i + 2 < n && body[i + 1] == ch && body[i + 2] == '{' {
			r.lit[0] = ch
			r.lit[1] = '{'
			r.pos = i + 3
			return r.lit[:2], true
		}
		if (ch == '$' || ch == '%') && i + 1 < n && body[i + 1] == '{' {
			r.tpl_end, _ = config.skip_hcl_template_span(body, i)
			continue
		}
		seg := i
		i += 1
		for i < n && body[i] != '$' && body[i] != '%' && body[i] != '\n' && body[i] != '\r' {
			i += 1
		}
		r.pos = i
		return body[seg:i], true
	}
}

// Decodes a raw HCL2 heredoc span (`<<MARKER\n...\nMARKER`) into `buf` without allocating:
// - Splits lines strictly on `\n` (normalizing `\r\n` to `\n` while preserving bare `\r`).
// - For `indented` (`<<-`), computes the minimum leading `' '` count across non-empty lines and strips it per line.
// - Unescapes `$${` -> `${` and `%%{` -> `%{` in literal template text while preserving balanced `${...}` / `%{...}`
//   (including nested strings, nested templates, comments, and nested heredocs via `config.skip_hcl_template_span`).
@(private, require_results)
decode_heredoc_into :: proc "contextless" (raw: []u8, buf: []u8, indented: bool) -> (s: string, ok: bool) #no_bounds_check {
	body, min_indent, bok := heredoc_body_and_indent(raw, indented)
	if !bok {
		return "", false
	}
	st := Hcl_Stream{kind = 2, body = body, min_indent = min_indent, at_line_start = true}
	return tape.stream_text_decoded(&st, buf, hcl_stream_next)
}

@(private)
same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	if (t.spelling & SPELLING_HEREDOC_MASK) == 0 && (o.spelling & SPELLING_HEREDOC_MASK) == 0 {
		return config.stream_quoted_same_text(src, t, other, o, .Hcl)
	}
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo || o.lo > u64(len(other)) || u64(o.n) > u64(len(other)) - o.lo {
		return false
	}
	return tape.stream_same_text(src, t, other, o, hcl_stream_init, hcl_stream_next)
}

@(private)
key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	if (t.spelling & SPELLING_HEREDOC_MASK) == 0 {
		return config.stream_quoted_key_hash(src, t, .Hcl, seed)
	}
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return 0
	}
	return tape.stream_key_hash(src, t, hcl_stream_init, hcl_stream_next, seed)
}

// Byte offset just past the closing delimiter of container node `at` of `doc`.
@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) #no_bounds_check {
	if at == tape.ROOT {
		return doc.root_close, true
	}
	if .Held in doc.flags {
		return 0, false
	}
	node := doc.nodes[at]
	if node.kind <= .Plain {
		_, hi := hcl_value_span(doc.src, node)
		return hi, true
	}
	style := node.spelling & tape.CONTAINER_STYLE
	if style == STYLE_LITERAL || style == STYLE_BLOCK {
		// Scan forward from the opening `[` or `{` at `node.lo` to its matching closing delimiter.
		end, ok := scan_balanced_end(doc.src, node.lo)
		return end, ok
	}
	// Implicit label-map wrapper or promoted block array: ends at the furthest descendant end
	// (interleaved sibling blocks can make children non-monotonic in source offset).
	if node.n <= 1 {
		return node.lo, true
	}
	end_idx := at + tape.Node_Index(node.n)
	max_hi := node.lo
	for k := at + 1; k < end_idx; {
		child := k
		if node.kind == .Object {
			child = tape.node_after(doc, k)
			if child >= end_idx {
				break
			}
		}
		if ce, ok := close_end(doc, child); ok && ce > max_hi {
			max_hi = ce
		}
		k = tape.node_after(doc, child)
	}
	return max_hi, true
}

// Finds 1 byte past the matching closing `]` or `}` for the delimiter at `open_lo`,
// skipping strings, heredocs, and comments.
@(private = "file")
scan_balanced_end :: proc "contextless" (src: []u8, open_lo: u64) -> (u64, bool) #no_bounds_check {
	n := len(src)
	p := int(open_lo)
	if p >= n || (src[p] != '[' && src[p] != '{') {
		return 0, false
	}
	depth := 0
	for p < n {
		c := src[p]
		switch c {
		case '{', '[':
			depth += 1
			p += 1
		case '}', ']':
			depth -= 1
			p += 1
			if depth == 0 {
				return u64(p), true
			}
		case '"':
			p = skip_quoted_raw(src, p)
		case '#':
			for p < n && src[p] != '\n' {
				p += 1
			}
		case '/':
			if p + 1 < n && src[p + 1] == '/' {
				p += 2
				for p < n && src[p] != '\n' {
					p += 1
				}
			} else if p + 1 < n && src[p + 1] == '*' {
				p += 2
				for p + 1 < n && !(src[p] == '*' && src[p + 1] == '/') {
					p += 1
				}
				if p + 1 < n {
					p += 2
				} else {
					return u64(n), false
				}
			} else {
				p += 1
			}
		case '<':
			if p + 1 < n && src[p + 1] == '<' {
				if next_p, ok := config.skip_hcl_heredoc(src, p, false); ok {
					p = next_p
					continue
				}
			}
			p += 1
		case:
			p += 1
		}
	}
	return u64(n), false
}

@(private)
skip_quoted_raw :: proc "contextless" (src: []u8, pos: int) -> int #no_bounds_check {
	n := len(src)
	p := pos + 1
	for p < n {
		c := src[p]
		if c == '"' {
			return p + 1
		}
		if c == '\\' && p + 1 < n {
			p += 2
			continue
		}
		if (c == '$' || c == '%') && p + 2 < n && src[p + 1] == c && src[p + 2] == '{' {
			p += 3
			continue
		}
		if (c == '$' || c == '%') && p + 1 < n && src[p + 1] == '{' {
			p, _ = config.skip_hcl_template_span(src, p)
			continue
		}
		p += 1
	}
	return n
}

@(private, cold)
spelled_present :: proc "contextless" (doc: tape.Document, err: tape.Error) -> (tape.Document, tape.Error) {
	doc := doc
	if err != nil || len(doc.nodes) == 0 {
		return doc, err
	}
	doc.flags += {.Styles}
	doc.present += {.Style}
	for n in doc.nodes {
		if n.kind == .String && n.spelling & tape.SPELLING_TEMPLATE != 0 {
			doc.flags += {.Templates}
			doc.present += {.Template_Syntax}
			break
		}
	}
	return doc, nil
}
