package xml

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"

// Internal-subset `<!ATTLIST>`, `<!ENTITY>`, and parameter-entity reference (`%name;`) parsers.

// The attribute types of `AttType` that are a keyword, which `NOTATION` follows with names.
@(private = "file", rodata)
ATT_TYPES := [?]string{"CDATA", "ID", "IDREF", "IDREFS", "ENTITY", "ENTITIES", "NMTOKEN", "NMTOKENS", "NOTATION"}

// `<!ATTLIST S Name AttDef* S? >`, from past the keyword. Each attribute the element does not have yet is recorded.
// A default read from a parameter entity's stored replacement text has no bytes of the text to span and is refused.
@(private)
attlist_declaration :: proc "contextless" (d: ^Dtd, rw: ^Walk(hook.No_Hooks, false), p, end: [^]u8, stored: bool) -> ([^]u8, Dtd_Fault) #no_bounds_check {
	q, element_name, f := decl_head(p, end, .Attribute_Declaration, false, false)
	if f.kind != .None {
		return q, f
	}
	for {
		s := kernel.skip_ws(q, end)
		if s >= end {
			return s, {end, .Truncated, .None}
		}
		if s[0] == '>' {
			return s[1:], {}
		}
		if s == q {
			return s, {s, .Bad_Char, decl_rule(s, end, .Attribute_Declaration)}
		}
		name_at := s
		q, f = decl_name(s, end, .Attribute_Declaration)
		if f.kind != .None {
			return q, f
		}
		name := name_at[:intrinsics.ptr_sub(q, name_at)]
		q, f = gap(q, end, .Attribute_Declaration)
		if f.kind != .None {
			return q, f
		}
		tokenized, is_id := true, false
		if q[0] == '(' {
			q, f = enumeration(q, end, false)
		} else {
			t, nf := name_end(q, end)
			if nf == .Truncated || t >= end {
				return t, {end, .Truncated, .None}
			}
			word := string(q[:intrinsics.ptr_sub(t, q)])
			known := false
			for type in ATT_TYPES {
				known ||= word == type
			}
			if !known {
				return q, {q, .Bad_Char, decl_rule(q, end, .Attribute_Declaration)}
			}
			tokenized = word != "CDATA"
			is_id = word == "ID"
			q = t
			if word == "NOTATION" {
				q, f = gap(q, end, .Attribute_Declaration)
				if f.kind == .None {
					if q[0] != '(' {
						return q, {q, .Bad_Char, decl_rule(q, end, .Attribute_Declaration)}
					}
					q, f = enumeration(q, end, true)
				}
			}
		}
		if f.kind != .None {
			return q, f
		}
		q, f = gap(q, end, .Attribute_Declaration)
		if f.kind != .None {
			return q, f
		}
		a := Attr_Decl{next = NO_DECL}
		if tokenized { a.flags += {.Tokenized} }
		if is_id { a.flags += {.Id} }
		if has_colon(raw_data(name), len(name)) { a.flags += {.Qualified} }
		switch {
		case keyword(q, end, "#REQUIRED"): q = q[9:]
		case keyword(q, end, "#IMPLIED"):  q = q[8:]
		case:
			if keyword(q, end, "#FIXED") {
				q, f = gap(q[6:], end, .Attribute_Declaration)
				if f.kind != .None {
					return q, f
				}
			}
			r: Run
			switch q[0] {
			case '"':  r = run(rw, q[1:], end, .Attr, '"')
			case '\'': r = run(rw, q[1:], end, .Attr, '\'')
			case:      return q, {q, .Bad_Char, decl_rule(q, end, .Attribute_Declaration)}
			}
			if r.kind != .None {
				return r.q, {r.q, r.kind, r.detail}
			}
			value_end := r.q[1:]
			val_span := q[1:][:intrinsics.ptr_sub(r.q, q[1:])]
			a.flags += {.Defaulted}
			a.fact_lo = u64(intrinsics.ptr_sub(name_at, raw_data(d.src)))
			a.fact_n = u32(intrinsics.ptr_sub(value_end, name_at))
			if r.decode || (tokenized && !collapsed(val_span)) {
				a.flags += {.Decodes}
			}
			a.size = expansion_room(&d.view, d.src, name_at[:a.fact_n], 0, d.limit)
			if a.size > d.limit && a.size > u64(a.fact_n) {
				return name_at, {name_at, EXPANSION, .None}
			}
			if stored && .Stopped not_in d.flags {
				return name_at, {name_at, .Bad_Char, .Entity_Respelled}
			}
			q = value_end
		}
		if .Stopped not_in d.flags {
			if fault := declare_attribute(d, element_name, name, a); fault.kind != .None {
				return name_at, {name_at, fault.kind, fault.detail}
			}
		}
	}
}

