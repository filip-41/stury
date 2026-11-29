package json

import "base:runtime"
import "core:bytes"
import "core:container/handle_map"
import "core:slice"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// JSON / JSONC / JSON5 edit composer.
// Preserves untargeted bytes, indentation, trailing commas, comments, and neighbour quote/spacing styles.

@(private = "file")
Json_Compose_Cx :: struct {
	ov:              ^Overlay,
	doc:             ^tape.Document,
	src:             []u8,
	spec:            Spec,
	allows_comments: bool,
	trailing_comma:  bool,
	opts:            Edit_Options,
	eol:             string,
	splices:         ^[dynamic]edit.Splice,
	dropped:         tape.Facts,
	allocator:       runtime.Allocator,
}

@(private)
commit_json :: proc(ov: ^Overlay, spec: Spec, opts := Edit_Options{}, allocator := context.allocator) -> (Commit_Result, Edit_Error) {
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
		validate_data = &cx.spec,
		fast_emit     = json_fast_emit,
		struct_emit   = json_struct_emit,
		frag_check    = json_frag_check,
		user          = &cx,
	}
	return edit.run_text_commit(ov, &tc, opts, allocator)
}

@(private = "file")
json_fast_emit :: proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, splices: ^[dynamic]edit.Splice, scratch: runtime.Allocator) -> (ok: bool, err: Edit_Error) {
	cx := (^Json_Compose_Cx)(user)
	if !cx.allows_comments && (doc.present & tape.COMMENTS) != {} {
		return false, nil
	}
	cx.allocator, cx.splices = scratch, splices
	sorted_bases, has_prev := true, false
	prev_base := tape.Node_Index(0)
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n in edit.dynamic_iter_next(&it) {
		if n.state == .Replaced && n.has_edits && n.base != tape.NO_NODE && doc.nodes[n.base].role == .Value {
			if has_prev && n.base < prev_base {
				sorted_bases = false
			}
			prev_base, has_prev = n.base, true
			emit_json_replace(cx, n.handle, n) or_return
		}
	}
	if !json_fast_has_duplicate_key(doc, cx.splices^[:], sorted_bases, scratch) {
		return true, nil
	}
	clear(cx.splices)
	return false, nil
}

