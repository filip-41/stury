package jq

import "base:intrinsics"
import "core:math"
import "core:slice"
import "stury:lib/query"

// jq's path steps over the engine's containers: `.name`, `.[k]`, `.[a:b]` and `.[]`, and the paths a path expression
// builds with them.

// The mark of a path register that holds no path: the value a path expression made instead, which jq names in its error.
@(private)
NOT_PATH :: u16(1)
@(private)
NOT_PATH_STEPPED :: u16(2)
@(private)
PATH_LINK_MARK :: u16(3)
@(private = "file")
BLOCK_PATH_HAS_FACT :: u8(1)

// O(1) persistent path step node so recursive path tracking (`path(recurse)`, `path(..)`) uses O(D) memory.
@(private)
Path_Link :: struct {
	using block: query.Block,
	parent:      ^Path_Link,
	key:         query.Value,
}
#assert(size_of(Path_Link) <= 32)

@(private)
path_release :: #force_inline proc(m: ^Machine, p: query.Value) {
	if !p.held {
		return
	}
	if intrinsics.expect(p.mark == PATH_LINK_MARK, false) {
		path_link_release(m, (^Path_Link)(p.p))
		return
	}
	query.release(m.h, p)
}

@(private = "file")
path_link_release :: #force_no_inline proc(m: ^Machine, first: ^Path_Link) {
	cur := first
	for cur != nil {
		cur.rc -= 1
		if cur.rc != 0 {
			return
		}
		next := cur.parent
		query.release(m.h, cur.key)
		query.give_back(m.h, cur, size_of(Path_Link))
		cur = next
	}
}

@(private)
append_path_link :: proc(h: ^query.Heap, dst: ^query.Value, p: query.Value) -> query.Status {
	start := len(query.items_of(dst^))
	for cur := (^Path_Link)(p.p); cur != nil; cur = cur.parent {
		query.append_owned(h, dst, query.retain(cur.key)) or_return
	}
	slice.reverse(query.items_of(dst^)[start:])
	return .Ok
}

@(private)
path_len :: #force_inline proc "contextless" (p: query.Value) -> int {
	if p.mark == PATH_LINK_MARK {
		return int(p.n)
	}
	if p.kind == .Array {
		return len(query.items_of(p))
	}
	return 0
}

@(private)
not_path_marker :: proc(m: ^Machine, v: query.Value, prev_path := query.ABSENT) -> query.Value {
	x := query.retain(v)
	stepped := prev_path.mark == NOT_PATH_STEPPED || path_len(prev_path) > 0
	x.mark = NOT_PATH_STEPPED if stepped else NOT_PATH
	return x
}

@(private)
is_path :: #force_inline proc "contextless" (p: query.Value) -> bool {
	return p.mark == 0 || p.mark == PATH_LINK_MARK
}

// Path `p` with `key` after it.
@(private)
path_append :: proc(m: ^Machine, p: query.Value, key: query.Value) -> (res: query.Value, status: query.Status) {
	if p.mark == PATH_LINK_MARK || p.kind != .Array || len(query.items_of(p)) == 0 {
		b := query.alloc_block(m.h, size_of(Path_Link)) or_return
		link := (^Path_Link)(b)
		parent := (^Path_Link)(p.p) if p.mark == PATH_LINK_MARK else nil
		if parent != nil {
			parent.rc += 1
		}
		link.parent = parent
		link.key = query.retain(key)
		link.flags = BLOCK_PATH_HAS_FACT if is_fact_step_key(m.h, key) else 0
		plen := p.n + 1 if p.mark == PATH_LINK_MARK else u32(1)
		return query.Value{p = link, n = plen, kind = .Absent, held = true, mark = PATH_LINK_MARK}, .Ok
	}
	out := query.retain(p)
	if s := query.append_owned(m.h, &out, query.retain(key)); s != .Ok {
		query.release(m.h, out)
		return query.NULL, s
	}
	return out, .Ok
}

