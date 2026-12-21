package parquet

import "base:intrinsics"
import "base:runtime"
import "core:io"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Apache Parquet writer from any flat or nested `tape.Document` (Struct / 3-level List / Map).
// Supports UNCOMPRESSED, SNAPPY, GZIP, LZ4_RAW, and ZSTD compression, configurable row groups,
// RLE_DICTIONARY (strings, binary, ints, floats), DELTA_BINARY_PACKED (ints), parallel multi-RowGroup
// encoding, explicit schemas, `column_orders`, and per-row-group `Statistics`.

Write_Options :: ops_write.Options
Write_Error :: ops_write.Error

Encode_Options :: struct {
	row_group_rows:     int,               // rows per RowGroup (0 = default 65,536)
	codec:              Compression_Codec, // .Uncompressed, .Snappy, .Gzip, .Lz4_Raw, or .Zstd
	use_dictionary:     bool,              // enable RLE_DICTIONARY for string/binary/int/float leaves when cardinality wins
	use_delta:          bool,              // enable DELTA_BINARY_PACKED for INT32/INT64 leaves when beneficial
	schema:             []Schema_Element,  // optional explicit Parquet schema (nil = infer from document; dictates column order over `opts.sort_keys`)
	key_value_metadata: []Key_Value,       // optional footer key_value_metadata entries (e.g. ARROW:schema, geo)
	runner:             ^tape.Runner,      // optional thread pool for parallel multi-RowGroup encoding
}

// Recommended default encoding for CLI/engine Parquet output: Zstandard compression with dictionary + delta encoding.
DEFAULT_ENCODE_OPTIONS :: Encode_Options{
	codec          = .Zstd,
	use_dictionary = true,
	use_delta      = true,
}

@(private = "file")
valid_write_codec :: proc "contextless" (c: Compression_Codec) -> bool {
	return c == .Uncompressed || c == .Snappy || c == .Gzip || c == .Lz4_Raw || c == .Zstd
}

@(private)
DEFAULT_ROW_GROUP_ROWS :: 65_536

@(private, require_results)
check_write_options :: proc(spec: Spec, opts: Write_Options, enc: Encode_Options) -> Write_Error {
	if cerr := ops_write.check_options(u8(spec), u8(max(Spec)), opts, {.Sort_Keys, .Node}); cerr != nil {
		return cerr
	}
	if !valid_write_codec(enc.codec) {
		return tape.Bad_Option{"codec"}
	}
	if enc.row_group_rows < 0 {
		return tape.Bad_Option{"row_group_rows"}
	}
	return nil
}

@(require_results)
write :: proc(
	doc: ^tape.Document,
	spec := Spec.Parquet,
	opts := Write_Options{},
	enc := Encode_Options{},
	allocator := context.allocator,
) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	check_write_options(spec, opts, enc) or_return
	return ops_write.run_encode_out({}, false, doc, spec, opts, enc, allocator, write_doc_to_out)
}

@(require_results)
write_to :: proc(
	sink: io.Writer,
	doc: ^tape.Document,
	spec := Spec.Parquet,
	opts := Write_Options{},
	enc := Encode_Options{},
	allocator := context.allocator,
) -> (dropped: tape.Facts, err: Write_Error) {
	if sink.procedure == nil { return {}, tape.Bad_Option{"sink"} }
	check_write_options(spec, opts, enc) or_return
	_, dropped, err = ops_write.run_encode_out(sink, true, doc, spec, opts, enc, allocator, write_doc_to_out)
	return dropped, err
}

@(private)
destroy_row_groups :: proc(row_groups: ^[dynamic]Row_Group, a: runtime.Allocator) {
	for &rg in row_groups^ {
		destroy_written_row_group(&rg, a)
	}
	delete(row_groups^)
}

