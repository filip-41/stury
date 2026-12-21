package markup

import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Fact emitters (attributes, comments) and container deltas (renames, reorders, slot edits, reflow).

@(private = "file")
Child_Item :: struct {
	kn, vn:                           tape.Node_Index,
	name, ren_to:                     string,
	lead, lo, hi, head_lo, inline_hi: u64,
	deleted, renamed, is_text:        bool,
}

@(private = "file")
spell_markup_comment_runs :: proc(cx: ^Markup_Cx, f: edit.Fact_Override, out: ^[dynamic]u8, at := tape.NO_BYTE) -> edit.Error {
	for body, i in f.values {
		if cx.spec.comment_valid != nil && !cx.spec.comment_valid(body, f.padded) {
			return edit.refuse(.Bad_Xml_Comment, "invalid markup comment body", at)
		}
		if i > 0 { append(out, cx.eol) or_return }
		append(out, "<!--") or_return
		if f.padded { append(out, ' ') or_return }
		append(out, body) or_return
		if f.padded { append(out, ' ') or_return }
		append(out, "-->") or_return
	}
	return nil
}

@(private)
spell_node_markup_comments :: proc(cx: ^Markup_Cx, vn: ^edit.Edit_Node, kind: tape.Fact_Kind, out: ^[dynamic]u8) -> edit.Error {
	if vn == nil { return nil }
	for f in vn.facts {
		if !f.deleted && f.kind == kind && len(f.values) > 0 {
			spell_markup_comment_runs(cx, f, out) or_return
		}
	}
	return nil
}

@(private)
emit_markup_facts :: proc(cx: ^Markup_Cx, n: ^edit.Edit_Node) -> edit.Error {
	if n.base == tape.NO_NODE { return nil }
	v := n.base
	if is_text_run(cx.doc, v) {
		for f in n.facts {
			if !f.deleted { return edit.refuse(.Fact_No_Place, "cannot attach fact to #text run") }
		}
		return nil
	}
	return emit_markup_facts_for(cx, v, cx.spec.element(cx.doc, v), n, skip_foot = false)
}

@(private)
is_moved_base_ref :: #force_inline proc "contextless" (n: ^edit.Edit_Node, v: tape.Node_Index) -> bool {
	if n == nil { return false }
	if n.base_ref != tape.NO_NODE { return n.base_ref != v }
	return n.state == .Replaced && n.val.kind == .Base_Ref && n.val.base_ref != tape.NO_NODE && n.val.base_ref != v
}

@(private)
needs_fact_emit :: #force_inline proc "contextless" (cx: ^Markup_Cx, n: ^edit.Edit_Node, v: tape.Node_Index) -> bool {
	return n != nil && (len(n.facts) > 0 || (cx.spec.hoist_xmlns && v != tape.ROOT && is_moved_base_ref(n, v)))
}

@(private)
emit_markup_facts_for :: proc(cx: ^Markup_Cx, v: tape.Node_Index, el: Element, n: ^edit.Edit_Node, skip_foot: bool) -> edit.Error {
	hoisted: [dynamic]Xmlns_Binding
	hoisted.allocator = cx.allocator
	defer delete(hoisted)
	if cx.spec.hoist_xmlns && v != tape.ROOT && is_moved_base_ref(n, v) {
		bv := n.base_ref if n.base_ref != tape.NO_NODE else n.val.base_ref
		dest_ns := active_xmlns_bindings(cx, v, include_self = false) or_return
		collect_inherited_xmlns(cx, bv, n, dest_ns, &hoisted) or_return
		for hb in hoisted {
			emit_markup_attribute_fact(cx, v, el, edit.Fact_Override{kind = .Attribute, attr = hb.name, values = {hb.val}}) or_return
		}
	}
	for f in n.facts {
		#partial switch f.kind {
		case .Attribute:
			if v == tape.ROOT {
				return edit.refuse(.Fact_No_Place, "document root has no attributes (target the root element instead)")
			}
			if (f.deleted || len(f.values) == 0) && len(hoisted) > 0 {
				if _, hoisted_skip := find_xmlns_binding(hoisted[:], f.attr); hoisted_skip {
					continue
				}
			}
			emit_markup_attribute_fact(cx, v, el, f) or_return
		case .Comment, .Comment_Inline:
			emit_markup_comment_fact(cx, v, el, f) or_return
		case .Comment_Foot:
			if !skip_foot { emit_markup_comment_fact(cx, v, el, f) or_return }
		case:
			if !f.deleted { cx.dropped += {f.kind} }
		}
	}
	return nil
}

