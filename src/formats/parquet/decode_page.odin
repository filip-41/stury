package parquet

import "base:intrinsics"
import "base:runtime"
import "core:hash"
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
	if len(col_preds) > 0 && (row_mask == nil || len(row_mask) < expected_values) {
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
	zdec := &scratch.zdec

	pos := int(start_off)
	chunk_end := int(start_off + cm.total_compressed_size)
	dict_nodes := make([dynamic]tape.Node, allocator)
	defer delete(dict_nodes)
	dict_pass := make([dynamic]bool, allocator)
	defer delete(dict_pass)
	pass_scratch := make([dynamic]bool, allocator)
	defer delete(pass_scratch)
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
			rem := min(max_decomp, remaining_budget(budget, u64(len(slab^))))
			if (len(col_preds) > 0 && u64(dnv) > rem / (size_of(tape.Node) + 1)) ||
			   (len(col_preds) == 0 && u64(dnv) > rem / size_of(tape.Node)) {
				return tape.Exceeded{at = page_at, kind = .Memory}
			}
			payload := decompress_page(decomp_buf, cm.codec, page_raw, usize, max_decomp, page_at, allocator, zdec) or_return
			clear(&dict_nodes)
			if rerr := resize(&dict_nodes, dnv); rerr != nil { return rerr }
			decode_plain(false, payload, se, is_utf8, num_sp, 0, nil, dnv, dict_nodes[:], slab, lax_utf8, tolerated, budget, page_at) or_return
			dict_slab_end = len(slab^)
			dict_pages_seen += 1
			if dict_pages_seen > 1 || vals_decoded > 0 {
				chunk_all_dict = false
			}
			if len(col_preds) > 0 {
				if dperr := resize(&dict_pass, dnv); dperr != nil { return dperr }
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
					if rerr := non_zero_resize(def_buf, nv); rerr != nil { return rerr }
					decode_level_v1(payload, &p, ph.data_v1.definition_level_encoding, max_def, nv, def_buf[:nv], page_at) or_return
					if out_defs != nil { copy(out_defs[vals_decoded:][:nv], def_buf[:nv]) }
					non_nulls = 0
					for d in def_buf[:nv] {
						if d == max_def { non_nulls += 1 }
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
					if rerr := non_zero_resize(def_buf, nv); rerr != nil { return rerr }
					decode_rle_levels(def_buf[:nv], page_raw[rep_len:][:def_len], max_def, page_at) or_return
					non_nulls = 0
					for d in def_buf[:nv] {
						if d == max_def { non_nulls += 1 }
					}
					if out_defs != nil { copy(out_defs[vals_decoded:][:nv], def_buf[:nv]) }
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
			if len(col_preds) > 0 { page_mask = row_mask[vals_decoded:][:nv] }
			page_dict_ids: []u32
			if chunk_all_dict && dict_pages_seen == 1 { page_dict_ids = out_dict_ids[vals_decoded:][:nv] }
			decode_data_page_values(
				vals_payload,
				enc,
				se,
				is_utf8,
				num_sp,
				max_def,
				def_buf[:nv] if max_def > 0 else nil,
				nv,
				non_nulls,
				dict_nodes[:],
				page_nodes,
				slab,
				idx_buf,
				i64_buf,
				lax_utf8,
				tolerated,
				budget,
				page_at,
				is_v1,
				allocator,
				col_preds,
				dict_pass[:],
				null_passes,
				page_mask,
				row_mask_active,
				skip_masked_nodes,
				page_dict_ids,
				&pass_scratch,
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
		out_dict_nodes^ = dict_nodes[:]
		dict_nodes = {}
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
	dst_in: []tape.Node,
	slab: ^[dynamic]u8,
	idx_buf: ^[dynamic]u32,
	i64_buf: ^[dynamic]i64,
	lax_utf8: bool,
	tolerated: ^bool,
	budget: tape.Budget,
	at: u64,
	v1_rle_len_prefix: bool,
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
		if page_mask != nil {
			if !row_mask_active {
				for i in 0 ..< nv { page_mask[i] = null_passes }
			} else if !null_passes {
				for i in 0 ..< nv { page_mask[i] = false }
			}
		}
		if page_dict_ids != nil {
			for i in 0 ..< nv { page_dict_ids[i] = tape.DICT_NULL_ID }
		}
		if dst_in != nil && !(skip_masked_nodes && page_mask != nil && !null_passes) {
			for i in 0 ..< nv {
				dst_in[i] = {kind = .Null, role = .Value}
			}
		}
		return nil
	}

	if enc == .Rle_Dictionary || enc == .Plain_Dictionary {
		if len(vals_bytes) < 1 || len(dict_nodes) == 0 {
			return fault_at(at, .Bad_Rle)
		}
		bw := vals_bytes[0]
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

		if page_dict_ids != nil && (!has_def || non_nulls == nv) {
			if consumed, ok := rle_decode_consumed(page_dict_ids[:nv], vals_bytes[1:], bw); !ok || consumed != len(vals_bytes) - 1 {
				return fault_at(at, .Bad_Rle)
			}
			d_len := u32(len(dict_nodes))
			#no_bounds_check for i in 0 ..< nv {
				di := page_dict_ids[i]
				if di >= d_len { return fault_at(at, .Bad_Data) }
				if dst_in != nil { dst_in[i] = dict_nodes[di] }
			}
			return nil
		}
		if rerr := non_zero_resize(idx_buf, non_nulls); rerr != nil { return rerr }
		if consumed, ok := rle_decode_consumed(idx_buf[:non_nulls], vals_bytes[1:], bw); !ok || consumed != len(vals_bytes) - 1 {
			return fault_at(at, .Bad_Rle)
		}
		d_len := u32(len(dict_nodes))
		vi := 0
		#no_bounds_check for i in 0 ..< nv {
			if has_def && defs[i] < max_def {
				if page_dict_ids != nil { page_dict_ids[i] = tape.DICT_NULL_ID }
				if dst_in != nil { dst_in[i] = {kind = .Null, role = .Value} }
			} else {
				di := idx_buf[vi]
				vi += 1
				if di >= d_len { return fault_at(at, .Bad_Data) }
				if page_dict_ids != nil { page_dict_ids[i] = di }
				if dst_in != nil { dst_in[i] = dict_nodes[di] }
			}
		}
		return nil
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
		dst, slab, idx_buf, i64_buf, lax_utf8, tolerated, budget, at, v1_rle_len_prefix, allocator,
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
		if u64(non_nulls) > min(tape.effective_decomp_limit(budget), remaining_budget(budget, u64(len(slab^)))) / size_of(i64) {
			return tape.Exceeded{at = at, kind = .Memory}
		}
		if rerr := non_zero_resize(i64_buf, non_nulls); rerr != nil { return rerr }
		tmp_vals := i64_buf[:non_nulls]
		is_32 := se.phys_type == .Int32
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
		return decode_delta_byte_array(vals_bytes, se, is_utf8, max_def, defs, nv, non_nulls, dst, slab, lax_utf8, tolerated, budget, at, allocator)

	case .Byte_Stream_Split:
		return decode_byte_stream_split(vals_bytes, se, is_utf8, num_sp, max_def, defs, nv, non_nulls, dst, slab, lax_utf8, tolerated, budget, at, allocator)

	case:
		return fault_at(at, .Unsupported_Encoding)
	}
}
