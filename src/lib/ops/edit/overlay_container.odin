package edit

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"

// Overlay container mutations (`set_member`, `insert_member`, `del_member`, `rename_member`,
// `set_element`, `insert_element`, `del_element`, `reorder`, `reorder_effective_slots`).

// Maximum number of null elements `set_element` / `set_path` will pad when writing past the end of an array.
MAX_PAD_ELEMS :: 1 << 20

@(private)
base_child_count :: proc(ov: ^Overlay, n: ^Edit_Node) -> (int, runtime.Allocator_Error) {
	bc := node_base_container(n)
	if !base_node_valid(ov, bc) {
		return 0, nil
	}
	if c := tape.child_count(ov.base, bc, ov.base.nodes[bc]); c >= 0 {
		return c, nil
	}
	r := base_reader(ov)
	ch, p, cerr := tape.children(r, bc, ov.allocator)
	if cerr != nil {
		return 0, cerr
	}
	if p != .Found {
		return 0, nil
	}
	defer tape.destroy_children(&ch)
	count := 0
	for {
		_, _, np := tape.next_child(r, &ch)
		if np != .Found {
			break
		}
		count += 1
	}
	return count, nil
}

@(private = "file")
enter_container_delta :: proc(ov: ^Overlay, n: ^Edit_Node) -> (^Container_Delta, runtime.Allocator_Error) {
	if n.state == .Replaced && n.val.kind == .Base_Ref {
		n.base_ref, n.val = n.val.base_ref, {}
	}
	n.state, ov.has_structural = .Container_Delta, true
	return ensure_delta(ov, n)
}

