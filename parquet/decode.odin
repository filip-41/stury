package parquet

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Parquet column page decoding (Data Page v1 & v2, Dictionary pages, PLAIN / RLE / BIT_PACKED /
// RLE_DICTIONARY / PLAIN_DICTIONARY / DELTA_BINARY_PACKED / DELTA_LENGTH_BYTE_ARRAY /
// DELTA_BYTE_ARRAY / BYTE_STREAM_SPLIT), logical type formatting (Date, Time, Timestamp, Decimal,
// UUID), and Dremel nested row assembly.

@(private)
Buf_Span :: struct {
	lo: u64,
	n:  u32,
}

@(private, require_results)
time_unit_div :: #force_inline proc "contextless" (unit: Time_Unit) -> (div: i64, fdig: int) {
	switch unit {
	case .Millis: return 1_000, 3
	case .Micros: return 1_000_000, 6
	case .Nanos:  return 1_000_000_000, 9
	}
	return 1_000_000, 6
}

@(private, require_results)
effective_time_unit :: proc "contextless" (se: ^Schema_Element) -> (unit: Time_Unit, is_utc: bool) {
	if se.logical.kind == .Time || se.logical.kind == .Timestamp {
		return se.logical.time_unit, se.logical.is_utc
	}
	#partial switch se.converted {
	case .Time_Millis, .Timestamp_Millis:
		return .Millis, true
	case .Time_Micros, .Timestamp_Micros:
		return .Micros, true
	}
	return .Micros, false
}

@(private, require_results)
effective_decimal_scale :: proc "contextless" (se: ^Schema_Element) -> i32 {
	if se.logical.kind == .Decimal {
		return se.logical.scale
	}
	return se.scale
}

@(private, require_results)
effective_decimal_precision :: proc "contextless" (se: ^Schema_Element) -> i32 {
	if se.logical.kind == .Decimal {
		return se.logical.precision
	}
	return se.precision
}

@(private, require_results)
is_date_col :: proc "contextless" (se: ^Schema_Element) -> bool {
	return se.logical.kind == .Date || se.converted == .Date
}

@(private, require_results)
is_time_col :: proc "contextless" (se: ^Schema_Element) -> bool {
	return se.logical.kind == .Time || se.converted == .Time_Millis || se.converted == .Time_Micros
}

@(private, require_results)
is_timestamp_col :: proc "contextless" (se: ^Schema_Element) -> bool {
	return se.logical.kind == .Timestamp || se.converted == .Timestamp_Millis || se.converted == .Timestamp_Micros
}

@(private, require_results)
is_decimal_col :: proc "contextless" (se: ^Schema_Element) -> bool {
	return se.logical.kind == .Decimal || se.converted == .Decimal
}

@(private, require_results)
is_uuid_col :: proc "contextless" (se: ^Schema_Element) -> bool {
	return se.logical.kind == .Uuid && se.phys_type == .Fixed_Len_Byte_Array && se.type_length == 16
}

@(private, require_results)
slab_append_checked :: proc(slab: ^[dynamic]u8, bytes: []u8, budget: tape.Budget, at: u64) -> (lo: u64, err: tape.Error) {
	if budget.memory > 0 && u64(len(slab^)) + u64(len(bytes)) > budget.memory {
		return 0, tape.Exceeded{at = at, kind = .Memory}
	}
	lo = u64(len(slab^))
	if len(bytes) > 0 {
		if _, aerr := append(slab, ..bytes); aerr != nil {
			return 0, aerr
		}
	}
	return lo, nil
}

// Emits a single `i32` or `i64` physical value into `slab` applying logical type formatting (`Date`, `Time`, `Timestamp`, `Decimal`, `Null`, or binary numeric).
@(private, require_results)
emit_int32_node :: proc(val: i32, se: ^Schema_Element, num_sp: u16, slab: ^[dynamic]u8, budget: tape.Budget, at: u64) -> (n: tape.Node, err: tape.Error) {
	if se.logical.kind == .Null {
		return {kind = .Null, role = .Value}, nil
	}
	if is_date_col(se) {
		tmp: [48]u8
		k, ok := spell.format_date_days(i64(val), tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .String, role = .Value}, nil
	}
	if is_time_col(se) {
		unit, is_utc := effective_time_unit(se)
		div, fdig := time_unit_div(unit)
		tmp: [32]u8
		k, ok := spell.format_time_of_day(i64(val), div, fdig, is_utc, tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .String, role = .Value}, nil
	}
	if is_decimal_col(se) {
		tmp: [192]u8
		neg := val < 0
		mag := u128(u64(-i64(val))) if neg else u128(u64(val))
		k, ok := spell.format_decimal_u128(mag, neg, effective_decimal_scale(se), tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .Number, role = .Value, spelling = NUM_TEXT}, nil
	}
	raw: [4]u8 = ---
	intrinsics.unaligned_store((^i32le)(&raw[0]), i32le(val))
	lo := slab_append_checked(slab, raw[:], budget, at) or_return
	return {lo = lo, n = 4, kind = .Number, role = .Value, spelling = num_sp}, nil
}

@(private, require_results)
emit_int64_node :: proc(val: i64, se: ^Schema_Element, num_sp: u16, slab: ^[dynamic]u8, budget: tape.Budget, at: u64) -> (n: tape.Node, err: tape.Error) {
	if se.logical.kind == .Null {
		return {kind = .Null, role = .Value}, nil
	}
	if is_timestamp_col(se) {
		unit, is_utc := effective_time_unit(se)
		div, fdig := time_unit_div(unit)
		tmp: [64]u8
		k, ok := spell.format_timestamp(val, div, fdig, is_utc, tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .String, role = .Value}, nil
	}
	if is_time_col(se) {
		unit, is_utc := effective_time_unit(se)
		div, fdig := time_unit_div(unit)
		tmp: [32]u8
		k, ok := spell.format_time_of_day(val, div, fdig, is_utc, tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .String, role = .Value}, nil
	}
	if is_decimal_col(se) {
		tmp: [192]u8
		neg := val < 0
		mag := u128((~u64(val)) + 1) if neg else u128(u64(val))
		k, ok := spell.format_decimal_u128(mag, neg, effective_decimal_scale(se), tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .Number, role = .Value, spelling = NUM_TEXT}, nil
	}
	raw: [8]u8 = ---
	intrinsics.unaligned_store((^i64le)(&raw[0]), i64le(val))
	lo := slab_append_checked(slab, raw[:], budget, at) or_return
	return {lo = lo, n = 8, kind = .Number, role = .Value, spelling = num_sp}, nil
}

// ============================================================================
// Column Chunk Page Decoder -> Decoded Value Slab + `[]tape.Node` (+ optional def/rep levels)
// ============================================================================

@(private, require_results)
min_bytes_per_plain_dict_entry :: proc "contextless" (se: ^Schema_Element) -> int {
	switch se.phys_type {
	case .Boolean:              return 0 // up to 8 per byte
	case .Int32, .Float:        return 4
	case .Int64, .Double:       return 8
	case .Int96:                return 12
	case .Byte_Array:           return 4
	case .Fixed_Len_Byte_Array: return max(int(se.type_length), 1)
	}
	return 1
}

@(private, require_results)
decode_level_v1 :: proc(
	payload: []u8,
	pos: ^int,
	enc: Encoding,
	max_level: u32,
	nv: int,
	dst: []u32,
	at: u64,
) -> tape.Error {
	bw := bit_width_for(max_level)
	#partial switch enc {
	case .Rle:
		if pos^ + 4 > len(payload) { return fault_at(at, .Bad_Rle) }
		blen := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(payload)[pos^:]))))
		pos^ += 4
		if blen > u64(len(payload) - pos^) { return fault_at(at, .Bad_Rle) }
		if !rle_decode(dst[:nv], payload[pos^:][:int(blen)], bw) {
			return fault_at(at, .Bad_Rle)
		}
		pos^ += int(blen)
	case .Bit_Packed:
		consumed, ok := bit_packed_decode(dst[:nv], payload[pos^:], bw)
		if !ok { return fault_at(at, .Bad_Rle) }
		pos^ += consumed
	case:
		return fault_at(at, .Unsupported_Encoding)
	}
	for v in dst[:nv] {
		if v > max_level {
			return fault_at(at, .Bad_Rle)
		}
	}
	return nil
}

