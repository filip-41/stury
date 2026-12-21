package html

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// HTML5 writer verification (`read_back`, `same_html_tree`), miscellaneous fact emitters,
// and HTML5 element/attribute/comment/doctype validation predicates.

@(private)
has_kept_doctype :: proc(doc: ^tape.Document, root: tape.Node_Index, is_own, is_doc: bool) -> bool {
	if !is_doc || .Doctype not_in doc.present { return false }
	if is_own { return true }
	for f in tape.facts_of(doc, root) {
		if f.kind == .Doctype && holds_html_doctype(tape.span_bytes(doc, f.lo, f.n)) { return true }
	}
	return false
}

@(private)
read_back :: proc(text: []u8, orig_doc: ^tape.Document, orig_root: tape.Node_Index, opts: Write_Options, allocator: runtime.Allocator, want := Spec.Fragment, allow_synth := true) -> Write_Error {
	spec := Spec.Html if is_document_root(orig_doc, orig_root) else .Fragment
	is_own := orig_doc.format == &FORMATS[.Html] || orig_doc.format == &FORMATS[.Fragment]
	depth_need := u32(min(u64(len(orig_doc.nodes)) + 16, u64(max(u32))))
	build_opts := Options{budget = {depth = max(u32(tape.DEFAULT_DEPTH), depth_need)}}

	// A synthesized doctype or materialized `@attr` members change the tape shape, so the
	// same-spec streaming verifiers cannot match; skip straight to the rebuild-equality check.
	synth := allow_synth && want == .Html && (orig_root == tape.ROOT || spec == .Html) && !has_kept_doctype(orig_doc, orig_root, is_own, spec == .Html)
	if !synth && want == spec && is_own && !doc_has_at_keys(orig_doc) {
		if fast_verify_html_tree(text, orig_doc, orig_root, spec) { return nil }
		same, verr := stream_verify_html_tree(text, orig_doc, orig_root, spec, build_opts, allocator)
		if verr != nil {
			if _, is_alloc := verr.(runtime.Allocator_Error); is_alloc { return runtime.Allocator_Error.Out_Of_Memory }
			return Refused{orig_root, .No_Spelling}
		}
		if same { return nil }
	}

	scripting := doc_scripting(orig_doc)
	rebuilt: tape.Document
	err: tape.Error
	if spec == .Fragment && scripting {
		rebuilt, err = build_fragment(text, {scripting = true}, build_opts, allocator)
	} else {
		rebuilt, err = build(text, spec, build_opts, allocator)
	}
	if err != nil {
		if _, is_alloc := err.(runtime.Allocator_Error); is_alloc { return runtime.Allocator_Error.Out_Of_Memory }
		return Refused{orig_root, .No_Spelling}
	}
	defer tape.destroy(&rebuilt)

	rb_opts := opts
	rb_opts.node = tape.ROOT
	// Re-emit with synthesis only when the main write synthesized: a present-but-dropped
	// doctype (e.g. an XML subset doctype) must not gain one on the rebuilt document.
	fb_want := want if synth else Spec.Fragment
	again, aerr := write_unverified(&rebuilt, rb_opts, allocator, fb_want)
	if aerr != nil { return aerr }
	defer delete(again, allocator)
	return nil if string(again) == string(text) else Refused{orig_root, .No_Spelling}
}

// Whether any key node begins with `@` (a materialized attribute member). Held documents may
// reference transformed source bytes, so they report false and keep the streaming verifiers;
// an unmaterialized HTML document (attributes still present as facts, or borrowed directly
// without `materialize_attrs`) cannot hold `@` members.
@(private = "file")
doc_has_at_keys :: proc(doc: ^tape.Document) -> bool #no_bounds_check {
	if .Held in doc.flags || .Attribute in doc.present || doc.flags & {.Owns_Src, .Borrowed} == {} { return false }
	for n in doc.nodes {
		if n.role == .Key && n.n > 0 && n.lo < u64(len(doc.src)) && doc.src[n.lo] == '@' { return true }
	}
	return false
}

@(private)
is_document_root :: proc(doc: ^tape.Document, root: tape.Node_Index) -> bool {
	if doc.nodes[root].kind != .Object || tape.child_count(doc, root, doc.nodes[root]) != 1 { return false }
	k := root + 1
	if doc.nodes[tape.node_after(doc, k)].kind == .Array { return false }
	buf: [16]u8 = ---
	s, ok := tape.node_text(doc, k, buf[:])
	return ok && s == "html"
}

