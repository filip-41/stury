// XML runtime helpers for `Checker`: XML attribute validation (`rules.Node.attributes`)
// and streaming/document prefixed `targetNamespace` scope tracking.
package check

import "core:strings"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private = "file")
XSI_NAMESPACE :: "http://www.w3.org/2001/XMLSchema-instance"
@(private = "file")
XSD_NAMESPACE :: "http://www.w3.org/2001/XMLSchema"

@(private = "file")
Xml_Id_Ref :: struct {
	id:      string,
	at:      u64,
	rec_idx: i32,
	at_name: string,
	role:    rules.Xml_Id_Role,
}

@(private = "file")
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
Xml_Id_Mark :: struct {
	ids_len:  int,
	refs_len: int,
}

@(private)
Xml_Staged_Frame :: struct {
	sp:   int,
	mark: Xml_Id_Mark,
}

Xml_State :: struct {
	pending_attrs:          [dynamic]tape.Token,
	ns_bindings:            [dynamic]Xml_Ns_Binding,
	cm_stack:               [dynamic]Xml_Cm_Frame,
	ids:                    map[string]struct{},
	id_refs:                [dynamic]Xml_Id_Ref,
	staged_ids:             [dynamic]string,
	staged_refs:            [dynamic]Xml_Id_Ref,
	staged_marks:           [dynamic]Xml_Staged_Frame,
	staged_floor_active:    bool,
	staged_floor:           int,
	saw_xsi:                bool,
	pending_pfx:            string,
	pending_pfx_owned:      bool,
	pending_key_at:         u64,
	pending_key_owner:      ^Record,
	pending_has_pfx:        bool,
	pending_check_def_ns:   bool,
	pending_has_ns:         bool,
	skip_next_attrs:        bool,
	pending_wc_active:      bool,
	pending_wc_cm_idx:      i32,
	pending_wc_depth:       int,
	pending_wc_mask:        u64,
	pending_wc_local:       string,
	pending_wc_local_owned: bool,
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
	xs.ids.allocator = h.scratch
	xs.id_refs.allocator = h.scratch
	xs.staged_ids.allocator = h.scratch
	xs.staged_refs.allocator = h.scratch
	xs.staged_marks.allocator = h.scratch
	h.xml_state = xs
	return xs
}

@(private = "file")
xml_free_id_refs :: proc(h: ^Checker, refs: ^[dynamic]Xml_Id_Ref) {
	for ref in refs^ {
		delete(ref.id, h.scratch)
		if len(ref.at_name) > 0 { delete(ref.at_name, h.scratch) }
	}
	delete(refs^)
}

@(private = "file")
xml_free_id_state :: proc(h: ^Checker, ids: ^map[string]struct{}, refs: ^[dynamic]Xml_Id_Ref) {
	for k in ids^ { delete(k, h.scratch) }
	delete(ids^)
	xml_free_id_refs(h, refs)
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
	xml_free_id_state(h, &xs.ids, &xs.id_refs)
	for k in xs.staged_ids { delete(k, h.scratch) }
	delete(xs.staged_ids)
	xml_free_id_refs(h, &xs.staged_refs)
	delete(xs.staged_marks)
	if xs.pending_pfx_owned { delete(xs.pending_pfx, h.scratch) }
	if xs.pending_wc_local_owned { delete(xs.pending_wc_local, h.scratch) }
	free(xs, h.scratch)
	h.xml_state = nil
}

@(private = "file")
xml_clear_pending_pfx :: proc(h: ^Checker, xs: ^Xml_State) {
	if xs.pending_pfx_owned {
		delete(xs.pending_pfx, h.scratch)
		xs.pending_pfx_owned = false
	}
	if xs.pending_wc_local_owned {
		delete(xs.pending_wc_local, h.scratch)
		xs.pending_wc_local_owned = false
	}
	xs.pending_pfx = ""
	xs.pending_has_pfx = false
	xs.pending_check_def_ns = false
	xs.pending_key_owner = nil
	xs.pending_wc_active = false
	xs.pending_wc_cm_idx = 0
	xs.pending_wc_depth = 0
	xs.pending_wc_mask = 0
	xs.pending_wc_local = ""
}

@(private)
xml_has_pending_wc :: #force_inline proc "contextless" (h: ^Checker) -> bool {
	return h.xml_state != nil && h.xml_state.pending_wc_active
}

@(private)
xml_ns_matches :: proc "contextless" (wc: rules.Xml_Wildcard, ns, target_ns: string) -> bool {
	switch wc.ns_rule {
	case .Any:   return true
	case .Other: return len(ns) > 0 && ns != target_ns
	case .List:
		for allowed in wc.ns_list {
			if allowed == ns { return true }
		}
		return false
	}
	return false
}

