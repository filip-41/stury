package query

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Reconciles an evaluated value back onto an `edit.Overlay`, preserving provenance and member order.

@(require_results)
reconcile_overlay :: proc(h: ^Heap, ov: ^edit.Overlay, result: Value) -> edit.Error {
	if ov == nil || ov.base == nil { return edit.refuse(.No_Document, "reconcile_overlay requires a built overlay") }
	if ov.unlinked_parents { edit.ensure_linked(ov) or_return }
	return reconcile_node(h, ov, edit.ensure_root(ov) or_return, tape.ROOT, result)
}

@(private)
is_same_provenance :: proc "contextless" (ov: ^edit.Overlay, xv: Value, target_h: edit.Handle, base_node: tape.Node_Index) -> bool {
	if xv.kind == .Node && base_node != tape.NO_NODE && &(^Doc_Block)(xv.p).doc == ov.base && tape.Node_Index(xv.n) == base_node {
		return !edit.base_subtree_has_edits(ov, base_node)
	}
	if (xv.kind == .String || xv.kind == .Bytes) && xv.held && base_node != tape.NO_NODE {
		sb := (^Str_Block)(block_of(xv))
		if sb != nil && sb.flags & BLOCK_HAS_DOC != 0 {
			if d := str_doc_slot(sb)^; d != nil && &d.doc == ov.base && tape.Node_Index(sb.node) == base_node {
				return !edit.base_subtree_has_edits(ov, base_node)
			}
		}
	}
	if xv.kind == .Overlay {
		if ob, _, en, ok := resolve_overlay(xv); ok && ob.ov == ov {
			if target_h != edit.NO_HANDLE && xv.n == target_h.idx { return true }
			if target_h != edit.NO_HANDLE {
				if tn, tok := edit.get_node(ov, target_h); tok && (tn.state != .Ancestor || tn.has_edits || len(tn.facts) > 0) {
					return false
				}
			}
			if base_node != tape.NO_NODE && en.base == base_node && en.state == .Ancestor && !en.has_edits && len(en.facts) == 0 {
				return !edit.base_subtree_has_edits(ov, base_node)
			}
		}
	}
	return false
}

@(private = "file")
Reconcile_Pair :: struct {
	target:    edit.Handle,
	base_node: tape.Node_Index,
	val:       Value,
}

@(private = "file")
reconcile_push_child :: proc(h: ^Heap, ov: ^edit.Overlay, stack: ^[dynamic]Reconcile_Pair, parent_h, ch: edit.Handle, base_node: tape.Node_Index, ev: Value) -> edit.Error {
	if is_same_provenance(ov, ev, ch, base_node) {
		release(h, ev)
		return nil
	}
	target := ch
	if target == edit.NO_HANDLE {
		herr: edit.Error
		if target, herr = edit.handle_for_base(ov, base_node, parent_h); herr != nil {
			release(h, ev)
			return herr
		}
	}
	if _, aerr := append(stack, Reconcile_Pair{target = target, base_node = base_node, val = ev}); aerr != nil {
		release(h, ev)
		return aerr
	}
	return nil
}

