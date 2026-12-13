package sheet

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Pull XML reader for spreadsheet entries.
// Validates UTF-8, XML 1.0 control bytes, tag nesting, matching end tags, duplicate
// attributes, comments, processing instructions, CDATA, and standard + numeric entities.

@(private)
Xml_Token_Kind :: enum u8 {
	Eof,
	Start_Elem,
	End_Elem,
	Text,
}

@(private)
Xml_Attr :: struct {
	name:      string,
	raw_val:   string,
	lo:        int,
	hi:        int,
	val_lo:    int,
	val_hi:    int,
	local_off: u16,
	has_amp:   bool,
	has_cr:    bool,
}

@(private)
Xml_Token :: struct {
	kind:         Xml_Token_Kind,
	self_closing: bool,
	is_cdata:     bool,
	has_amp:      bool,
	has_cr:       bool,
	local_off:    u16,
	lo:           int,
	hi:           int,
	name:         string,
	text:         string,
}

@(private = "file") XML_INLINE_STACK      :: 32
@(private = "file") XML_INLINE_ATTRS      :: 16
@(private = "file") XML_DUP_MAP_THRESHOLD :: 32

@(private)
Xml_Reader :: struct {
	src:            []u8,
	bom:            int,
	pos:            int,
	max_depth:      int,
	depth:          int,
	n_attrs:        int,
	lax_utf8:       bool,
	tolerated:      bool,
	saw_root:       bool,
	closed_root:    bool,
	inline_stack:   [XML_INLINE_STACK]string,
	overflow_stack: [dynamic]string,
	inline_attrs:   [XML_INLINE_ATTRS]Xml_Attr,
	overflow_attrs: [dynamic]Xml_Attr,
	steps:          ^u64,
	step_limit:     u64,
	allocator:      runtime.Allocator,
}

@(private = "file") XML_CF_WS         :: u8(1 << 0)
@(private = "file") XML_CF_NAME_START :: u8(1 << 1)
@(private = "file") XML_CF_NAME_CHAR  :: u8(1 << 2)
@(private = "file") XML_CF_TEXT_STOP  :: u8(1 << 3) // '<', '&', ']', '\r'

@(private = "file") XML_CF_NS :: XML_CF_NAME_START | XML_CF_NAME_CHAR

@(private = "file", rodata)
XML_CHAR_FLAGS := [256]u8{
	'\t' = XML_CF_WS, '\n' = XML_CF_WS, '\r' = XML_CF_WS | XML_CF_TEXT_STOP, ' ' = XML_CF_WS,
	'&'  = XML_CF_TEXT_STOP, '<' = XML_CF_TEXT_STOP, ']' = XML_CF_TEXT_STOP,
	'-'  = XML_CF_NAME_CHAR, '.' = XML_CF_NAME_CHAR,
	'0' ..= '9' = XML_CF_NAME_CHAR,
	':'  = XML_CF_NS, '_' = XML_CF_NS,
	'A' ..= 'Z' = XML_CF_NS,
	'a' ..= 'z' = XML_CF_NS,
	0x80 ..= 0xFF = XML_CF_NS,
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
	tolerated := xml_validate_bytes(body, bom, lax_utf8) or_return
	cap_d := int(min(max_depth, u64(max(int))))
	if cap_d <= 0 {
		cap_d = 10_000
	}
	r.src = body
	r.bom = bom
	r.pos = 0
	r.max_depth = cap_d
	r.depth = 0
	r.n_attrs = 0
	r.lax_utf8 = lax_utf8
	r.tolerated = tolerated
	r.saw_root = false
	r.closed_root = false
	r.overflow_stack = make([dynamic]string, allocator)
	r.overflow_attrs = make([dynamic]Xml_Attr, allocator)
	r.steps = steps
	r.step_limit = step_limit
	r.allocator = allocator
	return nil
}

@(private)
xml_reader_destroy :: proc(r: ^Xml_Reader) {
	if r == nil {
		return
	}
	delete(r.overflow_stack)
	delete(r.overflow_attrs)
	r.overflow_stack = {}
	r.overflow_attrs = {}
	r.depth = 0
	r.n_attrs = 0
}

@(private)
xml_attrs :: #force_inline proc "contextless" (r: ^Xml_Reader) -> []Xml_Attr #no_bounds_check {
	if len(r.overflow_attrs) > 0 {
		return r.overflow_attrs[:]
	}
	return r.inline_attrs[:r.n_attrs]
}

