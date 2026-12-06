package parquet

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Parquet PLAIN physical column value encoder using SWAR `spell.number_int` / `spell.number_fraction`
// over walk-spelled numeric tokens and per-column min/max `Statistics` generation.

@(private = "file", require_results)
read_strict_number :: #force_inline proc "contextless" (src: []u8, t: tape.Node) -> (num: spell.Number, ok: bool) #no_bounds_check {
	hi := t.lo + u64(t.n)
	if t.spelling != 0 && t.spelling & (tape.NUMBER_KIND | tape.NUMBER_EXP | tape.NUMBER_POINT) == 0 {
		int_d, frac_d := tape.number_digits(t.spelling)
		if frac_d == 0 {
			if int_d > 0 && int_d <= 19 {
				if v, vok := spell.number_int(src, t.lo, hi, int_d); vok {
					return v, true
				}
			}
		} else if int_d > 0 && int_d < 31 && frac_d < 31 {
			return spell.number_fraction(src, t.lo, hi, int_d, frac_d), true
		}
	}
	return spell.number_strict(src, t.lo, hi)
}

@(private, require_results)
encode_plain_column_values :: proc(
	doc: ^tape.Document,
	vals: []tape.Node_Index,
	se: ^Schema_Element,
	inf: Col_Infer,
	out: ^[dynamic]u8,
	st: ^Statistics,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> Write_Error #no_bounds_check {
	if len(vals) == 0 { return nil }
	nodes := raw_data(doc.nodes)
	src := doc.src
	not_held := .Held not_in doc.flags
	strict_num := not_held && doc.format != nil && doc.format.number == tape.number_strict

	#partial switch se.phys_type {
	case .Boolean:
		nbytes := (len(vals) + 7) >> 3
		base := len(out^)
		if base + nbytes > cap(out^) {
			reserve(out, base + nbytes) or_return
		}
		non_zero_resize(out, base + nbytes) or_return
		dst := raw_data(out^)[base:]
		runtime.mem_zero(dst, nbytes)
		has_false, has_true := false, false
		for v, i in vals {
			if nodes[v].kind == .True {
				dst[i >> 3] |= u8(1) << uint(i & 7)
				has_true = true
			} else {
				has_false = true
			}
		}
		mn := [1]u8{0 if has_false else 1}
		mx := [1]u8{1 if has_true else 0}
		st.min_value = clone_bytes(mn[:], a) or_return
		st.max_value = clone_bytes(mx[:], a) or_return
		st.has_min, st.has_max = true, true
		return nil

	case .Int64:
		base := len(out^)
		need := len(vals) * 8
		if base + need > cap(out^) {
			reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		if inf.unsigned {
			dst := raw_data(out^)[base:]
			mn, mx := max(u64), u64(0)
			for v, i in vals {
				num: spell.Number
				ok: bool
				if strict_num {
					t := nodes[v]
					if t.kind == .Number {
						num, ok = read_strict_number(src, t)
					}
				} else {
					num, ok = tape.node_number(doc, v)
				}
				if !ok || (num.kind != .Uint && (num.kind != .Int || i64(num.bits) < 0)) { return ops_write.Refused{v, .No_Spelling} }
				x := num.bits
				if x < mn { mn = x }
				if x > mx { mx = x }
				intrinsics.unaligned_store((^u64le)(dst[i * 8:]), u64le(x))
			}
			mn_b, mx_b: [8]u8 = ---, ---
			intrinsics.unaligned_store((^u64le)(&mn_b[0]), u64le(mn))
			intrinsics.unaligned_store((^u64le)(&mx_b[0]), u64le(mx))
			st.min_value = clone_bytes(mn_b[:], a) or_return
			st.max_value = clone_bytes(mx_b[:], a) or_return
			st.has_min, st.has_max = true, true
			return nil
		}
		dst := raw_data(out^)[base:]
		mn, mx := max(i64), min(i64)
		for v, i in vals {
			num: spell.Number
			ok: bool
			if strict_num {
				t := nodes[v]
				if t.kind == .Number {
					num, ok = read_strict_number(src, t)
				}
			} else {
				num, ok = tape.node_number(doc, v)
			}
			if !ok || num.kind != .Int { return ops_write.Refused{v, .No_Spelling} }
			x := i64(num.bits)
			if x < mn { mn = x }
			if x > mx { mx = x }
			intrinsics.unaligned_store((^i64le)(dst[i * 8:]), i64le(x))
		}
		mn_b, mx_b: [8]u8 = ---, ---
		intrinsics.unaligned_store((^i64le)(&mn_b[0]), i64le(mn))
		intrinsics.unaligned_store((^i64le)(&mx_b[0]), i64le(mx))
		st.min_value = clone_bytes(mn_b[:], a) or_return
		st.max_value = clone_bytes(mx_b[:], a) or_return
		st.has_min, st.has_max = true, true
		return nil

	case .Double:
		base := len(out^)
		need := len(vals) * 8
		if base + need > cap(out^) {
			reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		dst := raw_data(out^)[base:]
		has_mm := false
		mn, mx: f64
		has_nan := false
		for v, i in vals {
			num: spell.Number
			ok: bool
			if strict_num {
				t := nodes[v]
				if t.kind == .Number {
					num, ok = read_strict_number(src, t)
				}
			} else {
				num, ok = tape.node_number(doc, v)
			}
			if !ok { return ops_write.Refused{v, .No_Spelling} }
			fv: f64
			switch num.kind {
			case .Int:   fv = f64(i64(num.bits))
			case .Uint:  fv = f64(num.bits)
			case .Float: fv = transmute(f64)num.bits
			case .Wide:  return ops_write.Refused{v, .No_Spelling}
			}
			if math.is_nan(fv) {
				has_nan = true
			} else if !has_mm {
				mn, mx, has_mm = fv, fv, true
			} else {
				if fv < mn { mn = fv }
				if fv > mx { mx = fv }
			}
			intrinsics.unaligned_store((^u64le)(dst[i * 8:]), u64le(transmute(u64)fv))
		}
		if has_mm && !has_nan {
			if mn == 0 { mn = -0.0 }
			if mx == 0 { mx = +0.0 }
			mn_b, mx_b: [8]u8 = ---, ---
			intrinsics.unaligned_store((^u64le)(&mn_b[0]), u64le(transmute(u64)mn))
			intrinsics.unaligned_store((^u64le)(&mx_b[0]), u64le(transmute(u64)mx))
			st.min_value = clone_bytes(mn_b[:], a) or_return
			st.max_value = clone_bytes(mx_b[:], a) or_return
			st.has_min, st.has_max = true, true
		}
		return nil

	case .Byte_Array:
		has_mm := false
		mn_off, mn_len := 0, 0
		mx_off, mx_len := 0, 0
		w := len(out^)
		dst_cap := cap(out^)
		dst_p := raw_data(out^)
		for v in vals {
			t := nodes[v]
			s: string
			if not_held && t.spelling & tape.SPELLING_DECODE == 0 && (t.kind == .String || t.kind == .Plain || t.kind == .Bytes) {
				s = string(src[t.lo:][:t.n])
			} else {
				decoded, dst := tape.decode_text_into(doc, v, text_scratch)
				if dst == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
				if dst != .Ok { return ops_write.Refused{v, .No_Spelling} }
				s = decoded
			}
			slen := len(s)
			if slen > int(max(i32)) {
				return ops_write.Refused{v, .No_Spelling}
			}
			need := 4 + slen
			if need > dst_cap - w {
				if need > max(int) - w {
					return runtime.Allocator_Error.Out_Of_Memory
				}
				want := w + need
				grow := max(want, dst_cap * 2) if dst_cap <= max(int) / 2 else want
				non_zero_resize(out, w) or_return
				non_zero_reserve(out, grow) or_return
				dst_cap = cap(out^)
				dst_p = raw_data(out^)
			}
			intrinsics.unaligned_store((^u32le)(dst_p[w:]), u32le(u32(slen)))
			str_off := w + 4
			if slen > 0 {
				intrinsics.mem_copy_non_overlapping(dst_p[str_off:], raw_data(s), slen)
			}
			w = str_off + slen
			if !has_mm {
				mn_off, mn_len = str_off, slen
				mx_off, mx_len = str_off, slen
				has_mm = true
			} else {
				if s < string(dst_p[mn_off:][:mn_len]) {
					mn_off, mn_len = str_off, slen
				}
				if s > string(dst_p[mx_off:][:mx_len]) {
					mx_off, mx_len = str_off, slen
				}
			}
		}
		non_zero_resize(out, w) or_return
		if has_mm {
			st.min_value = clone_bytes(out[mn_off:][:mn_len], a) or_return
			st.max_value = clone_bytes(out[mx_off:][:mx_len], a) or_return
			st.has_min, st.has_max = true, true
		}
		return nil
	}
	return ops_write.Refused{0, .No_Spelling}
}
