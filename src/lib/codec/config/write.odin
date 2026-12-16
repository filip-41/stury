package config

import "base:intrinsics"
import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Shared writer primitives for line-oriented text configuration formats:
// `#`/`;` comment fact emission, register-hoisted fast buffer helpers,
// and SIMD-accelerated double-quoted string / HCL template spelling.

// Writable bytes guaranteed ahead of `p` on register-hoisted fast writer paths (`dotenv`, `ini`).
FAST_WRITE_SLOP :: 512
#assert(FAST_WRITE_SLOP <= write.ROOM_MAX)

fast_buf_reload :: #force_inline proc "contextless" (out: ^write.Out, oom: [^]u8) -> (buf, p, limit: [^]u8) #no_bounds_check {
	if intrinsics.expect(out.err != nil || out.buf == nil, false) {
		return oom, oom, oom
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - FAST_WRITE_SLOP, 0):]
}

fast_buf_grow :: #force_no_inline proc(out: ^write.Out, oom, buf, p: [^]u8, need: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	if intrinsics.expect(out.err != nil, false) {
		return oom, oom, oom
	}
	out.cursor = int(intrinsics.ptr_sub(p, buf))
	q := write.room(out, need)
	if intrinsics.expect(q == nil, false) {
		return oom, oom, oom
	}
	return out.buf, q, out.buf[max(out.size - FAST_WRITE_SLOP, 0):]
}

fast_buf_sync :: #force_inline proc "contextless" (out: ^write.Out, buf, p: [^]u8) {
	if out.err == nil {
		out.cursor = int(intrinsics.ptr_sub(p, buf))
	}
}

@(private = "file")
put_str :: #force_inline proc(out: ^write.Out, s: string) {
	write.put(out, transmute([]u8)s)
}

// Writes leading `.Comment` facts attached to `node`, each prefixed with `indent` and `prefix` (e.g. `#`).
// Returns true if at least one comment line was emitted.
write_comments_before :: proc(w: ^write.Tree, out: ^write.Out, node: tape.Node_Index, indent: string, prefix: u8 = '#') -> (wrote: bool) {
	if .Comment not_in w.doc.present {
		return false
	}
	for f in tape.facts_of(w.doc, node) {
		if f.kind != .Comment {
			continue
		}
		write_comment_body(w.doc, f, out, indent, prefix, true)
		wrote = true
	}
	return wrote
}

// Writes the first single-line `.Comment_Inline` fact attached to `node` as ` # body`, if present.
// Any multi-line or extra `.Comment_Inline` fact that cannot be placed inline is recorded in `w.dropped`.
write_inline_comment :: proc(w: ^write.Tree, out: ^write.Out, node: tape.Node_Index, prefix: u8 = '#') -> (wrote: bool) {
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
		write.put_byte(out, prefix)
		if len(body) > 0 && body[0] != ' ' && body[0] != '\t' {
			write.put_byte(out, ' ')
		}
		put_str(out, body)
		wrote = true
	}
	return wrote
}

// Writes `.Comment_Foot` facts attached to container `node` (after its last child), each ending with `\n`.
write_foot_comments :: proc(w: ^write.Tree, out: ^write.Out, node: tape.Node_Index, indent: string, prefix: u8 = '#') -> (wrote: bool) {
	if .Comment_Foot not_in w.doc.present {
		return false
	}
	for f in tape.facts_of(w.doc, node) {
		if f.kind != .Comment_Foot {
			continue
		}
		write_comment_body(w.doc, f, out, indent, prefix, true)
		wrote = true
	}
	return wrote
}

