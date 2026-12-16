package query

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Reconciles an evaluated value back onto an `edit.Overlay`, preserving provenance and member order.

@(require_results)
reconcile_overlay :: proc(h: ^Heap, ov: ^edit.Overlay, result: Value) -> edit.Error {
	if ov == nil || ov.base == nil { return edit.refuse(.No_Document, "reconcile_overlay requires a built overlay") }
	return reconcile_node(h, ov, edit.ensure_root(ov) or_return, tape.ROOT, result)
}

@(private = "file")
target_node_dirty :: proc "contextless" (ov: ^edit.Overlay, target_h: edit.Handle, base_node: tape.Node_Index) -> bool {
	h := target_h
	if h == edit.NO_HANDLE && base_node != tape.NO_NODE {
		h = ov.by_base[base_node] or_else edit.NO_HANDLE
	}
	if h != edit.NO_HANDLE {
		if tn, tok := edit.get_node(ov, h); tok && (tn.state != .Ancestor || tn.has_edits || len(tn.facts) > 0) {
			return true
		}
	}
	return false
}

@(private)
is_same_provenance :: proc "contextless" (ov: ^edit.Overlay, xv: Value, target_h: edit.Handle, base_node: tape.Node_Index) -> bool {
	if xv.kind == .Overlay {
		ob, _, en, ok := resolve_overlay(xv)
		if !ok { return false }
		if ob.ov == ov && target_h != edit.NO_HANDLE && xv.n == target_h.idx { return true }
		if base_node == tape.NO_NODE || target_node_dirty(ov, target_h, base_node) { return false }
		if len(en.facts) > 0 || edit.base_subtree_has_edits(ov, base_node) { return false }
		if ob.ov == ov {
			return en.base == base_node && en.state == .Ancestor && !en.has_edits
		}
		if ob.ov.base == ov.base {
			if en.state == .Ancestor && en.base == base_node && !en.has_edits && !edit.base_subtree_has_edits(ob.ov, base_node) {
				return true
			}
			return en.state == .Replaced && en.val.kind == .Base_Ref && en.val.base_ref == base_node
		}
		return false
	}
	if base_node == tape.NO_NODE || target_node_dirty(ov, target_h, base_node) { return false }
	if d, at, from_doc := value_doc_origin(xv, allow_synthetic = true); from_doc && d != nil && &d.doc == ov.base && at == base_node {
		return !edit.base_subtree_has_edits(ov, base_node)
	}
	return false
}

@(private = "file")
clear_target_attr_facts_if_distinct :: proc(ov: ^edit.Overlay, target: edit.Handle, xv: Value) {
	if xv.kind == .Overlay {
		if ob, eh, _, valid := resolve_overlay(xv); valid && ob.ov == ov && eh == target {
			return
		}
	}
	if tn, ok := edit.get_node(ov, target); ok && len(tn.facts) > 0 {
		w := 0
		for &f in tn.facts {
			if f.kind == .Attribute {
				delete(f.attr, ov.allocator)
				for s in f.values { delete(s, ov.allocator) }
				delete(f.values, ov.allocator)
				continue
			}
			tn.facts[w] = f
			w += 1
		}
		resize(&tn.facts, w)
	}
}

@(private)
Grouped_Slot :: struct {
	handle:   edit.Handle,
	base_val: tape.Node_Index,
}

@(private = "file")
Reconcile_Pair :: struct {
	target:    edit.Handle,
	base_node: tape.Node_Index,
	val:       Value,
}

