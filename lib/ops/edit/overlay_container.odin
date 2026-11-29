package edit

import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"

// Overlay container/path mutations (`set_member`, `insert_member`, `del_member`, `rename_member`,
// `set_element`, `insert_element`, `del_element`, `reorder`, `set_path`, `del_path`) and effective
// container views (`node_kind`, `lookup_member`, `lookup_element`, `container_len`,
// `build_effective_slots`, `effective_elements`, `effective_members`, `base_subtree_has_edits`).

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
	k := node_kind(ov, h)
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

@(require_results)
node_kind :: proc "contextless" (ov: ^Overlay, h: Handle) -> tape.Kind {
	n, ok := get_node(ov, h)
	if !ok {
		return .Null
	}
	if n.state == .Replaced {
		switch n.val.kind {
		case .None, .Null:
			return .Null
		case .False:
			return .False
		case .True:
			return .True
		case .Int, .Uint, .Float, .Number_Text:
			return .Number
		case .String, .Raw:
			return .String
		case .Bytes:
			return .Bytes
		case .Array:
			return .Array
		case .Object:
			return .Object
		case .Base_Ref:
			if n.val.base_ref != tape.NO_NODE && uint(n.val.base_ref) < uint(len(ov.base.nodes)) {
				return ov.base.nodes[n.val.base_ref].kind
			}
			return .Null
		}
	}
	bn := node_base_container(n)
	if bn != tape.NO_NODE && uint(bn) < uint(len(ov.base.nodes)) {
		return ov.base.nodes[bn].kind
	}
	return .Null
}

@(private = "file")
decode_child_key_tmp :: proc(doc: ^tape.Document, kn: tape.Node_Index, c: tape.Children, allocator: runtime.Allocator) -> (Tmp_Text, runtime.Allocator_Error) {
	if kn != tape.NO_NODE {
		return decode_node_text_tmp(doc, kn, allocator)
	}
	if c.keys_n != 0 {
		return decode_token_text_tmp(doc, tape.cell_key(tape.Reader{doc = doc}, c), allocator)
	}
	return {}, nil
}

