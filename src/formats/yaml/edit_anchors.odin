package yaml

import "base:runtime"
import "core:bytes"
import "core:slice"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// YAML edit anchor reorder, anchor unsharing, and merge-key (`<<`) mapping composer.

// Anchor reorder: when reordering moves an alias `*a` before its anchor `&a`,
// moves `&a` (with its anchored value) to the new first use and turns the old anchor site into `*a`.
// Refuses with `.Bad_Order` on shadowing conflicts (duplicate anchor names) or cyclic/nested conflicts,
// and with `.Layout_Reflow_Needed` (or reflows `c` under `opts.reflow`) when a moved anchor subtree is also edited.
@(private)
plan_anchor_reorder :: proc(cx: ^Cx, h: edit.Handle, c: u32, items: []Item, removed: []bool, order: []u32) -> (reflowed: bool, err: edit.Error) {
	doc := cx.doc
	if !cx.has_alias { return false, nil }
	n_nodes := len(doc.nodes)
	place_of := make([]int, len(items), cx.a) or_return
	slice.fill(place_of, -1)
	for raw, p in order {
		if uint(raw) < uint(len(items)) { place_of[int(raw)] = p }
	}

	// Count total anchor definitions per name across the entire document to catch shadowing conflicts.
	def_count := make(map[string]int, 8, cx.a) or_return
	for i := u32(0); i < u32(n_nodes); i += 1 {
		if name, _, ok := anchor_name_of(doc, i); ok {
			cur := def_count[name] + 1
			if _, merr := map_insert(&def_count, name, cur); merr != nil { return false, merr }
		}
	}

	// Check for duplicate-name shadowing crossings: track `(name, is_anchor, resolved_anchor_node)`
	// so two aliases to the same definition can cross freely, while genuine shadowing conflicts
	// refuse with `.Layout_Reflow_Needed` (or reflow under `opts.reflow`).
	Anchor_Ref :: struct { name: string, is_anchor: bool, target: u32 }
	Named :: struct { place: int, refs: [dynamic]Anchor_Ref }
	named := make([dynamic]Named, 0, len(items), cx.a) or_return
	item_of := make([]int, n_nodes, cx.a) or_return
	slice.fill(item_of, -1)
	Anchor_Swap :: struct { anchor, alias: u32, name: string, k_alias: int, skip: bool }
	anchors_in_c := make([dynamic]u32, 0, 4, cx.a) or_return
	aliases_in_c := make([dynamic]u32, 0, 8, cx.a) or_return

	for it, k in items {
		if removed[k] { continue }
		first := it.key if it.key != u32(tape.NO_NODE) else it.value
		end := u32(tape.node_after(doc, tape.Node_Index(it.value)))
		dup_refs := make([dynamic]Anchor_Ref, 0, 4, cx.a) or_return
		for i := first; i < end; i += 1 {
			item_of[i] = k
			for f in tape.facts_of(doc, tape.Node_Index(i)) {
				if f.kind == .Anchor || f.kind == .Alias {
					raw := tape.span_bytes(doc, f.lo, f.n)
					nm := string(raw[1:]) if len(raw) > 0 && (raw[0] == '&' || raw[0] == '*') else string(raw)
					if def_count[nm] > 1 {
						is_anch := f.kind == .Anchor
						targ := i if is_anch else cx.anchor_of[i]
						append(&dup_refs, Anchor_Ref{name = nm, is_anchor = is_anch, target = targ}) or_return
					}
					if f.kind == .Anchor { append(&anchors_in_c, i) or_return }
					if f.kind == .Alias { append(&aliases_in_c, i) or_return }
				}
			}
		}
		if len(dup_refs) > 0 { append(&named, Named{place_of[k], dup_refs}) or_return }
	}
	for a, i in named {
		for b in named[i + 1:] {
			if b.place > a.place { continue }
			for x in a.refs {
				for y in b.refs {
					if x.name == y.name && (x.is_anchor || y.is_anchor || x.target != y.target) {
						if !cx.opts.reflow {
							return false, edit.refuse(.Layout_Reflow_Needed, "reorder changes shadowing order of duplicate YAML anchor", cx.lo[c])
						}
						emit_yaml_reflow(cx, h, c) or_return
						return true, nil
					}
				}
			}
		}
	}

	swaps := make([dynamic]Anchor_Swap, 0, len(anchors_in_c), cx.a) or_return
	for a in anchors_in_c {
		name, _, ok := anchor_name_of(doc, a)
		if !ok { continue }
		best_u := u32(tape.NO_NODE)
		best_pos := place_of[item_of[a]]
		for u in aliases_in_c {
			if cx.anchor_of[u] != a { continue }
			pu := place_of[item_of[u]]
			if pu < best_pos || (pu == best_pos && best_u != u32(tape.NO_NODE) && u < best_u) {
				best_pos, best_u = pu, u
			}
		}
		if best_u != u32(tape.NO_NODE) {
			append(&swaps, Anchor_Swap{anchor = a, alias = best_u, name = name, k_alias = item_of[best_u]}) or_return
		}
	}
	if len(swaps) == 0 { return false, nil }

	// Validate nesting / dependency interactions between swaps.
	for &sw, idx in swaps {
		a_end := u32(tape.node_after(doc, tape.Node_Index(sw.anchor)))
		if doc.nodes[sw.alias].role == .Key {
			if is_container(doc.nodes[sw.anchor].kind) || bytes.index_byte(cx.src[cx.lo[sw.anchor]:cx.hi[sw.anchor]], '\n') >= 0 {
				return false, edit.refuse(.Bad_Order, "cannot move multiline or container anchor into mapping key alias", cx.lo[c])
			}
		}
		// Check nested anchors/swaps inside `sw.anchor`.
		for &other, oidx in swaps {
			if oidx == idx { continue }
			if other.anchor > sw.anchor && other.anchor < a_end {
				if place_of[other.k_alias] < place_of[sw.k_alias] {
					return false, edit.refuse(.Bad_Order, "nested anchor reorder conflicts with outer anchor move", cx.lo[c])
				}
				other.skip = true
			}
		}
		// Check if `sw.anchor` itself contains an alias to another anchor in `c` that would end up after `sw.k_alias`.
		for j := sw.anchor + 1; j < a_end; j += 1 {
			if .Alias not_in cx.flags[j] { continue }
			targ := cx.anchor_of[j]
			if targ == u32(tape.NO_NODE) || item_of[targ] < 0 { continue }
			targ_pos := place_of[item_of[targ]]
			for o in swaps {
				if !o.skip && o.anchor == targ { targ_pos = place_of[o.k_alias]; break }
			}
			if targ_pos > place_of[sw.k_alias] || (targ_pos == place_of[sw.k_alias] && targ > sw.alias) {
				return false, edit.refuse(.Bad_Order, "moving anchor would place nested alias before its target anchor", cx.lo[c])
			}
		}
		// Moving raw source bytes of an edited anchor subtree would drop edits or overlap child splices.
		for j := sw.anchor; j < a_end; j += 1 {
			if _, _, ok := edited_node(cx, j); ok {
				if !cx.opts.reflow {
					return false, edit.refuse(.Layout_Reflow_Needed, "reordering an edited YAML anchor requires reflow", cx.lo[c])
				}
				emit_yaml_reflow(cx, h, c) or_return
				return true, nil
			}
		}
	}

	for sw in swaps {
		if sw.skip { continue }
		include_comments := is_block(cx, sw.anchor) && doc.nodes[sw.alias].role != .Key
		t, sh := extract_node_source(cx, sw.anchor, true, include_comments) or_return
		if doc.nodes[sw.alias].role == .Key {
			edit.push_splice(cx.splices, cx.lo[sw.alias], cx.hi[sw.alias], t, tape.Node_Index(sw.alias)) or_return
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
unshare_anchor :: proc(cx: ^Cx, a: u32, strip_source := true) -> edit.Error {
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
	first_u := u32(tape.NO_NODE)
	first_lo := max(u64)
	first_ma := -1
	live_count := 0
	for i := u32(0); i < u32(len(nodes)); i += 1 {
		if .Alias not_in cx.flags[i] || cx.anchor_of[i] != root_a { continue }
		if cx.dead[i] || (len(cx.gone) > 0 && cx.gone[i]) { continue }
		if un, _, has_ed := edited_node(cx, i); has_ed && (un.state == .Replaced || alias_has_interior_edit(cx, i, un)) {
			continue
		}
		live_count += 1
		if cx.lo[i] < first_lo { first_lo, first_u, first_ma = cx.lo[i], i, -1 }
	}
	for ma, midx in cx.merge_aliases {
		if ma.anchor_lo != nodes[root_a].lo || ma.anchor_kind != nodes[root_a].kind { continue }
		if ma.owner_node != u32(tape.NO_NODE) && (cx.dead[ma.owner_node] || (len(cx.gone) > 0 && cx.gone[ma.owner_node])) { continue }
		live_count += 1
		if ma.alias_lo < first_lo { first_lo, first_u, first_ma = ma.alias_lo, u32(tape.NO_NODE), midx }
	}

	if strip_source {
		strip_anchor_fact(cx, root_a, af) or_return
	}

	// Move original value (with `&anch_name` if >= 2 unedited aliases or raw alias writes exist) to first surviving alias.
	root_path := yaml_node_path(cx, root_a) or_return
	detail := "unshared anchor into standalone node"
	if live_count > 0 {
		need_anch := live_count >= 2 || cx.writes_alias
		include_comments := first_u == u32(tape.NO_NODE) || nodes[first_u].role != .Key
		t, sh := extract_node_source(cx, root_a, need_anch, include_comments) or_return
		before_len := len(cx.splices)
		if first_u != u32(tape.NO_NODE) {
			target_path := yaml_node_path(cx, first_u) or_return
			db := make([dynamic]u8, 0, len(anch_name) + len(target_path) + 32, cx.a) or_return
			if need_anch {
				append(&db, "moved &") or_return; append(&db, anch_name) or_return; append(&db, " to ") or_return; append(&db, target_path) or_return
			} else {
				append(&db, "inlined into ") or_return; append(&db, target_path) or_return; append(&db, " as standalone node") or_return
			}
			detail = string(db[:])
			if nodes[first_u].role == .Key {
				edit.push_splice(cx.splices, cx.lo[first_u], cx.hi[first_u], t, tape.Node_Index(first_u)) or_return
			} else {
				place(cx, first_u, t, sh, false) or_return
			}
		} else if first_ma >= 0 {
			ma := cx.merge_aliases[first_ma]
			target_path := yaml_node_path(cx, ma.owner_node) or_return if ma.owner_node != u32(tape.NO_NODE) else "."
			db := make([dynamic]u8, 0, len(anch_name) + len(target_path) + 36, cx.a) or_return
			if need_anch {
				append(&db, "moved &") or_return; append(&db, anch_name) or_return; append(&db, " to ") or_return; append(&db, target_path) or_return; append(&db, " (<<)") or_return
			} else {
				append(&db, "inlined into ") or_return; append(&db, target_path) or_return; append(&db, " (<<) as standalone node") or_return
			}
			detail = string(db[:])
			place_merge_alias(cx, ma, t, sh) or_return
		}
		mark_splices_rewritten(cx, before_len, clear_subtree = true)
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
		if cx.parent[root_a] == u32(tape.NO_NODE) || cx.frozen[cx.parent[root_a]] != .Anchored { break }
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
	end := u32(tape.node_after(doc, tape.Node_Index(root_a)))
	cx.frozen[root_a] = .Merged if merge_of_node(cx, root_a) >= 0 else .None
	for j := root_a + 1; j < end; {
		if .Live_Anchor in cx.flags[j] {
			j = u32(tape.node_after(doc, tape.Node_Index(j)))
			continue
		}
		if merge_of_node(cx, j) >= 0 {
			mend := u32(tape.node_after(doc, tape.Node_Index(j)))
			for k := j; k < mend; {
				if k > j && (.Live_Anchor in cx.flags[k]) {
					k = u32(tape.node_after(doc, tape.Node_Index(k)))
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
unshare_or_refuse_subtree_anchors :: proc(cx: ^Cx, root: u32, detail: string) -> edit.Error {
	if len(cx.frozen) == 0 { return nil }
	end := u32(tape.node_after(cx.doc, tape.Node_Index(root)))
	for j := root; j < end; j += 1 {
		if cx.frozen[j] != .Anchored || (.Live_Anchor not_in cx.flags[j]) { continue }
		if !cx.opts.reflow {
			return edit.refuse(.Alias_Edit_Requires_Reflow, detail, cx.lo[j])
		}
		unshare_anchor(cx, j, strip_source = false) or_return
	}
	return nil
}

@(private = "file")
strip_anchor_fact :: proc(cx: ^Cx, v: u32, f: tape.Fact) -> edit.Error {
	before_len := len(cx.splices)
	src := cx.src
	p := cx.parent[v]
	if is_block(cx, v) && p != u32(tape.NO_NODE) && cx.doc.nodes[p].kind == .Object {
		colon := colon_after(src, cx.hi[v - 1])
		if yaml_line_start(src, f.lo) == yaml_line_start(src, colon) {
			edit.push_splice(cx.splices, edit.trim_left_hws(src, f.lo), f.lo + u64(f.n), nil, f.node) or_return
			mark_splices_rewritten(cx, before_len)
			return nil
		}
	}
	hi := f.lo + u64(f.n)
	for hi < u64(len(src)) && (src[hi] == ' ' || src[hi] == '\t') { hi += 1 }
	if hi < u64(len(src)) && src[hi] != '\n' && src[hi] != '\r' {
		edit.push_splice(cx.splices, f.lo, hi, nil, f.node) or_return
	} else {
		cut_line_or_inline(cx, f.node, f.lo, hi) or_return
	}
	mark_splices_rewritten(cx, before_len)
	return nil
}

@(private = "file")
place_merge_alias :: proc(cx: ^Cx, ma: Merge_Alias, t: []u8, sh: Text_Shape) -> edit.Error {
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
		edit.push_splice(cx.splices, ma.alias_lo, ma.alias_hi, ft, tape.ROOT) or_return; return nil
	}
	le := edit.trim_left_hws(src, ma.alias_lo)
	if le > 0 && src[le - 1] == '-' && bytes.index_byte(src[le:ma.alias_lo], '\t') < 0 {
		col := column_of(src, ma.alias_lo)
		b := make([dynamic]u8, 0, len(t) + 16, cx.a) or_return
		if has_trailing_hash_comment(src, ma.alias_lo, ma.alias_hi) {
			return insert_block_after_comment(cx, &b, le, ma.alias_hi, t, sh.head, col, tape.ROOT)
		}
		if sh.head == 0 && len(t) > 0 && t[0] == '#' {
			append_eol_indent(cx, &b, col) or_return
			put_lines(cx, &b, t, col) or_return
			edit.push_splice(cx.splices, le, ma.alias_hi, b[:], tape.ROOT) or_return; return nil
		}
		put_lines(cx, &b, t, col) or_return
		edit.push_splice(cx.splices, ma.alias_lo, ma.alias_hi, b[:], tape.ROOT) or_return; return nil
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
	edit.push_splice(cx.splices, le, ma.alias_hi, b[:], tape.ROOT) or_return; return nil
}

// Merge-key (`<<`) composer:
// - Modifying a merged member writes an explicit override key into the mapping (preserving `<<:`).
// - Deleting/renaming a merged (or source-provided) member, reordering, or restyling expands `<<:` under `opts.reflow`.
@(private)
apply_merge_mapping :: proc(cx: ^Cx, h: edit.Handle, n: ^edit.Edit_Node, c: u32, stack: ^[dynamic]edit.Handle) -> edit.Error {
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
						kn := cx.doc.nodes[it.key]
						if kn.kind != .String && kn.kind != .Plain { continue }
						tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(it.key), cx.a) or_return
						if tk_tmp.text == r.old_key { need_expand = true; break }
					}
				}
				if need_expand { break }
			}
		}
	}
	if !need_expand {
		for it in items {
			if .Merged_Member in cx.flags[it.key] {
				if _, _, has_ed := edited_node(cx, it.key); has_ed { need_expand = true; break }
			}
		}
	}

	if need_expand {
		if !cx.opts.reflow {
			return edit.refuse(.Alias_Edit_Requires_Reflow, "editing a YAML mapping with active merge keys (<<) requires reflow", cx.lo[c])
		}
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
	renames := build_rename_map(cx, d.renamed_members[:]) or_return if d != nil && len(d.renamed_members) > 0 else nil

	for it in items {
		if .Merged_Member in cx.flags[it.value] {
			if cn, ch, has_ed := edited_node(cx, it.value); has_ed {
				mark_dead_subtree(cx, it.value)
				tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(it.key), cx.a) or_return
				k_name := tk_tmp.text
				vt: []u8
				if cn.state == .Replaced && cn.val.kind == .Raw {
					vt = transmute([]u8)cn.val.text
					_ = validate_raw_value(vt, cx.spec, cx.yaml_opts, cx.a) or_return
				} else {
					buf := make([dynamic]u8, 0, 64, cx.a) or_return
					cn_st, _ := edit.explicit_style(cn)
					spell_overlay_value(cx, ch, cn, cn_st, &buf) or_return
					vt = buf[:]
				}
				append(&overrides, Override{k_name, vt}) or_return
			}
			continue
		}
		// Explicit member: unfreeze (keeping nested anchors, aliases, and merge maps frozen) and edit in place.
		if cx.frozen[it.key] == .Merged { cx.frozen[it.key] = .None }
		end := u32(tape.node_after(cx.doc, tape.Node_Index(it.value)))
		for j := it.value; j < end; {
			if cx.merge_of[j] >= 0 || (.Alias in cx.flags[j]) {
				j = u32(tape.node_after(cx.doc, tape.Node_Index(j)))
				continue
			}
			if cx.frozen[j] == .Merged { cx.frozen[j] = .None }
			j += 1
		}
		if len(renames) > 0 {
			kn := cx.doc.nodes[it.key]
			if kn.kind == .String || kn.kind == .Plain {
				tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(it.key), cx.a) or_return
				if new_k, has_ren := renames[tk_tmp.text]; has_ren {
					set_key(cx, it.key, new_k) or_return
				}
			}
		}
		if _, ch, has_ed := edited_node(cx, it.value); has_ed { append(stack, ch) or_return }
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
		if scan_hash_comment(cx.src, cx.lo[c] + 1, inner_hi) >= 0 {
			if !cx.opts.reflow {
				return edit.refuse(.Layout_Reflow_Needed, "inserting merge override into commented flow mapping requires reflow", cx.lo[c])
			}
			return emit_yaml_reflow(cx, h, c)
		}
		pos := inner_hi
		for pos > cx.lo[c] + 1 && (cx.src[pos - 1] == ' ' || cx.src[pos - 1] == '\t' || cx.src[pos - 1] == '\r' || cx.src[pos - 1] == '\n') { pos -= 1 }
		has_trail_comma := pos > cx.lo[c] + 1 && cx.src[pos - 1] == ','
		b := make([dynamic]u8, 0, 64, cx.a) or_return
		for ov_it, oi in overrides {
			t := trim_break(ov_it.val)
			ft := flow_text(cx, c, t, shape_text(cx, t)) or_return
			k := spell_key(ov_it.key, true, cx.a) or_return
			if oi > 0 || !has_trail_comma { append(&b, ", ") or_return } else { append(&b, ' ') or_return }
			append(&b, ..k) or_return
			append(&b, ": ") or_return
			append(&b, ..ft) or_return
		}
		edit.push_splice(cx.splices, pos, pos, b[:], tape.Node_Index(c)) or_return
	} else {
		col := column_of(cx.src, cx.lo[c])
		pos := cx.hi[c]
		if !(pos > 0 && (cx.src[pos - 1] == '\n' || cx.src[pos - 1] == '\r')) { pos = edit.next_line(cx.src, pos) }
		eof_no_nl := pos == u64(len(cx.src)) && (pos == 0 || (cx.src[pos - 1] != '\n' && cx.src[pos - 1] != '\r'))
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
		edit.push_splice(cx.splices, pos, pos, b[:], tape.Node_Index(c), end_insert = true) or_return
	}
	mark_splices_rewritten(cx, before_len)
	return nil
}

@(private)
alias_target_name :: proc(cx: ^Cx, bn: u32) -> string {
	if uint(bn) < uint(len(cx.anchor_of)) {
		a := cx.anchor_of[bn]
		if a != u32(tape.NO_NODE) {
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

@(private)
yaml_node_path :: proc(cx: ^Cx, node: u32) -> (path: string, err: edit.Error) {
	np: tape.Node_Path
	defer tape.destroy_node_path(&np)
	ok, perr := tape.node_path(cx.doc, tape.Node_Index(node), &np, cx.a)
	if perr != nil { return "", perr }
	if !ok || len(np.segs) == 0 { return ".", nil }
	b := make([dynamic]u8, 0, 32, cx.a) or_return
	for seg in np.segs {
		#partial switch seg.kind {
		case .Key:
			k := tape.node_path_seg_key(&np, seg)
			append(&b, '.') or_return
			if spell.is_simple_ident(k) {
				append(&b, k) or_return
			} else {
				spell.append_quoted_escaped(&b, k, '"', escape_del = true) or_return
			}
		case .Index:
			if len(b) == 0 { append(&b, '.') or_return }
			append(&b, '[') or_return
			nbuf: [24]u8 = ---
			kn := spell.put_u64(&nbuf[0], u64(seg.index))
			append(&b, ..nbuf[:kn]) or_return
			append(&b, ']') or_return
		}
	}
	return string(b[:]), nil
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
