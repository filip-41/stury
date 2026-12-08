package parquet

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Parquet PLAIN physical column value encoder and numeric extraction helpers
// using SWAR `spell.number_int` / `spell.number_fraction` over walk-spelled numeric tokens,
// with per-column min/max `Statistics` generation.

// Precondition for `#no_bounds_check` helpers in this file: callers guarantee every node index `v`
// is `< len(doc.nodes)` and each token span satisfies `t.lo + t.n <= len(doc.src)`.
@(private, require_results)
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
read_node_number_fast :: #force_inline proc "contextless" (
	doc: ^tape.Document,
	src: []u8,
	nodes: [^]tape.Node,
	strict_num: bool,
	v: tape.Node_Index,
) -> (num: spell.Number, ok: bool) #no_bounds_check {
	if strict_num {
		t := nodes[v]
		if t.kind == .Number {
			return read_strict_number(src, t)
		}
		return {}, false
	}
	return tape.node_number(doc, v)
}

@(private, require_results)
int_logical_bit_width :: #force_inline proc "contextless" (se: ^Schema_Element) -> u8 {
	phys_bw := u8(32) if se.phys_type == .Int32 else u8(64)
	if se.logical.kind == .Integer {
		switch se.logical.bit_width {
		case 8:  return 8
		case 16: return 16
		case 32: return 32
		case 64: return min(u8(64), phys_bw)
		}
	}
	#partial switch se.converted {
	case .Int_8, .Uint_8:   return 8
	case .Int_16, .Uint_16: return 16
	case .Int_32, .Uint_32: return 32
	case .Int_64, .Uint_64: return min(u8(64), phys_bw)
	}
	return phys_bw
}

@(private, require_results)
extract_i64_from_node :: #force_inline proc "contextless" (
	doc: ^tape.Document,
	src: []u8,
	nodes: [^]tape.Node,
	strict_num: bool,
	v: tape.Node_Index,
	unsigned: bool,
	is_32: bool,
	bw: u8,
) -> (val: i64, err: Write_Error) #no_bounds_check {
	num, ok := read_node_number_fast(doc, src, nodes, strict_num, v)
	if !ok {
		return 0, ops_write.Refused{v, .No_Spelling}
	}
	eff_bw := min(bw, u8(32)) if is_32 else bw
	if unsigned {
		if num.kind != .Uint && (num.kind != .Int || i64(num.bits) < 0) {
			return 0, ops_write.Refused{v, .No_Spelling}
		}
		umax := max(u64) if eff_bw >= 64 else (u64(1) << uint(eff_bw)) - 1
		if num.bits > umax {
			return 0, ops_write.Refused{v, .No_Spelling}
		}
		if is_32 {
			return i64(i32(u32(num.bits))), nil
		}
		return i64(num.bits), nil
	}
	if num.kind == .Uint {
		smax := u64(max(i64)) if eff_bw >= 64 else (u64(1) << uint(eff_bw - 1)) - 1
		if num.bits > smax {
			return 0, ops_write.Refused{v, .No_Spelling}
		}
		return i64(num.bits), nil
	}
	if num.kind != .Int {
		return 0, ops_write.Refused{v, .No_Spelling}
	}
	x := i64(num.bits)
	if eff_bw < 64 {
		smax := i64((u64(1) << uint(eff_bw - 1)) - 1)
		smin := -smax - 1
		if x < smin || x > smax {
			return 0, ops_write.Refused{v, .No_Spelling}
		}
	}
	return x, nil
}

@(private, require_results)
set_le32_stats :: proc(st: ^Statistics, mn, mx: u32, a: runtime.Allocator) -> runtime.Allocator_Error {
	mn_b, mx_b: [4]u8 = ---, ---
	intrinsics.unaligned_store((^u32le)(&mn_b[0]), u32le(mn))
	intrinsics.unaligned_store((^u32le)(&mx_b[0]), u32le(mx))
	st.min_value = clone_bytes(mn_b[:], a) or_return
	st.max_value = clone_bytes(mx_b[:], a) or_return
	st.has_min, st.has_max = true, true
	return nil
}

@(private, require_results)
set_le64_stats :: proc(st: ^Statistics, mn, mx: u64, a: runtime.Allocator) -> runtime.Allocator_Error {
	mn_b, mx_b: [8]u8 = ---, ---
	intrinsics.unaligned_store((^u64le)(&mn_b[0]), u64le(mn))
	intrinsics.unaligned_store((^u64le)(&mx_b[0]), u64le(mx))
	st.min_value = clone_bytes(mn_b[:], a) or_return
	st.max_value = clone_bytes(mx_b[:], a) or_return
	st.has_min, st.has_max = true, true
	return nil
}

@(private, require_results)
set_f32_stats :: proc(st: ^Statistics, mn, mx: f32, a: runtime.Allocator) -> runtime.Allocator_Error {
	mn_n := f32(-0.0) if mn == 0 else mn
	mx_n := f32(+0.0) if mx == 0 else mx
	return set_le32_stats(st, transmute(u32)mn_n, transmute(u32)mx_n, a)
}

