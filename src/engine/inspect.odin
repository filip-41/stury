package engine

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import "stury:formats/arrow"
import "stury:formats/dsv"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:formats/parquet"
import "stury:formats/sheet"

// Metadata inspection dispatch (`inspect_to_json`) for Apache Parquet, Apache Arrow IPC,
// Excel (XLSX), OpenDocument Spreadsheet (ODS), and delimited (CSV / TSV / DSV) inputs.
// Zero `core:os`, zero `context.temp_allocator`, zero mutable globals.

Inspect_Unsupported :: struct {
	format_name: string,
}

Inspect_Error :: union {
	tape.Error,
	Inspect_Unsupported,
}

@(private = "file")
jb_str :: proc(b: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	if len(s) == 0 { return nil }
	_, err := append(b, ..transmute([]u8)s)
	return err
}

@(private = "file")
jb_byte :: proc(b: ^[dynamic]u8, c: u8) -> runtime.Allocator_Error {
	_, err := append(b, c)
	return err
}

@(private = "file")
jb_i64 :: proc(b: ^[dynamic]u8, v: i64) -> runtime.Allocator_Error {
	tmp: [24]u8
	k := spell.put_i64(raw_data(tmp[:]), v)
	return jb_str(b, string(tmp[:k]))
}

@(private = "file")
jb_u64 :: proc(b: ^[dynamic]u8, v: u64) -> runtime.Allocator_Error {
	tmp: [24]u8
	k := spell.put_u64(raw_data(tmp[:]), v)
	return jb_str(b, string(tmp[:k]))
}

@(private = "file")
jb_bool :: proc(b: ^[dynamic]u8, v: bool) -> runtime.Allocator_Error {
	return jb_str(b, "true" if v else "false")
}