// Decodes all pages of a Column_Chunk into `out_nodes` (and optionally `out_defs`/`out_reps` when non-nil).
// Works identically for flat columns (`max_def <= 1, max_rep == 0`) and arbitrarily nested columns (`max_def > 1 || max_rep > 0`).
@(private, require_results)
decode_chunk_pages :: proc(
	src: []u8,
	se: ^Schema_Element,
	cc: ^Column_Chunk,
	max_def: u32,
	max_rep: u32,
	expected_values: int,
	slab: ^[dynamic]u8,
	out_nodes: []tape.Node,
	out_defs: []u32, // nil if caller does not need per-slot def levels stored
	out_reps: []u32, // nil if caller does not need per-slot rep levels stored
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	steps: ^u64,
	decomp_buf: ^[dynamic]u8,
	def_buf: ^[dynamic]u32,
	rep_buf: ^[dynamic]u32,
	idx_buf: ^[dynamic]u32,
	stats: ^Scan_Stats,
	allocator: runtime.Allocator,
	zdec: ^zstd.Decoder = nil,
) -> tape.Error {
	if !cc.has_meta || len(cc.file_path) > 0 {
		return fault_at(u64(max(cc.file_offset, 0)), .Bad_Page)
	}
	if expected_values < 0 || len(out_nodes) < expected_values {
		return fault_at(0, .Bad_Data)
	}
	if expected_values == 0 {
		return nil
	}
	cm := &cc.meta_data
	start_off := cm.data_page_offset
	if cm.has_dictionary_page && cm.dictionary_page_offset > 0 && cm.dictionary_page_offset < start_off {
		start_off = cm.dictionary_page_offset
	}
	if start_off < 4 || start_off > i64(len(src)) {
		return fault_at(u64(max(start_off, 0)), .Bad_Page)
	}
	if cm.total_compressed_size < 0 || cm.total_compressed_size > i64(len(src)) - start_off {
		return fault_at(u64(start_off), .Bad_Page)
	}

	pos := int(start_off)
	chunk_end := int(start_off + cm.total_compressed_size)
	dict_nodes := make([dynamic]tape.Node, allocator)
	defer delete(dict_nodes)

	is_utf8 := schema_element_is_utf8(se)
	num_sp := num_spelling_for(se)
	max_decomp := effective_decomp_limit(budget)
	vals_decoded := 0

	for vals_decoded < expected_values && pos < chunk_end {
		if budget.steps > 0 {
			steps^ += 1
			if steps^ > budget.steps {
				return tape.Exceeded{at = u64(pos), kind = .Steps}
			}
		}
		ph, hlen := decode_page_header(src[pos:chunk_end], u64(pos)) or_return
		if hlen <= 0 {
			return fault_at(u64(pos), .Bad_Page)
		}
		pos += hlen
		csize := int(ph.compressed_page_size)
		usize := int(ph.uncompressed_page_size)
		if csize < 0 || usize < 0 || csize > chunk_end - pos {
			return fault_at(u64(pos), .Bad_Page)
		}
		page_raw := src[pos:][:csize]
		page_at := u64(pos)
		pos += csize

		if stats != nil {
			stats.compressed_bytes_read += u64(hlen + csize)
			stats.uncompressed_bytes_decoded += u64(usize)
		}

		#partial switch ph.type {
		case .Dictionary_Page:
			if !ph.has_dict || ph.dict.num_values < 0 {
				return fault_at(page_at, .Bad_Page)
			}
			dnv := int(ph.dict.num_values)
			min_b := min_bytes_per_plain_dict_entry(se)
			if min_b > 0 {
				if u64(dnv) > u64(usize) / u64(min_b) {
					return fault_at(page_at, .Bad_Page)
				}
			} else if u64(dnv) > u64(usize) * 8 {
				return fault_at(page_at, .Bad_Page)
			}
			payload := decompress_page(decomp_buf, cm.codec, page_raw, usize, max_decomp, page_at, allocator, zdec) or_return
			clear(&dict_nodes)
			if rerr := resize(&dict_nodes, dnv); rerr != nil { return rerr }
			decode_plain_values(payload, se, is_utf8, num_sp, dict_nodes[:], slab, lax_utf8, tolerated, budget, page_at) or_return

		case .Data_Page:
			if !ph.has_data_v1 { return fault_at(page_at, .Bad_Page) }
			nv := int(ph.data_v1.num_values)
			if nv < 0 || nv > expected_values - vals_decoded {
				return fault_at(page_at, .Bad_Page)
			}
			if nv == 0 {
				continue
			}
			payload := decompress_page(decomp_buf, cm.codec, page_raw, usize, max_decomp, page_at, allocator, zdec) or_return
			p := 0
			if max_rep > 0 {
				if rerr := non_zero_resize(rep_buf, nv); rerr != nil { return rerr }
				decode_level_v1(payload, &p, ph.data_v1.repetition_level_encoding, max_rep, nv, rep_buf[:nv], page_at) or_return
				if out_reps != nil {
					copy(out_reps[vals_decoded:][:nv], rep_buf[:nv])
				}
			}
			non_nulls := nv
			if max_def > 0 {
				if rerr := non_zero_resize(def_buf, nv); rerr != nil { return rerr }
				decode_level_v1(payload, &p, ph.data_v1.definition_level_encoding, max_def, nv, def_buf[:nv], page_at) or_return
				if out_defs != nil {
					copy(out_defs[vals_decoded:][:nv], def_buf[:nv])
				}
				non_nulls = 0
				for d in def_buf[:nv] {
					if d == max_def { non_nulls += 1 }
				}
			}
			decode_data_page_values(
				payload[p:],
				ph.data_v1.encoding,
				se,
				is_utf8,
				num_sp,
				max_def,
				def_buf[:nv] if max_def > 0 else nil,
				nv,
				non_nulls,
				dict_nodes[:],
				out_nodes[vals_decoded:][:nv],
				slab,
				idx_buf,
				lax_utf8,
				tolerated,
				budget,
				page_at,
				true,
				allocator,
			) or_return
			vals_decoded += nv

		case .Data_Page_V2:
			if !ph.has_data_v2 { return fault_at(page_at, .Bad_Page) }
			nv := int(ph.data_v2.num_values)
			if nv < 0 || nv > expected_values - vals_decoded {
				return fault_at(page_at, .Bad_Page)
			}
			if nv == 0 {
				continue
			}
			rep_len := int(ph.data_v2.repetition_levels_byte_length)
			def_len := int(ph.data_v2.definition_levels_byte_length)
			if rep_len < 0 || def_len < 0 || rep_len > len(page_raw) || def_len > len(page_raw) - rep_len {
				return fault_at(page_at, .Bad_Page)
			}
			if max_rep > 0 {
				if rerr := non_zero_resize(rep_buf, nv); rerr != nil { return rerr }
				if !rle_decode(rep_buf[:nv], page_raw[:rep_len], bit_width_for(max_rep)) {
					return fault_at(page_at, .Bad_Rle)
				}
				for rv in rep_buf[:nv] {
					if rv > max_rep { return fault_at(page_at, .Bad_Rle) }
				}
				if out_reps != nil {
					copy(out_reps[vals_decoded:][:nv], rep_buf[:nv])
				}
			}
			non_nulls := nv
			if max_def > 0 {
				if rerr := non_zero_resize(def_buf, nv); rerr != nil { return rerr }
				if !rle_decode(def_buf[:nv], page_raw[rep_len:][:def_len], bit_width_for(max_def)) {
					return fault_at(page_at, .Bad_Rle)
				}
				non_nulls = 0
				for d in def_buf[:nv] {
					if d > max_def { return fault_at(page_at, .Bad_Rle) }
					if d == max_def { non_nulls += 1 }
				}
				if out_defs != nil {
					copy(out_defs[vals_decoded:][:nv], def_buf[:nv])
				}
			}
			vals_raw := page_raw[rep_len + def_len:]
			vals_uncomp := usize - rep_len - def_len
			if vals_uncomp < 0 { return fault_at(page_at, .Bad_Page) }
			codec := cm.codec if ph.data_v2.is_compressed else .Uncompressed
			vals_payload := decompress_page(decomp_buf, codec, vals_raw, vals_uncomp, max_decomp, page_at, allocator, zdec) or_return
			decode_data_page_values(
				vals_payload,
				ph.data_v2.encoding,
				se,
				is_utf8,
				num_sp,
				max_def,
				def_buf[:nv] if max_def > 0 else nil,
				nv,
				non_nulls,
				dict_nodes[:],
				out_nodes[vals_decoded:][:nv],
				slab,
				idx_buf,
				lax_utf8,
				tolerated,
				budget,
				page_at,
				false,
				allocator,
			) or_return
			vals_decoded += nv
		}
	}
	if vals_decoded != expected_values {
		return fault_at(u64(start_off), .Bad_Data)
	}
	return nil
}

