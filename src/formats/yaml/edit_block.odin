package yaml

import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// YAML block container deltas, reordering, and regrouping.

@(private)
apply_container_delta :: proc(cx: ^Cx, h: edit.Handle, n: ^edit.Edit_Node, stack: ^[dynamic]edit.Handle) -> edit.Error {
	c, d := u32(n.base), n.delta
	if d == nil { return queue_child_edits(cx, c, stack) }
	if cx.flags[c] & {.Flow, .Bracket} == {.Flow} {
		if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "implicit pair in a flow sequence holds one member", cx.lo[c]) }
		return emit_yaml_reflow(cx, h, c)
	}

	items := items_of(cx, c) or_return
	is_obj := cx.doc.nodes[c].kind == .Object
	removed := make([]bool, len(items), cx.a) or_return
	mark_deleted_items(cx, items, d, removed, is_obj) or_return
	renames := build_rename_map(cx, d.renamed_members[:]) or_return if is_obj && len(d.renamed_members) > 0 else nil

	has_del := false
	for it, idx in items {
		if removed[idx] {
			has_del = true
			if it.key != u32(tape.NO_NODE) {
				unshare_or_refuse_subtree_anchors(cx, it.key, "deleting an anchored YAML key with live aliases requires reflow") or_return
				cx.dead[it.key] = true
			}
			unshare_or_refuse_subtree_anchors(cx, it.value, "deleting an anchored YAML node with live aliases requires reflow") or_return
			mark_dead_subtree(cx, it.value)
			continue
		}
		if len(renames) > 0 {
			kn := cx.doc.nodes[it.key]
			if kn.kind == .String || kn.kind == .Plain {
				tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(it.key), cx.a) or_return
				if new_k, has_ren := renames[tk_tmp.text]; has_ren {
					if frozen_of(cx, it.key) == .Anchored {
						if cx.opts.edit_anchors {
							unfreeze_anchor_in_place(cx, it.key)
						} else if cx.opts.reflow {
							unshare_anchor(cx, it.key) or_return
						} else {
							return edit.refuse(.Anchor_Edit_Requires_Reflow, "renaming an anchored YAML key with live aliases requires reflow", cx.lo[it.key])
						}
					}
					set_key(cx, it.key, new_k) or_return
				}
			}
		}
		if _, ch, ok := edited_node(cx, it.value); ok { append(stack, ch) or_return }
	}

	ins_count := len(d.inserted_members) if is_obj else len(d.inserted_elems)
	has_order := len(d.order) > 0
	if !has_del && ins_count == 0 && !has_order { return nil }

	if has_order {
		edit.validate_order(d.order[:], removed, ins_count, cx.a) or_return
		if reflowed := plan_anchor_reorder(cx, h, c, items, removed, d.order[:]) or_return; reflowed {
			return nil
		}
	}

	if .Bracket in cx.flags[c] { return regroup_flow(cx, h, n, c, items, removed, d, has_order) }
	if has_order { return reorder_block(cx, h, n, c, items, removed, d, has_del) }
	return regroup_block(cx, c, items, removed, d)
}

@(private)
spell_inserted_value :: proc(cx: ^Cx, ins_h: edit.Handle, fallback_style: tape.Style = .None) -> (out: []u8, err: edit.Error) {
	cn, ok := edit.get_node(cx.ov, ins_h)
	if !ok { return nil, edit.refuse(.Bad_Handle, "invalid inserted handle") }
	validate_overlay_comments(cx.ov, ins_h) or_return
	if cn.state == .Replaced && cn.val.kind == .Raw {
		raw := transmute([]u8)cn.val.text
		_ = validate_raw_value(raw, cx.spec, cx.yaml_opts, cx.a) or_return
		return raw, nil
	}
	b := make([dynamic]u8, 0, 64, cx.a) or_return
	cn_st, _ := edit.explicit_style(cn)
	if cn_st == .None && fallback_style != .None && cn.state == .Replaced && cn.val.kind == .String {
		cn_st = fallback_style
	}
	spell_overlay_value(cx, ins_h, cn, cn_st, &b) or_return
	return b[:], nil
}