@(private = "file")
jb_json_string :: proc(b: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	hex := "0123456789abcdef"
	jb_byte(b, '"') or_return
	start := 0
	for i := 0; i < len(s); {
		c := s[i]
		if c < 0x80 {
			if c >= 0x20 && c != '"' && c != '\\' {
				i += 1
				continue
			}
			if i > start {
				jb_str(b, s[start:i]) or_return
			}
			switch c {
			case '"':  jb_str(b, `\"`) or_return
			case '\\': jb_str(b, `\\`) or_return
			case '\b': jb_str(b, `\b`) or_return
			case '\f': jb_str(b, `\f`) or_return
			case '\n': jb_str(b, `\n`) or_return
			case '\r': jb_str(b, `\r`) or_return
			case '\t': jb_str(b, `\t`) or_return
			case:
				esc := [6]u8{'\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0F]}
				jb_str(b, string(esc[:])) or_return
			}
			i += 1
			start = i
		} else {
			r, w := utf8.decode_rune_in_string(s[i:])
			if r == utf8.RUNE_ERROR && w == 1 {
				if i > start {
					jb_str(b, s[start:i]) or_return
				}
				jb_str(b, `\uFFFD`) or_return
				i += 1
				start = i
			} else {
				i += w
			}
		}
	}
	if start < len(s) {
		jb_str(b, s[start:]) or_return
	}
	return jb_byte(b, '"')
}

@(private = "file")
jb_key :: proc(b: ^[dynamic]u8, first: ^bool, key: string) -> runtime.Allocator_Error {
	if !first^ {
		jb_byte(b, ',') or_return
	}
	first^ = false
	jb_json_string(b, key) or_return
	return jb_byte(b, ':')
}

@(private = "file")
parquet_phys_name :: proc "contextless" (pt: parquet.Physical_Type) -> string {
	switch pt {
	case .Boolean:              return "BOOLEAN"
	case .Int32:                return "INT32"
	case .Int64:                return "INT64"
	case .Int96:                return "INT96"
	case .Float:                return "FLOAT"
	case .Double:               return "DOUBLE"
	case .Byte_Array:           return "BYTE_ARRAY"
	case .Fixed_Len_Byte_Array: return "FIXED_LEN_BYTE_ARRAY"
	}
	return "UNKNOWN"
}

@(private = "file")
parquet_enc_name :: proc "contextless" (enc: parquet.Encoding) -> string {
	switch enc {
	case .Plain:                   return "PLAIN"
	case .Plain_Dictionary:        return "PLAIN_DICTIONARY"
	case .Rle:                     return "RLE"
	case .Bit_Packed:              return "BIT_PACKED"
	case .Delta_Binary_Packed:     return "DELTA_BINARY_PACKED"
	case .Delta_Length_Byte_Array: return "DELTA_LENGTH_BYTE_ARRAY"
	case .Delta_Byte_Array:        return "DELTA_BYTE_ARRAY"
	case .Rle_Dictionary:          return "RLE_DICTIONARY"
	case .Byte_Stream_Split:       return "BYTE_STREAM_SPLIT"
	}
	return "UNKNOWN"
}

@(private = "file")
parquet_codec_name :: proc "contextless" (c: parquet.Compression_Codec) -> string {
	switch c {
	case .Uncompressed: return "UNCOMPRESSED"
	case .Snappy:       return "SNAPPY"
	case .Gzip:         return "GZIP"
	case .Lzo:          return "LZO"
	case .Brotli:       return "BROTLI"
	case .Lz4:          return "LZ4"
	case .Zstd:         return "ZSTD"
	case .Lz4_Raw:      return "LZ4_RAW"
	}
	return "UNKNOWN"
}

@(private = "file")
arrow_codec_name :: proc "contextless" (c: arrow.Compression_Codec) -> string {
	switch c {
	case .None:      return "none"
	case .LZ4_Frame: return "lz4_frame"
	case .Zstd:      return "zstd"
	}
	return "unknown"
}

@(private = "file")
sheet_state_name :: proc "contextless" (st: sheet.Sheet_State) -> string {
	switch st {
	case .Visible:     return "visible"
	case .Hidden:      return "hidden"
	case .Very_Hidden: return "very_hidden"
	}
	return "visible"
}

@(private = "file")
inspect_parquet_json :: proc(
	b: ^[dynamic]u8,
	src: []u8,
	opts: tape.Options,
	file_label: string,
	allocator: runtime.Allocator,
) -> tape.Error {
	info, perr := parquet.inspect(src, opts, allocator)
	if perr != nil {
		return perr
	}
	defer parquet.inspect_destroy(&info)

	jb_byte(b, '{') or_return
	first := true
	if len(file_label) > 0 {
		jb_key(b, &first, "file") or_return
		jb_json_string(b, file_label) or_return
	}
	jb_key(b, &first, "format") or_return
	jb_json_string(b, "parquet") or_return
	jb_key(b, &first, "size_bytes") or_return
	jb_u64(b, u64(len(src))) or_return
	jb_key(b, &first, "format_version") or_return
	jb_i64(b, i64(info.format_version)) or_return
	jb_key(b, &first, "created_by") or_return
	if len(info.created_by) > 0 {
		jb_json_string(b, info.created_by) or_return
	} else {
		jb_str(b, "null") or_return
	}
	jb_key(b, &first, "num_rows") or_return
	jb_i64(b, info.num_rows) or_return
	jb_key(b, &first, "num_row_groups") or_return
	jb_i64(b, i64(info.num_row_groups)) or_return
	jb_key(b, &first, "total_compressed_bytes") or_return
	jb_i64(b, info.total_compressed_bytes) or_return
	jb_key(b, &first, "total_uncompressed_bytes") or_return
	jb_i64(b, info.total_uncompressed_bytes) or_return

	jb_key(b, &first, "columns") or_return
	jb_byte(b, '[') or_return
	for &c, ci in info.columns {
		if ci > 0 { jb_byte(b, ',') or_return }
		jb_byte(b, '{') or_return
		cf := true
		jb_key(b, &cf, "path") or_return
		jb_json_string(b, c.path) or_return
		jb_key(b, &cf, "physical_type") or_return
		jb_json_string(b, parquet_phys_name(c.phys_type)) or_return
		jb_key(b, &cf, "logical_type") or_return
		if len(c.logical_type) > 0 {
			jb_json_string(b, c.logical_type) or_return
		} else {
			jb_str(b, "null") or_return
		}
		jb_key(b, &cf, "nullable") or_return
		jb_bool(b, c.nullable) or_return
		jb_key(b, &cf, "repeated") or_return
		jb_bool(b, c.repeated) or_return
		jb_key(b, &cf, "num_values") or_return
		jb_i64(b, c.num_values) or_return
		jb_key(b, &cf, "null_count") or_return
		if c.has_null_count {
			jb_i64(b, c.null_count) or_return
		} else {
			jb_str(b, "null") or_return
		}
		jb_key(b, &cf, "compressed_bytes") or_return
		jb_i64(b, c.total_compressed_bytes) or_return
		jb_key(b, &cf, "uncompressed_bytes") or_return
		jb_i64(b, c.total_uncompressed_bytes) or_return
		jb_key(b, &cf, "encodings") or_return
		jb_byte(b, '[') or_return
		for enc, ei in c.encodings {
			if ei > 0 { jb_byte(b, ',') or_return }
			jb_json_string(b, parquet_enc_name(enc)) or_return
		}
		jb_byte(b, ']') or_return
		jb_key(b, &cf, "codec") or_return
		jb_json_string(b, parquet_codec_name(c.codec)) or_return
		jb_key(b, &cf, "min") or_return
		if c.has_min {
			jb_json_string(b, c.min_value) or_return
		} else {
			jb_str(b, "null") or_return
		}
		jb_key(b, &cf, "max") or_return
		if c.has_max {
			jb_json_string(b, c.max_value) or_return
		} else {
			jb_str(b, "null") or_return
		}
		jb_byte(b, '}') or_return
	}
	jb_byte(b, ']') or_return

	jb_key(b, &first, "row_groups") or_return
	jb_byte(b, '[') or_return
	for &rg, rgi in info.row_groups {
		if rgi > 0 { jb_byte(b, ',') or_return }
		jb_byte(b, '{') or_return
		rf := true
		jb_key(b, &rf, "index") or_return
		jb_i64(b, i64(rg.index)) or_return
		jb_key(b, &rf, "num_rows") or_return
		jb_i64(b, rg.num_rows) or_return
		jb_key(b, &rf, "compressed_bytes") or_return
		jb_i64(b, rg.compressed_size) or_return
		jb_key(b, &rf, "uncompressed_bytes") or_return
		jb_i64(b, rg.total_byte_size) or_return
		jb_key(b, &rf, "columns") or_return
		jb_byte(b, '[') or_return
		for &cc, cci in rg.columns {
			if cci > 0 { jb_byte(b, ',') or_return }
			jb_byte(b, '{') or_return
			ccf := true
			jb_key(b, &ccf, "path") or_return
			jb_json_string(b, cc.path) or_return
			jb_key(b, &ccf, "physical_type") or_return
			jb_json_string(b, parquet_phys_name(cc.phys_type)) or_return
			jb_key(b, &ccf, "codec") or_return
			jb_json_string(b, parquet_codec_name(cc.codec)) or_return
			jb_key(b, &ccf, "encodings") or_return
			jb_byte(b, '[') or_return
			for enc, ei in cc.encodings {
				if ei > 0 { jb_byte(b, ',') or_return }
				jb_json_string(b, parquet_enc_name(enc)) or_return
			}
			jb_byte(b, ']') or_return
			jb_key(b, &ccf, "num_values") or_return
			jb_i64(b, cc.num_values) or_return
			jb_key(b, &ccf, "null_count") or_return
			if cc.has_null_count {
				jb_i64(b, cc.null_count) or_return
			} else {
				jb_str(b, "null") or_return
			}
			jb_key(b, &ccf, "compressed_bytes") or_return
			jb_i64(b, cc.compressed_size) or_return
			jb_key(b, &ccf, "uncompressed_bytes") or_return
			jb_i64(b, cc.uncompressed_size) or_return
			jb_key(b, &ccf, "data_page_offset") or_return
			jb_i64(b, cc.data_page_offset) or_return
			jb_key(b, &ccf, "dictionary_page_offset") or_return
			if cc.has_dictionary_page {
				jb_i64(b, cc.dictionary_page_offset) or_return
			} else {
				jb_str(b, "null") or_return
			}
			jb_key(b, &ccf, "min") or_return
			if cc.has_min {
				jb_json_string(b, cc.min_value) or_return
			} else {
				jb_str(b, "null") or_return
			}
			jb_key(b, &ccf, "max") or_return
			if cc.has_max {
				jb_json_string(b, cc.max_value) or_return
			} else {
				jb_str(b, "null") or_return
			}
			jb_byte(b, '}') or_return
		}
		jb_byte(b, ']') or_return
		jb_byte(b, '}') or_return
	}
	jb_byte(b, ']') or_return

	jb_key(b, &first, "key_value_metadata") or_return
	jb_byte(b, '{') or_return
	kvf := true
	for kv in info.key_value_metadata {
		jb_key(b, &kvf, kv.key) or_return
		jb_json_string(b, kv.value) or_return
	}
	jb_byte(b, '}') or_return
	jb_byte(b, '}') or_return
	return nil
}

@(private = "file")
inspect_arrow_json :: proc(
	b: ^[dynamic]u8,
	src: []u8,
	opts: tape.Options,
	file_label: string,
	allocator: runtime.Allocator,
) -> tape.Error {
	info, aerr := arrow.inspect(src, opts, allocator)
	if aerr != nil {
		return aerr
	}
	defer arrow.inspect_destroy(&info)

	jb_byte(b, '{') or_return
	first := true
	if len(file_label) > 0 {
		jb_key(b, &first, "file") or_return
		jb_json_string(b, file_label) or_return
	}
	jb_key(b, &first, "format") or_return
	jb_json_string(b, "arrow" if info.is_file else "arrow:stream") or_return
	jb_key(b, &first, "size_bytes") or_return
	jb_u64(b, u64(len(src))) or_return
	jb_key(b, &first, "is_file") or_return
	jb_bool(b, info.is_file) or_return
	jb_key(b, &first, "num_rows") or_return
	jb_i64(b, info.num_rows) or_return
	jb_key(b, &first, "num_batches") or_return
	jb_i64(b, i64(info.num_batches)) or_return

	jb_key(b, &first, "columns") or_return
	jb_byte(b, '[') or_return
	for &c, ci in info.columns {
		if ci > 0 { jb_byte(b, ',') or_return }
		jb_byte(b, '{') or_return
		cf := true
		jb_key(b, &cf, "name") or_return
		jb_json_string(b, c.name) or_return
		jb_key(b, &cf, "type") or_return
		jb_json_string(b, c.type_name) or_return
		jb_key(b, &cf, "nullable") or_return
		jb_bool(b, c.nullable) or_return
		jb_key(b, &cf, "null_count") or_return
		jb_i64(b, c.null_count) or_return
		jb_key(b, &cf, "children") or_return
		jb_i64(b, i64(c.child_count)) or_return
		jb_byte(b, '}') or_return
	}
	jb_byte(b, ']') or_return

	jb_key(b, &first, "batches") or_return
	jb_byte(b, '[') or_return
	for &rb, bi in info.batches {
		if bi > 0 { jb_byte(b, ',') or_return }
		jb_byte(b, '{') or_return
		bf := true
		jb_key(b, &bf, "index") or_return
		jb_i64(b, i64(rb.index)) or_return
		jb_key(b, &bf, "num_rows") or_return
		jb_i64(b, rb.num_rows) or_return
		jb_key(b, &bf, "body_length") or_return
		jb_u64(b, rb.body_length) or_return
		jb_key(b, &bf, "compression") or_return
		jb_json_string(b, arrow_codec_name(rb.compression)) or_return
		jb_byte(b, '}') or_return
	}
	jb_byte(b, ']') or_return
	jb_byte(b, '}') or_return
	return nil
}

@(private = "file")
inspect_sheet_json :: proc(
	b: ^[dynamic]u8,
	src: []u8,
	sp: sheet.Spec,
	opts: tape.Options,
	file_label: string,
	allocator: runtime.Allocator,
) -> tape.Error {
	info, serr := sheet.inspect(src, sp, opts, allocator)
	if serr != nil {
		return serr
	}
	defer sheet.workbook_info_destroy(&info)

	jb_byte(b, '{') or_return
	first := true
	if len(file_label) > 0 {
		jb_key(b, &first, "file") or_return
		jb_json_string(b, file_label) or_return
	}
	jb_key(b, &first, "format") or_return
	jb_json_string(b, "xlsx" if sp == .Xlsx else "ods") or_return
	jb_key(b, &first, "size_bytes") or_return
	jb_u64(b, u64(len(src))) or_return
	jb_key(b, &first, "date_1904") or_return
	jb_bool(b, info.date_1904) or_return
	jb_key(b, &first, "has_macros") or_return
	jb_bool(b, info.has_macros) or_return
	jb_key(b, &first, "has_calc_chain") or_return
	jb_bool(b, info.has_calc_chain) or_return
	jb_key(b, &first, "pivot_cache_count") or_return
	jb_i64(b, i64(info.pivot_cache_count)) or_return
	jb_key(b, &first, "full_calc_on_load") or_return
	jb_bool(b, info.full_calc_on_load) or_return
	if len(info.defined_names) > 0 {
		jb_key(b, &first, "defined_names") or_return
		jb_byte(b, '[') or_return
		for dn, di in info.defined_names {
			if di > 0 { jb_byte(b, ',') or_return }
			jb_byte(b, '{') or_return
			df := true
			jb_key(b, &df, "name") or_return
			jb_json_string(b, dn.name) or_return
			jb_key(b, &df, "value") or_return
			jb_json_string(b, dn.value) or_return
			if dn.local_sheet_id >= 0 {
				jb_key(b, &df, "local_sheet_id") or_return
				jb_i64(b, i64(dn.local_sheet_id)) or_return
			}
			jb_byte(b, '}') or_return
		}
		jb_byte(b, ']') or_return
	}

	jb_key(b, &first, "sheets") or_return
	jb_byte(b, '[') or_return
	for &sh, si in info.sheets {
		if si > 0 { jb_byte(b, ',') or_return }
		jb_byte(b, '{') or_return
		sf := true
		jb_key(b, &sf, "name") or_return
		jb_json_string(b, sh.name) or_return
		jb_key(b, &sf, "index") or_return
		jb_i64(b, i64(sh.index)) or_return
		jb_key(b, &sf, "state") or_return
		jb_json_string(b, sheet_state_name(sh.state)) or_return
		jb_key(b, &sf, "hidden") or_return
		jb_bool(b, sh.hidden) or_return
		jb_key(b, &sf, "row_count") or_return
		jb_i64(b, i64(sh.row_count)) or_return
		jb_key(b, &sf, "col_count") or_return
		jb_i64(b, i64(sh.col_count)) or_return
		jb_key(b, &sf, "hidden_row_count") or_return
		jb_i64(b, i64(sh.hidden_row_count)) or_return
		jb_key(b, &sf, "hidden_col_count") or_return
		jb_i64(b, i64(sh.hidden_col_count)) or_return
		jb_key(b, &sf, "headers") or_return
		jb_byte(b, '[') or_return
		for h, hi in sh.headers {
			if hi > 0 { jb_byte(b, ',') or_return }
			jb_json_string(b, h) or_return
		}
		jb_byte(b, ']') or_return
		jb_key(b, &sf, "has_formulas") or_return
		jb_bool(b, sh.has_formulas) or_return
		jb_key(b, &sf, "missing_cached_formulas") or_return
		jb_i64(b, i64(sh.missing_cached_formulas)) or_return
		jb_key(b, &sf, "error_cell_count") or_return
		jb_i64(b, i64(sh.error_cell_count)) or_return
		jb_key(b, &sf, "merge_count") or_return
		jb_i64(b, i64(sh.merge_count)) or_return
		jb_key(b, &sf, "comment_count") or_return
		jb_i64(b, i64(sh.comment_count)) or_return
		jb_key(b, &sf, "data_validation_count") or_return
		jb_i64(b, i64(sh.data_validation_count)) or_return
		jb_key(b, &sf, "has_auto_filter") or_return
		jb_bool(b, sh.has_auto_filter) or_return
		if len(sh.auto_filter_ref) > 0 {
			jb_key(b, &sf, "auto_filter_ref") or_return
			jb_json_string(b, sh.auto_filter_ref) or_return
		}
		if len(sh.tables) > 0 {
			jb_key(b, &sf, "tables") or_return
			jb_byte(b, '[') or_return
			for tbl, ti in sh.tables {
				if ti > 0 { jb_byte(b, ',') or_return }
				jb_byte(b, '{') or_return
				tf := true
				jb_key(b, &tf, "name") or_return
				jb_json_string(b, tbl.name) or_return
				if len(tbl.display_name) > 0 && tbl.display_name != tbl.name {
					jb_key(b, &tf, "display_name") or_return
					jb_json_string(b, tbl.display_name) or_return
				}
				jb_key(b, &tf, "ref") or_return
				jb_json_string(b, tbl.ref) or_return
				jb_key(b, &tf, "header_row_count") or_return
				jb_i64(b, i64(tbl.header_row_count)) or_return
				jb_key(b, &tf, "totals_row_count") or_return
				jb_i64(b, i64(tbl.totals_row_count)) or_return
				jb_key(b, &tf, "columns") or_return
				jb_byte(b, '[') or_return
				for col_s, ci in tbl.columns {
					if ci > 0 { jb_byte(b, ',') or_return }
					jb_json_string(b, col_s) or_return
				}
				jb_byte(b, ']') or_return
				jb_byte(b, '}') or_return
			}
			jb_byte(b, ']') or_return
		}
		jb_byte(b, '}') or_return
	}
	jb_byte(b, ']') or_return
	jb_byte(b, '}') or_return
	return nil
}

@(private = "file")
inspect_dsv_json :: proc(
	b: ^[dynamic]u8,
	src: []u8,
	sp: dsv.Spec,
	opts: tape.Options,
	file_label: string,
	allocator: runtime.Allocator,
) -> tape.Error {
	dopts, _ := opts.format.(tape.Dsv_Options)
	has_header := !dopts.no_header
	delim := dopts.delimiter
	if delim == 0 {
		delim = '\t' if sp == .Tsv else ','
	}
	rec := dsv.records_open(src, .Lines, sp, opts)
	defer tape.destroy_records(&rec)
	if rec.err != nil {
		return rec.err
	}

	headers := make([dynamic]string, allocator)
	defer {
		for h in headers { delete(h, allocator) }
		delete(headers)
	}

	num_cols := rec.width
	if has_header && rec.pos > 0 && rec.width > 0 {
		hdr_dopts := dopts
		hdr_dopts.no_header = true
		hdr_dopts.infer = false
		hdr_opts := opts
		hdr_opts.format = hdr_dopts
		hdr_end := min(int(rec.pos), len(src))
		hdoc, herr := dsv.build(src[:hdr_end], sp, hdr_opts, allocator)
		if herr == nil {
			defer tape.destroy_document(&hdoc)
			r := tape.Reader{doc = &hdoc}
			if row0, rp := tape.element(r, tape.ROOT, 0); rp == .Found {
				it, _, cerr := tape.children(r, row0, allocator)
				if cerr != nil { return cerr }
				defer tape.destroy_children(&it)
				for {
					_, cell, cp := tape.next_child(r, &it, .All)
					if cp != .Found { break }
					stack: [128]u8
					txt, owned, st := tape.decode_text(&hdoc, hdoc.nodes[cell], stack[:], allocator)
					if st == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
					if st != .Ok {
						if owned != nil { delete(owned, allocator) }
						continue
					}
					cl, cl_err := strings.clone(txt, allocator)
					if owned != nil { delete(owned, allocator) }
					if cl_err != nil { return cl_err }
					if _, aerr := append(&headers, cl); aerr != nil {
						delete(cl, allocator)
						return aerr
					}
				}
			}
		} else if _, is_ae := herr.(runtime.Allocator_Error); is_ae {
			return herr
		}
		if len(headers) > 0 {
			num_cols = len(headers)
		}
	}

	buf: [64]tape.Record
	n := dsv.records_validate(&rec, buf[:], allocator)
	if n > 0 && buf[0].err != nil {
		return buf[0].err
	}
	if rec.err != nil {
		return rec.err
	}
	num_rows := i64(rec.index)
	if !has_header && num_cols == 0 && rec.width > 0 {
		num_cols = rec.width
	}
	if !has_header && num_cols == 0 && num_rows > 0 {
		rec0 := dsv.records_open(src, .Lines, sp, opts)
		defer tape.destroy_records(&rec0)
		r1: [1]tape.Record
		a1: [1]tape.Span_Answer
		if dsv.records_find(&rec0, nil, r1[:], a1[:], allocator = allocator) > 0 {
			if rec0.width > 0 {
				num_cols = rec0.width
			} else if r1[0].hi > r1[0].lo && r1[0].hi <= u64(len(src)) {
				rdoc, rerr := dsv.build(src[r1[0].lo:r1[0].hi], sp, opts, allocator)
				if rerr == nil {
					defer tape.destroy_document(&rdoc)
					rr := tape.Reader{doc = &rdoc}
					if row0, rp := tape.element(rr, tape.ROOT, 0); rp == .Found {
						cnt, lp, lerr := tape.length(rr, row0, allocator)
						if lerr != nil { return lerr }
						if lp == .Found { num_cols = int(cnt) }
					}
				} else if _, is_ae := rerr.(runtime.Allocator_Error); is_ae {
					return rerr
				}
			}
		}
		if _, is_ae := rec0.err.(runtime.Allocator_Error); is_ae {
			return rec0.err
		}
	}

	fmt_name := "csv" if sp == .Csv else ("tsv" if sp == .Tsv else "dsv")
	delim_bytes := [1]u8{delim}

	jb_byte(b, '{') or_return
	first := true
	if len(file_label) > 0 {
		jb_key(b, &first, "file") or_return
		jb_json_string(b, file_label) or_return
	}
	jb_key(b, &first, "format") or_return
	jb_json_string(b, fmt_name) or_return
	jb_key(b, &first, "size_bytes") or_return
	jb_u64(b, u64(len(src))) or_return
	jb_key(b, &first, "delimiter") or_return
	jb_json_string(b, string(delim_bytes[:])) or_return
	jb_key(b, &first, "has_header") or_return
	jb_bool(b, has_header) or_return
	jb_key(b, &first, "num_rows") or_return
	jb_i64(b, num_rows) or_return
	jb_key(b, &first, "num_columns") or_return
	jb_i64(b, i64(num_cols)) or_return
	jb_key(b, &first, "columns") or_return
	jb_byte(b, '[') or_return
	for h, hi in headers {
		if hi > 0 { jb_byte(b, ',') or_return }
		jb_json_string(b, h) or_return
	}
	jb_byte(b, ']') or_return
	jb_byte(b, '}') or_return
	return nil
}

@(private = "file", rodata)
INSPECT_FACT_NAMES := [tape.Fact_Kind]string{
	.Comment          = "comment",
	.Comment_Inline   = "comment_inline",
	.Comment_Foot     = "comment_foot",
	.Tag              = "tag",
	.Tag_Number       = "tag_number",
	.Anchor           = "anchor",
	.Alias            = "alias",
	.Instruction      = "instruction",
	.Instruction_Foot = "instruction_foot",
	.Doctype          = "doctype",
	.Directive        = "directive",
	.Attribute        = "attribute",
	.Namespace        = "namespace",
	.Style            = "style",
	.Name             = "name",
	.Content          = "content",
	.Absent           = "absent",
	.Template_Syntax  = "template_syntax",
	.Formula          = "formula",
	.Merge            = "merge",
	.Hidden           = "hidden",
}

@(private = "file")
inspect_kind_name :: proc "contextless" (k: tape.Kind) -> string {
	#partial switch k {
	case .Null:         return "null"
	case .False, .True: return "boolean"
	case .Number:       return "number"
	case .String:       return "string"
	case .Plain:        return "plain"
	case .Bytes:        return "bytes"
	case .Array:        return "array"
	case .Object:       return "object"
	}
	return "unknown"
}

