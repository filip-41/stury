package yaml

import "core:bytes"
import "core:container/handle_map"
import "core:slice"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// YAML edit geometry, merge-key inspection, frozen-node detection, and line/indent layout helpers.

@(private)
collect_merge_info :: proc(cx: ^Cx) -> Edit_Error {
	if cx.doc.format != &FORMATS[.Yaml_Merge] || !bytes.contains(cx.src, transmute([]u8)string("<<")) { return nil }
	depth := max(u32(tape.DEFAULT_DEPTH), u32(len(cx.doc.nodes) + 64))
	raw_doc, berr := build_as(cx.src, .Yaml_1_2, false, {budget = {depth = depth}, format = cx.yaml_opts}, cx.a)
	if berr != nil { return nil }
	defer tape.destroy_document(&raw_doc)

	rn := len(raw_doc.nodes)
	if rn == 0 { return nil }
	rlo := make([]u64, rn, cx.a) or_return
	rhi := make([]u64, rn, cx.a) or_return
	rparent := make([]u32, rn, cx.a) or_return
	rlast := make([]u32, rn, cx.a) or_return
	rflags := make([]Node_Flags, rn, cx.a) or_return
	Open :: struct { id, end: u32 }
	stack := make([dynamic]Open, 0, 16, cx.a) or_return
	fi := 0
	copy_end := u32(0)
	for i in 0 ..< rn {
		for len(stack) > 0 && u32(i) >= stack[len(stack) - 1].end { pop(&stack) }
		p := stack[len(stack) - 1].id if len(stack) > 0 else NIL
		rparent[i], rlast[i] = p, NIL
		if p != NIL {
			rlast[p] = u32(i)
			if .Flow in rflags[p] { rflags[i] += {.Flow} }
		}
		nd := raw_doc.nodes[i]
		head, tail := bounds(cx.src, nd)
		lo, hi := nd.lo - u64(head), nd.lo + u64(nd.n) + u64(tail)
		for fi < len(raw_doc.facts) && raw_doc.facts[fi].node < tape.Node_Index(i) { fi += 1 }
		for k := fi; k < len(raw_doc.facts) && raw_doc.facts[k].node == tape.Node_Index(i); k += 1 {
			if f := raw_doc.facts[k]; f.kind == .Alias {
				rflags[i] += {.Alias}
				lo, hi = f.lo, f.lo + u64(f.n)
			}
		}
		if u32(i) >= copy_end && (.Alias in rflags[i]) {
			copy_end = u32(i) + subtree_len(&raw_doc, tape.Node_Index(i))
		}
		if is_container(nd.kind) {
			if .Alias not_in rflags[i] {
				lo = nd.lo
				if is_flow(&raw_doc, nd) {
					rflags[i] += {.Bracket, .Flow}
					hi = flow_close_end(cx.src, lo)
				} else if nd.kind == .Object && i + 1 < rn {
					lo = min(lo, key_start(&raw_doc, cx.src, u32(i + 1), max(lo, raw_doc.nodes[i + 1].lo)))
				}
			}
			append(&stack, Open{u32(i), u32(i) + nd.n}) or_return
		}
		rlo[i], rhi[i] = lo, hi
	}
	for i := rn - 1; i >= 0; i -= 1 {
		if is_container(raw_doc.nodes[i].kind) && rflags[i] & {.Bracket, .Alias} == {} {
			rhi[i] = rhi[rlast[i]] if rlast[i] != NIL else rlo[i]
		}
	}

	mmaps := make([dynamic]Merge_Map, 0, 4, cx.a) or_return
	maliases := make([dynamic]Merge_Alias, 0, 4, cx.a) or_return

	collect_src_obj :: proc(cx: ^Cx, rdoc: ^tape.Document, obj: u32, rflags: []Node_Flags, owner_lo: u64, parent_flow: bool, parent_col: int, skeys: ^map[string]struct{}, maliases: ^[dynamic]Merge_Alias) -> Edit_Error {
		if .Alias in rflags[obj] {
			for f in tape.facts_of(rdoc, tape.Node_Index(obj)) {
				if f.kind == .Alias {
					append(maliases, Merge_Alias{
						owner_lo    = owner_lo,
						alias_lo    = f.lo,
						alias_hi    = f.lo + u64(f.n),
						anchor_lo   = rdoc.nodes[obj].lo,
						anchor_kind = rdoc.nodes[obj].kind,
						flow        = parent_flow,
						parent_col  = parent_col,
					}) or_return
					break
				}
			}
		}
		end := obj + rdoc.nodes[obj].n
		for j := obj + 1; j < end; {
			k := j
			v := k + 1
			tk_tmp := edit.decode_node_text_tmp(rdoc, tape.Node_Index(k), cx.a) or_return
			cloned := string(slice.clone(transmute([]u8)tk_tmp.text, cx.a) or_return)
			if _, merr := map_insert(skeys, cloned, struct{}{}); merr != nil { return merr }
			j = v + subtree_len(rdoc, tape.Node_Index(v))
		}
		return nil
	}

	for i := u32(0); i < u32(rn); i += 1 {
		if raw_doc.nodes[i].kind != .Object || (.Alias in rflags[i]) { continue }
		end := i + raw_doc.nodes[i].n
		has_active := false
		for j := i + 1; j < end; {
			k, v := j, j + 1
			kn := raw_doc.nodes[k]
			if (kn.kind == .String || kn.kind == .Plain) && kn.n == 2 && text_style_of(kn.spelling) == .Plain && cx.src[kn.lo] == '<' && cx.src[kn.lo + 1] == '<' {
				vn := raw_doc.nodes[v]
				if vn.kind == .Object {
					has_active = true; break
				} else if vn.kind == .Array && vn.n > 1 {
					all_obj := true
					cnt := 0
					for e := v + 1; e < v + vn.n; e += subtree_len(&raw_doc, tape.Node_Index(e)) {
						if raw_doc.nodes[e].kind != .Object { all_obj = false; break }
						cnt += 1
					}
					if all_obj && cnt > 0 { has_active = true; break }
				}
			}
			j = v + subtree_len(&raw_doc, tape.Node_Index(v))
		}
		if !has_active { continue }

		mm := Merge_Map {
			raw_lo        = raw_doc.nodes[i].lo,
			true_lo       = rlo[i],
			true_hi       = rhi[i],
			explicit_keys = make(map[u64]struct{}, 8, cx.a) or_return,
			source_keys   = make(map[string]struct{}, 8, cx.a) or_return,
		}
		pcol := column_of(cx.src, rlo[i])
		for j := i + 1; j < end; {
			k, v := j, j + 1
			kn, vn := raw_doc.nodes[k], raw_doc.nodes[v]
			is_merge := false
			if (kn.kind == .String || kn.kind == .Plain) && kn.n == 2 && text_style_of(kn.spelling) == .Plain && cx.src[kn.lo] == '<' && cx.src[kn.lo + 1] == '<' {
				if vn.kind == .Object {
					is_merge = true
					collect_src_obj(cx, &raw_doc, v, rflags, mm.raw_lo, .Flow in rflags[i], pcol, &mm.source_keys, &maliases) or_return
				} else if vn.kind == .Array && vn.n > 1 {
					all_obj := true
					for e := v + 1; e < v + vn.n; e += subtree_len(&raw_doc, tape.Node_Index(e)) {
						if raw_doc.nodes[e].kind != .Object { all_obj = false; break }
					}
					if all_obj {
						is_merge = true
						for e := v + 1; e < v + vn.n; e += subtree_len(&raw_doc, tape.Node_Index(e)) {
							collect_src_obj(cx, &raw_doc, e, rflags, mm.raw_lo, .Flow in rflags[v], pcol, &mm.source_keys, &maliases) or_return
						}
					}
				}
			}
			if !is_merge {
				if _, merr := map_insert(&mm.explicit_keys, kn.lo, struct{}{}); merr != nil { return merr }
			}
			j = v + subtree_len(&raw_doc, tape.Node_Index(v))
		}
		append(&mmaps, mm) or_return
	}
	cx.merge_maps = mmaps[:]
	cx.merge_aliases = maliases[:]
	return nil
}

