package hcl

import "base:runtime"
import "core:unicode"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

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
	return len(s) > 0 && scan_ident_end(transmute([]u8)s, 0) == len(s)
}

// Parses an HCL2 number token, skipping redundant leading `'0'`s before calling `spell.number_strict`.
@(private)
hcl_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number #no_bounds_check {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return {}
	}
	raw := src[t.lo:][:t.n]
	neg := len(raw) > 0 && raw[0] == '-'
	start := 1 if neg else 0
	p := start
	for p + 1 < len(raw) && raw[p] == '0' && raw[p + 1] >= '0' && raw[p + 1] <= '9' {
		p += 1
	}
	if p == start {
		return tape.number_strict(src, t)
	}
	num, _ := spell.number_strict(raw, u64(p), u64(len(raw)))
	if neg {
		switch num.kind {
		case .Int:
			num.bits = u64(-i64(num.bits))
		case .Uint:
			if num.bits == u64(1) << 63 {
				num.kind = .Int
			} else {
				num = {bits = transmute(u64)(-f64(num.bits)), kind = .Float}
			}
		case .Float:
			num.bits ~= u64(1) << 63
		case .Wide:
		}
	}
	return num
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
	rem := u64(len(src)) - t.lo if t.lo <= u64(len(src)) else 0
	span := u64(t.n) + u64(tail)
	hi = t.lo + min(span, rem)
	return lo, hi
}

// Upper bound in bytes required to decode scalar `t` into a caller buffer.
@(private)
decode_room :: proc "contextless" (src: []u8, t: tape.Node, ext: ^tape.Format_Ext) -> int {
	_, _ = src, ext
	if t.kind == .String && (t.spelling & tape.SPELLING_DECODE) != 0 {
		return int(min(u64(t.n), u64(max(int))))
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
	if (t.spelling & tape.SPELLING_DECODE) == 0 {
		if len(raw) > len(buf) {
			return "", false
		}
		copy(buf, raw)
		return string(buf[:len(raw)]), true
	}
	if (t.spelling & SPELLING_HEREDOC_MASK) != 0 {
		return decode_heredoc_into(raw, buf, (t.spelling & SPELLING_HEREDOC_INDENT) != 0)
	}
	return config.decode_quoted_into(raw, buf, .Hcl)
}

// Counts leading Unicode whitespace grapheme clusters (`unicode.is_space`) on a heredoc line slice.
// When `limit == 0`, counts all leading clusters. When `limit > 0`, sums `byte_len` for up to `limit`
// clusters and continues scanning only until the first non-whitespace cluster to determine `is_blank`.
@(private = "file")
leading_ws_info :: proc "contextless" (line: []u8, limit: int) -> (clusters, byte_len: int, is_blank: bool) #no_bounds_check {
	if len(line) == 0 {
		return 0, 0, true
	}
	// Fast ASCII check for the common case before touching grapheme iteration.
	p := 0
	for p < len(line) && line[p] == ' ' {
		if limit == 0 || clusters < limit {
			byte_len += 1
		}
		clusters += 1
		p += 1
	}
	if p >= len(line) {
		return clusters, byte_len, true
	}
	if line[p] < 0x80 && line[p] != '\t' && line[p] != '\v' && line[p] != '\f' && line[p] != '\r' {
		return clusters, byte_len, false
	}
	return leading_ws_info_slow(line, p, clusters, byte_len, limit)
}

@(private = "file", cold)
leading_ws_info_slow :: #force_no_inline proc "contextless" (line: []u8, p, clusters_in, byte_len_in, limit: int) -> (clusters, byte_len: int, is_blank: bool) #no_bounds_check {
	context = runtime.default_context()
	clusters, byte_len = clusters_in, byte_len_in
	it := utf8.decode_grapheme_iterator_make(string(line[p:]))
	for {
		cluster, _, ok := utf8.decode_grapheme_iterate(&it)
		if !ok {
			return clusters, byte_len, true
		}
		r, rn := utf8.decode_rune_in_string(cluster)
		if rn != len(cluster) || !unicode.is_space(r) {
			return clusters, byte_len, false
		}
		if limit == 0 || clusters < limit {
			byte_len += len(cluster)
		}
		clusters += 1
	}
}

