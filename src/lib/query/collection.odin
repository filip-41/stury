package query

import "core:strings"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"

// Whole-collection queries: keys, containment, flattening, and set operations.

@(private)
CONTAINERS :: bit_set[Type]{.Array, .Object}

@(require_results)
keys_of :: proc(h: ^Heap, v: Value, sorted := true) -> (res: Value, status: Status) #no_bounds_check {
	t := type_of(v)
	if t != .Array && t != .Object {
		return NULL, fail(h, .Types, .Keys, v)
	}
	n := length_of(h, v)
	out := make_array(h, n) or_return
	defer if status != .Ok {
		release(h, out)
	}
	if t == .Array {
		dst := (^Array_Block)(out.p)
		raw_dst := ([^]Value)(uintptr(dst) + size_of(Array_Block))
		for i in 0 ..< n {
			raw_dst[i] = int_value(i64(i))
		}
		dst.len = u32(n)
		return out, .Ok
	}
	if v.kind == .Object {
		entries := entries_of(v)
		dst := (^Array_Block)(out.p)
		raw_dst := ([^]Value)(uintptr(dst) + size_of(Array_Block))
		flags := u8(0)
		for e, i in entries {
			k := retain(e.key)
			raw_dst[i] = k
			if k.held {
				flags |= BLOCK_HAS_HELD
			}
		}
		dst.len, dst.flags = u32(len(entries)), flags
	} else {
		c := cursor_open(h, v) or_return
		defer cursor_close(&c)
		if c.of.kind == .Node && c.children.once && c.children.keys_n == 0 {
			d := (^Doc_Block)(c.of.p)
			nodes := raw_data(d.doc.nodes)
			cont := nodes[c.children.container]
			if cont.spelling & tape.CONTAINER_PARTIAL == 0 {
				dst := (^Array_Block)(out.p)
				raw_dst := ([^]Value)(uintptr(dst) + size_of(Array_Block))
				at := c.children.next
				end := c.children.container + tape.Node_Index(cont.n)
				k := u32(0)
				direct_refs := u32(0)
				flags := u8(0)
				for at < end {
					kt, vt := nodes[at], nodes[at + 1]
					key_at := at
					at = (at + 1) + (tape.Node_Index(vt.n) if vt.kind > .Plain else 1)
					if kt.role == .Key && u8(kt.kind) - u8(tape.Kind.String) <= 1 && kt.n > 0 && kt.spelling & tape.SPELLING_DECODE == 0 {
						raw_dst[k] = {p = d, n = u32(key_at), kind = .Node, held = true}
						direct_refs += 1
						flags |= BLOCK_HAS_HELD
					} else {
						kv, ks := key_value(h, d, key_at)
						if ks != .Ok {
							d.rc += direct_refs
							dst.len, dst.flags = k, flags
							return NULL, ks
						}
						raw_dst[k] = kv
						if kv.held {
							flags |= BLOCK_HAS_HELD
						}
					}
					k += 1
				}
				d.rc += direct_refs
				dst.len, dst.flags = k, flags
				if sorted {
					sort_keys_cached(h, items_of(out))
				}
				return out, .Ok
			}
		}
		for {
			k, x, more, s := cursor_next(h, &c)
			release(h, x)
			if s != .Ok {
				return NULL, s
			}
			if !more {
				break
			}
			append_owned(h, &out, k) or_return
		}
	}
	if sorted {
		sort_keys_cached(h, items_of(out))
	}
	return out, .Ok
}

// Sorts string `keys` in place, caching `text_of` spans for large slices so pdqsort avoids per-comparison `Doc_Block` indirection.
@(private = "file")
sort_keys_cached :: proc(h: ^Heap, keys: []Value) {
	if len(keys) <= 32 {
		sort_texts(keys)
		return
	}
	Key_Span :: struct {
		s: string,
		v: Value,
	}
	alloc := heap_allocator(h)
	spans, err := make([]Key_Span, len(keys), alloc)
	if err != nil {
		sort_texts(keys)
		return
	}
	defer delete(spans, alloc)
	for k, i in keys {
		spans[i] = {text_of(k), k}
	}
	base_sort.by(spans, proc(a, b: Key_Span) -> bool {
		return a.s < b.s
	})
	for sp, i in spans {
		keys[i] = sp.v
	}
}

