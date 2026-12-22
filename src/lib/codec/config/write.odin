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
effective_comment_prefix :: #force_inline proc "contextless" (doc: ^tape.Document, f: tape.Fact, preserve_semi: bool, prefix: string, alt_prefix: u8, alt_buf: ^[1]u8) -> string {
	alt := alt_prefix if alt_prefix != 0 else (u8(';') if preserve_semi else u8(0))
	if alt != 0 && doc != nil && .Held not_in doc.flags && tape.fact_lead(f.spelling) > 0 && f.lo < u64(len(doc.src)) && doc.src[f.lo] == alt {
		alt_buf[0] = alt
		return string(alt_buf[:])
	}
	return prefix if len(prefix) > 0 else "#"
}

// Writes comment facts of `KIND` (default `.Comment`, or `.Comment_Foot`) attached to `node`, each ending with `\n`.
// Returns true if at least one comment line was emitted.
write_comments :: #force_inline proc(w: ^write.Tree, out: ^write.Out, node: tape.Node_Index, indent: string, kind: tape.Fact_Kind = .Comment, preserve_semi := false, prefix := "#", alt_prefix: u8 = 0) -> (wrote: bool) {
	if kind not_in w.doc.present {
		return false
	}
	alt_buf: [1]u8
	for f in tape.facts_of(w.doc, node) {
		if f.kind != kind {
			continue
		}
		write_comment_body(w.doc, f, out, indent, effective_comment_prefix(w.doc, f, preserve_semi, prefix, alt_prefix, &alt_buf))
		wrote = true
	}
	return wrote
}

// Writes the first single-line `.Comment_Inline` fact attached to `node` as ` <prefix> body`, if present.
// Any multi-line or extra `.Comment_Inline` fact that cannot be placed inline is recorded in `w.dropped`.
write_inline_comment :: proc(w: ^write.Tree, out: ^write.Out, node: tape.Node_Index, preserve_semi := false, prefix := "#", alt_prefix: u8 = 0) -> (wrote: bool) {
	if .Comment_Inline not_in w.doc.present {
		return false
	}
	alt_buf: [1]u8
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
		put_str(out, effective_comment_prefix(w.doc, f, preserve_semi, prefix, alt_prefix, &alt_buf))
		if len(body) > 0 && body[0] != ' ' && body[0] != '\t' {
			write.put_byte(out, ' ')
		}
		put_str(out, body)
		wrote = true
	}
	return wrote
}

@(private = "file")
write_comment_body :: proc(doc: ^tape.Document, f: tape.Fact, out: ^write.Out, indent: string, prefix: string) {
	rem := tape.fact_body(doc, f)
	for {
		seg, rest, more := write.next_comment_line(rem)
		if len(indent) > 0 {
			put_str(out, indent)
		}
		put_str(out, prefix)
		if len(seg) > 0 && seg[0] != ' ' && seg[0] != '\t' {
			write.put_byte(out, ' ')
		}
		write.put(out, seg)
		write.put_byte(out, '\n')
		if !more || len(rest) == 0 {
			break
		}
		rem = rest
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

// Marks key-attached comments and unplaceable comment facts (root inline, scalar foot) as dropped.
drop_unplaced_comments :: proc(w: ^write.Tree, root: tape.Node_Index) {
	if !write.tree_facts(w) {
		return
	}
	for k := w.first; k < len(w.facts) && w.facts[k].node < w.end; k += 1 {
		f := w.facts[k]
		if f.kind not_in w.holds || f.kind not_in tape.COMMENTS {
			continue
		}
		nd := w.nodes[f.node]
		if nd.role == .Key {
			w.dropped += {f.kind}
		} else if f.node == root && f.kind == .Comment_Inline {
			w.dropped += {.Comment_Inline}
		} else if nd.kind < .Array && f.kind == .Comment_Foot {
			w.dropped += {.Comment_Foot}
		}
	}
}

@(private = "file")
dst_put_bytes :: #force_inline proc(dst: $D, b: []u8) -> runtime.Allocator_Error {
	when D == ^write.Out { write.put(dst, b); return nil } else { _, err := append(dst, ..b); return err }
}

@(private = "file")
dst_put_byte :: #force_inline proc(dst: $D, b: u8) -> runtime.Allocator_Error {
	when D == ^write.Out { write.put_byte(dst, b); return nil } else { _, err := append(dst, b); return err }
}

