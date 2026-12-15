package parquet

import "base:intrinsics"
import "base:runtime"
import "core:hash"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Zero-copy span lookup for uncompressed PLAIN unformatted Parquet pages;
// refuses compressed, dictionary, or formatted pages where no raw source span exists.

@(require_results)
find :: proc(
	src: []u8,
	path: []tape.Step,
	spec := Spec.Parquet,
	read := tape.Read_Options{},
	opts := Options{},
	allocator := context.allocator,
) -> (ans: tape.Span_Answer, err: tape.Error) {
	_ = read
	if spec > max(Spec) { return {}, tape.Bad_Option{"spec"} }
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil { return {}, e }
	if !tape.path_dups(f, opts) { return {}, tape.Bad_Option{"dups"} }
	if opts.pieces != nil { return {}, tape.Bad_Option{"pieces"} }

	max_depth := tape.read_depth(opts)
	meta := parse_footer(src, allocator, opts.budget) or_return
	defer destroy_file_meta(&meta)

	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	schema_tolerated := false
	check_schema_utf8(meta.schema, lax_utf8, &schema_tolerated) or_return

	tree := build_schema_tree(&meta, max_depth, allocator) or_return
	defer destroy_schema_tree(&tree)
	return find_in_meta(src, &meta, &tree, path, f, opts, allocator)
}