@(private = "file")
unquoted_attr_needs_quotes :: proc "contextless" (val: string) -> bool {
	if len(val) == 0 { return true }
	for c in transmute([]u8)val {
		switch c {
		case ' ', '\t', '\n', '\r', '\f', '"', '\'', '=', '<', '>', '`':
			return true
		}
	}
	return false
}

@(private = "file")
markup_item_bounds :: proc "contextless" (doc: ^tape.Document, vn: tape.Node_Index, lo, hi: u64) -> (head_lo, inline_hi: u64) {
	head_lo, inline_hi = edit.base_item_comment_bounds(doc, vn, lo, hi)
	for f in tape.facts_of(doc, vn) {
		if f.kind == .Instruction && f.lo < head_lo {
			head_lo = f.lo
		}
	}
	return head_lo, inline_hi
}

@(private)
delete_markup_item_comments :: proc(cx: ^Markup_Cx, v, owner: tape.Node_Index, skip_node: ^edit.Edit_Node = nil) -> edit.Error {
	for bf in tape.facts_of(cx.doc, v) {
		if bf.kind != .Comment && bf.kind != .Comment_Inline { continue }
		if skip_node != nil {
			if present, _ := fact_override_state(skip_node, bf.kind); present { continue }
		}
		edit.push_splice(cx.splices, bf.lo, bf.lo + u64(bf.n), base_node = owner, full_rewalk = true) or_return
	}
	return nil
}

