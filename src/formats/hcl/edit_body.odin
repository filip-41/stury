package hcl

import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Surgical body-level and `STYLE_IMPLICIT` block/label-map delta splicing.

@(private = "file")
find_last_block_in_subtree :: proc(doc: ^tape.Document, node: tape.Node_Index, leaves: ^[dynamic]tape.Node_Index, scratch: runtime.Allocator) -> (best_blk: tape.Node_Index, best_hi: u64, ok: bool, err: edit.Error) {
	clear(leaves)
	if lok := collect_block_leaves(doc, node, leaves, scratch) or_return; !lok {
		return tape.NO_NODE, 0, false, nil
	}
	best_blk = tape.NO_NODE
	for leaf in leaves^ {
		hi, cok := close_end(doc, leaf)
		if !cok || hi <= doc.nodes[leaf].lo {
			return tape.NO_NODE, 0, false, nil
		}
		if best_blk == tape.NO_NODE || hi > best_hi {
			best_blk = leaf
			best_hi = hi
		}
	}
	return best_blk, best_hi, best_blk != tape.NO_NODE, nil
}

// Splices a renamed double-quoted block label at header token index `label_idx` on every leaf `STYLE_BLOCK` under `node`.
@(private = "file")
collect_rename_label_splices :: proc(
	scx: ^Splice_Ctx,
	node: tape.Node_Index,
	label_idx: int,
	quoted_label: []u8,
) -> (can_splice: bool, err: edit.Error) {
	doc := scx.ov.base
	leaves := make([dynamic]tape.Node_Index, scx.scratch)
	defer delete(leaves)
	if lok := collect_block_leaves(doc, node, &leaves, scx.scratch) or_return; !lok {
		return false, nil
	}
	hdr_spans := make([dynamic]edit.Byte_Range, scx.scratch)
	defer delete(hdr_spans)
	for leaf in leaves {
		_, hok := parse_block_header_spans(doc.src, doc.nodes[leaf].lo, &hdr_spans) or_return
		if !hok || label_idx >= len(hdr_spans) {
			return false, nil
		}
		sp := hdr_spans[label_idx]
		edit.push_splice(scx.splices, sp.lo, sp.hi, quoted_label, leaf, full_rewalk = true) or_return
	}
	return true, nil
}

// Emits deletion splice(s) for a `STYLE_BLOCK` or `STYLE_IMPLICIT` block subtree rooted at `node` inside `parent_body`.
@(private = "file")
collect_delete_block_tree :: proc(scx: ^Splice_Ctx, node: tape.Node_Index, parent_body: tape.Node_Index) -> (can_splice: bool, err: edit.Error) {
	doc := scx.ov.base
	leaves := make([dynamic]tape.Node_Index, scx.scratch)
	defer delete(leaves)
	if lok := collect_block_leaves(doc, node, &leaves, scx.scratch) or_return; !lok {
		return false, nil
	}
	hdr_spans := make([dynamic]edit.Byte_Range, scx.scratch)
	defer delete(hdr_spans)
	for leaf in leaves {
		nd := doc.nodes[leaf]
		block_line_lo := max(edit.line_start(doc.src, nd.lo), scx.bom_len)
		if parent_body != tape.ROOT && block_line_lo <= doc.nodes[parent_body].lo {
			return false, nil
		}
		// Reject single-line nested blocks sharing a line with an enclosing `{`, preceding `}`, or closing `*/`.
		_, hok := parse_block_header_spans(doc.src, nd.lo, &hdr_spans) or_return
		if !hok {
			return false, nil
		}
		close_hi, cok := close_end(doc, leaf)
		if !cok || close_hi <= nd.lo || !line_tail_clean(doc.src, close_hi) {
			return false, nil
		}
		del_lo := edit.leading_comment_line_lo(doc, leaf, block_line_lo, body_min_bound(doc, parent_body, scx.bom_len))
		del_hi := edit.next_line(doc.src, close_hi)
		edit.push_splice(scx.splices, del_lo, del_hi, base_node = leaf, full_rewalk = true) or_return
	}
	return true, nil
}

