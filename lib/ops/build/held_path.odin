package build

import "base:runtime"
import "stury:lib/core/tape"

// Cursor over the containers or solo leaves reached by a records path in an already-built `tape.Document`.

// One record yielded from an already-built held document by `held_path_next`.
Held_Item :: struct {
	key:   tape.Token,
	value: tape.Node_Index,
}

// One matched container range or solo leaf node stored in a `Held_Path`.
Held_Target :: struct {
	cur, end: tape.Node_Index,
	solo:     bool,
}

// Cursor over the containers or solo leaves reached by `path` in an already-built `tape.Document`.
// Holds up to four matched targets inline with zero heap allocation, spilling to `extra_targets` only beyond that.
Held_Path :: struct {
	inline_targets: [4]Held_Target,
	extra_targets:  [dynamic]Held_Target,
	count:          int,
	target_idx:     int,
	cur_node:       tape.Node_Index,
	cur_end:        tape.Node_Index,
	cur_val:        tape.Node_Index,
	scan_target:    int,
	scan_node:      tape.Node_Index,
	is_object:      bool,
	end_err:        tape.Error,
}

held_path_destroy :: proc(hp: ^Held_Path) {
	delete(hp.extra_targets)
	hp.extra_targets = nil
}

@(private = "file", require_results)
held_target :: #force_inline proc "contextless" (hp: ^Held_Path, idx: int) -> Held_Target #no_bounds_check {
	return hp.inline_targets[idx] if idx < len(hp.inline_targets) else hp.extra_targets[idx - len(hp.inline_targets)]
}

@(private = "file", require_results)
held_take_item :: #force_inline proc "contextless" (hp: ^Held_Path, doc: ^tape.Document) -> Held_Item #no_bounds_check {
	if hp.is_object {
		k := hp.cur_node
		v := tape.node_after(doc, k)
		hp.cur_node = tape.node_after(doc, v)
		hp.cur_val = v
		return {key = doc.nodes[k], value = v}
	}
	v := hp.cur_node
	hp.cur_node = tape.node_after(doc, v)
	hp.cur_val = v
	return {value = v}
}

@(private = "file", require_results)
held_solo_item :: #force_inline proc "contextless" (hp: ^Held_Path, doc: ^tape.Document, v: tape.Node_Index) -> Held_Item #no_bounds_check {
	hp.cur_val = v
	val := doc.nodes[v]
	return {key = {lo = val.lo, kind = .String, role = .Key, spelling = tape.SPELLING_DECODE | tape.SPELLING_TEXT_KEY}, value = v}
}