@(private, require_results)
find_in_meta :: proc(
	src: []u8,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	path: []tape.Step,
	f: ^tape.Format,
	opts: Options,
	allocator: runtime.Allocator,
) -> (ans: tape.Span_Answer, err: tape.Error) {
	if !tree.is_flat {
		return {}, fault_at(0, .Not_Addressable)
	}
	if opts.dups == .Refuse && tree_has_duplicate_column(tree) {
		return {}, fault_at(0, .Duplicate_Column)
	}
	if len(path) == 0 {
		return {lo = 0, hi = u64(len(src)), kind = .Array, outcome = .Found}, nil
	}

	row_idx: i64
	#partial switch s0 in path[0] {
	case tape.Index:
		resolved, ok := tape.index_in(i64(s0), u64(meta.num_rows))
		if !ok { return {outcome = .Missing}, nil }
		row_idx = i64(resolved)
	case tape.All:
		if meta.num_rows == 0 { return {outcome = .Missing}, nil }
		row_idx = 0
	case tape.Name:
		return {kind = .Array, outcome = .Wrong_Kind}, nil
	case:
		return {}, tape.Bad_Option{"path"}
	}

	target_rgi := -1
	local_row := 0
	acc := i64(0)
	for &rg, rgi in meta.row_groups {
		if row_idx < acc + rg.num_rows {
			target_rgi = rgi
			local_row = int(row_idx - acc)
			break
		}
		acc += rg.num_rows
	}
	if target_rgi < 0 { return {outcome = .Missing}, nil }
	if len(path) == 1 {
		return {kind = .Object, outcome = .Found}, nil
	}

	cname, is_name := path[1].(tape.Name)
	if !is_name { return {kind = .Object, outcome = .Wrong_Kind}, nil }

	dups := tape.read_dups(f, opts.dups)
	ci := -1
	for &lf, i in tree.leaves {
		if name_equals(lf.elem.name, lf.elem.name_invalid_utf8, string(cname)) {
			ci = i
			if dups == .First { break }
		}
	}
	if ci < 0 { return {outcome = .Missing}, nil }

	rg := &meta.row_groups[target_rgi]
	cc := &rg.columns[ci]
	if len(cc.file_path) > 0 {
		return {}, fault_at(0, .Not_Addressable)
	}
	if !cc.has_meta { return {}, fault_at(0, .Bad_Page) }
	cm := &cc.meta_data
	if cm.codec != .Uncompressed {
		return {}, fault_at(u64(max(cm.data_page_offset, 0)), .Not_Addressable)
	}
	se := tree.leaves[ci].elem
	if needs_logical_int_format(se) || is_decimal_col(se) || is_uuid_col(se) {
		return {}, fault_at(u64(max(cm.data_page_offset, 0)), .Not_Addressable)
	}

	start_off := cm.data_page_offset
	if cm.has_dictionary_page && cm.dictionary_page_offset > 0 && cm.dictionary_page_offset < start_off {
		start_off = cm.dictionary_page_offset
	}
	if start_off < 4 || cm.data_page_offset < 4 || cm.data_page_offset > i64(len(src)) ||
		cm.total_compressed_size < 0 || cm.total_compressed_size > i64(len(src)) - start_off {
		return {}, fault_at(u64(max(start_off, 0)), .Bad_Page)
	}
	pos := int(cm.data_page_offset)
	end := int(start_off + cm.total_compressed_size)
	if pos < 4 || pos > end { return {}, fault_at(u64(max(pos, 0)), .Bad_Page) }

	is_optional := se.repetition == .Optional
	is_utf8 := schema_element_is_utf8(se)
	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	num_sp := num_spelling_for(se)
	mem_limit := effective_decomp_limit(opts.budget)
	seen := i64(0)
	def_buf := make([dynamic]u32, allocator)
	defer delete(def_buf)

	for pos < end {
		ph, hlen := decode_page_header(src[pos:end], u64(pos)) or_return
		if hlen <= 0 { return {}, fault_at(u64(pos), .Bad_Page) }
		pos += hlen
		csize := int(ph.compressed_page_size)
		if csize < 0 || csize > end - pos { return {}, fault_at(u64(pos), .Bad_Page) }
		payload_off := pos
		payload := src[pos:][:csize]
		pos += csize
		if ph.has_crc && hash.crc32(payload) != u32(ph.crc) {
			return {}, fault_at(u64(payload_off), .Bad_Page)
		}

		nv: int
		p := 0
		val_idx := 0
		is_null := false

		if ph.type == .Data_Page && ph.has_data_v1 {
			if ph.uncompressed_page_size != ph.compressed_page_size {
				return {}, fault_at(u64(payload_off), .Bad_Compression)
			}
			nv = int(ph.data_v1.num_values)
			if nv < 0 { return {}, fault_at(u64(payload_off), .Bad_Page) }
			if i64(local_row) >= seen + i64(nv) {
				seen += i64(nv)
				continue
			}
			if ph.data_v1.encoding != .Plain {
				return {}, fault_at(u64(payload_off), .Not_Addressable)
			}
			in_page := int(i64(local_row) - seen)
			val_idx = in_page
			if is_optional {
				if u64(nv) > mem_limit / size_of(u32) {
					return {}, tape.Exceeded{at = u64(payload_off), kind = .Memory}
				}
				if rerr := non_zero_resize(&def_buf, nv); rerr != nil { return {}, rerr }
				decode_level_v1(payload, &p, ph.data_v1.definition_level_encoding, 1, nv, def_buf[:nv], u64(payload_off)) or_return
				if def_buf[in_page] == 0 {
					is_null = true
				} else {
					val_idx = 0
					for k in 0 ..< in_page {
						if def_buf[k] != 0 { val_idx += 1 }
					}
				}
			}
		} else if ph.type == .Data_Page_V2 && ph.has_data_v2 {
			if ph.uncompressed_page_size != ph.compressed_page_size {
				return {}, fault_at(u64(payload_off), .Bad_Compression)
			}
			v2 := &ph.data_v2
			nv = int(v2.num_values)
			if nv < 0 { return {}, fault_at(u64(payload_off), .Bad_Page) }
			if i64(local_row) >= seen + i64(nv) {
				seen += i64(nv)
				continue
			}
			if v2.encoding != .Plain {
				return {}, fault_at(u64(payload_off), .Not_Addressable)
			}
			rep_len := int(v2.repetition_levels_byte_length)
			def_len := int(v2.definition_levels_byte_length)
			if rep_len < 0 || def_len < 0 || rep_len > len(payload) || def_len > len(payload) - rep_len {
				return {}, fault_at(u64(payload_off), .Bad_Page)
			}
			in_page := int(i64(local_row) - seen)
			val_idx = in_page
			if is_optional {
				if u64(nv) > mem_limit / size_of(u32) {
					return {}, tape.Exceeded{at = u64(payload_off), kind = .Memory}
				}
				if rerr := non_zero_resize(&def_buf, nv); rerr != nil { return {}, rerr }
				if !rle_decode(def_buf[:nv], payload[rep_len:][:def_len], 1) {
					return {}, fault_at(u64(payload_off), .Bad_Rle)
				}
				for v in def_buf[:nv] {
					if v > 1 { return {}, fault_at(u64(payload_off), .Bad_Rle) }
				}
				if def_buf[in_page] == 0 {
					is_null = true
				} else {
					val_idx = 0
					for k in 0 ..< in_page {
						if def_buf[k] != 0 { val_idx += 1 }
					}
				}
			}
			p = rep_len + def_len
		} else {
			continue
		}

		if is_null {
			if len(path) > 2 {
				return {kind = .Null, outcome = .Wrong_Kind}, nil
			}
			return {kind = .Null, outcome = .Found}, nil
		}

		vals := payload[p:]
		vals_off := u64(payload_off + p)
		found_ans: tape.Span_Answer
		#partial switch se.phys_type {
		case .Boolean:
			if (val_idx >> 3) >= len(vals) { return {}, fault_at(vals_off, .Bad_Data) }
			bit := (vals[val_idx >> 3] >> uint(val_idx & 7)) & 1 != 0
			found_ans = {lo = vals_off + u64(val_idx >> 3), hi = vals_off + u64(val_idx >> 3), kind = .True if bit else .False, outcome = .Found}
		case .Int32, .Float:
			if u64(val_idx) >= u64(len(vals)) / 4 { return {}, fault_at(vals_off, .Bad_Data) }
			off := u64(val_idx) * 4
			found_ans = {lo = vals_off + off, hi = vals_off + off + 4, kind = .Number, outcome = .Found, spelling = num_sp}
		case .Int64, .Double:
			if u64(val_idx) >= u64(len(vals)) / 8 { return {}, fault_at(vals_off, .Bad_Data) }
			off := u64(val_idx) * 8
			found_ans = {lo = vals_off + off, hi = vals_off + off + 8, kind = .Number, outcome = .Found, spelling = num_sp}
		case .Int96:
			if u64(val_idx) >= u64(len(vals)) / 12 { return {}, fault_at(vals_off, .Bad_Data) }
			off := u64(val_idx) * 12
			found_ans = {lo = vals_off + off, hi = vals_off + off + 12, kind = .Bytes, outcome = .Found}
		case .Byte_Array:
			vp := 0
			matched := false
			for k := 0; k <= val_idx; k += 1 {
				if vp + 4 > len(vals) { return {}, fault_at(vals_off, .Bad_Data) }
				blen := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(vals)[vp:]))))
				vp += 4
				if blen > u64(len(vals) - vp) { return {}, fault_at(vals_off, .Bad_Data) }
				if k == val_idx {
					sp := u16(0)
					tol := false
					if is_utf8 && blen > 0 && !kernel.utf8_valid(vals[vp:][:int(blen)]) {
						if !lax_utf8 {
							return {}, fault_at(vals_off + u64(vp), .Invalid_Utf8)
						}
						sp = tape.SPELLING_DECODE | tape.SPELLING_LAX
						tol = true
					}
					found_ans = {lo = vals_off + u64(vp), hi = vals_off + u64(vp) + blen, kind = .String if is_utf8 else .Bytes, outcome = .Found, spelling = sp, tolerated = tol}
					matched = true
					break
				}
				vp += int(blen)
			}
			if !matched { return {}, fault_at(vals_off, .Bad_Data) }
		case .Fixed_Len_Byte_Array:
			w := int(se.type_length)
			if w <= 0 || u64(val_idx) >= u64(len(vals)) / u64(w) { return {}, fault_at(vals_off, .Bad_Data) }
			off := u64(val_idx) * u64(w)
			found_ans = {lo = vals_off + off, hi = vals_off + off + u64(w), kind = .Bytes, outcome = .Found}
		case:
			return {}, fault_at(vals_off, .Unsupported_Type)
		}
		if tree.leaves[ci].elem.name_invalid_utf8 {
			found_ans.tolerated = true
		}
		if len(path) > 2 {
			return {kind = found_ans.kind, outcome = .Wrong_Kind}, nil
		}
		return found_ans, nil
	}
	return {outcome = .Missing}, nil
}
