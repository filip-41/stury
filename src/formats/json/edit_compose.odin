package json

import "base:runtime"
import "core:bytes"
import "core:container/handle_map"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// JSON / JSONC / JSON5 edit composer.
// Preserves untargeted bytes, indentation, trailing commas, comments, and neighbour quote/spacing styles.

@(private)
Json_Compose_Cx :: struct {
	ov:                 ^Overlay,
	doc:                ^tape.Document,
	src:                []u8,
	spec:               Spec,
	allows_comments:    bool,
	trailing_comma:     bool,
	has_comment_strips:    bool,
	doc_multiline_checked: bool,
	doc_multiline:         bool,
	doc_layout_checked:    bool,
	doc_compact_empty:     bool,
	opts:                  edit.Options,
	eol:                   string,
	splices:               ^[dynamic]edit.Splice,
	dropped:               tape.Facts,
	allocator:             runtime.Allocator,
}

@(private)
commit_json :: proc(ov: ^Overlay, spec: Spec, opts := edit.Options{}, allocator := context.allocator) -> (edit.Commit_Result, edit.Error) {
	allows_comments := spec != .Json
	extra_clean := ov != nil && ov.base != nil && (allows_comments || (ov.base.present & tape.COMMENTS) == {})
	cx := Json_Compose_Cx {
		ov              = ov,
		doc             = ov.base if ov != nil else nil,
		src             = ov.base.src if ov != nil && ov.base != nil else nil,
		spec            = spec,
		allows_comments = allows_comments,
		trailing_comma  = spec == .Json5,
		opts            = opts,
	}
	tc := edit.Text_Composer {
		target        = as(spec),
		extra_clean   = extra_clean,
		req_root      = .End,
		validate      = json_edit_validate,
		validate_data = &cx,
		fast_emit     = json_fast_emit,
		struct_emit   = json_struct_emit,
		frag_check    = json_frag_check,
		user          = &cx,
	}
	return edit.run_text_commit(ov, &tc, opts, allocator)
}

@(private = "file")
json_fast_emit :: proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, splices: ^[dynamic]edit.Splice, scratch: runtime.Allocator) -> (ok: bool, err: edit.Error) {
	cx := (^Json_Compose_Cx)(user)
	if !cx.allows_comments && (doc.present & tape.COMMENTS) != {} {
		return false, nil
	}
	cx.allocator, cx.splices = scratch, splices
	sorted_bases, has_prev := true, false
	prev_base := tape.Node_Index(0)
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n, _ in handle_map.dynamic_iterate(&it) {
		if n.state == .Replaced && n.has_edits && n.base != tape.NO_NODE && doc.nodes[n.base].role == .Value {
			if has_prev && n.base < prev_base {
				sorted_bases = false
			}
			prev_base, has_prev = n.base, true
			emit_json_replace(cx, n.handle, n) or_return
		}
	}
	if cx.dropped == {} && !json_fast_has_duplicate_key(doc, cx.splices^[:], sorted_bases, scratch) {
		return true, nil
	}
	clear(cx.splices)
	cx.dropped = {}
	cx.has_comment_strips = false
	return false, nil
}

@(private = "file")
json_struct_emit :: proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, eol: string, splices: ^[dynamic]edit.Splice, dropped: ^tape.Facts, scratch: runtime.Allocator) -> edit.Error {
	cx := (^Json_Compose_Cx)(user)
	cx.allocator, cx.splices, cx.eol = scratch, splices, eol
	if !cx.allows_comments && (doc.present & tape.COMMENTS) != {} {
		cx.dropped += doc.present & tape.COMMENTS
		if edit.strip_comments(cx.splices, cx.src, doc.facts, -1, tape.NO_NODE) or_return {
			cx.has_comment_strips = true
		}
	}
	if ov.root != edit.NO_HANDLE {
		compose_json_walk(cx, ov.root) or_return
	}
	dropped^ = cx.dropped
	return nil
}

