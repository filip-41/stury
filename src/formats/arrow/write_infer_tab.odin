package arrow

import "base:runtime"
import "stury:lib/base/spell"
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
	dst: ^Inferred_Field,
	key_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> Write_Error #no_bounds_check {
	nodes := raw_data(doc.nodes)
	src := doc.src
	src_p := raw_data(src)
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
	first_kind := nodes[at].kind
	#partial switch first_kind {
	case .String, .Plain:
		dst.kind, dst.seen = .Utf8, true
		for k < nrows {
			tk := nodes[at].kind
			if tk == .String || tk == .Plain {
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

	case .True, .False:
		dst.kind, dst.seen = .Bool, true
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
			return ops_write.Refused{at, .No_Spelling}
		}
		return nil

	case .Bytes:
		dst.kind, dst.seen = .Binary, true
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
		// Register-resident numeric inference with fast signed-int and float64 phases.
		kind := Type_Kind.Null
		is_signed := true
		has_neg_int := false
		nullable := dst.nullable
		seen := false

		for k < nrows {
			t := nodes[at]
			if t.kind == .Null {
				nullable = true
				at += stride
				k += 1
				continue
			}
			if t.kind != .Number {
				return ops_write.Refused{at, .No_Spelling}
			}

			// Tight float64 phase: once promoted to `.Floating_Point`, only verify valid non-`.Wide` numbers.
			if kind == .Floating_Point && fast_text_num {
				for k < nrows {
					tn := nodes[at]
					if tn.kind == .Number {
						sp := tn.spelling
						if sp & (tape.NUMBER_KIND | tape.NUMBER_EXP | tape.NUMBER_POINT) == 0 {
							idig, fdig := tape.number_digits(sp)
							if idig > 0 && idig < 31 && fdig < 31 && idig + fdig <= 18 {
								at += stride
								k += 1
								continue
							}
						}
						fast_ok := false
						n := int(tn.n)
						if sp & (tape.NUMBER_KIND | tape.SPELLING_DECODE) == 0 && n > 0 && n <= 18 {
							p := src_p[tn.lo:]
							i := 0
							valid := true
							if p[0] == '-' {
								if n < 2 { valid = false } else { i = 1 }
							}
							if valid {
								c0 := p[i]
								if c0 - '0' > 9 {
									valid = false
								} else {
									i += 1
									if c0 == '0' && i < n && p[i] != '.' {
										valid = false
									} else {
										has_dot := false
										for ; i < n; i += 1 {
											c := p[i]
											if c - '0' <= 9 { continue }
											if c == '.' && !has_dot && i + 1 < n {
												has_dot = true
												continue
											}
											valid = false
											break
										}
									}
								}
							}
							fast_ok = valid
						}
						if !fast_ok {
							num, ok := tape.node_number(doc, at)
							if !ok || num.kind == .Wide {
								return ops_write.Refused{at, .No_Spelling}
							}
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
					return ops_write.Refused{at, .No_Spelling}
				}
				break
			}

			// Tight signed-int phase: pre-spelled digit counts avoid reading `doc.src` entirely.
			if kind == .Int && is_signed && fast_text_num {
				sp := t.spelling
				if sp & (tape.NUMBER_KIND | tape.NUMBER_EXP | tape.NUMBER_POINT) == 0 {
					idig, fdig := tape.number_digits(sp)
					if fdig == 0 && idig > 0 && idig <= 18 {
						if int(t.n) > idig && (t.n != 2 || src_p[t.lo + 1] != '0') {
							has_neg_int = true
						}
						at += stride
						k += 1
						continue
					}
				}
				if sp & (tape.NUMBER_KIND | tape.SPELLING_DECODE) == 0 && t.n > 0 && t.n <= 18 {
					n := int(t.n)
					p := src_p[t.lo:]
					i := 0
					neg := false
					valid := true
					if p[0] == '-' {
						if n < 2 { valid = false } else { neg = true; i = 1 }
					}
					if valid {
						c0 := p[i]
						if c0 - '0' > 9 {
							valid = false
						} else {
							i += 1
							if c0 == '0' {
								if i == n {
									at += stride
									k += 1
									continue
								}
								valid = false
							} else {
								for ; i < n; i += 1 {
									if p[i] - '0' > 9 {
										valid = false
										break
									}
								}
								if valid {
									if neg { has_neg_int = true }
									at += stride
									k += 1
									continue
								}
							}
						}
					}
				}
			}

			nk: spell.Number_Kind
			is_neg: bool
			if fast_text_num {
				ok: bool
				nk, is_neg, ok = classify_short_text_number(src, t)
				if !ok {
					num, nok := tape.node_number(doc, at)
					if !nok { return ops_write.Refused{at, .No_Spelling} }
					nk = num.kind
					is_neg = num.kind == .Int && i64(num.bits) < 0
				}
			} else {
				num, nok := tape.node_number(doc, at)
				if !nok { return ops_write.Refused{at, .No_Spelling} }
				nk = num.kind
				is_neg = num.kind == .Int && i64(num.bits) < 0
			}
			switch nk {
			case .Int:
				if is_neg { has_neg_int = true }
				if !seen || kind == .Null {
					kind, is_signed, seen = .Int, true, true
				} else if kind == .Int && !is_signed && is_neg {
					kind = .Floating_Point
				}
			case .Uint:
				if !seen || kind == .Null {
					kind, is_signed, seen = .Int, false, true
				} else if kind == .Int && is_signed {
					if has_neg_int {
						kind = .Floating_Point
					} else {
						is_signed = false
					}
				}
			case .Float:
				kind, seen = .Floating_Point, true
			case .Wide:
				return ops_write.Refused{at, .No_Spelling}
			}
			at += stride
			k += 1
		}

		dst.nullable = nullable
		dst.seen = seen
		dst.has_neg_int = has_neg_int
		dst.kind = kind
		if kind == .Int {
			dst.bit_width = 64
			dst.is_signed = is_signed
		} else if kind == .Floating_Point {
			dst.precision = .Double
		}
		return nil
	}

	// Fallback for nested/exotic cell kinds inside a tabular column.
	for k < nrows {
		infer_merge_value(doc, at, dst, fast_text_num, key_scratch, a) or_return
		at += stride
		k += 1
	}
	return nil
}
