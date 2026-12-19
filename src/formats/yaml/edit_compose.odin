package yaml

import "core:bytes"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// YAML overlay walk, scalar/key replacement, placement, and anchor source extraction.

@(private)
queue_child_edits :: proc(cx: ^Cx, c: u32, stack: ^[dynamic]Handle) -> Edit_Error {
	for it in items_of(cx, c) or_return {
		if ch, has := cx.ov.by_base[tape.Node_Index(it.value)]; has {
			if cn, cok := edit.get_node(cx.ov, ch); cok && cn.has_edits { append(stack, ch) or_return }
		}
	}
	return nil
}

@(private)
alias_has_interior_edit :: proc(cx: ^Cx, bn: u32, n: ^edit.Edit_Node) -> bool {
	if n.state == .Container_Delta { return true }
	for fo in n.facts {
		if fo.kind != .Alias || fo.deleted { return true }
	}
	if is_container(cx.doc.nodes[bn].kind) {
		for j in bn + 1 ..< bn + subtree_len(cx.doc, tape.Node_Index(bn)) {
			if ch, has := cx.ov.by_base[tape.Node_Index(j)]; has {
				if cn, ok := edit.get_node(cx.ov, ch); ok && cn.has_edits { return true }
			}
		}
	}
	return false
}

@(private)
compose_walk :: proc(cx: ^Cx, root: Handle) -> Edit_Error {
	stack := make([dynamic]Handle, 0, 32, cx.a) or_return
	append(&stack, root) or_return
	for len(stack) > 0 {
		h := pop(&stack)
		n, ok := edit.get_node(cx.ov, h)
		if !ok || !n.has_edits { continue }
		bn := n.base
		has_base := bn != tape.NO_NODE && int(bn) < len(cx.doc.nodes)
		if has_base {
			if cx.dead[bn] { continue }
			if .Alias in cx.flags[bn] && n.state != .Replaced && alias_has_interior_edit(cx, u32(bn), n) {
				if !cx.opts.reflow {
					return edit.refuse(.Alias_Edit_Requires_Reflow, "editing through a YAML alias requires reflow", bn, cx.lo[bn])
				}
				aname := alias_target_name(cx, u32(bn))
				apath := yaml_node_path(cx, u32(bn)) or_return
				record_unshare(cx, aname, apath, "unshared alias into standalone node") or_return
				emit_yaml_reflow(cx, h, u32(bn)) or_return
				continue
			}
			if frozen_of(cx, u32(bn)) == .Anchored {
				breaks, renames_anchor := breaks_live_anchor(cx, u32(bn), n)
				if cx.opts.edit_anchors && !breaks {
					unfreeze_anchor_in_place(cx, u32(bn))
				} else if cx.opts.reflow {
					unshare_anchor(cx, u32(bn), strip_source = !renames_anchor) or_return
				} else {
					detail := "removing or renaming an anchored node's anchor with live aliases requires reflow" if breaks else "editing an anchored node with live aliases requires reflow"
					return edit.refuse(.Alias_Edit_Requires_Reflow, detail, bn, cx.lo[bn])
				}
			}
			if merge_of_node(cx, u32(bn)) >= 0 {
				if !cx.opts.reflow {
					// Allow byte-local edits to explicit own keys inside a merge mapping without requiring --reflow.
					own_only := n.state != .Replaced && len(n.facts) == 0
					if own_only {
						if d := n.delta; d != nil && (len(d.deleted_keys) > 0 || len(d.inserted_members) > 0 || len(d.order) > 0 || len(d.renamed_members) > 0) {
							own_only = false
						}
					}
					if own_only {
						items, ierr := items_of(cx, u32(bn))
						if ierr != nil { return ierr }
						for it in items {
							if .Merged_Member in cx.flags[it.value] {
								if ch, has := cx.ov.by_base[tape.Node_Index(it.value)]; has {
									if cn, cn_ok := edit.get_node(cx.ov, ch); cn_ok && cn.has_edits {
										own_only = false
										break
									}
								}
							}
						}
					}
					if !own_only {
						return edit.refuse(.Alias_Edit_Requires_Reflow, "editing a YAML mapping with active merge keys (<<) requires reflow", bn, cx.lo[bn])
					}
					apply_merge_mapping(cx, h, n, u32(bn), &stack) or_return
					continue
				}
				if n.state == .Replaced {
					mpath := yaml_node_path(cx, u32(bn)) or_return
					record_unshare(cx, "<<", mpath, "expanded merge key into standalone mapping") or_return
					before_len := len(cx.splices)
					apply_replace(cx, h, n) or_return
					for i in before_len ..< len(cx.splices) { cx.splices[i].flags += {.Rewritten} }
				} else {
					apply_merge_mapping(cx, h, n, u32(bn), &stack) or_return
				}
				continue
			}
			switch frozen_of(cx, u32(bn)) {
			case .None:
			case .Merged:   return edit.refuse(.Alias_Edit_Requires_Reflow, "cannot edit a document with active YAML merge keys (<<) without reflow", bn, cx.lo[bn])
			case .Aliased:  return edit.refuse(.Alias_Edit_Requires_Reflow, "node is inside an alias expansion; requires reflow to unshare", bn, cx.lo[bn])
			case .Anchored: return edit.refuse(.Alias_Edit_Requires_Reflow, "node has a live alias referencing its anchor; requires reflow to unshare", bn, cx.lo[bn])
			}
		}

		if n.state == .Replaced {
			if has_base {
				unshare_or_refuse_subtree_anchors(cx, u32(bn), "replacing a subtree containing an anchored YAML node with live aliases requires reflow") or_return
			}
			apply_replace(cx, h, n) or_return
			continue
		}

		if len(n.facts) > 0 {
			apply_facts(cx, u32(bn), n, h) or_return
			if u32(bn) in cx.reflowed { continue }
		}

		if has_base && cx.doc.nodes[bn].kind == .Object {
			if has_edited_duplicate_key(cx, n) or_return {
				if !cx.opts.reflow { return edit.refuse(.Layout_Reflow_Needed, "editing duplicated YAML mapping key requires reflow", bn, cx.lo[bn]) }
				emit_yaml_reflow(cx, h, u32(bn)) or_return
				continue
			}
		}

		if n.state == .Container_Delta {
			apply_container_delta(cx, h, n, &stack) or_return
			continue
		}
		if has_base && is_container(cx.doc.nodes[bn].kind) { queue_child_edits(cx, u32(bn), &stack) or_return }
	}
	return nil
}