@(private = "file")
build_geometry_alloc :: #force_no_inline proc(cx: ^Cx, n: int) -> Edit_Error {
	cx.parent = make([]u32, n, cx.a) or_return
	cx.last = make([]u32, n, cx.a) or_return
	cx.lo = make([]u64, n, cx.a) or_return
	cx.hi = make([]u64, n, cx.a) or_return
	cx.flags = make([]Node_Flags, n, cx.a) or_return
	cx.dead = make([]bool, n, cx.a) or_return
	cx.anchor_of = make([]u32, n, cx.a) or_return
	cx.merge_of = make([]i32, n, cx.a) or_return
	slice.fill(cx.anchor_of, NIL)
	slice.fill(cx.merge_of, i32(-1))
	return nil
}

@(private)
build_geometry :: proc(cx: ^Cx) -> Edit_Error {
	doc, nodes := cx.doc, cx.doc.nodes
	n := len(nodes)
	build_geometry_alloc(cx, n) or_return

	has_merges := len(cx.merge_maps) > 0
	merge_by_lo: map[u64]i32
	if has_merges {
		merge_by_lo = make(map[u64]i32, len(cx.merge_maps), cx.a) or_return
		for mm, idx in cx.merge_maps {
			if _, merr := map_insert(&merge_by_lo, mm.raw_lo, i32(idx)); merr != nil { return merr }
		}
	}
	has_anchors := .Anchor in doc.present || .Alias in doc.present
	anchor_by_pos: map[[2]u64]u32
	if has_anchors {
		anchor_by_pos = make(map[[2]u64]u32, 8, cx.a) or_return
	}

	Open :: struct { id, end: u32 }
	stack := make([dynamic]Open, 0, 16, cx.a) or_return
	fi := 0
	copy_end, last_node := u32(0), NIL
	last_lo, last_end := u64(0), u64(0)
	for i in 0 ..< n {
		for len(stack) > 0 && u32(i) >= stack[len(stack) - 1].end { pop(&stack) }
		p := stack[len(stack) - 1].id if len(stack) > 0 else NIL
		cx.parent[i], cx.last[i] = p, NIL
		if p != NIL {
			cx.last[p] = u32(i)
			if .Flow in cx.flags[p] { cx.flags[i] += {.Flow} }
			if .Merged_Member in cx.flags[p] { cx.flags[i] += {.Merged_Member} }
		}
		nd := nodes[i]
		head, tail := bounds(cx.src, nd)
		lo, hi := nd.lo - u64(head), nd.lo + u64(nd.n) + u64(tail)
		props_end := u64(0)
		has_anchor := false
		if len(doc.facts) > 0 {
			for fi < len(doc.facts) && doc.facts[fi].node < tape.Node_Index(i) { fi += 1 }
			for k := fi; k < len(doc.facts) && doc.facts[k].node == tape.Node_Index(i); k += 1 {
				#partial switch f := doc.facts[k]; f.kind {
				case .Alias:
					cx.flags[i] += {.Alias}
					lo, hi = f.lo, f.lo + u64(f.n)
				case .Tag:
					props_end = max(props_end, f.lo + u64(f.n))
				case .Anchor:
					has_anchor = true
					props_end = max(props_end, f.lo + u64(f.n))
				}
			}
		}
		is_merged_key := false
		if u32(i) >= copy_end && p != NIL && cx.merge_of[p] >= 0 && nd.role == .Key {
			mm := &cx.merge_maps[cx.merge_of[p]]
			if !(nd.lo in mm.explicit_keys) {
				is_merged_key = true
				cx.flags[i] += {.Merged_Member}
				if i + 1 < n {
					val_end := u32(i + 1) + subtree_len(doc, tape.Node_Index(i + 1))
					for j in u32(i + 1) ..< val_end { cx.flags[j] += {.Merged_Member} }
					copy_end = val_end
				}
			}
		}
		switch {
		case is_merged_key || u32(i) < copy_end:
		case .Alias in cx.flags[i]:
			if anch, found := anchor_by_pos[[2]u64{nd.lo, u64(nd.kind)}]; found { cx.anchor_of[i] = anch }
			copy_end = u32(i) + subtree_len(doc, tape.Node_Index(i))
			last_end = max(last_end, hi)
		case nd.role == .Key && (nd.lo < last_lo || nd.lo == last_lo && (last_node != p || u32(i) != p + 1)):
			cx.flags[i] += {.Alias}
			if anch, found := anchor_by_pos[[2]u64{nd.lo, u64(nd.kind)}]; found { cx.anchor_of[i] = anch }
			lo, hi = alias_key_at(cx.src, cx.lo[p] if u32(i) == p + 1 else last_end, .Flow in cx.flags[i])
			last_end = hi
		case:
			if has_anchor {
				if _, merr := map_insert(&anchor_by_pos, [2]u64{nd.lo, u64(nd.kind)}, u32(i)); merr != nil { return merr }
			}
			if nd.lo >= last_lo { last_lo, last_node = nd.lo, u32(i) }
			if nd.kind <= .Plain && nd.n == 0 {
				if nd.role == .Key { props_end = key_props_end(cx.src, lo) }
				if props_end > 0 && props_end >= lo {
					lo, hi = props_end, props_end
					cx.flags[i] += {.After_Props}
				} else if p != NIL && nodes[p].kind == .Object && nd.role == .Value && lo < cx.hi[i - 1] {
					lo, hi = cx.hi[i - 1], cx.hi[i - 1]
				}
			}
			last_end = max(last_end, hi)
		}
		if is_container(nd.kind) {
			if .Alias not_in cx.flags[i] && .Merged_Member not_in cx.flags[i] {
				if nd.kind == .Object {
					if has_merges {
						if midx, is_m := merge_by_lo[nd.lo]; is_m {
							cx.merge_of[i] = midx
							lo = cx.merge_maps[midx].true_lo
							hi = cx.merge_maps[midx].true_hi
							if is_flow(doc, nd) { cx.flags[i] += {.Bracket, .Flow} }
							last_end = max(last_end, hi)
							append(&stack, Open{u32(i), u32(i) + nd.n}) or_return
							cx.lo[i], cx.hi[i] = lo, hi
							continue
						}
					}
					lo = nd.lo
					if is_flow(doc, nd) {
						cx.flags[i] += {.Bracket, .Flow}
						hi = flow_close_end(cx.src, lo)
					} else if i + 1 < n {
						lo = min(lo, key_start(doc, cx.src, u32(i + 1), max(lo, nodes[i + 1].lo)))
					}
				} else {
					lo = nd.lo
					if is_flow(doc, nd) {
						cx.flags[i] += {.Bracket, .Flow}
						hi = flow_close_end(cx.src, lo)
					}
				}
			}
			append(&stack, Open{u32(i), u32(i) + nd.n}) or_return
		}
		cx.lo[i], cx.hi[i] = lo, hi
	}
	for i := n - 1; i >= 0; i -= 1 {
		if is_block(cx, u32(i)) && cx.merge_of[i] < 0 { cx.hi[i] = cx.hi[cx.last[i]] if cx.last[i] != NIL else cx.lo[i] }
	}
	return nil
}

