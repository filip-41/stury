package xml

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// References to the entities of the DTD while a walk reads: what each may stand for where it stands, the sizes the
// expansion budget adds, the descent into a replacement text that holds markup, which the walk reads over the
// entity's literal in the internal subset, and the attribute defaults a tag receives.

// The flags of an entity that its references take on.
@(private)
REFERENCE_FLAGS :: Entity_Flags{.Markup, .Element, .Respelled, .Cdata_End, .External_Ref, .Unparsed_Ref, .Undeclared_Ref}

// The character a predefined entity stands for, by name.
@(private)
predefined :: #force_inline proc "contextless" (name: []u8) -> (r: rune, ok: bool) {
	switch string(name) {
	case "lt":   return '<', true
	case "gt":   return '>', true
	case "amp":  return '&', true
	case "apos": return '\'', true
	case "quot": return '"', true
	}
	return 0, false
}

// Judges the reference at `p`, a well-formed `&name;` to no predefined entity, in content or in an attribute value.
// Returns its length and its fault, or one past the index of the entity to descend into, whose replacement text holds
// markup. A reference at the document's level adds its entity's size to the expansion total.
@(private, cold)
entity_reference :: #force_no_inline proc "contextless" (d: ^Dtd, p, end: [^]u8, attr: bool) -> (n: int, kind: tape.Fault_Kind, detail: Detail, entity: u32) #no_bounds_check {
	t, _ := name_end(p[1:], end)
	n = intrinsics.ptr_sub(t, p) + 1
	name := p[1:][:n - 2]
	if _, ok := predefined(name); ok {
		return n, .None, .None, 0
	}
	i := dtd_find(&d.view, .General, name)
	if i == NO_DECL {
		if .Html in d.flags {
			if _, ok := spell.entity_named(name); ok {
				return n, .None, .None, 0
			}
		}
		kind, detail = unread(d, true)
		return
	}
	flags := d.entities[i].flags
	if .Unparsed in flags {
		return n, .Bad_Char, .Unparsed_Entity, 0
	}
	if .External in flags {
		if attr {
			return n, .Bad_Char, .External_Entity, 0
		}
		kind, detail = unread(d, false)
		return
	}
	size, refs, mk, md := measure(d, i, 0)
	if mk != .None {
		return n, mk, md, 0
	}
	switch {
	case .Unparsed_Ref in refs:
		return n, .Bad_Char, .Unparsed_Entity, 0
	case .External_Ref in refs && attr:
		return n, .Bad_Char, .External_Entity, 0
	case .External_Ref in refs:
		if kind, detail = unread(d, false); kind != .None {
			return
		}
	case .Undeclared_Ref in refs:
		if kind, detail = unread(d, true); kind != .None {
			return
		}
	}
	if .Markup in refs {
		if attr {
			return n, .Bad_Char, .Attribute_Lt, 0
		}
	} else if .Cdata_End in refs && !attr {
		return n, .Bad_Char, .Cdata_End, 0
	}
	if d.sealed && d.depth == 0 && !budget(d, size) {
		return n, EXPANSION, .None, 0
	}
	if .Markup in refs && !attr {
		return n, .Bad_Char, .None, i + 1
	}
	return n, .None, .None, 0
}

// Adds `size` to the expansion total. Returns false past the limit.
@(private)
budget :: #force_inline proc "contextless" (d: ^Dtd, size: u64) -> bool {
	d.total = saturating_add(d.total, size)
	return d.total <= d.limit
}

// The fault of a reference to an entity whose text is not read, an undeclared one when `undeclared`: a document whose
// DTD was read whole, or that says it is standalone, declares every entity it refers to.
@(private)
unread :: proc "contextless" (d: ^Dtd, undeclared: bool) -> (tape.Fault_Kind, Detail) {
	if undeclared && .Standalone in d.flags {
		return .Bad_Char, .Undeclared_Entity
	}
	if d.tolerate {
		d.took = true
		return .None, .None
	}
	if undeclared && .Complete in d.flags {
		return .Bad_Char, .Undeclared_Entity
	}
	return .Bad_Char, .Unread_Entity
}