@(private, require_results)
decode_data_page_values :: proc(
	vals_bytes: []u8,
	enc: Encoding,
	se: ^Schema_Element,
	is_utf8: bool,
	num_sp: u16,
	max_def: u32,
	defs: []u32,
	nv, non_nulls: int,
	dict_nodes: []tape.Node,
	dst: []tape.Node,
	slab: ^[dynamic]u8,
	idx_buf: ^[dynamic]u32,
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	at: u64,
	v1_rle_len_prefix: bool,
	allocator: runtime.Allocator,
) -> tape.Error {
	has_def := max_def > 0
	if non_nulls == 0 {
		if enc == .Delta_Byte_Array || enc == .Byte_Stream_Split {
			validate_empty_v2_page(enc, se, vals_bytes, at) or_return
		}
		for i in 0 ..< nv {
			dst[i] = {kind = .Null, role = .Value}
		}
		return nil
	}

	#partial switch enc {
	case .Rle_Dictionary, .Plain_Dictionary:
		if len(vals_bytes) < 1 || len(dict_nodes) == 0 {
			return fault_at(at, .Bad_Rle)
		}
		bw := vals_bytes[0]
		if rerr := non_zero_resize(idx_buf, non_nulls); rerr != nil { return rerr }
		if !rle_decode(idx_buf[:non_nulls], vals_bytes[1:], bw) {
			return fault_at(at, .Bad_Rle)
		}
		vi := 0
		#no_bounds_check for i in 0 ..< nv {
			if has_def && defs[i] < max_def {
				dst[i] = {kind = .Null, role = .Value}
			} else {
				di := idx_buf[vi]
				vi += 1
				if u64(di) >= u64(len(dict_nodes)) {
					return fault_at(at, .Bad_Data)
				}
				dst[i] = dict_nodes[di]
			}
		}
		return nil

	case .Plain:
		if !has_def || non_nulls == nv {
			return decode_plain_values(vals_bytes, se, is_utf8, num_sp, dst, slab, lax_utf8, tolerated, budget, at)
		}
		return decode_plain_nullable(vals_bytes, se, is_utf8, num_sp, max_def, defs, non_nulls, dst, slab, lax_utf8, tolerated, budget, at)

	case .Rle:
		if se.phys_type != .Boolean {
			return fault_at(at, .Unsupported_Encoding)
		}
		if rerr := non_zero_resize(idx_buf, non_nulls); rerr != nil { return rerr }
		if v1_rle_len_prefix {
			if len(vals_bytes) < 4 { return fault_at(at, .Bad_Rle) }
			blen := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(vals_bytes)))))
			if blen > u64(len(vals_bytes) - 4) { return fault_at(at, .Bad_Rle) }
			if !rle_decode(idx_buf[:non_nulls], vals_bytes[4:][:int(blen)], 1) {
				return fault_at(at, .Bad_Rle)
			}
		} else {
			// DataPageV2 RLE booleans are unprefixed per spec; require exact byte consumption before
			// accepting unprefixed decode, otherwise fall back to 4-byte length-prefixed payload.
			consumed, ok_raw := rle_decode_consumed(idx_buf[:non_nulls], vals_bytes, 1)
			if !ok_raw || consumed != len(vals_bytes) {
				ok_prefixed := false
				if len(vals_bytes) >= 4 {
					blen := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(vals_bytes)))))
					if blen == u64(len(vals_bytes) - 4) {
						ok_prefixed = rle_decode(idx_buf[:non_nulls], vals_bytes[4:][:int(blen)], 1)
					}
				}
				if !ok_prefixed {
					return fault_at(at, .Bad_Rle)
				}
			}
		}
		vi := 0
		#no_bounds_check for i in 0 ..< nv {
			if has_def && defs[i] < max_def {
				dst[i] = {kind = .Null, role = .Value}
			} else {
				dst[i] = {kind = .True if idx_buf[vi] != 0 else .False, role = .Value}
				vi += 1
			}
		}
		return nil

	case .Bit_Packed:
		if se.phys_type != .Boolean {
			return fault_at(at, .Unsupported_Encoding)
		}
		if rerr := non_zero_resize(idx_buf, non_nulls); rerr != nil { return rerr }
		if _, ok := bit_packed_decode(idx_buf[:non_nulls], vals_bytes, 1); !ok {
			return fault_at(at, .Bad_Rle)
		}
		vi := 0
		#no_bounds_check for i in 0 ..< nv {
			if has_def && defs[i] < max_def {
				dst[i] = {kind = .Null, role = .Value}
			} else {
				dst[i] = {kind = .True if idx_buf[vi] != 0 else .False, role = .Value}
				vi += 1
			}
		}
		return nil

	case .Delta_Binary_Packed:
		if se.phys_type != .Int32 && se.phys_type != .Int64 {
			return fault_at(at, .Unsupported_Encoding)
		}
		if budget.memory > 0 && u64(non_nulls) * size_of(i64) > budget.memory {
			return tape.Exceeded{at = at, kind = .Memory}
		}
		tmp_vals, aerr := make([]i64, non_nulls, allocator)
		if aerr != nil { return aerr }
		defer delete(tmp_vals, allocator)
		is_32 := se.phys_type == .Int32
		if _, ok := delta_binary_packed_decode(tmp_vals, vals_bytes, is_32); !ok {
			return fault_at(at, .Bad_Data)
		}
		vi := 0
		for i in 0 ..< nv {
			if has_def && defs[i] < max_def {
				dst[i] = {kind = .Null, role = .Value}
			} else {
				if is_32 {
					dst[i] = emit_int32_node(i32(tmp_vals[vi]), se, num_sp, slab, budget, at) or_return
				} else {
					dst[i] = emit_int64_node(tmp_vals[vi], se, num_sp, slab, budget, at) or_return
				}
				vi += 1
			}
		}
		return nil

	case .Delta_Length_Byte_Array:
		if se.phys_type != .Byte_Array {
			return fault_at(at, .Unsupported_Encoding)
		}
		if budget.memory > 0 && u64(non_nulls) * size_of(i64) > budget.memory {
			return tape.Exceeded{at = at, kind = .Memory}
		}
		lens, aerr := make([]i64, non_nulls, allocator)
		if aerr != nil { return aerr }
		defer delete(lens, allocator)
		consumed, ok := delta_binary_packed_decode(lens, vals_bytes, true)
		if !ok {
			return fault_at(at, .Bad_Data)
		}
		pos := consumed
		vi := 0
		for i in 0 ..< nv {
			if has_def && defs[i] < max_def {
				dst[i] = {kind = .Null, role = .Value}
				continue
			}
			blen := lens[vi]
			vi += 1
			if blen < 0 || u64(blen) > u64(len(vals_bytes) - pos) {
				return fault_at(at, .Bad_Data)
			}
			bytes := vals_bytes[pos:][:int(blen)]
			pos += int(blen)
			dst[i] = emit_byte_array_node(bytes, se, is_utf8, slab, lax_utf8, tolerated, budget, at) or_return
		}
		return nil

	case .Delta_Byte_Array:
		return decode_delta_byte_array(vals_bytes, se, is_utf8, max_def, defs, nv, non_nulls, dst, slab, lax_utf8, tolerated, budget, at, allocator)

	case .Byte_Stream_Split:
		return decode_byte_stream_split(vals_bytes, se, is_utf8, num_sp, max_def, defs, nv, non_nulls, dst, slab, lax_utf8, tolerated, budget, at, allocator)

	case:
		return fault_at(at, .Unsupported_Encoding)
	}
}

