package query

import "base:runtime"
import "core:strconv"
import "core:strings"

// Shared record & collection reshaping operations (iterative, O(N), zero native stack recursion):
// `flatten_keys`, `unflatten_keys`, `unsparsify`, `unnest`, `rename_object`,
// `fill_missing` (`fill_forward` / `fill_backward`), `prune`, `dedup`, and `chunk`.

// Iteratively flattens a nested object into a single-level object with `sep`-delimited keys.
// Empty `{}` and `[]` containers are preserved as leaf values; DFS insertion-order last-wins.
@(require_results)
flatten_keys :: proc(h: ^Heap, v: Value, sep: string) -> (res: Value, status: Status) {
	if type_of(v) != .Object {
		return NULL, raise_text(h, "flatten_keys: expected object input")
	}
	root := built(h, v) or_return
	defer release(h, root)

	out := make_object(h, len(entries_of(root))) or_return
	defer if status != .Ok { release(h, out) }

	Frame :: struct {
		container:  Value, // owned built Array or Object
		idx:        int,
		prefix_len: int,
		is_array:   bool,
	}

	limit := depth_limit(h)
	alloc := heap_allocator(h)
	stack := make([dynamic]Frame, 0, 16, alloc)
	defer {
		for f in stack { release(h, f.container) }
		delete(stack)
	}
	key_buf := make([dynamic]u8, 0, 64, alloc)
	defer delete(key_buf)

	if _, aerr := append(&stack, Frame{container = retain(root), idx = 0, prefix_len = 0, is_array = false}); aerr != nil {
		release(h, root)
		return NULL, fail_memory(h)
	}

	idx_buf: [24]u8
	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		done := top.idx >= (len(items_of(top.container)) if top.is_array else len(entries_of(top.container)))
		if done {
			release(h, top.container)
			pop(&stack)
			resize(&key_buf, stack[len(stack) - 1].prefix_len if len(stack) > 0 else 0)
			continue
		}

		resize(&key_buf, top.prefix_len)
		if len(stack) > 1 && len(sep) > 0 {
			if _, aerr := append(&key_buf, sep); aerr != nil { return NULL, fail_memory(h) }
		}
		val: Value
		if top.is_array {
			val = items_of(top.container)[top.idx]
			idx_s := strconv.write_int(idx_buf[:], i64(top.idx), 10)
			if _, aerr := append(&key_buf, idx_s); aerr != nil { return NULL, fail_memory(h) }
		} else {
			ent := entries_of(top.container)[top.idx]
			val = ent.value
			if _, aerr := append(&key_buf, text_of(ent.key)); aerr != nil { return NULL, fail_memory(h) }
		}
		top.idx += 1

		vt := type_of(val)
		if vt == .Object || vt == .Array {
			b := built(h, val) or_return
			is_empty := len(items_of(b)) == 0 if vt == .Array else len(entries_of(b)) == 0
			if !is_empty {
				if len(stack) > limit {
					release(h, b)
					return NULL, fail(h, .Depth, .None)
				}
				if _, aerr := append(&stack, Frame{container = b, idx = 0, prefix_len = len(key_buf), is_array = vt == .Array}); aerr != nil {
					release(h, b)
					return NULL, fail_memory(h)
				}
				continue
			}
			k, kst := text_value(h, string(key_buf[:]))
			if kst != .Ok {
				release(h, b)
				return NULL, kst
			}
			object_put(h, &out, k, b) or_return
			continue
		}
		k := text_value(h, string(key_buf[:])) or_return
		object_put(h, &out, k, retain(val)) or_return
	}
	return out, .Ok
}