@(require_results)
contains :: proc(h: ^Heap, a, b: Value) -> (res: bool, status: Status) {
	ta, tb := type_of(a), type_of(b)
	if !same_type(ta, tb) {
		return false, fail(h, .Types, .Contains, a, b)
	}
	if ta == .Array && length_of(h, a) >= GROUP_MIN && length_of(h, b) >= GROUP_MIN {
		return contains_large_arrays(h, a, b)
	}
	return contained(h, a, b)
}

// Fast path for `contains` on two large arrays (`len >= GROUP_MIN`): indexes all scalars of `a` in one
// hash set via `hash_scalar`, falling back to substring or recursive containment only on misses or containers.
@(private = "file", require_results)
contains_large_arrays :: proc(h: ^Heap, a, b: Value) -> (res: bool, status: Status) #no_bounds_check {
	av := built(h, a) or_return
	defer release(h, av)
	bv := built(h, b) or_return
	defer release(h, bv)
	xs, ys := items_of(av), items_of(bv)
	alloc := heap_allocator(h)
	size := 128
	for size < 2 * len(xs) {
		size <<= 1
	}
	slots := make([]u32, size, alloc)
	hashes := make([]u64, len(xs), alloc)
	defer delete(slots, alloc)
	defer delete(hashes, alloc)
	if slots == nil || hashes == nil {
		return false, fail_memory(h)
	}
	strs := make([dynamic]string, 0, 0, alloc)
	defer delete(strs)
	others := make([dynamic]Value, 0, 0, alloc)
	defer delete(others)
	mask := size - 1
	for x, i in xs {
		t := type_of(x)
		if t in CONTAINERS {
			if _, err := append(&others, x); err != nil {
				return false, fail_memory(h)
			}
			continue
		}
		if t == .Number && is_nan_value(x) {
			continue
		}
		hx := hash_scalar(x, h.seed)
		hashes[i] = hx
		for at := int(hx) & mask; ; at = (at + 1) & mask {
			j := int(slots[at]) - 1
			if j < 0 {
				slots[at] = u32(i + 1)
				if t == .String {
					if _, err := append(&strs, text_of(x)); err != nil {
						return false, fail_memory(h)
					}
				}
				break
			}
			if hashes[j] == hx && (equal(h, xs[j], x) or_return) {
				break
			}
		}
	}
	for y in ys {
		yt := type_of(y)
		if yt in CONTAINERS {
			matched := false
			for ax in others {
				if type_of(ax) == yt && (contained(h, ax, y) or_return) {
					matched = true
					break
				}
			}
			if !matched {
				return false, .Ok
			}
			continue
		}
		if yt == .Number && is_nan_value(y) {
			return false, .Ok
		}
		hy := hash_scalar(y, h.seed)
		found := false
		for at := int(hy) & mask; ; at = (at + 1) & mask {
			j := int(slots[at]) - 1
			if j < 0 {
				break
			}
			if hashes[j] == hy && (equal(h, xs[j], y) or_return) {
				found = true
				break
			}
		}
		if found {
			continue
		}
		if yt == .String {
			sy := text_of(y)
			for sx in strs {
				if strings.contains(sx, sy) {
					found = true
					break
				}
			}
		}
		if !found {
			return false, .Ok
		}
	}
	return true, .Ok
}

@(private = "file")
same_type :: proc(a, b: Type) -> bool {
	null :: bit_set[Type]{.Null, .Absent}
	boolean :: bit_set[Type]{.False, .True}
	return a == b || (a in null && b in null) || (a in boolean && b in boolean)
}

