package dotenv

import "base:runtime"
import "core:container/handle_map"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Lossless byte-preserving dotenv editing over `edit.Overlay` and `edit.splice_commit`.
// Preserves `export ` prefixes, comments, blank lines, quoting style, and every untouched byte
// on in-place edits, key renames, deletions, and insertions.

Overlay :: edit.Overlay

edit_init :: edit.init
edit_destroy :: edit.destroy

@(require_results)
commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (res: edit.Commit_Result, err: edit.Error) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Dotenv) or_return
	return commit_flat(ov, resolved, opts, allocator)
}

@(require_results)
commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Dotenv) or_return
	res = commit_flat(ov, resolved, opts, allocator) or_return
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {budget = opts.budget}, wrap_prefix = "K=", strip_nodes = 2) or_return
	return doc, res, nil
}

@(private = "file")
Edit_Cx :: struct {
	spec: Spec,
	opts: edit.Options,
}

@(private = "file")
DOTENV_COMMENT_SPEC :: edit.Line_Comment_Spec{
	prefix      = "#",
	indent_head = false,
}

@(private = "file")
dotenv_base_key :: proc "contextless" (doc: ^tape.Document, kn: tape.Node_Index) -> string #no_bounds_check {
	t := doc.nodes[kn]
	return string(tape.span_bytes(doc, t.lo, t.n))
}

@(private = "file")
dotenv_spell_cb :: proc(user: rawptr, ov: ^Overlay, out: ^[dynamic]u8, scratch: runtime.Allocator) -> (tape.Facts, edit.Error) {
	return dotenv_spell_doc((^Edit_Cx)(user), ov, out, scratch)
}

@(private = "file", require_results)
dotenv_reflow_or_refuse :: #force_inline proc(
	cx: ^Edit_Cx,
	ov: ^Overlay,
	doc: ^tape.Document,
	same_format: bool,
	msg: string,
	splices: ^[dynamic]edit.Splice,
	dropped: ^tape.Facts,
	scratch: runtime.Allocator,
) -> edit.Error {
	return edit.reflow_or_refuse(cx.opts.reflow, ov, doc, same_format, msg, splices, dropped, scratch, cx, dotenv_spell_cb)
}

@(private = "file", require_results)
commit_flat :: proc(ov: ^Overlay, spec: Spec, opts: edit.Options, allocator: runtime.Allocator) -> (res: edit.Commit_Result, err: edit.Error) {
	cx := Edit_Cx{spec = spec, opts = opts}
	tc := edit.Text_Composer{
		target        = as(spec),
		extra_clean   = !opts.reflow,
		req_root      = .End,
		validate      = dotenv_edit_validate,
		validate_data = &cx,
		fast_emit     = dotenv_fast_emit,
		struct_emit   = dotenv_struct_emit,
		user          = &cx,
	}
	return edit.run_text_commit(ov, &tc, opts, allocator)
}

@(private = "file", require_results)
dotenv_emit_value_splice :: proc(
	cx: ^Edit_Cx,
	ov: ^Overlay,
	doc: ^tape.Document,
	h: edit.Handle,
	child: ^edit.Edit_Node,
	base_val: tape.Node_Index,
	splices: ^[dynamic]edit.Splice,
	scratch: runtime.Allocator,
) -> edit.Error {
	vbuf := make([dynamic]u8, scratch)
	dotenv_spell_value(cx, ov, h, &vbuf, scratch) or_return
	val_lo, val_hi, _ := tape.node_raw_span(doc, base_val)
	subtree_only := child.val.kind != .Raw
	if val_hi < u64(len(doc.src)) && doc.src[val_hi] == '#' {
		is_quoted := len(vbuf) >= 2 && (vbuf[0] == '"' || vbuf[0] == '\'' || vbuf[0] == '`') && vbuf[len(vbuf) - 1] == vbuf[0]
		if !is_quoted {
			if len(vbuf) == 0 {
				append(&vbuf, `""`) or_return
			} else {
				append(&vbuf, ' ') or_return
			}
			subtree_only = false
		}
	}
	edit.push_splice(splices, val_lo, val_hi, vbuf[:], base_val, subtree_only = subtree_only) or_return
	return nil
}

