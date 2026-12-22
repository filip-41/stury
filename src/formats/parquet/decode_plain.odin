#+vet !unused-imports
package parquet

import "base:intrinsics"
import "base:runtime"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Parquet PLAIN (non-null & nullable via compile-time specialization), DELTA_BYTE_ARRAY,
// and BYTE_STREAM_SPLIT value decoders.

@(private = "file", require_results)
decode_plain_num :: #force_inline proc(
	$NULLABLE: bool,
	$T: typeid,
	$TL: typeid,
	$PHYS: Physical_Type,
	src: []u8,
	se: ^Schema_Element,
	num_sp: u16,
	max_def: u32,
	defs: []u32,
	non_nulls: int,
	dst: []tape.Node,
	slab: ^[dynamic]u8,
	budget: tape.Budget,
	at: u64,
) -> tape.Error {
	n := len(dst)
	cnt := non_nulls if NULLABLE else n
	SZ :: size_of(T)
	if u64(cnt) > u64(len(src)) / SZ { return fault_at(at, .Bad_Data) }
	if se.logical.kind == .Null {
		for i in 0 ..< n { dst[i] = {kind = .Null, role = .Value} }
		return nil
	}
	if se.phys_type == PHYS && needs_logical_int_format(se) {
		when NULLABLE {
			vi := 0
			for i in 0 ..< n {
				if defs[i] < max_def {
					dst[i] = {kind = .Null, role = .Value}
				} else {
					v := T(intrinsics.unaligned_load((^TL)(raw_data(src)[vi * SZ:])))
					when T == i32 {
						dst[i] = emit_int32_node(v, se, num_sp, slab, budget, at) or_return
					} else {
						dst[i] = emit_int64_node(v, se, num_sp, slab, budget, at) or_return
					}
					vi += 1
				}
			}
		} else {
			for i in 0 ..< n {
				v := T(intrinsics.unaligned_load((^TL)(raw_data(src)[i * SZ:])))
				when T == i32 {
					dst[i] = emit_int32_node(v, se, num_sp, slab, budget, at) or_return
				} else {
					dst[i] = emit_int64_node(v, se, num_sp, slab, budget, at) or_return
				}
			}
		}
		return nil
	}
	base := slab_append_checked(slab, src[:cnt * SZ], budget, at) or_return
	when NULLABLE {
		vi := 0
		#no_bounds_check for i in 0 ..< n {
			if defs[i] < max_def {
				dst[i] = {kind = .Null, role = .Value}
			} else {
				dst[i] = {lo = base + u64(vi) * SZ, n = SZ, kind = .Number, role = .Value, spelling = num_sp}
				vi += 1
			}
		}
	} else {
		#no_bounds_check for i in 0 ..< n {
			dst[i] = {lo = base + u64(i) * SZ, n = SZ, kind = .Number, role = .Value, spelling = num_sp}
		}
	}
	return nil
}

// Single-pass copy with inline ASCII check. Returns non-zero when any byte has the high bit set
// (caller must then run `kernel.utf8_valid` on the copied/source slice).
@(private, require_results)
copy_utf8_check_ascii :: #force_inline proc "contextless" (dst_p, src_p: [^]u8, blen: int) -> (non_ascii: u64) #no_bounds_check {
	if blen < 8 {
		or_acc := u8(0)
		for j in 0 ..< blen {
			b := src_p[j]
			dst_p[j] = b
			or_acc |= b
		}
		return u64(or_acc & 0x80)
	}
	if blen <= 16 {
		lo := kernel.load8(src_p)
		hi := kernel.load8(src_p[blen - 8:])
		intrinsics.unaligned_store((^u64le)(dst_p), u64le(lo))
		intrinsics.unaligned_store((^u64le)(dst_p[blen - 8:]), u64le(hi))
		return (lo | hi) & kernel.SWAR_HIGH
	}
	when !kernel.NO_SIMD {
		V :: #simd[16]u8
		hi := V(0)
		j := 0
		for ; j + 16 <= blen; j += 16 {
			v := kernel.load16(src_p[j:])
			kernel.store16(dst_p[j:], v)
			hi = simd.bit_or(hi, v)
		}
		if j < blen {
			tail := kernel.load16(src_p[blen - 16:])
			kernel.store16(dst_p[blen - 16:], tail)
			hi = simd.bit_or(hi, tail)
		}
		return 1 if kernel.any_lane16(hi) else 0
	} else {
		intrinsics.mem_copy_non_overlapping(dst_p, src_p, blen)
		return 1
	}
}

