package tape

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

// Scalar readers over parsed nodes and source spans (borrows `src` when unescaped, decodes into caller buffer otherwise).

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
@(private = "file", require_results)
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
@(private = "file")
needs_decode :: #force_inline proc "contextless" (f: ^Format, t: Token) -> bool {
	return text_decodes(t) || t.kind == .Number && f != nil && .Binary in f.caps
}

// `node_text_of` for node `at` of `doc`, false for `NO_NODE` or an out-of-range index.
@(private = "file", require_results)
node_text_in :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index, buf: []u8) -> (s: string, ok: bool) #no_bounds_check {
	if intrinsics.expect(uint(at) >= uint(len(doc.nodes)), false) {
		return "", false
	}
	when ODIN_ENDIAN == .Little {
		p := &raw_data(doc.nodes)[at]
		w := (^u32)(uintptr(p) + 12)^
		if u32(w & 0x0001_00FF) - u32(Kind.String) <= 1 && .Held not_in doc.flags {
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
@(private = "file", require_results)
node_text_token :: #force_inline proc "contextless" (doc: ^Document, t: Token, buf: []u8) -> (s: string, ok: bool) #no_bounds_check {
	if u8(t.kind) - u8(Kind.String) <= 1 && t.spelling & SPELLING_DECODE == 0 && .Held not_in doc.flags {
		return string(doc.src[t.lo:][:t.n]), true
	}
	return token_text_read(doc, t, buf)
}

// `node_text_token` for a token that needs its format to read it.
@(private = "file", cold)
token_text_read :: #force_no_inline proc "contextless" (doc: ^Document, t: Token, buf: []u8) -> (s: string, ok: bool) {
	src, at := node_src(doc, t)
	return text_of(doc.format, src, at, buf, format_ext(doc))
}

// The format data of `doc`, nil for none.
@(private = "file")
format_ext :: #force_inline proc "contextless" (doc: ^Document) -> ^Format_Ext {
	return &doc.ext.format if doc.ext != nil else nil
}

// The text of a scalar node or key, of a document or of a format and the text the node was read in.
node_text :: proc {
	node_text_of,
	node_text_in,
	node_text_token,
}

// Whether `s`'s bytes lie within `buf` (handles right-aligned decoders such as `cbor.integer_text`).
@(require_results)
aliases_buf :: #force_inline proc "contextless" (s: string, buf: []u8) -> bool {
	if len(s) == 0 || len(buf) == 0 {
		return false
	}
	p := uintptr(raw_data(s))
	lo := uintptr(raw_data(buf))
	return p >= lo && p < lo + uintptr(len(buf))
}

Text_Decode_Status :: enum u8 {
	Ok,
	Undecodable,
	Out_Of_Memory,
}

@(private = "file", require_results)
decode_text_token :: #force_inline proc(doc: ^Document, t: Token, buf: []u8, allocator: runtime.Allocator) -> (s: string, owned: []u8, status: Text_Decode_Status) {
	if decoded, ok := node_text_token(doc, t, buf); ok {
		return decoded, nil, .Ok
	}
	return decode_text_alloc(doc, t, len(buf), allocator)
}

@(private = "file", require_results)
decode_text_node :: #force_inline proc(doc: ^Document, at: Node_Index, buf: []u8, allocator: runtime.Allocator) -> (s: string, owned: []u8, status: Text_Decode_Status) #no_bounds_check {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return "", nil, .Undecodable
	}
	return decode_text_token(doc, doc.nodes[at], buf, allocator)
}

@(private = "file", cold, require_results)
decode_text_alloc :: #force_no_inline proc(doc: ^Document, t: Token, min_room: int, allocator: runtime.Allocator) -> (s: string, owned: []u8, status: Text_Decode_Status) {
	room := text_room_token(doc, t)
	if room <= min_room {
		return "", nil, .Undecodable
	}
	if allocator.procedure == nil {
		return "", nil, .Out_Of_Memory
	}
	mem_buf, err := alloc_exact(room, 1, allocator)
	if err != nil {
		return "", nil, .Out_Of_Memory
	}
	decoded, ok := node_text_token(doc, t, mem_buf)
	if !ok {
		delete(mem_buf, allocator)
		return "", nil, .Undecodable
	}
	if !aliases_buf(decoded, mem_buf) {
		delete(mem_buf, allocator)
		return decoded if len(decoded) > 0 else "", nil, .Ok
	}
	return decoded, mem_buf, .Ok
}