@(private = "file")
emit_double_quoted_body :: #force_inline proc(dst: $D, s: string, ascii, escape_hcl_templates, hcl_ctrl: bool) -> runtime.Allocator_Error #no_bounds_check {
	raw := transmute([]u8)s
	n, i := len(raw), 0
	for i < n {
		run := clean_hcl_quoted_ascii(raw[i:]) if escape_hcl_templates else clean_quoted_ascii(raw[i:])
		if run > 0 {
			dst_put_bytes(dst, raw[i : i + run]) or_return
			i += run
			if i >= n { break }
		}
		b := raw[i]
		if b >= 0x80 {
			if !ascii {
				start := i
				for i += 1; i < n && raw[i] >= 0x80; i += 1 {}
				dst_put_bytes(dst, raw[start:i]) or_return
				continue
			}
			r, rlen := utf8.decode_rune_in_string(s[i:])
			if rlen <= 0 { rlen = 1 }
			esc_buf: [12]u8 = ---
			dst_put_bytes(dst, unicode_escape_bytes(r, &esc_buf, hcl_ctrl)) or_return
			i += rlen
			continue
		}
		if escape_hcl_templates && (b == '$' || b == '%') {
			if i + 1 < n && raw[i + 1] == '{' {
				seq := [3]u8{b, b, '{'}
				dst_put_bytes(dst, seq[:]) or_return
				i += 2
				continue
			}
			dst_put_byte(dst, b) or_return
			i += 1
			continue
		}
		switch b {
		case '"':  dst_put_bytes(dst, transmute([]u8)string(`\"`)) or_return
		case '\\': dst_put_bytes(dst, transmute([]u8)string(`\\`)) or_return
		case '\n': dst_put_bytes(dst, transmute([]u8)string(`\n`)) or_return
		case '\r': dst_put_bytes(dst, transmute([]u8)string(`\r`)) or_return
		case '\t': dst_put_bytes(dst, transmute([]u8)string(`\t`)) or_return
		case '\b': dst_put_bytes(dst, transmute([]u8)(string(`\u0008`) if hcl_ctrl else string(`\b`))) or_return
		case '\f': dst_put_bytes(dst, transmute([]u8)(string(`\u000c`) if hcl_ctrl else string(`\f`))) or_return
		case:
			esc := [6]u8{'\\', 'u', '0', '0', spell.HEX_LOWER[b >> 4], spell.HEX_LOWER[b & 0x0F]}
			dst_put_bytes(dst, esc[:]) or_return
		}
		i += 1
	}
	return nil
}

// Writes the escaped interior of a double-quoted string (without surrounding quotes) into `out`.
// When `hcl_ctrl` is true, `\b`/`\f` use `\u0008`/`\u000c` (HCL2); when `escape_hcl_templates` is true, `${`/`%{` double to `$${`/`%%{`.
write_double_quoted_body :: proc(out: ^write.Out, s: string, ascii: bool, escape_hcl_templates := false, hcl_ctrl := false) #no_bounds_check {
	_ = emit_double_quoted_body(out, s, ascii, escape_hcl_templates, hcl_ctrl)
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
	emit_double_quoted_body(out, s, ascii, escape_hcl_templates, escape_hcl_templates) or_return
	append(out, '"') or_return
	return nil
}

// Formats rune `r` as `\uXXXX`, `\UXXXXXXXX` (when `hcl` is true), or UTF-16 surrogate pair `\uXXXX\uYYYY`.
@(cold)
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

@(private = "file")
emit_hcl_template_span :: #force_inline proc(dst: $D, span: string, ascii: bool) -> runtime.Allocator_Error #no_bounds_check {
	raw := transmute([]u8)span
	if !ascii || len(raw) < 2 || kernel.ascii_prefix(raw) == len(raw) {
		return dst_put_bytes(dst, raw)
	}
	st := Hcl_Template_State{sp = 1, i = 2}
	seg := 0
	for {
		pos, paused, _ := step_hcl_template_span(raw, &st, true)
		if !paused { break }
		if pos > seg { dst_put_bytes(dst, raw[seg:pos]) or_return }
		r, rlen := utf8.decode_rune_in_string(span[pos:])
		if rlen <= 0 { rlen = 1 }
		esc_buf: [12]u8 = ---
		dst_put_bytes(dst, unicode_escape_bytes(r, &esc_buf, true)) or_return
		st.i = pos + rlen
		seg = st.i
	}
	if seg < len(span) { dst_put_bytes(dst, raw[seg:]) or_return }
	return nil
}

// Writes a balanced `${...}` / `%{...}` live template span, escaping non-ASCII code points inside nested
// string literals when `ascii` is true while preserving comments and nested heredocs intact.
write_hcl_template_span :: proc(out: ^write.Out, span: string, ascii: bool) #no_bounds_check {
	_ = emit_hcl_template_span(out, span, ascii)
}

