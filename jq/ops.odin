package jq

import "core:math"
import "stury:lib/query"

// jq's operators over the engine's values: which engine operation each operand type pair takes, and jq's order.

// `a op b` for an arithmetic or comparison operator.
@(private, require_results)
binary_value :: proc(h: ^query.Heap, op: Op, a, b: query.Value) -> (res: query.Value, status: query.Status) {
	#partial switch op {
	case .Add:
		return add_values(h, a, b)
	case .Sub:
		return sub_values(h, a, b)
	case .Mul:
		return mul_values(h, a, b)
	case .Div:
		return div_values(h, a, b)
	case .Mod:
		if query.is_number(a) && query.is_number(b) {
			return query.num_rem(h, a, b, true)
		}
		return query.NULL, query.fail(h, .Types, .Remainder, a, b)
	case .Eq, .Ne:
		same := jq_equal(h, a, b) or_return
		return query.bool_value(same == (op == .Eq)), .Ok
	}
	r := query.compare(h, a, b) or_return
	#partial switch op {
	case .Lt:
		return query.bool_value(r < 0), .Ok
	case .Le:
		return query.bool_value(r <= 0), .Ok
	case .Gt:
		return query.bool_value(r > 0), .Ok
	}
	return query.bool_value(r >= 0), .Ok
}

@(private, require_results)
add_values :: proc(h: ^query.Heap, a, b: query.Value) -> (res: query.Value, status: query.Status) {
	if a.kind == .Int && b.kind == .Int {
		return query.num_add(h, a, b)
	}
	ta, tb := query.type_of(a), query.type_of(b)
	switch {
	case ta == .Null || ta == .Absent:
		return query.retain(b), .Ok
	case tb == .Null || tb == .Absent:
		return query.retain(a), .Ok
	case ta == .Number && tb == .Number:
		return query.num_add(h, a, b)
	case ta == .String && tb == .String:
		return query.text_concat(h, a, b)
	case ta == .Bytes && tb == .Bytes:
		return query.bytes_concat(h, a, b)
	case ta == .Array && tb == .Array:
		return query.array_concat(h, a, b)
	case ta == .Object && tb == .Object:
		return query.object_merge(h, a, b, false)
	}
	return query.NULL, query.fail(h, .Types, .Add, a, b)
}

@(private, require_results)
sub_values :: proc(h: ^query.Heap, a, b: query.Value) -> (res: query.Value, status: query.Status) {
	ta, tb := query.type_of(a), query.type_of(b)
	switch {
	case ta == .Number && tb == .Number:
		return query.num_sub(h, a, b)
	case ta == .Array && tb == .Array:
		return query.array_without(h, a, b)
	}
	return query.NULL, query.fail(h, .Types, .Subtract, a, b)
}

@(private, require_results)
mul_values :: proc(h: ^query.Heap, a, b: query.Value) -> (res: query.Value, status: query.Status) {
	ta, tb := query.type_of(a), query.type_of(b)
	switch {
	case ta == .Number && tb == .Number:
		return query.num_mul(h, a, b)
	case ta == .String && tb == .Number:
		return repeat_text(h, a, b)
	case ta == .Number && tb == .String:
		return repeat_text(h, b, a)
	case ta == .Object && tb == .Object:
		return query.object_merge(h, a, b, true)
	}
	return query.NULL, query.fail(h, .Types, .Multiply, a, b)
}

// String `s` repeated `n` times, rounded down: null for a negative count or NaN, empty below 1.
@(private, require_results)
repeat_text :: proc(h: ^query.Heap, s, n: query.Value) -> (res: query.Value, status: query.Status) {
	f := query.as_f64(n)
	if math.is_nan(f) || f < 0 {
		return query.NULL, .Ok
	}
	if f < 1 || len(query.text_of(s)) == 0 {
		return query.text_borrowed(""), .Ok
	}
	if f64(len(query.text_of(s))) * math.floor(f) > f64(max(i32)) {
		return query.NULL, query.fail(h, .Range, .Repeat, s, n, "Repeat string result too long")
	}
	return query.text_repeat(h, s, int(min(f, f64(max(i32)))))
}

@(private, require_results)
div_values :: proc(h: ^query.Heap, a, b: query.Value) -> (res: query.Value, status: query.Status) {
	ta, tb := query.type_of(a), query.type_of(b)
	switch {
	case ta == .Number && tb == .Number:
		return query.num_div(h, a, b)
	case ta == .String && tb == .String:
		return query.text_split(h, a, query.text_of(b))
	}
	return query.NULL, query.fail(h, .Types, .Divide, a, b)
}

