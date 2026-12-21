package hcl

import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Surgical delta splicing for `STYLE_LITERAL` `.Object` (`{ ... }`) and `.Array` (`[ ... ]`) expressions.

@(private = "file")
Hcl_Literal_Item :: struct {
	kn, vn:     tape.Node_Index,
	lo, hi:     u64,
	k_lo, k_hi: u64,
	head_lo:    u64,
	line_hi:    u64,
	has_comma:  bool,
	line_owned: bool,
	deleted:    bool,
	renamed:    bool,
	new_key:    string,
	handle:     edit.Handle,
}

@(private = "file")
range_has_comment_token :: proc "contextless" (src: []u8, lo, hi: u64) -> bool #no_bounds_check {
	a := min(lo, u64(len(src)))
	b := min(hi, u64(len(src)))
	for i := a; i < b; i += 1 {
		c := src[i]
		if c == '#' || (c == '/' && i + 1 < b && (src[i + 1] == '/' || src[i + 1] == '*')) {
			return true
		}
	}
	return false
}

// Scans `[from, next_bound)` for optional comma, inline comments (`#`, `//`, single-line `/* ... */`),
// and clean line ending (or EOF when `eof_clean` is true).
@(private)
scan_literal_tail :: proc "contextless" (
	src: []u8,
	from, next_bound: u64,
	allow_comma, eof_clean: bool,
) -> (
	has_comma: bool,
	line_clean: bool,
	line_hi: u64,
) #no_bounds_check {
	p := min(from, next_bound)
	for p < next_bound {
		for p < next_bound && config.is_hws(src[p]) {
			p += 1
		}
		if p >= next_bound {
			return has_comma, eof_clean, next_bound
		}
		c := src[p]
		if allow_comma && c == ',' && !has_comma {
			has_comma = true
			p += 1
			continue
		}
		if c == '\n' {
			return has_comma, true, p + 1
		}
		if c == '\r' && p + 1 < next_bound && src[p + 1] == '\n' {
			return has_comma, true, p + 2
		}
		if c == '#' || (c == '/' && p + 1 < next_bound && src[p + 1] == '/') {
			if eof_clean {
				return has_comma, true, next_bound
			}
			q := p
			for q < next_bound && src[q] != '\n' && !(src[q] == '\r' && q + 1 < next_bound && src[q + 1] == '\n') {
				q += 1
			}
			if q < next_bound {
				return has_comma, true, edit.next_line(src, q)
			}
			return has_comma, false, next_bound
		}
		if c == '/' && p + 1 < next_bound && src[p + 1] == '*' {
			p += 2
			closed := false
			for p + 1 < next_bound {
				if src[p] == '\n' || src[p] == '\r' {
					return has_comma, false, next_bound
				}
				if src[p] == '*' && src[p + 1] == '/' {
					p += 2
					closed = true
					break
				}
				p += 1
			}
			if !closed {
				return has_comma, false, next_bound
			}
			continue
		}
		return has_comma, false, next_bound
	}
	return has_comma, eof_clean, next_bound
}

@(private = "file")
append_hcl_literal_key :: proc(out: ^[dynamic]u8, key: string) -> edit.Error {
	if !utf8.valid_string(key) {
		return edit.refuse(.Bad_Name, "HCL object key must be valid UTF-8")
	}
	if is_hcl_ident(key) {
		append(out, key) or_return
	} else {
		config.append_double_quoted(out, key, false, escape_hcl_templates = true) or_return
	}
	return nil
}

@(private = "file")
ins_needs_comma :: proc "contextless" (is_obj, is_last, trailing_comma_style, has_items: bool) -> bool {
	if !is_obj {
		return !is_last || trailing_comma_style
	}
	return trailing_comma_style && has_items
}

