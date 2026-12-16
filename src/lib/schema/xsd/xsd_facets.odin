package xsd

import "core:slice"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
Simple_Result :: struct {
	node:          rules.Node,
	list_item_pat: string,
	list_min:      u64,
	list_max:      Maybe(u64),
	total_digits:  u64,        // 0 = unrestricted; preserved across derived restrictions (decimal & integer)
	frac_digits:   Maybe(u64), // 0 for integer bases; preserved across derived restrictions
	origin:        Builtin_Type,
	is_list:       bool,
	empty_capable: bool,
}

@(private)
Simple_Slot :: enum u8 {
	Plain,
	Elem,
	Attr,
}

@(private)
xc_compile_global_simple :: proc(c: ^Xsd_Compiler, idx, depth: int, slot: Simple_Slot = .Plain) -> rules.Node_Index {
	eff := Simple_Slot.Plain if (slot == .Elem && c.attr_mode != .Xml_Facts) else slot
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return rules.NONE }
	cache: []rules.Node_Index
	switch eff {
	case .Plain: cache = c.st_nodes
	case .Elem:  cache = c.elem_st_nodes
	case .Attr:  cache = c.attr_st_nodes
	}
	if existing := cache[idx]; existing != rules.NONE { return existing }
	if c.active_simple[idx] {
		xc_fail(c, .Cycle, "circular xs:simpleType definition", c.schema.simple_types[idx].node, c.schema.simple_types[idx].name)
		return rules.NONE
	}
	c.active_simple[idx] = true
	defer c.active_simple[idx] = false

	st := c.schema.simple_types[idx]
	sr := xc_build_simple_type(c, st, depth + 1)
	if db_failed(&c.b) { return rules.NONE }
	switch eff {
	case .Plain:
	case .Elem:
		if oidx := db_closed_empty_attrs(&c.b); oidx >= 0 { sr.node.attributes = oidx + 1 }
	case .Attr:
		sr.node.kinds -= {.Null}
	}
	sr.node.xsd_builtin = 0
	nid := db_add_node(&c.b, sr.node)
	if db_failed(&c.b) { return rules.NONE }
	cache[idx] = nid
	if eff != .Attr { db_name_node(&c.b, nid, st.name) }
	return nid
}

@(private)
eff_simple_final :: proc "contextless" (c: ^Xsd_Compiler, st: ^Xsd_Simple_Type) -> Xsd_Deriv_Flags {
	if st.has_final { return st.final }
	return c.schema.final_default & {.Restriction, .List, .Union}
}