// Records attribute `name` of `element` unless an earlier declaration names it, the first being binding.
@(private = "file")
declare_attribute :: proc "contextless" (d: ^Dtd, element, name: []u8, a: Attr_Decl) -> Dtd_Fault #no_bounds_check {
	a := a
	head := dtd_find(&d.view, .Element, element)
	last := NO_DECL
	for i := head; i != NO_DECL; i = d.attrs[i].next {
		b := &d.attrs[i]
		if string(d.bytes[b.name_lo:][:b.name_n]) == string(name) {
			return {}
		}
		last = i
	}
	if head != NO_DECL {
		a.element_lo, a.element_n = d.attrs[head].element_lo, d.attrs[head].element_n
	} else {
		elo, ok := dtd_bytes(d, element)
		if !ok { return {kind = NO_MEMORY} }
		a.element_lo, a.element_n = u32(elo), u16(len(element))
	}
	nlo, ok := dtd_bytes(d, name)
	if !ok { return {kind = NO_MEMORY} }
	a.name_lo, a.name_n = u32(nlo), u16(len(name))
	i := dtd_push(d, &d.attrs, &d.att_cap, a)
	if i == NO_DECL { return {kind = NO_MEMORY} }
	if last != NO_DECL {
		d.attrs[last].next = i
	} else if !dtd_put(d, .Element, i) {
		return {kind = NO_MEMORY}
	}
	if .Defaulted in a.flags { d.flags += {.Defaults} }
	if .Tokenized in a.flags { d.flags += {.Tokenized} }
	return {}
}

// `( S? Nmtoken (S? | S? Nmtoken)* S? )`, or names for a `NOTATION` type, at its `(`.
@(private = "file")
enumeration :: proc "contextless" (p, end: [^]u8, names: bool) -> ([^]u8, Dtd_Fault) #no_bounds_check {
	q := p
	for {
		q = kernel.skip_ws(q[1:], end)
		t: [^]u8
		f: Dtd_Fault
		if names {
			t, f = decl_name(q, end, .Attribute_Declaration, true)
		} else {
			t, f = nmtoken(q, end)
		}
		if f.kind != .None {
			return t, f
		}
		q = kernel.skip_ws(t, end)
		if q >= end {
			return q, {end, .Truncated, .None}
		}
		if q[0] == ')' {
			return q[1:], {}
		}
		if q[0] != '|' {
			return q, {q, .Bad_Char, decl_rule(q, end, .Attribute_Declaration)}
		}
	}
}

// An `Nmtoken`: one or more name characters.
@(private = "file")
nmtoken :: proc "contextless" (q, end: [^]u8) -> ([^]u8, Dtd_Fault) #no_bounds_check {
	t := q
	for t < end && u8(NAME_BYTE[t[0]]) & NAME_ASCII != 0 {
		t = t[1:]
	}
	if t < end && NAME_BYTE[t[0]] == .High {
		nf: Name_Fault
		t, nf = name_end_high(nil, t, end)
		if f := name_dtd_fault(q, t, end, nf, .Attribute_Declaration); f.kind != .None {
			return t, f
		}
	}
	if t >= end {
		return t, {end, .Truncated, .None}
	}
	if t == q {
		return t, {q, .Bad_Char, decl_rule(q, end, .Attribute_Declaration)}
	}
	return t, {}
}

