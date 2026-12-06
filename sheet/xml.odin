package sheet

import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Minimal freestanding pull XML reader and escaping writer for spreadsheet entries.
// Zero dependency on sibling `stury:xml`. Validates UTF-8, tag nesting, matching end tags,
// comments, processing instructions, CDATA, and standard + numeric XML character entities.

@(private)
Xml_Token_Kind :: enum u8 {
	Eof,
	Start_Elem,
	End_Elem,
	Text,
}

@(private)
Xml_Attr :: struct {
	name:    string,
	raw_val: string,
	has_amp: bool,
}

@(private)
Xml_Token :: struct {
	kind:         Xml_Token_Kind,
	name:         string,
	text:         string,
	self_closing: bool,
	is_cdata:     bool,
	has_amp:      bool,
}

@(private)
Xml_Reader :: struct {
	src:         []u8,
	pos:         int,
	max_depth:   int,
	lax_utf8:    bool,
	tolerated:   bool,
	saw_root:    bool,
	closed_root: bool,
	stack:       [dynamic]string,
	attrs:       [dynamic]Xml_Attr,
	steps:       ^u64,
	step_limit:  u64,
	allocator:   runtime.Allocator,
}

@(private, require_results)
xml_reader_init :: proc(
	r: ^Xml_Reader,
	src: []u8,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> tape.Error {
	bom := spell.bom_length(src)
	body := src[bom:]
	tolerated := false
	if !utf8.valid_string(string(body)) {
		if !lax_utf8 {
			return fault_at(u64(bom), .Invalid_Utf8)
		}
		tolerated = true
	}
	// Reject raw illegal XML 1.0 control bytes and forbidden non-characters (U+FFFE, U+FFFF).
	for i := 0; i < len(body); i += 1 {
		c := body[i]
		if c < 0x20 && c != '\t' && c != '\n' && c != '\r' {
			return fault_at(u64(bom + i), .Bad_Xml)
		}
		if c == 0xEF && i + 2 < len(body) && body[i + 1] == 0xBF && (body[i + 2] == 0xBE || body[i + 2] == 0xBF) {
			return fault_at(u64(bom + i), .Bad_Xml)
		}
	}
	cap_d := int(min(max_depth, u64(max(int))))
	if cap_d <= 0 {
		cap_d = 10_000
	}
	r^ = {
		src        = body,
		pos        = 0,
		max_depth  = cap_d,
		lax_utf8   = lax_utf8,
		tolerated  = tolerated,
		stack      = make([dynamic]string, allocator),
		attrs      = make([dynamic]Xml_Attr, allocator),
		steps      = steps,
		step_limit = step_limit,
		allocator  = allocator,
	}
	return nil
}

@(private)
xml_reader_destroy :: proc(r: ^Xml_Reader) {
	if r == nil {
		return
	}
	delete(r.stack)
	delete(r.attrs)
	r^ = {}
}

@(private)
xml_is_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\r' || c == '\n'
}

@(private)
xml_is_name_start :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_' || c == ':' || c >= 0x80
}

@(private)
xml_is_name_char :: #force_inline proc "contextless" (c: u8) -> bool {
	return xml_is_name_start(c) || (c >= '0' && c <= '9') || c == '-' || c == '.'
}

// Returns the local part of a possibly namespace-prefixed XML name (`"r:id"` -> `"id"`).
@(private)
xml_local_name :: #force_inline proc "contextless" (name: string) -> string #no_bounds_check {
	for i := len(name) - 1; i >= 0; i -= 1 {
		if name[i] == ':' {
			return name[i + 1:]
		}
	}
	return name
}

@(private)
xml_find_attr :: proc "contextless" (attrs: []Xml_Attr, exact_name: string) -> (Xml_Attr, bool) {
	for a in attrs {
		if a.name == exact_name {
			return a, true
		}
	}
	return {}, false
}

@(private)
xml_find_attr_local :: proc "contextless" (attrs: []Xml_Attr, local_name: string) -> (Xml_Attr, bool) {
	for a in attrs {
		if xml_local_name(a.name) == local_name {
			return a, true
		}
	}
	return {}, false
}

