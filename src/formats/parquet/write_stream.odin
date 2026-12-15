package parquet

import "base:runtime"
import "core:io"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Streaming Parquet writer: each chunk encodes as one or more RowGroups
// written straight to the sink. Payload memory is bounded by one RowGroup
// plus O(#row-groups) retained metadata, instead of buffering the whole
// table; the current chunk's rows are still collected in memory (see
// `ops_write.collect_table_rows`). Flat inferred schemas only; nested or
// explicit schemas report `ok=false` at begin so callers fall back buffered.

// Opaque pre-inferred flat column schema produced by `schema_accum_finish`.
Stream_Schema :: struct {
	cols:      []Col_Infer,
	allocator: runtime.Allocator,
}

destroy_stream_schema :: proc(sc: ^Stream_Schema) {
	if sc == nil {
		return
	}
	if sc.allocator.procedure != nil {
		for c in sc.cols {
			delete(c.name, sc.allocator)
		}
		delete(sc.cols, sc.allocator)
	}
	sc^ = {}
}

Stream_Writer :: struct {
	out:          ops_write.Out,
	schema:       []Schema_Element,
	inferred:     Stream_Schema,
	path_names:   []string,
	enc:          Encode_Options,
	file_pos:     i64,
	num_rows:     i64,
	row_groups:   [dynamic]Row_Group,
	tw:           Thrift_Writer,
	started:      bool,
	finished:     bool,
	page_buf:     [dynamic]u8,
	comp_scratch: [dynamic]u8,
	def_levels:   [dynamic]u32,
	def_rle:      [dynamic]u8,
	vals_scratch: [dynamic]tape.Node_Index,
	dict_scratch: Dict_Scratch,
	text_scratch: [dynamic]u8,
	// Reusable object-row gather scratch (allocated once on first non-tabular chunk).
	col_vals:     [][dynamic]tape.Node_Index,
	col_defs:     [][dynamic]u32,
	null_counts:  []i64,
	row_vals:     []tape.Node_Index,
	allocator:    runtime.Allocator,
}

@(private = "file", require_results)
stream_begin_sink :: proc(sw: ^Stream_Writer, sink: io.Writer, first_rows: int) -> Write_Error {
	allocator := sw.allocator
	if serr := ops_write.out_start(&sw.out, allocator, sink, 0); serr != nil {
		return serr
	}
	sw.started = true
	ops_write.put(&sw.out, transmute([]u8)string(MAGIC))
	sw.file_pos = 4
	if sw.out.err != nil {
		return sw.out.err
	}
	hint := min(first_rows, 65536) * 8
	sw.page_buf = make([dynamic]u8, 0, hint, allocator) or_return
	sw.comp_scratch = make([dynamic]u8, allocator) or_return
	sw.def_levels = make([dynamic]u32, allocator) or_return
	sw.def_rle = make([dynamic]u8, allocator) or_return
	sw.vals_scratch = make([dynamic]tape.Node_Index, 0, min(first_rows, 65536), allocator) or_return
	dict_scratch_init(&sw.dict_scratch, allocator)
	tw_init(&sw.tw, allocator)
	sw.row_groups = make([dynamic]Row_Group, 0, 4, allocator) or_return
	return nil
}

// Begins a streaming write with a pre-merged schema (see `schema_accum_finish`).
// On `ok == true`, ownership of `sc` transfers to `sw` (zeroing `sc^`); on
// `ok == false` or error, `sc` remains owned by the caller.
stream_writer_begin_inferred :: proc(
	sw: ^Stream_Writer,
	sink: io.Writer,
	opts: Write_Options,
	enc: Encode_Options,
	sc: ^Stream_Schema,
	allocator: runtime.Allocator,
) -> (ok: bool, err: Write_Error) {
	if sink.procedure == nil {
		return false, tape.Bad_Option{"sink"}
	}
	if cerr := ops_write.check_options(u8(Spec.Parquet), u8(max(Spec)), opts, {.Sort_Keys, .Node}); cerr != nil {
		return false, cerr
	}
	#partial switch enc.codec {
	case .Uncompressed, .Snappy, .Gzip, .Lz4_Raw, .Zstd:
	case:
		return false, tape.Bad_Option{"codec"}
	}
	if sc == nil || enc.row_group_rows < 0 || len(enc.schema) > 0 || len(enc.key_value_metadata) > 0 || len(sc.cols) == 0 {
		return false, nil
	}
	sw^ = {}
	sw.allocator = allocator
	sw.enc = enc
	ts, tserr := make([dynamic]u8, 0, 256, allocator)
	if tserr != nil {
		stream_writer_destroy(sw)
		return false, tserr
	}
	sw.text_scratch = ts
	if opts.sort_keys && len(sc.cols) > 1 {
		base_sort.by(sc.cols, proc(a, b: Col_Infer) -> bool { return a.name < b.name })
	}
	schema, path_names, berr := build_flat_schema(sc.cols, allocator)
	if berr != nil {
		stream_writer_destroy(sw)
		return false, berr
	}
	sw.schema = schema
	sw.path_names = path_names
	if serr := stream_begin_sink(sw, sink, 65536); serr != nil {
		stream_writer_destroy(sw)
		return false, serr
	}
	sw.inferred = sc^
	sc^ = {}
	return true, nil
}