@(private = "file")
collect_literal_items :: proc(
	doc: ^tape.Document,
	base_node: tape.Node_Index,
	is_obj: bool,
	open_lo, close_delim, bom_len: u64,
	scratch: runtime.Allocator,
) -> (items: [dynamic]Hcl_Literal_Item, multiline: bool, gap_comments: bool, ok: bool, err: edit.Error) {
	items.allocator = scratch
	reader := tape.Reader{doc = doc}
	c, p, cerr := tape.children(reader, base_node, scratch, .All)
	if cerr != nil {
		return nil, false, false, false, cerr
	}
	defer tape.destroy_children(&c)
	if p == .Found {
		prev_hi := open_lo + 1
		for {
			kn, vn, np := tape.next_child(reader, &c, .All)
			if np != .Found {
				break
			}
			v_lo, v_hi, vok := hcl_node_byte_span(doc, vn)
			if !vok {
				delete(items)
				return nil, false, false, false, nil
			}
			k_lo, k_hi, item_lo := u64(0), u64(0), v_lo
			if is_obj {
				if kn == tape.NO_NODE {
					delete(items)
					return nil, false, false, false, nil
				}
				k_lo, k_hi = hcl_value_span(doc.src, doc.nodes[kn])
				item_lo = k_lo
			}
			if item_lo < prev_hi || v_hi > close_delim {
				delete(items)
				return nil, false, false, false, nil
			}
			if _, aerr := append(&items, Hcl_Literal_Item{
				kn   = kn,
				vn   = vn,
				lo   = item_lo,
				hi   = v_hi,
				k_lo = k_lo,
				k_hi = k_hi,
			}); aerr != nil {
				delete(items)
				return nil, false, false, false, aerr
			}
			prev_hi = v_hi
		}
	}

	// Single gap scan across opening delim, between items, and closing delim.
	gap_lo := open_lo + 1
	for i := 0; i <= len(items); i += 1 {
		gap_hi := items[i].lo if i < len(items) else close_delim
		if config.has_line_break(string(doc.src[gap_lo:gap_hi])) {
			multiline = true
		}
		if range_has_comment_token(doc.src, gap_lo, gap_hi) {
			gap_comments = true
		}
		if i < len(items) {
			gap_lo = items[i].hi
		}
	}
	if len(items) == 0 {
		return items, multiline, gap_comments, true, nil
	}

	open_next := edit.next_line(doc.src, open_lo)
	for &it, i in items {
		next_bound := items[i + 1].lo if i + 1 < len(items) else close_delim
		has_comma, tail_clean, tail_hi := scan_literal_tail(doc.src, it.hi, next_bound, allow_comma = true, eof_clean = false)
		it.has_comma = has_comma
		item_ls := max(edit.line_start(doc.src, it.lo), bom_len)
		starts_own := item_ls > open_lo && edit.skip_hws(doc.src, item_ls, it.lo) == it.lo
		if multiline && starts_own && tail_clean {
			it.line_owned = true
			it.line_hi = tail_hi
			min_bound := items[i - 1].line_hi if i > 0 else open_next
			it.head_lo = edit.leading_comment_line_lo(doc, it.vn, item_ls, body_min_bound(doc, base_node, max(bom_len, min_bound)))
		} else {
			it.head_lo = it.lo
			it.line_hi = it.hi
		}
	}
	return items, multiline, gap_comments, true, nil
}

@(private = "file")
spell_literal_inserted_item :: proc(
	scx: ^Splice_Ctx,
	is_obj: bool,
	key: string,
	ins_h: edit.Handle,
	item_indent: []u8,
	same_line_tail: bool,
	out: ^[dynamic]u8,
) -> (ok: bool, err: edit.Error) {
	if ins_node, iok := edit.get_node(scx.ov, ins_h); iok && len(ins_node.facts) > 0 {
		return false, nil
	}
	vbuf := make([dynamic]u8, scx.scratch)
	defer delete(vbuf)
	sp_ok := hcl_spell_value(scx, ins_h, &vbuf, tape.NO_NODE, same_line_tail) or_return
	if !sp_ok {
		return false, nil
	}
	if is_obj {
		append_hcl_literal_key(out, key) or_return
		append(out, " = ") or_return
	}
	ind_ok := append_indented_lines(out, vbuf[:], item_indent, scx.eol) or_return
	if !ind_ok {
		return false, nil
	}
	return true, nil
}

