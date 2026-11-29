package write

import "base:intrinsics"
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
	if doc.format != nil {
		if .Json_Numbers in doc.format.caps && t.spelling & tape.NUMBER_KIND == 0 && .Held not_in doc.flags {
			return string(doc.src[t.lo:][:t.n]), true
		}
		if .Binary in doc.format.caps {
			return number_text_binary(w, doc, t, buf)
		}
	}
	b := tape.span_bytes(doc, t.lo, t.n)
	if is_json_number(b) {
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
			if s, dok := tape.node_text(doc, key_tok, dst); dok && is_json_number(transmute([]u8)s) {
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

// Scans `b` as one RFC 8259 number; returns packed `tape.Node.spelling` when `SPELLED`. Invariant: `len(b) > 0` before `b[0]`.
@(private, require_results)
scan_json_number :: #force_inline proc "contextless" (b: []u8, $SPELLED: bool) -> (u16, bool) #no_bounds_check {
	if len(b) == 0 || (b[0] != '-' && b[0] - '0' >= 10) {
		return 0, false
	}
	p, end := raw_data(b), intrinsics.ptr_offset(raw_data(b), len(b))
	q, sp, kind := tape.number_scan(p, end, SPELLED, false)
	return u16(sp), kind == .None && q == end
}

// Whether `b` is one exact RFC 8259 number. Invariant: delegates all indexing to `scan_json_number`.
@(require_results)
is_json_number :: #force_inline proc "contextless" (b: []u8) -> bool #no_bounds_check {
	_, ok := scan_json_number(b, false)
	return ok
}

// Body bytes of comment `f` (between its delimiters) and whether it is a line comment.
// Invariant: `0 <= open <= max(open, len(span) - close) <= len(span)`.
@(require_results)
comment_body :: proc "contextless" (doc: ^tape.Document, f: tape.Fact) -> (body: []u8, line: bool) #no_bounds_check {
	span := tape.span_bytes(doc, f.lo, f.n)
	open, close := min(int(tape.fact_lead(f.spelling)), len(span)), int(tape.fact_tail(f.spelling))
	return span[open:max(open, len(span) - close)], close == 0
}
