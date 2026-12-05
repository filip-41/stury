// Cold XML-only runtime helpers for `Checker`: schema-guided XML scalar lexical parsing, XML attribute validation
// (`rules.Node.attributes`), and streaming/document prefixed `targetNamespace` scope tracking.
// Zero allocations and zero instructions on JSON/YAML/TOML/DSV/CBOR/MsgPack checks.
package check

import "base:intrinsics"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private = "file")
XSI_NAMESPACE :: "http://www.w3.org/2001/XMLSchema-instance"

@(private)
Xml_Ns_Binding :: struct {
	prefix:    string, // "" for default `xmlns="..."`
	uri:       string,
	pfx_owned: bool,
	uri_owned: bool,
	depth:     int,    // container depth (`h.sp`) at which this binding becomes active
}

@(private)
Xml_Cm_Frame :: struct {
	depth:       int,
	cm_idx:      i32,
	state_mask:  u64,
	lin_pos:     i32,
	lin_rep:     u32,
	err_at:      u64,
	err_exp:     string,
	err_kind:    Error_Kind,
	had_child:   bool,
	failed:      bool,
	emitted:     bool,
	doc_checked: bool,
}

@(private)
Xml_State :: struct {
	pending_attrs:          [dynamic]tape.Token,
	ns_bindings:            [dynamic]Xml_Ns_Binding,
	cm_stack:               [dynamic]Xml_Cm_Frame,
	pending_pfx:            string,
	pending_pfx_owned:      bool,
	pending_key_at:         u64,
	pending_key_owner:      ^Record,
	pending_has_pfx:        bool,
	pending_check_def_ns:   bool,
	pending_has_ns:         bool,
	skip_next_attrs:        bool,
}

@(private, cold)
xml_state_ensure :: #force_no_inline proc(h: ^Checker) -> ^Xml_State {
	if h.xml_state != nil { return h.xml_state }
	xs, err := new(Xml_State, h.scratch)
	if err != nil {
		h.fatal = .No_Memory
		return nil
	}
	xs.pending_attrs.allocator = h.scratch
	xs.ns_bindings.allocator = h.scratch
	xs.cm_stack.allocator = h.scratch
	h.xml_state = xs
	return xs
}

@(private, cold)
xml_state_destroy :: #force_no_inline proc(h: ^Checker) {
	xs := h.xml_state
	if xs == nil { return }
	delete(xs.pending_attrs)
	for b in xs.ns_bindings {
		if b.pfx_owned { delete(b.prefix, h.scratch) }
		if b.uri_owned { delete(b.uri, h.scratch) }
	}
	delete(xs.ns_bindings)
	delete(xs.cm_stack)
	if xs.pending_pfx_owned { delete(xs.pending_pfx, h.scratch) }
	free(xs, h.scratch)
	h.xml_state = nil
}

@(private)
xml_clear_pending_pfx :: proc(h: ^Checker, xs: ^Xml_State) {
	if xs.pending_pfx_owned {
		delete(xs.pending_pfx, h.scratch)
		xs.pending_pfx_owned = false
	}
	xs.pending_pfx = ""
	xs.pending_has_pfx = false
	xs.pending_check_def_ns = false
	xs.pending_key_owner = nil
}

@(private, cold)
xml_clear_pending_before_key :: #force_no_inline proc(h: ^Checker) {
	xs := h.xml_state
	if xs == nil { return }
	xs.skip_next_attrs = false
	xs.pending_has_ns = false
	clear(&xs.pending_attrs)
	xml_clear_pending_pfx(h, xs)
	xml_pop_ns(h)
}

@(private, cold)
xml_set_skip_attrs :: #force_no_inline proc(h: ^Checker) {
	xs := xml_state_ensure(h)
	if xs == nil { return }
	xs.skip_next_attrs = true
	xs.pending_has_ns = false
	clear(&xs.pending_attrs)
	xml_clear_pending_pfx(h, xs)
}

@(private, cold)
xml_clear_pending_attrs :: #force_no_inline proc(h: ^Checker) {
	if xs := h.xml_state; xs != nil { clear(&xs.pending_attrs) }
}

@(private, cold)
xml_pop_ns :: #force_no_inline proc(h: ^Checker) {
	xs := h.xml_state
	if xs == nil { return }
	xs.pending_has_ns = false
	for len(xs.ns_bindings) > 0 {
		top := xs.ns_bindings[len(xs.ns_bindings) - 1]
		if top.depth <= h.sp { break }
		if top.pfx_owned { delete(top.prefix, h.scratch) }
		if top.uri_owned { delete(top.uri, h.scratch) }
		pop(&xs.ns_bindings)
	}
}

@(private)
xml_resolve_ns :: proc(h: ^Checker, prefix: string) -> (uri: string, found: bool) {
	if prefix == "xml" { return tape.XML_NAMESPACE, true }
	for cur := h; cur != nil; cur = cur.parent {
		if xs := cur.xml_state; xs != nil {
			for i := len(xs.ns_bindings) - 1; i >= 0; i -= 1 {
				if xs.ns_bindings[i].prefix == prefix {
					return xs.ns_bindings[i].uri, true
				}
			}
		}
	}
	return "", false
}