@(private = "file")
inspect_doc_max_depth :: proc(doc: ^tape.Document, alloc: runtime.Allocator) -> (max_d: int, aerr: runtime.Allocator_Error) {
	if len(doc.nodes) == 0 { return 0, nil }
	ends := make([dynamic]u32, 0, 32, alloc)
	defer delete(ends)
	for i := u32(0); i < u32(len(doc.nodes)); i += 1 {
		for len(ends) > 0 && i >= ends[len(ends) - 1] {
			pop(&ends)
		}
		nd := doc.nodes[i]
		if nd.role == .Value && (nd.kind == .Array || nd.kind == .Object) {
			end_idx := i + nd.n if nd.n > 0 else i + 1
			append(&ends, end_idx) or_return
			if len(ends) > max_d { max_d = len(ends) }
		}
	}
	return max_d, nil
}

@(private = "file")
Inspect_Root_Meta :: struct {
	has_doc:    bool,
	root_kind:  tape.Kind,
	has_rows:   bool,
	num_rows:   u64,
	keys:       [dynamic]string,
	columns:    [dynamic]string,
}

@(private = "file")
inspect_root_meta_destroy :: proc(m: ^Inspect_Root_Meta, alloc: runtime.Allocator) {
	for s in m.keys { delete(s, alloc) }
	delete(m.keys)
	for s in m.columns { delete(s, alloc) }
	delete(m.columns)
}