@(private, require_results)
build_flat_schema :: proc(inferred: []Col_Infer, a: runtime.Allocator) -> (schema: []Schema_Element, path_names: []string, err: runtime.Allocator_Error) {
	ncols := len(inferred)
	schema = make([]Schema_Element, 1 + ncols, a) or_return
	path_names, err = make([]string, ncols, a)
	if err != nil {
		delete(schema, a)
		return nil, nil, err
	}
	schema[0] = {
		name         = "schema",
		repetition   = .None,
		converted    = .None,
		num_children = i32(ncols),
		has_children = true,
	}
	for &inf, ci in inferred {
		path_names[ci] = inf.name
		se := Schema_Element{
			name       = inf.name,
			has_type   = true,
			phys_type  = inf.phys,
			repetition = .Optional if inf.nullable else .Required,
			converted  = .None,
		}
		if inf.date_kind != .None {
			apply_date_kind_to_schema_element(&se, inf.date_kind, inf.time_utc, inf.has_nanos)
		} else if inf.phys == .Byte_Array && inf.is_utf8 {
			se.converted = .Utf8
			se.logical = {kind = .String}
		} else if inf.phys == .Int64 && inf.num == .Uint {
			se.converted = .Uint_64
			se.logical = {kind = .Integer, bit_width = 64, is_signed = false}
		}
		schema[1 + ci] = se
	}
	return schema, path_names, nil
}

@(private)
Flat_Scratch :: struct {
	vals:         [dynamic]tape.Node_Index,
	dict:         Dict_Scratch,
	text:         [dynamic]u8,
	tw:           Thrift_Writer,
	page_buf:     [dynamic]u8,
	comp_scratch: [dynamic]u8,
	def_levels:   [dynamic]u32,
	def_rle:      [dynamic]u8,
}

@(private)
flat_scratch_init :: proc(fs: ^Flat_Scratch, rg_rows: int, a: runtime.Allocator) -> runtime.Allocator_Error {
	page_hint := rg_rows * 8 if rg_rows <= max(int) / 8 else 0
	fs.comp_scratch.allocator = a
	fs.def_levels.allocator = a
	fs.def_rle.allocator = a
	fs.page_buf = make([dynamic]u8, 0, page_hint, a) or_return
	fs.vals = make([dynamic]tape.Node_Index, 0, rg_rows, a) or_return
	if cap(fs.text) == 0 {
		fs.text = make([dynamic]u8, 0, 256, a) or_return
	}
	dict_scratch_init(&fs.dict, a)
	if cap(fs.tw.buf) == 0 {
		tw_init(&fs.tw, a)
	}
	return nil
}

@(private)
flat_scratch_destroy :: proc(fs: ^Flat_Scratch) {
	delete(fs.comp_scratch)
	delete(fs.page_buf)
	delete(fs.def_levels)
	delete(fs.def_rle)
	delete(fs.vals)
	delete(fs.text)
	dict_scratch_destroy(&fs.dict)
	tw_destroy(&fs.tw)
}

@(private, require_results)
encode_flat_row_group :: proc(
	out: ^ops_write.Out,
	file_pos: ^i64,
	doc: ^tape.Document,
	r: tape.Reader,
	rg_slice: []tape.Node_Index,
	schema: []Schema_Element,
	inferred: []Col_Infer,
	path_names: []string,
	enc: Encode_Options,
	uniform_tab: bool,
	has_tab: bool,
	tab_col_map: []int,
	tab_stride: tape.Node_Index,
	fs: ^Flat_Scratch,
	a: runtime.Allocator,
) -> (rg: Row_Group, err: Write_Error) {
	chunks := make([]Column_Chunk, len(inferred), a) or_return
	rg = Row_Group{columns = chunks, num_rows = i64(len(rg_slice)), file_offset = file_pos^}
	for &inf, ci in inferred {
		se := &schema[1 + ci]
		tci := tab_col_map[ci] if has_tab else -1
		cc := write_column_chunk(
			out, file_pos, doc, r, rg_slice, se, inf, path_names[ci:ci + 1],
			enc.codec, enc.use_dictionary, enc.use_delta, uniform_tab, tci, tab_stride,
			&fs.vals, &fs.dict, &fs.text, &fs.tw, &fs.page_buf, &fs.comp_scratch, &fs.def_levels, &fs.def_rle, a,
		) or_return
		rg.columns[ci] = cc
		rg.total_byte_size += cc.meta_data.total_uncompressed_size
		rg.total_compressed_size += cc.meta_data.total_compressed_size
		if out.err != nil { return rg, out.err }
	}
	return rg, nil
}