// Extracts the body slice (between opening marker's `\n` and closing marker's preceding `\n`)
// and computes the minimum leading Unicode whitespace grapheme count for `<<-` heredocs.
@(private, require_results)
heredoc_body_and_indent :: proc "contextless" (raw: []u8, indented: bool) -> (body: []u8, min_indent: int, ok: bool) #no_bounds_check {
	first_nl := kernel.index_byte(raw, '\n')
	if first_nl < 0 {
		return nil, 0, false
	}
	last_rel := kernel.last_index_byte(raw[first_nl:], '\n')
	if last_rel < 0 {
		return nil, 0, false
	}
	last_nl := first_nl + last_rel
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
		rel := kernel.index_byte(body[p:], '\n')
		line_nl := p + rel if rel >= 0 else len(body)
		content_hi := line_nl - 1 if (line_nl > line_lo && body[line_nl - 1] == '\r') else line_nl
		spaces, _, is_blank := leading_ws_info(body[line_lo:content_hi], 0)
		if !is_blank && (!found || spaces < min_spaces) {
			min_spaces = spaces
			found = true
		}
		// Skip balanced `${...}` / `%{...}` spans so interior lines do not affect `min_indent`.
		q := line_lo
		for q < line_nl {
			ch := body[q]
			if (ch == '$' || ch == '%') && q + 2 < len(body) && body[q + 1] == ch && body[q + 2] == '{' {
				q += 3
				continue
			}
			if (ch == '$' || ch == '%') && q + 1 < len(body) && body[q + 1] == '{' {
				tpl_end, tok_ok := config.skip_hcl_template_span(body, q)
				if !tok_ok {
					return nil, 0, false
				}
				q = tpl_end
				if q > line_nl {
					next_rel := kernel.index_byte(body[q:], '\n')
					line_nl = q + next_rel if next_rel >= 0 else len(body)
				}
				continue
			}
			q += 1
		}
		p = line_nl + 1 if line_nl < len(body) else len(body)
	}
	return body, min_spaces if found else 0, true
}

// Allocation-free streaming decoder for HCL2 raw spans, quoted strings, and `<<`/`<<-` heredocs.
@(private = "file")
Hcl_Stream :: struct {
	kind:          u8, // 0 = raw slice, 1 = double-quoted, 2 = heredoc
	bad:           bool,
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
		return {bad = true}
	}
	if !tape.text_decodes(t) {
		return {kind = 0, body = src[t.lo:][:t.n]}
	}
	if (t.spelling & SPELLING_HEREDOC_MASK) == 0 {
		return {kind = 1, qs = config.quoted_stream_init(src, t, .Hcl)}
	}
	body, min_indent, ok := heredoc_body_and_indent(src[t.lo:][:t.n], (t.spelling & SPELLING_HEREDOC_INDENT) != 0)
	if !ok {
		return {kind = 2, bad = true}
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
		in_tpl := r.tpl_end > 0
		limit := r.tpl_end if in_tpl else n
		i := r.pos
		if i >= limit {
			if in_tpl {
				r.tpl_end = 0
				continue
			}
			return nil, false
		}
		if r.at_line_start {
			if !in_tpl && r.min_indent > 0 {
				le := i
				for le < limit && body[le] != '\n' {
					le += 1
				}
				ce := le - 1 if (le > i && body[le - 1] == '\r') else le
				if _, strip_b, is_blank := leading_ws_info(body[i:ce], r.min_indent); !is_blank {
					i += strip_b
				}
			}
			r.at_line_start = false
			r.pos = i
			if i >= limit {
				if in_tpl {
					r.tpl_end = 0
					continue
				}
				return nil, false
			}
		}
		ch := body[i]
		if ch == '\r' && i + 1 < limit && body[i + 1] == '\n' {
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
		if !in_tpl {
			if (ch == '$' || ch == '%') && i + 2 < n && body[i + 1] == ch && body[i + 2] == '{' {
				r.lit[0] = ch
				r.lit[1] = '{'
				r.pos = i + 3
				return r.lit[:2], true
			}
			if (ch == '$' || ch == '%') && i + 1 < n && body[i + 1] == '{' {
				tpl_end, tok_ok := config.skip_hcl_template_span(body, i)
				if !tok_ok {
					r.bad = true
					r.pos = n
					return nil, false
				}
				r.tpl_end = tpl_end
				continue
			}
		}
		seg := i
		i += 1
		if in_tpl {
			for i < limit && body[i] != '\n' && body[i] != '\r' {
				i += 1
			}
		} else {
			for i < limit && body[i] != '$' && body[i] != '%' && body[i] != '\n' && body[i] != '\r' {
				i += 1
			}
		}
		r.pos = i
		return body[seg:i], true
	}
}