@(private)
has_edited_duplicate_key :: proc(cx: ^Cx, n: ^edit.Edit_Node) -> (has_dup: bool, err: Edit_Error) {
	if n.base == tape.NO_NODE || cx.doc.nodes[n.base].kind != .Object { return false, nil }
	items := items_of(cx, u32(n.base)) or_return
	if len(items) <= 1 { return false, nil }
	Key_Count :: struct { count: int, edited: bool }
	seen := make(map[string]Key_Count, len(items), cx.a) or_return
	edited_keys: map[string]struct{}
	if n.state != .Container_Delta && n.delta != nil && (len(n.delta.deleted_keys) > 0 || len(n.delta.renamed_members) > 0) {
		edited_keys = make(map[string]struct{}, len(n.delta.deleted_keys) + len(n.delta.renamed_members), cx.a) or_return
		for dk in n.delta.deleted_keys { if _, merr := map_insert(&edited_keys, dk, struct{}{}); merr != nil { return false, merr } }
		for r in n.delta.renamed_members { if _, merr := map_insert(&edited_keys, r.old_key, struct{}{}); merr != nil { return false, merr } }
	}
	for it in items {
		kn := cx.doc.nodes[it.key]
		tk: string
		if (kn.kind == .String || kn.kind == .Plain) && kn.spelling & tape.SPELLING_DECODE == 0 {
			tk = string(tape.span_bytes(cx.doc, kn.lo, kn.n))
		} else {
			tk_tmp := edit.decode_node_text_tmp(cx.doc, tape.Node_Index(it.key), cx.a) or_return
			tk = tk_tmp.text
		}
		is_ed := n.state == .Container_Delta || (tk in edited_keys)
		if !is_ed {
			if ch, has := cx.ov.by_base[tape.Node_Index(it.value)]; has {
				if cn, ok := edit.get_node(cx.ov, ch); ok && cn.has_edits { is_ed = true }
			}
		}
		cur := seen[tk]
		cur.count += 1
		cur.edited ||= is_ed
		if _, merr := map_insert(&seen, tk, cur); merr != nil { return false, merr }
	}
	for _, kc in seen {
		if kc.count > 1 && kc.edited { return true, nil }
	}
	return false, nil
}