@(private)
alias_key_at :: proc "contextless" (src: []u8, from: u64, flow: bool) -> (lo, hi: u64) #no_bounds_check {
	lo = from
	for lo < u64(len(src)) {
		at_tok := lo == 0 || kernel.is_ws(src[lo - 1])
		if src[lo] == '#' && at_tok { lo = content_end(src, lo); continue }
		if src[lo] == '*' && (at_tok || bytes.index_byte(transmute([]u8)string(",[{?"), src[lo - 1]) >= 0) { break }
		lo += 1
	}
	hi = lo + 1
	for hi < u64(len(src)) && !kernel.is_ws(src[hi]) && !(flow && is_flow_indicator(src[hi])) { hi += 1 }
	return
}

@(private)
key_props_end :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	end := p
	for i := p; i < u64(len(src)); {
		for i < u64(len(src)) && (src[i] == ' ' || src[i] == '\t') { i += 1 }
		if i == u64(len(src)) || (src[i] != '!' && src[i] != '&') { return end }
		for i < u64(len(src)) && !kernel.is_ws(src[i]) { i += 1 }
		end = i
	}
	return end
}

@(private)
props_lo :: proc "contextless" (doc: ^tape.Document, i: u32, lo: u64) -> u64 #no_bounds_check {
	at := lo
	for f in tape.facts_of(doc, tape.Node_Index(i)) {
		if f.kind == .Tag || f.kind == .Anchor { at = min(at, f.lo) }
	}
	return at
}

