package edit

import "base:runtime"
import "core:slice"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"

// Overlay container mutations (`set_member`, `insert_member`, `del_member`, `rename_member`,
// `set_element`, `insert_element`, `del_element`, `reorder`, `reorder_effective_slots`, `apply_container_plan`).

@(private = "file")
base_child_count :: proc "contextless" (ov: ^Overlay, n: ^Edit_Node) -> int {
	bc := node_base_container(n)
	if bc == tape.NO_NODE || uint(bc) >= uint(len(ov.base.nodes)) {
		return 0
	}
	return max(0, tape.child_count(ov.base, bc, ov.base.nodes[bc]))
}

@(private = "file")
enter_container_delta :: proc(ov: ^Overlay, n: ^Edit_Node) -> (^Container_Delta, runtime.Allocator_Error) {
	if n.state == .Replaced && n.val.kind == .Base_Ref {
		n.base_ref, n.val = n.val.base_ref, {}
	}
	n.state, ov.has_structural = .Container_Delta, true
	return ensure_delta(ov, n)
}

@(private = "file")
require_container :: proc "contextless" (ov: ^Overlay, h: Handle, want: tape.Kind, msg: string) -> (^Edit_Node, Error) {
	n, ok := get_node(ov, h)
	if !ok {
		return nil, refuse(.Bad_Handle, "invalid overlay handle")
	}
	k := node_kind_of(ov, n)
	if (want == .End && k != .Array && k != .Object) || (want != .End && k != want) {
		return nil, refuse(.Wrong_Container, msg, n.base)
	}
	return n, nil
}

@(private = "file")
new_child_node :: proc(ov: ^Overlay, parent: Handle, val: Edit_Value) -> (res: Handle, err: Error) {
	ch := new_node(ov, val) or_return
	if cn, cok := get_node(ov, ch); cok {
		cn.parent = parent
	}
	return ch, nil
}

@(private = "file")
find_base_member_idx :: proc(ov: ^Overlay, base_obj: tape.Node_Index, orig_key: string) -> (idx: int, val_node: tape.Node_Index, found: bool, err: runtime.Allocator_Error) {
	idx, val_node = -1, tape.NO_NODE
	if base_obj == tape.NO_NODE {
		return -1, tape.NO_NODE, false, nil
	}
	c, p, cerr := tape.children(base_reader(ov), base_obj, ov.allocator)
	if cerr != nil {
		return -1, tape.NO_NODE, false, cerr
	}
	if p != .Found {
		return -1, tape.NO_NODE, false, nil
	}
	defer tape.destroy_children(&c)
	for i := 0; ; i += 1 {
		kn, vn, np := tape.next_child(base_reader(ov), &c)
		if np != .Found {
			break
		}
		tk := decode_child_key_tmp(ov.base, kn, c, ov.allocator) or_return
		match := tk.text == orig_key
		free_tmp_text(tk, ov.allocator)
		if match {
			idx, val_node, found = i, vn, true
		}
	}
	return idx, val_node, found, nil
}

// Removes all base indices matching `orig_key` from `d.order` (needed when base has duplicate keys).
@(private = "file")
remove_base_key_from_order :: proc(ov: ^Overlay, base_obj: tape.Node_Index, d: ^Container_Delta, orig_key: string) -> runtime.Allocator_Error {
	if len(d.order) == 0 || base_obj == tape.NO_NODE {
		return nil
	}
	c, p, cerr := tape.children(base_reader(ov), base_obj, ov.allocator)
	if cerr != nil {
		return cerr
	}
	if p != .Found {
		return nil
	}
	defer tape.destroy_children(&c)
	for i := 0; ; i += 1 {
		kn, _, np := tape.next_child(base_reader(ov), &c)
		if np != .Found {
			break
		}
		tk := decode_child_key_tmp(ov.base, kn, c, ov.allocator) or_return
		match := tk.text == orig_key
		free_tmp_text(tk, ov.allocator)
		if match {
			order_on_delete(d, u32(i), false)
		}
	}
	return nil
}

@(private)
find_ins_member :: proc "contextless" (d: ^Container_Delta, key: string) -> int {
	for ins, i in d.inserted_members {
		if ins.key == key {
			return i
		}
	}
	return -1
}

@(private)
find_rename :: proc "contextless" (d: ^Container_Delta, key: string, by_new: bool) -> int {
	for r, i in d.renamed_members {
		if (r.new_key if by_new else r.old_key) == key {
			return i
		}
	}
	return -1
}

@(private = "file")
order_on_insert :: proc(d: ^Container_Delta, slot: u32, at: int) -> runtime.Allocator_Error {
	if len(d.order) == 0 {
		return nil
	}
	pos := len(d.order) if at < 0 || at > len(d.order) else at
	_, err := inject_at(&d.order, pos, slot)
	return err
}