@(private)
apply_key_replace :: proc(cx: ^Cx, k: u32, n: ^edit.Edit_Node) -> Edit_Error {
	if fk := frozen_of(cx, k); fk != .None {
		if fk == .Anchored {
			if cx.opts.edit_anchors {
				unfreeze_anchor_in_place(cx, k)
			} else if cx.opts.reflow {
				anc := k
				for cx.parent[anc] != NIL && frozen_of(cx, cx.parent[anc]) == .Anchored { anc = cx.parent[anc] }
				unshare_anchor(cx, anc) or_return
			} else {
				return edit.refuse(.Alias_Edit_Requires_Reflow, "renaming an anchored YAML key with live aliases requires reflow", tape.Node_Index(k))
			}
		} else if !cx.opts.reflow {
			return edit.refuse(.Alias_Edit_Requires_Reflow, "cannot rename aliased, anchored, or merged key without reflow", tape.Node_Index(k))
		} else {
			return edit.refuse(.Alias_Edit_Requires_Reflow, "cannot rename aliased or merged key directly", tape.Node_Index(k))
		}
	}
	if n.val.kind != .String && n.val.kind != .Raw { return edit.refuse(.Bad_Name, "YAML mapping key must be a string", tape.Node_Index(k)) }
	return set_key(cx, k, n.val.text)
}

@(private)
apply_replace :: proc(cx: ^Cx, h: Handle, n: ^edit.Edit_Node) -> Edit_Error {
	v := u32(n.base)
	style, explicit_style := edit.explicit_style(n)
	for fo in n.facts {
		if fo.kind == .Alias && !fo.deleted && len(fo.values) > 0 { return apply_facts(cx, v, n, h) }
	}

	inh := edit.inherited_style(cx.ov, n) if !explicit_style else .None
	raw_text: []u8
	is_raw := n.val.kind == .Raw
	if is_raw {
		raw_text = transmute([]u8)n.val.text
		validate_raw_value(raw_text, cx.spec, cx.yaml_opts, cx.a) or_return
	} else {
		buf := make([dynamic]u8, 0, 64, cx.a) or_return
		eff_style := style if explicit_style else (inh if (inh == .Hex || inh == .Octal) else .None)
		spell_overlay_value(cx, h, n, eff_style, &buf, skip_root_tags = true) or_return
		raw_text = buf[:]
	}

	for fo in n.facts {
		#partial switch fo.kind {
		case .Comment, .Comment_Inline, .Comment_Foot: apply_single_comment_fact(cx, v, fo) or_return
		case .Tag, .Anchor:                            apply_single_prop_fact(cx, v, fo) or_return
		}
	}
	mark_dead_subtree(cx, v)

	t := trim_break(raw_text)
	if !is_raw && n.val.kind == .String && !explicit_style && n.base != tape.NO_NODE {
		t = spelled_as_before(cx, v, n.val.text, t, inh)
	}
	sh := shape_text(cx, t)
	can_sub := v != u32(tape.ROOT) &&
		cx.doc.nodes[v].kind < .Array &&
		sh.form == .Inline &&
		len(n.facts) == 0 &&
		len(tape.facts_of(cx.doc, tape.Node_Index(v))) == 0 &&
		cx.parent[v] != NIL &&
		!(.Flow in cx.flags[cx.parent[v]]) &&
		!(n.base != tape.NO_NODE && (.After_Props in cx.flags[v] || cx.doc.nodes[v].n == 0))
	if is_raw {
		can_sub &&= bytes.index_any(t, transmute([]u8)string("\n\r#*&!%,[]{}")) < 0 &&
			!(len(t) >= 3 && (string(t[:3]) == "---" || string(t[:3]) == "..."))
	} else {
		can_sub &&= n.val.kind < .Array && n.val.kind != .Base_Ref
	}
	return place(cx, v, t, sh, can_sub)
}