// Equality matching jq 1.8.2's depth threshold: when `query.equal` returns false on two non-empty
// containers of the same type and length, check whether a mismatch occurred past `depth_limit(h)`.
@(private, require_results)
jq_equal :: proc(h: ^query.Heap, a, b: query.Value) -> (same: bool, status: query.Status) {
	same = query.equal(h, a, b) or_return
	if same {
		return true, .Ok
	}
	ta := query.type_of(a)
	if (ta == .Array || ta == .Object) && query.type_of(b) == ta {
		na := query.length_of(h, a)
		if na > 0 && na == query.length_of(h, b) {
			check_equal_depth(h, a, b) or_return
		}
	}
	return false, .Ok
}

@(private = "file")
check_equal_depth :: proc(h: ^query.Heap, a, b: query.Value) -> query.Status {
	Frame :: struct {
		a, b:       query.Value,
		c:          query.Cursor,
		i, n:       int,
		has_cursor: bool,
	}
	drop :: proc(h: ^query.Heap, f: ^Frame) {
		if f.has_cursor {
			query.cursor_close(&f.c)
		}
		query.release(h, f.a)
		query.release(h, f.b)
		f^ = {}
	}
	push_pair :: proc(h: ^query.Heap, st: ^[dynamic]Frame, x, y: query.Value) -> query.Status {
		f := Frame{a = x, b = y, n = query.length_of(h, x)}
		if (x.kind == .Node || x.kind == .Overlay) && query.type_of(x) == .Object {
			c, s := query.cursor_open(h, x)
			if s != .Ok {
				query.release(h, x)
				query.release(h, y)
				return s
			}
			f.c, f.has_cursor = c, true
		}
		append(st, f)
		return .Ok
	}
	limit := query.depth_limit(h)
	st := make([dynamic]Frame, 0, 16, h.allocator)
	defer {
		for &f in st {
			drop(h, &f)
		}
		delete(st)
	}
	push_pair(h, &st, query.retain(a), query.retain(b)) or_return
	for len(st) > 0 {
		f := &st[len(st) - 1]
		x, y: query.Value
		if query.type_of(f.a) == .Array {
			if f.i >= f.n {
				drop(h, f)
				pop(&st)
				continue
			}
			if f.a.kind == .Array {
				x = query.retain(query.items_of(f.a)[f.i])
			} else {
				x = query.element(h, f.a, f.i) or_return
			}
			if f.b.kind == .Array {
				y = query.retain(query.items_of(f.b)[f.i])
			} else {
				ys: query.Status
				y, ys = query.element(h, f.b, f.i)
				if ys != .Ok {
					query.release(h, x)
					return ys
				}
			}
			f.i += 1
		} else if f.a.kind == .Object {
			if f.i >= f.n {
				drop(h, f)
				pop(&st)
				continue
			}
			e := query.entries_of(f.a)[f.i]
			f.i += 1
			y = query.member(h, f.b, query.text_of(e.key)) or_return
			if y.kind == .Absent {
				return .Ok
			}
			x = query.retain(e.value)
		} else {
			k, vx, more := query.cursor_next(h, &f.c) or_return
			if !more {
				drop(h, f)
				pop(&st)
				continue
			}
			ys: query.Status
			y, ys = query.member(h, f.b, query.text_of(k))
			query.release(h, k)
			if ys != .Ok {
				query.release(h, vx)
				return ys
			}
			if y.kind == .Absent {
				query.release(h, vx)
				return .Ok
			}
			x = vx
		}
		if len(st) > limit {
			query.release(h, x)
			query.release(h, y)
			return query.fail(h, .Depth, .Equal)
		}
		tx, ty := query.type_of(x), query.type_of(y)
		if tx != ty {
			query.release(h, x)
			query.release(h, y)
			return .Ok
		}
		if tx == .Array || tx == .Object {
			if x.kind == y.kind && x.p == y.p && (x.kind != .Node || x.n == y.n) && (x.kind != .Overlay || x.n == y.n) {
				query.release(h, x)
				query.release(h, y)
				continue
			}
			nx := query.length_of(h, x)
			if nx != query.length_of(h, y) {
				query.release(h, x)
				query.release(h, y)
				return .Ok
			}
			if nx == 0 {
				query.release(h, x)
				query.release(h, y)
				continue
			}
			push_pair(h, &st, x, y) or_return
			continue
		}
		eq, es := query.equal(h, x, y)
		query.release(h, x)
		query.release(h, y)
		if es != .Ok {
			return es
		}
		if !eq {
			return .Ok
		}
	}
	return .Ok
}
