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

@(require_results)
write :: proc(
	doc: ^tape.Document,
	spec := Spec.Parquet,
	opts := Write_Options{},
	enc := Encode_Options{},
	allocator := context.allocator,
) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	if cerr := ops_write.check_options(u8(spec), u8(max(Spec)), opts, {.Sort_Keys, .Node}); cerr != nil {
		return nil, {}, cerr
	}
	if !valid_write_codec(enc.codec) {
		return nil, {}, tape.Bad_Option{"codec"}
	}
	if enc.row_group_rows < 0 {
		return nil, {}, tape.Bad_Option{"row_group_rows"}
	}
	out: ops_write.Out
	if serr := ops_write.out_start(&out, allocator, {}, 4096); serr != nil {
		return nil, {}, serr
	}
	dropped, err = write_doc_to_out(&out, doc, opts, enc, allocator)
	if err != nil {
		ops_write.out_drop(&out)
		return nil, {}, err
	}
	text, err = ops_write.out_finish(&out)
	if err != nil { dropped = {} }
	return text, dropped, err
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
	if cerr := ops_write.check_options(u8(spec), u8(max(Spec)), opts, {.Sort_Keys, .Node}); cerr != nil {
		return {}, cerr
	}
	if !valid_write_codec(enc.codec) {
		return {}, tape.Bad_Option{"codec"}
	}
	if enc.row_group_rows < 0 {
		return {}, tape.Bad_Option{"row_group_rows"}
	}
	out: ops_write.Out
	if serr := ops_write.out_start(&out, allocator, sink, 0); serr != nil {
		return {}, serr
	}
	dropped, err = write_doc_to_out(&out, doc, opts, enc, allocator)
	if err != nil {
		ops_write.out_drop(&out)
		return {}, err
	}
	_, err = ops_write.out_finish(&out)
	if err != nil { dropped = {} }
	return dropped, err
}

@(private, require_results)
find_tabular_table :: proc "contextless" (doc: ^tape.Document, root: tape.Node_Index) -> (tbl_val: tape.Table, tab_keys: []tape.Node, ok: bool) {
	if doc.ext == nil {
		return {}, nil, false
	}
	if tab_ext, is_tab := &doc.ext.format.(tape.Tabular_Ext); is_tab {
		for tbl in tab_ext.tables {
			if tbl.node == root && tbl.width > 0 && tbl.keys_n == tbl.width && bool(tbl.unique_keys) &&
			   int(tbl.keys_lo) + int(tbl.keys_n) <= len(tab_ext.keys) {
				return tbl, tab_ext.keys[tbl.keys_lo:][:tbl.keys_n], true
			}
		}
	}
	return {}, nil, false
}