@(private = "file", require_results)
decode_plain_ba_bulk :: #force_inline proc(
	$NULLABLE, $IS_UTF8: bool, src: []u8, src_p, dst_p: [^]u8, w_in: int,
	mem_cap: u64, max_def: u32, defs: []u32, dst: []tape.Node,
	lax_utf8: bool, tolerated: ^bool, at: u64,
) -> (w: int, err: tape.Error) {
	w = w_in
	src_len := len(src)
	pos := 0
	#no_bounds_check for i in 0 ..< len(dst) {
		when NULLABLE {
			if defs[i] < max_def {
				dst[i] = {kind = .Null, role = .Value}
				continue
			}
		}
		if src_len - pos < 4 { return 0, fault_at(at, .Bad_Data) }
		blen_u32 := u32(intrinsics.unaligned_load((^u32le)(src_p[pos:])))
		pos += 4
		if u64(blen_u32) > u64(src_len - pos) { return 0, fault_at(at, .Bad_Data) }
		blen := int(blen_u32)
		if u64(blen) > mem_cap - u64(w) {
			return 0, tape.Exceeded{at = at, kind = .Memory}
		}
		when IS_UTF8 {
			sp := u16(0)
			if blen > 0 {
				non_ascii := copy_utf8_check_ascii(dst_p[w:], src_p[pos:], blen)
				if non_ascii != 0 && !kernel.utf8_valid(src[pos:][:blen]) {
					if !lax_utf8 { return 0, fault_at(at, .Invalid_Utf8) }
					sp = tape.SPELLING_DECODE | tape.SPELLING_LAX
					tolerated^ = true
				}
			}
			dst[i] = {lo = u64(w), n = blen_u32, kind = .String, role = .Value, spelling = sp}
		} else {
			if blen > 0 {
				intrinsics.mem_copy_non_overlapping(dst_p[w:], src_p[pos:], blen)
			}
			dst[i] = {lo = u64(w), n = blen_u32, kind = .Bytes, role = .Value}
		}
		w += blen
		pos += blen
	}
	return w, nil
}