@(private = "file")
json_struct_emit :: proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, eol: string, splices: ^[dynamic]edit.Splice, dropped: ^tape.Facts, scratch: runtime.Allocator) -> Edit_Error {
	cx := (^Json_Compose_Cx)(user)
	cx.allocator, cx.splices, cx.eol = scratch, splices, eol
	if !cx.allows_comments && (doc.present & tape.COMMENTS) != {} {
		cx.dropped += doc.present & tape.COMMENTS
		for f in doc.facts {
			if f.kind in tape.COMMENTS {
				lo, hi := edit.comment_delete_span(cx.src, f.lo, f.lo + u64(f.n), !edit.first_on_line(cx.src, f.lo))
				edit.push_splice(cx.splices, lo, hi, base_node = f.node, full_rewalk = true) or_return
			}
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
		_, ok := spell.number_strict(frag, 0, u64(len(frag)))
		return ok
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
json_frag_check :: proc(user: rawptr, out: []u8, recs: []edit.Splice_Record, scratch: runtime.Allocator) -> (bool, Edit_Error) {
	cx := (^Json_Compose_Cx)(user)
	for rec in recs {
		if !rec.subtree_only || rec.full_rewalk {
			return true, nil
		}
		frag := out[rec.dst_lo:rec.dst_hi]
		if is_simple_json_scalar(frag) {
			continue
		}
		if spell.bom_length(frag) != 0 || bytes.index_byte(frag, '[') >= 0 || bytes.index_byte(frag, '{') >= 0 ||
			(cx.allows_comments && bytes.index(frag, transmute([]u8)string("//")) >= 0) {
			return true, nil
		}
		if verr := validate(frag, cx.spec, {}, scratch); verr != nil {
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
	return spec == .Json5 && is_line_separator(src[p:])
}

@(private = "file")
append_block_comment :: proc(b: ^[dynamic]u8, body: string, padded: bool, node: tape.Node_Index = tape.NO_NODE) -> Edit_Error {
	if bytes.index(transmute([]u8)body, transmute([]u8)string("*/")) >= 0 {
		return edit.refuse(.Fact_No_Place, "block comment body cannot contain */", node)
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

@(private = "file")
append_comment_line :: proc(b: ^[dynamic]u8, spec: Spec, body: string, padded: bool, node: tape.Node_Index = tape.NO_NODE) -> Edit_Error {
	raw := transmute([]u8)body
	if bytes.index_byte(raw, '\n') >= 0 || bytes.index_byte(raw, '\r') >= 0 ||
		(spec == .Json5 && holds_line_separator(raw)) {
		return append_block_comment(b, body, padded, node)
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
	node: tape.Node_Index = tape.NO_NODE,
) -> Edit_Error {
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
		append_comment_line(b, spec, line, f.padded, node) or_return
		if trailing_eol {
			append(b, eol) or_return
		}
	}
	return nil
}

@(private = "file")
skip_json_comment :: proc "contextless" (src: []u8, p, hi: u64) -> (end: u64, ok: bool) {
	if p + 1 >= hi || src[p] != '/' {
		return p, false
	}
	if src[p + 1] == '/' {
		q := p + 2
		for q < hi && src[q] != '\n' && src[q] != '\r' {
			q += 1
		}
		return q, true
	}
	if src[p + 1] == '*' {
		q := p + 2
		for q + 1 < hi && !(src[q] == '*' && src[q + 1] == '/') {
			q += 1
		}
		return min(q + 2, hi), true
	}
	return p, false
}

@(private = "file")
scan_for_comma :: proc "contextless" (src: []u8, lo, hi: u64) -> i64 {
	for p := lo; p < hi; {
		if src[p] == ',' {
			return i64(p)
		}
		if end, is_c := skip_json_comment(src, p, hi); is_c {
			p = end
		} else {
			p += 1
		}
	}
	return -1
}

@(private = "file")
compose_json_walk :: proc(cx: ^Json_Compose_Cx, root: Handle) -> Edit_Error {
	stack := make([dynamic]Handle, 0, 32, cx.allocator) or_return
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
				return edit.refuse(.Layout_Reflow_Needed, "editing a duplicated object key requires reflow", n.base, c_lo)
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

@(private = "file")
push_edited_base_children :: proc(cx: ^Json_Compose_Cx, parent_h: Handle, base_container: tape.Node_Index, stack: ^[dynamic]Handle) -> Edit_Error {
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
	c, p, cerr := tape.children(tape.Reader{doc = cx.doc}, base_container, cx.allocator)
	if cerr != nil {
		return cerr
	}
	defer tape.destroy_children(&c)
	if p != .Found {
		return nil
	}
	for {
		_, vn, np := tape.next_child(tape.Reader{doc = cx.doc}, &c)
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
style_override_of :: proc "contextless" (n: ^edit.Edit_Node) -> string {
	for f in n.facts {
		if f.kind == .Style && !f.deleted && len(f.values) > 0 {
			return f.values[0]
		}
	}
	return ""
}

@(private = "file")
emit_json_replace :: proc(cx: ^Json_Compose_Cx, h: Handle, n: ^edit.Edit_Node) -> Edit_Error {
	if n.base == tape.NO_NODE {
		return nil
	}
	lo, hi, ok := edit.node_byte_span(cx.doc, n.base)
	if !ok {
		return edit.refuse(.Bad_Handle, "cannot locate base node span", n.base)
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
		text = transmute([]u8)n.val.text
		if has_foot && cx.allows_comments {
			injected, iok := inject_raw_json_foot(cx, text, lo, foot_override, n.base) or_return
			if iok {
				text = injected
			}
		}
	} else {
		needs_indent := n.val.kind == .Array || n.val.kind == .Object ||
			(n.val.kind == .Base_Ref && n.val.base_ref != tape.NO_NODE && cx.doc.nodes[n.val.base_ref].kind >= .Array) ||
			(has_foot && cx.allows_comments)
		eol := cx.eol
		if needs_indent && len(eol) == 0 {
			eol = edit.detect_eol(cx.src)
			cx.eol = eol
		}
		buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
		json_spell_value(cx.spec, cx.ov, h, &buf, edit.line_indent(cx.src, lo) if needs_indent else "", edit.default_indent_unit(cx.opts) if needs_indent else "", eol, style_override_of(n)) or_return
		text = buf[:]
	}
	// Drop any pre-emitted comment-strip splices strictly inside the replaced span while preserving
	// parent prefix/tail insertions anchored at `lo` or `hi`.
	if hi > lo + 1 {
		edit.drop_splices_in_range(cx.splices, lo + 1, hi - 1)
	}
	edit.push_splice(cx.splices, lo, hi, text, n.base, subtree_only = true) or_return
	if len(n.facts) > 0 {
		emit_json_facts(cx, h, n, skip_foot = true, skip_span = {lo, hi}) or_return
	}
	return nil
}

@(private = "file")
inject_raw_json_foot :: proc(cx: ^Json_Compose_Cx, raw: []u8, base_lo: u64, f: edit.Fact_Override, node: tape.Node_Index) -> (out: []u8, ok: bool, err: Edit_Error) {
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
	eol := cx.eol if len(cx.eol) > 0 else "\n"
	c_indent := edit.line_indent(cx.src, base_lo)
	b := make([dynamic]u8, 0, len(raw) + 32, cx.allocator) or_return
	append(&b, ..raw[:close_idx]) or_return
	if close_idx > 0 && raw[close_idx - 1] != '\n' {
		append(&b, eol) or_return
	}
	append_indented_comments(&b, cx.spec, f, c_indent, edit.default_indent_unit(cx.opts), eol, true, true, node) or_return
	append(&b, c_indent) or_return
	append(&b, ..raw[close_idx:]) or_return
	return b[:], true, nil
}

@(private = "file")
emit_json_facts :: proc(cx: ^Json_Compose_Cx, h: Handle, n: ^edit.Edit_Node, skip_foot := false, skip_span := edit.Byte_Range{}) -> Edit_Error {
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
			if n.state == .Ancestor && cx.doc.nodes[n.base].kind < .Array && !f.deleted && len(f.values) > 0 {
				buf := make([dynamic]u8, 0, 32, cx.allocator) or_return
				json_spell_value(cx.spec, cx.ov, h, &buf, "", "", cx.eol, f.values[0]) or_return
				edit.push_splice(cx.splices, lo, hi, buf[:], n.base, subtree_only = true) or_return
			} else if n.state != .Replaced && !f.deleted && len(f.values) > 0 {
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
emit_json_comment_fact :: proc(cx: ^Json_Compose_Cx, node: tape.Node_Index, f: edit.Fact_Override, head_anchor, val_hi: u64, skip_span := edit.Byte_Range{}) -> Edit_Error {
	existing := edit.collect_base_facts(cx.doc, node, f.kind, cx.allocator) or_return
	defer delete(existing)
	if f.deleted || len(f.values) == 0 {
		for bf in existing {
			lo, hi := edit.comment_delete_span(cx.src, bf.lo, bf.lo + u64(bf.n), f.kind == .Comment_Inline)
			if !(skip_span.hi > skip_span.lo && lo >= skip_span.lo && hi <= skip_span.hi) {
				edit.push_splice(cx.splices, lo, hi, base_node = node, full_rewalk = true) or_return
			}
		}
		return nil
	}

	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	#partial switch f.kind {
	case .Comment:
		anchor := existing[0].lo if len(existing) > 0 else head_anchor
		fol := edit.first_on_line(cx.src, anchor)
		append_indented_comments(&buf, cx.spec, f, edit.line_indent(cx.src, head_anchor), "", cx.eol, fol, true, node) or_return
		lo := edit.line_start(cx.src, anchor) if fol else anchor
		hi := lo
		if len(existing) > 0 {
			last := existing[len(existing) - 1]
			hi = edit.next_line(cx.src, last.lo + u64(last.n)) if edit.first_on_line(cx.src, last.lo) else last.lo + u64(last.n)
		}
		edit.push_splice(cx.splices, lo, hi, buf[:], node, full_rewalk = true) or_return
	case .Comment_Inline:
		lo, hi: u64
		if len(existing) > 0 {
			last := existing[len(existing) - 1]
			lo, hi = edit.trim_left_hws(cx.src, existing[0].lo), last.lo + u64(last.n)
		} else {
			q := edit.skip_hws(cx.src, val_hi, u64(len(cx.src)))
			ins_at := q + 1 if (q < u64(len(cx.src)) && cx.src[q] == ',') else val_hi
			lo, hi = ins_at, ins_at
		}
		after := edit.skip_hws(cx.src, hi, u64(len(cx.src)))
		has_following := !is_eol_at(cx.src, after, cx.spec)
		for v, i in f.values {
			append(&buf, ' ') or_return
			if has_following || i + 1 < len(f.values) {
				append_block_comment(&buf, v, f.padded, node) or_return
			} else {
				append_comment_line(&buf, cx.spec, v, f.padded, node) or_return
			}
		}
		edit.push_splice(cx.splices, lo, hi, buf[:], node, full_rewalk = true) or_return
	case .Comment_Foot:
		close_at := val_hi - 1 if val_hi > 0 else val_hi
		base_indent := edit.line_indent(cx.src, close_at)
		unit := edit.default_indent_unit(cx.opts)
		if len(existing) > 0 {
			append_indented_comments(&buf, cx.spec, f, base_indent, unit, cx.eol, true, false, node) or_return
			lo := edit.line_start(cx.src, existing[0].lo) if edit.first_on_line(cx.src, existing[0].lo) else existing[0].lo
			edit.push_splice(cx.splices, lo, existing[len(existing) - 1].lo + u64(existing[len(existing) - 1].n), buf[:], node, full_rewalk = true) or_return
		} else {
			if !edit.first_on_line(cx.src, close_at) {
				append(&buf, cx.eol) or_return
			}
			append_indented_comments(&buf, cx.spec, f, base_indent, unit, cx.eol, true, true, node) or_return
			ins_at := edit.line_start(cx.src, close_at) if edit.first_on_line(cx.src, close_at) else close_at
			edit.push_splice(cx.splices, ins_at, ins_at, buf[:], node, full_rewalk = true) or_return
		}
	}
	return nil
}

@(private = "file")
Json_Item :: struct {
	key_node, val_node:         tape.Node_Index,
	lo, hi, head_lo, inline_hi: u64,
	deleted:                    bool,
}

@(private = "file")
Json_Layout :: struct {
	multiline, trailing_comma:                   bool,
	key_quote:                                   u8,
	colon, sep, item_indent, close_indent, unit: string,
}

@(private = "file")
emit_json_container_delta :: proc(cx: ^Json_Compose_Cx, h: Handle, n: ^edit.Edit_Node, stack: ^[dynamic]Handle) -> Edit_Error {
	base_c, d := n.base, n.delta
	if d == nil {
		return push_edited_base_children(cx, h, base_c, stack)
	}
	c_lo, c_hi, cok := edit.node_byte_span(cx.doc, base_c)
	if !cok || c_hi < c_lo + 2 {
		return edit.refuse(.Bad_Handle, "cannot locate container span", base_c)
	}
	is_obj := cx.doc.nodes[base_c].kind == .Object

	items := make([dynamic]Json_Item, 0, 8, cx.allocator) or_return
	defer delete(items)
	c, p, cerr := tape.children(tape.Reader{doc = cx.doc}, base_c, cx.allocator)
	if cerr != nil {
		return cerr
	}
	defer tape.destroy_children(&c)
	has_del := false
	if p == .Found {
		for idx := u32(0); ; idx += 1 {
			kn, vn, np := tape.next_child(tape.Reader{doc = cx.doc}, &c)
			if np != .Found {
				break
			}
			vlo, vhi, vok := edit.node_byte_span(cx.doc, vn)
			if !vok {
				return edit.refuse(.Bad_Handle, "cannot locate child span", vn)
			}
			ilo := vlo
			if is_obj && kn != tape.NO_NODE {
				if klo, _, kok := edit.node_byte_span(cx.doc, kn); kok {
					ilo = klo
				}
			}
			head_lo, inline_hi := edit.base_item_comment_bounds(cx.doc, vn, ilo, vhi)
			is_del, ren_to, is_ren := false, "", false
			if is_obj {
				kstr := edit.decode_node_text_tmp(cx.doc, kn, cx.allocator) or_return
				is_del, ren_to, is_ren = edit.base_delta_status(d, kstr.text, idx, true)
				edit.free_tmp_text(kstr, cx.allocator)
				if !is_del && is_ren {
					if klo, khi, kok := edit.node_byte_span(cx.doc, kn); kok {
						q := cx.src[klo] if klo < u64(len(cx.src)) && (cx.src[klo] == '"' || cx.src[klo] == '\'') else u8('"')
						kb := make([dynamic]u8, 0, len(ren_to) + 2, cx.allocator) or_return
						json_spell_key(cx.spec, ren_to, &kb, q) or_return
						edit.push_splice(cx.splices, klo, khi, kb[:], base_c) or_return
					}
				}
			} else {
				is_del, _, _ = edit.base_delta_status(d, "", idx, false)
			}
			if is_del {
				has_del = true
			}
			append(&items, Json_Item{kn, vn, ilo, vhi, head_lo, inline_hi, is_del}) or_return
		}
	}

	for it in items {
		if !it.deleted {
			if ch, _, ed := edit.find_edited_child(cx.ov, it.val_node); ed {
				append(stack, ch) or_return
			}
		}
	}

	layout := detect_json_layout(cx, c_lo, c_hi, items[:], is_obj)
	ins_count := len(d.inserted_members) if is_obj else len(d.inserted_elems)
	if !has_del && ins_count == 0 && len(d.order) == 0 {
		return nil
	}
	ins_texts := make([][]u8, ins_count, cx.allocator) or_return
	ins_ats := make([]int, ins_count, cx.allocator) or_return
	for i in 0 ..< ins_count {
		if is_obj {
			ins_texts[i] = spell_json_insert(cx, d.inserted_members[i].key, d.inserted_members[i].value, true, layout) or_return
			ins_ats[i] = d.inserted_members[i].at
		} else {
			ins_texts[i] = spell_json_insert(cx, "", d.inserted_elems[i].value, false, layout) or_return
			ins_ats[i] = d.inserted_elems[i].at
		}
	}

	if len(d.order) > 0 {
		deleted_flags := edit.make_deleted_flags(items[:], cx.allocator) or_return
		defer delete(deleted_flags, cx.allocator)
		edit.validate_order(d.order[:], deleted_flags, ins_count, cx.allocator) or_return
		if emit_json_reorder(cx, base_c, c_hi, items[:], d.order[:], ins_texts, layout) or_return {
			return nil
		}
		if !cx.opts.reflow {
			return edit.refuse(.Layout_Reflow_Needed, "container reorder requires reflow", base_c, c_lo)
		}
		return emit_json_reflow(cx, h, n, base_c, c_lo, c_hi, reemit_outer = false)
	}
	return emit_json_insert_delete(cx, base_c, c_lo, c_hi, items[:], ins_texts, ins_ats, layout)
}

@(private = "file")
spell_json_insert :: proc(cx: ^Json_Compose_Cx, key: string, val_h: Handle, is_obj: bool, layout: Json_Layout) -> (out: []u8, err: Edit_Error) {
	b := make([dynamic]u8, 0, 64, cx.allocator) or_return
	ins_n, has_n := edit.get_node(cx.ov, val_h)
	style := ""
	if has_n {
		style = style_override_of(ins_n)
		for f in ins_n.facts {
			if f.deleted {
				continue
			}
			#partial switch f.kind {
			case .Comment:
				if !cx.allows_comments {
					cx.dropped += {.Comment}
					continue
				}
				for line in f.values {
					if layout.multiline {
						append_comment_line(&b, cx.spec, line, f.padded) or_return
						append(&b, cx.eol) or_return
						append(&b, layout.item_indent) or_return
					} else {
						append_block_comment(&b, line, f.padded) or_return
						append(&b, ' ') or_return
					}
				}
			case .Comment_Inline, .Comment_Foot, .Style:
			case:
				cx.dropped += {f.kind}
			}
		}
	}
	if is_obj {
		json_spell_key(cx.spec, key, &b, layout.key_quote) or_return
		append(&b, layout.colon) or_return
	}
	json_spell_value(cx.spec, cx.ov, val_h, &b, layout.item_indent, layout.unit, cx.eol, style) or_return
	if has_n {
		for f in ins_n.facts {
			if !f.deleted && f.kind == .Comment_Inline && len(f.values) > 0 {
				if !cx.allows_comments {
					cx.dropped += {.Comment_Inline}
				} else {
					for v in f.values {
						append(&b, ' ') or_return
						append_block_comment(&b, v, f.padded) or_return
					}
				}
			}
		}
	}
	return b[:], nil
}

@(private = "file")
detect_json_layout :: proc(cx: ^Json_Compose_Cx, c_lo, c_hi: u64, items: []Json_Item, is_obj: bool) -> Json_Layout {
	l := Json_Layout {
		key_quote    = '"',
		colon        = ": ",
		sep          = ", ",
		close_indent = edit.line_indent(cx.src, c_lo),
		unit         = edit.default_indent_unit(cx.opts),
	}
	if len(items) == 0 {
		l.multiline = bytes.index_byte(cx.src[c_lo:c_hi], '\n') >= 0
		return l
	}
	first := items[0]
	l.multiline = edit.first_on_line(cx.src, first.lo) && bytes.index_byte(cx.src[c_lo:first.lo], '\n') >= 0
	if l.multiline {
		l.item_indent = edit.line_indent(cx.src, first.lo)
		if len(l.item_indent) > len(l.close_indent) && bytes.has_prefix(transmute([]u8)l.item_indent, transmute([]u8)l.close_indent) {
			l.unit = l.item_indent[len(l.close_indent):]
		}
	}
	if is_obj && first.key_node != tape.NO_NODE {
		klo, khi, kok := edit.node_byte_span(cx.doc, first.key_node)
		vlo, _, vok := edit.node_byte_span(cx.doc, first.val_node)
		if kok && klo < u64(len(cx.src)) {
			l.key_quote = cx.src[klo] if (cx.src[klo] == '"' || cx.src[klo] == '\'') else 0
		}
		if kok && vok && khi < vlo {
			gap := cx.src[khi:vlo]
			if bytes.index_byte(gap, '/') < 0 && bytes.index_byte(gap, '\n') < 0 {
				l.colon = string(gap)
			}
		}
	}
	if len(items) >= 2 && !l.multiline {
		gap := cx.src[items[0].hi:items[1].lo]
		if bytes.index_byte(gap, '/') < 0 && bytes.index_byte(gap, '\n') < 0 && bytes.index_byte(gap, ',') >= 0 {
			l.sep = string(gap)
		}
	}
	l.trailing_comma = cx.trailing_comma && scan_for_comma(cx.src, items[len(items) - 1].hi, c_hi - 1) >= 0
	return l
}

// Unified duplicate-key detection shared by fast path and structural walk.

// Preconditions: `obj < end <= len(doc.nodes)`, `obj < kn < end`, `doc.nodes[obj]` is a well-formed
// object with valid key/value pairing, and every key node's `lo + n <= len(doc.src)`.
@(private = "file")
key_has_duplicate :: #force_inline proc "contextless" (doc: ^tape.Document, obj, end, kn: tape.Node_Index) -> bool #no_bounds_check {
	src, knode := doc.src, doc.nodes[kn]
	raw_ok := knode.spelling & tape.SPELLING_DECODE == 0
	kbytes := string(src[knode.lo : knode.lo + u64(knode.n)]) if raw_ok else ""
	for ok := obj + 1; ok < end; ok = tape.node_after(doc, ok + 1) {
		if ok == kn {
			continue
		}
		on := doc.nodes[ok]
		if raw_ok && on.spelling & tape.SPELLING_DECODE == 0 {
			if on.n == knode.n && string(src[on.lo : on.lo + u64(on.n)]) == kbytes {
				return true
			}
		} else if tape.same_keys(doc.format, src, knode, src, on) {
			return true
		}
	}
	return false
}

// Preconditions: `obj < end <= len(doc.nodes)`, `doc.nodes[obj]` is a well-formed object with valid
// key/value pairing, and every key node's `lo + n <= len(doc.src)`.
// Invariants: `prev == 0` is the empty-slot sentinel (valid because node `0` is the root and never
// a key), and `max_seen := int(mask >> 1) + 1` caps load factor at <= 50% so linear probing always
// terminates.
@(private = "file")
object_keys_all_unique :: proc "contextless" (doc: ^tape.Document, obj, end: tape.Node_Index, n_keys: int) -> bool #no_bounds_check {
	nodes, src := doc.nodes, doc.src
	mask := u32(15) if n_keys <= 8 else (u32(31) if n_keys <= 16 else (u32(63) if n_keys <= 32 else u32(127)))
	slots: [128]tape.Node_Index = ---
	slice.zero(slots[:mask + 1])
	max_seen, seen := int(mask >> 1) + 1, 0
	for ok := obj + 1; ok < end; ok = tape.node_after(doc, ok + 1) {
		if seen >= max_seen {
			return false
		}
		seen += 1
		kn := nodes[ok]
		if kn.spelling & tape.SPELLING_DECODE != 0 {
			return false
		}
		h := kn.n * 2654435761
		if kn.n > 0 {
			h ~= u32(src[kn.lo]) * 16777619 ~ u32(src[kn.lo + u64(kn.n) - 1])
		}
		for slot := h & mask; ; slot = (slot + 1) & mask {
			prev := slots[slot]
			if prev == 0 {
				slots[slot] = ok
				break
			}
			pn := nodes[prev]
			if pn.n == kn.n && string(src[pn.lo : pn.lo + u64(pn.n)]) == string(src[kn.lo : kn.lo + u64(kn.n)]) {
				return false
			}
		}
	}
	return true
}

@(private = "file")
Skip_Frame :: struct {
	node, end, cur, last_kn:    tape.Node_Index,
	n_keys:                     int,
	is_obj, dup_free, has_dups: bool,
}

// Preconditions: `node < end <= len(doc.nodes)`.
@(private = "file")
make_skip_frame :: #force_inline proc "contextless" (doc: ^tape.Document, node, end: tape.Node_Index) -> Skip_Frame #no_bounds_check {
	is_obj := doc.nodes[node].kind == .Object
	nk := tape.child_count(doc, node, doc.nodes[node]) if is_obj else 0
	return {node, end, node + 1, tape.NO_NODE, nk, is_obj, !is_obj || (nk >= 0 && nk <= 1), false}
}

// Returns `true` when an edited node may sit under a duplicated object key — or conservatively on
// depth >= 64, OOM, or unexpected structure — so `json_fast_emit` falls back to `json_struct_emit`.
// Preconditions: `doc` is a well-formed tape with all node spans inside `doc.src`, and every splice's
// `base_node` is a valid index in `doc.nodes`.
@(private = "file")
json_fast_has_duplicate_key :: proc(doc: ^tape.Document, splices: []edit.Splice, sorted: bool, scratch: runtime.Allocator) -> bool #no_bounds_check {
	if len(splices) == 0 || len(doc.nodes) == 0 || doc.nodes[0].kind < .Array {
		return false
	}
	nodes := doc.nodes
	edited_buf: []tape.Node_Index
	if !sorted {
		eb, aerr := make([]tape.Node_Index, len(splices), scratch)
		if aerr != nil {
			return true
		}
		for s, i in splices {
			eb[i] = s.base_node
		}
		slice.sort(eb)
		edited_buf = eb
	}
	stack_buf: [64]Skip_Frame = ---
	stack_buf[0] = make_skip_frame(doc, 0, tape.Node_Index(nodes[0].n))
	stack_len := 1
	for si in 0 ..< len(splices) {
		target := splices[si].base_node if sorted else edited_buf[si]
		for stack_len > 0 && target >= stack_buf[stack_len - 1].end {
			stack_len -= 1
		}
		if stack_len == 0 {
			return true
		}
		descend: for stack_buf[stack_len - 1].node < target {
			fr := &stack_buf[stack_len - 1]
			for cur := fr.cur; cur < fr.end; {
				vn := cur + 1 if fr.is_obj else cur
				if vn >= fr.end {
					return true
				}
				after := tape.node_after(doc, vn)
				if after <= target {
					cur = after
					continue
				}
				fr.cur = cur
				if fr.is_obj && !fr.dup_free && cur != fr.last_kn {
					fr.last_kn = cur
					if !fr.has_dups {
						if fr.n_keys >= 0 && fr.n_keys <= 64 && object_keys_all_unique(doc, fr.node, fr.end, fr.n_keys) {
							fr.dup_free = true
						} else {
							fr.has_dups = true
						}
					}
					if fr.has_dups && key_has_duplicate(doc, fr.node, fr.end, cur) {
						return true
					}
				}
				if vn == target {
					break descend
				}
				if nodes[vn].kind < .Array || stack_len >= len(stack_buf) {
					return true
				}
				stack_buf[stack_len] = make_skip_frame(doc, vn, after)
				stack_len += 1
				continue descend
			}
			return true
		}
	}
	return false
}

@(private = "file")
json_has_edited_duplicate_key :: proc(cx: ^Json_Compose_Cx, n: ^edit.Edit_Node) -> bool {
	if n.base == tape.NO_NODE {
		return false
	}
	obj := cx.doc.nodes[n.base]
	if obj.kind != .Object || obj.n <= 1 {
		return false
	}
	end := n.base + tape.Node_Index(obj.n)
	if nk := tape.child_count(cx.doc, n.base, obj); nk >= 0 && nk <= 64 && object_keys_all_unique(cx.doc, n.base, end, nk) {
		return false
	}
	for kn := n.base + 1; kn < end; kn = tape.node_after(cx.doc, kn + 1) {
		vn := kn + 1
		if vn >= end {
			break
		}
		is_ed := n.state == .Container_Delta
		if !is_ed {
			_, _, is_ed = edit.find_edited_child(cx.ov, vn)
		}
		if is_ed && key_has_duplicate(cx.doc, n.base, end, kn) {
			return true
		}
	}
	return false
}

@(private = "file")
emit_json_reflow :: proc(cx: ^Json_Compose_Cx, h: Handle, n: ^edit.Edit_Node, base_c: tape.Node_Index, c_lo, c_hi: u64, reemit_outer := true) -> Edit_Error {
	if c_hi > c_lo + 1 {
		edit.drop_splices_in_range(cx.splices, c_lo + 1, c_hi - 1)
	}
	is_multiline := bytes.index_byte(cx.src[c_lo:c_hi], '\n') >= 0
	buf := make([dynamic]u8, 0, 128, cx.allocator) or_return
	json_spell_value(cx.spec, cx.ov, h, &buf, edit.line_indent(cx.src, c_lo), edit.default_indent_unit(cx.opts) if is_multiline else "", cx.eol, "") or_return
	edit.push_splice(cx.splices, c_lo, c_hi, buf[:], base_c, subtree_only = true, rewritten = true) or_return
	if reemit_outer && len(n.facts) > 0 {
		emit_json_facts(cx, h, n, skip_foot = true, skip_span = {c_lo, c_hi}) or_return
	}
	return nil
}

@(private = "file")
emit_json_reorder :: proc(cx: ^Json_Compose_Cx, base_c: tape.Node_Index, c_hi: u64, items: []Json_Item, order: []u32, ins_texts: [][]u8, layout: Json_Layout) -> (ok: bool, err: Edit_Error) {
	n := len(items)
	if n == 0 || len(order) == 0 {
		return false, nil
	}
	item_lo := make([]u64, n, cx.allocator) or_return
	defer delete(item_lo, cx.allocator)
	item_hi := make([]u64, n, cx.allocator) or_return
	defer delete(item_hi, cx.allocator)

	for it, k in items {
		hi := it.hi
		next_bound := items[k + 1].head_lo if k + 1 < n else c_hi - 1
		if comma_pos := scan_for_comma(cx.src, hi, next_bound); comma_pos >= 0 {
			hi = u64(comma_pos) + 1
			if end_c, is_c := skip_json_comment(cx.src, edit.skip_hws(cx.src, hi, next_bound), next_bound); is_c {
				hi = end_c
			}
		} else if it.inline_hi > hi {
			hi = it.inline_hi
		}
		item_lo[k], item_hi[k] = it.head_lo, hi
	}

	moves := make([dynamic]edit.Move, 0, len(order) * 3, cx.allocator) or_return
	flow_after_comma := " "
	if ci := bytes.index_byte(transmute([]u8)layout.sep, ','); ci >= 0 {
		flow_after_comma = layout.sep[ci + 1:]
	}
	ml_sep: []u8
	if layout.multiline && len(order) > 1 {
		sep_buf := make([dynamic]u8, 0, len(cx.eol) + len(layout.item_indent), cx.allocator) or_return
		append(&sep_buf, cx.eol) or_return
		append(&sep_buf, layout.item_indent) or_return
		ml_sep = sep_buf[:]
	}
	for raw, pos in order {
		k := int(raw)
		if pos > 0 {
			if layout.multiline {
				append(&moves, edit.Move{text = ml_sep, written = true}) or_return
			} else {
				edit.push_move_str(&moves, flow_after_comma, cx.allocator) or_return
			}
		}
		want_comma := pos + 1 < len(order) || layout.trailing_comma
		if k < n {
			it := items[k]
			comma_pos := scan_for_comma(cx.src, it.hi, item_hi[k])
			if (comma_pos >= 0) == want_comma {
				append(&moves, edit.Move{lo = item_lo[k], hi = item_hi[k]}) or_return
			} else if comma_pos >= 0 {
				before_comma := max(item_lo[k], edit.trim_left_hws(cx.src, u64(comma_pos)))
				append(&moves, edit.Move{lo = item_lo[k], hi = before_comma}) or_return
				if u64(comma_pos) + 1 < item_hi[k] {
					append(&moves, edit.Move{lo = u64(comma_pos) + 1, hi = item_hi[k]}) or_return
				}
			} else {
				append(&moves, edit.Move{lo = item_lo[k], hi = it.hi}) or_return
				edit.push_move_str(&moves, ",", cx.allocator) or_return
				if it.hi < item_hi[k] {
					append(&moves, edit.Move{lo = it.hi, hi = item_hi[k]}) or_return
				}
			}
		} else {
			txt := ins_texts[k - n]
			tbuf := make([dynamic]u8, 0, len(txt) + 1, cx.allocator) or_return
			append(&tbuf, ..txt) or_return
			if want_comma {
				append(&tbuf, ',') or_return
			}
			append(&moves, edit.Move{text = tbuf[:], written = true}) or_return
		}
	}

	span_hi := item_hi[n - 1]
	if tc := scan_for_comma(cx.src, span_hi, c_hi - 1); tc >= 0 {
		span_hi = u64(tc) + 1
	}
	edit.push_splice(cx.splices, item_lo[0], span_hi, base_node = base_c, moves = moves[:]) or_return
	return true, nil
}

@(private = "file")
append_json_sep :: proc(b: ^[dynamic]u8, layout: Json_Layout, eol, indent: string, extra_indent := "") -> runtime.Allocator_Error {
	if layout.multiline {
		append(b, ',') or_return
		append(b, eol) or_return
		append(b, indent) or_return
		if len(extra_indent) > 0 {
			append(b, extra_indent) or_return
		}
	} else {
		append(b, layout.sep) or_return
	}
	return nil
}

@(private = "file")
emit_json_delete_item :: proc(cx: ^Json_Compose_Cx, base_c: tape.Node_Index, it: Json_Item, bound: u64, multiline, drop_comma: bool, prev_surv_hi: u64 = 0, trim_after_prev_comma := false) -> Edit_Error {
	del_lo, del_hi, extra_comma := json_delete_item_span(cx.src, it.lo, it.hi, bound, multiline, drop_comma)
	if trim_after_prev_comma {
		if comma := scan_for_comma(cx.src, prev_surv_hi, it.lo); comma >= 0 {
			if q := u64(comma) + 1; q <= del_lo && bytes.index_byte(cx.src[q:del_lo], '/') < 0 {
				del_lo = q
			}
		}
	}
	// Remove pre-emitted comment-strip splices inside the deleted span and trim any empty deletion
	// splice that shares boundary whitespace with `[del_lo, del_hi)`.
	edit.drop_splices_in_range(cx.splices, del_lo, del_hi)
	for &s in cx.splices^ {
		if len(s.text) == 0 && len(s.moves) == 0 {
			if s.lo < del_hi && s.hi > del_hi {
				s.lo = del_hi
			} else if s.lo < del_lo && s.hi > del_lo {
				s.hi = del_lo
			}
		}
	}
	edit.push_splice(cx.splices, del_lo, del_hi, base_node = base_c) or_return
	if extra_comma >= 0 {
		edit.push_splice(cx.splices, u64(extra_comma), u64(extra_comma) + 1, base_node = base_c) or_return
	}
	return nil
}

@(private = "file")
emit_json_empty_insert :: proc(cx: ^Json_Compose_Cx, base_c: tape.Node_Index, c_lo, c_hi: u64, n: int, ins_texts: [][]u8, layout: Json_Layout) -> Edit_Error {
	has_interior_comment := n == 0 && cx.allows_comments && bytes.index_byte(cx.src[c_lo + 1 : c_hi - 1], '/') >= 0
	b := make([dynamic]u8, 0, 64, cx.allocator) or_return
	if has_interior_comment {
		for t, i in ins_texts {
			if i > 0 {
				append_json_sep(&b, layout, cx.eol, layout.close_indent, layout.unit) or_return
			} else if layout.multiline {
				append(&b, cx.eol) or_return
				append(&b, layout.close_indent) or_return
				append(&b, layout.unit) or_return
			}
			append(&b, ..t) or_return
		}
		if layout.multiline {
			if layout.trailing_comma {
				append(&b, ',') or_return
			}
			if cx.src[c_lo + 1] != '\n' && cx.src[c_lo + 1] != '\r' {
				append(&b, cx.eol) or_return
			}
		} else if cx.src[c_lo + 1] != ' ' && cx.src[c_lo + 1] != '\t' {
			append(&b, ' ') or_return
		}
		edit.push_splice(cx.splices, c_lo + 1, c_lo + 1, b[:], base_c) or_return
		return nil
	}

	for t, i in ins_texts {
		if i > 0 {
			append_json_sep(&b, layout, cx.eol, layout.close_indent, layout.unit) or_return
		} else if layout.multiline {
			append(&b, cx.eol) or_return
			append(&b, layout.close_indent) or_return
			append(&b, layout.unit) or_return
		}
		append(&b, ..t) or_return
	}
	if layout.multiline {
		if layout.trailing_comma {
			append(&b, ',') or_return
		}
		append(&b, cx.eol) or_return
		append(&b, layout.close_indent) or_return
	}
	if n == 0 && c_hi > c_lo + 1 {
		edit.drop_splices_in_range(cx.splices, c_lo + 1, c_hi - 1)
	}
	edit.push_splice(cx.splices, c_lo + 1 if n == 0 else c_hi - 1, c_hi - 1, b[:], base_c) or_return
	return nil
}

@(private = "file")
emit_json_tail_insert :: proc(cx: ^Json_Compose_Cx, base_c: tape.Node_Index, c_hi: u64, items: []Json_Item, last_surv: int, tail_slots: []int, ins_texts: [][]u8, layout: Json_Layout) -> Edit_Error {
	ls := items[last_surv]
	tail_bound := items[last_surv + 1].lo if last_surv + 1 < len(items) else c_hi - 1
	existing_comma := scan_for_comma(cx.src, ls.hi, tail_bound)
	b := make([dynamic]u8, 0, 64, cx.allocator) or_return
	ins_pos := ls.hi
	if existing_comma >= 0 {
		ins_pos = u64(existing_comma) + 1
		if layout.multiline {
			nl := edit.next_line(cx.src, ins_pos)
			if nl <= tail_bound && nl > ins_pos && cx.src[nl - 1] == '\n' {
				ins_pos = nl
				for ins_i, idx in tail_slots {
					if idx > 0 {
						append(&b, ',') or_return
						append(&b, cx.eol) or_return
					}
					append(&b, layout.item_indent) or_return
					append(&b, ..ins_texts[ins_i]) or_return
				}
				if layout.trailing_comma {
					append(&b, ',') or_return
				}
				append(&b, cx.eol) or_return
			} else {
				// Closing delimiter shares the last item's line (e.g. `{\n  a: 1, }`):
				// stay strictly before `c_hi - 1` by inserting on new line(s) right after the comma.
				for ins_i, idx in tail_slots {
					if idx > 0 {
						append(&b, ',') or_return
					}
					append(&b, cx.eol) or_return
					append(&b, layout.item_indent) or_return
					append(&b, ..ins_texts[ins_i]) or_return
				}
				if layout.trailing_comma {
					append(&b, ',') or_return
				}
			}
		} else {
			for ins_i, idx in tail_slots {
				append(&b, layout.sep if idx > 0 else " ") or_return
				append(&b, ..ins_texts[ins_i]) or_return
			}
		}
	} else {
		for ins_i in tail_slots {
			append_json_sep(&b, layout, cx.eol, layout.item_indent) or_return
			append(&b, ..ins_texts[ins_i]) or_return
		}
		if layout.multiline && layout.trailing_comma {
			append(&b, ',') or_return
		}
	}
	if !layout.multiline && bytes.index(b[:], transmute([]u8)string("//")) >= 0 {
		append(&b, cx.eol) or_return
	}
	edit.push_splice(cx.splices, ins_pos, ins_pos, b[:], base_c) or_return
	return nil
}

@(private = "file")
emit_json_insert_delete :: proc(cx: ^Json_Compose_Cx, base_c: tape.Node_Index, c_lo, c_hi: u64, items: []Json_Item, ins_texts: [][]u8, ins_ats: []int, layout: Json_Layout) -> Edit_Error {
	n, last_surv := len(items), -1
	for it, k in items {
		if !it.deleted {
			last_surv = k
		}
	}

	if last_surv < 0 {
		for k in 0 ..< n {
			emit_json_delete_item(cx, base_c, items[k], items[k + 1].lo if k + 1 < n else c_hi - 1, layout.multiline, true) or_return
		}
		if len(ins_texts) == 0 {
			return nil
		}
		return emit_json_empty_insert(cx, base_c, c_lo, c_hi, n, ins_texts, layout)
	}

	slots := make([][dynamic]int, n + 1, cx.allocator) or_return
	for at, ins_i in ins_ats {
		slot := n
		if at >= 0 && at < n {
			for k := at; k < n; k += 1 {
				if !items[k].deleted {
					slot = k
					break
				}
			}
		}
		if slots[slot].allocator.procedure == nil {
			slots[slot] = make([dynamic]int, 0, 2, cx.allocator) or_return
		}
		append(&slots[slot], ins_i) or_return
	}
	has_tail_ins := len(slots[n]) > 0

	for k in 0 ..< n {
		if !items[k].deleted {
			continue
		}
		it := items[k]
		if k == last_surv + 1 && !has_tail_ins && !layout.trailing_comma {
			if comma := scan_for_comma(cx.src, items[last_surv].hi, it.lo); comma >= 0 {
				edit.push_splice(cx.splices, u64(comma), u64(comma) + 1, base_node = base_c) or_return
			}
		}
		emit_json_delete_item(cx, base_c, it, items[k + 1].lo if k + 1 < n else c_hi - 1, layout.multiline, true, items[last_surv].hi, !layout.multiline && k == last_surv + 1) or_return
	}

	for k in 0 ..< n {
		if len(slots[k]) == 0 {
			continue
		}
		b := make([dynamic]u8, 0, 64, cx.allocator) or_return
		for ins_i in slots[k] {
			append(&b, ..ins_texts[ins_i]) or_return
			append_json_sep(&b, layout, cx.eol, layout.item_indent) or_return
		}
		edit.push_splice(cx.splices, items[k].head_lo, items[k].head_lo, b[:], base_c) or_return
	}

	if has_tail_ins {
		emit_json_tail_insert(cx, base_c, c_hi, items, last_surv, slots[n][:], ins_texts, layout) or_return
	}
	return nil
}

@(private = "file")
json_delete_item_span :: proc "contextless" (src: []u8, lo, hi, bound: u64, multiline, drop_comma: bool) -> (del_lo, del_hi: u64, extra_comma: i64) {
	del_lo, del_hi, extra_comma = lo, hi, -1
	if drop_comma {
		if comma := scan_for_comma(src, hi, bound); comma >= 0 {
			if bytes.index_byte(src[hi:u64(comma)], '/') < 0 {
				del_hi = u64(comma) + 1
			} else {
				extra_comma = comma
			}
		}
	}
	if extra_comma >= 0 {
		return del_lo, del_hi, extra_comma
	}
	if multiline && edit.first_on_line(src, del_lo) {
		q := del_hi
		for q < bound && (src[q] == ' ' || src[q] == '\t' || src[q] == '\r') {
			q += 1
		}
		if q < bound && src[q] == '\n' {
			del_lo, del_hi = edit.line_start(src, del_lo), q + 1
		}
	} else if !multiline {
		del_hi = edit.skip_hws(src, del_hi, bound)
	}
	return del_lo, del_hi, extra_comma
}
