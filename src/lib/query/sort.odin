package query

import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Structural value hashing (`hash`) and stable sorting (`order_values`, `radix_number_order`, `sort_values`).

@(require_results)
hash :: proc(h: ^Heap, v: Value) -> (res: u64, status: Status) #no_bounds_check {
	return hash_seeded(h, v, h.seed)
}

@(private, require_results)
hash_seeded :: #force_inline proc(h: ^Heap, v: Value, seed: u64) -> (res: u64, status: Status) #no_bounds_check {
	if t := type_of(v); t != .Array && t != .Object {
		return hash_scalar(v, seed), .Ok
	}
	return hash_container(h, v, seed)
}

@(private = "file", require_results)
hash_container :: #force_no_inline proc(h: ^Heap, v: Value, seed: u64) -> (res: u64, status: Status) #no_bounds_check {
	Hash_Frame :: struct {
		v:          Value,
		c:          Cursor,
		acc:        u64,
		count:      int,
		i:          int,
		is_obj:     bool,
		has_cursor: bool,
	}
	drop_hf :: proc(h: ^Heap, f: ^Hash_Frame) {
		if f.has_cursor {
			cursor_close(&f.c)
		}
		release(h, f.v)
	}
	st: Small_Stack(Hash_Frame, 8)
	defer {
		for k in 0 ..< st.sp {
			drop_hf(h, &st.buf[k])
		}
		for &f in st.dyn {
			drop_hf(h, &f)
		}
		delete(st.dyn)
	}
	open :: proc(h: ^Heap, st: ^Small_Stack(Hash_Frame, 8), v: Value, seed: u64) -> Status {
		is_obj := type_of(v) == .Object
		hf := Hash_Frame{v = v, acc = (u64(0x5A5A) if is_obj else u64(0xA5A5)) ~ seed, is_obj = is_obj}
		if v.kind != .Array && v.kind != .Object {
			c, s := cursor_open(h, v)
			if s != .Ok {
				release(h, v)
				return s
			}
			hf.c, hf.has_cursor = c, true
		}
		if ps := small_stack_push(h, st, hf); ps != .Ok {
			drop_hf(h, &hf)
			return ps
		}
		return .Ok
	}
	finish :: #force_inline proc(h: ^Heap, st: ^Small_Stack(Hash_Frame, 8), f: ^Hash_Frame, result: ^u64) {
		done := spell.mix64(f.acc + u64(f.count))
		drop_hf(h, f)
		small_stack_pop(st)
		if small_stack_len(st) == 0 {
			result^ = done
		} else {
			parent := small_stack_top(st)
			fold_hash(&parent.acc, done, parent.is_obj)
		}
	}
	open(h, &st, retain(v), seed) or_return
	limit := depth_limit(h)
	result: u64
	for small_stack_len(&st) > 0 {
		f := small_stack_top(&st)
		if f.v.kind == .Array {
			items := items_of(f.v)
			pushed := false
			for f.i < len(items) {
				x := items[f.i]
				f.i += 1
				f.count += 1
				if t := type_of(x); t == .Array || t == .Object {
					if small_stack_len(&st) > limit {
						return 0, fail(h, .Depth, .Equal)
					}
					open(h, &st, retain(x), seed) or_return
					pushed = true
					break
				}
				fold_hash(&f.acc, hash_scalar(x, seed), false)
			}
			if !pushed {
				finish(h, &st, f, &result)
			}
			continue
		}
		if f.v.kind == .Object {
			entries := entries_of(f.v)
			pushed := false
			for f.i < len(entries) {
				e := entries[f.i]
				f.i += 1
				f.count += 1
				kh := hash_text(text_of(e.key), seed)
				if t := type_of(e.value); t == .Array || t == .Object {
					fold_hash(&f.acc, kh, true)
					if small_stack_len(&st) > limit {
						return 0, fail(h, .Depth, .Equal)
					}
					open(h, &st, retain(e.value), seed) or_return
					pushed = true
					break
				}
				fold_hash(&f.acc, spell.mix64(hash_scalar(e.value, seed) ~ kh), true)
			}
			if !pushed {
				finish(h, &st, f, &result)
			}
			continue
		}
		if f.is_obj && f.c.of.kind == .Node && f.c.children.once && f.c.children.keys_n == 0 {
			d := (^Doc_Block)(f.c.of.p)
			nodes := raw_data(d.doc.nodes)
			cont := nodes[f.c.children.container]
			if cont.spelling & tape.CONTAINER_PARTIAL == 0 {
				end := f.c.children.container + tape.Node_Index(cont.n)
				pushed := false
				for f.c.children.next < end {
					at := f.c.children.next
					kt, vt := nodes[at], nodes[at + 1]
					val_at := at + 1
					f.c.children.next = val_at + (tape.Node_Index(vt.n) if vt.kind > .Plain else 1)
					f.c.children.place += 1
					f.count += 1
					kh: u64
					if kt.role == .Key && u8(kt.kind) - u8(tape.Kind.String) <= 1 && kt.n > 0 && kt.spelling & tape.SPELLING_DECODE == 0 {
						kh = hash_text(string(d.doc.src[kt.lo:][:kt.n]), seed)
					} else {
						kv := key_value(h, d, at) or_return
						kh = hash_text(text_of(kv), seed)
						release(h, kv)
					}
					if vt.kind == .Array || vt.kind == .Object {
						fold_hash(&f.acc, kh, true)
						if small_stack_len(&st) > limit {
							return 0, fail(h, .Depth, .Equal)
						}
						d.rc += 1
						open(h, &st, {p = d, n = u32(val_at), kind = .Node, held = true}, seed) or_return
						pushed = true
						break
					}
					hx: u64
					#partial switch vt.kind {
					case .Null:
						hx = spell.mix64((u64(Type.Null) + 1) ~ seed)
					case .False:
						hx = spell.mix64((u64(Type.False) + 1) ~ seed)
					case .True:
						hx = spell.mix64((u64(Type.True) + 1) ~ seed)
					case .Number:
						hx = hash_number({p = d, n = u32(val_at), kind = .Node}, seed)
					case .String, .Plain:
						if vt.spelling & tape.SPELLING_DECODE == 0 {
							hx = hash_text(string(d.doc.src[vt.lo:][:vt.n]), seed)
						} else {
							xv := node_value(h, d, val_at) or_return
							hx = hash_scalar(xv, seed)
							release(h, xv)
						}
					case:
						xv := node_value(h, d, val_at) or_return
						hx = hash_scalar(xv, seed)
						release(h, xv)
					}
					fold_hash(&f.acc, spell.mix64(hx ~ kh), true)
				}
				if !pushed {
					finish(h, &st, f, &result)
				}
				continue
			}
		}
		k, x, more := cursor_next(h, &f.c) or_return
		if !more {
			finish(h, &st, f, &result)
			continue
		}
		f.count += 1
		if t := type_of(x); t == .Array || t == .Object {
			if k.kind != .Absent {
				fold_hash(&f.acc, hash_text(text_of(k), seed), true)
			}
			release(h, k)
			if small_stack_len(&st) > limit {
				release(h, x)
				return 0, fail(h, .Depth, .Equal)
			}
			open(h, &st, x, seed) or_return
			continue
		}
		hx := hash_scalar(x, seed)
		if k.kind != .Absent {
			hx = spell.mix64(hx ~ hash_text(text_of(k), seed))
		}
		fold_hash(&f.acc, hx, k.kind != .Absent)
		release(h, k)
		release(h, x)
	}
	return result, .Ok
}

