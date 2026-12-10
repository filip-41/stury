package sql

import "core:math"
import "stury:lib/core/tape"
import "stury:lib/query"

// SQL numeric/value equality (`sql_equal`), iterative NaN-collapsing `sql_group_equal`,
// non-null ordering (`sql_compare_non_null`), and total `ORDER BY` ordering (`sql_order_compare`).

// True when a non-binary `.Node` with `n.kind == .Float` is an actual floating-point literal (not a wide plain integer
// `< min(i64)` or `> max(u64)` that lossily rounded into `f64`).
@(private)
node_float_is_exact :: #force_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> bool {
	if doc.format != nil && .Binary in doc.format.caps {
		return false
	}
	form, _ := tape.number_form(doc, at)
	return form.frac_digits != 0 || form.exponent || form.point || form.kind != 0
}

// Single-parse SQL numeric comparison (avoids parsing `.Node` numbers twice for NaN check + compare).
// Returns `valid = false` when either operand is NaN.
@(private = "file")
sql_compare_node_int :: #force_inline proc(h: ^query.Heap, a: query.Value, bi: i64) -> (cmp: int, valid: bool, handled: bool) {
	EXACT_INT_BOUND :: i64(1) << 53
	d := (^query.Doc_Block)(a.p)
	at := tape.Node_Index(a.n)
	if n, nok := tape.node_number(&d.doc, at); nok {
		if n.kind == .Int {
			av := i64(n.bits)
			return int(av > bi) - int(av < bi), true, true
		}
		if n.kind == .Float && node_float_is_exact(&d.doc, at) {
			af := transmute(f64)n.bits
			if math.is_nan(af) {
				return 0, false, true
			}
			if bi > -EXACT_INT_BOUND && bi < EXACT_INT_BOUND {
				bf := f64(bi)
				return int(af > bf) - int(af < bf), true, true
			}
			return query.compare_numbers(h, query.double_value(af), query.int_value(bi)), true, true
		}
	}
	return 0, false, false
}

@(private = "file")
sql_compare_node_double :: #force_inline proc(h: ^query.Heap, a: query.Value, bf: f64) -> (cmp: int, valid: bool, handled: bool) {
	EXACT_INT_BOUND :: i64(1) << 53
	if math.is_nan(bf) {
		return 0, false, true
	}
	d := (^query.Doc_Block)(a.p)
	at := tape.Node_Index(a.n)
	if n, nok := tape.node_number(&d.doc, at); nok {
		if n.kind == .Float && node_float_is_exact(&d.doc, at) {
			af := transmute(f64)n.bits
			if math.is_nan(af) {
				return 0, false, true
			}
			return int(af > bf) - int(af < bf), true, true
		}
		if n.kind == .Int {
			av := i64(n.bits)
			if av > -EXACT_INT_BOUND && av < EXACT_INT_BOUND {
				af := f64(av)
				return int(af > bf) - int(af < bf), true, true
			}
			return query.compare_numbers(h, query.int_value(av), query.double_value(bf)), true, true
		}
	}
	return 0, false, false
}

@(private = "file")
sql_compare_numbers :: #force_inline proc(h: ^query.Heap, a, b: query.Value) -> (cmp: int, valid: bool) {
	if a.kind == .Int && b.kind == .Int {
		return int(a.i > b.i) - int(a.i < b.i), true
	}
	if a.kind == .Double && b.kind == .Double {
		if math.is_nan(a.f) || math.is_nan(b.f) {
			return 0, false
		}
		return int(a.f > b.f) - int(a.f < b.f), true
	}
	if a.kind == .Node && b.kind == .Int {
		if c, v, ok := sql_compare_node_int(h, a, b.i); ok {
			return c, v
		}
	} else if a.kind == .Int && b.kind == .Node {
		if c, v, ok := sql_compare_node_int(h, b, a.i); ok {
			return -c, v
		}
	} else if a.kind == .Node && b.kind == .Double {
		if c, v, ok := sql_compare_node_double(h, a, b.f); ok {
			return c, v
		}
	} else if a.kind == .Double && b.kind == .Node {
		if c, v, ok := sql_compare_node_double(h, b, a.f); ok {
			return -c, v
		}
	} else if a.kind == .Node && b.kind == .Node {
		da, db := (^query.Doc_Block)(a.p), (^query.Doc_Block)(b.p)
		ata, atb := tape.Node_Index(a.n), tape.Node_Index(b.n)
		na, oka := tape.node_number(&da.doc, ata)
		nb, okb := tape.node_number(&db.doc, atb)
		if oka && okb {
			if na.kind == .Int && nb.kind == .Int {
				av, bv := i64(na.bits), i64(nb.bits)
				return int(av > bv) - int(av < bv), true
			}
			if na.kind == .Float && nb.kind == .Float &&
				node_float_is_exact(&da.doc, ata) &&
				node_float_is_exact(&db.doc, atb) {
				af, bf := transmute(f64)na.bits, transmute(f64)nb.bits
				if math.is_nan(af) || math.is_nan(bf) {
					return 0, false
				}
				return int(af > bf) - int(af < bf), true
			}
		}
	}
	if query.is_nan_value(a) || query.is_nan_value(b) {
		return 0, false
	}
	return query.compare_numbers(h, a, b), true
}