@(private, require_results)
reconcile_grouped_slots :: proc(
	h: ^Heap,
	ov: ^edit.Overlay,
	parent_h: edit.Handle,
	key: string,
	xv: Value,
	sibs: []Grouped_Slot,
	has_base: bool,
	first_base_idx: int,
	array_h: edit.Handle,
	alloc: runtime.Allocator,
	stack: ^[dynamic]Reconcile_Pair = nil,
) -> edit.Error {
	if type_of(xv) != .Array {
		if key == tape.TEXT_KEY {
			return edit.refuse(.Text_Markup, "element has multiple #text runs; index with .\"#text\"[i] or assign an array")
		}
		return collapse_grouped_xml_member(h, ov, parent_h, key, first_base_idx, has_base, array_h, xv)
	}
	pn, pok := edit.get_node(ov, parent_h)
	live_target := pok && edit.is_live_base_node(pn)
	if new_n := length_of(h, xv); array_h == edit.NO_HANDLE && new_n == len(sibs) && (live_target || len(sibs) == 1) {
		evs, evs_err := make([]Value, new_n, alloc)
		if evs_err != nil { return evs_err }
		defer {
			for ev in evs {
				if ev.kind != .Absent { release(h, ev) }
			}
			delete(evs, alloc)
		}
		moved := false
		for i in 0 ..< new_n {
			ev, es := element(h, xv, i)
			if es != .Ok { return runtime.Allocator_Error.Out_Of_Memory }
			evs[i] = ev
			h_idx, b_node := value_provenance(ov, ev)
			if (b_node != tape.NO_NODE && b_node != sibs[i].base_val) || (h_idx != 0 && sibs[i].handle != edit.NO_HANDLE && h_idx != sibs[i].handle.idx) {
				moved = true
			}
		}
		if !moved {
			for i in 0 ..< new_n {
				ev := evs[i]
				evs[i] = ABSENT
				if stack != nil {
					_ = reconcile_push_child(h, ov, stack, parent_h, sibs[i].handle, sibs[i].base_val, ev, key = key) or_return
				} else {
					defer release(h, ev)
					if is_same_provenance(ov, ev, sibs[i].handle, sibs[i].base_val) { continue }
					sh := edit.child_handle_for_edit(ov, parent_h, tape.Step(tape.Name(key)), sibs[i].handle, sibs[i].base_val) or_return
					reconcile_node(h, ov, sh, sibs[i].base_val, ev) or_return
				}
			}
			return nil
		}
	}
	ch := array_h if array_h != edit.NO_HANDLE else sibs[0].handle
	if !live_target && array_h == edit.NO_HANDLE {
		ch = edit.set_member(ov, parent_h, key, edit.val_null()) or_return
	} else if array_h == edit.NO_HANDLE && has_base {
		for info in sibs {
			if info.base_val != tape.NO_NODE {
				ch = edit.child_handle_for_edit(ov, parent_h, tape.Step(tape.Name(key)), info.handle, info.base_val) or_return
				break
			}
		}
	} else if ch == edit.NO_HANDLE && sibs[0].base_val != tape.NO_NODE {
		ch = edit.child_handle_for_edit(ov, parent_h, tape.Step(tape.Name(key)), ch, sibs[0].base_val) or_return
	}
	return write_value_to_handle(h, ov, ch, xv)
}

@(private = "file")
reconcile_push_child :: proc(
	h: ^Heap, ov: ^edit.Overlay, stack: ^[dynamic]Reconcile_Pair,
	parent_h, ch: edit.Handle, base_node: tape.Node_Index, ev: Value,
	key := "", elem_idx := -1, is_member := true,
) -> (materialized: bool, err: edit.Error) {
	if is_same_provenance(ov, ev, ch, base_node) {
		release(h, ev)
		return false, nil
	}
	target := ch
	if target == edit.NO_HANDLE {
		pn, pok := edit.get_node(ov, parent_h)
		non_live := pok && !edit.is_live_base_node(pn)
		step := tape.Step(tape.Name(key)) if is_member else tape.Step(tape.Index(elem_idx))
		herr: edit.Error
		target, herr = edit.child_handle_for_edit(ov, parent_h, step, ch, base_node)
		if herr != nil {
			release(h, ev)
			return false, herr
		}
		materialized = non_live
	}
	if _, aerr := append(stack, Reconcile_Pair{target = target, base_node = base_node, val = ev}); aerr != nil {
		release(h, ev)
		return false, aerr
	}
	return materialized, nil
}

