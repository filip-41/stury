package yaml

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:slice"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// YAML edit anchor reorder, anchor unsharing, and merge-key (`<<`) mapping composer.

// Anchor reorder: when reordering moves an alias `*a` before its anchor `&a`,
// moves `&a` (with its anchored value) to the new first use and turns the old anchor site into `*a`.
// Refuses with `.Bad_Order` on shadowing conflicts (duplicate anchor names) or cyclic/nested conflicts,
// and with `.Layout_Reflow_Needed` (or reflows `c` under `opts.reflow`) when a moved anchor subtree is also edited.
@(private)
plan_anchor_reorder :: proc(cx: ^Cx, h: Handle, c: u32, items: []Item, removed: []bool, order: []u32) -> (reflowed: bool, err: Edit_Error) {
	doc := cx.doc
	if .Alias not_in doc.present { return false, nil }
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
			if _, merr := map_insert(&def_count, name, cur); merr != nil { return false, merr }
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
					return false, edit.refuse(.Bad_Order, "reorder changes shadowing order of duplicate YAML anchor", tape.Node_Index(c), cx.lo[c])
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
	if len(swaps) == 0 { return false, nil }

	// Validate nesting / dependency interactions between swaps.
	for &sw, idx in swaps {
		a_end := sw.anchor + subtree_len(doc, tape.Node_Index(sw.anchor))
		if doc.nodes[sw.alias].role == .Key {
			if is_container(doc.nodes[sw.anchor].kind) || bytes.index_byte(cx.src[cx.lo[sw.anchor]:cx.hi[sw.anchor]], '\n') >= 0 {
				return false, edit.refuse(.Bad_Order, "cannot move multiline or container anchor into mapping key alias", tape.Node_Index(c), cx.lo[c])
			}
		}
		// Check nested anchors/swaps inside `sw.anchor`.
		for &other, oidx in swaps {
			if oidx == idx { continue }
			if other.anchor > sw.anchor && other.anchor < a_end {
				if place_of[other.k_alias] < place_of[sw.k_alias] {
					return false, edit.refuse(.Bad_Order, "nested anchor reorder conflicts with outer anchor move", tape.Node_Index(c), cx.lo[c])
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
				return false, edit.refuse(.Bad_Order, "moving anchor would place nested alias before its target anchor", tape.Node_Index(c), cx.lo[c])
			}
		}
		// Moving raw source bytes of an edited anchor subtree would drop edits or overlap child splices.
		for j := sw.anchor; j < a_end; j += 1 {
			if ch, has := cx.ov.by_base[tape.Node_Index(j)]; has {
				if cn, ok := edit.get_node(cx.ov, ch); ok && cn.has_edits {
					if !cx.opts.reflow {
						return false, edit.refuse(.Layout_Reflow_Needed, "reordering an edited YAML anchor requires reflow", tape.Node_Index(c), cx.lo[c])
					}
					emit_yaml_reflow(cx, h, c) or_return
					return true, nil
				}
			}
		}
	}

	for sw in swaps {
		if sw.skip { continue }
		include_comments := is_block(cx, sw.anchor) && doc.nodes[sw.alias].role != .Key
		t, sh := extract_node_source(cx, sw.anchor, true, true, include_comments) or_return
		if doc.nodes[sw.alias].role == .Key {
			add_splice(cx, cx.lo[sw.alias], cx.hi[sw.alias], t, tape.Node_Index(sw.alias), false) or_return
		} else {
			place(cx, sw.alias, t, sh, false) or_return
		}
		emit_anchor_as_alias(cx, sw.anchor, sw.name) or_return
	}
	return false, nil
}

// Anchor unsharing (`opts.reflow == true`): strips `&name` from `a` (when `strip_source` is true), moves `&name`
// and the original value to the first unedited surviving alias (so other aliases keep their original value), and unfreezes `a`.
@(private)
unshare_anchor :: proc(cx: ^Cx, a: u32, strip_source := true) -> Edit_Error {
	if a in cx.unshared { return nil }
	if _, merr := map_insert(&cx.unshared, a, struct{}{}); merr != nil { return merr }
	doc, nodes := cx.doc, cx.doc.nodes

	// If `a` itself is not the anchor root (e.g. a descendant of an anchor), walk up to the live anchor root.
	root_a := enclosing_anchor_root(cx, a)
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
			if merge_of_node(cx, i) >= 0 && nodes[i].lo == ma.owner_lo {
				owner_gone = cx.dead[i] || (len(cx.gone) > 0 && cx.gone[i])
				break
			}
		}
		if owner_gone { continue }
		live_count += 1
		if ma.alias_lo < first_lo { first_lo, first_u, first_ma = ma.alias_lo, NIL, midx }
	}

	if strip_source {
		strip_anchor_fact(cx, root_a, af) or_return
	}

	// Move original value (with `&anch_name` if >= 2 unedited aliases or raw alias writes exist) to first surviving alias.
	root_path := yaml_node_path(cx, root_a) or_return
	detail := "unshared anchor into standalone node"
	if live_count > 0 {
		need_anch := live_count >= 2 || cx.writes_alias
		include_comments := first_u == NIL || nodes[first_u].role != .Key
		t, sh := extract_node_source(cx, root_a, need_anch, true, include_comments) or_return
		before_len := len(cx.splices)
		if first_u != NIL {
			target_path := yaml_node_path(cx, first_u) or_return
			if need_anch {
				detail = fmt.aprintf("moved &%s to %s", anch_name, target_path, allocator = cx.a)
			} else {
				detail = fmt.aprintf("inlined into %s as standalone node", target_path, allocator = cx.a)
			}
			if nodes[first_u].role == .Key {
				add_splice(cx, cx.lo[first_u], cx.hi[first_u], t, tape.Node_Index(first_u), false) or_return
			} else {
				place(cx, first_u, t, sh, false) or_return
			}
		} else if first_ma >= 0 {
			ma := cx.merge_aliases[first_ma]
			owner_node := NIL
			for i := u32(0); i < u32(len(nodes)); i += 1 {
				if merge_of_node(cx, i) >= 0 && nodes[i].lo == ma.owner_lo {
					owner_node = i
					break
				}
			}
			target_path := yaml_node_path(cx, owner_node) or_return if owner_node != NIL else "."
			if need_anch {
				detail = fmt.aprintf("moved &%s to %s (<<)", anch_name, target_path, allocator = cx.a)
			} else {
				detail = fmt.aprintf("inlined into %s (<<) as standalone node", target_path, allocator = cx.a)
			}
			place_merge_alias(cx, ma, t, sh) or_return
		}
		for i in before_len ..< len(cx.splices) {
			cx.splices[i].flags += {.Rewritten}
			cx.splices[i].flags -= {.Subtree_Only}
		}
	}
	record_unshare(cx, anch_name, root_path, detail) or_return

	// Unfreeze `root_a` and its subtree (preserving nested live anchors and merge maps).
	unfreeze_anchor_subtree(cx, root_a)
	return nil
}