@(private)
xc_build_simple_type :: proc(c: ^Xsd_Compiler, st: ^Xsd_Simple_Type, depth: int) -> Simple_Result {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return {} }
	switch st.kind {
	case .Restriction:
		sr: Simple_Result
		if st.inline_base != nil {
			sr = xc_build_simple_type(c, st.inline_base, depth + 1)
		} else {
			if !qname_is_xsd(st.base) && qname_is_local(c, st.base) {
				if bidx, found := c.schema.simple_map[st.base.local]; found {
					if .Restriction in eff_simple_final(c, c.schema.simple_types[bidx]) {
						xc_fail(c, .Syntax, "cannot restrict simpleType with final=\"restriction\"", st.node, st.base.local)
						return {}
					}
				}
			}
			ok: bool
			sr, ok = xc_resolve_simple_qname(c, st.base, st.node, depth)
			if !ok { rules.node_destroy_slices(&sr.node, c.b.allocator); return {} }
		}
		if db_failed(&c.b) { rules.node_destroy_slices(&sr.node, c.b.allocator); return {} }
		apply_facets(c, &sr, st.facets, st.node)
		if st.doc_text != "" && sr.node.description == "" { sr.node.description = db_keep(&c.b, st.doc_text) }
		if st.name != "" && sr.node.title == "" { sr.node.title = db_keep(&c.b, st.name) }
		if db_failed(&c.b) { rules.node_destroy_slices(&sr.node, c.b.allocator); return {} }
		return sr

	case .List:
		item_pat := simple_type_list_item_pattern(c, st.inline_base, depth + 1) if st.inline_base != nil else xc_list_item_pattern_qname(c, st.base, st.node, depth)
		if db_failed(&c.b) { return {} }
		list_pat := build_list_pattern(c, item_pat, 0, nil)
		if db_failed(&c.b) { return {} }
		return {
			node = {
				kinds = {.String, .Null}, array = -1, object = -1,
				rules = {pattern = db_keep(&c.b, list_pat)},
				title = db_keep(&c.b, st.name), description = db_keep(&c.b, st.doc_text),
			},
			list_item_pat = item_pat,
			is_list       = true,
			empty_capable = true,
		}

	case .Union:
		arms := make([dynamic]rules.Node_Index, 0, len(st.member_types) + len(st.inline_union), c.b.scratch)
		for mt in st.member_types {
			nid: rules.Node_Index
			if qname_is_xsd(mt) {
				bt := lookup_builtin_type(mt.local)
				if bt == .None { xc_fail(c, .Unresolved_Ref, "unknown built-in XSD datatype in xs:union", st.node, mt.local); return {} }
				nid = db_builtin_node(&c.b, bt, c.assert_format)
			} else {
				bidx, ok := xc_resolve_local(c, mt, &c.schema.simple_map, st.node, "xs:union memberType uses an external namespace", "unresolved memberType in xs:union")
				if !ok { return {} }
				if .Union in eff_simple_final(c, c.schema.simple_types[bidx]) {
					xc_fail(c, .Syntax, "cannot use simpleType with final=\"union\" as xs:union memberType", st.node, mt.local)
					return {}
				}
				nid = xc_compile_global_simple(c, bidx, depth + 1)
			}
			if db_failed(&c.b) || !db_push(&c.b, &arms, nid) { return {} }
		}
		for sub in st.inline_union {
			sub_sr := xc_build_simple_type(c, sub, depth + 1)
			if db_failed(&c.b) { return {} }
			nid := db_add_node(&c.b, sub_sr.node)
			if db_failed(&c.b) || !db_push(&c.b, &arms, nid) { return {} }
		}
		ao, aerr := slice.clone(arms[:], c.b.allocator)
		if aerr != nil { db_note_alloc_fail(&c.b); return {} }
		sr := Simple_Result{
			node = {
				kinds = rules.EVERY_KIND, array = -1, object = -1, any_of = ao,
				title = db_keep(&c.b, st.name), description = db_keep(&c.b, st.doc_text),
			},
		}
		if db_failed(&c.b) { rules.node_destroy_slices(&sr.node, c.b.allocator); return {} }
		return sr
	}
	return {}
}

@(private = "file")
xc_list_item_pattern_qname :: proc(c: ^Xsd_Compiler, qn: Xsd_QName, node: tape.Node_Index, depth: int) -> string {
	if qname_is_xsd(qn) {
		bt := lookup_builtin_type(qn.local)
		if bt == .None { xc_fail(c, .Unresolved_Ref, "unknown built-in XSD datatype in xs:list itemType", node, qn.local); return "" }
		return builtin_list_item_pattern(bt)
	}
	bidx, ok := xc_resolve_local(c, qn, &c.schema.simple_map, node, "xs:list itemType uses an external namespace", "unresolved xs:list itemType")
	if !ok { return "" }
	if .List in eff_simple_final(c, c.schema.simple_types[bidx]) {
		xc_fail(c, .Syntax, "cannot use simpleType with final=\"list\" as xs:list itemType", node, qn.local)
		return ""
	}
	if c.active_simple[bidx] { xc_fail(c, .Cycle, "circular xs:list itemType", node, qn.local); return "" }
	c.active_simple[bidx] = true
	res := simple_type_list_item_pattern(c, c.schema.simple_types[bidx], depth + 1)
	c.active_simple[bidx] = false
	return res
}