// A chunk value must fit the frozen inferred column type: later chunks may not
// widen a column (the buffered writer infers over the whole table instead).
@(private = "file", require_results)
stream_value_fits :: proc(
	doc: ^tape.Document,
	se: ^Schema_Element,
	inf: Col_Infer,
	val: tape.Node_Index,
	text_scratch: ^[dynamic]u8,
) -> (fits: bool, err: Write_Error) {
	n := doc.nodes[val]
	if n.kind == .Null {
		return se.repetition != .Required, nil
	}
	if inf.date_kind != .None {
		if n.kind != .String && n.kind != .Plain {
			return false, nil
		}
		s, st := tape.decode_text_into(doc, val, text_scratch)
		if st == .Out_Of_Memory {
			return false, runtime.Allocator_Error.Out_Of_Memory
		}
		if st != .Ok {
			return false, nil
		}
		switch inf.date_kind {
		case .None:
			return false, nil
		case .Local_Date:
			_, dok := parse_parquet_date_str(s)
			return dok, nil
		case .Local_Time:
			_, _, tok := parse_parquet_time_str(s, .Micros)
			return tok, nil
		case .Datetime, .Local_Datetime:
			_, tsok := parse_parquet_timestamp_str(s, .Micros)
			return tsok, nil
		}
	}
	#partial switch inf.phys {
	case .Boolean:
		return n.kind == .True || n.kind == .False, nil
	case .Int32:
		// Only reachable for inferred all-null columns (default signed INT32).
		if n.kind != .Number {
			return false, nil
		}
		num, ok := tape.node_number(doc, val)
		if !ok {
			return false, nil
		}
		#partial switch num.kind {
		case .Int:
			x := i64(num.bits)
			return x >= i64(min(i32)) && x <= i64(max(i32)), nil
		case .Uint:
			return num.bits <= u64(max(i32)), nil
		}
		return false, nil
	case .Int64:
		if n.kind != .Number {
			return false, nil
		}
		num, ok := tape.node_number(doc, val)
		if !ok {
			return false, nil
		}
		#partial switch num.kind {
		case .Int:
			return !(inf.num == .Uint && i64(num.bits) < 0), nil
		case .Uint:
			return inf.num == .Uint || num.bits <= u64(max(i64)), nil
		}
		return false, nil
	case .Double:
		if n.kind != .Number {
			return false, nil
		}
		num, ok := tape.node_number(doc, val)
		if !ok {
			return false, nil
		}
		return num.kind == .Int || num.kind == .Uint || num.kind == .Float, nil
	case .Byte_Array:
		return (n.kind == .String || n.kind == .Plain) if inf.is_utf8 else n.kind == .Bytes, nil
	}
	return false, nil
}

// Fits check for the uniform-tabular path, where the stride gather reads cells
// positionally and never re-derives them.
@(private = "file", require_results)
stream_check_tab_fits :: proc(
	sw: ^Stream_Writer,
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	tab_col_map: []int,
) -> Write_Error {
	for row_at in rows {
		for &inf, ci in sw.inferred.cols {
			tci := tab_col_map[ci]
			if tci < 0 {
				if sw.schema[1 + ci].repetition == .Required {
					return ops_write.Refused{row_at, .No_Spelling}
				}
				continue
			}
			val := row_at + 1 + tape.Node_Index(tci)
			fits, ferr := stream_value_fits(doc, &sw.schema[1 + ci], inf, val, &sw.text_scratch)
			if ferr != nil {
				return ferr
			}
			if !fits {
				return ops_write.Refused{val, .No_Spelling}
			}
		}
	}
	return nil
}

