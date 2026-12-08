package xml

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"

// The internal subset: every `markupdecl` production is judged, and the entity and attribute-list declarations go
// into the DTD. A parameter entity referenced between declarations is read as declarations. After a reference to one
// that was not read, later entity and attribute-list declarations are judged but not processed, as section 5.1 of the
// XML specification says.

// The deepest nesting of parameter entities, of entity references in a replacement text, and of content-model groups.
@(private)
MAX_NEST :: 64

// Reads declarations and parameter-entity references from `p`: to the subset's `]` when `top`, which it returns, else
// to `end`, the end of a parameter entity's replacement text, copied out of the DTD's bytes when `stored`. `rw` reads
// the runs of comments, instructions and attribute values.
@(private)
declarations :: proc "contextless" (d: ^Dtd, rw: ^Walk(hook.No_Hooks, false), p, end: [^]u8, top, stored: bool, nest: int) -> ([^]u8, Dtd_Fault) #no_bounds_check {
	q := p
	for {
		q = kernel.skip_ws(q, end)
		if q >= end {
			if top {
				return q, {end, .Truncated, .None}
			}
			return q, {}
		}
		switch q[0] {
		case ']':
			if top {
				return q, {}
			}
			return q, {q, .Bad_Char, .Subset}
		case '%':
			next, f := parameter_reference(d, rw, q, end, stored, nest)
			if f.kind != .None {
				return q, f
			}
			q = next
			continue
		case '<':
		case:
			return q, {q, .Bad_Char, .Subset}
		}
		room := intrinsics.ptr_sub(end, q)
		if room < 2 {
			return q, {end, .Truncated, .None}
		}
		if q[1] == '?' {
			next, r := instruction(rw, q, end)
			if r.kind != .None {
				return q, {r.q, r.kind, r.detail}
			}
			q = next
			continue
		}
		if q[1] != '!' {
			return q, {q, .Bad_Char, .Subset}
		}
		if room < 4 && prefix_of(q, room, "<!--") {
			return q, {end, .Truncated, .None}
		}
		if q[2] == '-' && q[3] == '-' {
			r := run(rw, q[4:], end, .Comment, 0)
			if r.kind != .None {
				return q, {r.q, r.kind, r.detail}
			}
			q = r.q[3:]
			continue
		}
		next: [^]u8
		f: Dtd_Fault
		switch {
		case keyword(q[2:], end, "ELEMENT"):
			next, f = element_declaration(q[9:], end)
		case keyword(q[2:], end, "ATTLIST"):
			next, f = attlist_declaration(d, rw, q[9:], end, stored)
		case keyword(q[2:], end, "ENTITY"):
			next, f = entity_declaration(d, q[8:], end, stored)
		case keyword(q[2:], end, "NOTATION"):
			next, f = notation_declaration(q[10:], end)
		case:
			for word in ([]string{"<!ELEMENT", "<!ATTLIST", "<!ENTITY", "<!NOTATION"}) {
				if room < len(word) && prefix_of(q, room, word) {
					return q, {end, .Truncated, .None}
				}
			}
			return q, {q, .Bad_Char, .Markup}
		}
		if f.kind != .None {
			return q, f
		}
		q = next
	}
}

// Whether the bytes at `q` are `word` and then a byte that ends it, which the declaration's reader judges.
@(private)
keyword :: #force_inline proc "contextless" (q, end: [^]u8, word: string) -> bool #no_bounds_check {
	return intrinsics.ptr_sub(end, q) >= len(word) && string(q[:len(word)]) == word
}

// The rule a declaration breaks at `q`, which a parameter-entity reference names when one stands there.
@(private)
decl_rule :: #force_inline proc "contextless" (q, end: [^]u8, detail: Detail) -> Detail {
	return .Parameter_Reference if q < end && q[0] == '%' else detail
}

// Passes the whitespace at `q`, of which there must be some.
@(private)
gap :: proc "contextless" (q, end: [^]u8, detail: Detail) -> ([^]u8, Dtd_Fault) {
	s := kernel.skip_ws(q, end)
	if s >= end {
		return s, {end, .Truncated, .None}
	}
	if s == q {
		return s, {q, .Bad_Char, decl_rule(q, end, detail)}
	}
	return s, {}
}

