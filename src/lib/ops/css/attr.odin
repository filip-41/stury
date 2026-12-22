package css

import "stury:lib/base/kernel"
import "stury:lib/base/spell"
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

// Resolves `xmlns:<pfx>` in scope at frame `f`. Returns `found = true` with `uri = ""` when explicitly undeclared.
@(private)
lookup_xmlns_in_scope :: proc(m: ^Matcher, f: i32, pfx: string, vbuf: []u8) -> (uri: string, found: bool) {
	if len(m.doc.facts) == 0 {
		return "", false
	}
	nbuf: [64]u8 = ---
	for g := f; g >= 0; g = m.frames[g].parent {
		if !take_step(m) {
			return "", false
		}
		for fact in tape.facts_of(m.doc, m.frames[g].value) {
			if !take_step(m) {
				return "", false
			}
			if fact.kind != .Attribute {
				continue
			}
			name, val := tape.attribute(m.doc, fact)
			ns_name, nok := read_node_string(m, name, nbuf[:])
			if !nok {
				return "", false
			}
			if ns_pfx, ok := tape.xmlns_prefix(ns_name); ok && ns_pfx == pfx {
				val_s, vok := read_node_string(m, val, vbuf)
				if !vok {
					return "", false
				}
				return val_s, true
			}
		}
	}
	return "", false
}

// Resolves attribute prefix `pfx` in scope at frame `f` against `want_uri`.
@(private = "file")
attr_ns_matches :: proc(m: ^Matcher, f: i32, pfx, want_uri: string) -> (matched, resolved: bool) {
	if pfx == "xml" {
		return want_uri == tape.XML_NAMESPACE, true
	}
	vbuf: [256]u8 = ---
	if val_s, found := lookup_xmlns_in_scope(m, f, pfx, vbuf[:]); found {
		if len(val_s) == 0 {
			return false, true
		}
		return val_s == want_uri, true
	}
	if m.err != nil {
		return false, false
	}
	if pfx == "xlink" && frame_known_ns(m, m.frames[f]) != 0 {
		return want_uri == tape.XLINK_NAMESPACE, true
	}
	return false, false
}

@(private = "file", cold)
attr_name_matches_ns :: #force_no_inline proc(m: ^Matcher, t: Test, f: i32, fold_here: bool, name_s, want: string, name_in_scratch: bool) -> bool {
	ns_flags := t.flags & {.Ns_Any, .Ns_None, .Ns_Prefix}
	apfx, alocal := tape.split_qname(name_s)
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
	apfx_buf: [64]u8 = ---
	apfx_heap: []u8
	defer delete(apfx_heap, m.scratch.allocator)
	if name_in_scratch {
		if len(apfx) <= len(apfx_buf) {
			copy(apfx_buf[:], apfx)
			apfx = string(apfx_buf[:len(apfx)])
		} else {
			var_buf, aerr := make([]u8, len(apfx), m.scratch.allocator)
			if aerr != nil {
				m.err = aerr
				return false
			}
			apfx_heap = var_buf
			copy(apfx_heap, apfx)
			apfx = string(apfx_heap)
		}
	}
	want_pfx := text(m, t.list)
	want_uri := ""
	has_uri := false
	want_vbuf: [256]u8 = ---
	want_heap: []u8
	defer delete(want_heap, m.scratch.allocator)
	if want_pfx == "xml" {
		want_uri, has_uri = tape.XML_NAMESPACE, true
	} else {
		if uri, found := lookup_xmlns_in_scope(m, f, want_pfx, want_vbuf[:]); found {
			if len(uri) == 0 {
				return false
			}
			if raw_data(uri) != raw_data(want_vbuf[:]) {
				wb, werr := make([]u8, len(uri), m.scratch.allocator)
				if werr != nil {
					m.err = werr
					return false
				}
				want_heap = wb
				copy(want_heap, uri)
				want_uri = string(want_heap)
			} else {
				want_uri = uri
			}
			has_uri = true
		} else if m.err != nil {
			return false
		} else {
			want_uri, has_uri = resolve_selector_ns(want_pfx)
		}
	}
	if has_uri {
		matched, resolved := attr_ns_matches(m, f, apfx, want_uri)
		if m.err != nil {
			return false
		}
		if resolved {
			return matched
		}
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
		} else if name_s != want && !(m.opts.fold && spell.ascii_eq_fold(name_s, want) && frame_known_ns(m, at) == 0) {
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
		name_in_scratch := false
		if !plain_n {
			if s, ok := tape.node_text(m.doc, name, name_buf[:]); ok {
				name_s = s
			} else {
				name_s = node_string(m, name, name_buf[:])
				if m.err != nil {
					return false
				}
				name_in_scratch = true
			}
		}
		name_len := len(name_s)
		if !attr_name_matches_ns(m, t, f, fold_here, name_s, want, name_in_scratch) {
			if m.err != nil {
				return false
			}
			continue
		}
		if t.op == .Exists {
			return true
		}
		fold_val := .Fold in t.flags || (.Html_Ci_Attr in t.flags && fold_here && (.Ns_Any not_in t.flags || name_len == len(want)))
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
	return m.err == nil && (name_s == want || (m.opts.fold && spell.ascii_eq_fold(name_s, want) && frame_known_ns(m, at) == 0))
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
			if spell.ascii_eq_fold(have[i:][:len(want)], want) {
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