@(private = "file")
order_on_delete :: proc(d: ^Container_Delta, slot: u32, is_inserted: bool) {
	if len(d.order) == 0 {
		return
	}
	w := 0
	for v in d.order {
		if v == slot {
			continue
		}
		d.order[w] = v - 1 if (is_inserted && v > slot) else v
		w += 1
	}
	resize(&d.order, w)
}

@(private = "file")
delete_renamed_to_base :: proc(ov: ^Overlay, base_obj: tape.Node_Index, d: ^Container_Delta, ri: int) -> (bidx: int, err: runtime.Allocator_Error) {
	r := d.renamed_members[ri]
	orig, bi := r.old_key, r.base_idx
	if aerr := ov_append(ov, &d.deleted_keys, orig); aerr != nil {
		return -1, aerr
	}
	delete(r.new_key, ov.allocator)
	ordered_remove(&d.renamed_members, ri)
	if len(d.order) > 0 {
		if rerr := remove_base_key_from_order(ov, base_obj, d, orig); rerr != nil {
			if bi >= 0 {
				order_on_delete(d, u32(bi), false)
			}
			return bi, rerr
		}
	}
	return bi, nil
}

@(private = "file")
set_base_child :: proc(ov: ^Overlay, parent: Handle, child_base: tape.Node_Index, val: Edit_Value) -> (res: Handle, err: Error) {
	ch := handle_for_base(ov, child_base, parent) or_return
	set(ov, ch, val) or_return
	return ch, nil
}

set_member :: proc(ov: ^Overlay, obj: Handle, key: string, val: Edit_Value) -> (res: Handle, err: Error) {
	n := require_container(ov, obj, .Object, "set_member requires an object") or_return
	if n.state == .Replaced && n.val.kind == .Object {
		for &m in n.members {
			if m.key == key {
				set(ov, m.value, val) or_return
				return m.value, nil
			}
		}
		return insert_member(ov, obj, -1, key, val)
	}
	base_obj, live_base := node_base_container(n), is_live_base_node(n)
	if d := n.delta; d != nil {
		if ii := find_ins_member(d, key); ii >= 0 {
			set(ov, d.inserted_members[ii].value, val) or_return
			return d.inserted_members[ii].value, nil
		}
		if ri := find_rename(d, key, true); ri >= 0 {
			if live_base {
				if cb, p := tape.member(base_reader(ov), base_obj, d.renamed_members[ri].old_key); p == .Found {
					return set_base_child(ov, obj, cb, val)
				}
			} else {
				bidx := delete_renamed_to_base(ov, base_obj, d, ri) or_return
				return insert_member(ov, obj, bidx if len(d.order) == 0 else -1, key, val)
			}
		}
		for dk, di in d.deleted_keys {
			if dk != key {
				continue
			}
			bidx, child_base, found_base := find_base_member_idx(ov, base_obj, key) or_return
			if live_base && found_base {
				if bidx >= 0 {
					order_on_insert(d, u32(bidx), -1) or_return
				}
				ch, cerr := set_base_child(ov, obj, child_base, val)
				if cerr != nil {
					if bidx >= 0 {
						order_on_delete(d, u32(bidx), false)
					}
					return NO_HANDLE, cerr
				}
				delete(dk, ov.allocator)
				ordered_remove(&d.deleted_keys, di)
				return ch, nil
			}
			if found_base {
				// Non-live `.Base_Ref` object: keep `key` in `deleted_keys` so the base entry stays suppressed.
				return insert_member(ov, obj, bidx if len(d.order) == 0 else -1, key, val)
			}
			delete(dk, ov.allocator)
			ordered_remove(&d.deleted_keys, di)
			break
		}
		if find_rename(d, key, false) >= 0 {
			return insert_member(ov, obj, -1, key, val)
		}
	}
	if base_obj != tape.NO_NODE && live_base {
		if cb, p := tape.member(base_reader(ov), base_obj, key); p == .Found {
			return set_base_child(ov, obj, cb, val)
		}
	} else if base_obj != tape.NO_NODE {
		if bidx, _, exists := find_base_member_idx(ov, base_obj, key) or_return; exists {
			del_member(ov, obj, key) or_return
			n_cur, _ := get_node(ov, obj)
			return insert_member(ov, obj, bidx if (n_cur.delta == nil || len(n_cur.delta.order) == 0) else -1, key, val)
		}
	}
	return insert_member(ov, obj, -1, key, val)
}

