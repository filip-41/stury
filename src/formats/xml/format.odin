package xml

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// The services of the XML spec beyond the node readers: the reads and records that `xml.reads` returns to a caller
// picking the format at run time, the decode of a node's text, and where a container closes.

// In a text's spelling, beside `SPELLING_DECODE`, the text refers to an entity the DTD declares or one the HTML standard
// names, so its decode reads the DTD the document holds.
@(private)
SPELLING_DTD :: u16(1 << 12)

// In a value's spelling, beside `SPELLING_DECODE`, the value is an attribute's, which decodes as an attribute value,
// and with `SPELLING_TOKENIZED` one of a type the DTD declares that is not `CDATA`, which then loses its leading and
// trailing spaces and has each run of spaces made one.
@(private)
SPELLING_ATTRIBUTE :: u16(1 << 14)
@(private)
SPELLING_TOKENIZED :: u16(1 << 15)

#assert((SPELLING_DTD | SPELLING_ATTRIBUTE | SPELLING_TOKENIZED | tape.SPELLING_TEXT_KEY) & 0x7FF == 0)

// The reads of `spec`, for a caller that picks the format at run time, to use with the handle `as` returns. Nil for a
// `spec` out of range.
reads :: proc "contextless" (spec: Spec) -> ^tape.Reads {
	return tape.format_reads(Spec, ID, validate, build, scan, Records, records_open, records_validate, records_next, records_scan) if spec <= max(Spec) else nil
}

// A token's span is its whole authored span: an element's text spans its content, and a `#text` key spans no byte.
@(private)
bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (head, tail: u8) {
	return 0, 0
}

// The decode of text `t` of `src` into `buf`: `#text` for a text member's key, an attribute's value as an attribute
// value is decoded, and any other text as content. A text that refers to the DTD's entities reads them from the
// document's format data `ext`, which `prolog_ext` reads for a text of no document. False when `buf` is shorter than
// `decode_room` gives, or for such a text read with no format data.
@(private)
text_decoded :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, ext: ^tape.Format_Ext) -> (s: string, ok: bool) {
	if tape.is_text_key(t) {
		if len(buf) < len(tape.TEXT_KEY) {
			return "", false
		}
		return string(buf[:copy(buf, tape.TEXT_KEY)]), true
	}
	span := src[t.lo:][:t.n]
	dtd: ^Dtd_View
	if t.spelling & SPELLING_DTD != 0 {
		dtd = dtd_of(ext) or_return
	}
	if t.spelling & SPELLING_ATTRIBUTE != 0 {
		return attribute_text(span, buf, dtd, src, t.spelling & SPELLING_TOKENIZED != 0)
	}
	return content_text(span, buf, dtd, src)
}

// The bytes that hold the decode of text `t` of `src`: its span, and past it what the references to the DTD's entities
// it holds expand to, which the document's format data `ext` tells.
@(private)
decode_room :: proc "contextless" (src: []u8, t: tape.Node, ext: ^tape.Format_Ext) -> int {
	if tape.is_text_key(t) {
		return len(tape.TEXT_KEY)
	}
	dtd, read := dtd_of(ext)
	if t.spelling & SPELLING_DTD == 0 || !read {
		return int(t.n)
	}
	return int(min(expansion_room(dtd, src, src[t.lo:][:t.n]), u64(max(int))))
}

// The tables of the DTD of the text `src` that the decode of a node of no document reads, read from its prolog in
// `allocator`, nil for a text with no DTD. False when memory is refused. A text a read judged has a prolog
// the walk reads to its DTD without a fault.
@(private, cold)
prolog_ext :: proc(src: []u8, allocator: runtime.Allocator) -> (ext: ^tape.Doc_Ext, ok: bool) {
	regs: hook.Regs
	ctx := context
	w: Walk(hook.No_Hooks, false)
	walk_init(&w, {}, 0, 0)
	w.regs, w.base, w.allocator, w.ctx = &regs, raw_data(src), allocator, &ctx
	w.unread, w.expansion, w.dtd_only = true, max(u64), true
	r := prolog(&w, src, 0, 0, 0, 0, hook.no_hook)
	defer dtd_free(w.dtd)
	if u8(r) == hook.WALK_NO_MEMORY {
		return nil, false
	}
	if w.dtd == nil {
		return nil, true
	}
	ext = dtd_keep(w.dtd, raw_data(src), allocator, &ctx)
	return ext, ext != nil
}

// The DTD a document's format data `ext` holds, false for none.
@(private)
dtd_of :: #force_inline proc "contextless" (ext: ^tape.Format_Ext) -> (^Dtd_View, bool) {
	if ext == nil {
		return nil, false
	}
	m, ok := &ext.(tape.Markup_Ext)
	return &m.dtd if ok else nil, ok
}