@(private = "file")
fold_hash :: #force_inline proc "contextless" (acc: ^u64, x: u64, unordered: bool) {
	if unordered {
		acc^ += x
	} else {
		acc^ = spell.mix64(acc^ ~ x)
	}
}

@(private)
hash_scalar :: proc(v: Value, seed: u64 = 0) -> u64 {
	t := type_of(v)
	#partial switch t {
	case .Number: return hash_number(v, seed)
	case .String: return hash_text(text_of(v), seed)
	case .Bytes:  return hash_bytes(bytes_of(v), seed)
	}
	return spell.mix64((u64(t) + 1) ~ seed)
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

@(private = "file")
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
@(private = "file", require_results)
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
sort_values :: proc(h: ^Heap, xs: []Value, keys: []Value = nil, coll := JSON_ORDER, descending := false, ties: []bool = nil) -> Status {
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

@(private = "file")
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
			kt := text(k)
			for j > 0 && text(keys[j - 1]) > kt {
				keys[j] = keys[j - 1]
				j -= 1
			}
			keys[j] = k
		}
		return
	}
	base_sort.by(keys, proc(a, b: T) -> bool {
		when T == Entry {
			return text_of(a.key) < text_of(b.key)
		} else {
			return text_of(a) < text_of(b)
		}
	})
}