@(private)
xml_find_global_rec :: proc "contextless" (decls: []Xml_Global_Rec, local_name: string) -> (i32, bool) {
	for gd in decls {
		if gd.name == local_name { return gd.rec_idx, true }
	}
	return -1, false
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

@(private = "file")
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
@(private = "file")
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
	if !h.on_doc && (h.plan.has_attrs || h.plan.has_nillable || len(h.plan.xml_types) > 0 || h.plan.has_xml_rules) {
		if colon := strings.index_byte(attr_name, ':'); colon > 0 {
			loc := attr_name[colon + 1:]
			if loc == "type" || loc == "nil" {
				if name_owned { delete(attr_name, h.scratch) }
				xs.saw_xsi = true
				h.need_reread = true
				return false
			}
		}
	}
	if name_owned { delete(attr_name, h.scratch) }
	if h.plan.has_attrs || h.plan.has_nillable || len(h.plan.xml_types) > 0 || h.plan.has_xml_rules {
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

// Records a constrained `<xs:any>` wildcard child element to verify once its own `xmlns` attrs arrive.
@(private, cold)
xml_note_pending_wc :: #force_no_inline proc(
	h: ^Checker,
	cm_idx: i32,
	depth: int,
	wc_mask: u64,
	key_str: string,
	owned: bool,
	colon: int,
	at: u64,
	owner: ^Record,
) -> bool {
	xs := xml_state_ensure(h)
	if xs == nil { return false }
	xml_clear_pending_pfx(h, xs)
	local := key_str[colon + 1:] if colon > 0 else key_str
	if owned {
		lcp, lerr := strings.clone(local, h.scratch)
		if lerr != nil { h.fatal = .No_Memory; return false }
		xs.pending_wc_local, xs.pending_wc_local_owned = lcp, true
		if colon > 0 {
			pcp, perr := strings.clone(key_str[:colon], h.scratch)
			if perr != nil { h.fatal = .No_Memory; return false }
			xs.pending_pfx, xs.pending_pfx_owned = pcp, true
			xs.pending_has_pfx = true
		}
	} else {
		xs.pending_wc_local = local
		if colon > 0 {
			xs.pending_pfx = key_str[:colon]
			xs.pending_has_pfx = true
		}
	}
	xs.pending_wc_active = true
	xs.pending_wc_cm_idx = cm_idx
	xs.pending_wc_depth = depth
	xs.pending_wc_mask = wc_mask
	xs.pending_key_at = at
	xs.pending_key_owner = owner
	return true
}

// Verifies a pending `<xs:any>` wildcard child element's namespace and `processContents`, returning an optional
// compiled global-element `Record` to validate the element against (`strict`/`lax`).
@(private, cold)
xml_check_pending_wc :: #force_no_inline proc(h: ^Checker, at: u64) -> (ok: bool, override_rec: ^Record) {
	xs := h.xml_state
	if xs == nil || !xs.pending_wc_active { return true, nil }
	cm_idx := xs.pending_wc_cm_idx
	depth := xs.pending_wc_depth
	mask := xs.pending_wc_mask
	has_pfx := xs.pending_has_pfx
	pfx := xs.pending_pfx
	local := xs.pending_wc_local
	key_at := xs.pending_key_at if xs.pending_key_at > 0 else at
	key_owner := xs.pending_key_owner
	defer xml_clear_pending_pfx(h, xs)

	uri: string
	if has_pfx {
		found: bool
		uri, found = xml_resolve_ns(h, pfx)
		if !found {
			emit_or_first(h, .Not_Allowed, key_at, "any", pfx, key_owner)
			return false, nil
		}
	} else {
		uri, _ = xml_resolve_ns(h, "")
	}

	status, matched_mask, grec, err_exp := xml_match_wc(h, &h.plan.content_models[cm_idx], mask, uri, local)
	if status != .Ns_Mismatch {
		if cmf := xml_cm_top_at(h, depth); cmf != nil { cmf.state_mask = matched_mask }
	}
	if status != .Ok {
		emit_or_first(h, .Not_Allowed, key_at, "any", err_exp, key_owner)
		return false, nil
	}
	return true, &h.plan.records[grec] if grec >= 0 else nil
}