@(private = "file")
is_simple_json_scalar :: proc "contextless" (frag: []u8) -> bool {
	if len(frag) == 0 {
		return false
	}
	switch frag[0] {
	case '0' ..= '9', '-':
		return tape.is_json_number(frag)
	case 't':
		return string(frag) == "true"
	case 'f':
		return string(frag) == "false"
	case 'n':
		return string(frag) == "null"
	case '"':
		if len(frag) < 2 || frag[len(frag) - 1] != '"' {
			return false
		}
		for b in frag[1 : len(frag) - 1] {
			if b < 0x20 || b >= 0x80 || b == '"' || b == '\\' {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "file")
json_frag_check :: proc(user: rawptr, out: []u8, recs: []edit.Splice_Record, scratch: runtime.Allocator) -> (bool, edit.Error) {
	cx := (^Json_Compose_Cx)(user)
	for rec in recs {
		frag := out[rec.dst_lo:rec.dst_hi]
		if is_simple_json_scalar(frag) {
			continue
		}
		if spell.bom_length(frag) != 0 || bytes.index_byte(frag, '[') >= 0 || bytes.index_byte(frag, '{') >= 0 ||
			(cx.allows_comments && bytes.index(frag, transmute([]u8)string("//")) >= 0) {
			return true, nil
		}
		if verr := validate(frag, cx.spec, {budget = cx.opts.budget}, scratch); verr != nil {
			return false, edit.convert_tape_error(verr)
		}
	}
	return false, nil
}

@(private = "file")
is_eol_at :: proc "contextless" (src: []u8, p: u64, spec: Spec) -> bool {
	if p >= u64(len(src)) {
		return true
	}
	if src[p] == '\n' || src[p] == '\r' {
		return true
	}
	return spec == .Json5 && line_sep5(raw_data(src)[p:], raw_data(src)[len(src):])
}

@(private)
append_block_comment :: proc(b: ^[dynamic]u8, body: string, padded: bool) -> edit.Error {
	if bytes.index(transmute([]u8)body, transmute([]u8)string("*/")) >= 0 {
		return edit.refuse(.Fact_No_Place, "block comment body cannot contain */")
	}
	append(b, "/*") or_return
	if padded && len(body) > 0 {
		append(b, ' ') or_return
	}
	append(b, body) or_return
	if padded && len(body) > 0 {
		append(b, ' ') or_return
	}
	append(b, "*/") or_return
	return nil
}

@(private)
append_comment_line :: proc(b: ^[dynamic]u8, spec: Spec, body: string, padded: bool) -> edit.Error {
	raw := transmute([]u8)body
	if bytes.index_byte(raw, '\n') >= 0 || bytes.index_byte(raw, '\r') >= 0 ||
		(spec == .Json5 && holds_line_separator(raw)) {
		return append_block_comment(b, body, padded)
	}
	append(b, "//") or_return
	if padded && len(body) > 0 {
		append(b, ' ') or_return
	}
	append(b, body) or_return
	return nil
}

@(private = "file")
append_indented_comments :: proc(
	b: ^[dynamic]u8,
	spec: Spec,
	f: edit.Fact_Override,
	indent, extra_indent, eol: string,
	lead_first, trailing_eol: bool,
) -> edit.Error {
	for line, i in f.values {
		if i > 0 && !trailing_eol {
			append(b, eol) or_return
		}
		if i > 0 || lead_first {
			append(b, indent) or_return
			if len(extra_indent) > 0 {
				append(b, extra_indent) or_return
			}
		}
		append_comment_line(b, spec, line, f.padded) or_return
		if trailing_eol {
			append(b, eol) or_return
		}
	}
	return nil
}

@(private)
scan_for_comma :: proc "contextless" (src: []u8, lo, hi: u64, json5: bool) -> i64 {
	for p := lo; p < hi; {
		if src[p] == ',' {
			return i64(p)
		}
		if end, is_c := skip_json_comment(src, p, hi, json5); is_c {
			p = end
		} else {
			p += 1
		}
	}
	return -1
}

@(private = "file")
compose_json_walk :: proc(cx: ^Json_Compose_Cx, root: edit.Handle) -> edit.Error {
	stack := make([dynamic]edit.Handle, 0, 32, cx.allocator) or_return
	defer delete(stack)
	append(&stack, root) or_return
	for len(stack) > 0 {
		h := pop(&stack)
		n, ok := edit.get_node(cx.ov, h)
		if !ok || !n.has_edits {
			continue
		}
		if n.state == .Replaced {
			emit_json_replace(cx, h, n) or_return
			continue
		}
		if n.base != tape.NO_NODE && cx.doc.nodes[n.base].kind == .Object && json_has_edited_duplicate_key(cx, n) {
			c_lo, c_hi, cok := edit.node_byte_span(cx.doc, n.base)
			if !cx.opts.reflow || !cok {
				return edit.refuse(.Layout_Reflow_Needed, "editing a duplicated object key requires reflow", c_lo)
			}
			emit_json_reflow(cx, h, n, n.base, c_lo, c_hi) or_return
			continue
		}
		if len(n.facts) > 0 {
			emit_json_facts(cx, h, n) or_return
		}
		if n.state == .Container_Delta {
			emit_json_container_delta(cx, h, n, &stack) or_return
			continue
		}
		if n.base != tape.NO_NODE {
			push_edited_base_children(cx, h, n.base, &stack) or_return
		}
	}
	return nil
}

@(private)
push_edited_base_children :: proc(cx: ^Json_Compose_Cx, parent_h: edit.Handle, base_container: tape.Node_Index, stack: ^[dynamic]edit.Handle) -> edit.Error {
	node := cx.doc.nodes[base_container]
	if node.kind < .Array {
		return nil
	}
	if cc := tape.child_count(cx.doc, base_container, node); cc > 16 && len(cx.ov.by_base) < cc {
		for _, ch in cx.ov.by_base {
			if cn, ok := edit.get_node(cx.ov, ch); ok && cn.has_edits && cn.parent == parent_h &&
				cn.base != tape.NO_NODE && cx.doc.nodes[cn.base].role == .Value {
				append(stack, ch) or_return
			}
		}
		return nil
	}
	r := edit.base_reader(cx.ov)
	c, p, cerr := tape.children(r, base_container, cx.allocator)
	if cerr != nil {
		return cerr
	}
	defer tape.destroy_children(&c)
	if p != .Found {
		return nil
	}
	for {
		_, vn, np := tape.next_child(r, &c)
		if np != .Found {
			break
		}
		if ch, _, ed := edit.find_edited_child(cx.ov, vn); ed {
			append(stack, ch) or_return
		}
	}
	return nil
}

@(private = "file")
json5_base_style :: proc "contextless" (src: []u8, lo, hi: u64) -> tape.Style {
	if lo >= hi || hi > u64(len(src)) {
		return .None
	}
	if src[lo] == '\'' {
		return .Single
	}
	hp := lo + 1 if (src[lo] == '+' || src[lo] == '-') else lo
	if hp + 1 < hi && src[hp] == '0' && (src[hp + 1] == 'x' || src[hp + 1] == 'X') {
		return .Hex
	}
	return .None
}

@(private = "file")
emit_json_replace :: proc(cx: ^Json_Compose_Cx, h: edit.Handle, n: ^edit.Edit_Node) -> edit.Error {
	if n.base == tape.NO_NODE {
		return nil
	}
	lo, hi, ok := edit.node_byte_span(cx.doc, n.base)
	if !ok {
		return edit.refuse(.Bad_Handle, "cannot locate base node span")
	}
	has_foot := false
	foot_override: edit.Fact_Override
	for f in n.facts {
		if f.kind == .Comment_Foot && !f.deleted && len(f.values) > 0 {
			has_foot, foot_override = true, f
		}
	}
	text: []u8
	if n.val.kind == .Raw {
		raw_bytes := transmute([]u8)n.val.text
		if verr := validate(raw_bytes, cx.spec, {budget = cx.opts.budget}, cx.allocator); verr != nil {
			return edit.convert_tape_error(verr)
		}
		text = raw_bytes
		if has_foot && cx.allows_comments {
			injected, iok := inject_raw_json_foot(cx, text, lo, foot_override) or_return
			if iok {
				text = injected
			} else {
				cx.dropped += {.Comment_Foot}
			}
		}
	} else {
		needs_indent := n.val.kind == .Array || n.val.kind == .Object ||
			(n.val.kind == .Base_Ref && uint(n.val.base_ref) < uint(len(cx.doc.nodes)) && cx.doc.nodes[n.val.base_ref].kind >= .Array) ||
			(has_foot && cx.allows_comments)
		pretty_doc := (has_foot && cx.allows_comments) || json_is_multiline_doc(cx)
		use_indent := needs_indent && pretty_doc
		eol := cx.eol
		if use_indent && len(eol) == 0 {
			eol = edit.detect_eol(cx.src)
			cx.eol = eol
		}
		buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
		style, explicit_style := edit.explicit_style(n)
		if !explicit_style && cx.spec == .Json5 {
			base_st := json5_base_style(cx.src, lo, hi)
			if edit.style_compatible(base_st, n.val, cx.doc.nodes[n.base].kind) {
				style = base_st
			}
		}
		json_spell_value(cx, h, &buf, edit.line_indent(cx.src, lo) if use_indent else "", edit.default_indent_unit(cx.opts) if use_indent else "", eol, style) or_return
		text = buf[:]
	}
	// Drop pre-emitted comment-strip splices inside the replaced span while keeping
	// parent prefix and tail insertions anchored at `lo` or `hi`.
	if cx.has_comment_strips && hi > lo + 1 {
		edit.drop_splices_in_range(cx.splices, lo + 1, hi - 1)
	}
	edit.push_splice(cx.splices, lo, hi, text, n.base, subtree_only = true) or_return
	if len(n.facts) > 0 {
		emit_json_facts(cx, h, n, skip_foot = true, skip_span = {lo, hi}) or_return
		strip_post_root_foot_comments(cx, n, {lo, hi}) or_return
	}
	return nil
}

// Deletes base root `.Comment_Foot` comments sitting at or after `cx.doc.root_close` (outside
// the root container span) whenever root is rewritten with a `.Comment_Foot` override so stale
// trailing post-root comments are not left behind after the closing brace.
@(private)
strip_post_root_foot_comments :: proc(cx: ^Json_Compose_Cx, n: ^edit.Edit_Node, skip_span: edit.Byte_Range, drop_prior := false) -> edit.Error {
	if !cx.allows_comments || n.base != tape.ROOT || cx.doc.root_close == 0 {
		return nil
	}
	has_foot_override := false
	for f in n.facts {
		if f.kind == .Comment_Foot {
			has_foot_override = true
			break
		}
	}
	if !has_foot_override {
		return nil
	}
	if drop_prior {
		first_dlo := max(u64)
		last_dhi := u64(0)
		for bf in tape.facts_of(cx.doc, tape.ROOT) {
			if bf.kind == .Comment_Foot && bf.lo >= cx.doc.root_close {
				dlo, dhi := edit.comment_delete_span(cx.src, bf.lo, bf.lo + u64(bf.n), false)
				if dlo < first_dlo { first_dlo = dlo }
				if dhi > last_dhi { last_dhi = dhi }
			}
		}
		if last_dhi > first_dlo {
			edit.drop_splices_in_range(cx.splices, first_dlo, last_dhi)
		}
	}
	for bf in tape.facts_of(cx.doc, tape.ROOT) {
		if bf.kind == .Comment_Foot && bf.lo >= cx.doc.root_close {
			dlo, dhi := edit.comment_delete_span(cx.src, bf.lo, bf.lo + u64(bf.n), false)
			if !(skip_span.hi > skip_span.lo && dlo >= skip_span.lo && dhi <= skip_span.hi) {
				edit.push_splice(cx.splices, dlo, dhi, base_node = tape.ROOT, full_rewalk = true) or_return
				cx.has_comment_strips = true
			}
		}
	}
	return nil
}

@(private)
json_is_multiline_doc :: proc "contextless" (cx: ^Json_Compose_Cx) -> bool #no_bounds_check {
	if !cx.doc_multiline_checked {
		cx.doc_multiline_checked = true
		hi := len(cx.src)
		for hi > 0 && (cx.src[hi - 1] == '\n' || cx.src[hi - 1] == '\r') {
			hi -= 1
		}
		cx.doc_multiline = bytes.index_byte(cx.src[:hi], '\n') >= 0
	}
	return cx.doc_multiline
}

@(private = "file")
inject_raw_json_foot :: proc(cx: ^Json_Compose_Cx, raw: []u8, base_lo: u64, f: edit.Fact_Override) -> (out: []u8, ok: bool, err: edit.Error) {
	if len(raw) < 2 {
		return nil, false, nil
	}
	close_idx := len(raw) - 1
	for close_idx > 0 && (raw[close_idx] == ' ' || raw[close_idx] == '\t' || raw[close_idx] == '\r' || raw[close_idx] == '\n') {
		close_idx -= 1
	}
	if raw[close_idx] != ']' && raw[close_idx] != '}' {
		return nil, false, nil
	}
	if len(cx.eol) == 0 {
		cx.eol = edit.detect_eol(cx.src)
	}
	eol := cx.eol
	c_indent := edit.line_indent(cx.src, base_lo)
	b := make([dynamic]u8, 0, len(raw) + 32, cx.allocator) or_return
	append(&b, ..raw[:close_idx]) or_return
	if close_idx > 0 && raw[close_idx - 1] != '\n' {
		append(&b, eol) or_return
	}
	append_indented_comments(&b, cx.spec, f, c_indent, edit.default_indent_unit(cx.opts), eol, true, true) or_return
	append(&b, c_indent) or_return
	append(&b, ..raw[close_idx:]) or_return
	return b[:], true, nil
}

@(private)
emit_json_facts :: proc(cx: ^Json_Compose_Cx, h: edit.Handle, n: ^edit.Edit_Node, skip_foot := false, skip_span := edit.Byte_Range{}) -> edit.Error {
	if n.base == tape.NO_NODE {
		return nil
	}
	lo, hi, ok := edit.node_byte_span(cx.doc, n.base)
	if !ok {
		return nil
	}
	head_anchor := lo
	if n.base > 0 && cx.doc.nodes[n.base - 1].role == .Key {
		if klo, _, kok := edit.node_byte_span(cx.doc, n.base - 1); kok {
			head_anchor = klo
		}
	}
	for f in n.facts {
		#partial switch f.kind {
		case .Comment, .Comment_Inline, .Comment_Foot:
			if !cx.allows_comments {
				if !f.deleted {
					cx.dropped += {f.kind}
				}
				continue
			}
			if !(skip_foot && f.kind == .Comment_Foot) {
				emit_json_comment_fact(cx, n.base, f, head_anchor, hi, skip_span) or_return
			}
		case .Style:
			bk := cx.doc.nodes[n.base].kind
			if n.state == .Ancestor && bk < .Array {
				clear_style := f.deleted || f.style == .None
				can_apply := clear_style && cx.spec == .Json5 && json5_base_style(cx.src, lo, hi) != .None
				if !clear_style {
					if cx.spec == .Json5 && ((f.style == .Single && (bk == .String || bk == .Plain)) || (f.style == .Hex && bk == .Number && func_nonneg_int(cx.doc, n.base))) {
						can_apply = true
					} else {
						cx.dropped += {.Style}
					}
				}
				if can_apply {
					buf := make([dynamic]u8, 0, 32, cx.allocator) or_return
					json_spell_value(cx, h, &buf, "", "", cx.eol, .None if clear_style else f.style) or_return
					edit.push_splice(cx.splices, lo, hi, buf[:], n.base, subtree_only = true) or_return
				}
			} else if n.state != .Replaced && !f.deleted && f.style != .None {
				cx.dropped += {.Style}
			}
		case:
			if !f.deleted {
				cx.dropped += {f.kind}
			}
		}
	}
	return nil
}

@(private = "file")
func_nonneg_int :: #force_inline proc "contextless" (doc: ^tape.Document, node: tape.Node_Index) -> bool {
	num, ok := tape.node_number(doc, node)
	return ok && (num.kind == .Uint || (num.kind == .Int && i64(num.bits) >= 0))
}