// Formats an inserted `.Object` handle `blk_h` as a real HCL2 block with `prefix_spans` + `extra_labels` into `out`.
@(private = "file")
append_formatted_block :: proc(
	out: ^[dynamic]u8,
	scx: ^Splice_Ctx,
	blk_h: edit.Handle,
	src: []u8,
	prefix_spans: []edit.Byte_Range,
	extra_labels: []string,
	block_indent: []u8,
	child_indent: []u8,
	wopts: Write_Options,
	leading_blank: bool,
	allow_block_style := false,
) -> (can_splice: bool, err: edit.Error) {
	blk_node, ok := edit.get_node(scx.ov, blk_h)
	if !ok {
		return false, nil
	}
	for f in blk_node.facts {
		if f.deleted {
			continue
		}
		if allow_block_style && f.kind == .Style && f.style == .Block {
			continue
		}
		return false, nil
	}
	tmp_doc := edit.materialize_subtree(scx.ov, blk_h, tape.NO_NODE, {
		target_format     = as(scx.spec),
		key_spelling_mask = SPELLING_EXPR_KEY,
	}, scx.scratch) or_return
	defer tape.destroy_document(&tmp_doc)
	if len(tmp_doc.nodes) == 0 || tmp_doc.nodes[tape.ROOT].kind != .Object {
		return false, nil
	}
	if tmp_doc.present & tape.COMMENTS != {} {
		for f in tape.facts_of(&tmp_doc, tape.ROOT) {
			if f.kind == .Comment || f.kind == .Comment_Inline {
				return false, nil
			}
		}
	}
	body_bytes, w_dropped, werr := write(&tmp_doc, scx.spec, wopts, scx.scratch)
	if werr != nil {
		if aerr, is_oom := werr.(runtime.Allocator_Error); is_oom {
			return false, aerr
		}
		return false, nil
	}
	defer delete(body_bytes, scx.scratch)
	scx.dropped += w_dropped
	if len(child_indent) > 0 && contains_heredoc_opener(body_bytes) {
		return false, nil
	}
	for lbl in extra_labels {
		if !utf8.valid_string(lbl) {
			return false, edit.refuse(.Bad_Name, "HCL block label must be valid UTF-8")
		}
	}

	eol := scx.eol
	if leading_blank {
		append(out, eol) or_return
	}
	append(out, ..block_indent) or_return
	append(out, ..src[prefix_spans[0].lo:prefix_spans[0].hi]) or_return
	for sp in prefix_spans[1:] {
		append(out, ' ') or_return
		append(out, ..src[sp.lo:sp.hi]) or_return
	}
	for lbl in extra_labels {
		append(out, ' ') or_return
		config.append_double_quoted(out, lbl, false, escape_hcl_templates = true) or_return
	}
	if len(body_bytes) == 0 {
		append(out, " {}") or_return
		append(out, eol) or_return
		return true, nil
	}
	append(out, " {") or_return
	append(out, eol) or_return
	if ind_ok := append_indented_lines(out, body_bytes, child_indent, eol, skip_blank = true, indent_first = true) or_return; !ind_ok {
		return false, nil
	}
	if body_bytes[len(body_bytes) - 1] != '\n' {
		append(out, eol) or_return
	}
	append(out, ..block_indent) or_return
	append(out, '}') or_return
	append(out, eol) or_return
	return true, nil
}

// Peels `rem_labels` nested label-map `.Object` layers from an inserted handle and emits formatted HCL block(s).
@(private = "file")
append_inserted_label_tree :: proc(
	out: ^[dynamic]u8,
	scx: ^Splice_Ctx,
	h: edit.Handle,
	rem_labels: int,
	src: []u8,
	prefix_spans: []edit.Byte_Range,
	extra_labels: ^[dynamic]string,
	block_indent: []u8,
	child_indent: []u8,
	wopts: Write_Options,
	leading_blank: bool,
) -> (can_splice: bool, err: edit.Error) {
	if rem_labels == 0 {
		return append_formatted_block(out, scx, h, src, prefix_spans, extra_labels[:], block_indent, child_indent, wopts, leading_blank)
	}
	n, ok := edit.get_node(scx.ov, h)
	if !ok || len(n.facts) > 0 || n.state != .Replaced || n.val.kind != .Object {
		return false, nil
	}
	order_err: edit.Error
	sub_members, sub_owned := edit.effective_members(scx.ov, h, scx.scratch, &order_err) or_return
	defer edit.destroy_effective_members(sub_members, sub_owned, scx.scratch)
	if order_err != nil {
		return false, order_err
	}
	if len(sub_members) == 0 {
		return false, nil
	}
	check_duplicate_member_keys(scx.ov.base, sub_members, scx.scratch) or_return
	for sm in sub_members {
		append(extra_labels, sm.key) or_return
		sub_ok, serr := append_inserted_label_tree(out, scx, sm.handle, rem_labels - 1, src, prefix_spans, extra_labels, block_indent, child_indent, wopts, leading_blank)
		pop(extra_labels)
		if serr != nil {
			return false, serr
		}
		if !sub_ok {
			return false, nil
		}
	}
	return true, nil
}