// Walks `path` over an already-built `doc` (built with `.All` or `.Refuse` duplicates) under `framing` and `dups`,
// populating `hp` with the matched containers or solo leaves in document order.
// When `solo_text` is true (HTML `.Members`), a non-null scalar reached by a non-empty `path` yields one synthetic
// `#text` member and a `.Null` target yields zero members instead of `Bad_Option{"framing"}`.
// Returns true when at least one item will be yielded; terminal errors are recorded in `hp.end_err`.
@(require_results)
held_path_open :: proc(
	hp: ^Held_Path,
	doc: ^tape.Document,
	format: ^tape.Format,
	rules: ^tape.Rules,
	framing: tape.Framing,
	dups: tape.Duplicates,
	path: []tape.Step,
	allocator: runtime.Allocator,
	solo_text := false,
) -> bool #no_bounds_check {
	hp^ = {cur_val = tape.NO_NODE, is_object = framing != .Elements}
	hp.extra_targets.allocator = allocator
	nodes := doc.nodes
	if len(nodes) == 0 {
		return false
	}
	want_kind: tape.Kind = .Array if framing == .Elements else .Object

	Visit_Frame :: struct {
		node, end, child: tape.Node_Index,
		step_idx:         int,
		matched_one:      bool,
	}
	inline_stack: [16]Visit_Frame = ---
	heap_stack: [dynamic]Visit_Frame
	heap_stack.allocator = allocator
	defer delete(heap_stack)
	stack: []Visit_Frame = inline_stack[:]
	sp := 0

	push_frame :: #force_inline proc(stack: ^[]Visit_Frame, heap_s: ^[dynamic]Visit_Frame, sp: ^int, f: Visit_Frame) -> runtime.Allocator_Error {
		if sp^ == len(stack^) {
			MAX_FRAMES :: max(int) / size_of(Visit_Frame)
			if len(stack^) >= MAX_FRAMES {
				return .Out_Of_Memory
			}
			new_cap := min(max(len(stack^) * 2, 32), MAX_FRAMES) if len(stack^) <= MAX_FRAMES / 2 else MAX_FRAMES
			try_reserve(heap_s, new_cap) or_return
			if len(heap_s^) == 0 {
				copy(([^]Visit_Frame)(raw_data(heap_s^))[:sp^], stack^[:sp^])
			}
			(^runtime.Raw_Dynamic_Array)(heap_s).len = cap(heap_s^)
			stack^ = heap_s[:]
		}
		stack^[sp^] = f
		sp^ += 1
		return nil
	}
	push_target :: #force_inline proc(hp: ^Held_Path, t: Held_Target) -> runtime.Allocator_Error {
		if hp.count < len(hp.inline_targets) {
			hp.inline_targets[hp.count] = t
			hp.count += 1
			return nil
		}
		try_append(&hp.extra_targets, t) or_return
		hp.count += 1
		return nil
	}

	root_end := tape.Node_Index(nodes[tape.ROOT].n) if nodes[tape.ROOT].kind >= .Array else 1
	_ = push_frame(&stack, &heap_stack, &sp, {tape.ROOT, root_end, 1, 0, false})

	end_err: tape.Error
	given, pending := false, false
	for sp > 0 && end_err == nil {
		f := &stack[sp - 1]
		if f.step_idx == len(path) {
			nk := nodes[f.node].kind
			if nk != want_kind {
				if solo_text && nk == .Null {
					sp -= 1
					continue
				}
				if solo_text && len(path) > 0 && nk <= .Plain {
					pending = false
					if err := push_target(hp, {cur = f.node, end = f.node + 1, solo = true}); err != nil {
						end_err = err
						break
					}
					given = true
					sp -= 1
					continue
				}
				if dups == .Last {
					pending = true
					sp -= 1
					continue
				}
				end_err = tape.Bad_Option{"framing"}
				break
			}
			pending = false
			if f.node + 1 < f.end {
				if err := push_target(hp, {cur = f.node + 1, end = f.end}); err != nil {
					end_err = err
					break
				}
				given = true
			}
			sp -= 1
			continue
		}
		node := f.node
		#partial switch s in path[f.step_idx] {
		case tape.Index:
			if nodes[node].kind != .Array || s < 0 {
				sp -= 1
				continue
			}
			target, place, matched := u64(s), u64(0), tape.NO_NODE
			for v := f.node + 1; v < f.end; v = tape.node_after(doc, v) {
				if place == target {
					matched = v
					break
				}
				place += 1
			}
			next_step := f.step_idx + 1
			sp -= 1
			if matched != tape.NO_NODE {
				pending = false
				mn := nodes[matched]
				mend := matched + (tape.Node_Index(mn.n) if mn.kind >= .Array else 1)
				if err := push_frame(&stack, &heap_stack, &sp, {matched, mend, matched + 1, next_step, false}); err != nil {
					end_err = err
					break
				}
			}
		case tape.Name:
			if nodes[node].kind != .Object || (dups == .First && f.matched_one) {
				sp -= 1
				continue
			}
			descended := false
			for f.child < f.end {
				k := f.child
				v := tape.node_after(doc, k)
				f.child = tape.node_after(doc, v)
				kn := nodes[k]
				if tape.key_names(format, doc.src, kn, string(s)) {
					if dups == .Last && given {
						head := u8(0)
						if format != nil && format.bounds != nil {
							head, _ = format.bounds(doc.src, kn)
						}
						end_err = tape.Fault{at = kn.lo - u64(head), rules = rules, kind = .Duplicate_Key}
						break
					}
					pending, f.matched_one = false, true
					vn := nodes[v]
					vend := v + (tape.Node_Index(vn.n) if vn.kind >= .Array else 1)
					if err := push_frame(&stack, &heap_stack, &sp, {v, vend, v + 1, f.step_idx + 1, false}); err != nil {
						end_err = err
					}
					descended = true
					break
				}
			}
			if !descended && end_err == nil {
				sp -= 1
			}
		}
	}
	if end_err == nil && pending {
		end_err = tape.Bad_Option{"framing"}
	}
	hp.end_err = end_err
	if hp.count == 0 {
		return false
	}
	t0 := held_target(hp, 0)
	hp.cur_node = t0.cur
	hp.cur_end = t0.cur if t0.solo else t0.end
	hp.scan_node = t0.cur
	return true
}

