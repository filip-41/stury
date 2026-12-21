package markup

import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Authored byte-span helpers shared by XML and HTML.

// Byte offset immediately past the closing `>` of the tag starting at `lo` (respecting quoted attribute values),
// or `u64(len(src))` if unterminated.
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

// Slice of the tag name starting at `pos` up to markup whitespace, `>`, or `/`.
tag_name_at :: proc "contextless" (src: []u8, pos: u64) -> []u8 {
	n := u64(len(src))
	if pos >= n {
		return nil
	}
	e := pos
	for e < n {
		c := src[e]
		if kernel.is_markup_ws(c) || c == '>' || c == '/' { break }
		e += 1
	}
	return src[pos:e]
}

// Skips XML/HTML comments (`<!--...-->`) and processing instructions (`<?...?>`) starting at `pos`.
// When `ws` is true, also skips XML whitespace (`kernel.is_ws`) and stops at an unclosed comment or PI.
skip_misc :: proc "contextless" (src: []u8, pos: u64, ws := false) -> u64 {
	n := u64(len(src))
	p := pos
	for p < n {
		if ws {
			for p < n && kernel.is_ws(src[p]) { p += 1 }
		}
		if p + 4 <= n && src[p] == '<' && src[p + 1] == '!' && src[p + 2] == '-' && src[p + 3] == '-' {
			q := p + 4
			if k := kernel.index_bytes(src[q:], transmute([]u8)string("-->")); k >= 0 {
				p = q + u64(k) + 3
				continue
			}
			return p if ws else n
		}
		if p + 2 <= n && src[p] == '<' && src[p + 1] == '?' {
			q := p + 2
			if k := kernel.index_bytes(src[q:], transmute([]u8)string("?>")); k >= 0 {
				p = q + u64(k) + 2
				continue
			}
			return p if ws else n
		}
		break
	}
	return p
}

// Authored byte span `[lo, hi)` of markup node `at` in `doc.src`, including opening and closing element tags.
// When `names_eq` is nil, opening and closing tag names are compared byte-for-byte.
raw_span :: proc "contextless" (
	doc: ^tape.Document,
	at: tape.Node_Index,
	names_eq: proc "contextless" (a, b: string) -> bool = nil,
) -> (lo, hi: u64, ok: bool) {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return 0, 0, false
	}
	src := doc.src
	n_src := u64(len(src))
	t := doc.nodes[at]
	if t.role == .Key {
		lo = min(t.lo, n_src)
		hi = min(t.lo + u64(t.n), n_src)
		return lo, hi, hi >= lo
	}
	if t.kind >= .Array {
		lo = t.lo
		if t.kind == .Array {
			if at > 0 && doc.nodes[at - 1].role == .Key && !tape.is_text_key(doc.nodes[at - 1]) {
				k := doc.nodes[at - 1]
				if k.lo > 0 && k.lo <= n_src && src[k.lo - 1] == '<' {
					lo = k.lo - 1
				}
			} else if at + 1 < tape.Node_Index(len(doc.nodes)) && doc.nodes[at].n > 1 {
				if c_lo, _, ok_c := raw_span(doc, at + 1, names_eq); ok_c {
					lo = c_lo
				}
			}
		} else if at > 0 && doc.nodes[at - 1].role == .Key && doc.nodes[at - 1].n > 0 {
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
	in_text_arr := false
	if !has_key {
		for p := at; p > 0; {
			p -= 1
			pn := doc.nodes[p]
			if pn.kind == .Array && p + tape.Node_Index(pn.n) > at {
				in_text_arr = p > 0 && tape.is_text_key(doc.nodes[p - 1])
				break
			}
		}
	}
	if (has_key && tape.is_text_key(doc.nodes[at - 1])) || in_text_arr {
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
		match := len(open_name) == 0 || (names_eq(string(open_name), string(close_name)) if names_eq != nil else string(open_name) == string(close_name))
		if match {
			hi = tag_end(src, p)
		}
	}
	return lo, min(hi, n_src), hi >= lo
}