insert_member :: proc(ov: ^Overlay, obj: Handle, at: int, key: string, val: Edit_Value) -> (res: Handle, err: Error) {
	require_container(ov, obj, .Object, "insert_member requires an object") or_return
	ch := new_child_node(ov, obj, val) or_return
	defer if err != nil {
		discard_node(ov, ch)
	}
	n, _ := get_node(ov, obj)
	if n.state == .Replaced && n.val.kind == .Object {
		k := clone_str(ov, key) or_return
		if ierr := ov_inject_at(ov, &n.members, at, Object_Entry{k, ch}); ierr != nil {
			delete(k, ov.allocator)
			return NO_HANDLE, ierr
		}
		mark_edited(ov, obj)
		return ch, nil
	}
	d := enter_container_delta(ov, n) or_return
	ins_idx := len(d.inserted_members)
	ov_append_member_ins(ov, &d.inserted_members, at, key, ch) or_return
	if oerr := order_on_insert(d, u32(base_child_count(ov, n) + ins_idx), at); oerr != nil {
		popped := pop(&d.inserted_members)
		delete(popped.key, ov.allocator)
		return NO_HANDLE, oerr
	}
	mark_edited(ov, obj)
	return ch, nil
}

del_member :: proc(ov: ^Overlay, obj: Handle, key: string) -> Error {
	n := require_container(ov, obj, .Object, "del_member requires an object") or_return
	if n.state == .Replaced && n.val.kind == .Object {
		for m, i in n.members {
			if m.key == key {
				delete(m.key, ov.allocator)
				ordered_remove(&n.members, i)
				mark_edited(ov, obj)
				return nil
			}
		}
		return nil
	}
	base_obj := node_base_container(n)
	if d := n.delta; d != nil {
		if ii := find_ins_member(d, key); ii >= 0 {
			delete(d.inserted_members[ii].key, ov.allocator)
			ordered_remove(&d.inserted_members, ii)
			if base_obj != tape.NO_NODE {
				order_on_delete(d, u32(base_child_count(ov, n) + ii), true)
			}
			mark_edited(ov, obj)
			return nil
		}
		if ri := find_rename(d, key, true); ri >= 0 {
			delete_renamed_to_base(ov, base_obj, d, ri) or_return
			mark_edited(ov, obj)
			return nil
		}
		if find_rename(d, key, false) >= 0 || slice.contains(d.deleted_keys[:], key) {
			return nil
		}
	}
	bidx, _, found := find_base_member_idx(ov, base_obj, key) or_return
	if !found {
		return nil
	}
	d := enter_container_delta(ov, n) or_return
	ov_append_str(ov, &d.deleted_keys, key) or_return
	if len(d.order) > 0 {
		if rerr := remove_base_key_from_order(ov, base_obj, d, key); rerr != nil {
			if bidx >= 0 {
				order_on_delete(d, u32(bidx), false)
			}
			return rerr
		}
	}
	mark_edited(ov, obj)
	return nil
}

// Deletes a single base member occurrence identified by its base value node index (for containers
// with repeated keys such as XML sibling elements).
del_member_at :: proc(ov: ^Overlay, obj: Handle, base_node: tape.Node_Index) -> Error {
	n := require_container(ov, obj, .Object, "del_member_at requires an object") or_return
	if base_node == tape.NO_NODE {
		return nil
	}
	base_obj := node_base_container(n)
	if base_obj == tape.NO_NODE {
		return nil
	}
	r := base_reader(ov)
	c, p, cerr := tape.children(r, base_obj, ov.allocator)
	if cerr != nil {
		return cerr
	}
	if p != .Found {
		return nil
	}
	defer tape.destroy_children(&c)
	bidx := -1
	for i := 0; ; i += 1 {
		_, vn, np := tape.next_child(r, &c)
		if np != .Found {
			break
		}
		if vn == base_node {
			bidx = i
			break
		}
	}
	if bidx < 0 {
		return nil
	}
	d := enter_container_delta(ov, n) or_return
	if !slice.contains(d.deleted_indices[:], u32(bidx)) {
		ov_append(ov, &d.deleted_indices, u32(bidx)) or_return
		order_on_delete(d, u32(bidx), false)
	}
	mark_edited(ov, obj)
	return nil
}

