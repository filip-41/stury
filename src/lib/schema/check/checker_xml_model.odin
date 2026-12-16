// Cold XML-only scalar lexical parser (XSD whitespace collapse + `+5`, `1`/`0`) and ordered content-model engine.
package check

import "base:intrinsics"
import "core:strings"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

// Schema-guided XML scalar lexical parsing (XSD whitespace collapse, `+5`, `1`/`0`).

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
@(private = "file", cold)
resolve_xml_scalar :: #force_no_inline proc(
	h: ^Checker,
	l: ^rules.Leaf,
	raw: string,
	buf: []u8,
) -> (
	kind: tape.Kind,
	out_text: string,
	out_owned: bool,
) {
	s := trim_xml_ws(raw)
	if len(s) == 0 { return .String, raw, false }

	want_bool := .Bool in l.kinds
	want_num := .Number in l.kinds
	want_int := .Integer in l.kinds

	if want_bool {
		if s == "true" { return .True, s, false }
		if s == "false" { return .False, s, false }
		if !want_num && !want_int {
			if s == "1" { return .True, s, false }
			if s == "0" { return .False, s, false }
			return .String, raw, false
		}
	}

	if !want_num && !want_int { return .String, raw, false }

	// Optional leading `+` or `-` (W3C XSD numeric lexical forms).
	neg := false
	i := 0
	if s[0] == '+' {
		i = 1
	} else if s[0] == '-' {
		neg = true
		i = 1
	}
	if i >= len(s) { return .String, raw, false }

	// Pure integer fast path (XSD `xs:integer` lexical space: `[+-]?[0-9]+`).
	if want_int && !want_num {
		for j := i; j < len(s); j += 1 {
			if s[j] < '0' || s[j] > '9' { return .String, raw, false }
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
					if cerr != nil { h.fatal = .No_Memory; return .String, raw, false }
					cp[0] = '-'
					copy(cp[1:], canon)
					canon, out_owned = string(cp), true
				}
			}
		}
		return .Number, canon, out_owned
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
	if int_digits == 0 && frac_end == frac_start { return .String, raw, false }
	exp_start := j
	if .Xsd_Decimal not_in l.flags && j < len(s) && (s[j] == 'e' || s[j] == 'E') {
		j += 1
		if j < len(s) && (s[j] == '+' || s[j] == '-') { j += 1 }
		ed := j
		for j < len(s) && s[j] >= '0' && s[j] <= '9' { j += 1 }
		if j == ed { return .String, raw, false }
	}
	if j != len(s) { return .String, raw, false }

	// Fast path: already valid RFC 8259 JSON number text (e.g. "19.99", "-0.5", "42").
	if s[0] != '+' && !(has_dot && (int_digits == 0 || frac_end == frac_start)) && !(int_digits > 1 && s[int_start] == '0') {
		return .Number, s, false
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
		if cerr != nil { h.fatal = .No_Memory; return .String, raw, false }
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
	return .Number, string(dst[:w]), out_owned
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
	kind, text, xml_owned := resolve_xml_scalar(h, l, raw_text, xml_buf[:])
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

// Ordered XML content-model enforcement (Glushkov NFA and linear sequence).

@(private = "file")
xml_cm_top :: #force_inline proc "contextless" (h: ^Checker, depth: int) -> ^Xml_Cm_Frame #no_bounds_check {
	xs := h.xml_state
	if xs == nil || len(xs.cm_stack) == 0 { return nil }
	top := &xs.cm_stack[len(xs.cm_stack) - 1]
	return top if top.depth == depth else nil
}

@(private)
xml_cm_top_at :: #force_inline proc "contextless" (h: ^Checker, depth: int) -> ^Xml_Cm_Frame #no_bounds_check {
	return xml_cm_top(h, depth)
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
xml_cm_advance :: proc "contextless" (cm: ^rules.Xml_Content_Model, f: ^Xml_Cm_Frame, key: string, prefer_any := false) -> (ok: bool, expected: string, any_mask: u64) #no_bounds_check {
	if cm.mixed && key == "#text" { return true, "", 0 }
	if cm.linear {
		start := int(f.lin_pos) if f.lin_pos >= 0 else 0
		found := -1
		for i := start; i < len(cm.particles); i += 1 {
			if cm.particles[i].name == key { found = i; break }
		}
		if found < 0 {
			return false, xml_cm_next_linear_expected(cm, f), 0
		}
		if i32(found) == f.lin_pos {
			if cm.particles[found].max_occ != max(u32) && f.lin_rep >= cm.particles[found].max_occ {
				return false, xml_cm_next_linear_expected(cm, f), 0
			}
			f.lin_rep += 1
			f.had_child = true
			return true, "", 0
		}
		if f.lin_pos >= 0 && f.lin_rep < cm.particles[f.lin_pos].min_occ {
			return false, cm.particles[f.lin_pos].name, 0
		}
		if cm.particles[found].prev_req > f.lin_pos {
			return false, xml_cm_first_req_after(cm, f.lin_pos), 0
		}
		f.lin_pos = i32(found)
		f.lin_rep = 1
		f.had_child = true
		return true, "", 0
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
	named_matched := u64(0)
	any_matched := u64(0)
	for m := candidates; m != 0; m &= m - 1 {
		idx := intrinsics.count_trailing_zeros(m)
		pt := &cm.particles[idx]
		if pt.is_any {
			any_matched |= u64(1) << uint(idx)
		} else if !prefer_any && pt.name == key {
			named_matched |= u64(1) << uint(idx)
		}
	}
	if named_matched != 0 {
		f.state_mask = named_matched
		f.had_child = true
		return true, "", 0
	}
	if any_matched != 0 {
		f.state_mask = any_matched
		f.had_child = true
		return true, "", any_matched
	}
	return false, xml_cm_first_mask_name(cm, candidates), 0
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
	key_owned := false,
	key_owner: ^Record = nil,
	is_unknown := false,
	doc: ^tape.Document = nil,
	doc_node: tape.Node_Index = tape.NO_NODE,
) -> bool #no_bounds_check {
	cmf := xml_cm_top(h, depth)
	if cmf == nil || cmf.failed { return false }
	if !is_doc_raw && cmf.doc_checked { return false }

	colon := strings.index_byte(raw_key, ':')
	local_key := raw_key
	if colon > 0 && (!is_doc_raw && (len(h.plan.target_ns) > 0 || is_unknown) || is_doc_raw) {
		local_key = raw_key[colon + 1:]
	}
	cm := &h.plan.content_models[cmf.cm_idx]
	last_any := u64(0)
	for _ in 0 ..< repeats {
		ok, exp, any_mask := xml_cm_advance(cm, cmf, local_key, prefer_any = is_unknown)
		if ok {
			last_any = any_mask
			continue
		}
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
	if last_any != 0 {
		constrained := false
		for m := last_any; m != 0; m &= m - 1 {
			pt := &cm.particles[intrinsics.count_trailing_zeros(m)]
			if pt.wildcard.ns_rule != .Any || pt.wildcard.process != .Skip {
				constrained = true
				break
			}
		}
		if constrained {
			if is_doc_raw && doc != nil && doc_node != tape.NO_NODE {
				return xml_check_doc_wc_node(h, doc, doc_node, depth, cm, cmf, last_any, local_key, at)
			}
			if !is_doc_raw {
				if !xml_note_pending_wc(h, cmf.cm_idx, depth, last_any, raw_key, key_owned, colon, at, key_owner) {
					return true
				}
			}
		}
	}
	return false
}

