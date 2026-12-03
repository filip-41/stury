package query

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Order, equality and hashing of values, with no recursion over their depth.

Collation :: struct {
	rank: [Type]u8,
}

JSON_ORDER :: Collation{
	rank = {.Absent = 0, .Null = 1, .False = 2, .True = 3, .Number = 4, .String = 5, .Bytes = 6, .Array = 7, .Object = 8},
}

// Unsigned lexicographic comparison of raw byte slices `a` and `b`: -1, 0, or 1.
compare_bytes :: #force_inline proc "contextless" (a, b: []u8) -> int {
	n := min(len(a), len(b))
	if n > 0 {
		if c := runtime.memory_compare(raw_data(a), raw_data(b), n); c != 0 {
			return -1 if c < 0 else 1
		}
	}
	return int(len(a) > len(b)) - int(len(a) < len(b))
}

// Inline stack with dynamic spill for iterative traversals (`equal`, `hash`).
@(private)
Small_Stack :: struct($T: typeid, $N: int) {
	buf: [N]T,
	sp:  int,
	dyn: [dynamic]T,
}

@(private)
small_stack_len :: #force_inline proc "contextless" (s: ^Small_Stack($T, $N)) -> int {
	return s.sp + len(s.dyn)
}

@(private)
small_stack_top :: #force_inline proc "contextless" (s: ^Small_Stack($T, $N)) -> ^T #no_bounds_check {
	return &s.dyn[len(s.dyn) - 1] if len(s.dyn) > 0 else &s.buf[s.sp - 1]
}

@(private)
small_stack_push :: #force_inline proc(h: ^Heap, s: ^Small_Stack($T, $N), item: T) -> Status #no_bounds_check {
	if len(s.dyn) == 0 && s.sp < N {
		s.buf[s.sp] = item
		s.sp += 1
		return .Ok
	}
	if s.dyn.allocator.procedure == nil {
		dyn, derr := make([dynamic]T, 0, 2 * N, heap_allocator(h))
		if derr != nil {
			return fail_memory(h)
		}
		s.dyn = dyn
	}
	if _, err := append(&s.dyn, item); err != nil {
		return fail_memory(h)
	}
	return .Ok
}

@(private)
small_stack_pop :: #force_inline proc(s: ^Small_Stack($T, $N)) {
	if len(s.dyn) > 0 {
		pop(&s.dyn)
	} else {
		s.sp -= 1
	}
}

@(private)
Compare_Frame :: struct {
	a, b: Value,
	i:    int,
	keys: [dynamic]Value,
}

@(require_results)
compare :: proc(h: ^Heap, a, b: Value, coll := JSON_ORDER) -> (res: int, status: Status) {
	return compare_below(h, a, b, coll, 0)
}

@(private)
compare_below :: proc(h: ^Heap, a, b: Value, coll: Collation, below: int) -> (res: int, status: Status) {
	if h.err.kind != .None {
		earlier := take_error(h)
		defer keep_earlier_error(h, &earlier)
		return compare_below(h, a, b, coll, below)
	}
	res, status = compare_walk(h, a, b, coll, below)
	if status == .Ok && h.err.kind == .Memory {
		return 0, .Error
	}
	return
}

// Puts back the error `earlier`, set aside while a call ran, unless the call raised its own.
@(private, cold)
keep_earlier_error :: proc(h: ^Heap, earlier: ^Error) {
	if h.err.kind == .None {
		h.err = earlier^
	} else {
		destroy_error(h, earlier)
	}
}

