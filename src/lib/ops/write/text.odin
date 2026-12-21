package write

import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Format-agnostic scalar readers for writers: decoded text, base64 for byte strings, RFC 8259 number spelling, and comments.

// Stack buffer size for `number_text` (covers every `i64`, `u64`, and shortest `f64`).
NUMBER_ROOM :: 40

// Text of scalar node `at` (decoded into `w.scratch` when needed). Invariant: `at < len(w.doc.nodes)`.
@(require_results)
text_of :: #force_inline proc(w: ^Tree, at: tape.Node_Index) -> (s: string, ok: bool) #no_bounds_check {
	return text_of_token(w, w.nodes[at])
}

// Text of scalar token `t` (decoded into `w.scratch` when needed). Invariant: `t`'s span lies within `w.doc`.
@(require_results)
text_of_token :: #force_inline proc(w: ^Tree, t: tape.Token) -> (s: string, ok: bool) #no_bounds_check {
	#assert(u8(tape.Kind.Plain) - u8(tape.Kind.String) == 1)
	doc := w.doc
	if u8(t.kind) - u8(tape.Kind.String) <= 1 && t.spelling & tape.SPELLING_DECODE == 0 && .Held not_in doc.flags {
		return string(doc.src[t.lo:][:t.n]), true
	}
	return text_of_token_slow(w, t)
}

// Invariant: `t`'s span lies within `w.doc` and `len(w.scratch) >= room` before `tape.node_text`.
@(private = "file", cold, require_results)
text_of_token_slow :: #force_no_inline proc(w: ^Tree, t: tape.Token) -> (s: string, ok: bool) #no_bounds_check {
	if t.kind > .Plain {
		return "", false
	}
	doc := w.doc
	room := tape.text_room(doc, t)
	if room < 0 {
		return "", false
	}
	if room > len(w.scratch) && !scratch_grow(w, room) {
		return "", false
	}
	return tape.node_text(doc, t, w.scratch)
}

// Key text for walk step `s`: `w.cell` when `s.cell` is set, else `s.key` (or `fallback`).
@(require_results)
step_key_text :: #force_inline proc(w: ^Tree, s: Step, fallback := tape.NO_NODE) -> (string, bool) {
	if s.cell {
		return text_of_token(w, w.cell)
	}
	at := s.key if s.key != tape.NO_NODE else fallback
	if at == tape.NO_NODE {
		return "", false
	}
	return text_of(w, at)
}

// Standard base64 of byte-string node `at`, backed by `w.scratch` until the next scratch use; false on OOM (`w.err` set) or non-scalar.
@(require_results)
bytes_base64 :: proc(w: ^Tree, at: tape.Node_Index) -> (s: string, ok: bool) {
	doc := w.doc
	t := doc.nodes[at]
	if t.kind > .Plain {
		return "", false
	}
	room := tape.text_room(doc, t)
	if room < 0 {
		return "", false
	}
	if room > 0 {
		max_enc, enc_ok := spell.base64_room(room)
		if !enc_ok || max_enc > max(int) - room {
			w.err = .Out_Of_Memory
			return "", false
		}
		// Reserve decode and encode regions together so `w.scratch` cannot reallocate under `payload`.
		if need := room + max_enc; need > len(w.scratch) && !scratch_grow(w, need) {
			return "", false
		}
		payload := tape.node_text(doc, t, w.scratch[:room]) or_return
		raw := transmute([]u8)payload
		if len(raw) == 0 {
			return "", true
		}
		enc_len, ok2 := spell.base64_room(len(raw))
		if !ok2 || enc_len > len(w.scratch) - room {
			w.err = .Out_Of_Memory
			return "", false
		}
		return string(spell.base64_encode(w.scratch[room : room + enc_len], raw)), true
	}
	payload := tape.node_text(doc, t, nil) or_return
	raw := transmute([]u8)payload
	if len(raw) == 0 {
		return "", true
	}
	enc_len, enc_ok := spell.base64_room(len(raw))
	if !enc_ok {
		w.err = .Out_Of_Memory
		return "", false
	}
	if enc_len > len(w.scratch) && !scratch_grow(w, enc_len) {
		return "", false
	}
	return string(spell.base64_encode(w.scratch[:enc_len], raw)), true
}

@(private = "file", cold)
scratch_grow :: #force_no_inline proc(w: ^Tree, room: int) -> bool {
	doubled := 2 * len(w.scratch) if len(w.scratch) <= max(int) / 2 else max(int)
	size := max(room, doubled, 256)
	raw, err := tape.alloc_exact(size, 1, w.allocator)
	if err != nil {
		w.err = err
		return false
	}
	if w.scratch != nil {
		delete(w.scratch, w.allocator)
	}
	w.scratch = raw
	return true
}