// Verifies grouped repeated wildcard document nodes `vals` in `doc` under `dups = .Group`.
@(private, cold)
xml_check_doc_group_wc :: #force_no_inline proc(h: ^Checker, doc: ^tape.Document, vals: []tape.Node_Index, at: u64) -> bool {
	xs := h.xml_state
	if xs == nil || !xs.pending_wc_active { return true }
	cm_idx := xs.pending_wc_cm_idx
	mask := xs.pending_wc_mask
	local := xs.pending_wc_local
	local_owned := xs.pending_wc_local_owned
	key_at := xs.pending_key_at if xs.pending_key_at > 0 else at
	key_owner := xs.pending_key_owner
	xs.pending_wc_local_owned = false
	xml_clear_pending_pfx(h, xs)
	defer if local_owned { delete(local, h.scratch) }

	cm := &h.plan.content_models[cm_idx]
	all_ok := true
	for v in vals {
		uri, p := tape.namespace(doc, v)
		if p != .Found { uri = "" }
		status, _, grec, err_exp := xml_match_wc(h, cm, mask, uri, local)
		if status != .Ok {
			emit_or_first(h, .Not_Allowed, key_at, "any", err_exp, key_owner)
			all_ok = false
			if h.fatal != .None || can_stop_early(h) { return false }
			continue
		}
		if grec >= 0 && !subcheck_node(h, doc, v, grec, nil, key_owner, h.quiet, merge_ids = !xml_in_speculative_scope(h)) {
			all_ok = false
			if h.fatal != .None || can_stop_early(h) { return false }
		}
	}
	return all_ok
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
	stage_ids := false,
) -> bool {
	mem_rec := &h.plan.records[mem_rec_idx]
	if .Held not_in mem_rec.flags {
		if mem_rec.rule_set == 0 { return true }
		l := &h.plan.leaves[mem_rec.rule_set - 1]
		fails := eval_scalar_leaf(h, l, val_tok)
		if h.fatal != .None { return false }
		ok := fails == {}
		if !ok && .Wrong_Kind in fails && h.is_xml && val_tok.kind == .String {
			fails = eval_xml_scalar_leaf(h, l, val_tok, fails)
			if h.fatal != .None { return false }
			ok = fails == {}
		}
		if ok {
			if h.plan.has_xml_ids {
				if role := rules.leaf_id_role(l); role != .None {
					buf: [128]u8 = ---
					raw_text, owned, dok := token_decoded_scalar(h, val_tok, buf[:])
					if !dok { h.fatal = .No_Memory; return false }
					defer if owned { delete(raw_text, h.scratch) }
					return xml_record_id_token(h, role, raw_text, val_tok.lo, mem_rec_idx, true, attr_name, at_name, err_owner, alt_site, quiet_only, stage_ids, quiet_only)
				}
			}
			return true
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
	mark := xml_staged_mark(h)
	ok := subcheck_node(h, &attr_doc, 0, mem_rec_idx, step[:], owner, quiet = quiet_only || h.quiet, merge_ids = !quiet_only && !stage_ids)
	if quiet_only || !ok || h.fatal != .None {
		xml_staged_rollback(h, mark)
	}
	return ok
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
	stage_ids := !quiet_only && (is_choice || xml_in_speculative_scope(h))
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
			if uri, found := xml_resolve_ns(h, pfx); found && uri == XSI_NAMESPACE {
				loc := attr_name[colon + 1:]
				if !h.on_doc && loc == "nil" {
					nillable := owner != nil && len(h.plan.xml_rec_info) > 0 && h.plan.xml_rec_info[owner.meta].nillable
					if !nillable {
						all_ok = false
						if !quiet_only && !h.quiet {
							at_nm, at_own, aok := format_at_name(h, attr_name, at_buf[:])
							if !aok {
								if defer_free_name { delete(attr_name, h.scratch) }
								return false
							}
							emit_attr_step_error(h, .Not_Allowed, at_tok.lo, "xsi:nil", "nillable", err_owner, alt_site, at_nm, "")
							if at_own { delete(at_nm, h.scratch) }
						}
						if defer_free_name { delete(attr_name, h.scratch) }
						if h.fatal != .None || quiet_only || can_stop_early(h) { return false }
						continue
					}
				}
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
			vok := validate_attr_value(h, &doc, val_tok, am.block + idx, attr_name, at_nm, owner, err_owner, alt_site, quiet_only, stage_ids)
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
			vok := validate_attr_value(h, &doc, val_tok, au.additional - 1, attr_name, at_nm, owner, err_owner, alt_site, quiet_only, stage_ids)
			if at_own { delete(at_nm, h.scratch) }
			if defer_free_name { delete(attr_name, h.scratch) }
			if h.fatal != .None { return false }
			if !vok {
				all_ok = false
				if quiet_only || can_stop_early(h) { return false }
			}
		} else {
			if len(h.plan.attr_wc_blocks) > 0 && h.plan.attr_wc_blocks[attr_rec_idx] > 0 {
				wc := h.plan.attr_wildcards[h.plan.attr_wc_blocks[attr_rec_idx] - 1]
				attr_ns := ""
				local_nm := attr_name
				ns_ok := true
				if colon > 0 {
					uri, found_ns := xml_resolve_ns(h, attr_name[:colon])
					if !found_ns {
						ns_ok = false
					} else {
						attr_ns = uri
						local_nm = attr_name[colon + 1:]
					}
				}
				if !ns_ok || !xml_ns_matches(wc, attr_ns, h.plan.target_ns) {
					all_ok = false
					if !quiet_only && !h.quiet {
						at_nm, at_own, aok := format_at_name(h, attr_name, at_buf[:])
						if !aok {
							if defer_free_name { delete(attr_name, h.scratch) }
							return false
						}
						emit_attr_step_error(h, .Not_Allowed, at_tok.lo, "anyAttribute", attr_ns, err_owner, alt_site, at_nm, "")
						if at_own { delete(at_nm, h.scratch) }
					}
					if defer_free_name { delete(attr_name, h.scratch) }
					if h.fatal != .None || quiet_only || can_stop_early(h) { return false }
					continue
				}
				if wc.process == .Strict || wc.process == .Lax {
					ga_rec := i32(-1)
					found_ga := false
					if attr_ns == h.plan.target_ns {
						ga_rec, found_ga = xml_find_global_rec(h.plan.xml_global_attrs, local_nm)
					}
					if found_ga {
						at_nm, at_own, aok := format_at_name(h, attr_name, at_buf[:])
						if !aok {
							if defer_free_name { delete(attr_name, h.scratch) }
							return false
						}
						vok := validate_attr_value(h, &doc, val_tok, ga_rec, local_nm, at_nm, owner, err_owner, alt_site, quiet_only, stage_ids)
						if at_own { delete(at_nm, h.scratch) }
						if defer_free_name { delete(attr_name, h.scratch) }
						if h.fatal != .None { return false }
						if !vok {
							all_ok = false
							if quiet_only || can_stop_early(h) { return false }
						}
						continue
					} else if wc.process == .Strict {
						all_ok = false
						if !quiet_only && !h.quiet {
							at_nm, at_own, aok := format_at_name(h, attr_name, at_buf[:])
							if !aok {
								if defer_free_name { delete(attr_name, h.scratch) }
								return false
							}
							emit_attr_step_error(h, .Not_Allowed, at_tok.lo, "anyAttribute", local_nm, err_owner, alt_site, at_nm, "")
							if at_own { delete(at_nm, h.scratch) }
						}
						if defer_free_name { delete(attr_name, h.scratch) }
						if h.fatal != .None || quiet_only || can_stop_early(h) { return false }
						continue
					}
				}
			}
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
	new_idx = idx
	colon := strings.index_byte(key_str, ':')
	if idx < 0 && colon > 0 {
		pfx := key_str[:colon]
		// If prefix is already bound on an ancestor to a different namespace, don't bind to a local declared member;
		// allow a wildcard (`xs:any namespace="##other"`) to match it instead.
		ruled_out := false
		if uri, found := xml_resolve_ns(h, pfx); found && uri != h.plan.target_ns {
			ruled_out = true
		}
		if !ruled_out {
			if lidx := member_find(h.plan, m, key_str[colon + 1:]); lidx >= 0 {
				new_idx = lidx
			}
		}
	}
	if h.sp > 0 && .Is_Object in h.frames[h.sp - 1].flags {
		if xml_cm_step(h, h.sp, key_str, at, key_owned = owned, key_owner = owner, is_unknown = new_idx < 0) {
			return -1, false
		}
	}
	if new_idx >= 0 {
		if colon > 0 {
			if !xml_note_key_ns(h, key_str, owned, colon, at, owner) { return -1, false }
		} else if len(h.plan.target_ns) > 0 {
			if !xml_note_key_ns(h, key_str, owned, -1, at, owner) { return -1, false }
		}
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

@(private = "file")
xml_build_1node_doc :: proc(
	h: ^Checker,
	t: tape.Token,
	node_buf: ^[1]tape.Node,
	facts_inline: ^[16]tape.Fact,
	facts_heap: ^[]tape.Fact,
) -> (doc: tape.Document, ok: bool) {
	node_buf[0] = tape.Node(t)
	node_buf[0].role = .Value
	doc = tape.Document{src = h.src, nodes = node_buf[:], format = h.format, ext = h.xml_ext}
	if h.xml_state != nil && len(h.xml_state.pending_attrs) > 0 {
		pa := h.xml_state.pending_attrs[:]
		dst := facts_inline[:len(pa)] if len(pa) <= len(facts_inline^) else nil
		if dst == nil {
			alloc_f, ferr := make([]tape.Fact, len(pa), h.scratch)
			if ferr != nil {
				h.fatal = .No_Memory
				return {}, false
			}
			facts_heap^ = alloc_f
			dst = alloc_f
		}
		for at_tok, i in pa {
			dst[i] = {lo = at_tok.lo, node = 0, n = at_tok.n, spelling = at_tok.spelling, kind = .Attribute, marks = tape.token_marks(at_tok)}
		}
		doc.facts = dst
		doc.present = {.Attribute}
	}
	return doc, true
}

@(private)
xml_staged_mark :: proc "contextless" (h: ^Checker) -> Xml_Id_Mark {
	xs := h.xml_state
	if xs == nil { return {} }
	return {len(xs.staged_ids), len(xs.staged_refs)}
}

@(private)
xml_staged_rollback :: proc(h: ^Checker, mark: Xml_Id_Mark) {
	xs := h.xml_state
	if xs == nil { return }
	if mark.ids_len < len(xs.staged_ids) {
		for k in xs.staged_ids[mark.ids_len:] {
			delete(k, h.scratch)
		}
		resize(&xs.staged_ids, mark.ids_len)
	}
	if mark.refs_len < len(xs.staged_refs) {
		for ref in xs.staged_refs[mark.refs_len:] {
			delete(ref.id, h.scratch)
			if len(ref.at_name) > 0 { delete(ref.at_name, h.scratch) }
		}
		resize(&xs.staged_refs, mark.refs_len)
	}
}

@(private)
xml_staged_commit :: proc(h: ^Checker, mark: Xml_Id_Mark, to_committed: bool) {
	xs := h.xml_state
	if xs == nil || h.fatal != .None { return }
	if !to_committed { return }
	if mark.ids_len < len(xs.staged_ids) {
		for k, idx in xs.staged_ids[mark.ids_len:] {
			if k in xs.ids {
				delete(k, h.scratch)
				continue
			}
			if _, merr := map_insert(&xs.ids, k, struct{}{}); merr != nil {
				for rem in xs.staged_ids[mark.ids_len + idx:] {
					delete(rem, h.scratch)
				}
				resize(&xs.staged_ids, mark.ids_len)
				xml_staged_rollback(h, mark)
				h.fatal = .No_Memory
				return
			}
		}
		resize(&xs.staged_ids, mark.ids_len)
	}
	if mark.refs_len < len(xs.staged_refs) {
		if _, aerr := append(&xs.id_refs, ..xs.staged_refs[mark.refs_len:]); aerr != nil {
			xml_staged_rollback(h, mark)
			h.fatal = .No_Memory
			return
		}
		resize(&xs.staged_refs, mark.refs_len)
	}
}

@(private)
xml_staged_push_sp :: proc(h: ^Checker, sp: int) {
	if !h.xml_active || !h.plan.has_xml_ids { return }
	xs := xml_state_ensure(h)
	if xs == nil { return }
	for len(xs.staged_marks) > 0 && xs.staged_marks[len(xs.staged_marks) - 1].sp >= sp {
		top := pop(&xs.staged_marks)
		xml_staged_rollback(h, top.mark)
	}
	if _, aerr := append(&xs.staged_marks, Xml_Staged_Frame{sp = sp, mark = xml_staged_mark(h)}); aerr != nil {
		h.fatal = .No_Memory
	}
}

@(private)
xml_staged_rollback_to_sp :: proc(h: ^Checker, sp: int) {
	xs := h.xml_state
	if xs == nil { return }
	for len(xs.staged_marks) > 0 && xs.staged_marks[len(xs.staged_marks) - 1].sp >= sp {
		top := pop(&xs.staged_marks)
		xml_staged_rollback(h, top.mark)
	}
}

@(private)
xml_staged_settle_sp :: proc(h: ^Checker, sp: int, passed: bool) {
	xs := h.xml_state
	if xs == nil { return }
	for len(xs.staged_marks) > 0 && xs.staged_marks[len(xs.staged_marks) - 1].sp > sp {
		top := pop(&xs.staged_marks)
		xml_staged_rollback(h, top.mark)
	}
	if len(xs.staged_marks) == 0 || xs.staged_marks[len(xs.staged_marks) - 1].sp != sp { return }
	top := pop(&xs.staged_marks)
	if passed && h.fatal == .None {
		xml_staged_commit(h, top.mark, !xml_in_speculative_scope(h))
	} else {
		xml_staged_rollback(h, top.mark)
	}
}

@(private)
xml_in_speculative_scope :: proc "contextless" (h: ^Checker) -> bool {
	if h.buffering_choice || h.choice_depth > 0 { return true }
	for i in 0 ..< h.nf {
		if !factored_at(h, i).factor.direct_errors { return true }
	}
	return false
}

@(private)
xml_held_floor_enter :: proc(h: ^Checker, mark: Xml_Id_Mark) -> (prev_active: bool, prev_floor: int) {
	if !h.xml_active || !h.plan.has_xml_ids { return false, 0 }
	xs := xml_state_ensure(h)
	if xs == nil { return false, 0 }
	prev_active, prev_floor = xs.staged_floor_active, xs.staged_floor
	xs.staged_floor_active = true
	xs.staged_floor = mark.ids_len
	return
}

@(private)
xml_held_floor_leave :: proc(h: ^Checker, prev_active: bool, prev_floor: int) {
	xs := h.xml_state
	if xs == nil { return }
	xs.staged_floor_active = prev_active
	xs.staged_floor = prev_floor
}

@(private, cold)
eval_held_scalar_xml :: #force_no_inline proc(h: ^Checker, owner: ^Record, t: tape.Token) -> bool {
	node_buf: [1]tape.Node = ---
	facts_inline: [16]tape.Fact = ---
	facts_heap: []tape.Fact
	defer if len(facts_heap) > 0 { delete(facts_heap, h.scratch) }
	doc, ok := xml_build_1node_doc(h, t, &node_buf, &facts_inline, &facts_heap)
	if !ok { return false }
	mark := xml_staged_mark(h)
	prev_fa, prev_f := xml_held_floor_enter(h, mark)
	if h.fatal != .None { return false }
	passed := eval_held_node(h, &doc, 0, owner, t.lo)
	xml_held_floor_leave(h, prev_fa, prev_f)
	if passed && h.fatal == .None {
		xml_staged_commit(h, mark, !xml_in_speculative_scope(h))
	} else {
		xml_staged_rollback(h, mark)
	}
	return passed
}

@(private, cold)
xml_factored_choice_passes :: #force_no_inline proc(h: ^Checker, rec_idx: i32, owner: ^Record, t: tape.Token, emit, commit_ids: bool) -> bool {
	return xml_factored_resolved_passes(h, rec_idx, owner, t, emit, skip_root_xsi = false, commit_ids = commit_ids)
}

@(private, cold)
xml_factored_resolved_passes :: #force_no_inline proc(h: ^Checker, rec_idx: i32, owner: ^Record, t: tape.Token, emit, skip_root_xsi, commit_ids: bool) -> bool {
	node_buf: [1]tape.Node = ---
	facts_inline: [16]tape.Fact = ---
	facts_heap: []tape.Fact
	defer if len(facts_heap) > 0 { delete(facts_heap, h.scratch) }
	doc, ok := xml_build_1node_doc(h, t, &node_buf, &facts_inline, &facts_heap)
	if !ok { return false }
	mark := xml_staged_mark(h)
	merge := commit_ids && !xml_in_speculative_scope(h)
	passed := subcheck_node(h, &doc, 0, rec_idx, nil, owner, quiet = !emit, skip_root_xsi = skip_root_xsi, merge_ids = merge)
	if !passed || h.fatal != .None {
		xml_staged_rollback(h, mark)
	}
	return passed
}

@(private, cold)
xml_record_factored_leaf_id :: #force_no_inline proc(h: ^Checker, role: rules.Xml_Id_Role, t: tape.Token, leaf_idx: i32, commit: bool) -> bool {
	buf: [128]u8 = ---
	raw_text, owned, ok := token_decoded_scalar(h, t, buf[:])
	if !ok {
		h.fatal = .No_Memory
		return false
	}
	defer if owned { delete(raw_text, h.scratch) }
	stage := !commit || xml_in_speculative_scope(h)
	return xml_record_id_token(h, role, raw_text, t.lo, leaf_idx, false, "", "", nil, nil, quiet_only = !commit, stage_ids = stage, no_record = false)
}

@(private = "file")
xml_has_id :: proc(h: ^Checker, id: string) -> bool {
	for cur := h; cur != nil; cur = cur.parent {
		if xs := cur.xml_state; xs != nil {
			if id in xs.ids { return true }
			limit := min(xs.staged_floor, len(xs.staged_ids)) if xs.staged_floor_active else len(xs.staged_ids)
			for sid in xs.staged_ids[:limit] {
				if sid == id { return true }
			}
		}
	}
	return false
}

@(private = "file")
xml_push_id_ref_into :: proc(
	h: ^Checker,
	refs: ^[dynamic]Xml_Id_Ref,
	id: string,
	at: u64,
	rec_idx: i32,
	at_name: string,
	role: rules.Xml_Id_Role,
) -> bool {
	cp_id, err1 := strings.clone(id, h.scratch)
	if err1 != nil {
		h.fatal = .No_Memory
		return false
	}
	cp_at := ""
	if len(at_name) > 0 {
		cloned_at, err2 := strings.clone(at_name, h.scratch)
		if err2 != nil {
			delete(cp_id, h.scratch)
			h.fatal = .No_Memory
			return false
		}
		cp_at = cloned_at
	}
	if _, aerr := append(refs, Xml_Id_Ref{
		id = cp_id, at = at, rec_idx = rec_idx, at_name = cp_at, role = role,
	}); aerr != nil {
		delete(cp_id, h.scratch)
		if len(cp_at) > 0 { delete(cp_at, h.scratch) }
		h.fatal = .No_Memory
		return false
	}
	return true
}

@(private)
xml_record_id_token :: proc(
	h: ^Checker,
	role: rules.Xml_Id_Role,
	raw_text: string,
	at: u64,
	rec_idx: i32,
	is_attr: bool,
	attr_name: string,
	at_name: string,
	err_owner: ^Record,
	alt_site: []tape.Step,
	quiet_only := false,
	stage_ids := false,
	no_record := false,
) -> bool {
	s := strings.trim_space(raw_text)
	if len(s) == 0 { return true }
	xs := xml_state_ensure(h)
	if xs == nil { return false }

	#partial switch role {
	case .Id:
		if xml_has_id(h, s) {
			if !quiet_only && !h.quiet {
				if is_attr {
					emit_attr_step_error(h, .Not_Unique, at, "ID", s, err_owner, alt_site, at_name, attr_name)
				} else {
					emit_or_first(h, .Not_Unique, at, "ID", s, err_owner)
				}
			}
			return false
		}
		if no_record { return true }
		cp, err := strings.clone(s, h.scratch)
		if err != nil {
			h.fatal = .No_Memory
			return false
		}
		if stage_ids {
			if _, aerr := append(&xs.staged_ids, cp); aerr != nil {
				delete(cp, h.scratch)
				h.fatal = .No_Memory
				return false
			}
			return true
		}
		if _, merr := map_insert(&xs.ids, cp, struct{}{}); merr != nil {
			delete(cp, h.scratch)
			h.fatal = .No_Memory
			return false
		}
		return true

	case .Idref:
		if no_record { return true }
		refs := &xs.staged_refs if stage_ids else &xs.id_refs
		return xml_push_id_ref_into(h, refs, s, at, rec_idx, at_name, .Idref)

	case .Idrefs:
		if no_record { return true }
		refs := &xs.staged_refs if stage_ids else &xs.id_refs
		for rest := s; rest != ""; {
			rest = strings.trim_left_space(rest)
			if rest == "" { break }
			sp := strings.index_any(rest, " \t\r\n")
			tok := rest[:sp] if sp >= 0 else rest
			rest = rest[sp + 1:] if sp >= 0 else ""
			if !xml_push_id_ref_into(h, refs, tok, at, rec_idx, at_name, .Idrefs) {
				return false
			}
		}
		return true
	}
	return true
}

