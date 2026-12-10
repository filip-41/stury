package config

import "base:intrinsics"
import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Shared writer primitives for line-oriented text configuration formats:
// `#`/`;` comment fact emission, byte cloning for edits, register-hoisted fast buffer helpers,
// and SIMD-accelerated double-quoted string spelling.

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

// Allocates an exact-sized copy of `src` in `allocator`.
@(require_results)
clone_exact_bytes :: proc(src: []u8, allocator: runtime.Allocator) -> (out: []u8, err: runtime.Allocator_Error) {
	if len(src) == 0 {
		return nil, nil
	}
	out = make([]u8, len(src), allocator) or_return
	copy(out, src)
	return out, nil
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

@(private = "file")
has_line_break :: #force_inline proc "contextless" (s: string) -> bool #no_bounds_check {
	for i in 0 ..< len(s) {
		if s[i] == '\n' || s[i] == '\r' {
			return true
		}
	}
	return false
}

@(private = "file", rodata)
HEX_LOWER := "0123456789abcdef"

// Writes `s` as a double-quoted string into `out` using SIMD bulk copies for clean ASCII runs.
// When `ascii` is true, non-ASCII code points are escaped as `\uXXXX` (or UTF-16 surrogate pairs).
// Control byte `0x7F` (DEL) always escapes as `\u007f`.
write_double_quoted :: proc(out: ^write.Out, s: string, ascii: bool) #no_bounds_check {
	write.put_byte(out, '"')
	raw := transmute([]u8)s
	n := len(raw)
	i := 0
	for i < n {
		run := clean_quoted_ascii(raw[i:])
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
		switch b {
		case '"':  put_str(out, `\"`)
		case '\\': put_str(out, `\\`)
		case '\n': put_str(out, `\n`)
		case '\r': put_str(out, `\r`)
		case '\t': put_str(out, `\t`)
		case '\b': put_str(out, `\b`)
		case '\f': put_str(out, `\f`)
		case:
			esc := [6]u8{'\\', 'u', '0', '0', HEX_LOWER[b >> 4], HEX_LOWER[b & 0x0F]}
			write.put(out, esc[:])
		}
		i += 1
	}
	write.put_byte(out, '"')
}

// Appends `s` as a double-quoted string into dynamic byte buffer `out` (used by editors without allocating `write.Out`).
append_double_quoted :: proc(out: ^[dynamic]u8, s: string, ascii: bool) -> runtime.Allocator_Error {
	append(out, '"') or_return
	raw := transmute([]u8)s
	n := len(raw)
	i := 0
	for i < n {
		run := clean_quoted_ascii(raw[i:])
		if run > 0 {
			append(out, s[i : i + run]) or_return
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
				append(out, s[start:i]) or_return
				continue
			}
			r, rlen := utf8.decode_rune_in_string(s[i:])
			if rlen <= 0 {
				rlen = 1
			}
			esc_buf: [12]u8 = ---
			append(out, ..unicode_escape_bytes(r, &esc_buf)) or_return
			i += rlen
			continue
		}
		switch b {
		case '"':  append(out, `\"`) or_return
		case '\\': append(out, `\\`) or_return
		case '\n': append(out, `\n`) or_return
		case '\r': append(out, `\r`) or_return
		case '\t': append(out, `\t`) or_return
		case '\b': append(out, `\b`) or_return
		case '\f': append(out, `\f`) or_return
		case:
			esc := [6]u8{'\\', 'u', '0', '0', HEX_LOWER[b >> 4], HEX_LOWER[b & 0x0F]}
			append(out, ..esc[:]) or_return
		}
		i += 1
	}
	append(out, '"') or_return
	return nil
}

@(private = "file")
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