// `<!ENTITY S Name S EntityDef S? >` or `<!ENTITY S % S Name S PEDef S? >`, from past the keyword. The entity is
// recorded unless one of its kind and name is, the first being binding.
@(private)
entity_declaration :: proc "contextless" (d: ^Dtd, p, end: [^]u8, stored: bool) -> ([^]u8, Dtd_Fault) #no_bounds_check {
	q, f := gap(p, end, .Entity_Declaration)
	if f.kind != .None {
		return q, f
	}
	kind := Slot_Kind.General
	e: Entity
	if q[0] == '%' {
		kind = .Parameter
		e.flags += {.Parameter}
		q, f = gap(q[1:], end, .Entity_Declaration)
		if f.kind != .None {
			return q, f
		}
	}
	name_at := q
	q, f = decl_name(q, end, .Entity_Declaration, true)
	if f.kind != .None {
		return q, f
	}
	name := name_at[:intrinsics.ptr_sub(q, name_at)]
	q, f = gap(q, end, .Entity_Declaration)
	if f.kind != .None {
		return q, f
	}
	value: []u8
	refs: bool
	if q[0] == '"' || q[0] == '\'' {
		next: [^]u8
		next, value, refs, f = entity_value(q, end, d.xml_11)
		if f.kind != .None {
			return next, f
		}
		q = next
	} else {
		q, _, f = external_id(q, end, .Entity_Declaration)
		if f.kind != .None {
			return q, f
		}
		e.flags += {.External}
		if kind == .General {
			s := kernel.skip_ws(q, end)
			if s > q && keyword(s, end, "NDATA") {
				s, f = gap(s[5:], end, .Entity_Declaration)
				if f.kind == .None {
					s, f = decl_name(s, end, .Entity_Declaration, true)
				}
				if f.kind != .None {
					return s, f
				}
				e.flags += {.Unparsed}
				q = s
			}
		}
	}
	q, f = decl_close(q, end, .Entity_Declaration)
	if f.kind != .None || .Stopped in d.flags || dtd_find(&d.view, kind, name) != NO_DECL {
		return q, f
	}
	lo, ok := dtd_bytes(d, name)
	if !ok {
		return q, {kind = NO_MEMORY}
	}
	e.name_lo, e.name_n = u32(lo), u16(len(name))
	if .External not_in e.flags {
		if u64(len(value)) > u64(max(u32)) {
			return q, {name_at, .Too_Wide, .None}
		}
		e.lit_n = u32(len(value))
		if stored {
			// The literal lies in a copy of a replacement text, which is freed once read.
			e.lit_lo, ok = dtd_bytes(d, value)
			if !ok {
				return q, {kind = NO_MEMORY}
			}
			e.flags += {.Lit_Stored, .Stored}
		} else {
			e.lit_lo = u64(intrinsics.ptr_sub(raw_data(value), raw_data(d.src)))
		}
		e.text_lo, e.text_n = e.lit_lo, e.lit_n
		if refs {
			e.text_lo, e.text_n, ok = replacement_text(d, value)
			if !ok {
				return q, {kind = NO_MEMORY}
			}
			e.flags += {.Stored}
		}
	}
	if kind == .General && d.undeclared_refs > 0 {
		// Re-measure any entity measured earlier in the subset that saw an undeclared reference, now that a new entity exists.
		for &prev in d.entities {
			if .Undeclared_Ref in prev.flags {
				prev.flags -= {.Measured} + REFERENCE_FLAGS
				d.undeclared_refs -= 1
			}
		}
	}
	i := dtd_push(d, &d.entities, &d.ent_cap, e)
	if i == NO_DECL || !dtd_put(d, kind, i) {
		return q, {kind = NO_MEMORY}
	}
	return q, {}
}

// Judges the `EntityValue` at `p`, its quote. Returns one past it, the literal between its quotes, and whether it holds
// a character reference or a CR, which the replacement text spells otherwise. A parameter-entity reference in the
// internal subset's literal is refused, as a well-formedness constraint says.
@(private = "file")
entity_value :: proc "contextless" (p, end: [^]u8, xml_11 := false) -> (next: [^]u8, value: []u8, respelled: bool, f: Dtd_Fault) #no_bounds_check {
	quote := p[0]
	q := p[1:]
	for {
		if q >= end {
			return q, nil, false, {end, .Truncated, .None}
		}
		c := q[0]
		switch c {
		case quote:
			return q[1:], p[1:][:intrinsics.ptr_sub(q, p[1:])], respelled, {}
		case '%':
			return q, nil, false, {q, .Bad_Char, .Parameter_Reference}
		case '&':
			n, kind, detail := reference(q, end, xml_11)
			if kind == .Bad_Char && detail == .Undeclared_Entity {
				kind = .None
				t, _ := name_end(q[1:], end)
				n = intrinsics.ptr_sub(t, q) + 1
			}
			if kind != .None {
				return q, nil, false, {q if kind != .Truncated else end, kind, detail}
			}
			respelled ||= q[1] == '#'
			q = q[n:]
			continue
		case '\r':
			respelled = true
		case '\t', '\n':
		case:
			if c < 0x20 || (xml_11 && c == 0x7f) {
				return q, nil, false, {q, .Bad_Char, .Control_Char}
			}
			if c >= 0x80 {
				r, kind, detail := xml_utf8_step(q, end, xml_11)
				if kind != .None {
					return q, nil, false, {r, kind, detail}
				}
				q = r
				continue
			}
		}
		q = q[1:]
	}
}