@(private = "file")
enclosing_anchor_root :: proc "contextless" (cx: ^Cx, a: u32) -> u32 {
	root_a := a
	for {
		if .Live_Anchor in cx.flags[root_a] { break }
		if cx.parent[root_a] == NIL || cx.frozen[cx.parent[root_a]] != .Anchored { break }
		root_a = cx.parent[root_a]
	}
	return root_a
}

// Whether `n.facts` on live-aliased anchor root `bn` deletes/renames its `&anchor` or turns it into an `*alias`.
@(private)
breaks_live_anchor :: proc "contextless" (cx: ^Cx, bn: u32, n: ^edit.Edit_Node) -> (breaks, renames_anchor: bool) {
	if .Live_Anchor not_in cx.flags[bn] || len(n.facts) == 0 { return false, false }
	cur_name, _, has_cur := anchor_name_of(cx.doc, bn)
	for fo in n.facts {
		if fo.kind == .Alias && !fo.deleted { return true, false }
		if fo.kind == .Anchor {
			if fo.deleted { return true, false }
			if len(fo.values) != 1 { return true, false }
			want := fo.values[0]
			if len(want) > 0 && want[0] == '&' { want = want[1:] }
			if !has_cur || want != cur_name { return true, true }
		}
	}
	return false, false
}

// Unfreezes `root_a` and its non-live-anchor descendants in place (preserving nested live anchors and merge maps).
@(private = "file")
unfreeze_anchor_subtree :: proc "contextless" (cx: ^Cx, root_a: u32) {
	doc := cx.doc
	end := root_a + subtree_len(doc, tape.Node_Index(root_a))
	cx.frozen[root_a] = .Merged if merge_of_node(cx, root_a) >= 0 else .None
	for j := root_a + 1; j < end; {
		if .Live_Anchor in cx.flags[j] {
			j += subtree_len(doc, tape.Node_Index(j))
			continue
		}
		if merge_of_node(cx, j) >= 0 {
			mend := j + subtree_len(doc, tape.Node_Index(j))
			for k := j; k < mend; {
				if k > j && (.Live_Anchor in cx.flags[k]) {
					k += subtree_len(doc, tape.Node_Index(k))
					continue
				}
				if cx.frozen[k] == .Anchored { cx.frozen[k] = .Merged }
				k += 1
			}
			j = mend
			continue
		}
		if cx.frozen[j] == .Anchored { cx.frozen[j] = .None }
		j += 1
	}
}