@(private = "file")
number_buf :: #force_inline proc(w: ^Tree, buf: ^[NUMBER_ROOM]u8, room: int) -> ([]u8, bool) {
	if room <= len(buf) {
		return buf[:], true
	}
	if len(w.scratch) < room && !scratch_grow(w, room) {
		return nil, false
	}
	return w.scratch, true
}

// RFC 8259 decimal spelling of number node `at` (into `buf` or `w.scratch` when respelled); false if non-finite, wide
// without exact decimal spelling, or on OOM (`w.err` set). Invariant: `at < len(w.doc.nodes)`.
@(require_results)
number_text :: proc(w: ^Tree, at: tape.Node_Index, buf: ^[NUMBER_ROOM]u8) -> (res: string, ok: bool) #no_bounds_check {
	doc := w.doc
	t := doc.nodes[at]
	if tape.has_fast_text_numbers(doc) && t.spelling & tape.NUMBER_KIND == 0 {
		return string(doc.src[t.lo:][:t.n]), true
	}
	if doc.format != nil && .Binary in doc.format.caps {
		return number_text_binary(w, doc, t, buf)
	}
	b := tape.span_bytes(doc, t.lo, t.n)
	if tape.is_json_number(b) {
		return string(b), true
	}
	return number_text_slow(w, doc, at, t, buf)
}

// Invariant: `t` belongs to binary `doc` and `len(dst) >= room` before `tape.node_text`.
@(private = "file", require_results)
number_text_binary :: #force_no_inline proc(w: ^Tree, doc: ^tape.Document, t: tape.Node, buf: ^[NUMBER_ROOM]u8) -> (res: string, ok: bool) #no_bounds_check {
	room := tape.text_room(doc, t)
	if room <= 0 {
		return "", false
	}
	dst := number_buf(w, buf, room) or_return
	s, node_ok := tape.node_text(doc, t, dst)
	return s, node_ok && len(s) > 0
}

// Invariant: `NUMBER_ROOM` fits every formatted `i64`/`u64`/`f64`, and `number_buf` guarantees `dst` room for format decode.
@(private = "file", cold, require_results)
number_text_slow :: #force_no_inline proc(w: ^Tree, doc: ^tape.Document, at: tape.Node_Index, t: tape.Node, buf: ^[NUMBER_ROOM]u8) -> (res: string, ok: bool) #no_bounds_check {
	// Ask the format's decoder (via `.Key` role so `tape.node_text` dispatches to `Format.decode`) for exact decimal spelling.
	if doc.format != nil && doc.format.decode != nil && doc.format.room != nil {
		key_tok := t
		key_tok.role = .Key
		if room := tape.text_room(doc, key_tok); room > 0 {
			dst := number_buf(w, buf, room) or_return
			if s, dok := tape.node_text(doc, key_tok, dst); dok && tape.is_json_number(transmute([]u8)s) {
				return s, true
			}
		}
	}
	n := tape.node_number(doc, at) or_return
	switch n.kind {
	case .Int:
		return string(buf[:spell.put_i64(&buf[0], i64(n.bits))]), true
	case .Uint:
		return string(buf[:spell.put_u64(&buf[0], n.bits)]), true
	case .Float:
		n_len, fok := spell.put_f64(&buf[0], transmute(f64)n.bits)
		if !fok {
			return "", false
		}
		return string(buf[:n_len]), true
	case .Wide:
	}
	return "", false
}

// Text spelling of scalar node `at` (booleans as `"true"`/`"false"`, numbers via `number_text`, strings via `text_of`).
@(require_results)
scalar_text :: #force_inline proc(w: ^Tree, at: tape.Node_Index, buf: ^[NUMBER_ROOM]u8) -> (string, bool) {
	#partial switch w.nodes[at].kind {
	case .True:           return "true", true
	case .False:          return "false", true
	case .Number:         return number_text(w, at, buf)
	case .String, .Plain: return text_of(w, at)
	}
	return "", false
}

// Body bytes of comment `f` (between its delimiters) and whether it is a line comment.
@(require_results)
comment_body :: proc "contextless" (doc: ^tape.Document, f: tape.Fact) -> (body: []u8, line: bool) {
	return tape.fact_body(doc, f), tape.fact_tail(f.spelling) == 0
}

// Splits the next `\r`, `\n`, or `\r\n`-delimited line from `rem` (preserving a trailing empty line after EOL).
@(require_results)
next_comment_line :: proc "contextless" (rem: []u8) -> (line, rest: []u8, more: bool) #no_bounds_check {
	end := 0
	for end < len(rem) && rem[end] != '\n' && rem[end] != '\r' {
		end += 1
	}
	line = rem[:end]
	if end >= len(rem) {
		return line, nil, false
	}
	skip := 2 if rem[end] == '\r' && end + 1 < len(rem) && rem[end + 1] == '\n' else 1
	return line, rem[end + skip:], true
}