@(private = "file")
dotenv_fast_emit :: proc(
	user: rawptr,
	ov: ^Overlay,
	doc: ^tape.Document,
	splices: ^[dynamic]edit.Splice,
	scratch: runtime.Allocator,
) -> (ok: bool, err: edit.Error) {
	cx := (^Edit_Cx)(user)
	if cx.opts.reflow || doc.format != as(cx.spec) || .Held in doc.flags || .Dropped in doc.flags ||
	   len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object {
		return false, nil
	}
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n, _ in handle_map.dynamic_iterate(&it) {
		if len(n.facts) > 0 {
			clear(splices)
			return false, nil
		}
		if n.base == tape.ROOT {
			if n.state == .Replaced {
				clear(splices)
				return false, nil
			}
			continue
		}
		if n.state == .Replaced && n.has_edits {
			if n.base == tape.NO_NODE || doc.nodes[n.base].role != .Value {
				clear(splices)
				return false, nil
			}
			dotenv_emit_value_splice(cx, ov, doc, n.handle, n, n.base, splices, scratch) or_return
		}
	}
	return len(splices^) > 0, nil
}

@(private = "file")
dotenv_struct_emit :: proc(
	user: rawptr,
	ov: ^Overlay,
	doc: ^tape.Document,
	eol: string,
	splices: ^[dynamic]edit.Splice,
	dropped: ^tape.Facts,
	scratch: runtime.Allocator,
) -> edit.Error {
	cx := (^Edit_Cx)(user)
	same_format, need_reflow := edit.struct_root_needs_reflow(ov, doc, as(cx.spec), cx.opts.reflow)
	if need_reflow {
		return dotenv_reflow_or_refuse(cx, ov, doc, same_format, "dotenv edit requires --reflow", splices, dropped, scratch)
	}
	root_node, _ := edit.get_node(ov, ov.root)

	order_err: edit.Error
	members, owned_keys := edit.effective_members(ov, ov.root, scratch, &order_err) or_return
	defer edit.destroy_effective_members(members, owned_keys, scratch)
	if order_err != nil {
		return order_err
	}

	base_list, _ := edit.collect_base_members(doc, tape.ROOT, scratch, dups = .Group) or_return
	survived := make([]bool, len(base_list), scratch) or_return

	// Keep every occurrence of a key that is still present. A deleted key loses all its occurrences; a rename keeps
	// only the targeted (last) occurrence, which the key splice rewrites, and deletes earlier duplicates; a value
	// edit splices the targeted occurrence and leaves earlier duplicates untouched.
	val_to_idx := make(map[tape.Node_Index]int, len(base_list), scratch) or_return
	surviving_keys := make(map[string]struct{}, max(len(members), 1), scratch) or_return
	for bm, idx in base_list {
		val_to_idx[bm.vn] = idx
	}
	for m in members {
		if m.is_inserted {
			continue
		}
		if m.renamed {
			if idx, ok := val_to_idx[m.base_val]; ok {
				survived[idx] = true
			}
		} else {
			surviving_keys[m.key] = {}
		}
	}
	for bm, idx in base_list {
		if dotenv_base_key(doc, bm.kn) in surviving_keys {
			survived[idx] = true
		}
	}

	bom_len := u64(spell.bom_length(doc.src))
	if len(root_node.facts) > 0 {
		edit.emit_line_comment_splices(doc, tape.ROOT, root_node.facts[:], 0, u64(len(doc.src)), true, eol, DOTENV_COMMENT_SPEC, splices, scratch) or_return
	}
	insert_buf := make([dynamic]u8, scratch)
	slots := make([dynamic]edit.Move_Slot, 0, len(members), scratch)
	ins_texts := make([dynamic][]u8, 0, 4, scratch)

	// Check monotonicity on logical `m.base_idx` (while resolving `bm_idx` via `m.base_val` for physical spans)
	// so earlier duplicates never trigger false reorders on append/in-place edits.
	prev_base_idx := -1
	saw_insert := false
	need_move := false
	resolved_bm := make([]int, len(members), scratch)
	for m, mi in members {
		resolved_bm[mi] = -1
		if m.is_inserted {
			if m.base_idx >= 0 {
				return dotenv_reflow_or_refuse(cx, ov, doc, same_format, "dotenv structural edit requires --reflow", splices, dropped, scratch)
			}
			ins_node, has_ins := edit.get_node(ov, m.handle)
			has_ins_head := false
			has_ins_inline := false
			if has_ins && len(ins_node.facts) > 0 {
				for f in ins_node.facts {
					if f.deleted {
						continue
					}
					if f.kind == .Comment {
						edit.validate_comment_lines(f.values, false) or_return
						has_ins_head = true
						continue
					}
					if f.kind == .Comment_Inline {
						edit.validate_comment_lines(f.values, true) or_return
						has_ins_inline = true
						continue
					}
					if f.kind == .Style {
						if f.style == .None || (edit.node_kind(ov, m.handle) == .String && (f.style == .Plain || f.style == .Single || f.style == .Double || f.style == .Literal)) {
							continue
						}
						return dotenv_reflow_or_refuse(cx, ov, doc, same_format, "dotenv unsupported style override requires --reflow", splices, dropped, scratch)
					}
					return dotenv_reflow_or_refuse(cx, ov, doc, same_format, "dotenv inserted comment/fact edit requires --reflow", splices, dropped, scratch)
				}
			}
			saw_insert = true
			line := make([dynamic]u8, scratch)
			if has_ins_head {
				edit.append_line_comments(&line, ins_node.facts[:], "#", nil, eol) or_return
			}
			dotenv_spell_key(m.key, &line) or_return
			append(&line, '=') or_return
			dotenv_spell_value(cx, ov, m.handle, &line, scratch) or_return
			if has_ins_inline {
				emitted_inline := false
				for f in ins_node.facts {
					if f.deleted || f.kind != .Comment_Inline || len(f.values) == 0 {
						continue
					}
					if emitted_inline {
						dropped^ += {.Comment_Inline}
						break
					}
					append(&line, " #") or_return
					if f.padded && len(f.values[0]) > 0 {
						append(&line, ' ') or_return
					}
					append(&line, f.values[0]) or_return
					emitted_inline = true
				}
			}
			append(&line, eol) or_return
			ins_i := len(ins_texts)
			append(&ins_texts, line[:]) or_return
			append(&slots, edit.Move_Slot{is_ins = true, ins_idx = ins_i}) or_return
			append(&insert_buf, ..line[:]) or_return
			continue
		}

		bm_idx := m.base_idx
		if m.base_val != tape.NO_NODE {
			if idx, ok := val_to_idx[m.base_val]; ok {
				bm_idx = idx
			}
		}
		if bm_idx < 0 || bm_idx >= len(base_list) {
			return dotenv_reflow_or_refuse(cx, ov, doc, same_format, "dotenv structural edit requires --reflow", splices, dropped, scratch)
		}
		if saw_insert || m.base_idx < prev_base_idx {
			need_move = true
		}
		prev_base_idx = m.base_idx
		resolved_bm[mi] = bm_idx
		survived[bm_idx] = true
		append(&slots, edit.Move_Slot{base_idx = bm_idx}) or_return

		if m.handle != edit.NO_HANDLE {
			if child, cok := edit.get_node(ov, m.handle); cok && len(child.facts) > 0 {
				if !edit.facts_only_comments(child.facts[:], true) {
					return dotenv_reflow_or_refuse(cx, ov, doc, same_format, "dotenv fact edit requires --reflow", splices, dropped, scratch)
				}
			}
		}
	}

	items := make([dynamic]edit.Byte_Range, 0, len(base_list) if need_move else 0, scratch)
	Del_Comment :: struct {
		base_idx: int,
		ins_idx:  int,
	}
	del_comments := make([dynamic]Del_Comment, 0, 0, scratch)
	if need_move {
		// Surgical line reordering is clean only when base has no duplicate keys and gaps hold whitespace only.
		r := tape.Reader{doc = doc}
		c_chk, _, cerr := tape.children(r, tape.ROOT, scratch)
		if cerr != nil {
			return cerr
		}
		has_dups := !c_chk.once
		tape.destroy_children(&c_chk)
		if has_dups {
			return dotenv_reflow_or_refuse(cx, ov, doc, same_format, "dotenv duplicate-key reorder requires --reflow", splices, dropped, scratch)
		}
		min_bound := bom_len
		for bm, idx in base_list {
			kt := doc.nodes[bm.kn]
			_, val_hi, _ := tape.node_raw_span(doc, bm.vn)
			line_lo := max(edit.line_start(doc.src, kt.lo), bom_len)
			head_lo := edit.leading_comment_line_lo(doc, bm.vn, line_lo, min_bound)
			item_hi := edit.next_line(doc.src, val_hi)
			if len(items) > 0 {
				prev_hi := items[len(items) - 1].hi
				if head_lo < prev_hi || !edit.range_only_ws(doc.src, prev_hi, head_lo) {
					return dotenv_reflow_or_refuse(cx, ov, doc, same_format, "dotenv reorder across floating comments requires --reflow", splices, dropped, scratch)
				}
			}
			if !survived[idx] && head_lo < line_lo {
				ins_i := len(ins_texts)
				append(&ins_texts, doc.src[head_lo:line_lo]) or_return
				append(&del_comments, Del_Comment{base_idx = idx, ins_idx = ins_i}) or_return
			}
			append(&items, edit.Byte_Range{lo = head_lo, hi = item_hi}) or_return
			min_bound = item_hi
		}
	}

	// Emit inner edits (key renames, value replacements, comment splices — value before inline comment so equal-offset EOF `[hi, hi)` splices order value first).
	for m, mi in members {
		if m.is_inserted {
			continue
		}
		bm_idx := resolved_bm[mi]
		if m.renamed {
			kbuf := make([dynamic]u8, scratch)
			dotenv_spell_key(m.key, &kbuf) or_return
			rename_kn := base_list[bm_idx].kn
			k_lo, k_hi, _ := tape.node_raw_span(doc, rename_kn)
			edit.push_splice(splices, k_lo, k_hi, kbuf[:], rename_kn) or_return
		}

		if m.handle != edit.NO_HANDLE {
			if child, cok := edit.get_node(ov, m.handle); cok {
				if child.state == .Replaced || (child.has_edits && len(child.facts) == 0) {
					dotenv_emit_value_splice(cx, ov, doc, m.handle, child, m.base_val, splices, scratch) or_return
				}
				if len(child.facts) > 0 {
					kt := doc.nodes[base_list[bm_idx].kn]
					_, val_hi, _ := tape.node_raw_span(doc, base_list[bm_idx].vn)
					edit.emit_line_comment_splices(doc, base_list[bm_idx].vn, child.facts[:], kt.lo, val_hi, false, eol, DOTENV_COMMENT_SPEC, splices, scratch) or_return
				}
			}
		}
	}

	if need_move && len(items) > 0 {
		for dc in del_comments {
			pos := len(slots)
			for s, si in slots {
				if !s.is_ins && s.base_idx > dc.base_idx {
					pos = si
					break
				}
			}
			inject_at(&slots, pos, edit.Move_Slot{is_ins = true, ins_idx = dc.ins_idx}) or_return
		}
		lead_buf := make([dynamic]u8, scratch)
		first_lo := items[0].lo
		w := 0
		for sp in splices^ {
			if sp.lo == first_lo && sp.hi == first_lo && sp.base_node == tape.ROOT && len(sp.moves) == 0 && .End_Insert not_in sp.flags {
				append(&lead_buf, ..sp.text) or_return
				continue
			}
			splices^[w] = sp
			w += 1
		}
		resize(splices, w)
		edit.emit_line_reorder_moves(doc.src, items[:], slots[:], ins_texts[:], eol, tape.ROOT, survived[len(items) - 1], splices, scratch, leading_text = lead_buf[:]) or_return
		clear(&insert_buf)
	} else {
		// Emit line deletions for every base occurrence of a key removed from the overlay.
		for bm, idx in base_list {
			if survived[idx] {
				continue
			}
			kt := doc.nodes[bm.kn]
			_, val_hi, _ := tape.node_raw_span(doc, bm.vn)
			l_lo := max(edit.line_start(doc.src, kt.lo), bom_len)
			l_hi := edit.next_line(doc.src, val_hi)
			edit.push_splice(splices, l_lo, l_hi, base_node = bm.vn) or_return
		}
	}

	eof := u64(len(doc.src))
	head_buf := make([dynamic]u8, scratch)
	foot_buf := make([dynamic]u8, scratch)
	if len(splices^) > 0 {
		w := 0
		for sp in splices^ {
			if sp.lo == eof && sp.hi == eof && sp.base_node == tape.ROOT && len(sp.moves) == 0 {
				if .End_Insert in sp.flags {
					txt := sp.text
					if len(eol) > 0 && len(txt) >= len(eol) && string(txt[:len(eol)]) == eol {
						txt = txt[len(eol):]
					}
					append(&foot_buf, ..txt) or_return
					continue
				}
				append(&head_buf, ..sp.text) or_return
				continue
			}
			splices^[w] = sp
			w += 1
		}
		resize(splices, w)
	}
	if len(insert_buf) > 0 || len(foot_buf) > 0 {
		point_buf := make([dynamic]u8, scratch)
		_ = edit.extract_point_splices_suffix(splices, eof, &point_buf) or_return
		full_eof := make([dynamic]u8, scratch)
		append(&full_eof, ..point_buf[:]) or_return
		append(&full_eof, ..head_buf[:]) or_return
		if edit.need_leading_eol(doc.src, splices^[:], eof, bom_len) && (len(point_buf) > 0 || len(full_eof) == 0) {
			append(&full_eof, eol) or_return
		}
		append(&full_eof, ..insert_buf[:]) or_return
		append(&full_eof, ..foot_buf[:]) or_return
		edit.push_splice(splices, eof, eof, full_eof[:], tape.ROOT, full_rewalk = true, end_insert = true) or_return
	} else if len(head_buf) > 0 {
		edit.push_splice(splices, eof, eof, head_buf[:], tape.ROOT) or_return
	}

	return nil
}