@(private)
require_container :: proc "contextless" (ov: ^Overlay, h: Handle, want: tape.Kind, msg: string) -> (^Edit_Node, Error) {
	n, ok := get_node(ov, h)
	if !ok {
		return nil, refuse(.Bad_Handle, "invalid overlay handle")
	}
	k := node_kind_of(ov, n)
	if (want == .End && k != .Array && k != .Object) || (want != .End && k != want) {
		return nil, refuse(.Wrong_Container, msg)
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
order_pos_of :: proc "contextless" (d: ^Container_Delta, slot: u32) -> int {
	if d == nil {
		return -1
	}
	for v, i in d.order {
		if v == slot {
			return i
		}
	}
	return -1
}

// Scans `base_obj`'s members matching `orig_key`. When `d != nil && len(d.order) > 0`, removes every matching
// base index from `d.order` in the same pass (handling duplicate base keys).
@(private = "file")
scan_base_member :: proc(
	ov: ^Overlay,
	base_obj: tape.Node_Index,
	orig_key: string,
	d: ^Container_Delta = nil,
) -> (idx: int, val_node: tape.Node_Index, order_pos: int, found: bool, err: runtime.Allocator_Error) {
	idx, val_node, order_pos = -1, tape.NO_NODE, -1
	if base_obj == tape.NO_NODE {
		return -1, tape.NO_NODE, -1, false, nil
	}
	c, p, cerr := tape.children(base_reader(ov), base_obj, ov.allocator)
	if cerr != nil {
		return -1, tape.NO_NODE, -1, false, cerr
	}
	if p != .Found {
		return -1, tape.NO_NODE, -1, false, nil
	}
	defer tape.destroy_children(&c)
	strip_order := d != nil && len(d.order) > 0
	for i := 0; ; i += 1 {
		kn, vn, np := tape.next_child(base_reader(ov), &c)
		if np != .Found {
			break
		}
		tk := decode_child_key_tmp(ov.base, kn, c, ov.allocator) or_return
		match := tk.text == orig_key
		free_tmp_text(tk, ov.allocator)
		if match {
			if strip_order {
				if pos := order_pos_of(d, u32(i)); pos >= 0 && order_pos < 0 {
					order_pos = pos
				}
				order_on_delete(d, u32(i), false)
			}
			idx, val_node, found = i, vn, true
		}
	}
	return idx, val_node, order_pos, found, nil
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
	if by_new {
		#reverse for r, i in d.renamed_members {
			if r.new_key == key {
				return i
			}
		}
		return -1
	}
	for r, i in d.renamed_members {
		if r.old_key == key {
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

@(private)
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
delete_renamed_to_base :: proc(ov: ^Overlay, base_obj: tape.Node_Index, d: ^Container_Delta, ri: int) -> (bidx, order_pos: int, err: runtime.Allocator_Error) {
	r := d.renamed_members[ri]
	orig, bi := r.old_key, r.base_idx
	order_pos = order_pos_of(d, u32(bi)) if (bi >= 0 && len(d.order) > 0) else -1
	if aerr := ov_append(ov, &d.deleted_keys, orig); aerr != nil {
		return -1, -1, aerr
	}
	delete(r.new_key, ov.allocator)
	ordered_remove(&d.renamed_members, ri)
	if len(d.order) > 0 {
		if _, _, _, _, rerr := scan_base_member(ov, base_obj, orig, d); rerr != nil {
			if bi >= 0 {
				order_on_delete(d, u32(bi), false)
			}
			return bi, order_pos, rerr
		}
	}
	return bi, order_pos, nil
}

@(private = "file")
set_base_child :: proc(ov: ^Overlay, parent: Handle, child_base: tape.Node_Index, val: Edit_Value) -> (res: Handle, err: Error) {
	ch := handle_for_base(ov, child_base, parent) or_return
	set(ov, ch, val) or_return
	return ch, nil
}

// Fast O(1), zero-allocation lookup for append-only `.Container_Delta` arrays (`order` and `deleted_indices` empty,
// no positional inserts, and valid `tape.child_count`).
@(private, require_results)
delta_append_only_elem :: proc(
	ov: ^Overlay,
	n: ^Edit_Node,
	index: int,
) -> (idx, total: int, e: Effective_Element, found, ok: bool) {
	d := n.delta
	if n.state != .Container_Delta || d == nil || len(d.order) > 0 || len(d.deleted_indices) > 0 || d.has_positional_insert {
		return 0, 0, {}, false, false
	}
	base_arr := node_base_container(n)
	if !base_node_valid(ov, base_arr) {
		return 0, 0, {}, false, false
	}
	bc := tape.child_count(ov.base, base_arr, ov.base.nodes[base_arr])
	if bc < 0 {
		return 0, 0, {}, false, false
	}
	total = bc + len(d.inserted_elems)
	idx = index if index >= 0 else total + index
	if idx < 0 || idx >= total {
		return idx, total, {}, false, true
	}
	if idx < bc {
		eb, p := tape.element(base_reader(ov), base_arr, idx)
		if p != .Found {
			return idx, total, {}, false, true
		}
		h := ov.by_base[eb] or_else NO_HANDLE if is_live_base_node(n) else NO_HANDLE
		return idx, total, {handle = h, base = eb, base_idx = idx, insert_idx = -1}, true, true
	}
	ins_idx := idx - bc
	return idx, total, {handle = d.inserted_elems[ins_idx].value, base = tape.NO_NODE, base_idx = -1, insert_idx = ins_idx, is_inserted = true}, true, true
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
				bidx, pos := delete_renamed_to_base(ov, base_obj, d, ri) or_return
				ins_at := pos if (len(d.order) > 0 && pos >= 0) else (bidx if len(d.order) == 0 else -1)
				return insert_member(ov, obj, ins_at, key, val)
			}
		}
		for dk, di in d.deleted_keys {
			if dk != key {
				continue
			}
			bidx, child_base, _, found_base := scan_base_member(ov, base_obj, key) or_return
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
				if bidx >= 0 {
					if di_pos, found_di := slice.linear_search(d.deleted_indices[:], u32(bidx)); found_di {
						ordered_remove(&d.deleted_indices, di_pos)
					}
				}
				delete(dk, ov.allocator)
				ordered_remove(&d.deleted_keys, di)
				return ch, nil
			}
			if found_base {
				// Non-live `.Base_Ref` object: keep `key` in `deleted_keys` so the base entry stays suppressed.
				pos := order_pos_of(d, u32(bidx)) if (bidx >= 0 && len(d.order) > 0) else -1
				ins_at := pos if (len(d.order) > 0 && pos >= 0) else (bidx if len(d.order) == 0 else -1)
				return insert_member(ov, obj, ins_at, key, val)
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
		if bidx, _, _, exists := scan_base_member(ov, base_obj, key) or_return; exists {
			pos := order_pos_of(n.delta, u32(bidx)) if (bidx >= 0 && n.delta != nil && len(n.delta.order) > 0) else -1
			del_member(ov, obj, key) or_return
			n_cur, _ := get_node(ov, obj)
			has_order := n_cur.delta != nil && len(n_cur.delta.order) > 0
			ins_at := pos if (has_order && pos >= 0) else (bidx if !has_order else -1)
			return insert_member(ov, obj, ins_at, key, val)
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
	bc := base_child_count(ov, n) or_return
	ov_append_member_ins(ov, &d.inserted_members, at, key, ch) or_return
	if oerr := order_on_insert(d, u32(bc + ins_idx), at); oerr != nil {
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
			bc := 0
			if base_obj != tape.NO_NODE {
				bc = base_child_count(ov, n) or_return
			}
			delete(d.inserted_members[ii].key, ov.allocator)
			ordered_remove(&d.inserted_members, ii)
			if base_obj != tape.NO_NODE {
				order_on_delete(d, u32(bc + ii), true)
			}
			mark_edited(ov, obj)
			return nil
		}
		if ri := find_rename(d, key, true); ri >= 0 {
			_, _ = delete_renamed_to_base(ov, base_obj, d, ri) or_return
			mark_edited(ov, obj)
			return nil
		}
		if find_rename(d, key, false) >= 0 || slice.contains(d.deleted_keys[:], key) {
			return nil
		}
	}
	d_pre := n.delta
	bidx, _, _, found := scan_base_member(ov, base_obj, key, d_pre) or_return
	if !found {
		return nil
	}
	d := enter_container_delta(ov, n) or_return
	ov_append_str(ov, &d.deleted_keys, key) or_return
	if d_pre == nil && len(d.order) > 0 && bidx >= 0 {
		order_on_delete(d, u32(bidx), false)
	}
	mark_edited(ov, obj)
	return nil
}

// Deletes every member occurrence matching `key` (inserted, renamed, and base duplicates) in one pass.
del_all_members :: proc(ov: ^Overlay, obj: Handle, key: string) -> Error {
	n := require_container(ov, obj, .Object, "del_all_members requires an object") or_return
	changed := false
	if n.state == .Replaced && n.val.kind == .Object {
		#reverse for m, i in n.members {
			if m.key == key {
				delete(m.key, ov.allocator)
				ordered_remove(&n.members, i)
				changed = true
			}
		}
		if changed { mark_edited(ov, obj) }
		return nil
	}
	base_obj := node_base_container(n)
	if d := n.delta; d != nil {
		bc := 0
		has_bc := false
		#reverse for ins, ii in d.inserted_members {
			if ins.key != key { continue }
			if !has_bc && base_obj != tape.NO_NODE {
				bc = base_child_count(ov, n) or_return
				has_bc = true
			}
			delete(ins.key, ov.allocator)
			ordered_remove(&d.inserted_members, ii)
			if base_obj != tape.NO_NODE {
				order_on_delete(d, u32(bc + ii), true)
			}
			changed = true
		}
		#reverse for r, ri in d.renamed_members {
			if r.new_key != key { continue }
			_, _ = delete_renamed_to_base(ov, base_obj, d, ri) or_return
			changed = true
		}
		if find_rename(d, key, false) >= 0 || slice.contains(d.deleted_keys[:], key) {
			if changed { mark_edited(ov, obj) }
			return nil
		}
	}
	d_pre := n.delta
	bidx, _, _, found := scan_base_member(ov, base_obj, key, d_pre) or_return
	if found {
		d := enter_container_delta(ov, n) or_return
		ov_append_str(ov, &d.deleted_keys, key) or_return
		if d_pre == nil && len(d.order) > 0 && bidx >= 0 {
			order_on_delete(d, u32(bidx), false)
		}
		changed = true
	}
	if changed { mark_edited(ov, obj) }
	return nil
}