@(private = "file")
find_base_member_idx :: proc(ov: ^Overlay, base_obj: tape.Node_Index, orig_key: string) -> (idx: int, val_node: tape.Node_Index, found: bool, err: runtime.Allocator_Error) {
	idx, val_node = -1, tape.NO_NODE
	if base_obj == tape.NO_NODE {
		return -1, tape.NO_NODE, false, nil
	}
	c, p, cerr := tape.children(tape.Reader{doc = ov.base}, base_obj, ov.allocator)
	if cerr != nil {
		return -1, tape.NO_NODE, false, cerr
	}
	if p != .Found {
		return -1, tape.NO_NODE, false, nil
	}
	defer tape.destroy_children(&c)
	for i := 0; ; i += 1 {
		kn, vn, np := tape.next_child(tape.Reader{doc = ov.base}, &c)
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
	c, p, cerr := tape.children(tape.Reader{doc = ov.base}, base_obj, ov.allocator)
	if cerr != nil {
		return cerr
	}
	if p != .Found {
		return nil
	}
	defer tape.destroy_children(&c)
	for i := 0; ; i += 1 {
		kn, _, np := tape.next_child(tape.Reader{doc = ov.base}, &c)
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

@(private = "file")
find_ins_member :: proc "contextless" (d: ^Container_Delta, key: string) -> int {
	for ins, i in d.inserted_members {
		if ins.key == key {
			return i
		}
	}
	return -1
}

@(private = "file")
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
				if cb, p := tape.member(tape.Reader{doc = ov.base}, base_obj, d.renamed_members[ri].old_key); p == .Found {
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
			delete(dk, ov.allocator)
			ordered_remove(&d.deleted_keys, di)
			if found_base && len(d.order) == 0 {
				return insert_member(ov, obj, bidx, key, val)
			}
			break
		}
		if find_rename(d, key, false) >= 0 {
			return insert_member(ov, obj, -1, key, val)
		}
	}
	if base_obj != tape.NO_NODE && live_base {
		if cb, p := tape.member(tape.Reader{doc = ov.base}, base_obj, key); p == .Found {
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
		if elem_base, p := tape.element(tape.Reader{doc = ov.base}, base_arr, index); p == .Found {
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
		defer delete(seen, ov.allocator)
		if n.val.kind == .Array {
			reordered := make([dynamic]Handle, total, ov.allocator) or_return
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

@(private = "file")
child_handle_for_edit :: proc(ov: ^Overlay, parent: Handle, step: tape.Step, ch: Handle, cb: tape.Node_Index) -> (Handle, Error) {
	if ch != NO_HANDLE {
		return ch, nil
	}
	if pn, pok := get_node(ov, parent); pok && is_live_base_node(pn) {
		return handle_for_base(ov, cb, parent)
	}
	#partial switch s in step {
	case tape.Name:
		return set_member(ov, parent, string(s), val_base_ref(cb))
	case tape.Index:
		return set_element(ov, parent, int(s), val_base_ref(cb))
	}
	return NO_HANDLE, refuse(.Bad_Handle, "cannot materialize non-live child handle", cb)
}

@(private = "file")
step_lookup :: proc(ov: ^Overlay, cur: Handle, step: tape.Step) -> (ch: Handle, cb: tape.Node_Index, found, ok_step: bool) {
	#partial switch s in step {
	case tape.Name:
		ch, cb, found = lookup_member(ov, cur, string(s))
		return ch, cb, found, true
	case tape.Index:
		ch, cb, found = lookup_element(ov, cur, int(s))
		return ch, cb, found, true
	}
	return NO_HANDLE, tape.NO_NODE, false, false
}

@(private = "file")
step_set :: proc(ov: ^Overlay, cur: Handle, step: tape.Step, val: Edit_Value) -> (Handle, Error) {
	#partial switch s in step {
	case tape.Name:
		return set_member(ov, cur, string(s), val)
	case tape.Index:
		return set_element(ov, cur, int(s), val)
	}
	return NO_HANDLE, refuse(.Bad_Path, "path edit requires concrete Name/Index steps")
}

@(private = "file")
validate_concrete_steps :: proc "contextless" (steps: []tape.Step, msg: string) -> Error {
	for step in steps {
		#partial switch _ in step {
		case tape.Name, tape.Index:
		case:
			return refuse(.Bad_Path, msg)
		}
	}
	return nil
}

set_path :: proc(ov: ^Overlay, steps: []tape.Step, val: Edit_Value) -> (res: Handle, err: Error) {
	validate_concrete_steps(steps, "path edit requires concrete Name/Index steps") or_return
	cur := ensure_root(ov) or_return
	if len(steps) == 0 {
		set(ov, cur, val) or_return
		return cur, nil
	}
	for step, i in steps {
		if i + 1 == len(steps) {
			return step_set(ov, cur, step, val)
		}
		ch, cb, found, _ := step_lookup(ov, cur, step)
		if found {
			cur = child_handle_for_edit(ov, cur, step, ch, cb) or_return
		} else {
			_, next_idx := steps[i + 1].(tape.Index)
			cur = step_set(ov, cur, step, val_array() if next_idx else val_object()) or_return
		}
	}
	return cur, nil
}

del_path :: proc(ov: ^Overlay, steps: []tape.Step) -> Error {
	if len(steps) == 0 {
		return refuse(.Bad_Path, "cannot delete root")
	}
	validate_concrete_steps(steps, "path delete requires concrete Name/Index steps") or_return
	cur := ensure_root(ov) or_return
	for step in steps[:len(steps) - 1] {
		ch, cb, found, _ := step_lookup(ov, cur, step)
		if !found {
			return nil
		}
		cur = child_handle_for_edit(ov, cur, step, ch, cb) or_return
	}
	#partial switch s in steps[len(steps) - 1] {
	case tape.Name:
		return del_member(ov, cur, string(s))
	case tape.Index:
		return del_element(ov, cur, int(s))
	}
	return refuse(.Bad_Path, "path delete requires concrete Name/Index steps")
}

Effective_Element :: struct {
	handle:      Handle,
	base:        tape.Node_Index,
	is_inserted: bool,
	base_idx:    int,
	insert_idx:  int,
}

Effective_Member :: struct {
	key:                  string,
	handle:               Handle,
	base_key, base_val:   tape.Node_Index,
	base_idx, insert_idx: int,
	is_inserted, renamed: bool,
}

@(private = "file")
resolve_base_lookup :: proc(ov: ^Overlay, cb: tape.Node_Index, p: tape.Presence, use_by_base: bool) -> (Handle, tape.Node_Index, bool) {
	if p != .Found {
		return NO_HANDLE, tape.NO_NODE, false
	}
	if use_by_base {
		if ch, has := ov.by_base[cb]; has {
			return ch, cb, true
		}
	}
	return NO_HANDLE, cb, true
}

@(private = "file")
lookup_base_member :: proc(ov: ^Overlay, base_obj: tape.Node_Index, key: string, use_by_base := true) -> (Handle, tape.Node_Index, bool) {
	if base_obj == tape.NO_NODE {
		return NO_HANDLE, tape.NO_NODE, false
	}
	cb, p := tape.member(tape.Reader{doc = ov.base}, base_obj, key)
	return resolve_base_lookup(ov, cb, p, use_by_base)
}

@(private = "file")
lookup_base_element :: proc(ov: ^Overlay, base_arr: tape.Node_Index, index: int, use_by_base := true) -> (Handle, tape.Node_Index, bool) {
	if base_arr == tape.NO_NODE {
		return NO_HANDLE, tape.NO_NODE, false
	}
	cb, p := tape.element(tape.Reader{doc = ov.base}, base_arr, index)
	return resolve_base_lookup(ov, cb, p, use_by_base)
}

@(require_results)
lookup_member :: proc(ov: ^Overlay, obj: Handle, key: string) -> (Handle, tape.Node_Index, bool) {
	n, ok := get_node(ov, obj)
	if !ok {
		return NO_HANDLE, tape.NO_NODE, false
	}
	if n.state == .Replaced {
		if n.val.kind == .Object {
			for m in n.members {
				if m.key == key {
					return m.value, tape.NO_NODE, true
				}
			}
		} else if n.val.kind == .Base_Ref {
			return lookup_base_member(ov, n.val.base_ref, key, false)
		}
		return NO_HANDLE, tape.NO_NODE, false
	}
	base_obj, live_base := node_base_container(n), is_live_base_node(n)
	if d := n.delta; n.state == .Container_Delta && d != nil {
		if ii := find_ins_member(d, key); ii >= 0 {
			return d.inserted_members[ii].value, tape.NO_NODE, true
		}
		if ri := find_rename(d, key, true); ri >= 0 {
			return lookup_base_member(ov, base_obj, d.renamed_members[ri].old_key, live_base)
		}
		if find_rename(d, key, false) >= 0 || slice.contains(d.deleted_keys[:], key) {
			return NO_HANDLE, tape.NO_NODE, false
		}
	}
	return lookup_base_member(ov, base_obj, key, live_base)
}

@(require_results)
lookup_element :: proc(ov: ^Overlay, arr: Handle, index: int) -> (Handle, tape.Node_Index, bool) {
	n, ok := get_node(ov, arr)
	if !ok {
		return NO_HANDLE, tape.NO_NODE, false
	}
	if n.state == .Replaced {
		if n.val.kind == .Array {
			idx := index if index >= 0 else len(n.elems) + index
			if idx >= 0 && idx < len(n.elems) {
				return n.elems[idx], tape.NO_NODE, true
			}
		} else if n.val.kind == .Base_Ref {
			return lookup_base_element(ov, n.val.base_ref, index, false)
		}
		return NO_HANDLE, tape.NO_NODE, false
	}
	if n.state == .Ancestor {
		return lookup_base_element(ov, node_base_container(n), index, is_live_base_node(n))
	}
	eff, err := effective_elements(ov, arr, ov.allocator)
	if err != nil {
		return NO_HANDLE, tape.NO_NODE, false
	}
	defer delete(eff, ov.allocator)
	idx := index if index >= 0 else len(eff) + index
	if idx < 0 || idx >= len(eff) {
		return NO_HANDLE, tape.NO_NODE, false
	}
	return eff[idx].handle, eff[idx].base, true
}

@(require_results)
container_len :: proc(ov: ^Overlay, h: Handle) -> int {
	n, ok := get_node(ov, h)
	if !ok {
		return 0
	}
	if n.state == .Replaced {
		#partial switch n.val.kind {
		case .Array:
			return len(n.elems)
		case .Object:
			return len(n.members)
		case .Base_Ref:
			c, _, _ := tape.length(tape.Reader{doc = ov.base}, n.val.base_ref, ov.allocator)
			return c
		}
		return 0
	}
	if n.state == .Ancestor {
		c, _, _ := tape.length(tape.Reader{doc = ov.base}, node_base_container(n), ov.allocator)
		return c
	}
	k := node_kind(ov, h)
	if d := n.delta; d != nil {
		if len(d.order) > 0 && (k == .Array || k == .Object) {
			return len(d.order)
		}
		if k == .Array {
			base_arr := node_base_container(n)
			if base_arr != tape.NO_NODE && uint(base_arr) < uint(len(ov.base.nodes)) {
				bc := tape.child_count(ov.base, base_arr, ov.base.nodes[base_arr])
				if bc >= 0 && len(d.deleted_indices) <= 32 {
					unique_del := 0
					for di, i in d.deleted_indices {
						if u64(di) >= u64(bc) {
							continue
						}
						dup := false
						for prev in d.deleted_indices[:i] {
							if prev == di {
								dup = true
								break
							}
						}
						if !dup {
							unique_del += 1
						}
					}
					return bc - unique_del + len(d.inserted_elems)
				}
			}
		}
	}
	#partial switch k {
	case .Array:
		eff, err := effective_elements(ov, h, ov.allocator)
		defer delete(eff, ov.allocator)
		return len(eff) if err == nil else 0
	case .Object:
		eff, owned, err := effective_members(ov, h, ov.allocator)
		defer destroy_effective_members(eff, owned, ov.allocator)
		return len(eff) if err == nil else 0
	}
	return 0
}

