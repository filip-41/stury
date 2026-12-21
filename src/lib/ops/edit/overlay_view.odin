package edit

import "base:runtime"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"

// Effective container views (`build_effective_slots`, `effective_elements`, `effective_members`,
// `destroy_effective_members`) and decoded key helpers.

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

@(private = "file", require_results)
child_key_token :: #force_inline proc "contextless" (r: tape.Reader, kn: tape.Node_Index, c: tape.Children) -> (t: tape.Token, ok: bool) {
	if kn != tape.NO_NODE && uint(kn) < uint(len(r.doc.nodes)) {
		return r.doc.nodes[kn], true
	}
	if c.keys_n != 0 {
		return tape.cell_key(r, c), true
	}
	return {}, false
}

@(private = "file", require_results)
deleted_buf :: proc(stack: []bool, n: int, alloc: runtime.Allocator) -> (buf, heap: []bool, err: runtime.Allocator_Error) {
	if n <= len(stack) {
		return stack[:n], nil, nil
	}
	heap = make([]bool, n, alloc) or_return
	return heap, heap, nil
}

@(private)
decode_child_key_tmp :: proc(doc: ^tape.Document, kn: tape.Node_Index, c: tape.Children, allocator: runtime.Allocator) -> (Tmp_Text, runtime.Allocator_Error) {
	if t, ok := child_key_token(tape.Reader{doc = doc}, kn, c); ok {
		return decode_token_text_tmp(doc, t, allocator)
	}
	return {}, nil
}