@(private)
Xml_Wc_Status :: enum u8 { Ok, Ns_Mismatch, Strict_Missing }

// Matches wildcard particles in `mask` against `uri` and resolves `processContents` (`Skip`/`Lax`/`Strict`).
@(private)
xml_match_wc :: proc "contextless" (
	h: ^Checker,
	cm: ^rules.Xml_Content_Model,
	mask: u64,
	uri, local: string,
) -> (
	status: Xml_Wc_Status,
	matched_mask: u64,
	grec: i32,
	err_exp: string,
) #no_bounds_check {
	matched_wc: rules.Xml_Wildcard
	found_wc := false
	for m := mask; m != 0; m &= m - 1 {
		idx := intrinsics.count_trailing_zeros(m)
		pt := &cm.particles[idx]
		if pt.is_any && xml_ns_matches(pt.wildcard, uri, h.plan.target_ns) {
			matched_mask |= u64(1) << uint(idx)
			if !found_wc {
				matched_wc = pt.wildcard
				found_wc = true
			}
		}
	}
	if !found_wc { return .Ns_Mismatch, 0, -1, uri }
	if matched_wc.process == .Skip { return .Ok, matched_mask, -1, "" }
	if uri == h.plan.target_ns {
		if r, found_g := xml_find_global_rec(h.plan.xml_global_elems, local); found_g {
			return .Ok, matched_mask, r, ""
		}
	}
	if matched_wc.process == .Strict { return .Strict_Missing, matched_mask, -1, local }
	return .Ok, matched_mask, -1, ""
}

// Validates a constrained `<xs:any>` wildcard child element during `.Group` document pre-scan (`build_group_buckets`).
@(private = "file", cold)
xml_check_doc_wc_node :: #force_no_inline proc(
	h: ^Checker,
	doc: ^tape.Document,
	node: tape.Node_Index,
	depth: int,
	cm: ^rules.Xml_Content_Model,
	cmf: ^Xml_Cm_Frame,
	wc_mask: u64,
	local_key: string,
	at: u64,
) -> bool {
	uri, p := tape.namespace(doc, node)
	if p != .Found { uri = "" }
	status, matched_mask, grec, err_exp := xml_match_wc(h, cm, wc_mask, uri, local_key)
	if status != .Ns_Mismatch { cmf.state_mask = matched_mask }
	f := &h.frames[depth - 1]
	err_owner, alt_site := resolve_err_owner(h, f.owner, f.parent_b, .Is_Choice in f.flags)
	if status != .Ok {
		if .Is_Choice not_in f.flags || (h.sink != nil && !h.quiet) {
			emit_or_first(h, .Not_Allowed, at, "any", err_exp, err_owner, alt_site = alt_site)
		}
		h.failed = true
		return h.fatal != .None || (.Is_Choice not_in f.flags && can_stop_early(h))
	}
	if grec >= 0 && !subcheck_node(h, doc, node, grec, nil, err_owner, h.quiet, merge_ids = !xml_in_speculative_scope(h)) {
		h.failed = true
		return h.fatal != .None || (.Is_Choice not_in f.flags && can_stop_early(h))
	}
	return h.fatal != .None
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
@(private = "file", cold)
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
		if h.plan.has_xml_ids { xml_staged_rollback_to_sp(h, h.sp) }
		cleanup_frame(h, f)
		return s, .Stop, true
	}
	if cm_ok { return s, .Next, false }
	if !is_factored {
		h.failed = true
		if .Is_Choice not_in f.flags && can_stop_early(h) {
			if h.plan.has_xml_ids { xml_staged_rollback_to_sp(h, h.sp) }
			cleanup_frame(h, f)
			return s, .Stop, true
		}
		return s, .Next, false
	}
	if h.plan.has_xml_ids { xml_staged_rollback_to_sp(h, h.sp) }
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
