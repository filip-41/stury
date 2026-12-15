package dotenv

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Lossless byte-preserving dotenv editing over `edit.Overlay` and `edit.splice_commit`.
// Preserves `export ` prefixes, comments, blank lines, quoting style, and every untouched byte
// on in-place edits, key renames, deletions, and insertions.

Overlay :: edit.Overlay
Handle :: edit.Handle
Edit_Options :: edit.Options
Edit_Error :: edit.Error
Commit_Result :: edit.Commit_Result

edit_init :: edit.init
edit_destroy :: edit.destroy

@(require_results)
commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (res: Commit_Result, err: Edit_Error) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Dotenv) or_return
	return commit_flat(ov, resolved, opts, allocator)
}

@(require_results)
commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, res: Commit_Result, err: Edit_Error) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Dotenv) or_return
	res = commit_flat(ov, resolved, opts, allocator) or_return
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {budget = opts.budget}, wrap_prefix = "K=", strip_nodes = 2) or_return
	return doc, res, nil
}

@(private = "file")
Edit_Cx :: struct {
	spec: Spec,
	opts: Edit_Options,
}

@(private = "file", require_results)
full_rewalk_commit :: proc(
	doc: ^tape.Document,
	ov: ^Overlay,
	cx: ^Edit_Cx,
	scratch, allocator: runtime.Allocator,
) -> (res: Commit_Result, err: Edit_Error) {
	buf := make([dynamic]u8, scratch)
	defer delete(buf)
	dropped := dotenv_spell_doc(cx, ov, &buf, scratch) or_return
	if cx.opts.budget != {} {
		if verr := validate(buf[:], cx.spec, {budget = cx.opts.budget}, scratch); verr != nil {
			return {}, edit.convert_tape_error(verr)
		}
	}
	splices := [1]edit.Splice{{
		lo        = 0,
		hi        = u64(len(doc.src)),
		text      = buf[:],
		base_node = tape.ROOT,
		flags     = {.Full_Rewalk, .Rewritten},
	}}
	out, recs, rewr := edit.apply_splices(doc.src, splices[:], allocator) or_return
	return Commit_Result{bytes = out, splices = recs, rewritten = rewr, dropped = dropped, allocator = allocator}, nil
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
Dotenv_Base_Member :: struct {
	kn, vn: tape.Node_Index,
}

@(private = "file")
collect_dotenv_base_members :: proc(
	doc: ^tape.Document,
	container: tape.Node_Index,
	scratch: runtime.Allocator,
) -> (list: [dynamic]Dotenv_Base_Member, err: edit.Error) {
	list.allocator = scratch
	r := tape.Reader{doc = doc}
	c, p, cerr := tape.children(r, container, scratch, .Group)
	if cerr != nil {
		return nil, cerr
	}
	if p != .Found {
		return list, nil
	}
	defer tape.destroy_children(&c)
	for {
		kn, vn, np := tape.next_child(r, &c, .Group)
		if np != .Found {
			break
		}
		if _, aerr := append(&list, Dotenv_Base_Member{kn = kn, vn = vn}); aerr != nil {
			delete(list)
			return nil, aerr
		}
	}
	return list, nil
}

@(private = "file", require_results)
dotenv_reflow_or_refuse :: proc(
	doc: ^tape.Document,
	ov: ^Overlay,
	cx: ^Edit_Cx,
	same_format: bool,
	msg: string,
	scratch, allocator: runtime.Allocator,
) -> (Commit_Result, Edit_Error) {
	if !cx.opts.reflow && same_format {
		return {}, edit.refuse(.Layout_Reflow_Needed, msg, tape.ROOT)
	}
	return full_rewalk_commit(doc, ov, cx, scratch, allocator)
}

@(private = "file", require_results)
commit_flat :: proc(ov: ^Overlay, spec: Spec, opts: Edit_Options, allocator: runtime.Allocator) -> (res: Commit_Result, err: Edit_Error) {
	cx := Edit_Cx{spec = spec, opts = opts}
	target_fmt := as(spec)
	done, _, guard_res := edit.commit_guard(ov, target_fmt, opts, !opts.reflow, dotenv_edit_validate, &cx, allocator) or_return
	if done {
		return guard_res, nil
	}
	doc := ov.base
	scratch := context.allocator if context.allocator.procedure != nil else allocator
	same_format := doc.format == target_fmt

	root_node, has_root := edit.get_node(ov, ov.root)
	if opts.reflow || !same_format || .Held in doc.flags || .Dropped in doc.flags ||
	   !has_root || root_node.state == .Replaced || (len(root_node.facts) > 0 && !edit.facts_only_comments(root_node.facts[:], false)) ||
	   len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object {
		return dotenv_reflow_or_refuse(doc, ov, &cx, same_format, "dotenv edit requires --reflow", scratch, allocator)
	}

	members, owned_keys := edit.effective_members(ov, ov.root, scratch) or_return
	defer edit.destroy_effective_members(members, owned_keys, scratch)

	base_list := collect_dotenv_base_members(doc, tape.ROOT, scratch) or_return
	defer delete(base_list)
	survived := make([]bool, len(base_list), scratch) or_return
	defer delete(survived, scratch)

	// Keep every occurrence of a key that is still present. A deleted key loses all its occurrences; a rename keeps
	// only the targeted (last) occurrence, which the key splice rewrites, and deletes earlier duplicates; a value
	// edit splices the targeted occurrence and leaves earlier duplicates untouched.
	use_maps := len(base_list) > 32
	val_to_idx: map[tape.Node_Index]int
	surviving_keys: map[string]struct{}
	defer {
		delete(val_to_idx)
		delete(surviving_keys)
	}
	if use_maps {
		val_to_idx = make(map[tape.Node_Index]int, len(base_list), scratch) or_return
		surviving_keys = make(map[string]struct{}, max(len(members), 1), scratch) or_return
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
	} else {
		for m in members {
			if m.is_inserted {
				continue
			}
			if m.renamed {
				for bm, idx in base_list {
					if bm.vn == m.base_val {
						survived[idx] = true
						break
					}
				}
				continue
			}
			for bm, idx in base_list {
				if dotenv_base_key(doc, bm.kn) == m.key {
					survived[idx] = true
				}
			}
		}
	}

	splices := make([dynamic]edit.Splice, scratch)
	owned_bufs := make([dynamic][dynamic]u8, scratch)
	owned_moves := make([dynamic][]edit.Move, scratch)
	defer {
		for b in owned_bufs {
			delete(b)
		}
		for mv in owned_moves {
			delete(mv, scratch)
		}
		delete(owned_moves)
		delete(owned_bufs)
		delete(splices)
	}

	eol := edit.detect_eol(doc.src)
	bom_len := u64(spell.bom_length(doc.src))
	if len(root_node.facts) > 0 {
		edit.emit_line_comment_splices(doc, tape.ROOT, root_node.facts[:], 0, u64(len(doc.src)), true, eol, DOTENV_COMMENT_SPEC, &splices, &owned_bufs, scratch) or_return
	}
	insert_buf := make([dynamic]u8, scratch)
	defer delete(insert_buf)

	slots := make([dynamic]edit.Move_Slot, 0, len(members), scratch)
	defer delete(slots)
	ins_texts := make([dynamic][dynamic]u8, 0, 4, scratch)
	defer {
		for b in ins_texts {
			delete(b)
		}
		delete(ins_texts)
	}

	// Check monotonicity on logical `m.base_idx` (while resolving `bm_idx` via `m.base_val` for physical spans)
	// so earlier duplicates never trigger false reorders on append/in-place edits.
	prev_base_idx := -1
	saw_insert := false
	need_move := false
	resolved_bm := make([]int, len(members), scratch)
	defer delete(resolved_bm, scratch)
	for m, mi in members {
		resolved_bm[mi] = -1
		if m.is_inserted {
			if m.base_idx >= 0 {
				return dotenv_reflow_or_refuse(doc, ov, &cx, same_format, "dotenv structural edit requires --reflow", scratch, allocator)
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
						continue
					}
					return dotenv_reflow_or_refuse(doc, ov, &cx, same_format, "dotenv inserted comment/fact edit requires --reflow", scratch, allocator)
				}
			}
			saw_insert = true
			line := make([dynamic]u8, scratch)
			if has_ins_head {
				if cerr := edit.append_line_comments(&line, ins_node.facts[:], "#", nil, eol); cerr != nil {
					delete(line)
					return {}, cerr
				}
			}
			if kerr := dotenv_spell_key(m.key, &line); kerr != nil {
				delete(line)
				return {}, kerr
			}
			if _, aerr := append(&line, '='); aerr != nil {
				delete(line)
				return {}, aerr
			}
			if verr := dotenv_spell_value(&cx, ov, m.handle, &line, scratch); verr != nil {
				delete(line)
				return {}, verr
			}
			if has_ins_inline {
				for f in ins_node.facts {
					if f.deleted || f.kind != .Comment_Inline || len(f.values) == 0 {
						continue
					}
					if _, aerr := append(&line, " #"); aerr != nil {
						delete(line)
						return {}, aerr
					}
					if f.padded && len(f.values[0]) > 0 {
						if _, aerr := append(&line, ' '); aerr != nil {
							delete(line)
							return {}, aerr
						}
					}
					if _, aerr := append(&line, f.values[0]); aerr != nil {
						delete(line)
						return {}, aerr
					}
				}
			}
			if _, aerr := append(&line, eol); aerr != nil {
				delete(line)
				return {}, aerr
			}
			ins_i := len(ins_texts)
			if _, aerr := append(&ins_texts, line); aerr != nil {
				delete(line)
				return {}, aerr
			}
			append(&slots, edit.Move_Slot{is_ins = true, ins_idx = ins_i}) or_return
			append(&insert_buf, ..ins_texts[ins_i][:]) or_return
			continue
		}

		bm_idx := m.base_idx
		if m.base_val != tape.NO_NODE {
			if use_maps {
				if idx, ok := val_to_idx[m.base_val]; ok {
					bm_idx = idx
				}
			} else {
				for bm, i in base_list {
					if bm.vn == m.base_val {
						bm_idx = i
						break
					}
				}
			}
		}
		if bm_idx < 0 || bm_idx >= len(base_list) || m.base_idx < 0 {
			return dotenv_reflow_or_refuse(doc, ov, &cx, same_format, "dotenv structural edit requires --reflow", scratch, allocator)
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
					return dotenv_reflow_or_refuse(doc, ov, &cx, same_format, "dotenv fact edit requires --reflow", scratch, allocator)
				}
			}
		}
	}

	Dotenv_Item :: struct {
		head_lo: u64,
		item_hi: u64,
	}
	items := make([dynamic]Dotenv_Item, 0, len(base_list) if need_move else 0, scratch)
	defer delete(items)

	if need_move {
		// Surgical line reordering is clean only when base has no duplicate keys and gaps hold whitespace only.
		r := tape.Reader{doc = doc}
		c_chk, _, cerr := tape.children(r, tape.ROOT, scratch)
		if cerr != nil {
			return {}, cerr
		}
		has_dups := !c_chk.once
		tape.destroy_children(&c_chk)
		if has_dups {
			return dotenv_reflow_or_refuse(doc, ov, &cx, same_format, "dotenv duplicate-key reorder requires --reflow", scratch, allocator)
		}
		min_bound := bom_len
		for bm in base_list {
			kt := doc.nodes[bm.kn]
			vt := doc.nodes[bm.vn]
			_, val_hi := dotenv_value_span(doc.src, vt)
			line_lo := max(edit.line_start(doc.src, kt.lo), bom_len)
			head_lo := edit.leading_comment_line_lo(doc, bm.vn, line_lo, min_bound)
			item_hi := edit.next_line(doc.src, val_hi)
			if len(items) > 0 {
				prev_hi := items[len(items) - 1].item_hi
				if head_lo < prev_hi || !edit.range_only_ws(doc.src, prev_hi, head_lo) {
					return dotenv_reflow_or_refuse(doc, ov, &cx, same_format, "dotenv reorder across floating comments requires --reflow", scratch, allocator)
				}
			}
			append(&items, Dotenv_Item{head_lo = head_lo, item_hi = item_hi}) or_return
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
			pushed := false
			defer if !pushed { delete(kbuf) }
			dotenv_spell_key(m.key, &kbuf) or_return
			rename_kn := base_list[bm_idx].kn
			kt := doc.nodes[rename_kn]
			k_lo, k_hi := dotenv_value_span(doc.src, kt)
			append(&splices, edit.Splice{lo = k_lo, hi = k_hi, text = kbuf[:], seq = len(splices), base_node = rename_kn}) or_return
			append(&owned_bufs, kbuf) or_return
			pushed = true
		}

		if m.handle != edit.NO_HANDLE {
			if child, cok := edit.get_node(ov, m.handle); cok {
				if child.state == .Replaced || (child.has_edits && len(child.facts) == 0) {
					vbuf := make([dynamic]u8, scratch)
					pushed := false
					defer if !pushed { delete(vbuf) }
					dotenv_spell_value(&cx, ov, m.handle, &vbuf, scratch) or_return
					vt := doc.nodes[m.base_val]
					val_lo, val_hi := dotenv_value_span(doc.src, vt)
					flags := edit.Splice_Flags{.Subtree_Only} if child.val.kind != .Raw else edit.Splice_Flags{}
					if val_hi < u64(len(doc.src)) && doc.src[val_hi] == '#' {
						is_quoted := len(vbuf) >= 2 && (vbuf[0] == '"' || vbuf[0] == '\'' || vbuf[0] == '`') && vbuf[len(vbuf) - 1] == vbuf[0]
						if !is_quoted {
							if len(vbuf) == 0 {
								append(&vbuf, `""`) or_return
							} else {
								append(&vbuf, ' ') or_return
							}
							flags = {}
						}
					}
					append(&splices, edit.Splice{lo = val_lo, hi = val_hi, text = vbuf[:], seq = len(splices), base_node = m.base_val, flags = flags}) or_return
					append(&owned_bufs, vbuf) or_return
					pushed = true
				}
				if len(child.facts) > 0 {
					kt := doc.nodes[base_list[bm_idx].kn]
					vt := doc.nodes[base_list[bm_idx].vn]
					_, val_hi := dotenv_value_span(doc.src, vt)
					edit.emit_line_comment_splices(doc, base_list[bm_idx].vn, child.facts[:], kt.lo, val_hi, false, eol, DOTENV_COMMENT_SPEC, &splices, &owned_bufs, scratch) or_return
				}
			}
		}
	}

	if need_move && len(items) > 0 {
		move_hi := items[len(items) - 1].item_hi
		eof_buf := make([dynamic]u8, scratch)
		eof_pushed := false
		defer if !eof_pushed { delete(eof_buf) }
		has_eof := false
		if survived[len(items) - 1] {
			has_eof = edit.extract_point_splices_suffix(&splices, move_hi, &eof_buf) or_return
			if has_eof {
				append(&owned_bufs, eof_buf) or_return
				eof_pushed = true
			}
		}

		moves := make([dynamic]edit.Move, 0, len(slots) * 2 + 2, scratch)
		pushed_m := false
		defer if !pushed_m { delete(moves) }
		prev_no_nl := false
		for sr in slots {
			if prev_no_nl {
				append(&moves, edit.Move{text = transmute([]u8)eol, written = true}) or_return
				prev_no_nl = false
			}
			if sr.is_ins {
				append(&moves, edit.Move{text = ins_texts[sr.ins_idx][:], written = true}) or_return
			} else {
				it := items[sr.base_idx]
				append(&moves, edit.Move{lo = it.head_lo, hi = it.item_hi}) or_return
				if sr.base_idx == len(items) - 1 && has_eof {
					append(&moves, edit.Move{text = eof_buf[:], written = true}) or_return
					last_b := eof_buf[len(eof_buf) - 1]
					prev_no_nl = last_b != '\n' && last_b != '\r'
				} else {
					prev_no_nl = it.item_hi > it.head_lo && doc.src[it.item_hi - 1] != '\n' && doc.src[it.item_hi - 1] != '\r'
				}
			}
		}
		mv_slice := moves[:]
		append(&splices, edit.Splice{
			lo        = items[0].head_lo,
			hi        = move_hi,
			seq       = len(splices),
			moves     = mv_slice,
			base_node = tape.ROOT,
			flags     = {.Full_Rewalk},
		}) or_return
		append(&owned_moves, mv_slice) or_return
		pushed_m = true
		clear(&insert_buf)
	} else {
		// Emit line deletions for every base occurrence of a key removed from the overlay.
		for bm, idx in base_list {
			if survived[idx] {
				continue
			}
			kt := doc.nodes[bm.kn]
			vt := doc.nodes[bm.vn]
			_, val_hi := dotenv_value_span(doc.src, vt)
			l_lo := max(edit.line_start(doc.src, kt.lo), bom_len)
			l_hi := edit.next_line(doc.src, val_hi)
			append(&splices, edit.Splice{lo = l_lo, hi = l_hi, seq = len(splices), base_node = bm.vn}) or_return
		}
	}

	if len(insert_buf) > 0 {
		eof := u64(len(doc.src))
		full_ins := make([dynamic]u8, scratch)
		pushed := false
		defer if !pushed { delete(full_ins) }
		if edit.need_leading_eol(doc.src, splices[:], eof, bom_len) {
			append(&full_ins, eol) or_return
		}
		append(&full_ins, ..insert_buf[:]) or_return
		append(&splices, edit.Splice{lo = eof, hi = eof, text = full_ins[:], seq = len(splices), flags = {.End_Insert}}) or_return
		append(&owned_bufs, full_ins) or_return
		pushed = true
	}

	if len(splices) == 0 {
		cloned := config.clone_exact_bytes(doc.src, allocator) or_return
		return Commit_Result{bytes = cloned, allocator = allocator}, nil
	}

	out, recs, rewr := edit.apply_splices(doc.src, splices[:], allocator) or_return
	if verr := validate(out, spec, {budget = opts.budget}, scratch); verr != nil {
		delete(out, allocator)
		delete(recs, allocator)
		delete(rewr, allocator)
		return {}, edit.convert_tape_error(verr)
	}
	return Commit_Result{bytes = out, splices = recs, rewritten = rewr, allocator = allocator}, nil
}