@(private, require_results)
emit_byte_array_node :: proc(
	bytes: []u8,
	se: ^Schema_Element,
	is_utf8: bool,
	slab: ^[dynamic]u8,
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	at: u64,
) -> (n: tape.Node, err: tape.Error) {
	if se.logical.kind == .Null {
		return {kind = .Null, role = .Value}, nil
	}
	if is_decimal_col(se) {
		tmp: [256]u8
		k, ok := spell.format_decimal_be_bytes(bytes, effective_decimal_scale(se), tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .Number, role = .Value, spelling = NUM_TEXT}, nil
	}
	lo := slab_append_checked(slab, bytes, budget, at) or_return
	if is_utf8 {
		sp := u16(0)
		if len(bytes) > 0 && !kernel.utf8_valid(bytes) {
			if !lax_utf8 { return {}, fault_at(at, .Invalid_Utf8) }
			sp = tape.SPELLING_DECODE | tape.SPELLING_LAX
			tolerated^ = true
		}
		return {lo = lo, n = u32(len(bytes)), kind = .String, role = .Value, spelling = sp}, nil
	}
	return {lo = lo, n = u32(len(bytes)), kind = .Bytes, role = .Value}, nil
}

@(private, require_results)
emit_flba_node :: proc(
	bytes: []u8,
	se: ^Schema_Element,
	slab: ^[dynamic]u8,
	budget: tape.Budget,
	at: u64,
) -> (n: tape.Node, err: tape.Error) {
	if se.logical.kind == .Null {
		return {kind = .Null, role = .Value}, nil
	}
	if is_decimal_col(se) {
		tmp: [256]u8
		k, ok := spell.format_decimal_be_bytes(bytes, effective_decimal_scale(se), tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .Number, role = .Value, spelling = NUM_TEXT}, nil
	}
	if is_uuid_col(se) {
		tmp: [36]u8
		k, ok := spell.format_uuid(bytes, tmp[:])
		if !ok { return {}, fault_at(at, .Bad_Data) }
		lo := slab_append_checked(slab, tmp[:k], budget, at) or_return
		return {lo = lo, n = u32(k), kind = .String, role = .Value}, nil
	}
	lo := slab_append_checked(slab, bytes, budget, at) or_return
	return {lo = lo, n = u32(len(bytes)), kind = .Bytes, role = .Value}, nil
}

@(private, require_results)
needs_logical_int_format :: #force_inline proc "contextless" (se: ^Schema_Element) -> bool {
	return se.logical.kind == .Null || is_date_col(se) || is_time_col(se) || is_timestamp_col(se) || is_decimal_col(se)
}

@(private, require_results)
decode_plain_values :: proc(
	src: []u8,
	se: ^Schema_Element,
	is_utf8: bool,
	num_sp: u16,
	dst: []tape.Node,
	slab: ^[dynamic]u8,
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	at: u64,
) -> tape.Error {
	n := len(dst)
	if n == 0 { return nil }
	switch se.phys_type {
	case .Boolean:
		need := (n + 7) >> 3
		if len(src) < need { return fault_at(at, .Bad_Data) }
		#no_bounds_check for i in 0 ..< n {
			bit := (src[i >> 3] >> uint(i & 7)) & 1 != 0
			dst[i] = {kind = .True if bit else .False, role = .Value}
		}
		return nil
	case .Int32:
		if u64(n) > u64(len(src)) / 4 { return fault_at(at, .Bad_Data) }
		if needs_logical_int_format(se) {
			for i in 0 ..< n {
				v := i32(intrinsics.unaligned_load((^i32le)(raw_data(src)[i * 4:])))
				dst[i] = emit_int32_node(v, se, num_sp, slab, budget, at) or_return
			}
			return nil
		}
		need := n * 4
		base := slab_append_checked(slab, src[:need], budget, at) or_return
		#no_bounds_check for i in 0 ..< n {
			dst[i] = {lo = base + u64(i) * 4, n = 4, kind = .Number, role = .Value, spelling = num_sp}
		}
		return nil
	case .Float:
		if u64(n) > u64(len(src)) / 4 { return fault_at(at, .Bad_Data) }
		need := n * 4
		base := slab_append_checked(slab, src[:need], budget, at) or_return
		#no_bounds_check for i in 0 ..< n {
			dst[i] = {lo = base + u64(i) * 4, n = 4, kind = .Number, role = .Value, spelling = num_sp}
		}
		return nil
	case .Int64:
		if u64(n) > u64(len(src)) / 8 { return fault_at(at, .Bad_Data) }
		if needs_logical_int_format(se) {
			for i in 0 ..< n {
				v := i64(intrinsics.unaligned_load((^i64le)(raw_data(src)[i * 8:])))
				dst[i] = emit_int64_node(v, se, num_sp, slab, budget, at) or_return
			}
			return nil
		}
		need := n * 8
		base := slab_append_checked(slab, src[:need], budget, at) or_return
		#no_bounds_check for i in 0 ..< n {
			dst[i] = {lo = base + u64(i) * 8, n = 8, kind = .Number, role = .Value, spelling = num_sp}
		}
		return nil
	case .Double:
		if u64(n) > u64(len(src)) / 8 { return fault_at(at, .Bad_Data) }
		need := n * 8
		base := slab_append_checked(slab, src[:need], budget, at) or_return
		#no_bounds_check for i in 0 ..< n {
			dst[i] = {lo = base + u64(i) * 8, n = 8, kind = .Number, role = .Value, spelling = num_sp}
		}
		return nil
	case .Byte_Array:
		pos := 0
		for i in 0 ..< n {
			if pos + 4 > len(src) { return fault_at(at, .Bad_Data) }
			blen := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[pos:]))))
			pos += 4
			if blen > u64(len(src) - pos) { return fault_at(at, .Bad_Data) }
			bytes := src[pos:][:int(blen)]
			pos += int(blen)
			dst[i] = emit_byte_array_node(bytes, se, is_utf8, slab, lax_utf8, tolerated, budget, at) or_return
		}
		return nil
	case .Fixed_Len_Byte_Array:
		w := int(se.type_length)
		if w <= 0 || u64(n) > u64(len(src)) / u64(w) { return fault_at(at, .Bad_Data) }
		if is_decimal_col(se) || is_uuid_col(se) || se.logical.kind == .Null {
			for i in 0 ..< n {
				dst[i] = emit_flba_node(src[i * w:][:w], se, slab, budget, at) or_return
			}
			return nil
		}
		base := slab_append_checked(slab, src[:n * w], budget, at) or_return
		#no_bounds_check for i in 0 ..< n {
			dst[i] = {lo = base + u64(i * w), n = u32(w), kind = .Bytes, role = .Value}
		}
		return nil
	case .Int96:
		if u64(n) > u64(len(src)) / 12 { return fault_at(at, .Bad_Data) }
		need := n * 12
		base := slab_append_checked(slab, src[:need], budget, at) or_return
		#no_bounds_check for i in 0 ..< n {
			dst[i] = {lo = base + u64(i) * 12, n = 12, kind = .Bytes, role = .Value}
		}
		return nil
	}
	return fault_at(at, .Unsupported_Type)
}

