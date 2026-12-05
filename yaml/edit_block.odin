package yaml

import "core:bytes"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// YAML block container deltas, anchor reorder/unsharing, and merge-key mapping updates.

@(private)
apply_container_delta :: proc(cx: ^Cx, h: Handle, n: ^edit.Edit_Node, stack: ^[dynamic]Handle) -> Edit_Error {
	c, d := u32(n.base), n.delta
	if d == nil { return queue_child_edits(cx, c, stack) }
	if cx.flags[c] & {.Flow, .Bracket} == {.Flow} {
		if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "implicit pair in a flow sequence holds one member", n.base, cx.lo[c]) }
		return emit_yaml_reflow(cx, h, c)
	}

	items := items_of(cx, c) or_return
	is_obj := cx.doc.nodes[c].kind == .Object
	removed := make([]bool, len(items), cx.a) or_return

	if is_obj && len(d.deleted_keys) > 0 {
		del_keys := make(map[string]struct{}, len(d.deleted_keys), cx.a) or_return
		for dk in d.deleted_keys { if _, merr := map_insert(&del_keys, dk, struct{}{}); merr != nil { return merr } }
		for it, idx in items {
			tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(it.key), cx.a) or_return
			if tk_tmp.text in del_keys { removed[idx] = true }
		}
	} else if !is_obj {
		for di in d.deleted_indices { if int(di) < len(items) { removed[di] = true } }
	}

	renames: map[string]string
	if is_obj && len(d.renamed_members) > 0 {
		renames = make(map[string]string, len(d.renamed_members), cx.a) or_return
		for r in d.renamed_members { if _, merr := map_insert(&renames, r.old_key, r.new_key); merr != nil { return merr } }
	}

	has_del := false
	for it, idx in items {
		if removed[idx] {
			has_del = true
			if it.key != NIL { cx.dead[it.key] = true }
			mark_dead_subtree(cx, it.value)
			continue
		}
		if len(renames) > 0 {
			tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(it.key), cx.a) or_return
			if new_k, has_ren := renames[tk_tmp.text]; has_ren {
				set_key(cx, it.key, new_k) or_return
			}
		}
		if ch, has := cx.ov.by_base[tape.Node_Index(it.value)]; has {
			if cn, ok := edit.get_node(cx.ov, ch); ok && cn.has_edits { append(stack, ch) or_return }
		}
	}

	ins_count := len(d.inserted_members) if is_obj else len(d.inserted_elems)
	has_order := len(d.order) > 0
	if !has_del && ins_count == 0 && !has_order { return nil }

	if has_order {
		edit.validate_order(d.order[:], removed, ins_count, cx.a) or_return
		plan_anchor_reorder(cx, c, items, removed, d.order[:]) or_return
	}

	if .Bracket in cx.flags[c] { return regroup_flow(cx, h, n, c, items, removed, d, has_order) }
	if has_order { return reorder_block(cx, h, n, c, items, removed, d) }
	return regroup_block(cx, c, items, removed, d)
}