// Records a namespace binding or attribute token from an XML `.Attribute` fact.
@(private)
xml_push_attr_token :: proc(h: ^Checker, doc: ^tape.Document, t: tape.Token) -> bool {
	xs := xml_state_ensure(h)
	if xs == nil { return false }
	fact := tape.Fact{lo = t.lo, n = t.n, spelling = t.spelling, kind = .Attribute, marks = tape.token_marks(t)}
	name_tok, val_tok := tape.attribute(doc, fact)
	attr_name, name_owned, nok := doc_token_text(doc, name_tok, h.scratch)
	if !nok {
		h.fatal = .No_Memory
		return false
	}
	is_xmlns := attr_name == "xmlns" || strings.has_prefix(attr_name, "xmlns:")
	if is_xmlns {
		pfx := "" if attr_name == "xmlns" else attr_name[6:]
		pfx_owned := false
		if name_owned {
			if len(pfx) > 0 {
				cp, cerr := strings.clone(pfx, h.scratch)
				delete(attr_name, h.scratch)
				if cerr != nil { h.fatal = .No_Memory; return false }
				pfx, pfx_owned = cp, true
			} else {
				delete(attr_name, h.scratch)
			}
		}
		uri, uri_owned, uok := doc_token_text(doc, val_tok, h.scratch)
		if !uok {
			if pfx_owned { delete(pfx, h.scratch) }
			h.fatal = .No_Memory
			return false
		}
		if _, aerr := append(&xs.ns_bindings, Xml_Ns_Binding{
			prefix = pfx, uri = uri, pfx_owned = pfx_owned, uri_owned = uri_owned, depth = h.sp + 1,
		}); aerr != nil {
			if pfx_owned { delete(pfx, h.scratch) }
			if uri_owned { delete(uri, h.scratch) }
			h.fatal = .No_Memory
			return false
		}
		xs.pending_has_ns = true
		return true
	}
	if name_owned { delete(attr_name, h.scratch) }
	if h.plan.has_attrs {
		if _, aerr := append(&xs.pending_attrs, t); aerr != nil {
			h.fatal = .No_Memory
			return false
		}
	}
	return true
}

// Streaming `.Attribute` fact hook (called ONLY from `if t.role > .Key` when `h.xml_active`).
@(private, cold)
on_xml_attr :: #force_no_inline proc "contextless" (h: ^Checker, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) #no_bounds_check {
	context = h.ctx^
	if h.capture_depth > 0 {
		if _, ok := capture_feed(h, t); !ok || h.fatal != .None { return s, .Stop }
		return s, .Next
	}
	if xs := h.xml_state; xs != nil && xs.skip_next_attrs { return s, .Next }
	doc := tape.Document{src = h.src, format = h.format, ext = h.xml_ext}
	if !xml_push_attr_token(h, &doc, t) { return s, .Stop }
	return s, .Next
}

// Loads `.Attribute` facts of document node `node` into `h.xml_state` before evaluating `node` in `walk_document_node`.
@(private, cold)
xml_load_doc_node_facts :: #force_no_inline proc(h: ^Checker, doc: ^tape.Document, node: tape.Node_Index) -> bool {
	if len(doc.facts) == 0 { return true }
	facts := tape.facts_of(doc, node)
	if len(facts) == 0 { return true }
	for f in facts {
		if f.kind != .Attribute { continue }
		if tok, ok := tape.attribute_token(f.lo, f.n, int(f.spelling), f.marks); ok {
			if !xml_push_attr_token(h, doc, tok) { return false }
		}
	}
	return true
}

// Records a prefixed element key match (or default-namespace check) to verify once the element's own `xmlns` attrs arrive.
@(private, cold)
xml_note_key_ns :: #force_no_inline proc(h: ^Checker, key_str: string, owned: bool, colon: int, at: u64, owner: ^Record) -> bool {
	xs := xml_state_ensure(h)
	if xs == nil { return false }
	xml_clear_pending_pfx(h, xs)
	if colon > 0 {
		pfx := key_str[:colon]
		if owned {
			cp, cerr := strings.clone(pfx, h.scratch)
			if cerr != nil { h.fatal = .No_Memory; return false }
			xs.pending_pfx, xs.pending_pfx_owned = cp, true
		} else {
			xs.pending_pfx = pfx
		}
		xs.pending_has_pfx = true
		xs.pending_key_at = at
		xs.pending_key_owner = owner
	} else if len(h.plan.target_ns) > 0 {
		xs.pending_check_def_ns = true
		xs.pending_key_at = at
		xs.pending_key_owner = owner
	}
	return true
}

// Verifies pending prefixed/default namespace of the current element against `h.plan.target_ns`.
@(private, cold)
xml_check_pending_ns :: #force_no_inline proc(h: ^Checker, at: u64) -> bool {
	xs := h.xml_state
	if xs == nil || (!xs.pending_has_pfx && !xs.pending_check_def_ns) { return true }
	defer xml_clear_pending_pfx(h, xs)
	want_ns := h.plan.target_ns
	if xs.pending_has_pfx {
		uri, found := xml_resolve_ns(h, xs.pending_pfx)
		if len(want_ns) > 0 && found && uri == want_ns { return true }
		emit_or_first(h, .Not_Allowed, xs.pending_key_at if xs.pending_key_at > 0 else at, "additionalProperties", "", xs.pending_key_owner)
		return false
	}
	// Unprefixed element: the document root (`h.sp == 1`) must carry `want_ns`; nested local elements
	// may be unqualified (`uri == ""`, XSD `elementFormDefault="unqualified"`) or carry `want_ns`,
	// while any other namespace URI is rejected.
	uri, found := xml_resolve_ns(h, "")
	if (h.sp == 1 && (!found || uri != want_ns)) || (found && len(uri) > 0 && uri != want_ns) {
		emit_or_first(h, .Not_Allowed, xs.pending_key_at if xs.pending_key_at > 0 else at, "additionalProperties", "", xs.pending_key_owner)
		return false
	}
	return true
}

// Verifies namespaces of grouped document nodes `vals` in `doc` before entering a synthetic array document.
@(private, cold)
xml_check_doc_group_ns :: #force_no_inline proc(h: ^Checker, doc: ^tape.Document, vals: []tape.Node_Index, at: u64) -> bool {
	xs := h.xml_state
	if xs == nil || (!xs.pending_has_pfx && !xs.pending_check_def_ns) { return true }
	has_pfx := xs.pending_has_pfx
	key_at := xs.pending_key_at if xs.pending_key_at > 0 else at
	key_owner := xs.pending_key_owner
	want_ns := h.plan.target_ns
	xml_clear_pending_pfx(h, xs)
	for v in vals {
		uri, p := tape.namespace(doc, v)
		if has_pfx {
			if !(len(want_ns) > 0 && p == .Found && uri == want_ns) {
				emit_or_first(h, .Not_Allowed, key_at, "additionalProperties", "", key_owner)
				return false
			}
		} else {
			if p == .Found && len(uri) > 0 && uri != want_ns {
				emit_or_first(h, .Not_Allowed, key_at, "additionalProperties", "", key_owner)
				return false
			}
		}
	}
	return true
}