// Splits leading `#` comment lines (emitted by root-comment materialization) off an inserted
// value's text. The caller places the first line at the item column; the remaining lines need the
// item column pre-indented because a block sequence's `- ` follows the comments.
@(private = "file")
split_leading_comments :: proc(text: []u8) -> (head, rest: []u8) {
	i := 0
	for i < len(text) {
		line_start := i
		for i < len(text) && text[i] != '\n' {
			i += 1
		}
		line_end := i
		if i < len(text) && text[i] == '\n' {
			i += 1
		}
		j := line_start
		for j < line_end && (text[j] == ' ' || text[j] == '\t') {
			j += 1
		}
		if j >= line_end || text[j] != '#' {
			return text[:line_start], text[line_start:]
		}
	}
	return text, nil
}

@(private = "file")
base_subtree_has_comment :: proc(cx: ^Cx, bn: tape.Node_Index, skip_root_kinds: tape.Facts, check_by_base: bool, depth: int) -> bool {
	doc := cx.doc
	if doc == nil || bn == tape.NO_NODE || uint(bn) >= uint(len(doc.nodes)) {
		return false
	}
	if doc.present & tape.COMMENTS == {} && (!check_by_base || cx.ov.present & tape.COMMENTS == {}) {
		return false
	}
	end := tape.node_after(doc, bn)
	for idx := bn; idx < end; idx += 1 {
		if idx > bn && check_by_base {
			if ch, has := cx.ov.by_base[idx]; has {
				if inserted_has_comment_depth(cx, ch, depth + 1) {
					return true
				}
				idx = tape.node_after(doc, idx) - 1
				continue
			}
		}
		if doc.present & tape.COMMENTS != {} {
			for f in tape.facts_of(doc, idx) {
				if f.kind not_in tape.COMMENTS {
					continue
				}
				if idx == bn && f.kind in skip_root_kinds {
					continue
				}
				return true
			}
		}
	}
	return false
}

@(private = "file")
inserted_has_comment_depth :: proc(cx: ^Cx, ins_h: edit.Handle, depth: int) -> bool {
	if depth > 256 {
		return true
	}
	n, ok := edit.get_node(cx.ov, ins_h)
	if !ok {
		return false
	}
	deleted_comments: tape.Facts
	for f in n.facts {
		if f.kind not_in tape.COMMENTS {
			continue
		}
		if f.deleted {
			deleted_comments += {f.kind}
			continue
		}
		return true
	}
	switch n.state {
	case .Replaced:
		#partial switch n.val.kind {
		case .Raw:
			return has_yaml_comment(transmute([]u8)n.val.text)
		case .Array:
			for eh in n.elems {
				if inserted_has_comment_depth(cx, eh, depth + 1) {
					return true
				}
			}
		case .Object:
			for m in n.members {
				if inserted_has_comment_depth(cx, m.value, depth + 1) {
					return true
				}
			}
		case .Base_Ref:
			return base_subtree_has_comment(cx, n.val.base_ref, deleted_comments, false, depth)
		}
	case .Ancestor:
		bn := edit.node_base_container(n)
		return base_subtree_has_comment(cx, bn, deleted_comments, edit.is_live_base_node(n), depth)
	case .Container_Delta:
		if d := n.delta; d != nil {
			for ins in d.inserted_elems {
				if inserted_has_comment_depth(cx, ins.value, depth + 1) {
					return true
				}
			}
			for ins in d.inserted_members {
				if inserted_has_comment_depth(cx, ins.value, depth + 1) {
					return true
				}
			}
		}
		bn := edit.node_base_container(n)
		return base_subtree_has_comment(cx, bn, deleted_comments, edit.is_live_base_node(n), depth)
	}
	return false
}

// Whether an inserted value or any of its descendants / base references carries a comment fact.
// Flow collections cannot hold comments between their items, so the flow composer refuses such an
// insert instead of emitting invalid YAML.
@(private)
inserted_has_comment :: proc(cx: ^Cx, ins_h: edit.Handle) -> bool {
	return inserted_has_comment_depth(cx, ins_h, 0)
}