@(private, require_results)
set_f64_stats :: proc(st: ^Statistics, mn, mx: f64, a: runtime.Allocator) -> runtime.Allocator_Error {
	mn_n := f64(-0.0) if mn == 0 else mn
	mx_n := f64(+0.0) if mx == 0 else mx
	return set_le64_stats(st, transmute(u64)mn_n, transmute(u64)mx_n, a)
}

@(private, require_results)
extract_f64_from_node :: #force_inline proc "contextless" (
	doc: ^tape.Document,
	src: []u8,
	nodes: [^]tape.Node,
	strict_num: bool,
	v: tape.Node_Index,
) -> (fv: f64, err: Write_Error) #no_bounds_check {
	num, ok := read_node_number_fast(doc, src, nodes, strict_num, v)
	if !ok {
		return 0, ops_write.Refused{v, .No_Spelling}
	}
	switch num.kind {
	case .Int:   return f64(i64(num.bits)), nil
	case .Uint:  return f64(num.bits), nil
	case .Float: return transmute(f64)num.bits, nil
	case .Wide:  return 0, ops_write.Refused{v, .No_Spelling}
	}
	return 0, ops_write.Refused{v, .No_Spelling}
}

@(private, require_results)
read_node_bytes_fast :: #force_inline proc(
	doc: ^tape.Document,
	src: []u8,
	nodes: [^]tape.Node,
	not_held: bool,
	v: tape.Node_Index,
	is_utf8: bool,
	text_scratch: ^[dynamic]u8,
) -> (s: string, err: Write_Error) #no_bounds_check {
	t := nodes[v]
	if is_utf8 {
		if t.kind != .String && t.kind != .Plain {
			return "", ops_write.Refused{v, .No_Spelling}
		}
	} else {
		if t.kind != .Bytes && t.kind != .String && t.kind != .Plain {
			return "", ops_write.Refused{v, .No_Spelling}
		}
	}
	if not_held && t.spelling & tape.SPELLING_DECODE == 0 {
		return string(src[t.lo:][:t.n]), nil
	}
	decoded, dst := tape.decode_text_into(doc, v, text_scratch)
	if dst == .Out_Of_Memory { return "", runtime.Allocator_Error.Out_Of_Memory }
	if dst != .Ok { return "", ops_write.Refused{v, .No_Spelling} }
	return decoded, nil
}

