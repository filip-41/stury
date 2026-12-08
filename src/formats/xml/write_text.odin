// `simd` is unused when `kernel.NO_SIMD` is true, where clean-prefix scans run 8-byte SWAR loops.
#+vet !unused-imports
package xml

import "base:intrinsics"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// XML attribute and text writing: verbatim XML attribute batching, escaped attribute/text serialization,
// fast `<name>text</name>` leaf writing, SIMD/SWAR clean-prefix/copy scans, and NCName validation.

// Extracts `(name, value, quote)` for an XML `.Attribute` fact, avoiding `tape.attribute` and `index_byte` scans on
// direct `name="value"` source spans.
@(private = "file")
attr_write_parts :: #force_inline proc "contextless" (doc: ^tape.Document, src: []u8, f: tape.Fact, raw_src: bool) -> (aname, avalue: []u8, quote: u8) #no_bounds_check {
	quote = '"'
	if raw_src {
		span := src[f.lo:][:f.n]
		sp := int(f.spelling)
		if sp + 3 <= len(span) && span[sp] == '=' {
			q := span[sp + 1]
			if (q == '"' || q == '\'') && span[len(span) - 1] == q {
				aname, avalue = span[:sp], span[sp + 2 : len(span) - 1]
				if q == '\'' && kernel.index_byte(avalue, '"') >= 0 {
					quote = '\''
				}
				return
			}
		}
	}
	name_tok, val_tok := tape.attribute(doc, f)
	aname = tape.span_bytes(doc, name_tok.lo, name_tok.n)
	avalue = tape.span_bytes(doc, val_tok.lo, val_tok.n)
	if kernel.index_byte(avalue, '"') >= 0 {
		quote = '\''
	}
	return
}

// Writes `<name` followed by every `.Attribute` fact in `facts` as ` attr="val"`, and `/>` when `self_close` is true,
// batching output directly into `out.buf` to minimize per-attribute room checks and byte calls.
@(private)
put_open_and_attrs :: proc(s: ^Writing, name: string, facts: []tape.Fact, self_close: bool) #no_bounds_check {
	out, doc := s.out, s.doc
	raw_src, src := s.raw_xml, doc.src
	if len(name) + 1 <= write.ROOM_MAX {
		p, ok := xml_room(out, len(name) + 1)
		if !ok {
			s.w.err = out.err
			return
		}
		p[0] = '<'
		intrinsics.mem_copy_non_overlapping(p[1:], raw_data(name), len(name))
		out.cursor += len(name) + 1
	} else {
		write.put_byte(out, '<')
		put_str(out, name)
		if out.err != nil {
			s.w.err = out.err
			return
		}
	}
	cur, cap_n, buf := out.cursor, out.size, out.buf
	for f in facts {
		if f.kind != .Attribute {
			continue
		}
		// Fast path: raw XML attribute `name="val"` or `name='val'` copies as one contiguous span (overwriting the
		// two quote bytes in place when normalizing single quotes without an embedded `"`).
		if raw_src {
			span := src[f.lo:][:f.n]
			sp := int(f.spelling)
			if sp + 3 <= len(span) && span[sp] == '=' {
				q := span[sp + 1]
				if (q == '"' || q == '\'') && span[len(span) - 1] == q {
					need := 1 + len(span)
					if cur + need <= cap_n {
						dst := buf[cur:]
						dst[0] = ' '
						intrinsics.mem_copy_non_overlapping(dst[1:], raw_data(span), len(span))
						if q == '\'' && kernel.index_byte(span[sp + 2 : len(span) - 1], '"') < 0 {
							dst[sp + 2] = '"'
							dst[len(span)] = '"'
						}
						cur += need
						continue
					}
					if need <= write.ROOM_MAX {
						out.cursor = cur
						if write.room(out, need) == nil {
							s.w.err = out.err
							return
						}
						cur, cap_n, buf = out.cursor, out.size, out.buf
						dst := buf[cur:]
						dst[0] = ' '
						intrinsics.mem_copy_non_overlapping(dst[1:], raw_data(span), len(span))
						if q == '\'' && kernel.index_byte(span[sp + 2 : len(span) - 1], '"') < 0 {
							dst[sp + 2] = '"'
							dst[len(span)] = '"'
						}
						cur += need
						continue
					}
				}
			}
		}
		aname, avalue, quote := attr_write_parts(doc, src, f, raw_src)
		need := 4 + len(aname) + len(avalue)
		if cur + need > cap_n {
			out.cursor = cur
			if need <= write.ROOM_MAX {
				if write.room(out, need) == nil {
					s.w.err = out.err
					return
				}
				cur, cap_n, buf = out.cursor, out.size, out.buf
			} else {
				write.put_byte(out, ' ')
				write.put(out, aname)
				write.put_byte(out, '=')
				write.put_byte(out, quote)
				write.put(out, avalue)
				write.put_byte(out, quote)
				if out.err != nil {
					s.w.err = out.err
					return
				}
				cur, cap_n, buf = out.cursor, out.size, out.buf
				continue
			}
		}
		dst := buf[cur:]
		dst[0] = ' '
		intrinsics.mem_copy_non_overlapping(dst[1:], raw_data(aname), len(aname))
		off := 1 + len(aname)
		dst[off], dst[off + 1] = '=', quote
		intrinsics.mem_copy_non_overlapping(dst[off + 2:], raw_data(avalue), len(avalue))
		dst[off + 2 + len(avalue)] = quote
		cur += need
	}
	if self_close {
		if cur + 2 <= cap_n {
			buf[cur], buf[cur + 1] = '/', '>'
			out.cursor = cur + 2
			return
		}
		out.cursor = cur
		put_str(out, "/>")
		return
	}
	out.cursor = cur
}