// Deletes a single base member occurrence identified by its base value node index (for containers
// with repeated keys such as XML sibling elements).
@(private)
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
		#reverse for r, ri in d.renamed_members {
			if r.base_idx == bidx {
				delete(r.old_key, ov.allocator)
				delete(r.new_key, ov.allocator)
				ordered_remove(&d.renamed_members, ri)
			}
		}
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
	bidx, _, _, found := scan_base_member(ov, node_base_container(n), old_key) or_return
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
	if idx < cur_len || cur_len < 0 || u64(idx) - u64(cur_len) > MAX_PAD_ELEMS {
		return NO_HANDLE, refuse(.Bad_Position, "array index too large")
	}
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
			return NO_HANDLE, refuse(.Bad_Position, "negative array index out of bounds")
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
			return NO_HANDLE, refuse(.Bad_Position, "negative array index out of bounds")
		}
		return pad_and_append_elem(ov, arr, cur_len, idx, val)
	}
	if idx, total, e, found, fast_ok := delta_append_only_elem(ov, n, index); fast_ok {
		if idx < 0 {
			return NO_HANDLE, refuse(.Bad_Position, "negative array index out of bounds")
		}
		if found {
			if e.handle != NO_HANDLE {
				set(ov, e.handle, val) or_return
				return e.handle, nil
			}
			if is_live_base_node(n) {
				return set_base_child(ov, arr, e.base, val)
			}
			del_element(ov, arr, idx) or_return
			return insert_element(ov, arr, e.base_idx, val)
		}
		return pad_and_append_elem(ov, arr, total, idx, val)
	}
	eff := effective_elements(ov, arr, ov.allocator) or_return
	defer delete(eff, ov.allocator)
	idx := index if index >= 0 else len(eff) + index
	if idx < 0 {
		return NO_HANDLE, refuse(.Bad_Position, "negative array index out of bounds")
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
	bc := base_child_count(ov, n) or_return
	ov_append(ov, &d.inserted_elems, Array_Insert{at, ch}) or_return
	if oerr := order_on_insert(d, u32(bc + ins_idx), at); oerr != nil {
		_ = pop(&d.inserted_elems)
		return NO_HANDLE, oerr
	}
	if at >= 0 && at < bc {
		d.has_positional_insert = true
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
	e: Effective_Element
	if _, _, fast_e, found, fast_ok := delta_append_only_elem(ov, n, index); fast_ok {
		if !found {
			return nil
		}
		e = fast_e
	} else {
		eff := effective_elements(ov, arr, ov.allocator) or_return
		defer delete(eff, ov.allocator)
		idx := index if index >= 0 else len(eff) + index
		if idx < 0 || idx >= len(eff) {
			return nil
		}
		e = eff[idx]
	}
	if e.is_inserted {
		d := n.delta
		bc := 0
		if node_base_container(n) != tape.NO_NODE {
			bc = base_child_count(ov, n) or_return
		}
		ordered_remove(&d.inserted_elems, e.insert_idx)
		if node_base_container(n) != tape.NO_NODE {
			order_on_delete(d, u32(bc + e.insert_idx), true)
		}
		mark_edited(ov, arr)
		return nil
	}
	d := enter_container_delta(ov, n) or_return
	if !slice.contains(d.deleted_indices[:], u32(e.base_idx)) {
		ov_append(ov, &d.deleted_indices, u32(e.base_idx)) or_return
		order_on_delete(d, u32(e.base_idx), false)
	}
	mark_edited(ov, arr)
	return nil
}

@(private = "file")
apply_perm :: proc(src: ^[dynamic]$T, order: []u32, alloc: runtime.Allocator) -> runtime.Allocator_Error {
	reordered := make([dynamic]T, len(order), alloc) or_return
	for raw, i in order {
		reordered[i] = src[raw]
	}
	delete(src^)
	src^ = reordered
	return nil
}

@(private = "file")
build_order_from_perm :: proc(eff: []$T, perm: []u32, n_base: int, alloc: runtime.Allocator) -> (order: []u32, err: Error) {
	validate_order(perm, nil, len(eff), alloc) or_return
	if len(perm) == 0 {
		return nil, nil
	}
	order = make([]u32, len(perm), alloc) or_return
	for raw, i in perm {
		e := eff[raw]
		order[i] = u32(n_base + e.insert_idx) if e.is_inserted else u32(e.base_idx)
	}
	return order, nil
}

// Low-level slot order setter. On `.Replaced` containers, validates `order` immediately and permutes in place.
// On non-`.Replaced` containers, stores `order` verbatim and defers validation to commit-time `validate_order`
// (production callers should prefer `reorder_effective_slots`).
reorder :: proc(ov: ^Overlay, container: Handle, order: []u32) -> Error {
	n := require_container(ov, container, .End, "reorder requires an array or object") or_return
	if n.state == .Replaced && (n.val.kind == .Array || n.val.kind == .Object) {
		total := len(n.elems) if n.val.kind == .Array else len(n.members)
		validate_order(order, nil, total, ov.allocator) or_return
		if total > 0 {
			if n.val.kind == .Array {
				apply_perm(&n.elems, order, ov.allocator) or_return
			} else {
				apply_perm(&n.members, order, ov.allocator) or_return
			}
		}
		mark_edited(ov, container)
		return nil
	}
	cloned: [dynamic]u32
	if len(order) > 0 {
		cloned = slice.clone_to_dynamic(order, ov.allocator) or_return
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
	n_base := base_child_count(ov, n) or_return
	order: []u32
	defer delete(order, alloc)
	if k == .Array {
		eff := effective_elements(ov, h, alloc) or_return
		defer delete(eff, alloc)
		order = build_order_from_perm(eff, perm, n_base, alloc) or_return
	} else {
		eff, owned_keys := effective_members(ov, h, alloc) or_return
		defer destroy_effective_members(eff, owned_keys, alloc)
		order = build_order_from_perm(eff, perm, n_base, alloc) or_return
	}
	return reorder(ov, h, order)
}