// The size the replacement text of entity `i` expands to with the references it holds, and the flags it takes on from
// them, or the fault of a reference in it. A sealed DTD keeps both on the entity, so each is measured once.
@(private)
measure :: proc "contextless" (d: ^Dtd, i: u32, nest: int) -> (size: u64, flags: Entity_Flags, kind: tape.Fault_Kind, detail: Detail) #no_bounds_check {
	e := &d.entities[i]
	if .Measured in e.flags {
		return e.size, e.flags & REFERENCE_FLAGS, .None, .None
	}
	if .Measuring in e.flags {
		return 0, {}, .Bad_Char, .Recursion
	}
	if nest >= MAX_NEST {
		return 0, {}, TOO_DEEP, .None
	}
	e.flags += {.Measuring}
	defer d.entities[i].flags -= {.Measuring}
	text := entity_text(&d.view, d.src, e)
	q := raw_data(text)
	end := q[len(text):]
	for q < end {
		c := q[0]
		switch c {
		case '<':
			flags += {.Markup}
			s, _ := markup_end(q, end)
			if s == q {
				if intrinsics.ptr_sub(end, q) >= 2 && NAME_BYTE[q[1]] != .No && NAME_BYTE[q[1]] != .Rest {
					flags += {.Element}
				}
				s = q[1:]
			}
			size += u64(intrinsics.ptr_sub(s, q))
			q = s
			continue
		case '&':
			if intrinsics.ptr_sub(end, q) >= 2 && q[1] == '#' {
				n, k, dt := reference_slow(q, end, d.xml_11)
				if k != .None {
					return 0, {}, .Bad_Char if k == .Truncated else k, .Reference if k == .Truncated else dt
				}
				size += u64(n)
				q = q[n:]
				continue
			}
			t, nf := name_end(q[1:], end)
			if nf != .None || t >= end || t[0] != ';' {
				return 0, {}, .Bad_Char, .Reference
			}
			n := intrinsics.ptr_sub(t, q) + 1
			name := q[1:][:n - 2]
			q = q[n:]
			if _, ok := predefined(name); ok {
				size += u64(n)
				continue
			}
			j := dtd_find(&d.view, .General, name)
			if j == NO_DECL {
				if .Html in d.flags {
					if value, ok := spell.entity_named(name); ok {
						size += u64(max(len(value), n))
						continue
					}
				}
				flags += {.Undeclared_Ref}
				size += u64(n)
				continue
			}
			ef := d.entities[j].flags
			if .Unparsed in ef {
				flags += {.Unparsed_Ref}
			} else if .External in ef {
				flags += {.External_Ref}
				size += u64(n)
			} else {
				s, f, k, dt := measure(d, j, nest + 1)
				if k != .None {
					return 0, {}, k, dt
				}
				size = saturating_add(size, max(s, 1))
				flags += f
			}
			e = &d.entities[i]
			continue
		case ']':
			if intrinsics.ptr_sub(end, q) >= 3 && q[1] == ']' && q[2] == '>' {
				flags += {.Cdata_End}
			}
		}
		size += 1
		q = q[1:]
	}
	if .Markup in flags && (.Lit_Stored in e.flags || .Stored in e.flags && respelled(raw_data(d.src)[e.lit_lo:][:e.lit_n])) {
		flags += {.Respelled}
	}
	e.size = size
	e.flags += flags + {.Measured}
	return
}

// The text that ends the comment, processing instruction or CDATA section `s` opens, empty when it opens none.
@(private = "file")
markup_close :: proc "contextless" (s: string) -> string {
	switch {
	case len(s) >= 4 && s[:4] == "<!--":      return "-->"
	case len(s) >= 9 && s[:9] == "<![CDATA[": return "]]>"
	case len(s) >= 2 && s[1] == '?':          return "?>"
	}
	return ""
}

