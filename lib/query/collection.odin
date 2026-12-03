package query

import "core:math"
import "core:strings"

// Operations over whole arrays and objects: keys, containment, flattening, sorting, grouping, deduplicating, extremes, sets.

@(require_results)
keys_of :: proc(h: ^Heap, v: Value, sorted := true) -> (res: Value, status: Status) {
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
		for i in 0 ..< n {
			append_owned(h, &out, int_value(i64(i))) or_return
		}
		return out, .Ok
	}
	c := cursor_open(h, v) or_return
	defer cursor_close(&c)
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
	if sorted {
		sort_texts(items_of(out))
	}
	return out, .Ok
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

@(private = "file")
is_nan_number :: #force_inline proc(v: Value) -> bool {
	if v.kind == .Double {
		return math.is_nan(v.f)
	}
	return (v.kind == .Node || v.kind == .Overlay) && math.is_nan(as_f64(v))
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
		if t == .Number && is_nan_number(x) {
			continue
		}
		hx := hash_scalar(x)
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
		if yt == .Number && is_nan_number(y) {
			return false, .Ok
		}
		hy := hash_scalar(y)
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

@(private)
same_type :: proc(a, b: Type) -> bool {
	null :: bit_set[Type]{.Null, .Absent}
	boolean :: bit_set[Type]{.False, .True}
	return a == b || (a in null && b in null) || (a in boolean && b in boolean)
}

@(private)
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

@(private)
keyed :: proc(h: ^Heap, v, keys: Value, move := false) -> (xs, ks: Value, status: Status) {
	if type_of(v) != .Array {
		if move {
			release(h, v)
		}
		return NULL, NULL, fail(h, .Types, .Sort, v)
	}
	if move && v.kind == .Array {
		xs = v
	} else {
		xs, status = built(h, v)
		if move {
			release(h, v)
		}
		if status != .Ok {
			return NULL, NULL, status
		}
	}
	if keys.kind == .Absent {
		return xs, retain(xs), .Ok
	}
	ks, status = built(h, keys)
	if status == .Ok && length_of(h, ks) != length_of(h, xs) {
		release(h, ks)
		status = fail(h, .Range, .Sort, keys)
	}
	if status != .Ok {
		release(h, xs)
		return NULL, NULL, status
	}
	return xs, ks, .Ok
}

@(private)
CONTAINERS :: bit_set[Type]{.Array, .Object}

@(private)
key_order ::proc(h: ^Heap, xs, ks: Value, coll: Collation, ties: []bool = nil) -> (order: []int, status: Status) {
	alloc, n := heap_allocator(h), len(items_of(xs))
	order = make([]int, n, alloc)
	if order == nil && n > 0 {
		return nil, fail_memory(h)
	}
	if n < 2 {
		if n == 1 {
			order[0] = 0
		}
		return order, .Ok
	}
	raw_keys := items_of(ks)
	wrapped := true
	for k in raw_keys {
		if k.kind != .Array || len(items_of(k)) != 1 || type_of(items_of(k)[0]) in CONTAINERS {
			wrapped = false
			break
		}
	}
	by := raw_keys
	unwrapped: []Value
	if wrapped {
		unwrapped = make([]Value, n, alloc)
		if unwrapped == nil {
			delete(order, alloc)
			return nil, fail_memory(h)
		}
		for k, i in raw_keys {
			unwrapped[i] = items_of(k)[0]
		}
		by = unwrapped
	}
	defer delete(unwrapped, alloc)
	if s := order_values(h, by, order, coll, ties = ties); s != .Ok {
		delete(order, alloc)
		return nil, s
	}
	return order, .Ok
}

@(require_results)
sort_by :: proc(h: ^Heap, v: Value, keys := ABSENT, coll := JSON_ORDER, move := false) -> (res: Value, status: Status) {
	xs, ks := keyed(h, v, keys, move) or_return
	defer release(h, xs)
	order, os := key_order(h, xs, ks, coll)
	release(h, ks)
	if os != .Ok {
		return NULL, os
	}
	defer delete(order, heap_allocator(h))
	out := make_array(h, len(order)) or_return
	defer if status != .Ok {
		release(h, out)
	}
	items := items_of(xs)
	dst, src_blk := (^Array_Block)(out.p), (^Array_Block)(xs.p)
	raw_dst := ([^]Value)(uintptr(dst) + size_of(Array_Block))
	can_move := unique(xs)
	for i, k in order {
		raw_dst[k] = items[i] if can_move else retain(items[i])
	}
	dst.len, dst.flags = u32(len(order)), src_blk.flags
	if can_move {
		src_blk.len, src_blk.flags = 0, 0
	}
	return out, .Ok
}