@(private)
Compare_Facts :: enum u8 {
	None,
	All_Attrs,
	Child_Attrs,
	All_Facts,
}

@(private)
same_facts_range :: proc "contextless" (x: ^tape.Document, a: tape.Node_Index, y: ^tape.Document, b: tape.Node_Index, count: tape.Node_Index, attrs_only: bool) -> bool #no_bounds_check {
	if attrs_only && .Attribute not_in x.present && .Attribute not_in y.present { return true }
	end_a, end_b := a + count, b + count
	fa, fb := x.facts, y.facts
	fa_has := len(fa) > 0 && fa[0].node < end_a && fa[len(fa) - 1].node >= a
	fb_has := len(fb) > 0 && fb[0].node < end_b && fb[len(fb) - 1].node >= b
	if !fa_has && !fb_has { return true }
	i := tape.facts_from(fa, a) if fa_has else len(fa)
	j := tape.facts_from(fb, b) if fb_has else len(fb)
	for {
		if attrs_only {
			for i < len(fa) && fa[i].node < end_a && fa[i].kind != .Attribute { i += 1 }
			for j < len(fb) && fb[j].node < end_b && fb[j].kind != .Attribute { j += 1 }
		}
		in_a := i < len(fa) && fa[i].node < end_a
		in_b := j < len(fb) && fb[j].node < end_b
		if !in_a || !in_b { return in_a == in_b }
		fx, fy := fa[i], fb[j]
		if fx.node - a != fy.node - b || fx.kind != fy.kind { return false }
		if fx.kind == .Namespace {
			if fx.spelling != fy.spelling { return false }
		} else if fx.n != fy.n || string(tape.span_bytes(x, fx.lo, fx.n)) != string(tape.span_bytes(y, fy.lo, fy.n)) {
			return false
		}
		i, j = i + 1, j + 1
	}
}

@(private)
kinds_match :: #force_inline proc "contextless" (ka, kb: tape.Kind, loose: bool) -> bool {
	return ka == kb || (loose && ka <= .Plain && ka != .Null && kb <= .Plain && kb != .Null)
}

// Unified zero-recursion, flat-tape HTML subtree comparator used by `edit_verify` (and differential checks).
@(private)
same_html_tree :: proc(
	x: ^tape.Document,
	a: tape.Node_Index,
	y: ^tape.Document,
	b: tape.Node_Index,
	facts: Compare_Facts,
	loose_scalar: bool,
	check_key_ns: bool,
	allocator: runtime.Allocator,
) -> (same, oom: bool) {
	if x.partial != nil || y.partial != nil { return false, false }
	na0, nb0 := x.nodes[a], y.nodes[b]
	if na0.role != nb0.role || !kinds_match(na0.kind, nb0.kind, loose_scalar) { return false, false }
	count := tape.Node_Index(1)
	if na0.kind >= .Array {
		if na0.n != nb0.n { return false, false }
		count = tape.Node_Index(na0.n)
	}
	if int(a) + int(count) > len(x.nodes) || int(b) + int(count) > len(y.nodes) { return false, false }
	switch facts {
	case .None:
	case .All_Attrs:
		if !same_facts_range(x, a, y, b, count, true) { return false, false }
	case .Child_Attrs:
		if count > 1 && !same_facts_range(x, a + 1, y, b + 1, count - 1, true) { return false, false }
	case .All_Facts:
		if !same_facts_range(x, a, y, b, count, false) { return false, false }
	}
	buf_x, buf_y: [dynamic]u8
	buf_x.allocator, buf_y.allocator = allocator, allocator
	defer { delete(buf_x); delete(buf_y) }

	if count == 1 {
		if na0.kind >= .Array || na0.kind == .Null { return true, false }
		return same_scalar_buf(x, a, y, b, &buf_x, &buf_y)
	}

	no_held := .Held not_in x.flags && .Held not_in y.flags
	x_nodes, y_nodes := x.nodes, y.nodes
	x_src, y_src := x.src, y.src
	#no_bounds_check for k := tape.Node_Index(1); k < count; k += 1 {
		ia, ib := a + k, b + k
		na, nb := x_nodes[ia], y_nodes[ib]
		if na.role != nb.role || !kinds_match(na.kind, nb.kind, loose_scalar) { return false, false }
		if na.role == .Key {
			if check_key_ns && ((na.n == 0) != (nb.n == 0) || key_namespace(na) != key_namespace(nb)) { return false, false }
			if no_held {
				if na.spelling == nb.spelling && na.n == nb.n {
					if na.n == 0 || string(x_src[na.lo:][:na.n]) == string(y_src[nb.lo:][:nb.n]) { continue }
				}
				if check_key_ns {
					if !same_text(x_src, na, y_src, nb) { return false, false }
					continue
				}
			}
			eq, eoom := same_scalar_buf(x, ia, y, ib, &buf_x, &buf_y)
			if eoom || !eq { return false, eoom }
		} else if na.kind >= .Array {
			if na.n != nb.n { return false, false }
		} else {
			if no_held && na.kind == nb.kind && (na.kind == .Plain || na.kind == .String) && !tape.text_decodes(na) && !tape.text_decodes(nb) {
				if na.n != nb.n || string(x_src[na.lo:][:na.n]) != string(y_src[nb.lo:][:nb.n]) { return false, false }
				continue
			}
			eq, eoom := same_scalar_buf(x, ia, y, ib, &buf_x, &buf_y)
			if eoom || !eq { return false, eoom }
		}
	}
	return true, false
}