@(private = "file")
emit_markup_attribute_fact :: proc(cx: ^Markup_Cx, v: tape.Node_Index, el: Element, f: edit.Fact_Override) -> edit.Error {
	if len(f.attr) == 0 || !cx.spec.is_name(transmute([]u8)f.attr) {
		return edit.refuse(.Bad_Name, "invalid markup attribute name", el.lo)
	}
	found_fact: tape.Fact
	has_existing := false
	for bf in tape.facts_of(cx.doc, v) {
		if bf.kind != .Attribute || bf.lo < el.lo || bf.lo >= el.open { continue }
		kt, _ := tape.attribute(cx.doc, bf)
		an_tmp := edit.decode_token_text_tmp(cx.doc, kt, cx.allocator) or_return
		if markup_name_eq(an_tmp.text, f.attr, cx.spec.case_fold) {
			found_fact, has_existing = bf, true
			break
		}
	}
	if f.deleted || len(f.values) == 0 {
		if !has_existing { return nil }
		fact_end := found_fact.lo + u64(found_fact.n)
		lo := found_fact.lo
		for lo > el.name && kernel.is_markup_ws(cx.src[lo - 1]) { lo -= 1 }
		// Keep one space after the tag name (or an unquoted value) when deleting an attribute immediately followed by another.
		if (lo == el.name || (cx.src[lo - 1] != '"' && cx.src[lo - 1] != '\'')) && lo < found_fact.lo && fact_end < u64(len(cx.src)) {
			next := cx.src[fact_end]
			if !kernel.is_markup_ws(next) && next != '>' && next != '/' { lo += 1 }
		}
		edit.push_splice(cx.splices, lo, fact_end, base_node = v, full_rewalk = true) or_return
		return nil
	}
	if has_existing {
		_, vt, has_eq := tape.attribute_parts(cx.doc, found_fact)
		fact_end := found_fact.lo + u64(found_fact.n)
		has_quotes := vt.lo > found_fact.lo && vt.lo + u64(vt.n) < fact_end &&
			(cx.src[vt.lo - 1] == '"' || cx.src[vt.lo - 1] == '\'') &&
			cx.src[vt.lo + u64(vt.n)] == cx.src[vt.lo - 1]
		buf := make([dynamic]u8, 0, len(f.values[0]) + 6, cx.allocator) or_return
		val := f.values[0]
		if has_quotes {
			cx.spec.spell_attr_val(cx.spec.data, val, cx.src[vt.lo - 1], &buf) or_return
			edit.push_splice(cx.splices, vt.lo, vt.lo + u64(vt.n), buf[:], v, full_rewalk = true) or_return
			return nil
		}
		if !has_eq {
			if len(val) == 0 { return nil }
			append(&buf, `="`) or_return
			cx.spec.spell_attr_val(cx.spec.data, val, '"', &buf) or_return
			append(&buf, '"') or_return
			edit.push_splice(cx.splices, vt.lo, vt.lo, buf[:], v, full_rewalk = true) or_return
			return nil
		}
		wrap := unquoted_attr_needs_quotes(val)
		if wrap { append(&buf, '"') or_return }
		cx.spec.spell_attr_val(cx.spec.data, val, '"', &buf) or_return
		if wrap { append(&buf, '"') or_return }
		edit.push_splice(cx.splices, vt.lo, vt.lo + u64(vt.n), buf[:], v, full_rewalk = true) or_return
		return nil
	}
	if el.name <= el.lo + 1 || el.name > u64(len(cx.src)) || (!el.empty && el.open <= el.name) {
		return edit.refuse(.Bad_Handle, "cannot insert attribute on degenerate markup element", el.lo)
	}
	ins_at := el.open if el.empty else el.open - 1
	if !el.empty && ins_at > el.name && cx.src[ins_at - 1] == '/' { ins_at -= 1 }
	buf := make([dynamic]u8, 0, len(f.attr) + len(f.values[0]) + 6, cx.allocator) or_return
	append_markup_attr(cx, f.attr, f.values[0], &buf, el.lo) or_return
	edit.push_splice(cx.splices, ins_at, ins_at, buf[:], v, full_rewalk = true) or_return
	return nil
}

@(private)
emit_markup_comment_fact :: proc(cx: ^Markup_Cx, v: tape.Node_Index, el: Element, f: edit.Fact_Override) -> edit.Error {
	existing := edit.collect_base_facts(cx.doc, v, f.kind, cx.allocator) or_return
	if f.deleted || len(f.values) == 0 {
		for bf in existing {
			edit.push_splice(cx.splices, bf.lo, bf.lo + u64(bf.n), base_node = v, full_rewalk = true) or_return
		}
		return nil
	}
	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	spell_markup_comment_runs(cx, f, &buf, el.lo) or_return
	if len(existing) > 0 {
		// Replace the first comment and delete the remaining ones individually so intervening PIs/DOCTYPE stay intact.
		edit.push_splice(cx.splices, existing[0].lo, existing[0].lo + u64(existing[0].n), buf[:], v, full_rewalk = true) or_return
		for bf in existing[1:] {
			edit.push_splice(cx.splices, bf.lo, bf.lo + u64(bf.n), base_node = v, full_rewalk = true) or_return
		}
		return nil
	}
	ins_at: u64
	#partial switch f.kind {
	case .Comment:
		ins_at = el.lo
	case .Comment_Inline:
		ins_at = el.hi
	case .Comment_Foot:
		if v == tape.ROOT {
			ins_at = el.hi
		} else {
			if el.empty {
				return edit.refuse(.Fact_No_Place, "self-closing markup element cannot hold a foot comment", el.lo)
			}
			if cx.spec.is_void != nil {
				tag := element_tag_name(cx, v, el) or_return
				if cx.spec.is_void(tag) {
					return edit.refuse(.Fact_No_Place, "void element cannot hold a foot comment", el.lo)
				}
			}
			ins_at = el.close
		}
	}
	edit.push_splice(cx.splices, ins_at, ins_at, buf[:], v, full_rewalk = true) or_return
	return nil
}

