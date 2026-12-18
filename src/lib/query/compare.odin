package query

import "base:runtime"
import "stury:lib/core/tape"

// Order and structural equality of values, with no recursion over their depth.

Key_Mode_Flag :: enum u8 {
	Temporal,        // compare/hash temporal strings by canonical `Temporal_Key` (UTC instant / civil value)
	Distinct_Absent, // `.Absent` is distinct from `.Null` and matchable as a key
	Nan_Equal,       // `NaN == NaN` for equality, hashing, and index matching
}

Key_Mode :: bit_set[Key_Mode_Flag; u8]

Collation :: struct {
	rank:        [Type]u8,
	nan_less:    bool, // jq `<`/`<=`/`>`/`>=` semantics: `NaN` orders strictly less than `NaN` (not equal)
	temporal:    bool, // compare temporal strings by canonical `Temporal_Key` (UTC instant / civil value)
	nulls_first: bool, // place `.Absent`/`.Null` before all other types (even when sorting descending)
}

JSON_ORDER :: Collation{
	rank = {.Absent = 0, .Null = 1, .False = 2, .True = 3, .Number = 4, .String = 5, .Bytes = 6, .Array = 7, .Object = 8},
}

JQ_COMPARE_ORDER :: Collation{
	rank     = JSON_ORDER.rank,
	nan_less = true,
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

@(private = "file")
Compare_Frame :: struct {
	a, b: Value,
	i:    int,
	keys: [dynamic]Value,
}

@(require_results)
compare :: proc(h: ^Heap, a, b: Value, coll := JSON_ORDER, steps: ^Step_Budget = nil) -> (res: int, status: Status) {
	return compare_below(h, a, b, coll, 0, steps)
}

@(private)
compare_below :: proc(h: ^Heap, a, b: Value, coll: Collation, below: int, steps: ^Step_Budget = nil) -> (res: int, status: Status) {
	if h.err.kind != .None {
		earlier := take_error(h)
		defer keep_earlier_error(h, &earlier)
		return compare_below(h, a, b, coll, below, steps)
	}
	res, status = compare_walk(h, a, b, coll, below, steps)
	if status == .Ok && h.err.kind == .Memory {
		return 0, .Error
	}
	return
}

// Puts back the error `earlier`, set aside while a call ran, unless the call raised its own.
@(private = "file", cold)
keep_earlier_error :: proc(h: ^Heap, earlier: ^Error) {
	if h.err.kind == .None {
		h.err = earlier^
	} else {
		destroy_error(h, earlier)
	}
}

@(private = "file")
compare_walk :: proc(h: ^Heap, a, b: Value, coll: Collation, below: int, steps: ^Step_Budget) -> (res: int, status: Status) {
	r, open := compare_head(h, a, b, coll)
	if !open {
		return r, .Ok
	}
	if h.err.kind == .Memory {
		return 0, .Error
	}
	if steps == nil || !steps.active {
		if r, open = compare_flat(h, a, b, coll); !open {
			return r, .Ok
		}
		if h.err.kind == .Memory {
			return 0, .Error
		}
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
		if steps != nil && steps.active {
			step_budget_charge(h, steps, .Compare) or_return
		}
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

@(private = "file")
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

@(private = "file", cold)
compare_temporal_strings :: #force_no_inline proc(h: ^Heap, a, b: Value) -> int {
	dka := value_date_kind(h, a) if value_may_have_facts(a) else .None
	dkb := value_date_kind(h, b) if value_may_have_facts(b) else .None
	isa, isb := dka != .None, dkb != .None
	if isa || isb {
		if isa && isb && dka == dkb {
			ka, oka := parse_temporal_key(text_of(a), dka)
			kb, okb := parse_temporal_key(text_of(b), dkb)
			if oka && okb {
				if cmp, ok := temporal_compare(ka, kb); ok {
					return cmp
				}
			}
		}
		if isa != isb {
			return int(isa) - int(isb)
		}
		if dka != dkb {
			return int(dka) - int(dkb)
		}
	}
	x, y := text_of(a), text_of(b)
	return int(x > y) - int(x < y)
}

@(private)
compare_head :: proc(h: ^Heap, a, b: Value, coll: Collation) -> (int, bool) {
	ta, tb := type_of(a), type_of(b)
	if coll.nulls_first {
		an := ta == .Absent || ta == .Null
		bn := tb == .Absent || tb == .Null
		if an || bn {
			if an && bn {
				return int(ta > tb) - int(ta < tb), false
			}
			return (-1 if an else 1), false
		}
	}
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
		if r == 0 {
			if h.err.kind == .Memory {
				return 0, true
			}
			if coll.nan_less && is_nan_value(a) {
				return -1, false
			}
		}
		return r, false
	case .String:
		if coll.temporal && (value_may_have_facts(a) || value_may_have_facts(b)) {
			return compare_temporal_strings(h, a, b), false
		}
		x, y := text_of(a), text_of(b)
		return int(x > y) - int(x < y), false
	case .Bytes:          return compare_bytes(bytes_of(a), bytes_of(b)), false
	case .Array, .Object: return 0, true
	}
	return 0, false
}

@(private = "file")
push_frame :: proc(h: ^Heap, stack: ^[dynamic]Compare_Frame, a, b: Value) -> Status {
	if _, err := append(stack, Compare_Frame{a = a, b = b}); err != nil {
		release(h, a)
		release(h, b)
		return fail_memory(h)
	}
	return .Ok
}

@(private = "file")
drop_frame :: proc(h: ^Heap, f: ^Compare_Frame) {
	release(h, f.a)
	release(h, f.b)
	drop_values(h, &f.keys)
	f^ = {}
}

@(private = "file")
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

@(require_results)
equal :: #force_inline proc(h: ^Heap, a, b: Value) -> (res: bool, status: Status) {
	return equal_impl(h, a, b, false, Key_Mode{})
}