@(private)
scalar_temp :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index, buf: []u8 = nil) -> (string, bool) {
	n := doc.nodes[at]
	if n.kind == .True { return "true", true }
	if n.kind == .False { return "false", true }
	if n.kind == .Null { return "", true }
	if n.kind == .Number && .Binary not_in doc.format.caps { return string(tape.span_bytes(doc, n.lo, n.n)), true }
	if (n.kind == .String || n.kind == .Plain) && !tape.text_decodes(n) && .Held not_in doc.flags {
		if n.role == .Key { if fx := table_key_text(doc.src, n); len(fx) > 0 { return fx, true } }
		return string(doc.src[n.lo:][:n.n]), true
	}
	if len(buf) == 0 { return "", false }
	return tape.node_text(doc, at, buf)
}

@(private)
same_scalar_buf :: proc(x: ^tape.Document, ia: tape.Node_Index, y: ^tape.Document, ib: tape.Node_Index, buf_x, buf_y: ^[dynamic]u8) -> (same, oom: bool) {
	na, nb := x.nodes[ia], y.nodes[ib]
	if na.kind == nb.kind {
		if na.kind == .Null || na.kind == .True || na.kind == .False { return true, false }
		if na.role != .Key && nb.role != .Key && .Held not_in x.flags && .Held not_in y.flags {
			if (na.kind == .Number && .Binary not_in x.format.caps && .Binary not_in y.format.caps) ||
				((na.kind == .String || na.kind == .Plain) && !tape.text_decodes(na) && !tape.text_decodes(nb)) {
				return na.n == nb.n && string(x.src[na.lo:][:na.n]) == string(y.src[nb.lo:][:nb.n]), false
			}
		}
	}
	sa_buf, sb_buf: [256]u8 = ---, ---
	sa, ok_a := scalar_temp(x, ia, sa_buf[:])
	sb, ok_b := scalar_temp(y, ib, sb_buf[:])
	if !ok_a {
		st: tape.Text_Decode_Status
		sa, st = tape.decode_text_into(x, ia, buf_x)
		if st == .Out_Of_Memory { return false, true }
	}
	if !ok_b {
		st: tape.Text_Decode_Status
		sb, st = tape.decode_text_into(y, ib, buf_y)
		if st == .Out_Of_Memory { return false, true }
	}
	return sa == sb, false
}

@(private)
scalar_string :: proc(doc: ^tape.Document, at: tape.Node_Index, scratch: ^[dynamic]u8) -> string {
	if s, ok := scalar_temp(doc, at); ok { return s }
	s, st := tape.decode_text_into(doc, at, scratch)
	return s if st == .Ok else ""
}