@(private)
compare_walk :: proc(h: ^Heap, a, b: Value, coll: Collation, below: int) -> (res: int, status: Status) {
	r, open := compare_head(h, a, b, coll)
	if !open {
		return r, .Ok
	}
	if h.err.kind == .Memory {
		return 0, .Error
	}
	if r, open = compare_flat(h, a, b, coll); !open {
		return r, .Ok
	}
	if h.err.kind == .Memory {
		return 0, .Error
	}
	stack, serr := make([dynamic]Compare_Frame, 0, 8, heap_allocator(h))
	if serr != nil {
		return 0, fail_memory(h)
	}
	defer {
		for &f in stack {
			drop_frame(h, &f)
		}
		delete(stack)
	}
	push_frame(h, &stack, retain(a), retain(b)) or_return
	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		x, y: Value
		if type_of(f.a) == .Array {
			na, nb := length_of(h, f.a), length_of(h, f.b)
			if f.i >= min(na, nb) {
				if na != nb {
					return int(na > nb) - int(na < nb), .Ok
				}
				drop_frame(h, f)
				pop(&stack)
				continue
			}
			x = element(h, f.a, f.i) or_return
			y = element(h, f.b, f.i) or_return
		} else {
			if f.i == 0 {
				if r = compare_keys(h, f) or_return; r != 0 {
					return r, .Ok
				}
			}
			if f.i >= len(f.keys) {
				drop_frame(h, f)
				pop(&stack)
				continue
			}
			k := text_of(f.keys[f.i])
			x = member(h, f.a, k) or_return
			y = member(h, f.b, k) or_return
		}
		f.i += 1
		r, open = compare_head(h, x, y, coll)
		if open {
			if h.err.kind == .Memory {
				release(h, x)
				release(h, y)
				return 0, .Error
			}
			if len(stack) + below > depth_limit(h) {
				release(h, x)
				release(h, y)
				return 0, fail(h, .Depth, .Compare)
			}
			push_frame(h, &stack, x, y) or_return
			continue
		}
		release(h, x)
		release(h, y)
		if r != 0 {
			return r, .Ok
		}
	}
	return 0, .Ok
}

@(private)
compare_flat :: proc(h: ^Heap, a, b: Value, coll: Collation) -> (int, bool) #no_bounds_check {
	if a.kind != .Array || b.kind != .Array {
		return 0, true
	}
	xs, ys := items_of(a), items_of(b)
	for i in 0 ..< min(len(xs), len(ys)) {
		r, open := compare_head(h, xs[i], ys[i], coll)
		if open {
			return 0, true
		}
		if r != 0 {
			return r, false
		}
	}
	return int(len(xs) > len(ys)) - int(len(xs) < len(ys)), false
}

@(private)
compare_head :: proc(h: ^Heap, a, b: Value, coll: Collation) -> (int, bool) {
	ta, tb := type_of(a), type_of(b)
	ra, rb := coll.rank[ta], coll.rank[tb]
	if ra != rb {
		return int(ra > rb) - int(ra < rb), false
	}
	if ta != tb {
		return 0, false
	}
	#partial switch ta {
	case .Number:
		r := compare_numbers(h, a, b)
		if r == 0 && h.err.kind == .Memory {
			return 0, true
		}
		return r, false
	case .String:        x, y := text_of(a), text_of(b); return int(x > y) - int(x < y), false
	case .Bytes:         return compare_bytes(bytes_of(a), bytes_of(b)), false
	case .Array, .Object: return 0, true
	}
	return 0, false
}

@(private)
push_frame :: proc(h: ^Heap, stack: ^[dynamic]Compare_Frame, a, b: Value) -> Status {
	if _, err := append(stack, Compare_Frame{a = a, b = b}); err != nil {
		release(h, a)
		release(h, b)
		return fail_memory(h)
	}
	return .Ok
}

@(private)
drop_frame :: proc(h: ^Heap, f: ^Compare_Frame) {
	release(h, f.a)
	release(h, f.b)
	drop_values(h, &f.keys)
	f^ = {}
}

@(private)
compare_keys :: proc(h: ^Heap, f: ^Compare_Frame) -> (res: int, status: Status) {
	f.keys = sorted_keys(h, f.a) or_return
	bk := sorted_keys(h, f.b) or_return
	defer drop_values(h, &bk)
	for i in 0 ..< min(len(f.keys), len(bk)) {
		x, y := text_of(f.keys[i]), text_of(bk[i])
		if x != y {
			return int(x > y) - int(x < y), .Ok
		}
	}
	return int(len(f.keys) > len(bk)) - int(len(f.keys) < len(bk)), .Ok
}