// Builds the effective slot sequence over `n_base` base items and `ins` inserts (`>= n_base` means insert `k - n_base`).
// Runs in O(N + M) for empty or append-only inserts and O(N + M log M) for positional inserts.
// Precondition: `len(deleted) == 0 || len(deleted) == n_base`.
@(require_results)
build_effective_slots :: proc(n_base: int, deleted: []bool, ins: []$I, ord: []u32, allocator: runtime.Allocator) -> (slots: [dynamic]int, err: runtime.Allocator_Error) {
	slots.allocator = allocator
	if need := n_base + len(ins); need > 0 {
		non_zero_reserve(&slots, need) or_return
	}
	defer if err != nil {
		delete(slots)
	}
	has_del := len(deleted) >= n_base
	if len(ord) > 0 {
		for idx in ord {
			if u64(idx) < u64(n_base) {
				k := int(idx)
				if !has_del || !deleted[k] {
					append(&slots, k) or_return
				}
			} else if u64(idx) - u64(n_base) < u64(len(ins)) {
				append(&slots, int(idx)) or_return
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
			if !has_del || !deleted[j] {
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
	pos_stack: [64]Pos_Ins = ---
	ordered: []Pos_Ins
	ordered_heap: []Pos_Ins
	if len(ins) <= len(pos_stack) {
		ordered = pos_stack[:len(ins)]
	} else {
		ordered_heap = tape.alloc_slice(Pos_Ins, len(ins), allocator, zero = false) or_return
		ordered = ordered_heap
	}
	defer delete(ordered_heap, allocator)
	for it, ins_i in ins {
		pos := n_base if (it.at < 0 || it.at > n_base) else it.at
		ordered[ins_i] = {pos = pos, idx = ins_i}
	}
	base_sort.by(ordered, proc(a, b: Pos_Ins) -> bool {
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
		if j < n_base && (!has_del || !deleted[j]) {
			append(&slots, j) or_return
		}
	}
	return slots, nil
}

// Validates `d.order` against `deleted` (zero-filling a buffer if empty) and writes any `Refusal` to `order_err^`.
@(private = "file", require_results)
check_delta_order :: proc(order_err: ^Error, d: ^Container_Delta, n_base: int, deleted: []bool, insert_count: int, allocator: runtime.Allocator) -> (bad: bool, err: runtime.Allocator_Error) {
	if order_err == nil || d == nil || len(d.order) == 0 {
		return false, nil
	}
	del_stack: [256]bool
	del_flags := deleted
	del_heap: []bool
	if len(del_flags) == 0 && n_base > 0 {
		del_flags, del_heap = deleted_buf(del_stack[:], n_base, allocator) or_return
	}
	defer delete(del_heap, allocator)
	if oerr := validate_order(d.order[:], del_flags, insert_count, allocator); oerr != nil {
		if ae, is_ae := oerr.(runtime.Allocator_Error); is_ae {
			return true, ae
		}
		order_err^ = oerr
		return true, nil
	}
	return false, nil
}

@(require_results)
effective_elements :: proc(ov: ^Overlay, arr: Handle, allocator: runtime.Allocator, order_err: ^Error = nil) -> (res: []Effective_Element, err: runtime.Allocator_Error) {
	n, ok := get_node(ov, arr)
	if !ok {
		return nil, nil
	}
	if n.state == .Replaced && n.val.kind == .Array {
		out := tape.alloc_slice(Effective_Element, len(n.elems), allocator, zero = false) or_return
		for eh, i in n.elems {
			out[i] = {handle = eh, base = tape.NO_NODE, is_inserted = true, base_idx = -1, insert_idx = i}
		}
		return out, nil
	}
	base_arr := node_base_container(n)
	if !base_node_valid(ov, base_arr) || ov.base.nodes[base_arr].kind != .Array {
		return nil, nil
	}
	bc := tape.child_count(ov.base, base_arr, ov.base.nodes[base_arr])
	base_nodes: [dynamic]tape.Node_Index
	base_nodes.allocator = allocator
	init_cap := bc if bc > 0 else 8
	non_zero_reserve(&base_nodes, init_cap) or_return
	defer delete(base_nodes)
	r := base_reader(ov)
	c, p, cerr := tape.children(r, base_arr, allocator)
	if cerr != nil {
		return nil, cerr
	}
	defer tape.destroy_children(&c)
	if p == .Found {
		for {
			_, v, np := tape.next_child(r, &c)
			if np != .Found {
				break
			}
			append(&base_nodes, v) or_return
		}
	}
	d := n.delta
	del_stack: [256]bool
	deleted: []bool
	deleted_heap: []bool
	if d != nil && len(d.deleted_indices) > 0 && len(base_nodes) > 0 {
		deleted, deleted_heap = deleted_buf(del_stack[:], len(base_nodes), allocator) or_return
		for di in d.deleted_indices {
			if u64(di) < u64(len(deleted)) {
				deleted[di] = true
			}
		}
	}
	defer delete(deleted_heap, allocator)
	ins_elems := d.inserted_elems[:] if d != nil else nil
	if bad, oerr := check_delta_order(order_err, d, len(base_nodes), deleted, len(ins_elems), allocator); bad {
		return nil, oerr
	}
	slots := build_effective_slots(len(base_nodes), deleted, ins_elems, d.order[:] if d != nil else nil, allocator) or_return
	defer delete(slots)
	out := tape.alloc_slice(Effective_Element, len(slots), allocator, zero = false) or_return
	use_by_base := is_live_base_node(n) && len(ov.by_base) > 1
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
	need := len(d.deleted_keys) + len(d.renamed_members)
	index = make(map[string]int, need, allocator) or_return
	#reverse for r, i in d.renamed_members {
		index[r.old_key] = i
	}
	for key in d.deleted_keys {
		index[key] = DELTA_DELETED
	}
	return index, nil
}

// Decodes key token `t` into the shared slab `slab` when it requires decoding (returning its slice offset
// and length in `slab` with `dec_off >= 0`), or borrows directly from `doc.src` (`dec_off = -1`).
@(private = "file", require_results)
decode_key_into_slab :: proc(doc: ^tape.Document, t: tape.Token, slab: ^[dynamic]u8, allocator: runtime.Allocator) -> (key: string, dec_off, dec_len: int, err: runtime.Allocator_Error) {
	if s, ok := tape.node_text(doc, t, nil); ok {
		return s, -1, 0, nil
	}
	room := tape.text_room(doc, t)
	if room <= 0 {
		return "", -1, 0, nil
	}
	if slab.allocator.procedure == nil {
		slab.allocator = allocator
	}
	start := len(slab^)
	if room > max(int) - start {
		return "", -1, 0, .Out_Of_Memory
	}
	need := start + room
	if cap(slab^) < need {
		grown := max(need, 256)
		if cap(slab^) <= max(int) / 2 {
			grown = max(grown, cap(slab^) * 2)
		}
		if non_zero_reserve(slab, grown) != nil {
			non_zero_reserve(slab, need) or_return
		}
		if cap(slab^) < need || raw_data(slab^) == nil {
			return "", -1, 0, .Out_Of_Memory
		}
	}
	dst := raw_data(slab^)[start : start + room]
	decoded, ok := tape.node_text(doc, t, dst)
	if !ok {
		return "", -1, 0, nil
	}
	if !tape.aliases_buf(decoded, dst) {
		return decoded if len(decoded) > 0 else "", -1, 0, nil
	}
	if len(decoded) > 0 && raw_data(decoded) != raw_data(dst) {
		copy(dst, decoded)
	}
	(^runtime.Raw_Dynamic_Array)(slab).len = start + len(decoded)
	return string(slab^[start : start + len(decoded)]), start, len(decoded), nil
}

@(require_results)
effective_members :: proc(ov: ^Overlay, obj: Handle, allocator: runtime.Allocator, order_err: ^Error = nil) -> (members: []Effective_Member, owned_keys: string, err: runtime.Allocator_Error) {
	n, ok := get_node(ov, obj)
	if !ok {
		return nil, "", nil
	}
	if n.state == .Replaced && n.val.kind == .Object {
		out := tape.alloc_slice(Effective_Member, len(n.members), allocator, zero = false) or_return
		for m, i in n.members {
			out[i] = {m.key, m.value, tape.NO_NODE, tape.NO_NODE, -1, i, true, false}
		}
		return out, "", nil
	}
	Base_Entry :: struct {
		key:                string,
		base_key, base_val: tape.Node_Index,
		dec_off, dec_len:   int,
		deleted, renamed:   bool,
	}
	base_obj := node_base_container(n)
	if !base_node_valid(ov, base_obj) || ov.base.nodes[base_obj].kind != .Object {
		return nil, "", nil
	}
	init_cap := max(8, tape.child_count(ov.base, base_obj, ov.base.nodes[base_obj]))
	base_list: [dynamic]Base_Entry
	base_list.allocator = allocator
	non_zero_reserve(&base_list, init_cap) or_return
	defer delete(base_list)

	decoded_slab: [dynamic]u8
	defer delete(decoded_slab)

	d := n.delta
	delta_keys := delta_key_index(d, allocator) or_return
	defer delete(delta_keys)
	del_idx_stack: [256]bool
	del_idx_set, del_idx_heap: []bool
	if delta_keys != nil && d != nil && len(d.deleted_indices) > 0 {
		max_di := u32(0)
		for di in d.deleted_indices {
			if di > max_di {
				max_di = di
			}
		}
		limit := int(min(u64(max_di) + 1, u64(len(ov.base.nodes))))
		del_idx_set, del_idx_heap = deleted_buf(del_idx_stack[:], limit, allocator) or_return
		for di in d.deleted_indices {
			if int(di) < len(del_idx_set) {
				del_idx_set[di] = true
			}
		}
	}
	defer delete(del_idx_heap, allocator)
	r := base_reader(ov)
	c, p, cerr := tape.children(r, base_obj, allocator)
	if cerr != nil {
		return nil, "", cerr
	}
	defer tape.destroy_children(&c)
	any_deleted := false
	if p == .Found {
		for bi := u32(0); ; bi += 1 {
			kn, vn, np := tape.next_child(r, &c)
			if np != .Found {
				break
			}
			key_text: string
			dec_off, dec_len := -1, 0
			if kt, ktok := child_key_token(r, kn, c); ktok {
				key_text, dec_off, dec_len = decode_key_into_slab(ov.base, kt, &decoded_slab, allocator) or_return
			}
			is_del, is_ren: bool
			ren_key: string
			if delta_keys != nil {
				code := delta_keys[key_text] or_else DELTA_NONE
				is_del = code == DELTA_DELETED || (int(bi) < len(del_idx_set) && del_idx_set[bi])
				is_ren = !is_del && code >= 0
				ren_key = d.renamed_members[code].new_key if is_ren else ""
			} else {
				is_del, ren_key, is_ren = base_delta_status(d, key_text, bi, true)
			}
			if is_del {
				any_deleted = true
			}
			if is_ren {
				dec_off = -1
			}
			entry_key := "" if dec_off >= 0 else (ren_key if is_ren else key_text)
			append(&base_list, Base_Entry{entry_key, kn, vn, dec_off, dec_len, is_del, is_ren}) or_return
		}
	}
	del_stack: [256]bool
	deleted: []bool
	deleted_heap: []bool
	if any_deleted {
		deleted, deleted_heap = deleted_buf(del_stack[:], len(base_list), allocator) or_return
		for be, i in base_list {
			deleted[i] = be.deleted
		}
	}
	defer delete(deleted_heap, allocator)
	ins_members := d.inserted_members[:] if d != nil else nil
	if bad, oerr := check_delta_order(order_err, d, len(base_list), deleted, len(ins_members), allocator); bad {
		return nil, "", oerr
	}
	slots := build_effective_slots(len(base_list), deleted, ins_members, d.order[:] if d != nil else nil, allocator) or_return
	defer delete(slots)
	out := tape.alloc_slice(Effective_Member, len(slots), allocator, zero = false) or_return
	defer if err != nil {
		delete(out, allocator)
	}
	slab_str: string
	if len(decoded_slab) > 0 {
		slab_str = string(docbuf.take_slice(&decoded_slab))
	}
	use_by_base := is_live_base_node(n) && len(ov.by_base) > 1
	for k, i in slots {
		if k < len(base_list) {
			be := base_list[k]
			mk := slab_str[be.dec_off : be.dec_off + be.dec_len] if be.dec_off >= 0 else be.key
			out[i] = {mk, (ov.by_base[be.base_val] or_else NO_HANDLE) if use_by_base else NO_HANDLE, be.base_key, be.base_val, k, -1, false, be.renamed}
		} else {
			ik := k - len(base_list)
			out[i] = {ins_members[ik].key, ins_members[ik].value, tape.NO_NODE, tape.NO_NODE, -1, ik, true, false}
		}
	}
	return out, slab_str, nil
}

destroy_effective_members :: proc(members: []Effective_Member, owned_keys: string, allocator: runtime.Allocator) {
	delete(members, allocator)
	delete(owned_keys, allocator)
}
