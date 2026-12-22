package engine

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import "stury:formats/arrow"
import "stury:formats/dsv"
import "stury:lib/base/spell"
import "stury:formats/bstury"
import "stury:lib/core/tape"
import "stury:formats/parquet"
import "stury:formats/sheet"

// Metadata inspection dispatch (`inspect_to_json`) for Apache Parquet, Apache Arrow IPC,
// Excel (XLSX), OpenDocument Spreadsheet (ODS), delimited (CSV / TSV / DSV), and all other supported formats.
// Zero `core:os`, zero `context.temp_allocator`, zero mutable globals.

// Compact JSON serialization helpers (zero `context.temp_allocator`), shared with `capi`.
@(optimization_mode = "favor_size")
jb_str :: proc(b: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	if len(s) == 0 { return nil }
	_, err := append(b, ..transmute([]u8)s)
	return err
}

@(optimization_mode = "favor_size")
jb_byte :: proc(b: ^[dynamic]u8, c: u8) -> runtime.Allocator_Error {
	_, err := append(b, c)
	return err
}

@(optimization_mode = "favor_size")
jb_i64 :: proc(b: ^[dynamic]u8, v: i64) -> runtime.Allocator_Error {
	tmp: [24]u8
	k := spell.put_i64(raw_data(tmp[:]), v)
	return jb_str(b, string(tmp[:k]))
}

@(optimization_mode = "favor_size")
jb_u64 :: proc(b: ^[dynamic]u8, v: u64) -> runtime.Allocator_Error {
	tmp: [24]u8
	k := spell.put_u64(raw_data(tmp[:]), v)
	return jb_str(b, string(tmp[:k]))
}

@(private = "file", optimization_mode = "favor_size")
jb_bool :: proc(b: ^[dynamic]u8, v: bool) -> runtime.Allocator_Error {
	return jb_str(b, "true" if v else "false")
}

@(optimization_mode = "favor_size")
jb_json_string :: proc(b: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	if utf8.valid_string(s) {
		return append_json_string(b, s)
	}
	jb_byte(b, '"') or_return
	start := 0
	for i := 0; i < len(s); {
		r, w := utf8.decode_rune_in_string(s[i:])
		if r == utf8.RUNE_ERROR && w == 1 {
			spell.append_quoted_escaped(b, s[start:i], '"', escape_del = true, emit_quotes = false) or_return
			jb_str(b, `\uFFFD`) or_return
			i += 1
			start = i
		} else {
			i += w
		}
	}
	spell.append_quoted_escaped(b, s[start:], '"', escape_del = true, emit_quotes = false) or_return
	return jb_byte(b, '"')
}

// Exact encoded byte length produced by `jb_json_string(b, s)` (including `\uFFFD` for invalid UTF-8 bytes).
@(optimization_mode = "favor_size")
jb_json_string_len :: proc "contextless" (s: string) -> u64 {
	total := u64(2)
	for i := 0; i < len(s); {
		b := s[i]
		if b < 0x80 {
			switch b {
			case '"', '\\', '\b', '\f', '\n', '\r', '\t': total += 2
			case: total += 6 if (b < 0x20 || b == 0x7f) else 1
			}
			i += 1
			continue
		}
		r, w := utf8.decode_rune_in_string(s[i:])
		if r == utf8.RUNE_ERROR && w == 1 {
			total += 6 // `\uFFFD`
			i += 1
		} else {
			total += u64(w)
			i += w
		}
	}
	return total
}

@(optimization_mode = "favor_size")
jb_key :: proc(b: ^[dynamic]u8, first: ^bool, key: string) -> runtime.Allocator_Error {
	if !first^ {
		jb_byte(b, ',') or_return
	}
	first^ = false
	jb_json_string(b, key) or_return
	return jb_byte(b, ':')
}

@(optimization_mode = "favor_size")
jb_field_str :: proc(b: ^[dynamic]u8, first: ^bool, key, val: string) -> runtime.Allocator_Error {
	jb_key(b, first, key) or_return
	return jb_json_string(b, val)
}