@(private)
place :: proc(cx: ^Cx, v: u32, t_in: []u8, sh_in: Text_Shape, subtree_only_in := false) -> Edit_Error {
	if _, existed := cx.seen[u64(v) << 8 | 0xff]; existed { return nil }
	if _, merr := map_insert(&cx.seen, u64(v) << 8 | 0xff, struct{}{}); merr != nil { return merr }

	t, sh, subtree_only := t_in, sh_in, subtree_only_in
	src, lo, hi, p := cx.src, cx.lo[v], cx.hi[v], cx.parent[v]
	b := make([dynamic]u8, 0, len(t) + 16, cx.a) or_return
	need_prefix_space := .After_Props in cx.flags[v] && sh.form != .Block
	if p != NIL && (.Flow in cx.flags[p]) {
		need_colon := false
		if cx.doc.nodes[p].kind == .Object && cx.doc.nodes[v].role == .Value && v > 0 {
			colon := colon_after(src, cx.hi[v - 1])
			if colon >= u64(len(src)) || src[colon] != ':' || colon >= lo {
				need_colon = true
			} else if !need_prefix_space && lo == hi && lo > 0 && src[lo - 1] == ':' {
				need_prefix_space = true
			}
		}
		if need_colon {
			append(&b, ": ") or_return
		} else if need_prefix_space {
			append(&b, ' ') or_return
		}
		if pair, pok := pair_text(cx, v, t) or_return; pok {
			append(&b, ..pair) or_return
		} else {
			ft := flow_text(cx, v, t, sh) or_return
			if !need_colon && !need_prefix_space && len(ft) > 0 && ft[0] == '#' && lo > 0 && !kernel.is_ws(src[lo - 1]) {
				append(&b, ' ') or_return
				need_prefix_space = true
			}
			append(&b, ..ft) or_return
		}
		return add_splice(cx, lo, hi, b[:], tape.Node_Index(v), subtree_only && !need_prefix_space && !need_colon)
	}
	if sh.form == .Block && (.Bracket in cx.flags[v]) && !(v in cx.reflowed) {
		ft := flow_text(cx, v, t, sh) or_return
		t = bytes.trim_right(ft, transmute([]u8)string(" \r\n"))
		sh = {form = .Inline}
		subtree_only = false
		need_prefix_space = .After_Props in cx.flags[v]
	}
	if need_prefix_space { append(&b, ' ') or_return }

	from := lo
	first := yaml_first_on_line(src, lo)
	placed_col := false
	switch {
	case p == NIL:
		if sh.form == .Literal && has_trailing_hash_comment(src, lo, hi) {
			return place_literal_with_comment(cx, &b, v, lo, hi, t, 0)
		}
		col := 0
		if sh.form == .Block && first {
			from = indent_end(src, lo)
			put_spaces_to(&b, int(lo - from)) or_return
			col = column_of(src, lo)
		} else if sh.form == .Block {
			from = lead_end(src, lo)
			append(&b, cx.eol) or_return
		} else if !first && !need_prefix_space && lo > 0 && !kernel.is_ws(src[lo - 1]) {
			append(&b, ' ') or_return
		}
		put_lines(cx, &b, t, col) or_return
	case cx.doc.nodes[p].kind == .Object:
		done: bool
		from, done, placed_col = place_value(cx, &b, v, t, sh) or_return
		if done { return nil }
	case sh.form != .Block:
		if lo > 0 && src[lo - 1] == '-' { append(&b, ' ') or_return; need_prefix_space = true }
		if sh.form == .Literal && has_trailing_hash_comment(src, lo, hi) {
			return place_literal_with_comment(cx, &b, v, lo, hi, t, column_of(src, cx.lo[p]))
		}
		put_lines(cx, &b, t, column_of(src, cx.lo[p])) or_return
	case first:
		from = indent_end(src, lo)
		put_spaces_to(&b, int(lo - from)) or_return
		put_lines(cx, &b, t, column_of(src, lo)) or_return
	case lead_end(src, lo) < lo && src[lead_end(src, lo) - 1] == '-' && bytes.index_byte(src[lead_end(src, lo):lo], '\t') < 0:
		if has_trailing_hash_comment(src, lo, hi) {
			return insert_block_after_comment(cx, &b, lead_end(src, lo), hi, t, sh.head, column_of(src, lo), tape.Node_Index(v))
		}
		if sh.head == 0 && len(t) > 0 && t[0] == '#' {
			from = lead_end(src, lo)
			col := column_of(src, cx.lo[p]) + 2
			append_eol_indent(cx, &b, col) or_return
			put_lines(cx, &b, t, col) or_return
		} else {
			put_lines(cx, &b, t, column_of(src, lo)) or_return
		}
	case:
		from = lead_end(src, lo)
		col := column_of(src, cx.lo[p]) + 2
		if from > 0 && src[from - 1] == '-' && !(sh.head == 0 && len(t) > 0 && t[0] == '#') {
			append(&b, ' ') or_return
			col = column_of(src, from) + 1
		} else {
			append_eol_indent(cx, &b, col) or_return
		}
		put_lines(cx, &b, t, col) or_return
	}
	eol_added := hi > lo && src[hi - 1] == '\n'
	if eol_added { append(&b, cx.eol) or_return }
	return add_splice(cx, from, hi, b[:], tape.Node_Index(v), subtree_only && from == lo && !need_prefix_space && !placed_col && !eol_added)
}