Run_Pick :: enum u8 { Group, First }

@(require_results)
runs_by :: proc(h: ^Heap, v: Value, keys: Value, pick: Run_Pick, coll := JSON_ORDER, move := false, nan_distinct := false) -> (res: Value, status: Status) {
	xs, ks := keyed(h, v, keys, move) or_return
	defer release(h, xs)
	defer release(h, ks)
	if fast_res, fast_ok := runs_by_strings(h, xs, &ks, pick) or_return; fast_ok {
		return fast_res, .Ok
	}
	alloc, items := heap_allocator(h), items_of(xs)
	ties := make([]bool, len(items), alloc)
	defer delete(ties, alloc)
	if len(ties) != len(items) {
		return NULL, fail_memory(h)
	}
	order := key_order(h, xs, ks, coll, ties) or_return
	defer delete(order, alloc)
	if nan_distinct {
		kitems := items_of(ks)
		for k in 1 ..< len(ties) {
			if !ties[k] {
				continue
			}
			a, b := kitems[order[k - 1]], kitems[order[k]]
			if a.kind == .Array && b.kind == .Array {
				ia, ib := items_of(a), items_of(b)
				if len(ia) == 1 && len(ib) == 1 {
					a, b = ia[0], ib[0]
				}
			}
			#partial switch a.kind {
			case .Double:
				if math.is_nan(a.f) {
					ties[k] = false
				}
			case .Array, .Object, .Overlay:
				ties[k] = equal(h, a, b) or_return
			case .Node:
				if type_of(a) in (CONTAINERS | {.Number}) {
					ties[k] = equal(h, a, b) or_return
				}
			}
		}
	}
	release(h, ks)
	ks = NULL
	if len(order) == 0 {
		return make_array(h, 0)
	}
	groups := 1
	for k in 1 ..< len(ties) {
		groups += int(!ties[k])
	}
	out := make_array(h, groups) or_return
	defer if status != .Ok {
		release(h, out)
	}
	can_move, src_blk := unique(xs), (^Array_Block)(xs.p)
	if pick == .Group {
		for at := 0; at < len(order); {
			end := at + 1
			for end < len(order) && ties[end] {
				end += 1
			}
			g_len := end - at
			run := make_array(h, g_len) or_return
			rblk := (^Array_Block)(run.p)
			rdst := ([^]Value)(uintptr(rblk) + size_of(Array_Block))
			for k in 0 ..< g_len {
				x := &items[order[at + k]]
				rdst[k] = x^ if can_move else retain(x^)
				if can_move { x^ = NULL }
			}
			rblk.len, rblk.flags = u32(g_len), src_blk.flags
			append_owned(h, &out, run) or_return
			at = end
		}
		if can_move {
			src_blk.len, src_blk.flags = 0, 0
		}
	} else {
		for i, at in order {
			if !ties[at] {
				x := items[i]
				if can_move { items[i] = NULL } else { x = retain(x) }
				append_owned(h, &out, x) or_return
			}
		}
	}
	return out, .Ok
}

@(require_results)
extreme_by :: proc(h: ^Heap, v: Value, keys: Value, greatest: bool, coll := JSON_ORDER) -> (res: Value, status: Status) {
	xs, ks := keyed(h, v, keys) or_return
	defer release(h, xs)
	defer release(h, ks)
	items := items_of(xs)
	if len(items) == 0 {
		return NULL, .Ok
	}
	o := ordering_init(h, items_of(ks), coll) or_return
	defer ordering_destroy(&o)
	best := 0
	for i in 1 ..< len(items) {
		c := ordering_compare(&o, i, best) or_return
		if (greatest && c >= 0) || (!greatest && c < 0) {
			best = i
		}
	}
	return retain(items[best]), .Ok
}

// The fewest strings that `order_values` and `runs_by` group by hash instead of sorting.
@(private)
GROUP_MIN :: 64