@(private = "file", optimization_mode = "favor_size")
jb_field_opt_str :: proc(b: ^[dynamic]u8, first: ^bool, key: string, has: bool, val: string) -> runtime.Allocator_Error {
	jb_key(b, first, key) or_return
	return jb_json_string(b, val) if has else jb_str(b, "null")
}

@(private = "file", optimization_mode = "favor_size")
jb_field_i64 :: proc(b: ^[dynamic]u8, first: ^bool, key: string, val: i64) -> runtime.Allocator_Error {
	jb_key(b, first, key) or_return
	return jb_i64(b, val)
}

@(private = "file", optimization_mode = "favor_size")
jb_field_opt_i64 :: proc(b: ^[dynamic]u8, first: ^bool, key: string, has: bool, val: i64) -> runtime.Allocator_Error {
	jb_key(b, first, key) or_return
	return jb_i64(b, val) if has else jb_str(b, "null")
}

@(optimization_mode = "favor_size")
jb_field_u64 :: proc(b: ^[dynamic]u8, first: ^bool, key: string, val: u64) -> runtime.Allocator_Error {
	jb_key(b, first, key) or_return
	return jb_u64(b, val)
}

@(private = "file", optimization_mode = "favor_size")
jb_field_bool :: proc(b: ^[dynamic]u8, first: ^bool, key: string, val: bool) -> runtime.Allocator_Error {
	jb_key(b, first, key) or_return
	return jb_bool(b, val)
}

@(optimization_mode = "favor_size")
jb_steps :: proc(b: ^[dynamic]u8, steps: []tape.Step) -> runtime.Allocator_Error {
	jb_byte(b, '[') or_return
	for s, i in steps {
		if i > 0 { jb_byte(b, ',') or_return }
		#partial switch v in s {
		case tape.Name:  jb_json_string(b, string(v)) or_return
		case tape.Index: jb_i64(b, i64(v)) or_return
		case tape.All:   jb_json_string(b, "*") or_return
		case:            jb_str(b, "null") or_return
		}
	}
	return jb_byte(b, ']')
}

@(private = "file", optimization_mode = "favor_size")
jb_field_str_array :: proc(b: ^[dynamic]u8, first: ^bool, key: string, items: []string) -> runtime.Allocator_Error {
	jb_key(b, first, key) or_return
	jb_byte(b, '[') or_return
	for s, i in items {
		if i > 0 { jb_byte(b, ',') or_return }
		jb_json_string(b, s) or_return
	}
	return jb_byte(b, ']')
}

@(private = "file", optimization_mode = "favor_size")
jb_open_inspect :: proc(b: ^[dynamic]u8, first: ^bool, file_label, fmt_name: string, size_bytes: int) -> runtime.Allocator_Error {
	jb_byte(b, '{') or_return
	first^ = true
	if len(file_label) > 0 {
		jb_field_str(b, first, "file", file_label) or_return
	}
	jb_field_str(b, first, "format", fmt_name) or_return
	return jb_field_u64(b, first, "size_bytes", u64(size_bytes))
}

@(private = "file", rodata)
PARQUET_PHYS_NAMES := [parquet.Physical_Type]string {
	.Boolean = "BOOLEAN", .Int32 = "INT32", .Int64 = "INT64", .Int96 = "INT96",
	.Float = "FLOAT", .Double = "DOUBLE", .Byte_Array = "BYTE_ARRAY", .Fixed_Len_Byte_Array = "FIXED_LEN_BYTE_ARRAY",
}

@(private = "file", rodata)
PARQUET_ENC_NAMES := #sparse[parquet.Encoding]string {
	.Plain = "PLAIN", .Plain_Dictionary = "PLAIN_DICTIONARY", .Rle = "RLE", .Bit_Packed = "BIT_PACKED",
	.Delta_Binary_Packed = "DELTA_BINARY_PACKED", .Delta_Length_Byte_Array = "DELTA_LENGTH_BYTE_ARRAY",
	.Delta_Byte_Array = "DELTA_BYTE_ARRAY", .Rle_Dictionary = "RLE_DICTIONARY", .Byte_Stream_Split = "BYTE_STREAM_SPLIT",
}