// Whether node `at` is an XML text node whose source bytes already passed XML validation with no decoding needed, so
// they hold no `<`, `&`, CR, control byte, `]]>` or U+FFFE/U+FFFF noncharacter and can be copied verbatim.
@(private = "file")
is_raw_xml_text :: #force_inline proc "contextless" (s: ^Writing, node: tape.Node) -> bool {
	return s.raw_xml && node.kind == .String && node.spelling & tape.SPELLING_DECODE == 0
}

// Writes the element `<name>text</name>` whole when the scalar at `at` has a text with nothing to escape that fits one
// room of the output, with one copy per part. Returns false, having written nothing, for any other.
// `total + 16 <= write.ROOM_MAX` gives `p` room for `total` bytes.
@(private)
put_leaf :: #force_inline proc(s: ^Writing, name: string, at: tape.Node_Index) -> bool #no_bounds_check {
	node := s.w.nodes[at]
	raw := is_raw_xml_text(s, node)
	text: string
	if raw {
		text = string(s.doc.src[node.lo:][:node.n])
	} else {
		buf: [write.NUMBER_ROOM]u8 = ---
		ok: bool
		text, ok = write.scalar_text(s.w, at, &buf)
		if !ok {
			return false
		}
	}
	n := len(name)
	total := 2 * n + len(text) + 5
	if total + 16 > write.ROOM_MAX {
		return false
	}
	p, ok := xml_room(s.out, total + 16)
	if !ok {
		s.w.err = s.out.err
		return true
	}
	p[0] = '<'
	intrinsics.mem_copy_non_overlapping(p[1:], raw_data(name), n)
	p[1 + n] = '>'
	if raw {
		intrinsics.mem_copy_non_overlapping(p[2 + n:], raw_data(text), len(text))
	} else if !xml_copy_clean(p[2 + n:], transmute([]u8)text) {
		return false
	}
	q := p[2 + n + len(text):]
	q[0], q[1] = '<', '/'
	intrinsics.mem_copy_non_overlapping(q[2:], raw_data(name), n)
	q[2 + n] = '>'
	s.out.cursor += total
	s.wrote = true
	return true
}

// Writes the text of the scalar at `at`, `&`, `<`, `>` and a carriage return as references. False for a number with no
// text, a control character or U+FFFE/U+FFFF noncharacter that XML forbids, or with `w.err` set when memory is refused.
@(private)
put_text :: proc(s: ^Writing, at: tape.Node_Index) -> bool {
	out, w := s.out, s.w
	s.wrote = true
	buf: [write.NUMBER_ROOM]u8 = ---
	node := w.nodes[at]
	if node.kind == .Bytes {
		encoded, ok := write.bytes_base64(w, at)
		if !ok {
			return false
		}
		write.put(out, transmute([]u8)encoded)
		return true
	}
	text, ok := write.scalar_text(w, at, &buf)
	if !ok {
		return false
	}
	if is_raw_xml_text(s, node) {
		write.put(out, transmute([]u8)text)
		return true
	}
	b := transmute([]u8)text
	for len(b) > 0 {
		clean := xml_clean_prefix(b)
		write.put(out, b[:clean])
		if clean == len(b) {
			break
		}
		c := b[clean]
		if c == 0xef {
			if non_char(raw_data(b[clean:]), intrinsics.ptr_offset(raw_data(b), len(b))) {
				return false
			}
			write.put_byte(out, c)
			b = b[clean + 1:]
			continue
		}
		ref: string
		switch c {
		case '&': ref = "&amp;"
		case '<': ref = "&lt;"
		case '>': ref = "&gt;"
		case '\r': ref = "&#13;"
		case:
			return false
		}
		write.put(out, transmute([]u8)ref)
		b = b[clean + 1:]
	}
	return true
}

// XML text escape table: `&`, `<`, `>`, `0xEF` (U+FFFE/U+FFFF lead), and control bytes other than `\t` and `\n`.
@(private = "file", rodata)
XML_ESCAPED := [256]bool{0 ..< 9 = true, 11 ..< 32 = true, '&' = true, '<' = true, '>' = true, 0xEF = true}

// Conservative 8-byte SWAR check for XML-escaped bytes (also flags `\t`/`\n`, refined by scalar tail).
@(private = "file")
xml_word_hits :: #force_inline proc "contextless" (x: u64) -> bool {
	ONES :: u64(0x0101_0101_0101_0101)
	HIGH :: u64(0x8080_8080_8080_8080)
	has_zero :: #force_inline proc "contextless" (x: u64) -> u64 {
		return (x - ONES) & ~x & HIGH
	}
	small := (x - 0x20 * ONES) & ~x & HIGH
	return small | has_zero(x ~ '&' * ONES) | has_zero(x ~ '<' * ONES) | has_zero(x ~ '>' * ONES) | has_zero(x ~ 0xEF * ONES) != 0
}

