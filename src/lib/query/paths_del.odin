package query

import "core:math"

// Path deletions (`del_one`, `del_paths`) over containers, documents, and overlays.

@(require_results)
del_one :: proc(h: ^Heap, t, key: Value) -> (res: Value, status: Status) {
	ks := [1]Value{key}
	if fs := validate_path_facts(h, ks[:]); fs != .Ok {
		release(h, t)
		return NULL, fs
	}
	cur := t
	if cur.kind != .Overlay {
		cur = ensure_mutable_overlay(h, cur) or_return
	}
	return del_keys(h, cur, ks[:], 0)
}

@(require_results)
del_paths :: proc(h: ^Heap, v, paths: Value) -> (res: Value, status: Status) {
	if type_of(paths) != .Array {
		release(h, v)
		return NULL, fail(h, .Types, .Delete_Paths, paths)
	}
	ps, s := built(h, paths)
	if s == .Ok { s = own_array(h, &ps, 0) }
	if s == .Ok { s = sort_values(h, items_of(ps)) }
	defer release(h, ps)
	if s != .Ok {
		release(h, v)
		return NULL, s
	}
	lists := make([dynamic]Value, 0, len(items_of(ps)), heap_allocator(h))
	defer {
		for l in lists {
			release(h, l)
		}
		delete(lists)
	}
	for p in items_of(ps) {
		l, ls := open_path(h, p, .Delete_Paths, "path")
		if ls != .Ok {
			release(h, v)
			return NULL, ls
		}
		if len(items_of(l)) == 0 {
			release(h, l)
			release(h, v)
			return NULL, .Ok
		}
		if _, err := append(&lists, l); err != nil {
			release(h, l)
			release(h, v)
			return NULL, fail_memory(h)
		}
	}
	if len(lists) == 0 {
		return v, .Ok
	}
	return del_sorted(h, v, lists[:])
}

@(private = "file")
del_sorted :: proc(h: ^Heap, v: Value, paths: []Value) -> (res: Value, status: Status) {
	Del_Frame :: struct {
		out, key:    Value,
		paths:       []Value,
		depth, i, j: int,
		keys:        [dynamic]Value,
	}
	del_stack_ov_refs :: proc(frames: []Del_Frame, target_p: rawptr) -> int {
		if target_p == nil { return 0 }
		count := 0
		for fr in frames {
			count += overlay_item_refs(fr.out, target_p)
		}
		return count
	}
	alloc := heap_allocator(h)
	stack := make([dynamic]Del_Frame, 0, 8, alloc)
	defer {
		for &f in stack {
			release(h, f.out)
			delete(f.keys)
		}
		delete(stack)
	}
	root_v := ensure_mutable_overlay(h, v) or_return
	if _, err := append(&stack, Del_Frame{out = root_v, paths = paths, keys = make([dynamic]Value, alloc)}); err != nil {
		release(h, root_v)
		return NULL, fail_memory(h)
	}
	for {
		f := &stack[len(stack) - 1]
		if f.i >= len(f.paths) {
			ov_refs := del_stack_ov_refs(stack[:len(stack) - 1], f.out.p) if f.out.kind == .Overlay else 0
			done, s := del_keys(h, f.out, f.keys[:], ov_refs)
			delete(f.keys)
			pop(&stack)
			if s != .Ok {
				return NULL, s
			}
			if len(stack) == 0 {
				return done, .Ok
			}
			up := &stack[len(stack) - 1]
			up_refs := del_stack_ov_refs(stack[:len(stack) - 1], up.out.p) if up.out.kind == .Overlay else 0
			up.out, s = set(h, up.out, up.key, done, up_refs)
			if s != .Ok {
				up.out = NULL
				return NULL, s
			}
			up.i = up.j
			continue
		}
		key := items_of(f.paths[f.i])[f.depth]
		whole := len(items_of(f.paths[f.i])) == f.depth + 1
		j := f.i + 1
		for j < len(f.paths) && (equal(h, key, items_of(f.paths[j])[f.depth]) or_return) {
			j += 1
		}
		if whole {
			if _, err := append(&f.keys, key); err != nil {
				return NULL, fail_memory(h)
			}
			f.i = j
			continue
		}
		sub := get(h, f.out, key) or_return
		next_is_fact := len(items_of(f.paths[f.i])) == f.depth + 2
		if next_is_fact {
			_, _, next_is_fact = fact_step(h, items_of(f.paths[f.i])[f.depth + 1])
		}
		if t := type_of(sub); t == .Absent || (t == .Null && !(next_is_fact && (sub.kind == .Overlay || sub.kind == .Node || f.out.kind == .Overlay))) {
			release(h, sub)
			f.i = j
			continue
		}
		if sub.kind != .Overlay && f.out.kind == .Overlay && next_is_fact {
			sub = overlay_promote_fact_target(h, f.out, key, sub) or_return
		} else {
			sub = ensure_mutable_overlay(h, sub, del_stack_ov_refs(stack[:], sub.p) if sub.kind == .Overlay else 0) or_return
		}
		f.key, f.j = key, j
		if _, err := append(&stack, Del_Frame{out = sub, paths = f.paths[f.i:j], depth = f.depth + 1, keys = make([dynamic]Value, alloc)}); err != nil {
			release(h, sub)
			return NULL, fail_memory(h)
		}
	}
}