@(private = "file")
block_insert_text :: proc(cx: ^Cx, key: string, is_obj: bool, vt: []u8, col: int) -> (out: []u8, err: edit.Error) {
	head, rest := split_leading_comments(vt)
	if len(head) == 0 {
		return member_text(cx, key, vt, is_obj, col)
	}
	// Materialized block values carry a separating newline after their root comments; the comment
	// lines are already placed above the key/`- `, so the value text starts at its first line.
	if len(rest) >= 2 && rest[0] == '\r' && rest[1] == '\n' {
		rest = rest[2:]
	} else if len(rest) > 0 && rest[0] == '\n' {
		rest = rest[1:]
	}
	b := make([dynamic]u8, 0, len(vt) + col + 8, cx.a) or_return
	hs := 0
	for hs < len(head) {
		le := hs
		for le < len(head) && head[le] != '\n' {
			le += 1
		}
		line_hi := le - 1 if le > hs && head[le - 1] == '\r' else le
		if hs > 0 {
			append(&b, cx.eol) or_return
			put_spaces_to(&b, col) or_return
		}
		append(&b, ..head[hs:line_hi]) or_return
		hs = le + 1 if le < len(head) else le
	}
	append(&b, cx.eol) or_return
	put_spaces_to(&b, col) or_return
	mt := member_text(cx, key, rest, is_obj, col) or_return
	append(&b, ..mt) or_return
	return b[:], nil
}

@(private = "file")
spell_block_insert :: proc(cx: ^Cx, d: ^edit.Container_Delta, is_obj: bool, ins_idx, col: int, fallback_style: tape.Style = .None) -> (text: []u8, at: int, err: edit.Error) {
	if is_obj {
		ins := d.inserted_members[ins_idx]
		vt := spell_inserted_value(cx, ins.value, fallback_style) or_return
		return block_insert_text(cx, ins.key, true, vt, col) or_return, ins.at, nil
	}
	ins := d.inserted_elems[ins_idx]
	vt := spell_inserted_value(cx, ins.value, fallback_style) or_return
	return block_insert_text(cx, "", false, vt, col) or_return, ins.at, nil
}

@(private = "file")
yaml_lazy_insert_style :: proc(cx: ^Cx, c: u32, items_empty: bool, vh: edit.Handle, probed: ^edit.Sibling_Style, have_probed: ^bool) -> tape.Style {
	cn, cok := edit.get_node(cx.ov, vh)
	if !cok || cn.state != .Replaced || cn.val.kind != .String {
		return .None
	}
	if st, _ := edit.explicit_style(cn); st != .None {
		return .None
	}
	if !have_probed^ {
		probed^ = yaml_probe_style(cx, c, items_empty)
		have_probed^ = true
	}
	return yaml_quote_to_style(probed^.quote)
}