@(private)
name_dtd_fault :: #force_inline proc "contextless" (q, n, end: [^]u8, nf: Name_Fault, detail: Detail) -> Dtd_Fault {
	switch nf {
	case .Truncated: return {end, .Truncated, .None}
	case .Not_Name:  return {q, .Bad_Char, detail}
	case .Bad_Utf8:  return {n, .Bad_Char, .Invalid_Utf8}
	case .None:
	}
	return {}
}

// Reads the name at `q` of a declaration. `no_colon` forbids any colon (entity or notation name).
@(private)
decl_name :: proc "contextless" (q, end: [^]u8, detail: Detail, no_colon := false) -> ([^]u8, Dtd_Fault) {
	n, nf := name_end(q, end)
	if f := name_dtd_fault(q, n, end, nf, decl_rule(q, end, detail)); f.kind != .None {
		return n, f
	}
	if n >= end {
		return n, {end, .Truncated, .None}
	}
	count := intrinsics.ptr_sub(n, q)
	if _, ok := qname(q, count); !ok || no_colon && has_colon(q, count) {
		return n, {q, .Bad_Char, .Qualified_Name}
	}
	if count > int(max(u16)) {
		return n, {q, .Too_Wide, .None}
	}
	return n, {}
}

// Passes the whitespace at `q` and the `>` that ends a declaration.
@(private)
decl_close :: proc "contextless" (q, end: [^]u8, detail: Detail) -> ([^]u8, Dtd_Fault) {
	s := kernel.skip_ws(q, end)
	if s >= end {
		return s, {end, .Truncated, .None}
	}
	if s[0] != '>' {
		return s, {s, .Bad_Char, decl_rule(s, end, detail)}
	}
	return s[1:], {}
}

// Reads `S Name S` (or without trailing `S` when `trailing` is false) at `p`, returning the name bytes and position after.
@(private)
decl_head :: proc "contextless" (p, end: [^]u8, detail: Detail, no_colon := false, trailing := true) -> (next: [^]u8, name: []u8, f: Dtd_Fault) #no_bounds_check {
	q: [^]u8
	q, f = gap(p, end, detail)
	if f.kind != .None {
		return q, nil, f
	}
	name_at := q
	q, f = decl_name(q, end, detail, no_colon)
	if f.kind != .None {
		return q, nil, f
	}
	name = name_at[:intrinsics.ptr_sub(q, name_at)]
	if trailing {
		q, f = gap(q, end, detail)
	}
	return q, name, f
}

// `<!ELEMENT S Name S contentspec S? >`, from past the keyword.
@(private = "file")
element_declaration :: proc "contextless" (p, end: [^]u8) -> ([^]u8, Dtd_Fault) #no_bounds_check {
	q, _, f := decl_head(p, end, .Element_Declaration)
	if f.kind != .None {
		return q, f
	}
	switch {
	case keyword(q, end, "EMPTY"): q = q[5:]
	case keyword(q, end, "ANY"):   q = q[3:]
	case q[0] == '(':
		s := kernel.skip_ws(q[1:], end)
		if keyword(s, end, "#PCDATA") {
			q, f = mixed(s[7:], end)
		} else {
			q, f = content_group(q, end, 0)
		}
		if f.kind != .None {
			return q, f
		}
	case:
		return q, {q, .Bad_Char, decl_rule(q, end, .Element_Declaration)}
	}
	return decl_close(q, end, .Element_Declaration)
}

// `Mixed`, from past `#PCDATA`: `)`, `)*`, or names between `|` and then `)*`.
@(private = "file")
mixed :: proc "contextless" (p, end: [^]u8) -> ([^]u8, Dtd_Fault) #no_bounds_check {
	q := p
	names := false
	for {
		q = kernel.skip_ws(q, end)
		if q >= end {
			return q, {end, .Truncated, .None}
		}
		switch q[0] {
		case ')':
			if intrinsics.ptr_sub(end, q) >= 2 && q[1] == '*' {
				return q[2:], {}
			}
			if names {
				return q, {q, .Bad_Char, .Element_Declaration}
			}
			return q[1:], {}
		case '|':
			s := kernel.skip_ws(q[1:], end)
			n, f := decl_name(s, end, .Element_Declaration)
			if f.kind != .None {
				return n, f
			}
			q, names = n, true
		case:
			return q, {q, .Bad_Char, decl_rule(q, end, .Element_Declaration)}
		}
	}
}