@(private = "file")
del_keys :: proc(h: ^Heap, t: Value, keys: []Value, overlay_depth := 0) -> (res: Value, status: Status) {
	if len(keys) == 0 {
		return t, .Ok
	}
	rest: [dynamic]Value
	facts: [dynamic]Value
	defer {
		delete(rest)
		delete(facts)
	}
	for k, ki in keys {
		_, _, is_fact := fact_step(h, k)
		if !is_fact && len(facts) == 0 {
			continue
		}
		if len(facts) == 0 {
			alloc := heap_allocator(h)
			rest = make([dynamic]Value, 0, len(keys), alloc)
			facts = make([dynamic]Value, 0, len(keys), alloc)
			if _, err := append(&rest, ..keys[:ki]); err != nil {
				release(h, t)
				return NULL, fail_memory(h)
			}
		}
		if _, err := append(&facts if is_fact else &rest, k); err != nil {
			release(h, t)
			return NULL, fail_memory(h)
		}
	}
	if len(facts) > 0 {
		cur := t
		if len(rest) > 0 {
			cur = del_keys(h, cur, rest[:], overlay_depth) or_return
		}
		for fk in facts {
			cur, _ = write_fact_step(h, cur, fk, NULL, overlay_depth) or_return
		}
		return cur, .Ok
	}
	#partial switch type_of(t) {
	case .Null, .Absent:
		return t, .Ok
	case .Object:
		for k in keys {
			if type_of(k) != .String {
				s := fail(h, .Types, .Delete_Paths, t, k, "field of object")
				release(h, t)
				return NULL, s
			}
		}
		if t.kind == .Overlay {
			return overlay_del_members(h, ensure_unique_overlay(h, t, overlay_depth) or_return, keys)
		}
		out := ensure_built(h, t) or_return
		defer if status != .Ok {
			release(h, out)
		}
		object_delete_many(h, &out, keys) or_return
		return out, .Ok
	case .Array:
		n, alloc := length_of(h, t), heap_allocator(h)
		gone := make([]bool, n, alloc)
		if gone == nil && n > 0 {
			release(h, t)
			return NULL, fail_memory(h)
		}
		defer delete(gone, alloc)
		kept := n
		for k in keys {
			#partial switch type_of(k) {
			case .Number:
				if i, ok := element_index(k); ok {
					if _, is_i := as_i64(k); !is_i {
						if f := as_f64(k); f < 0 {
							tr := math.trunc(f)
							if tr == 0 {
								continue // Matches jq: `trunc(d) == 0` with `d < 0` yields `0 + n`, out of range.
							}
							i = int(tr)
						}
					}
					idx := i + n if i < 0 else i
					if idx >= 0 && idx < n && !gone[idx] {
						gone[idx] = true
						kept -= 1
					}
				}
			case .Object:
				from, to, s := slice_key(h, k)
				if s != .Ok {
					release(h, t)
					return NULL, s
				}
				lo, hi := slice_bounds(from, to, n)
				release(h, from)
				release(h, to)
				for i in lo ..< hi {
					if !gone[i] {
						gone[i] = true
						kept -= 1
					}
				}
			case:
				s := fail(h, .Types, .Delete_Paths, t, k, "element of array")
				release(h, t)
				return NULL, s
			}
		}
		if kept == n && !value_has_partial(t) {
			return t, .Ok
		}
		if t.kind == .Overlay {
			return overlay_del_elements(h, ensure_unique_overlay(h, t, overlay_depth) or_return, gone)
		}
		defer release(h, t)
		out := make_array(h, kept) or_return
		defer if status != .Ok {
			release(h, out)
		}
		for i in 0 ..< n {
			if !gone[i] {
				append_owned(h, &out, element(h, t, i) or_return) or_return
			}
		}
		return out, .Ok
	}
	s := fail(h, .Types, .Delete_Paths, t, keys[0], "fields from")
	release(h, t)
	return NULL, s
}