rename_member :: proc(ov: ^Overlay, obj: Handle, old_key, new_key: string) -> Error {
	n := require_container(ov, obj, .Object, "rename_member requires an object") or_return
	if old_key == new_key {
		return nil
	}
	if n.state == .Replaced && n.val.kind == .Object {
		for &m in n.members {
			if m.key == old_key {
				replace_cloned_str(ov, &m.key, new_key) or_return
				mark_edited(ov, obj)
				return nil
			}
		}
		return nil
	}
	if d := n.delta; d != nil {
		if ii := find_ins_member(d, old_key); ii >= 0 {
			replace_cloned_str(ov, &d.inserted_members[ii].key, new_key) or_return
			mark_edited(ov, obj)
			return nil
		}
		if ri := find_rename(d, old_key, true); ri >= 0 {
			r := &d.renamed_members[ri]
			if r.old_key == new_key {
				delete(r.old_key, ov.allocator)
				delete(r.new_key, ov.allocator)
				ordered_remove(&d.renamed_members, ri)
			} else {
				replace_cloned_str(ov, &r.new_key, new_key) or_return
			}
			mark_edited(ov, obj)
			return nil
		}
		if slice.contains(d.deleted_keys[:], old_key) || find_rename(d, old_key, false) >= 0 {
			return nil
		}
	}
	bidx, _, found := find_base_member_idx(ov, node_base_container(n), old_key) or_return
	if !found {
		return nil
	}
	d := enter_container_delta(ov, n) or_return
	ov_append_rename(ov, &d.renamed_members, old_key, new_key, bidx) or_return
	mark_edited(ov, obj)
	return nil
}

@(private = "file")
pad_and_append_elem :: proc(ov: ^Overlay, arr: Handle, cur_len, idx: int, val: Edit_Value) -> (res: Handle, err: Error) {
	for k := cur_len; k < idx; k += 1 {
		_ = insert_element(ov, arr, -1, val_null()) or_return
	}
	return insert_element(ov, arr, -1, val)
}

set_element :: proc(ov: ^Overlay, arr: Handle, index: int, val: Edit_Value) -> (res: Handle, err: Error) {
	n := require_container(ov, arr, .Array, "set_element requires an array") or_return
	if n.state == .Replaced && n.val.kind == .Array {
		idx := index if index >= 0 else len(n.elems) + index
		if idx < 0 {
			return NO_HANDLE, refuse(.Bad_Position, "negative array index out of bounds", n.base)
		}
		if idx < len(n.elems) {
			set(ov, n.elems[idx], val) or_return
			return n.elems[idx], nil
		}
		return pad_and_append_elem(ov, arr, len(n.elems), idx, val)
	}
	base_arr := node_base_container(n)
	if n.state == .Ancestor && is_live_base_node(n) {
		if elem_base, p := tape.element(base_reader(ov), base_arr, index); p == .Found {
			return set_base_child(ov, arr, elem_base, val)
		}
		cur_len := container_len(ov, arr)
		idx := index if index >= 0 else cur_len + index
		if idx < 0 {
			return NO_HANDLE, refuse(.Bad_Position, "negative array index out of bounds", base_arr)
		}
		return pad_and_append_elem(ov, arr, cur_len, idx, val)
	}
	eff := effective_elements(ov, arr, ov.allocator) or_return
	defer delete(eff, ov.allocator)
	idx := index if index >= 0 else len(eff) + index
	if idx < 0 {
		return NO_HANDLE, refuse(.Bad_Position, "negative array index out of bounds", base_arr)
	}
	if idx < len(eff) {
		e := eff[idx]
		if e.handle != NO_HANDLE {
			set(ov, e.handle, val) or_return
			return e.handle, nil
		}
		if is_live_base_node(n) {
			return set_base_child(ov, arr, e.base, val)
		}
		ins_at := e.base_idx if (n.delta == nil || len(n.delta.order) == 0) else idx
		del_element(ov, arr, idx) or_return
		return insert_element(ov, arr, ins_at, val)
	}
	return pad_and_append_elem(ov, arr, len(eff), idx, val)
}

insert_element :: proc(ov: ^Overlay, arr: Handle, at: int, val: Edit_Value) -> (res: Handle, err: Error) {
	require_container(ov, arr, .Array, "insert_element requires an array") or_return
	ch := new_child_node(ov, arr, val) or_return
	defer if err != nil {
		discard_node(ov, ch)
	}
	n, _ := get_node(ov, arr)
	if n.state == .Replaced && n.val.kind == .Array {
		ov_inject_at(ov, &n.elems, at, ch) or_return
		mark_edited(ov, arr)
		return ch, nil
	}
	d := enter_container_delta(ov, n) or_return
	ins_idx := len(d.inserted_elems)
	ov_append(ov, &d.inserted_elems, Array_Insert{at, ch}) or_return
	if oerr := order_on_insert(d, u32(base_child_count(ov, n) + ins_idx), at); oerr != nil {
		_ = pop(&d.inserted_elems)
		return NO_HANDLE, oerr
	}
	mark_edited(ov, arr)
	return ch, nil
}