@(private = "file")
inspect_collect_root_meta :: proc(m: ^Inspect_Root_Meta, doc: ^tape.Document, alloc: runtime.Allocator) -> runtime.Allocator_Error {
	m.has_doc = true
	if len(doc.nodes) == 0 {
		m.root_kind = .Null
		return nil
	}
	m.root_kind = doc.nodes[tape.ROOT].kind
	decode_scratch := make([dynamic]u8, 0, 128, alloc)
	defer delete(decode_scratch)
	r := tape.Reader{doc = doc}
	if m.root_kind == .Array {
		cnt, _, lerr := tape.length(r, tape.ROOT, alloc)
		if lerr != nil { return lerr }
		m.has_rows = true
		m.num_rows = u64(cnt)
		if elem0, ep := tape.element(r, tape.ROOT, 0); ep == .Found && doc.nodes[elem0].kind == .Object {
			it, _, cerr := tape.children(r, elem0, alloc)
			if cerr != nil { return cerr }
			defer tape.destroy_children(&it)
			for ci := 0; ci < 128; ci += 1 {
				k, _, np := tape.next_child(r, &it, .All)
				if np != .Found { break }
				ktok := doc.nodes[k] if k != tape.NO_NODE else tape.cell_key(r, it)
				ks, st := tape.decode_text_into(doc, ktok, &decode_scratch)
				if st == .Out_Of_Memory { return .Out_Of_Memory }
				cloned := strings.clone(ks if st == .Ok else "", alloc) or_return
				if _, perr := append(&m.columns, cloned); perr != nil {
					delete(cloned, alloc)
					return perr
				}
			}
		}
	} else if m.root_kind == .Object {
		it, _, cerr := tape.children(r, tape.ROOT, alloc)
		if cerr != nil { return cerr }
		defer tape.destroy_children(&it)
		for ki := 0; ki < 128; ki += 1 {
			k, _, np := tape.next_child(r, &it, .All)
			if np != .Found { break }
			ks, st := tape.decode_text_into(doc, k, &decode_scratch)
			if st == .Out_Of_Memory { return .Out_Of_Memory }
			cloned := strings.clone(ks if st == .Ok else "", alloc) or_return
			if _, perr := append(&m.keys, cloned); perr != nil {
				delete(cloned, alloc)
				return perr
			}
		}
	}
	return nil
}