@(private = "file")
contained :: proc(h: ^Heap, a, b: Value) -> (res: bool, status: Status) {
	Check :: struct {
		a, b, keys: Value,
		i, j:       int,
	}
	pop_check :: proc(h: ^Heap, stack: ^[dynamic]Check) {
		x := pop(stack)
		release(h, x.a)
		release(h, x.b)
		release(h, x.keys)
	}
	stack := make([dynamic]Check, 0, 8, heap_allocator(h))
	defer {
		for len(stack) > 0 {
			pop_check(h, &stack)
		}
		delete(stack)
	}
	open :: proc(h: ^Heap, stack: ^[dynamic]Check, a, b: Value) -> (done, res: bool, status: Status) {
		if len(stack) >= depth_limit(h) {
			release(h, a)
			release(h, b)
			return true, false, fail(h, .Depth, .Contains)
		}
		ta := type_of(a)
		if !same_type(ta, type_of(b)) {
			release(h, a)
			release(h, b)
			return true, false, .Ok
		}
		#partial switch ta {
		case .Array:
			x, xs := built(h, a)
			y, ys := built(h, b)
			release(h, a)
			release(h, b)
			if xs != .Ok || ys != .Ok {
				release(h, x)
				release(h, y)
				return true, false, xs if xs != .Ok else ys
			}
			if _, err := append(stack, Check{a = x, b = y}); err != nil {
				release(h, x)
				release(h, y)
				return true, false, fail_memory(h)
			}
			return false, false, .Ok
		case .Object:
			keys, s := keys_of(h, b, false)
			if s != .Ok {
				release(h, a)
				release(h, b)
				return true, false, s
			}
			if _, err := append(stack, Check{a = a, b = b, keys = keys}); err != nil {
				release(h, a)
				release(h, b)
				release(h, keys)
				return true, false, fail_memory(h)
			}
			return false, false, .Ok
		case .String:
			r := strings.contains(text_of(a), text_of(b))
			release(h, a)
			release(h, b)
			return true, r, .Ok
		}
		r, s := equal(h, a, b)
		release(h, a)
		release(h, b)
		return true, r, s
	}
	done, r := open(h, &stack, retain(a), retain(b)) or_return
	if done {
		return r, .Ok
	}
	have := false
	for len(stack) > 0 {
		c := &stack[len(stack) - 1]
		if type_of(c.b) == .Array {
			xs, ys := items_of(c.a), items_of(c.b)
			if have {
				have = false
				if r { c.i, c.j = c.i + 1, 0 } else { c.j += 1 }
			}
			if c.i >= len(ys) || c.j >= len(xs) {
				r, have = c.i >= len(ys), true
				pop_check(h, &stack)
				continue
			}
			if d, dr := open(h, &stack, retain(xs[c.j]), retain(ys[c.i])) or_return; d {
				r, have = dr, true
			}
			continue
		}
		keys := items_of(c.keys)
		if have {
			have = false
			c.i = (c.i + 1) if r else (len(keys) + 1)
		}
		if c.i >= len(keys) {
			r, have = c.i == len(keys), true
			pop_check(h, &stack)
			continue
		}
		k := text_of(keys[c.i])
		x := member(h, c.a, k) or_return
		if x.kind == .Absent {
			r, have = false, true
			pop_check(h, &stack)
			continue
		}
		y, ys := member(h, c.b, k)
		if ys != .Ok {
			release(h, x)
			return false, ys
		}
		if d, dr := open(h, &stack, x, y) or_return; d {
			r, have = dr, true
		}
	}
	return r, .Ok
}

@(require_results)
flatten :: proc(h: ^Heap, v: Value, depth: int) -> (res: Value, status: Status) {
	if t := type_of(v); t != .Array && t != .Object {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	Level :: struct { c: Cursor, of: Value, depth: int }
	push_level :: proc(h: ^Heap, stack: ^[dynamic]Level, x: Value, d: int) -> Status {
		c, s := cursor_open(h, x)
		if s != .Ok {
			release(h, x)
			return s
		}
		if _, err := append(stack, Level{c, x, d}); err != nil {
			cursor_close(&c)
			release(h, x)
			return fail_memory(h)
		}
		return .Ok
	}
	out := make_array(h, length_of(h, v)) or_return
	defer if status != .Ok {
		release(h, out)
	}
	stack := make([dynamic]Level, 0, 8, heap_allocator(h))
	defer {
		for &l in stack {
			cursor_close(&l.c)
			release(h, l.of)
		}
		delete(stack)
	}
	push_level(h, &stack, retain(v), depth) or_return
	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		key, x, more, s := cursor_next(h, &top.c)
		release(h, key)
		if s != .Ok {
			return NULL, s
		}
		if !more {
			l := pop(&stack)
			cursor_close(&l.c)
			release(h, l.of)
			continue
		}
		if type_of(x) == .Array && top.depth != 0 {
			if len(stack) > depth_limit(h) {
				release(h, x)
				return NULL, fail(h, .Depth, .Iterate)
			}
			push_level(h, &stack, x, top.depth - 1 if top.depth > 0 else -1) or_return
			continue
		}
		append_owned(h, &out, x) or_return
	}
	return out, .Ok
}

Set_Op :: enum u8 { Union, Intersect, Except, Distinct }