@(private)
xml_merge_sub_ids :: proc(dst, src: ^Checker) {
	if src == nil || src.xml_state == nil || dst.fatal != .None { return }
	sxs := src.xml_state
	if len(sxs.ids) == 0 && len(sxs.id_refs) == 0 { return }
	dxs := xml_state_ensure(dst)
	if dxs == nil { return }
	for k in sxs.ids {
		if k in dxs.ids { continue }
		cp, err := strings.clone(k, dst.scratch)
		if err != nil {
			dst.fatal = .No_Memory
			return
		}
		if _, merr := map_insert(&dxs.ids, cp, struct{}{}); merr != nil {
			delete(cp, dst.scratch)
			dst.fatal = .No_Memory
			return
		}
	}
	for ref in sxs.id_refs {
		if !xml_push_id_ref_into(dst, &dxs.id_refs, ref.id, ref.at, ref.rec_idx, ref.at_name, ref.role) {
			return
		}
	}
}

@(private)
xml_stage_sub_ids :: proc(dst, src: ^Checker) {
	if src == nil || src.xml_state == nil || dst.fatal != .None { return }
	sxs := src.xml_state
	if len(sxs.ids) == 0 && len(sxs.id_refs) == 0 { return }
	dxs := xml_state_ensure(dst)
	if dxs == nil { return }
	for k in sxs.ids {
		cp, err := strings.clone(k, dst.scratch)
		if err != nil {
			dst.fatal = .No_Memory
			return
		}
		if _, aerr := append(&dxs.staged_ids, cp); aerr != nil {
			delete(cp, dst.scratch)
			dst.fatal = .No_Memory
			return
		}
	}
	for ref in sxs.id_refs {
		if !xml_push_id_ref_into(dst, &dxs.staged_refs, ref.id, ref.at, ref.rec_idx, ref.at_name, ref.role) {
			return
		}
	}
}