@(private, require_results)
sorted_keys :: proc(h: ^Heap, v: Value) -> (res: [dynamic]Value, status: Status) {
	keys, kerr := make([dynamic]Value, 0, length_of(h, v), heap_allocator(h))
	if kerr != nil {
		return nil, fail_memory(h)
	}
	defer if status != .Ok {
		drop_values(h, &keys)
	}
	c := cursor_open(h, v) or_return
	defer cursor_close(&c)
	for {
		k, x, more := cursor_next(h, &c) or_return
		if !more {
			break
		}
		release(h, x)
		if _, err := append(&keys, k); err != nil {
			release(h, k)
			return nil, fail_memory(h)
		}
	}
	sort_texts(keys[:])
	return keys, .Ok
}

@(private)
drop_values :: proc(h: ^Heap, xs: ^[dynamic]Value) {
	for x in xs {
		release(h, x)
	}
	delete(xs^)
	xs^ = nil
}

@(private)
sort_texts :: proc(keys: []$T) where T == Value || T == Entry {
	text :: #force_inline proc(x: T) -> string {
		when T == Entry { return text_of(x.key) } else { return text_of(x) }
	}
	n := len(keys)
	if n <= 32 {
		for i in 1 ..< n {
			k, j := keys[i], i
			for j > 0 && text(keys[j - 1]) > text(k) {
				keys[j] = keys[j - 1]
				j -= 1
			}
			keys[j] = k
		}
		return
	}
	sift :: proc(keys: []T, root, end: int) {
		r := root
		for {
			ch := 2 * r + 1
			if ch >= end {
				return
			}
			if ch + 1 < end && text(keys[ch]) < text(keys[ch + 1]) {
				ch += 1
			}
			if text(keys[r]) >= text(keys[ch]) {
				return
			}
			keys[r], keys[ch] = keys[ch], keys[r]
			r = ch
		}
	}
	for i := n / 2 - 1; i >= 0; i -= 1 {
		sift(keys, i, n)
	}
	for end := n - 1; end > 0; end -= 1 {
		keys[0], keys[end] = keys[end], keys[0]
		sift(keys, 0, end)
	}
}

@(require_results)
equal :: #force_inline proc(h: ^Heap, a, b: Value) -> (res: bool, status: Status) {
	if h.err.kind != .None {
		return equal_after_error(h, a, b)
	}
	res, status = equal_walk(h, a, b)
	if status == .Ok && h.err.kind == .Memory {
		return false, .Error
	}
	return
}

// `equal` while `h` holds an earlier call's error, which a memory failure of this call replaces.
@(private, cold)
equal_after_error :: proc(h: ^Heap, a, b: Value) -> (res: bool, status: Status) {
	earlier := take_error(h)
	defer keep_earlier_error(h, &earlier)
	return equal(h, a, b)
}