@(private = "file", rodata)
PARQUET_CODEC_NAMES := [parquet.Compression_Codec]string {
	.Uncompressed = "UNCOMPRESSED", .Snappy = "SNAPPY", .Gzip = "GZIP", .Lzo = "LZO",
	.Brotli = "BROTLI", .Lz4 = "LZ4", .Zstd = "ZSTD", .Lz4_Raw = "LZ4_RAW",
}

@(private = "file", rodata)
ARROW_CODEC_NAMES := [arrow.Compression_Codec]string {
	.None = "none", .LZ4_Frame = "lz4_frame", .Zstd = "zstd",
}

@(private = "file", rodata)
SHEET_STATE_NAMES := [sheet.Sheet_State]string {
	.Visible = "visible", .Hidden = "hidden", .Very_Hidden = "very_hidden",
}

@(private = "file", optimization_mode = "favor_size")
enum_name :: proc "contextless" (tbl: ^$A, v: $E, fallback: string) -> string {
	idx := int(v)
	if idx >= 0 && idx < len(tbl) {
		if s := tbl[v]; len(s) > 0 { return s }
	}
	return fallback
}

@(private = "file", optimization_mode = "favor_size")
jb_parquet_encodings :: proc(b: ^[dynamic]u8, first: ^bool, encs: []parquet.Encoding) -> runtime.Allocator_Error {
	jb_key(b, first, "encodings") or_return
	jb_byte(b, '[') or_return
	for enc, ei in encs {
		if ei > 0 { jb_byte(b, ',') or_return }
		jb_json_string(b, enum_name(&PARQUET_ENC_NAMES, enc, "UNKNOWN")) or_return
	}
	return jb_byte(b, ']')
}