@(private, cold)
xml_check_id_refs :: #force_no_inline proc(h: ^Checker) {
	xs := h.xml_state
	if xs == nil || len(xs.id_refs) == 0 { return }
	for ref in xs.id_refs {
		if ref.id in xs.ids { continue }
		h.failed = true
		if !h.quiet && (h.sink != nil || !h.first_recorded) {
			kw := "IDREF" if ref.role == .Idref else "IDREFS"
			kw_site := h.plan.uses[ref.rec_idx].site if int(ref.rec_idx) >= 0 && int(ref.rec_idx) < len(h.plan.uses) else nil
			target := h.sink
			if len(ref.at_name) > 0 {
				inst := [1]tape.Step{tape.Name(ref.at_name)}
				emit_check_error_steps(h, target, .Foreign_Key, ref.at, kw, ref.id, inst[:], kw_site, false)
			} else {
				emit_check_error_steps(h, target, .Foreign_Key, ref.at, kw, ref.id, nil, kw_site, false)
			}
		}
		if h.fatal != .None || can_stop_early(h) { return }
	}
}

@(private = "file")
xml_find_attr_block :: proc "contextless" (p: ^Plan, rec: ^Record) -> (i32, bool) {
	if len(p.attr_blocks) > 0 && p.attr_blocks[rec.meta] > 0 {
		return p.attr_blocks[rec.meta] - 1, true
	}
	u := &p.uses[rec.meta]
	if u.factor != nil && u.factor.attrs > 0 {
		return u.factor.attrs - 1, true
	}
	return -1, false
}