@(private)
equal_walk :: proc(h: ^Heap, a, b: Value) -> (res: bool, status: Status) #no_bounds_check {
	same, open := equal_head(h, a, b)
	if !open {
		return same, .Ok
	}
	if a.kind == .Array && b.kind == .Array {
		ba, bb := (^Array_Block)(a.p), (^Array_Block)(b.p)
		if (ba.flags | bb.flags) & BLOCK_HAS_CONTAINER == 0 {
			xs, ys := array_items(ba), array_items(bb)
			for i in 0 ..< len(xs) {
				if eq, _ := equal_head(h, xs[i], ys[i]); !eq {
					return false, .Ok
				}
			}
			return true, .Ok
		}
	} else if a.kind == .Object && b.kind == .Object {
		ba, bb := (^Object_Block)(a.p), (^Object_Block)(b.p)
		if (ba.flags | bb.flags) & BLOCK_HAS_CONTAINER == 0 {
			entries_b := object_entries(bb)
			for e in object_entries(ba) {
				j := find_key(bb, text_of(e.key))
				if j < 0 {
					return false, .Ok
				}
				if eq, _ := equal_head(h, e.value, entries_b[j].value); !eq {
					return false, .Ok
				}
			}
			return true, .Ok
		}
	}
	Eq_Frame :: struct {
		a, b:       Value,
		c:          Cursor,
		i, n:       int,
		has_cursor: bool,
	}
	drop_eq :: proc(h: ^Heap, f: ^Eq_Frame) {
		if f.has_cursor {
			cursor_close(&f.c)
		}
		release(h, f.a)
		release(h, f.b)
		f^ = {}
	}
	push_eq :: proc(h: ^Heap, st: ^Small_Stack(Eq_Frame, 8), a, b: Value) -> Status {
		f := Eq_Frame{a = a, b = b, n = length_of(h, a)}
		if (a.kind == .Node || a.kind == .Overlay) && type_of(a) == .Object {
			c, s := cursor_open(h, a)
			if s != .Ok {
				release(h, a)
				release(h, b)
				return s
			}
			f.c, f.has_cursor = c, true
		}
		if s := small_stack_push(h, st, f); s != .Ok {
			drop_eq(h, &f)
			return s
		}
		return .Ok
	}
	st: Small_Stack(Eq_Frame, 8)
	defer {
		for k in 0 ..< st.sp {
			drop_eq(h, &st.buf[k])
		}
		for &f in st.dyn {
			drop_eq(h, &f)
		}
		delete(st.dyn)
	}
	limit := depth_limit(h)
	push_eq(h, &st, retain(a), retain(b)) or_return
	for small_stack_len(&st) > 0 {
		f := small_stack_top(&st)
		x, y: Value
		if type_of(f.a) == .Array {
			if f.i >= f.n {
				drop_eq(h, f)
				small_stack_pop(&st)
				continue
			}
			x = retain(items_of(f.a)[f.i]) if f.a.kind == .Array else (element(h, f.a, f.i) or_return)
			if f.b.kind == .Array {
				y = retain(items_of(f.b)[f.i])
			} else {
				ys: Status
				y, ys = element(h, f.b, f.i)
				if ys != .Ok {
					release(h, x)
					return false, ys
				}
			}
			f.i += 1
		} else if f.a.kind == .Object {
			if f.i >= f.n {
				drop_eq(h, f)
				small_stack_pop(&st)
				continue
			}
			e := entries_of(f.a)[f.i]
			f.i += 1
			if f.b.kind == .Object && f.a.p == f.b.p {
				x = retain(e.value)
				y = retain(e.value)
			} else {
				y = member(h, f.b, text_of(e.key)) or_return
				if y.kind == .Absent {
					return false, .Ok
				}
				x = retain(e.value)
			}
		} else {
			k, vx, more := cursor_next(h, &f.c) or_return
			if !more {
				drop_eq(h, f)
				small_stack_pop(&st)
				continue
			}
			ys: Status
			y, ys = member(h, f.b, text_of(k))
			release(h, k)
			if ys != .Ok {
				release(h, vx)
				return false, ys
			}
			if y.kind == .Absent {
				release(h, vx)
				return false, .Ok
			}
			x = vx
		}
		if small_stack_len(&st) > limit {
			release(h, x)
			release(h, y)
			return false, fail(h, .Depth, .Equal)
		}
		same, open = equal_head(h, x, y)
		if open {
			push_eq(h, &st, x, y) or_return
			continue
		}
		release(h, x)
		release(h, y)
		if !same {
			return false, .Ok
		}
	}
	return true, .Ok
}

@(private)
equal_head :: proc(h: ^Heap, a, b: Value) -> (same, open: bool) {
	ta, tb := type_of(a), type_of(b)
	if ta != tb {
		return false, false
	}
	#partial switch ta {
	case .Number: return numbers_equal(h, a, b), false
	case .String: return text_of(a) == text_of(b), false
	case .Bytes:
		x, y := bytes_of(a), bytes_of(b)
		return len(x) == len(y) && (len(x) == 0 || runtime.memory_compare(raw_data(x), raw_data(y), len(x)) == 0), false
	case .Array, .Object:
		if a.kind == b.kind && a.p == b.p {
			if a.kind == .Array {
				ba := (^Array_Block)(a.p)
				if ba.flags & BLOCK_HAS_CONTAINER == 0 {
					for x in array_items(ba) {
						if x.kind == .Double && x.f != x.f {
							return false, false
						}
					}
					return true, false
				}
				return true, ba.len > 0
			} else if a.kind == .Object {
				ba := (^Object_Block)(a.p)
				if ba.flags & BLOCK_HAS_CONTAINER == 0 {
					for e in object_entries(ba) {
						if e.value.kind == .Double && e.value.f != e.value.f {
							return false, false
						}
					}
					return true, false
				}
				return true, ba.len > 0
			}
		}
		na := length_of(h, a)
		if na != length_of(h, b) {
			return false, false
		}
		return true, na > 0
	}
	return true, false
}