@(private, require_results)
xml_read_name :: proc "contextless" (src: []u8, pos: ^int) -> (name: string, ok: bool) #no_bounds_check {
	p := pos^
	if p >= len(src) || !xml_is_name_start(src[p]) {
		return "", false
	}
	start := p
	p += 1
	for p < len(src) && xml_is_name_char(src[p]) {
		p += 1
	}
	pos^ = p
	return string(src[start:p]), true
}

@(private)
xml_skip_ws :: #force_inline proc "contextless" (src: []u8, pos: ^int) #no_bounds_check {
	p := pos^
	for p < len(src) && xml_is_ws(src[p]) {
		p += 1
	}
	pos^ = p
}

@(private)
xml_skip_doctype :: proc "contextless" (src: []u8, pos: ^int) -> bool #no_bounds_check {
	p := pos^
	depth := 1
	in_quote: u8 = 0
	for p < len(src) && depth > 0 {
		c := src[p]
		if in_quote != 0 {
			if c == in_quote {
				in_quote = 0
			}
			p += 1
			continue
		}
		if c == '"' || c == '\'' {
			in_quote = c
		} else if c == '<' {
			depth += 1
		} else if c == '>' {
			depth -= 1
		}
		p += 1
	}
	if depth != 0 || in_quote != 0 {
		return false
	}
	pos^ = p
	return true
}