@(private = "file")
emit_attr_step_error :: proc(
	h: ^Checker,
	kind: Error_Kind,
	at: u64,
	keyword, expected: string,
	err_owner: ^Record,
	alt_site: []tape.Step,
	attr_step_name: string,
	kw_attr_name: string,
) {
	if h.quiet { return }
	target := h.sink
	if target == nil && h.first_recorded { return }
	inst_steps := make([dynamic]tape.Step, h.scratch)
	kw_steps := make([dynamic]tape.Step, h.scratch)
	defer delete(inst_steps)
	defer delete(kw_steps)
	if !append_current_instance_path(h, &inst_steps, err_owner) { return }
	if len(attr_step_name) > 0 && !append_steps(h, &inst_steps, tape.Name(attr_step_name)) { return }
	if !append_current_keyword_path(h, &kw_steps, err_owner, alt_site) { return }
	if len(kw_attr_name) > 0 && !append_steps(h, &kw_steps, tape.Name("attributes"), tape.Name(kw_attr_name)) { return }
	if len(keyword) > 0 && !append_steps(h, &kw_steps, tape.Name(keyword)) { return }
	emit_check_error_steps(h, target, kind, at, keyword, expected, inst_steps[:], kw_steps[:], h.buffering_choice)
}

@(private = "file")
format_at_name :: proc(h: ^Checker, name: string, buf: []u8) -> (out: string, owned: bool, ok: bool) {
	need := 1 + len(name)
	if need <= len(buf) {
		buf[0] = '@'
		copy(buf[1:], name)
		return string(buf[:need]), false, true
	}
	raw, err := make([]u8, need, h.scratch)
	if err != nil {
		h.fatal = .No_Memory
		return "", false, false
	}
	raw[0] = '@'
	copy(raw[1:], name)
	return string(raw), true, true
}

@(private = "file")
validate_attr_value :: proc(
	h: ^Checker,
	doc: ^tape.Document,
	val_tok: tape.Token,
	mem_rec_idx: i32,
	attr_name: string,
	at_name: string,
	owner: ^Record,
	err_owner: ^Record,
	alt_site: []tape.Step,
	quiet_only: bool,
) -> bool {
	mem_rec := &h.plan.records[mem_rec_idx]
	if .Held not_in mem_rec.flags {
		if mem_rec.rule_set == 0 { return true }
		l := &h.plan.leaves[mem_rec.rule_set - 1]
		fails := eval_scalar_leaf(h, l, val_tok)
		if h.fatal != .None { return false }
		if fails == {} { return true }
		if .Wrong_Kind in fails && h.is_xml && val_tok.kind == .String {
			fails = eval_xml_scalar_leaf(h, l, val_tok, fails)
			if h.fatal != .None { return false }
			if fails == {} { return true }
		}
		if !quiet_only && !h.quiet {
			for k in fails {
				kw := keyword_of_kind(k, l, false)
				exp := rules.operand_text(l, k, false, h.scratch)
				emit_attr_step_error(h, k, val_tok.lo, kw, exp, err_owner, alt_site, at_name, attr_name)
				if len(exp) > 0 { delete(exp, h.scratch) }
				if h.sink == nil { break }
			}
		}
		return false
	}
	// Held attribute type (e.g. `xs:union` or multi-pattern `all_of`): evaluate via 1-node synthetic document.
	val_node := tape.Node(val_tok)
	val_node.role = .Value
	nodes := [1]tape.Node{val_node}
	attr_doc := tape.Document{src = doc.src, nodes = nodes[:], format = doc.format, ext = doc.ext}
	step := [1]tape.Step{tape.Name(at_name)}
	return subcheck_node(h, &attr_doc, 0, mem_rec_idx, step[:], owner, quiet = quiet_only || h.quiet)
}