@(private = "file")
inspect_generic_json :: proc(
	b: ^[dynamic]u8,
	src: []u8,
	entry: Format_Entry,
	spec: Spec,
	framing: Framing,
	opts: tape.Options,
	file_label: string,
	allocator: runtime.Allocator,
) -> tape.Error {
	fmt_name := entry.name
	if entry.id == .Json && framing == .Lines {
		fmt_name = "ndjson"
	} else if entry.id == .Json && framing == .Seq {
		fmt_name = "json-seq"
	}

	meta := Inspect_Root_Meta{
		keys    = make([dynamic]string, 0, 0, allocator),
		columns = make([dynamic]string, 0, 0, allocator),
	}
	defer inspect_root_meta_destroy(&meta, allocator)

	num_docs: u64 = 0
	total_nodes: u64 = 0
	max_depth := 0
	present := tape.Facts{}

	tf, is_tf := to_tape_framing(framing)
	use_framed := (is_tf && (framing == .Lines || framing == .Seq || framing == .Concatenated)) || (entry.family == .Yaml && framing == .Single)
	if use_framed {
		if entry.family == .Yaml && framing == .Single {
			tf = .Concatenated
		}
		dem, dem_owned, dem_err := prepare_demand(nil, true, allocator)
		if dem_err != nil { return dem_err }
		defer if dem_owned { tape.destroy_demand(&dem) }

		recs, oerr := records_open(src, spec, tf, opts, nil, allocator)
		if oerr != nil { return oerr }
		defer tape.destroy_records(recs)

		batch_r: [16]tape.Record
		batch_d: [16]tape.Document
		for {
			n := tape.records_scan(recs, &dem, batch_r[:], batch_d[:], allocator = allocator)
			for i in 0 ..< n {
				d := &batch_d[i]
				if num_docs == 0 {
					if merr := inspect_collect_root_meta(&meta, d, allocator); merr != nil {
						for j in i ..< n { tape.destroy_document(&batch_d[j]) }
						return merr
					}
				}
				num_docs += 1
				total_nodes += u64(len(d.nodes))
				present += d.present
				dd, derr := inspect_doc_max_depth(d, allocator)
				if derr != nil {
					for j in i ..< n { tape.destroy_document(&batch_d[j]) }
					return derr
				}
				if dd > max_depth { max_depth = dd }
				tape.destroy_document(d)
			}
			if recs.err != nil { return recs.err }
			if n == 0 { break }
		}
	} else {
		doc, berr := build(src, spec, opts, allocator)
		if berr != nil { return berr }
		defer tape.destroy_document(&doc)
		if merr := inspect_collect_root_meta(&meta, &doc, allocator); merr != nil {
			return merr
		}
		num_docs = 1
		total_nodes = u64(len(doc.nodes))
		present = doc.present
		dd, derr := inspect_doc_max_depth(&doc, allocator)
		if derr != nil { return derr }
		max_depth = dd
	}

	jb_byte(b, '{') or_return
	first := true
	if len(file_label) > 0 {
		jb_key(b, &first, "file") or_return
		jb_json_string(b, file_label) or_return
	}
	jb_key(b, &first, "format") or_return
	jb_json_string(b, fmt_name) or_return
	jb_key(b, &first, "size_bytes") or_return
	jb_u64(b, u64(len(src))) or_return
	jb_key(b, &first, "num_documents") or_return
	jb_u64(b, num_docs) or_return
	jb_key(b, &first, "root_kind") or_return
	jb_json_string(b, inspect_kind_name(meta.root_kind) if meta.has_doc else "empty") or_return
	jb_key(b, &first, "node_count") or_return
	jb_u64(b, total_nodes) or_return
	jb_key(b, &first, "max_depth") or_return
	jb_u64(b, u64(max_depth)) or_return
	if meta.has_rows {
		jb_key(b, &first, "num_rows") or_return
		jb_u64(b, meta.num_rows) or_return
		if len(meta.columns) > 0 {
			jb_key(b, &first, "columns") or_return
			jb_byte(b, '[') or_return
			for c, ci in meta.columns {
				if ci > 0 { jb_byte(b, ',') or_return }
				jb_json_string(b, c) or_return
			}
			jb_byte(b, ']') or_return
		}
	} else if meta.has_doc && meta.root_kind == .Object {
		jb_key(b, &first, "keys") or_return
		jb_byte(b, '[') or_return
		for k, ki in meta.keys {
			if ki > 0 { jb_byte(b, ',') or_return }
			jb_json_string(b, k) or_return
		}
		jb_byte(b, ']') or_return
	}
	jb_key(b, &first, "facts") or_return
	jb_byte(b, '[') or_return
	fi := 0
	for fk in tape.Fact_Kind {
		if fk in present {
			if fi > 0 { jb_byte(b, ',') or_return }
			jb_json_string(b, INSPECT_FACT_NAMES[fk]) or_return
			fi += 1
		}
	}
	jb_byte(b, ']') or_return
	jb_byte(b, '}') or_return
	return nil
}

