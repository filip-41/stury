package config

import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Shared writer primitives for line-oriented text configuration formats:
// `#`/`;` comment fact emission and SIMD-accelerated double-quoted string / HCL template spelling.

@(private = "file")
put_str :: #force_inline proc(out: ^write.Out, s: string) {
	write.put(out, transmute([]u8)s)
}

@(private = "file")
effective_comment_prefix :: #force_inline proc "contextless" (doc: ^tape.Document, f: tape.Fact, preserve_semi: bool) -> u8 {
	if preserve_semi && doc != nil && .Held not_in doc.flags && tape.fact_lead(f.spelling) > 0 && f.lo < u64(len(doc.src)) && doc.src[f.lo] == ';' {
		return ';'
	}
	return '#'
}

// Writes comment facts of `KIND` (default `.Comment`, or `.Comment_Foot`) attached to `node`, each ending with `\n`.
// Returns true if at least one comment line was emitted.
write_comments :: #force_inline proc(w: ^write.Tree, out: ^write.Out, node: tape.Node_Index, indent: string, kind: tape.Fact_Kind = .Comment, preserve_semi := false) -> (wrote: bool) {
	if kind not_in w.doc.present {
		return false
	}
	for f in tape.facts_of(w.doc, node) {
		if f.kind != kind {
			continue
		}
		write_comment_body(w.doc, f, out, indent, effective_comment_prefix(w.doc, f, preserve_semi))
		wrote = true
	}
	return wrote
}

// Writes the first single-line `.Comment_Inline` fact attached to `node` as ` # body`, if present.
// Any multi-line or extra `.Comment_Inline` fact that cannot be placed inline is recorded in `w.dropped`.
write_inline_comment :: proc(w: ^write.Tree, out: ^write.Out, node: tape.Node_Index, preserve_semi := false) -> (wrote: bool) {
	if .Comment_Inline not_in w.doc.present {
		return false
	}
	for f in tape.facts_of(w.doc, node) {
		if f.kind != .Comment_Inline {
			continue
		}
		body := string(tape.fact_body(w.doc, f))
		if wrote || has_line_break(body) {
			w.dropped += {.Comment_Inline}
			continue
		}
		write.put_byte(out, ' ')
		write.put_byte(out, effective_comment_prefix(w.doc, f, preserve_semi))
		if len(body) > 0 && body[0] != ' ' && body[0] != '\t' {
			write.put_byte(out, ' ')
		}
		put_str(out, body)
		wrote = true
	}
	return wrote
}

@(private = "file")
write_comment_body :: proc(doc: ^tape.Document, f: tape.Fact, out: ^write.Out, indent: string, prefix: u8) {
	body := string(tape.fact_body(doc, f))
	i := 0
	for {
		start := i
		for i < len(body) && body[i] != '\n' && body[i] != '\r' {
			i += 1
		}
		seg := body[start:i]
		if len(indent) > 0 {
			put_str(out, indent)
		}
		write.put_byte(out, prefix)
		if len(seg) > 0 && seg[0] != ' ' && seg[0] != '\t' {
			write.put_byte(out, ' ')
		}
		put_str(out, seg)
		write.put_byte(out, '\n')
		if i >= len(body) {
			break
		}
		i = step_eol(transmute([]u8)body, i)
		if i >= len(body) {
			break
		}
	}
}

has_line_break :: #force_inline proc "contextless" (s: string) -> bool #no_bounds_check {
	for i in 0 ..< len(s) {
		if s[i] == '\n' || s[i] == '\r' {
			return true
		}
	}
	return false
}

// Writes `s` as a double-quoted string into `out` using SIMD bulk copies for clean ASCII runs.
// When `ascii` is true, non-ASCII code points are escaped as `\uXXXX` (or UTF-16 surrogate pairs).
// When `escape_hcl_templates` is true, `\b`/`\f` use `\u0008`/`\u000c` (strict HCL2) and `${`/`%{`
// are escaped as `$${`/`%%{`. Control byte `0x7F` (DEL) always escapes as `\u007f`.
write_double_quoted :: proc(out: ^write.Out, s: string, ascii: bool, escape_hcl_templates := false) #no_bounds_check {
	write.put_byte(out, '"')
	write_double_quoted_body(out, s, ascii, escape_hcl_templates, escape_hcl_templates)
	write.put_byte(out, '"')
}