// Builds the effective slot sequence over `n_base` base items and `ins` inserts (`>= n_base` means insert `k - n_base`).
// Runs in O(N + M) for empty or append-only inserts and O(N + M log M) for positional inserts.
@(require_results)
build_effective_slots :: proc(n_base: int, deleted: []bool, ins: []$I, ord: []u32, allocator: runtime.Allocator) -> (slots: [dynamic]int, err: runtime.Allocator_Error) {
	slots = make([dynamic]int, 0, n_base + len(ins), allocator) or_return
	defer if err != nil {
		delete(slots)
	}
	if len(ord) > 0 {
		for idx in ord {
			if u64(idx) < u64(n_base) {
				k := int(idx)
				if !deleted[k] {
					append(&slots, k) or_return
				}
			} else if u64(idx) - u64(n_base) < u64(len(ins)) {
				append(&slots, int(idx)) or_return
			}
		}
		return slots, nil
	}
	if len(ins) == 0 {
		for j in 0 ..< n_base {
			if !deleted[j] {
				append(&slots, j) or_return
			}
		}
		return slots, nil
	}
	all_append := true
	for it in ins {
		if it.at >= 0 && it.at < n_base {
			all_append = false
			break
		}
	}
	if all_append {
		for j in 0 ..< n_base {
			if !deleted[j] {
				append(&slots, j) or_return
			}
		}
		for ins_i in 0 ..< len(ins) {
			append(&slots, n_base + ins_i) or_return
		}
		return slots, nil
	}
	Pos_Ins :: struct {
		pos, idx: int,
	}
	ordered := make([]Pos_Ins, len(ins), allocator) or_return
	defer delete(ordered, allocator)
	for it, ins_i in ins {
		pos := n_base if (it.at < 0 || it.at > n_base) else it.at
		ordered[ins_i] = {pos = pos, idx = ins_i}
	}
	slice.sort_by(ordered, proc(a, b: Pos_Ins) -> bool {
		if a.pos != b.pos {
			return a.pos < b.pos
		}
		return a.idx < b.idx
	})
	ii := 0
	for j in 0 ..= n_base {
		for ii < len(ordered) && ordered[ii].pos == j {
			append(&slots, n_base + ordered[ii].idx) or_return
			ii += 1
		}
		if j < n_base && !deleted[j] {
			append(&slots, j) or_return
		}
	}
	return slots, nil
}