@(private = "file")
xml_scan_pending_xsi :: proc(
	h: ^Checker,
	doc: ^tape.Document,
) -> (
	has_type: bool,
	type_val: string,
	type_owned: bool,
	type_at: u64,
	has_nil: bool,
	nil_val: string,
	nil_owned: bool,
	nil_at: u64,
	has_other_attr: bool,
	ok: bool,
) {
	xs := h.xml_state
	if xs == nil || len(xs.pending_attrs) == 0 { return false, "", false, 0, false, "", false, 0, false, true }
	for at_tok in xs.pending_attrs {
		fact := tape.Fact{lo = at_tok.lo, n = at_tok.n, spelling = at_tok.spelling, kind = .Attribute, marks = tape.token_marks(at_tok)}
		name_tok, val_tok := tape.attribute(doc, fact)
		attr_name, name_owned, nok := doc_token_text(doc, name_tok, h.scratch)
		if !nok {
			h.fatal = .No_Memory
			return
		}
		if attr_name == "xmlns" || strings.has_prefix(attr_name, "xmlns:") {
			if name_owned { delete(attr_name, h.scratch) }
			continue
		}
		colon := strings.index_byte(attr_name, ':')
		if colon > 0 {
			pfx := attr_name[:colon]
			loc := attr_name[colon + 1:]
			if uri, found := xml_resolve_ns(h, pfx); found && uri == XSI_NAMESPACE {
				if loc == "type" || loc == "nil" {
					v, vowned, vok := doc_token_text(doc, val_tok, h.scratch)
					if name_owned { delete(attr_name, h.scratch) }
					if !vok {
						if type_owned { delete(type_val, h.scratch) }
						if nil_owned { delete(nil_val, h.scratch) }
						h.fatal = .No_Memory
						return
					}
					if loc == "type" {
						if type_owned { delete(type_val, h.scratch) }
						has_type, type_val, type_owned, type_at = true, v, vowned, at_tok.lo
					} else {
						if nil_owned { delete(nil_val, h.scratch) }
						has_nil, nil_val, nil_owned, nil_at = true, v, vowned, at_tok.lo
					}
					continue
				}
				if name_owned { delete(attr_name, h.scratch) }
				continue
			}
		}
		has_other_attr = true
		if name_owned { delete(attr_name, h.scratch) }
	}
	ok = true
	return
}

