package tape

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

// Zero-allocation `"contextless"` scalar readers over parsed nodes and source spans (borrows `src` when unescaped,
// decodes into caller buffer otherwise). Allocating readers live in `read_alloc.odin`.

// Returns the text of scalar token `t` in `src` (borrows `src` when unescaped, decodes into `buf` otherwise).
// Supported on string, plain, number, byte-string, and key tokens; null and boolean values return `ok = false`.
// Also returns `ok = false` if `buf` is smaller than `text_room`, a binary number overflows spelling, or decoding
// needs document state such as an XML DTD (use `node_text_read` in that case). Never allocates.
@(private = "file", require_results)
node_text_of :: #force_inline proc "contextless" (f: ^Format, src: []u8, t: Node, buf: []u8) -> (s: string, ok: bool) {
	return text_of(f, src, t, buf, nil)
}

// `node_text_of` for token `t` of `src` read with the format data `ext` of the document holding it, nil for none.
// Invariant: `t`'s span `(lo, n)` lies within `src`.
@(private, require_results)
text_of :: #force_inline proc "contextless" (f: ^Format, src: []u8, t: Node, buf: []u8, ext: ^Format_Ext) -> (s: string, ok: bool) #no_bounds_check {
	if t.kind > .Plain || t.kind < .Number && t.role != .Key {
		return "", false
	}
	if !needs_decode(f, t) {
		return string(src[t.lo:][:t.n]), true
	}
	if f == nil || f.decode == nil {
		return "", false
	}
	return f.decode(src, t, buf, ext)
}

// Whether the text of scalar token `t` of a text of format `f` is a decode of its bytes rather than the bytes.
@(private, require_results)
needs_decode :: #force_inline proc "contextless" (f: ^Format, t: Token) -> bool {
	if t.kind == .Number {
		return t.role == .Key || (f != nil && .Binary in f.caps)
	}
	return t.spelling & SPELLING_DECODE != 0
}

// `node_text_of` for node `at` of `doc`, false for `NO_NODE` or an out-of-range index.
// Invariant: when `.Held not_in doc.flags`, each node's span `(lo, n)` lies within `doc.src`.
@(private = "file", require_results)
node_text_in :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index, buf: []u8) -> (s: string, ok: bool) #no_bounds_check {
	if intrinsics.expect(uint(at) >= uint(len(doc.nodes)), false) {
		return "", false
	}
	when ODIN_ENDIAN == .Little {
		p := &raw_data(doc.nodes)[at]
		w := (^u32)(uintptr(p) + 12)^
		if (w & 0x0001_00FF) - u32(Kind.String) <= 1 && .Held not_in doc.flags {
			return string(doc.src[p.lo:][:p.n]), true
		}
		return token_text_read(doc, p^, buf)
	} else {
		return node_text_token(doc, doc.nodes[at], buf)
	}
}

#assert(offset_of(Token, kind) == 12 && offset_of(Token, spelling) == 14 && SPELLING_DECODE == 1)
#assert(u8(Kind.Plain) - u8(Kind.String) == 1)

// `node_text_of` for token `t` of the text of `doc`, a node of it or a token read from it, as an attribute's value a
// markup format reads from a fact. A string or plain text with no escape in a document that holds its text reads as
// its bytes there, and any other through its format.
// Invariant: when `.Held not_in doc.flags`, `t`'s span `(lo, n)` lies within `doc.src`.
@(private, require_results)
node_text_token :: #force_inline proc "contextless" (doc: ^Document, t: Token, buf: []u8) -> (s: string, ok: bool) #no_bounds_check {
	if u8(t.kind) - u8(Kind.String) <= 1 && t.spelling & SPELLING_DECODE == 0 && .Held not_in doc.flags {
		return string(doc.src[t.lo:][:t.n]), true
	}
	return token_text_read(doc, t, buf)
}