// A `choice` or `seq` group at its `(`, with its quantifier, `nest` groups deep.
@(private = "file")
content_group :: proc "contextless" (p, end: [^]u8, nest: int) -> ([^]u8, Dtd_Fault) #no_bounds_check {
	if nest >= MAX_NEST {
		return p, {p, TOO_DEEP, .None}
	}
	q, f := content_particle(kernel.skip_ws(p[1:], end), end, nest)
	if f.kind != .None {
		return q, f
	}
	sep: u8
	for {
		q = kernel.skip_ws(q, end)
		if q >= end {
			return q, {end, .Truncated, .None}
		}
		c := q[0]
		if c == ')' {
			return quantifier(q[1:], end), {}
		}
		if c != '|' && c != ',' || sep != 0 && c != sep {
			return q, {q, .Bad_Char, decl_rule(q, end, .Element_Declaration)}
		}
		sep = c
		q, f = content_particle(kernel.skip_ws(q[1:], end), end, nest)
		if f.kind != .None {
			return q, f
		}
	}
}

// A `cp`: a name or a group, with its quantifier.
@(private = "file")
content_particle :: proc "contextless" (q, end: [^]u8, nest: int) -> ([^]u8, Dtd_Fault) {
	if q >= end {
		return q, {end, .Truncated, .None}
	}
	if q[0] == '(' {
		return content_group(q, end, nest + 1)
	}
	n, f := decl_name(q, end, .Element_Declaration)
	if f.kind != .None {
		return n, f
	}
	return quantifier(n, end), {}
}

@(private = "file")
quantifier :: #force_inline proc "contextless" (q, end: [^]u8) -> [^]u8 {
	if q < end && (q[0] == '?' || q[0] == '*' || q[0] == '+') {
		return q[1:]
	}
	return q
}

// `ExternalID`, `SYSTEM S SystemLiteral` or `PUBLIC S PubidLiteral S SystemLiteral`, at its keyword. A notation's
// public identifier may stand alone. Returns one past it and its public literal, nil for none.
@(private)
external_id :: proc "contextless" (p, end: [^]u8, detail: Detail, notation := false) -> (next: [^]u8, public: []u8, f: Dtd_Fault) {
	public_id := keyword(p, end, "PUBLIC")
	if !public_id && !keyword(p, end, "SYSTEM") {
		return p, nil, {p, .Bad_Char, decl_rule(p, end, detail)}
	}
	q := p[6:]
	for pass in 0 ..< (2 if public_id else 1) {
		l: [^]u8
		l, f = gap(q, end, detail)
		if f.kind != .None {
			if notation && pass == 1 {
				return q, public, {}
			}
			return l, public, f
		}
		if notation && pass == 1 && l[0] != '"' && l[0] != '\'' {
			return q, public, {}
		}
		e, kind, at_ := literal(l, end, public_id && pass == 0)
		if kind != .None {
			return at_, public, {at_, kind, detail if kind == .Bad_Char else .None}
		}
		if public_id && pass == 0 {
			public = l[1:][:intrinsics.ptr_sub(e, l) - 2]
		}
		q = e
	}
	return q, public, {}
}

// `<!NOTATION S Name S (ExternalID | PublicID) S? >`, from past the keyword.
@(private = "file")
notation_declaration :: proc "contextless" (p, end: [^]u8) -> ([^]u8, Dtd_Fault) {
	q, _, f := decl_head(p, end, .Notation_Declaration, true)
	if f.kind != .None {
		return q, f
	}
	q, _, f = external_id(q, end, .Notation_Declaration, true)
	if f.kind != .None {
		return q, f
	}
	return decl_close(q, end, .Notation_Declaration)
}

// The public identifiers the HTML standard lists for which an XML reader reads its named character references.
@(private, rodata)
HTML_PUBLIC_IDS := [?]string {
	"-//W3C//DTD XHTML 1.0 Transitional//EN",
	"-//W3C//DTD XHTML 1.1//EN",
	"-//W3C//DTD XHTML 1.0 Strict//EN",
	"-//W3C//DTD XHTML 1.0 Frameset//EN",
	"-//W3C//DTD XHTML Basic 1.0//EN",
	"-//W3C//DTD XHTML 1.1 plus MathML 2.0//EN",
	"-//W3C//DTD XHTML 1.1 plus MathML 2.0 plus SVG 1.1//EN",
	"-//W3C//DTD MathML 2.0//EN",
	"-//WAPFORUM//DTD XHTML Mobile 1.0//EN",
}