// Decodes the text of a scalar node or token, using caller scratch `buf` when it fits or allocating in `allocator`.
// When `owned != nil`, the caller owns `owned` and must free it with `delete(owned, allocator)`.
decode_text :: proc {
	decode_text_token,
	decode_text_node,
}

@(private = "file", require_results)
decode_text_into_token :: #force_inline proc(doc: ^Document, t: Token, scratch: ^[dynamic]u8) -> (s: string, status: Text_Decode_Status) {
	if decoded, ok := node_text_token(doc, t, scratch[:]); ok {
		return decoded, .Ok
	}
	return decode_text_into_grow(doc, t, scratch)
}

@(private = "file", require_results)
decode_text_into_node :: #force_inline proc(doc: ^Document, at: Node_Index, scratch: ^[dynamic]u8) -> (s: string, status: Text_Decode_Status) #no_bounds_check {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return "", .Undecodable
	}
	return decode_text_into_token(doc, doc.nodes[at], scratch)
}

@(private = "file", cold, require_results)
decode_text_into_grow :: #force_no_inline proc(doc: ^Document, t: Token, scratch: ^[dynamic]u8) -> (s: string, status: Text_Decode_Status) {
	room := text_room_token(doc, t)
	if room <= len(scratch^) {
		return "", .Undecodable
	}
	doubled := max(int) if len(scratch^) > max(int) / 2 else len(scratch^) * 2
	grown := max(room, doubled, 256)
	if non_zero_resize(scratch, grown) != nil && non_zero_resize(scratch, room) != nil {
		return "", .Out_Of_Memory
	}
	if len(scratch^) < room {
		return "", .Out_Of_Memory
	}
	if decoded, ok := node_text_token(doc, t, scratch[:]); ok {
		return decoded, .Ok
	}
	return "", .Undecodable
}

// Decodes the text of a scalar node or token, borrowing directly when unescaped, else writing into `scratch`
// (growing `scratch` only when needed).
decode_text_into :: proc {
	decode_text_into_token,
	decode_text_into_node,
}

// Allocates and returns the decoded text of scalar token `t` in `src` (freed via `delete`).
// Unlike `node_text`, this also loads standalone format state when needed (e.g. an XML DTD for entity references).
@(require_results)
node_text_read :: proc(f: ^Format, src: []u8, t: Node, allocator := context.allocator) -> (s: string, ok: bool) {
	if t.kind > .Plain || t.kind < .Number && t.role != .Key {
		return "", false
	}
	ext: ^Doc_Ext
	if f.text_ext != nil && needs_decode(f, t) {
		ext = f.text_ext(src, allocator) or_return
	}
	defer free(ext, allocator)
	format := &ext.format if ext != nil else nil
	stack: [256]u8 = ---
	need := room_of(f, src, t, format)
	if need < 0 {
		return "", false
	}
	buf := stack[:need] if need <= len(stack) else nil
	heap: []u8
	if need > len(stack) {
		err: runtime.Allocator_Error
		heap, err = alloc_exact(need, 1, allocator)
		if err != nil {
			return "", false
		}
		buf = heap
	}
	text, read := text_of(f, src, t, buf, format)
	if !read || len(text) == 0 {
		delete(heap, allocator)
		return "", read
	}
	if heap != nil {
		if raw_data(text) != raw_data(heap) {
			copy(heap, text)
		}
		if len(text) < len(heap) {
			if shrunk, serr := runtime.mem_resize(raw_data(heap), len(heap), len(text), 1, allocator); serr == nil && len(shrunk) >= len(text) {
				heap = shrunk
			}
		}
		return string(heap[:len(text)]), true
	}
	out, err := alloc_exact(len(text), 1, allocator)
	if err != nil {
		return "", false
	}
	copy(out, text)
	return string(out), true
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
@(private = "file", cold)
held_src :: #force_no_inline proc "contextless" (doc: ^Document, t: Token) -> ([]u8, Token) #no_bounds_check {
	// A key named by its place holds no bytes, and its `lo` is its place, which the slice reaches with no byte to read.
	if t.kind == .String && t.spelling & SPELLING_PLACED != 0 {
		return ([^]u8)(raw_data(doc.src))[:t.lo], t
	}
	if doc.ext == nil {
		return nil, t
	}
	held := doc.ext.held
	lo, hi := 0, len(held)
	for lo < hi {
		mid := int(uint(lo + hi) >> 1)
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
	at.lo = held[lo - 1].at + t.lo - held[lo - 1].lo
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

// The value of the number token `t` of `src`, a text of format `f`, false for a token that is no number.
@(private = "file", require_results)
node_number_of :: #force_inline proc "contextless" (f: ^Format, src: []u8, t: Node) -> (spell.Number, bool) {
	if t.kind != .Number {
		return {}, false
	}
	return f.number(src, t), true
}

// `node_number_of` for node `at` of `doc`, false for `NO_NODE`.
// Invariant: `at` is `NO_NODE` or a valid index in `doc.nodes`.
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
		return node_number_held(doc, t), true
	}
	return doc.format.number(doc.src, t), true
}