// Advances to the next XML token (`Start_Elem`, `End_Elem`, `Text`, or `Eof`).
// When returning `Start_Elem`, attributes are available in `r.attrs[:]`.
// Self-closing elements (`<tag/>`) set `tok.self_closing = true` and do NOT push onto `r.stack`.
@(private, require_results)
xml_next :: proc(r: ^Xml_Reader) -> (tok: Xml_Token, err: tape.Error) {
	clear(&r.attrs)
	src := r.src
	n := len(src)

	for r.pos < n {
		if r.steps != nil && r.step_limit > 0 {
			bump_steps(r.steps, r.step_limit) or_return
		}
		if src[r.pos] != '<' {
			start := r.pos
			has_amp := false
			for r.pos < n && src[r.pos] != '<' {
				c := src[r.pos]
				if c == '&' {
					has_amp = true
				} else if c == ']' && r.pos + 2 < n && src[r.pos + 1] == ']' && src[r.pos + 2] == '>' {
					return {}, fault_at(u64(r.pos), .Bad_Xml)
				}
				r.pos += 1
			}
			raw := string(src[start:r.pos])
			if len(r.stack) == 0 {
				// Outside root element, only whitespace is permitted.
				for b in transmute([]u8)raw {
					if !xml_is_ws(b) {
						return {}, fault_at(u64(start), .Bad_Xml)
					}
				}
				continue
			}
			if has_amp {
				xml_validate_entities(raw, start) or_return
			}
			return {kind = .Text, text = raw, has_amp = has_amp}, nil
		}

		// Starts with '<'.
		lt := r.pos
		if lt + 1 >= n {
			return {}, fault_at(u64(lt), .Truncated)
		}
		next := src[lt + 1]

		// Processing instruction or XML declaration `<? ... ?>`.
		if next == '?' {
			p := lt + 2
			found := false
			for p + 1 < n {
				if src[p] == '?' && src[p + 1] == '>' {
					r.pos = p + 2
					found = true
					break
				}
				p += 1
			}
			if !found {
				return {}, fault_at(u64(lt), .Bad_Xml)
			}
			continue
		}

		// Comment `<!-- ... -->`, CDATA `<![CDATA[ ... ]]>`, or DOCTYPE `<!DOCTYPE ...>`.
		if next == '!' {
			if lt + 3 < n && src[lt + 2] == '-' && src[lt + 3] == '-' {
				p := lt + 4
				found := false
				for p + 2 < n {
					if src[p] == '-' && src[p + 1] == '-' {
						if src[p + 2] == '>' {
							r.pos = p + 3
							found = true
							break
						}
						// `--` is forbidden inside XML comments.
						return {}, fault_at(u64(p), .Bad_Xml)
					}
					p += 1
				}
				if !found {
					return {}, fault_at(u64(lt), .Bad_Xml)
				}
				continue
			}
			if lt + 8 < n && string(src[lt + 2:lt + 9]) == "[CDATA[" {
				if len(r.stack) == 0 {
					return {}, fault_at(u64(lt), .Bad_Xml)
				}
				p := lt + 9
				start := p
				found := false
				for p + 2 < n {
					if src[p] == ']' && src[p + 1] == ']' && src[p + 2] == '>' {
						r.pos = p + 3
						found = true
						return {kind = .Text, text = string(src[start:p]), is_cdata = true}, nil
					}
					p += 1
				}
				if !found {
					return {}, fault_at(u64(lt), .Bad_Xml)
				}
			}
			if lt + 8 < n && string(src[lt + 2:lt + 9]) == "DOCTYPE" {
				if r.saw_root {
					return {}, fault_at(u64(lt), .Bad_Xml)
				}
				p := lt + 9
				if !xml_skip_doctype(src, &p) {
					return {}, fault_at(u64(lt), .Bad_Xml)
				}
				r.pos = p
				continue
			}
			return {}, fault_at(u64(lt), .Bad_Xml)
		}

		// End tag `</name>`.
		if next == '/' {
			p := lt + 2
			name, ok := xml_read_name(src, &p)
			if !ok {
				return {}, fault_at(u64(lt), .Bad_Xml)
			}
			xml_skip_ws(src, &p)
			if p >= n || src[p] != '>' {
				return {}, fault_at(u64(p), .Bad_Xml)
			}
			r.pos = p + 1
			if len(r.stack) == 0 || r.stack[len(r.stack) - 1] != name {
				return {}, fault_at(u64(lt), .Bad_Xml)
			}
			pop(&r.stack)
			if len(r.stack) == 0 {
				r.closed_root = true
			}
			return {kind = .End_Elem, name = name}, nil
		}

		// Start tag `<name ...>` or `<name .../>`.
		if r.closed_root {
			return {}, fault_at(u64(lt), .Bad_Xml)
		}
		p := lt + 1
		name, ok := xml_read_name(src, &p)
		if !ok {
			return {}, fault_at(u64(lt), .Bad_Xml)
		}
		r.saw_root = true

		self_closing := false
		for {
			had_ws := false
			for p < n && xml_is_ws(src[p]) {
				had_ws = true
				p += 1
			}
			if p >= n {
				return {}, fault_at(u64(lt), .Truncated)
			}
			if src[p] == '>' {
				p += 1
				break
			}
			if src[p] == '/' {
				if p + 1 >= n || src[p + 1] != '>' {
					return {}, fault_at(u64(p), .Bad_Xml)
				}
				self_closing = true
				p += 2
				break
			}
			if !had_ws {
				return {}, fault_at(u64(p), .Bad_Xml)
			}
			attr_pos := p
			aname, aok := xml_read_name(src, &p)
			if !aok {
				return {}, fault_at(u64(p), .Bad_Xml)
			}
			for prev in r.attrs {
				if prev.name == aname {
					return {}, fault_at(u64(attr_pos), .Bad_Xml)
				}
			}
			xml_skip_ws(src, &p)
			if p >= n || src[p] != '=' {
				return {}, fault_at(u64(p), .Bad_Xml)
			}
			p += 1
			xml_skip_ws(src, &p)
			if p >= n || (src[p] != '"' && src[p] != '\'') {
				return {}, fault_at(u64(p), .Bad_Xml)
			}
			quote := src[p]
			p += 1
			vstart := p
			has_amp := false
			for p < n && src[p] != quote {
				if src[p] == '&' {
					has_amp = true
				} else if src[p] == '<' {
					return {}, fault_at(u64(p), .Bad_Xml)
				}
				p += 1
			}
			if p >= n {
				return {}, fault_at(u64(vstart), .Truncated)
			}
			raw_val := string(src[vstart:p])
			if has_amp {
				xml_validate_entities(raw_val, vstart) or_return
			}
			p += 1
			if _, aerr := append(&r.attrs, Xml_Attr{name = aname, raw_val = raw_val, has_amp = has_amp}); aerr != nil {
				return {}, aerr
			}
		}

		r.pos = p
		if !self_closing {
			if len(r.stack) >= r.max_depth {
				return {}, tape.Exceeded{at = u64(lt), kind = .Depth}
			}
			if _, aerr := append(&r.stack, name); aerr != nil {
				return {}, aerr
			}
		} else if len(r.stack) == 0 {
			r.closed_root = true
		}
		return {kind = .Start_Elem, name = name, self_closing = self_closing}, nil
	}

	if !r.saw_root || len(r.stack) != 0 {
		return {}, fault_at(u64(r.pos), .Truncated)
	}
	return {kind = .Eof}, nil
}

