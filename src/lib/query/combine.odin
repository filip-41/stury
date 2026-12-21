package query

import "stury:lib/base/stack"

// Operations that make a container out of others: concatenation, merging, removal, and freezing a constant.

// The elements of array `a` followed by those of array `b`.
@(require_results)
array_concat :: proc(h: ^Heap, a, b: Value) -> (res: Value, status: Status) {
	nb := length_of(h, b)
	if nb == 0 {
		return retain(a), .Ok
	}
	if length_of(h, a) == 0 {
		return retain(b), .Ok
	}
	out := built(h, a) or_return
	defer if status != .Ok {
		release(h, out)
	}
	own_array(h, &out, nb) or_return
	if b.kind == .Array {
		dst, src := (^Array_Block)(out.p), (^Array_Block)(b.p)
		items := array_items(src)
		raw_dst := ([^]Value)(uintptr(dst) + size_of(Array_Block))
		n := dst.len
		for x, i in items {
			raw_dst[n + u32(i)] = retain(x)
		}
		dst.len = n + u32(len(items))
		dst.flags |= src.flags
		return out, .Ok
	}
	c := cursor_open(h, b) or_return
	defer cursor_close(&c)
	for {
		_, x, more := cursor_next(h, &c) or_return
		if !more {
			return out, .Ok
		}
		append_owned(h, &out, x) or_return
	}
}

// The members of object `a` with those of `b` set over them: with `deep`, a member that is an object in both is merged
// in turn, with no recursion.
@(require_results)
object_merge :: proc(h: ^Heap, a, b: Value, deep: bool) -> (res: Value, status: Status) {
	if length_of(h, b) == 0 {
		return retain(a), .Ok
	}
	if length_of(h, a) == 0 {
		return retain(b), .Ok
	}
	if !deep {
		out := built(h, a) or_return
		if s := object_merge_into(h, &out, b); s != .Ok {
			release(h, out)
			return NULL, s
		}
		return out, .Ok
	}
	Merge :: struct {
		into, over, key: Value,
		c:               Cursor,
	}
	st: stack.Small_Stack(Merge, 4)
	defer stack.drain(&st, h, proc(h: ^Heap, m: ^Merge) {
		cursor_close(&m.c)
		release(h, m.into)
		release(h, m.over)
		release(h, m.key)
	})
	push :: proc(h: ^Heap, st: ^stack.Small_Stack(Merge, 4), a, b, key: Value) -> Status {
		into, s := built(h, a)
		c: Cursor
		if s == .Ok {
			c, s = cursor_open(h, b)
		}
		if s == .Ok {
			if ps := small_stack_push(h, st, Merge{into = into, over = b, key = key, c = c}); ps != .Ok {
				cursor_close(&c)
				s = ps
			}
		}
		if s != .Ok {
			release(h, into)
			release(h, b)
			release(h, key)
		}
		return s
	}
	push(h, &st, a, retain(b), ABSENT) or_return
	for {
		m := stack.top(&st)
		k, x, more := cursor_next(h, &m.c) or_return
		if !more {
			done, key := m.into, m.key
			cursor_close(&m.c)
			release(h, m.over)
			stack.pop(&st)
			if stack.len(&st) == 0 {
				return done, .Ok
			}
			object_put(h, &stack.top(&st).into, key, done) or_return
			continue
		}
		if type_of(x) == .Object {
			mine, ms := member(h, m.into, text_of(k))
			if ms != .Ok {
				release(h, k)
				release(h, x)
				return NULL, ms
			}
			if type_of(mine) == .Object {
				if stack.len(&st) > depth_limit(h) {
					release(h, mine)
					release(h, x)
					release(h, k)
					return NULL, fail(h, .Depth, .Merge)
				}
				s := push(h, &st, mine, x, k)
				release(h, mine)
				s or_return
				continue
			}
			release(h, mine)
		}
		object_put(h, &m.into, k, x) or_return
	}
}

// Sets the members of object `b` over the object `acc^` owns, in place when it holds its block alone.
@(require_results)
object_merge_into :: proc(h: ^Heap, acc: ^Value, b: Value) -> Status {
	if length_of(h, b) == 0 {
		return .Ok
	}
	c := cursor_open(h, b) or_return
	defer cursor_close(&c)
	for {
		k, x, more := cursor_next(h, &c) or_return
		if !more {
			return .Ok
		}
		object_put(h, acc, k, x) or_return
	}
}