@(private)
plan_anchor_reorder :: proc(cx: ^Cx, c: u32, items: []Item, removed: []bool, order: []u32) -> Edit_Error {
	doc := cx.doc
	if .Alias not_in doc.present { return nil }
	n_nodes := len(doc.nodes)
	place_of := make([]int, len(items), cx.a) or_return
	slice.fill(place_of, -1)
	for raw, p in order {
		if int(raw) < len(items) { place_of[int(raw)] = p }
	}

	// Count total anchor definitions per name across the entire document to catch shadowing conflicts.
	def_count := make(map[string]int, 8, cx.a) or_return
	for i := u32(0); i < u32(n_nodes); i += 1 {
		if name, _, ok := anchor_name_of(doc, i); ok {
			cur := def_count[name] + 1
			if _, merr := map_insert(&def_count, name, cur); merr != nil { return merr }
		}
	}

	// Check for duplicate-name shadowing crossings (same name defined >1 time in doc, relative order changes).
	Named :: struct { place: int, names: [dynamic]string }
	named := make([dynamic]Named, 0, len(items), cx.a) or_return
	item_of := make([]int, n_nodes, cx.a) or_return
	slice.fill(item_of, -1)
	Anchor_Swap :: struct { anchor, alias: u32, name: string, k_anchor, k_alias: int, skip: bool }
	anchors_in_c := make([dynamic]u32, 0, 4, cx.a) or_return
	aliases_in_c := make([dynamic]u32, 0, 8, cx.a) or_return

	for it, k in items {
		if removed[k] { continue }
		first := it.key if it.key != NIL else it.value
		end := it.value + subtree_len(doc, tape.Node_Index(it.value))
		dup_names := make([dynamic]string, 0, 4, cx.a) or_return
		for i := first; i < end; i += 1 {
			item_of[i] = k
			for f in tape.facts_of(doc, tape.Node_Index(i)) {
				if f.kind == .Anchor || f.kind == .Alias {
					raw := tape.span_bytes(doc, f.lo, f.n)
					nm := string(raw[1:]) if len(raw) > 0 && (raw[0] == '&' || raw[0] == '*') else string(raw)
					if def_count[nm] > 1 { append(&dup_names, nm) or_return }
					if f.kind == .Anchor { append(&anchors_in_c, i) or_return }
					if f.kind == .Alias { append(&aliases_in_c, i) or_return }
				}
			}
		}
		if len(dup_names) > 0 { append(&named, Named{place_of[k], dup_names}) or_return }
	}
	for a, i in named {
		for b in named[i + 1:] {
			if b.place > a.place { continue }
			for x in a.names {
				if slice.contains(b.names[:], x) {
					return edit.refuse(.Bad_Order, "reorder changes shadowing order of duplicate YAML anchor", tape.Node_Index(c), cx.lo[c])
				}
			}
		}
	}

	swaps := make([dynamic]Anchor_Swap, 0, len(anchors_in_c), cx.a) or_return
	for a in anchors_in_c {
		name, _, ok := anchor_name_of(doc, a)
		if !ok { continue }
		k_a := item_of[a]
		best_u := NIL
		best_pos := place_of[k_a]
		for u in aliases_in_c {
			if cx.anchor_of[u] != a { continue }
			ku := item_of[u]
			pu := place_of[ku]
			if pu < best_pos || (pu == best_pos && best_u != NIL && u < best_u) {
				best_pos, best_u = pu, u
			}
		}
		if best_u != NIL {
			append(&swaps, Anchor_Swap{anchor = a, alias = best_u, name = name, k_anchor = k_a, k_alias = item_of[best_u]}) or_return
		}
	}
	if len(swaps) == 0 { return nil }

	// Validate nesting / dependency interactions between swaps.
	for &sw, idx in swaps {
		a_end := sw.anchor + subtree_len(doc, tape.Node_Index(sw.anchor))
		if doc.nodes[sw.alias].role == .Key {
			if is_container(doc.nodes[sw.anchor].kind) || bytes.index_byte(cx.src[cx.lo[sw.anchor]:cx.hi[sw.anchor]], '\n') >= 0 {
				return edit.refuse(.Bad_Order, "cannot move multiline or container anchor into mapping key alias", tape.Node_Index(c), cx.lo[c])
			}
		}
		// Check nested anchors/swaps inside `sw.anchor`.
		for &other, oidx in swaps {
			if oidx == idx { continue }
			if other.anchor > sw.anchor && other.anchor < a_end {
				if place_of[other.k_alias] < place_of[sw.k_alias] {
					return edit.refuse(.Bad_Order, "nested anchor reorder conflicts with outer anchor move", tape.Node_Index(c), cx.lo[c])
				}
				other.skip = true
			}
		}
		// Check if `sw.anchor` itself contains an alias to another anchor in `c` that would end up after `sw.k_alias`.
		for j := sw.anchor + 1; j < a_end; j += 1 {
			if .Alias not_in cx.flags[j] { continue }
			targ := cx.anchor_of[j]
			if targ == NIL || item_of[targ] < 0 { continue }
			targ_pos := place_of[item_of[targ]]
			for o in swaps {
				if !o.skip && o.anchor == targ { targ_pos = place_of[o.k_alias]; break }
			}
			if targ_pos > place_of[sw.k_alias] {
				return edit.refuse(.Bad_Order, "moving anchor would place nested alias before its target anchor", tape.Node_Index(c), cx.lo[c])
			}
		}
	}

	for sw in swaps {
		if sw.skip { continue }
		t, sh := extract_node_source(cx, sw.anchor, true, true) or_return
		if doc.nodes[sw.alias].role == .Key {
			add_splice(cx, cx.lo[sw.alias], cx.hi[sw.alias], t, tape.Node_Index(sw.alias), false) or_return
		} else {
			place(cx, sw.alias, t, sh, false) or_return
		}
		emit_anchor_as_alias(cx, sw.anchor, sw.name) or_return
	}
	return nil
}