// `node_text_token` for a token that needs its format to read it.
@(private = "file", cold, require_results)
token_text_read :: #force_no_inline proc "contextless" (doc: ^Document, t: Token, buf: []u8) -> (s: string, ok: bool) {
	src, at := node_src(doc, t)
	if src == nil {
		if at.n > 0 {
			return "", false
		}
		if !needs_decode(doc.format, at) {
			if at.kind > .Plain || at.kind < .Number && at.role != .Key {
				return "", false
			}
			return "", true
		}
	}
	return text_of(doc.format, src, at, buf, format_ext(doc))
}

// The format data of `doc`, nil for none.
@(private = "file", require_results)
format_ext :: #force_inline proc "contextless" (doc: ^Document) -> ^Format_Ext {
	return &doc.ext.format if doc.ext != nil else nil
}

// The text of a scalar node or key, of a document or of a format and the text the node was read in.
node_text :: proc {
	node_text_of,
	node_text_in,
	node_text_token,
}

// Returns the backing byte slice and adjusted token for `t`: `(doc.src, t)` normally, or remapped through
// `doc.ext.held` on `.Held` documents.
@(private, require_results)
node_src :: #force_inline proc "contextless" (doc: ^Document, t: Token) -> ([]u8, Token) {
	if intrinsics.expect(.Held in doc.flags, false) {
		return held_src(doc, t)
	}
	return doc.src, t
}

// Invariant: `0 <= mid < len(held)` throughout the loop and `1 <= lo <= len(held)` when `lo > 0`.
@(private = "file", cold, require_results)
held_src :: #force_no_inline proc "contextless" (doc: ^Document, t: Token) -> ([]u8, Token) #no_bounds_check {
	// A key named by its place holds no bytes, and its `lo` is its 1-based column/index.
	if t.kind == .String && t.spelling & SPELLING_PLACED != 0 {
		return doc.src, t
	}
	if doc.ext == nil {
		return nil, t
	}
	held := doc.ext.held
	lo, hi := 0, len(held)
	for lo < hi {
		mid := lo + (hi - lo) >> 1
		if held[mid].lo <= t.lo {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	// A container holds no bytes, and may lie before every span.
	if lo == 0 {
		return nil, t
	}
	at := t
	at.lo = held[lo - 1].at + (t.lo - held[lo - 1].lo)
	return doc.src, at
}

// The `n` bytes at offset `lo` of the text of `doc`, the span of one of its nodes or facts.
// Invariant: `(lo, n)` is a valid span of a node or fact of `doc` (in `doc.src`, or held in `doc.ext.held` under `.Held`).
@(require_results)
span_bytes :: #force_inline proc "contextless" (doc: ^Document, lo: u64, n: u32) -> []u8 #no_bounds_check {
	if !intrinsics.expect(.Held in doc.flags, false) {
		return doc.src[lo:][:n]
	}
	src, at := held_src(doc, {lo = lo, n = n})
	return src[at.lo:][:n] if src != nil else nil
}

// The value of the number token `t` of `src`, a text of format `f`, false for a token that is no number or if `f` has no number decoder.
@(private = "file", require_results)
node_number_of :: #force_inline proc "contextless" (f: ^Format, src: []u8, t: Node) -> (spell.Number, bool) {
	if t.kind != .Number || f == nil || f.number == nil {
		return {}, false
	}
	return f.number(src, t), true
}

// `node_number_of` for node `at` of `doc`, false for `NO_NODE`.
// Precondition: `at` is `NO_NODE` or a valid index in `doc.nodes`, and `doc.format != nil && doc.format.number != nil`
// when `doc.nodes[at].kind == .Number`.
@(private = "file", require_results)
node_number_in :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index) -> (n: spell.Number, ok: bool) #no_bounds_check {
	if at == NO_NODE {
		return {}, false
	}
	t: Token
	when ODIN_ENDIAN == .Little {
		raw := (^([2]u64))(&raw_data(doc.nodes)[at])^
		if intrinsics.expect(u8(raw[1] >> 32) != u8(Kind.Number), false) {
			return {}, false
		}
		t = transmute(Token)raw
	} else {
		t = doc.nodes[at]
		if intrinsics.expect(t.kind != .Number, false) {
			return {}, false
		}
	}
	if intrinsics.expect(.Held in doc.flags, false) {
		return node_number_held(doc, t)
	}
	return doc.format.number(doc.src, t), true
}