// Opt-in anchor edit (`opts.edit_anchors == true`): unfreezes the enclosing anchor definition in place
// while keeping its `&name` property intact so every `*alias` and `<<: *alias` referencing it follows the edit.
@(private)
unfreeze_anchor_in_place :: proc "contextless" (cx: ^Cx, a: u32) {
	if len(cx.frozen) == 0 { return }
	root_a := enclosing_anchor_root(cx, a)
	cx.edited_anchor_in_place = true
	unfreeze_anchor_subtree(cx, root_a)
}

// Unshares (under `--reflow`) or refuses any live-aliased anchor within `root`'s subtree
// before `root` is deleted or replaced whole.
@(private)
unshare_or_refuse_subtree_anchors :: proc(cx: ^Cx, root: u32, detail: string) -> Edit_Error {
	if len(cx.frozen) == 0 { return nil }
	end := root + subtree_len(cx.doc, tape.Node_Index(root))
	for j := root; j < end; j += 1 {
		if cx.frozen[j] != .Anchored || (.Live_Anchor not_in cx.flags[j]) { continue }
		if !cx.opts.reflow {
			return edit.refuse(.Alias_Edit_Requires_Reflow, detail, tape.Node_Index(j), cx.lo[j])
		}
		unshare_anchor(cx, j, strip_source = false) or_return
	}
	return nil
}