// Group 3 Anchor Unsharing (`opts.reflow == true`): strips `&name` from `a`, moves `&name` + original value to
// the first unedited surviving alias (so all other aliases retain their original value), and unfreezes `a`.
@(private)
unshare_anchor :: proc(cx: ^Cx, a: u32) -> Edit_Error {
	if a in cx.unshared { return nil }
	if _, merr := map_insert(&cx.unshared, a, struct{}{}); merr != nil { return merr }
	doc, nodes := cx.doc, cx.doc.nodes

	// If `a` itself is not the anchor root (e.g. a descendant of an anchor), walk up to the anchor root.
	root_a := a
	for {
		if _, _, has_a := anchor_name_of(doc, root_a); has_a { break }
		if cx.parent[root_a] == NIL || cx.frozen[cx.parent[root_a]] != .Anchored { break }
		root_a = cx.parent[root_a]
	}
	if root_a != a {
		if root_a in cx.unshared { return nil }
		if _, merr := map_insert(&cx.unshared, root_a, struct{}{}); merr != nil { return merr }
	}
	anch_name, af, has_af := anchor_name_of(doc, root_a)
	if !has_af { return nil }

	// Collect unedited surviving aliases pointing to `root_a` (both normal aliases and `<<:` merge aliases).
	first_u := NIL
	first_lo := max(u64)
	first_ma := -1
	live_count := 0
	for i := u32(0); i < u32(len(nodes)); i += 1 {
		if .Alias not_in cx.flags[i] || cx.anchor_of[i] != root_a { continue }
		if cx.dead[i] || (len(cx.gone) > 0 && cx.gone[i]) { continue }
		if uh, has_uh := cx.ov.by_base[tape.Node_Index(i)]; has_uh {
			if un, uok := edit.get_node(cx.ov, uh); uok && un.has_edits && (un.state == .Replaced || alias_has_interior_edit(cx, i, un)) {
				continue
			}
		}
		live_count += 1
		if cx.lo[i] < first_lo { first_lo, first_u, first_ma = cx.lo[i], i, -1 }
	}
	for ma, midx in cx.merge_aliases {
		if ma.anchor_lo != nodes[root_a].lo || ma.anchor_kind != nodes[root_a].kind { continue }
		owner_gone := false
		for i := u32(0); i < u32(len(nodes)); i += 1 {
			if cx.merge_of[i] >= 0 && nodes[i].lo == ma.owner_lo {
				owner_gone = cx.dead[i] || (len(cx.gone) > 0 && cx.gone[i])
				break
			}
		}
		if owner_gone { continue }
		live_count += 1
		if ma.alias_lo < first_lo { first_lo, first_u, first_ma = ma.alias_lo, NIL, midx }
	}

	// Strip `&anch_name` from `root_a`.
	strip_anchor_fact(cx, root_a, af) or_return

	// Move original value (with `&anch_name` if >= 2 unedited aliases or raw alias writes exist) to first surviving alias.
	if live_count > 0 {
		need_anch := live_count >= 2 || cx.writes_alias
		t, sh := extract_node_source(cx, root_a, need_anch, true) or_return
		before_len := len(cx.splices)
		if first_u != NIL {
			if nodes[first_u].role == .Key {
				add_splice(cx, cx.lo[first_u], cx.hi[first_u], t, tape.Node_Index(first_u), false) or_return
			} else {
				place(cx, first_u, t, sh, false) or_return
			}
		} else if first_ma >= 0 {
			ma := cx.merge_aliases[first_ma]
			place_merge_alias(cx, ma, t, sh) or_return
		}
		for i in before_len ..< len(cx.splices) {
			cx.splices[i].flags += {.Rewritten}
			cx.splices[i].flags -= {.Subtree_Only}
		}
	}

	// Unfreeze `root_a` and its subtree (preserving nested distinct anchors and merge maps).
	end := root_a + subtree_len(doc, tape.Node_Index(root_a))
	cx.frozen[root_a] = .Merged if cx.merge_of[root_a] >= 0 else .None
	for j := root_a + 1; j < end; {
		if _, _, sub_a := anchor_name_of(doc, j); sub_a {
			j += subtree_len(doc, tape.Node_Index(j))
			continue
		}
		if cx.frozen[j] == .Anchored {
			cx.frozen[j] = .Merged if cx.merge_of[j] >= 0 else .None
		}
		j += 1
	}
	_ = anch_name
	return nil
}