@(require_results)
hash :: proc(h: ^Heap, v: Value) -> (res: u64, status: Status) {
	Hash_Frame :: struct { v: Value, c: Cursor, acc: u64 }
	if t := type_of(v); t != .Array && t != .Object {
		return hash_scalar(v), .Ok
	}
	st: Small_Stack(Hash_Frame, 8)
	defer {
		for k in 0 ..< st.sp {
			cursor_close(&st.buf[k].c)
			release(h, st.buf[k].v)
		}
		for &f in st.dyn {
			cursor_close(&f.c)
			release(h, f.v)
		}
		delete(st.dyn)
	}
	open :: proc(h: ^Heap, st: ^Small_Stack(Hash_Frame, 8), v: Value) -> Status {
		c, s := cursor_open(h, v)
		if s != .Ok {
			release(h, v)
			return s
		}
		hf := Hash_Frame{v = v, c = c, acc = u64(0xA5A5) if type_of(v) == .Array else u64(0x5A5A)}
		if ps := small_stack_push(h, st, hf); ps != .Ok {
			cursor_close(&c)
			release(h, v)
			return ps
		}
		return .Ok
	}
	open(h, &st, retain(v)) or_return
	result: u64
	for small_stack_len(&st) > 0 {
		f := small_stack_top(&st)
		k, x, more := cursor_next(h, &f.c) or_return
		if !more {
			done := spell.mix64(f.acc + u64(length_of(h, f.v)))
			cursor_close(&f.c)
			release(h, f.v)
			small_stack_pop(&st)
			if small_stack_len(&st) == 0 {
				result = done
			} else {
				parent := small_stack_top(&st)
				fold_hash(&parent.acc, done, type_of(parent.v) == .Object)
			}
			continue
		}
		if t := type_of(x); t == .Array || t == .Object {
			if k.kind != .Absent {
				fold_hash(&f.acc, hash_text(text_of(k)), true)
			}
			release(h, k)
			if small_stack_len(&st) > depth_limit(h) {
				release(h, x)
				return 0, fail(h, .Depth, .Equal)
			}
			open(h, &st, x) or_return
			continue
		}
		hx := hash_scalar(x)
		if k.kind != .Absent {
			hx = spell.mix64(hx ~ hash_text(text_of(k)))
		}
		fold_hash(&f.acc, hx, k.kind != .Absent)
		release(h, k)
		release(h, x)
	}
	return result, .Ok
}

@(private)
fold_hash :: #force_inline proc "contextless" (acc: ^u64, x: u64, unordered: bool) {
	if unordered {
		acc^ += x
	} else {
		acc^ = spell.mix64(acc^ ~ x)
	}
}

@(private)
hash_scalar :: proc(v: Value) -> u64 {
	t := type_of(v)
	#partial switch t {
	case .Number: return hash_number(v)
	case .String: return hash_text(text_of(v))
	case .Bytes:  return hash_bytes(bytes_of(v))
	}
	return spell.mix64(u64(t) + 1)
}

@(private = "file")
RADIX_MIN :: 64

@(private = "file")
float_sort_bits :: #force_inline proc "contextless" (f: f64) -> u64 {
	if f != f {
		return 4 // NaN: above .True (3) and below -Inf (0x000F_FFFF_FFFF_FFFF)
	}
	x := 0.0 if f == 0 else f
	u := transmute(u64)x
	return u ~ (~u64(0) if u >> 63 != 0 else u64(1) << 63)
}