@(private, require_results)
decode_plain_nullable :: proc(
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
	switch se.phys_type {
	case .Boolean:
		need := (non_nulls + 7) >> 3
		if len(src) < need { return fault_at(at, .Bad_Data) }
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
		return nil
	case .Int32:
		if u64(non_nulls) > u64(len(src)) / 4 { return fault_at(at, .Bad_Data) }
		if needs_logical_int_format(se) {
			vi := 0
			for i in 0 ..< n {
				if defs[i] < max_def {
					dst[i] = {kind = .Null, role = .Value}
				} else {
					v := i32(intrinsics.unaligned_load((^i32le)(raw_data(src)[vi * 4:])))
					dst[i] = emit_int32_node(v, se, num_sp, slab, budget, at) or_return
					vi += 1
				}
			}
			return nil
		}
		need := non_nulls * 4
		base := slab_append_checked(slab, src[:need], budget, at) or_return
		vi := 0
		#no_bounds_check for i in 0 ..< n {
			if defs[i] < max_def {
				dst[i] = {kind = .Null, role = .Value}
			} else {
				dst[i] = {lo = base + u64(vi) * 4, n = 4, kind = .Number, role = .Value, spelling = num_sp}
				vi += 1
			}
		}
		return nil
	case .Float:
		if u64(non_nulls) > u64(len(src)) / 4 { return fault_at(at, .Bad_Data) }
		need := non_nulls * 4
		base := slab_append_checked(slab, src[:need], budget, at) or_return
		vi := 0
		#no_bounds_check for i in 0 ..< n {
			if defs[i] < max_def {
				dst[i] = {kind = .Null, role = .Value}
			} else {
				dst[i] = {lo = base + u64(vi) * 4, n = 4, kind = .Number, role = .Value, spelling = num_sp}
				vi += 1
			}
		}
		return nil
	case .Int64:
		if u64(non_nulls) > u64(len(src)) / 8 { return fault_at(at, .Bad_Data) }
		if needs_logical_int_format(se) {
			vi := 0
			for i in 0 ..< n {
				if defs[i] < max_def {
					dst[i] = {kind = .Null, role = .Value}
				} else {
					v := i64(intrinsics.unaligned_load((^i64le)(raw_data(src)[vi * 8:])))
					dst[i] = emit_int64_node(v, se, num_sp, slab, budget, at) or_return
					vi += 1
				}
			}
			return nil
		}
		need := non_nulls * 8
		base := slab_append_checked(slab, src[:need], budget, at) or_return
		vi := 0
		#no_bounds_check for i in 0 ..< n {
			if defs[i] < max_def {
				dst[i] = {kind = .Null, role = .Value}
			} else {
				dst[i] = {lo = base + u64(vi) * 8, n = 8, kind = .Number, role = .Value, spelling = num_sp}
				vi += 1
			}
		}
		return nil
	case .Double:
		if u64(non_nulls) > u64(len(src)) / 8 { return fault_at(at, .Bad_Data) }
		need := non_nulls * 8
		base := slab_append_checked(slab, src[:need], budget, at) or_return
		vi := 0
		#no_bounds_check for i in 0 ..< n {
			if defs[i] < max_def {
				dst[i] = {kind = .Null, role = .Value}
			} else {
				dst[i] = {lo = base + u64(vi) * 8, n = 8, kind = .Number, role = .Value, spelling = num_sp}
				vi += 1
			}
		}
		return nil
	case .Byte_Array:
		pos := 0
		for i in 0 ..< n {
			if defs[i] < max_def {
				dst[i] = {kind = .Null, role = .Value}
				continue
			}
			if pos + 4 > len(src) { return fault_at(at, .Bad_Data) }
			blen := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[pos:]))))
			pos += 4
			if blen > u64(len(src) - pos) { return fault_at(at, .Bad_Data) }
			bytes := src[pos:][:int(blen)]
			pos += int(blen)
			dst[i] = emit_byte_array_node(bytes, se, is_utf8, slab, lax_utf8, tolerated, budget, at) or_return
		}
		return nil
	case .Fixed_Len_Byte_Array:
		w := int(se.type_length)
		if w <= 0 || u64(non_nulls) > u64(len(src)) / u64(w) { return fault_at(at, .Bad_Data) }
		if is_decimal_col(se) || is_uuid_col(se) || se.logical.kind == .Null {
			vi := 0
			for i in 0 ..< n {
				if defs[i] < max_def {
					dst[i] = {kind = .Null, role = .Value}
				} else {
					dst[i] = emit_flba_node(src[vi * w:][:w], se, slab, budget, at) or_return
					vi += 1
				}
			}
			return nil
		}
		base := slab_append_checked(slab, src[:non_nulls * w], budget, at) or_return
		vi := 0
		#no_bounds_check for i in 0 ..< n {
			if defs[i] < max_def {
				dst[i] = {kind = .Null, role = .Value}
			} else {
				dst[i] = {lo = base + u64(vi * w), n = u32(w), kind = .Bytes, role = .Value}
				vi += 1
			}
		}
		return nil
	case .Int96:
		if u64(non_nulls) > u64(len(src)) / 12 { return fault_at(at, .Bad_Data) }
		base := slab_append_checked(slab, src[:non_nulls * 12], budget, at) or_return
		vi := 0
		#no_bounds_check for i in 0 ..< n {
			if defs[i] < max_def {
				dst[i] = {kind = .Null, role = .Value}
			} else {
				dst[i] = {lo = base + u64(vi) * 12, n = 12, kind = .Bytes, role = .Value}
				vi += 1
			}
		}
		return nil
	}
	return fault_at(at, .Unsupported_Type)
}

// ============================================================================
// Dremel Nested Row-Group Decoder & Assembler (Struct / List / Map / Repeated)
// ============================================================================

@(private)
Leaf_Stream :: struct {
	vals:   []tape.Node,
	defs:   []u32,
	reps:   []u32,
	cursor: int,
}

@(private)
destroy_leaf_streams :: proc(streams: []Leaf_Stream, a: runtime.Allocator) {
	for &s in streams {
		delete(s.vals, a)
		delete(s.defs, a)
		delete(s.reps, a)
	}
	delete(streams, a)
}

@(private, require_results)
store_schema_node_names :: proc(
	tree: ^Schema_Tree,
	slab: ^[dynamic]u8,
	budget: tape.Budget,
	allocator: runtime.Allocator,
) -> (out: []Buf_Span, err: tape.Error) {
	spans, aerr := make([]Buf_Span, len(tree.nodes), allocator)
	if aerr != nil { return nil, aerr }
	defer if err != nil { delete(spans, allocator) }
	for &n, i in tree.nodes {
		if len(n.name) == 0 { continue }
		lo := slab_append_checked(slab, transmute([]u8)n.name, budget, 0) or_return
		spans[i] = {lo = lo, n = u32(len(n.name))}
	}
	return spans, nil
}