@(private = "file")
xc_check_regex_status :: proc(c: ^Xsd_Compiler, rst: Regex_Status, node: tape.Node_Index, pat: string) -> bool {
	switch rst {
	case .Ok:          return true
	case .Oom:         db_note_alloc_fail(&c.b)
	case .Unsupported: xc_fail(c, .Unsupported, "unsupported Unicode character class subtraction in XSD pattern", node, pat)
	case .Invalid:     xc_fail(c, .Bad_Facet, "invalid XSD pattern regular expression", node, pat)
	}
	return false
}

@(private = "file")
append_regex_alt :: proc(w: ^Regex_Writer, count: ^int, frag: string) {
	if count^ > 0 { rw_byte(w, '|') }
	rw_str(w, "(?:"); rw_str(w, frag); rw_byte(w, ')')
	count^ += 1
}

@(private = "file")
simple_type_list_item_pattern :: proc(c: ^Xsd_Compiler, st: ^Xsd_Simple_Type, depth: int) -> string {
	if !db_check_depth(&c.b, depth) || !db_charge_step(&c.b) { return `[^ \t\r\n]+` }

	switch st.kind {
	case .Union:
		w := Regex_Writer{sb = strings.builder_make(0, 64, c.b.scratch)}
		count := 0
		for mt in st.member_types {
			frag := xc_list_item_pattern_qname(c, mt, st.node, depth)
			if db_failed(&c.b) { return "" }
			append_regex_alt(&w, &count, frag)
		}
		for sub in st.inline_union {
			frag := simple_type_list_item_pattern(c, sub, depth + 1)
			if db_failed(&c.b) { return "" }
			append_regex_alt(&w, &count, frag)
		}
		if w.oom { db_note_alloc_fail(&c.b); return "" }
		return strings.to_string(w.sb) if count > 0 else `[^ \t\r\n]+`

	case .List:
		return `[^ \t\r\n]+`

	case .Restriction:
		// Validate base type first so an invalid `base="..."` is never masked by `enumeration`/`pattern` facets.
		base_pat := `[^ \t\r\n]+`
		if st.inline_base != nil {
			base_pat = simple_type_list_item_pattern(c, st.inline_base, depth + 1)
		} else if st.base.local != "" {
			base_pat = xc_list_item_pattern_qname(c, st.base, st.node, depth)
		}
		if db_failed(&c.b) { return "" }

		enums := make([dynamic]string, c.b.scratch)
		pats := make([dynamic]string, c.b.scratch)
		for f in st.facets {
			#partial switch f.kind {
			case .Enumeration: _ = db_push(&c.b, &enums, f.value)
			case .Pattern:     _ = db_push(&c.b, &pats, f.value)
			}
		}
		if len(enums) > 0 {
			w := Regex_Writer{sb = strings.builder_make(0, 64, c.b.scratch)}
			for ev, idx in enums {
				if idx > 0 { rw_byte(&w, '|') }
				write_regex_escaped(&w, ev)
			}
			if w.oom { db_note_alloc_fail(&c.b); return "" }
			return strings.to_string(w.sb)
		}
		if len(pats) > 0 {
			w := Regex_Writer{sb = strings.builder_make(0, 64, c.b.scratch)}
			count := 0
			for pat in pats {
				frag, rst := compile_xsd_fragment(pat, c.b.scratch)
				if !xc_check_regex_status(c, rst, st.node, pat) { return "" }
				append_regex_alt(&w, &count, frag)
			}
			if w.oom { db_note_alloc_fail(&c.b); return "" }
			return strings.to_string(w.sb)
		}
		return base_pat
	}
	return `[^ \t\r\n]+`
}