@(private, require_results)
build_tab_col_map :: proc(
	doc: ^tape.Document,
	tab_keys: []tape.Node,
	inferred: []Col_Infer,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (tmap: []int, matched: int, ok: bool, err: Write_Error) {
	merr: runtime.Allocator_Error
	tmap, merr = make([]int, len(inferred), a)
	if merr != nil {
		return nil, 0, false, merr
	}
	for &inf, ci in inferred {
		tmap[ci] = -1
		for htok, hi in tab_keys {
			hname, st := tape.decode_text_into(doc, htok, text_scratch)
			if st == .Out_Of_Memory {
				delete(tmap, a)
				return nil, 0, false, runtime.Allocator_Error.Out_Of_Memory
			}
			if st != .Ok {
				delete(tmap, a)
				return nil, 0, false, nil
			}
			if hname == inf.name {
				tmap[ci] = hi
				matched += 1
				break
			}
		}
	}
	return tmap, matched, true, nil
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
			apply_date_kind_to_schema_element(&se, inf.date_kind, inf.time_utc)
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
	vals_scratch: ^[dynamic]tape.Node_Index,
	dict_scratch: ^Dict_Scratch,
	text_scratch: ^[dynamic]u8,
	tw: ^Thrift_Writer,
	page_buf: ^[dynamic]u8,
	comp_scratch: ^[dynamic]u8,
	def_levels: ^[dynamic]u32,
	def_rle: ^[dynamic]u8,
	a: runtime.Allocator,
) -> Write_Error {
	r := tape.Reader{doc = doc}
	ncols := len(inferred)
	for start := 0; start < len(rows); {
		rg_rows := min(rg_size, len(rows) - start)
		end := start + rg_rows
		chunks := make([]Column_Chunk, ncols, a) or_return
		rg := Row_Group{
			columns     = chunks,
			num_rows    = i64(rg_rows),
			file_offset = file_pos^,
		}
		if _, aerr := append(row_groups, rg); aerr != nil {
			delete(chunks, a)
			return aerr
		}
		cur_rg := &row_groups[len(row_groups) - 1]
		uniform_tab := force_uniform || is_uniform_tab_rg(doc, rows, start, end, has_tab, tab_tbl, tab_stride)
		for &inf, ci in inferred {
			se := &schema[1 + ci]
			tci := tab_col_map[ci] if has_tab else -1
			cc := write_column_chunk(
				out,
				file_pos,
				doc,
				r,
				rows[start:end],
				se,
				inf,
				path_names[ci:ci + 1],
				enc.codec,
				enc.use_dictionary,
				enc.use_delta,
				uniform_tab,
				tci,
				tab_stride,
				vals_scratch,
				dict_scratch,
				text_scratch,
				tw,
				page_buf,
				comp_scratch,
				def_levels,
				def_rle,
				a,
			) or_return
			cur_rg.columns[ci] = cc
			cur_rg.total_byte_size += cc.meta_data.total_uncompressed_size
			cur_rg.total_compressed_size += cc.meta_data.total_compressed_size
			if out.err != nil { return out.err }
		}
		start = end
	}
	return nil
}

@(private, require_results)
is_uniform_tab_rg :: proc "contextless" (
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	start, end: int,
	has_tab: bool,
	tab_tbl: ^tape.Table,
	tab_stride: tape.Node_Index,
) -> bool {
	if !has_tab || start >= end {
		return false
	}
	expected := tab_tbl.first_row + tape.Node_Index(start) * tab_stride
	nodes := raw_data(doc.nodes)
	#no_bounds_check for ri in start ..< end {
		row_at := rows[ri]
		if row_at != expected || tape.Node_Index(nodes[row_at].n) != tab_stride {
			return false
		}
		expected += tab_stride
	}
	return true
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
	tab_tbl_val, tab_keys, has_tab_tbl := find_tabular_table(doc, root)
	tab_tbl := &tab_tbl_val if has_tab_tbl else nil

	rows_hint := 1
	if rn.kind == .Array {
		if tab_tbl != nil {
			rows_hint = max(int(rn.n) / (int(tab_tbl.width) + 1), 16)
		} else {
			c_cnt := int(rn.spelling & tape.MAX_CHILDREN)
			rows_hint = c_cnt if c_cnt > 0 && c_cnt < int(tape.MAX_CHILDREN) else 64
		}
	}
	rows := make([dynamic]tape.Node_Index, 0, rows_hint, a) or_return
	defer delete(rows)
	r := tape.Reader{doc = doc}
	if rn.kind == .Array {
		if .Held not_in doc.flags && rn.spelling & tape.CONTAINER_PARTIAL == 0 {
			nodes_p := raw_data(doc.nodes)
			cur := root + 1
			arr_end := root + tape.Node_Index(rn.n)
			rw := 0
			rcap := cap(rows)
			rp := raw_data(rows)
			#no_bounds_check for cur < arr_end {
				cn := nodes_p[cur]
				if cn.role != .Value {
					cur = tape.node_after(doc, cur)
					continue
				}
				if cn.kind != .Object {
					return {}, ops_write.Refused{cur, .Not_A_Table}
				}
				if rw == rcap {
					non_zero_resize(&rows, rw) or_return
					grow := max(rcap * 2, 64) if rcap <= max(int) / 2 else rw + 1
					non_zero_reserve(&rows, grow) or_return
					rcap = cap(rows)
					rp = raw_data(rows)
				}
				rp[rw] = cur
				rw += 1
				cur += tape.Node_Index(cn.n)
			}
			non_zero_resize(&rows, rw) or_return
		} else {
			c, p, cerr := tape.children(r, root, a)
			if cerr != nil { return {}, cerr }
			if p != .Found { return {}, ops_write.Refused{root, .Partial} }
			defer tape.destroy_children(&c)
			for {
				_, val, cp := tape.next_child(r, &c)
				if cp == .Missing { break }
				if cp != .Found { return {}, ops_write.Refused{root, .Partial} }
				if doc.nodes[val].kind != .Object {
					return {}, ops_write.Refused{val, .Not_A_Table}
				}
				append(&rows, val) or_return
			}
		}
	} else if rn.kind == .Object {
		append(&rows, root) or_return
	} else {
		return {}, ops_write.Refused{root, .Not_A_Table}
	}

	text_scratch := make([dynamic]u8, 0, 256, a) or_return
	defer delete(text_scratch)

	// Explicit Parquet schema (flat or nested Struct/List/Map).
	if len(enc.schema) > 0 {
		tree := validate_write_schema(enc.schema, a) or_return
		defer destroy_schema_tree(&tree)
		return write_nested_doc_to_out(out, doc, rows[:], enc.schema, &tree, enc, &text_scratch, a)
	}

	inferred, has_nested := infer_parquet_columns(doc, rows[:], tab_tbl, tab_keys, &text_scratch, a) or_return
	if has_nested {
		nested_schema := infer_nested_parquet_schema(doc, rows[:], opts.sort_keys, &text_scratch, a) or_return
		defer {
			for se in nested_schema { delete(se.name, a) }
			delete(nested_schema, a)
		}
		tree := validate_write_schema(nested_schema, a) or_return
		defer destroy_schema_tree(&tree)
		return write_nested_doc_to_out(out, doc, rows[:], nested_schema, &tree, enc, &text_scratch, a)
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
		return {}, ops_write.Refused{root, .No_Spelling}
	}
	schema, path_names := build_flat_schema(inferred, a) or_return
	defer delete(schema, a)
	defer delete(path_names, a)

	// Build O(1) column index map into tabular rows when available.
	tab_col_map: []int
	has_tab := false
	if tab_tbl != nil && ncols > 0 {
		tab_col_map, _, has_tab = build_tab_col_map(doc, tab_keys, inferred, &text_scratch, a) or_return
	}
	defer delete(tab_col_map, a)

	// Leading magic `"PAR1"`.
	ops_write.put(out, transmute([]u8)string(MAGIC))
	file_pos := i64(4)

	rg_size := enc.row_group_rows if enc.row_group_rows > 0 else DEFAULT_ROW_GROUP_ROWS
	n_rgs := (len(rows) - 1) / rg_size + 1 if len(rows) > 0 else 0
	row_groups := make([dynamic]Row_Group, 0, n_rgs, a) or_return
	defer {
		for rg in row_groups {
			for cc in rg.columns {
				delete(cc.meta_data.statistics.min_value, a)
				delete(cc.meta_data.statistics.max_value, a)
			}
			delete(rg.columns, a)
		}
		delete(row_groups)
	}

	tab_stride := tape.Node_Index(tab_tbl.width + 1) if has_tab else 0
	tw: Thrift_Writer
	tw_init(&tw, a)
	defer tw_destroy(&tw)

	if enc.runner != nil && enc.runner.threads > 0 && n_rgs >= 2 {
		write_row_groups_parallel(
			out,
			&file_pos,
			&row_groups,
			doc,
			rows[:],
			rg_size,
			n_rgs,
			schema,
			inferred,
			path_names,
			enc,
			has_tab,
			tab_tbl,
			tab_col_map,
			tab_stride,
			a,
		) or_return
		write_parquet_footer(out, &tw, schema, i64(len(rows)), row_groups[:], enc.key_value_metadata) or_return
		return doc.present, nil
	}

	first_rg_rows := min(rg_size, len(rows))
	page_hint := first_rg_rows * 8 if first_rg_rows <= max(int) / 8 else 0
	comp_scratch := make([dynamic]u8, a)
	defer delete(comp_scratch)
	page_buf := make([dynamic]u8, 0, page_hint, a) or_return
	defer delete(page_buf)
	def_levels := make([dynamic]u32, a)
	defer delete(def_levels)
	def_rle := make([dynamic]u8, a)
	defer delete(def_rle)
	vals_scratch := make([dynamic]tape.Node_Index, 0, first_rg_rows, a) or_return
	defer delete(vals_scratch)
	dict_scratch: Dict_Scratch
	dict_scratch_init(&dict_scratch, a)
	defer dict_scratch_destroy(&dict_scratch)

	write_flat_row_groups(
		out,
		&file_pos,
		&row_groups,
		doc,
		rows[:],
		rg_size,
		schema,
		inferred,
		path_names,
		enc,
		has_tab,
		tab_tbl,
		tab_col_map,
		tab_stride,
		false,
		&vals_scratch,
		&dict_scratch,
		&text_scratch,
		&tw,
		&page_buf,
		&comp_scratch,
		&def_levels,
		&def_rle,
		a,
	) or_return

	write_parquet_footer(out, &tw, schema, i64(len(rows)), row_groups[:], enc.key_value_metadata) or_return
	return doc.present, nil
}
