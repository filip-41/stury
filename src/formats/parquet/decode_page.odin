#+vet !unused-imports
package parquet

import "base:intrinsics"
import "base:runtime"
import "core:hash"
import "core:simd"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Parquet column chunk & page decoders (Data Page v1 & v2, Dictionary pages, RLE / BIT_PACKED /
// RLE_DICTIONARY / DELTA_BINARY_PACKED / DELTA_LENGTH_BYTE_ARRAY / DELTA_BYTE_ARRAY / BYTE_STREAM_SPLIT).

@(private)
Page_Filter :: struct {
	preds:             []tape.Col_Pred,
	row_mask:          []bool,
	row_mask_active:   bool,
	skip_masked_nodes: bool,
}

@(private)
Page_Dict_Out :: struct {
	nodes:    ^[]tape.Node,
	ids:      []u32,
	has_dict: ^bool,
}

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

@(private, cold, require_results)
valid_dba_type :: proc "contextless" (se: ^Schema_Element, at: u64) -> (is_flba: bool, err: tape.Error) {
	is_flba = se.phys_type == .Fixed_Len_Byte_Array
	if se.phys_type != .Byte_Array && !is_flba {
		return false, fault_at(at, .Unsupported_Encoding)
	}
	if is_flba && se.type_length <= 0 {
		return false, fault_at(at, .Bad_Data)
	}
	return is_flba, nil
}

@(private, cold, require_results)
bss_elem_width :: proc "contextless" (se: ^Schema_Element, at: u64) -> (w: int, err: tape.Error) {
	#partial switch se.phys_type {
	case .Float, .Int32:        return 4, nil
	case .Double, .Int64:       return 8, nil
	case .Fixed_Len_Byte_Array:
		if se.type_length <= 0 { return 0, fault_at(at, .Bad_Data) }
		return int(se.type_length), nil
	}
	return 0, fault_at(at, .Unsupported_Encoding)
}

@(private = "file", cold, require_results)
validate_empty_v2_page :: proc "contextless" (enc: Encoding, se: ^Schema_Element, vals_bytes: []u8, at: u64) -> tape.Error {
	#partial switch enc {
	case .Delta_Byte_Array:
		_, err := valid_dba_type(se, at)
		return err
	case .Byte_Stream_Split:
		_, err := bss_elem_width(se, at)
		if err != nil { return err }
		if len(vals_bytes) != 0 { return fault_at(at, .Bad_Data) }
	}
	return nil
}

@(private = "file", require_results)
decode_rle_levels :: proc "contextless" (dst: []u32, src: []u8, max_level: u32, at: u64) -> tape.Error {
	if consumed, ok := rle_decode_consumed(dst, src, bit_width_for_u64(u64(max_level))); !ok || consumed != len(src) {
		return fault_at(at, .Bad_Rle)
	}
	for v in dst {
		if v > max_level { return fault_at(at, .Bad_Rle) }
	}
	return nil
}

// Fast-path check for a single RLE run covering all `nv` definition levels (all non-null or all null).
// Returns `matched = true` when the entire `src` buffer is one valid RLE run of length >= `nv`.
@(private = "file", require_results)
decode_def_rle_shortcut :: #force_inline proc "contextless" (
	src: []u8,
	max_def: u32,
	nv: int,
	out_defs: []u32,
	at: u64,
) -> (matched: bool, non_nulls: int, err: tape.Error) #no_bounds_check {
	bw := bit_width_for_u64(u64(max_def))
	if bw == 0 {
		if out_defs != nil {
			for i in 0 ..< nv { out_defs[i] = 0 }
		}
		return true, nv, nil
	}
	pos := 0
	hdr, hok := kernel.read_uvarint(src, &pos)
	if !hok || (hdr & 1) != 0 {
		return false, 0, nil
	}
	run_u64 := hdr >> 1
	if run_u64 == 0 || run_u64 < u64(nv) {
		return false, 0, nil
	}
	byte_width := int((bw + 7) >> 3)
	if byte_width > len(src) - pos {
		return true, 0, fault_at(at, .Bad_Rle)
	}
	val := u32(0)
	for k in 0 ..< byte_width {
		val |= u32(src[pos + k]) << uint(8 * k)
	}
	pos += byte_width
	if pos != len(src) {
		return false, 0, nil
	}
	if val > max_def {
		return true, 0, fault_at(at, .Bad_Rle)
	}
	if out_defs != nil {
		for i in 0 ..< nv { out_defs[i] = val }
	}
	return true, nv if val == max_def else 0, nil
}

// Validates (when `VALIDATE_ONLY`) or fills `dst` directly from RLE/Bit-Packed dictionary runs without writing to `idx_buf`.
@(private = "file", require_results)
rle_dict_stream :: proc "contextless" (
	$VALIDATE_ONLY: bool,
	dst: []tape.Node,
	dict_nodes: []tape.Node,
	d_len: u32,
	count: int,
	src: []u8,
	bit_width: u8,
) -> (consumed: int, bad_rle: bool, bad_dict: bool) #no_bounds_check {
	if count == 0 {
		return 0, false, false
	}
	if d_len == 0 {
		return 0, false, true
	}
	if bit_width == 0 {
		when !VALIDATE_ONLY {
			n0 := dict_nodes[0]
			for i in 0 ..< count { dst[i] = n0 }
		}
		return 0, false, false
	}
	if bit_width > 32 {
		return 0, true, false
	}
	bw := uint(bit_width)
	mask := u64(0xFFFF_FFFF) if bw == 32 else (u64(1) << bw) - 1
	byte_width := int((bw + 7) >> 3)
	src_p := raw_data(src)
	pos := 0
	out := 0
	tmp: [8]u32 = ---
	for out < count {
		is_rle, take, val, bp, bp_end, rok := rle_next_run(src, &pos, count - out, bw, mask, byte_width)
		if !rok { return 0, true, false }
		if is_rle {
			if val >= d_len { return 0, false, true }
			when !VALIDATE_ONLY {
				nd := dict_nodes[val]
				for i in 0 ..< take { dst[out + i] = nd }
			}
		} else {
			i := 0
			for i + 8 <= take {
				if !unpack_bits_8_u32(raw_data(tmp[:]), src_p, bp, bp_end, bw, mask) {
					return 0, true, false
				}
				#unroll for k in 0 ..< 8 {
					di := tmp[k]
					if di >= d_len { return 0, false, true }
					when !VALIDATE_ONLY {
						dst[out + i + k] = dict_nodes[di]
					}
				}
				bp += int(bw)
				i += 8
			}
			if i < take {
				bit_buf := u64(0)
				bits_in := uint(0)
				for ; i < take; i += 1 {
					v, vok := bit_unpack_next(src_p, &bp, bp_end, &bit_buf, &bits_in, bw, mask)
					if !vok { return 0, true, false }
					di := u32(v)
					if di >= d_len { return 0, false, true }
					when !VALIDATE_ONLY {
						dst[out + i] = dict_nodes[di]
					}
				}
			}
		}
		out += take
	}
	return pos, false, false
}