stream_writer_write_doc :: proc(sw: ^Stream_Writer, doc: ^tape.Document, root: tape.Node_Index) -> Write_Error {
	if !sw.started || sw.finished {
		return ops_write.Refused{root, .Not_A_Table}
	}
	if doc == nil || len(doc.nodes) == 0 || u64(root) >= u64(len(doc.nodes)) {
		return ops_write.Refused{root, .Not_A_Table}
	}
	if doc.format == nil {
		return ops_write.Refused{root, .No_Spelling}
	}
	a := sw.allocator
	rows_dyn, rerr := ops_write.collect_table_rows(doc, root, a)
	if rerr != nil {
		return rerr
	}
	defer delete(rows_dyn)
	rows := rows_dyn[:]
	if len(rows) == 0 {
		return nil
	}
	rg_size := sw.enc.row_group_rows if sw.enc.row_group_rows > 0 else DEFAULT_ROW_GROUP_ROWS
	tab_tbl_val, tab_keys, has_tab_tbl := find_tabular_table(doc, root)
	tab_col_map: []int
	defer delete(tab_col_map, a)
	has_tab := false
	if has_tab_tbl {
		matched: int
		tab_col_map, matched, has_tab = build_tab_col_map(doc, tab_keys, sw.inferred.cols, &sw.text_scratch, a) or_return
		if has_tab && matched != len(tab_keys) {
			return ops_write.Refused{0, .No_Spelling}
		}
	}

	tab_stride := tape.Node_Index(tab_tbl_val.width + 1) if has_tab else 0
	if has_tab && is_uniform_tab_rg(doc, rows, 0, len(rows), has_tab, &tab_tbl_val, tab_stride) {
		if cerr := stream_check_tab_fits(sw, doc, rows, tab_col_map); cerr != nil {
			return cerr
		}
		write_flat_row_groups(
			&sw.out,
			&sw.file_pos,
			&sw.row_groups,
			doc,
			rows,
			rg_size,
			sw.schema,
			sw.inferred.cols,
			sw.path_names,
			sw.enc,
			true,
			&tab_tbl_val,
			tab_col_map,
			tab_stride,
			true,
			&sw.vals_scratch,
			&sw.dict_scratch,
			&sw.text_scratch,
			&sw.tw,
			&sw.page_buf,
			&sw.comp_scratch,
			&sw.def_levels,
			&sw.def_rle,
			a,
		) or_return
		sw.num_rows += i64(len(rows))
		return nil
	}
	return stream_write_object_rows(sw, doc, rows, rg_size)
}