@(require_results)
set_of :: proc(h: ^Heap, a, b: Value, op: Set_Op, coll := JSON_ORDER) -> (res: Value, status: Status) {
	if type_of(a) != .Array || (op != .Distinct && type_of(b) != .Array) {
		return NULL, fail(h, .Types, .Set, a, b)
	}
	if op == .Distinct {
		return runs_by(h, a, ABSENT, .First, coll)
	}
	if op == .Union {
		both := array_concat(h, a, b) or_return
		defer release(h, both)
		return runs_by(h, both, ABSENT, .First, coll)
	}
	ua := runs_by(h, a, ABSENT, .First, coll) or_return
	defer release(h, ua)
	if op == .Except {
		return array_without(h, ua, b)
	}
	only_a := array_without(h, ua, b) or_return
	defer release(h, only_a)
	return array_without(h, ua, only_a)
}

// First-appearance-ordered set operation (`.Distinct`, `.Union`, `.Intersect`, `.Except`) over arrays `a` (and `b`),
// using `Value_Set` configured with `mode`. Optional `steps` debits once per visited element.
@(require_results)
set_ordered :: proc(
	h: ^Heap,
	a, b: Value,
	op: Set_Op,
	mode: Key_Mode = {},
	steps: ^Step_Budget = nil,
) -> (res: Value, status: Status) {
	if type_of(a) != .Array || (op != .Distinct && type_of(b) != .Array) {
		return NULL, fail(h, .Types, .Set, a, b)
	}
	out := make_array(h, 0) or_return
	defer if status != .Ok {
		release(h, out)
	}
	seen_out: Value_Set
	value_set_init(&seen_out, h, mode)
	defer value_set_destroy(&seen_out)

	seen_b: Value_Set
	has_seen_b := op == .Intersect || op == .Except
	if has_seen_b {
		value_set_init(&seen_b, h, mode)
	}
	defer if has_seen_b {
		value_set_destroy(&seen_b)
	}
	if has_seen_b {
		c := cursor_open(h, b) or_return
		defer cursor_close(&c)
		for {
			step_budget_charge(h, steps, .Set) or_return
			k, x, more, nst := cursor_next(h, &c)
			release(h, k)
			if nst != .Ok {
				release(h, x)
				return NULL, nst
			}
			if !more {
				break
			}
			_, _, ast := value_set_add(&seen_b, x)
			release(h, x)
			if ast != .Ok {
				return NULL, ast
			}
		}
	}

	emit_unique_from :: proc(
		h: ^Heap,
		arr: Value,
		out: ^Value,
		seen_out, seen_b: ^Value_Set,
		op: Set_Op,
		steps: ^Step_Budget,
	) -> Status {
		c := cursor_open(h, arr) or_return
		defer cursor_close(&c)
		for {
			step_budget_charge(h, steps, .Set) or_return
			k, x, more, nst := cursor_next(h, &c)
			release(h, k)
			if nst != .Ok {
				release(h, x)
				return nst
			}
			if !more {
				return .Ok
			}
			if seen_b != nil {
				_, found, fst := value_set_find(seen_b, x)
				if fst != .Ok || (op == .Intersect && !found) || (op == .Except && found) {
					release(h, x)
					if fst != .Ok {
						return fst
					}
					continue
				}
			}
			_, added, ast := value_set_add(seen_out, x)
			if ast != .Ok {
				release(h, x)
				return ast
			}
			if added {
				append_owned(h, out, x) or_return
			} else {
				release(h, x)
			}
		}
	}

	emit_unique_from(h, a, &out, &seen_out, &seen_b if has_seen_b else nil, op, steps) or_return
	if op == .Union {
		emit_unique_from(h, b, &out, &seen_out, nil, op, steps) or_return
	}
	return out, .Ok
}