@(private, require_results)
encode_plain_column_values :: proc(
	doc: ^tape.Document,
	vals: []tape.Node_Index,
	se: ^Schema_Element,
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
	unsigned := is_unsigned_column(se)
	int_bw := int_logical_bit_width(se)
	is_utf8 := schema_element_is_utf8(se)
	track_byte_stats := !is_decimal_col(se)

	#partial switch se.phys_type {
	case .Boolean:
		nbytes := int((u64(len(vals)) + 7) >> 3)
		base := len(out^)
		if nbytes > max(int) - base {
			return runtime.Allocator_Error.Out_Of_Memory
		}
		if base + nbytes > cap(out^) {
			non_zero_reserve(out, base + nbytes) or_return
		}
		non_zero_resize(out, base + nbytes) or_return
		dst := raw_data(out^)[base:]
		runtime.mem_zero(dst, nbytes)
		has_false, has_true := false, false
		for v, i in vals {
			k := nodes[v].kind
			if k == .True {
				dst[i >> 3] |= u8(1) << uint(i & 7)
				has_true = true
			} else if k == .False {
				has_false = true
			} else {
				return ops_write.Refused{v, .No_Spelling}
			}
		}
		mn := [1]u8{0 if has_false else 1}
		mx := [1]u8{1 if has_true else 0}
		st.min_value = clone_bytes(mn[:], a) or_return
		st.max_value = clone_bytes(mx[:], a) or_return
		st.has_min, st.has_max = true, true
		return nil

	case .Int32:
		base := len(out^)
		if len(vals) > (max(int) - base) / 4 {
			return runtime.Allocator_Error.Out_Of_Memory
		}
		need := len(vals) * 4
		if base + need > cap(out^) {
			non_zero_reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		dst := raw_data(out^)[base:]
		if unsigned {
			mn, mx := max(u32), u32(0)
			for v, i in vals {
				x_i64 := extract_i64_from_node(doc, src, nodes, strict_num, v, true, true, int_bw) or_return
				x := u32(i32(x_i64))
				if x < mn { mn = x }
				if x > mx { mx = x }
				intrinsics.unaligned_store((^u32le)(dst[i * 4:]), u32le(x))
			}
			set_le32_stats(st, mn, mx, a) or_return
			return nil
		}
		mn, mx := max(i32), min(i32)
		for v, i in vals {
			x_i64 := extract_i64_from_node(doc, src, nodes, strict_num, v, false, true, int_bw) or_return
			x := i32(x_i64)
			if x < mn { mn = x }
			if x > mx { mx = x }
			intrinsics.unaligned_store((^i32le)(dst[i * 4:]), i32le(x))
		}
		set_le32_stats(st, u32(mn), u32(mx), a) or_return
		return nil

	case .Int64:
		base := len(out^)
		if len(vals) > (max(int) - base) / 8 {
			return runtime.Allocator_Error.Out_Of_Memory
		}
		need := len(vals) * 8
		if base + need > cap(out^) {
			non_zero_reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		if unsigned {
			dst := raw_data(out^)[base:]
			mn, mx := max(u64), u64(0)
			for v, i in vals {
				x_i64 := extract_i64_from_node(doc, src, nodes, strict_num, v, true, false, int_bw) or_return
				x := u64(x_i64)
				if x < mn { mn = x }
				if x > mx { mx = x }
				intrinsics.unaligned_store((^u64le)(dst[i * 8:]), u64le(x))
			}
			set_le64_stats(st, mn, mx, a) or_return
			return nil
		}
		dst := raw_data(out^)[base:]
		mn, mx := max(i64), min(i64)
		for v, i in vals {
			x := extract_i64_from_node(doc, src, nodes, strict_num, v, false, false, int_bw) or_return
			if x < mn { mn = x }
			if x > mx { mx = x }
			intrinsics.unaligned_store((^i64le)(dst[i * 8:]), i64le(x))
		}
		set_le64_stats(st, u64(mn), u64(mx), a) or_return
		return nil

	case .Float:
		base := len(out^)
		if len(vals) > (max(int) - base) / 4 {
			return runtime.Allocator_Error.Out_Of_Memory
		}
		need := len(vals) * 4
		if base + need > cap(out^) {
			non_zero_reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		dst := raw_data(out^)[base:]
		has_mm := false
		mn, mx: f32
		has_nan := false
		for v, i in vals {
			fv64 := extract_f64_from_node(doc, src, nodes, strict_num, v) or_return
			fv := f32(fv64)
			if math.is_nan(fv) {
				has_nan = true
			} else if !has_mm {
				mn, mx, has_mm = fv, fv, true
			} else {
				if fv < mn { mn = fv }
				if fv > mx { mx = fv }
			}
			intrinsics.unaligned_store((^u32le)(dst[i * 4:]), u32le(transmute(u32)fv))
		}
		if has_mm && !has_nan {
			set_f32_stats(st, mn, mx, a) or_return
		}
		return nil

	case .Double:
		base := len(out^)
		if len(vals) > (max(int) - base) / 8 {
			return runtime.Allocator_Error.Out_Of_Memory
		}
		need := len(vals) * 8
		if base + need > cap(out^) {
			non_zero_reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		dst := raw_data(out^)[base:]
		has_mm := false
		mn, mx: f64
		has_nan := false
		for v, i in vals {
			fv := extract_f64_from_node(doc, src, nodes, strict_num, v) or_return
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
			set_f64_stats(st, mn, mx, a) or_return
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
			s := read_node_bytes_fast(doc, src, nodes, not_held, v, is_utf8, text_scratch) or_return
			slen := len(s)
			if slen > int(max(i32)) - 4 {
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
			if track_byte_stats {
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
		}
		non_zero_resize(out, w) or_return
		if has_mm {
			st.min_value = clone_bytes(out[mn_off:][:mn_len], a) or_return
			st.max_value = clone_bytes(out[mx_off:][:mx_len], a) or_return
			st.has_min, st.has_max = true, true
		}
		return nil

	case .Fixed_Len_Byte_Array:
		tlen := int(se.type_length)
		if tlen <= 0 {
			return ops_write.Refused{0, .No_Spelling}
		}
		if len(vals) > (max(int) - len(out^)) / tlen {
			return runtime.Allocator_Error.Out_Of_Memory
		}
		base := len(out^)
		need := len(vals) * tlen
		if base + need > cap(out^) {
			non_zero_reserve(out, base + need) or_return
		}
		non_zero_resize(out, base + need) or_return
		dst_p := raw_data(out^)[base:]
		has_mm := false
		mn_off, mx_off := 0, 0
		for v, i in vals {
			s := read_node_bytes_fast(doc, src, nodes, not_held, v, false, text_scratch) or_return
			if len(s) != tlen {
				return ops_write.Refused{v, .No_Spelling}
			}
			off := i * tlen
			intrinsics.mem_copy_non_overlapping(dst_p[off:], raw_data(s), tlen)
			if track_byte_stats {
				if !has_mm {
					mn_off, mx_off, has_mm = off, off, true
				} else {
					if s < string(dst_p[mn_off:][:tlen]) { mn_off = off }
					if s > string(dst_p[mx_off:][:tlen]) { mx_off = off }
				}
			}
		}
		if has_mm {
			st.min_value = clone_bytes(out[base + mn_off:][:tlen], a) or_return
			st.max_value = clone_bytes(out[base + mx_off:][:tlen], a) or_return
			st.has_min, st.has_max = true, true
		}
		return nil
	}
	return ops_write.Refused{0, .No_Spelling}
}
