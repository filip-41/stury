package parquet

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Parquet column chunk & page decoders (Data Page v1 & v2, Dictionary pages, RLE / BIT_PACKED /
// RLE_DICTIONARY / DELTA_BINARY_PACKED / DELTA_LENGTH_BYTE_ARRAY).

@(private = "file", require_results)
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
	saw_date: ^bool = nil,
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
	track_date := saw_date != nil && is_dated_col(se)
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

		switch ph.type {
		case .Index_Page:
			continue

		case .Dictionary_Page:
			if !ph.has_dict || ph.dict.num_values < 0 {
				return fault_at(page_at, .Bad_Page)
			}
			if ph.dict.encoding != .Plain && ph.dict.encoding != .Plain_Dictionary {
				return fault_at(page_at, .Unsupported_Encoding)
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
			if u64(dnv) > max_decomp / size_of(tape.Node) {
				return tape.Exceeded{at = page_at, kind = .Memory}
			}
			payload := decompress_page(decomp_buf, cm.codec, page_raw, usize, max_decomp, page_at, allocator, zdec) or_return
			clear(&dict_nodes)
			if rerr := resize(&dict_nodes, dnv); rerr != nil { return rerr }
			decode_plain(false, payload, se, is_utf8, num_sp, 0, nil, dnv, dict_nodes[:], slab, lax_utf8, tolerated, budget, page_at) or_return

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
			if track_date && non_nulls > 0 { saw_date^ = true }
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
			if track_date && non_nulls > 0 { saw_date^ = true }
			vals_decoded += nv

		case:
			return fault_at(page_at, .Bad_Page)
		}
	}
	if vals_decoded != expected_values {
		return fault_at(u64(start_off), .Bad_Data)
	}
	return nil
}

@(private = "file", require_results)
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
			return decode_plain(false, vals_bytes, se, is_utf8, num_sp, 0, nil, nv, dst, slab, lax_utf8, tolerated, budget, at)
		}
		return decode_plain(true, vals_bytes, se, is_utf8, num_sp, max_def, defs, non_nulls, dst, slab, lax_utf8, tolerated, budget, at)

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
		if u64(non_nulls) > effective_decomp_limit(budget) / size_of(i64) {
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
		if u64(non_nulls) > effective_decomp_limit(budget) / size_of(i64) {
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