// Surgical delta splicing for `STYLE_LITERAL` `.Object` (`{ ... }`) and `.Array` (`[ ... ]`) expressions:
// preserves surrounding formatting, blank lines, `=` alignment, commas, and computed expression keys, and
// supports surgical `edit.Move` reordering / positional inserts when gaps are clean.
@(private)
collect_literal_delta_splices :: proc(
	scx: ^Splice_Ctx,
	container_h: edit.Handle,
	base_node: tape.Node_Index,
	parent_body: tape.Node_Index,
	is_obj: bool,
) -> (can_splice: bool, err: edit.Error) {
	ov := scx.ov
	doc := ov.base
	scratch := scx.scratch
	eol := scx.eol

	bt := doc.nodes[base_node]
	close_hi, cok := close_end(doc, base_node)
	if !cok || close_hi < bt.lo + 2 {
		return false, nil
	}
	close_delim := close_hi - 1
	want_close := u8('}') if is_obj else u8(']')
	if doc.src[close_delim] != want_close {
		return false, nil
	}

	items, multiline, gap_comments, items_ok := collect_literal_items(doc, base_node, is_obj, bt.lo, close_delim, scx.bom_len, scratch) or_return
	defer delete(items)
	if !items_ok {
		return false, nil
	}

	es := load_effective_slots(ov, container_h, is_obj, scratch) or_return
	defer destroy_effective_slots(&es, scratch)

	// Build unified effective slot order (`< len(items)` = base item, `>= len(items)` = inserted item).
	eff_count := effective_slots_len(&es)
	slots := make([dynamic]int, 0, eff_count, scratch)
	defer delete(slots)
	ins_keys := make([dynamic]string, scratch)
	defer delete(ins_keys)
	ins_handles := make([dynamic]edit.Handle, scratch)
	defer delete(ins_handles)
	ins_pos := make([dynamic]int, scratch)
	defer delete(ins_pos)

	prev_base_idx := -1
	saw_insert := false
	has_reorder_or_pos_ins := false
	for i in 0 ..< eff_count {
		sl := effective_slot_at(&es, i)
		if sl.is_inserted {
			if sl.base_idx >= 0 {
				return false, nil
			}
			saw_insert = true
			ins_idx := len(ins_handles)
			append(&ins_keys, sl.key) or_return
			append(&ins_handles, sl.handle) or_return
			append(&ins_pos, i) or_return
			append(&slots, len(items) + ins_idx) or_return
			continue
		}
		if sl.base_idx < 0 || sl.base_idx >= len(items) {
			return false, nil
		}
		if saw_insert || sl.base_idx < prev_base_idx {
			has_reorder_or_pos_ins = true
		}
		prev_base_idx = sl.base_idx
		it := &items[sl.base_idx]
		it.handle = sl.handle
		if is_obj && sl.renamed {
			it.renamed = true
			it.new_key = sl.key
		}
		append(&slots, sl.base_idx) or_return
	}

	// Mark deleted items (those never reached by surviving slots).
	for &it in items {
		it.deleted = true
	}
	surviving_count := 0
	for s in slots {
		if s < len(items) {
			items[s].deleted = false
			surviving_count += 1
		}
	}

	// Determine indentation for multiline containers.
	block_indent := transmute([]u8)edit.line_indent(doc.src, bt.lo)
	close_ls := edit.line_start(doc.src, close_delim)
	close_line_clean := multiline && close_ls > bt.lo && edit.skip_hws(doc.src, close_ls, close_delim) == close_delim
	close_indent := doc.src[close_ls:close_delim] if close_line_clean else block_indent
	item_indent: []u8
	synth_indent_buf: [64]u8
	if multiline {
		if len(items) > 0 && items[0].line_owned {
			item_indent = transmute([]u8)edit.line_indent(doc.src, items[0].lo)
		} else {
			var_ind, ind_ok := make_child_indent(close_indent, synth_indent_buf[:])
			if !ind_ok {
				return false, nil
			}
			item_indent = var_ind
		}
	} else {
		item_indent = block_indent
	}

	// Verify cleanliness before emitting any splices so we never leave partial mutations on `false, nil`.
	if !multiline && gap_comments && (surviving_count < len(items) || len(ins_handles) > 0 || has_reorder_or_pos_ins) {
		return false, nil
	}
	if multiline && surviving_count < len(items) {
		for it in items {
			if it.deleted && !it.line_owned {
				return false, nil
			}
		}
	}
	if multiline && len(ins_handles) > 0 && !close_line_clean {
		return false, nil
	}

	// Check reorder / positional-insert cleanliness.
	if has_reorder_or_pos_ins && multiline {
		if !close_line_clean {
			return false, nil
		}
		open_next := edit.next_line(doc.src, bt.lo)
		for it in items {
			if !it.line_owned {
				return false, nil
			}
		}
		if len(items) > 0 {
			if !edit.range_only_ws(doc.src, open_next, items[0].head_lo) {
				return false, nil
			}
			for i := 1; i < len(items); i += 1 {
				if !edit.range_only_ws(doc.src, items[i - 1].line_hi, items[i].head_lo) {
					return false, nil
				}
			}
			if !edit.range_only_ws(doc.src, items[len(items) - 1].line_hi, close_ls) {
				return false, nil
			}
		}
	}

	// Pre-spell all inserted entries/elements (if any) so unspellable/heredoc checks run before mutating `scx.splices`.
	ins_texts := make([][]u8, len(ins_handles), scratch) or_return
	trailing_comma_style := len(items) > 0 && items[len(items) - 1].has_comma
	for ins_i in 0 ..< len(ins_handles) {
		ibuf := make([dynamic]u8, scratch)
		ins_is_last := (ins_pos[ins_i] + 1 >= len(slots)) if has_reorder_or_pos_ins else (ins_i + 1 >= len(ins_handles))
		same_tail := !multiline || ins_needs_comma(is_obj, ins_is_last, trailing_comma_style, len(items) > 0)
		sp_ok := spell_literal_inserted_item(scx, is_obj, ins_keys[ins_i], ins_handles[ins_i], item_indent, same_tail, &ibuf) or_return
		if !sp_ok {
			return false, nil
		}
		ins_texts[ins_i] = ibuf[:]
	}

	// Recurse into surviving edited children and emit key-rename splices.
	for it in items {
		if it.deleted {
			continue
		}
		if it.renamed {
			kbuf := make([dynamic]u8, scratch)
			append_hcl_literal_key(&kbuf, it.new_key) or_return
			edit.push_splice(scx.splices, it.k_lo, it.k_hi, kbuf[:], it.kn, full_rewalk = true) or_return
		}
		if it.handle != edit.NO_HANDLE {
			sub_ok := collect_splices(scx, it.handle, false, parent_body, 0) or_return
			if !sub_ok {
				return false, nil
			}
		}
	}

	// Fast/clean reorder or positional insert path via `edit.Move`.
	if has_reorder_or_pos_ins {
		moves := make([dynamic]edit.Move, 0, len(slots) * 3 + 2, scratch)
		if !multiline {
			span_lo := items[0].lo if len(items) > 0 else bt.lo + 1
			span_hi := items[len(items) - 1].hi if len(items) > 0 else close_delim
			pad := len(items) == 0 && is_obj && len(slots) > 0
			if pad {
				append(&moves, edit.Move{text = transmute([]u8)string(" "), written = true}) or_return
			}
			for s, pos in slots {
				if pos > 0 {
					append(&moves, edit.Move{text = transmute([]u8)string(", "), written = true}) or_return
				}
				if s < len(items) {
					append(&moves, edit.Move{lo = items[s].lo, hi = items[s].hi}) or_return
				} else {
					append(&moves, edit.Move{text = ins_texts[s - len(items)], written = true}) or_return
				}
			}
			if pad {
				append(&moves, edit.Move{text = transmute([]u8)string(" "), written = true}) or_return
			}
			edit.push_splice(scx.splices, span_lo, span_hi, base_node = base_node, full_rewalk = true, moves = moves[:]) or_return
			return true, nil
		}

		// Multiline `edit.Move` preserving each item's exact bytes, comments, and `=` alignment.
		span_lo := items[0].head_lo if len(items) > 0 else close_ls
		span_hi := items[len(items) - 1].line_hi if len(items) > 0 else close_ls
		for s, pos in slots {
			is_last_slot := pos + 1 >= len(slots)
			if s < len(items) {
				it := items[s]
				if !is_obj && !is_last_slot && !it.has_comma {
					append(&moves, edit.Move{lo = it.head_lo, hi = it.hi}) or_return
					append(&moves, edit.Move{text = transmute([]u8)string(","), written = true}) or_return
					append(&moves, edit.Move{lo = it.hi, hi = it.line_hi}) or_return
				} else {
					append(&moves, edit.Move{lo = it.head_lo, hi = it.line_hi}) or_return
				}
			} else {
				lbuf := make([dynamic]u8, scratch)
				append(&lbuf, ..item_indent) or_return
				append(&lbuf, ..ins_texts[s - len(items)]) or_return
				if ins_needs_comma(is_obj, is_last_slot, trailing_comma_style, len(items) > 0) {
					append(&lbuf, ',') or_return
				}
				append(&lbuf, eol) or_return
				append(&moves, edit.Move{text = lbuf[:], written = true}) or_return
			}
		}
		edit.push_splice(scx.splices, span_lo, span_hi, base_node = base_node, full_rewalk = true, moves = moves[:]) or_return
		return true, nil
	}

	// Non-reordered path (modifications, deletions, tail appends).
	if !multiline {
		if surviving_count == 0 {
			if len(items) > 0 || len(ins_handles) > 0 {
				rbuf := make([dynamic]u8, scratch)
				pad := is_obj && len(ins_texts) > 0
				if pad {
					append(&rbuf, ' ') or_return
				}
				for t, ti in ins_texts {
					if ti > 0 {
						append(&rbuf, ", ") or_return
					}
					append(&rbuf, ..t) or_return
				}
				if pad {
					append(&rbuf, ' ') or_return
				}
				edit.push_splice(scx.splices, bt.lo + 1, close_delim, rbuf[:], base_node, full_rewalk = true) or_return
			}
			return true, nil
		}

		// Delete removed items while keeping comma spacing clean.
		last_surv := -1
		for it, idx in items {
			if !it.deleted {
				last_surv = idx
			}
		}
		i := 0
		for i < len(items) {
			if !items[i].deleted {
				i += 1
				continue
			}
			if i > last_surv {
				edit.push_splice(scx.splices, items[last_surv].hi, items[len(items) - 1].hi, base_node = items[i].vn, full_rewalk = true) or_return
				break
			}
			next_surv := i + 1
			for next_surv < len(items) && items[next_surv].deleted {
				next_surv += 1
			}
			edit.push_splice(scx.splices, items[i].lo, items[next_surv].lo, base_node = items[i].vn, full_rewalk = true) or_return
			i = next_surv
		}

		if len(ins_texts) > 0 {
			ibuf := make([dynamic]u8, scratch)
			for t in ins_texts {
				append(&ibuf, ", ") or_return
				append(&ibuf, ..t) or_return
			}
			ins_pos_b := items[len(items) - 1].hi
			edit.push_splice(scx.splices, ins_pos_b, ins_pos_b, ibuf[:], base_node, full_rewalk = true) or_return
		}
		return true, nil
	}

	// Multiline non-reordered deletions and tail appends.
	last_surv := -1
	for it, idx in items {
		if it.deleted {
			edit.push_splice(scx.splices, it.head_lo, it.line_hi, base_node = it.vn, full_rewalk = true) or_return
		} else {
			last_surv = idx
		}
	}
	if len(ins_texts) > 0 {
		if !is_obj && last_surv >= 0 && !items[last_surv].has_comma {
			edit.push_splice(scx.splices, items[last_surv].hi, items[last_surv].hi, transmute([]u8)string(","), items[last_surv].vn, full_rewalk = true) or_return
		}
		ibuf := make([dynamic]u8, scratch)
		for t, ti in ins_texts {
			is_last_ins := ti + 1 >= len(ins_texts)
			append(&ibuf, ..item_indent) or_return
			append(&ibuf, ..t) or_return
			if ins_needs_comma(is_obj, is_last_ins, trailing_comma_style, len(items) > 0) {
				append(&ibuf, ',') or_return
			}
			append(&ibuf, eol) or_return
		}
		edit.push_splice(scx.splices, close_ls, close_ls, ibuf[:], base_node, full_rewalk = true) or_return
	}
	return true, nil
}