@(private)
strip_anchor_fact :: proc(cx: ^Cx, v: u32, f: tape.Fact) -> Edit_Error {
	before_len := len(cx.splices)
	src := cx.src
	p := cx.parent[v]
	if is_block(cx, v) && p != NIL && cx.doc.nodes[p].kind == .Object {
		colon := colon_after(src, cx.hi[v - 1])
		if edit.line_start(src, f.lo) == edit.line_start(src, colon) {
			add_splice(cx, lead_end(src, f.lo), f.lo + u64(f.n), nil, f.node, false) or_return
			for i in before_len ..< len(cx.splices) { cx.splices[i].flags += {.Rewritten} }
			return nil
		}
	}
	hi := f.lo + u64(f.n)
	for hi < u64(len(src)) && (src[hi] == ' ' || src[hi] == '\t') { hi += 1 }
	if hi < u64(len(src)) && src[hi] != '\n' && src[hi] != '\r' {
		add_splice(cx, f.lo, hi, nil, f.node, false) or_return
	} else {
		cut_line_or_inline(cx, f.node, f.lo, hi) or_return
	}
	for i in before_len ..< len(cx.splices) { cx.splices[i].flags += {.Rewritten} }
	return nil
}

@(private)
place_merge_alias :: proc(cx: ^Cx, ma: Merge_Alias, t: []u8, sh: Text_Shape) -> Edit_Error {
	if ma.flow || sh.form != .Block {
		ft := t
		if ma.flow {
			parse_src := t
			if sh.head > 0 {
				pb := make([dynamic]u8, 0, len(t) + 4, cx.a) or_return
				append(&pb, "--- ") or_return
				append(&pb, ..t) or_return
				parse_src = pb[:]
			}
			doc, berr := build(parse_src, cx.spec, {format = cx.yaml_opts}, cx.a)
			defer tape.destroy_document(&doc)
			if berr == nil {
				if written, _, werr := write(&doc, cx.spec, {format = cx.yaml_opts}, cx.a); werr == nil {
					if sh.head > 0 && len(written) >= 4 && string(written[:3]) == "---" && (written[3] == ' ' || written[3] == '\n') {
						written = written[4:]
					}
					ft = bytes.trim_right(written, transmute([]u8)string(" \t\r\n"))
				}
			}
		}
		return add_splice(cx, ma.alias_lo, ma.alias_hi, ft, tape.ROOT, false)
	}
	le := lead_end(cx.src, ma.alias_lo)
	if le > 0 && cx.src[le - 1] == '-' && bytes.index_byte(cx.src[le:ma.alias_lo], '\t') < 0 {
		b := make([dynamic]u8, 0, len(t) + 16, cx.a) or_return
		put_lines(cx, &b, t, column_of(cx.src, ma.alias_lo)) or_return
		return add_splice(cx, ma.alias_lo, ma.alias_hi, b[:], tape.ROOT, false)
	}
	learn_layout(cx)
	bcol := ma.parent_col + cx.step
	b := make([dynamic]u8, 0, len(t) + 16, cx.a) or_return
	body := t
	if sh.head > 0 {
		append(&b, ' ') or_return; append(&b, ..t[:sh.head]) or_return
		body = t[min(len(t), bytes.index_byte(t, '\n') + 1):]
	}
	append_eol_indent(cx, &b, bcol) or_return
	put_lines(cx, &b, body, bcol) or_return
	return add_splice(cx, le, ma.alias_hi, b[:], tape.ROOT, false)
}