// SQL equality between two non-null values (1 == 1.0 is true; NaN == NaN is false across `.Double`, `.Node`, and `.Overlay`).
@(private)
sql_equal :: proc(h: ^query.Heap, a, b: query.Value, saw_str_num: ^bool = nil) -> (eq: bool, st: query.Status) {
	ta, tb := query.type_of(a), query.type_of(b)
	if ta != tb {
		if saw_str_num != nil && ((ta == .String && tb == .Number) || (ta == .Number && tb == .String)) {
			saw_str_num^ = true
		}
		return false, .Ok
	}
	#partial switch ta {
	case .False, .True:
		return true, .Ok
	case .Number:
		cmp, valid := sql_compare_numbers(h, a, b)
		return valid && cmp == 0, .Ok
	case .String:
		return query.text_of(a) == query.text_of(b), .Ok
	}
	return query.equal(h, a, b)
}

@(private = "file")
group_equal_head :: #force_inline proc(h: ^query.Heap, a, b: query.Value) -> (same, open: bool) {
	an, bn := is_sql_null(a), is_sql_null(b)
	if an || bn {
		return an && bn, false
	}
	ta, tb := query.type_of(a), query.type_of(b)
	if ta != tb {
		return false, false
	}
	switch ta {
	case .Absent, .Null, .False, .True:
		return true, false
	case .Number:
		na, nb := query.is_nan_value(a), query.is_nan_value(b)
		if na || nb {
			return na && nb, false
		}
		return query.numbers_equal(h, a, b), false
	case .String:
		return query.text_of(a) == query.text_of(b), false
	case .Bytes:
		ba, bb := query.bytes_of(a), query.bytes_of(b)
		return len(ba) == len(bb) && query.compare_bytes(ba, bb) == 0, false
	case .Array, .Object:
		return true, true
	}
	return false, false
}

// Iterative deep equality for SQL `GROUP BY` / `DISTINCT` / `COUNT(DISTINCT)` where `NaN` equals `NaN`
// (including inside nested arrays and objects).
@(private)
sql_group_equal :: proc(h: ^query.Heap, a, b: query.Value) -> (eq: bool, st: query.Status) {
	same, open := group_equal_head(h, a, b)
	if !open {
		if h.tainted { return false, .Error }
		return same, .Ok
	}
	// Fast zero-allocation path for flat built objects with identical key order (e.g. SQL UNION / DISTINCT rows).
	if a.kind == .Object && b.kind == .Object {
		ea := query.entries_of(a)
		eb := query.entries_of(b)
		if len(ea) != len(eb) {
			return false, .Ok
		}
		fast_ok := true
		for i in 0 ..< len(ea) {
			if query.text_of(ea[i].key) != query.text_of(eb[i].key) {
				fast_ok = false
				break
			}
			vsame, vopen := group_equal_head(h, ea[i].value, eb[i].value)
			if vopen {
				fast_ok = false
				break
			}
			if h.tainted {
				return false, .Error
			}
			if !vsame {
				return false, .Ok
			}
		}
		if fast_ok {
			return true, .Ok
		}
	}

	Group_Eq_Frame :: struct {
		a, b:   query.Value,
		ca, cb: query.Cursor,
		is_obj: bool,
	}
	alloc := query.heap_allocator(h)
	limit := query.depth_limit(h)
	stack := make([dynamic]Group_Eq_Frame, 0, 8, alloc)
	defer {
		for &f in stack {
			query.cursor_close(&f.ca)
			if !f.is_obj {
				query.cursor_close(&f.cb)
			}
			query.release(h, f.a)
			query.release(h, f.b)
		}
		delete(stack)
	}

	push_pair :: proc(
		h: ^query.Heap,
		stack: ^[dynamic]Group_Eq_Frame,
		limit: int,
		x, y: query.Value,
	) -> (ok_len: bool, st: query.Status) {
		if len(stack^) > limit {
			query.release(h, x)
			query.release(h, y)
			return false, query.fail(h, .Depth, .Equal)
		}
		la, lb := query.length_of(h, x), query.length_of(h, y)
		if h.tainted {
			query.release(h, x)
			query.release(h, y)
			return false, .Error
		}
		if la != lb {
			query.release(h, x)
			query.release(h, y)
			return false, .Ok
		}
		if la == 0 {
			query.release(h, x)
			query.release(h, y)
			return true, .Ok
		}
		is_obj := query.type_of(x) == .Object
		ca, sa := query.cursor_open(h, x)
		if sa != .Ok {
			query.cursor_close(&ca)
			query.release(h, x)
			query.release(h, y)
			return false, sa
		}
		cb: query.Cursor
		if !is_obj {
			sb: query.Status
			cb, sb = query.cursor_open(h, y)
			if sb != .Ok {
				query.cursor_close(&cb)
				query.cursor_close(&ca)
				query.release(h, x)
				query.release(h, y)
				return false, sb
			}
		}
		if _, aerr := append(stack, Group_Eq_Frame{a = x, b = y, ca = ca, cb = cb, is_obj = is_obj}); aerr != nil {
			query.cursor_close(&ca)
			if !is_obj { query.cursor_close(&cb) }
			query.release(h, x)
			query.release(h, y)
			return false, query.fail(h, .Memory, .Equal)
		}
		return true, .Ok
	}

	ok_len := push_pair(h, &stack, limit, query.retain(a), query.retain(b)) or_return
	if !ok_len {
		return false, .Ok
	}

	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		va, vb: query.Value
		if !f.is_obj {
			ka, xa, ma, sa := query.cursor_next(h, &f.ca)
			query.release(h, ka)
			if sa != .Ok {
				query.release(h, xa)
				return false, sa
			}
			kb, xb, mb, sb := query.cursor_next(h, &f.cb)
			query.release(h, kb)
			if sb != .Ok {
				query.release(h, xa)
				query.release(h, xb)
				return false, sb
			}
			if !ma || !mb {
				query.release(h, xa)
				query.release(h, xb)
				if ma != mb {
					return false, .Ok
				}
				query.cursor_close(&f.ca)
				query.cursor_close(&f.cb)
				query.release(h, f.a)
				query.release(h, f.b)
				pop(&stack)
				continue
			}
			va, vb = xa, xb
		} else {
			ka, xa, ma, sa := query.cursor_next(h, &f.ca)
			if sa != .Ok {
				query.release(h, ka)
				query.release(h, xa)
				return false, sa
			}
			if !ma {
				query.release(h, ka)
				query.release(h, xa)
				query.cursor_close(&f.ca)
				query.release(h, f.a)
				query.release(h, f.b)
				pop(&stack)
				continue
			}
			xb, mst := query.member(h, f.b, query.text_of(ka))
			query.release(h, ka)
			if mst != .Ok || xb.kind == .Absent {
				query.release(h, xa)
				query.release(h, xb)
				return false, mst
			}
			va, vb = xa, xb
		}

		child_same, child_open := group_equal_head(h, va, vb)
		if !child_open {
			query.release(h, va)
			query.release(h, vb)
			if h.tainted { return false, .Error }
			if !child_same { return false, .Ok }
			continue
		}
		pair_ok := push_pair(h, &stack, limit, va, vb) or_return
		if !pair_ok {
			return false, .Ok
		}
	}
	return true, .Ok
}