@(private = "file")
spell_markup_slot_inserts :: proc(cx: ^Markup_Cx, base_c: tape.Node_Index, d: ^edit.Container_Delta, slot_ins: []int, sep: string, sep_before: bool) -> (out: []u8, err: edit.Error) {
	b := make([dynamic]u8, 0, 64, cx.allocator) or_return
	for ins_i in slot_ins {
		ins := d.inserted_members[ins_i]
		use_sep := ins.key != tape.TEXT_KEY && len(sep) > 0
		if use_sep && sep_before { append(&b, sep) or_return }
		spell_markup_insert(cx, base_c, ins, &b) or_return
		if use_sep && !sep_before { append(&b, sep) or_return }
	}
	return b[:], nil
}

@(private)
emit_markup_container_delta :: proc(cx: ^Markup_Cx, h: edit.Handle, n: ^edit.Edit_Node, stack: ^[dynamic]edit.Handle) -> edit.Error {
	d := n.delta
	if d == nil || n.base == tape.NO_NODE { return nil }
	base_c := n.base
	items := make([dynamic]Child_Item, 0, 8, cx.allocator) or_return
	c, p, cerr := tape.children(tape.Reader{doc = cx.doc}, base_c, cx.allocator)
	if cerr != nil { return cerr }
	has_text := false
	if p == .Found {
		for {
			kn, vn, np := tape.next_child(tape.Reader{doc = cx.doc}, &c, .Group)
			if np != .Found { break }
			is_txt := is_text_run(cx.doc, vn)
			if is_txt { has_text = true }
			name := tape.TEXT_KEY if is_txt else string(tape.span_bytes(cx.doc, cx.doc.nodes[kn].lo, cx.doc.nodes[kn].n))
			lead, lo, hi := markup_extent(cx, vn)
			if len(items) > 0 && items[len(items) - 1].is_text { lead = lo }
			head_lo, inline_hi := markup_item_bounds(cx.doc, vn, lo, hi)
			is_del, ren_to, is_ren := markup_delta_status(d, name, u32(len(items)), cx.spec.case_fold)
			append(&items, Child_Item{kn, vn, name, ren_to, lead, lo, hi, head_lo, inline_hi, is_del, is_ren, is_txt}) or_return
		}
	}

	// Mark duplicate elements collapsed by array replacement before validating reorders or emitting renames.
	array_groups := make([dynamic]Markup_Array_Group, 0, 2, cx.allocator) or_return
	array_replaced := make([dynamic]string, 0, 2, cx.allocator) or_return
	pending_children := make([dynamic]edit.Handle, 0, 4, cx.allocator) or_return
	for &it in items {
		if it.deleted { continue }
		allow_group := len(d.order) == 0 && !it.renamed
		it.deleted = classify_markup_child(cx, it.name, it.vn, it.is_text, &array_groups, allow_group, &array_replaced, &pending_children) or_return
	}
	if len(d.order) > 0 && len(array_replaced) > 0 {
		return edit.refuse(.Layout_Reflow_Needed, "cannot reorder container with array-replaced element", cx.spec.element(cx.doc, base_c).lo)
	}

	if len(d.order) > 0 {
		deleted_flags := edit.make_deleted_flags(items[:], cx.allocator) or_return
		edit.validate_order(d.order[:], deleted_flags, len(d.inserted_members), cx.allocator) or_return
		if has_text {
			if !cx.opts.reflow {
				return edit.refuse(.Layout_Reflow_Needed, "cannot reorder markup element containing #text runs", cx.spec.element(cx.doc, base_c).lo)
			}
			return emit_markup_reflow(cx, h, n, base_c)
		}
	}

	for &it in items {
		if !it.deleted && it.renamed {
			if it.is_text || !cx.spec.is_name(transmute([]u8)it.ren_to) {
				return edit.refuse(.Bad_Name, "cannot rename #text or use invalid markup name")
			}
			for ar in array_replaced {
				if markup_name_eq(ar, it.name, cx.spec.case_fold) {
					return edit.refuse(.Layout_Reflow_Needed, "cannot rename element replaced by an array", cx.spec.element(cx.doc, it.vn).lo)
				}
			}
			el := cx.spec.element(cx.doc, it.vn)
			_ = element_tag_name(cx, it.vn, el) or_return
			ren_bytes := transmute([]u8)it.ren_to
			edit.push_splice(cx.splices, el.lo + 1, el.name, ren_bytes, base_c, full_rewalk = true) or_return
			if el.end_tag {
				end_name_hi := el.close + 1 + (el.name - el.lo)
				if el.close + 2 <= end_name_hi && end_name_hi <= el.hi {
					edit.push_splice(cx.splices, el.close + 2, end_name_hi, ren_bytes, base_c, full_rewalk = true) or_return
				}
			}
		}
	}
	for g in array_groups { emit_markup_array_group(cx, base_c, g.occ[:], g.first_h, g.first_n, stack) or_return }
	for ch in pending_children { append(stack, ch) or_return }

	if len(d.order) > 0 {
		if emit_markup_reorder(cx, base_c, d, items[:]) or_return { return nil }
	}
	return emit_markup_slot_edits(cx, base_c, d, items[:])
}