@(private = "file")
reconcile_node :: proc(h: ^Heap, ov: ^edit.Overlay, target: edit.Handle, base_node: tape.Node_Index, val: Value) -> edit.Error {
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
			Eff_Info :: struct { handle: edit.Handle, base_val: tape.Node_Index }
			Eff_Group :: struct { array_h: edit.Handle, has_base: bool, first_base_idx: int, items: [dynamic]Eff_Info }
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
							items, items_err := make([dynamic]Eff_Info, 0, len(elems), alloc)
							if items_err != nil { return items_err }
							g.items = items
						} else {
							clear(&g.items)
						}
						for eh in elems { append(&g.items, Eff_Info{handle = eh, base_val = tape.NO_NODE}) or_return }
						continue
					}
				}
				if g.items.allocator.procedure == nil {
					items, items_err := make([dynamic]Eff_Info, 0, 1, alloc)
					if items_err != nil { return items_err }
					g.items = items
				}
				append(&g.items, Eff_Info{handle = m.handle, base_val = m.base_val}) or_return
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
			vc, vs := cursor_open(h, cur.val)
			if vs != .Ok { return runtime.Allocator_Error.Out_Of_Memory }
			defer cursor_close(&vc)
			for {
				kv, xv, more, ns := cursor_next(h, &vc)
				if ns != .Ok { return runtime.Allocator_Error.Out_Of_Memory }
				if !more { break }
				defer release(h, xv)
				if _, aerr := append(&held_keys, kv); aerr != nil {
					release(h, kv)
					return aerr
				}
				kname := text_of(kv)
				append(&result_keys, kname) or_return
				if g, exists := eff_groups[kname]; exists {
					infos := g.items[:]
					_, kept_ptr, _, kept_merr := map_entry(&kept, kname)
					if kept_merr != nil { return kept_merr }
					kept_ptr^ = true
					if grouped && (g.array_h != edit.NO_HANDLE || len(infos) > 1 || (type_of(xv) == .Array && len(infos) == 1 && edit.node_kind(ov, infos[0].handle) != .Array)) {
						new_arr := type_of(xv) == .Array
						if !new_arr && (g.array_h != edit.NO_HANDLE || len(infos) > 1) {
							collapse_grouped_xml_member(h, ov, cur.target, kname, g.first_base_idx, g.has_base, g.array_h, xv) or_return
							continue
						}
						if new_n := length_of(h, xv) if new_arr else 1; new_n == len(infos) {
							for i in 0 ..< new_n {
								ev: Value
								if new_arr {
									es: Status
									if ev, es = element(h, xv, i); es != .Ok { return runtime.Allocator_Error.Out_Of_Memory }
								} else {
									ev = retain(xv)
								}
								reconcile_push_child(h, ov, &stack, cur.target, infos[i].handle, infos[i].base_val, ev) or_return
							}
							continue
						}
						ch := g.array_h if g.array_h != edit.NO_HANDLE else infos[0].handle
						if ch == edit.NO_HANDLE && infos[0].base_val != tape.NO_NODE {
							ch = edit.handle_for_base(ov, infos[0].base_val, cur.target) or_return
						}
						write_value_to_handle(h, ov, ch, xv) or_return
						continue
					}
					reconcile_push_child(h, ov, &stack, cur.target, infos[0].handle, infos[0].base_val, retain(xv)) or_return
				} else {
					ch := edit.set_member(ov, cur.target, kname, edit.val_null()) or_return
					write_value_to_handle(h, ov, ch, xv) or_return
				}
			}
			for bk in eff_groups {
				if !kept[bk] { edit.del_member(ov, cur.target, bk) or_return }
			}
			if !grouped { reorder_members_to(ov, cur.target, result_keys[:], alloc) or_return }
			continue
		}
		if cur_kind == .Array && val_type == .Array {
			eff := edit.effective_elements(ov, cur.target, alloc) or_return
			defer delete(eff, alloc)
			new_len := length_of(h, cur.val)
			for i in 0 ..< min(len(eff), new_len) {
				xv, xs := element(h, cur.val, i)
				if xs != .Ok { return runtime.Allocator_Error.Out_Of_Memory }
				reconcile_push_child(h, ov, &stack, cur.target, eff[i].handle, eff[i].base, xv) or_return
			}
			for i := len(eff) - 1; i >= new_len; i -= 1 { edit.del_element(ov, cur.target, i) or_return }
			for i in len(eff) ..< new_len {
				xv, xs := element(h, cur.val, i)
				if xs != .Ok { return runtime.Allocator_Error.Out_Of_Memory }
				defer release(h, xv)
				ch := edit.insert_element(ov, cur.target, -1, edit.val_null()) or_return
				write_value_to_handle(h, ov, ch, xv) or_return
			}
			continue
		}
		write_value_to_handle(h, ov, cur.target, cur.val) or_return
	}
	return nil
}

// Puts the members of `target` in the order of `keys`, when they hold the same distinct keys.
@(private = "file")
reorder_members_to :: proc(ov: ^edit.Overlay, target: edit.Handle, keys: []string, alloc: runtime.Allocator) -> edit.Error {
	eff, owned_keys, merr := edit.effective_members(ov, target, alloc)
	if merr != nil { return merr }
	defer edit.destroy_effective_members(eff, owned_keys, alloc)
	if len(eff) != len(keys) { return nil }
	n, _ := edit.get_node(ov, target)
	n_base := 0
	if bc := edit.node_base_container(n); bc != tape.NO_NODE && uint(bc) < uint(len(ov.base.nodes)) {
		n_base = max(0, tape.child_count(ov.base, bc, ov.base.nodes[bc]))
	}
	slot_of, so_err := make(map[string]u32, len(eff), alloc)
	if so_err != nil { return so_err }
	defer delete(slot_of)
	for m in eff {
		if m.key in slot_of { return nil }
		_, slot_ptr, _, me_err := map_entry(&slot_of, m.key)
		if me_err != nil { return me_err }
		slot_ptr^ = u32(n_base + m.insert_idx if m.is_inserted else m.base_idx)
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