@(private = "file")
strip_anchor_fact :: proc(cx: ^Cx, v: u32, f: tape.Fact) -> Edit_Error {
	before_len := len(cx.splices)
	src := cx.src
	p := cx.parent[v]
	if is_block(cx, v) && p != NIL && cx.doc.nodes[p].kind == .Object {
		colon := colon_after(src, cx.hi[v - 1])
		if yaml_line_start(src, f.lo) == yaml_line_start(src, colon) {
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

@(private = "file")
place_merge_alias :: proc(cx: ^Cx, ma: Merge_Alias, t: []u8, sh: Text_Shape) -> Edit_Error {
	src := cx.src
	if ma.flow || sh.form != .Block {
		ft := t
		if ma.flow {
			ft, _ = rewrite_flow_fragment(cx, t, sh, trim_cutset = " \t\r\n") or_return
		}
		need_sp := ma.flow && len(ft) > 0 && ft[0] == '#' && ma.alias_lo > 0 && !kernel.is_ws(src[ma.alias_lo - 1])
		if bytes.index_byte(ft, '\n') >= 0 || need_sp {
			fb := make([dynamic]u8, 0, len(ft) + 16, cx.a) or_return
			if need_sp { append(&fb, ' ') or_return }
			put_lines(cx, &fb, ft, ma.parent_col + 2) or_return
			ft = fb[:]
		}
		return add_splice(cx, ma.alias_lo, ma.alias_hi, ft, tape.ROOT, false)
	}
	le := lead_end(src, ma.alias_lo)
	if le > 0 && src[le - 1] == '-' && bytes.index_byte(src[le:ma.alias_lo], '\t') < 0 {
		col := column_of(src, ma.alias_lo)
		b := make([dynamic]u8, 0, len(t) + 16, cx.a) or_return
		if has_trailing_hash_comment(src, ma.alias_lo, ma.alias_hi) {
			return insert_block_after_comment(cx, &b, le, ma.alias_hi, t, sh.head, col, tape.ROOT)
		}
		if sh.head == 0 && len(t) > 0 && t[0] == '#' {
			append_eol_indent(cx, &b, col) or_return
			put_lines(cx, &b, t, col) or_return
			return add_splice(cx, le, ma.alias_hi, b[:], tape.ROOT, false)
		}
		put_lines(cx, &b, t, col) or_return
		return add_splice(cx, ma.alias_lo, ma.alias_hi, b[:], tape.ROOT, false)
	}
	learn_layout(cx)
	bcol := ma.parent_col + cx.step
	b := make([dynamic]u8, 0, len(t) + 16, cx.a) or_return
	if has_trailing_hash_comment(src, ma.alias_lo, ma.alias_hi) {
		return insert_block_after_comment(cx, &b, le, ma.alias_hi, t, sh.head, bcol, tape.ROOT)
	}
	body := t
	if sh.head > 0 {
		append(&b, ' ') or_return; append(&b, ..t[:sh.head]) or_return
		body = t[min(len(t), bytes.index_byte(t, '\n') + 1):]
	}
	append_eol_indent(cx, &b, bcol) or_return
	put_lines(cx, &b, body, bcol) or_return
	return add_splice(cx, le, ma.alias_hi, b[:], tape.ROOT, false)
}

// Merge-key (`<<`) composer (`opts.reflow == true`):
// - Modifying a merged member writes an explicit override key into the mapping (preserving `<<:`).
// - Deleting/renaming a merged (or source-provided) member, reordering, or restyling expands `<<:`.
@(private)
apply_merge_mapping :: proc(cx: ^Cx, h: Handle, n: ^edit.Edit_Node, c: u32, stack: ^[dynamic]Handle) -> Edit_Error {
	items := items_of(cx, c) or_return
	mi := &cx.merge_maps[cx.merge_of[c]]
	d := n.delta

	need_expand := false
	if has_edited_duplicate_key(cx, n) or_return { need_expand = true }
	for fo in n.facts {
		if fo.kind == .Style && !fo.deleted && (fo.style == .Flow || fo.style == .Block) {
			need_expand = true
		}
	}
	if d != nil {
		if len(d.order) > 0 || len(d.deleted_keys) > 0 {
			need_expand = true
		}
		if !need_expand && len(d.renamed_members) > 0 {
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
	if !need_expand {
		for it in items {
			if .Merged_Member in cx.flags[it.key] {
				if kh, has_k := cx.ov.by_base[tape.Node_Index(it.key)]; has_k {
					if kn, ok := edit.get_node(cx.ov, kh); ok && kn.has_edits { need_expand = true; break }
				}
			}
		}
	}

	if need_expand {
		mpath := yaml_node_path(cx, c) or_return
		record_unshare(cx, "<<", mpath, "expanded merge key into standalone mapping") or_return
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
		// Explicit member: unfreeze (keeping nested anchors, aliases, and merge maps frozen) and edit in place.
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
alias_target_name :: proc(cx: ^Cx, bn: u32) -> string {
	if int(bn) < len(cx.anchor_of) {
		a := cx.anchor_of[bn]
		if a != NIL {
			if nm, _, ok := anchor_name_of(cx.doc, a); ok {
				return nm
			}
		}
	}
	for f in tape.facts_of(cx.doc, tape.Node_Index(bn)) {
		if f.kind == .Alias {
			raw := string(tape.span_bytes(cx.doc, f.lo, f.n))
			return raw[1:] if len(raw) > 0 && raw[0] == '*' else raw
		}
	}
	return ""
}

@(private = "file")
is_simple_jq_ident :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 { return false }
	for i in 0 ..< len(s) {
		c := s[i]
		is_alpha := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
		is_digit := c >= '0' && c <= '9'
		if i == 0 ? !is_alpha : !(is_alpha || is_digit) { return false }
	}
	return true
}

@(private)
yaml_node_path :: proc(cx: ^Cx, node: u32) -> (path: string, err: Edit_Error) {
	Step :: struct { is_key: bool, key: string, idx: int }
	steps := make([dynamic]Step, 0, 8, cx.a) or_return
	cur := node
	for cur != NIL && int(cur) < len(cx.parent) {
		p := cx.parent[cur]
		if p == NIL { break }
		pkind := cx.doc.nodes[p].kind
		items := items_of(cx, p) or_return
		if pkind == .Object {
			found := false
			for it in items {
				if it.value == cur || it.key == cur {
					tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(it.key), cx.a) or_return
					append(&steps, Step{is_key = true, key = tk_tmp.text}) or_return
					found = true
					break
				}
			}
			if !found { break }
		} else if pkind == .Array {
			found := false
			for it, idx in items {
				if it.value == cur {
					append(&steps, Step{is_key = false, idx = idx}) or_return
					found = true
					break
				}
			}
			if !found { break }
		} else {
			break
		}
		cur = p
	}
	if len(steps) == 0 { return ".", nil }
	sb := strings.builder_make(cx.a)
	for i := len(steps) - 1; i >= 0; i -= 1 {
		st := steps[i]
		if st.is_key {
			strings.write_byte(&sb, '.')
			if is_simple_jq_ident(st.key) {
				strings.write_string(&sb, st.key)
			} else {
				strings.write_byte(&sb, '"')
				for j in 0 ..< len(st.key) {
					c := st.key[j]
					if c == '"' || c == '\\' { strings.write_byte(&sb, '\\') }
					strings.write_byte(&sb, c)
				}
				strings.write_byte(&sb, '"')
			}
		} else {
			if strings.builder_len(sb) == 0 { strings.write_byte(&sb, '.') }
			fmt.sbprintf(&sb, "[%d]", st.idx)
		}
	}
	return strings.to_string(sb), nil
}

@(private)
record_unshare :: proc(cx: ^Cx, anchor, path, detail: string) -> runtime.Allocator_Error {
	for u in cx.unshare_events {
		if u.anchor == anchor && u.path == path && u.detail == detail {
			return nil
		}
	}
	append(&cx.unshare_events, edit.Unshare_Event{anchor = anchor, path = path, detail = detail}) or_return
	return nil
}