@(private)
has_trailing_hash_comment :: proc "contextless" (src: []u8, lo, hi: u64) -> bool #no_bounds_check {
	return (hi == lo || src[hi - 1] != '\n') &&
		hi < u64(len(src)) &&
		rest_is_blank(src, hi) &&
		bytes.index_byte(src[hi:content_end(src, hi)], '#') >= 0
}

@(private)
insert_block_after_comment :: proc(cx: ^Cx, b: ^[dynamic]u8, from, hi: u64, t: []u8, head, col: int, node: tape.Node_Index) -> Edit_Error {
	body := t
	if head > 0 {
		append(b, ' ') or_return
		append(b, ..t[:head]) or_return
		body = t[min(len(t), bytes.index_byte(t, '\n') + 1):]
	}
	add_splice(cx, from, hi, b[:], node, false) or_return
	nl := edit.next_line(cx.src, hi)
	lines := make([dynamic]u8, 0, len(body) + col + 4, cx.a) or_return
	eof_no_nl := nl == u64(len(cx.src)) && (nl == 0 || cx.src[nl - 1] != '\n')
	if eof_no_nl { append(&lines, cx.eol) or_return }
	if len(body) > 0 && body[0] != '\n' && body[0] != '\r' { put_spaces_to(&lines, col) or_return }
	put_lines(cx, &lines, body, col) or_return
	if !eof_no_nl { append(&lines, cx.eol) or_return }
	return add_splice(cx, nl, nl, lines[:], node, false, end_insert = true)
}

@(private)
place_literal_with_comment :: proc(cx: ^Cx, b: ^[dynamic]u8, v: u32, lo, hi: u64, t: []u8, col: int) -> Edit_Error {
	nl_in := bytes.index_byte(t, '\n')
	if nl_in < 0 {
		put_lines(cx, b, t, col) or_return
		return add_splice(cx, lo, hi, b[:], tape.Node_Index(v), false)
	}
	append(b, ..trim_break(t[:nl_in + 1])) or_return
	return insert_block_after_comment(cx, b, lo, hi, t[nl_in + 1:], 0, col, tape.Node_Index(v))
}