@(private = "file", cold)
node_number_held :: #force_no_inline proc "contextless" (doc: ^Document, t: Token) -> spell.Number {
	src, at := held_src(doc, t)
	return doc.format.number(src, at)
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

// The bytes of a buffer that always hold the text `node_text` gives for scalar token `t` of `src`, a text of format
// `f`, 0 for a scalar that reads as its bytes in the text.
@(private = "file", require_results)
text_room_of :: #force_inline proc "contextless" (f: ^Format, src: []u8, t: Node) -> int {
	return room_of(f, src, t, nil)
}

// `text_room_of` for token `t` of `src` read with the format data `ext` of the document holding it, nil for none.
// Invariant: formats leave `SPELLING_DECODE` clear on `.Null`/`.False`/`.True` values, so `needs_decode` is false on them.
@(private = "file", require_results)
room_of :: #force_inline proc "contextless" (f: ^Format, src: []u8, t: Node, ext: ^Format_Ext) -> int {
	if t.kind > .Plain || !needs_decode(f, t) {
		return 0
	}
	if f == nil || f.room == nil {
		return -1
	}
	return f.room(src, t, ext)
}

// `text_room_of` for node `at` of `doc`, 0 for `NO_NODE`.
// Invariant: `at` is `NO_NODE` or a valid index in `doc.nodes`.
@(private = "file", require_results)
text_room_in :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index) -> int #no_bounds_check {
	return text_room_token(doc, doc.nodes[at]) if at != NO_NODE else 0
}

// `text_room_of` for token `t` of the text of `doc` that is no node of it, as `node_text_token` reads it.
@(private = "file", require_results)
text_room_token :: #force_inline proc "contextless" (doc: ^Document, t: Token) -> int {
	if t.kind > .Plain || !needs_decode(doc.format, t) {
		return 0
	}
	if doc.format == nil || doc.format.room == nil {
		return -1
	}
	src, at := node_src(doc, t)
	return doc.format.room(src, at, format_ext(doc))
}

// The bytes a buffer needs for `node_text`, of a document or of a format and the text the node was read in.
text_room :: proc {
	text_room_of,
	text_room_in,
	text_room_token,
}

// The number of `fact` of `doc`, a fact of kind `.Tag_Number`: from `value_at`, or for a `.Wide` one from the
// document's `Doc_Ext.tag_numbers`. False for another fact.
@(require_results)
fact_number :: proc "contextless" (doc: ^Document, fact: Fact) -> (spell.Number, bool) {
	if fact.kind != .Tag_Number {
		return {}, false
	}
	if .Wide in fact.marks {
		if doc.ext == nil || u64(fact.value_at) >= u64(len(doc.ext.tag_numbers)) {
			return {}, false
		}
		return doc.ext.tag_numbers[fact.value_at], true
	}
	v := i64(i32(fact.value_at)) if .Negative in fact.marks else i64(fact.value_at)
	return {bits = u64(v), kind = .Int}, true
}

// Body bytes of fact `f` between its opening and closing delimiters (`fact_lead`/`fact_tail`).
@(require_results)
fact_body :: #force_inline proc "contextless" (doc: ^Document, f: Fact) -> []u8 #no_bounds_check {
	raw := span_bytes(doc, f.lo, f.n)
	lead := min(int(fact_lead(f.spelling)), len(raw))
	tail := min(int(fact_tail(f.spelling)), len(raw) - lead)
	return raw[lead : len(raw) - tail]
}

// The bytes of scalar token `t` as written in `src`, and whether they hold an escape, so that its text is a decode of
// them.
@(private = "file", require_results)
key_raw_of :: #force_inline proc "contextless" (src: []u8, t: Node) -> (span: []u8, escaped: bool) {
	return src[t.lo:][:t.n], t.spelling & SPELLING_DECODE != 0
}

// `key_raw_of` for node `at` of `doc`, nil for `NO_NODE`.
// Invariant: `at` is `NO_NODE` or a valid index in `doc.nodes`.
@(private = "file", require_results)
key_raw_in :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index) -> (span: []u8, escaped: bool) #no_bounds_check {
	if at == NO_NODE {
		return nil, false
	}
	src, t := node_src(doc, doc.nodes[at])
	return key_raw_of(src, t)
}