// Emits an HCL double-quoted string with live `${...}` / `%{...}` template spans preserved into `dst`.
emit_hcl_quoted_template :: proc(dst: $D, s: string, ascii: bool) -> runtime.Allocator_Error #no_bounds_check {
	emit_body :: #force_inline proc(dst: D, s: string, ascii: bool) -> runtime.Allocator_Error {
		when D == ^write.Out {
			write_double_quoted_body(dst, s, ascii, true, true)
			return nil
		} else {
			return emit_double_quoted_body(dst, s, ascii, true, true)
		}
	}
	dst_put_byte(dst, '"') or_return
	raw := transmute([]u8)s
	seg, i, n := 0, 0, len(raw)
	for i < n {
		b := raw[i]
		if b == '$' || b == '%' {
			if i + 2 < n && raw[i + 1] == b && raw[i + 2] == '{' {
				emit_body(dst, s[seg:i], ascii) or_return
				dst_put_bytes(dst, raw[i : i + 3]) or_return
				i += 3
				seg = i
				continue
			}
			if i + 1 < n && raw[i + 1] == '{' {
				if end, ok := skip_hcl_template_span(raw, i); ok {
					emit_body(dst, s[seg:i], ascii) or_return
					emit_hcl_template_span(dst, s[i:end], ascii) or_return
					i = end
					seg = i
					continue
				}
			}
		}
		i += 1
	}
	emit_body(dst, s[seg:], ascii) or_return
	return dst_put_byte(dst, '"')
}

// Writes raw HCL double-quoted template interior `raw` into `out`, escaping only non-ASCII code points
// (as `\uXXXX` / `\UXXXXXXXX`) while preserving existing escapes, `$${`/`%%{`, and live `${...}`/`%{...}` spans.
write_hcl_raw_quoted_ascii :: proc(out: ^write.Out, raw: string) #no_bounds_check {
	raw_b := transmute([]u8)raw
	n := len(raw_b)
	if kernel.ascii_prefix(raw_b) == n {
		write.put(out, raw_b)
		return
	}
	seg, i := 0, 0
	for i < n {
		b := raw_b[i]
		if b >= 0x80 {
			if i > seg {
				write.put(out, raw_b[seg:i])
			}
			r, rlen := utf8.decode_rune_in_string(raw[i:])
			if rlen <= 0 { rlen = 1 }
			esc_buf: [12]u8 = ---
			write.put(out, unicode_escape_bytes(r, &esc_buf, true))
			i += rlen
			seg = i
			continue
		}
		if b == '$' || b == '%' {
			if i + 2 < n && raw_b[i + 1] == b && raw_b[i + 2] == '{' {
				i += 3
				continue
			}
			if i + 1 < n && raw_b[i + 1] == '{' {
				if end, ok := skip_hcl_template_span(raw_b, i); ok {
					if i > seg {
						write.put(out, raw_b[seg:i])
					}
					_ = emit_hcl_template_span(out, raw[i:end], true)
					i = end
					seg = i
					continue
				}
			}
		}
		i += 1
	}
	if seg < n {
		write.put(out, raw_b[seg:])
	}
}

// Buffered member entry for sorted object writers whose decoded keys may live in `w.scratch`.
Member_Item :: struct {
	val_node: tape.Node_Index,
	name:     string,
	buf_lo:   u32,
	buf_n:    u32,
	buffered: bool,
	exported: bool,
}

@(require_results)
copy_scratch_key :: #force_inline proc(w: ^write.Tree, key_buf: ^[dynamic]u8, kname: string, allocator: runtime.Allocator) -> (safe: string, err: runtime.Allocator_Error) {
	if !write.in_scratch(w, kname) {
		return kname, nil
	}
	if key_buf.allocator.procedure == nil {
		key_buf.allocator = allocator
	}
	clear(key_buf)
	append(key_buf, kname) or_return
	return string(key_buf^[:]), nil
}

@(require_results)
push_member_item :: #force_inline proc(
	w: ^write.Tree,
	items: ^[dynamic]Member_Item,
	key_buf: ^[dynamic]u8,
	vn: tape.Node_Index,
	kname: string,
	allocator: runtime.Allocator,
	exported := false,
) -> write.Error {
	item := Member_Item{val_node = vn, exported = exported}
	if write.in_scratch(w, kname) {
		if key_buf.allocator.procedure == nil {
			key_buf.allocator = allocator
		}
		item.buf_lo = u32(len(key_buf^))
		item.buf_n = u32(len(kname))
		item.buffered = true
		append(key_buf, kname) or_return
	} else {
		item.name = kname
	}
	append(items, item) or_return
	return nil
}

resolve_member_items :: proc "contextless" (items: []Member_Item, key_buf: []u8) {
	for &it in items {
		if it.buffered {
			it.name = string(key_buf[it.buf_lo:][:it.buf_n])
		}
	}
}

@(require_results)
read_table_key :: #force_inline proc(w: ^write.Tree, c: tape.Children, kn, root: tape.Node_Index) -> (kname: string, ref_node: tape.Node_Index, err: write.Error) {
	ref_node = kn if kn != tape.NO_NODE else root
	kok: bool
	if kn == tape.NO_NODE {
		kname, kok = write.text_of_token(w, tape.cell_key(w.reader, c))
	} else {
		if w.doc.nodes[kn].kind > .Plain {
			return "", ref_node, write.Refused{kn, .No_Spelling}
		}
		kname, kok = write.text_of(w, kn)
	}
	if !kok {
		return "", ref_node, w.err if w.err != nil else write.Refused{ref_node, .No_Spelling}
	}
	return kname, ref_node, nil
}
