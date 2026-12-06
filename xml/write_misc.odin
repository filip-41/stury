package xml

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Emission and cross-format validation of XML miscellaneous facts: comments, processing instructions, XML declarations,
// and `<!DOCTYPE ...>` declarations.

@(private)
emit_misc :: #force_inline proc(s: ^Writing, facts: []tape.Fact, kinds: tape.Facts, level: int, pretty, lead: bool, $FACTS: bool) {
	when FACTS {
		if len(facts) != 0 {
			put_misc(s, facts, kinds, level, pretty, lead)
		}
	}
}

// Writes the facts among `facts` of the kinds `kinds`, each on a line at `level` when `pretty`: a comment as XML spells
// it and an instruction or declaration validated/normalized for XML 1.0 when not already read by XML. A comment that
// follows a sibling in compact text would read as the inline comment of that sibling, so `lead` puts it on a line of
// its own.
@(private = "file")
put_misc :: proc(s: ^Writing, facts: []tape.Fact, kinds: tape.Facts, level: int, pretty, lead: bool) {
	for f in facts {
		if f.kind not_in kinds {
			continue
		}
		if f.kind in tape.COMMENTS {
			body, _ := write.comment_body(s.doc, f)
			if !comment_holds(body) {
				s.w.dropped += {f.kind}
				continue
			}
			begin(s, level, pretty, true)
			if lead && !pretty {
				write.put_byte(s.out, '\n')
			}
			put_str(s.out, "<!--")
			write.put(s.out, body)
			put_str(s.out, "-->")
			continue
		}
		span := tape.span_bytes(s.doc, f.lo, f.n)
		if s.xml {
			begin(s, level, pretty, true)
			if lead && !pretty {
				write.put_byte(s.out, '\n')
			}
			write.put(s.out, span)
			if f.kind == .Doctype {
				s.has_doctype = true
			}
			continue
		}
		#partial switch f.kind {
		case .Directive:
			if s.wrote || !valid_xml_declaration(span) {
				s.w.dropped += {.Directive}
				continue
			}
			begin(s, level, pretty, true)
			write.put(s.out, span)
		case .Doctype:
			if s.has_doctype {
				s.w.dropped += {.Doctype}
				continue
			}
			dt := parse_xml_doctype(s, span)
			if s.w.err != nil {
				return
			}
			if !dt.ok {
				s.w.dropped += {.Doctype}
				continue
			}
			s.has_doctype = true
			begin(s, level, pretty, true)
			if lead && !pretty {
				write.put_byte(s.out, '\n')
			}
			if len(dt.verbatim) > 0 {
				write.put(s.out, dt.verbatim)
			} else {
				put_str(s.out, "<!DOCTYPE ")
				write.put(s.out, dt.name)
				if len(dt.kw) > 0 {
					write.put_byte(s.out, ' ')
					put_str(s.out, dt.kw)
					write.put_byte(s.out, ' ')
					write.put(s.out, dt.first)
					if len(dt.second) > 0 {
						write.put_byte(s.out, ' ')
						write.put(s.out, dt.second)
					}
				}
				write.put_byte(s.out, '>')
			}
		case .Instruction, .Instruction_Foot:
			inner, ok := xml_pi_inner(span)
			if !ok {
				s.w.dropped += {f.kind}
				continue
			}
			begin(s, level, pretty, true)
			if lead && !pretty {
				write.put_byte(s.out, '\n')
			}
			put_str(s.out, "<?")
			write.put(s.out, inner)
			put_str(s.out, "?>")
		}
	}
}

@(private = "file")
valid_xml_declaration :: proc "contextless" (span: []u8) -> bool #no_bounds_check {
	if len(span) < 7 {
		return false
	}
	p := raw_data(span)
	end := intrinsics.ptr_offset(p, len(span))
	if !declares(p, end) {
		return false
	}
	next, kind, _, _, _ := declaration(p, end)
	return kind == .None && next == end
}

@(private = "file")
ascii_eq_ci :: proc "contextless" (a: [^]u8, word: string) -> bool #no_bounds_check {
	for i in 0 ..< len(word) {
		if a[i] | 0x20 != word[i] {
			return false
		}
	}
	return true
}

@(private = "file")
Xml_Doctype_Parts :: struct {
	verbatim: []u8,
	name:     []u8,
	kw:       string,
	first:    []u8,
	second:   []u8,
	ok:       bool,
}