// Validates pending XML attributes in `h.xml_state` against compiled attribute-object record `attr_rec_idx`.
@(private, cold)
xml_validate_pending_attrs :: #force_no_inline proc(
	h: ^Checker,
	owner: ^Record,
	attr_rec_idx: i32,
	at: u64,
	parent_b: u64,
	is_choice := false,
	quiet_only := false,
) -> bool #no_bounds_check {
	ar := &h.plan.records[attr_rec_idx]
	am := &h.plan.meta[attr_rec_idx]
	au := &h.plan.uses[attr_rec_idx]
	xs := h.xml_state
	pending := xs.pending_attrs[:] if xs != nil else nil

	if len(pending) == 0 {
		if .Required not_in ar.flags || am.members == 0 { return true }
		if !quiet_only && !h.quiet {
			err_owner, alt_site := resolve_err_owner(h, owner, parent_b, is_choice)
			at_buf: [128]u8 = ---
			for req_idx in h.plan.meta[am.block + am.members].required {
				nm := h.plan.meta[am.block + req_idx].name
				at_nm, at_own, aok := format_at_name(h, nm, at_buf[:])
				if !aok { return false }
				emit_attr_step_error(h, .Missing_Field, at, "required", at_nm, err_owner, alt_site, "", "")
				if at_own { delete(at_nm, h.scratch) }
				if h.fatal != .None || can_stop_early(h) { return false }
			}
		}
		return false
	}

	seen_mask := u64(0)
	seen_wide: []u64
	defer if len(seen_wide) > 0 { delete(seen_wide, h.scratch) }

	doc := tape.Document{src = h.src, format = h.format, ext = h.xml_ext}
	err_owner, alt_site := resolve_err_owner(h, owner, parent_b, is_choice)
	all_ok := true
	at_buf: [128]u8 = ---

	for at_tok in pending {
		fact := tape.Fact{lo = at_tok.lo, n = at_tok.n, spelling = at_tok.spelling, kind = .Attribute, marks = tape.token_marks(at_tok)}
		name_tok, val_tok := tape.attribute(&doc, fact)
		attr_name, name_owned, nok := doc_token_text(&doc, name_tok, h.scratch)
		if !nok {
			h.fatal = .No_Memory
			return false
		}
		defer_free_name := name_owned
		if attr_name == "xmlns" || strings.has_prefix(attr_name, "xmlns:") {
			if defer_free_name { delete(attr_name, h.scratch) }
			continue
		}
		colon := strings.index_byte(attr_name, ':')
		if colon > 0 {
			pfx := attr_name[:colon]
			if pfx == "xsi" {
				if defer_free_name { delete(attr_name, h.scratch) }
				continue
			}
			if uri, found := xml_resolve_ns(h, pfx); found && uri == XSI_NAMESPACE {
				if defer_free_name { delete(attr_name, h.scratch) }
				continue
			}
		}

		idx := member_find(h.plan, am, attr_name)
		if idx < 0 && colon > 0 && len(h.plan.target_ns) > 0 {
			if uri, found := xml_resolve_ns(h, attr_name[:colon]); found && uri == h.plan.target_ns {
				idx = member_find(h.plan, am, attr_name[colon + 1:])
			}
		}

		if idx >= 0 {
			if am.members <= 64 {
				seen_mask |= u64(1) << uint(idx)
			} else {
				if len(seen_wide) == 0 {
					wbuf, werr := make([]u64, (int(am.members) + 63) / 64, h.scratch)
					if werr != nil {
						if defer_free_name { delete(attr_name, h.scratch) }
						h.fatal = .No_Memory
						return false
					}
					seen_wide = wbuf
				}
				seen_wide[idx >> 6] |= u64(1) << uint(idx & 63)
			}
			at_nm, at_own, aok := format_at_name(h, attr_name, at_buf[:])
			if !aok {
				if defer_free_name { delete(attr_name, h.scratch) }
				return false
			}
			vok := validate_attr_value(h, &doc, val_tok, am.block + idx, attr_name, at_nm, owner, err_owner, alt_site, quiet_only)
			if at_own { delete(at_nm, h.scratch) }
			if defer_free_name { delete(attr_name, h.scratch) }
			if h.fatal != .None { return false }
			if !vok {
				all_ok = false
				if quiet_only || can_stop_early(h) { return false }
			}
		} else if au.add_false {
			all_ok = false
			if !quiet_only && !h.quiet {
				at_nm, at_own, aok := format_at_name(h, attr_name, at_buf[:])
				if !aok {
					if defer_free_name { delete(attr_name, h.scratch) }
					return false
				}
				emit_attr_step_error(h, .Not_Allowed, at_tok.lo, "additionalProperties", "", err_owner, alt_site, at_nm, "")
				if at_own { delete(at_nm, h.scratch) }
			}
			if defer_free_name { delete(attr_name, h.scratch) }
			if h.fatal != .None || quiet_only || can_stop_early(h) { return false }
		} else if au.additional > 0 {
			at_nm, at_own, aok := format_at_name(h, attr_name, at_buf[:])
			if !aok {
				if defer_free_name { delete(attr_name, h.scratch) }
				return false
			}
			vok := validate_attr_value(h, &doc, val_tok, au.additional - 1, attr_name, at_nm, owner, err_owner, alt_site, quiet_only)
			if at_own { delete(at_nm, h.scratch) }
			if defer_free_name { delete(attr_name, h.scratch) }
			if h.fatal != .None { return false }
			if !vok {
				all_ok = false
				if quiet_only || can_stop_early(h) { return false }
			}
		} else {
			if defer_free_name { delete(attr_name, h.scratch) }
		}
	}

	if .Required in ar.flags && am.members > 0 && (am.members > 64 || (seen_mask & am.required_mask) != am.required_mask) {
		for req_idx in h.plan.meta[am.block + am.members].required {
			seen := false
			if am.members <= 64 {
				seen = (seen_mask & (u64(1) << uint(req_idx))) != 0
			} else if len(seen_wide) > 0 {
				seen = (seen_wide[req_idx >> 6] & (u64(1) << uint(req_idx & 63))) != 0
			}
			if seen { continue }
			all_ok = false
			if !quiet_only && !h.quiet {
				nm := h.plan.meta[am.block + req_idx].name
				at_nm, at_own, aok := format_at_name(h, nm, at_buf[:])
				if !aok { return false }
				emit_attr_step_error(h, .Missing_Field, at, "required", at_nm, err_owner, alt_site, "", "")
				if at_own { delete(at_nm, h.scratch) }
				if h.fatal != .None || can_stop_early(h) { return false }
			} else {
				return false
			}
		}
	}
	return all_ok
}

// ============================================================================
// Schema-guided XML scalar lexical parsing (XSD whitespace collapse + `+5`, `1`/`0`)
// ============================================================================

@(private = "file")
is_xml_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n'
}

@(private = "file")
trim_xml_ws :: proc "contextless" (s: string) -> string {
	lo, hi := 0, len(s)
	for lo < hi && is_xml_ws(s[lo]) { lo += 1 }
	for hi > lo && is_xml_ws(s[hi - 1]) { hi -= 1 }
	return s[lo:hi]
}