// Fresh array of all values of an array or object `v` in iteration order.
@(require_results)
values_of :: proc(h: ^Heap, v: Value, steps: ^Step_Budget = nil) -> (res: Value, status: Status) {
	t := type_of(v)
	if t != .Object && t != .Array {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	out := make_array(h, length_of(h, v)) or_return
	defer if status != .Ok {
		release(h, out)
	}
	if v.kind == .Array {
		for x in items_of(v) {
			step_budget_charge(h, steps, .Iterate) or_return
			append_owned(h, &out, retain(x)) or_return
		}
		return out, .Ok
	}
	if v.kind == .Object {
		for e in entries_of(v) {
			step_budget_charge(h, steps, .Iterate) or_return
			append_owned(h, &out, retain(e.value)) or_return
		}
		return out, .Ok
	}
	c := cursor_open(h, v) or_return
	defer cursor_close(&c)
	for {
		step_budget_charge(h, steps, .Iterate) or_return
		k, x, more, nst := cursor_next(h, &c)
		release(h, k)
		if nst != .Ok {
			release(h, x)
			return NULL, nst
		}
		if !more {
			break
		}
		append_owned(h, &out, x) or_return
	}
	return out, .Ok
}

// Array of `{key, value}` objects for every member of object `v` in iteration order.
@(require_results)
entries_array :: proc(h: ^Heap, v: Value, steps: ^Step_Budget = nil) -> (res: Value, status: Status) {
	if type_of(v) != .Object {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	out := make_array(h, length_of(h, v)) or_return
	defer if status != .Ok {
		release(h, out)
	}
	c := cursor_open(h, v) or_return
	defer cursor_close(&c)
	for {
		step_budget_charge(h, steps, .Iterate) or_return
		k, x, more, nst := cursor_next(h, &c)
		if nst != .Ok {
			release(h, k)
			release(h, x)
			return NULL, nst
		}
		if !more {
			release(h, k)
			release(h, x)
			break
		}
		rec, rst := make_object(h, 2)
		if rst != .Ok {
			release(h, k)
			release(h, x)
			return NULL, rst
		}
		if ps := object_put_fresh(h, &rec, text_borrowed("key"), k); ps != .Ok {
			release(h, x)
			release(h, rec)
			return NULL, ps
		}
		if ps := object_put_fresh(h, &rec, text_borrowed("value"), x); ps != .Ok {
			release(h, rec)
			return NULL, ps
		}
		append_owned(h, &out, rec) or_return
	}
	return out, .Ok
}

// Why `object_from_entries` stopped; the culprit is the record, or its key for `.Key_Not_String`.
Entries_Fault :: enum u8 {
	None,
	Not_Object,
	No_Key,
	Key_Not_String,
}

// Object from the `{key, value}` records of array `v`, the inverse of `entries_array`. Builds like an object
// literal: a record without `value` is skipped and a repeated key keeps its first position with the last value.
// A malformed record stops the build with `fault` set and `culprit` owned by the caller.
@(require_results)
object_from_entries :: proc(h: ^Heap, v: Value, steps: ^Step_Budget = nil) -> (res: Value, fault: Entries_Fault, culprit: Value, status: Status) {
	out := make_object(h, length_of(h, v)) or_return
	defer if status != .Ok || fault != .None {
		release(h, out)
	}
	c := cursor_open(h, v) or_return
	defer cursor_close(&c)
	for {
		step_budget_charge(h, steps, .Iterate) or_return
		k, rec, more, nst := cursor_next(h, &c)
		release(h, k)
		if nst != .Ok || !more {
			release(h, rec)
			if nst != .Ok { return NULL, .None, ABSENT, nst }
			return out, .None, ABSENT, .Ok
		}
		if type_of(rec) != .Object { return NULL, .Not_Object, rec, .Ok }
		key, kst := member(h, rec, "key")
		if kst != .Ok || key.kind == .Absent {
			if kst == .Ok { return NULL, .No_Key, rec, .Ok }
			release(h, rec)
			return NULL, .None, ABSENT, kst
		}
		if type_of(key) != .String {
			release(h, rec)
			return NULL, .Key_Not_String, key, .Ok
		}
		x, xst := member(h, rec, "value")
		release(h, rec)
		if xst != .Ok || x.kind == .Absent {
			release(h, key)
			if xst != .Ok { return NULL, .None, ABSENT, xst }
			continue
		}
		if key.kind != .String {
			name, tst := text_value(h, text_of(key))
			release(h, key)
			if tst != .Ok {
				release(h, x)
				return NULL, .None, ABSENT, tst
			}
			key = name
		}
		object_put(h, &out, key, x) or_return
	}
}

// Fresh array containing the elements of array `v` in reverse order.
@(require_results)
array_reverse :: proc(h: ^Heap, v: Value, steps: ^Step_Budget = nil) -> (res: Value, status: Status) {
	if type_of(v) != .Array {
		return NULL, fail(h, .Types, .Iterate, v)
	}
	if v.kind == .Array {
		items := items_of(v)
		out := make_array(h, len(items)) or_return
		defer if status != .Ok {
			release(h, out)
		}
		for i := len(items) - 1; i >= 0; i -= 1 {
			step_budget_charge(h, steps, .Iterate) or_return
			append_owned(h, &out, retain(items[i])) or_return
		}
		return out, .Ok
	}
	out := values_of(h, v, steps) or_return
	items := items_of(out)
	for i, j := 0, len(items) - 1; i < j; i, j = i + 1, j - 1 {
		items[i], items[j] = items[j], items[i]
	}
	return out, .Ok
}