when !kernel.NO_SIMD {
	@(private = "file")
	Xml_Lanes16 :: #simd[16]u8

	@(private = "file")
	xml_hits :: #force_inline proc "contextless" (v: Xml_Lanes16) -> bool {
		control := simd.lanes_lt(v, Xml_Lanes16(0x20))
		plain := simd.lanes_eq(v, Xml_Lanes16('\t')) | simd.lanes_eq(v, Xml_Lanes16('\n'))
		return kernel.any_lane16(simd.bit_and_not(control, plain) | simd.lanes_eq(v, Xml_Lanes16('&')) | simd.lanes_eq(v, Xml_Lanes16('<')) | simd.lanes_eq(v, Xml_Lanes16('>')) | simd.lanes_eq(v, Xml_Lanes16(0xEF)))
	}
}

// Longest prefix of `b` with no byte in `XML_ESCAPED`. Invariant: all loads stay within `b[0 ..< len(b)]`.
@(private = "file", require_results)
xml_clean_prefix :: proc "contextless" (b: []u8) -> int #no_bounds_check {
	p := raw_data(b)
	i := 0
	when !kernel.NO_SIMD {
		for ; i + 16 <= len(b); i += 16 {
			if xml_hits(kernel.load16(p[i:])) {
				break
			}
		}
		if i < len(b) {
			if len(b) >= 16 {
				if i + 16 > len(b) && !xml_hits(kernel.load16(p[len(b) - 16:])) {
					return len(b)
				}
			} else if len(b) >= 8 {
				if !xml_word_hits(kernel.load8(p)) && !xml_word_hits(kernel.load8(p[len(b) - 8:])) {
					return len(b)
				}
			}
		}
	} else {
		for ; i + 8 <= len(b); i += 8 {
			if xml_word_hits(kernel.load8(p[i:])) {
				break
			}
		}
		if i < len(b) && len(b) >= 8 && i + 8 > len(b) && !xml_word_hits(kernel.load8(p[len(b) - 8:])) {
			return len(b)
		}
	}
	for ; i < len(b); i += 1 {
		if XML_ESCAPED[p[i]] {
			break
		}
	}
	return i
}

// Copies `b` into `dst[0 ..< len(b)]` and returns whether it holds no byte in `XML_ESCAPED`. Invariant: `dst` fits `len(b)`.
@(private = "file", require_results)
xml_copy_clean :: proc "contextless" (dst: [^]u8, b: []u8) -> bool #no_bounds_check {
	p := raw_data(b)
	n := len(b)
	when !kernel.NO_SIMD {
		if n >= 16 {
			i := 0
			for ; i + 16 <= n; i += 16 {
				v := kernel.load16(p[i:])
				kernel.store16(dst[i:], v)
				if xml_hits(v) {
					return false
				}
			}
			if i < n {
				v := kernel.load16(p[n - 16:])
				kernel.store16(dst[n - 16:], v)
				if xml_hits(v) {
					return false
				}
			}
			return true
		}
		if n >= 8 {
			a, z := kernel.load8(p), kernel.load8(p[n - 8:])
			intrinsics.unaligned_store((^u64le)(dst), u64le(a))
			intrinsics.unaligned_store((^u64le)(dst[n - 8:]), u64le(z))
			if !xml_word_hits(a) && !xml_word_hits(z) {
				return true
			}
		}
		for i in 0 ..< n {
			if XML_ESCAPED[p[i]] {
				return false
			}
			dst[i] = p[i]
		}
		return true
	} else {
		i := 0
		if n >= 8 {
			hit := false
			for ; i + 8 <= n; i += 8 {
				w := kernel.load8(p[i:])
				intrinsics.unaligned_store((^u64le)(dst[i:]), u64le(w))
				if xml_word_hits(w) {
					hit = true
					break
				}
			}
			if !hit {
				if i == n {
					return true
				}
				w := kernel.load8(p[n - 8:])
				intrinsics.unaligned_store((^u64le)(dst[n - 8:]), u64le(w))
				if !xml_word_hits(w) {
					return true
				}
			}
		}
		for ; i < n; i += 1 {
			if XML_ESCAPED[p[i]] {
				return false
			}
			dst[i] = p[i]
		}
		return true
	}
}

// Whether `s` is an XML NCName that a non-XML key can spell (valid XML 1.0 Name with no colons/unbound prefixes).
@(private)
is_name :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	p := raw_data(s)
	end := intrinsics.ptr_offset(p, len(s))
	q, fault, colon := name_end_colon(p, end)
	return fault == .None && q == end && !colon
}

// Public validator for XML element names used by `--root NAME` and XML writers.
is_valid_name :: proc "contextless" (s: string) -> bool {
	return is_name(s) && s != TEXT_KEY
}