@(private = "file")
xml_stack_push :: #force_inline proc(r: ^Xml_Reader, name: string) -> runtime.Allocator_Error #no_bounds_check {
	if r.depth < XML_INLINE_STACK {
		r.inline_stack[r.depth] = name
		r.depth += 1
		return nil
	}
	append(&r.overflow_stack, name) or_return
	r.depth += 1
	return nil
}

@(private = "file")
xml_stack_top :: #force_inline proc "contextless" (r: ^Xml_Reader) -> string #no_bounds_check {
	if r.depth <= XML_INLINE_STACK {
		return r.inline_stack[r.depth - 1]
	}
	return r.overflow_stack[r.depth - XML_INLINE_STACK - 1]
}

@(private = "file")
xml_stack_pop :: #force_inline proc(r: ^Xml_Reader) {
	if r.depth > XML_INLINE_STACK {
		pop(&r.overflow_stack)
	}
	r.depth -= 1
}

@(private)
xml_attr_push :: #force_inline proc(r: ^Xml_Reader, a: Xml_Attr) -> runtime.Allocator_Error #no_bounds_check {
	if len(r.overflow_attrs) == 0 {
		if r.n_attrs < XML_INLINE_ATTRS {
			r.inline_attrs[r.n_attrs] = a
			r.n_attrs += 1
			return nil
		}
		reserve(&r.overflow_attrs, XML_INLINE_ATTRS * 2) or_return
		append(&r.overflow_attrs, ..r.inline_attrs[:]) or_return
	}
	append(&r.overflow_attrs, a) or_return
	r.n_attrs += 1
	return nil
}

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
xml_tok_local :: #force_inline proc "contextless" (tok: Xml_Token) -> string #no_bounds_check {
	return tok.name[tok.local_off:]
}

@(private)
xml_attr_local :: #force_inline proc "contextless" (a: Xml_Attr) -> string #no_bounds_check {
	return a.name[a.local_off:]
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

// Reads an XML Name and computes `local_off` (byte offset after the last `:`, or 0 if unprefixed).
@(private, require_results)
xml_read_name :: #force_inline proc "contextless" (src: []u8, pos: ^int) -> (name: string, local_off: u16, ok: bool) #no_bounds_check {
	p := pos^
	n := len(src)
	if p >= n || XML_CHAR_FLAGS[src[p]] & XML_CF_NAME_START == 0 {
		return "", 0, false
	}
	start := p
	last_colon := -1
	if src[p] == ':' {
		last_colon = p
	}
	p += 1
	for p < n {
		c := src[p]
		if XML_CHAR_FLAGS[c] & XML_CF_NAME_CHAR == 0 {
			break
		}
		if c == ':' {
			last_colon = p
		}
		p += 1
	}
	pos^ = p
	if last_colon >= 0 && last_colon + 1 - start <= int(max(u16)) {
		local_off = u16(last_colon + 1 - start)
	}
	return string(src[start:p]), local_off, true
}

@(private)
xml_skip_ws :: #force_inline proc "contextless" (src: []u8, pos: ^int) #no_bounds_check {
	p := pos^
	n := len(src)
	for p < n && XML_CHAR_FLAGS[src[p]] & XML_CF_WS != 0 {
		p += 1
	}
	pos^ = p
}

@(private = "file")
xml_skip_doctype :: proc "contextless" (src: []u8, pos: ^int) -> bool #no_bounds_check {
	p := pos^
	n := len(src)
	if p >= n || XML_CHAR_FLAGS[src[p]] & XML_CF_WS == 0 {
		return false
	}
	depth := 1
	in_quote: u8 = 0
	for p < n && depth > 0 {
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

// Parses `= "value"` (or `'value'`) starting at `q_in`, validates entities, and pushes the attribute onto `r`.
@(private, require_results)
xml_read_attr_rhs :: #force_inline proc(
	r: ^Xml_Reader,
	q_in: int,
	attr_lo: int,
	aname: string,
	aloc: u16,
) -> (q_out: int, err: tape.Error) #no_bounds_check {
	src := r.src
	n := len(src)
	q := q_in
	xml_skip_ws(src, &q)
	if q >= n || src[q] != '=' {
		return 0, fault_at(u64(q), .Bad_Xml)
	}
	q += 1
	xml_skip_ws(src, &q)
	if q >= n || (src[q] != '"' && src[q] != '\'') {
		return 0, fault_at(u64(q), .Bad_Xml)
	}
	quote := src[q]
	q += 1
	vstart := q
	has_amp := false
	has_cr_v := false
	for q < n {
		vc := src[q]
		if vc == quote {
			break
		}
		if vc == '&' {
			has_amp = true
		} else if vc == '\r' {
			has_cr_v = true
		} else if vc == '<' {
			return 0, fault_at(u64(q), .Bad_Xml)
		}
		q += 1
	}
	if q >= n {
		return 0, fault_at(u64(vstart), .Truncated)
	}
	vend := q
	raw_val := string(src[vstart:vend])
	if has_amp {
		xml_validate_entities(raw_val, vstart) or_return
	}
	q += 1
	xml_attr_push(r, Xml_Attr{
		name      = aname,
		raw_val   = raw_val,
		lo        = attr_lo,
		hi        = q,
		val_lo    = vstart,
		val_hi    = vend,
		local_off = aloc,
		has_amp   = has_amp,
		has_cr    = has_cr_v,
	}) or_return
	return q, nil
}

