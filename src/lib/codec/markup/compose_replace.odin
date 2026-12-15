package markup

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Element replacement, iterative in-place object matching, and grouped array replacement (LIS).

@(private)
Markup_Array_Group :: struct {
	name:    string,
	first_h: edit.Handle,
	first_n: ^edit.Edit_Node,
	occ:     [dynamic]tape.Node_Index,
}

@(private)
markup_array_group_append :: proc(groups: []Markup_Array_Group, ename: string, vn: tape.Node_Index, case_fold: bool) -> (matched: bool, err: runtime.Allocator_Error) {
	for &g in groups {
		if markup_name_eq(g.name, ename, case_fold) {
			append(&g.occ, vn) or_return
			return true, nil
		}
	}
	return false, nil
}

@(private)
markup_array_group_add :: proc(
	groups: ^[dynamic]Markup_Array_Group, ename: string, vn: tape.Node_Index,
	first_h: edit.Handle, first_n: ^edit.Edit_Node, allocator: runtime.Allocator,
) -> runtime.Allocator_Error {
	occ := make([dynamic]tape.Node_Index, 0, 4, allocator) or_return
	append(&occ, vn) or_return
	append(groups, Markup_Array_Group{name = ename, first_h = first_h, first_n = first_n, occ = occ}) or_return
	return nil
}

@(private)
emit_markup_replace :: proc(cx: ^Markup_Cx, h: edit.Handle, n: ^edit.Edit_Node) -> edit.Error {
	if n.base == tape.NO_NODE { return nil }
	v := n.base
	if v == tape.ROOT {
		if edit.node_kind(cx.ov, h) != .Object {
			return edit.refuse(.Root_Shape, "markup document root must have exactly one root element", v)
		}
		ms, _ := edit.effective_members(cx.ov, h, cx.allocator) or_return
		if !cx.spec.multi_root && (len(ms) != 1 || effective_kind(cx, ms[0].handle, ms[0].base_val) == .Array) {
			return edit.refuse(.Root_Shape, "markup document root must have exactly one root element", v)
		}
		el := cx.spec.element(cx.doc, v)
		buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
		for m in ms {
			if m.key == tape.TEXT_KEY {
				if !cx.spec.multi_root { return edit.refuse(.Bad_Name, "invalid markup root element name", v) }
				if mk := effective_kind(cx, m.handle, m.base_val); mk == .Array || mk == .Object {
					return edit.refuse(.Text_Markup, "cannot insert element or array as #text", v)
				}
				cx.spec.spell_content(cx.spec.data, cx.ov, m.handle, m.base_val, &buf) or_return
			} else {
				if !cx.spec.is_name(transmute([]u8)m.key) { return edit.refuse(.Bad_Name, "invalid markup root element name", v) }
				if m.handle != edit.NO_HANDLE {
					spell_markup_element(cx, m.key, m.handle, &buf, tape.ROOT) or_return
				} else {
					spell_markup_run(cx, {op = .Element_One, name = m.key, val_h = edit.NO_HANDLE, base_node = m.base_val}, &buf) or_return
				}
			}
		}
		edit.push_splice(cx.splices, el.lo, el.hi, buf[:], v, full_rewalk = true) or_return
		if len(n.facts) > 0 { emit_markup_facts(cx, n) or_return }
		return nil
	}
	if is_text_run(cx.doc, v) {
		if k := edit.node_kind(cx.ov, h); k == .Array || k == .Object {
			return edit.refuse(.Text_Markup, "cannot replace #text run with element or array", v)
		}
		node := cx.doc.nodes[v]
		buf := make([dynamic]u8, 0, 32, cx.allocator) or_return
		cx.spec.spell_content(cx.spec.data, cx.ov, h, tape.NO_NODE, &buf) or_return
		edit.push_splice(cx.splices, node.lo, node.lo + u64(node.n), buf[:], v, subtree_only = true) or_return
		return nil
	}

	el := cx.spec.element(cx.doc, v)
	tag_name := element_tag_name(cx, v, el) or_return
	expanded := false
	if n.state == .Replaced && n.val.kind == .Array {
		if len(n.elems) == 0 {
			return edit.refuse(.Empty_Markup_Array, "markup element cannot be replaced by an empty array", v)
		}
		for eh in n.elems {
			if edit.node_kind(cx.ov, eh) == .Array {
				return edit.refuse(.Nested_Markup_Array, "markup does not support nested arrays", v)
			}
		}
		e0_node, _ := edit.get_node(cx.ov, n.elems[0])
		_, e0_has_foot := fact_override_state(e0_node, .Comment_Foot)
		expanded = emit_element_content_splice(cx, v, el, tag_name, n.elems[0], e0_node if e0_has_foot else n) or_return
		if needs_fact_emit(cx, e0_node, v) {
			emit_markup_facts_for(cx, v, el, e0_node, skip_foot = expanded) or_return
		}
		if len(n.elems) > 1 {
			lead, lo, hi := markup_extent(cx, v)
			sep := string(cx.src[lead:lo])
			more := make([dynamic]u8, 0, 64, cx.allocator) or_return
			for eh in n.elems[1:] {
				append(&more, sep) or_return
				spell_markup_element(cx, tag_name, eh, &more, v, dest_include_self = false) or_return
			}
			edit.push_splice(cx.splices, hi, hi, more[:], v, full_rewalk = true) or_return
		}
	} else if cx.spec.is_void == nil && n.state == .Replaced && n.val.kind == .Object && cx.doc.nodes[v].kind == .Object && !el.empty && (emit_object_inplace_replace(cx, v, n) or_return) {
		expanded = false
	} else {
		expanded = emit_element_content_splice(cx, v, el, tag_name, h, n) or_return
	}
	if needs_fact_emit(cx, n, v) {
		emit_markup_facts_for(cx, v, el, n, skip_foot = expanded) or_return
	}
	return nil
}