@(private)
key_start :: proc "contextless" (doc: ^tape.Document, src: []u8, j: u32, lo: u64) -> u64 #no_bounds_check {
	at := props_lo(doc, j, lo)
	if doc.nodes[j].n == 0 {
		q := at
		for q > 0 && kernel.is_ws(src[q - 1]) { q -= 1 }
		if q > 0 && src[q - 1] == '?' { return q - 1 }
	}
	for {
		k := lead_end(src, at)
		if k == at { return at }
		t := k
		for t > 0 && !kernel.is_ws(src[t - 1]) { t -= 1 }
		if src[t] != '!' && src[t] != '&' {
			for f := k; f > t; f -= 1 {
				if src[f - 1] == ',' || src[f - 1] == '[' || src[f - 1] == '{' { t = f; break }
			}
		}
		switch {
		case t == k:                           return at
		case src[t] == '!' || src[t] == '&':   at = t
		case k - t == 1 && src[t] == '?':      return t
		case:                                  return at
		}
	}
}

@(private)
handle_has_raw_alias :: proc(ov: ^Overlay, h: Handle) -> bool {
	cn, ok := edit.get_node(ov, h)
	return ok && cn.val.kind == .Raw && bytes.index_byte(transmute([]u8)cn.val.text, '*') >= 0
}