// Surgical body-level delta splicing for root (`is_root == true`) and any `STYLE_BLOCK` object (`is_root == false`):
// supports in-place attribute insert (before closing `}` / EOF), attribute rename, attribute delete, and block delete.
@(private)
collect_body_delta_splices :: proc(
	scx: ^Splice_Ctx,
	body_h: edit.Handle,
	body_node: tape.Node_Index,
	is_root: bool,
) -> (can_splice: bool, err: edit.Error) {
	ov := scx.ov
	doc := ov.base
	scratch := scx.scratch
	eol := scx.eol

	order_err: edit.Error
	members, owned_keys := edit.effective_members(ov, body_h, scratch, &order_err) or_return
	defer edit.destroy_effective_members(members, owned_keys, scratch)
	if order_err != nil {
		return false, order_err
	}
	check_duplicate_member_keys(doc, members, scratch) or_return

	n_base, lerr := hcl_child_count(doc, body_node, scratch)
	if lerr != nil {
		return false, lerr
	}
	survived := make([]bool, n_base, scratch)
	defer delete(survived, scratch)

	insert_buf := make([dynamic]u8, scratch)
	defer delete(insert_buf)

	// Determine insertion target and indentation for a `STYLE_BLOCK` body if any new members are appended.
	child_indent: []u8
	block_indent: []u8
	detected_wopts := hcl_write_opts(scx.opts)
	synth_indent_buf: [64]u8
	ins_at: u64 = u64(len(doc.src))
	single_line_empty_block := false
	has_inserts := false
	for m in members {
		if m.is_inserted {
			has_inserts = true
			break
		}
	}
	if has_inserts && !is_root {
		bn := doc.nodes[body_node]
		close_hi, cok := close_end(doc, body_node)
		if !cok || close_hi <= bn.lo + 1 {
			return false, nil
		}
		close_brace := close_hi - 1
		if doc.src[close_brace] != '}' {
			return false, nil
		}
		close_ls := edit.line_start(doc.src, close_brace)
		if edit.skip_hws(doc.src, close_ls, close_brace) == close_brace {
			block_indent = doc.src[close_ls:close_brace]
			ins_at = close_ls
		} else if edit.skip_hws(doc.src, bn.lo + 1, close_brace) == close_brace {
			// Single-line empty block like `locals {}` -> expand cleanly to multi-line.
			block_indent = transmute([]u8)edit.line_indent(doc.src, bn.lo)
			ins_at = close_brace
			single_line_empty_block = true
		} else {
			// Non-empty single-line block like `block { a = 1 }` -> full rewrite.
			return false, nil
		}
		dok: bool
		child_indent, detected_wopts, dok = detect_block_indents(doc, body_node, block_indent, synth_indent_buf[:], scx.opts, scratch) or_return
		if !dok {
			return false, nil
		}
	}

	prev_base_idx := -1
	saw_insert := false
	for m in members {
		if m.is_inserted {
			if m.base_idx >= 0 {
				return false, nil
			}
			if !is_hcl_ident(m.key) {
				return false, edit.refuse(.Bad_Name, "HCL attribute key must be a valid identifier")
			}
			ins_node, has_ins := edit.get_node(ov, m.handle)
			is_ins_block := false
			has_ins_comments := false
			if has_ins && len(ins_node.facts) > 0 {
				for f in ins_node.facts {
					if f.deleted {
						continue
					}
					if f.kind == .Comment {
						edit.validate_comment_lines(f.values, false) or_return
						has_ins_comments = true
						continue
					}
					if f.kind == .Style && f.style == .Block && edit.node_kind(ov, m.handle) == .Object {
						is_ins_block = true
						continue
					}
					if f.kind == .Template_Syntax || (f.kind == .Style && hcl_style_ok(f.style)) {
						continue
					}
					return false, nil
				}
			}
			if is_ins_block && has_ins_comments {
				return false, nil
			}
			saw_insert = true
			if has_ins_comments {
				edit.append_line_comments(&insert_buf, ins_node.facts[:], "#", child_indent, eol) or_return
			}
			if is_ins_block {
				blk_child_buf: [64]u8
				blk_child_ind: []u8
				blk_wopts := detected_wopts
				step_n := int(detected_wopts.indent) if detected_wopts.indent > 0 else 2
				if detected_wopts.tab {
					if len(child_indent) + 1 > len(blk_child_buf) {
						return false, nil
					}
					copy(blk_child_buf[:len(child_indent)], child_indent)
					blk_child_buf[len(child_indent)] = '\t'
					blk_child_ind = blk_child_buf[:len(child_indent) + 1]
				} else {
					if len(child_indent) + step_n > len(blk_child_buf) {
						return false, nil
					}
					copy(blk_child_buf[:len(child_indent)], child_indent)
					for k in 0 ..< step_n {
						blk_child_buf[len(child_indent) + k] = ' '
					}
					blk_child_ind = blk_child_buf[:len(child_indent) + step_n]
				}
				prefix_sp := [1]edit.Byte_Range{{lo = 0, hi = u64(len(m.key))}}
				bok := append_formatted_block(&insert_buf, scx, m.handle, transmute([]u8)m.key, prefix_sp[:], nil, child_indent, blk_child_ind, blk_wopts, false, allow_block_style = true) or_return
				if !bok {
					return false, nil
				}
				continue
			}
			vbuf := make([dynamic]u8, scratch)
			defer delete(vbuf)
			sp_ok := hcl_spell_value(scx, m.handle, &vbuf, tape.NO_NODE, false) or_return
			if !sp_ok {
				return false, nil
			}
			append(&insert_buf, ..child_indent) or_return
			append(&insert_buf, m.key) or_return
			append(&insert_buf, " = ") or_return
			ind_ok := append_indented_lines(&insert_buf, vbuf[:], child_indent, eol) or_return
			if !ind_ok {
				return false, nil
			}
			append(&insert_buf, eol) or_return
			continue
		}
		// Positional insert before an existing base member or reordered members -> full document spell.
		if saw_insert || m.base_idx < prev_base_idx {
			return false, nil
		}
		prev_base_idx = m.base_idx
		if m.base_idx >= 0 && m.base_idx < len(survived) {
			survived[m.base_idx] = true
		}

		if m.renamed {
			vt := doc.nodes[m.base_val]
			if vt.kind > .Plain && (vt.spelling & tape.CONTAINER_STYLE) != STYLE_LITERAL {
				return false, nil
			}
			if !is_hcl_ident(m.key) {
				return false, edit.refuse(.Bad_Name, "HCL attribute key must be a valid identifier")
			}
			kt := doc.nodes[m.base_key]
			k_lo, k_hi := hcl_value_span(doc.src, kt)
			kbuf := make([dynamic]u8, scratch)
			append(&kbuf, m.key) or_return
			edit.push_splice(scx.splices, k_lo, k_hi, kbuf[:], m.base_key, full_rewalk = true) or_return
		}

		if m.handle != edit.NO_HANDLE {
			sub_ok := collect_splices(scx, m.handle, false, body_node, 0) or_return
			if !sub_ok {
				return false, nil
			}
		}
	}

	// Emit deletions for removed attributes or blocks inside this body.
	if n_base > 0 {
		reader := tape.Reader{doc = doc}
		c, _, cerr := tape.children(reader, body_node, scratch, .All)
		if cerr != nil {
			return false, cerr
		}
		defer tape.destroy_children(&c)
		idx := 0
		for {
			kn, vn, np := tape.next_child(reader, &c, .All)
			if np != .Found {
				break
			}
			if idx < len(survived) && !survived[idx] {
				vt := doc.nodes[vn]
				if vt.kind > .Plain && (vt.spelling & tape.CONTAINER_STYLE) != STYLE_LITERAL {
					bok := collect_delete_block_tree(scx, vn, body_node) or_return
					if !bok {
						return false, nil
					}
				} else {
					kt := doc.nodes[kn]
					_, val_hi, vok := hcl_node_byte_span(doc, vn)
					if !vok {
						return false, nil
					}
					line_lo := max(edit.line_start(doc.src, kt.lo), scx.bom_len)
					if edit.skip_hws(doc.src, line_lo, kt.lo) != kt.lo || !line_tail_clean(doc.src, val_hi) {
						return false, nil
					}
					if !is_root && line_lo <= doc.nodes[body_node].lo {
						return false, nil
					}
					line_hi := edit.next_line(doc.src, val_hi)
					del_lo := edit.leading_comment_line_lo(doc, vn, line_lo, body_min_bound(doc, body_node, scx.bom_len))
					edit.push_splice(scx.splices, del_lo, line_hi, base_node = vn, full_rewalk = true) or_return
				}
			}
			idx += 1
		}
	}

	if len(insert_buf) > 0 {
		full_ins := make([dynamic]u8, scratch)
		if is_root {
			if edit.need_leading_eol(doc.src, scx.splices^[:], ins_at, scx.bom_len) {
				append(&full_ins, eol) or_return
			}
			append(&full_ins, ..insert_buf[:]) or_return
			edit.push_splice(scx.splices, ins_at, ins_at, full_ins[:], tape.ROOT, full_rewalk = true, end_insert = true) or_return
		} else {
			if single_line_empty_block {
				append(&full_ins, eol) or_return
			}
			append(&full_ins, ..insert_buf[:]) or_return
			if single_line_empty_block && len(block_indent) > 0 {
				append(&full_ins, ..block_indent) or_return
			}
			edit.push_splice(scx.splices, ins_at, ins_at, full_ins[:], body_node, full_rewalk = true) or_return
		}
	}

	return true, nil
}