// Structural equality with grouping semantics: `NaN == NaN` and `Absent == Null` at every nesting level.
@(require_results)
equal_group :: #force_inline proc(h: ^Heap, a, b: Value) -> (res: bool, status: Status) {
	return equal_impl(h, a, b, true, Key_Mode{.Nan_Equal})
}

// Compile-time-specialized structural equality parameterized by `Key_Mode`.
@(require_results)
equal_with :: #force_inline proc(h: ^Heap, a, b: Value, $mode: Key_Mode) -> (res: bool, status: Status) {
	return equal_impl(h, a, b, false, mode)
}

// Runtime-dispatched structural equality parameterized by `Key_Mode`.
@(require_results)
equal_mode :: proc(h: ^Heap, a, b: Value, mode: Key_Mode) -> (res: bool, status: Status) {
	if .Temporal in mode {
		if .Nan_Equal in mode {
			return equal_impl(h, a, b, false, Key_Mode{.Temporal, .Nan_Equal})
		}
		return equal_impl(h, a, b, false, Key_Mode{.Temporal})
	}
	if .Nan_Equal in mode {
		return equal_impl(h, a, b, false, Key_Mode{.Nan_Equal})
	}
	return equal_impl(h, a, b, false, Key_Mode{})
}

// Grouping structural equality (`Absent == Null`, `NaN == NaN`) with optional `.Temporal` semantics.
@(private, require_results)
equal_group_mode :: proc(h: ^Heap, a, b: Value, mode: Key_Mode) -> (res: bool, status: Status) {
	if .Temporal in mode {
		return equal_impl(h, a, b, true, Key_Mode{.Temporal, .Nan_Equal})
	}
	return equal_impl(h, a, b, true, Key_Mode{.Nan_Equal})
}

@(private = "file")
equal_impl :: #force_inline proc(h: ^Heap, a, b: Value, $group_eq: bool, $mode: Key_Mode) -> (res: bool, status: Status) {
	if h.err.kind != .None {
		return equal_after_error(h, a, b, group_eq, mode)
	}
	res, status = equal_walk(h, a, b, group_eq, mode)
	when group_eq {
		if h.tainted {
			return false, .Error
		}
	}
	if status == .Ok && h.err.kind == .Memory {
		return false, .Error
	}
	return
}