// Normalizes an XSD decimal literal into `c.b.scratch`, distinguishing OOM from invalid syntax.
@(private = "file")
normalize_xsd_decimal :: proc(c: ^Xsd_Compiler, raw: string, reject_exp := false) -> (norm: string, ok: bool) {
	t := strings.trim_space(raw)
	if len(t) == 0 { return "", false }
	if reject_exp && strings.contains_any(t, "eE") { return "", false }
	if rules.valid_decimal_text(t) { return t[1:] if t[0] == '+' else t, true }
	dst, aerr := make([]u8, len(t) + 2, c.b.scratch)
	if aerr != nil { db_note_alloc_fail(&c.b); return "", false }
	s, _, nst := rules.normalize_decimal_text(t, dst, {})
	if nst != .Ok { return "", false }
	return s, true
}

@(private)
parse_literal_for_node :: proc(c: ^Xsd_Compiler, raw: string, n: ^rules.Node, depth := 0) -> (rules.Value, bool) {
	if db_failed(&c.b) || depth > c.b.max_depth { return nil, false }
	if len(n.any_of) > 0 {
		for arm in n.any_of {
			target := arm
			if end_idx, _ := rules.ref_end(c.b.d, arm); end_idx != rules.NONE { target = end_idx }
			if int(target) >= 0 && int(target) < len(c.b.d.nodes) {
				if val, ok := parse_literal_for_node(c, raw, &c.b.d.nodes[target], depth + 1); ok { return val, true }
				if db_failed(&c.b) { return nil, false }
			}
		}
		return nil, false
	}
	return parse_typed_literal(c, raw, n.kinds, n.xsd_decimal)
}

@(private = "file")
parse_typed_literal :: proc(c: ^Xsd_Compiler, raw: string, kinds: rules.Kinds, xsd_decimal := false) -> (rules.Value, bool) {
	t := strings.trim_space(raw)
	if .Bool in kinds && .String not_in kinds {
		if t == "true" || t == "1" { return true, true }
		if t == "false" || t == "0" { return false, true }
	}
	if (.Integer in kinds || .Number in kinds) && .String not_in kinds {
		if norm, ok := normalize_xsd_decimal(c, t, xsd_decimal); ok {
			is_frac := strings.contains_any(norm, ".eE")
			if .Number not_in kinds && is_frac { return nil, false }
			if .Integer in kinds && !is_frac {
				if iv, iok := strconv.parse_i64_of_base(norm, 10); iok { return iv, true }
			}
			kept := db_keep(&c.b, norm)
			return rules.Number_Text{text = kept}, !db_failed(&c.b)
		}
	}
	if .String in kinds || kinds == rules.EVERY_KIND {
		kept := db_keep(&c.b, raw)
		return kept, !db_failed(&c.b)
	}
	return nil, false
}

// Builds an anchored ECMA-262 whitespace-separated list pattern for `xs:list` with optional item-count bounds.
@(private = "file")
build_list_pattern :: proc(c: ^Xsd_Compiler, item_pat: string, min_items: u64, max_items: Maybe(u64)) -> string {
	w := Regex_Writer{sb = strings.builder_make(0, len(item_pat) * 2 + 48, c.b.scratch)}
	rw_str(&w, `^[ \t\r\n]*`)
	max_v, has_max := max_items.?
	if has_max && max_v == 0 {
		rw_byte(&w, '$')
		if w.oom { db_note_alloc_fail(&c.b); return "" }
		return strings.to_string(w.sb)
	}
	if min_items == 0 { rw_str(&w, `(?:`) }
	rw_str(&w, `(?:`); rw_str(&w, item_pat); rw_byte(&w, ')')
	if !has_max || max_v > 1 {
		rw_str(&w, `(?:[ \t\r\n]+(?:`); rw_str(&w, item_pat); rw_str(&w, `))`)
		if min_items == 0 {
			if has_max { rw_str(&w, `{0,`); rw_u64(&w, max_v - 1); rw_byte(&w, '}') } else { rw_byte(&w, '*') }
		} else if has_max {
			rw_byte(&w, '{'); rw_u64(&w, min_items - 1)
			if min_items != max_v { rw_byte(&w, ','); rw_u64(&w, max_v - 1) }
			rw_byte(&w, '}')
		} else {
			rw_byte(&w, '{'); rw_u64(&w, min_items - 1); rw_str(&w, `,}`)
		}
	}
	if min_items == 0 { rw_str(&w, `)?`) }
	rw_str(&w, `[ \t\r\n]*$`)
	if w.oom { db_note_alloc_fail(&c.b); return "" }
	return strings.to_string(w.sb)
}