del_element :: proc(ov: ^Overlay, arr: Handle, index: int) -> Error {
	n := require_container(ov, arr, .Array, "del_element requires an array") or_return
	if n.state == .Replaced && n.val.kind == .Array {
		idx := index if index >= 0 else len(n.elems) + index
		if idx >= 0 && idx < len(n.elems) {
			ordered_remove(&n.elems, idx)
			mark_edited(ov, arr)
		}
		return nil
	}
	eff := effective_elements(ov, arr, ov.allocator) or_return
	defer delete(eff, ov.allocator)
	idx := index if index >= 0 else len(eff) + index
	if idx < 0 || idx >= len(eff) {
		return nil
	}
	e := eff[idx]
	n, _ = get_node(ov, arr)
	if e.is_inserted {
		d := n.delta
		ordered_remove(&d.inserted_elems, e.insert_idx)
		if node_base_container(n) != tape.NO_NODE {
			order_on_delete(d, u32(base_child_count(ov, n) + e.insert_idx), true)
		}
		mark_edited(ov, arr)
		return nil
	}
	d := enter_container_delta(ov, n) or_return
	ov_append(ov, &d.deleted_indices, u32(e.base_idx)) or_return
	order_on_delete(d, u32(e.base_idx), false)
	mark_edited(ov, arr)
	return nil
}

reorder :: proc(ov: ^Overlay, container: Handle, order: []u32) -> Error {
	n := require_container(ov, container, .End, "reorder requires an array or object") or_return
	if n.state == .Replaced && (n.val.kind == .Array || n.val.kind == .Object) {
		total := len(n.elems) if n.val.kind == .Array else len(n.members)
		if len(order) != total {
			return refuse(.Bad_Order, "reorder does not name every surviving member and insert exactly once", n.base)
		}
		if total == 0 {
			mark_edited(ov, container)
			return nil
		}
		seen := make([]bool, total, ov.allocator) or_return
		if len(seen) < total {
			return .Out_Of_Memory
		}
		defer delete(seen, ov.allocator)
		if n.val.kind == .Array {
			reordered := make([dynamic]Handle, total, ov.allocator) or_return
			if len(reordered) < total {
				return .Out_Of_Memory
			}
			for raw, i in order {
				if u64(raw) >= u64(total) || seen[raw] {
					delete(reordered)
					return refuse(.Bad_Order, "reorder index invalid, duplicated, or names a removed member", n.base)
				}
				seen[raw] = true
				reordered[i] = n.elems[raw]
			}
			delete(n.elems)
			n.elems = reordered
		} else {
			reordered := make([dynamic]Object_Entry, total, ov.allocator) or_return
			if len(reordered) < total {
				return .Out_Of_Memory
			}
			for raw, i in order {
				if u64(raw) >= u64(total) || seen[raw] {
					delete(reordered)
					return refuse(.Bad_Order, "reorder index invalid, duplicated, or names a removed member", n.base)
				}
				seen[raw] = true
				reordered[i] = n.members[raw]
			}
			delete(n.members)
			n.members = reordered
		}
		mark_edited(ov, container)
		return nil
	}
	cloned: [dynamic]u32
	if len(order) > 0 {
		cloned = make([dynamic]u32, len(order), ov.allocator) or_return
		if len(cloned) < len(order) {
			return .Out_Of_Memory
		}
		copy(cloned[:], order)
	}
	d, derr := enter_container_delta(ov, n)
	if derr != nil {
		delete(cloned)
		return derr
	}
	delete(d.order)
	d.order = cloned
	mark_edited(ov, container)
	return nil
}

