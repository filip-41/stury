package edit

import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"

// Declarative container mutation plans (`apply_container_plan`).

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
	owned_keys: string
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
			return nil, refuse(.Bad_Position, "move target or reference is missing")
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
				return nil, refuse(.Bad_Position, "insert anchor is missing")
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
			return nil, refuse(.Bad_Position, "insert anchor is missing")
		}
		delete(seq)
		seq = expanded
		swapped = true
	}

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
					base_n := base_child_count(ov, n_cur) or_return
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
		deleted_before := make([]int, n_eff + 1, alloc) or_return
		defer delete(deleted_before, alloc)
		for i in 0 ..< n_eff {
			deleted_before[i + 1] = deleted_before[i] + (1 if deleted[i] else 0)
		}
		n_survive := n_eff - deleted_before[n_eff]
		perm := make([]u32, total_len, alloc) or_return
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