// Reconstructs a nested object/array tree from a flat `sep`-delimited object.
// Fully iterative (O(D * N), zero COW ancestor copies, zero native stack recursion);
// newly created intermediate objects whose keys are contiguous `"0".."n-1"` become arrays,
// while untouched leaf values (including document `.Node` objects) are preserved verbatim.
@(require_results)
unflatten_keys :: proc(h: ^Heap, v: Value, sep: string) -> (res: Value, status: Status) {
	if len(sep) == 0 {
		return NULL, raise_text(h, "unflatten_keys: separator must not be empty")
	}
	if type_of(v) != .Object {
		return NULL, raise_text(h, "unflatten_keys: expected object input")
	}
	flat := built(h, v) or_return
	defer release(h, flat)

	UF_Child :: struct {
		key:  string,
		node: int,
	}
	UF_Node :: struct {
		leaf:     Value, // borrowed from `flat` while `flat` is live
		has_leaf: bool,
		children: [dynamic]UF_Child,
		index:    map[string]int,
	}

	alloc := heap_allocator(h)
	nodes := make([dynamic]UF_Node, 0, max(len(entries_of(flat)) + 1, 8), alloc)
	defer {
		for &nd in nodes {
			delete(nd.children)
			delete(nd.index)
		}
		delete(nodes)
	}
	new_uf_node :: proc(nodes: ^[dynamic]UF_Node, alloc: runtime.Allocator) -> (int, bool) {
		nd := UF_Node{}
		nd.children.allocator = alloc
		if _, err := append(nodes, nd); err != nil {
			return -1, false
		}
		return len(nodes) - 1, true
	}

	if _, ok := new_uf_node(&nodes, alloc); !ok {
		return NULL, fail_memory(h)
	}
	dlimit := depth_limit(h)

	for e in entries_of(flat) {
		cur := 0
		rem := text_of(e.key)
		depth := 0
		for {
			depth += 1
			if depth - 1 > dlimit {
				return NULL, fail(h, .Depth, .Set_Path)
			}
			idx := strings.index(rem, sep)
			part := rem if idx < 0 else rem[:idx]
			is_last := idx < 0

			child_idx := -1
			found := false
			if nodes[cur].index != nil {
				child_idx, found = nodes[cur].index[part]
			} else {
				for ch in nodes[cur].children {
					if ch.key == part {
						child_idx = ch.node
						found = true
						break
					}
				}
			}
			if !found {
				ni, ok := new_uf_node(&nodes, alloc)
				if !ok { return NULL, fail_memory(h) }
				if _, aerr := append(&nodes[cur].children, UF_Child{key = part, node = ni}); aerr != nil {
					return NULL, fail_memory(h)
				}
				if nodes[cur].index != nil {
					nodes[cur].index[part] = ni
				} else if len(nodes[cur].children) > 8 {
					m, merr := make(map[string]int, len(nodes[cur].children) * 2, alloc)
					if merr != nil { return NULL, fail_memory(h) }
					for ch in nodes[cur].children {
						m[ch.key] = ch.node
					}
					nodes[cur].index = m
				}
				child_idx = ni
			}
			// If an intermediate node was previously a leaf and now gains children, drop the leaf.
			nodes[cur].has_leaf = false
			if is_last {
				// Leaf overwrites any prior subtree at this key.
				clear(&nodes[child_idx].children)
				clear(&nodes[child_idx].index)
				nodes[child_idx].leaf = e.value
				nodes[child_idx].has_leaf = true
				break
			}
			cur = child_idx
			rem = rem[idx + len(sep):]
		}
	}

	// Iterative bottom-up materialization of `nodes[0]`.
	Emit_Frame :: struct {
		node_idx: int,
		visited:  bool,
	}
	built_vals, berr := make([]Value, len(nodes), alloc)
	if berr != nil {
		return NULL, fail_memory(h)
	}
	defer {
		for bv in built_vals { release(h, bv) }
		delete(built_vals, alloc)
	}

	work := make([dynamic]Emit_Frame, 0, 16, alloc)
	defer delete(work)
	if _, aerr := append(&work, Emit_Frame{node_idx = 0, visited = false}); aerr != nil {
		return NULL, fail_memory(h)
	}

	for len(work) > 0 {
		fr := pop(&work)
		nd := &nodes[fr.node_idx]
		if !fr.visited {
			if nd.has_leaf && len(nd.children) == 0 {
				built_vals[fr.node_idx] = retain(nd.leaf)
				continue
			}
			if _, aerr := append(&work, Emit_Frame{node_idx = fr.node_idx, visited = true}); aerr != nil {
				return NULL, fail_memory(h)
			}
			#reverse for ch in nd.children {
				if _, aerr := append(&work, Emit_Frame{node_idx = ch.node, visited = false}); aerr != nil {
					return NULL, fail_memory(h)
				}
			}
			continue
		}

		ch_list := nd.children[:]
		n := len(ch_list)
		// Check if children keys form a contiguous canonical `"0".."n-1"` sequence (never convert root `0` if empty).
		is_arr := fr.node_idx != 0 && n > 0
		slots: []int
		if is_arr {
			if _, ok := parse_canonical_index(ch_list[0].key, n); ok {
				s, serr := make([]int, n, alloc)
				if serr != nil { return NULL, fail_memory(h) }
				for &x in s { x = -1 }
				slots = s
				for ch, ci in ch_list {
					k_idx, ok2 := parse_canonical_index(ch.key, n)
					if !ok2 || slots[k_idx] >= 0 {
						is_arr = false
						break
					}
					slots[k_idx] = ci
				}
			} else {
				is_arr = false
			}
		}

		if is_arr && slots != nil {
			arr, ast := make_array(h, n)
			if ast != .Ok {
				delete(slots, alloc)
				return NULL, ast
			}
			for i in 0 ..< n {
				cnode := ch_list[slots[i]].node
				cv := built_vals[cnode]
				built_vals[cnode] = ABSENT
				if pst := append_owned(h, &arr, cv); pst != .Ok {
					release(h, arr)
					delete(slots, alloc)
					return NULL, pst
				}
			}
			delete(slots, alloc)
			built_vals[fr.node_idx] = arr
		} else {
			if slots != nil { delete(slots, alloc) }
			obj := make_object(h, n) or_return
			for ch in ch_list {
				k, kst := text_value(h, ch.key)
				if kst != .Ok {
					release(h, obj)
					return NULL, kst
				}
				cv := built_vals[ch.node]
				built_vals[ch.node] = ABSENT
				if pst := object_put_fresh(h, &obj, k, cv); pst != .Ok {
					release(h, obj)
					return NULL, pst
				}
			}
			built_vals[fr.node_idx] = obj
		}
	}

	res_v := built_vals[0]
	built_vals[0] = ABSENT
	return res_v, .Ok
}