// Surgical block deletion, in-place block label rename, and sibling/tail block insertion on `STYLE_IMPLICIT`
// label-map objects (`is_obj == true`) and promoted repeated-block arrays (`is_obj == false`).
@(private)
collect_implicit_delta_splices :: proc(
	scx: ^Splice_Ctx,
	container_h: edit.Handle,
	base_node: tape.Node_Index,
	parent_body: tape.Node_Index,
	label_depth: int,
	is_obj: bool,
) -> (can_splice: bool, err: edit.Error) {
	ov := scx.ov
	doc := ov.base
	scratch := scx.scratch
	eol := scx.eol

	es := load_effective_slots(ov, container_h, is_obj, scratch) or_return
	defer destroy_effective_slots(&es, scratch)

	// Label maps need >= 1 surviving sibling; promoted block arrays need >= 2 so HCL re-parsing stays an array.
	eff_count := effective_slots_len(&es)
	if eff_count < (1 if is_obj else 2) {
		return false, nil
	}

	n_base, lerr := hcl_child_count(doc, base_node, scratch)
	if lerr != nil {
		return false, lerr
	}
	survived := make([]bool, n_base, scratch)
	defer delete(survived, scratch)

	prev_base_idx := -1
	saw_insert := false
	has_inserts := false
	any_survived := false
	for i in 0 ..< eff_count {
		sl := effective_slot_at(&es, i)
		if sl.is_inserted {
			if sl.base_idx >= 0 {
				return false, nil
			}
			saw_insert = true
			has_inserts = true
			continue
		}
		if saw_insert || sl.base_idx < prev_base_idx {
			return false, nil
		}
		prev_base_idx = sl.base_idx
		if sl.base_idx >= 0 && sl.base_idx < len(survived) {
			survived[sl.base_idx] = true
			any_survived = true
		}
		if is_obj && sl.renamed {
			if !utf8.valid_string(sl.key) {
				return false, edit.refuse(.Bad_Name, "HCL block label must be valid UTF-8")
			}
			vt := doc.nodes[sl.base_val]
			if (vt.spelling & tape.CONTAINER_STYLE) == STYLE_IMPLICIT && sl.handle != edit.NO_HANDLE {
				return false, nil
			}
			lbuf := make([dynamic]u8, scratch)
			config.append_double_quoted(&lbuf, sl.key, false, escape_hcl_templates = true) or_return
			rok := collect_rename_label_splices(scx, sl.base_val, label_depth + 1, lbuf[:]) or_return
			if !rok {
				return false, nil
			}
		}
		if sl.handle != edit.NO_HANDLE {
			sub_ok := collect_splices(scx, sl.handle, false, parent_body, label_depth + 1 if is_obj else 0) or_return
			if !sub_ok {
				return false, nil
			}
		}
	}

	last_blk := tape.NO_NODE
	last_hi: u64
	reader := tape.Reader{doc = doc}
	c, _, cerr := tape.children(reader, base_node, scratch, .All)
	if cerr != nil {
		return false, cerr
	}
	defer tape.destroy_children(&c)
	leaves := make([dynamic]tape.Node_Index, scratch)
	defer delete(leaves)
	idx := 0
	for {
		_, vn, np := tape.next_child(reader, &c, .All)
		if np != .Found {
			break
		}
		if idx < len(survived) && !survived[idx] {
			bok := collect_delete_block_tree(scx, vn, parent_body) or_return
			if !bok {
				return false, nil
			}
		} else if has_inserts {
			sub_blk, sub_hi, sub_ok := find_last_block_in_subtree(doc, vn, &leaves, scratch) or_return
			if !sub_ok {
				return false, nil
			}
			if last_blk == tape.NO_NODE || sub_hi > last_hi {
				last_blk = sub_blk
				last_hi = sub_hi
			}
		}
		idx += 1
	}

	if has_inserts {
		if !any_survived || last_blk == tape.NO_NODE || !line_tail_clean(doc.src, last_hi) {
			return false, nil
		}
		hdr_spans := make([dynamic]edit.Byte_Range, scratch)
		block_indent, hok := parse_block_header_spans(doc.src, doc.nodes[last_blk].lo, &hdr_spans) or_return
		if !hok || (len(hdr_spans) < label_depth + 2 if is_obj else len(hdr_spans) != label_depth + 1) {
			return false, nil
		}
		synth_buf: [64]u8
		child_indent, wopts, dok := detect_block_indents(doc, last_blk, block_indent, synth_buf[:], scx.opts, scratch) or_return
		if !dok {
			return false, nil
		}
		ins_at := edit.next_line(doc.src, last_hi)
		_, had_blank := edit.preceded_by_blank_line(doc.src, edit.line_start(doc.src, doc.nodes[last_blk].lo))
		leading_blank := parent_body == tape.ROOT && (is_obj || had_blank)

		ins_buf := make([dynamic]u8, scratch)
		if ins_at > 0 && doc.src[ins_at - 1] != '\n' {
			append(&ins_buf, eol) or_return
		}
		if is_obj {
			prefix_spans := hdr_spans[:label_depth + 1]
			rem_labels := len(hdr_spans) - 1 - (label_depth + 1)
			extra_labels := make([dynamic]string, scratch)
			for m in es.members {
				if !m.is_inserted {
					continue
				}
				append(&extra_labels, m.key) or_return
				fok, ferr := append_inserted_label_tree(&ins_buf, scx, m.handle, rem_labels, doc.src, prefix_spans, &extra_labels, block_indent, child_indent, wopts, leading_blank)
				pop(&extra_labels)
				if ferr != nil {
					return false, ferr
				}
				if !fok {
					return false, nil
				}
			}
		} else {
			for e in es.elems {
				if !e.is_inserted {
					continue
				}
				fok := append_formatted_block(&ins_buf, scx, e.handle, doc.src, hdr_spans[:], nil, block_indent, child_indent, wopts, leading_blank) or_return
				if !fok {
					return false, nil
				}
			}
		}
		edit.push_splice(scx.splices, ins_at, ins_at, ins_buf[:], base_node, full_rewalk = true) or_return
	}
	return true, nil
}
