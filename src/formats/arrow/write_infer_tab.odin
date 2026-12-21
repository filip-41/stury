package arrow

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Column-major schema inference fast path for uniform fixed-stride `Tabular_Ext` documents.

@(private, require_results)
infer_uniform_tabular_col :: proc(
	doc: ^tape.Document,
	first_cell: tape.Node_Index,
	stride: tape.Node_Index,
	nrows: int,
	fast_text_num: bool,
	dst: ^ops_write.Columnar_Node,
	visit_seq: ^u64,
	stack: ^[dynamic]ops_write.Columnar_Infer_Frame,
	key_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> Write_Error #no_bounds_check {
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
		return nil
	}

	// Fast column-major specialization based on the first non-null value kind.
	is_dsv := doc.format != nil && doc.format.options == .Dsv
	widen_dsv_utf8 :: proc(nodes: [^]tape.Node, dst: ^ops_write.Columnar_Node, start_k, nrows: int, start_at, stride: tape.Node_Index) -> Write_Error {
		dst.kind, dst.seen, dst.date_kind, dst.num = .Utf8, true, .None, .None
		cur_at := start_at
		for j := start_k; j < nrows; j += 1 {
			tk := nodes[cur_at].kind
			if tk == .Null {
				dst.nullable = true
			} else if tk == .Array || tk == .Object || tk == .Bytes {
				return ops_write.Refused{cur_at, .No_Spelling}
			}
			cur_at += stride
		}
		return nil
	}

	first_kind := nodes[at].kind
	#partial switch first_kind {
	case .String, .Plain:
		has_dates := .Dates in doc.flags
		dst.kind, dst.seen = .Utf8, true
		if has_dates {
			dk, _, derr := ops_write.columnar_node_date_kind(doc, at, key_scratch)
			if derr != nil { return derr }
			dst.date_kind = dk
		}
		at += stride
		k += 1
		for k < nrows {
			tk := nodes[at].kind
			if tk == .String || tk == .Plain {
				if has_dates && dst.date_kind != .None {
					dk, _, derr := ops_write.columnar_node_date_kind(doc, at, key_scratch)
					if derr != nil { return derr }
					if dk != dst.date_kind {
						dst.date_kind = .None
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
				return widen_dsv_utf8(nodes, dst, k, nrows, at, stride)
			}
			return ops_write.Refused{at, .No_Spelling}
		}
		return nil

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
				return widen_dsv_utf8(nodes, dst, k, nrows, at, stride)
			}
			return ops_write.Refused{at, .No_Spelling}
		}
		return nil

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
			return ops_write.Refused{at, .No_Spelling}
		}
		return nil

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
					return widen_dsv_utf8(nodes, dst, k, nrows, at, stride)
				}
				return ops_write.Refused{at, .No_Spelling}
			}

			// Tight float64 phase: once promoted to `.Float`, only verify valid non-`.Wide` numbers.
			if domain == .Float && fast_text_num {
				for k < nrows {
					tn := nodes[at]
					if tn.kind == .Number {
						sp := tn.spelling
						if intrinsics.expect(sp != 0 && sp & (tape.NUMBER_KIND | tape.NUMBER_EXP | tape.NUMBER_POINT) == 0, true) {
							idig, fdig := tape.number_digits(sp)
							if intrinsics.expect(uint(idig - 1) < 30 && fdig < 31, true) {
								at += stride
								k += 1
								continue
							}
						}
						if _, ok := tape.widen_number_node(.Float, doc, src, at, tn, true); !ok {
							if is_dsv {
								dst.nullable = nullable
								return widen_dsv_utf8(nodes, dst, k, nrows, at, stride)
							}
							return ops_write.Refused{at, .No_Spelling}
						}
						at += stride
						k += 1
						continue
					}
					if tn.kind == .Null {
						nullable = true
						at += stride
						k += 1
						continue
					}
					if is_dsv && (tn.kind == .String || tn.kind == .Plain || tn.kind == .True || tn.kind == .False) {
						dst.nullable = nullable
						return widen_dsv_utf8(nodes, dst, k, nrows, at, stride)
					}
					return ops_write.Refused{at, .No_Spelling}
				}
				break
			}

			next, ok := tape.widen_number_node(domain, doc, src, at, t, fast_text_num)
			if intrinsics.expect(!ok, false) {
				if is_dsv {
					dst.nullable = nullable
					return widen_dsv_utf8(nodes, dst, k, nrows, at, stride)
				}
				return ops_write.Refused{at, .No_Spelling}
			}
			domain = next
			at += stride
			k += 1
		}

		dst.nullable = nullable
		dst.num = domain
		dst.seen = true
		dst.kind = .Double if domain == .Float else .Int64
		return nil
	}

	// Fallback for nested/exotic cell kinds inside a tabular column.
	r := tape.Reader{doc = doc}
	for k < nrows {
		ops_write.columnar_merge_value(doc, r, at, dst, fast_text_num, ARROW_INFER_CFG, visit_seq, stack, key_scratch, a) or_return
		at += stride
		k += 1
	}
	return nil
}