@(private, require_results)
write_flat_row_groups :: proc(
	out: ^ops_write.Out,
	file_pos: ^i64,
	row_groups: ^[dynamic]Row_Group,
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	rg_size: int,
	schema: []Schema_Element,
	inferred: []Col_Infer,
	path_names: []string,
	enc: Encode_Options,
	has_tab: bool,
	tab_tbl: ^tape.Table,
	tab_col_map: []int,
	tab_stride: tape.Node_Index,
	force_uniform: bool,
	fs: ^Flat_Scratch,
	a: runtime.Allocator,
	num_rows_out: ^i64 = nil,
) -> Write_Error {
	r := tape.Reader{doc = doc}
	for start := 0; start < len(rows); {
		rg_rows := min(rg_size, len(rows) - start)
		end := start + rg_rows
		uniform_tab := force_uniform || ops_write.is_uniform_tab_rows(doc, rows, start, end, has_tab, tab_tbl, tab_stride)
		rg, rerr := encode_flat_row_group(
			out, file_pos, doc, r, rows[start:end], schema, inferred, path_names,
			enc, uniform_tab, has_tab, tab_col_map, tab_stride, fs, a,
		)
		if rerr != nil {
			destroy_written_row_group(&rg, a)
			return rerr
		}
		if _, aerr := append(row_groups, rg); aerr != nil {
			destroy_written_row_group(&rg, a)
			return aerr
		}
		if num_rows_out != nil { num_rows_out^ += i64(rg_rows) }
		start = end
	}
	return nil
}

@(private, require_results)
write_parquet_footer :: proc(
	out: ^ops_write.Out,
	tw: ^Thrift_Writer,
	schema: []Schema_Element,
	num_rows: i64,
	row_groups: []Row_Group,
	key_value_metadata: []Key_Value = nil,
) -> Write_Error {
	fmd := File_Meta_Data{
		version            = 2,
		schema             = schema,
		num_rows           = num_rows,
		row_groups         = row_groups,
		key_value_metadata = key_value_metadata,
		created_by         = "stury",
	}
	tw_reset(tw)
	encode_file_meta_data(tw, &fmd)
	if tw.err != nil { return tw.err }
	if u64(len(tw.buf)) > u64(max(u32)) {
		return ops_write.Refused{0, .No_Spelling}
	}
	ops_write.put(out, tw.buf[:])
	flen: [4]u8 = ---
	intrinsics.unaligned_store((^u32le)(&flen[0]), u32le(u32(len(tw.buf))))
	ops_write.put(out, flen[:])
	ops_write.put(out, transmute([]u8)string(MAGIC))
	if out.err != nil { return out.err }
	return nil
}