@(private = "file", optimization_mode = "favor_size")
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

	first: bool
	jb_open_inspect(b, &first, file_label, "parquet", len(src)) or_return
	jb_field_i64(b, &first, "format_version", i64(info.format_version)) or_return
	jb_field_opt_str(b, &first, "created_by", len(info.created_by) > 0, info.created_by) or_return
	jb_field_i64(b, &first, "num_rows", info.num_rows) or_return
	jb_field_i64(b, &first, "num_row_groups", i64(len(info.row_groups))) or_return
	jb_field_i64(b, &first, "total_compressed_bytes", info.total_compressed_bytes) or_return
	jb_field_i64(b, &first, "total_uncompressed_bytes", info.total_uncompressed_bytes) or_return

	jb_key(b, &first, "columns") or_return
	jb_byte(b, '[') or_return
	for &c, ci in info.columns {
		if ci > 0 { jb_byte(b, ',') or_return }
		jb_byte(b, '{') or_return
		cf := true
		jb_field_str(b, &cf, "path", c.path) or_return
		jb_field_str(b, &cf, "physical_type", enum_name(&PARQUET_PHYS_NAMES, c.phys_type, "UNKNOWN")) or_return
		jb_field_opt_str(b, &cf, "logical_type", len(c.logical_type) > 0, c.logical_type) or_return
		jb_field_bool(b, &cf, "nullable", c.nullable) or_return
		jb_field_bool(b, &cf, "repeated", c.repeated) or_return
		jb_field_i64(b, &cf, "num_values", c.num_values) or_return
		jb_field_opt_i64(b, &cf, "null_count", c.has_null_count, c.null_count) or_return
		jb_field_i64(b, &cf, "compressed_bytes", c.total_compressed_bytes) or_return
		jb_field_i64(b, &cf, "uncompressed_bytes", c.total_uncompressed_bytes) or_return
		jb_parquet_encodings(b, &cf, c.encodings) or_return
		jb_field_str(b, &cf, "codec", enum_name(&PARQUET_CODEC_NAMES, c.codec, "UNKNOWN")) or_return
		jb_field_opt_str(b, &cf, "min", c.has_min, c.min_value) or_return
		jb_field_opt_str(b, &cf, "max", c.has_max, c.max_value) or_return
		jb_byte(b, '}') or_return
	}
	jb_byte(b, ']') or_return

	jb_key(b, &first, "row_groups") or_return
	jb_byte(b, '[') or_return
	for &rg, rgi in info.row_groups {
		if rgi > 0 { jb_byte(b, ',') or_return }
		jb_byte(b, '{') or_return
		rf := true
		jb_field_i64(b, &rf, "index", i64(rgi)) or_return
		jb_field_i64(b, &rf, "num_rows", rg.num_rows) or_return
		jb_field_i64(b, &rf, "compressed_bytes", rg.compressed_size) or_return
		jb_field_i64(b, &rf, "uncompressed_bytes", rg.total_byte_size) or_return
		jb_key(b, &rf, "columns") or_return
		jb_byte(b, '[') or_return
		for &cc, cci in rg.columns {
			if cci > 0 { jb_byte(b, ',') or_return }
			jb_byte(b, '{') or_return
			ccf := true
			jb_field_str(b, &ccf, "path", info.columns[cci].path if cci < len(info.columns) else "") or_return
			jb_field_str(b, &ccf, "physical_type", enum_name(&PARQUET_PHYS_NAMES, cc.phys_type, "UNKNOWN")) or_return
			jb_field_str(b, &ccf, "codec", enum_name(&PARQUET_CODEC_NAMES, cc.codec, "UNKNOWN")) or_return
			jb_parquet_encodings(b, &ccf, cc.encodings) or_return
			jb_field_i64(b, &ccf, "num_values", cc.num_values) or_return
			jb_field_opt_i64(b, &ccf, "null_count", cc.has_null_count, cc.null_count) or_return
			jb_field_i64(b, &ccf, "compressed_bytes", cc.compressed_size) or_return
			jb_field_i64(b, &ccf, "uncompressed_bytes", cc.uncompressed_size) or_return
			jb_field_i64(b, &ccf, "data_page_offset", cc.data_page_offset) or_return
			jb_field_opt_i64(b, &ccf, "dictionary_page_offset", cc.has_dictionary_page, cc.dictionary_page_offset) or_return
			jb_field_opt_str(b, &ccf, "min", cc.has_min, cc.min_value) or_return
			jb_field_opt_str(b, &ccf, "max", cc.has_max, cc.max_value) or_return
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
		jb_field_str(b, &kvf, kv.key, kv.value) or_return
	}
	jb_byte(b, '}') or_return
	jb_byte(b, '}') or_return
	return nil
}

@(private = "file", optimization_mode = "favor_size")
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

	first: bool
	jb_open_inspect(b, &first, file_label, "arrow" if info.is_file else "arrow:stream", len(src)) or_return
	jb_field_bool(b, &first, "is_file", info.is_file) or_return
	jb_field_i64(b, &first, "num_rows", info.num_rows) or_return
	jb_field_i64(b, &first, "num_batches", i64(len(info.batches))) or_return

	jb_key(b, &first, "columns") or_return
	jb_byte(b, '[') or_return
	for &c, ci in info.columns {
		if ci > 0 { jb_byte(b, ',') or_return }
		jb_byte(b, '{') or_return
		cf := true
		jb_field_str(b, &cf, "name", c.name) or_return
		jb_field_str(b, &cf, "type", c.type_name) or_return
		jb_field_bool(b, &cf, "nullable", c.nullable) or_return
		jb_field_i64(b, &cf, "null_count", c.null_count) or_return
		jb_field_i64(b, &cf, "children", i64(c.child_count)) or_return
		jb_byte(b, '}') or_return
	}
	jb_byte(b, ']') or_return

	jb_key(b, &first, "batches") or_return
	jb_byte(b, '[') or_return
	for &rb, bi in info.batches {
		if bi > 0 { jb_byte(b, ',') or_return }
		jb_byte(b, '{') or_return
		bf := true
		jb_field_i64(b, &bf, "index", i64(bi)) or_return
		jb_field_i64(b, &bf, "num_rows", rb.num_rows) or_return
		jb_field_u64(b, &bf, "body_length", rb.body_length) or_return
		jb_field_str(b, &bf, "compression", enum_name(&ARROW_CODEC_NAMES, rb.compression, "unknown")) or_return
		jb_byte(b, '}') or_return
	}
	jb_byte(b, ']') or_return
	jb_byte(b, '}') or_return
	return nil
}