// Whether keys `t` of `src` and `o` of `other` read as the same text. A key is an element's name as written or a text
// member's, so no key holds a reference.
@(private)
same_text :: proc "contextless" (src: []u8, t: tape.Token, other: []u8, o: tape.Token) -> bool {
	return key_text(src, t) == key_text(other, o)
}

// The hash of the text key `t` of `src` reads as.
@(private)
key_hash :: proc "contextless" (src: []u8, t: tape.Token, seed: u64 = 0) -> u32 {
	return tape.text_hash(transmute([]u8)key_text(src, t), seed)
}

// The text key `t` of `src` reads as.
@(private)
key_text :: #force_inline proc "contextless" (src: []u8, t: tape.Token) -> string {
	return tape.TEXT_KEY if tape.is_text_key(t) else string(src[t.lo:][:t.n])
}

@(private = "file")
tag_end :: proc "contextless" (src: []u8, lo: u64) -> u64 {
	n := u64(len(src))
	p := lo
	if p < n && src[p] == '<' { p += 1 }
	quote: u8
	for p < n {
		c := src[p]
		p += 1
		if quote != 0 {
			if c == quote { quote = 0 }
		} else if c == '"' || c == '\'' {
			quote = c
		} else if c == '>' {
			return p
		}
	}
	return n
}

@(private = "file")
tag_name_at :: proc "contextless" (src: []u8, pos: u64) -> []u8 {
	n := u64(len(src))
	e := pos
	for e < n {
		c := src[e]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '>' || c == '/' { break }
		e += 1
	}
	return src[pos:e]
}

@(private = "file")
skip_misc :: proc "contextless" (src: []u8, pos: u64) -> u64 {
	n := u64(len(src))
	p := pos
	for p < n {
		if p + 4 <= n && src[p] == '<' && src[p + 1] == '!' && src[p + 2] == '-' && src[p + 3] == '-' {
			q := p + 4
			for q + 3 <= n && !(src[q] == '-' && src[q + 1] == '-' && src[q + 2] == '>') { q += 1 }
			p = min(q + 3, n)
			continue
		}
		if p + 2 <= n && src[p] == '<' && src[p + 1] == '?' {
			q := p + 2
			for q + 2 <= n && !(src[q] == '?' && src[q + 1] == '>') { q += 1 }
			p = min(q + 2, n)
			continue
		}
		break
	}
	return p
}

// Authored byte span `[lo, hi)` of XML node `at` in `doc.src`, including opening and closing element tags.
@(private)
raw_span :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (lo, hi: u64, ok: bool) {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return 0, 0, false
	}
	src := doc.src
	n_src := u64(len(src))
	t := doc.nodes[at]
	if t.kind >= .Array {
		lo = t.lo
		if t.kind == .Object && at > 0 && doc.nodes[at - 1].role == .Key && doc.nodes[at - 1].n > 0 {
			k := doc.nodes[at - 1]
			if k.lo > 0 && k.lo <= n_src && src[k.lo - 1] == '<' && (lo >= n_src || src[lo] != '<') {
				lo = k.lo - 1
			}
		}
		hi = tape.node_end(doc, at)
		if lo <= hi && hi <= n_src {
			return lo, hi, true
		}
		return 0, n_src, true
	}
	has_key := at > 0 && doc.nodes[at - 1].role == .Key
	if has_key && tape.is_text_key(doc.nodes[at - 1]) {
		lo = min(t.lo, n_src)
		hi = min(t.lo + u64(t.n), n_src)
		return lo, hi, hi >= lo
	}
	lo = min(t.lo, n_src)
	if has_key && doc.nodes[at - 1].n > 0 && doc.nodes[at - 1].lo > 0 && doc.nodes[at - 1].lo <= n_src && src[doc.nodes[at - 1].lo - 1] == '<' {
		lo = doc.nodes[at - 1].lo - 1
	} else {
		for lo > 0 {
			lo -= 1
			if src[lo] == '<' { break }
		}
	}
	open_end := tag_end(src, lo)
	if t.n == 0 && t.lo < n_src && src[t.lo] == '/' {
		hi = min(max(open_end, t.lo + 2), n_src)
		return lo, hi, hi >= lo
	}
	p := max(open_end, min(t.lo + u64(t.n), n_src))
	p = skip_misc(src, p)
	hi = p
	if p + 2 <= n_src && src[p] == '<' && src[p + 1] == '/' {
		open_name := tag_name_at(src, lo + 1) if lo + 1 < n_src && src[lo] == '<' else nil
		close_name := tag_name_at(src, p + 2)
		if len(open_name) == 0 || string(open_name) == string(close_name) {
			hi = tag_end(src, p)
		}
	}
	return lo, min(hi, n_src), hi >= lo
}