// A scalar's bytes as written, of a document or of the text a record's key was read in.
key_raw :: proc {
	key_raw_of,
	key_raw_in,
}

// How a number token is written, from its spelling: its integer and fraction digits, each saturated at 31, whether it
// has an exponent or a point with no digit after it, and the format's number kind, 0 for its plain decimal.
Number_Form :: struct {
	int_digits, frac_digits: u8,
	exponent, point:         bool,
	kind:                    u8,
}

// How number node `at` of `doc` is written, false for a node that is no number and for `NO_NODE`.
@(require_results)
number_form :: #force_inline proc "contextless" (doc: ^Document, at: Node_Index) -> (Number_Form, bool) #no_bounds_check {
	if at == NO_NODE || doc.nodes[at].kind != .Number {
		return {}, false
	}
	spelling := doc.nodes[at].spelling
	i, f := number_digits(spelling)
	return {u8(i), u8(f), spelling & NUMBER_EXP != 0, spelling & NUMBER_POINT != 0, u8(spelling & NUMBER_KIND)}, true
}

// The integer number node `at` of `doc` holds as `i64` or else `u64`, false for a value that fits neither, a fraction,
// a node that is no number and `NO_NODE`.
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

// Whether the text of string or plain node `at` of `doc` is all ASCII, decoding it into `buf` when it holds an escape,
// as `node_text` does. False for `ok` as `node_text` gives it.
@(require_results)
text_is_ascii :: proc "contextless" (doc: ^Document, at: Node_Index, buf: []u8) -> (ascii, ok: bool) #no_bounds_check {
	if at == NO_NODE {
		return false, false
	}
	t := doc.nodes[at]
	if u8(t.kind) - u8(Kind.String) <= 1 && t.spelling & SPELLING_ASCII != 0 {
		return true, true
	}
	s := node_text_token(doc, t, buf) or_return
	return kernel.ascii_prefix(transmute([]u8)s) == len(s), true
}

// The string value of the markup element whose value is node `at` of `doc`: the text of each of the scalars in its
// subtree, in document order, made in `allocator`. Empty for `NO_NODE`, an out-of-range index, or a null; false when
// memory is refused, the total size overflows `int`, or a node's text cannot be decoded.
@(require_results)
markup_content :: proc(doc: ^Document, at: Node_Index, allocator: runtime.Allocator) -> (text: string, ok: bool) {
	if at == NO_NODE || u64(at) >= u64(len(doc.nodes)) {
		return "", true
	}
	start := u64(at)
	node := doc.nodes[start]
	end := start + 1
	if node.kind == .Object {
		end = min(start + u64(node.n), u64(len(doc.nodes)))
	}
	nodes := doc.nodes[int(start):int(end)]
	size: u64
	for t in nodes {
		if t.role != .Value || t.kind == .Null || t.kind > .Plain {
			continue
		}
		add := u64(t.n)
		if t.kind >= .Bytes && t.spelling & SPELLING_DECODE != 0 {
			if doc.format == nil {
				return "", false
			}
			room := text_room_token(doc, t)
			if room < 0 {
				return "", false
			}
			if u64(room) > add {
				add = u64(room)
			}
		}
		if size > u64(max(int)) || add > u64(max(int)) - size {
			return "", false
		}
		size += add
	}
	if size > u64(max(int)) {
		return "", false
	}
	if size == 0 {
		return "", true
	}
	buf, err := alloc_exact(int(size), 1, allocator)
	if err != nil {
		return "", false
	}
	w := 0
	for t in nodes {
		if t.role != .Value || t.kind == .Null || t.kind > .Plain {
			continue
		}
		dst := buf[w:]
		if t.kind >= .Bytes && t.spelling & SPELLING_DECODE != 0 {
			s, read_ok := node_text_token(doc, t, dst)
			if !read_ok || len(s) > len(dst) {
				delete(buf, allocator)
				return "", false
			}
			if len(s) > 0 && raw_data(s) != raw_data(dst) {
				copy(dst, s)
			}
			w += len(s)
		} else {
			// Undecoded text and inferred booleans/numbers read directly as their source bytes.
			w += copy(dst, span_bytes(doc, t.lo, t.n))
		}
	}
	if w == 0 {
		delete(buf, allocator)
		return "", true
	}
	if w < len(buf) {
		if shrunk, rerr := runtime.mem_resize(raw_data(buf), len(buf), w, 1, allocator); rerr == nil && len(shrunk) == w {
			buf = shrunk
		}
	}
	return string(buf[:w]), true
}