@(private = "file")
emit_json_comment_fact :: proc(cx: ^Json_Compose_Cx, node: tape.Node_Index, f: edit.Fact_Override, head_anchor, val_hi: u64, skip_span := edit.Byte_Range{}) -> edit.Error {
	existing := edit.collect_base_facts(cx.doc, node, f.kind, cx.allocator) or_return
	defer delete(existing)
	if f.deleted || len(f.values) == 0 {
		for bf in existing {
			lo, hi := edit.comment_delete_span(cx.src, bf.lo, bf.lo + u64(bf.n), f.kind == .Comment_Inline)
			if !(skip_span.hi > skip_span.lo && lo >= skip_span.lo && hi <= skip_span.hi) {
				edit.push_splice(cx.splices, lo, hi, base_node = node, full_rewalk = true) or_return
				cx.has_comment_strips = true
			}
		}
		return nil
	}
	edit.validate_comment_lines(f.values, false) or_return

	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	#partial switch f.kind {
	case .Comment:
		anchor := existing[0].lo if len(existing) > 0 else head_anchor
		fol := edit.first_on_line(cx.src, anchor)
		append_indented_comments(&buf, cx.spec, f, edit.line_indent(cx.src, head_anchor), "", cx.eol, fol, true) or_return
		lo := edit.line_start(cx.src, anchor) if fol else anchor
		hi := lo
		if len(existing) > 0 {
			last := existing[len(existing) - 1]
			hi = edit.next_line(cx.src, last.lo + u64(last.n)) if edit.first_on_line(cx.src, last.lo) else last.lo + u64(last.n)
		}
		edit.push_splice(cx.splices, lo, hi, buf[:], node, full_rewalk = true) or_return
	case .Comment_Inline:
		lo, hi: u64
		has_existing := len(existing) > 0
		if has_existing {
			last := existing[len(existing) - 1]
			lo, hi = existing[0].lo, last.lo + u64(last.n)
		} else {
			q := edit.skip_hws(cx.src, val_hi, u64(len(cx.src)))
			ins_at := q + 1 if (q < u64(len(cx.src)) && cx.src[q] == ',') else val_hi
			lo, hi = ins_at, ins_at
		}
		after := edit.skip_hws(cx.src, hi, u64(len(cx.src)))
		has_following := !is_eol_at(cx.src, after, cx.spec)
		for v, i in f.values {
			if i > 0 || !has_existing {
				append(&buf, ' ') or_return
			}
			if has_following || i + 1 < len(f.values) {
				append_block_comment(&buf, v, f.padded) or_return
			} else {
				append_comment_line(&buf, cx.spec, v, f.padded) or_return
			}
		}
		edit.push_splice(cx.splices, lo, hi, buf[:], node, full_rewalk = true) or_return
	case .Comment_Foot:
		close_at := val_hi - 1 if val_hi > 0 else val_hi
		base_indent := edit.line_indent(cx.src, close_at)
		unit := edit.default_indent_unit(cx.opts)
		if len(existing) > 0 {
			ex_hi := existing[len(existing) - 1].lo + u64(existing[len(existing) - 1].n)
			fol := edit.first_on_line(cx.src, existing[0].lo)
			after := edit.skip_hws(cx.src, ex_hi, u64(len(cx.src)))
			has_following := !is_eol_at(cx.src, after, cx.spec)
			if has_following {
				for v, i in f.values {
					if i > 0 { append(&buf, ' ') or_return }
					append_block_comment(&buf, v, f.padded) or_return
				}
			} else {
				append_indented_comments(&buf, cx.spec, f, base_indent, unit, cx.eol, fol, false) or_return
			}
			lo := edit.line_start(cx.src, existing[0].lo) if (fol && !has_following) else existing[0].lo
			edit.push_splice(cx.splices, lo, ex_hi, buf[:], node, full_rewalk = true) or_return
		} else {
			if !edit.first_on_line(cx.src, close_at) {
				append(&buf, cx.eol) or_return
			}
			append_indented_comments(&buf, cx.spec, f, base_indent, unit, cx.eol, true, true) or_return
			ins_at := edit.line_start(cx.src, close_at) if edit.first_on_line(cx.src, close_at) else close_at
			edit.push_splice(cx.splices, ins_at, ins_at, buf[:], node, full_rewalk = true) or_return
		}
	}
	return nil
}