@(private = "file")
tighten_bound :: proc(c: ^Xsd_Compiler, r: ^rules.Rules, val: string, excl, lower: bool) {
	have := &r.minimum if lower else &r.maximum
	flag := &r.exclusive_minimum if lower else &r.exclusive_maximum
	if have^ == "" || rules.tighter(val, have^, excl, flag^, lower) > 0 {
		have^ = db_keep(&c.b, val)
		flag^ = excl
	}
}

@(private)
apply_facets :: proc(c: ^Xsd_Compiler, sr: ^Simple_Result, facets: []Xsd_Facet, owner_node: tape.Node_Index) {
	if len(facets) == 0 || db_failed(&c.b) { return }
	n := &sr.node
	patterns := make([dynamic]string, c.b.scratch)
	enums := make([dynamic]Xsd_Facet, c.b.scratch)
	extra_all_of := make([dynamic]rules.Node_Index, c.b.scratch)
	has_total_digits, has_frac_digits, list_len_changed := false, false, false
	total_digits, frac_digits := u64(0), u64(0)
	len_scale := u64(2) if sr.origin == .Hex_Binary else u64(1)

	for f in facets {
		switch f.kind {
		case .Min_Inclusive, .Max_Inclusive, .Min_Exclusive, .Max_Exclusive:
			if builtin_is_temporal(sr.origin) {
				xc_fail(c, .Unsupported, "range facets on date/time/duration XSD datatypes are not supported", f.node, f.value)
				return
			}
			norm, nok := normalize_xsd_decimal(c, f.value, n.xsd_decimal)
			if !nok {
				if !db_failed(&c.b) { xc_fail(c, .Bad_Facet, "invalid numeric bound facet value", f.node, f.value) }
				return
			}
			#partial switch f.kind {
			case .Min_Inclusive: tighten_bound(c, &n.rules, norm, false, true)
			case .Min_Exclusive: tighten_bound(c, &n.rules, norm, true, true)
			case .Max_Inclusive: tighten_bound(c, &n.rules, norm, false, false)
			case .Max_Exclusive: tighten_bound(c, &n.rules, norm, true, false)
			}

		case .Min_Length, .Max_Length, .Length:
			v, vok := strconv.parse_u64_of_base(strings.trim_space(f.value), 10)
			if !vok { xc_fail(c, .Bad_Facet, "invalid length facet value", f.node, f.value); return }
			if sr.is_list {
				if f.kind != .Max_Length && v > sr.list_min { sr.list_min, list_len_changed = v, true }
				if f.kind != .Min_Length {
					if cur, has := sr.list_max.?; !has || v < cur { sr.list_max, list_len_changed = v, true }
				}
			} else {
				if len_scale == 2 && v > max(u64) / 2 { xc_fail(c, .Bad_Facet, "hexBinary length facet overflows", f.node, f.value); return }
				scaled := v * len_scale
				if f.kind != .Max_Length && scaled > n.rules.min_length { n.rules.min_length = scaled }
				if f.kind != .Min_Length {
					if cur, has := n.rules.max_length.?; !has || scaled < cur { n.rules.max_length = scaled }
				}
			}

		case .Pattern:
			_ = db_push(&c.b, &patterns, f.value)
		case .Enumeration:
			_ = db_push(&c.b, &enums, f)
		case .Total_Digits:
			v, vok := strconv.parse_u64_of_base(strings.trim_space(f.value), 10)
			if !vok || v == 0 { xc_fail(c, .Bad_Facet, "totalDigits must be a positive integer", f.node, f.value); return }
			has_total_digits, total_digits = true, v
		case .Fraction_Digits:
			v, vok := strconv.parse_u64_of_base(strings.trim_space(f.value), 10)
			if !vok { xc_fail(c, .Bad_Facet, "fractionDigits must be a non-negative integer", f.node, f.value); return }
			has_frac_digits, frac_digits = true, v
		case .White_Space:
			ws := strings.trim_space(f.value)
			if ws != "preserve" && ws != "replace" && ws != "collapse" {
				xc_fail(c, .Bad_Facet, "invalid whiteSpace facet value", f.node, ws)
				return
			}
		}
		if db_failed(&c.b) { return }
	}

	if has_total_digits || has_frac_digits {
		apply_digit_facets(c, sr, has_total_digits, total_digits, has_frac_digits, frac_digits, owner_node)
		if db_failed(&c.b) { return }
	}
	if n.rules.minimum != "" && n.rules.maximum != "" {
		cmp := rules.decimal_compare(rules.decimal_of(n.rules.minimum), rules.decimal_of(n.rules.maximum))
		if cmp > 0 || (cmp == 0 && (n.rules.exclusive_minimum || n.rules.exclusive_maximum)) {
			xc_fail(c, .Bad_Facet, "minimum bound exceeds maximum bound", owner_node)
			return
		}
	}
	if sr.is_list {
		if max_l, has := sr.list_max.?; has && sr.list_min > max_l {
			xc_fail(c, .Bad_Facet, "minLength exceeds maxLength", owner_node)
			return
		}
		if list_len_changed {
			pat := build_list_pattern(c, sr.list_item_pat, sr.list_min, sr.list_max)
			if db_failed(&c.b) { return }
			n.rules.pattern = db_keep(&c.b, pat)
			if db_failed(&c.b) { return }
		}
		if sr.list_min > 0 && sr.empty_capable { sr.empty_capable = false; n.kinds -= {.Null} }
	} else {
		if max_l, has := n.rules.max_length.?; has && n.rules.min_length > max_l {
			xc_fail(c, .Bad_Facet, "minLength exceeds maxLength", owner_node)
			return
		}
		if n.rules.min_length > 0 && sr.empty_capable { sr.empty_capable = false; n.kinds -= {.Null} }
	}

	if len(patterns) > 0 {
		ecma, rst := compile_xsd_patterns(patterns[:], c.b.scratch)
		if !xc_check_regex_status(c, rst, owner_node, patterns[0]) { return }
		// Keep `.Null` on empty-capable strings if ANY pattern in the union matches `""` (e.g. `[a-z]*`, `(abc)?`, `a|`).
		any_empty_pat := false
		for p in patterns {
			if xsd_pattern_matches_empty(p) { any_empty_pat = true; break }
		}
		if !any_empty_pat && sr.empty_capable { sr.empty_capable = false; n.kinds -= {.Null} }
		kept_pat := db_keep(&c.b, ecma)
		if db_failed(&c.b) { return }
		if n.rules.pattern == "" {
			n.rules.pattern = kept_pat
		} else {
			_ = db_push(&c.b, &extra_all_of, db_scalar(&c.b, rules.Node{kinds = rules.EVERY_KIND, rules = {pattern = kept_pat}}))
		}
	}

	if len(enums) > 0 {
		has_empty_enum := false
		for ef in enums {
			if ef.value == "" { has_empty_enum = true; break }
		}
		if !has_empty_enum && sr.empty_capable { sr.empty_capable = false; n.kinds -= {.Null} }
		include_null := has_empty_enum && sr.empty_capable
		vals, verr := make([]rules.Value, len(enums) + (1 if include_null else 0), c.b.allocator)
		if verr != nil { db_note_alloc_fail(&c.b); return }
		for ef, k in enums {
			v, vok := parse_literal_for_node(c, ef.value, n)
			if !vok {
				delete(vals, c.b.allocator)
				if !db_failed(&c.b) { xc_fail(c, .Bad_Facet, "enumeration value does not match base type", ef.node, ef.value) }
				return
			}
			vals[k] = v
		}
		if include_null { vals[len(enums)] = nil }
		if !n.has_enum {
			n.enum_of, n.has_enum = vals, true
		} else {
			_ = db_push(&c.b, &extra_all_of, db_scalar(&c.b, rules.Node{kinds = rules.EVERY_KIND, enum_of = vals, has_enum = true}))
		}
	}

	if len(extra_all_of) > 0 && !db_failed(&c.b) {
		merged, merr := make([]rules.Node_Index, len(n.all_of) + len(extra_all_of), c.b.allocator)
		if merr != nil { db_note_alloc_fail(&c.b); return }
		copy(merged, n.all_of)
		copy(merged[len(n.all_of):], extra_all_of[:])
		if raw_data(n.all_of) != nil { delete(n.all_of, c.b.allocator) }
		n.all_of = merged
	}
}