@(private)
mark_frozen :: proc(cx: ^Cx) -> Edit_Error {
	doc, nodes := cx.doc, cx.doc.nodes
	cx.frozen = make([]Frozen_Kind, len(nodes), cx.a) or_return

	aliases := make([dynamic]u32, 0, 8, cx.a) or_return
	for i := u32(0); i < u32(len(nodes)); i += 1 {
		if .Alias in cx.flags[i] && cx.frozen[i] == .None {
			for j in i + 1 ..< i + subtree_len(doc, tape.Node_Index(i)) { cx.frozen[j] = .Aliased }
			append(&aliases, i) or_return
		}
	}
	for i := u32(0); i < u32(len(nodes)); i += 1 {
		if cx.merge_of[i] >= 0 && cx.frozen[i] == .None {
			for j in i ..< i + subtree_len(doc, tape.Node_Index(i)) {
				if cx.frozen[j] == .None { cx.frozen[j] = .Merged }
			}
		}
	}
	if len(aliases) == 0 && len(cx.merge_aliases) == 0 { return nil }

	gone := make([]bool, len(nodes), cx.a) or_return
	writes_alias := false
	ov := cx.ov
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for en in edit.dynamic_iter_next(&it) {
		if !en.has_edits { continue }
		for fo in en.facts {
			if !fo.deleted && fo.kind == .Alias { writes_alias = true }
		}
		if en.state == .Replaced {
			if en.val.kind == .Raw && bytes.index_byte(transmute([]u8)en.val.text, '*') >= 0 { writes_alias = true }
			if en.base != tape.NO_NODE && int(en.base) < len(nodes) && nodes[en.base].role == .Value { gone[en.base] = true }
		} else if en.state == .Container_Delta && en.base != tape.NO_NODE && en.delta != nil {
			d := en.delta
			for ins in d.inserted_members { writes_alias ||= handle_has_raw_alias(ov, ins.value) }
			for ins in d.inserted_elems { writes_alias ||= handle_has_raw_alias(ov, ins.value) }
			bc := u32(en.base)
			items := items_of(cx, bc) or_return
			if nodes[bc].kind == .Object && len(d.deleted_keys) > 0 {
				del_set := make(map[string]struct{}, len(d.deleted_keys), cx.a) or_return
				for dk in d.deleted_keys { if _, merr := map_insert(&del_set, dk, struct{}{}); merr != nil { return merr } }
				for it in items {
					tk_tmp := edit.decode_node_text_tmp(doc, tape.Node_Index(it.key), cx.a) or_return
					if tk_tmp.text in del_set { gone[it.value] = true }
				}
			} else if nodes[bc].kind == .Array {
				for di in d.deleted_indices { if int(di) < len(items) { gone[items[di].value] = true } }
			}
		}
	}

	if writes_alias {
		slice.fill(gone, false)
	} else {
		for i in 1 ..< len(nodes) { gone[i] ||= gone[cx.parent[i]] }
	}
	cx.gone = gone
	cx.writes_alias = writes_alias

	read_anchors := make(map[[2]u64]struct{}, len(aliases) + len(cx.merge_aliases), cx.a) or_return
	for i in aliases {
		if !gone[i] {
			if _, merr := map_insert(&read_anchors, [2]u64{nodes[i].lo, u64(nodes[i].kind)}, struct{}{}); merr != nil { return merr }
		}
	}
	for ma in cx.merge_aliases {
		owner_gone := false
		for i := u32(0); i < u32(len(nodes)); i += 1 {
			if cx.merge_of[i] >= 0 && nodes[i].lo == ma.owner_lo { owner_gone = gone[i]; break }
		}
		if !owner_gone {
			if _, merr := map_insert(&read_anchors, [2]u64{ma.anchor_lo, u64(ma.anchor_kind)}, struct{}{}); merr != nil { return merr }
		}
	}
	if len(read_anchors) == 0 { return nil }
	for i := u32(0); i < u32(len(nodes)); i += 1 {
		if .Alias not_in cx.flags[i] && .Merged_Member not_in cx.flags[i] && cx.frozen[i] != .Aliased && ([2]u64{nodes[i].lo, u64(nodes[i].kind)} in read_anchors) {
			for j in i ..< i + subtree_len(doc, tape.Node_Index(i)) {
				if cx.frozen[j] == .None || cx.frozen[j] == .Merged { cx.frozen[j] = .Anchored }
			}
		}
	}
	return nil
}

