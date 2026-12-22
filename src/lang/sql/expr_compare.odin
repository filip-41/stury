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
sql_compare_node_scalar :: #force_inline proc(h: ^query.Heap, a, b: query.Value, $is_double: bool) -> (cmp: int, valid: bool, handled: bool) {
	EXACT_INT_BOUND :: i64(1) << 53
	when is_double {
		if math.is_nan(b.f) { return 0, false, true }
	}
	d := (^query.Doc_Block)(a.p)
	at := tape.Node_Index(a.n)
	n, nok := tape.node_number(&d.doc, at)
	if !nok { return 0, false, false }
	if n.kind == .Int {
		av := i64(n.bits)
		when !is_double {
			return int(av > b.i) - int(av < b.i), true, true
		} else {
			if av > -EXACT_INT_BOUND && av < EXACT_INT_BOUND {
				af := f64(av)
				return int(af > b.f) - int(af < b.f), true, true
			}
			return query.compare_numbers(h, query.int_value(av), b), true, true
		}
	}
	if n.kind == .Float && node_float_is_exact(&d.doc, at) {
		af := transmute(f64)n.bits
		if math.is_nan(af) { return 0, false, true }
		when is_double {
			return int(af > b.f) - int(af < b.f), true, true
		} else {
			if b.i > -EXACT_INT_BOUND && b.i < EXACT_INT_BOUND {
				bf := f64(b.i)
				return int(af > bf) - int(af < bf), true, true
			}
			return query.compare_numbers(h, query.double_value(af), b), true, true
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
		if c, v, ok := sql_compare_node_scalar(h, a, b, false); ok { return c, v }
	} else if a.kind == .Int && b.kind == .Node {
		if c, v, ok := sql_compare_node_scalar(h, b, a, false); ok { return -c, v }
	} else if a.kind == .Node && b.kind == .Double {
		if c, v, ok := sql_compare_node_scalar(h, a, b, true); ok { return c, v }
	} else if a.kind == .Double && b.kind == .Node {
		if c, v, ok := sql_compare_node_scalar(h, b, a, true); ok { return -c, v }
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
		dka, dkb := query.value_date_kind(h, a), query.value_date_kind(h, b)
		if dka != .None && dkb != .None {
			if ka, oka := query.parse_temporal_key(query.text_of(a), dka); oka {
				if kb, okb := query.parse_temporal_key(query.text_of(b), dkb); okb {
					if cmp, cok := query.temporal_compare(ka, kb); cok {
						return cmp == 0, .Ok
					}
				}
			}
		}
		return query.text_of(a) == query.text_of(b), .Ok
	}
	return query.equal(h, a, b)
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
		dka, dkb := query.value_date_kind(h, a), query.value_date_kind(h, b)
		if dka != .None && dkb != .None {
			if ka, oka := query.parse_temporal_key(query.text_of(a), dka); oka {
				if kb, okb := query.parse_temporal_key(query.text_of(b), dkb); okb {
					if tc, cok := query.temporal_compare(ka, kb); cok {
						return tc, true, .Ok
					}
				}
			}
		}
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