@(private)
write_misc :: proc(s: ^Writing, facts: []tape.Fact, kinds: tape.Facts, level: int, pretty, lead: bool) -> (wrote_non_doctype: bool) {
	first_lead := lead
	for f in facts {
		if f.kind not_in kinds { continue }
		if f.kind == .Doctype {
			span := tape.span_bytes(s.doc, f.lo, f.n)
			if !s.is_doc || (!s.html && !holds_html_doctype(span)) { s.w.dropped += {.Doctype}; continue }
			begin_line(s, level, pretty)
			if first_lead && !pretty { ops_write.put_byte(s.out, '\n'); first_lead = false }
			ops_write.put(s.out, span)
			s.tail_elem = false
			continue
		}
		if f.kind == .Instruction || f.kind == .Instruction_Foot {
			span := tape.span_bytes(s.doc, f.lo, f.n)
			if !s.html && !holds_html_instruction(span) { s.w.dropped += {f.kind}; continue }
			begin_line(s, level, pretty)
			if first_lead && !pretty { ops_write.put_byte(s.out, '\n'); first_lead = false }
			ops_write.put(s.out, span)
			s.tail_elem, wrote_non_doctype = false, true
			continue
		}
		if s.html && f.n > 0 {
			begin_line(s, level, pretty)
			if first_lead && !pretty { ops_write.put_byte(s.out, '\n'); first_lead = false }
			ops_write.put(s.out, tape.span_bytes(s.doc, f.lo, f.n))
			s.tail_elem, wrote_non_doctype = false, true
			continue
		}
		body, is_line := ops_write.comment_body(s.doc, f)
		if !holds_comment(string(body)) { s.w.dropped += {f.kind}; continue }
		begin_line(s, level, pretty)
		if first_lead && !pretty { ops_write.put_byte(s.out, '\n'); first_lead = false }
		ops_write.put(s.out, transmute([]u8)string("<!--"))
		ops_write.put(s.out, body)
		if is_line && len(body) > 0 && body[0] == ' ' && body[len(body) - 1] != ' ' && body[len(body) - 1] != '\t' { ops_write.put_byte(s.out, ' ') }
		ops_write.put(s.out, transmute([]u8)string("-->"))
		s.tail_elem, wrote_non_doctype = false, true
	}
	return
}

@(private = "file")
valid_html_bytes :: proc "contextless" (b: []u8) -> bool #no_bounds_check {
	if !kernel.utf8_valid(b) { return false }
	for c in b { if c == 0 { return false } }
	return true
}

@(private = "file")
holds_html_doctype :: proc "contextless" (span: []u8) -> bool #no_bounds_check {
	if len(span) < 10 || span[0] != '<' || span[1] != '!' || span[len(span) - 1] != '>' { return false }
	if !fold_equal(raw_data(span)[2:], transmute([]u8)string("doctype")) { return false }
	if !valid_html_bytes(span) { return false }
	body := span[:len(span) - 1]
	for c in body { if c == '>' { return false } }
	i := 9
	if i >= len(body) || !is_space(body[i]) { return false }
	for i < len(body) && is_space(body[i]) { i += 1 }
	name_lo := i
	for i < len(body) && !is_space(body[i]) { i += 1 }
	if i == name_lo { return false }
	for i < len(body) && is_space(body[i]) { i += 1 }
	if i == len(body) { return true }
	if len(body) - i < 6 { return false }
	is_public := fold_equal(raw_data(body)[i:], transmute([]u8)string("public"))
	is_system := !is_public && fold_equal(raw_data(body)[i:], transmute([]u8)string("system"))
	if !is_public && !is_system { return false }
	i += 6
	if i >= len(body) || !is_space(body[i]) { return false }
	for i < len(body) && is_space(body[i]) { i += 1 }
	if i >= len(body) || (body[i] != '"' && body[i] != '\'') { return false }
	q := body[i]
	i += 1
	for i < len(body) && body[i] != q { i += 1 }
	if i >= len(body) { return false }
	i += 1
	ws := false
	for i < len(body) && is_space(body[i]) { ws = true; i += 1 }
	if i == len(body) { return true }
	if !is_public || !ws || (body[i] != '"' && body[i] != '\'') { return false }
	q = body[i]
	i += 1
	for i < len(body) && body[i] != q { i += 1 }
	if i >= len(body) { return false }
	i += 1
	for i < len(body) && is_space(body[i]) { i += 1 }
	return i == len(body)
}

@(private = "file")
holds_html_instruction :: proc "contextless" (span: []u8) -> bool #no_bounds_check {
	if len(span) < 4 || span[0] != '<' || span[1] != '?' || span[len(span) - 1] != '>' { return false }
	if !valid_html_bytes(span) { return false }
	if CLASS[span[2]] & C_ALPHA == 0 && span[2] != '_' { return false }
	i := 3
	for i < len(span) && (CLASS[span[i]] & C_ALNUM != 0 || span[i] == '-' || span[i] == '_') { i += 1 }
	target := span[2:i]
	if (len(target) == 3 && fold_equal(raw_data(target), transmute([]u8)string("xml"))) ||
		(len(target) == 14 && fold_equal(raw_data(target), transmute([]u8)string("xml-stylesheet"))) {
		return false
	}
	if i >= len(span) { return false }
	if span[i] == '?' { return i + 2 == len(span) && span[i + 1] == '>' }
	if span[i] == '>' { return i + 1 == len(span) }
	if !is_space(span[i]) { return false }
	for j := i + 1; j < len(span); j += 1 {
		if span[j] == '>' { return j + 1 == len(span) }
		if span[j] == '?' && j + 1 < len(span) && span[j + 1] == '>' { return j + 2 == len(span) }
	}
	return false
}