// Decodes all leaf column chunks of `rg` (or only leaves in `decode_leaves` if non-nil) into `Leaf_Stream`s.
@(private, require_results)
decode_nested_row_group_leaves :: proc(
	src: []u8,
	tree: ^Schema_Tree,
	rg: ^Row_Group,
	decode_leaves: []bool, // nil means all leaves
	slab: ^[dynamic]u8,
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	steps: ^u64,
	stats: ^Scan_Stats,
	allocator: runtime.Allocator,
) -> (out: []Leaf_Stream, err: tape.Error) {
	n_leaves := len(tree.leaves)
	if len(rg.columns) != n_leaves {
		return nil, fault_at(0, .Bad_Schema)
	}
	out_streams, aerr := make([]Leaf_Stream, n_leaves, allocator)
	if aerr != nil { return nil, aerr }
	defer if err != nil { destroy_leaf_streams(out_streams, allocator) }

	decomp_buf := make([dynamic]u8, allocator)
	defer delete(decomp_buf)
	def_buf := make([dynamic]u32, allocator)
	defer delete(def_buf)
	rep_buf := make([dynamic]u32, allocator)
	defer delete(rep_buf)
	idx_buf := make([dynamic]u32, allocator)
	defer delete(idx_buf)
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)

	mem_limit := effective_decomp_limit(budget)
	stream_mem := u64(len(slab^))

	for &lf, li in tree.leaves {
		if decode_leaves != nil && !decode_leaves[li] {
			continue
		}
		cc := &rg.columns[li]
		if !cc.has_meta || cc.meta_data.num_values < 0 {
			return nil, fault_at(0, .Bad_Page)
		}
		nv_i64 := cc.meta_data.num_values
		if lf.max_rep == 0 && nv_i64 != rg.num_rows {
			return nil, fault_at(0, .Bad_Data)
		}
		if nv_i64 > i64(max(int)) {
			return nil, tape.Exceeded{at = 0, kind = .Memory}
		}
		nv := int(nv_i64)
		// Guard against absurd num_values claims relative to budget (and safe default cap when budget.memory == 0).
		if budget.nodes > 0 && u64(nv) > u64(budget.nodes) {
			return nil, tape.Exceeded{at = 0, kind = .Nodes}
		}
		per_val := u64(size_of(tape.Node)) + (u64(size_of(u32)) if lf.max_def > 0 else 0) + (u64(size_of(u32)) if lf.max_rep > 0 else 0)
		if u64(nv) > mem_limit / per_val || u64(nv) * per_val > mem_limit - stream_mem {
			return nil, tape.Exceeded{at = 0, kind = .Memory}
		}
		stream_mem += u64(nv) * per_val

		vals, verr := make([]tape.Node, nv, allocator)
		if verr != nil { return nil, verr }
		out_streams[li].vals = vals

		defs: []u32
		if lf.max_def > 0 {
			d, derr := make([]u32, nv, allocator)
			if derr != nil { return nil, derr }
			defs = d
			out_streams[li].defs = defs
		}
		reps: []u32
		if lf.max_rep > 0 {
			r, rerr := make([]u32, nv, allocator)
			if rerr != nil { return nil, rerr }
			reps = r
			out_streams[li].reps = reps
		}

		decode_chunk_pages(
			src,
			lf.elem,
			cc,
			lf.max_def,
			lf.max_rep,
			nv,
			slab,
			vals,
			defs,
			reps,
			lax_utf8,
			tolerated,
			budget,
			steps,
			&decomp_buf,
			&def_buf,
			&rep_buf,
			&idx_buf,
			stats,
			allocator,
			&zdec,
		) or_return
	}
	return out_streams, nil
}

// Verifies every decoded leaf stream was fully consumed at the end of a RowGroup.
@(private, require_results)
verify_streams_consumed :: proc "contextless" (streams: []Leaf_Stream) -> tape.Error {
	for &ls in streams {
		if ls.cursor != len(ls.vals) {
			return fault_at(0, .Bad_Data)
		}
	}
	return nil
}

// Verifies sibling leaves in `[leaf_lo, leaf_hi)` agree on whether a repeated container ends at `inner_rep`.
@(private, require_results)
repeated_group_continues :: proc "contextless" (streams: []Leaf_Stream, leaf_lo, leaf_hi: int, inner_rep: u32) -> (cont: bool, err: tape.Error) {
	first := &streams[leaf_lo]
	cont = first.cursor < len(first.vals) && (first.reps != nil && first.reps[first.cursor] >= inner_rep)
	for li in leaf_lo + 1 ..< leaf_hi {
		ls := &streams[li]
		c := ls.cursor < len(ls.vals) && (ls.reps != nil && ls.reps[ls.cursor] >= inner_rep)
		if c != cont {
			return false, fault_at(0, .Bad_Data)
		}
	}
	return cont, nil
}

// Emits a single top-level row object from `streams` into `nodes` / `counts`, advancing leaf cursors by one row.
// When `pruned` is true, only the top-level columns listed in `kept_indices` are emitted.
@(private, require_results)
emit_nested_row :: proc(
	tree: ^Schema_Tree,
	name_spans: []Buf_Span,
	streams: []Leaf_Stream,
	nodes: ^[dynamic]tape.Node,
	counts: ^[dynamic]tape.Child_Count,
	max_nodes: u64,
	max_depth: u64,
	steps: ^u64,
	max_steps: u64,
	kept_indices: []int = nil,
	pruned := false,
) -> tape.Error {
	// Every decoded repeated leaf MUST begin a top-level record with repetition level 0.
	for &ls in streams {
		if ls.vals != nil {
			if ls.cursor >= len(ls.vals) {
				return fault_at(0, .Bad_Data)
			}
			if ls.reps != nil && ls.reps[ls.cursor] != 0 {
				return fault_at(0, .Bad_Data)
			}
		}
	}
	root := &tree.nodes[tree.root]
	ncols := len(root.children)
	kept := len(kept_indices) if pruned else ncols
	row_idx := len(nodes^)
	if u64(row_idx) >= max_nodes {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	row_sp := u16(min(kept, int(tape.MAX_CHILDREN)))
	if _, aerr := append(nodes, tape.Node{kind = .Object, role = .Value, spelling = row_sp}); aerr != nil { return aerr }
	if kept >= int(tape.MAX_CHILDREN) {
		if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(row_idx), count = u32(kept)}); aerr != nil { return aerr }
	}
	if pruned {
		for ci in kept_indices {
			cidx := root.children[ci]
			ns := name_spans[cidx]
			ksp := schema_node_key_spelling(&tree.nodes[cidx])
			if u64(len(nodes^)) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
			if _, aerr := append(nodes, tape.Node{lo = ns.lo, n = ns.n, kind = .String, role = .Key, spelling = ksp}); aerr != nil { return aerr }
			emit_schema_node(tree, name_spans, cidx, streams, nodes, counts, max_nodes, 2, max_depth, steps, max_steps) or_return
		}
	} else {
		for cidx in root.children {
			ns := name_spans[cidx]
			ksp := schema_node_key_spelling(&tree.nodes[cidx])
			if u64(len(nodes^)) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
			if _, aerr := append(nodes, tape.Node{lo = ns.lo, n = ns.n, kind = .String, role = .Key, spelling = ksp}); aerr != nil { return aerr }
			emit_schema_node(tree, name_spans, cidx, streams, nodes, counts, max_nodes, 2, max_depth, steps, max_steps) or_return
		}
	}
	nodes[row_idx].n = u32(len(nodes^) - row_idx)
	return nil
}

@(private, require_results)
advance_subtree_null :: proc "contextless" (streams: []Leaf_Stream, leaf_lo, leaf_hi: int, threshold_def: u32) -> tape.Error {
	for li in leaf_lo ..< leaf_hi {
		ls := &streams[li]
		if ls.cursor >= len(ls.vals) {
			return fault_at(0, .Bad_Data)
		}
		d := ls.defs[ls.cursor] if ls.defs != nil else u32(0)
		if d >= threshold_def {
			return fault_at(0, .Bad_Data)
		}
		ls.cursor += 1
	}
	return nil
}