@(private)
reconcile_node :: proc(h: ^Heap, ov: ^edit.Overlay, target: edit.Handle, base_node: tape.Node_Index, val: Value) -> edit.Error {
	if ov.unlinked_parents { edit.ensure_linked(ov) or_return }
	alloc := heap_allocator(h)
	stack, stack_err := make([dynamic]Reconcile_Pair, 0, 16, alloc)
	if stack_err != nil { return stack_err }
	defer {
		for p in stack { release(h, p.val) }
		delete(stack)
	}
	if _, aerr := append(&stack, Reconcile_Pair{target = target, base_node = base_node, val = retain(val)}); aerr != nil {
		release(h, val)
		return aerr
	}

	for len(stack) > 0 {
		cur := pop(&stack)
		defer release(h, cur.val)
		if is_same_provenance(ov, cur.val, cur.target, cur.base_node) { continue }
		cur_kind, val_type := edit.node_kind(ov, cur.target), type_of(cur.val)
		if (cur_kind == .Object && val_type == .Object) || (cur_kind == .Array && val_type == .Array) {
			if cur_kind == .Object {
				if _, src_bn := value_provenance(ov, cur.val); src_bn != tape.NO_NODE && src_bn != cur.base_node && ov.base.format != nil && ov.base.format.dups == .Group {
					_, _, same_ref := overlay_same_base_ref(ov, cur.val)
					if is_leaf_or_provenance(ov, cur.val) || same_ref {
						clear_target_attr_facts_if_distinct(ov, cur.target, cur.val)
						write_value_to_handle(h, ov, cur.target, cur.val) or_return
						continue
					}
					if uint(src_bn) < uint(len(ov.base.nodes)) && ov.base.nodes[src_bn].kind == .Object {
						clear_target_attr_facts_if_distinct(ov, cur.target, cur.val)
						if tn, tok := edit.get_node(ov, cur.target); tok && tn.base_ref != src_bn && !(tn.state == .Replaced && tn.val.kind == .Base_Ref && tn.val.base_ref == src_bn) {
							edit.set(ov, cur.target, edit.val_base_ref(src_bn)) or_return
						}
					}
				}
			}
			if cur.val.kind == .Overlay {
				if ob, eh, src_n, valid := resolve_overlay(cur.val); valid && len(src_n.facts) > 0 && (ob.ov != ov || eh != cur.target) {
					copy_overlay_node_facts(ov, cur.target, src_n) or_return
				}
			}
		}

		if cur_kind == .Object && val_type == .Object {
			eff, owned_keys, merr := edit.effective_members(ov, cur.target, alloc)
			if merr != nil { return merr }
			defer edit.destroy_effective_members(eff, owned_keys, alloc)
			Eff_Group :: struct { array_h: edit.Handle, has_base: bool, first_base_idx: int, items: [dynamic]Grouped_Slot }
			eff_groups, eg_err := make(map[string]Eff_Group, len(eff), alloc)
			if eg_err != nil { return eg_err }
			defer {
				for _, g in eff_groups { delete(g.items) }
				delete(eff_groups)
			}
			grouped := ov.base.format != nil && ov.base.format.dups == .Group
			replaced_arr, ra_err := make(map[string]bool, len(eff) if grouped else 0, alloc)
			if ra_err != nil { return ra_err }
			defer delete(replaced_arr)
			for m in eff {
				_, g, just_inserted, me_err := map_entry(&eff_groups, m.key)
				if me_err != nil { return me_err }
				if just_inserted { g^ = {array_h = edit.NO_HANDLE, first_base_idx = -1} }
				if m.base_val != tape.NO_NODE && !m.is_inserted && !g.has_base { g.has_base, g.first_base_idx = true, m.base_idx }
				if grouped && m.base_val != tape.NO_NODE && !m.is_inserted && replaced_arr[m.key] { continue }
				if grouped {
					if elems, is_arr := replaced_array_elems(ov, m.handle); is_arr {
						_, ra_ptr, _, ra_merr := map_entry(&replaced_arr, m.key)
						if ra_merr != nil { return ra_merr }
						ra_ptr^, g.array_h = true, m.handle
						if g.items.allocator.procedure == nil {
							items, items_err := make([dynamic]Grouped_Slot, 0, len(elems), alloc)
							if items_err != nil { return items_err }
							g.items = items
						} else {
							clear(&g.items)
						}
						for eh in elems { append(&g.items, Grouped_Slot{handle = eh, base_val = tape.NO_NODE}) or_return }
						continue
					}
				}
				if g.items.allocator.procedure == nil {
					items, items_err := make([dynamic]Grouped_Slot, 0, 1, alloc)
					if items_err != nil { return items_err }
					g.items = items
				}
				append(&g.items, Grouped_Slot{handle = m.handle, base_val = m.base_val}) or_return
			}
			// Keep cursor key values alive until `kept` and `result_keys` are done borrowing their text.
			held_keys, hk_err := make([dynamic]Value, 0, len(eff), alloc)
			if hk_err != nil { return hk_err }
			defer {
				for v in held_keys { release(h, v) }
				delete(held_keys)
			}
			kept, kept_err := make(map[string]bool, len(eff_groups), alloc)
			if kept_err != nil { return kept_err }
			defer delete(kept)
			result_keys, rk_err := make([dynamic]string, 0, len(eff), alloc)
			if rk_err != nil { return rk_err }
			defer delete(result_keys)
			// Collect target entries first so removed keys and added keys can be matched for in-place renames.
			New_Entry :: struct { key: string, val: Value }
			new_entries, ne_err := make([dynamic]New_Entry, 0, len(eff), alloc)
			if ne_err != nil { return ne_err }
			defer {
				for ne in new_entries {
					if ne.val.kind != .Absent { release(h, ne.val) }
				}
				delete(new_entries)
			}
			vc, vs := cursor_open(h, cur.val)
			if vs != .Ok { return runtime.Allocator_Error.Out_Of_Memory }
			defer cursor_close(&vc)
			for {
				kv, xv, more, ns := cursor_next(h, &vc)
				if ns != .Ok { return runtime.Allocator_Error.Out_Of_Memory }
				if !more { break }
				if _, aerr := append(&held_keys, kv); aerr != nil {
					release(h, kv)
					release(h, xv)
					return aerr
				}
				kname := text_of(kv)
				if _, aerr := append(&result_keys, kname); aerr != nil {
					release(h, xv)
					return aerr
				}
				if _, aerr := append(&new_entries, New_Entry{key = kname, val = xv}); aerr != nil {
					release(h, xv)
					return aerr
				}
				if kname in eff_groups {
					_, kept_ptr, _, kept_merr := map_entry(&kept, kname)
					if kept_merr != nil { return kept_merr }
					kept_ptr^ = true
				}
			}

			// Index removed single-item keys by provenance (`base_val` / `handle`) and slot position
			// so key renames (`with_entries(...)`) use `edit.rename_member` in place, keeping comments,
			// attributes, anchors, and sibling order.
			rem_by_base: map[tape.Node_Index]string
			rem_by_handle: map[u32]string
			defer {
				delete(rem_by_base)
				delete(rem_by_handle)
			}
			has_removed := len(kept) < len(eff_groups)
			if has_removed {
				rem_n := len(eff_groups) - len(kept)
				rb_err, rh_err: runtime.Allocator_Error
				rem_by_base, rb_err = make(map[tape.Node_Index]string, rem_n, alloc)
				if rb_err != nil { return rb_err }
				rem_by_handle, rh_err = make(map[u32]string, rem_n, alloc)
				if rh_err != nil { return rh_err }
				for bk, g in eff_groups {
					if kept[bk] || g.array_h != edit.NO_HANDLE || len(g.items) != 1 { continue }
					info := g.items[0]
					if info.base_val != tape.NO_NODE {
						if _, ok := rem_by_base[info.base_val]; !ok {
							if _, merr2 := map_insert(&rem_by_base, info.base_val, bk); merr2 != nil { return merr2 }
						}
					}
					if info.handle != edit.NO_HANDLE {
						if _, ok := rem_by_handle[info.handle.idx]; !ok {
							if _, merr2 := map_insert(&rem_by_handle, info.handle.idx, bk); merr2 != nil { return merr2 }
						}
					}
				}
			}
			// Pass 1: reconcile kept keys and provenance-matched renames only.
			// Never match a deleted key to a newly inserted key purely by slot position,
			// which would transfer the deleted member's comments/attributes onto the newcomer.
			rename_from, rf_err := make([]string, len(new_entries), alloc)
			if rf_err != nil { return rf_err }
			defer delete(rename_from, alloc)
			if has_removed {
				for ne, ni in new_entries {
					if ne.key in eff_groups { continue }
					h_idx, b_node := value_provenance(ov, ne.val)
					matched := ""
					if h_idx != 0 {
						if bk, ok := rem_by_handle[h_idx]; ok && !kept[bk] { matched = bk }
					}
					if matched == "" && b_node != tape.NO_NODE {
						if bk, ok := rem_by_base[b_node]; ok && !kept[bk] { matched = bk }
					}
					if matched != "" {
						rename_from[ni] = matched
						_, kept_ptr, _, kept_merr := map_entry(&kept, matched)
						if kept_merr != nil { return kept_merr }
						kept_ptr^ = true
					}
				}
			}

			for &ne, ni in new_entries {
				xv := ne.val
				ne.val = ABSENT
				defer release(h, xv)
				if g, exists := eff_groups[ne.key]; exists {
					infos := g.items[:]
					if grouped && (g.array_h != edit.NO_HANDLE || len(infos) > 1 || (type_of(xv) == .Array && len(infos) == 1 && edit.node_kind(ov, infos[0].handle) != .Array)) {
						reconcile_grouped_slots(h, ov, cur.target, ne.key, xv, infos, g.has_base, g.first_base_idx, g.array_h, alloc, &stack) or_return
						continue
					}
					_ = reconcile_push_child(h, ov, &stack, cur.target, infos[0].handle, infos[0].base_val, retain(xv), key = ne.key) or_return
				} else if old_k := rename_from[ni]; old_k != "" {
					info := eff_groups[old_k].items[0]
					edit.rename_member(ov, cur.target, old_k, ne.key) or_return
					_ = reconcile_push_child(h, ov, &stack, cur.target, info.handle, info.base_val, retain(xv), key = ne.key) or_return
				} else {
					ch := edit.set_member(ov, cur.target, ne.key, edit.val_null()) or_return
					write_value_to_handle(h, ov, ch, xv) or_return
				}
			}
			for bk in eff_groups {
				if !kept[bk] {
					edit.del_member(ov, cur.target, bk) or_return
				}
			}
			reorder_members_to(ov, cur.target, result_keys[:], alloc) or_return
			continue
		}
		if cur_kind == .Array && val_type == .Array {
			reconcile_array(h, ov, &stack, cur.target, cur.val, alloc) or_return
			continue
		}
		write_value_to_handle(h, ov, cur.target, cur.val) or_return
	}
	return nil
}

