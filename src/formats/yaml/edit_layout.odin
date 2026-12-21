package yaml

import "base:runtime"
import "core:bytes"
import "core:slice"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// YAML edit geometry and merge-key inspection.

@(private)
collect_merge_info :: proc(cx: ^Cx) -> edit.Error {
	if cx.doc.format != &FORMATS[.Yaml_Merge] || !bytes.contains(cx.src, transmute([]u8)string("<<")) { return nil }
	raw_doc, berr := build_as(cx.src, .Yaml_1_2, false, {budget = edit_budget(cx.ov, cx.opts.budget), format = cx.yaml_opts}, cx.a)
	if berr != nil { return edit.convert_tape_error(berr) }
	defer tape.destroy_document(&raw_doc)

	rn := len(raw_doc.nodes)
	if rn == 0 { return nil }
	rlo := make([]u64, rn, cx.a) or_return
	rhi := make([]u64, rn, cx.a) or_return
	rlast := make([]u32, rn, cx.a) or_return
	rflags := make([]Node_Flags, rn, cx.a) or_return
	Open :: struct { id, end: u32 }
	stack := make([dynamic]Open, 0, 16, cx.a) or_return
	fi := 0
	for i in 0 ..< rn {
		for len(stack) > 0 && u32(i) >= stack[len(stack) - 1].end { pop(&stack) }
		p := stack[len(stack) - 1].id if len(stack) > 0 else u32(tape.NO_NODE)
		rlast[i] = u32(tape.NO_NODE)
		if p != u32(tape.NO_NODE) {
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
		if is_container(nd.kind) {
			if .Alias not_in rflags[i] {
				lo = nd.lo
				if is_flow(nd) {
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
			rhi[i] = rhi[rlast[i]] if rlast[i] != u32(tape.NO_NODE) else rlo[i]
		}
	}

	mmaps := make([dynamic]Merge_Map, 0, 4, cx.a) or_return
	maliases := make([dynamic]Merge_Alias, 0, 4, cx.a) or_return

	collect_src_obj :: proc(a: runtime.Allocator, rdoc: ^tape.Document, obj: u32, rflags: []Node_Flags, parent_flow: bool, parent_col: int, skeys: ^map[string]struct{}, maliases: ^[dynamic]Merge_Alias) -> edit.Error {
		if .Alias in rflags[obj] {
			for f in tape.facts_of(rdoc, tape.Node_Index(obj)) {
				if f.kind == .Alias {
					append(maliases, Merge_Alias{
						owner_node  = u32(tape.NO_NODE),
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
		end := u32(tape.node_after(rdoc, tape.Node_Index(obj)))
		for j := obj + 1; j < end; {
			k := j
			v := k + 1
			tk_tmp := edit.decode_node_text_tmp(rdoc, tape.Node_Index(k), a) or_return
			cloned := string(slice.clone(transmute([]u8)tk_tmp.text, a) or_return)
			if _, merr := map_insert(skeys, cloned, struct{}{}); merr != nil { return merr }
			j = u32(tape.node_after(rdoc, tape.Node_Index(v)))
		}
		return nil
	}

	for i := u32(0); i < u32(rn); i += 1 {
		if .Alias in rflags[i] {
			i = u32(tape.node_after(&raw_doc, tape.Node_Index(i))) - 1
			continue
		}
		if raw_doc.nodes[i].kind != .Object { continue }
		end := u32(tape.node_after(&raw_doc, tape.Node_Index(i)))
		active := false
		mm: Merge_Map
		ma_lo := len(maliases)
		pcol := column_of(cx.src, rlo[i])
		for j := i + 1; j < end; {
			k, v := j, j + 1
			kn, vn := raw_doc.nodes[k], raw_doc.nodes[v]
			is_merge := false
			if (kn.kind == .String || kn.kind == .Plain) && kn.n == 2 && tape.text_style(kn.spelling) == .Plain && cx.src[kn.lo] == '<' && cx.src[kn.lo + 1] == '<' {
				if vn.kind == .Object {
					is_merge = true
				} else if vn.kind == .Array && vn.n > 1 {
					all_obj := true
					for e := v + 1; e < u32(tape.node_after(&raw_doc, tape.Node_Index(v))); e = u32(tape.node_after(&raw_doc, tape.Node_Index(e))) {
						if raw_doc.nodes[e].kind != .Object { all_obj = false; break }
					}
					is_merge = all_obj
				}
				if is_merge {
					if !active {
						active = true
						mm = Merge_Map{
							raw_lo        = raw_doc.nodes[i].lo,
							true_lo       = rlo[i],
							true_hi       = rhi[i],
							explicit_keys = make(map[u64]struct{}, 8, cx.a) or_return,
							source_keys   = make(map[string]struct{}, 8, cx.a) or_return,
						}
					}
					if vn.kind == .Object {
						collect_src_obj(cx.a, &raw_doc, v, rflags, .Flow in rflags[i], pcol, &mm.source_keys, &maliases) or_return
					} else {
						for e := v + 1; e < u32(tape.node_after(&raw_doc, tape.Node_Index(v))); e = u32(tape.node_after(&raw_doc, tape.Node_Index(e))) {
							collect_src_obj(cx.a, &raw_doc, e, rflags, .Flow in rflags[v], pcol, &mm.source_keys, &maliases) or_return
						}
					}
				}
			}
			if !is_merge && active {
				if _, merr := map_insert(&mm.explicit_keys, kn.lo, struct{}{}); merr != nil { return merr }
			}
			j = u32(tape.node_after(&raw_doc, tape.Node_Index(v)))
		}
		if active {
			// Backfill explicit keys seen before the first `<<:`.
			for j := i + 1; j < end; {
				k, v := j, j + 1
				kn := raw_doc.nodes[k]
				if !((kn.kind == .String || kn.kind == .Plain) && kn.n == 2 && tape.text_style(kn.spelling) == .Plain && cx.src[kn.lo] == '<' && cx.src[kn.lo + 1] == '<') {
					if _, merr := map_insert(&mm.explicit_keys, kn.lo, struct{}{}); merr != nil { return merr }
				}
				j = u32(tape.node_after(&raw_doc, tape.Node_Index(v)))
			}
			// Stash `raw_lo` temporarily in `owner_node`? Better: resolve via `merge_by_lo` in `build_geometry`.
			// Use `owner_node` = index of `mm` in `mmaps` temporarily, resolved in `build_geometry`!
			mm_idx := u32(len(mmaps))
			for mi := ma_lo; mi < len(maliases); mi += 1 {
				maliases[mi].owner_node = mm_idx
			}
			append(&mmaps, mm) or_return
		}
	}
	cx.merge_maps = mmaps[:]
	cx.merge_aliases = maliases[:]
	return nil
}

@(private = "file")
build_geometry_alloc :: #force_no_inline proc(cx: ^Cx, n: int, has_anchors, has_merges: bool) -> (last: []u32, err: edit.Error) {
	cx.parent = make([]u32, n, cx.a) or_return
	last = make([]u32, n, cx.a) or_return
	cx.lo = make([]u64, n, cx.a) or_return
	cx.hi = make([]u64, n, cx.a) or_return
	cx.flags = make([]Node_Flags, n, cx.a) or_return
	cx.dead = make([]bool, n, cx.a) or_return
	if has_anchors {
		cx.anchor_of = make([]u32, n, cx.a) or_return
		slice.fill(cx.anchor_of, u32(tape.NO_NODE))
	}
	if has_merges {
		cx.merge_of = make([]i32, n, cx.a) or_return
		slice.fill(cx.merge_of, i32(-1))
	}
	return last, nil
}

@(private)
build_geometry :: proc(cx: ^Cx) -> edit.Error {
	doc, nodes := cx.doc, cx.doc.nodes
	n := len(nodes)
	has_merges := len(cx.merge_maps) > 0
	has_anchors := .Anchor in doc.present || .Alias in doc.present
	last := build_geometry_alloc(cx, n, has_anchors, has_merges) or_return

	merge_by_lo: map[u64]i32
	merge_owner_nodes: []u32
	if has_merges {
		merge_by_lo = make(map[u64]i32, len(cx.merge_maps), cx.a) or_return
		merge_owner_nodes = make([]u32, len(cx.merge_maps), cx.a) or_return
		slice.fill(merge_owner_nodes, u32(tape.NO_NODE))
		for mm, idx in cx.merge_maps {
			if _, merr := map_insert(&merge_by_lo, mm.raw_lo, i32(idx)); merr != nil { return merr }
		}
	}
	anchor_by_pos: map[[2]u64]u32
	if has_anchors {
		anchor_by_pos = make(map[[2]u64]u32, 8, cx.a) or_return
	}

	Open :: struct { id, end: u32 }
	stack := make([dynamic]Open, 0, 16, cx.a) or_return
	fi := 0
	copy_end, last_node := u32(0), u32(tape.NO_NODE)
	last_lo, last_end := u64(0), u64(0)
	for i in 0 ..< n {
		for len(stack) > 0 && u32(i) >= stack[len(stack) - 1].end { pop(&stack) }
		p := stack[len(stack) - 1].id if len(stack) > 0 else u32(tape.NO_NODE)
		cx.parent[i], last[i] = p, u32(tape.NO_NODE)
		if p != u32(tape.NO_NODE) {
			last[p] = u32(i)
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
					cx.has_alias = true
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
		if has_merges && u32(i) >= copy_end && p != u32(tape.NO_NODE) && cx.merge_of[p] >= 0 && nd.role == .Key {
			mm := &cx.merge_maps[cx.merge_of[p]]
			if !(nd.lo in mm.explicit_keys) {
				is_merged_key = true
				cx.flags[i] += {.Merged_Member}
				if i + 1 < n {
					val_end := u32(tape.node_after(doc, tape.Node_Index(i + 1)))
					for j in u32(i + 1) ..< val_end { cx.flags[j] += {.Merged_Member} }
					copy_end = val_end
				}
			}
		}
		switch {
		case is_merged_key || u32(i) < copy_end:
		case .Alias in cx.flags[i]:
			if has_anchors {
				if anch, found := anchor_by_pos[[2]u64{nd.lo, u64(nd.kind)}]; found { cx.anchor_of[i] = anch }
			}
			copy_end = u32(tape.node_after(doc, tape.Node_Index(i)))
			last_end = max(last_end, hi)
		case nd.role == .Key && (nd.lo < last_lo || nd.lo == last_lo && (last_node != p || u32(i) != p + 1)):
			cx.flags[i] += {.Alias}
			cx.has_alias = true
			if has_anchors {
				if anch, found := anchor_by_pos[[2]u64{nd.lo, u64(nd.kind)}]; found { cx.anchor_of[i] = anch }
			}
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
				} else if p != u32(tape.NO_NODE) && nodes[p].kind == .Object && nd.role == .Value && lo < cx.hi[i - 1] {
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
							merge_owner_nodes[midx] = u32(i)
							lo = cx.merge_maps[midx].true_lo
							hi = cx.merge_maps[midx].true_hi
							if is_flow(nd) { cx.flags[i] += {.Bracket, .Flow} }
							last_end = max(last_end, hi)
							append(&stack, Open{u32(i), u32(i) + nd.n}) or_return
							cx.lo[i], cx.hi[i] = lo, hi
							continue
						}
					}
					lo = nd.lo
					if is_flow(nd) {
						cx.flags[i] += {.Bracket, .Flow}
						hi = flow_close_end(cx.src, lo)
					} else if i + 1 < n {
						lo = min(lo, key_start(doc, cx.src, u32(i + 1), max(lo, nodes[i + 1].lo)))
					}
				} else {
					lo = nd.lo
					if is_flow(nd) {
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
		if is_block(cx, u32(i)) && (!has_merges || cx.merge_of[i] < 0) { cx.hi[i] = cx.hi[last[i]] if last[i] != u32(tape.NO_NODE) else cx.lo[i] }
	}
	if has_merges {
		for &ma in cx.merge_aliases {
			mm_idx := ma.owner_node
			ma.owner_node = merge_owner_nodes[mm_idx] if int(mm_idx) < len(merge_owner_nodes) else u32(tape.NO_NODE)
		}
	}
	return nil
}

@(private = "file")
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

@(private = "file")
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
		k := edit.trim_left_hws(src, at)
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