@(private = "file", cold, require_results)
node_number_held :: #force_no_inline proc "contextless" (doc: ^Document, t: Token) -> (spell.Number, bool) {
	if doc.format == nil || doc.format.number == nil {
		return {}, false
	}
	src, at := held_src(doc, t)
	if src == nil {
		return {}, false
	}
	return doc.format.number(src, at), true
}

// The value of a number node, of a document or of a format and the text the node was read in.
node_number :: proc {
	node_number_of,
	node_number_in,
}

// Format `number` callback for formats whose number tokens follow RFC 8259 decimal grammar.
@(require_results)
number_strict :: proc "contextless" (src: []u8, t: Node) -> spell.Number {
	num, _ := spell.number_strict(src, t.lo, t.lo + u64(t.n))
	return num
}

// How a number token is written, from its spelling: its integer and fraction digits, each saturated at 31, whether it
// has an exponent or a point with no digit after it, and the format's number kind, 0 for its plain decimal.
// When `kind & NUMBER_TEXT != 0` (quoted numbers carrying `TEXT_STYLE`), `int_digits`, `frac_digits`, `exponent`, and
// `point` are absent (0/false).
Number_Form :: struct {
	int_digits, frac_digits: u8,
	exponent, point:         bool,
	kind:                    u8,
}

// How number node `at` of `doc` is written, false for a non-number node, `NO_NODE`, or an out-of-range index.
@(require_results)
number_form :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index) -> (Number_Form, bool) #no_bounds_check {
	if at == NO_NODE || doc.nodes[at].kind != .Number {
		return {}, false
	}
	spelling := doc.nodes[at].spelling
	s := (spelling & NUMBER_KIND) if spelling & NUMBER_TEXT != 0 else spelling
	i, f := number_digits(s)
	return {u8(i), u8(f), s & NUMBER_EXP != 0, s & NUMBER_POINT != 0, u8(s & NUMBER_KIND)}, true
}

// The integer number node `at` of `doc` holds as `i64` or else `u64`, false for a value that fits neither, a fraction,
// a non-number node, an out-of-range index, `NO_NODE`, or a document with no number decoder.
@(require_results)
number_exact :: proc "contextless" (doc: ^Document, at: Node_Index) -> (i: i64, u: u64, unsigned, ok: bool) {
	n := node_number_in(doc, at) or_return
	#partial switch n.kind {
	case .Int:
		return i64(n.bits), 0, false, true
	case .Uint:
		return 0, n.bits, true, true
	}
	return
}

// The bytes of a buffer that always hold the text `node_text` gives for scalar token `t` of `src`, a text of format
// `f`: 0 for a scalar that reads as its bytes in the text, or `< 0` (`-1`) if `f` has no room callback or cannot
// decode the token (e.g. an XML entity without DTD state).
@(private = "file", require_results)
text_room_of :: #force_inline proc "contextless" (f: ^Format, src: []u8, t: Node) -> int {
	return room_of(f, src, t, nil)
}

// `text_room_of` for token `t` of `src` read with the format data `ext` of the document holding it, nil for none.
// Invariant: formats leave `SPELLING_DECODE` clear on `.Null`/`.False`/`.True` values, so `needs_decode` is false on them.
@(private, require_results)
room_of :: #force_inline proc "contextless" (f: ^Format, src: []u8, t: Node, ext: ^Format_Ext) -> int {
	if t.kind > .Plain || !needs_decode(f, t) {
		return 0
	}
	if f == nil || f.room == nil {
		return -1
	}
	return f.room(src, t, ext)
}