@(private = "file")
reorder_block :: proc(cx: ^Cx, h: edit.Handle, n: ^edit.Edit_Node, c: u32, items: []Item, removed: []bool, d: ^edit.Container_Delta, has_del: bool) -> edit.Error {
	src, count_base, is_obj := cx.src, len(items), cx.doc.nodes[c].kind == .Object
	if count_base == 0 {
		if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "reordering empty YAML block container requires reflow", cx.lo[c]) }
		return emit_yaml_reflow(cx, h, c)
	}
	col := column_of(src, items[0].start)
	compact := !yaml_first_on_line(src, items[0].start)

	lo := make([]u64, count_base, cx.a) or_return
	hi := make([]u64, count_base, cx.a) or_return
	for j := count_base - 1; j >= 0; j -= 1 {
		if j == 0 && compact {
			lo[j] = items[0].start
		} else {
			lo[j] = yaml_line_start(src, head_of(cx, items, j))
		}
		hi[j] = member_end(cx, items[j], col)
		if j + 1 < count_base { hi[j] = min(hi[j], lo[j + 1]) }
	}

	surv: [dynamic]int
	if has_del {
		surv = make([dynamic]int, 0, count_base, cx.a) or_return
		for r, j in removed {
			if !r { append(&surv, j) or_return }
		}
	}

	end := hi[count_base - 1]
	open_end := end > 0 && src[end - 1] != '\n'
	moves := make([dynamic]edit.Move, 0, 3 * len(d.order), cx.a) or_return
	probed: edit.Sibling_Style
	have_probed := false

	for raw, p in d.order {
		if p > 0 {
			if !has_del {
				if p < count_base && hi[p - 1] < lo[p] {
					append(&moves, edit.Move{text = src[hi[p - 1]:lo[p]], written = true}) or_return
				}
			} else if p < len(surv) {
				prev_s, cur_s := surv[p - 1], surv[p]
				if cur_s == prev_s + 1 && hi[prev_s] < lo[cur_s] {
					append(&moves, edit.Move{text = src[hi[prev_s]:lo[cur_s]], written = true}) or_return
				}
			}
		}
		last, k := p == len(d.order) - 1, int(raw)
		if k >= count_base {
			ins_idx := k - count_base
			vh := d.inserted_members[ins_idx].value if is_obj else d.inserted_elems[ins_idx].value
			fb := yaml_lazy_insert_style(cx, c, count_base == 0, vh, &probed, &have_probed)
			m, _ := spell_block_insert(cx, d, is_obj, ins_idx, col, fb) or_return
			b := make([dynamic]u8, 0, len(m) + col + 2, cx.a) or_return
			if !(compact && p == 0) { put_spaces_to(&b, col) or_return }
			append(&b, ..m) or_return
			if !(last && open_end) { append(&b, cx.eol) or_return }
			append(&moves, edit.Move{text = b[:], written = true}) or_return
			continue
		}
		from, to := lo[k], hi[k]
		if compact && p == 0 && k != 0 {
			if yaml_line_start(src, from) != yaml_line_start(src, items[k].start) {
				if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "member with head comments cannot move onto compact dash line", items[k].start) }
				return emit_yaml_reflow(cx, h, c)
			}
			from = items[k].start
		}
		if compact && p != 0 && k == 0 {
			b := make([dynamic]u8, 0, col, cx.a) or_return
			put_spaces_to(&b, col) or_return
			append(&moves, edit.Move{text = b[:], written = true}) or_return
		}
		if open_end && last && k != count_base - 1 && to > from && src[to - 1] == '\n' {
			to -= 1
			if to > from && src[to - 1] == '\r' { to -= 1 }
		}
		append(&moves, edit.Move{lo = from, hi = to}) or_return
		if open_end && !last && k == count_base - 1 {
			append(&moves, edit.Move{text = transmute([]u8)cx.eol, written = true}) or_return
		}
	}
	append(cx.splices, edit.Splice{lo = lo[0], hi = end, moves = moves[:], seq = len(cx.splices), base_node = tape.Node_Index(c)}) or_return
	return nil
}

@(private)
first_comment_line :: proc "contextless" (src: []u8, lo, hi: u64) -> (c_ls: u64, found: bool) #no_bounds_check {
	p := lo
	if p > 0 && p < hi && src[p - 1] != '\n' {
		p = edit.next_line(src, p)
	}
	for p < hi {
		q := edit.skip_hws(src, p, hi)
		if q < hi && src[q] == '#' { return p, true }
		nl := edit.next_line(src, p)
		if nl <= p { break }
		p = nl
	}
	return 0, false
}

@(private = "file")
blank_or_block_start :: proc "contextless" (cx: ^Cx, c: u32, run_start: u64) -> bool #no_bounds_check {
	src := cx.src
	if run_start == 0 { return true }
	prev_ls := yaml_line_start(src, run_start - 1)
	if c != 0 && prev_ls < yaml_line_start(src, cx.lo[c]) { return true }
	return src[run_start - 1] == '\n' && blank_line(src, prev_ls)
}