@(private, require_results)
decode_plain :: proc(
	$NULLABLE: bool,
	src: []u8,
	se: ^Schema_Element,
	is_utf8: bool,
	num_sp: u16,
	max_def: u32,
	defs: []u32,
	non_nulls: int,
	dst: []tape.Node,
	slab: ^[dynamic]u8,
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	at: u64,
) -> tape.Error {
	n := len(dst)
	if n == 0 { return nil }
	cnt := non_nulls if NULLABLE else n

	switch se.phys_type {
	case .Boolean:
		if u64(cnt) > max(u64) - 7 || (u64(cnt) + 7) >> 3 > u64(len(src)) { return fault_at(at, .Bad_Data) }
		if se.logical.kind == .Null {
			for i in 0 ..< n { dst[i] = {kind = .Null, role = .Value} }
			return nil
		}
		when NULLABLE {
			vi := 0
			#no_bounds_check for i in 0 ..< n {
				if defs[i] < max_def {
					dst[i] = {kind = .Null, role = .Value}
				} else {
					bit := (src[vi >> 3] >> uint(vi & 7)) & 1 != 0
					dst[i] = {kind = .True if bit else .False, role = .Value}
					vi += 1
				}
			}
		} else {
			#no_bounds_check for i in 0 ..< n {
				bit := (src[i >> 3] >> uint(i & 7)) & 1 != 0
				dst[i] = {kind = .True if bit else .False, role = .Value}
			}
		}
		return nil

	case .Int32, .Float:
		return decode_plain_num(NULLABLE, i32, i32le, .Int32, src, se, num_sp, max_def, defs, non_nulls, dst, slab, budget, at)

	case .Int64, .Double:
		return decode_plain_num(NULLABLE, i64, i64le, .Int64, src, se, num_sp, max_def, defs, non_nulls, dst, slab, budget, at)

	case .Byte_Array:
		if se.logical.kind == .Null || is_decimal_col(se) {
			pos := 0
			for i in 0 ..< n {
				when NULLABLE {
					if defs[i] < max_def {
						dst[i] = {kind = .Null, role = .Value}
						continue
					}
				}
				if len(src) - pos < 4 { return fault_at(at, .Bad_Data) }
				blen := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[pos:]))))
				pos += 4
				if blen > u64(len(src) - pos) { return fault_at(at, .Bad_Data) }
				bytes := src[pos:][:int(blen)]
				pos += int(blen)
				dst[i] = emit_byte_array_node(bytes, se, is_utf8, slab, lax_utf8, tolerated, budget, at) or_return
			}
			return nil
		}

		// Fast bulk path: every non-null entry consumes a 4-byte length prefix plus payload from `src`,
		// so total payload bytes cannot exceed `len(src) - cnt * 4`. Pre-reserve `slab` once and write
		// directly with a single-pass copy + inline ASCII check (falling back to `kernel.utf8_valid`
		// only on non-ASCII bytes or longer strings).
		if u64(cnt) > u64(len(src)) / 4 { return fault_at(at, .Bad_Data) }
		max_payload := len(src) - cnt * 4
		base_w := len(slab^)
		if budget.memory > 0 && u64(base_w) > budget.memory {
			return tape.Exceeded{at = at, kind = .Memory}
		}
		mem_cap := budget.memory if budget.memory > 0 else max(u64)
		want_cap_u64 := u64(base_w) + u64(max_payload)
		if budget.memory > 0 && want_cap_u64 > budget.memory {
			want_cap_u64 = budget.memory
		}
		if want_cap_u64 > u64(max(int)) {
			return tape.Exceeded{at = at, kind = .Memory}
		}
		want_cap := int(want_cap_u64)
		if want_cap > cap(slab^) {
			ensure_reserve(slab, want_cap - base_w, budget.memory) or_return
		}
		src_p := raw_data(src)
		dst_p := raw_data(slab^)
		w: int
		if is_utf8 {
			w = decode_plain_ba_bulk(NULLABLE, true, src, src_p, dst_p, base_w, mem_cap, max_def, defs, dst, lax_utf8, tolerated, at) or_return
		} else {
			w = decode_plain_ba_bulk(NULLABLE, false, src, src_p, dst_p, base_w, mem_cap, max_def, defs, dst, lax_utf8, tolerated, at) or_return
		}
		non_zero_resize(slab, w) or_return
		return nil

	case .Fixed_Len_Byte_Array, .Int96:
		w := 12 if se.phys_type == .Int96 else int(se.type_length)
		if w <= 0 || u64(cnt) > u64(len(src)) / u64(w) { return fault_at(at, .Bad_Data) }
		if se.logical.kind == .Null {
			for i in 0 ..< n { dst[i] = {kind = .Null, role = .Value} }
			return nil
		}
		if se.phys_type == .Fixed_Len_Byte_Array && (is_decimal_col(se) || is_uuid_col(se)) {
			when NULLABLE {
				vi := 0
				for i in 0 ..< n {
					if defs[i] < max_def {
						dst[i] = {kind = .Null, role = .Value}
					} else {
						dst[i] = emit_flba_node(src[vi * w:][:w], se, slab, budget, at) or_return
						vi += 1
					}
				}
			} else {
				for i in 0 ..< n {
					dst[i] = emit_flba_node(src[i * w:][:w], se, slab, budget, at) or_return
				}
			}
			return nil
		}
		base := slab_append_checked(slab, src[:cnt * w], budget, at) or_return
		when NULLABLE {
			vi := 0
			#no_bounds_check for i in 0 ..< n {
				if defs[i] < max_def {
					dst[i] = {kind = .Null, role = .Value}
				} else {
					dst[i] = {lo = base + u64(vi * w), n = u32(w), kind = .Bytes, role = .Value}
					vi += 1
				}
			}
		} else {
			#no_bounds_check for i in 0 ..< n {
				dst[i] = {lo = base + u64(i * w), n = u32(w), kind = .Bytes, role = .Value}
			}
		}
		return nil
	}
	return fault_at(at, .Unsupported_Type)
}