// Row-major gather for non-uniform-tabular documents: one children walk per
// row assigns values to columns (unknown members and fits refusals surface
// before any of this row group's bytes are written), then each column encodes
// directly via `write_leaf_chunk`.
@(private = "file", require_results)
stream_write_object_rows :: proc(
	sw: ^Stream_Writer,
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	rg_size: int,
) -> Write_Error {
	a := sw.allocator
	inferred := sw.inferred.cols
	ncols := len(inferred)
	if len(sw.col_vals) == 0 {
		sw.col_vals = make([][dynamic]tape.Node_Index, ncols, a) or_return
		for ci in 0 ..< ncols {
			sw.col_vals[ci].allocator = a
		}
	}
	if len(sw.col_defs) == 0 {
		sw.col_defs = make([][dynamic]u32, ncols, a) or_return
		for ci in 0 ..< ncols {
			sw.col_defs[ci].allocator = a
		}
	}
	if len(sw.null_counts) == 0 {
		sw.null_counts = make([]i64, ncols, a) or_return
	}
	if len(sw.row_vals) == 0 {
		sw.row_vals = make([]tape.Node_Index, ncols, a) or_return
	}

	r := tape.Reader{doc = doc}
	dups_policy := tape.read_dups(doc.format, .Default) if doc.format != nil else .Last
	keep_first_dup := dups_policy == .First || dups_policy == .Group
	for start := 0; start < len(rows); {
		rg_rows := min(rg_size, len(rows) - start)
		end := start + rg_rows
		for ci in 0 ..< ncols {
			clear(&sw.col_vals[ci])
			clear(&sw.col_defs[ci])
			sw.null_counts[ci] = 0
		}
		for ri in start ..< end {
			row_at := rows[ri]
			for ci in 0 ..< ncols {
				sw.row_vals[ci] = tape.NO_NODE
			}
			c, p, cerr := tape.children(r, row_at, a)
			if cerr != nil {
				return cerr
			}
			if p != .Found {
				tape.destroy_children(&c)
				return ops_write.Refused{row_at, .Partial}
			}
			hint := 0
			for {
				key, val, cp := tape.next_child(r, &c)
				if cp == .Missing { break }
				if cp != .Found {
					tape.destroy_children(&c)
					return ops_write.Refused{row_at, .Partial}
				}
				kname, kerr := read_key_into(doc, r, c, key, &sw.text_scratch)
				if kerr != nil {
					tape.destroy_children(&c)
					return kerr
				}
				ci := -1
				if hint < ncols && inferred[hint].name == kname {
					ci = hint
					hint += 1
				} else {
					for &inf, j in inferred {
						if inf.name == kname {
							ci = j
							hint = j + 1
							break
						}
					}
				}
				if ci < 0 {
					tape.destroy_children(&c)
					return ops_write.Refused{key if key != tape.NO_NODE else row_at, .No_Spelling}
				}
				if !keep_first_dup || sw.row_vals[ci] == tape.NO_NODE {
					sw.row_vals[ci] = val
				}
			}
			tape.destroy_children(&c)
			for &inf, ci in inferred {
				val := sw.row_vals[ci]
				se := &sw.schema[1 + ci]
				is_optional := se.repetition == .Optional
				if val == tape.NO_NODE || doc.nodes[val].kind == .Null {
					if !is_optional {
						return ops_write.Refused{row_at, .No_Spelling}
					}
					sw.null_counts[ci] += 1
					append(&sw.col_defs[ci], u32(0)) or_return
					continue
				}
				fits, ferr := stream_value_fits(doc, se, inf, val, &sw.text_scratch)
				if ferr != nil {
					return ferr
				}
				if !fits {
					return ops_write.Refused{val, .No_Spelling}
				}
				if is_optional {
					append(&sw.col_defs[ci], u32(1)) or_return
				}
				append(&sw.col_vals[ci], val) or_return
			}
		}
		chunks := make([]Column_Chunk, ncols, a) or_return
		rg := Row_Group{
			columns     = chunks,
			num_rows    = i64(rg_rows),
			file_offset = sw.file_pos,
		}
		if _, aerr := append(&sw.row_groups, rg); aerr != nil {
			delete(chunks, a)
			return aerr
		}
		cur_rg := &sw.row_groups[len(sw.row_groups) - 1]
		for _, ci in inferred {
			se := &sw.schema[1 + ci]
			is_opt := se.repetition == .Optional
			cc := write_leaf_chunk(
				&sw.out,
				&sw.file_pos,
				doc,
				se,
				sw.path_names[ci:ci + 1],
				rg_rows,
				sw.null_counts[ci],
				1 if is_opt else 0,
				0,
				sw.col_defs[ci][:] if is_opt else nil,
				nil,
				sw.col_vals[ci][:],
				sw.enc.codec,
				sw.enc.use_dictionary,
				sw.enc.use_delta,
				&sw.dict_scratch,
				&sw.text_scratch,
				&sw.tw,
				&sw.page_buf,
				&sw.comp_scratch,
				&sw.def_rle,
				a,
			) or_return
			cur_rg.columns[ci] = cc
			cur_rg.total_byte_size += cc.meta_data.total_uncompressed_size
			cur_rg.total_compressed_size += cc.meta_data.total_compressed_size
			if sw.out.err != nil {
				return sw.out.err
			}
		}
		sw.num_rows += i64(rg_rows)
		start = end
	}
	return nil
}

stream_writer_finish :: proc(sw: ^Stream_Writer) -> Write_Error {
	if !sw.started || sw.finished {
		return ops_write.Refused{0, .Not_A_Table}
	}
	if werr := write_parquet_footer(&sw.out, &sw.tw, sw.schema, sw.num_rows, sw.row_groups[:]); werr != nil {
		return werr
	}
	if _, werr := ops_write.out_finish(&sw.out); werr != nil {
		return werr
	}
	sw.finished = true
	return nil
}