// Appends decoded XML text (expanding standard & numeric character references) to `dst`.
@(private, require_results)
xml_unescape_append :: proc(dst: ^[dynamic]u8, raw: string, is_cdata: bool, has_amp: bool) -> tape.Error {
	if len(raw) == 0 {
		return nil
	}
	if is_cdata || !has_amp {
		// Still normalize CR / CRLF -> LF per XML 1.0 §2.11 if needed, or copy directly when no '\r'.
		if !has_cr(raw) {
			if _, aerr := append(dst, ..transmute([]u8)raw); aerr != nil {
				return aerr
			}
			return nil
		}
		b := transmute([]u8)raw
		for i := 0; i < len(b); i += 1 {
			c := b[i]
			if c == '\r' {
				if i + 1 < len(b) && b[i + 1] == '\n' {
					i += 1
				}
				if _, aerr := append(dst, '\n'); aerr != nil {
					return aerr
				}
			} else {
				if _, aerr := append(dst, c); aerr != nil {
					return aerr
				}
			}
		}
		return nil
	}

	b := transmute([]u8)raw
	i := 0
	for i < len(b) {
		c := b[i]
		if c == '\r' {
			if i + 1 < len(b) && b[i + 1] == '\n' {
				i += 1
			}
			if _, aerr := append(dst, '\n'); aerr != nil {
				return aerr
			}
			i += 1
			continue
		}
		if c != '&' {
			start := i
			for i < len(b) && b[i] != '&' && b[i] != '\r' {
				i += 1
			}
			if _, aerr := append(dst, ..b[start:i]); aerr != nil {
				return aerr
			}
			continue
		}

		// Entity reference `&...;`.
		semi := -1
		lim := min(len(b), i + 16)
		for j in i + 1 ..< lim {
			if b[j] == ';' {
				semi = j
				break
			}
		}
		if semi < 0 {
			return fault_at(u64(i), .Bad_Xml)
		}
		ent := string(b[i + 1:semi])
		switch ent {
		case "amp":
			if _, aerr := append(dst, '&'); aerr != nil { return aerr }
		case "lt":
			if _, aerr := append(dst, '<'); aerr != nil { return aerr }
		case "gt":
			if _, aerr := append(dst, '>'); aerr != nil { return aerr }
		case "quot":
			if _, aerr := append(dst, '"'); aerr != nil { return aerr }
		case "apos":
			if _, aerr := append(dst, '\''); aerr != nil { return aerr }
		case:
			if len(ent) < 2 || ent[0] != '#' {
				return fault_at(u64(i), .Bad_Xml)
			}
			cp, cp_ok := parse_xml_char_ref(ent[1:])
			if !cp_ok {
				return fault_at(u64(i), .Bad_Xml)
			}
			enc, enc_n := utf8.encode_rune(cp)
			if _, aerr := append(dst, ..enc[:enc_n]); aerr != nil {
				return aerr
			}
		}
		i = semi + 1
	}
	return nil
}

@(private)
has_cr :: #force_inline proc "contextless" (s: string) -> bool {
	for c in transmute([]u8)s {
		if c == '\r' {
			return true
		}
	}
	return false
}

// Validates every `&...;` entity or character reference in `raw` without allocating.
@(private, require_results)
xml_validate_entities :: proc "contextless" (raw: string, base_pos: int) -> tape.Error {
	b := transmute([]u8)raw
	i := 0
	for i < len(b) {
		if b[i] != '&' {
			i += 1
			continue
		}
		semi := -1
		lim := min(len(b), i + 16)
		for j in i + 1 ..< lim {
			if b[j] == ';' {
				semi = j
				break
			}
		}
		if semi < 0 {
			return fault_at(u64(base_pos + i), .Bad_Xml)
		}
		ent := string(b[i + 1:semi])
		switch ent {
		case "amp", "lt", "gt", "quot", "apos":
		case:
			if len(ent) < 2 || ent[0] != '#' {
				return fault_at(u64(base_pos + i), .Bad_Xml)
			}
			if _, ok := parse_xml_char_ref(ent[1:]); !ok {
				return fault_at(u64(base_pos + i), .Bad_Xml)
			}
		}
		i = semi + 1
	}
	return nil
}