@(private, cold, require_results)
decode_delta_byte_array :: proc(
	vals_bytes: []u8,
	se: ^Schema_Element,
	is_utf8: bool,
	max_def: u32,
	defs: []u32,
	nv, non_nulls: int,
	dst: []tape.Node,
	slab: ^[dynamic]u8,
	i64_buf: ^[dynamic]i64,
	cur_buf: ^[dynamic]u8,
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	at: u64,
) -> tape.Error {
	is_flba := valid_dba_type(se, at) or_return
	max_bytes := tape.effective_decomp_limit(budget)
	if non_nulls > max(int) / 2 || u64(non_nulls) > max_bytes / (2 * size_of(i64)) {
		return tape.Exceeded{at = at, kind = .Memory}
	}
	lens_bytes := u64(non_nulls) * (2 * size_of(i64))
	if lens_bytes > remaining_budget(budget, u64(len(slab^))) {
		return tape.Exceeded{at = at, kind = .Memory}
	}
	if rerr := non_zero_resize(i64_buf, non_nulls * 2); rerr != nil { return rerr }
	prefix_lens := i64_buf[:non_nulls]
	suffix_lens := i64_buf[non_nulls:][:non_nulls]

	consumed1, ok1 := delta_binary_packed_decode(prefix_lens, vals_bytes, true)
	if !ok1 {
		return fault_at(at, .Bad_Data)
	}
	consumed2, ok2 := delta_binary_packed_decode(suffix_lens, vals_bytes[consumed1:], true)
	if !ok2 {
		return fault_at(at, .Bad_Data)
	}

	clear(cur_buf)

	has_def := max_def > 0
	flba_len := u64(se.type_length) if is_flba else 0
	page_expanded := u64(0)
	slab_and_lens := u64(len(slab^)) + lens_bytes
	pos := consumed1 + consumed2
	vi := 0
	for i in 0 ..< nv {
		if has_def && defs[i] < max_def {
			dst[i] = {kind = .Null, role = .Value}
			continue
		}
		plen_i := prefix_lens[vi]
		slen_i := suffix_lens[vi]
		vi += 1
		if plen_i < 0 || slen_i < 0 {
			return fault_at(at, .Bad_Data)
		}
		plen := u64(plen_i)
		slen := u64(slen_i)
		if plen > u64(len(cur_buf^)) || slen > u64(len(vals_bytes) - pos) {
			return fault_at(at, .Bad_Data)
		}
		if plen > max(u64) - slen {
			return fault_at(at, .Bad_Data)
		}
		total_len := plen + slen
		if total_len > u64(max(u32)) || total_len > u64(max(int)) {
			return fault_at(at, .Bad_Data)
		}
		if is_flba && total_len != flba_len {
			return fault_at(at, .Bad_Data)
		}
		if total_len > max_bytes - page_expanded {
			return tape.Exceeded{at = at, kind = .Memory}
		}
		if total_len > remaining_budget(budget, slab_and_lens) {
			return tape.Exceeded{at = at, kind = .Memory}
		}
		page_expanded += total_len

		if rerr := non_zero_resize(cur_buf, int(plen)); rerr != nil { return rerr }
		if slen > 0 {
			if _, serr := append(cur_buf, ..vals_bytes[pos:][:int(slen)]); serr != nil { return serr }
			pos += int(slen)
		}
		if is_flba {
			dst[i] = emit_flba_node(cur_buf[:], se, slab, budget, at) or_return
		} else {
			dst[i] = emit_byte_array_node(cur_buf[:], se, is_utf8, slab, lax_utf8, tolerated, budget, at) or_return
		}
	}
	if pos != len(vals_bytes) {
		return fault_at(at, .Bad_Data)
	}
	return nil
}

// Zero-copy validator for PLAIN-encoded values when `out_nodes == nil`.
// Returns `handled = false` if logical formatting (`Date`/`Time`/`Timestamp`/`Decimal`/`Uuid`)
// requires decoding the values to validate them.
@(private, require_results)
validate_plain_values :: proc(
	src: []u8,
	se: ^Schema_Element,
	is_utf8: bool,
	cnt: int,
	lax_utf8: bool,
	at: u64,
) -> (handled: bool, err: tape.Error) {
	switch se.phys_type {
	case .Boolean:
		if u64(cnt) > max(u64) - 7 || (u64(cnt) + 7) >> 3 > u64(len(src)) {
			return true, fault_at(at, .Bad_Data)
		}
		return true, nil
	case .Int32, .Float:
		if u64(cnt) > u64(len(src)) / 4 {
			return true, fault_at(at, .Bad_Data)
		}
		if se.logical.kind != .Null && se.phys_type == .Int32 && needs_logical_int_format(se) {
			return false, nil
		}
		return true, nil
	case .Int64, .Double:
		if u64(cnt) > u64(len(src)) / 8 {
			return true, fault_at(at, .Bad_Data)
		}
		if se.logical.kind != .Null && se.phys_type == .Int64 && needs_logical_int_format(se) {
			return false, nil
		}
		return true, nil
	case .Fixed_Len_Byte_Array, .Int96:
		w := 12 if se.phys_type == .Int96 else int(se.type_length)
		if w <= 0 || u64(cnt) > u64(len(src)) / u64(w) {
			return true, fault_at(at, .Bad_Data)
		}
		if se.logical.kind != .Null && se.phys_type == .Fixed_Len_Byte_Array && is_decimal_col(se) {
			return false, nil
		}
		return true, nil
	case .Byte_Array:
		if se.logical.kind != .Null && is_decimal_col(se) {
			return false, nil
		}
		if u64(cnt) > u64(len(src)) / 4 {
			return true, fault_at(at, .Bad_Data)
		}
		src_p := raw_data(src)
		src_len := len(src)
		pos := 0
		check_utf8 := is_utf8 && !lax_utf8 && se.logical.kind != .Null
		#no_bounds_check for _ in 0 ..< cnt {
			if src_len - pos < 4 {
				return true, fault_at(at, .Bad_Data)
			}
			blen := u64(u32(intrinsics.unaligned_load((^u32le)(src_p[pos:]))))
			pos += 4
			if blen > u64(src_len - pos) {
				return true, fault_at(at, .Bad_Data)
			}
			if check_utf8 && blen > 0 && !kernel.utf8_valid(src[pos:][:int(blen)]) {
				return true, fault_at(at, .Invalid_Utf8)
			}
			pos += int(blen)
		}
		return true, nil
	}
	return true, fault_at(at, .Unsupported_Type)
}