@(private = "file", optimization_mode = "favor_size")
inspect_sheet_json :: proc(
	b: ^[dynamic]u8,
	src: []u8,
	sp: sheet.Spec,
	opts: tape.Options,
	file_label: string,
	allocator: runtime.Allocator,
	path_hint := "",
) -> tape.Error {
	info, serr := sheet.inspect(src, sp, opts, allocator)
	if serr != nil {
		return serr
	}
	defer sheet.workbook_info_destroy(&info)

	first: bool
	hint := path_hint if path_hint != "" else file_label
	is_xlsm := sp == .Xlsx && (info.has_macros || info.is_macro_enabled || (len(hint) >= 5 && strings.equal_fold(hint[len(hint) - 5:], ".xlsm")))
	fmt_name := "xlsm" if is_xlsm else ("xlsx" if sp == .Xlsx else "ods")
	jb_open_inspect(b, &first, file_label, fmt_name, len(src)) or_return
	jb_field_bool(b, &first, "date_1904", info.date_1904) or_return
	jb_field_bool(b, &first, "has_macros", info.has_macros) or_return
	jb_field_bool(b, &first, "has_calc_chain", info.has_calc_chain) or_return
	jb_field_i64(b, &first, "pivot_cache_count", i64(info.pivot_cache_count)) or_return
	jb_field_bool(b, &first, "full_calc_on_load", info.full_calc_on_load) or_return
	if len(info.defined_names) > 0 {
		jb_key(b, &first, "defined_names") or_return
		jb_byte(b, '[') or_return
		for dn, di in info.defined_names {
			if di > 0 { jb_byte(b, ',') or_return }
			jb_byte(b, '{') or_return
			df := true
			jb_field_str(b, &df, "name", dn.name) or_return
			jb_field_str(b, &df, "value", dn.value) or_return
			if dn.local_sheet_id >= 0 {
				jb_field_i64(b, &df, "local_sheet_id", i64(dn.local_sheet_id)) or_return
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
		jb_field_str(b, &sf, "name", sh.name) or_return
		jb_field_i64(b, &sf, "index", i64(sh.index)) or_return
		jb_field_str(b, &sf, "state", enum_name(&SHEET_STATE_NAMES, sh.state, "visible")) or_return
		jb_field_bool(b, &sf, "hidden", sh.hidden) or_return
		jb_field_i64(b, &sf, "row_count", i64(sh.row_count)) or_return
		jb_field_i64(b, &sf, "col_count", i64(sh.col_count)) or_return
		jb_field_i64(b, &sf, "hidden_row_count", i64(sh.hidden_row_count)) or_return
		jb_field_i64(b, &sf, "hidden_col_count", i64(sh.hidden_col_count)) or_return
		jb_field_str_array(b, &sf, "headers", sh.headers) or_return
		jb_field_bool(b, &sf, "has_formulas", sh.has_formulas) or_return
		jb_field_i64(b, &sf, "missing_cached_formulas", i64(sh.missing_cached_formulas)) or_return
		jb_field_i64(b, &sf, "error_cell_count", i64(sh.error_cell_count)) or_return
		jb_field_i64(b, &sf, "merge_count", i64(sh.merge_count)) or_return
		jb_field_i64(b, &sf, "comment_count", i64(sh.comment_count)) or_return
		jb_field_i64(b, &sf, "data_validation_count", i64(sh.data_validation_count)) or_return
		jb_field_bool(b, &sf, "has_auto_filter", sh.has_auto_filter) or_return
		if len(sh.auto_filter_ref) > 0 {
			jb_field_str(b, &sf, "auto_filter_ref", sh.auto_filter_ref) or_return
		}
		if len(sh.tables) > 0 {
			jb_key(b, &sf, "tables") or_return
			jb_byte(b, '[') or_return
			for tbl, ti in sh.tables {
				if ti > 0 { jb_byte(b, ',') or_return }
				jb_byte(b, '{') or_return
				tf := true
				jb_field_str(b, &tf, "name", tbl.name) or_return
				if len(tbl.display_name) > 0 && tbl.display_name != tbl.name {
					jb_field_str(b, &tf, "display_name", tbl.display_name) or_return
				}
				jb_field_str(b, &tf, "ref", tbl.ref) or_return
				jb_field_i64(b, &tf, "header_row_count", i64(tbl.header_row_count)) or_return
				jb_field_i64(b, &tf, "totals_row_count", i64(tbl.totals_row_count)) or_return
				jb_field_str_array(b, &tf, "columns", tbl.columns) or_return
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

@(private = "file", optimization_mode = "favor_size")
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
	delim := dsv.spec_delimiter(sp, dopts.delimiter)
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
	for i in 0 ..< n {
		if buf[i].err != nil {
			return buf[i].err
		}
	}
	if rec.err != nil {
		return rec.err
	}
	num_rows := i64(rec.index)
	if !has_header && num_cols == 0 && rec.width > 0 {
		num_cols = rec.width
	}

	fmt_name := "csv" if sp == .Csv else ("tsv" if sp == .Tsv else "dsv")
	delim_bytes := [1]u8{delim}

	first: bool
	jb_open_inspect(b, &first, file_label, fmt_name, len(src)) or_return
	jb_field_str(b, &first, "delimiter", string(delim_bytes[:])) or_return
	jb_field_bool(b, &first, "has_header", has_header) or_return
	jb_field_i64(b, &first, "num_rows", num_rows) or_return
	jb_field_i64(b, &first, "num_columns", i64(num_cols)) or_return
	jb_field_str_array(b, &first, "columns", headers[:]) or_return
	jb_byte(b, '}') or_return
	return nil
}

@(rodata)
FACT_NAMES := [tape.Fact_Kind]string{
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
	.Link             = "link",
	.Table            = "table",
	.Defined_Name     = "defined_name",
	.Auto_Filter      = "auto_filter",
}

@(private = "file", rodata)
INSPECT_KIND_NAMES := [tape.Kind]string {
	.Null = "null", .False = "boolean", .True = "boolean", .Number = "number",
	.Bytes = "bytes", .String = "string", .Plain = "plain", .Array = "array", .Object = "object", .End = "unknown",
}

@(private = "file", optimization_mode = "favor_size")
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
	root_kind:      tape.Kind,
	num_rows:       u64,
	keys:           [dynamic]string,
	columns:        [dynamic]string,
	keys_truncated: bool,
}

@(private = "file", optimization_mode = "favor_size")
inspect_root_meta_destroy :: proc(m: ^Inspect_Root_Meta, alloc: runtime.Allocator) {
	for s in m.keys { delete(s, alloc) }
	delete(m.keys)
	for s in m.columns { delete(s, alloc) }
	delete(m.columns)
}

@(private = "file", optimization_mode = "favor_size")
inspect_collect_obj_keys :: proc(dst: ^[dynamic]string, r: tape.Reader, obj: tape.Node_Index, scratch: ^[dynamic]u8, alloc: runtime.Allocator) -> (truncated: bool, err: runtime.Allocator_Error) {
	it, _, cerr := tape.children(r, obj, alloc)
	if cerr != nil { return false, cerr }
	defer tape.destroy_children(&it)
	for i in 0 ..= 128 {
		k, _, np := tape.next_child(r, &it, .All)
		if np != .Found { break }
		if i == 128 { return true, nil }
		ktok := r.doc.nodes[k] if k != tape.NO_NODE else tape.cell_key(r, it)
		ks, st := tape.decode_text_into(r.doc, ktok, scratch)
		if st == .Out_Of_Memory { return false, .Out_Of_Memory }
		cloned := strings.clone(ks if st == .Ok else "", alloc) or_return
		if _, perr := append(dst, cloned); perr != nil {
			delete(cloned, alloc)
			return false, perr
		}
	}
	return false, nil
}

@(private = "file", optimization_mode = "favor_size")
inspect_collect_root_meta :: proc(m: ^Inspect_Root_Meta, doc: ^tape.Document, alloc: runtime.Allocator) -> runtime.Allocator_Error {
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
		m.num_rows = u64(cnt)
		if elem0, ep := tape.element(r, tape.ROOT, 0); ep == .Found && doc.nodes[elem0].kind == .Object {
			m.keys_truncated = inspect_collect_obj_keys(&m.columns, r, elem0, &decode_scratch, alloc) or_return
		}
	} else if m.root_kind == .Object {
		m.keys_truncated = inspect_collect_obj_keys(&m.keys, r, tape.ROOT, &decode_scratch, alloc) or_return
	}
	return nil
}

@(private = "file", optimization_mode = "favor_size")
jb_root_meta_and_facts :: proc(b: ^[dynamic]u8, first: ^bool, has_docs: bool, meta: ^Inspect_Root_Meta, present: tape.Facts) -> runtime.Allocator_Error {
	if has_docs && meta.root_kind == .Array {
		jb_field_u64(b, first, "num_rows", meta.num_rows) or_return
		if len(meta.columns) > 0 {
			jb_field_str_array(b, first, "columns", meta.columns[:]) or_return
			if meta.keys_truncated { jb_field_bool(b, first, "columns_truncated", true) or_return }
		}
	} else if has_docs && meta.root_kind == .Object {
		jb_field_str_array(b, first, "keys", meta.keys[:]) or_return
		if meta.keys_truncated { jb_field_bool(b, first, "keys_truncated", true) or_return }
	}
	jb_key(b, first, "facts") or_return
	jb_byte(b, '[') or_return
	fi := 0
	for fk in tape.Fact_Kind {
		if fk in present {
			if fi > 0 { jb_byte(b, ',') or_return }
			jb_json_string(b, FACT_NAMES[fk]) or_return
			fi += 1
		}
	}
	jb_byte(b, ']') or_return
	jb_byte(b, '}') or_return
	return nil
}

@(private = "file", optimization_mode = "favor_size")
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
		Scan_Ctx :: struct {
			meta:        ^Inspect_Root_Meta,
			num_docs:    ^u64,
			total_nodes: ^u64,
			max_depth:   ^int,
			present:     ^tape.Facts,
			alloc:       runtime.Allocator,
		}
		sctx := Scan_Ctx{&meta, &num_docs, &total_nodes, &max_depth, &present, allocator}
		on_doc :: proc(raw: rawptr, d: ^tape.Document) -> (stop: bool, err: tape.Error) {
			c := (^Scan_Ctx)(raw)
			if c.num_docs^ == 0 {
				if merr := inspect_collect_root_meta(c.meta, d, c.alloc); merr != nil {
					return false, merr
				}
			}
			c.num_docs^ += 1
			c.total_nodes^ += u64(len(d.nodes))
			c.present^ += d.present
			dd, derr := inspect_doc_max_depth(d, c.alloc)
			if derr != nil {
				return false, derr
			}
			if dd > c.max_depth^ { c.max_depth^ = dd }
			return false, nil
		}
		scan_all_records(src, spec, tf, opts, allocator, &sctx, on_doc) or_return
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

	first: bool
	jb_open_inspect(b, &first, file_label, fmt_name, len(src)) or_return
	jb_field_u64(b, &first, "num_documents", num_docs) or_return
	jb_field_str(b, &first, "root_kind", enum_name(&INSPECT_KIND_NAMES, meta.root_kind, "unknown") if num_docs > 0 else "empty") or_return
	jb_field_u64(b, &first, "node_count", total_nodes) or_return
	jb_field_u64(b, &first, "max_depth", u64(max_depth)) or_return
	jb_root_meta_and_facts(b, &first, num_docs > 0, &meta, present) or_return
	return nil
}

@(private = "file", optimization_mode = "favor_size")
inspect_bstury_json :: proc(b: ^[dynamic]u8, src: []u8, opts: tape.Options, file_label: string, allocator: runtime.Allocator) -> tape.Error {
	lim := bstury.limits_from_budget(opts.budget)
	info, perr := bstury.peek(src, lim)
	if perr.kind != .None {
		return bstury.tape_error_of(perr)
	}
	stream, lerr := bstury.load_documents(src, {limits = lim, borrow = true, hash_seed = opts.seed}, allocator)
	if lerr.kind != .None {
		return bstury.tape_error_of(lerr)
	}
	defer bstury.destroy(&stream)

	meta: Inspect_Root_Meta
	defer inspect_root_meta_destroy(&meta, allocator)
	total_nodes := u64(0)
	max_depth := 0
	present: tape.Facts
	is_tabular := false
	has_archive := false
	for &ld, di in stream.docs {
		if di == 0 {
			inspect_collect_root_meta(&meta, &ld.document, allocator) or_return
			is_tabular = ld.meta.is_tabular
		}
		if ld.meta.has_archive { has_archive = true }
		total_nodes += u64(len(ld.document.nodes))
		present += ld.document.present
		dd, derr := inspect_doc_max_depth(&ld.document, allocator)
		if derr != nil { return derr }
		if dd > max_depth { max_depth = dd }
	}

	first: bool
	jb_open_inspect(b, &first, file_label, "bstury", len(src)) or_return
	jb_field_u64(b, &first, "version", u64(info.version)) or_return
	jb_field_u64(b, &first, "num_documents", u64(info.doc_count)) or_return
	jb_field_str(b, &first, "codec", "zstd" if info.codec == .Zstd else "none") or_return
	if orig, found := entry_of_tape_id(info.origin_format_id); found {
		jb_field_str(b, &first, "origin_format", orig.name) or_return
	} else {
		jb_key(b, &first, "origin_format") or_return
		jb_str(b, "null") or_return
	}
	framing_names := [bstury.Framing]string {
		.Single       = "single",
		.Lines        = "lines",
		.Seq          = "seq",
		.Elements     = "elements",
		.Members      = "members",
		.Concatenated = "concatenated",
	}
	jb_field_str(b, &first, "origin_framing", framing_names[info.origin_framing]) or_return
	jb_field_bool(b, &first, "is_tabular", is_tabular) or_return
	jb_field_bool(b, &first, "has_archive", has_archive) or_return
	jb_field_str(b, &first, "root_kind", enum_name(&INSPECT_KIND_NAMES, meta.root_kind, "unknown") if info.doc_count > 0 else "empty") or_return
	jb_field_u64(b, &first, "node_count", total_nodes) or_return
	jb_field_u64(b, &first, "max_depth", u64(max_depth)) or_return
	jb_root_meta_and_facts(b, &first, info.doc_count > 0, &meta, present) or_return
	return nil
}

// Inspects `src` (in format `spec`) and emits a compact JSON metadata summary owned by `allocator`.
// Supports Apache Parquet, Apache Arrow IPC File/Stream, Excel (XLSX), OpenDocument (ODS), CSV/TSV/DSV natively,
// and all other supported formats (JSON, YAML, TOML, XML, HTML, CBOR, MessagePack, dotenv, INI, HCL, etc.) generically.
@(require_results, optimization_mode = "favor_size")
inspect_to_json :: proc(
	src: []u8,
	spec: Spec,
	opts := tape.Options{},
	file_label := "",
	allocator := context.allocator,
	framing := Framing.Single,
	path_hint := "",
) -> (json_bytes: []u8, err: tape.Error) {
	entry, ok := entry_of_spec(spec)
	if !ok {
		return nil, tape.Bad_Option{"spec"}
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
		terr = inspect_sheet_json(&buf, src, s, opts, file_label, allocator, path_hint = path_hint)
	case dsv.Spec:
		terr = inspect_dsv_json(&buf, src, s, opts, file_label, allocator)
	case bstury.Spec:
		terr = inspect_bstury_json(&buf, src, opts, file_label, allocator)
	case:
		terr = inspect_generic_json(&buf, src, entry, spec, framing, opts, file_label, allocator)
	}
	if terr != nil {
		return nil, terr
	}
	shrink(&buf)
	return buf[:], nil
}