@(private = "file")
xml_resolve_xsi_type_info :: proc(
	h: ^Checker,
	decl_info: Xml_Rec_Info,
	err_owner: ^Record,
	raw_qname: string,
	at: u64,
	emit := true,
) -> (
	resolved_rec: ^Record,
	ok: bool,
) {
	fail_resolve :: proc(h: ^Checker, emit: bool, at: u64, expected: string, err_owner: ^Record) -> (^Record, bool) {
		if emit { emit_or_first(h, .Not_Allowed, at, "xsi:type", expected, err_owner) }
		return nil, false
	}
	q := strings.trim_space(raw_qname)
	if len(q) == 0 {
		return fail_resolve(h, emit, at, raw_qname, err_owner)
	}
	ns_uri := ""
	local := q
	if colon := strings.index_byte(q, ':'); colon >= 0 {
		pfx := q[:colon]
		local = q[colon + 1:]
		if len(pfx) == 0 || len(local) == 0 || strings.index_byte(local, ':') >= 0 {
			return fail_resolve(h, emit, at, q, err_owner)
		}
		uri, found := xml_resolve_ns(h, pfx)
		if !found {
			return fail_resolve(h, emit, at, q, err_owner)
		}
		ns_uri = uri
	} else {
		if uri, found := xml_resolve_ns(h, ""); found {
			ns_uri = uri
		}
	}

	res_idx := i32(-1)
	if ns_uri == XSD_NAMESPACE {
		for t, i in h.plan.xml_types {
			if t.bt_id > 0 && t.name == local {
				res_idx = i32(i)
				break
			}
		}
	} else if ns_uri == h.plan.target_ns {
		for t, i in h.plan.xml_types {
			if t.bt_id == 0 && t.name == local {
				res_idx = i32(i)
				break
			}
		}
	}
	if res_idx < 0 {
		return fail_resolve(h, emit, at, q, err_owner)
	}

	res_t := &h.plan.xml_types[res_idx]
	if .Abstract in res_t.flags {
		return fail_resolve(h, emit, at, q, err_owner)
	}

	decl_idx := decl_info.declared_type - 1
	decl_bt := decl_info.declared_bt

	if decl_idx < 0 && decl_bt == 0 {
		return fail_resolve(h, emit, at, q, err_owner)
	}

	derived_ok := false
	used_ext := false
	used_res := false
	cur_idx := res_idx
	for steps := 0; cur_idx >= 0 && steps < 128; steps += 1 {
		cur := &h.plan.xml_types[cur_idx]
		if (decl_idx >= 0 && cur_idx == decl_idx) || (decl_bt > 0 && cur.bt_id == decl_bt) {
			derived_ok = true
			break
		}
		if cur.deriv == .Extension { used_ext = true }
		if cur.deriv == .Restriction { used_res = true }
		if cur.base_idx >= 0 {
			base := &h.plan.xml_types[cur.base_idx]
			if cur.deriv == .Extension && .Block_Extension in base.flags { break }
			if cur.deriv == .Restriction && .Block_Restriction in base.flags { break }
			cur_idx = cur.base_idx
			continue
		}
		if decl_bt > 0 && cur.base_builtin == decl_bt {
			derived_ok = true
		}
		break
	}

	if !derived_ok || (used_ext && .Block_Extension in decl_info.flags) || (used_res && .Block_Restriction in decl_info.flags) {
		return fail_resolve(h, emit, at, q, err_owner)
	}
	return &h.plan.records[res_t.rec_idx], true
}

@(private = "file")
xml_resolve_xsi_type :: proc(
	h: ^Checker,
	target_rec: ^Record,
	raw_qname: string,
	at: u64,
) -> (
	resolved_rec: ^Record,
	ok: bool,
) {
	decl_info := h.plan.xml_rec_info[target_rec.meta] if len(h.plan.xml_rec_info) > 0 && int(target_rec.meta) < len(h.plan.xml_rec_info) else Xml_Rec_Info{}
	return xml_resolve_xsi_type_info(h, decl_info, target_rec, raw_qname, at, emit = true)
}

@(private)
xml_needs_xsi_check :: proc "contextless" (h: ^Checker, target_rec: ^Record) -> bool {
	if xs := h.xml_state; xs != nil && len(xs.pending_attrs) > 0 { return true }
	if len(h.plan.xml_rec_info) > 0 && int(target_rec.meta) < len(h.plan.xml_rec_info) && .Abstract in h.plan.xml_rec_info[target_rec.meta].flags { return true }
	return false
}

@(private = "file")
xml_xsi_fail_and_advance :: proc(
	h: ^Checker,
	target_rec: ^Record,
	regs: ^hook.Regs,
	at: u64,
	kw, expected: string,
	kind: Error_Kind,
) -> (
	handled: bool,
	stop_now: bool,
) {
	h.failed = true
	if len(kw) > 0 {
		emit_or_first(h, kind, at, kw, expected, target_rec)
	}
	xml_clear_pending_attrs(h)
	xml_pop_ns(h)
	if h.sp > 0 && .Is_Object not_in h.frames[h.sp - 1].flags { h.frames[h.sp - 1].count += 1 }
	regs^ = after_value(h, regs^)
	return true, h.fatal != .None || can_stop_early(h)
}