@(private = "file")
write_comment_body :: proc(doc: ^tape.Document, f: tape.Fact, out: ^write.Out, indent: string, prefix: u8, newline: bool) {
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
		if newline || i < len(body) {
			write.put_byte(out, '\n')
		}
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

@(private = "file", rodata)
INDENT_SPACES := "                                "

// Writes `depth` indentation levels into `out` according to `opts` (`tab` or `indent` spaces).
write_indent :: #force_inline proc(out: ^write.Out, depth: int, opts: write.Options) {
	if depth <= 0 {
		return
	}
	if opts.tab {
		for _ in 0 ..< depth {
			write.put_byte(out, '\t')
		}
		return
	}
	spaces := int(opts.indent)
	if spaces <= 0 {
		spaces = 2
	}
	total := depth * spaces
	for total > 0 {
		take := min(total, len(INDENT_SPACES))
		put_str(out, INDENT_SPACES[:take])
		total -= take
	}
}

@(private = "file", rodata)
HEX_LOWER := "0123456789abcdef"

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
			write.put(out, unicode_escape_bytes(r, &esc_buf))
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
			esc := [6]u8{'\\', 'u', '0', '0', HEX_LOWER[b >> 4], HEX_LOWER[b & 0x0F]}
			write.put(out, esc[:])
		}
		i += 1
	}
}

// Appends `s` as a double-quoted string into dynamic byte buffer `out` (cold editor path).
append_double_quoted :: proc(out: ^[dynamic]u8, s: string, ascii: bool, escape_hcl_templates := false) -> runtime.Allocator_Error {
	alloc := out.allocator if out.allocator.procedure != nil else context.allocator
	tmp: write.Out
	write.out_start(&tmp, alloc, {}, len(s) + 16) or_return
	defer write.out_drop(&tmp)
	write_double_quoted(&tmp, s, ascii, escape_hcl_templates)
	if tmp.err != nil {
		if aerr, ok := tmp.err.(runtime.Allocator_Error); ok {
			return aerr
		}
		return .Out_Of_Memory
	}
	append(out, ..tmp.buf[:tmp.cursor]) or_return
	return nil
}

// Formats rune `r` as `\uXXXX` (or UTF-16 surrogate pair `\uXXXX\uYYYY`) into `buf`.
unicode_escape_bytes :: proc "contextless" (r: rune, buf: ^[12]u8) -> []u8 #no_bounds_check {
	cp := u32(r)
	if cp <= 0xFFFF {
		buf[0], buf[1] = '\\', 'u'
		buf[2] = HEX_LOWER[(cp >> 12) & 0xF]
		buf[3] = HEX_LOWER[(cp >> 8) & 0xF]
		buf[4] = HEX_LOWER[(cp >> 4) & 0xF]
		buf[5] = HEX_LOWER[cp & 0xF]
		return buf[:6]
	}
	adj := cp - 0x10000
	hi := u32(0xD800) | (adj >> 10)
	lo := u32(0xDC00) | (adj & 0x3FF)
	buf[0], buf[1] = '\\', 'u'
	buf[2] = HEX_LOWER[(hi >> 12) & 0xF]
	buf[3] = HEX_LOWER[(hi >> 8) & 0xF]
	buf[4] = HEX_LOWER[(hi >> 4) & 0xF]
	buf[5] = HEX_LOWER[hi & 0xF]
	buf[6], buf[7] = '\\', 'u'
	buf[8] = HEX_LOWER[(lo >> 12) & 0xF]
	buf[9] = HEX_LOWER[(lo >> 8) & 0xF]
	buf[10] = HEX_LOWER[(lo >> 4) & 0xF]
	buf[11] = HEX_LOWER[lo & 0xF]
	return buf[:12]
}

// Writes a balanced `${...}` / `%{...}` live template span, escaping non-ASCII code points inside nested
// string literals when `ascii` is true while preserving comments and nested heredocs intact.
write_hcl_template_span :: proc(out: ^write.Out, span: string, ascii: bool) #no_bounds_check {
	raw := transmute([]u8)span
	if !ascii || kernel.ascii_prefix(raw) == len(raw) || len(raw) < 2 {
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
		write.put(out, unicode_escape_bytes(r, &esc_buf))
		st.i = pos + rlen
		seg = st.i
	}
	if seg < len(span) {
		put_str(out, span[seg:])
	}
}