// Fills non-null Boolean `tape.Node`s directly from an RLE/Bit-Packed stream (bit_width = 1).
@(private = "file", require_results)
rle_fill_bool_nodes :: proc "contextless" (dst: []tape.Node, src: []u8) -> (consumed: int, ok: bool) #no_bounds_check {
	count := len(dst)
	if count == 0 {
		return 0, true
	}
	src_p := raw_data(src)
	pos := 0
	out := 0
	for out < count {
		is_rle, take, val, bp, _, rok := rle_next_run(src, &pos, count - out, 1, 1, 1)
		if !rok { return 0, false }
		if is_rle {
			nd := tape.Node{kind = .True if val != 0 else .False, role = .Value}
			for i in 0 ..< take { dst[out + i] = nd }
		} else {
			i := 0
			for ; i + 8 <= take; i += 8 {
				b := src_p[bp]
				#unroll for k in 0 ..< 8 {
					dst[out + i + k] = {kind = .True if (b >> uint(k)) & 1 != 0 else .False, role = .Value}
				}
				bp += 1
			}
			if i < take {
				b := src_p[bp]
				for k := 0; i < take; i += 1 {
					dst[out + i] = {kind = .True if (b >> uint(k)) & 1 != 0 else .False, role = .Value}
					k += 1
				}
			}
		}
		out += take
	}
	return pos, true
}

@(private = "file", require_results)
read_len_prefixed_rle :: #force_inline proc "contextless" (src: []u8, pos: ^int) -> (sub: []u8, ok: bool) {
	if len(src) - pos^ < 4 { return nil, false }
	blen := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(src)[pos^:]))))
	pos^ += 4
	if blen > u64(len(src) - pos^) { return nil, false }
	sub = src[pos^:][:int(blen)]
	pos^ += int(blen)
	return sub, true
}

@(private = "file", require_results)
decode_level_v1 :: proc(
	payload: []u8,
	pos: ^int,
	enc: Encoding,
	max_level: u32,
	nv: int,
	dst: []u32,
	at: u64,
) -> tape.Error {
	#partial switch enc {
	case .Rle:
		sub, ok := read_len_prefixed_rle(payload, pos)
		if !ok { return fault_at(at, .Bad_Rle) }
		decode_rle_levels(dst[:nv], sub, max_level, at) or_return
	case .Bit_Packed:
		consumed, ok := bit_packed_decode(dst[:nv], payload[pos^:], bit_width_for_u64(u64(max_level)))
		if !ok { return fault_at(at, .Bad_Rle) }
		pos^ += consumed
		for v in dst[:nv] {
			if v > max_level { return fault_at(at, .Bad_Rle) }
		}
	case:
		return fault_at(at, .Unsupported_Encoding)
	}
	return nil
}