// Decodes a raw HCL2 heredoc span (`<<MARKER\n...\nMARKER`) into `buf` without allocating:
// - Splits lines strictly on `\n` (normalizing `\r\n` to `\n` while preserving bare `\r`).
// - For `indented` (`<<-`), computes the minimum leading Unicode whitespace grapheme count across
//   non-blank literal lines and strips it per line (leaving whitespace-only and `${...}` lines untouched).
// - Unescapes `$${` -> `${` and `%%{` -> `%{` in literal template text while preserving balanced `${...}` / `%{...}`
//   (including nested strings, nested templates, comments, and nested heredocs via `config.skip_hcl_template_span`).
@(private, require_results)
decode_heredoc_into :: proc "contextless" (raw: []u8, buf: []u8, indented: bool) -> (s: string, ok: bool) #no_bounds_check {
	body, min_indent, bok := heredoc_body_and_indent(raw, indented)
	if !bok {
		return "", false
	}
	st := Hcl_Stream{kind = 2, body = body, min_indent = min_indent, at_line_start = true}
	s, ok = tape.stream_text_decoded(&st, buf, hcl_stream_next)
	if st.bad {
		return "", false
	}
	return s, ok
}

@(private)
same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	if ((t.spelling ~ o.spelling) & SPELLING_EXPR_KEY) != 0 {
		return false
	}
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
		if len(doc.nodes) == 0 || (doc.root_close == 0 && (len(doc.src) > 0 || doc.flags & {.Cut, .Stopped} != {})) || doc.root_close > u64(len(doc.src)) {
			return 0, false
		}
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
		cur := doc.nodes[k]
		if cur.role == .Key {
			k += 1
			continue
		}
		if cur.kind <= .Plain {
			_, hi := hcl_value_span(doc.src, cur)
			max_hi = max(max_hi, hi)
			k += 1
			continue
		}
		cur_style := cur.spelling & tape.CONTAINER_STYLE
		if cur_style == STYLE_LITERAL || cur_style == STYLE_BLOCK {
			if ce, ok := scan_balanced_end(doc.src, cur.lo); ok && ce > max_hi {
				max_hi = ce
			}
			k = tape.node_after(doc, k)
			continue
		}
		max_hi = max(max_hi, cur.lo)
		k += 1
	}
	return max_hi, true
}

// Finds 1 byte past the matching closing `]` or `}` for the delimiter at `open_lo`,
// skipping strings, heredocs, and comments.
@(private)
scan_balanced_end :: proc "contextless" (src: []u8, open_lo: u64) -> (u64, bool) #no_bounds_check {
	n := len(src)
	if open_lo >= u64(n) {
		return 0, false
	}
	p := int(open_lo)
	if src[p] != '[' && src[p] != '{' {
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
		case '#', '/':
			next_p, _, cok := skip_ign_raw(src, p)
			if !cok {
				return u64(n), false
			}
			if next_p == p {
				p += 1
			} else {
				p = next_p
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
			end, ok := config.skip_hcl_template_span(src, p)
			if !ok {
				return n
			}
			p = end
			continue
		}
		p += 1
	}
	return n
}

@(private)
mark_hcl_facts :: #force_inline proc "contextless" (doc: ^tape.Document, has_templates: bool) {
	doc.flags += {.Styles}
	if len(doc.nodes) > 0 {
		doc.present += {.Style}
	}
	if has_templates {
		doc.flags += {.Templates}
		doc.present += {.Template_Syntax}
	}
}

@(private, cold)
spelled_present :: proc "contextless" (doc: tape.Document, err: tape.Error) -> (tape.Document, tape.Error) {
	out, e := build.spelled_present(doc, err)
	if e != nil || len(out.nodes) == 0 {
		return out, e
	}
	has_tpl := false
	for n in out.nodes {
		if n.kind == .String && n.spelling & tape.SPELLING_TEMPLATE != 0 {
			has_tpl = true
			break
		}
	}
	mark_hcl_facts(&out, has_tpl)
	return out, nil
}