// SQL ordering comparison between two NON-NULL values. Returns `valid = false` for incomparable types or NaN.
@(private)
sql_compare_non_null :: proc(h: ^query.Heap, a, b: query.Value, saw_str_num: ^bool = nil) -> (cmp: int, valid: bool, st: query.Status) {
	ta, tb := query.type_of(a), query.type_of(b)
	if ta != tb {
		if (ta == .False || ta == .True) && (tb == .False || tb == .True) {
			return (1 if ta == .True else 0) - (1 if tb == .True else 0), true, .Ok
		}
		if saw_str_num != nil && ((ta == .String && tb == .Number) || (ta == .Number && tb == .String)) {
			saw_str_num^ = true
		}
		return 0, false, .Ok
	}
	switch ta {
	case .Absent, .Null:
		return 0, false, .Ok
	case .False, .True:
		return 0, true, .Ok
	case .Number:
		cmp, valid = sql_compare_numbers(h, a, b)
		return cmp, valid, .Ok
	case .String:
		return query.compare_bytes(transmute([]u8)query.text_of(a), transmute([]u8)query.text_of(b)), true, .Ok
	case .Bytes:
		return query.compare_bytes(query.bytes_of(a), query.bytes_of(b)), true, .Ok
	case .Array, .Object:
		c, cst := query.compare(h, a, b, query.JSON_ORDER)
		return c, cst == .Ok, cst
	}
	return 0, false, .Ok
}

// Total ordering for SQL `ORDER BY` (with `ASC`/`DESC` and `NULLS FIRST`/`NULLS LAST`).
@(private)
sql_order_compare :: proc(h: ^query.Heap, a, b: query.Value, desc: bool, nulls_first: Maybe(bool)) -> (cmp: int, st: query.Status) {
	an, bn := is_sql_null(a), is_sql_null(b)
	if an || bn {
		if an && bn {
			return 0, .Ok
		}
		// DuckDB default: NULLS LAST for both ASC and DESC unless overridden.
		nf := nulls_first.? or_else false
		if an {
			return -1 if nf else 1, .Ok
		}
		return 1 if nf else -1, .Ok
	}
	c, valid, cst := sql_compare_non_null(h, a, b)
	if cst != .Ok {
		return 0, cst
	}
	if !valid {
		c, cst = query.compare(h, a, b, query.JSON_ORDER)
		if cst != .Ok {
			return 0, cst
		}
	}
	return -c if desc else c, .Ok
}