// Parses XML text lexically when `h.is_xml`, `.String not_in l.kinds`, and `l.kinds` expects `.Integer`/`.Number`/`.Bool`.
// Always returns `has_num = true` when `kind == .Number` so `judge_scalar_core` never reads the string token's `spelling`.
@(private, cold)
resolve_xml_scalar :: #force_no_inline proc(
	h: ^Checker,
	l: ^rules.Leaf,
	raw: string,
	buf: []u8,
) -> (
	kind: tape.Kind,
	out_text: string,
	out_owned: bool,
	num_val: spell.Number,
	has_num: bool,
) {
	s := trim_xml_ws(raw)
	if len(s) == 0 { return .String, raw, false, {}, false }

	want_bool := .Bool in l.kinds
	want_num := .Number in l.kinds
	want_int := .Integer in l.kinds

	if want_bool {
		if s == "true" { return .True, s, false, {}, false }
		if s == "false" { return .False, s, false, {}, false }
		if !want_num && !want_int {
			if s == "1" { return .True, s, false, {}, false }
			if s == "0" { return .False, s, false, {}, false }
			return .String, raw, false, {}, false
		}
	}

	if !want_num && !want_int { return .String, raw, false, {}, false }

	// Optional leading `+` or `-` (W3C XSD numeric lexical forms).
	neg := false
	i := 0
	if s[0] == '+' {
		i = 1
	} else if s[0] == '-' {
		neg = true
		i = 1
	}
	if i >= len(s) { return .String, raw, false, {}, false }

	// Pure integer fast path (XSD `xs:integer` lexical space: `[+-]?[0-9]+`).
	if want_int && !want_num {
		for j := i; j < len(s); j += 1 {
			if s[j] < '0' || s[j] > '9' { return .String, raw, false, {}, false }
		}
		// Strip redundant leading zeros (keep one digit).
		d := i
		for d + 1 < len(s) && s[d] == '0' { d += 1 }
		if neg && d == len(s) - 1 && s[d] == '0' { neg = false }
		canon := s[d:]
		if neg {
			if d == i && s[0] == '-' {
				canon = s
			} else {
				need := 1 + len(canon)
				if need <= len(buf) {
					buf[0] = '-'
					copy(buf[1:], canon)
					canon = string(buf[:need])
				} else {
					cp, cerr := make([]u8, need, h.scratch)
					if cerr != nil { h.fatal = .No_Memory; return .String, raw, false, {}, false }
					cp[0] = '-'
					copy(cp[1:], canon)
					canon, out_owned = string(cp), true
				}
			}
		}
		if num, ok := spell.number_strict(transmute([]u8)canon, 0, u64(len(canon))); ok {
			return .Number, canon, out_owned, num, true
		}
		return .Number, canon, out_owned, {kind = .Wide}, true
	}

	// General decimal / float / double lexical form: `[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?`.
	j := i
	int_start := j
	for j < len(s) && s[j] >= '0' && s[j] <= '9' { j += 1 }
	int_digits := j - int_start
	frac_start, frac_end := j, j
	has_dot := false
	if j < len(s) && s[j] == '.' {
		has_dot = true
		j += 1
		frac_start = j
		for j < len(s) && s[j] >= '0' && s[j] <= '9' { j += 1 }
		frac_end = j
	}
	if int_digits == 0 && frac_end == frac_start { return .String, raw, false, {}, false }
	exp_start := j
	if j < len(s) && (s[j] == 'e' || s[j] == 'E') {
		j += 1
		if j < len(s) && (s[j] == '+' || s[j] == '-') { j += 1 }
		ed := j
		for j < len(s) && s[j] >= '0' && s[j] <= '9' { j += 1 }
		if j == ed { return .String, raw, false, {}, false }
	}
	if j != len(s) { return .String, raw, false, {}, false }

	// Fast path: already valid RFC 8259 JSON number text (e.g. "19.99", "-0.5", "42").
	if s[0] != '+' && !(has_dot && (int_digits == 0 || frac_end == frac_start)) && !(int_digits > 1 && s[int_start] == '0') {
		if num, ok := spell.number_strict(transmute([]u8)s, 0, u64(len(s))); ok {
			return .Number, s, false, num, true
		}
		return .Number, s, false, {kind = .Wide}, true
	}

	// Normalize `+`, leading zeros, `.5` -> `0.5`, `5.` -> `5.0` into `buf` (or scratch if huge).
	d := int_start
	for d + 1 < int_start + int_digits && s[d] == '0' { d += 1 }
	int_part := "0" if int_digits == 0 else s[d : int_start + int_digits]
	frac_part := s[frac_start:frac_end]
	exp_part := s[exp_start:]
	need := (1 if neg else 0) + len(int_part) + (1 + max(len(frac_part), 1) if has_dot else 0) + len(exp_part)
	dst := buf
	if need > len(buf) {
		cp, cerr := make([]u8, need, h.scratch)
		if cerr != nil { h.fatal = .No_Memory; return .String, raw, false, {}, false }
		dst, out_owned = cp, true
	}
	w := 0
	if neg { dst[w] = '-'; w += 1 }
	w += copy(dst[w:], int_part)
	if has_dot {
		dst[w] = '.'; w += 1
		if len(frac_part) > 0 {
			w += copy(dst[w:], frac_part)
		} else {
			dst[w] = '0'; w += 1
		}
	}
	w += copy(dst[w:], exp_part)
	canon := string(dst[:w])
	if num, ok := spell.number_strict(transmute([]u8)canon, 0, u64(len(canon))); ok {
		return .Number, canon, out_owned, num, true
	}
	return .Number, canon, out_owned, {kind = .Wide}, true
}

