package toml

import "base:runtime"
import "core:bytes"
import "core:container/handle_map"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Section-tree composer core for TOML 1.0 and TOML 1.1: orchestration, value/fact splicing, and shared helpers.

@(private)
Toml_Section :: struct {
	header_lo, header_key_lo, header_key_hi, body_lo, body_hi, head_lo: u64,
	path:                                                               string,
	is_array:                                                           bool,
}

@(private)
Emitted_Header :: struct {
	path:       string,
	pos:        u64,
	base_node:  tape.Node_Index,
	end_insert: bool,
}

@(private)
Section_Cx :: struct {
	ov:              ^edit.Overlay,
	doc:             ^tape.Document,
	src:             []u8,
	spec:            Spec,
	opts:            edit.Options,
	eol:             string,
	sections:        [dynamic]Toml_Section,
	sections_ready:  bool,
	emitted_headers: [dynamic]Emitted_Header,
	splices:         ^[dynamic]edit.Splice,
	dropped:         tape.Facts,
	reflowed:        bool,
	allocator:       runtime.Allocator,
}

// Walk frame for structural TOML edits:
// - `path_pref`: canonical dotted path in `cx.src` (used to match existing `cx.sections`).
// - `out_path_pref`: canonical dotted path in the emitted output (tracks ancestor renames for new headers).
// - `owner_sec`: enclosing `[header]` / `[[aot]]` source path in `cx.src`.
// - `dot_pref`: relative dotted prefix inside `owner_sec` (tracks ancestor renames for new dotted keys).
// - `span_lo..span_hi`: byte window isolating a single `[[aot]]` element and its subtables.
// - `in_inline`: true inside any bracketed `[...]` array or braced `{...}` inline table.
@(private)
Section_Frame :: struct {
	h:                                                               edit.Handle,
	path_pref, out_path_pref, owner_sec, dot_pref:                   string,
	parent_path, parent_out_path, parent_owner_sec, parent_dot_pref: string,
	leaf_key:                                                        string,
	span_lo, span_hi:                                                u64,
	in_inline, inline_multiline, inline_is_obj, in_inline_delta:     bool,
}

@(private)
Aot_Item :: struct {
	lo, hi:  u64,
	sec_idx: int,
	deleted: bool,
}

@(private)
Member_Range :: struct {
	lo, hi:     u64,
	key_lo:     u64,
	is_section: bool,
}

@(private)
Toml_Table_Member :: struct {
	kn, vn:                         tape.Node_Index,
	full_path, renamed_to:          string,
	ranges:                         [dynamic]Member_Range,
	is_section, is_dotted, deleted: bool,
}

@(private)
commit_section :: proc(ov: ^edit.Overlay, spec: Spec, opts := edit.Options{}, allocator := context.allocator) -> (edit.Commit_Result, edit.Error) {
	cx := Section_Cx {
		ov   = ov,
		doc  = ov.base if ov != nil else nil,
		src  = ov.base.src if ov != nil && ov.base != nil else nil,
		spec = spec,
		opts = opts,
	}
	tc := edit.Text_Composer {
		target        = as(spec),
		extra_clean   = true,
		req_root      = .Object,
		root_msg      = "TOML document root must be a table (object)",
		validate      = toml_edit_validate,
		validate_data = &cx,
		fast_emit     = section_fast_emit,
		struct_emit   = edit.make_struct_emit(Section_Cx, compose_section_walk),
		frag_check    = section_frag_check,
		user          = &cx,
	}
	return edit.run_text_commit(ov, &tc, opts, allocator)
}