@(private, require_results)
emit_schema_node :: proc(
	tree: ^Schema_Tree,
	name_spans: []Buf_Span,
	node_idx: int,
	streams: []Leaf_Stream,
	nodes: ^[dynamic]tape.Node,
	counts: ^[dynamic]tape.Child_Count,
	max_nodes: u64,
	depth: u64,
	max_depth: u64,
	steps: ^u64,
	max_steps: u64,
) -> tape.Error {
	if u64(len(nodes^)) >= max_nodes {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	if depth > max_depth {
		return tape.Exceeded{at = 0, kind = .Depth}
	}
	if max_steps > 0 {
		steps^ += 1
		if steps^ > max_steps {
			return tape.Exceeded{at = 0, kind = .Steps}
		}
	}
	sn := &tree.nodes[node_idx]

	switch sn.kind {
	case .Leaf:
		ls := &streams[sn.leaf_lo]
		if ls.cursor >= len(ls.vals) {
			return fault_at(0, .Bad_Data)
		}
		val := ls.vals[ls.cursor]
		ls.cursor += 1
		if _, aerr := append(nodes, val); aerr != nil { return aerr }
		return nil

	case .Struct:
		if sn.leaf_lo >= sn.leaf_hi {
			// Empty struct with zero primitive leaves.
			if _, aerr := append(nodes, tape.Node{n = 1, kind = .Object, role = .Value}); aerr != nil { return aerr }
			return nil
		}
		first := &streams[sn.leaf_lo]
		if first.cursor >= len(first.vals) {
			return fault_at(0, .Bad_Data)
		}
		d := first.defs[first.cursor] if first.defs != nil else u32(0)
		if d < sn.def_level {
			if sn.def_level == 0 {
				return fault_at(0, .Bad_Data)
			}
			advance_subtree_null(streams, sn.leaf_lo, sn.leaf_hi, sn.def_level) or_return
			if _, aerr := append(nodes, tape.Node{kind = .Null, role = .Value}); aerr != nil { return aerr }
			return nil
		}
		obj_idx := len(nodes^)
		ncols := len(sn.children)
		sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
		if _, aerr := append(nodes, tape.Node{kind = .Object, role = .Value, spelling = sp}); aerr != nil { return aerr }
		if ncols >= int(tape.MAX_CHILDREN) {
			if _, aerr := append(counts, tape.Child_Count{node = tape.Node_Index(obj_idx), count = u32(ncols)}); aerr != nil { return aerr }
		}
		for cidx in sn.children {
			ns := name_spans[cidx]
			ksp := schema_node_key_spelling(&tree.nodes[cidx])
			if u64(len(nodes^)) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
			if _, aerr := append(nodes, tape.Node{lo = ns.lo, n = ns.n, kind = .String, role = .Key, spelling = ksp}); aerr != nil { return aerr }
			emit_schema_node(tree, name_spans, cidx, streams, nodes, counts, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
		}
		nodes[obj_idx].n = u32(len(nodes^) - obj_idx)
		return nil

	case .List, .Repeated:
		if sn.leaf_lo >= sn.leaf_hi {
			if _, aerr := append(nodes, tape.Node{n = 1, kind = .Array, role = .Value}); aerr != nil { return aerr }
			return nil
		}
		first := &streams[sn.leaf_lo]
		if first.cursor >= len(first.vals) {
			return fault_at(0, .Bad_Data)
		}
		d := first.defs[first.cursor] if first.defs != nil else u32(0)
		if sn.kind == .List && d < sn.def_level {
			advance_subtree_null(streams, sn.leaf_lo, sn.leaf_hi, sn.def_level) or_return
			if _, aerr := append(nodes, tape.Node{kind = .Null, role = .Value}); aerr != nil { return aerr }
			return nil
		}
		if d < sn.inner_def {
			advance_subtree_null(streams, sn.leaf_lo, sn.leaf_hi, sn.inner_def) or_return
			if _, aerr := append(nodes, tape.Node{n = 1, kind = .Array, role = .Value}); aerr != nil { return aerr }
			return nil
		}
		arr_idx := len(nodes^)
		cnt_lo := len(counts^)
		if _, aerr := append(nodes, tape.Node{kind = .Array, role = .Value}); aerr != nil { return aerr }
		elem_n := u32(0)
		elem_node := sn.children[0]
		for {
			emit_schema_node(tree, name_spans, elem_node, streams, nodes, counts, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
			elem_n += 1
			cont := repeated_group_continues(streams, sn.leaf_lo, sn.leaf_hi, sn.inner_rep) or_return
			if !cont {
				break
			}
		}
		nodes[arr_idx].n = u32(len(nodes^) - arr_idx)
		nodes[arr_idx].spelling = u16(min(elem_n, u32(tape.MAX_CHILDREN)))
		if elem_n >= u32(tape.MAX_CHILDREN) {
			if _, aerr := inject_at(counts, cnt_lo, tape.Child_Count{node = tape.Node_Index(arr_idx), count = elem_n}); aerr != nil { return aerr }
		}
		return nil

	case .Map:
		if sn.leaf_lo >= sn.leaf_hi {
			kind := tape.Kind.Object if sn.map_str_keys else .Array
			if _, aerr := append(nodes, tape.Node{n = 1, kind = kind, role = .Value}); aerr != nil { return aerr }
			return nil
		}
		first := &streams[sn.leaf_lo]
		if first.cursor >= len(first.vals) {
			return fault_at(0, .Bad_Data)
		}
		d := first.defs[first.cursor] if first.defs != nil else u32(0)
		if d < sn.def_level {
			advance_subtree_null(streams, sn.leaf_lo, sn.leaf_hi, sn.def_level) or_return
			if _, aerr := append(nodes, tape.Node{kind = .Null, role = .Value}); aerr != nil { return aerr }
			return nil
		}
		if d < sn.inner_def {
			advance_subtree_null(streams, sn.leaf_lo, sn.leaf_hi, sn.inner_def) or_return
			kind := tape.Kind.Object if sn.map_str_keys else .Array
			if _, aerr := append(nodes, tape.Node{n = 1, kind = kind, role = .Value}); aerr != nil { return aerr }
			return nil
		}
		key_idx := sn.children[0]
		val_idx := sn.children[1]
		if sn.map_str_keys {
			obj_idx := len(nodes^)
			cnt_lo := len(counts^)
			if _, aerr := append(nodes, tape.Node{kind = .Object, role = .Value}); aerr != nil { return aerr }
			ent_n := u32(0)
			k_stream := &streams[tree.nodes[key_idx].leaf_lo]
			for {
				if k_stream.cursor >= len(k_stream.vals) {
					return fault_at(0, .Bad_Data)
				}
				kn := k_stream.vals[k_stream.cursor]
				k_stream.cursor += 1
				if kn.kind != .String {
					return fault_at(0, .Bad_Data)
				}
				kn.role = .Key
				if u64(len(nodes^)) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
				if _, aerr := append(nodes, kn); aerr != nil { return aerr }
				emit_schema_node(tree, name_spans, val_idx, streams, nodes, counts, max_nodes, depth + 1, max_depth, steps, max_steps) or_return
				ent_n += 1
				cont := repeated_group_continues(streams, sn.leaf_lo, sn.leaf_hi, sn.inner_rep) or_return
				if !cont {
					break
				}
			}
			nodes[obj_idx].n = u32(len(nodes^) - obj_idx)
			nodes[obj_idx].spelling = u16(min(ent_n, u32(tape.MAX_CHILDREN)))
			if ent_n >= u32(tape.MAX_CHILDREN) {
				if _, aerr := inject_at(counts, cnt_lo, tape.Child_Count{node = tape.Node_Index(obj_idx), count = ent_n}); aerr != nil { return aerr }
			}
			return nil
		}

		// Non-string map keys: emit as Array of `{key, value}` objects (matching Arrow Map convention).
		arr_idx := len(nodes^)
		cnt_lo := len(counts^)
		if _, aerr := append(nodes, tape.Node{kind = .Array, role = .Value}); aerr != nil { return aerr }
		ent_n := u32(0)
		kname := name_spans[key_idx]
		vname := name_spans[val_idx]
		ksp := schema_node_key_spelling(&tree.nodes[key_idx])
		vsp := schema_node_key_spelling(&tree.nodes[val_idx])
		for {
			entry_obj := len(nodes^)
			if u64(entry_obj) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
			if _, aerr := append(nodes, tape.Node{kind = .Object, role = .Value, spelling = 2}); aerr != nil { return aerr }
			if u64(len(nodes^)) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
			if _, aerr := append(nodes, tape.Node{lo = kname.lo, n = kname.n, kind = .String, role = .Key, spelling = ksp}); aerr != nil { return aerr }
			emit_schema_node(tree, name_spans, key_idx, streams, nodes, counts, max_nodes, depth + 2, max_depth, steps, max_steps) or_return
			if u64(len(nodes^)) >= max_nodes { return tape.Exceeded{at = 0, kind = .Nodes} }
			if _, aerr := append(nodes, tape.Node{lo = vname.lo, n = vname.n, kind = .String, role = .Key, spelling = vsp}); aerr != nil { return aerr }
			emit_schema_node(tree, name_spans, val_idx, streams, nodes, counts, max_nodes, depth + 2, max_depth, steps, max_steps) or_return
			nodes[entry_obj].n = u32(len(nodes^) - entry_obj)
			ent_n += 1
			cont := repeated_group_continues(streams, sn.leaf_lo, sn.leaf_hi, sn.inner_rep) or_return
			if !cont {
				break
			}
		}
		nodes[arr_idx].n = u32(len(nodes^) - arr_idx)
		nodes[arr_idx].spelling = u16(min(ent_n, u32(tape.MAX_CHILDREN)))
		if ent_n >= u32(tape.MAX_CHILDREN) {
			if _, aerr := inject_at(counts, cnt_lo, tape.Child_Count{node = tape.Node_Index(arr_idx), count = ent_n}); aerr != nil { return aerr }
		}
		return nil
	}
	return fault_at(0, .Unsupported_Type)
}

@(private)
Row_Dup_Slot :: struct {
	hash: u32,
	node: u32, // 1-based index into `nodes`, 0 = empty
}

// Verifies every `.Object` in an emitted nested row (including string-keyed `MAP` objects) has unique keys.
@(private, require_results)
validate_row_no_dup_keys :: proc(
	slab: []u8,
	nodes: []tape.Node,
	steps: ^u64,
	budget: tape.Budget,
	spill: ^[dynamic]Row_Dup_Slot,
) -> tape.Error {
	small_tab: [64]Row_Dup_Slot
	for i := 0; i < len(nodes); i += 1 {
		obj := nodes[i]
		if obj.kind != .Object || obj.n <= 3 {
			continue
		}
		end := min(i + int(obj.n), len(nodes))
		// Count direct members of this object.
		mcount := 0
		for pos := i + 1; pos < end; {
			vn := pos + 1
			if vn >= end { break }
			mcount += 1
			vlen := int(nodes[vn].n) if nodes[vn].kind >= .Array else 1
			pos = vn + max(vlen, 1)
		}
		if mcount <= 1 {
			continue
		}
		if budget.steps > 0 {
			steps^ += u64(mcount)
			if steps^ > budget.steps {
				return tape.Exceeded{at = 0, kind = .Steps}
			}
		}
		if mcount > max(int) / 4 {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		cap_slots := 8
		for cap_slots < mcount * 2 {
			cap_slots <<= 1
		}
		tab: []Row_Dup_Slot
		if cap_slots <= len(small_tab) {
			tab = small_tab[:cap_slots]
		} else {
			if budget.memory > 0 && u64(cap_slots) * size_of(Row_Dup_Slot) > budget.memory {
				return tape.Exceeded{at = 0, kind = .Memory}
			}
			if rerr := resize(spill, cap_slots); rerr != nil { return rerr }
			tab = spill[:cap_slots]
		}
		for &sl in tab { sl = {} }
		mask := u32(cap_slots - 1)
		for pos := i + 1; pos < end; {
			vn := pos + 1
			if vn >= end { break }
			kn := nodes[pos]
			h := key_hash(slab, kn)
			slot := h & mask
			for {
				sl := tab[slot]
				if sl.node == 0 {
					tab[slot] = {hash = h, node = u32(pos + 1)}
					break
				}
				if sl.hash == h && same_text(slab, nodes[sl.node - 1], slab, kn) {
					return fault_at(0, .Duplicate_Column)
				}
				slot = (slot + 1) & mask
			}
			vlen := int(nodes[vn].n) if nodes[vn].kind >= .Array else 1
			pos = vn + max(vlen, 1)
		}
	}
	return nil
}

@(private = "file", cold, require_results)
validate_empty_v2_page :: proc "contextless" (enc: Encoding, se: ^Schema_Element, vals_bytes: []u8, at: u64) -> tape.Error {
	#partial switch enc {
	case .Delta_Byte_Array:
		if se.phys_type != .Byte_Array && se.phys_type != .Fixed_Len_Byte_Array {
			return fault_at(at, .Unsupported_Encoding)
		}
		if se.phys_type == .Fixed_Len_Byte_Array && se.type_length <= 0 {
			return fault_at(at, .Bad_Data)
		}
	case .Byte_Stream_Split:
		#partial switch se.phys_type {
		case .Float, .Int32, .Double, .Int64:
		case .Fixed_Len_Byte_Array:
			if se.type_length <= 0 {
				return fault_at(at, .Bad_Data)
			}
		case:
			return fault_at(at, .Unsupported_Encoding)
		}
		if len(vals_bytes) != 0 {
			return fault_at(at, .Bad_Data)
		}
	}
	return nil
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
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	at: u64,
	allocator: runtime.Allocator,
) -> tape.Error {
	is_flba := se.phys_type == .Fixed_Len_Byte_Array
	if se.phys_type != .Byte_Array && !is_flba {
		return fault_at(at, .Unsupported_Encoding)
	}
	if is_flba && se.type_length <= 0 {
		return fault_at(at, .Bad_Data)
	}
	max_bytes := effective_decomp_limit(budget)
	if non_nulls > max(int) / 2 || u64(non_nulls) > max_bytes / (2 * size_of(i64)) {
		return tape.Exceeded{at = at, kind = .Memory}
	}
	lens_bytes := u64(non_nulls) * (2 * size_of(i64))
	if budget.memory > 0 && lens_bytes > budget.memory - min(u64(len(slab^)), budget.memory) {
		return tape.Exceeded{at = at, kind = .Memory}
	}
	lens_buf, aerr := make([]i64, non_nulls * 2, allocator)
	if aerr != nil { return aerr }
	defer delete(lens_buf, allocator)
	prefix_lens := lens_buf[:non_nulls]
	suffix_lens := lens_buf[non_nulls:]

	consumed1, ok1 := delta_binary_packed_decode(prefix_lens, vals_bytes, true)
	if !ok1 {
		return fault_at(at, .Bad_Data)
	}
	consumed2, ok2 := delta_binary_packed_decode(suffix_lens, vals_bytes[consumed1:], true)
	if !ok2 {
		return fault_at(at, .Bad_Data)
	}

	cur_buf := make([dynamic]u8, allocator)
	defer delete(cur_buf)

	has_def := max_def > 0
	flba_len := u64(se.type_length) if is_flba else 0
	page_expanded := u64(0)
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
		if plen > u64(len(cur_buf)) || slen > u64(len(vals_bytes) - pos) {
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
		if budget.memory > 0 && total_len > budget.memory - min(u64(len(slab^)), budget.memory) {
			return tape.Exceeded{at = at, kind = .Memory}
		}
		page_expanded += total_len

		if rerr := resize(&cur_buf, int(plen)); rerr != nil { return rerr }
		if slen > 0 {
			if _, serr := append(&cur_buf, ..vals_bytes[pos:][:int(slen)]); serr != nil { return serr }
			pos += int(slen)
		}
		if is_flba {
			dst[i] = emit_flba_node(cur_buf[:], se, slab, budget, at) or_return
		} else {
			dst[i] = emit_byte_array_node(cur_buf[:], se, is_utf8, slab, lax_utf8, tolerated, budget, at) or_return
		}
	}
	return nil
}

@(private, cold, require_results)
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
	w := 0
	#partial switch se.phys_type {
	case .Float, .Int32:
		w = 4
	case .Double, .Int64:
		w = 8
	case .Fixed_Len_Byte_Array:
		if se.type_length <= 0 {
			return fault_at(at, .Bad_Data)
		}
		w = int(se.type_length)
	case:
		return fault_at(at, .Unsupported_Encoding)
	}
	if u64(non_nulls) > u64(len(vals_bytes)) / u64(w) || u64(non_nulls) * u64(w) != u64(len(vals_bytes)) {
		return fault_at(at, .Bad_Data)
	}
	need := non_nulls * w
	max_bytes := effective_decomp_limit(budget)
	if u64(need) > max_bytes || (budget.memory > 0 && u64(need) > budget.memory - min(u64(len(slab^)), budget.memory)) {
		return tape.Exceeded{at = at, kind = .Memory}
	}
	tmp, aerr := make([]u8, need, allocator)
	if aerr != nil { return aerr }
	defer delete(tmp, allocator)
	if !byte_stream_split_decode(tmp, vals_bytes[:need], non_nulls, w) {
		return fault_at(at, .Bad_Data)
	}
	has_def := max_def > 0
	if !has_def || non_nulls == nv {
		return decode_plain_values(tmp, se, is_utf8, num_sp, dst, slab, lax_utf8, tolerated, budget, at)
	}
	return decode_plain_nullable(tmp, se, is_utf8, num_sp, max_def, defs, non_nulls, dst, slab, lax_utf8, tolerated, budget, at)
}