@(private)
items_of :: proc(cx: ^Cx, c: u32) -> (out: []Item, err: Edit_Error) {
	if cached, ok := cx.items[c]; ok { return cached, nil }
	nodes := cx.doc.nodes
	list := make([dynamic]Item, 0, 8, cx.a) or_return
	end := c + nodes[c].n
	for j := c + 1; j < end; {
		it := Item{key = NIL, value = j}
		if nodes[c].kind == .Object {
			it.key, it.value = j, j + 1
			it.start = key_start(cx.doc, cx.src, j, cx.lo[j] if .Alias in cx.flags[j] else min(cx.lo[j], nodes[j].lo))
		} else if .Bracket in cx.flags[c] {
			it.start = props_lo(cx.doc, j, cx.lo[j])
		} else {
			it.start = cx.lo[c] if len(list) == 0 else dash_after(cx.src, list[len(list) - 1].end)
		}
		it.end = cx.hi[it.value]
		append(&list, it) or_return
		j = it.value + subtree_len(cx.doc, tape.Node_Index(it.value))
	}
	if _, merr := map_insert(&cx.items, c, list[:]); merr != nil { return nil, merr }
	return list[:], nil
}

@(private)
dash_after :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	for i := p; i < u64(len(src)); {
		switch src[i] {
		case ' ', '\t', '\r', '\n': i += 1
		case '#':                   i = content_end(src, i)
		case:                       return i
		}
	}
	return u64(len(src))
}

// ---------- Compose Traversal (Iterative) ----------


@(private)
cut_line_or_inline :: proc(cx: ^Cx, node: tape.Node_Index, lo, hi: u64) -> Edit_Error {
	if edit.first_on_line(cx.src, lo) { return add_splice(cx, edit.line_start(cx.src, lo), edit.next_line(cx.src, hi), nil, node, false) }
	return add_splice(cx, lead_end(cx.src, lo), hi, nil, node, false)
}

