package edit

import "core:slice"
import "stury:lib/core/tape"

// Concrete path-based overlay mutations (`resolve_path`, `set_path`, `del_path`) and read-only overlay lookups
// (`node_kind`, `lookup_member`, `lookup_element`, `container_len`, `base_subtree_has_edits`).

@(private, require_results)
node_kind_of :: proc "contextless" (ov: ^Overlay, n: ^Edit_Node) -> tape.Kind {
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

@(require_results)
node_kind :: proc "contextless" (ov: ^Overlay, h: Handle) -> tape.Kind {
	n, ok := get_node(ov, h)
	if !ok {
		return .Null
	}
	return node_kind_of(ov, n)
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
	cb, p := tape.member(base_reader(ov), base_obj, key)
	return resolve_base_lookup(ov, cb, p, use_by_base)
}

@(private = "file")
lookup_base_element :: proc(ov: ^Overlay, base_arr: tape.Node_Index, index: int, use_by_base := true) -> (Handle, tape.Node_Index, bool) {
	if base_arr == tape.NO_NODE {
		return NO_HANDLE, tape.NO_NODE, false
	}
	cb, p := tape.element(base_reader(ov), base_arr, index)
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
		if len(d.deleted_indices) > 0 {
			eff, owned, err := effective_members(ov, obj, ov.allocator)
			if err != nil {
				return NO_HANDLE, tape.NO_NODE, false
			}
			defer destroy_effective_members(eff, owned, ov.allocator)
			for i := len(eff) - 1; i >= 0; i -= 1 {
				if eff[i].key == key {
					return eff[i].handle, eff[i].base_val, true
				}
			}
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
			c, _, _ := tape.length(base_reader(ov), n.val.base_ref, ov.allocator)
			return c
		}
		return 0
	}
	if n.state == .Ancestor {
		c, _, _ := tape.length(base_reader(ov), node_base_container(n), ov.allocator)
		return c
	}
	k := node_kind_of(ov, n)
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

@(require_results)
base_subtree_has_edits :: proc "contextless" (ov: ^Overlay, base_node: tape.Node_Index) -> bool {
	node_dirty :: proc "contextless" (ov: ^Overlay, h: Handle) -> bool {
		cn, ok := get_node(ov, h)
		return ok && (cn.has_edits || cn.state != .Ancestor || len(cn.facts) > 0)
	}
	if ov == nil || ov.base == nil || base_node == tape.NO_NODE || uint(base_node) >= uint(len(ov.base.nodes)) {
		return false
	}
	bt := ov.base.nodes[base_node]
	need_desc_scan := ov.unlinked_parents
	if ch, has := ov.by_base[base_node]; has {
		if cn, ok := get_node(ov, ch); ok {
			if cn.state != .Ancestor {
				return true
			}
			if cn.has_edits {
				// Fact-only overrides on `base_node` itself do not alter its subtree content.
				if len(cn.facts) == 0 {
					return true
				}
				need_desc_scan = true
			}
		}
	}
	if !need_desc_scan || bt.kind < .Array || bt.n <= 1 {
		return false
	}
	end := base_node + tape.Node_Index(bt.n)
	for bn, h in ov.by_base {
		if bn > base_node && bn < end && node_dirty(ov, h) {
			return true
		}
	}
	return false
}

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

// Walks concrete `Name`/`Index` `steps` from `start` (or root when `start == NO_HANDLE`), returning the resolved
// handle. On live-base nodes, descends via `lookup_member`/`lookup_element` + `handle_for_base(ov, cb, cur)` so
// parent links stay intact without triggering `ensure_parents`.
// - When `create` is true, missing object members and out-of-bounds non-negative array indices are created as
//   intermediate `.Object`/`.Array` containers (or `.Null` for the final step).
// - When `promote_null` is true (with `create == true`), a `.Null` intermediate node is promoted to `.Object` or
//   `.Array` to match the step; otherwise stepping through a non-matching container kind returns `.Wrong_Container`.
// - When `create` is false and a member or element does not exist, returns `NO_HANDLE, nil`.
@(require_results)
resolve_path :: proc(
	ov: ^Overlay,
	start: Handle,
	steps: []tape.Step,
	create := false,
	promote_null := false,
) -> (res: Handle, err: Error) {
	validate_concrete_steps(steps, "path edit requires concrete Name/Index steps") or_return
	cur := start
	if cur == NO_HANDLE {
		cur = ensure_root(ov) or_return
	} else if _, ok := get_node(ov, cur); !ok {
		return NO_HANDLE, refuse(.Bad_Handle, "invalid overlay handle")
	}
	for step, i in steps {
		is_last := i + 1 == len(steps)
		k := node_kind(ov, cur)
		#partial switch s in step {
		case tape.Name:
			if k != .Object {
				if create && promote_null && k == .Null {
					set(ov, cur, val_object()) or_return
				} else {
					n, _ := get_node(ov, cur)
					return NO_HANDLE, refuse(.Wrong_Container, "cannot access member on non-object", n.base if n != nil else tape.NO_NODE)
				}
			}
			ch, cb, found := lookup_member(ov, cur, string(s))
			if found {
				cur = child_handle_for_edit(ov, cur, step, ch, cb) or_return
			} else if create {
				next_val := val_null()
				if !is_last {
					_, next_idx := steps[i + 1].(tape.Index)
					next_val = val_array() if next_idx else val_object()
				}
				cur = set_member(ov, cur, string(s), next_val) or_return
			} else {
				return NO_HANDLE, nil
			}
		case tape.Index:
			if k != .Array {
				if create && promote_null && k == .Null {
					set(ov, cur, val_array()) or_return
				} else {
					n, _ := get_node(ov, cur)
					return NO_HANDLE, refuse(.Wrong_Container, "cannot index non-array", n.base if n != nil else tape.NO_NODE)
				}
			}
			ch, cb, found := lookup_element(ov, cur, int(s))
			if found {
				cur = child_handle_for_edit(ov, cur, step, ch, cb) or_return
			} else if create {
				next_val := val_null()
				if !is_last {
					_, next_idx := steps[i + 1].(tape.Index)
					next_val = val_array() if next_idx else val_object()
				}
				cur = set_element(ov, cur, int(s), next_val) or_return
			} else {
				return NO_HANDLE, nil
			}
		}
	}
	return cur, nil
}

set_path :: proc(ov: ^Overlay, steps: []tape.Step, val: Edit_Value) -> (res: Handle, err: Error) {
	validate_concrete_steps(steps, "path edit requires concrete Name/Index steps") or_return
	cur := resolve_path(ov, NO_HANDLE, steps, create = true) or_return
	set(ov, cur, val) or_return
	return cur, nil
}

del_path :: proc(ov: ^Overlay, steps: []tape.Step) -> Error {
	if len(steps) == 0 {
		return refuse(.Bad_Path, "cannot delete root")
	}
	validate_concrete_steps(steps, "path delete requires concrete Name/Index steps") or_return
	cur, rerr := resolve_path(ov, NO_HANDLE, steps[:len(steps) - 1], create = false)
	if rerr != nil {
		if ref, is_ref := rerr.(Refusal); is_ref && ref.kind == .Wrong_Container {
			return nil
		}
		return rerr
	}
	if cur == NO_HANDLE {
		return nil
	}
	#partial switch s in steps[len(steps) - 1] {
	case tape.Name:
		return del_member(ov, cur, string(s))
	case tape.Index:
		return del_element(ov, cur, int(s))
	}
	return refuse(.Bad_Path, "path delete requires concrete Name/Index steps")
}