// Order-preserving `u64` key under `JSON_ORDER` for absent/null/bool/double and exact `i64` in `[-(1<<53), 1<<53]`.
@(private = "file")
radix_key :: #force_inline proc "contextless" (v: Value) -> (u64, bool) #no_bounds_check {
	#partial switch v.kind {
	case .Absent:
		return 0, true
	case .Null:
		return 1, true
	case .False:
		return 2, true
	case .True:
		return 3, true
	case .Int:
		if v.i >= -(1 << 53) && v.i <= (1 << 53) {
			return float_sort_bits(f64(v.i)), true
		}
		return 0, false
	case .Double:
		return float_sort_bits(v.f), true
	case .Node:
		d := (^Doc_Block)(v.p)
		at := tape.Node_Index(v.n)
		#partial switch d.doc.nodes[at].kind {
		case .Null:
			return 1, true
		case .False:
			return 2, true
		case .True:
			return 3, true
		case .Number:
			num, ok := tape.node_number(&d.doc, at)
			if !ok {
				return 0, false
			}
			if num.kind == .Float {
				if d.doc.format != nil && .Binary in d.doc.format.caps {
					return 0, false
				}
				form, _ := tape.number_form(&d.doc, at)
				if form.frac_digits != 0 || form.exponent || form.point || form.kind != 0 {
					return float_sort_bits(transmute(f64)num.bits), true
				}
				return 0, false
			}
			if num.kind == .Int {
				i := i64(num.bits)
				if i >= -(1 << 53) && i <= (1 << 53) {
					return float_sort_bits(f64(i)), true
				}
			}
			return 0, false
		}
	}
	return 0, false
}

// Stable 8-bit LSD radix sort when every key is absent, null, boolean, or an IEEE-754-exact number under `JSON_ORDER`.
@(private = "file", require_results)
radix_number_order :: proc(h: ^Heap, keys: []Value, out: []int, descending: bool, ties: []bool) -> (done: bool, status: Status) #no_bounds_check {
	if _, ok := radix_key(keys[0]); !ok {
		return false, .Ok
	}
	Placed :: struct {
		bits: u64,
		at:   u32,
	}
	n, alloc := len(keys), heap_allocator(h)
	buf := make([]Placed, 2 * n, alloc)
	if buf == nil {
		return false, fail_memory(h)
	}
	defer delete(buf, alloc)
	a, b := buf[:n], buf[n:]
	counts: [8][256]u32
	all_of, any_of := ~u64(0), u64(0)
	for v, i in keys {
		u, ok := radix_key(v)
		if !ok {
			return false, .Ok
		}
		if descending {
			u = ~u
		}
		a[i] = {u, u32(i)}
		all_of &= u
		any_of |= u
		counts[0][u & 0xFF] += 1
		counts[1][(u >> 8) & 0xFF] += 1
		counts[2][(u >> 16) & 0xFF] += 1
		counts[3][(u >> 24) & 0xFF] += 1
		counts[4][(u >> 32) & 0xFF] += 1
		counts[5][(u >> 40) & 0xFF] += 1
		counts[6][(u >> 48) & 0xFF] += 1
		counts[7][u >> 56] += 1
	}
	diff := all_of ~ any_of
	last_pass := -1
	for d in 0 ..< 8 {
		if (diff >> (8 * uint(d))) & 0xFF != 0 {
			last_pass = d
		}
	}
	for d in 0 ..< 8 {
		shift := 8 * uint(d)
		if (diff >> shift) & 0xFF == 0 {
			continue
		}
		c := &counts[d]
		at := u32(0)
		for &x in c {
			x, at = at, at + x
		}
		if d == last_pass && ties == nil {
			for p in a {
				digit := (p.bits >> shift) & 0xFF
				out[c[digit]] = int(p.at)
				c[digit] += 1
			}
			return true, .Ok
		}
		for p in a {
			digit := (p.bits >> shift) & 0xFF
			b[c[digit]] = p
			c[digit] += 1
		}
		a, b = b, a
	}
	for p, i in a {
		out[i] = int(p.at)
	}
	if ties != nil {
		ties[0] = false
		for i in 1 ..< n {
			ties[i] = a[i].bits == a[i - 1].bits
		}
	}
	return true, .Ok
}