// Puts the members of `target` in the order of `keys`, when they hold the same distinct keys.
@(private = "file")
base_child_count :: #force_inline proc "contextless" (ov: ^edit.Overlay, n: ^edit.Edit_Node) -> int {
	if bc := edit.node_base_container(n); bc != tape.NO_NODE && uint(bc) < uint(len(ov.base.nodes)) {
		return max(0, tape.child_count(ov.base, bc, ov.base.nodes[bc]))
	}
	return 0
}

@(private = "file")
effective_slot_id :: #force_inline proc "contextless" (n_base: int, is_inserted: bool, insert_idx, base_idx: int) -> u32 {
	return u32(n_base + insert_idx if is_inserted else base_idx)
}

@(private = "file")
reorder_members_to :: proc(ov: ^edit.Overlay, target: edit.Handle, keys: []string, alloc: runtime.Allocator) -> edit.Error {
	eff, owned_keys, merr := edit.effective_members(ov, target, alloc)
	if merr != nil { return merr }
	defer edit.destroy_effective_members(eff, owned_keys, alloc)
	if len(eff) != len(keys) { return nil }
	n, _ := edit.get_node(ov, target)
	n_base := base_child_count(ov, n)
	slot_of, so_err := make(map[string]u32, len(eff), alloc)
	if so_err != nil { return so_err }
	defer delete(slot_of)
	for m in eff {
		if m.key in slot_of { return nil }
		_, slot_ptr, _, me_err := map_entry(&slot_of, m.key)
		if me_err != nil { return me_err }
		slot_ptr^ = effective_slot_id(n_base, m.is_inserted, m.insert_idx, m.base_idx)
	}
	order, ord_err := make([]u32, len(keys), alloc)
	if ord_err != nil { return ord_err }
	defer delete(order, alloc)
	moved := false
	for k, i in keys {
		slot, found := slot_of[k]
		if !found { return nil }
		order[i] = slot
		moved ||= k != eff[i].key
	}
	if moved { return edit.reorder(ov, target, order) }
	return nil
}

