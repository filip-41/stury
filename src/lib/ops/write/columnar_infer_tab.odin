package write

import "base:intrinsics"
import "stury:lib/core/tape"

// Column-major schema inference fast path for uniform fixed-stride `Tabular_Ext` documents.

@(private = "file")
widen_tab_dsv :: proc(nodes: [^]tape.Node, dst: ^Columnar_Node, start_k, nrows: int, start_at, stride: tape.Node_Index) -> Error #no_bounds_check {
	dsv_widen_utf8(dst)
	cur_at := start_at
	for j := start_k; j < nrows; j += 1 {
		tk := nodes[cur_at].kind
		if tk == .Null {
			dst.nullable = true
		} else if tk == .Array || tk == .Object || tk == .Bytes {
			return Refused{cur_at, .No_Spelling}
		}
		cur_at += stride
	}
	return nil
}

@(require_results)
columnar_infer_uniform_tabular_col :: proc(
	doc: ^tape.Document,
	first_cell: tape.Node_Index,
	stride: tape.Node_Index,
	nrows: int,
	fast_text_num: bool,
	dst: ^Columnar_Node,
	key_scratch: ^[dynamic]u8,
	$CHECK_TIME_UTC: bool,
) -> (fallback_k: int, err: Error) #no_bounds_check {
	nodes := raw_data(doc.nodes)
	src := doc.src
	at := first_cell
	k := 0

	// Skip leading nulls to find the first non-null cell.
	for k < nrows {
		if nodes[at].kind != .Null {
			break
		}
		dst.nullable = true
		at += stride
		k += 1
	}
	if k >= nrows {
		return -1, nil
	}

	// Fast column-major specialization based on the first non-null value kind.
	is_dsv := doc.format != nil && .Dsv_Text_Coerce in doc.format.caps
	first_kind := nodes[at].kind
	#partial switch first_kind {
	case .String, .Plain:
		has_dates := .Dates in doc.flags
		dst.kind, dst.seen = .Utf8, true
		if has_dates {
			di, derr := columnar_node_date_kind(doc, at, key_scratch)
			if derr != nil { return -1, derr }
			dst.date_kind, dst.time_utc, dst.has_nanos, dst.ns_overflow = di.kind, di.time_utc, di.has_nanos, di.ns_overflow
		}
		at += stride
		k += 1
		for k < nrows {
			tk := nodes[at].kind
			if tk == .String || tk == .Plain {
				if has_dates && dst.date_kind != .None {
					di, derr := columnar_node_date_kind(doc, at, key_scratch)
					if derr != nil { return -1, derr }
					dst.has_nanos |= di.has_nanos
					dst.ns_overflow |= di.ns_overflow
					utc_mismatch := false
					when CHECK_TIME_UTC {
						utc_mismatch = di.kind == .Local_Time && di.time_utc != dst.time_utc
					}
					if di.kind != dst.date_kind || utc_mismatch || (dst.has_nanos && dst.ns_overflow) {
						dst.date_kind, dst.time_utc, dst.has_nanos, dst.ns_overflow = .None, false, false, false
					}
				}
				at += stride
				k += 1
				continue
			}
			if tk == .Null {
				dst.nullable = true
				at += stride
				k += 1
				continue
			}
			if is_dsv && (tk == .Number || tk == .True || tk == .False) {
				return -1, widen_tab_dsv(nodes, dst, k, nrows, at, stride)
			}
			return -1, Refused{at, .No_Spelling}
		}
		return -1, nil

	case .True, .False:
		dst.kind, dst.seen = .Boolean, true
		at += stride
		k += 1
		for k < nrows {
			tk := nodes[at].kind
			if tk == .True || tk == .False {
				at += stride
				k += 1
				continue
			}
			if tk == .Null {
				dst.nullable = true
				at += stride
				k += 1
				continue
			}
			if is_dsv && (tk == .String || tk == .Plain || tk == .Number) {
				return -1, widen_tab_dsv(nodes, dst, k, nrows, at, stride)
			}
			return -1, Refused{at, .No_Spelling}
		}
		return -1, nil

	case .Bytes:
		dst.kind, dst.seen = .Binary, true
		at += stride
		k += 1
		for k < nrows {
			tk := nodes[at].kind
			if tk == .Bytes {
				at += stride
				k += 1
				continue
			}
			if tk == .Null {
				dst.nullable = true
				at += stride
				k += 1
				continue
			}
			return -1, Refused{at, .No_Spelling}
		}
		return -1, nil

	case .Number:
		// Register-resident numeric inference with a tight float64 validation loop once widened.
		domain := tape.Number_Domain.None
		nullable := dst.nullable

		for k < nrows {
			t := nodes[at]
			if t.kind == .Null {
				nullable = true
				at += stride
				k += 1
				continue
			}
			if t.kind != .Number {
				if is_dsv && (t.kind == .String || t.kind == .Plain || t.kind == .True || t.kind == .False) {
					dst.nullable = nullable
					return -1, widen_tab_dsv(nodes, dst, k, nrows, at, stride)
				}
				return -1, Refused{at, .No_Spelling}
			}

			next, ok := tape.widen_number_node(domain, doc, src, at, t, fast_text_num)
			if intrinsics.expect(!ok, false) {
				if is_dsv {
					dst.nullable = nullable
					return -1, widen_tab_dsv(nodes, dst, k, nrows, at, stride)
				}
				return -1, Refused{at, .No_Spelling}
			}
			domain = next
			at += stride
			k += 1
		}

		dst.nullable = nullable
		dst.num = domain
		dst.seen = true
		dst.kind = .Double if domain == .Float else .Int64
		return -1, nil
	}

	// Fallback for nested/exotic cell kinds inside a tabular column.
	return k, nil
}