stream_writer_destroy :: proc(sw: ^Stream_Writer) {
	if sw == nil {
		return
	}
	destroy_stream_schema(&sw.inferred)
	a := sw.allocator
	if a.procedure == nil {
		sw^ = {}
		return
	}
	if sw.started && !sw.finished {
		ops_write.out_drop(&sw.out)
	}
	for rg in sw.row_groups {
		for cc in rg.columns {
			delete(cc.meta_data.statistics.min_value, a)
			delete(cc.meta_data.statistics.max_value, a)
		}
		delete(rg.columns, a)
	}
	delete(sw.row_groups)
	delete(sw.schema, a)
	delete(sw.path_names, a)
	delete(sw.page_buf)
	delete(sw.comp_scratch)
	delete(sw.def_levels)
	delete(sw.def_rle)
	delete(sw.vals_scratch)
	dict_scratch_destroy(&sw.dict_scratch)
	delete(sw.text_scratch)
	for &cv in sw.col_vals {
		delete(cv)
	}
	delete(sw.col_vals, a)
	for &cd in sw.col_defs {
		delete(cd)
	}
	delete(sw.col_defs, a)
	delete(sw.null_counts, a)
	delete(sw.row_vals, a)
	tw_destroy(&sw.tw)
	sw^ = {}
}

// Whole-input schema prescan for streaming writes: accumulates the buffered
// writer's per-cell inference (`infer_object_rows`) directly into the
// accumulator so the frozen schema matches whole-table inference by
// construction. Any infer refusal or nested value abandons the prescan.
Schema_Accum :: struct {
	cols:         [dynamic]Col_Infer,
	row_vals:     [dynamic]tape.Node_Index,
	rows_seen:    u64,
	text_scratch: [dynamic]u8,
	allocator:    runtime.Allocator,
}

schema_accum_init :: proc(acc: ^Schema_Accum, allocator: runtime.Allocator) {
	acc.allocator = allocator
	acc.cols = make([dynamic]Col_Infer, 0, 16, allocator)
	acc.row_vals = make([dynamic]tape.Node_Index, 0, 16, allocator)
	acc.rows_seen = 0
	acc.text_scratch = make([dynamic]u8, 0, 256, allocator)
}

// Accumulates one document's rows into the prescan. Returns `false` on
// inference refusals or nested values (callers fall back buffered).
schema_accum_add :: proc(acc: ^Schema_Accum, doc: ^tape.Document, root := tape.ROOT) -> bool {
	a := acc.allocator
	if doc == nil || doc.format == nil || len(doc.nodes) == 0 || u64(root) >= u64(len(doc.nodes)) {
		return false
	}
	rn := doc.nodes[root]
	if rn.role != .Value || (rn.kind >= .Array && rn.spelling & tape.CONTAINER_PARTIAL != 0) {
		return false
	}
	one_row := [1]tape.Node_Index{root}
	rows_dyn: [dynamic]tape.Node_Index
	defer delete(rows_dyn)
	rows: []tape.Node_Index
	if rn.kind == .Object {
		rows = one_row[:]
	} else if rn.kind == .Array {
		rd, rerr := ops_write.collect_table_rows(doc, root, a)
		if rerr != nil {
			return false
		}
		rows_dyn = rd
		rows = rows_dyn[:]
	} else {
		return false
	}
	has_nested, ierr := infer_object_rows(doc, rows, &acc.cols, &acc.row_vals, &acc.rows_seen, &acc.text_scratch, a)
	return ierr == nil && !has_nested
}

// Adds a batch of single-row documents (e.g. one `records_scan` batch) in
// one call, reusing accumulator scratch across all of them.
schema_accum_add_docs :: proc(acc: ^Schema_Accum, docs: []tape.Document) -> bool {
	for &d in docs {
		if !schema_accum_add(acc, &d) {
			return false
		}
	}
	return true
}

schema_accum_finish :: proc(acc: ^Schema_Accum) -> Stream_Schema {
	// Columns that saw only nulls default to optional INT32, mirroring infer_parquet_columns.
	for &col in acc.cols {
		if !col.seen {
			col.phys = .Int32
			col.nullable = true
		}
	}
	a := acc.allocator
	cols: []Col_Infer
	if len(acc.cols) == 0 {
		delete(acc.cols)
	} else {
		shrink(&acc.cols)
		cols = acc.cols[:]
	}
	delete(acc.row_vals)
	delete(acc.text_scratch)
	acc^ = {}
	return {cols = cols, allocator = a}
}

schema_accum_destroy :: proc(acc: ^Schema_Accum) {
	if acc == nil {
		return
	}
	a := acc.allocator
	for c in acc.cols {
		delete(c.name, a)
	}
	delete(acc.cols)
	delete(acc.row_vals)
	delete(acc.text_scratch)
	acc^ = {}
}
