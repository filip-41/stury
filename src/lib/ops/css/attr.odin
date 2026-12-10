package css

import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Attribute selector evaluation (`[name]`, `=`, `~=`, `|=`, `^=`, `$=`, `*=`, with `i`/`s` flags) over `tape.Fact`
// entries attached to an element node.

// HTML Living Standard §4.16.3: HTML element attributes whose selector values match ASCII case-insensitively
// unless overridden by the `s` flag.
@(private)
is_html_ci_attr :: #force_no_inline proc "contextless" (name: string) -> bool {
	if len(name) < 3 || len(name) > 14 {
		return false
	}
	buf: [14]u8 = ---
	for i in 0 ..< len(name) {
		c := name[i]
		buf[i] = c | 0x20 if c - 'A' < 26 else c
	}
	switch string(buf[:len(name)]) {
	case "accept", "accept-charset", "align", "alink", "axis", "bgcolor", "charset", "checked",
		"clear", "codetype", "color", "compact", "declare", "defer", "dir", "direction",
		"disabled", "enctype", "face", "frame", "hreflang", "http-equiv", "lang", "language",
		"link", "media", "method", "multiple", "nohref", "noresize", "noshade", "nowrap",
		"readonly", "rel", "rev", "rules", "scope", "scrolling", "selected", "shape",
		"target", "text", "type", "valign", "valuetype", "vlink":
		return true
	}
	return false
}

// Resolves attribute prefix `pfx` in scope at frame `f` against `want_uri`.
@(private = "file")
attr_ns_matches :: proc(m: ^Matcher, f: i32, pfx, want_uri: string) -> (matched, resolved: bool) {
	if pfx == "xml" {
		return want_uri == tape.XML_NAMESPACE, true
	}
	if len(m.doc.facts) > 0 {
		nbuf: [64]u8 = ---
		vbuf: [256]u8 = ---
		for g := f; g >= 0; g = m.frames[g].parent {
			for fact in tape.facts_of(m.doc, m.frames[g].value) {
				if fact.kind != .Attribute {
					continue
				}
				name, val := tape.attribute(m.doc, fact)
				ns_name, plain_n := node_string_plain(m, name)
				if !plain_n {
					ns_name = node_string(m, name, nbuf[:])
					if m.err != nil {
						return false, false
					}
				}
				if len(ns_name) == len(pfx) + 6 && ns_name[:6] == "xmlns:" && ns_name[6:] == pfx {
					val_s, plain_v := node_string_plain(m, val)
					if !plain_v {
						val_s = node_string(m, val, vbuf[:])
						if m.err != nil {
							return false, false
						}
					}
					if len(val_s) == 0 {
						return false, false
					}
					return val_s == want_uri, true
				}
			}
		}
	}
	if pfx == "xlink" && frame_known_ns(m, m.frames[f]) != 0 {
		return want_uri == XLINK_NAMESPACE, true
	}
	return false, false
}

@(private = "file", cold)
attr_name_matches_ns :: #force_no_inline proc(m: ^Matcher, t: Test, f: i32, fold_here: bool, name_s, want: string) -> bool {
	ns_flags := t.flags & {.Ns_Any, .Ns_None, .Ns_Prefix}
	apfx, alocal := split_qname(name_s)
	if !names_equal(fold_here, alocal, want) {
		return false
	}
	if .Ns_Any in ns_flags {
		return true
	}
	if .Ns_None in ns_flags {
		return len(apfx) == 0
	}
	if len(apfx) == 0 {
		return false
	}
	want_pfx := text(m, t.list)
	want_uri, explicit, has_uri := resolve_selector_ns(m, want_pfx)
	if has_uri {
		matched, resolved := attr_ns_matches(m, f, apfx, want_uri)
		if m.err != nil {
			return false
		}
		if resolved {
			return matched
		}
		if explicit {
			return false
		}
		return apfx == want_pfx
	}
	return apfx == want_pfx
}

// Whether the element at frame `f` has the non-namespaced attribute `t` names with a value its operator takes.
@(private)
attribute :: #force_no_inline proc(m: ^Matcher, t: Test, f: i32) -> bool {
	if len(m.doc.facts) == 0 {
		return false
	}
	at := m.frames[f]
	want := text(m, t.payload.match.name)
	plain_doc := .Held not_in m.doc.flags
	for fact in tape.facts_of(m.doc, at.value) {
		if fact.kind != .Attribute {
			continue
		}
		if plain_doc && .Name_Decodes not_in fact.marks && int(fact.spelling) != len(want) {
			continue
		}
		name, value := #force_inline tape.attribute(m.doc, fact)
		name_s, plain_n := node_string_plain(m, name)
		if !plain_n {
			if !attribute_name_slow(m, name, at, want) {
				if m.err != nil {
					return false
				}
				continue
			}
		} else if name_s != want && !(m.opts.fold && fold_equal(name_s, want) && frame_known_ns(m, at) == 0) {
			continue
		}
		if t.op == .Exists {
			return true
		}
		fold_val := .Fold in t.flags || (.Html_Ci_Attr in t.flags && m.opts.fold && frame_known_ns(m, at) == 0)
		val_s, plain_v := node_string_plain(m, value)
		if !plain_v {
			return attribute_value_slow(m, t, value, fold_val)
		}
		return value_matches(t, val_s, text(m, t.payload.match.value), fold_val)
	}
	return false
}