@(require_results)
effective_elements :: proc(ov: ^Overlay, arr: Handle, allocator: runtime.Allocator) -> (res: []Effective_Element, err: runtime.Allocator_Error) {
	n, ok := get_node(ov, arr)
	if !ok {
		return nil, nil
	}
	if n.state == .Replaced && n.val.kind == .Array {
		out := make([]Effective_Element, len(n.elems), allocator) or_return
		for eh, i in n.elems {
			out[i] = {handle = eh, base = tape.NO_NODE, is_inserted = true, base_idx = -1, insert_idx = i}
		}
		return out, nil
	}
	base_arr := node_base_container(n)
	if base_arr == tape.NO_NODE || uint(base_arr) >= uint(len(ov.base.nodes)) || ov.base.nodes[base_arr].kind != .Array {
		return nil, nil
	}
	bc := tape.child_count(ov.base, base_arr, ov.base.nodes[base_arr])
	base_nodes := make([dynamic]tape.Node_Index, 0, bc if bc > 0 else 8, allocator) or_return
	defer delete(base_nodes)
	c, p, cerr := tape.children(tape.Reader{doc = ov.base}, base_arr, allocator)
	if cerr != nil {
		return nil, cerr
	}
	defer tape.destroy_children(&c)
	if p == .Found {
		for {
			_, v, np := tape.next_child(tape.Reader{doc = ov.base}, &c)
			if np != .Found {
				break
			}
			append(&base_nodes, v) or_return
		}
	}
	deleted := make([]bool, len(base_nodes), allocator) or_return
	defer delete(deleted, allocator)
	d := n.delta
	ins_elems := d.inserted_elems[:] if d != nil else nil
	if d != nil {
		for di in d.deleted_indices {
			if u64(di) < u64(len(deleted)) {
				deleted[di] = true
			}
		}
	}
	slots := build_effective_slots(len(base_nodes), deleted, ins_elems, d.order[:] if d != nil else nil, allocator) or_return
	defer delete(slots)
	out := make([]Effective_Element, len(slots), allocator) or_return
	use_by_base := is_live_base_node(n)
	for k, i in slots {
		if k < len(base_nodes) {
			bn := base_nodes[k]
			out[i] = {
				handle      = (ov.by_base[bn] or_else NO_HANDLE) if use_by_base else NO_HANDLE,
				base        = bn,
				is_inserted = false,
				base_idx    = k,
				insert_idx  = -1,
			}
		} else {
			ik := k - len(base_nodes)
			out[i] = {
				handle      = ins_elems[ik].value,
				base        = tape.NO_NODE,
				is_inserted = true,
				base_idx    = -1,
				insert_idx  = ik,
			}
		}
	}
	return out, nil
}