@(private)
place_value :: proc(cx: ^Cx, b: ^[dynamic]u8, v: u32, t: []u8, sh: Text_Shape) -> (from: u64, done: bool, extra_space: bool, err: Edit_Error) {
	src, lo, hi, key := cx.src, cx.lo[v], cx.hi[v], v - 1
	kcol := column_of(src, cx.lo[cx.parent[v]])
	colon := colon_after(src, cx.hi[key])
	ks := key_start(cx.doc, src, key, cx.lo[key] if .Alias in cx.flags[key] else min(cx.lo[key], cx.doc.nodes[key].lo))
	explicit := ks < u64(len(src)) && src[ks] == '?' && (ks + 1 == u64(len(src)) || kernel.is_ws(src[ks + 1]))
	if explicit && (colon == u64(len(src)) || src[colon] != ':') {
		append_eol_indent(cx, b, kcol) or_return
		append(b, ": ") or_return
		put_lines(cx, b, t, kcol + 2) or_return
		return lo, false, true, nil
	}
	if sh.form == .Block {
		if yaml_first_on_line(src, lo) {
			from = indent_end(src, lo)
			put_spaces_to(b, int(lo - from)) or_return
			put_lines(cx, b, t, column_of(src, lo)) or_return
			return from, false, from != lo, nil
		}
		if explicit && yaml_first_on_line(src, colon) && yaml_line_start(src, colon) == yaml_line_start(src, lo) && lead_end(src, lo) == colon + 1 {
			put_lines(cx, b, t, column_of(src, lo)) or_return
			return lo, false, false, nil
		}
		learn_layout(cx)
		bcol := kcol + (cx.seq_off if sh.seq else cx.step)
		if has_trailing_hash_comment(src, lo, hi) {
			insert_block_after_comment(cx, b, lead_end(src, lo), hi, t, sh.head, bcol, tape.Node_Index(v)) or_return
			return hi, true, true, nil
		}
		body := t
		if sh.head > 0 {
			append(b, ' ') or_return; append(b, ..t[:sh.head]) or_return
			body = t[min(len(t), bytes.index_byte(t, '\n') + 1):]
		}
		append_eol_indent(cx, b, bcol) or_return
		put_lines(cx, b, body, bcol) or_return
		return lead_end(src, lo), false, true, nil
	}
	if !is_block(cx, v) {
		added_sp := lo == colon + 1
		if added_sp { append(b, ' ') or_return }
		if sh.form == .Literal && has_trailing_hash_comment(src, lo, hi) {
			place_literal_with_comment(cx, b, v, lo, hi, t, kcol) or_return
			return hi, true, true, nil
		}
		put_lines(cx, b, t, kcol) or_return
		return lo, false, added_sp, nil
	}
	from = colon + 1
	comment: []u8
	for f in tape.facts_of(cx.doc, tape.Node_Index(v)) {
		if (f.kind == .Tag || f.kind == .Anchor) && f.lo + u64(f.n) <= lo {
			from = max(from, f.lo + u64(f.n))
		}
	}
	if from < u64(len(src)) && rest_is_blank(src, from) {
		end_line := content_end(src, from)
		if hash := bytes.index_byte(src[from:end_line], '#'); hash >= 0 {
			comment = src[from + u64(hash):end_line]
		}
	}
	append(b, ' ') or_return
	if nl := bytes.index_byte(t, '\n'); sh.form == .Literal && comment != nil && nl >= 0 {
		append(b, ..trim_break(t[:nl + 1])) or_return
		append(b, ' ') or_return; append(b, ..comment) or_return
		put_lines(cx, b, t[nl:], kcol) or_return
		return from, false, true, nil
	}
	put_lines(cx, b, t, kcol) or_return
	if comment != nil { append(b, ' ') or_return; append(b, ..comment) or_return }
	return from, false, true, nil
}

@(private)
anchor_name_of :: proc "contextless" (doc: ^tape.Document, node: u32) -> (name: string, fact: tape.Fact, ok: bool) {
	for f in tape.facts_of(doc, tape.Node_Index(node)) {
		if f.kind == .Anchor {
			raw := tape.span_bytes(doc, f.lo, f.n)
			return string(raw[1:]) if len(raw) > 0 && raw[0] == '&' else string(raw), f, true
		}
	}
	return "", {}, false
}