// Decodes all pages of a Column_Chunk into `out_nodes` (and optionally `out_defs`/`out_reps` when non-nil).
// Works for flat and nested columns; `filter` and `dict_out` are flat-only.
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
	out_defs: []u32,
	out_reps: []u32,
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	steps: ^u64,
	scratch: ^Parquet_Page_Scratch,
	allocator: runtime.Allocator,
	saw_date: ^bool = nil,
	filter: ^Page_Filter = nil,
	dict_out: ^Page_Dict_Out = nil,
) -> tape.Error {
	col_preds: []tape.Col_Pred
	row_mask: []bool
	row_mask_active, skip_masked_nodes: bool
	if filter != nil {
		col_preds = filter.preds
		row_mask = filter.row_mask
		row_mask_active = filter.row_mask_active
		skip_masked_nodes = filter.skip_masked_nodes
	}
	out_dict_nodes: ^[]tape.Node
	out_dict_ids: []u32
	out_has_dict: ^bool
	if dict_out != nil {
		out_dict_nodes = dict_out.nodes
		out_dict_ids = dict_out.ids
		out_has_dict = dict_out.has_dict
	}
	if out_has_dict != nil { out_has_dict^ = false }
	if out_dict_nodes != nil { out_dict_nodes^ = nil }
	if !cc.has_meta || len(cc.file_path) > 0 {
		return fault_at(u64(max(cc.file_offset, 0)), .Bad_Page)
	}
	if expected_values < 0 || (out_nodes != nil && len(out_nodes) < expected_values) {
		return fault_at(0, .Bad_Data)
	}
	if (len(col_preds) > 0 || row_mask_active) && (row_mask == nil || len(row_mask) < expected_values) {
		return fault_at(0, .Bad_Data)
	}
	if out_dict_ids != nil && len(out_dict_ids) < expected_values {
		return fault_at(0, .Bad_Data)
	}
	if expected_values == 0 {
		return nil
	}
	cm := &cc.meta_data
	start_off := cm.data_page_offset
	if cm.has_dictionary_page {
		if cm.dictionary_page_offset < 4 {
			return fault_at(u64(max(cm.dictionary_page_offset, 0)), .Bad_Page)
		}
		if cm.dictionary_page_offset < start_off {
			start_off = cm.dictionary_page_offset
		}
	}
	if start_off < 4 || start_off > i64(len(src)) {
		return fault_at(u64(max(start_off, 0)), .Bad_Page)
	}
	if cm.total_compressed_size < 0 || cm.total_compressed_size > i64(len(src)) - start_off {
		return fault_at(u64(start_off), .Bad_Page)
	}

	decomp_buf := &scratch.decomp_buf
	def_buf := &scratch.def_buf
	rep_buf := &scratch.rep_buf
	idx_buf := &scratch.idx_buf
	i64_buf := &scratch.i64_buf
	tmp_buf := &scratch.tmp_buf
	zdec := &scratch.zdec

	pos := int(start_off)
	chunk_end := int(start_off + cm.total_compressed_size)
	dict_nodes := &scratch.dict_nodes
	clear(dict_nodes)
	dict_pass := &scratch.dict_pass
	clear(dict_pass)
	pass_scratch := &scratch.pass_scratch
	clear(pass_scratch)
	pred_page_nodes := &scratch.pred_page_nodes

	null_passes := true
	if len(col_preds) > 0 {
		null_node := tape.Node{kind = .Null, role = .Value}
		for pred in col_preds {
			if !tape.col_cell_matches_pred(nil, null_node, pred, tape.binary_number_value) {
				null_passes = false
				break
			}
		}
	}
	dict_pages_seen := 0
	dict_count := 0
	dict_slab_end := len(slab^)
	validate_only := out_nodes == nil && out_dict_nodes == nil && len(col_preds) == 0
	chunk_all_dict := max_rep == 0 && out_dict_nodes != nil && out_dict_ids != nil && out_has_dict != nil

	is_utf8 := schema_element_is_utf8(se)
	num_sp := num_spelling_for(se)
	track_date := saw_date != nil && is_dated_col(se)
	max_decomp := tape.effective_decomp_limit(budget)
	vals_decoded := 0

	for vals_decoded < expected_values && pos < chunk_end {
		if budget.steps > 0 && steps^ >= budget.steps {
			return tape.Exceeded{at = u64(pos), kind = .Steps}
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
		if ph.has_crc && hash.crc32(page_raw) != u32(ph.crc) {
			return fault_at(page_at, .Bad_Page)
		}

		switch ph.type {
		case .Index_Page:
			tape.step_charge(steps, budget.steps, 1, page_at) or_return
			continue

		case .Dictionary_Page:
			if !ph.has_dict || ph.dict.num_values < 0 {
				return fault_at(page_at, .Bad_Page)
			}
			if ph.dict.encoding != .Plain && ph.dict.encoding != .Plain_Dictionary {
				return fault_at(page_at, .Unsupported_Encoding)
			}
			dnv := int(ph.dict.num_values)
			tape.step_charge(steps, budget.steps, u64(max(dnv, 1)), page_at) or_return
			min_b := min_bytes_per_plain_dict_entry(se)
			if min_b > 0 {
				if u64(dnv) > u64(usize) / u64(min_b) {
					return fault_at(page_at, .Bad_Page)
				}
			} else if u64(dnv) > u64(usize) * 8 {
				return fault_at(page_at, .Bad_Page)
			}
			payload := decompress_page(decomp_buf, cm.codec, page_raw, usize, max_decomp, page_at, allocator, zdec) or_return
			dict_count = dnv
			if validate_only {
				if handled, verr := validate_plain_values(payload, se, is_utf8, dnv, lax_utf8, page_at); handled {
					if verr != nil { return verr }
					dict_pages_seen += 1
					continue
				}
			}
			// Enforce memory budget whenever `dict_nodes` is actually allocated (including logical-type fallback in `validate_only`).
			rem := min(max_decomp, remaining_budget(budget, u64(len(slab^))))
			if (len(col_preds) > 0 && u64(dnv) > rem / (size_of(tape.Node) + 1)) ||
			   (len(col_preds) == 0 && u64(dnv) > rem / size_of(tape.Node)) {
				return tape.Exceeded{at = page_at, kind = .Memory}
			}
			clear(dict_nodes)
			if rerr := resize(dict_nodes, dnv); rerr != nil { return rerr }
			decode_plain(false, payload, se, is_utf8, num_sp, 0, nil, dnv, dict_nodes[:], slab, lax_utf8, tolerated, budget, page_at) or_return
			dict_slab_end = len(slab^)
			dict_pages_seen += 1
			if dict_pages_seen > 1 || vals_decoded > 0 {
				chunk_all_dict = false
			}
			if len(col_preds) > 0 {
				if dperr := resize(dict_pass, dnv); dperr != nil { return dperr }
				#no_bounds_check for di in 0 ..< dnv {
					pass := true
					dn := dict_nodes[di]
					for pred in col_preds {
						if !tape.col_cell_matches_pred(slab[:], dn, pred, tape.binary_number_value) {
							pass = false
							break
						}
					}
					dict_pass[di] = pass
				}
			}

		case .Data_Page, .Data_Page_V2:
			if validate_only {
				resize(slab, dict_slab_end)
			}
			is_v1 := ph.type == .Data_Page
			nv: int
			if is_v1 {
				if !ph.has_data_v1 { return fault_at(page_at, .Bad_Page) }
				nv = int(ph.data_v1.num_values)
			} else {
				if !ph.has_data_v2 { return fault_at(page_at, .Bad_Page) }
				nv = int(ph.data_v2.num_values)
			}
			if nv < 0 || nv > expected_values - vals_decoded {
				return fault_at(page_at, .Bad_Page)
			}
			tape.step_charge(steps, budget.steps, u64(max(nv, 1)), page_at) or_return
			if nv == 0 { continue }

			non_nulls: int
			vals_payload: []u8
			enc: Encoding
			page_defs: []u32
			if is_v1 {
				payload := decompress_page(decomp_buf, cm.codec, page_raw, usize, max_decomp, page_at, allocator, zdec) or_return
				p := 0
				if max_rep > 0 {
					if rerr := non_zero_resize(rep_buf, nv); rerr != nil { return rerr }
					decode_level_v1(payload, &p, ph.data_v1.repetition_level_encoding, max_rep, nv, rep_buf[:nv], page_at) or_return
					if out_reps != nil { copy(out_reps[vals_decoded:][:nv], rep_buf[:nv]) }
				}
				non_nulls = nv
				if max_def > 0 {
					def_dst := out_defs[vals_decoded:][:nv] if out_defs != nil else nil
					if ph.data_v1.definition_level_encoding == .Rle {
						sub, ok := read_len_prefixed_rle(payload, &p)
						if !ok { return fault_at(page_at, .Bad_Rle) }
						if matched, nn := decode_def_rle_shortcut(sub, max_def, nv, def_dst, page_at) or_return; matched {
							non_nulls = nn
						} else {
							if rerr := non_zero_resize(def_buf, nv); rerr != nil { return rerr }
							decode_rle_levels(def_buf[:nv], sub, max_def, page_at) or_return
							if def_dst != nil { copy(def_dst, def_buf[:nv]) }
							non_nulls = 0
							for d in def_buf[:nv] {
								if d == max_def { non_nulls += 1 }
							}
							page_defs = def_buf[:nv]
						}
					} else {
						if rerr := non_zero_resize(def_buf, nv); rerr != nil { return rerr }
						decode_level_v1(payload, &p, ph.data_v1.definition_level_encoding, max_def, nv, def_buf[:nv], page_at) or_return
						if def_dst != nil { copy(def_dst, def_buf[:nv]) }
						non_nulls = 0
						for d in def_buf[:nv] {
							if d == max_def { non_nulls += 1 }
						}
						page_defs = def_buf[:nv]
					}
				}
				vals_payload = payload[p:]
				enc = ph.data_v1.encoding
			} else {
				rep_len := int(ph.data_v2.repetition_levels_byte_length)
				def_len := int(ph.data_v2.definition_levels_byte_length)
				if rep_len < 0 || def_len < 0 || rep_len > len(page_raw) || def_len > len(page_raw) - rep_len {
					return fault_at(page_at, .Bad_Page)
				}
				if (max_rep == 0 && rep_len != 0) || (max_def == 0 && def_len != 0) {
					return fault_at(page_at, .Bad_Page)
				}
				if max_rep > 0 {
					if rerr := non_zero_resize(rep_buf, nv); rerr != nil { return rerr }
					decode_rle_levels(rep_buf[:nv], page_raw[:rep_len], max_rep, page_at) or_return
					if out_reps != nil { copy(out_reps[vals_decoded:][:nv], rep_buf[:nv]) }
				}
				non_nulls = nv
				if max_def > 0 {
					def_dst := out_defs[vals_decoded:][:nv] if out_defs != nil else nil
					if matched, nn := decode_def_rle_shortcut(page_raw[rep_len:][:def_len], max_def, nv, def_dst, page_at) or_return; matched {
						non_nulls = nn
					} else {
						if rerr := non_zero_resize(def_buf, nv); rerr != nil { return rerr }
						decode_rle_levels(def_buf[:nv], page_raw[rep_len:][:def_len], max_def, page_at) or_return
						non_nulls = 0
						for d in def_buf[:nv] {
							if d == max_def { non_nulls += 1 }
						}
						if def_dst != nil { copy(def_dst, def_buf[:nv]) }
						page_defs = def_buf[:nv]
					}
				}
				if ph.data_v2.num_nulls < 0 || int(ph.data_v2.num_nulls) != nv - non_nulls {
					return fault_at(page_at, .Bad_Page)
				}
				if ph.data_v2.num_rows < 0 || (max_rep == 0 && int(ph.data_v2.num_rows) != nv) {
					return fault_at(page_at, .Bad_Page)
				}
				vals_raw := page_raw[rep_len + def_len:]
				vals_uncomp := usize - rep_len - def_len
				if vals_uncomp < 0 { return fault_at(page_at, .Bad_Page) }
				codec := cm.codec if ph.data_v2.is_compressed else .Uncompressed
				vals_payload = decompress_page(decomp_buf, codec, vals_raw, vals_uncomp, max_decomp, page_at, allocator, zdec) or_return
				enc = ph.data_v2.encoding
			}
			if enc != .Rle_Dictionary && enc != .Plain_Dictionary {
				chunk_all_dict = false
			}
			page_nodes: []tape.Node
			if out_nodes != nil { page_nodes = out_nodes[vals_decoded:][:nv] }
			page_mask: []bool
			if len(col_preds) > 0 || (row_mask != nil && row_mask_active) { page_mask = row_mask[vals_decoded:][:nv] }
			page_dict_ids: []u32
			if chunk_all_dict && dict_pages_seen == 1 { page_dict_ids = out_dict_ids[vals_decoded:][:nv] }
			decode_data_page_values(
				vals_payload,
				enc,
				se,
				is_utf8,
				num_sp,
				max_def if page_defs != nil else 0,
				page_defs,
				nv,
				non_nulls,
				dict_nodes[:],
				dict_count,
				page_nodes,
				slab,
				idx_buf,
				i64_buf,
				tmp_buf,
				lax_utf8,
				tolerated,
				budget,
				page_at,
				is_v1,
				validate_only,
				allocator,
				col_preds,
				dict_pass[:],
				null_passes,
				page_mask,
				row_mask_active,
				skip_masked_nodes,
				page_dict_ids,
				pass_scratch,
				pred_page_nodes,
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
	if chunk_all_dict && dict_pages_seen == 1 && out_dict_nodes != nil && out_has_dict != nil {
		orig_alloc := dict_nodes.allocator
		out_dict_nodes^ = dict_nodes[:]
		dict_nodes^ = {}
		dict_nodes.allocator = orig_alloc
		out_has_dict^ = true
	}
	return nil
}

@(private = "file", require_results)
validate_empty_enc :: proc "contextless" (enc: Encoding, se: ^Schema_Element, vals_bytes: []u8, at: u64) -> tape.Error {
	#partial switch enc {
	case .Plain, .Rle_Dictionary, .Plain_Dictionary:
		return nil
	case .Rle, .Bit_Packed:
		if se.phys_type != .Boolean { return fault_at(at, .Unsupported_Encoding) }
		return nil
	case .Delta_Binary_Packed:
		if se.phys_type != .Int32 && se.phys_type != .Int64 { return fault_at(at, .Unsupported_Encoding) }
		return nil
	case .Delta_Length_Byte_Array:
		if se.phys_type != .Byte_Array { return fault_at(at, .Unsupported_Encoding) }
		return nil
	case .Delta_Byte_Array, .Byte_Stream_Split:
		return validate_empty_v2_page(enc, se, vals_bytes, at)
	}
	return fault_at(at, .Unsupported_Encoding)
}

// Direct typed/SIMD numeric predicate evaluation over PLAIN raw bytes without materializing `tape.Node`s or growing `slab`.
// Returns `handled = false` if any predicate has a mismatched/unsupported type or schema requires logical formatting.
@(private = "file", require_results)
try_eval_plain_num_preds :: proc "contextless" (
	vals_bytes: []u8,
	se: ^Schema_Element,
	max_def: u32,
	defs: []u32,
	nv, non_nulls: int,
	col_preds: []tape.Col_Pred,
	null_passes: bool,
	page_mask: []bool,
	row_mask_active: bool,
) -> (handled: bool, bad_data: bool) #no_bounds_check {
	if se.logical.kind == .Null || needs_logical_int_format(se) {
		return false, false
	}
	kind := se.phys_type
	if kind != .Int32 && kind != .Int64 && kind != .Float && kind != .Double {
		return false, false
	}
	sz := 4 if (kind == .Int32 || kind == .Float) else 8
	if u64(non_nulls) > u64(len(vals_bytes)) / u64(sz) {
		return true, true
	}
	is_unsigned := (kind == .Int32 || kind == .Int64) && is_unsigned_column(se)
	// Verify every predicate matches the physical numeric domain (avoid mixed-type fallback complexity).
	for p in col_preds {
		if p.op == .Is_Null || p.op == .Is_Not_Null { continue }
		switch kind {
		case .Int32, .Int64:
			if is_unsigned {
				if _, ok := p.value.(u64); !ok { return false, false }
			} else {
				if _, ok := p.value.(i64); !ok { return false, false }
			}
		case .Float, .Double:
			if _, ok := p.value.(f64); !ok { return false, false }
		case .Boolean, .Int96, .Byte_Array, .Fixed_Len_Byte_Array:
			return false, false
		}
	}

	cmp_ord :: #force_inline proc "contextless" (a, b: $T, op: tape.Col_Op) -> bool {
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

	matches_cell :: #force_inline proc "contextless" (
		src_p: [^]u8, vi: int, kind: Physical_Type, is_unsigned: bool, preds: []tape.Col_Pred,
	) -> bool #no_bounds_check {
		for p in preds {
			if p.op == .Is_Null { return false }
			if p.op == .Is_Not_Null { continue }
			switch kind {
			case .Int32:
				if is_unsigned {
					v := u64(u32(intrinsics.unaligned_load((^u32le)(src_p[vi * 4:]))))
					if !cmp_ord(v, p.value.(u64), p.op) { return false }
				} else {
					v := i64(i32(intrinsics.unaligned_load((^i32le)(src_p[vi * 4:]))))
					if !cmp_ord(v, p.value.(i64), p.op) { return false }
				}
			case .Int64:
				if is_unsigned {
					v := u64(intrinsics.unaligned_load((^u64le)(src_p[vi * 8:])))
					if !cmp_ord(v, p.value.(u64), p.op) { return false }
				} else {
					v := i64(intrinsics.unaligned_load((^i64le)(src_p[vi * 8:])))
					if !cmp_ord(v, p.value.(i64), p.op) { return false }
				}
			case .Float:
				v := f64(f32(intrinsics.unaligned_load((^f32le)(src_p[vi * 4:]))))
				if !cmp_ord(v, p.value.(f64), p.op) { return false }
			case .Double:
				v := f64(intrinsics.unaligned_load((^f64le)(src_p[vi * 8:])))
				if !cmp_ord(v, p.value.(f64), p.op) { return false }
			case .Boolean, .Int96, .Byte_Array, .Fixed_Len_Byte_Array:
				return false
			}
		}
		return true
	}

	src_p := raw_data(vals_bytes)
	has_def := max_def > 0 && non_nulls < nv
	// SIMD fast path for single non-null numeric predicate.
	when !kernel.NO_SIMD {
		eval_simd_pred :: #force_inline proc "contextless" (
			$V: typeid, $ELEM: typeid, $N: int,
			src_p: [^]u8, nv: int, op: tape.Col_Op, rhs_scalar: ELEM,
			page_mask: []bool, row_mask_active: bool,
		) -> int #no_bounds_check {
			store_mask :: #force_inline proc "contextless" (m: $M, dst: []bool, active: bool) #no_bounds_check {
				#unroll for k in 0 ..< N {
					bk := simd.extract(m, k) != 0
					dst[k] = (dst[k] && bk) if active else bk
				}
			}
			rhs := V(rhs_scalar)
			i := 0
			#partial switch op {
			case .Eq: for ; i + N <= nv; i += N { store_mask(simd.lanes_eq(intrinsics.unaligned_load((^V)(src_p[i * size_of(ELEM):])), rhs), page_mask[i:], row_mask_active) }
			case .Ne: for ; i + N <= nv; i += N { store_mask(simd.lanes_ne(intrinsics.unaligned_load((^V)(src_p[i * size_of(ELEM):])), rhs), page_mask[i:], row_mask_active) }
			case .Lt: for ; i + N <= nv; i += N { store_mask(simd.lanes_lt(intrinsics.unaligned_load((^V)(src_p[i * size_of(ELEM):])), rhs), page_mask[i:], row_mask_active) }
			case .Le: for ; i + N <= nv; i += N { store_mask(simd.lanes_le(intrinsics.unaligned_load((^V)(src_p[i * size_of(ELEM):])), rhs), page_mask[i:], row_mask_active) }
			case .Gt: for ; i + N <= nv; i += N { store_mask(simd.lanes_gt(intrinsics.unaligned_load((^V)(src_p[i * size_of(ELEM):])), rhs), page_mask[i:], row_mask_active) }
			case .Ge: for ; i + N <= nv; i += N { store_mask(simd.lanes_ge(intrinsics.unaligned_load((^V)(src_p[i * size_of(ELEM):])), rhs), page_mask[i:], row_mask_active) }
			}
			return i
		}
		if !has_def && len(col_preds) == 1 && col_preds[0].op != .Is_Null && col_preds[0].op != .Is_Not_Null {
			p := col_preds[0]
			tail := -1
			if kind == .Int64 && !is_unsigned {
				tail = eval_simd_pred(#simd[2]i64, i64, 2, src_p, nv, p.op, p.value.(i64), page_mask, row_mask_active)
			} else if kind == .Int32 && !is_unsigned {
				pv := p.value.(i64)
				if pv >= i64(min(i32)) && pv <= i64(max(i32)) {
					tail = eval_simd_pred(#simd[4]i32, i32, 4, src_p, nv, p.op, i32(pv), page_mask, row_mask_active)
				}
			} else if kind == .Double {
				tail = eval_simd_pred(#simd[2]f64, f64, 2, src_p, nv, p.op, p.value.(f64), page_mask, row_mask_active)
			}
			if tail >= 0 {
				for i := tail; i < nv; i += 1 {
					ok := matches_cell(src_p, i, kind, is_unsigned, col_preds)
					page_mask[i] = (page_mask[i] && ok) if row_mask_active else ok
				}
				return true, false
			}
		}
	}

	if !has_def {
		if !row_mask_active {
			for i in 0 ..< nv {
				page_mask[i] = matches_cell(src_p, i, kind, is_unsigned, col_preds)
			}
		} else {
			for i in 0 ..< nv {
				if page_mask[i] && !matches_cell(src_p, i, kind, is_unsigned, col_preds) {
					page_mask[i] = false
				}
			}
		}
	} else {
		vi := 0
		for i in 0 ..< nv {
			if defs[i] < max_def {
				page_mask[i] = (page_mask[i] && null_passes) if row_mask_active else null_passes
			} else {
				ok := matches_cell(src_p, vi, kind, is_unsigned, col_preds)
				vi += 1
				page_mask[i] = (page_mask[i] && ok) if row_mask_active else ok
			}
		}
	}
	return true, false
}

// Emits PLAIN Int32/Int64/Float/Double nodes for masked rows only (`skip_masked_nodes = true`),
// appending only matching non-null bytes to `slab`.
@(private = "file", require_results)
emit_plain_num_masked :: proc(
	vals_bytes: []u8,
	se: ^Schema_Element,
	num_sp: u16,
	max_def: u32,
	defs: []u32,
	nv, non_nulls: int,
	page_mask: []bool,
	dst: []tape.Node,
	slab: ^[dynamic]u8,
	budget: tape.Budget,
	at: u64,
) -> (handled: bool, err: tape.Error) #no_bounds_check {
	if se.logical.kind == .Null || needs_logical_int_format(se) {
		return false, nil
	}
	kind := se.phys_type
	if kind != .Int32 && kind != .Int64 && kind != .Float && kind != .Double {
		return false, nil
	}
	sz := 4 if (kind == .Int32 || kind == .Float) else 8
	if u64(non_nulls) > u64(len(vals_bytes)) / u64(sz) {
		return true, fault_at(at, .Bad_Data)
	}
	has_def := max_def > 0 && non_nulls < nv
	pass_nn := 0
	if !has_def {
		for i in 0 ..< nv {
			if page_mask[i] { pass_nn += 1 }
		}
	} else {
		for i in 0 ..< nv {
			if page_mask[i] && defs[i] == max_def { pass_nn += 1 }
		}
	}
	if pass_nn == non_nulls {
		return false, nil
	}
	need_bytes := u64(pass_nn) * u64(sz)
	if need_bytes > remaining_budget(budget, u64(len(slab^))) {
		return true, tape.Exceeded{at = at, kind = .Memory}
	}
	base_w := len(slab^)
	if pass_nn > 0 {
		ensure_reserve(slab, int(need_bytes), budget.memory) or_return
		non_zero_resize(slab, base_w + int(need_bytes)) or_return
		dst_p := raw_data(slab^)[base_w:]
		src_p := raw_data(vals_bytes)
		w := 0
		vi := 0
		for i in 0 ..< nv {
			if has_def && defs[i] < max_def {
				if page_mask[i] { dst[i] = {kind = .Null, role = .Value} }
				continue
			}
			if page_mask[i] {
				if sz == 4 {
					intrinsics.unaligned_store((^u32)(dst_p[w:]), intrinsics.unaligned_load((^u32)(src_p[vi * 4:])))
				} else {
					intrinsics.unaligned_store((^u64)(dst_p[w:]), intrinsics.unaligned_load((^u64)(src_p[vi * 8:])))
				}
				dst[i] = {lo = u64(base_w + w), n = u32(sz), kind = .Number, role = .Value, spelling = num_sp}
				w += sz
			}
			vi += 1
		}
	} else if has_def {
		for i in 0 ..< nv {
			if page_mask[i] && defs[i] < max_def { dst[i] = {kind = .Null, role = .Value} }
		}
	}
	return true, nil
}