@(private = "file")
parse_canonical_index :: proc "contextless" (s: string, limit: int) -> (int, bool) {
	if len(s) == 0 || (len(s) > 1 && s[0] == '0') {
		return 0, false
	}
	acc := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		d := int(c - '0')
		if acc > (limit - 1 - d) / 10 {
			return 0, false
		}
		acc = acc * 10 + d
	}
	return acc, true
}

// Normalizes an array of objects to the union of all keys in first-seen order,
// filling ABSENT keys with `def_val` while preserving explicit `null` values.
@(require_results)
unsparsify :: proc(h: ^Heap, v: Value, def_val: Value) -> (res: Value, status: Status) {
	if type_of(v) != .Array {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	xs := built(h, v) or_return
	defer release(h, xs)
	items := items_of(xs)
	if len(items) == 0 {
		return make_array(h, 0)
	}

	seen := make_object(h, 16) or_return
	defer release(h, seen)
	alloc := heap_allocator(h)
	rows := make([]Value, len(items), alloc)
	if rows == nil {
		return NULL, fail_memory(h)
	}
	defer {
		for r in rows { release(h, r) }
		delete(rows, alloc)
	}

	for it, i in items {
		if type_of(it) != .Object {
			return NULL, raise_text(h, "unsparsify: expected array of objects")
		}
		row := built(h, it) or_return
		rows[i] = row
		for e in entries_of(row) {
			ks := text_of(e.key)
			if find_key((^Object_Block)(seen.p), ks) < 0 {
				object_put_fresh(h, &seen, retain(e.key), TRUE) or_return
			}
		}
	}

	all_keys := entries_of(seen)
	out := make_array(h, len(rows)) or_return
	defer if status != .Ok { release(h, out) }
	for row in rows {
		nobj := make_object(h, len(all_keys)) or_return
		for ke in all_keys {
			ks := text_of(ke.key)
			val, mst := member(h, row, ks)
			if mst != .Ok {
				release(h, nobj)
				return NULL, mst
			}
			fallback := NULL if def_val.kind == .Absent else def_val
			put_v := retain(fallback) if val.kind == .Absent else val
			if pst := object_put_fresh(h, &nobj, retain(ke.key), put_v); pst != .Ok {
				release(h, nobj)
				return NULL, pst
			}
		}
		append_owned(h, &out, nobj) or_return
	}
	return out, .Ok
}

// Explodes array values at `field` across an object or an array of objects.
// `[]`, `null`, or absent emits 0 rows for that record; a non-array scalar keeps 1 copy.
@(require_results)
unnest :: proc(h: ^Heap, v: Value, field: string) -> (res: Value, status: Status) {
	t := type_of(v)
	if t == .Object {
		out := make_array(h, 4) or_return
		defer if status != .Ok { release(h, out) }
		unnest_one(h, v, field, &out) or_return
		return out, .Ok
	}
	if t != .Array {
		return NULL, raise_text(h, "unnest: expected object or array of objects")
	}
	xs := built(h, v) or_return
	defer release(h, xs)
	items := items_of(xs)
	out := make_array(h, len(items)) or_return
	defer if status != .Ok { release(h, out) }
	for it in items {
		if type_of(it) != .Object {
			return NULL, raise_text(h, "unnest: array elements must be objects")
		}
		unnest_one(h, it, field, &out) or_return
	}
	return out, .Ok
}

@(private = "file")
unnest_one :: proc(h: ^Heap, obj_v: Value, field: string, out: ^Value) -> Status {
	row := built(h, obj_v) or_return
	defer release(h, row)
	fv := member(h, row, field) or_return
	defer release(h, fv)
	if fv.kind == .Absent || type_of(fv) == .Null {
		return .Ok
	}
	if type_of(fv) != .Array {
		return append_owned(h, out, retain(row))
	}
	arr := built(h, fv) or_return
	defer release(h, arr)
	elems := items_of(arr)
	if len(elems) == 0 {
		return .Ok
	}
	fk := text_value(h, field) or_return
	defer release(h, fk)
	for el in elems {
		copy_row := retain(row)
		if st := object_put(h, &copy_row, retain(fk), retain(el)); st != .Ok {
			release(h, copy_row)
			return st
		}
		append_owned(h, out, copy_row) or_return
	}
	return .Ok
}

// Renames top-level keys of an object using `mapping` (`{"old": "new"}`) in O(K) time,
// preserving insertion order. Renamed keys win over unrenamed keys with the same target name
// regardless of key order, and simultaneous swaps (`{"a":"b","b":"a"}`) work cleanly.
@(require_results)
rename_object :: proc(h: ^Heap, v, mapping: Value) -> (res: Value, status: Status) {
	if type_of(v) != .Object {
		return NULL, raise_text(h, "rename: expected object input")
	}
	if type_of(mapping) != .Object {
		return NULL, raise_text(h, "rename: mapping must be an object of {old: new} strings")
	}
	obj := built(h, v) or_return
	defer release(h, obj)
	mobj := built(h, mapping) or_return
	defer release(h, mobj)

	for me in entries_of(mobj) {
		if type_of(me.value) != .String {
			return NULL, raise_text(h, "rename: target key names must be strings")
		}
	}

	ents := entries_of(obj)
	if len(ents) == 0 || len(entries_of(mobj)) == 0 {
		return retain(obj), .Ok
	}

	// Collect active rename target keys (only for old keys actually present in `obj`)
	// so unrenamed colliding keys are skipped in O(1) without any `object_delete`.
	active_targets := make_object(h, len(entries_of(mobj))) or_return
	defer release(h, active_targets)
	mob_blk := (^Object_Block)(mobj.p)
	mob_ents := entries_of(mobj)
	for e in ents {
		if mi := find_key(mob_blk, text_of(e.key)); mi >= 0 {
			tgt := mob_ents[mi].value
			if find_key((^Object_Block)(active_targets.p), text_of(tgt)) < 0 {
				object_put_fresh(h, &active_targets, retain(tgt), TRUE) or_return
			}
		}
	}
	if len(entries_of(active_targets)) == 0 {
		return retain(obj), .Ok
	}

	tgt_blk := (^Object_Block)(active_targets.p)
	out := make_object(h, len(ents)) or_return
	defer if status != .Ok { release(h, out) }
	for e in ents {
		ks := text_of(e.key)
		if mi := find_key(mob_blk, ks); mi >= 0 {
			object_put(h, &out, retain(mob_ents[mi].value), retain(e.value)) or_return
		} else if find_key(tgt_blk, ks) < 0 {
			object_put_fresh(h, &out, retain(e.key), retain(e.value)) or_return
		}
	}
	return out, .Ok
}

// Unified `fill_forward` (`backward = false`) and `fill_backward` (`backward = true`).
// Single pass per object row, lazy COW only when a null is actually filled, and zero temporary array buffer.
@(require_results)
fill_missing :: proc(h: ^Heap, v: Value, backward: bool) -> (res: Value, status: Status) {
	if type_of(v) != .Array {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	xs := built(h, v) or_return
	defer release(h, xs)
	items := items_of(xs)
	n := len(items)
	if n == 0 {
		return make_array(h, 0)
	}

	seen := make_object(h, 0) or_return
	defer release(h, seen)
	last_scalar := NULL
	defer release(h, last_scalar)

	out := make_array(h, n) or_return
	defer if status != .Ok { release(h, out) }
	out_blk := (^Array_Block)(out.p)
	out_slots := ([^]Value)(uintptr(out_blk) + size_of(Array_Block))
	if backward {
		// Pre-fill slots with ABSENT and set `len = n` so `release(h, out)` safely frees whatever was filled on OOM.
		for i in 0 ..< n {
			out_slots[i] = ABSENT
		}
		out_blk.len = u32(n)
	}

	for step in 0 ..< n {
		idx := (n - 1 - step) if backward else step
		filled := fill_missing_one(h, items[idx], &last_scalar, &seen) or_return
		if backward {
			val := detach_sole_node_text(h, filled)
			out_slots[idx] = val
			container_note_value(&out_blk.flags, val.held, val)
		} else {
			append_owned(h, &out, filled) or_return
		}
	}
	return out, .Ok
}

@(private = "file")
fill_missing_one :: proc(h: ^Heap, x: Value, last_scalar, seen: ^Value) -> (res: Value, status: Status) {
	#partial switch type_of(x) {
	case .Null:
		return retain(last_scalar^), .Ok
	case .Object:
	case:
		release(h, last_scalar^)
		last_scalar^ = retain(x)
		return retain(x), .Ok
	}
	row := built(h, x) or_return
	defer if status != .Ok { release(h, row) }
	n_ents := len(entries_of(row))
	for i in 0 ..< n_ents {
		e := entries_of(row)[i]
		if type_of(e.value) != .Null {
			object_put(h, seen, retain(e.key), retain(e.value)) or_return
		} else if si := find_key((^Object_Block)(seen.p), text_of(e.key)); si >= 0 {
			object_put(h, &row, retain(e.key), retain(entries_of(seen^)[si].value)) or_return
		}
	}
	return row, .Ok
}

// Shared iterative bottom-up container tree rebuilder bounded by `depth_limit(h)`.
// Drops null/absent values when `drop_nulls`, drops empty non-root containers when `drop_empty`,
// and transforms scalar leaves through `map_scalar` when non-nil.
@(private, require_results)
rebuild_tree :: proc(
	h: ^Heap,
	v: Value,
	drop_nulls: bool,
	drop_empty: bool,
	map_scalar: proc(h: ^Heap, v: Value) -> (Value, Status) = nil,
) -> (res: Value, status: Status) {
	t := type_of(v)
	if drop_nulls && (t == .Null || t == .Absent) {
		return NULL, .Ok
	}
	if t != .Array && t != .Object {
		if map_scalar != nil {
			return map_scalar(h, v)
		}
		return retain(v), .Ok
	}

	Frame :: struct {
		src:      Value, // owned built container
		dst:      Value, // owned destination container
		key:      Value, // owned key in parent object (ABSENT for array parent)
		idx:      int,
		is_array: bool,
	}

	limit := depth_limit(h)
	alloc := heap_allocator(h)
	stack := make([dynamic]Frame, 0, 16, alloc)
	defer {
		for f in stack {
			release(h, f.src)
			release(h, f.dst)
			release(h, f.key)
		}
		delete(stack)
	}

	open_frame :: proc(h: ^Heap, stack: ^[dynamic]Frame, val, key: Value, limit: int) -> Status {
		if len(stack) > limit {
			return fail(h, .Depth, .None)
		}
		is_arr := type_of(val) == .Array
		src := built(h, val) or_return
		dst: Value
		dst_st: Status
		if is_arr {
			dst, dst_st = make_array(h, len(items_of(src)))
		} else {
			dst, dst_st = make_object(h, len(entries_of(src)))
		}
		if dst_st != .Ok {
			release(h, src)
			return dst_st
		}
		if _, aerr := append(stack, Frame{src = src, dst = dst, key = retain(key), idx = 0, is_array = is_arr}); aerr != nil {
			release(h, src)
			release(h, dst)
			release(h, key)
			return fail_memory(h)
		}
		return .Ok
	}

	open_frame(h, &stack, v, ABSENT, limit) or_return

	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		done := top.idx >= (len(items_of(top.src)) if top.is_array else len(entries_of(top.src)))
		if done {
			finished := pop(&stack)
			release(h, finished.src)
			if len(stack) == 0 {
				release(h, finished.key)
				return finished.dst, .Ok
			}
			if drop_empty {
				is_empty := len(items_of(finished.dst)) == 0 if finished.is_array else len(entries_of(finished.dst)) == 0
				if is_empty {
					release(h, finished.dst)
					release(h, finished.key)
					continue
				}
			}
			parent := &stack[len(stack) - 1]
			if parent.is_array {
				release(h, finished.key)
				append_owned(h, &parent.dst, finished.dst) or_return
			} else {
				object_put_fresh(h, &parent.dst, finished.key, finished.dst) or_return
			}
			continue
		}

		child_val: Value
		child_key := ABSENT
		if top.is_array {
			child_val = items_of(top.src)[top.idx]
		} else {
			e := entries_of(top.src)[top.idx]
			child_key = e.key
			child_val = e.value
		}
		top.idx += 1

		ct := type_of(child_val)
		if drop_nulls && (ct == .Null || ct == .Absent) {
			continue
		}
		if ct == .Array || ct == .Object {
			open_frame(h, &stack, child_val, child_key, limit) or_return
			continue
		}
		nv := map_scalar(h, child_val) or_return if map_scalar != nil else retain(child_val)
		if top.is_array {
			append_owned(h, &top.dst, nv) or_return
		} else {
			object_put_fresh(h, &top.dst, retain(child_key), nv) or_return
		}
	}
	return NULL, .Ok
}