// Writes the escaped interior of a double-quoted string (without surrounding quotes) into `out`.
// When `hcl_ctrl` is true, `\b`/`\f` use `\u0008`/`\u000c` (HCL2); when `escape_hcl_templates` is true, `${`/`%{` double to `$${`/`%%{`.
write_double_quoted_body :: proc(out: ^write.Out, s: string, ascii: bool, escape_hcl_templates := false, hcl_ctrl := false) #no_bounds_check {
	raw := transmute([]u8)s
	n := len(raw)
	i := 0
	for i < n {
		run := clean_hcl_quoted_ascii(raw[i:]) if escape_hcl_templates else clean_quoted_ascii(raw[i:])
		if run > 0 {
			put_str(out, s[i : i + run])
			i += run
			if i >= n {
				break
			}
		}
		b := raw[i]
		if b >= 0x80 {
			if !ascii {
				start := i
				i += 1
				for i < n && raw[i] >= 0x80 {
					i += 1
				}
				put_str(out, s[start:i])
				continue
			}
			r, rlen := utf8.decode_rune_in_string(s[i:])
			if rlen <= 0 {
				rlen = 1
			}
			esc_buf: [12]u8 = ---
			write.put(out, unicode_escape_bytes(r, &esc_buf, hcl_ctrl))
			i += rlen
			continue
		}
		if escape_hcl_templates && (b == '$' || b == '%') {
			if i + 1 < n && raw[i + 1] == '{' {
				write.put_byte(out, b)
				write.put_byte(out, b)
				write.put_byte(out, '{')
				i += 2
				continue
			}
			write.put_byte(out, b)
			i += 1
			continue
		}
		switch b {
		case '"':  put_str(out, `\"`)
		case '\\': put_str(out, `\\`)
		case '\n': put_str(out, `\n`)
		case '\r': put_str(out, `\r`)
		case '\t': put_str(out, `\t`)
		case '\b': put_str(out, `\u0008` if hcl_ctrl else `\b`)
		case '\f': put_str(out, `\u000c` if hcl_ctrl else `\f`)
		case:
			esc := [6]u8{'\\', 'u', '0', '0', spell.HEX_LOWER[b >> 4], spell.HEX_LOWER[b & 0x0F]}
			write.put(out, esc[:])
		}
		i += 1
	}
}

// Appends `s` as a double-quoted string into dynamic byte buffer `out` (cold editor path).
append_double_quoted :: proc(out: ^[dynamic]u8, s: string, ascii: bool, escape_hcl_templates := false) -> runtime.Allocator_Error #no_bounds_check {
	if !ascii && !escape_hcl_templates {
		return spell.append_quoted_escaped(out, s, '"')
	}
	if len(out) > max(int) - 2 || len(s) > max(int) - len(out) - 2 {
		return .Out_Of_Memory
	}
	non_zero_reserve(out, len(out) + len(s) + 2) or_return
	append(out, '"') or_return
	raw := transmute([]u8)s
	n := len(raw)
	i := 0
	for i < n {
		run := clean_hcl_quoted_ascii(raw[i:]) if escape_hcl_templates else clean_quoted_ascii(raw[i:])
		if run > 0 {
			append(out, ..raw[i : i + run]) or_return
			i += run
			if i >= n {
				break
			}
		}
		b := raw[i]
		if b >= 0x80 {
			if !ascii {
				start := i
				i += 1
				for i < n && raw[i] >= 0x80 {
					i += 1
				}
				append(out, ..raw[start:i]) or_return
				continue
			}
			r, rlen := utf8.decode_rune_in_string(s[i:])
			if rlen <= 0 {
				rlen = 1
			}
			esc_buf: [12]u8 = ---
			append(out, ..unicode_escape_bytes(r, &esc_buf, escape_hcl_templates)) or_return
			i += rlen
			continue
		}
		if escape_hcl_templates && (b == '$' || b == '%') {
			if i + 1 < n && raw[i + 1] == '{' {
				append(out, b, b, '{') or_return
				i += 2
				continue
			}
			append(out, b) or_return
			i += 1
			continue
		}
		switch b {
		case '"':  append(out, `\"`) or_return
		case '\\': append(out, `\\`) or_return
		case '\n': append(out, `\n`) or_return
		case '\r': append(out, `\r`) or_return
		case '\t': append(out, `\t`) or_return
		case '\b': append(out, `\u0008` if escape_hcl_templates else `\b`) or_return
		case '\f': append(out, `\u000c` if escape_hcl_templates else `\f`) or_return
		case:
			esc := [6]u8{'\\', 'u', '0', '0', spell.HEX_LOWER[b >> 4], spell.HEX_LOWER[b & 0x0F]}
			append(out, ..esc[:]) or_return
		}
		i += 1
	}
	append(out, '"') or_return
	return nil
}