@(private = "file")
String_Group :: struct {
	key:        string,
	hash:       u64,
	head, tail: i32,
	count:      u32,
}

@(private = "file")
sort_group_perm :: proc(groups: []String_Group, perm: []int, descending := false) #no_bounds_check {
	n := len(perm)
	if n <= 32 {
		for i in 1 ..< n {
			k := perm[i]
			ks := groups[k].key
			j := i
			for j > 0 && (groups[perm[j - 1]].key < ks if descending else groups[perm[j - 1]].key > ks) {
				perm[j] = perm[j - 1]
				j -= 1
			}
			perm[j] = k
		}
		return
	}
	sift :: proc(groups: []String_Group, perm: []int, root, end: int, descending: bool) #no_bounds_check {
		r := root
		for child := 2 * r + 1; child < end; child = 2 * r + 1 {
			if child + 1 < end {
				a, b := groups[perm[child]].key, groups[perm[child + 1]].key
				if descending ? a > b : a < b {
					child += 1
				}
			}
			a, b := groups[perm[r]].key, groups[perm[child]].key
			if descending ? a <= b : a >= b {
				return
			}
			perm[r], perm[child] = perm[child], perm[r]
			r = child
		}
	}
	for start := (n - 2) / 2; start >= 0; start -= 1 {
		sift(groups, perm, start, n, descending)
	}
	for end := n - 1; end > 0; end -= 1 {
		perm[0], perm[end] = perm[end], perm[0]
		sift(groups, perm, 0, end, descending)
	}
}

// Buckets plain-string `keys` into distinct groups in first-appearance order. When `chain` is true, links each group's
// indices through `next_idx`. Returns `ok = false, status = .Ok` if any key is not a plain string or distinct groups
// reach `max_groups` (when `max_groups > 0`).
@(private = "file", require_results)
bucket_strings :: proc(h: ^Heap, keys: []Value, max_groups: int, chain: bool) -> (groups: [dynamic]String_Group, next_idx: []i32, ok: bool, status: Status) #no_bounds_check {
	n, alloc := len(keys), heap_allocator(h)
	table := make([]u32, 128, alloc)
	if table == nil {
		return nil, nil, false, fail_memory(h)
	}
	defer delete(table, alloc)
	gs := make([dynamic]String_Group, 0, 32, alloc)
	nxt: []i32
	defer if !ok {
		delete(gs)
		delete(nxt, alloc)
	}
	if cap(gs) < 32 {
		return nil, nil, false, fail_memory(h)
	}
	if chain {
		nxt = make([]i32, n, alloc)
		if nxt == nil {
			return nil, nil, false, fail_memory(h)
		}
	}

	probe_empty :: #force_inline proc "contextless" (tbl: []u32, hv, mask: u64) -> int #no_bounds_check {
		at := int(hv & mask)
		for tbl[at] != 0 {
			at = (at + 1) & int(mask)
		}
		return at
	}

	mask := u64(len(table) - 1)
	for k, i in keys {
		s, is_str := plain_text_of(k)
		if !is_str {
			return nil, nil, false, .Ok
		}
		hv := hash_text(s)
		at := int(hv & mask)
		found := -1
		for slot := table[at]; slot != 0; slot = table[at] {
			gi := int(slot - 1)
			if gs[gi].hash == hv && gs[gi].key == s {
				found = gi
				break
			}
			at = (at + 1) & int(mask)
		}
		if chain {
			nxt[i] = -1
		}
		if found >= 0 {
			if chain {
				g := &gs[found]
				nxt[g.tail] = i32(i)
				g.tail = i32(i)
				g.count += 1
			}
			continue
		}
		if max_groups > 0 && len(gs) >= max_groups {
			return nil, nil, false, .Ok
		}
		if (len(gs) + 1) * 2 > len(table) {
			new_tbl := make([]u32, len(table) * 2, alloc)
			if new_tbl == nil {
				return nil, nil, false, fail_memory(h)
			}
			new_mask := u64(len(new_tbl) - 1)
			for &gb, gidx in gs {
				new_tbl[probe_empty(new_tbl, gb.hash, new_mask)] = u32(gidx + 1)
			}
			delete(table, alloc)
			table, mask = new_tbl, new_mask
			at = probe_empty(table, hv, mask)
		}
		if _, aerr := append(&gs, String_Group{key = s, hash = hv, head = i32(i), tail = i32(i), count = 1}); aerr != nil {
			return nil, nil, false, fail_memory(h)
		}
		table[at] = u32(len(gs))
	}
	return gs, nxt, true, .Ok
}