@(private = "file")
Inplace_Frame :: struct {
	vn:      tape.Node_Index,
	h:       edit.Handle,
	mn:      ^edit.Edit_Node,
	is_text: bool,
}

@(private = "file")
match_inplace_children :: proc(cx: ^Markup_Cx, v: tape.Node_Index, n: ^edit.Edit_Node, out: ^[dynamic]Inplace_Frame) -> (matched: bool, err: edit.Error) {
	clear(out)
	c, p, cerr := tape.children(tape.Reader{doc = cx.doc}, v, cx.allocator)
	if cerr != nil { return false, cerr }
	if p != .Found || len(n.members) == 0 { return false, nil }
	idx := 0
	for {
		kn, vn, np := tape.next_child(tape.Reader{doc = cx.doc}, &c, .Group)
		if np != .Found { break }
		if idx >= len(n.members) { return false, nil }
		m := n.members[idx]
		is_txt := is_text_run(cx.doc, vn)
		name := tape.TEXT_KEY if is_txt else string(tape.span_bytes(cx.doc, cx.doc.nodes[kn].lo, cx.doc.nodes[kn].n))
		if !markup_name_eq(name, m.key, cx.spec.case_fold) { return false, nil }
		mk := edit.node_kind(cx.ov, m.value)
		if (is_txt && (mk == .Array || mk == .Object)) || (!is_txt && mk == .Array) { return false, nil }
		mn, _ := edit.get_node(cx.ov, m.value)
		append(out, Inplace_Frame{vn = vn, h = m.value, mn = mn, is_text = is_txt}) or_return
		idx += 1
	}
	return idx == len(n.members), nil
}