// The order of the values `keys` into `out`, ascending or `descending`, equal values in their first order. `ties[k]`,
// when given, is whether `out[k]` equals `out[k - 1]` in that order. A document's numbers and unescaped strings are read
// once before the sort, so that no compare parses text. A long list of strings is grouped by hash,
// and only the distinct ones are sorted.
@(private, require_results)
order_values :: proc(h: ^Heap, keys: []Value, out: []int, coll := JSON_ORDER, descending := false, ties: []bool = nil) -> Status {
	n := len(keys)
	if n < 2 {
		if n == 1 {
			out[0] = 0
		}
		return .Ok
	}
	if n >= RADIX_MIN && coll == JSON_ORDER {
		if radix_number_order(h, keys, out, descending, ties) or_return {
			return .Ok
		}
	}
	alloc := heap_allocator(h)
	settled := settled_keys(h, keys) or_return
	defer delete(settled, alloc)
	by := settled if settled != nil else keys
	if ties != nil && n >= GROUP_MIN && all_strings(by) {
		return group_order(h, by, out, descending, ties)
	}
	for i in 0 ..< n {
		out[i] = i
	}
	buf := make([]int, n, alloc)
	if buf == nil {
		return fail_memory(h)
	}
	defer delete(buf, alloc)
	src, tmp := out, buf
	o := ordering_init(h, by, coll) or_return
	defer ordering_destroy(&o)
	for width := 1; width < n; width *= 2 {
		for lo := 0; lo < n; lo += 2 * width {
			mid, hi := min(lo + width, n), min(lo + 2 * width, n)
			i, j, k := lo, mid, lo
			for i < mid && j < hi {
				r := ordering_compare(&o, src[j], src[i]) or_return
				if descending ? r > 0 : r < 0 {
					tmp[k], j = src[j], j + 1
				} else {
					tmp[k], i = src[i], i + 1
				}
				k += 1
			}
			for ; i < mid; i += 1 { tmp[k] = src[i]; k += 1 }
			for ; j < hi; j += 1  { tmp[k] = src[j]; k += 1 }
		}
		src, tmp = tmp, src
	}
	if raw_data(src) != raw_data(out) {
		copy(out, src)
	}
	for k in 1 ..< len(ties) {
		ties[k] = (ordering_compare(&o, out[k], out[k - 1]) or_return) == 0
	}
	return .Ok
}

@(private)
all_strings :: proc(by: []Value) -> bool {
	for v in by {
		if v.kind != .String {
			return false
		}
	}
	return true
}

// `keys` with each document number and unescaped string read into a value of its own: a number as an Int or Double, a
// string as text borrowed from the document, which outlives the copy. Nil when no key needed reading.
@(private, require_results)
settled_keys :: proc(h: ^Heap, keys: []Value) -> (res: []Value, status: Status) {
	for v, i in keys {
		if v.kind != .Node {
			continue
		}
		r := scalar_view(v)
		if r.kind == .Node {
			continue
		}
		if res == nil {
			res = make([]Value, len(keys), heap_allocator(h))
			if res == nil {
				return nil, fail_memory(h)
			}
			copy(res, keys)
		}
		res[i] = r
	}
	return res, .Ok
}

@(require_results)
sort_values ::proc(h: ^Heap, xs: []Value, keys: []Value = nil, coll := JSON_ORDER, descending := false, ties: []bool = nil) -> Status {
	n := len(xs)
	if n < 2 {
		return .Ok
	}
	alloc := heap_allocator(h)
	order := make([]int, n, alloc)
	if order == nil {
		return fail_memory(h)
	}
	defer delete(order, alloc)
	order_values(h, keys if keys != nil else xs, order, coll, descending, ties) or_return
	permute(h, xs, order) or_return
	if keys != nil {
		permute(h, keys, order) or_return
	}
	return .Ok
}

@(private)
permute :: proc(h: ^Heap, xs: []Value, order: []int) -> Status {
	alloc := heap_allocator(h)
	copy_xs := make([]Value, len(xs), alloc)
	if copy_xs == nil {
		return fail_memory(h)
	}
	defer delete(copy_xs, alloc)
	copy(copy_xs, xs)
	for at, i in order {
		xs[i] = copy_xs[at]
	}
	return .Ok
}