@(private = "file")
section_fast_emit :: proc(user: rawptr, ov: ^edit.Overlay, doc: ^tape.Document, splices: ^[dynamic]edit.Splice, scratch: runtime.Allocator) -> (ok: bool, err: edit.Error) {
	cx := (^Section_Cx)(user)
	cx.allocator, cx.splices = scratch, splices
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n, _ in handle_map.dynamic_iterate(&it) {
		if n.state == .Replaced && n.has_edits && n.base != tape.NO_NODE && doc.nodes[n.base].role == .Value {
			if len(cx.eol) == 0 && len(n.facts) > 0 {
				cx.eol = edit.detect_eol(doc.src)
			}
			emit_section_replace(cx, n.handle, n, {}) or_return
		}
	}
	return true, nil
}

@(private = "file")
is_simple_toml_scalar :: proc "contextless" (frag: []u8) -> bool {
	if len(frag) == 0 {
		return false
	}
	switch frag[0] {
	case '0' ..= '9', '-':
		sn, ok := spell.number_strict(frag, 0, u64(len(frag)))
		if !ok {
			return false
		}
		if sn.kind == .Int {
			return true
		}
		if sn.kind == .Float {
			for b in frag {
				if b == '.' || b == 'e' || b == 'E' {
					return true
				}
			}
		}
		return false
	case 't': return string(frag) == "true"
	case 'f': return string(frag) == "false"
	case '"':
		if len(frag) < 2 || frag[len(frag) - 1] != '"' {
			return false
		}
		for b in frag[1 : len(frag) - 1] {
			if b < 0x20 || b >= 0x7F || b == '"' || b == '\\' {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "file")
section_frag_check :: proc(user: rawptr, out: []u8, recs: []edit.Splice_Record, scratch: runtime.Allocator) -> (bool, edit.Error) {
	cx := (^Section_Cx)(user)
	chk: [256]u8
	chk[0], chk[1], chk[2], chk[3] = 'v', ' ', '=', ' '
	for rec in recs {
		frag := out[rec.dst_lo:rec.dst_hi]
		if is_simple_toml_scalar(frag) {
			continue
		}
		if len(frag) > len(chk) - 4 || bytes.index_byte(frag, '#') >= 0 || bytes.index_byte(frag, '\n') >= 0 || bytes.index_byte(frag, '\r') >= 0 || bytes.index_byte(frag, '[') >= 0 || bytes.index_byte(frag, '{') >= 0 {
			return true, nil
		}
		copy(chk[4:], frag)
		if verr := validate(chk[:4 + len(frag)], cx.spec, {budget = cx.opts.budget}, scratch); verr != nil {
			err := verr
			#partial switch &e in err {
			case tape.Fault:    e.at = e.at - 4 if e.at >= 4 else 0
			case tape.Exceeded: e.at = e.at - 4 if e.at >= 4 else 0
			}
			return false, edit.convert_tape_error(err)
		}
	}
	return false, nil
}

@(private = "file")
append_toml_comments :: proc(cx: ^Section_Cx, values: []string, padded, inline: bool, out: ^[dynamic]u8, lo: u64 = 0, lead_space := true) -> edit.Error {
	edit.validate_comment_lines(values, inline, at = lo) or_return
	pref := " #" if (inline && lead_space) else "#"
	edit.append_comment_lines(out, values, padded, pref, nil, cx.eol, ended = !inline) or_return
	return nil
}

@(private)
emit_inserted_head_comments :: proc(cx: ^Section_Cx, vn: ^edit.Edit_Node, out: ^[dynamic]u8) -> edit.Error {
	for f in vn.facts {
		if f.deleted {
			continue
		}
		if f.kind == .Comment {
			append_toml_comments(cx, f.values, f.padded, false, out) or_return
		} else if f.kind == .Comment_Foot {
			return edit.refuse(.Fact_No_Place, "inserted TOML node has no foot comment placement")
		} else if f.kind != .Comment_Inline && f.kind != .Style && f.kind != .Tag {
			cx.dropped += {f.kind}
		}
	}
	return nil
}

@(private)
emit_inserted_inline_comments :: proc(cx: ^Section_Cx, vn: ^edit.Edit_Node, out: ^[dynamic]u8) -> edit.Error {
	for f in vn.facts {
		if f.kind == .Comment_Inline && !f.deleted && len(f.values) > 0 {
			append_toml_comments(cx, f.values, f.padded, true, out) or_return
		}
	}
	return nil
}

@(private = "file")
scan_value_overrides :: proc(n: ^edit.Edit_Node) -> (style: tape.Style, tag: string, tag_deleted: bool) {
	for f in n.facts {
		if f.deleted {
			if f.kind == .Tag {
				tag_deleted = true
			}
			continue
		}
		if f.kind == .Style && f.style != .None {
			style = f.style
		} else if f.kind == .Tag && len(f.values) > 0 {
			tag = f.values[0]
		}
	}
	return
}

@(private)
spell_toml_val :: proc(cx: ^Section_Cx, h: edit.Handle, out: ^[dynamic]u8, base_node := tape.NO_NODE) -> edit.Error {
	style := tape.Style.None
	tag := ""
	tag_deleted := false
	if h != edit.NO_HANDLE {
		if n, ok := edit.get_node(cx.ov, h); ok {
			style, tag, tag_deleted = scan_value_overrides(n)
		}
	}
	return toml_spell_value(cx.spec, cx.ov, h, out, style, tag, cx.allocator, base_node, tag_deleted, cx.opts.budget)
}

@(private)
append_toml_header :: proc(out: ^[dynamic]u8, path: string, is_aot: bool, eol: string) -> runtime.Allocator_Error {
	append(out, "[[" if is_aot else "[") or_return
	append(out, path) or_return
	append(out, "]]" if is_aot else "]") or_return
	append(out, eol) or_return
	return nil
}

@(private = "file")
emit_section_full_reflow :: proc(cx: ^Section_Cx) -> edit.Error {
	edit.drop_splices_in_range(cx.splices, 0, u64(len(cx.src)) + 1)
	buf := make([dynamic]u8, 0, 128, cx.allocator) or_return
	toml_spell_document(cx.spec, cx.ov, &buf, cx.allocator) or_return
	edit.push_splice(cx.splices, 0, u64(len(cx.src)), buf[:], tape.ROOT, full_rewalk = true, rewritten = true) or_return
	cx.reflowed = true
	return nil
}

@(private)
reflow_or_refuse :: proc(cx: ^Section_Cx, msg: string) -> edit.Error {
	return emit_section_full_reflow(cx) if cx.opts.reflow else edit.refuse(.Layout_Reflow_Needed, msg)
}

@(private)
join_dotted_path :: proc(cx: ^Section_Cx, pref, raw_key: string) -> (res: string, err: edit.Error) {
	kb := make([dynamic]u8, 0, len(pref) + len(raw_key) + 4, cx.allocator) or_return
	defer if err != nil {
		delete(kb)
	}
	if len(pref) > 0 {
		append(&kb, pref) or_return
		append(&kb, '.') or_return
	}
	toml_spell_key(raw_key, &kb) or_return
	return string(kb[:]), nil
}

@(private = "file")
compose_section_walk :: proc(cx: ^Section_Cx, root: edit.Handle) -> edit.Error {
	stack := make([dynamic]Section_Frame, 0, 32, cx.allocator) or_return
	defer delete(stack)
	append(&stack, Section_Frame{h = root, span_hi = u64(len(cx.src))}) or_return
	for len(stack) > 0 && !cx.reflowed {
		fr := pop(&stack)
		n, ok := edit.get_node(cx.ov, fr.h)
		if !ok || !n.has_edits {
			continue
		}
		if n.state == .Replaced {
			if n.base == tape.ROOT {
				return emit_section_full_reflow(cx)
			}
			emit_section_replace(cx, fr.h, n, fr) or_return
			continue
		}
		if len(n.facts) > 0 {
			emit_section_facts(cx, fr.h, n, fr) or_return
		}
		if n.state == .Container_Delta {
			node := cx.doc.nodes[n.base]
			st := tape.style(cx.doc, n.base)
			if (node.kind == .Array || node.kind == .Object) && st == .Flow {
				emit_toml_inline_delta(cx, n, fr, &stack) or_return
			} else if fr.in_inline {
				reflow_or_refuse(cx, "editing a dotted table inside a TOML inline table requires reflow") or_return
			} else if node.kind == .Object {
				emit_toml_table_delta(cx, n, fr, &stack) or_return
			} else if node.kind == .Array {
				emit_toml_aot_delta(cx, n, fr, &stack) or_return
			}
			continue
		}
		if n.base != tape.NO_NODE {
			push_section_children(cx, n.base, fr, &stack) or_return
		}
	}
	return nil
}

@(private)
push_section_child_frame :: proc(
	cx: ^Section_Cx,
	fr: Section_Frame,
	ch: edit.Handle,
	kn, vn: tape.Node_Index,
	is_obj_parent: bool,
	idx: int,
	aot_items: []Aot_Item,
	stack: ^[dynamic]Section_Frame,
	renamed_to := "",
) -> edit.Error {
	child := fr
	child.h = ch
	if is_obj_parent && kn != tape.NO_NODE {
		k := edit.decode_node_text_tmp(cx.doc, kn, cx.allocator) or_return
		defer edit.free_tmp_text(k, cx.allocator)
		child.parent_path = fr.path_pref
		child.parent_out_path = fr.out_path_pref
		child.parent_owner_sec = fr.owner_sec
		child.parent_dot_pref = fr.dot_pref
		child.path_pref = join_dotted_path(cx, fr.path_pref, k.text) or_return
		out_key := renamed_to if len(renamed_to) > 0 else k.text
		kb := make([dynamic]u8, 0, len(out_key) + 2, cx.allocator) or_return
		toml_spell_key(out_key, &kb) or_return
		child.leaf_key = string(kb[:])
		if len(renamed_to) > 0 || fr.out_path_pref != fr.path_pref {
			child.out_path_pref = join_dotted_path(cx, fr.out_path_pref, out_key) or_return
		} else {
			child.out_path_pref = child.path_pref
		}
		if tape.style(cx.doc, vn) == .Dotted {
			child.dot_pref = join_dotted_path(cx, fr.dot_pref, out_key) or_return
		} else {
			child.owner_sec, child.dot_pref = child.path_pref, ""
		}
	} else if !is_obj_parent && idx >= 0 && idx < len(aot_items) {
		child.span_lo, child.span_hi, child.owner_sec, child.dot_pref = aot_items[idx].lo, aot_items[idx].hi, fr.path_pref, ""
	}
	append(stack, child) or_return
	return nil
}

@(private = "file")
push_section_children :: proc(cx: ^Section_Cx, base_c: tape.Node_Index, fr: Section_Frame, stack: ^[dynamic]Section_Frame) -> edit.Error {
	node := cx.doc.nodes[base_c]
	if node.kind < .Array {
		return nil
	}
	is_inline := tape.style(cx.doc, base_c) == .Flow
	aot_items: [dynamic]Aot_Item
	defer delete(aot_items)
	if node.kind == .Array && !is_inline {
		ensure_toml_sections(cx) or_return
		aot_items = collect_aot_items(cx, fr.path_pref, fr.span_lo, fr.span_hi, nil) or_return
	}
	rd := edit.base_reader(cx.ov)
	c, p, cerr := tape.children(rd, base_c, cx.allocator)
	if cerr != nil {
		return cerr
	}
	defer tape.destroy_children(&c)
	if p != .Found {
		return nil
	}
	child_base := fr
	checked_inline := false
	for idx := 0; ; idx += 1 {
		kn, vn, np := tape.next_child(rd, &c)
		if np != .Found {
			break
		}
		if ch, _, ed := edit.find_edited_child(cx.ov, vn); ed {
			if is_inline && !checked_inline {
				checked_inline = true
				child_base.in_inline = true
				child_base.inline_is_obj = node.kind == .Object
				if c_lo, c_hi, cok := edit.node_byte_span(cx.doc, base_c); cok && c_hi >= c_lo + 2 {
					child_base.inline_multiline = detect_inline_multiline_spans(cx, c_lo, c_hi, node.kind == .Object, base_c) or_return
				}
			}
			push_section_child_frame(cx, child_base, ch, kn, vn, node.kind == .Object, idx, aot_items[:], stack) or_return
		}
	}
	return nil
}

@(private = "file")
emit_section_replace :: proc(cx: ^Section_Cx, h: edit.Handle, n: ^edit.Edit_Node, fr: Section_Frame) -> edit.Error {
	if n.base == tape.NO_NODE {
		return nil
	}
	if n.val.kind == .Null || n.val.kind == .None {
		return edit.refuse(.Unspellable_Value, "TOML has no null value")
	}
	base_kind := cx.doc.nodes[n.base].kind
	if (base_kind == .Object || base_kind == .Array) && tape.style(cx.doc, n.base) != .Flow {
		if base_kind == .Array && n.val.kind == .Array && len(n.elems) == 0 && len(fr.leaf_key) > 0 {
			return emit_toml_aot_replace_empty(cx, n.base, fr)
		}
		msg := "replacing a TOML array of tables requires reflow" if base_kind == .Array else "replacing a TOML header table requires reflow"
		return reflow_or_refuse(cx, msg)
	}
	lo, hi, ok := edit.node_byte_span(cx.doc, n.base)
	if !ok {
		return edit.refuse(.Bad_Handle, "cannot locate base value span")
	}
	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	spell_toml_val(cx, h, &buf) or_return
	edit.push_splice(cx.splices, lo, hi, buf[:], n.base, subtree_only = true) or_return
	if len(n.facts) > 0 {
		emit_section_facts(cx, h, n, fr) or_return
	}
	return nil
}

@(private = "file")
emit_section_facts :: proc(cx: ^Section_Cx, h: edit.Handle, n: ^edit.Edit_Node, fr: Section_Frame) -> edit.Error {
	if n.base == tape.NO_NODE {
		return nil
	}
	lo, hi, ok := edit.node_byte_span(cx.doc, n.base)
	if !ok {
		return nil
	}
	stmt_ls := edit.line_start(cx.src, lo)
	cmt_hi := hi
	nd := cx.doc.nodes[n.base]
	bst := tape.style(cx.doc, n.base)
	if (nd.kind == .Object || nd.kind == .Array) && bst == .Block {
		hdr_end := nd.lo if nd.kind == .Object else (cx.doc.nodes[n.base + 1].lo if int(n.base) + 1 < len(cx.doc.nodes) else u64(0))
		if hdr_end > 0 && hdr_end <= u64(len(cx.src)) && cx.src[hdr_end - 1] == ']' {
			cmt_hi = hdr_end
		}
	}
	need_respell := false
	style_override := tape.Style.None
	tag_override := ""
	for f in n.facts {
		#partial switch f.kind {
		case .Comment, .Comment_Inline:
			if fr.in_inline_delta {
				continue
			}
			if (bst == .Implicit || bst == .Dotted) && (nd.kind == .Object || nd.kind == .Array) && (f.kind == .Comment_Inline || (f.kind == .Comment && bst == .Implicit && !f.deleted)) {
				return edit.refuse(.Fact_No_Place, "TOML implicit/dotted table has no header line for comment", lo)
			}
			emit_toml_comment(cx, n.base, f, stmt_ls, lo, cmt_hi, fr) or_return
		case .Comment_Foot:
			emit_toml_foot_comment(cx, n.base, f, lo, hi, fr) or_return
		case .Tag:
			if f.deleted {
				if n.state != .Replaced {
					need_respell = true
				}
				continue
			}
			if len(f.values) == 0 {
				return edit.refuse(.Fact_No_Place, "TOML tag requires a datetime type name", lo)
			}
			if edit.node_kind(cx.ov, h) != .String {
				return edit.refuse(.Fact_No_Place, "TOML tag applies only to a datetime string", lo)
			}
			tag_override = f.values[0]
			if n.state != .Replaced {
				need_respell = true
			}
		case .Style:
			if f.deleted || f.style == .None {
				if n.state != .Replaced {
					bk := cx.doc.nodes[n.base].kind
					if (bk == .String && bst != .None && bst != .Double && bst != .Plain) ||
						(bk == .Number && (bst == .Hex || bst == .Octal || bst == .Binary)) {
						need_respell = true
					}
				}
			} else {
				if (nd.kind == .Object || nd.kind == .Array) && bst != .None && f.style != bst {
					if (f.style == .Flow || f.style == .Block || f.style == .Dotted || f.style == .Implicit) && !(bst == .Implicit && f.style == .Block) {
						return reflow_or_refuse(cx, "changing TOML container style requires reflow")
					}
				}
				style_override = f.style
				if n.state != .Replaced {
					need_respell = true
				}
			}
		case:
			if !f.deleted {
				cx.dropped += {f.kind}
			}
		}
	}
	if need_respell {
		buf := make([dynamic]u8, 0, 32, cx.allocator) or_return
		toml_spell_value(cx.spec, cx.ov, h, &buf, style_override, tag_override, cx.allocator, budget = cx.opts.budget) or_return
		edit.push_splice(cx.splices, lo, hi, buf[:], n.base, subtree_only = true) or_return
	}
	return nil
}

@(private = "file")
emit_toml_comment :: proc(cx: ^Section_Cx, node: tape.Node_Index, f: edit.Fact_Override, stmt_ls, val_lo, val_hi: u64, fr: Section_Frame) -> edit.Error {
	existing := edit.collect_base_facts(cx.doc, node, f.kind, cx.allocator) or_return
	defer delete(existing)
	inline := f.kind == .Comment_Inline
	if f.deleted || len(f.values) == 0 {
		for bf in existing {
			lo, hi := edit.comment_delete_span(cx.src, bf.lo, bf.lo + u64(bf.n), inline)
			edit.push_splice(cx.splices, lo, hi, base_node = node, full_rewalk = true) or_return
		}
		return nil
	}
	anchor := val_hi if inline else stmt_ls
	if fr.in_inline {
		if !fr.inline_multiline || (fr.inline_is_obj && cx.spec != .Toml_1_1) {
			msg := "cannot place comment inside TOML 1.0 inline table" if (fr.inline_is_obj && cx.spec != .Toml_1_1) else "cannot place comment inside single-line TOML inline container"
			return edit.refuse(.Fact_No_Place, msg, val_lo)
		}
		if !inline {
			if !fr.inline_is_obj && !edit.first_on_line(cx.src, val_lo) {
				return edit.refuse(.Fact_No_Place, "cannot place head comment mid-line inside TOML inline container", val_lo)
			}
		} else {
			q := edit.skip_hws(cx.src, val_hi, u64(len(cx.src)))
			if q < u64(len(cx.src)) && cx.src[q] == ',' {
				anchor = q + 1
				q = edit.skip_hws(cx.src, anchor, u64(len(cx.src)))
			}
			if q < u64(len(cx.src)) && cx.src[q] != '\n' && cx.src[q] != '\r' && cx.src[q] != '#' {
				return edit.refuse(.Fact_No_Place, "cannot place inline comment before another item on the same line", val_hi)
			}
		}
	}
	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	has_existing := len(existing) > 0
	append_toml_comments(cx, f.values, f.padded, inline, &buf, anchor, lead_space = !has_existing) or_return
	lo, hi := anchor, anchor
	if has_existing {
		last := existing[len(existing) - 1]
		lo = existing[0].lo if inline else edit.line_start(cx.src, existing[0].lo)
		hi = last.lo + u64(last.n) if inline else edit.next_line(cx.src, last.lo + u64(last.n))
	}
	edit.push_splice(cx.splices, lo, hi, buf[:], node, full_rewalk = true) or_return
	return nil
}

@(private = "file")
emit_toml_foot_comment :: proc(cx: ^Section_Cx, node: tape.Node_Index, f: edit.Fact_Override, lo, hi: u64, fr: Section_Frame) -> edit.Error {
	existing := edit.collect_base_facts(cx.doc, node, .Comment_Foot, cx.allocator) or_return
	defer delete(existing)
	if f.deleted || len(f.values) == 0 {
		for bf in existing {
			edit.push_splice(cx.splices, edit.line_start(cx.src, bf.lo), edit.next_line(cx.src, bf.lo + u64(bf.n)), base_node = node, full_rewalk = true) or_return
		}
		return nil
	}
	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	if len(existing) > 0 {
		last := existing[len(existing) - 1]
		clo := edit.line_start(cx.src, existing[0].lo)
		chi := edit.next_line(cx.src, last.lo + u64(last.n))
		append_toml_comments(cx, f.values, f.padded, false, &buf, clo) or_return
		edit.push_splice(cx.splices, clo, chi, buf[:], node, full_rewalk = true) or_return
		return nil
	}
	nd := cx.doc.nodes[node]
	st := tape.style(cx.doc, node)
	if node == tape.ROOT {
		eof := u64(len(cx.src))
		if eof > 0 && cx.src[eof - 1] != '\n' {
			append(&buf, cx.eol) or_return
		}
		append_toml_comments(cx, f.values, f.padded, false, &buf, eof) or_return
		edit.push_splice(cx.splices, eof, eof, buf[:], node, full_rewalk = true, end_insert = true) or_return
		return nil
	}
	if (nd.kind == .Object || nd.kind == .Array) && st == .Flow {
		is_obj := nd.kind == .Object
		if (is_obj && cx.spec != .Toml_1_1) || hi < lo + 2 {
			return edit.refuse(.Fact_No_Place, "TOML inline container cannot hold a foot comment", lo)
		}
		if !(detect_inline_multiline_spans(cx, lo, hi, is_obj, node) or_return) {
			return edit.refuse(.Fact_No_Place, "single-line TOML inline container cannot hold a foot comment", lo)
		}
		close_ls := edit.line_start(cx.src, hi - 1)
		if close_ls > lo && cx.src[close_ls - 1] != '\n' {
			append(&buf, cx.eol) or_return
		}
		append_toml_comments(cx, f.values, f.padded, false, &buf, close_ls) or_return
		edit.push_splice(cx.splices, close_ls, close_ls, buf[:], node, full_rewalk = true) or_return
		return nil
	}
	// Header table / AoT: allowed when its body reaches EOF (ignoring trailing whitespace).
	tail := hi
	for tail < u64(len(cx.src)) && (cx.src[tail] == ' ' || cx.src[tail] == '\t' || cx.src[tail] == '\r' || cx.src[tail] == '\n') {
		tail += 1
	}
	if (nd.kind == .Object || nd.kind == .Array) && st == .Block && tail == u64(len(cx.src)) {
		eof := u64(len(cx.src))
		if eof > 0 && cx.src[eof - 1] != '\n' {
			append(&buf, cx.eol) or_return
		}
		append_toml_comments(cx, f.values, f.padded, false, &buf, eof) or_return
		edit.push_splice(cx.splices, eof, eof, buf[:], node, full_rewalk = true, end_insert = true) or_return
		return nil
	}
	_ = fr
	return edit.refuse(.Fact_No_Place, "TOML table has no foot comment placement", lo)
}
