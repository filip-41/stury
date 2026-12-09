package xml

import "base:intrinsics"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Cold escaped XML attribute and text serialization (`--ascii`, non-XML documents with attributes/namespaces,
// and materialized edit subtrees).

@(private = "file", cold)
put_xml_hex_ref :: #force_no_inline proc(out: ^write.Out, r: rune) #no_bounds_check {
	buf: [12]u8 = ---
	v := u32(r)
	n := 0
	for {
		d := u8(v & 0xF)
		buf[11 - n] = '0' + d if d < 10 else 'a' + (d - 10)
		n += 1
		v >>= 4
		if v == 0 {
			break
		}
	}
	buf[11 - n] = 'x'; n += 1
	buf[11 - n] = '#'; n += 1
	buf[11 - n] = '&'; n += 1
	p := write.room(out, n + 1)
	if p != nil {
		intrinsics.mem_copy_non_overlapping(p, &buf[12 - n], n)
		p[n] = ';'
		out.cursor += n + 1
	}
}

@(private, cold)
put_xml_escaped :: #force_no_inline proc(out: ^write.Out, text: string, attr: bool, quote: u8, ascii: bool) -> bool {
	b := transmute([]u8)text
	run := 0
	for i := 0; i < len(b); {
		c := b[i]
		if c >= 0x80 {
			r, size := utf8.decode_rune_in_string(text[i:])
			if (r == utf8.RUNE_ERROR && size <= 1) || r == 0xFFFE || r == 0xFFFF {
				return false
			}
			if ascii {
				if i > run {
					write.put(out, b[run:i])
				}
				put_xml_hex_ref(out, r)
				i += size
				run = i
				continue
			}
			i += size
			continue
		}
		ref: string
		switch c {
		case '&':
			ref = "&amp;"
		case '<':
			ref = "&lt;"
		case '>':
			ref = "&gt;"
		case '\r':
			ref = "&#13;"
		case '\t':
			if attr {
				ref = "&#9;"
			} else {
				i += 1
				continue
			}
		case '\n':
			if attr {
				ref = "&#10;"
			} else {
				i += 1
				continue
			}
		case '"':
			if attr && quote == '"' {
				ref = "&quot;"
			} else {
				i += 1
				continue
			}
		case '\'':
			if attr && quote == '\'' {
				ref = "&apos;"
			} else {
				i += 1
				continue
			}
		case:
			if c < 0x20 {
				return false
			}
			i += 1
			continue
		}
		if i > run {
			write.put(out, b[run:i])
		}
		write.put(out, transmute([]u8)ref)
		i += 1
		run = i
	}
	if run < len(b) {
		write.put(out, b[run:])
	}
	return true
}

@(private = "file")
is_attr_name :: proc "contextless" (s: ^Writing, name: string) -> bool {
	if is_name(name) {
		return true
	}
	if len(name) > 4 && name[:4] == "xml:" {
		return is_name(name[4:])
	}
	if len(name) > 6 && name[:6] == "xmlns:" {
		pfx := name[6:]
		return is_name(pfx) && pfx != "xml" && pfx != "xmlns"
	}
	if prefix, ok := qname_prefix(name); ok && prefix != "xmlns" {
		return write_ns_bound(s, prefix)
	}
	return false
}

@(private, cold)
put_open_and_attrs_escaped :: #force_no_inline proc(s: ^Writing, attr_buf: ^[dynamic]u8, name: string, facts: []tape.Fact, self_close, ascii: bool, allow_prolog := false) -> bool {
	out, doc := s.out, s.doc
	write.put_byte(out, '<')
	put_str(out, name)
	has_xmlns := false
	xmlns_known: Maybe(tape.Known_Namespace)
	has_ns := false
	ns_val: tape.Known_Namespace
	for f in facts {
		#partial switch f.kind {
		case .Namespace:
			if f.spelling <= u16(max(tape.Known_Namespace)) {
				has_ns = true
				ns_val = tape.Known_Namespace(f.spelling)
			} else {
				s.w.dropped += {.Namespace}
			}
			continue
		case .Doctype, .Directive:
			// Prolog-only facts attached to a non-root element cannot be spelled in XML.
			if !allow_prolog {
				s.w.dropped += {f.kind}
			}
			continue
		case .Attribute:
		case:
			continue
		}
		kt, vt := tape.attribute(doc, f)
		name_buf: [64]u8 = ---
		aname, aname_own, nst := tape.decode_text(doc, kt, name_buf[:], s.w.allocator)
		if nst != .Ok {
			if nst == .Out_Of_Memory {
				s.w.err = .Out_Of_Memory
			}
			return false
		}
		aval, vst := tape.decode_text_into(doc, vt, attr_buf)
		if vst != .Ok {
			delete(aname_own, s.w.allocator)
			if vst == .Out_Of_Memory {
				s.w.err = .Out_Of_Memory
			}
			return false
		}
		if !s.xml && (!is_attr_name(s, aname) || (len(aname) > 6 && aname[:6] == "xmlns:" && len(aval) == 0)) {
			delete(aname_own, s.w.allocator)
			return false
		}
		if aname == "xmlns" {
			has_xmlns = true
			xmlns_known = nil
			for kn in tape.Known_Namespace {
				if aval == tape.KNOWN_NAMESPACES[kn] {
					xmlns_known = kn
					break
				}
			}
		}
		write.put_byte(out, ' ')
		put_str(out, aname)
		delete(aname_own, s.w.allocator)
		put_str(out, `="`)
		if !put_xml_escaped(out, aval, true, '"', ascii) {
			return false
		}
		write.put_byte(out, '"')
	}
	if has_ns {
		if !has_xmlns {
			put_str(out, ` xmlns="`)
			put_str(out, tape.KNOWN_NAMESPACES[ns_val])
			write.put_byte(out, '"')
		} else if kn, ok := xmlns_known.?; !ok || kn != ns_val {
			s.w.dropped += {.Namespace}
		}
	}
	if self_close {
		put_str(out, "/>")
	}
	return true
}

@(private, cold)
put_text_escaped :: #force_no_inline proc(s: ^Writing, at: tape.Node_Index, ascii: bool) -> bool {
	out, w := s.out, s.w
	s.wrote = true
	buf: [write.NUMBER_ROOM]u8 = ---
	if w.nodes[at].kind == .Bytes {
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
	return put_xml_escaped(out, text, false, 0, ascii)
}