// One past the comment, processing instruction or CDATA section at `q`, a `<`, and true, or `end` and false for one
// that `end` comes before the close of, and `q` and false for any other markup. A close starts past the opening.
@(private)
markup_end :: proc "contextless" (q, end: [^]u8) -> (past: [^]u8, closed: bool) #no_bounds_check {
	n := intrinsics.ptr_sub(end, q)
	close := markup_close(string(q[:n]))
	if close == "" {
		return q, false
	}
	open := 2 if close == "?>" else 4 if close == "-->" else 9
	for j := open + len(close) - 1; j < n; j += 1 {
		k := kernel.index_byte(q[j:n], '>')
		if k < 0 {
			break
		}
		j += k
		if string(q[j + 1 - len(close):][:len(close)]) == close {
			return q[j + 1:], true
		}
	}
	return end, false
}

// Whether a character reference in the literal `lit` stands where its character would read as something else than
// the reference does: as markup or a reference in character data, as a quote, a markup character or a line end in an
// attribute value, and anywhere inside a tag, a comment, an instruction or a CDATA section. A replacement text that
// holds markup and such a character is not the literal's markup, so it cannot be walked over the literal.
@(private)
respelled :: proc "contextless" (lit: []u8) -> bool #no_bounds_check {
	Place :: enum u8 {
		Data,
		Tag,
		Value,
		Close, // a comment, an instruction or a CDATA section, to `close`
	}
	place := Place.Data
	quote: u8
	close: string
	for i := 0; i < len(lit); i += 1 {
		c := lit[i]
		if c == '&' && i + 1 < len(lit) && lit[i + 1] == '#' {
			if place == .Tag || place == .Close {
				return true
			}
			_, r, _ := decode_reference(lit[i:])
			switch place {
			case .Data:
				if r == '<' || r == '&' || r == '>' || r == ']' {
					return true
				}
			case .Value:
				if r == '<' || r == '&' || r == '"' || r == '\'' || r == '\t' || r == '\n' || r == '\r' {
					return true
				}
			case .Tag, .Close:
			}
			continue
		}
		switch place {
		case .Data:
			if c == '<' {
				place, close = .Close, markup_close(string(lit[i:]))
				if close == "" {
					place = .Tag
				}
			}
		case .Tag:
			if c == '"' || c == '\'' {
				place, quote = .Value, c
			} else if c == '>' {
				place = .Data
			}
		case .Value:
			if c == quote {
				place = .Tag
			}
		case .Close:
			if len(lit) - i >= len(close) && string(lit[i:][:len(close)]) == close {
				place = .Data
				i += len(close) - 1
			}
		}
	}
	return false
}

// The bytes that hold the decode of `span`, a run of `src` or of a replacement text that may refer to the entities of
// `v`: its length, with each reference to an entity whose text is read counted at its replacement text's size.
// Stops immediately once the accumulated size passes `limit`.
@(private)
expansion_room :: proc "contextless" (v: ^Dtd_View, src, span: []u8, nest := 0, limit := max(u64)) -> u64 #no_bounds_check {
	room := u64(len(span))
	if nest >= MAX_NEST || room > limit {
		return room
	}
	for i := 0; i < len(span); i += 1 {
		if span[i] != '&' || i + 1 >= len(span) || span[i + 1] == '#' {
			continue
		}
		k := i + 1
		for k < len(span) && span[k] != ';' {
			k += 1
		}
		if k >= len(span) {
			break
		}
		name := span[i + 1:k]
		i = k
		if _, ok := predefined(name); ok {
			continue
		}
		j := dtd_find(v, .General, name)
		if j == NO_DECL {
			if .Html in v.flags {
				if value, ok := spell.entity_named(name); ok {
					room = saturating_add(room, u64(len(value)))
					if room > limit {
						return room
					}
				}
			}
			continue
		}
		e := &v.entities[j]
		if e.flags & {.External, .Unparsed} != {} {
			continue
		}
		size := e.size if .Measured in e.flags else expansion_room(v, src, entity_text(v, src, e), nest + 1, limit)
		room = saturating_add(room, size)
		if room > limit {
			return room
		}
	}
	return room
}