// Truncates a finite negative fractional number key toward zero to match jq 1.8.2's `(int)` array index conversion
// (so `.[-0.5]` indexes 0 and `.[-1.5]` indexes -1 instead of flooring to -1 and -2).
@(private = "file")
trunc_index_key :: #force_inline proc(key: query.Value) -> (query.Value, bool) {
	if query.type_of(key) != .Number {
		return key, false
	}
	if _, ok := query.as_i64(key); ok {
		return key, false
	}
	f := query.as_f64(key)
	if math.is_nan(f) || f > 1e15 || f < -1e15 || f >= 0 {
		return key, false
	}
	t := math.trunc(f)
	if t == f {
		return key, false
	}
	return query.int_value(i64(t)), true
}

// Applies step node `n`'s operation to target `t` with key `key` or bounds `from` and `to` (unused by `.[]`): the
// value, or none for a failure of an optional step.
@(private)
apply_step :: proc(m: ^Machine, n: ^Node, t, key, from, to: query.Value) -> (res: query.Value, found: bool, status: query.Status) {
	v: query.Value
	s: query.Status
	#partial switch n.kind {
	case .Field:
		v, s = query.get(m.h, t, n.value)
	case .Index:
		if query.type_of(t) == .Array && query.type_of(key) == .Array {
			v, s = query.places_of(m.h, t, key)
		} else if query.type_of(t) == .Array {
			k, _ := trunc_index_key(key)
			v, s = query.get(m.h, t, k)
		} else {
			v, s = query.get(m.h, t, key)
		}
	case .Slice:
		v, s = query.slice(m.h, t, from, to)
	}
	if s != .Ok {
		if .Opt in n.flags && !is_fatal_error(m.h) {
			query.clear_error(m.h)
			return query.NULL, false, .Ok
		}
		return query.NULL, false, s
	}
	return v, true, .Ok
}

// Whether tracked path `p` ends in a fact step (which must be the last step of any path).
@(private)
path_ends_in_fact :: proc(h: ^query.Heap, p: query.Value) -> bool {
	if p.mark == PATH_LINK_MARK {
		link := (^Path_Link)(p.p)
		return link != nil && (link.flags & BLOCK_PATH_HAS_FACT) != 0
	}
	if p.kind == .Array {
		items := query.items_of(p)
		if len(items) == 0 {
			return false
		}
		_, _, is_fact := query.fact_step(h, items[len(items) - 1])
		return is_fact
	}
	if (p.kind == .Node || p.kind == .Overlay) && query.type_of(p) == .Array {
		n := query.length_of(h, p)
		if n == 0 {
			return false
		}
		last, s := query.element(h, p, n - 1)
		if s != .Ok {
			query.clear_error(h)
			return false
		}
		defer query.release(h, last)
		_, _, is_fact := query.fact_step(h, last)
		return is_fact
	}
	return false
}

@(private)
is_fact_step_key :: #force_inline proc(h: ^query.Heap, k: query.Value) -> bool {
	if k.kind != .Object && (k.kind != .Node && k.kind != .Overlay || query.type_of(k) != .Object) {
		return false
	}
	_, _, is_fact := query.fact_step(h, k)
	return is_fact
}

@(private = "file")
array_any :: proc(h: ^query.Heap, arr: query.Value, pred: proc(h: ^query.Heap, elem: query.Value) -> bool) -> bool {
	if arr.kind == .Array {
		for elem in query.items_of(arr) {
			if pred(h, elem) {
				return true
			}
		}
		return false
	}
	if (arr.kind == .Node || arr.kind == .Overlay) && query.type_of(arr) == .Array {
		n := query.length_of(h, arr)
		for i in 0 ..< n {
			elem, s := query.element(h, arr, i)
			if s != .Ok {
				query.clear_error(h)
				return false
			}
			hit := pred(h, elem)
			query.release(h, elem)
			if hit {
				return true
			}
		}
	}
	return false
}

@(private = "file")
is_neg_frac_key :: proc(_: ^query.Heap, k: query.Value) -> bool {
	_, changed := trunc_index_key(k)
	return changed
}

@(private = "file")
paths_have_fact :: proc(h: ^query.Heap, dels: query.Value) -> bool {
	return array_any(h, dels, path_ends_in_fact)
}

@(private)
needs_overlay_wrap :: #force_inline proc "contextless" (h: ^query.Heap, state: query.Value) -> bool {
	return state.kind != .Overlay && (h.write_fact == nil || state.kind != .Node)
}

