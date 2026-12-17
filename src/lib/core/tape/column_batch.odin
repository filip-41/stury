package tape

import "stury:lib/base/spell"

// Sentinel dictionary ID representing a SQL/Parquet NULL entry in `Column_Dict.ids`.
DICT_NULL_ID :: ~u32(0)

// Optional dictionary table + per-row dictionary IDs (`DICT_NULL_ID` = NULL)
// attached to `Column_Batch` when a column is decoded from a single dictionary.
// Slices remain valid only for the duration of the batch sink call.
Column_Dict :: struct {
	nodes: []Node,
	ids:   []u32,
}

// One decoded columnar batch (a Parquet RowGroup or Arrow RecordBatch) handed
// to a batch sink instead of per-row documents. `cols` is parallel to
// `names`. Valid only for the duration of the sink call.
Column_Batch :: struct {
	format:   ^Format,
	src:      []u8,
	names:    []string,
	cols:     [][]Node,
	dicts:    []Column_Dict, // optional parallel to `cols`; empty when unavailable
	row_mask: []bool, // nil = every row passes
	nrows:    int,
}

// A column requested from a columnar batch scan, resolved by (possibly
// case-insensitive) name against the source schema.
Batch_Col :: struct {
	name: string,
	ci:   bool,
}

// Callback invoked per decoded columnar batch (Parquet RowGroup or Arrow RecordBatch).
// Returning false stops the scan cleanly.
Agg_Sink_Proc :: #type proc(ctx: rawptr, batch: ^Column_Batch) -> bool

// Summary counters returned from columnar batch aggregation scans.
Agg_Scan_Stats :: struct {
	total_rows:   u64,
	bytes_pruned: u64,
}

// Predicate pushdown operators evaluated against columnar statistics and decoded cells.
Col_Op :: enum u8 {
	Eq,
	Ne,
	Lt,
	Le,
	Gt,
	Ge,
	Is_Null,
	Is_Not_Null,
}

Col_Value :: union {
	i64,
	u64,
	f64,
	bool,
	string,
}

Col_Pred :: struct {
	column: string,
	op:     Col_Op,
	value:  Col_Value,
}

// Maximum number of pushed-down scalar predicates retained per columnar scan.
MAX_PUSHED_PREDS :: 16

// Scalar storage category for sound columnar predicate pushdown.
Col_Scalar_Kind :: enum u8 {
	Unsupported,
	Int32, // signed/unsigned integer < 64 bits (fits exactly in f64)
	Int64, // 64-bit integer (exact f64 comparison only below 2^53)
	Float, // floating-point (exact integer comparison only below 2^53)
	Bool,
	Utf8,
}

// True iff `pred` can be soundly evaluated against a column of `kind`.
@(require_results)
col_pred_matches_kind :: proc "contextless" (kind: Col_Scalar_Kind, pred: Col_Pred) -> bool {
	if kind == .Unsupported { return false }
	if pred.op == .Is_Null || pred.op == .Is_Not_Null { return true }
	switch kind {
	case .Unsupported:
		return false
	case .Int32:
		#partial switch v in pred.value {
		case i64, u64: return true
		case f64:      return v == v
		}
	case .Int64:
		#partial switch v in pred.value {
		case i64, u64: return true
		case f64:      return v == v && v > -9_007_199_254_740_992.0 && v < 9_007_199_254_740_992.0
		}
	case .Float:
		#partial switch v in pred.value {
		case i64: return v > -(i64(1) << 53) && v < (i64(1) << 53)
		case u64: return v < (u64(1) << 53)
		case f64: return v == v
		}
	case .Bool:
		_, ok := pred.value.(bool)
		return ok
	case .Utf8:
		_, ok := pred.value.(string)
		return ok
	}
	return false
}

// Resolves `want` against `n` schema columns using exact match first and optional case-folded fallback.
// Returns the matched column index, `-1` if missing, or `-2` if ambiguous.
@(require_results)
agg_resolve_column :: proc(
	n: int,
	want: string,
	ci: bool,
	ctx: $C,
	$col_info: proc "contextless" (ctx: C, i: int) -> (name: string, invalid_utf8: bool),
	$fold_eq: proc(a, b: string) -> bool,
) -> int {
	found := -1
	wt := Token{lo = 0, n = u32(len(want)), kind = .String}
	for i in 0 ..< n {
		name, inv := col_info(ctx, i)
		matched := name == want if !inv else lax_same_text(transmute([]u8)name, Token{lo = 0, n = u32(len(name)), kind = .String, spelling = SPELLING_DECODE | SPELLING_LAX}, transmute([]u8)want, wt)
		if matched {
			if found >= 0 { return -2 }
			found = i
		}
	}
	if found >= 0 || !ci {
		return found
	}
	for i in 0 ..< n {
		name, inv := col_info(ctx, i)
		if inv { continue }
		if fold_eq(name, want) {
			if found >= 0 { return -2 }
			found = i
		}
	}
	return found
}

// Conjunctive (`AND`) predicate filter for columnar scans.
Col_Filter :: struct {
	preds:       []Col_Pred,
	filter_rows: bool,
}