// Reorders `container` (an array or object) by a permutation `perm` of its current effective indices `0 ..< n_eff`,
// where `perm[new_pos] = old_eff_idx`. Translates effective indices to internal `.Replaced` or `Container_Delta`
// slot IDs automatically.
@(require_results)
reorder_effective_slots :: proc(ov: ^Overlay, h: Handle, perm: []u32, alloc := context.allocator) -> Error {
	n := require_container(ov, h, .End, "reorder requires an array or object") or_return
	if n.state == .Replaced && (n.val.kind == .Array || n.val.kind == .Object) {
		return reorder(ov, h, perm)
	}
	k := node_kind_of(ov, n)
	n_base := base_child_count(ov, n)
	if k == .Array {
		eff := effective_elements(ov, h, alloc) or_return
		defer delete(eff, alloc)
		if len(perm) != len(eff) {
			return refuse(.Bad_Order, "reorder does not name every surviving member and insert exactly once", n.base)
		}
		if len(perm) == 0 {
			return reorder(ov, h, nil)
		}
		seen := make([]bool, len(eff), alloc) or_return
		if len(seen) < len(eff) {
			return .Out_Of_Memory
		}
		defer delete(seen, alloc)
		order := make([]u32, len(perm), alloc) or_return
		if len(order) < len(perm) {
			return .Out_Of_Memory
		}
		defer delete(order, alloc)
		for raw, i in perm {
			if u64(raw) >= u64(len(eff)) || seen[raw] {
				return refuse(.Bad_Order, "reorder index invalid, duplicated, or names a removed member", n.base)
			}
			seen[raw] = true
			e := eff[raw]
			order[i] = u32(n_base + e.insert_idx) if e.is_inserted else u32(e.base_idx)
		}
		return reorder(ov, h, order)
	}
	eff, owned_keys := effective_members(ov, h, alloc) or_return
	defer destroy_effective_members(eff, owned_keys, alloc)
	if len(perm) != len(eff) {
		return refuse(.Bad_Order, "reorder does not name every surviving member and insert exactly once", n.base)
	}
	if len(perm) == 0 {
		return reorder(ov, h, nil)
	}
	seen := make([]bool, len(eff), alloc) or_return
	if len(seen) < len(eff) {
		return .Out_Of_Memory
	}
	defer delete(seen, alloc)
	order := make([]u32, len(perm), alloc) or_return
	if len(order) < len(perm) {
		return .Out_Of_Memory
	}
	defer delete(order, alloc)
	for raw, i in perm {
		if u64(raw) >= u64(len(eff)) || seen[raw] {
			return refuse(.Bad_Order, "reorder index invalid, duplicated, or names a removed member", n.base)
		}
		seen[raw] = true
		m := eff[raw]
		order[i] = u32(n_base + m.insert_idx) if m.is_inserted else u32(m.base_idx)
	}
	return reorder(ov, h, order)
}

// Moves pre-plan effective slot `from` before (`before = true`) or after (`before = false`) slot `to`.
Plan_Move :: struct {
	from:   int,
	to:     int,
	before: bool,
}

// Prepended or appended container item; `key` is used for objects and ignored for arrays.
// Zero `val` (`.None`) defaults to `val_null()`.
Plan_Edge_Insert :: struct {
	key: string,
	val: Edit_Value,
}

// Anchored container insert before (`is_after = false`) or after (`is_after = true`) pre-plan effective slot `anchor_slot`.
// `key` is used for objects and ignored for arrays. Zero `val` (`.None`) defaults to `val_null()`.
Plan_Anchored_Insert :: struct {
	anchor_slot: int,
	is_after:    bool,
	key:         string,
	val:         Edit_Value,
}

// Declarative batch of structural container mutations addressed by pre-plan effective slot indices (`0 ..< n_eff`).
Container_Plan :: struct {
	deletes:  []int,
	moves:    []Plan_Move,
	prepends: []Plan_Edge_Insert,
	appends:  []Plan_Edge_Insert,
	anchored: []Plan_Anchored_Insert,
}

@(private = "file")
Plan_Anchor_Group :: struct {
	before: [dynamic]int,
	after:  [dynamic]int,
}