@(private = "file")
write_doc_to_out :: proc(
	out: ^ops_write.Out,
	doc: ^tape.Document,
	_: Spec,
	opts: Write_Options,
	enc: Encode_Options,
	a: runtime.Allocator,
) -> (dropped: tape.Facts, err: Write_Error) {
	if doc == nil || len(doc.nodes) == 0 || u64(opts.node) >= u64(len(doc.nodes)) {
		return {}, ops_write.Refused{opts.node, .Not_A_Table}
	}
	if doc.format == nil {
		return {}, ops_write.Refused{opts.node, .No_Spelling}
	}
	root := opts.node
	rn := doc.nodes[root]
	if rn.role != .Value { return {}, tape.Bad_Option{"node"} }
	if rn.kind >= .Array && rn.spelling & tape.CONTAINER_PARTIAL != 0 {
		return {}, ops_write.Refused{root, .Partial}
	}

	// Detect `Tabular_Ext` once upfront for row pre-sizing, schema inference, and positional column access.
	grouped: ops_write.Grouped_Doc
	eff_doc, eff_root, gerr := ops_write.group_doc_enter(&grouped, doc, root, a)
	if gerr != nil { return {}, gerr }
	defer {
		if err != nil { err = ops_write.group_doc_remap_err(&grouped, err) }
		ops_write.destroy_grouped_doc(&grouped, a)
	}
	tab_tbl_val, tab_keys, has_tab_tbl := tape.find_unique_table(eff_doc, eff_root)
	tab_tbl := &tab_tbl_val if has_tab_tbl else nil
	ern := eff_doc.nodes[eff_root]

	rows_hint := 1
	if ern.kind == .Array {
		if tab_tbl != nil {
			rows_hint = max(int(ern.n) / (int(tab_tbl.width) + 1), 16)
		} else {
			c_cnt := int(ern.spelling & tape.MAX_CHILDREN)
			rows_hint = c_cnt if c_cnt > 0 && c_cnt < int(tape.MAX_CHILDREN) else 64
		}
	}
	rows := ops_write.collect_table_rows(eff_doc, eff_root, a, rows_hint) or_return
	defer delete(rows)

	text_scratch := make([dynamic]u8, 0, 256, a) or_return
	defer delete(text_scratch)

	// Explicit Parquet schema (flat or nested Struct/List/Map).
	if len(enc.schema) > 0 {
		tree := validate_write_schema(enc.schema, a) or_return
		defer destroy_schema_tree(&tree)
		return write_nested_doc_to_out(out, eff_doc, rows[:], enc.schema, &tree, enc, &text_scratch, a)
	}

	inferred, has_nested := infer_parquet_columns(eff_doc, rows[:], tab_tbl, tab_keys, &text_scratch, a) or_return
	if has_nested {
		nested_schema := infer_nested_parquet_schema(eff_doc, rows[:], opts.sort_keys, &text_scratch, a) or_return
		defer destroy_schema_elements(nested_schema, a)
		tree := validate_write_schema(nested_schema, a) or_return
		defer destroy_schema_tree(&tree)
		return write_nested_doc_to_out(out, eff_doc, rows[:], nested_schema, &tree, enc, &text_scratch, a)
	}
	defer {
		for c in inferred { delete(c.name, a) }
		delete(inferred, a)
	}
	if opts.sort_keys && len(inferred) > 1 {
		base_sort.by(inferred, proc(a, b: Col_Infer) -> bool { return a.name < b.name })
	}

	ncols := len(inferred)
	if ncols == 0 {
		return {}, ops_write.Refused{eff_root, .No_Spelling}
	}
	schema, path_names := build_flat_schema(inferred, a) or_return
	defer delete(schema, a)
	defer delete(path_names, a)

	// Build O(1) column index map into tabular rows when available.
	tab_col_map: []int
	has_tab := false
	if tab_tbl != nil {
		tab_col_map, _, has_tab = ops_write.build_tab_col_map(
			eff_doc, tab_keys, inferred,
			proc "contextless" (c: ^Col_Infer) -> string { return c.name },
			&text_scratch, a,
		) or_return
	}
	defer delete(tab_col_map, a)

	// Leading magic `"PAR1"`.
	ops_write.put(out, transmute([]u8)string(MAGIC))
	file_pos := i64(4)

	rg_size := enc.row_group_rows if enc.row_group_rows > 0 else DEFAULT_ROW_GROUP_ROWS
	n_rgs := (len(rows) - 1) / rg_size + 1 if len(rows) > 0 else 0
	row_groups := make([dynamic]Row_Group, 0, n_rgs, a) or_return
	defer destroy_row_groups(&row_groups, a)

	tab_stride := tape.Node_Index(tab_tbl.width + 1) if has_tab else 0
	tw: Thrift_Writer
	tw_init(&tw, a)
	defer tw_destroy(&tw)

	if _, rok := tape.runner_ready(enc.runner); rok && n_rgs >= 2 {
		write_row_groups_parallel(
			out, &file_pos, &row_groups, eff_doc, rows[:], rg_size, n_rgs,
			schema, inferred, path_names, enc, has_tab, tab_tbl, tab_col_map, tab_stride, a,
		) or_return
		write_parquet_footer(out, &tw, schema, i64(len(rows)), row_groups[:], enc.key_value_metadata) or_return
		return doc.present, nil
	}

	first_rg_rows := min(rg_size, len(rows))
	fs := Flat_Scratch{text = text_scratch, tw = tw}
	text_scratch = {}
	tw = {}
	defer flat_scratch_destroy(&fs)
	if ferr := flat_scratch_init(&fs, first_rg_rows, a); ferr != nil { return {}, ferr }

	write_flat_row_groups(
		out, &file_pos, &row_groups, eff_doc, rows[:], rg_size, schema, inferred, path_names,
		enc, has_tab, tab_tbl, tab_col_map, tab_stride, false, &fs, a,
	) or_return

	write_parquet_footer(out, &fs.tw, schema, i64(len(rows)), row_groups[:], enc.key_value_metadata) or_return
	return doc.present, nil
}