@(private, require_results)
jq_set_one :: proc(h: ^query.Heap, state, key, val: query.Value) -> (query.Value, query.Status) {
	if needs_overlay_wrap(h, state) && is_fact_step_key(h, key) {
		ov, s := query.overlay_wrap_value(h, state)
		if s != .Ok {
			query.release(h, val)
			return query.NULL, s
		}
		return query.set_one(h, ov, key, val)
	}
	k := key
	if tt := query.type_of(state); tt == .Array || tt == .Null {
		k, _ = trunc_index_key(key)
	}
	return query.set_one(h, state, k, val)
}

@(private, require_results)
jq_set_one_key_owned :: proc(h: ^query.Heap, state, key, val: query.Value) -> (query.Value, query.Status) {
	if is_fact_step_key(h, key) && needs_overlay_wrap(h, state) {
		ov, s := query.overlay_wrap_value(h, state)
		if s != .Ok {
			query.release(h, key)
			query.release(h, val)
			return query.NULL, s
		}
		return query.set_one_key_owned(h, ov, key, val)
	}
	if tt := query.type_of(state); tt == .Array || tt == .Null {
		if k, changed := trunc_index_key(key); changed {
			query.release(h, key)
			return query.set_one_key_owned(h, state, k, val)
		}
	}
	return query.set_one_key_owned(h, state, key, val)
}

@(private = "file")
path_has_neg_frac :: proc(h: ^query.Heap, path: query.Value) -> bool {
	return array_any(h, path, is_neg_frac_key)
}

@(private = "file", require_results)
normalize_set_path :: proc(h: ^query.Heap, state, path: query.Value) -> (res: query.Value, status: query.Status) {
	keys := query.built(h, path) or_return
	defer query.release(h, keys)
	ks := query.items_of(keys)
	out := query.make_array(h, len(ks)) or_return
	defer if status != .Ok {
		query.release(h, out)
	}
	cur := query.retain(state)
	defer query.release(h, cur)
	for k in ks {
		step := k
		ct := query.type_of(cur)
		if ct == .Array || ct == .Null {
			step, _ = trunc_index_key(k)
		}
		query.append_owned(h, &out, query.retain(step)) or_return
		if ct == .Array || ct == .Object {
			next, gs := query.get(h, cur, step)
			if gs != .Ok {
				query.clear_error(h)
				query.release(h, cur)
				cur = query.NULL
			} else {
				query.release(h, cur)
				cur = next
			}
		} else {
			query.release(h, cur)
			cur = query.NULL
		}
	}
	return out, .Ok
}

@(private, require_results)
jq_get_one :: proc(h: ^query.Heap, v, key: query.Value) -> (query.Value, query.Status) {
	if query.type_of(v) == .Array {
		k, _ := trunc_index_key(key)
		return query.get(h, v, k)
	}
	return query.get(h, v, key)
}

@(private = "file")
paths_have_neg_frac :: proc(h: ^query.Heap, dels: query.Value) -> bool {
	return array_any(h, dels, path_has_neg_frac)
}

@(private = "file", require_results)
normalize_del_paths :: proc(h: ^query.Heap, state, dels: query.Value) -> (res: query.Value, status: query.Status) {
	built := query.built(h, dels) or_return
	defer query.release(h, built)
	ps := query.items_of(built)
	out := query.make_array(h, len(ps)) or_return
	defer if status != .Ok {
		query.release(h, out)
	}
	for p in ps {
		if path_has_neg_frac(h, p) {
			norm := normalize_set_path(h, state, p) or_return
			query.append_owned(h, &out, norm) or_return
		} else {
			query.append_owned(h, &out, query.retain(p)) or_return
		}
	}
	return out, .Ok
}

@(private, require_results)
jq_set_path :: proc(h: ^query.Heap, state, path, val: query.Value) -> (query.Value, query.Status) {
	cur := state
	if needs_overlay_wrap(h, cur) && path_ends_in_fact(h, path) {
		ov, s := query.overlay_wrap_value(h, cur)
		if s != .Ok {
			query.release(h, val)
			return query.NULL, s
		}
		cur = ov
	}
	if path_has_neg_frac(h, path) {
		norm, ns := normalize_set_path(h, cur, path)
		if ns != .Ok {
			query.release(h, cur)
			query.release(h, val)
			return query.NULL, ns
		}
		defer query.release(h, norm)
		return query.set_path(h, cur, norm, val)
	}
	return query.set_path(h, cur, path, val)
}