@(private = "file", cold, require_results)
text_room_slow :: #force_no_inline proc "contextless" (doc: ^Document, t: Token) -> int {
	if doc.format == nil || doc.format.room == nil {
		return -1
	}
	src, at := node_src(doc, t)
	if src == nil && at.n > 0 {
		return -1
	}
	return doc.format.room(src, at, format_ext(doc))
}

// `text_room_of` for node `at` of `doc`, 0 for `NO_NODE` or an out-of-range index.
@(private = "file", require_results)
text_room_in :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index) -> int #no_bounds_check {
	if intrinsics.expect(uint(at) >= uint(len(doc.nodes)), false) {
		return 0
	}
	p := &raw_data(doc.nodes)[at]
	kind := p.kind
	if kind > .Plain {
		return 0
	}
	if kind == .Number {
		if p.role != .Key && (doc.format == nil || .Binary not_in doc.format.caps) {
			return 0
		}
		return text_room_slow(doc, p^)
	}
	if intrinsics.expect(p.spelling & SPELLING_DECODE == 0, true) {
		return 0
	}
	return text_room_slow(doc, p^)
}

// `text_room_of` for token `t` of the text of `doc` that is no node of it, as `node_text_token` reads it.
@(private, require_results)
text_room_token :: #force_inline proc "contextless" (doc: ^Document, t: Token) -> int {
	if t.kind > .Plain || !needs_decode(doc.format, t) {
		return 0
	}
	return text_room_slow(doc, t)
}

// The bytes a buffer needs for `node_text`, of a document or of a format and the text the node was read in.
// Returns 0 when the scalar reads directly from source bytes, or `< 0` (`-1`) if the token cannot be measured/decoded.
text_room :: proc {
	text_room_of,
	text_room_in,
	text_room_token,
}

// The bytes of scalar token `t` as written in `src`, and whether its text must be decoded rather than read raw.
@(private = "file", require_results)
key_raw_of :: #force_inline proc "contextless" (src: []u8, t: Node) -> (span: []u8, escaped: bool) {
	if t.kind > .Plain {
		return nil, false
	}
	escaped = text_decodes(t)
	if t.n == 0 || (t.kind == .String && t.spelling & SPELLING_PLACED != 0) || src == nil || t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return nil, escaped
	}
	return src[t.lo:][:t.n], escaped
}

// `key_raw_of` for node `at` of `doc`, nil for `NO_NODE` or an out-of-range index.
@(private = "file", require_results)
key_raw_in :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index) -> (span: []u8, escaped: bool) #no_bounds_check {
	if uint(at) >= uint(len(doc.nodes)) {
		return nil, false
	}
	src, t := node_src(doc, doc.nodes[at])
	if src == nil {
		return nil, false
	}
	return key_raw_of(src, t)
}

// A scalar's bytes as written, of a document or of the text a record's key was read in.
key_raw :: proc {
	key_raw_of,
	key_raw_in,
}

// Whether the text of scalar node `at` of `doc` is all ASCII, decoding it into `buf` when it holds an escape,
// as `node_text` does. False for `ok` as `node_text` gives it (including `NO_NODE` or out-of-range `at`).
@(require_results)
text_is_ascii :: proc "contextless" (doc: ^Document, at: Node_Index, buf: []u8) -> (ascii, ok: bool) #no_bounds_check {
	if uint(at) >= uint(len(doc.nodes)) {
		return false, false
	}
	t := doc.nodes[at]
	if u8(t.kind) - u8(Kind.String) <= 1 && t.spelling & SPELLING_ASCII != 0 {
		return true, true
	}
	s := node_text_token(doc, t, buf) or_return
	return kernel.ascii_prefix(transmute([]u8)s) == len(s), true
}