@(private, require_results)
decode_byte_stream_split :: proc(
	vals_bytes: []u8,
	se: ^Schema_Element,
	is_utf8: bool,
	num_sp: u16,
	max_def: u32,
	defs: []u32,
	nv, non_nulls: int,
	dst: []tape.Node,
	slab: ^[dynamic]u8,
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	at: u64,
	allocator: runtime.Allocator,
) -> tape.Error {
	w := bss_elem_width(se, at) or_return
	if u64(non_nulls) > u64(len(vals_bytes)) / u64(w) || u64(non_nulls) * u64(w) != u64(len(vals_bytes)) {
		return fault_at(at, .Bad_Data)
	}
	need := non_nulls * w
	max_bytes := tape.effective_decomp_limit(budget)
	if u64(need) > max_bytes || u64(need) > remaining_budget(budget, u64(len(slab^))) {
		return tape.Exceeded{at = at, kind = .Memory}
	}
	has_def := max_def > 0
	// Fast direct-to-slab path: untangle straight into `slab` without temporary buffer or second copy.
	direct_ok := !needs_logical_int_format(se) && !(se.phys_type == .Fixed_Len_Byte_Array && (is_decimal_col(se) || is_uuid_col(se)))
	if direct_ok {
		base_w := len(slab^)
		if budget.memory > 0 && (u64(base_w) > budget.memory || u64(need) > budget.memory - u64(base_w)) {
			return tape.Exceeded{at = at, kind = .Memory}
		}
		if need > 0 {
			ensure_reserve(slab, need, budget.memory) or_return
			non_zero_resize(slab, base_w + need) or_return
			if !byte_stream_split_decode(slab[base_w:][:need], vals_bytes, non_nulls, w) {
				return fault_at(at, .Bad_Data)
			}
		}
		base := u64(base_w)
		kind := tape.Kind.Bytes if se.phys_type == .Fixed_Len_Byte_Array else tape.Kind.Number
		sp := u16(0) if kind == .Bytes else num_sp
		wu := u32(w)
		if !has_def || non_nulls == nv {
			#no_bounds_check for i in 0 ..< nv {
				dst[i] = {lo = base + u64(i * w), n = wu, kind = kind, role = .Value, spelling = sp}
			}
		} else {
			vi := 0
			#no_bounds_check for i in 0 ..< nv {
				if defs[i] < max_def {
					dst[i] = {kind = .Null, role = .Value}
				} else {
					dst[i] = {lo = base + u64(vi * w), n = wu, kind = kind, role = .Value, spelling = sp}
					vi += 1
				}
			}
		}
		return nil
	}
	tmp, aerr := make([]u8, need, allocator)
	if aerr != nil { return aerr }
	defer delete(tmp, allocator)
	if !byte_stream_split_decode(tmp, vals_bytes, non_nulls, w) {
		return fault_at(at, .Bad_Data)
	}
	if !has_def || non_nulls == nv {
		return decode_plain(false, tmp, se, is_utf8, num_sp, 0, nil, nv, dst, slab, lax_utf8, tolerated, budget, at)
	}
	return decode_plain(true, tmp, se, is_utf8, num_sp, max_def, defs, non_nulls, dst, slab, lax_utf8, tolerated, budget, at)
}