@(private = "file")
parse_xml_doctype :: proc(s: ^Writing, span: []u8) -> Xml_Doctype_Parts #no_bounds_check {
	if len(span) < 11 || span[0] != '<' || span[1] != '!' || span[len(span) - 1] != '>' {
		return {}
	}
	base := raw_data(span)
	if !ascii_eq_ci(base[2:], "doctype") {
		return {}
	}
	end := intrinsics.ptr_offset(base, len(span) - 1)
	p := base[9:]
	ws := kernel.skip_ws(p, end)
	if ws == p || ws >= end {
		return {}
	}
	n, nf := name_end(ws, end)
	if nf != .None || n == ws {
		return {}
	}
	name := ws[:intrinsics.ptr_sub(n, ws)]
	q := kernel.skip_ws(n, end)
	if q == end {
		return {name = name, ok = true}
	}
	if q == n && q[0] != '[' {
		return {}
	}
	rem := intrinsics.ptr_sub(end, q)
	if rem >= 6 && (ascii_eq_ci(q, "system") || ascii_eq_ci(q, "public")) {
		is_public := q[0] | 0x20 == 'p'
		q2 := kernel.skip_ws(q[6:], end)
		if q2 == q[6:] || q2 >= end {
			return {}
		}
		after1, k1, _ := literal(q2, end, is_public)
		if k1 != .None {
			return {}
		}
		first := q2[:intrinsics.ptr_sub(after1, q2)]
		if !is_public {
			tail := kernel.skip_ws(after1, end)
			if tail == end {
				return {name = name, kw = "SYSTEM", first = first, ok = true}
			}
		} else {
			q3 := kernel.skip_ws(after1, end)
			if q3 == after1 || q3 >= end {
				return {}
			}
			after2, k2, _ := literal(q3, end, false)
			if k2 != .None {
				return {}
			}
			second := q3[:intrinsics.ptr_sub(after2, q3)]
			tail := kernel.skip_ws(after2, end)
			if tail == end {
				return {name = name, kw = "PUBLIC", first = first, second = second, ok = true}
			}
		}
	}
	// Fallback for DOCTYPE declarations carrying an XML internal subset (`[...]`).
	if string(span[:9]) == "<!DOCTYPE" {
		ctx := context
		w := Walk(hook.No_Hooks, false){base = base, allocator = s.w.allocator, ctx = &ctx, tier = kernel.tier(), unread = true, expansion = max(u64), dtd_only = true}
		full_end := intrinsics.ptr_offset(base, len(span))
		r, _, kind, _ := doctype(&w, span, base, full_end, false)
		dtd_free(w.dtd)
		if kind == NO_MEMORY {
			s.w.err = .Out_Of_Memory
			return {}
		}
		if kind == .None && r == full_end {
			return {verbatim = span, ok = true}
		}
	}
	return {}
}

// Extracts and validates the `<target>[<ws><data>]` interior of a non-XML processing instruction (`<?...?>` or HTML `<?...>`).
@(private = "file")
xml_pi_inner :: proc "contextless" (span: []u8) -> (inner: []u8, ok: bool) #no_bounds_check {
	if len(span) < 4 || span[0] != '<' || span[1] != '?' || span[len(span) - 1] != '>' {
		return nil, false
	}
	body_end := len(span) - 2 if span[len(span) - 2] == '?' else len(span) - 1
	inner = span[2:body_end]
	if len(inner) == 0 {
		return nil, false
	}
	p := raw_data(inner)
	end := intrinsics.ptr_offset(p, len(inner))
	t, nf, colon := name_end_colon(p, end)
	if nf != .None || colon || t == p {
		return nil, false
	}
	tlen := intrinsics.ptr_sub(t, p)
	if tlen == 3 && p[0] | 0x20 == 'x' && p[1] | 0x20 == 'm' && p[2] | 0x20 == 'l' {
		return nil, false
	}
	if t == end {
		return inner, true
	}
	if !kernel.is_ws(t[0]) {
		return nil, false
	}
	prev := u8(0)
	for q := t; q < end; {
		c := q[0]
		if c >= 0x80 {
			nq, k := spell.utf8_char(q, end)
			if k != .None || (c == 0xef && non_char(q, end)) {
				return nil, false
			}
			prev = 0
			q = nq
			continue
		}
		if c < 0x20 && c != '\t' && c != '\n' && c != '\r' {
			return nil, false
		}
		if prev == '?' && c == '>' {
			return nil, false
		}
		prev = c
		q = q[1:]
	}
	return inner, true
}

// Whether `body` can stand in an XML comment: valid UTF-8, no U+FFFE/U+FFFF noncharacter, no `--`, no trailing `-`,
// and no control character but tab and the line ends.
@(private)
comment_holds :: proc "contextless" (body: []u8) -> bool #no_bounds_check {
	prev := u8(0)
	p := raw_data(body)
	end := intrinsics.ptr_offset(p, len(body))
	for i := 0; i < len(body); {
		c := body[i]
		if c >= 0x80 {
			q, kind := spell.utf8_char(p[i:], end)
			if kind != .None || c == 0xef && non_char(p[i:], end) {
				return false
			}
			prev = 0
			i = intrinsics.ptr_sub(q, p)
			continue
		}
		if c < 0x20 && c != '\t' && c != '\n' && c != '\r' || c == '-' && prev == '-' {
			return false
		}
		prev = c
		i += 1
	}
	return prev != '-'
}

// Whether `facts` hold a comment or instruction that ends its element.
@(private)
has_foot :: proc "contextless" (facts: []tape.Fact) -> bool {
	for f in facts {
		if f.kind == .Comment_Foot || f.kind == .Instruction_Foot {
			return true
		}
	}
	return false
}