// A delta of more than this many deleted and renamed keys is looked up by a map, not by a scan per base member.
@(private = "file")
DELTA_SCAN_MAX :: 8

@(private = "file")
DELTA_NONE :: -1
@(private = "file")
DELTA_DELETED :: -2

// Maps each key `d` deletes to `DELTA_DELETED` and each key it renames to the index of its first rename, as
// `base_delta_status` answers for an object, or nil for a delta small enough to scan.
@(private = "file", require_results)
delta_key_index :: proc(d: ^Container_Delta, allocator: runtime.Allocator) -> (index: map[string]int, err: runtime.Allocator_Error) {
	if d == nil || len(d.deleted_keys) + len(d.renamed_members) <= DELTA_SCAN_MAX {
		return nil, nil
	}
	index = make(map[string]int, len(d.deleted_keys) + len(d.renamed_members), allocator) or_return
	#reverse for r, i in d.renamed_members {
		index[r.old_key] = i
	}
	for key in d.deleted_keys {
		index[key] = DELTA_DELETED
	}
	return
}

@(require_results)
effective_members :: proc(ov: ^Overlay, obj: Handle, allocator: runtime.Allocator) -> (members: []Effective_Member, owned_keys: []string, err: runtime.Allocator_Error) {
	n, ok := get_node(ov, obj)
	if !ok {
		return nil, nil, nil
	}
	if n.state == .Replaced && n.val.kind == .Object {
		out := make([]Effective_Member, len(n.members), allocator) or_return
		for m, i in n.members {
			out[i] = {m.key, m.value, tape.NO_NODE, tape.NO_NODE, -1, i, true, false}
		}
		return out, nil, nil
	}
	Base_Entry :: struct {
		key:                string,
		base_key, base_val: tape.Node_Index,
		deleted, renamed:   bool,
	}
	base_list := make([dynamic]Base_Entry, 0, 8, allocator) or_return
	defer delete(base_list)
	dec_keys: [dynamic]string
	defer if err != nil {
		for dk in dec_keys {
			delete(dk, allocator)
		}
		delete(dec_keys)
	}
	d := n.delta
	delta_keys := delta_key_index(d, allocator) or_return
	defer delete(delta_keys)
	c, p, cerr := tape.children(tape.Reader{doc = ov.base}, node_base_container(n), allocator)
	if cerr != nil {
		return nil, nil, cerr
	}
	defer tape.destroy_children(&c)
	if p == .Found {
		for {
			kn, vn, np := tape.next_child(tape.Reader{doc = ov.base}, &c)
			if np != .Found {
				break
			}
			tk := decode_child_key_tmp(ov.base, kn, c, allocator) or_return
			if tk.buf != nil {
				if dec_keys.allocator.procedure == nil {
					dec_keys, err = make([dynamic]string, 0, 4, allocator)
					if err != nil {
						free_tmp_text(tk, allocator)
						return nil, nil, err
					}
				}
				if _, aerr := append(&dec_keys, string(tk.buf)); aerr != nil {
					free_tmp_text(tk, allocator)
					return nil, nil, aerr
				}
			}
			is_del, is_ren: bool
			ren_key: string
			if delta_keys != nil {
				code := delta_keys[tk.text] or_else DELTA_NONE
				is_del = code == DELTA_DELETED
				is_ren = code >= 0
				ren_key = d.renamed_members[code].new_key if is_ren else ""
			} else {
				is_del, ren_key, is_ren = base_delta_status(d, tk.text, 0, true)
			}
			append(&base_list, Base_Entry{ren_key if is_ren else tk.text, kn, vn, is_del, is_ren}) or_return
		}
	}
	deleted := make_deleted_flags(base_list[:], allocator) or_return
	defer delete(deleted, allocator)
	ins_members := d.inserted_members[:] if d != nil else nil
	slots := build_effective_slots(len(base_list), deleted, ins_members, d.order[:] if d != nil else nil, allocator) or_return
	defer delete(slots)
	out := make([]Effective_Member, len(slots), allocator) or_return
	defer if err != nil {
		delete(out, allocator)
	}
	out_keys: []string
	if len(dec_keys) > 0 {
		if len(dec_keys) == cap(dec_keys) {
			out_keys = dec_keys[:]
		} else {
			out_keys = alloc_exact_slice(dec_keys[:], allocator) or_return
			delete(dec_keys)
		}
		dec_keys = {}
	}
	use_by_base := is_live_base_node(n)
	for k, i in slots {
		if k < len(base_list) {
			be := base_list[k]
			out[i] = {be.key, (ov.by_base[be.base_val] or_else NO_HANDLE) if use_by_base else NO_HANDLE, be.base_key, be.base_val, k, -1, false, be.renamed}
		} else {
			ik := k - len(base_list)
			out[i] = {ins_members[ik].key, ins_members[ik].value, tape.NO_NODE, tape.NO_NODE, -1, ik, true, false}
		}
	}
	return out, out_keys, nil
}

destroy_effective_members :: proc(members: []Effective_Member, owned_keys: []string, allocator: runtime.Allocator) {
	delete(members, allocator)
	for k in owned_keys {
		delete(k, allocator)
	}
	delete(owned_keys, allocator)
}

@(require_results)
base_subtree_has_edits :: proc "contextless" (ov: ^Overlay, base_node: tape.Node_Index) -> bool {
	node_dirty :: proc "contextless" (ov: ^Overlay, h: Handle) -> bool {
		cn, ok := get_node(ov, h)
		return ok && (cn.has_edits || cn.state != .Ancestor || len(cn.facts) > 0)
	}
	if ov == nil || ov.base == nil || base_node == tape.NO_NODE || uint(base_node) >= uint(len(ov.base.nodes)) {
		return false
	}
	if ch, has := ov.by_base[base_node]; has && node_dirty(ov, ch) {
		return true
	}
	if !ov.unlinked_parents {
		return false
	}
	bt := ov.base.nodes[base_node]
	if bt.kind < .Array || bt.n <= 1 {
		return false
	}
	end := base_node + tape.Node_Index(bt.n)
	for bn, h in ov.by_base {
		if bn >= base_node && bn < end && node_dirty(ov, h) {
			return true
		}
	}
	return false
}