// Group 3 Merge-Key (`<<`) composer (`opts.reflow == true`):
// - Modifying a merged member writes an explicit override key into the mapping (preserving `<<:`).
// - Deleting/renaming a merged (or source-provided) member, reordering, or restyling expands `<<:` cleanly.
@(private)
apply_merge_mapping :: proc(cx: ^Cx, h: Handle, n: ^edit.Edit_Node, c: u32, stack: ^[dynamic]Handle) -> Edit_Error {
	items := items_of(cx, c) or_return
	mi := &cx.merge_maps[cx.merge_of[c]]
	d := n.delta

	need_expand := false
	if has_edited_duplicate_key(cx, n) or_return { need_expand = true }
	for fo in n.facts {
		if fo.kind == .Style && !fo.deleted && len(fo.values) > 0 && (fo.values[0] == "flow" || fo.values[0] == "block") {
			need_expand = true
		}
	}
	if d != nil {
		if len(d.order) > 0 { need_expand = true }
		if len(d.deleted_keys) > 0 {
			for dk in d.deleted_keys {
				if dk in mi.source_keys { need_expand = true; break }
				for it in items {
					if .Merged_Member in cx.flags[it.value] {
						tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(it.key), cx.a) or_return
						if tk_tmp.text == dk {
							need_expand = true; break
						}
					}
				}
				if need_expand { break }
			}
			// Explicit key deletion on a merge mapping also expands cleanly so `items` bounds stay exact.
			need_expand = true
		}
		if len(d.renamed_members) > 0 {
			for r in d.renamed_members {
				if r.old_key in mi.source_keys { need_expand = true; break }
				for it in items {
					if .Merged_Member in cx.flags[it.value] {
						tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(it.key), cx.a) or_return
						if tk_tmp.text == r.old_key {
							need_expand = true; break
						}
					}
				}
				if need_expand { break }
			}
		}
	}
	for it in items {
		if .Merged_Member in cx.flags[it.key] {
			if kh, has_k := cx.ov.by_base[tape.Node_Index(it.key)]; has_k {
				if kn, ok := edit.get_node(cx.ov, kh); ok && kn.has_edits { need_expand = true; break }
			}
		}
	}

	if need_expand {
		st, _ := edit.explicit_style(n)
		keep_flow := (.Bracket in cx.flags[c]) && st != .Block
		return emit_yaml_reflow(cx, h, c, keep_flow)
	}

	if len(n.facts) > 0 {
		apply_facts(cx, c, n, h) or_return
		if c in cx.reflowed { return nil }
	}

	Override :: struct { key: string, val: []u8 }
	overrides := make([dynamic]Override, 0, 4, cx.a) or_return

	renames: map[string]string
	if d != nil && len(d.renamed_members) > 0 {
		renames = make(map[string]string, len(d.renamed_members), cx.a) or_return
		for r in d.renamed_members { if _, merr := map_insert(&renames, r.old_key, r.new_key); merr != nil { return merr } }
	}

	for it in items {
		if .Merged_Member in cx.flags[it.value] {
			if ch, has := cx.ov.by_base[tape.Node_Index(it.value)]; has {
				if cn, ok := edit.get_node(cx.ov, ch); ok && cn.has_edits {
					mark_dead_subtree(cx, it.value)
					tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(it.key), cx.a) or_return
					k_name := tk_tmp.text
					vt: []u8
					if cn.state == .Replaced && cn.val.kind == .Raw {
						vt = transmute([]u8)cn.val.text
						validate_raw_value(vt, cx.spec, cx.yaml_opts, cx.a) or_return
					} else {
						buf := make([dynamic]u8, 0, 64, cx.a) or_return
						cn_st, _ := edit.explicit_style(cn)
						spell_overlay_value(cx, ch, cn, cn_st, &buf) or_return
						vt = buf[:]
					}
					append(&overrides, Override{k_name, vt}) or_return
				}
			}
			continue
		}
		// Explicit member: unfreeze (keeping nested anchors/aliases/merge-maps frozen) and edit in place!
		cx.frozen[it.key] = .None
		end := it.value + subtree_len(cx.doc, tape.Node_Index(it.value))
		for j := it.value; j < end; {
			if cx.merge_of[j] >= 0 || (.Alias in cx.flags[j]) {
				j += subtree_len(cx.doc, tape.Node_Index(j))
				continue
			}
			if cx.frozen[j] == .Merged { cx.frozen[j] = .None }
			j += 1
		}
		if len(renames) > 0 {
			tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(it.key), cx.a) or_return
			if new_k, has_ren := renames[tk_tmp.text]; has_ren {
				set_key(cx, it.key, new_k) or_return
			}
		}
		if ch, has := cx.ov.by_base[tape.Node_Index(it.value)]; has {
			if cn, ok := edit.get_node(cx.ov, ch); ok && cn.has_edits { append(stack, ch) or_return }
		}
	}

	if d != nil {
		for ins in d.inserted_members {
			vt := spell_inserted_value(cx, ins.value) or_return
			append(&overrides, Override{ins.key, vt}) or_return
		}
	}

	if len(overrides) == 0 { return nil }
	before_len := len(cx.splices)
	if .Bracket in cx.flags[c] {
		c_hi := cx.hi[c]
		inner_hi := c_hi - 1
		pos := inner_hi
		for pos > cx.lo[c] + 1 && (cx.src[pos - 1] == ' ' || cx.src[pos - 1] == '\t' || cx.src[pos - 1] == '\r' || cx.src[pos - 1] == '\n') { pos -= 1 }
		b := make([dynamic]u8, 0, 64, cx.a) or_return
		for ov_it in overrides {
			t := trim_break(ov_it.val)
			ft := flow_text(cx, c, t, shape_text(cx, t)) or_return
			k := spell_key(ov_it.key, true, cx.a) or_return
			append(&b, ", ") or_return
			append(&b, ..k) or_return
			append(&b, ": ") or_return
			append(&b, ..ft) or_return
		}
		add_splice(cx, pos, pos, b[:], tape.Node_Index(c), false) or_return
	} else {
		col := column_of(cx.src, cx.lo[c])
		pos := cx.hi[c]
		if !(pos > 0 && cx.src[pos - 1] == '\n') { pos = edit.next_line(cx.src, pos) }
		eof_no_nl := pos == u64(len(cx.src)) && (pos == 0 || cx.src[pos - 1] != '\n')
		b := make([dynamic]u8, 0, 64, cx.a) or_return
		for ov_it in overrides {
			mt := member_text(cx, ov_it.key, ov_it.val, true, col) or_return
			if eof_no_nl {
				append_eol_indent(cx, &b, col) or_return
				append(&b, ..mt) or_return
			} else {
				put_spaces_to(&b, col) or_return
				append(&b, ..mt) or_return
				append(&b, cx.eol) or_return
			}
		}
		add_splice(cx, pos, pos, b[:], tape.Node_Index(c), false, end_insert = true) or_return
	}
	for i in before_len ..< len(cx.splices) { cx.splices[i].flags += {.Rewritten} }
	return nil
}