// Applies `plan` atomically to array or object `container_h`, handling `.Ancestor`, `.Container_Delta`, `.Base_Ref`,
// and `.Replaced` containers uniformly. Returns the handles of all newly inserted items owned by `alloc` in exact order:
// `[prepends..., appends..., anchored...]` (`nil` when no items were inserted).
@(require_results)
apply_container_plan :: proc(
	ov: ^Overlay,
	container_h: Handle,
	plan: Container_Plan,
	alloc := context.allocator,
) -> (inserted_handles: []Handle, err: Error) {
	n := require_container(ov, container_h, .End, "apply_container_plan requires an array or object") or_return
	is_array := node_kind_of(ov, n) == .Array

	eff_elems: []Effective_Element
	eff_members: []Effective_Member
	owned_keys: []string
	defer delete(eff_elems, alloc)
	defer destroy_effective_members(eff_members, owned_keys, alloc)

	n_eff: int
	if is_array {
		eff_elems = effective_elements(ov, container_h, alloc) or_return
		n_eff = len(eff_elems)
	} else {
		eff_members, owned_keys = effective_members(ov, container_h, alloc) or_return
		n_eff = len(eff_members)
	}

	deleted := make([]bool, n_eff, alloc) or_return
	if len(deleted) < n_eff {
		return nil, .Out_Of_Memory
	}
	defer delete(deleted, alloc)
	any_deleted := false
	for di in plan.deletes {
		if di >= 0 && di < n_eff {
			if !deleted[di] {
				deleted[di] = true
				any_deleted = true
			}
		}
	}

	// Build logical sequence of surviving effective slot IDs (`0 ..< n_eff`).
	seq, seq_err := make([dynamic]int, 0, n_eff + len(plan.appends) + len(plan.anchored), alloc)
	if seq_err != nil {
		return nil, seq_err
	}
	defer delete(seq)
	for i in 0 ..< n_eff {
		if !deleted[i] {
			append(&seq, i) or_return
		}
	}

	// Validate and apply moves before touching `ov`.
	for mv in plan.moves {
		tpos, rpos := -1, -1
		for id, idx in seq {
			if id == mv.from {
				tpos = idx
			}
			if id == mv.to {
				rpos = idx
			}
		}
		if tpos < 0 || rpos < 0 {
			return nil, refuse(.Bad_Position, "move target or reference is missing", n.base)
		}
		if tpos == rpos {
			continue
		}
		ordered_remove(&seq, tpos)
		if tpos < rpos {
			rpos -= 1
		}
		inject_at(&seq, rpos if mv.before else rpos + 1, mv.from) or_return
	}

	// Validate anchored inserts and assign logical IDs `[n_eff ..< n_eff + total_ins)` in `[prepends, appends, anchored]` order.
	n_pre := len(plan.prepends)
	n_app := len(plan.appends)
	n_anc := len(plan.anchored)
	total_ins := n_pre + n_app + n_anc

	for k in 0 ..< n_app {
		append(&seq, n_eff + n_pre + k) or_return
	}

	if n_anc > 0 {
		anchors, aerr := make(map[int]Plan_Anchor_Group, n_anc, alloc)
		if aerr != nil {
			return nil, aerr
		}
		defer {
			for _, ag in anchors {
				delete(ag.before)
				delete(ag.after)
			}
			delete(anchors)
		}
		for item, k in plan.anchored {
			if item.anchor_slot < 0 || item.anchor_slot >= n_eff || deleted[item.anchor_slot] {
				return nil, refuse(.Bad_Position, "insert anchor is missing", n.base)
			}
			ag := anchors[item.anchor_slot]
			dst := &ag.after if item.is_after else &ag.before
			if dst.allocator.procedure == nil {
				dst.allocator = alloc
			}
			append(dst, n_eff + n_pre + n_app + k) or_return
			anchors[item.anchor_slot] = ag
		}
		expanded, eerr := make([dynamic]int, 0, len(seq) + n_anc, alloc)
		if eerr != nil {
			return nil, eerr
		}
		swapped := false
		defer if !swapped {
			delete(expanded)
		}
		matched := 0
		for id in seq {
			if id >= 0 && id < n_eff {
				if ag, has := anchors[id]; has {
					matched += 1
					for bid in ag.before {
						append(&expanded, bid) or_return
					}
					append(&expanded, id) or_return
					for aid in ag.after {
						append(&expanded, aid) or_return
					}
					continue
				}
			}
			append(&expanded, id) or_return
		}
		if matched != len(anchors) {
			return nil, refuse(.Bad_Position, "insert anchor is missing", n.base)
		}
		delete(seq)
		seq = expanded
		swapped = true
	}

	deleted_before := make([]int, n_eff + 1, alloc) or_return
	if len(deleted_before) < n_eff + 1 {
		return nil, .Out_Of_Memory
	}
	defer delete(deleted_before, alloc)
	for i in 0 ..< n_eff {
		deleted_before[i + 1] = deleted_before[i] + (1 if deleted[i] else 0)
	}
	n_survive := n_eff - deleted_before[n_eff]

	// 1. Apply deletes.
	if any_deleted {
		if is_array {
			for i := n_eff - 1; i >= 0; i -= 1 {
				if deleted[i] {
					del_element(ov, container_h, i) or_return
				}
			}
		} else {
			n_cur, _ := get_node(ov, container_h)
			if n_cur.state == .Replaced && n_cur.val.kind == .Object {
				for i := n_eff - 1; i >= 0; i -= 1 {
					if deleted[i] {
						delete(n_cur.members[i].key, ov.allocator)
						ordered_remove(&n_cur.members, i)
						mark_edited(ov, container_h)
					}
				}
			} else {
				key_counts, kcerr := make(map[string]int, n_eff, alloc)
				if kcerr != nil {
					return nil, kcerr
				}
				defer delete(key_counts)
				for m in eff_members {
					key_counts[m.key] = (key_counts[m.key] or_else 0) + 1
				}
				ins_dels, iderr := make([dynamic]int, 0, len(plan.deletes), alloc)
				if iderr != nil {
					return nil, iderr
				}
				defer delete(ins_dels)
				for i in 0 ..< n_eff {
					if !deleted[i] {
						continue
					}
					m := eff_members[i]
					if m.is_inserted {
						append(&ins_dels, m.insert_idx) or_return
					}
				}
				if len(ins_dels) > 0 {
					base_sort.by(ins_dels[:], proc(a, b: int) -> bool { return a > b })
					n_cur, _ = get_node(ov, container_h)
					d := n_cur.delta
					base_n := base_child_count(ov, n_cur)
					for ins_idx in ins_dels {
						if d != nil && ins_idx >= 0 && ins_idx < len(d.inserted_members) {
							delete(d.inserted_members[ins_idx].key, ov.allocator)
							ordered_remove(&d.inserted_members, ins_idx)
							if node_base_container(n_cur) != tape.NO_NODE {
								order_on_delete(d, u32(base_n + ins_idx), true)
							}
							mark_edited(ov, container_h)
						}
					}
				}
				for i in 0 ..< n_eff {
					if !deleted[i] || eff_members[i].is_inserted {
						continue
					}
					m := eff_members[i]
					if (key_counts[m.key] or_else 0) == 1 {
						del_member(ov, container_h, m.key) or_return
					} else {
						del_member_at(ov, container_h, m.base_val) or_return
					}
				}
			}
		}
	}

	// 2. Insert newly added items in positional base-slot order when no moves or prior order/inserts
	// exist (keeping `d.order` empty so composers emit surgical in-place splices instead of full-block
	// reorders); otherwise append all inserts and reorder via `reorder_effective_slots`.
	if total_ins > 0 {
		inserted_handles = make([]Handle, total_ins, alloc) or_return
	}
	defer if err != nil {
		delete(inserted_handles, alloc)
		inserted_handles = nil
	}

	insert_plan_item :: proc(ov: ^Overlay, container_h: Handle, is_array: bool, plan: Container_Plan, n_pre, n_app, k, at: int) -> (Handle, Error) {
		key: string
		raw_val: Edit_Value
		if k < n_pre {
			key, raw_val = plan.prepends[k].key, plan.prepends[k].val
		} else if k < n_pre + n_app {
			item := plan.appends[k - n_pre]
			key, raw_val = item.key, item.val
		} else {
			item := plan.anchored[k - n_pre - n_app]
			key, raw_val = item.key, item.val
		}
		v := raw_val if raw_val.kind != .None else val_null()
		if is_array {
			return insert_element(ov, container_h, at, v)
		}
		return insert_member(ov, container_h, at, key, v)
	}

	n_after_del, _ := get_node(ov, container_h)
	can_positional := len(plan.moves) == 0 && total_ins > 0 &&
		!(n_after_del.state == .Replaced && (n_after_del.val.kind == .Array || n_after_del.val.kind == .Object)) &&
		(n_after_del.delta == nil || (len(n_after_del.delta.order) == 0 && len(n_after_del.delta.inserted_members) == 0 && len(n_after_del.delta.inserted_elems) == 0))
	if can_positional {
		ins_at := make([]int, total_ins, alloc) or_return
		defer delete(ins_at, alloc)
		next_base := -1
		#reverse for id in seq {
			if id < n_eff {
				next_base = eff_elems[id].base_idx if is_array else eff_members[id].base_idx
			} else {
				ins_at[id - n_eff] = next_base
			}
		}
		for k in 0 ..< n_pre {
			ins_at[k] = next_base
		}
		for k in 0 ..< n_pre {
			inserted_handles[k] = insert_plan_item(ov, container_h, is_array, plan, n_pre, n_app, k, ins_at[k]) or_return
		}
		for id in seq {
			if id >= n_eff {
				k := id - n_eff
				inserted_handles[k] = insert_plan_item(ov, container_h, is_array, plan, n_pre, n_app, k, ins_at[k]) or_return
			}
		}
		return inserted_handles, nil
	}

	for k in 0 ..< total_ins {
		inserted_handles[k] = insert_plan_item(ov, container_h, is_array, plan, n_pre, n_app, k, -1) or_return
	}

	// 3. Reorder effective slots whenever the final order differs from `[0 ..< total_len)`.
	total_len := n_pre + len(seq)
	if total_len > 0 && (len(plan.moves) > 0 || n_pre > 0 || n_anc > 0) {
		perm := make([]u32, total_len, alloc) or_return
		if len(perm) < total_len {
			return nil, .Out_Of_Memory
		}
		defer delete(perm, alloc)
		need_reorder := false
		pos := 0
		for k in 0 ..< n_pre {
			eff_pos := u32(n_survive + k)
			perm[pos] = eff_pos
			if eff_pos != u32(pos) {
				need_reorder = true
			}
			pos += 1
		}
		for id in seq {
			eff_pos := u32(id - deleted_before[id]) if id < n_eff else u32(n_survive + (id - n_eff))
			perm[pos] = eff_pos
			if eff_pos != u32(pos) {
				need_reorder = true
			}
			pos += 1
		}
		if need_reorder {
			reorder_effective_slots(ov, container_h, perm, alloc) or_return
		}
	}

	return inserted_handles, nil
}