// Cold fallback called only when `eval_scalar_leaf` fails with `.Wrong_Kind` on an XML `.String` token.
// Normalizes the XML scalar text and delegates back to `eval_scalar_leaf` so `judge_scalar_core` keeps one caller.
@(private, cold)
eval_xml_scalar_leaf :: #force_no_inline proc(h: ^Checker, l: ^rules.Leaf, t: tape.Token, orig_fails: rules.Failures) -> rules.Failures {
	if l.kinds & {.Integer, .Number, .Bool} == {} { return orig_fails }
	buf: [128]u8 = ---
	raw_text, owned, ok := token_decoded_scalar(h, t, buf[:])
	if !ok {
		h.fatal = .No_Memory
		return {}
	}
	defer if owned { delete(raw_text, h.scratch) }
	xml_buf: [64]u8 = ---
	kind, text, xml_owned, _, _ := resolve_xml_scalar(h, l, raw_text, xml_buf[:])
	defer if xml_owned { delete(text, h.scratch) }
	if h.fatal != .None { return {} }
	if kind == .String { return orig_fails }
	if kind == .True || kind == .False {
		return eval_scalar_leaf(h, l, {lo = t.lo, kind = kind, role = .Value})
	}
	saved_src := h.src
	h.src = transmute([]u8)text
	defer h.src = saved_src
	return eval_scalar_leaf(h, l, {lo = 0, n = u32(len(text)), kind = .Number, role = .Value, spelling = 0})
}

@(private, cold)
on_key_group_xml :: #force_no_inline proc(h: ^Checker, key_str: string, owned: bool, colon: int, at: u64) -> bool {
	if !h.on_doc {
		if xml_cm_step(h, h.sp - 1, h.frames[h.sp - 1].key_name, at) { return false }
	}
	if colon > 0 || len(h.plan.target_ns) > 0 {
		if !xml_note_key_ns(h, key_str, owned, colon, at, h.frames[h.sp - 1].owner) { return false }
	}
	return true
}

@(private, cold)
on_key_xml_resolve :: #force_no_inline proc(h: ^Checker, m: ^Meta, idx: i32, key_str: string, owned: bool, at: u64, owner: ^Record) -> (new_idx: i32, ok: bool) {
	if h.sp > 0 && .Is_Object in h.frames[h.sp - 1].flags {
		if xml_cm_step(h, h.sp, key_str, at) { return -1, false }
	}
	new_idx = idx
	if idx < 0 {
		if colon := strings.index_byte(key_str, ':'); colon > 0 {
			if lidx := member_find(h.plan, m, key_str[colon + 1:]); lidx >= 0 {
				new_idx = lidx
				if !xml_note_key_ns(h, key_str, owned, colon, at, owner) { return -1, false }
			}
		}
	} else if len(h.plan.target_ns) > 0 {
		if !xml_note_key_ns(h, key_str, owned, -1, at, owner) { return -1, false }
	}
	return new_idx, true
}

@(private, cold)
scalar_passes_record_attrs :: #force_no_inline proc(h: ^Checker, r: ^Record, t: tape.Token) -> bool {
	if !h.xml_active { return true }
	return xml_validate_pending_attrs(h, r, h.plan.attr_blocks[r.meta] - 1, t.lo, 0, is_choice = true, quiet_only = true)
}

@(private, cold)
scalar_passes_record_emit_attrs :: #force_no_inline proc(h: ^Checker, r: ^Record, t: tape.Token) -> bool {
	if !h.xml_active { return true }
	return xml_validate_pending_attrs(h, r, h.plan.attr_blocks[r.meta] - 1, t.lo, 0, is_choice = true)
}

@(private, cold)
eval_held_scalar_xml :: #force_no_inline proc(h: ^Checker, owner: ^Record, t: tape.Token) -> bool {
	nodes := [1]tape.Node{tape.Node(t)}
	doc := tape.Document{src = h.src, nodes = nodes[:], format = h.format, ext = h.xml_ext}
	facts_inline: [16]tape.Fact = ---
	facts_heap: []tape.Fact
	defer if len(facts_heap) > 0 { delete(facts_heap, h.scratch) }
	if h.xml_state != nil && len(h.xml_state.pending_attrs) > 0 {
		pa := h.xml_state.pending_attrs[:]
		dst := facts_inline[:len(pa)] if len(pa) <= len(facts_inline) else nil
		if dst == nil {
			alloc_f, ferr := make([]tape.Fact, len(pa), h.scratch)
			if ferr != nil {
				h.fatal = .No_Memory
				return false
			}
			facts_heap = alloc_f
			dst = alloc_f
		}
		for at_tok, i in pa {
			dst[i] = {lo = at_tok.lo, node = 0, n = at_tok.n, spelling = at_tok.spelling, kind = .Attribute, marks = tape.token_marks(at_tok)}
		}
		doc.facts = dst
		doc.present = {.Attribute}
	}
	return eval_held_node(h, &doc, 0, owner, t.lo)
}

// ============================================================================
// Ordered XML content-model enforcement (Glushkov NFA & O(N) linear sequence)
// ============================================================================

@(private)
xml_cm_top :: #force_inline proc "contextless" (h: ^Checker, depth: int) -> ^Xml_Cm_Frame #no_bounds_check {
	xs := h.xml_state
	if xs == nil || len(xs.cm_stack) == 0 { return nil }
	top := &xs.cm_stack[len(xs.cm_stack) - 1]
	return top if top.depth == depth else nil
}

@(private)
xml_cm_has_at :: #force_inline proc "contextless" (h: ^Checker, depth: int) -> bool {
	return xml_cm_top(h, depth) != nil
}

@(private, cold)
xml_cm_push :: #force_no_inline proc(h: ^Checker, depth: int, cm_idx: i32) -> bool {
	xs := xml_state_ensure(h)
	if xs == nil { return false }
	if _, err := append(&xs.cm_stack, Xml_Cm_Frame{depth = depth, cm_idx = cm_idx, lin_pos = -1}); err != nil {
		h.fatal = .No_Memory
		return false
	}
	return true
}

@(private, cold)
xml_cm_push_ctx :: #force_no_inline proc "contextless" (h: ^Checker, depth: int, cm_idx: i32) -> bool {
	context = h.ctx^
	return xml_cm_push(h, depth, cm_idx)
}

@(private, cold)
xml_cm_mark_doc_checked :: #force_no_inline proc(h: ^Checker, depth: int) {
	if cmf := xml_cm_top(h, depth); cmf != nil {
		cmf.doc_checked = true
	}
}