// Whether the element at frame `f` has a namespaced attribute (`[*|a]`, `[|a]`, `[p|a]`) matching `t`.
@(private, cold)
attribute_ns :: #force_no_inline proc(m: ^Matcher, t: Test, f: i32) -> bool {
	if len(m.doc.facts) == 0 {
		return false
	}
	at := m.frames[f]
	fold_here := m.opts.fold && frame_known_ns(m, at) == 0
	want := text(m, t.payload.match.name)
	plain_doc := .Held not_in m.doc.flags
	has_ns_wildcard := t.flags & {.Ns_Any, .Ns_Prefix} != {}
	for fact in tape.facts_of(m.doc, at.value) {
		if fact.kind != .Attribute {
			continue
		}
		if !has_ns_wildcard && plain_doc && .Name_Decodes not_in fact.marks && int(fact.spelling) != len(want) {
			continue
		}
		name, value := tape.attribute(m.doc, fact)
		name_buf: [64]u8 = ---
		name_s, plain_n := node_string_plain(m, name)
		if !plain_n {
			name_s = node_string(m, name, name_buf[:])
			if m.err != nil {
				return false
			}
		}
		if !attr_name_matches_ns(m, t, f, fold_here, name_s, want) {
			if m.err != nil {
				return false
			}
			continue
		}
		if t.op == .Exists {
			return true
		}
		fold_val := .Fold in t.flags || (.Html_Ci_Attr in t.flags && fold_here && (.Ns_Any not_in t.flags || len(name_s) == len(want)))
		val_s, plain_v := node_string_plain(m, value)
		matched: bool
		if !plain_v {
			matched = attribute_value_slow(m, t, value, fold_val)
			if m.err != nil {
				return false
			}
		} else {
			matched = value_matches(t, val_s, text(m, t.payload.match.value), fold_val)
		}
		if matched || !has_ns_wildcard {
			return matched
		}
	}
	return false
}

@(private = "file", cold)
attribute_name_slow :: #force_no_inline proc(m: ^Matcher, name: tape.Token, at: Frame, want: string) -> bool {
	name_buf: [64]u8 = ---
	name_s := node_string(m, name, name_buf[:])
	return m.err == nil && (name_s == want || (m.opts.fold && fold_equal(name_s, want) && frame_known_ns(m, at) == 0))
}

@(private = "file", cold)
attribute_value_slow :: #force_no_inline proc(m: ^Matcher, t: Test, value: tape.Token, fold_val: bool) -> bool {
	value_buf: [256]u8 = ---
	val_s := node_string(m, value, value_buf[:])
	return m.err == nil && value_matches(t, val_s, text(m, t.payload.match.value), fold_val)
}

@(private)
value_matches :: proc "contextless" (t: Test, have, want: string, fold: bool) -> bool {
	switch t.op {
	case .Exists:
		return true
	case .Equals:
		return names_equal(fold, have, want)
	case .Dash:
		return names_equal(fold, have, want) || len(have) > len(want) && have[len(want)] == '-' && names_equal(fold, have[:len(want)], want)
	case .Prefix:
		return len(want) > 0 && len(have) >= len(want) && names_equal(fold, have[:len(want)], want)
	case .Suffix:
		return len(want) > 0 && len(have) >= len(want) && names_equal(fold, have[len(have) - len(want):], want)
	case .Substring:
		if len(want) == 0 || len(have) < len(want) {
			return false
		}
		if !fold {
			return kernel.index_bytes(transmute([]u8)have, transmute([]u8)want) >= 0
		}
		for i in 0 ..= len(have) - len(want) {
			if fold_equal(have[i:][:len(want)], want) {
				return true
			}
		}
		return false
	case .Includes:
		if len(want) == 0 {
			return false
		}
		for i := 0; i < len(have); {
			for i < len(have) && kernel.is_markup_ws(have[i]) {
				i += 1
			}
			j := i
			for j < len(have) && !kernel.is_markup_ws(have[j]) {
				j += 1
			}
			if j > i && names_equal(fold, have[i:j], want) {
				return true
			}
			i = j
		}
		return false
	}
	return false
}