// Advances to the next XML token (`Start_Elem`, `End_Elem`, `Text`, or `Eof`).
// When returning `Start_Elem`, attributes are available via `xml_attrs(r)`.
// Self-closing elements (`<tag/>`) set `tok.self_closing = true` and do not push onto the stack.
@(private, require_results)
xml_next :: proc(r: ^Xml_Reader) -> (tok: Xml_Token, err: tape.Error) #no_bounds_check {
	r.n_attrs = 0
	if len(r.overflow_attrs) > 0 {
		clear(&r.overflow_attrs)
	}
	src := r.src
	n := len(src)

	for r.pos < n {
		if r.steps != nil && r.step_limit > 0 {
			bump_steps(r.steps, r.step_limit) or_return
		}
		p := r.pos
		if src[p] != '<' {
			start := p
			has_amp := false
			has_cr_v := false
			for p < n {
				c := src[p]
				if XML_CHAR_FLAGS[c] & XML_CF_TEXT_STOP != 0 {
					if c == '<' {
						break
					}
					if c == '&' {
						has_amp = true
					} else if c == '\r' {
						has_cr_v = true
					} else if p + 2 < n && src[p + 1] == ']' && src[p + 2] == '>' {
						r.pos = p
						return {}, fault_at(u64(p), .Bad_Xml)
					}
				}
				p += 1
			}
			r.pos = p
			raw := string(src[start:p])
			if r.depth == 0 {
				for k := start; k < p; k += 1 {
					if XML_CHAR_FLAGS[src[k]] & XML_CF_WS == 0 {
						return {}, fault_at(u64(start), .Bad_Xml)
					}
				}
				continue
			}
			if has_amp {
				xml_validate_entities(raw, start) or_return
			}
			return {kind = .Text, text = raw, lo = start, hi = p, has_amp = has_amp, has_cr = has_cr_v}, nil
		}

		// Starts with '<'.
		lt := p
		if lt + 1 >= n {
			return {}, fault_at(u64(lt), .Truncated)
		}
		next := src[lt + 1]

		// End tag `</name>`.
		if next == '/' {
			q := lt + 2
			name, loc_off, ok := xml_read_name(src, &q)
			if !ok {
				return {}, fault_at(u64(lt), .Bad_Xml)
			}
			xml_skip_ws(src, &q)
			if q >= n || src[q] != '>' {
				return {}, fault_at(u64(q), .Bad_Xml)
			}
			r.pos = q + 1
			if r.depth == 0 || xml_stack_top(r) != name {
				return {}, fault_at(u64(lt), .Bad_Xml)
			}
			xml_stack_pop(r)
			if r.depth == 0 {
				r.closed_root = true
			}
			return {kind = .End_Elem, name = name, local_off = loc_off, lo = lt, hi = q + 1}, nil
		}

		// Processing instruction or XML declaration `<?target ...?>`.
		if next == '?' {
			q := lt + 2
			_, _, tok_ok := xml_read_name(src, &q)
			if !tok_ok {
				return {}, fault_at(u64(lt), .Bad_Xml)
			}
			if q < n && XML_CHAR_FLAGS[src[q]] & XML_CF_WS == 0 && !(q + 1 < n && src[q] == '?' && src[q + 1] == '>') {
				return {}, fault_at(u64(q), .Bad_Xml)
			}
			found := false
			for q + 1 < n {
				if src[q] == '?' && src[q + 1] == '>' {
					r.pos = q + 2
					found = true
					break
				}
				q += 1
			}
			if !found {
				return {}, fault_at(u64(lt), .Bad_Xml)
			}
			continue
		}

		// Comment `<!-- ... -->`, CDATA `<![CDATA[ ... ]]>`, or DOCTYPE `<!DOCTYPE ...>`.
		if next == '!' {
			if lt + 3 < n && src[lt + 2] == '-' && src[lt + 3] == '-' {
				q := lt + 4
				found := false
				for q + 2 < n {
					if src[q] == '-' && src[q + 1] == '-' {
						if src[q + 2] == '>' {
							r.pos = q + 3
							found = true
							break
						}
						return {}, fault_at(u64(q), .Bad_Xml)
					}
					q += 1
				}
				if !found {
					return {}, fault_at(u64(lt), .Bad_Xml)
				}
				continue
			}
			if lt + 8 < n && string(src[lt + 2:lt + 9]) == "[CDATA[" {
				if r.depth == 0 {
					return {}, fault_at(u64(lt), .Bad_Xml)
				}
				q := lt + 9
				start := q
				has_cr_v := false
				for q + 2 < n {
					if src[q] == ']' && src[q + 1] == ']' && src[q + 2] == '>' {
						r.pos = q + 3
						return {kind = .Text, text = string(src[start:q]), lo = lt, hi = q + 3, is_cdata = true, has_cr = has_cr_v}, nil
					}
					if src[q] == '\r' {
						has_cr_v = true
					}
					q += 1
				}
				return {}, fault_at(u64(lt), .Bad_Xml)
			}
			if lt + 8 < n && string(src[lt + 2:lt + 9]) == "DOCTYPE" {
				if r.saw_root {
					return {}, fault_at(u64(lt), .Bad_Xml)
				}
				q := lt + 9
				if !xml_skip_doctype(src, &q) {
					return {}, fault_at(u64(lt), .Bad_Xml)
				}
				r.pos = q
				continue
			}
			return {}, fault_at(u64(lt), .Bad_Xml)
		}

		// Start tag `<name ...>` or `<name .../>`.
		if r.closed_root {
			return {}, fault_at(u64(lt), .Bad_Xml)
		}
		q := lt + 1
		name, loc_off, ok := xml_read_name(src, &q)
		if !ok {
			return {}, fault_at(u64(lt), .Bad_Xml)
		}
		r.saw_root = true

		self_closing := false
		for {
			had_ws := false
			for q < n && XML_CHAR_FLAGS[src[q]] & XML_CF_WS != 0 {
				had_ws = true
				q += 1
			}
			if q >= n {
				return {}, fault_at(u64(lt), .Truncated)
			}
			c := src[q]
			if c == '>' {
				q += 1
				break
			}
			if c == '/' {
				if q + 1 >= n || src[q + 1] != '>' {
					return {}, fault_at(u64(q), .Bad_Xml)
				}
				self_closing = true
				q += 2
				break
			}
			if !had_ws {
				return {}, fault_at(u64(q), .Bad_Xml)
			}
			if r.steps != nil && r.step_limit > 0 {
				bump_steps(r.steps, r.step_limit) or_return
			}
			attr_pos := q
			aname, aloc, aok := xml_read_name(src, &q)
			if !aok {
				return {}, fault_at(u64(q), .Bad_Xml)
			}
			if r.n_attrs >= XML_DUP_MAP_THRESHOLD {
				q, self_closing = xml_read_many_attrs(r, q, lt, aname, aloc, attr_pos) or_return
				break
			}
			for prev in xml_attrs(r) {
				if prev.name == aname {
					return {}, fault_at(u64(attr_pos), .Bad_Xml)
				}
			}

			q = xml_read_attr_rhs(r, q, attr_pos, aname, aloc) or_return
		}

		r.pos = q
		if !self_closing {
			if r.depth >= r.max_depth {
				return {}, tape.Exceeded{at = u64(lt), kind = .Depth}
			}
			xml_stack_push(r, name) or_return
		} else if r.depth == 0 {
			r.closed_root = true
		}
		return {kind = .Start_Elem, name = name, local_off = loc_off, lo = lt, hi = q, self_closing = self_closing}, nil
	}

	if !r.saw_root || r.depth != 0 {
		return {}, fault_at(u64(r.pos), .Truncated)
	}
	return {kind = .Eof, lo = r.pos, hi = r.pos}, nil
}