@(private)
holds_comment :: proc(body: string) -> bool {
	if strings.has_prefix(body, ">") || strings.has_prefix(body, "->") || strings.has_suffix(body, "<!-") { return false }
	if strings.contains(body, "<!--") || strings.contains(body, "-->") || strings.contains(body, "--!>") { return false }
	return valid_html_bytes(transmute([]u8)body)
}

@(private)
is_html_name :: proc "contextless" (s: string, is_foreign := false) -> bool {
	if len(s) == 0 { return false }
	if is_foreign {
		if (s[0] | 0x20) - 'a' >= 26 { return false }
	} else if s[0] - 'a' >= 26 {
		return false
	}
	for c in transmute([]u8)s {
		if (!is_foreign && c - 'A' < 26) || is_space(c) || c == '/' || c == '>' || c == 0 || c < 0x20 { return false }
	}
	return true
}

@(private)
is_attr_name :: proc "contextless" (s: string, is_foreign: bool) -> bool {
	if len(s) == 0 { return false }
	for c in transmute([]u8)s {
		if (!is_foreign && c - 'A' < 26) || is_space(c) || c == 0 || c == '"' || c == '\'' || c == '>' || c == '/' || c == '=' || c == '<' || c < 0x20 { return false }
	}
	return true
}

@(private)
elem_ns :: #force_inline proc "contextless" (parent_ns: Namespace, name: string) -> Namespace {
	if parent_ns == .Html {
		if name == "svg" { return .Svg }
		if name == "math" { return .Math }
	}
	return parent_ns
}

@(private)
child_ns :: #force_inline proc "contextless" (ns: Namespace, name: string) -> Namespace {
	if ns == .Svg && (name == "foreignObject" || name == "desc" || name == "title") { return .Html }
	if ns == .Math && (name == "mi" || name == "mo" || name == "mn" || name == "ms" || name == "mtext") { return .Html }
	return ns
}

@(private)
is_void_name :: #force_inline proc "contextless" (name: string) -> bool {
	switch len(name) {
	case 2: return name == "br" || name == "hr"
	case 3: return name == "col" || name == "img" || name == "wbr"
	case 4: return name == "area" || name == "base" || name == "link" || name == "meta"
	case 5: return name == "embed" || name == "frame" || name == "input" || name == "param" || name == "track"
	case 6: return name == "keygen" || name == "source"
	case 7: return name == "bgsound"
	case 8: return name == "basefont"
	}
	return false
}

@(private)
is_raw_name :: #force_inline proc "contextless" (name: string, scripting := false) -> bool {
	switch len(name) {
	case 3: return name == "xmp"
	case 5: return name == "style"
	case 6: return name == "script" || name == "iframe"
	case 7: return name == "noembed"
	case 8: return name == "noframes" || (scripting && name == "noscript")
	case 9: return name == "plaintext"
	}
	return false
}

is_void_ci :: proc "contextless" (name: string) -> bool {
	if len(name) < 2 || len(name) > 8 { return false }
	lower: [8]u8 = ---
	for i in 0 ..< len(name) { c := name[i]; lower[i] = c | 0x20 if c - 'A' < 26 else c }
	return is_void_name(string(lower[:len(name)]))
}

is_raw_ci :: proc "contextless" (name: string) -> bool {
	if len(name) < 3 || len(name) > 9 { return false }
	lower: [9]u8 = ---
	for i in 0 ..< len(name) { c := name[i]; lower[i] = c | 0x20 if c - 'A' < 26 else c }
	return is_raw_name(string(lower[:len(name)]))
}

@(private)
keeps_space_name :: #force_inline proc "contextless" (name: string) -> bool {
	return name == "pre" || name == "listing" || name == "textarea"
}

@(private)
html_escape_ascii :: #force_inline proc "contextless" (c, quote: u8) -> string {
	switch c {
	case '&':  return "&amp;"
	case '<':  return "&lt;" if quote == 0 else ""
	case '>':  return "&gt;" if quote == 0 else ""
	case '"':  return "&quot;" if quote == '"' else ""
	case '\'': return "&#39;" if quote == '\'' else ""
	}
	return ""
}