@(private)
spell_inserted_value :: proc(cx: ^Cx, ins_h: Handle) -> (out: []u8, err: Edit_Error) {
	cn, ok := edit.get_node(cx.ov, ins_h)
	if !ok { return nil, edit.refuse(.Bad_Handle, "invalid inserted handle") }
	if cn.state == .Replaced && cn.val.kind == .Raw {
		raw := transmute([]u8)cn.val.text
		validate_raw_value(raw, cx.spec, cx.yaml_opts, cx.a) or_return
		return raw, nil
	}
	b := make([dynamic]u8, 0, 64, cx.a) or_return
	cn_st, _ := edit.explicit_style(cn)
	spell_overlay_value(cx, ins_h, cn, cn_st, &b) or_return
	return b[:], nil
}

@(private)
spell_block_insert :: proc(cx: ^Cx, d: ^edit.Container_Delta, is_obj: bool, ins_idx, col: int) -> (text: []u8, at: int, err: Edit_Error) {
	if is_obj {
		ins := d.inserted_members[ins_idx]
		vt := spell_inserted_value(cx, ins.value) or_return
		return member_text(cx, ins.key, vt, true, col) or_return, ins.at, nil
	}
	ins := d.inserted_elems[ins_idx]
	vt := spell_inserted_value(cx, ins.value) or_return
	return member_text(cx, "", vt, false, col) or_return, ins.at, nil
}