@(private, require_results)
col_cmp_ord :: #force_inline proc "contextless" (a, b: $T, op: Col_Op) -> bool {
	#partial switch op {
	case .Eq: return a == b
	case .Ne: return a != b
	case .Lt: return a < b
	case .Le: return a <= b
	case .Gt: return a > b
	case .Ge: return a >= b
	}
	return false
}

@(private, require_results)
col_flip_op :: #force_inline proc "contextless" (op: Col_Op) -> Col_Op {
	#partial switch op {
	case .Lt: return .Gt
	case .Le: return .Ge
	case .Gt: return .Lt
	case .Ge: return .Le
	}
	return op
}

// Exact comparison between an `f64` and an `i64` (avoiding lossy `f64(i64)` rounding past 2^53).
@(private, require_results)
col_cmp_f64_i64 :: proc "contextless" (f: f64, x: i64, op: Col_Op) -> bool {
	if f != f {
		return op == .Ne
	}
	if f < -9223372036854775808.0 {
		return col_cmp_ord(-1, 0, op)
	}
	if f >= 9223372036854775808.0 {
		return col_cmp_ord(1, 0, op)
	}
	fi := i64(f)
	if fi != x {
		return col_cmp_ord(fi, x, op)
	}
	return col_cmp_ord(f, f64(fi), op)
}

// Exact comparison between an `f64` and a `u64` (avoiding lossy `f64(u64)` rounding past 2^53).
@(private, require_results)
col_cmp_f64_u64 :: proc "contextless" (f: f64, x: u64, op: Col_Op) -> bool {
	if f != f {
		return op == .Ne
	}
	if f < 0.0 {
		return col_cmp_ord(-1, 0, op)
	}
	if f >= 18446744073709551616.0 {
		return col_cmp_ord(1, 0, op)
	}
	fu := u64(f)
	if fu != x {
		return col_cmp_ord(fu, x, op)
	}
	return col_cmp_ord(f, f64(fu), op)
}

// Zero-allocation lexicographical comparison of a `SPELLING_LAX` cell (U+FFFD-replaced UTF-8) against `target`.
@(private, require_results)
col_lax_cmp_str :: proc "contextless" (src: []u8, cell: Node, target: string) -> int {
	if cell.lo > u64(len(src)) || u64(cell.n) > u64(len(src)) - cell.lo {
		return -1 if len(target) > 0 else 0
	}
	pos := cell.lo
	end := cell.lo + u64(cell.n)
	rem := transmute([]u8)target
	for pos < end {
		piece := lax_utf8_piece(src, &pos, end)
		k := min(len(piece), len(rem))
		for i in 0 ..< k {
			if piece[i] != rem[i] {
				return -1 if piece[i] < rem[i] else 1
			}
		}
		if len(rem) < len(piece) {
			return 1
		}
		rem = rem[k:]
	}
	return -1 if len(rem) > 0 else 0
}

// Evaluates a single columnar predicate against a decoded cell node using monomorphized `num_fn`.
@(require_results)
col_cell_matches_pred :: proc "contextless" (slab: []u8, cell: Node, pred: Col_Pred, $num_fn: proc "contextless" (src: []u8, t: Token) -> spell.Number) -> bool {
	if pred.op == .Is_Null { return cell.kind == .Null }
	if pred.op == .Is_Not_Null { return cell.kind != .Null }
	if cell.kind == .Null { return false }

	#partial switch cell.kind {
	case .True, .False:
		bv, ok := pred.value.(bool)
		if !ok { return false }
		a := cell.kind == .True
		#partial switch pred.op {
		case .Eq: return a == bv
		case .Ne: return a != bv
		case .Lt: return !a && bv
		case .Le: return !a || bv
		case .Gt: return a && !bv
		case .Ge: return a || !bv
		}
	case .Number:
		num := num_fn(slab, cell)
		switch num.kind {
		case .Int:
			ai := i64(num.bits)
			#partial switch pv in pred.value {
			case i64: return col_cmp_ord(ai, pv, pred.op)
			case u64:
				if ai < 0 { return pred.op == .Ne || pred.op == .Lt || pred.op == .Le }
				return col_cmp_ord(u64(ai), pv, pred.op)
			case f64: return col_cmp_f64_i64(pv, ai, col_flip_op(pred.op))
			}
		case .Uint:
			au := num.bits
			#partial switch pv in pred.value {
			case u64: return col_cmp_ord(au, pv, pred.op)
			case i64:
				if pv < 0 { return pred.op == .Ne || pred.op == .Gt || pred.op == .Ge }
				return col_cmp_ord(au, u64(pv), pred.op)
			case f64: return col_cmp_f64_u64(pv, au, col_flip_op(pred.op))
			}
		case .Float:
			af := transmute(f64)num.bits
			#partial switch pv in pred.value {
			case f64: return col_cmp_ord(af, pv, pred.op)
			case i64: return col_cmp_f64_i64(af, pv, pred.op)
			case u64: return col_cmp_f64_u64(af, pv, pred.op)
			case:     return false
			}
		case .Wide:
			return false
		}
	case .String, .Bytes:
		sv, ok := pred.value.(string)
		if !ok { return false }
		if cell.spelling & SPELLING_LAX != 0 {
			return col_cmp_ord(col_lax_cmp_str(slab, cell, sv), 0, pred.op)
		}
		return col_cmp_ord(string(slab[cell.lo:][:cell.n]), sv, pred.op)
	}
	return false
}