@(private)
block_source_end :: proc "contextless" (cx: ^Cx, a: u32) -> u64 #no_bounds_check {
	src := cx.src
	hi := cx.hi[a]
	if has_trailing_hash_comment(src, cx.lo[a], hi) {
		hi = content_end(src, hi)
	}
	basis := column_of(src, cx.lo[a])
	foot_min_col := basis
	if p := cx.parent[a]; p != NIL && is_block(cx, p) {
		foot_min_col = max(basis, column_of(src, cx.lo[p]) + 1)
	}
	q := hi
	if !(q > 0 && src[q - 1] == '\n') { q = edit.next_line(src, q) }
	for q < u64(len(src)) {
		r := q
		for r < u64(len(src)) && blank_line(src, r) { r = edit.next_line(src, r) }
		if r >= u64(len(src)) { break }
		i := r
		for i < u64(len(src)) && (src[i] == ' ' || src[i] == '\t') { i += 1 }
		if i >= u64(len(src)) || src[i] != '#' || int(i - r) < foot_min_col { break }
		hi = content_end(src, r)
		q = edit.next_line(src, r)
	}
	return hi
}

@(private = "file")
append_dedented_lines :: proc(b: ^[dynamic]u8, src: []u8, basis: int, dedent_first: bool) -> Edit_Error {
	for ls := 0; ls < len(src); {
		nl := bytes.index_byte(src[ls:], '\n')
		stop := len(src) if nl < 0 else ls + nl + 1
		line := src[ls:stop]
		if dedent_first || ls > 0 {
			cut := 0
			for cut < basis && cut < len(line) && line[cut] == ' ' { cut += 1 }
			line = line[cut:]
		}
		append(b, ..line) or_return
		ls = stop
	}
	return nil
}