// The elements of array `a` that equal no element of array `b`, in order.
@(require_results)
array_without :: proc(h: ^Heap, a, b: Value) -> (res: Value, status: Status) {
	na, nb := length_of(h, a), length_of(h, b)
	if nb == 0 || na == 0 {
		return built(h, a)
	}
	out := make_array(h, na) or_return
	defer if status != .Ok {
		release(h, out)
	}
	bv := built(h, b) or_return
	defer release(h, bv)
	bs := items_of(bv)

	idx: Equal_Index
	defer equal_index_destroy(h, &idx)
	if nb > 16 {
		idx = equal_index_init(h, bs, 32) or_return
		for y, i in bs {
			if is_nan_value(y) {
				continue
			}
			hy := hash(h, y) or_return
			_ = equal_index_insert(h, &idx, i, y, hy) or_return
		}
	}

	c := cursor_open(h, a) or_return
	defer cursor_close(&c)
	for {
		_, x, more := cursor_next(h, &c) or_return
		if !more {
			return out, .Ok
		}
		found := false
		s := Status.Ok
		if idx.slots != nil {
			if !is_nan_value(x) {
				hx: u64
				hx, s = hash(h, x)
				if s == .Ok {
					found, s = equal_index_contains(h, &idx, x, hx)
				}
			}
		} else {
			for y in bs {
				found, s = equal(h, x, y)
				if s != .Ok || found {
					break
				}
			}
		}
		if s == .Ok && !found {
			append_owned(h, &out, x) or_return
		} else {
			release(h, x)
			s or_return
		}
	}
}

// `v` as a constant: every container inside it is frozen in place (must be uniquely owned) so no run frees or changes them.
// Strings, documents, and other leaves keep their counts, which the constant never gives back.
// On `.Error`, `v` and all reachable container refcounts/held flags are left untouched.
@(require_results)
freeze :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	out := v
	out.held = false
	if !v.held || (v.kind != .Array && v.kind != .Object) {
		return out, .Ok
	}
	Saved_RC :: struct {
		val: Value,
		rc:  u32,
	}
	alloc := heap_allocator(h)
	saved := make([dynamic]Saved_RC, 0, 8, alloc)
	defer delete(saved)
	st: stack.Small_Stack(Value, 32)
	defer delete(st.dyn)
	defer if status != .Ok {
		for s in saved {
			block_of(s.val).rc = s.rc
		}
	}
	freeze_child :: proc(h: ^Heap, child: Value, st: ^stack.Small_Stack(Value, 32), saved: ^[dynamic]Saved_RC) -> Status {
		if !child.held || (child.kind != .Array && child.kind != .Object) {
			return .Ok
		}
		b := block_of(child)
		if b.rc == FROZEN_RC {
			return .Ok
		}
		if _, err := append(saved, Saved_RC{val = child, rc = b.rc}); err != nil {
			return fail_memory(h)
		}
		b.rc = FROZEN_RC
		return small_stack_push(h, st, child)
	}
	if s := freeze_child(h, v, &st, &saved); s != .Ok {
		return v, s
	}
	for stack.len(&st) > 0 {
		cur := stack.top(&st)^
		stack.pop(&st)
		if cur.kind == .Object {
			for e in object_entries((^Object_Block)(cur.p)) {
				if s := freeze_child(h, e.value, &st, &saved); s != .Ok {
					return v, s
				}
			}
		} else {
			for x in array_items((^Array_Block)(cur.p)) {
				if s := freeze_child(h, x, &st, &saved); s != .Ok {
					return v, s
				}
			}
		}
	}
	for s in saved {
		if s.val.kind == .Object {
			ob := (^Object_Block)(s.val.p)
			for &e in object_entries(ob) {
				e.key.held = false
				e.value.held = false
			}
			ob.flags &= ~BLOCK_HAS_HELD
		} else {
			ab := (^Array_Block)(s.val.p)
			for &x in array_items(ab) {
				x.held = false
			}
			ab.flags &= ~BLOCK_HAS_HELD
		}
	}
	return out, .Ok
}

// The count of a frozen block, which a block reached twice is known by.
@(private = "file")
FROZEN_RC :: max(u32)