@(private, require_results)
jq_del_one :: proc(h: ^query.Heap, state, key: query.Value) -> (query.Value, query.Status) {
	cur := state
	if needs_overlay_wrap(h, cur) && is_fact_step_key(h, key) {
		ov, s := query.overlay_wrap_value(h, cur)
		if s != .Ok {
			return query.NULL, s
		}
		cur = ov
	}
	k := key
	if query.type_of(cur) == .Array {
		k, _ = trunc_index_key(key)
	}
	return query.del_one(h, cur, k)
}

@(private, require_results)
jq_del_paths :: proc(h: ^query.Heap, state, dels: query.Value) -> (query.Value, query.Status) {
	cur := state
	if needs_overlay_wrap(h, cur) && paths_have_fact(h, dels) {
		ov, s := query.overlay_wrap_value(h, cur)
		if s != .Ok {
			return query.NULL, s
		}
		cur = ov
	}
	if paths_have_neg_frac(h, dels) {
		norm, ns := normalize_del_paths(h, cur, dels)
		if ns != .Ok {
			query.release(h, cur)
			return query.NULL, ns
		}
		defer query.release(h, norm)
		return query.del_paths(h, cur, norm)
	}
	return query.del_paths(h, cur, dels)
}

@(private = "file")
raise_step_name_type :: proc(m: ^Machine, prefix: string, v: query.Value) -> query.Status {
	out := make([dynamic]u8, m.h.allocator)
	defer delete(out)
	append(&out, prefix)
	typed(m.h, &out, v)
	return raise_owned_text(m, string(out[:]))
}

// `_fact_step(name)`: builds the fact path step `{"fact": ...}` for `.@(expr)`.
@(private)
v_fact_step :: proc(m: ^Machine, _: ^Builtin, _: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	if !query.is_text(args[0]) {
		return query.NULL, raise_step_name_type(m, "a fact name is a string, not ", args[0])
	}
	name := query.text_of(args[0])
	kind, known := query.fact_named(name)
	if !known {
		return query.NULL, query.fail_unknown_fact(m.h, name)
	}
	return query.fact_key(m.h, kind)
}

// `_attribute_step(name)`: builds the attribute path step `{"fact": "attribute", "name": name}` for `.&[expr]`.
@(private)
v_attribute_step :: proc(m: ^Machine, _: ^Builtin, _: query.Value, args: []query.Value) -> (query.Value, query.Status) {
	if !query.is_text(args[0]) {
		return query.NULL, raise_step_name_type(m, "an attribute name is a string, not ", args[0])
	}
	return query.attribute_key(m.h, query.text_of(args[0]))
}

// `getpath` matching jq 1.8.2: validates every step even when the current value is `null`
// (so `null | getpath([["a"]])` errors instead of returning `null`), and uses `query.places_of` for array[array].
@(private, require_results)
jq_get_path :: proc(h: ^query.Heap, v, path: query.Value) -> (res: query.Value, status: query.Status) {
	if query.type_of(path) != .Array {
		return query.get_path(h, v, path)
	}
	keys := query.built(h, path) or_return
	defer query.release(h, keys)
	ks := query.items_of(keys)
	if len(ks) > query.depth_limit(h) {
		return query.get_path(h, v, keys)
	}
	for k, i in ks {
		if i + 1 < len(ks) {
			if _, _, is_fact := query.fact_step(h, k); is_fact {
				return query.get_path(h, v, keys)
			}
		}
	}
	cur := query.retain(v)
	defer if status != .Ok {
		query.release(h, cur)
	}
	for k in ks {
		next: query.Value
		if query.type_of(cur) == .Array && query.type_of(k) == .Array {
			next = query.places_of(h, cur, k) or_return
		} else if query.type_of(cur) == .Array {
			tk, _ := trunc_index_key(k)
			next = query.get(h, cur, tk) or_return
		} else {
			next = query.get(h, cur, k) or_return
		}
		query.release(h, cur)
		cur = next
	}
	return cur, .Ok
}