// Extracts provenance keys for matching a query value back to a base node or handle of `ov`.
@(private)
value_provenance :: proc "contextless" (ov: ^edit.Overlay, xv: Value) -> (handle_idx: u32, base_node: tape.Node_Index) {
	base_node = tape.NO_NODE
	if xv.kind == .Overlay {
		if ob, _, en, ok := resolve_overlay(xv); ok {
			bn := edit.node_base_container(en)
			if bn == tape.NO_NODE {
				bn = en.base_ref if en.base_ref != tape.NO_NODE else en.base
			}
			if ob.ov == ov {
				handle_idx = xv.n
				base_node = bn
			} else if ob.ov.base == ov.base {
				base_node = bn
			}
		}
		return
	}
	if d, at, from_doc := value_doc_origin(xv, allow_synthetic = true); from_doc && d != nil && &d.doc == ov.base {
		base_node = at
	}
	return
}

// Reconciles array `val` onto `target` by matching unchanged elements via provenance (LCS/LIS)
// before falling back to positional updates, so deletions/insertions preserve neighbor comments.
@(private = "file")
reconcile_array :: proc(h: ^Heap, ov: ^edit.Overlay, stack: ^[dynamic]Reconcile_Pair, target: edit.Handle, val: Value, alloc: runtime.Allocator) -> edit.Error {
	eff := edit.effective_elements(ov, target, alloc) or_return
	defer delete(eff, alloc)
	old_len := len(eff)
	new_len := length_of(h, val)

	if new_len == 0 {
		for i := old_len - 1; i >= 0; i -= 1 {
			edit.del_element(ov, target, i) or_return
		}
		return nil
	}
	if old_len == 0 {
		for j in 0 ..< new_len {
			xv, xs := element(h, val, j)
			if xs != .Ok { return runtime.Allocator_Error.Out_Of_Memory }
			defer release(h, xv)
			ch := edit.insert_element(ov, target, -1, edit.val_null()) or_return
			write_value_to_handle(h, ov, ch, xv) or_return
		}
		return nil
	}

	new_vals, nv_err := make([]Value, new_len, alloc)
	if nv_err != nil { return nv_err }
	defer {
		for v in new_vals {
			if v.kind != .Absent { release(h, v) }
		}
		delete(new_vals, alloc)
	}
	for j in 0 ..< new_len {
		xv, xs := element(h, val, j)
		if xs != .Ok { return runtime.Allocator_Error.Out_Of_Memory }
		new_vals[j] = xv
	}

	match_old, mo_err := make([]int, new_len, alloc)
	if mo_err != nil { return mo_err }
	defer delete(match_old, alloc)
	used_old, uo_err := make([]bool, old_len, alloc)
	if uo_err != nil { return uo_err }
	defer delete(used_old, alloc)

	use_maps := old_len > 32
	handle_map_eff: map[u32]int
	base_map_eff: map[tape.Node_Index]int
	defer {
		delete(handle_map_eff)
		delete(base_map_eff)
	}
	if use_maps {
		hm_err: runtime.Allocator_Error
		bm_err: runtime.Allocator_Error
		handle_map_eff, hm_err = make(map[u32]int, old_len, alloc)
		if hm_err != nil { return hm_err }
		base_map_eff, bm_err = make(map[tape.Node_Index]int, old_len, alloc)
		if bm_err != nil { return bm_err }
		for e, i in eff {
			if e.handle != edit.NO_HANDLE {
				if _, ok := handle_map_eff[e.handle.idx]; !ok {
					if _, merr := map_insert(&handle_map_eff, e.handle.idx, i); merr != nil { return merr }
				}
			}
			if e.base != tape.NO_NODE {
				if _, ok := base_map_eff[e.base]; !ok {
					if _, merr := map_insert(&base_map_eff, e.base, i); merr != nil { return merr }
				}
			}
		}
	}

	matched_count := 0
	for j in 0 ..< new_len {
		h_idx, b_node := value_provenance(ov, new_vals[j])
		found := -1
		if h_idx != 0 || b_node != tape.NO_NODE {
			if use_maps {
				if h_idx != 0 {
					if oi, ok := handle_map_eff[h_idx]; ok && !used_old[oi] { found = oi }
				}
				if found < 0 && b_node != tape.NO_NODE {
					if oi, ok := base_map_eff[b_node]; ok && !used_old[oi] { found = oi }
				}
			} else {
				if h_idx != 0 {
					for e, i in eff {
						if !used_old[i] && e.handle != edit.NO_HANDLE && e.handle.idx == h_idx {
							found = i
							break
						}
					}
				}
				if found < 0 && b_node != tape.NO_NODE {
					for e, i in eff {
						if !used_old[i] && e.base == b_node {
							found = i
							break
						}
					}
				}
			}
		}
		match_old[j] = found
		if found >= 0 {
			used_old[found] = true
			matched_count += 1
		}
	}

	// Pure permutation of all existing elements: reconcile any per-element edits and emit a reorder.
	if new_len == old_len && matched_count == old_len {
		moved := false
		arr_materialized := false
		for j in 0 ..< new_len {
			oi := match_old[j]
			if oi != j { moved = true }
			xv := new_vals[j]
			new_vals[j] = ABSENT
			mat := reconcile_push_child(h, ov, stack, target, eff[oi].handle, eff[oi].base, xv, elem_idx = oi, is_member = false) or_return
			arr_materialized ||= mat
		}
		if moved {
			cur_eff := eff
			eff_refetched: []edit.Effective_Element
			defer if len(eff_refetched) > 0 { delete(eff_refetched, alloc) }
			if arr_materialized {
				eff_refetched = edit.effective_elements(ov, target, alloc) or_return
				cur_eff = eff_refetched
			}
			n, _ := edit.get_node(ov, target)
			n_base := base_child_count(ov, n)
			order, ord_err := make([]u32, new_len, alloc)
			if ord_err != nil { return ord_err }
			defer delete(order, alloc)
			for j in 0 ..< new_len {
				e := cur_eff[match_old[j]]
				order[j] = effective_slot_id(n_base, e.is_inserted, e.insert_idx, e.base_idx)
			}
			edit.reorder(ov, target, order) or_return
		}
		return nil
	}

	// Compute LIS of matched old indices (O(n log n) patience sort) to keep maximal in-order anchors untouched.
	Anchor :: struct { old_i, new_j: int }
	anchors: [dynamic]Anchor
	anchors.allocator = alloc
	defer delete(anchors)

	if matched_count > 0 {
		tails, t_err := make([dynamic]int, 0, matched_count, alloc)
		if t_err != nil { return t_err }
		defer delete(tails)
		prev_j, p_err := make([]int, new_len, alloc)
		if p_err != nil { return p_err }
		defer delete(prev_j, alloc)
		for j in 0 ..< new_len {
			prev_j[j] = -1
			oi := match_old[j]
			if oi < 0 { continue }
			lo, hi := 0, len(tails)
			for lo < hi {
				mid := lo + (hi - lo) / 2
				if match_old[tails[mid]] < oi {
					lo = mid + 1
				} else {
					hi = mid
				}
			}
			if lo > 0 { prev_j[j] = tails[lo - 1] }
			if lo == len(tails) {
				append(&tails, j) or_return
			} else {
				tails[lo] = j
			}
		}
		lis_len := len(tails)
		if lis_len > 0 {
			resize(&anchors, lis_len) or_return
			cur_j := tails[lis_len - 1]
			for k := lis_len - 1; k >= 0; k -= 1 {
				anchors[k] = Anchor{old_i = match_old[cur_j], new_j = cur_j}
				cur_j = prev_j[cur_j]
			}
		}
	}

	del_old, do_err := make([]bool, old_len, alloc)
	if do_err != nil { return do_err }
	defer delete(del_old, alloc)
	ins_new, in_err := make([]bool, new_len, alloc)
	if in_err != nil { return in_err }
	defer delete(ins_new, alloc)
	ins_anchor_old, ia_err := make([]int, new_len, alloc)
	if ia_err != nil { return ia_err }
	defer delete(ins_anchor_old, alloc)

	arr_materialized := false
	prev_old, prev_new := -1, -1
	for a_idx in 0 ..= len(anchors) {
		next_old := anchors[a_idx].old_i if a_idx < len(anchors) else old_len
		next_new := anchors[a_idx].new_j if a_idx < len(anchors) else new_len

		old_gap := next_old - prev_old - 1
		new_gap := next_new - prev_new - 1
		pair_n := min(old_gap, new_gap)
		for k in 0 ..< pair_n {
			oi := prev_old + 1 + k
			nj := prev_new + 1 + k
			xv := new_vals[nj]
			new_vals[nj] = ABSENT
			mat := reconcile_push_child(h, ov, stack, target, eff[oi].handle, eff[oi].base, xv, elem_idx = oi, is_member = false) or_return
			arr_materialized ||= mat
		}
		for k in pair_n ..< old_gap {
			del_old[prev_old + 1 + k] = true
		}
		for k in pair_n ..< new_gap {
			nj := prev_new + 1 + k
			ins_new[nj] = true
			ins_anchor_old[nj] = next_old
		}
		if a_idx < len(anchors) {
			xv := new_vals[next_new]
			new_vals[next_new] = ABSENT
			mat := reconcile_push_child(h, ov, stack, target, eff[next_old].handle, eff[next_old].base, xv, elem_idx = next_old, is_member = false) or_return
			arr_materialized ||= mat
		}
		prev_old, prev_new = next_old, next_new
	}

	for i := old_len - 1; i >= 0; i -= 1 {
		if del_old[i] {
			edit.del_element(ov, target, i) or_return
		}
	}

	has_ins := false
	for f in ins_new {
		if f { has_ins = true; break }
	}
	if !has_ins { return nil }

	use_eff_idx := false
	if tn, tok := edit.get_node(ov, target); tok {
		if (tn.state == .Replaced && tn.val.kind == .Array) || (tn.delta != nil && len(tn.delta.order) > 0) {
			use_eff_idx = true
		} else {
			has_prior_ins := arr_materialized
			if !has_prior_ins {
				for e, i in eff {
					if !del_old[i] && e.is_inserted {
						has_prior_ins = true
						break
					}
				}
			}
			if has_prior_ins {
				// Materialize surviving slot order so subsequent inserts address exact effective indices.
				surv := edit.effective_elements(ov, target, alloc) or_return
				defer delete(surv, alloc)
				n_base := base_child_count(ov, tn)
				cur_order, co_err := make([]u32, len(surv), alloc)
				if co_err != nil { return co_err }
				defer delete(cur_order, alloc)
				for se, si in surv {
					cur_order[si] = effective_slot_id(n_base, se.is_inserted, se.insert_idx, se.base_idx)
				}
				edit.reorder(ov, target, cur_order) or_return
				use_eff_idx = true
			}
		}
	}

	for j in 0 ..< new_len {
		if !ins_new[j] { continue }
		ins_at := j
		if !use_eff_idx {
			ao := ins_anchor_old[j]
			ins_at = eff[ao].base_idx if ao < old_len else -1
		}
		ch := edit.insert_element(ov, target, ins_at, edit.val_null()) or_return
		write_value_to_handle(h, ov, ch, new_vals[j]) or_return
	}
	return nil
}