@(private = "file")
xml_cm_first_req_after :: proc "contextless" (cm: ^rules.Xml_Content_Model, pos: i32) -> string {
	for i := int(pos) + 1; i < len(cm.particles); i += 1 {
		if cm.particles[i].min_occ > 0 { return cm.particles[i].name }
	}
	return ""
}

@(private = "file")
xml_cm_next_linear_expected :: proc "contextless" (cm: ^rules.Xml_Content_Model, f: ^Xml_Cm_Frame) -> string {
	if f.lin_pos >= 0 && f.lin_rep < cm.particles[f.lin_pos].min_occ {
		return cm.particles[f.lin_pos].name
	}
	if req := xml_cm_first_req_after(cm, f.lin_pos); req != "" { return req }
	next := int(f.lin_pos) + 1
	if next < len(cm.particles) { return cm.particles[next].name }
	return ""
}

@(private = "file")
xml_cm_first_mask_name :: proc "contextless" (cm: ^rules.Xml_Content_Model, mask: u64) -> string {
	for m := mask; m != 0; m &= m - 1 {
		idx := intrinsics.count_trailing_zeros(m)
		if !cm.particles[idx].is_any && cm.particles[idx].name != "" {
			return cm.particles[idx].name
		}
	}
	return ""
}

@(private = "file")
xml_cm_advance :: proc "contextless" (cm: ^rules.Xml_Content_Model, f: ^Xml_Cm_Frame, key: string) -> (ok: bool, expected: string) #no_bounds_check {
	if cm.mixed && key == "#text" { return true, "" }
	if cm.linear {
		start := int(f.lin_pos) if f.lin_pos >= 0 else 0
		found := -1
		for i := start; i < len(cm.particles); i += 1 {
			if cm.particles[i].name == key { found = i; break }
		}
		if found < 0 {
			return false, xml_cm_next_linear_expected(cm, f)
		}
		if i32(found) == f.lin_pos {
			if cm.particles[found].max_occ != max(u32) && f.lin_rep >= cm.particles[found].max_occ {
				return false, xml_cm_next_linear_expected(cm, f)
			}
			f.lin_rep += 1
			f.had_child = true
			return true, ""
		}
		if f.lin_pos >= 0 && f.lin_rep < cm.particles[f.lin_pos].min_occ {
			return false, cm.particles[f.lin_pos].name
		}
		if cm.particles[found].prev_req > f.lin_pos {
			return false, xml_cm_first_req_after(cm, f.lin_pos)
		}
		f.lin_pos = i32(found)
		f.lin_rep = 1
		f.had_child = true
		return true, ""
	}

	candidates: u64
	if !f.had_child {
		candidates = cm.first_mask
	} else {
		for m := f.state_mask; m != 0; m &= m - 1 {
			idx := intrinsics.count_trailing_zeros(m)
			candidates |= cm.particles[idx].follow_mask
		}
	}
	matched := u64(0)
	for m := candidates; m != 0; m &= m - 1 {
		idx := intrinsics.count_trailing_zeros(m)
		pt := &cm.particles[idx]
		if pt.is_any || pt.name == key {
			matched |= u64(1) << uint(idx)
		}
	}
	if matched == 0 {
		return false, xml_cm_first_mask_name(cm, candidates)
	}
	f.state_mask = matched
	f.had_child = true
	return true, ""
}

// Steps the active XML content model at container depth `depth` on child element key `raw_key`.
// Returns `stop = true` if validation should terminate early (fatal error or first-error stop).
@(private, cold)
xml_cm_step :: #force_no_inline proc(
	h: ^Checker,
	depth: int,
	raw_key: string,
	at: u64,
	is_doc_raw := false,
	repeats := 1,
) -> bool #no_bounds_check {
	cmf := xml_cm_top(h, depth)
	if cmf == nil || cmf.failed { return false }
	if !is_doc_raw && cmf.doc_checked { return false }

	local_key := raw_key
	if !is_doc_raw && len(h.plan.target_ns) > 0 {
		if colon := strings.index_byte(raw_key, ':'); colon > 0 {
			local_key = raw_key[colon + 1:]
		}
	}
	cm := &h.plan.content_models[cmf.cm_idx]
	for _ in 0 ..< repeats {
		ok, exp := xml_cm_advance(cm, cmf, local_key)
		if ok { continue }
		cmf.failed = true
		cmf.err_at = at
		cmf.err_exp = exp
		cmf.err_kind = .Not_Allowed
		f := &h.frames[depth - 1]
		if .Is_Factored in f.flags {
			return false
		}
		if .Is_Choice not_in f.flags || (h.sink != nil && !h.quiet) {
			err_owner, alt_site := resolve_err_owner(h, f.owner, f.parent_b, .Is_Choice in f.flags)
			emit_or_first(h, .Not_Allowed, at, "sequence", exp, err_owner, alt_site = alt_site)
			cmf.emitted = !h.quiet
		}
		h.failed = true
		return h.fatal != .None || (.Is_Choice not_in f.flags && can_stop_early(h))
	}
	return false
}

// Counts elements in a document `.Array` node (e.g. produced by `apply_xml_arrays`) so non-grouped document
// checks step the content model once per collapsed XML sibling element.
@(private, cold)
xml_cm_doc_array_count :: #force_no_inline proc(doc: ^tape.Document, node: tape.Node_Index) -> int {
	n := doc.nodes[node]
	if n.kind != .Array { return 1 }
	if n.spelling < tape.MAX_CHILDREN { return int(n.spelling) }
	for cc in doc.counts {
		if cc.node == node { return int(cc.count) }
	}
	cnt := 0
	end := min(node + tape.Node_Index(n.n), tape.Node_Index(len(doc.nodes)))
	for c := node + 1; c < end; c = tape.node_after(doc, c) {
		cnt += 1
	}
	return cnt
}