// Inspects `src` (in format `spec`) and emits a compact JSON metadata summary owned by `allocator`.
// Supports Apache Parquet, Apache Arrow IPC File/Stream, Excel (XLSX), OpenDocument (ODS), and CSV/TSV/DSV natively;
// when `allow_generic` is true, inspects all other supported formats (JSON, YAML, TOML, XML, HTML, CBOR, MessagePack, dotenv, INI, HCL, etc.).
@(require_results)
inspect_to_json :: proc(
	src: []u8,
	spec: Spec,
	opts := tape.Options{},
	file_label := "",
	allocator := context.allocator,
	allow_generic := false,
	framing := Framing.Single,
) -> (json_bytes: []u8, err: Inspect_Error) {
	entry, ok := entry_of_spec(spec)
	if !ok {
		return nil, tape.Error(tape.Bad_Option{"spec"})
	}
	buf := make([dynamic]u8, 0, 512, allocator)
	defer if err != nil {
		delete(buf)
	}

	terr: tape.Error
	#partial switch s in spec {
	case parquet.Spec:
		terr = inspect_parquet_json(&buf, src, opts, file_label, allocator)
	case arrow.Spec:
		terr = inspect_arrow_json(&buf, src, opts, file_label, allocator)
	case sheet.Spec:
		terr = inspect_sheet_json(&buf, src, s, opts, file_label, allocator)
	case dsv.Spec:
		terr = inspect_dsv_json(&buf, src, s, opts, file_label, allocator)
	case:
		if !allow_generic {
			return nil, Inspect_Unsupported{format_name = entry.name}
		}
		terr = inspect_generic_json(&buf, src, entry, spec, framing, opts, file_label, allocator)
	}
	if terr != nil {
		return nil, terr
	}
	shrink(&buf)
	return buf[:], nil
}