// ---------- Low-Level Geometry & Splice Utilities ----------


@(private)
colon_after :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	i := p
	for i < u64(len(src)) && (src[i] == ' ' || src[i] == '\t') { i += 1 }
	for j := i; j < u64(len(src)); {
		switch src[j] {
		case ' ', '\t', '\r', '\n': j += 1
		case '#':                   j = content_end(src, j)
		case ':':                   return j
		case:                       return i
		}
	}
	return i
}

@(private)
member_text :: proc(cx: ^Cx, key: string, raw_val: []u8, is_obj: bool, col: int) -> (out: []u8, err: Edit_Error) {
	t := trim_break(raw_val)
	sh := shape_text(cx, t)
	b := make([dynamic]u8, 0, len(key) + len(t) + 16, cx.a) or_return
	if !is_obj {
		append(&b, "- ") or_return
		put_lines(cx, &b, t, col + 2 if sh.form == .Block else col) or_return
		return b[:], nil
	}
	k := spell_key(key, false, cx.a) or_return
	append(&b, ..k) or_return
	if sh.form != .Block {
		append(&b, ": ") or_return
		put_lines(cx, &b, t, col) or_return
		return b[:], nil
	}
	learn_layout(cx)
	bcol := col + (cx.seq_off if sh.seq else cx.step)
	body := t
	if sh.head > 0 {
		append(&b, ": ") or_return; append(&b, ..t[:sh.head]) or_return
		body = t[bytes.index_byte(t, '\n') + 1:]
	} else {
		append(&b, ':') or_return
	}
	append_eol_indent(cx, &b, bcol) or_return
	put_lines(cx, &b, body, bcol) or_return
	return b[:], nil
}

@(private)
slot_at :: proc(cx: ^Cx, items: []Item, j: int, compact: bool) -> u64 {
	if j == 0 { return items[0].start if compact else edit.line_start(cx.src, head_of(cx, items, 0)) }
	if j < len(items) { return edit.line_start(cx.src, head_of(cx, items, j)) }
	return member_end(cx, items[len(items) - 1], column_of(cx.src, items[0].start))
}

@(private)
head_of :: proc "contextless" (cx: ^Cx, items: []Item, j: int) -> u64 #no_bounds_check {
	h := items[j].start
	after := items[j - 1].end if j > 0 else 0
	for f in tape.facts_of(cx.doc, tape.Node_Index(items[j].value)) {
		if f.kind == .Comment && f.lo < h && f.lo >= after { h = f.lo }
	}
	return h
}

@(private)
member_end :: proc "contextless" (cx: ^Cx, it: Item, col: int) -> u64 #no_bounds_check {
	src := cx.src
	q := it.end
	if !(q > 0 && src[q - 1] == '\n') { q = edit.next_line(src, q) }
	for {
		r := q
		for r < u64(len(src)) && blank_line(src, r) { r = edit.next_line(src, r) }
		i := r
		for i < u64(len(src)) && (src[i] == ' ' || src[i] == '\t') { i += 1 }
		if r >= u64(len(src)) || i >= u64(len(src)) || src[i] != '#' || int(i - r) <= col { return q }
		q = edit.next_line(src, r)
	}
}

@(private)
blank_line :: proc "contextless" (src: []u8, ls: u64) -> bool #no_bounds_check {
	for i := ls; i < u64(len(src)); i += 1 {
		if src[i] == '\n' { return true }
		if src[i] != ' ' && src[i] != '\t' && src[i] != '\r' { return false }
	}
	return true
}

@(private)
member_start :: proc(cx: ^Cx, v: u32) -> (start: u64, err: Edit_Error) {
	p := cx.parent[v]
	if p == NIL { return props_lo(cx.doc, v, cx.lo[v]), nil }
	items := items_of(cx, p) or_return
	lo, hi := 0, len(items)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if items[mid].value == v { return items[mid].start, nil }
		if items[mid].value < v { lo = mid + 1 } else { hi = mid }
	}
	return cx.lo[v], nil
}