@(private)
reorder_block :: proc(cx: ^Cx, h: Handle, n: ^edit.Edit_Node, c: u32, items: []Item, removed: []bool, d: ^edit.Container_Delta) -> Edit_Error {
	if len(d.order) == 0 { return regroup_block(cx, c, items, removed, d) }
	src, count_base, is_obj := cx.src, len(items), cx.doc.nodes[c].kind == .Object
	if count_base == 0 {
		if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "reordering empty YAML block container requires reflow", n.base, cx.lo[c]) }
		return emit_yaml_reflow(cx, h, c)
	}
	col := column_of(src, items[0].start)
	compact := !edit.first_on_line(src, items[0].start)

	lo := make([]u64, count_base, cx.a) or_return
	hi := make([]u64, count_base, cx.a) or_return
	for j := count_base - 1; j >= 0; j -= 1 {
		if j > 0 {
			lo[j] = edit.line_start(src, head_of(cx, items, j))
		} else if compact {
			lo[j] = items[0].start
		} else {
			hh := items[0].start
			for f in tape.facts_of(cx.doc, tape.Node_Index(items[0].value)) {
				if f.kind == .Comment && f.lo < hh && edit.first_on_line(src, f.lo) { hh = f.lo }
			}
			lo[j] = edit.line_start(src, hh)
		}
		hi[j] = member_end(cx, items[j], col)
		if j + 1 < count_base { hi[j] = min(hi[j], lo[j + 1]) }
	}

	has_del := false
	for r in removed {
		if r { has_del = true; break }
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
			m, _ := spell_block_insert(cx, d, is_obj, k - count_base, col) or_return
			b := make([dynamic]u8, 0, len(m) + col + 2, cx.a) or_return
			if !(compact && p == 0) { put_spaces_to(&b, col) or_return }
			append(&b, ..m) or_return
			if !(last && open_end) { append(&b, cx.eol) or_return }
			append(&moves, edit.Move{text = b[:], written = true}) or_return
			continue
		}
		from, to := lo[k], hi[k]
		if compact && p == 0 && k != 0 {
			if edit.line_start(src, from) != edit.line_start(src, items[k].start) {
				if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "member with head comments cannot move onto compact dash line", tape.Node_Index(items[k].value), items[k].start) }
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
regroup_block :: proc(cx: ^Cx, c: u32, items: []Item, removed: []bool, d: ^edit.Container_Delta) -> Edit_Error {
	src, num_items, is_obj := cx.src, len(items), cx.doc.nodes[c].kind == .Object
	left := num_items
	for r in removed { left -= int(r) }
	col := column_of(src, items[0].start) if num_items > 0 else 0
	compact := num_items > 0 && !edit.first_on_line(src, items[0].start)
	ins_n := len(d.inserted_members) if is_obj else len(d.inserted_elems)

	if left == 0 && ins_n == 0 {
		p := cx.parent[c]
		if hh := edit.line_start(src, head_of(cx, items, 0)); (p == NIL || cx.doc.nodes[p].kind != .Object) && !compact && hh < edit.line_start(src, items[0].start) {
			add_splice(cx, hh, edit.line_start(src, items[0].start), nil, tape.Node_Index(c), false) or_return
		}
		return place(cx, c, transmute([]u8)string("{}" if is_obj else "[]"), {form = .Inline}, false)
	}

	Block_Ins :: struct { at: int, text: []u8 }
	sorted_ins := make([]Block_Ins, ins_n, cx.a) or_return
	for i in 0 ..< ins_n {
		mt, raw_at := spell_block_insert(cx, d, is_obj, i, col) or_return
		sorted_ins[i] = {at = num_items if raw_at < 0 || raw_at > num_items else raw_at, text = mt}
	}
	slice.stable_sort_by(sorted_ins, proc(a, b: Block_Ins) -> bool { return a.at < b.at })

	joined := false
	if compact && removed[0] {
		has_at_1 := false
		for bi in sorted_ins { if bi.at == 1 { has_at_1 = true; break } }
		joined = num_items > 1 && !removed[1] && head_of(cx, items, 1) == items[1].start && !has_at_1
		if joined {
			add_splice(cx, items[0].start, items[1].start, nil, tape.Node_Index(c), false) or_return
		} else {
			q := items[0].end
			if q > 0 && src[q - 1] == '\n' {
				q -= 1
				if q > 0 && src[q - 1] == '\r' { q -= 1 }
			} else {
				q = content_end(src, q)
			}
			add_splice(cx, lead_end(src, items[0].start), q, nil, tape.Node_Index(c), false) or_return
		}
	}
	for j in 0 ..< num_items {
		if !removed[j] || (j == 0 && compact) { continue }
		add_splice(cx, slot_at(cx, items, j, compact), slot_at(cx, items, j + 1, compact), nil, tape.Node_Index(c), false) or_return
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
			add_splice(cx, items[0].start, items[0].start, b[:], tape.Node_Index(c), false) or_return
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
		add_splice(cx, pos, pos, b[:], tape.Node_Index(c), false, end_insert = at == num_items) or_return
	}
	return nil
}