// Handles `xsi:type`, `xsi:nil`, and `abstract` element checks on a document element node before normal traversal.
// Returns `handled = true` when this procedure completed (or rejected) validation of `node`.
@(private, cold)
xml_check_node_xsi :: #force_no_inline proc(
	h: ^Checker,
	doc: ^tape.Document,
	node: tape.Node_Index,
	n: tape.Node,
	target_rec: ^Record,
	regs: ^hook.Regs,
) -> (
	handled: bool,
	stop_now: bool,
) {
	if !xml_needs_xsi_check(h, target_rec) { return false, false }

	has_type, type_val, type_owned, type_at, has_nil, nil_val, nil_owned, nil_at, _, scan_ok := xml_scan_pending_xsi(h, doc)
	defer {
		if type_owned { delete(type_val, h.scratch) }
		if nil_owned { delete(nil_val, h.scratch) }
	}
	if !scan_ok { return false, true }

	decl_info := h.plan.xml_rec_info[target_rec.meta] if len(h.plan.xml_rec_info) > 0 && int(target_rec.meta) < len(h.plan.xml_rec_info) else Xml_Rec_Info{}

	if !has_type && .Abstract in decl_info.flags {
		return xml_xsi_fail_and_advance(h, target_rec, regs, n.lo, "xsi:type", "abstract", .Not_Allowed)
	}

	resolved_rec := target_rec
	if has_type {
		rrec, tok := xml_resolve_xsi_type(h, target_rec, type_val, type_at)
		if !tok {
			return xml_xsi_fail_and_advance(h, target_rec, regs, 0, "", "", .Not_Allowed)
		}
		resolved_rec = rrec
	}

	if has_nil {
		if !decl_info.nillable {
			return xml_xsi_fail_and_advance(h, target_rec, regs, nil_at, "xsi:nil", "nillable", .Not_Allowed)
		}
		nv := strings.trim_space(nil_val)
		if nv != "true" && nv != "1" && nv != "false" && nv != "0" {
			return xml_xsi_fail_and_advance(h, target_rec, regs, nil_at, "xsi:nil", "boolean", .Wrong_Kind)
		}
		is_nilled := nv == "true" || nv == "1"
		if is_nilled {
			if n.kind != .Null {
				return xml_xsi_fail_and_advance(h, target_rec, regs, n.lo, "xsi:nil", "null", .Wrong_Kind)
			}
			if resolved_rec.meta != target_rec.meta {
				if !xml_check_pending_ns(h, n.lo) {
					return xml_xsi_fail_and_advance(h, target_rec, regs, 0, "", "", .Not_Allowed)
				}
				if h.sp > 0 && .Is_Object not_in h.frames[h.sp - 1].flags { h.frames[h.sp - 1].count += 1 }
				if attr_blk, has_ab := xml_find_attr_block(h.plan, resolved_rec); has_ab {
					if !xml_validate_pending_attrs(h, resolved_rec, attr_blk, n.lo, 0) {
						h.failed = true
					}
				}
				xml_clear_pending_attrs(h)
				xml_pop_ns(h)
				regs^ = after_value(h, regs^)
				return true, h.fatal != .None || (h.failed && can_stop_early(h))
			}
			return false, false
		}
	}

	if has_type && resolved_rec.meta != target_rec.meta {
		if !xml_check_pending_ns(h, n.lo) {
			return xml_xsi_fail_and_advance(h, target_rec, regs, 0, "", "", .Not_Allowed)
		}
		if h.sp > 0 && .Is_Object not_in h.frames[h.sp - 1].flags { h.frames[h.sp - 1].count += 1 }
		sub_ok := subcheck_node(h, doc, node, i32(resolved_rec.meta), nil, target_rec, h.quiet, skip_root_xsi = true, merge_ids = !xml_in_speculative_scope(h))
		xml_clear_pending_attrs(h)
		xml_pop_ns(h)
		if !sub_ok { h.failed = true }
		regs^ = after_value(h, regs^)
		return true, h.fatal != .None || (h.failed && can_stop_early(h))
	}

	return false, false
}

@(private)
xml_has_pending_xsi :: proc(h: ^Checker, doc: ^tape.Document) -> bool {
	xs := h.xml_state
	if xs == nil || len(xs.pending_attrs) == 0 { return false }
	for at_tok in xs.pending_attrs {
		fact := tape.Fact{lo = at_tok.lo, n = at_tok.n, spelling = at_tok.spelling, kind = .Attribute, marks = tape.token_marks(at_tok)}
		name_tok, _ := tape.attribute(doc, fact)
		attr_name, name_owned, nok := doc_token_text(doc, name_tok, h.scratch)
		if !nok {
			h.fatal = .No_Memory
			return true
		}
		colon := strings.index_byte(attr_name, ':')
		matched := false
		if colon > 0 {
			loc := attr_name[colon + 1:]
			if loc == "type" || loc == "nil" {
				if uri, found := xml_resolve_ns(h, attr_name[:colon]); found && uri == XSI_NAMESPACE {
					matched = true
				}
			}
		}
		if name_owned { delete(attr_name, h.scratch) }
		if matched { return true }
	}
	return false
}

@(private, cold)
xml_preflight_factored_leaf :: #force_no_inline proc(
	h: ^Checker,
	leaf_id: i32,
	owner: ^Record,
	t: tape.Token,
) -> (
	handled: bool,
	resolved_rec_idx: i32,
	fails: rules.Failures,
) {
	resolved_rec_idx = -1
	xinfo := h.plan.xml_leaf_info[leaf_id - 1] if leaf_id > 0 && int(leaf_id - 1) < len(h.plan.xml_leaf_info) else Xml_Rec_Info{}
	xs := h.xml_state
	has_attrs := xs != nil && len(xs.pending_attrs) > 0
	if !has_attrs && .Abstract not_in xinfo.flags { return false, -1, {} }

	node_buf: [1]tape.Node = ---
	facts_inline: [16]tape.Fact = ---
	facts_heap: []tape.Fact
	defer if len(facts_heap) > 0 { delete(facts_heap, h.scratch) }
	doc, dok := xml_build_1node_doc(h, t, &node_buf, &facts_inline, &facts_heap)
	if !dok { return true, -1, {.No_Memory} }

	has_type, type_val, type_owned, type_at, has_nil, nil_val, nil_owned, _, has_other_attr, scan_ok := xml_scan_pending_xsi(h, &doc)
	defer {
		if type_owned { delete(type_val, h.scratch) }
		if nil_owned { delete(nil_val, h.scratch) }
	}
	if !scan_ok { return true, -1, {.No_Memory} }

	if !has_type && .Abstract in xinfo.flags {
		return true, -1, {.Not_Allowed}
	}

	resolved_rec: ^Record
	if has_type {
		rrec, tok := xml_resolve_xsi_type_info(h, xinfo, owner, type_val, type_at, emit = false)
		if !tok { return true, -1, {.Not_Allowed} }
		resolved_rec = rrec
	}

	if has_nil {
		if !xinfo.nillable { return true, -1, {.Not_Allowed} }
		nv := strings.trim_space(nil_val)
		if nv != "true" && nv != "1" && nv != "false" && nv != "0" {
			return true, -1, {.Wrong_Kind}
		}
		if nv == "true" || nv == "1" {
			if t.kind != .Null { return true, -1, {.Wrong_Kind} }
			if resolved_rec != nil {
				if attr_blk, has_ab := xml_find_attr_block(h.plan, resolved_rec); has_ab {
					if !xml_validate_pending_attrs(h, resolved_rec, attr_blk, t.lo, 0, is_choice = true, quiet_only = true) {
						return true, -1, {.Not_Allowed}
					}
				} else if has_other_attr && h.plan.has_attrs {
					return true, -1, {.Not_A_Member}
				}
			} else if has_other_attr && h.plan.has_attrs && .Any_Type not_in xinfo.flags {
				return true, -1, {.Not_A_Member}
			}
			return true, -1, {}
		}
	}

	if has_type {
		return true, i32(resolved_rec.meta), {}
	}
	if has_other_attr && h.plan.has_attrs && .Any_Type not_in xinfo.flags {
		return true, -1, {.Not_A_Member}
	}
	return false, -1, {}
}