// Fast O(n + G log G) path for `runs_by` when all keys are flat plain strings with low/medium cardinality.
@(private = "file", require_results)
runs_by_strings :: proc(h: ^Heap, xs: Value, ks: ^Value, pick: Run_Pick) -> (res: Value, ok: bool, status: Status) #no_bounds_check {
	kitems := items_of(ks^)
	n := len(kitems)
	if n < GROUP_MIN || n > int(max(i32)) {
		return NULL, false, .Ok
	}
	if _, is_str := plain_text_of(kitems[0]); !is_str {
		return NULL, false, .Ok
	}
	alloc := heap_allocator(h)
	groups, next_idx, bok := bucket_strings(h, kitems, max(n / 2, GROUP_MIN), pick == .Group) or_return
	if !bok {
		return NULL, false, .Ok
	}
	defer delete(groups)
	defer delete(next_idx, alloc)
	ng := len(groups)
	perm := make([]int, ng, alloc)
	if perm == nil {
		return NULL, false, fail_memory(h)
	}
	defer delete(perm, alloc)
	for i in 0 ..< ng {
		perm[i] = i
	}
	sort_group_perm(groups[:], perm)
	release(h, ks^)
	ks^ = NULL
	out := make_array(h, ng) or_return
	defer if status != .Ok {
		release(h, out)
	}
	items := items_of(xs)
	can_move, src_blk := unique(xs), (^Array_Block)(xs.p)
	if pick == .Group {
		for gi in perm {
			g := &groups[gi]
			run := make_array(h, int(g.count)) or_return
			rblk := (^Array_Block)(run.p)
			rdst := ([^]Value)(uintptr(rblk) + size_of(Array_Block))
			k := 0
			for idx := g.head; idx >= 0; idx = next_idx[idx] {
				x := &items[idx]
				rdst[k] = x^ if can_move else retain(x^)
				if can_move { x^ = NULL }
				k += 1
			}
			rblk.len, rblk.flags = g.count, src_blk.flags
			append_owned(h, &out, run) or_return
		}
		if can_move {
			src_blk.len, src_blk.flags = 0, 0
		}
	} else {
		out_blk := (^Array_Block)(out.p)
		out_dst := ([^]Value)(uintptr(out_blk) + size_of(Array_Block))
		for gi, rank in perm {
			x := &items[groups[gi].head]
			out_dst[rank] = x^ if can_move else retain(x^)
			if can_move { x^ = NULL }
		}
		out_blk.len, out_blk.flags = u32(ng), src_blk.flags
	}
	return out, true, .Ok
}

// Sorts the strings `by` as `order_values` does, by hash: the distinct strings are bucketed, sorted, and emitted into
// `out` and `ties` in key order.
@(private, require_results)
group_order :: proc(h: ^Heap, by: []Value, out: []int, descending: bool, ties: []bool) -> Status #no_bounds_check {
	alloc := heap_allocator(h)
	groups, next_idx, ok := bucket_strings(h, by, 0, true) or_return
	defer delete(groups)
	defer delete(next_idx, alloc)
	assert(ok)
	ng := len(groups)
	perm := make([]int, ng, alloc)
	if perm == nil {
		return fail_memory(h)
	}
	defer delete(perm, alloc)
	for i in 0 ..< ng {
		perm[i] = i
	}
	sort_group_perm(groups[:], perm, descending)
	at := 0
	for gi in perm {
		g := &groups[gi]
		first := true
		for idx := g.head; idx >= 0; idx = next_idx[idx] {
			out[at] = int(idx)
			ties[at] = !first
			first = false
			at += 1
		}
	}
	return .Ok
}

Set_Op :: enum u8 { Union, Intersect, Except }

@(require_results)
set_of :: proc(h: ^Heap, a, b: Value, op: Set_Op, coll := JSON_ORDER) -> (res: Value, status: Status) {
	if type_of(a) != .Array || type_of(b) != .Array {
		return NULL, fail(h, .Types, .Set, a, b)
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