// Iteratively matches replaced object trees against untouched base element shapes so nested tags,
// attributes, and inter-tag bytes survive in place without native recursion over DOM depth.
@(private = "file")
emit_object_inplace_replace :: proc(cx: ^Markup_Cx, v: tape.Node_Index, n: ^edit.Edit_Node) -> (handled: bool, err: edit.Error) {
	kids := make([dynamic]Inplace_Frame, 0, len(n.members), cx.allocator) or_return
	if !(match_inplace_children(cx, v, n, &kids) or_return) { return false, nil }
	work := make([dynamic]Inplace_Frame, 0, len(kids), cx.allocator) or_return
	#reverse for f in kids { append(&work, f) or_return }
	for len(work) > 0 {
		f := pop(&work)
		if f.mn == nil { continue }
		if f.is_text {
			if f.mn.state == .Replaced && f.mn.val.kind == .Base_Ref && f.mn.val.base_ref == f.vn { continue }
			bn := cx.doc.nodes[f.vn]
			buf := make([dynamic]u8, 0, 32, cx.allocator) or_return
			cx.spec.spell_content(cx.spec.data, cx.ov, f.h, tape.NO_NODE, &buf) or_return
			edit.push_splice(cx.splices, bn.lo, bn.lo + u64(bn.n), buf[:], f.vn, subtree_only = true) or_return
			continue
		}
		cel := cx.spec.element(cx.doc, f.vn)
		ctag := element_tag_name(cx, f.vn, cel) or_return
		if f.mn.state == .Replaced && f.mn.val.kind == .Base_Ref && f.mn.val.base_ref == f.vn {
			if len(f.mn.facts) > 0 { emit_markup_facts_for(cx, f.vn, cel, f.mn, skip_foot = false) or_return }
			continue
		}
		if f.mn.state == .Replaced && f.mn.val.kind == .Object && cx.doc.nodes[f.vn].kind == .Object && !cel.empty && (match_inplace_children(cx, f.vn, f.mn, &kids) or_return) {
			if len(f.mn.facts) > 0 { emit_markup_facts_for(cx, f.vn, cel, f.mn, skip_foot = false) or_return }
			#reverse for cf in kids { append(&work, cf) or_return }
			continue
		}
		cexp := emit_element_content_splice(cx, f.vn, cel, ctag, f.h, f.mn) or_return
		if needs_fact_emit(cx, f.mn, f.vn) {
			emit_markup_facts_for(cx, f.vn, cel, f.mn, skip_foot = cexp) or_return
		}
	}
	return true, nil
}

@(private = "file")
emit_element_content_splice :: proc(cx: ^Markup_Cx, v: tape.Node_Index, el: Element, tag_name: string, val_h: edit.Handle, foot_owner: ^edit.Edit_Node) -> (expanded: bool, err: edit.Error) {
	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	spell_markup_content(cx, val_h, tape.NO_NODE, &buf, v) or_return
	if len(buf) > 0 && cx.spec.is_void != nil && cx.spec.is_void(tag_name) {
		return false, edit.refuse(.Void_Content, "void element cannot hold content", v, el.lo)
	}
	if !el.empty {
		edit.push_splice(cx.splices, el.open, el.close, buf[:], v, subtree_only = true) or_return
		return false, nil
	}
	if len(buf) > 0 {
		exp := make([dynamic]u8, 0, len(buf) + len(tag_name) + 5, cx.allocator) or_return
		append(&exp, '>') or_return
		append(&exp, ..buf[:]) or_return
		if foot_owner != nil { spell_node_markup_comments(cx, foot_owner, .Comment_Foot, &exp) or_return }
		append_markup_close_tag(&exp, tag_name) or_return
		// Expanding `<a/>` into `>content</a>` crosses the element tag boundary and requires a full rebuild.
		edit.push_splice(cx.splices, el.open, el.hi, exp[:], v, subtree_only = false, full_rewalk = true) or_return
		return true, nil
	}
	return false, nil
}