@(private)
parse_xml_char_ref :: proc "contextless" (body: string) -> (r: rune, ok: bool) {
	if len(body) == 0 {
		return 0, false
	}
	v := u32(0)
	// XML 1.0 §4.1 requires lowercase `x` in hex character references (`&#x...;`).
	if body[0] == 'x' {
		if len(body) < 2 {
			return 0, false
		}
		for c in transmute([]u8)body[1:] {
			d: u32
			switch {
			case c >= '0' && c <= '9': d = u32(c - '0')
			case c >= 'a' && c <= 'f': d = u32(c - 'a' + 10)
			case c >= 'A' && c <= 'F': d = u32(c - 'A' + 10)
			case: return 0, false
			}
			if v > 0x10FFFF {
				return 0, false
			}
			v = v * 16 + d
		}
	} else {
		for c in transmute([]u8)body {
			if c < '0' || c > '9' {
				return 0, false
			}
			if v > 0x10FFFF {
				return 0, false
			}
			v = v * 10 + u32(c - '0')
		}
	}
	// XML 1.0 valid Char production: #x9 | #xA | #xD | [#x20-#xD7FF] | [#xE000-#xFFFD] | [#x10000-#x10FFFF].
	valid := v == 0x09 || v == 0x0A || v == 0x0D ||
		(v >= 0x20 && v <= 0xD7FF) ||
		(v >= 0xE000 && v <= 0xFFFD) ||
		(v >= 0x10000 && v <= 0x10FFFF)
	if !valid {
		return 0, false
	}
	return rune(v), true
}

// Decodes an attribute value, returning `attr.raw_val` directly when no entities exist.
@(private, require_results)
xml_attr_value :: proc(attr: Xml_Attr, scratch: ^[dynamic]u8) -> (val: string, err: tape.Error) {
	if !attr.has_amp && !has_cr(attr.raw_val) {
		return attr.raw_val, nil
	}
	clear(scratch)
	xml_unescape_append(scratch, attr.raw_val, false, attr.has_amp) or_return
	return string(scratch[:]), nil
}

// Validates that `xml_bytes` is well-formed XML to EOF.
@(private, require_results)
xml_validate_well_formed :: proc(
	xml_bytes: []u8,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> (tolerated: bool, err: tape.Error) {
	xr: Xml_Reader
	xml_reader_init(&xr, xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	defer xml_reader_destroy(&xr)
	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			return xr.tolerated, nil
		}
		if tok.kind == .Start_Elem {
			for a in xr.attrs {
				if a.has_amp {
					clear(&scratch)
					xml_unescape_append(&scratch, a.raw_val, false, true) or_return
				}
			}
		} else if tok.kind == .Text && tok.has_amp && !tok.is_cdata {
			clear(&scratch)
			xml_unescape_append(&scratch, tok.text, false, true) or_return
		}
	}
}

// ============================================================================
// XML Escaping Writer Helpers
// ============================================================================

@(private)
xml_has_illegal_ctrl :: proc "contextless" (s: string) -> bool {
	b := transmute([]u8)s
	for i := 0; i < len(b); i += 1 {
		c := b[i]
		if c < 0x20 && c != '\t' && c != '\n' && c != '\r' {
			return true
		}
		if c == 0xEF && i + 2 < len(b) && b[i + 1] == 0xBF && (b[i + 2] == 0xBE || b[i + 2] == 0xBF) {
			return true
		}
	}
	return false
}

@(private, require_results)
xml_append_escaped :: proc(dst: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	b := transmute([]u8)s
	start := 0
	for i := 0; i < len(b); i += 1 {
		esc: string
		switch b[i] {
		case '&':  esc = "&amp;"
		case '<':  esc = "&lt;"
		case '>':  esc = "&gt;"
		case '"':  esc = "&quot;"
		case '\'': esc = "&apos;"
		case '\r': esc = "&#13;"
		case:      continue
		}
		if i > start {
			append(dst, ..b[start:i]) or_return
		}
		append(dst, ..transmute([]u8)esc) or_return
		start = i + 1
	}
	if start < len(b) {
		append(dst, ..b[start:]) or_return
	}
	return nil
}