@(private)
spell_comment :: proc(b: ^[dynamic]u8, line: string, padded: bool) -> Edit_Error {
	if padded && len(line) > 0 && line[0] != ' ' { append(b, "# ") or_return } else { append(b, '#') or_return }
	append(b, line) or_return
	return nil
}

@(private)
put_comment_lines :: proc(cx: ^Cx, b: ^[dynamic]u8, lines: []string, padded: bool, col: int, ended: bool) -> Edit_Error {
	for line, k in lines {
		if k > 0 { append_eol_indent(cx, b, col) or_return }
		spell_comment(b, line, padded) or_return
	}
	if ended { append(b, cx.eol) or_return }
	return nil
}

@(private)
basis_of :: proc(cx: ^Cx, v: u32) -> int {
	if is_block(cx, v) { return column_of(cx.src, cx.lo[v]) }
	p := cx.parent[v]
	return 0 if p == NIL || (.Flow in cx.flags[p]) else column_of(cx.src, cx.lo[p])
}

@(private)
learn_layout :: proc(cx: ^Cx) {
	if cx.learnt { return }
	cx.learnt = true
	step, seq := -1, -1
	nodes := cx.doc.nodes
	for i in 1 ..< len(nodes) {
		p := cx.parent[i]
		if p == NIL || nodes[p].kind != .Object || nodes[i].role != .Value || !is_block(cx, u32(i)) || !is_block(cx, p) { continue }
		off := column_of(cx.src, cx.lo[i]) - column_of(cx.src, cx.lo[i - 1])
		if nodes[i].kind == .Object && step < 0 && off > 0 { step = off } else if nodes[i].kind == .Array && seq < 0 && off >= 0 { seq = off }
		if step >= 0 && seq >= 0 { break }
	}
	cx.step = step if step > 0 else 2
	cx.seq_off = seq if seq >= 0 else cx.step
}

@(private)
indent_end :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	ls := edit.line_start(src, p)
	if i := bytes.index_byte(src[ls:p], '\t'); i >= 0 { return ls + u64(i) }
	return p
}

@(private)
content_end :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	i := p
	for i < u64(len(src)) && src[i] != '\n' { i += 1 }
	if i > p && i < u64(len(src)) && src[i - 1] == '\r' { i -= 1 }
	return i
}

@(private)
column_of :: #force_inline proc "contextless" (src: []u8, p: u64) -> int { return int(p - edit.line_start(src, p)) }

@(private)
lead_end :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	i := p
	for i > 0 && (src[i - 1] == ' ' || src[i - 1] == '\t') { i -= 1 }
	return i
}

@(private)
rest_is_blank :: proc "contextless" (src: []u8, p: u64) -> bool #no_bounds_check {
	for i := p; i < u64(len(src)) && src[i] != '\n' && src[i] != '\r'; i += 1 {
		if src[i] == '#' { return true }
		if src[i] != ' ' && src[i] != '\t' { return false }
	}
	return true
}

@(private)
put_spaces_to :: proc(b: ^[dynamic]u8, n: int) -> Edit_Error {
	for _ in 0 ..< n { append(b, ' ') or_return }
	return nil
}

@(private)
append_eol_indent :: proc(cx: ^Cx, b: ^[dynamic]u8, col: int) -> Edit_Error {
	append(b, cx.eol) or_return
	return put_spaces_to(b, col)
}

@(private)
put_lines :: proc(cx: ^Cx, b: ^[dynamic]u8, text: []u8, n: int) -> Edit_Error {
	ls := 0
	for {
		nl := bytes.index_byte(text[ls:], '\n')
		line := text[ls:] if nl < 0 else text[ls:ls + nl]
		if len(line) > 0 && line[len(line) - 1] == '\r' { line = line[:len(line) - 1] }
		if ls > 0 && len(line) > 0 { put_spaces_to(b, n) or_return }
		append(b, ..line) or_return
		if nl < 0 { return nil }
		append(b, cx.eol) or_return
		ls += nl + 1
	}
}