@(private = "file", require_results)
validate_non_dict_zero_copy :: #force_inline proc(
	vals_bytes: []u8,
	enc: Encoding,
	se: ^Schema_Element,
	is_utf8: bool,
	non_nulls: int,
	i64_buf: ^[dynamic]i64,
	slab: ^[dynamic]u8,
	lax_utf8: bool,
	budget: tape.Budget,
	at: u64,
	v1_rle_len_prefix: bool,
) -> (handled: bool, err: tape.Error) {
	#partial switch enc {
	case .Plain:
		return validate_plain_values(vals_bytes, se, is_utf8, non_nulls, lax_utf8, at)
	case .Rle, .Bit_Packed:
		if se.phys_type != .Boolean { return true, fault_at(at, .Unsupported_Encoding) }
		if enc == .Bit_Packed {
			if u64(non_nulls) > max(u64) - 7 || (u64(non_nulls) + 7) >> 3 > u64(len(vals_bytes)) {
				return true, fault_at(at, .Bad_Rle)
			}
			return true, nil
		}
		if v1_rle_len_prefix {
			p := 0
			sub, ok := read_len_prefixed_rle(vals_bytes, &p)
			if !ok || p != len(vals_bytes) { return true, fault_at(at, .Bad_Rle) }
			if c, rok := rle_validate_bool(non_nulls, sub); !rok || c != len(sub) { return true, fault_at(at, .Bad_Rle) }
		} else if c, ok := rle_validate_bool(non_nulls, vals_bytes); !ok || c != len(vals_bytes) {
			p := 0
			sub, sub_ok := read_len_prefixed_rle(vals_bytes, &p)
			if !sub_ok || p != len(vals_bytes) { return true, fault_at(at, .Bad_Rle) }
			if c2, rok := rle_validate_bool(non_nulls, sub); !rok || c2 != len(sub) { return true, fault_at(at, .Bad_Rle) }
		}
		return true, nil
	case .Delta_Binary_Packed:
		if se.phys_type != .Int32 && se.phys_type != .Int64 { return true, fault_at(at, .Unsupported_Encoding) }
		if needs_logical_int_format(se) { return false, nil }
		is_32 := se.phys_type == .Int32
		sz := u64(4) if is_32 else u64(8)
		if u64(non_nulls) > min(tape.effective_decomp_limit(budget), remaining_budget(budget, u64(len(slab^)))) / sz {
			return true, tape.Exceeded{at = at, kind = .Memory}
		}
		if c, ok := delta_binary_packed_validate(non_nulls, vals_bytes, is_32); !ok || c != len(vals_bytes) {
			return true, fault_at(at, .Bad_Data)
		}
		return true, nil
	case .Delta_Length_Byte_Array:
		if se.phys_type != .Byte_Array { return true, fault_at(at, .Unsupported_Encoding) }
		if is_decimal_col(se) { return false, nil }
		if u64(non_nulls) > min(tape.effective_decomp_limit(budget), remaining_budget(budget, u64(len(slab^)))) / size_of(i64) {
			return true, tape.Exceeded{at = at, kind = .Memory}
		}
		if rerr := non_zero_resize(i64_buf, non_nulls); rerr != nil { return true, rerr }
		lens := i64_buf[:non_nulls]
		pos, ok := delta_binary_packed_decode(lens, vals_bytes, true)
		if !ok { return true, fault_at(at, .Bad_Data) }
		check_utf8 := is_utf8 && !lax_utf8 && se.logical.kind != .Null
		#no_bounds_check for vi in 0 ..< non_nulls {
			blen := lens[vi]
			if blen < 0 || u64(blen) > u64(len(vals_bytes) - pos) { return true, fault_at(at, .Bad_Data) }
			if check_utf8 && blen > 0 && !kernel.utf8_valid(vals_bytes[pos:][:int(blen)]) {
				return true, fault_at(at, .Invalid_Utf8)
			}
			pos += int(blen)
		}
		if pos != len(vals_bytes) { return true, fault_at(at, .Bad_Data) }
		return true, nil
	case .Byte_Stream_Split:
		w, werr := bss_elem_width(se, at)
		if werr != nil { return true, werr }
		if u64(non_nulls) > u64(len(vals_bytes)) / u64(w) || u64(non_nulls) * u64(w) != u64(len(vals_bytes)) {
			return true, fault_at(at, .Bad_Data)
		}
		need := u64(non_nulls) * u64(w)
		if need > tape.effective_decomp_limit(budget) || need > remaining_budget(budget, u64(len(slab^))) {
			return true, tape.Exceeded{at = at, kind = .Memory}
		}
		if needs_logical_int_format(se) || (se.phys_type == .Fixed_Len_Byte_Array && is_decimal_col(se)) {
			return false, nil
		}
		return true, nil
	}
	return false, nil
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
	dict_count: int,
	dst_in: []tape.Node,
	slab: ^[dynamic]u8,
	idx_buf: ^[dynamic]u32,
	i64_buf: ^[dynamic]i64,
	tmp_buf: ^[dynamic]u8,
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	at: u64,
	v1_rle_len_prefix: bool,
	validate_only: bool,
	allocator: runtime.Allocator,
	col_preds: []tape.Col_Pred,
	dict_pass: []bool,
	null_passes: bool,
	page_mask: []bool,
	row_mask_active: bool,
	skip_masked_nodes: bool,
	page_dict_ids: []u32,
	pass_scratch: ^[dynamic]bool,
	pred_page_nodes: ^[dynamic]tape.Node,
) -> tape.Error {
	has_def := max_def > 0
	if non_nulls == 0 {
		validate_empty_enc(enc, se, vals_bytes, at) or_return
		if page_mask != nil && len(col_preds) > 0 {
			if !row_mask_active {
				for i in 0 ..< nv { page_mask[i] = null_passes }
			} else if !null_passes {
				for i in 0 ..< nv { page_mask[i] = false }
			}
		}
		if page_dict_ids != nil {
			for i in 0 ..< nv { page_dict_ids[i] = tape.DICT_NULL_ID }
		}
		if dst_in != nil {
			if len(col_preds) > 0 && skip_masked_nodes && page_mask != nil && !null_passes {
				// all masked out
			} else if skip_masked_nodes && page_mask != nil && row_mask_active {
				#no_bounds_check for i in 0 ..< nv {
					if page_mask[i] { dst_in[i] = {kind = .Null, role = .Value} }
				}
			} else {
				#no_bounds_check for i in 0 ..< nv {
					dst_in[i] = {kind = .Null, role = .Value}
				}
			}
		}
		return nil
	}

	if enc == .Rle_Dictionary || enc == .Plain_Dictionary {
		if len(vals_bytes) < 1 || dict_count == 0 {
			return fault_at(at, .Bad_Rle)
		}
		bw := vals_bytes[0]
		if validate_only {
			consumed, bad_rle, bad_dict := rle_dict_stream(true, nil, nil, u32(dict_count), non_nulls, vals_bytes[1:], bw)
			if bad_rle { return fault_at(at, .Bad_Rle) }
			if bad_dict { return fault_at(at, .Bad_Data) }
			if consumed != len(vals_bytes) - 1 { return fault_at(at, .Bad_Rle) }
			return nil
		}
		if len(dict_nodes) == 0 {
			return fault_at(at, .Bad_Rle)
		}
		if page_mask != nil && len(col_preds) > 0 {
			if len(dict_pass) != len(dict_nodes) {
				return fault_at(at, .Bad_Rle)
			}
			if !has_def || non_nulls == nv {
				out_ids: []u32 = nil
				if page_dict_ids != nil {
					out_ids = page_dict_ids[:nv]
				} else if dst_in != nil {
					if rerr := non_zero_resize(idx_buf, nv); rerr != nil { return rerr }
					out_ids = idx_buf[:nv]
				}
				consumed, bad_rle, bad_dict := rle_filter_dict_stream(nv, vals_bytes[1:], bw, dict_pass, page_mask, row_mask_active, out_ids)
				if bad_rle { return fault_at(at, .Bad_Rle) }
				if bad_dict { return fault_at(at, .Bad_Data) }
				if consumed != len(vals_bytes) - 1 { return fault_at(at, .Bad_Rle) }
				if dst_in != nil {
					if skip_masked_nodes {
						#no_bounds_check for i in 0 ..< nv {
							if page_mask[i] { dst_in[i] = dict_nodes[out_ids[i]] }
						}
					} else {
						#no_bounds_check for i in 0 ..< nv {
							dst_in[i] = dict_nodes[out_ids[i]]
						}
					}
				}
				return nil
			}
			need_ids := (dst_in != nil) || (page_dict_ids != nil)
			ids_src: []u32 = nil
			if need_ids {
				if rerr := non_zero_resize(idx_buf, non_nulls); rerr != nil { return rerr }
				ids_src = idx_buf[:non_nulls]
			}
			if perr := non_zero_resize(pass_scratch, non_nulls); perr != nil { return perr }
			consumed, bad_rle, bad_dict := rle_filter_dict_stream(non_nulls, vals_bytes[1:], bw, dict_pass, pass_scratch[:non_nulls], false, ids_src)
			if bad_rle { return fault_at(at, .Bad_Rle) }
			if bad_dict { return fault_at(at, .Bad_Data) }
			if consumed != len(vals_bytes) - 1 { return fault_at(at, .Bad_Rle) }
			vi := 0
			#no_bounds_check for i in 0 ..< nv {
				if defs[i] < max_def {
					m := null_passes
					if row_mask_active { m = page_mask[i] && m }
					page_mask[i] = m
					if page_dict_ids != nil { page_dict_ids[i] = tape.DICT_NULL_ID }
					if dst_in != nil && (!skip_masked_nodes || m) {
						dst_in[i] = {kind = .Null, role = .Value}
					}
				} else {
					m := pass_scratch[vi]
					if row_mask_active { m = page_mask[i] && m }
					page_mask[i] = m
					if page_dict_ids != nil || (dst_in != nil && (!skip_masked_nodes || m)) {
						di := ids_src[vi]
						if page_dict_ids != nil { page_dict_ids[i] = di }
						if dst_in != nil && (!skip_masked_nodes || m) {
							dst_in[i] = dict_nodes[di]
						}
					}
					vi += 1
				}
			}
			return nil
		}

		if page_dict_ids == nil && dst_in != nil && (!has_def || non_nulls == nv) {
			consumed, bad_rle, bad_dict := rle_dict_stream(false, dst_in[:nv], dict_nodes, u32(len(dict_nodes)), nv, vals_bytes[1:], bw)
			if bad_rle { return fault_at(at, .Bad_Rle) }
			if bad_dict { return fault_at(at, .Bad_Data) }
			if consumed != len(vals_bytes) - 1 { return fault_at(at, .Bad_Rle) }
			return nil
		}
		if page_dict_ids != nil && (!has_def || non_nulls == nv) {
			if consumed, ok := rle_decode_consumed(page_dict_ids[:nv], vals_bytes[1:], bw); !ok || consumed != len(vals_bytes) - 1 {
				return fault_at(at, .Bad_Rle)
			}
			d_len := u32(len(dict_nodes))
			masked_dst := dst_in != nil && page_mask != nil && skip_masked_nodes && row_mask_active
			#no_bounds_check for i in 0 ..< nv {
				di := page_dict_ids[i]
				if di >= d_len { return fault_at(at, .Bad_Data) }
				if dst_in != nil && (!masked_dst || page_mask[i]) { dst_in[i] = dict_nodes[di] }
			}
			return nil
		}
		if rerr := non_zero_resize(idx_buf, non_nulls); rerr != nil { return rerr }
		if consumed, ok := rle_decode_consumed(idx_buf[:non_nulls], vals_bytes[1:], bw); !ok || consumed != len(vals_bytes) - 1 {
			return fault_at(at, .Bad_Rle)
		}
		d_len := u32(len(dict_nodes))
		masked_dst := dst_in != nil && page_mask != nil && skip_masked_nodes && row_mask_active
		vi := 0
		#no_bounds_check for i in 0 ..< nv {
			if has_def && defs[i] < max_def {
				if page_dict_ids != nil { page_dict_ids[i] = tape.DICT_NULL_ID }
				if dst_in != nil && (!masked_dst || page_mask[i]) { dst_in[i] = {kind = .Null, role = .Value} }
			} else {
				di := idx_buf[vi]
				vi += 1
				if di >= d_len { return fault_at(at, .Bad_Data) }
				if page_dict_ids != nil { page_dict_ids[i] = di }
				if dst_in != nil && (!masked_dst || page_mask[i]) { dst_in[i] = dict_nodes[di] }
			}
		}
		return nil
	}

	if validate_only {
		if handled, verr := validate_non_dict_zero_copy(vals_bytes, enc, se, is_utf8, non_nulls, i64_buf, slab, lax_utf8, budget, at, v1_rle_len_prefix); handled {
			return verr
		}
	}

	// Direct typed/SIMD numeric predicate evaluation for both unprojected and projected PLAIN columns.
	if page_mask != nil && len(col_preds) > 0 && enc == .Plain {
		if handled, bad := try_eval_plain_num_preds(vals_bytes, se, max_def, defs, nv, non_nulls, col_preds, null_passes, page_mask, row_mask_active); handled {
			if bad { return fault_at(at, .Bad_Data) }
			if dst_in == nil {
				return nil
			}
			if skip_masked_nodes {
				if mh, merr := emit_plain_num_masked(vals_bytes, se, num_sp, max_def, defs, nv, non_nulls, page_mask, dst_in, slab, budget, at); mh {
					return merr
				}
			}
			return decode_non_dict_page_values(
				vals_bytes, enc, se, is_utf8, num_sp, max_def, defs, nv, non_nulls,
				dst_in, slab, idx_buf, i64_buf, tmp_buf, lax_utf8, tolerated, budget, at, v1_rle_len_prefix, allocator,
			)
		}
	} else if dst_in != nil && page_mask != nil && skip_masked_nodes && row_mask_active && enc == .Plain {
		if mh, merr := emit_plain_num_masked(vals_bytes, se, num_sp, max_def, defs, nv, non_nulls, page_mask, dst_in, slab, budget, at); mh {
			return merr
		}
	}

	dst := dst_in
	if dst == nil {
		if u64(nv) > tape.effective_decomp_limit(budget) / size_of(tape.Node) {
			return tape.Exceeded{at = at, kind = .Memory}
		}
		if nerr := non_zero_resize(pred_page_nodes, nv); nerr != nil { return nerr }
		dst = pred_page_nodes[:nv]
	}
	decode_non_dict_page_values(
		vals_bytes, enc, se, is_utf8, num_sp, max_def, defs, nv, non_nulls,
		dst, slab, idx_buf, i64_buf, tmp_buf, lax_utf8, tolerated, budget, at, v1_rle_len_prefix, allocator,
	) or_return
	if page_mask != nil && len(col_preds) > 0 {
		if !row_mask_active {
			#no_bounds_check for i in 0 ..< nv {
				m := true
				for pred in col_preds {
					if !tape.col_cell_matches_pred(slab[:], dst[i], pred, tape.binary_number_value) {
						m = false
						break
					}
				}
				page_mask[i] = m
			}
		} else {
			#no_bounds_check for i in 0 ..< nv {
				if !page_mask[i] { continue }
				for pred in col_preds {
					if !tape.col_cell_matches_pred(slab[:], dst[i], pred, tape.binary_number_value) {
						page_mask[i] = false
						break
					}
				}
			}
		}
	}
	return nil
}