@(private = "file")
emit_markup_reorder :: proc(cx: ^Markup_Cx, base_c: tape.Node_Index, d: ^edit.Container_Delta, items: []Child_Item) -> (emitted: bool, err: edit.Error) {
	places := make([dynamic]int, 0, len(items), cx.allocator) or_return
	for it, i in items {
		if !it.deleted { append(&places, i) or_return }
	}
	if len(places) == 0 && len(d.inserted_members) == 0 { return false, nil }
	sep := ""
	if len(places) > 0 {
		last := items[places[len(places) - 1]]
		sep = string(cx.src[last.lead:last.lo])
	}
	moves := make([dynamic]edit.Move, 0, len(d.order) * 2, cx.allocator) or_return
	for raw, pos in d.order {
		k := int(raw)
		if pos > 0 {
			if pos < len(places) && places[pos] == places[pos - 1] + 1 {
				append(&moves, edit.Move{lo = items[places[pos - 1]].inline_hi, hi = items[places[pos]].head_lo}) or_return
			} else if len(sep) > 0 {
				edit.push_move_str(&moves, sep, cx.allocator) or_return
			}
		}
		if k < len(items) {
			append(&moves, edit.Move{lo = items[k].head_lo, hi = items[k].inline_hi}) or_return
		} else {
			ins := d.inserted_members[k - len(items)]
			b := make([dynamic]u8, 0, 64, cx.allocator) or_return
			spell_markup_insert(cx, base_c, ins, &b) or_return
			append(&moves, edit.Move{text = b[:], written = true}) or_return
		}
	}
	splice_lo, splice_hi: u64
	if len(items) > 0 {
		splice_lo, splice_hi = items[0].head_lo, items[len(items) - 1].inline_hi
	} else {
		parent_el := cx.spec.element(cx.doc, base_c)
		if parent_el.empty {
			return false, edit.refuse(.Layout_Reflow_Needed, "cannot reorder inserts into empty element", parent_el.lo)
		}
		splice_lo, splice_hi = parent_el.close, parent_el.close
	}
	edit.push_splice(cx.splices, splice_lo, splice_hi, base_node = base_c, full_rewalk = true, moves = moves[:]) or_return
	return true, nil
}