// Writes the replacement text of the judged literal `value` to the DTD's bytes: its character references replaced by
// their characters and its line ends read as LF. Returns where it is.
@(private = "file")
replacement_text :: proc "contextless" (d: ^Dtd, value: []u8) -> (lo: u64, n: u32, ok: bool) #no_bounds_check {
	lo, ok = dtd_bytes(d, value)
	if !ok {
		return
	}
	out := d.bytes[lo:]
	w, i := 0, 0
	for i < len(value) {
		c := value[i]
		switch {
		case c == '&' && value[i + 1] == '#':
			k, r, _, ref_ok := decode_reference(value[i:])
			if !ref_ok {
				out[w] = c
				w += 1
				i += 1
				break
			}
			w += rune_text(out[w:][:4], r)
			i += k
		case c == '\r':
			out[w] = '\n'
			w += 1
			i += 2 if i + 1 < len(value) && value[i + 1] == '\n' else 1
		case:
			out[w] = c
			w += 1
			i += 1
		}
	}
	d.bytes = d.bytes[:lo + u64(w)]
	return lo, u32(w), true
}

// A parameter-entity reference at `q` between declarations: its replacement text is read as declarations, or, for an
// entity that is not read, the DTD stops being processed.
@(private)
parameter_reference :: proc "contextless" (d: ^Dtd, rw: ^Walk(hook.No_Hooks, false), q, end: [^]u8, stored: bool, nest: int) -> ([^]u8, Dtd_Fault) #no_bounds_check {
	n, nf := name_end(q[1:], end)
	if nf == .Truncated || n >= end {
		return n, {end, .Truncated, .None}
	}
	if nf != .None {
		return n, {q, .Bad_Char, .Reference}
	}
	if n[0] != ';' {
		return n, {n, .Bad_Char, .Reference}
	}
	// No entity is declared with a colon in its name, so the reference is refused even where an unread part of the
	// DTD could declare it.
	if has_colon(q[1:], intrinsics.ptr_sub(n, q[1:])) {
		return n, {q[1:], .Bad_Char, .Qualified_Name}
	}
	after := n[1:]
	// Entity Declared binds a subset with a parameter-entity reference only when the document is standalone.
	d.flags -= {.Complete}
	i := dtd_find(&d.view, .Parameter, q[1:][:intrinsics.ptr_sub(n, q[1:])])
	if i == NO_DECL || .External in d.entities[i].flags {
		if i == NO_DECL && .Standalone in d.flags {
			return q, {q, .Bad_Char, .Undeclared_Entity}
		}
		d.flags += {.Stopped}
		return after, {}
	}
	if .Measuring in d.entities[i].flags {
		return q, {q, .Bad_Char, .Recursion}
	}
	if nest >= MAX_NEST {
		return q, {q, TOO_DEEP, .None}
	}
	e := d.entities[i]
	text := entity_text(&d.view, d.src, &e)
	if !budget(d, max(u64(len(text)), 1)) {
		return q, {q, EXPANSION, .None}
	}
	d.entities[i].flags += {.Measuring}
	f: Dtd_Fault
	if .Stored in e.flags {
		// The DTD's bytes grow while the text is read, so it is read from a copy.
		copy_of := ([^]u8)(grab(d.grab, max(len(text), 1)))
		if copy_of == nil {
			return q, {kind = NO_MEMORY}
		}
		intrinsics.mem_copy_non_overlapping(copy_of, raw_data(text), len(text))
		_, f = declarations(d, rw, copy_of, copy_of[len(text):], false, true, nest + 1)
		ungrab(d.grab, copy_of, max(len(text), 1))
		if f.kind != .None && f.kind != NO_MEMORY && f.detail != .Entity_Respelled {
			f = {q, f.kind, f.detail}
		}
	} else {
		_, f = declarations(d, rw, raw_data(text), raw_data(text)[len(text):], false, stored, nest + 1)
	}
	d.entities[i].flags -= {.Measuring}
	if f.kind == .Truncated {
		return q, {q, .Bad_Char, .Entity_Boundary}
	}
	if f.detail == .Entity_Respelled && .Stored in e.flags {
		f.at = q
	}
	return after, f
}