// Formats rune `r` as `\uXXXX`, `\UXXXXXXXX` (when `hcl` is true), or UTF-16 surrogate pair `\uXXXX\uYYYY`.
@(private = "file", cold)
unicode_escape_bytes :: #force_no_inline proc "contextless" (r: rune, buf: ^[12]u8, hcl := false) -> []u8 #no_bounds_check {
	cp := u32(r)
	if cp <= 0xFFFF {
		buf[0], buf[1] = '\\', 'u'
		buf[2] = spell.HEX_LOWER[(cp >> 12) & 0xF]
		buf[3] = spell.HEX_LOWER[(cp >> 8) & 0xF]
		buf[4] = spell.HEX_LOWER[(cp >> 4) & 0xF]
		buf[5] = spell.HEX_LOWER[cp & 0xF]
		return buf[:6]
	}
	if hcl {
		buf[0], buf[1] = '\\', 'U'
		#unroll for k in 0 ..< 8 {
			buf[2 + k] = spell.HEX_LOWER[(cp >> uint(28 - 4 * k)) & 0xF]
		}
		return buf[:10]
	}
	adj := cp - 0x10000
	hi := u32(0xD800) | (adj >> 10)
	lo := u32(0xDC00) | (adj & 0x3FF)
	buf[0], buf[1] = '\\', 'u'
	buf[2] = spell.HEX_LOWER[(hi >> 12) & 0xF]
	buf[3] = spell.HEX_LOWER[(hi >> 8) & 0xF]
	buf[4] = spell.HEX_LOWER[(hi >> 4) & 0xF]
	buf[5] = spell.HEX_LOWER[hi & 0xF]
	buf[6], buf[7] = '\\', 'u'
	buf[8] = spell.HEX_LOWER[(lo >> 12) & 0xF]
	buf[9] = spell.HEX_LOWER[(lo >> 8) & 0xF]
	buf[10] = spell.HEX_LOWER[(lo >> 4) & 0xF]
	buf[11] = spell.HEX_LOWER[lo & 0xF]
	return buf[:12]
}

// Writes a balanced `${...}` / `%{...}` live template span, escaping non-ASCII code points inside nested
// string literals when `ascii` is true while preserving comments and nested heredocs intact.
write_hcl_template_span :: proc(out: ^write.Out, span: string, ascii: bool) #no_bounds_check {
	raw := transmute([]u8)span
	if !ascii || len(raw) < 2 || kernel.ascii_prefix(raw) == len(raw) {
		put_str(out, span)
		return
	}
	st := Hcl_Template_State{sp = 1, i = 2}
	seg := 0
	for {
		pos, paused, _ := step_hcl_template_span(raw, &st, true)
		if !paused {
			break
		}
		if pos > seg {
			put_str(out, span[seg:pos])
		}
		r, rlen := utf8.decode_rune_in_string(span[pos:])
		if rlen <= 0 {
			rlen = 1
		}
		esc_buf: [12]u8 = ---
		write.put(out, unicode_escape_bytes(r, &esc_buf, true))
		st.i = pos + rlen
		seg = st.i
	}
	if seg < len(span) {
		put_str(out, span[seg:])
	}
}