// `equal` / `equal_group` while `h` holds an earlier call's error, which a memory failure of this call replaces.
@(private = "file", cold)
equal_after_error :: proc(h: ^Heap, a, b: Value, $group_eq: bool, $mode: Key_Mode) -> (res: bool, status: Status) {
	earlier := take_error(h)
	defer keep_earlier_error(h, &earlier)
	res, status = equal_walk(h, a, b, group_eq, mode)
	when group_eq {
		if h.tainted {
			return false, .Error
		}
	}
	if status == .Ok && h.err.kind == .Memory {
		return false, .Error
	}
	return
}

@(private = "file")
equal_walk :: proc(h: ^Heap, a, b: Value, $group_eq: bool, $mode: Key_Mode) -> (res: bool, status: Status) #no_bounds_check {
	same, open := equal_head(h, a, b, group_eq, mode)
	when group_eq {
		if h.tainted {
			return false, .Error
		}
	}
	if !open {
		return same, .Ok
	}
	if a.kind == .Array && b.kind == .Array {
		ba, bb := (^Array_Block)(a.p), (^Array_Block)(b.p)
		if (ba.flags | bb.flags) & BLOCK_HAS_CONTAINER == 0 {
			xs, ys := array_items(ba), array_items(bb)
			for i in 0 ..< len(xs) {
				if eq, _ := equal_head(h, xs[i], ys[i], group_eq, mode); !eq {
					return false, .Ok
				}
			}
			return true, .Ok
		}
	} else if a.kind == .Object && b.kind == .Object {
		ba, bb := (^Object_Block)(a.p), (^Object_Block)(b.p)
		if (ba.flags | bb.flags) & BLOCK_HAS_CONTAINER == 0 {
			entries_b := object_entries(bb)
			for e, i in object_entries(ba) {
				ks := text_of(e.key)
				j := i if text_of(entries_b[i].key) == ks else find_key(bb, ks)
				if j < 0 {
					return false, .Ok
				}
				if eq, _ := equal_head(h, e.value, entries_b[j].value, group_eq, mode); !eq {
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
			pos := f.i
			f.i += 1
			if f.b.kind == .Object {
				if f.a.p == f.b.p {
					x, y = retain(e.value), retain(e.value)
				} else {
					ob := (^Object_Block)(f.b.p)
					eb := object_entries(ob)
					ks := text_of(e.key)
					idx := pos if pos < len(eb) && text_of(eb[pos].key) == ks else find_key(ob, ks)
					if idx < 0 {
						return false, .Ok
					}
					if small_stack_len(&st) > limit {
						return false, fail(h, .Depth, .Equal)
					}
					same, open = equal_head(h, e.value, eb[idx].value, group_eq, mode)
					when group_eq {
						if h.tainted {
							return false, .Error
						}
					}
					if open {
						push_eq(h, &st, retain(e.value), retain(eb[idx].value)) or_return
						continue
					}
					if !same {
						return false, .Ok
					}
					continue
				}
			} else {
				y = member(h, f.b, text_of(e.key)) or_return
				if y.kind == .Absent {
					return false, .Ok
				}
				x = retain(e.value)
			}
		} else if f.b.kind == .Object && f.c.of.kind == .Node && f.c.children.once && f.c.children.keys_n == 0 {
			d := (^Doc_Block)(f.c.of.p)
			nodes := raw_data(d.doc.nodes)
			cont := nodes[f.c.children.container]
			if cont.spelling & tape.CONTAINER_PARTIAL == 0 {
				end := f.c.children.container + tape.Node_Index(cont.n)
				ob := (^Object_Block)(f.b.p)
				eb := object_entries(ob)
				pushed := false
				for f.c.children.next < end {
					if small_stack_len(&st) > limit {
						return false, fail(h, .Depth, .Equal)
					}
					at := f.c.children.next
					kt, vt := nodes[at], nodes[at + 1]
					val_at := at + 1
					f.c.children.next = val_at + (tape.Node_Index(vt.n) if vt.kind > .Plain else 1)
					f.c.children.place += 1
					pos := f.i
					f.i += 1
					ks: string
					k_owned := ABSENT
					if kt.role == .Key && u8(kt.kind) - u8(tape.Kind.String) <= 1 && kt.n > 0 && kt.spelling & tape.SPELLING_DECODE == 0 {
						ks = string(d.doc.src[kt.lo:][:kt.n])
					} else {
						k_owned = key_value(h, d, at) or_return
						ks = text_of(k_owned)
					}
					idx := pos if pos < len(eb) && text_of(eb[pos].key) == ks else find_key(ob, ks)
					release(h, k_owned)
					if idx < 0 {
						return false, .Ok
					}
					yv := eb[idx].value
					if vt.kind <= .Plain && vt.spelling & tape.SPELLING_DECODE == 0 {
						same, _ = equal_head(h, Value{p = d, n = u32(val_at), kind = .Node}, yv, group_eq, mode)
						if !same {
							return false, .Ok
						}
						continue
					}
					xv := node_value(h, d, val_at) or_return
					same, open = equal_head(h, xv, yv, group_eq, mode)
					if open {
						push_eq(h, &st, xv, retain(yv)) or_return
						pushed = true
						break
					}
					release(h, xv)
					if !same {
						return false, .Ok
					}
				}
				if !pushed {
					drop_eq(h, f)
					small_stack_pop(&st)
				}
				continue
			}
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
		same, open = equal_head(h, x, y, group_eq, mode)
		when group_eq {
			if h.tainted {
				release(h, x)
				release(h, y)
				return false, .Error
			}
		}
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

@(private = "file", cold)
temporal_strings_equal :: #force_no_inline proc(h: ^Heap, a, b: Value) -> bool {
	dka := value_date_kind(h, a) if value_may_have_facts(a) else .None
	dkb := value_date_kind(h, b) if value_may_have_facts(b) else .None
	if dka != .None || dkb != .None {
		if dka != dkb {
			return false
		}
		ka, oka := parse_temporal_key(text_of(a), dka)
		kb, okb := parse_temporal_key(text_of(b), dkb)
		if oka != okb {
			return false
		}
		if oka {
			return temporal_equal(ka, kb)
		}
	}
	return text_of(a) == text_of(b)
}

@(private = "file")
equal_head :: proc(h: ^Heap, a, b: Value, $group_eq: bool, $mode: Key_Mode) -> (same, open: bool) {
	when group_eq {
		an, bn := is_null_or_absent(a), is_null_or_absent(b)
		if an || bn {
			return an && bn, false
		}
	}
	ta, tb := type_of(a), type_of(b)
	if ta != tb {
		return false, false
	}
	#partial switch ta {
	case .Number:
		when group_eq || (.Nan_Equal in mode) {
			na, nb := is_nan_value(a), is_nan_value(b)
			if na || nb {
				return na && nb, false
			}
		}
		return numbers_equal(h, a, b), false
	case .String:
		when .Temporal in mode {
			if value_may_have_facts(a) || value_may_have_facts(b) {
				return temporal_strings_equal(h, a, b), false
			}
		}
		return text_of(a) == text_of(b), false
	case .Bytes:
		x, y := bytes_of(a), bytes_of(b)
		return len(x) == len(y) && (len(x) == 0 || runtime.memory_compare(raw_data(x), raw_data(y), len(x)) == 0), false
	case .Array, .Object:
		if a.kind == b.kind && a.p == b.p && (a.kind == .Array || a.kind == .Object || a.n == b.n) {
			when group_eq || (.Nan_Equal in mode) {
				return true, false
			} else {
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
		}
		na := length_of(h, a)
		if na != length_of(h, b) {
			return false, false
		}
		return true, na > 0
	}
	return true, false
}