@(require_results)
held_path_has_more :: #force_inline proc "contextless" (hp: ^Held_Path) -> bool #no_bounds_check {
	if hp.cur_node < hp.cur_end {
		return true
	}
	if hp.target_idx < hp.count {
		t := held_target(hp, hp.target_idx)
		if t.solo && hp.cur_node < t.end {
			return true
		}
		return hp.target_idx + 1 < hp.count
	}
	return false
}

// Advances `hp` to the next yielded `(key, value)` record and stores its value index in `hp.cur_val`.
@(require_results)
held_path_next :: #force_inline proc "contextless" (hp: ^Held_Path, doc: ^tape.Document) -> (item: Held_Item, ok: bool) #no_bounds_check {
	if hp.cur_node < hp.cur_end {
		return held_take_item(hp, doc), true
	}
	return held_path_next_slow(hp, doc)
}

@(private = "file", cold, require_results)
held_path_next_slow :: proc "contextless" (hp: ^Held_Path, doc: ^tape.Document) -> (item: Held_Item, ok: bool) #no_bounds_check {
	if hp.target_idx < hp.count {
		t := held_target(hp, hp.target_idx)
		if t.solo && hp.cur_node < t.end {
			v := hp.cur_node
			hp.cur_node = t.end
			return held_solo_item(hp, doc, v), true
		}
		hp.target_idx += 1
	}
	if hp.target_idx >= hp.count {
		hp.cur_val = tape.NO_NODE
		return {}, false
	}
	t := held_target(hp, hp.target_idx)
	if t.solo {
		hp.cur_node, hp.cur_end = t.end, t.end
		return held_solo_item(hp, doc, t.cur), true
	}
	hp.cur_node, hp.cur_end = t.cur, t.end
	return held_take_item(hp, doc), true
}

// Advances the secondary scan cursor in `hp` to locate the value node matching `(key, lo)` in iteration order.
@(require_results)
held_path_find :: proc "contextless" (hp: ^Held_Path, doc: ^tape.Document, key: tape.Token, lo: u64) -> tape.Node_Index #no_bounds_check {
	for hp.scan_target < hp.count {
		t := held_target(hp, hp.scan_target)
		if t.solo {
			if hp.scan_node < t.end {
				v := hp.scan_node
				hp.scan_node = t.end
				if doc.nodes[v].lo == lo {
					return v
				}
			}
		} else {
			for hp.scan_node < t.end {
				kn := hp.scan_node
				vn := tape.node_after(doc, kn)
				hp.scan_node = tape.node_after(doc, vn)
				if doc.nodes[kn] == key && doc.nodes[vn].lo == lo {
					return vn
				}
			}
		}
		hp.scan_target += 1
		if hp.scan_target < hp.count {
			hp.scan_node = held_target(hp, hp.scan_target).cur
		}
	}
	return tape.NO_NODE
}