@(private)
emit_markup_array_group :: proc(
	cx: ^Markup_Cx, base_c: tape.Node_Index, occ: []tape.Node_Index,
	first_h: edit.Handle, cn: ^edit.Edit_Node, stack: ^[dynamic]edit.Handle,
) -> edit.Error {
	if len(cn.elems) == 0 {
		return edit.refuse(.Empty_Markup_Array, "markup element cannot be replaced by an empty array", occ[0])
	}
	for eh in cn.elems {
		if edit.node_kind(cx.ov, eh) == .Array {
			return edit.refuse(.Nested_Markup_Array, "markup does not support nested arrays", occ[0])
		}
	}

	elem_occ := make([]int, len(cn.elems), cx.allocator) or_return
	for eh, j in cn.elems {
		elem_occ[j] = -1
		en, ok := edit.get_node(cx.ov, eh)
		if !ok { continue }
		bn := en.val.base_ref if (en.state == .Replaced && en.val.kind == .Base_Ref) else (edit.node_base_container(en) if en.state != .Replaced else tape.NO_NODE)
		if bn == tape.NO_NODE { continue }
		for ovn, oi in occ {
			if ovn == bn { elem_occ[j] = oi; break }
		}
	}

	// Longest increasing subsequence of `(ej, occ_idx)` keeps surviving base occurrences in place.
	Match_Pair :: struct { ej, oi: int }
	tails_val := make([dynamic]int, 0, min(len(cn.elems), len(occ)), cx.allocator) or_return
	tails_j := make([dynamic]int, 0, min(len(cn.elems), len(occ)), cx.allocator) or_return
	prev_j := make([]int, len(cn.elems), cx.allocator) or_return
	for &p in prev_j { p = -1 }
	for oi, j in elem_occ {
		if oi < 0 { continue }
		lo, hi := 0, len(tails_val)
		for lo < hi {
			mid := lo + (hi - lo) >> 1
			if tails_val[mid] < oi { lo = mid + 1 } else { hi = mid }
		}
		if lo > 0 { prev_j[j] = tails_j[lo - 1] }
		if lo == len(tails_val) {
			append(&tails_val, oi) or_return
			append(&tails_j, j) or_return
		} else if oi < tails_val[lo] {
			tails_val[lo], tails_j[lo] = oi, j
		}
	}

	if len(tails_j) == 0 {
		emit_markup_replace(cx, first_h, cn) or_return
		for vn in occ[1:] {
			lead, _, hi := markup_extent(cx, vn)
			edit.push_splice(cx.splices, lead, hi, base_node = base_c, full_rewalk = true) or_return
		}
		return nil
	}

	matched := make([]Match_Pair, len(tails_j), cx.allocator) or_return
	for cur, k := tails_j[len(tails_j) - 1], len(tails_j) - 1; k >= 0; k -= 1 {
		matched[k] = {ej = cur, oi = elem_occ[cur]}
		cur = prev_j[cur]
	}

	el0 := cx.spec.element(cx.doc, occ[0])
	tag_name := element_tag_name(cx, occ[0], el0) or_return

	for mp in matched {
		eh, vn := cn.elems[mp.ej], occ[mp.oi]
		if en, ok := edit.get_node(cx.ov, eh); ok {
			if en.state == .Replaced && en.val.kind == .Base_Ref {
				if len(en.facts) > 0 { emit_markup_facts_for(cx, vn, cx.spec.element(cx.doc, vn), en, skip_foot = false) or_return }
			} else if en.has_edits {
				if en.base != tape.NO_NODE {
					append(stack, eh) or_return
				} else {
					el := cx.spec.element(cx.doc, vn)
					exp := emit_element_content_splice(cx, vn, el, tag_name, eh, en) or_return if en.state == .Container_Delta else false
					if needs_fact_emit(cx, en, vn) {
						emit_markup_facts_for(cx, vn, el, en, skip_foot = exp) or_return
					}
				}
			}
		}
		if mp.oi == 0 && len(cn.facts) > 0 { emit_markup_facts_for(cx, occ[0], el0, cn, skip_foot = false) or_return }
	}

	for g in 0 ..= len(matched) {
		ej_lo := 0 if g == 0 else matched[g - 1].ej + 1
		ej_hi := matched[g].ej if g < len(matched) else len(cn.elems)
		oi_lo := 0 if g == 0 else matched[g - 1].oi + 1
		oi_hi := matched[g].oi if g < len(matched) else len(occ)

		ins_n, del_n := ej_hi - ej_lo, oi_hi - oi_lo
		paired := min(ins_n, del_n)

		for k in 0 ..< paired {
			vn := occ[oi_lo + k]
			el := cx.spec.element(cx.doc, vn)
			buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
			spell_markup_element(cx, tag_name, cn.elems[ej_lo + k], &buf, base_c) or_return
			edit.push_splice(cx.splices, el.lo, el.hi, buf[:], base_c, full_rewalk = true) or_return
		}
		for k in paired ..< del_n {
			lead, _, hi := markup_extent(cx, occ[oi_lo + k])
			edit.push_splice(cx.splices, lead, hi, base_node = base_c, full_rewalk = true) or_return
		}
		if ins_n > paired {
			more := make([dynamic]u8, 0, 64, cx.allocator) or_return
			after := paired > 0 || g > 0
			anchor := (occ[oi_lo + paired - 1] if paired > 0 else occ[matched[g - 1].oi]) if after else occ[matched[0].oi]
			lead, lo, hi := markup_extent(cx, anchor)
			sep := string(cx.src[lead:lo])
			for eh in cn.elems[ej_lo + paired : ej_hi] {
				if after { append(&more, sep) or_return }
				spell_markup_element(cx, tag_name, eh, &more, base_c) or_return
				if !after { append(&more, sep) or_return }
			}
			pos := hi if after else lo
			edit.push_splice(cx.splices, pos, pos, more[:], base_c, full_rewalk = true) or_return
		}
	}
	return nil
}