@(private = "file")
dotenv_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cx := (^Edit_Cx)(data)
	return validate(src, cx.spec, {budget = cx.opts.budget}, allocator)
}

@(private = "file")
dotenv_value_span :: proc "contextless" (src: []u8, tok: tape.Token) -> (lo, hi: u64) {
	head, tail := bounds(src, tok)
	return tok.lo - u64(head), tok.lo + u64(tok.n) + u64(tail)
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
dotenv_spell_value :: proc(cx: ^Edit_Cx, ov: ^Overlay, h: Handle, out: ^[dynamic]u8, scratch: runtime.Allocator) -> edit.Error {
	n, ok := edit.get_node(ov, h)
	if !ok {
		return edit.refuse(.Bad_Handle, "invalid handle in dotenv_spell_value")
	}
	ref_base := n.base
	if n.state == .Replaced && n.val.kind == .Raw {
		validate_raw_value(n.val.text, cx.spec, cx.opts.budget, scratch, ref_base) or_return
		append(out, n.val.text) or_return
		return nil
	}

	kind := edit.node_kind(ov, h)
	if kind == .Array || kind == .Object {
		return edit.refuse(.Unspellable_Value, "dotenv supports flat scalar key-value pairs only", ref_base)
	}

	eff_style := edit.inherited_style(ov, n)
	if n.state == .Replaced {
		nbuf: [72]u8 = ---
		#partial switch n.val.kind {
		case .Null:
			return nil
		case .True:
			append(out, "true") or_return
			return nil
		case .False:
			append(out, "false") or_return
			return nil
		case .Int:
			ln := spell.put_i64(&nbuf[0], n.val.i)
			append(out, ..nbuf[:ln]) or_return
			return nil
		case .Uint:
			ln := spell.put_u64(&nbuf[0], n.val.u)
			append(out, ..nbuf[:ln]) or_return
			return nil
		case .Float:
			fn, fok := spell.put_f64(&nbuf[0], n.val.f)
			if !fok {
				return edit.refuse(.Unspellable_Value, "non-finite number cannot be represented in dotenv", ref_base)
			}
			append(out, ..nbuf[:fn]) or_return
			return nil
		case .String:
			valid, _ := kernel.utf8_valid(transmute([]u8)n.val.text)
			if !valid {
				return edit.refuse(.Unspellable_Value, "dotenv string must be valid UTF-8", ref_base)
			}
			return append_styled_value(out, n.val.text, eff_style)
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

@(private = "file")
append_styled_value :: proc(out: ^[dynamic]u8, txt: string, st: tape.Style) -> edit.Error {
	if st == .Single && can_literal_quote(txt, '\'', false) {
		append(out, '\'') or_return
		append(out, txt) or_return
		append(out, '\'') or_return
		return nil
	}
	if st == .Literal && can_literal_quote(txt, '`', false) {
		append(out, '`') or_return
		append(out, txt) or_return
		append(out, '`') or_return
		return nil
	}
	if st != .Double && is_safe_bare_value(txt, false) {
		append(out, txt) or_return
		return nil
	}
	config.append_double_quoted(out, txt, false) or_return
	return nil
}

@(private = "file")
validate_raw_value :: proc(raw: string, spec: Spec, budget: tape.Budget, scratch: runtime.Allocator, base_node: tape.Node_Index) -> edit.Error {
	if len(raw) > 0 && raw[0] == '#' {
		return edit.refuse(.Unspellable_Value, "raw dotenv value must not start with #", base_node)
	}
	wrapped, aerr := make([]u8, 2 + len(raw), scratch)
	if aerr != nil {
		return aerr
	}
	defer delete(wrapped, scratch)
	wrapped[0], wrapped[1] = 'K', '='
	copy(wrapped[2:], raw)
	doc, berr := build(wrapped, spec, {budget = budget}, scratch)
	if berr != nil {
		return edit.convert_tape_error(berr)
	}
	defer tape.destroy_document(&doc)
	if len(doc.nodes) != 3 || doc.nodes[0].kind != .Object || len(doc.facts) > 0 {
		return edit.refuse(.Unspellable_Value, "raw dotenv fragment must be a single value", base_node)
	}
	_, hi := dotenv_value_span(wrapped, doc.nodes[2])
	if hi != u64(len(wrapped)) {
		return edit.refuse(.Unspellable_Value, "raw dotenv fragment must be a single value", base_node)
	}
	return nil
}