// Iteratively strips `null`, empty `[]`, and empty `{}` bottom-up from arrays and objects
// using an explicit heap stack bounded by `depth_limit(h)` (zero native stack recursion).
@(require_results)
prune :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	return rebuild_tree(h, v, drop_nulls = true, drop_empty = true)
}

// Order-preserving O(n) hash deduplication over array `v` using `Value_Set` (O(distinct) memory, NaN-safe).
// When `keys` is `.Absent`, deduplicates by element value; otherwise `keys` must be a parallel array of keys.
@(require_results)
dedup :: proc(h: ^Heap, v: Value, keys := ABSENT) -> (res: Value, status: Status) {
	if type_of(v) != .Array {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	xs := built(h, v) or_return
	defer release(h, xs)
	items := items_of(xs)

	ks: Value = ABSENT
	key_items: []Value
	if keys.kind != .Absent {
		if type_of(keys) != .Array {
			return NULL, fail(h, .Types, .Iterate, keys)
		}
		ks = built(h, keys) or_return
		key_items = items_of(ks)
		if len(key_items) != len(items) {
			release(h, ks)
			return NULL, raise_text(h, "dedup: key array length mismatch")
		}
	}
	defer release(h, ks)

	seen: Value_Set
	value_set_init(&seen, h)
	defer value_set_destroy(&seen)

	out := make_array(h, min(len(items), 64)) or_return
	defer if status != .Ok { release(h, out) }

	for it, i in items {
		k := key_items[i] if keys.kind != .Absent else it
		_, added := value_set_add(&seen, k) or_return
		if added {
			append_owned(h, &out, retain(it)) or_return
		}
	}
	return out, .Ok
}

// Iteratively removes `null` members and elements from objects and arrays, keeping empty containers and other values;
// uses an explicit heap stack bounded by `depth_limit(h)`.
@(require_results)
prune_nulls :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	return rebuild_tree(h, v, drop_nulls = true, drop_empty = false)
}

// Non-overlapping fixed-size batching of array `v` into chunks of size `width >= 1`.
@(require_results)
chunk :: proc(h: ^Heap, v: Value, width: int) -> (res: Value, status: Status) {
	if width < 1 {
		return NULL, raise_text(h, "chunk: size must be a positive integer")
	}
	if type_of(v) != .Array {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	xs := built(h, v) or_return
	defer release(h, xs)
	items := items_of(xs)
	n := len(items)
	if n == 0 {
		return make_array(h, 0)
	}
	n_chunks := (n - 1) / width + 1
	out := make_array(h, n_chunks) or_return
	defer if status != .Ok { release(h, out) }
	for i := 0; i < n; i += width {
		end := min(i + width, n)
		sub := make_array(h, end - i) or_return
		for j in i ..< end {
			if st := append_owned(h, &sub, retain(items[j])); st != .Ok {
				release(h, sub)
				return NULL, st
			}
		}
		append_owned(h, &out, sub) or_return
	}
	return out, .Ok
}