@(private = "file", require_results)
decode_non_dict_page_values :: proc(
	vals_bytes: []u8,
	enc: Encoding,
	se: ^Schema_Element,
	is_utf8: bool,
	num_sp: u16,
	max_def: u32,
	defs: []u32,
	nv, non_nulls: int,
	dst: []tape.Node,
	slab: ^[dynamic]u8,
	idx_buf: ^[dynamic]u32,
	i64_buf: ^[dynamic]i64,
	tmp_buf: ^[dynamic]u8,
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	at: u64,
	v1_rle_len_prefix: bool,
	allocator: runtime.Allocator,
) -> tape.Error {
	has_def := max_def > 0
	#partial switch enc {
	case .Plain:
		if !has_def || non_nulls == nv {
			return decode_plain(false, vals_bytes, se, is_utf8, num_sp, 0, nil, nv, dst, slab, lax_utf8, tolerated, budget, at)
		}
		return decode_plain(true, vals_bytes, se, is_utf8, num_sp, max_def, defs, non_nulls, dst, slab, lax_utf8, tolerated, budget, at)

	case .Rle, .Bit_Packed:
		if se.phys_type != .Boolean {
			return fault_at(at, .Unsupported_Encoding)
		}
		if enc == .Rle && (!has_def || non_nulls == nv) {
			if v1_rle_len_prefix {
				p := 0
				sub, ok := read_len_prefixed_rle(vals_bytes, &p)
				if !ok || p != len(vals_bytes) { return fault_at(at, .Bad_Rle) }
				if c, rok := rle_fill_bool_nodes(dst[:nv], sub); !rok || c != len(sub) { return fault_at(at, .Bad_Rle) }
			} else if c, ok := rle_fill_bool_nodes(dst[:nv], vals_bytes); !ok || c != len(vals_bytes) {
				p := 0
				sub, sub_ok := read_len_prefixed_rle(vals_bytes, &p)
				if !sub_ok || p != len(vals_bytes) { return fault_at(at, .Bad_Rle) }
				if c2, rok := rle_fill_bool_nodes(dst[:nv], sub); !rok || c2 != len(sub) { return fault_at(at, .Bad_Rle) }
			}
			return nil
		}
		if rerr := non_zero_resize(idx_buf, non_nulls); rerr != nil { return rerr }
		if enc == .Rle {
			if v1_rle_len_prefix {
				p := 0
				sub, ok := read_len_prefixed_rle(vals_bytes, &p)
				if !ok { return fault_at(at, .Bad_Rle) }
				if c, rok := rle_decode_consumed(idx_buf[:non_nulls], sub, 1); !rok || c != len(sub) { return fault_at(at, .Bad_Rle) }
			} else if c, ok := rle_decode_consumed(idx_buf[:non_nulls], vals_bytes, 1); !ok || c != len(vals_bytes) {
				p := 0
				sub, sub_ok := read_len_prefixed_rle(vals_bytes, &p)
				if !sub_ok || p != len(vals_bytes) || !rle_decode(idx_buf[:non_nulls], sub, 1) { return fault_at(at, .Bad_Rle) }
			}
		} else {
			if _, ok := bit_packed_decode(idx_buf[:non_nulls], vals_bytes, 1); !ok {
				return fault_at(at, .Bad_Rle)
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

	case .Delta_Binary_Packed:
		if se.phys_type != .Int32 && se.phys_type != .Int64 {
			return fault_at(at, .Unsupported_Encoding)
		}
		is_32 := se.phys_type == .Int32
		// Fast direct-to-slab bulk emit when no logical formatting (`Date`, `Time`, `Timestamp`, `Decimal`, `Null`).
		if !needs_logical_int_format(se) {
			sz := u64(4) if is_32 else u64(8)
			if u64(non_nulls) > min(tape.effective_decomp_limit(budget), remaining_budget(budget, u64(len(slab^)))) / sz {
				return tape.Exceeded{at = at, kind = .Memory}
			}
			need := non_nulls * int(sz)
			base_w := len(slab^)
			ensure_reserve(slab, need, budget.memory) or_return
			non_zero_resize(slab, base_w + need) or_return
			consumed: int
			ok: bool
			if is_32 {
				consumed, ok = delta_binary_packed_decode_raw(raw_data(slab^)[base_w:], non_nulls, vals_bytes, true)
			} else {
				consumed, ok = delta_binary_packed_decode_raw(raw_data(slab^)[base_w:], non_nulls, vals_bytes, false)
			}
			if !ok || consumed != len(vals_bytes) {
				return fault_at(at, .Bad_Data)
			}
			base := u64(base_w)
			sz32 := u32(sz)
			if !has_def || non_nulls == nv {
				#no_bounds_check for i in 0 ..< nv {
					dst[i] = {lo = base + u64(i) * sz, n = sz32, kind = .Number, role = .Value, spelling = num_sp}
				}
			} else {
				vi := 0
				#no_bounds_check for i in 0 ..< nv {
					if defs[i] < max_def {
						dst[i] = {kind = .Null, role = .Value}
					} else {
						dst[i] = {lo = base + u64(vi) * sz, n = sz32, kind = .Number, role = .Value, spelling = num_sp}
						vi += 1
					}
				}
			}
			return nil
		}
		if u64(non_nulls) > min(tape.effective_decomp_limit(budget), remaining_budget(budget, u64(len(slab^)))) / size_of(i64) {
			return tape.Exceeded{at = at, kind = .Memory}
		}
		if rerr := non_zero_resize(i64_buf, non_nulls); rerr != nil { return rerr }
		tmp_vals := i64_buf[:non_nulls]
		if consumed, ok := delta_binary_packed_decode(tmp_vals, vals_bytes, is_32); !ok || consumed != len(vals_bytes) {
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
		if u64(non_nulls) > min(tape.effective_decomp_limit(budget), remaining_budget(budget, u64(len(slab^)))) / size_of(i64) {
			return tape.Exceeded{at = at, kind = .Memory}
		}
		if rerr := non_zero_resize(i64_buf, non_nulls); rerr != nil { return rerr }
		lens := i64_buf[:non_nulls]
		consumed, ok := delta_binary_packed_decode(lens, vals_bytes, true)
		if !ok {
			return fault_at(at, .Bad_Data)
		}
		pos := consumed
		if se.logical.kind != .Null && !is_decimal_col(se) {
			rem_payload := len(vals_bytes) - pos
			base_w := len(slab^)
			if budget.memory > 0 && u64(base_w) > budget.memory {
				return tape.Exceeded{at = at, kind = .Memory}
			}
			mem_cap := budget.memory if budget.memory > 0 else max(u64)
			want_cap_u64 := u64(base_w) + u64(rem_payload)
			if budget.memory > 0 && want_cap_u64 > budget.memory {
				want_cap_u64 = budget.memory
			}
			if want_cap_u64 > u64(max(int)) {
				return tape.Exceeded{at = at, kind = .Memory}
			}
			if int(want_cap_u64) > cap(slab^) {
				ensure_reserve(slab, int(want_cap_u64) - base_w, budget.memory) or_return
			}
			src_p := raw_data(vals_bytes)
			dst_p := raw_data(slab^)
			w := base_w
			vi := 0
			#no_bounds_check for i in 0 ..< nv {
				if has_def && defs[i] < max_def {
					dst[i] = {kind = .Null, role = .Value}
					continue
				}
				blen_i := lens[vi]
				vi += 1
				if blen_i < 0 || u64(blen_i) > u64(len(vals_bytes) - pos) {
					return fault_at(at, .Bad_Data)
				}
				blen := int(blen_i)
				if u64(blen) > mem_cap - u64(w) {
					return tape.Exceeded{at = at, kind = .Memory}
				}
				sp := u16(0)
				kind := tape.Kind.Bytes
				if is_utf8 {
					kind = .String
					if blen > 0 && copy_utf8_check_ascii(dst_p[w:], src_p[pos:], blen) != 0 && !kernel.utf8_valid(vals_bytes[pos:][:blen]) {
						if !lax_utf8 { return fault_at(at, .Invalid_Utf8) }
						sp = tape.SPELLING_DECODE | tape.SPELLING_LAX
						tolerated^ = true
					}
				} else if blen > 0 {
					intrinsics.mem_copy_non_overlapping(dst_p[w:], src_p[pos:], blen)
				}
				dst[i] = {lo = u64(w), n = u32(blen), kind = kind, role = .Value, spelling = sp}
				w += blen
				pos += blen
			}
			if pos != len(vals_bytes) {
				return fault_at(at, .Bad_Data)
			}
			non_zero_resize(slab, w) or_return
			return nil
		}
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
		if pos != len(vals_bytes) {
			return fault_at(at, .Bad_Data)
		}
		return nil

	case .Delta_Byte_Array:
		return decode_delta_byte_array(vals_bytes, se, is_utf8, max_def, defs, nv, non_nulls, dst, slab, i64_buf, tmp_buf, lax_utf8, tolerated, budget, at)

	case .Byte_Stream_Split:
		return decode_byte_stream_split(vals_bytes, se, is_utf8, num_sp, max_def, defs, nv, non_nulls, dst, slab, lax_utf8, tolerated, budget, at, allocator)

	case:
		return fault_at(at, .Unsupported_Encoding)
	}
}