@(private = "file")
apply_digit_facets :: proc(
	c: ^Xsd_Compiler,
	sr: ^Simple_Result,
	has_total: bool,
	total_d: u64,
	has_frac: bool,
	frac_d: u64,
	owner_node: tape.Node_Index,
) {
	n := &sr.node
	// Enforce cross-step monotonicity on BOTH decimals AND integers.
	if has_total && sr.total_digits > 0 && total_d > sr.total_digits {
		xc_fail(c, .Bad_Facet, "derived totalDigits cannot exceed base totalDigits", owner_node)
		return
	}
	if has_frac {
		if prev_frac, has_prev := sr.frac_digits.?; has_prev && frac_d > prev_frac {
			xc_fail(c, .Bad_Facet, "derived fractionDigits cannot exceed base fractionDigits", owner_node)
			return
		}
	}
	eff_total := total_d if has_total else sr.total_digits
	eff_frac, has_eff_frac := frac_d if has_frac else (sr.frac_digits.? or_else 0), has_frac || sr.frac_digits != nil
	if eff_total > 0 && has_eff_frac && eff_frac > eff_total {
		xc_fail(c, .Bad_Facet, "fractionDigits cannot exceed totalDigits", owner_node)
		return
	}

	if has_total { sr.total_digits = total_d }
	if has_frac {
		sr.frac_digits = frac_d
		if frac_d == 0 {
			if .Number in n.kinds {
				n.kinds -= {.Number}
				n.kinds += {.Integer}
				n.rules.multiple_of = ""
			}
		} else if frac_d <= 38 {
			s := int(frac_d)
			step: [64]u8 = ---
			step[0], step[1] = '0', '.'
			for i in 0 ..< s - 1 { step[2 + i] = '0' }
			step[2 + s - 1] = '1'
			n.rules.multiple_of = db_keep(&c.b, string(step[:2 + s]))
		}
	}
	if n.scalar.kind == .Decimal || .Number in n.kinds {
		n.scalar.kind = .Decimal
		n.xsd_decimal = true
		if has_total && total_d <= 255 { n.scalar.precision = u8(total_d) }
		if has_frac && frac_d <= 255 { n.scalar.scale = u8(frac_d) }
	}
	// W3C XSD `totalDigits = p`: `|x| <= 10^p - 1` (never subtract `fractionDigits`).
	if has_total && total_d > 0 && total_d <= 38 {
		p := int(total_d)
		buf: [65]u8 = ---
		buf[0] = '-'
		for i in 0 ..< p { buf[1 + i] = '9' }
		tighten_bound(c, &n.rules, string(buf[1 : 1 + p]), false, false)
		tighten_bound(c, &n.rules, string(buf[:1 + p]), false, true)
	}
}