@(private)
extract_node_source :: proc(cx: ^Cx, a: u32, include_anchor, include_tag: bool, include_comments := true) -> (out: []u8, sh: Text_Shape, err: Edit_Error) {
	doc := cx.doc
	nd := doc.nodes[a]
	blk := is_block(cx, a)
	b := make([dynamic]u8, 0, int(cx.hi[a] - cx.lo[a]) + 32, cx.a) or_return
	prop_facts: [2]tape.Fact
	prop_n := 0
	hdr_comment: []u8
	prop_end := u64(0)
	after_hdr := u64(0)
	for f in tape.facts_of(doc, tape.Node_Index(a)) {
		if (f.kind == .Tag || f.kind == .Anchor) && f.lo + u64(f.n) <= cx.lo[a] {
			prop_end = max(prop_end, f.lo + u64(f.n))
			after_hdr = max(after_hdr, edit.next_line(cx.src, f.lo + u64(f.n)))
		}
		if (f.kind == .Tag && include_tag) || (f.kind == .Anchor && include_anchor) {
			if prop_n < 2 { prop_facts[prop_n] = f; prop_n += 1 }
		} else if blk && include_comments && f.kind == .Comment_Inline && f.lo < cx.lo[a] && len(hdr_comment) == 0 {
			hdr_comment = cx.src[f.lo : f.lo + u64(f.n)]
		}
	}
	if blk && include_comments && len(hdr_comment) == 0 && prop_end > 0 && prop_end < cx.lo[a] && rest_is_blank(cx.src, prop_end) {
		end_line := content_end(cx.src, prop_end)
		if hash := bytes.index_byte(cx.src[prop_end:end_line], '#'); hash >= 0 {
			hdr_comment = cx.src[prop_end + u64(hash) : end_line]
		}
	}
	if prop_n == 2 && prop_facts[1].lo < prop_facts[0].lo {
		prop_facts[0], prop_facts[1] = prop_facts[1], prop_facts[0]
	}
	has_prop := prop_n > 0
	for i in 0 ..< prop_n {
		if i > 0 { append(&b, ' ') or_return }
		append(&b, ..tape.span_bytes(doc, prop_facts[i].lo, prop_facts[i].n)) or_return
	}
	if blk && len(hdr_comment) > 0 {
		if len(b) > 0 { append(&b, ' ') or_return }
		append(&b, ..hdr_comment) or_return
	}
	prop_head := len(b)
	empty_scalar := nd.kind <= .Plain && nd.n == 0
	if empty_scalar {
		if !has_prop { append(&b, "null") or_return }
		if include_comments && has_trailing_hash_comment(cx.src, cx.lo[a], cx.hi[a]) {
			tail := cx.src[cx.hi[a]:content_end(cx.src, cx.hi[a])]
			if len(tail) > 0 && tail[0] == '#' { append(&b, ' ') or_return }
			append(&b, ..tail) or_return
		}
		return b[:], {form = .Inline}, nil
	}
	basis := basis_of(cx, a)
	if blk {
		if prop_head > 0 { append(&b, cx.eol) or_return }
		if include_comments {
			if p := cx.parent[a]; p != NIL {
				if doc.nodes[p].kind == .Object && nd.role == .Value {
					colon := colon_after(cx.src, cx.hi[a - 1])
					if colon < cx.lo[a] {
						after_hdr = max(after_hdr, edit.next_line(cx.src, colon + 1))
					}
				} else if doc.nodes[p].kind == .Array && after_hdr == 0 {
					if ms, merr := member_start(cx, a); merr == nil && ms < yaml_line_start(cx.src, cx.lo[a]) {
						after_hdr = edit.next_line(cx.src, ms)
					}
				}
			}
			first_ls := yaml_line_start(cx.src, cx.lo[a])
			if after_hdr > 0 && after_hdr < first_ls {
				if c_ls, has_c := first_comment_line(cx.src, after_hdr, first_ls); has_c {
					append_dedented_lines(&b, cx.src[c_ls:first_ls], basis, dedent_first = true) or_return
				}
			}
		}
		src_hi := block_source_end(cx, a) if include_comments else cx.hi[a]
		src := trim_break(cx.src[cx.lo[a]:src_hi])
		append_dedented_lines(&b, src, basis, dedent_first = false) or_return
		t := trim_break(b[:])
		return t, {form = .Block, seq = nd.kind == .Array, head = prop_head}, nil
	}
	pair := nd.kind == .Object && (cx.flags[a] & {.Flow, .Bracket} == {.Flow})
	src_hi := cx.hi[a]
	trailing_cmt: []u8
	if include_comments && has_trailing_hash_comment(cx.src, cx.lo[a], cx.hi[a]) {
		end_line := content_end(cx.src, cx.hi[a])
		if pair {
			trailing_cmt = cx.src[cx.hi[a]:end_line]
		} else {
			src_hi = end_line
		}
	}
	src := trim_break(cx.src[cx.lo[a]:src_hi])
	if has_prop { append(&b, ' ') or_return }
	if pair { append(&b, '{') or_return }
	append_dedented_lines(&b, src, basis, dedent_first = false) or_return
	if pair {
		append(&b, '}') or_return
		if len(trailing_cmt) > 0 { append(&b, ..trailing_cmt) or_return }
	}
	t := trim_break(b[:])
	if nd.kind == .String && is_block_scalar_style(text_style_of(nd.spelling)) {
		return t, {form = .Literal}, nil
	}
	return t, {form = .Inline if bytes.index_byte(t, '\n') < 0 else .Lines}, nil
}

@(private)
emit_anchor_as_alias :: proc(cx: ^Cx, a: u32, name: string) -> Edit_Error {
	old_lo := props_lo(cx.doc, a, cx.lo[a])
	old_hi := block_source_end(cx, a) if is_block(cx, a) else cx.hi[a]
	if old_hi > old_lo && cx.src[old_hi - 1] == '\n' {
		old_hi -= 1
		if old_hi > old_lo && cx.src[old_hi - 1] == '\r' { old_hi -= 1 }
	}
	b := make([dynamic]u8, 0, len(name) + 2, cx.a) or_return
	append(&b, '*') or_return
	append(&b, name) or_return
	return add_splice(cx, old_lo, old_hi, b[:], tape.Node_Index(a), false)
}