@(private = "file")
dotenv_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cx := (^Edit_Cx)(data)
	return validate(src, cx.spec, {budget = cx.opts.budget}, allocator)
}

@(private = "file")
dotenv_spell_key :: proc(key: string, out: ^[dynamic]u8) -> edit.Error {
	if !is_valid_key(key) {
		return edit.refuse(.Bad_Name, "invalid dotenv variable name")
	}
	append(out, key) or_return
	return nil
}

@(private = "file")
dotenv_spell_doc :: proc(cx: ^Edit_Cx, ov: ^Overlay, out: ^[dynamic]u8, scratch: runtime.Allocator) -> (dropped: tape.Facts, err: edit.Error) {
	tmp_doc := edit.materialize_subtree(ov, ov.root, tape.ROOT, {
		target_format             = as(cx.spec),
		flags                     = {.Include_Root_Comments},
		key_spelling_mask         = SPELLING_EXPORT,
		keep_renamed_key_spelling = true,
	}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)

	encoded, wdrop, werr := write(&tmp_doc, cx.spec, {}, scratch)
	if werr != nil {
		return {}, edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in dotenv", "dotenv write failed")
	}
	defer delete(encoded, scratch)
	append(out, ..encoded) or_return
	return wdrop, nil
}

@(private = "file")
dotenv_spell_value :: proc(cx: ^Edit_Cx, ov: ^Overlay, h: edit.Handle, out: ^[dynamic]u8, scratch: runtime.Allocator) -> edit.Error {
	n, ok := edit.get_node(ov, h)
	if !ok {
		return edit.refuse(.Bad_Handle, "invalid handle in dotenv_spell_value")
	}
	ref_base := n.base
	if n.state == .Replaced && n.val.kind == .Raw {
		if len(n.val.text) > 0 && n.val.text[0] == '#' {
			return edit.refuse(.Unspellable_Value, "raw dotenv value must not start with #")
		}
		edit.validate_wrapped_raw_scalar(n.val.text, "K=", cx.spec, cx.opts.budget, build, "raw dotenv fragment must be a single value", ref_base, scratch) or_return
		append(out, n.val.text) or_return
		return nil
	}

	kind := edit.node_kind(ov, h)
	if kind == .Array || kind == .Object {
		return edit.refuse(.Unspellable_Value, "dotenv supports flat scalar key-value pairs only")
	}

	eff_style, has_explicit := edit.explicit_style(n)
	if !has_explicit {
		eff_style = edit.inherited_style(ov, n)
	}
	if n.state == .Replaced {
		if edit.append_replaced_primitive(n.val, out, ref_base, "non-finite number cannot be represented in dotenv") or_return {
			return nil
		}
		#partial switch n.val.kind {
		case .Null:
			return nil
		case .String:
			valid, _ := kernel.utf8_valid(transmute([]u8)n.val.text)
			if !valid {
				return edit.refuse(.Unspellable_Value, "dotenv string must be valid UTF-8")
			}
			write_value_str(out, n.val.text, eff_style, false) or_return
			return nil
		}
	}

	tmp_doc := edit.materialize_subtree(ov, h, ref_base, {wrap_key = "K"}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)
	encoded, _, werr := write(&tmp_doc, cx.spec, {}, scratch)
	if werr != nil {
		return edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in dotenv", "dotenv write failed")
	}
	defer delete(encoded, scratch)
	val_bytes := encoded
	if len(val_bytes) >= 2 && val_bytes[0] == 'K' && val_bytes[1] == '=' {
		val_bytes = val_bytes[2:]
	}
	if len(val_bytes) > 0 && val_bytes[len(val_bytes) - 1] == '\n' {
		val_bytes = val_bytes[:len(val_bytes) - 1]
	}
	append(out, ..val_bytes) or_return
	return nil
}