// Steps the remaining `count - 1` occurrences of an already-keyed `.Array` child node in non-grouped `check_document`.
@(private, cold)
xml_cm_step_doc_array_rest :: #force_no_inline proc(h: ^Checker, doc: ^tape.Document, kt: tape.Token, vn: tape.Node_Index) -> bool {
	cnt := xml_cm_doc_array_count(doc, vn)
	if cnt <= 1 { return false }
	ks, owned, ok := doc_token_text(doc, kt, h.scratch)
	if !ok {
		h.fatal = .No_Memory
		return true
	}
	defer if owned { delete(ks, h.scratch) }
	return xml_cm_step(h, h.sp, ks, kt.lo, is_doc_raw = false, repeats = cnt - 1)
}

// Pops and checks acceptance of the XML content model for the closing object frame at `depth` (`h.sp + 1` after pop).
@(private, cold)
xml_cm_close :: #force_no_inline proc(
	h: ^Checker,
	depth: int,
	f: ^Frame,
	emit: bool,
) -> (
	cm_ok: bool,
	cm_emitted: bool,
	err_kind: Error_Kind,
	err_at: u64,
	err_exp: string,
) #no_bounds_check {
	if xml_cm_top(h, depth) == nil { return true, false, {}, 0, "" }
	cmf := pop(&h.xml_state.cm_stack)
	if cmf.failed { return false, cmf.emitted, cmf.err_kind, cmf.err_at, cmf.err_exp }
	cm := &h.plan.content_models[cmf.cm_idx]
	accepted: bool
	if cm.linear {
		accepted = cm.nullable if cmf.lin_pos < 0 else (cmf.lin_rep >= cm.particles[cmf.lin_pos].min_occ && cm.last_req <= cmf.lin_pos)
	} else {
		accepted = cm.nullable if !cmf.had_child else ((cmf.state_mask & cm.accept_mask) != 0)
	}
	if accepted { return true, false, {}, 0, "" }
	exp: string
	if cm.linear {
		exp = xml_cm_next_linear_expected(cm, &cmf)
	} else if !cmf.had_child {
		exp = xml_cm_first_mask_name(cm, cm.first_mask)
	} else {
		follow := u64(0)
		for m := cmf.state_mask; m != 0; m &= m - 1 {
			follow |= cm.particles[intrinsics.count_trailing_zeros(m)].follow_mask
		}
		exp = xml_cm_first_mask_name(cm, follow)
	}
	if emit && (.Is_Choice not_in f.flags || (h.sink != nil && !h.quiet)) {
		err_owner, alt_site := resolve_err_owner(h, f.owner, f.parent_b, .Is_Choice in f.flags)
		emit_or_first(h, .Missing_Field, f.open_at, "sequence", exp, err_owner, alt_site = alt_site)
		return false, !h.quiet, .Missing_Field, f.open_at, exp
	}
	return false, false, .Missing_Field, f.open_at, exp
}

// Single cold XML close hook called from `on_end_cold` only when `.Xml_Check in f.flags`.
// Keeps JSON/YAML/TOML/CBOR `on_end_cold` at zero extra registers and zero extra instructions.
@(private, cold)
on_end_xml_cold :: #force_no_inline proc(h: ^Checker, f: ^Frame, s: hook.Regs) -> (hook.Regs, hook.Action, bool) #no_bounds_check {
	cleanup_frame :: #force_inline proc(h: ^Checker, f: ^Frame) {
		if .Key_Owned in f.flags {
			delete(f.key_name, h.scratch)
			f.flags -= {.Key_Owned}
		}
		if len(f.seen_wide) > 0 {
			delete(f.seen_wide, h.scratch)
			f.seen_wide = nil
		}
		if .Has_Tracker in f.flags { close_tracker(h) }
	}
	xml_clear_pending_attrs(h)
	if .Is_Object not_in f.flags || xml_cm_top(h, h.sp + 1) == nil {
		return s, .Next, false
	}
	is_factored := .Is_Factored in f.flags
	cm_ok, cm_emitted, cm_err_kind, cm_err_at, cm_err_exp := xml_cm_close(h, h.sp + 1, f, !is_factored)
	if h.fatal != .None {
		cleanup_frame(h, f)
		return s, .Stop, true
	}
	if cm_ok { return s, .Next, false }
	if !is_factored {
		h.failed = true
		if .Is_Choice not_in f.flags && can_stop_early(h) {
			cleanup_frame(h, f)
			return s, .Stop, true
		}
		return s, .Next, false
	}
	cleanup_frame(h, f)
	if .Is_Choice in f.flags { h.choice_depth -= 1 }
	h.nf -= 1
	closing_fo := factored_at(h, h.nf)
	inner_cnt := closing_fo.seen_count
	owner, open_at := closing_fo.owner, closing_fo.open_at
	choice_sink_restore_fo(h, closing_fo, closing_fo.saved_quiet)
	h.no_factor, h.failed = closing_fo.saved_no_factor, closing_fo.saved_failed
	factored_cleanup(h, closing_fo)
	if !cm_emitted && (.Is_Choice not_in f.flags || (h.sink != nil && !h.quiet)) {
		err_owner, alt_site := resolve_err_owner(h, owner, f.parent_b, .Is_Choice in f.flags)
		emit_or_first(h, cm_err_kind, cm_err_at, "sequence", cm_err_exp, err_owner, alt_site = alt_site)
		if h.fatal != .None { return s, .Stop, true }
	}
	if .Is_Choice in f.flags && h.nf > 0 {
		outer_fo := factored_at(h, h.nf - 1)
		finish_choice_leaf_counts(h, outer_fo, true, inner_cnt, open_at)
		if settle_choice(h, outer_fo, true) { return s, .Stop, true }
		return {s.a, f.parent_b, s.c}, .Next, true
	}
	h.failed = true
	if can_stop_early(h) { return s, .Stop, true }
	return after_value(h, {s.a, f.parent_b, s.c}), .Next, true
}