@(private = "file")
regroup_block :: proc(cx: ^Cx, c: u32, items: []Item, removed: []bool, d: ^edit.Container_Delta) -> edit.Error {
	src, num_items, is_obj := cx.src, len(items), cx.doc.nodes[c].kind == .Object
	if num_items == 0 {
		return edit.refuse(.Layout_Reflow_Needed, "editing empty YAML block container requires reflow", cx.lo[c])
	}
	left := num_items
	for r in removed { left -= int(r) }
	col := column_of(src, items[0].start)
	compact := !yaml_first_on_line(src, items[0].start)
	ins_n := len(d.inserted_members) if is_obj else len(d.inserted_elems)

	if left == 0 && ins_n == 0 {
		p := cx.parent[c]
		if hh := yaml_line_start(src, head_of(cx, items, 0)); (p == u32(tape.NO_NODE) || cx.doc.nodes[p].kind != .Object) && !compact && hh < yaml_line_start(src, items[0].start) {
			edit.push_splice(cx.splices, hh, yaml_line_start(src, items[0].start), nil, tape.Node_Index(c)) or_return
		}
		return place(cx, c, transmute([]u8)string("{}" if is_obj else "[]"), {form = .Inline}, false)
	}

	Block_Ins :: struct { at: int, text: []u8 }
	sorted_ins := make([]Block_Ins, ins_n, cx.a) or_return
	probed: edit.Sibling_Style
	have_probed := false
	for i in 0 ..< ins_n {
		vh := d.inserted_members[i].value if is_obj else d.inserted_elems[i].value
		fb := yaml_lazy_insert_style(cx, c, num_items == 0, vh, &probed, &have_probed)
		mt, raw_at := spell_block_insert(cx, d, is_obj, i, col, fb) or_return
		sorted_ins[i] = {at = num_items if raw_at < 0 || raw_at > num_items else raw_at, text = mt}
	}
	base_sort.stable_by(sorted_ins, proc(a, b: Block_Ins) -> bool { return a.at < b.at })

	joined := false
	if compact && removed[0] {
		has_at_1 := false
		for bi in sorted_ins { if bi.at == 1 { has_at_1 = true; break } }
		has_gap_c := false
		if num_items > 1 { _, has_gap_c = first_comment_line(src, items[0].end, items[1].start) }
		joined = num_items > 1 && !removed[1] && head_of(cx, items, 1) == items[1].start && !has_at_1 && !has_gap_c
		if joined {
			edit.push_splice(cx.splices, items[0].start, items[1].start, nil, tape.Node_Index(c)) or_return
		} else {
			q := items[0].end
			if q > 0 && src[q - 1] == '\n' {
				q -= 1
				if q > 0 && src[q - 1] == '\r' { q -= 1 }
			} else {
				q = content_end(src, q)
			}
			edit.push_splice(cx.splices, edit.trim_left_hws(src, items[0].start), q, nil, tape.Node_Index(c)) or_return
		}
	}
	run_start, run_end := u64(0), u64(0)
	has_run := false
	for j in 0 ..< num_items {
		if !removed[j] || (j == 0 && compact) {
			has_run = false
			continue
		}
		from := slot_at(cx, items, j, compact)
		next_slot := slot_at(cx, items, j + 1, compact)
		if !has_run || from != run_end {
			run_start = from
		}
		del_hi := next_slot
		if j + 1 < num_items {
			mend := min(member_end(cx, items[j], col), next_slot)
			if c_ls, has_c := first_comment_line(src, mend, next_slot); has_c {
				del_hi = c_ls if blank_or_block_start(cx, c, run_start) else mend
			}
		}
		run_end = del_hi
		has_run = del_hi == next_slot
		edit.push_splice(cx.splices, from, del_hi, nil, tape.Node_Index(c)) or_return
	}
	for idx := 0; idx < len(sorted_ins); {
		at := sorted_ins[idx].at
		b := make([dynamic]u8, 0, 64, cx.a) or_return
		if at == 0 && compact && (!removed[0] || joined) {
			for idx < len(sorted_ins) && sorted_ins[idx].at == at {
				append(&b, ..sorted_ins[idx].text) or_return
				append_eol_indent(cx, &b, col) or_return
				idx += 1
			}
			edit.push_splice(cx.splices, items[0].start, items[0].start, b[:], tape.Node_Index(c)) or_return
			continue
		}
		pos := slot_at(cx, items, 1 if (at == 0 && compact) else at, compact)
		eof_no_nl := pos == u64(len(src)) && (pos == 0 || src[pos - 1] != '\n')
		for idx < len(sorted_ins) && sorted_ins[idx].at == at {
			if eof_no_nl {
				append_eol_indent(cx, &b, col) or_return
				append(&b, ..sorted_ins[idx].text) or_return
			} else {
				put_spaces_to(&b, col) or_return
				append(&b, ..sorted_ins[idx].text) or_return
				append(&b, cx.eol) or_return
			}
			idx += 1
		}
		edit.push_splice(cx.splices, pos, pos, b[:], tape.Node_Index(c), end_insert = at == num_items) or_return
	}
	return nil
}