@(private = "file")
emit_markup_slot_edits :: proc(cx: ^Markup_Cx, base_c: tape.Node_Index, d: ^edit.Container_Delta, items: []Child_Item) -> edit.Error {
	parent_el := cx.spec.element(cx.doc, base_c)
	slots := make([][dynamic]int, len(items) + 1, cx.allocator) or_return
	for ins, i in d.inserted_members {
		slot := ins.at if (ins.at >= 0 && ins.at < len(items)) else len(items)
		if slots[slot].allocator.procedure == nil { slots[slot] = make([dynamic]int, 0, 2, cx.allocator) or_return }
		append(&slots[slot], i) or_return
	}

	sep := string(cx.src[items[len(items) - 1].lead:items[len(items) - 1].lo]) if len(items) > 0 else ""
	surviving := 0
	for it, k in items {
		slot_ins := slots[k]
		if it.deleted {
			txt := spell_markup_slot_inserts(cx, base_c, d, slot_ins[:], string(cx.src[it.lead:it.lo]), true) or_return if len(slot_ins) > 0 else nil
			edit.push_splice(cx.splices, it.lead, it.hi, txt, base_c, full_rewalk = true) or_return
			delete_markup_item_comments(cx, it.vn, base_c) or_return
		} else {
			surviving += 1
			if len(slot_ins) > 0 {
				txt := spell_markup_slot_inserts(cx, base_c, d, slot_ins[:], sep, false) or_return
				edit.push_splice(cx.splices, it.head_lo, it.head_lo, txt, base_c, full_rewalk = true) or_return
			}
		}
	}

	if surviving == 0 && len(d.inserted_members) == 0 && base_c != tape.ROOT && len(items) > 0 {
		last_hi := items[len(items) - 1].inline_hi
		if last_hi < parent_el.close {
			all_ws := true
			for q := last_hi; q < parent_el.close; q += 1 {
				if !kernel.is_markup_ws(cx.src[q]) { all_ws = false; break }
			}
			if all_ws { edit.push_splice(cx.splices, last_hi, parent_el.close, base_node = base_c, full_rewalk = true) or_return }
		}
	}

	if tail_ins := slots[len(items)]; len(tail_ins) > 0 {
		pos := items[len(items) - 1].inline_hi if len(items) > 0 else parent_el.close
		txt := spell_markup_slot_inserts(cx, base_c, d, tail_ins[:], sep if len(items) > 0 else "", true) or_return
		edit.push_splice(cx.splices, pos, pos, txt, base_c, full_rewalk = true) or_return
	}
	return nil
}

@(private = "file")
spell_markup_insert :: proc(cx: ^Markup_Cx, base_c: tape.Node_Index, ins: edit.Member_Insert, out: ^[dynamic]u8) -> edit.Error {
	if ins.key == tape.TEXT_KEY {
		if edit.node_kind(cx.ov, ins.value) == .Array || edit.node_kind(cx.ov, ins.value) == .Object {
			return edit.refuse(.Text_Markup, "cannot insert element or array as #text")
		}
		return cx.spec.spell_content(cx.spec.data, cx.ov, ins.value, tape.NO_NODE, out)
	}
	return spell_markup_element(cx, ins.key, ins.value, out, base_c)
}

@(private = "file")
emit_markup_reflow :: proc(cx: ^Markup_Cx, h: edit.Handle, n: ^edit.Edit_Node, base_c: tape.Node_Index) -> edit.Error {
	el := cx.spec.element(cx.doc, base_c)
	edit.drop_splices_in_range(cx.splices, el.open, el.close)
	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	spell_markup_content(cx, h, tape.NO_NODE, &buf, base_c) or_return
	foot_present, foot_active := fact_override_state(n, .Comment_Foot)
	if foot_active {
		spell_node_markup_comments(cx, n, .Comment_Foot, &buf) or_return
	} else if !foot_present {
		append_base_facts(cx.doc, base_c, .Comment_Foot, &buf) or_return
	}
	edit.push_splice(cx.splices, el.open, el.close, buf[:], base_c, full_rewalk = true, rewritten = true) or_return
	return nil
}
