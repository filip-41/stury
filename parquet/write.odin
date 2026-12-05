package parquet

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "core:math"
import "core:slice"
import "core:strings"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Pure-Odin Apache Parquet writer from any flat `tape.Document`.
// Supports UNCOMPRESSED, GZIP, and LZ4_RAW compression, configurable row groups, optional RLE_DICTIONARY encoding
// for string/binary columns, and per-row-group `Statistics` (`min_value`, `max_value`, `null_count`, `distinct_count`).

Write_Options :: ops_write.Options
Write_Error :: ops_write.Error

Encode_Options :: struct {
	row_group_rows: int, // rows per RowGroup (0 = default 65,536)
	codec:          Compression_Codec, // .Uncompressed, .Gzip, or .Lz4_Raw
	use_dictionary: bool, // enable RLE_DICTIONARY for BYTE_ARRAY columns when cardinality is modest
}

DEFAULT_ROW_GROUP_ROWS :: 65_536

@(require_results)
write :: proc(
	doc: ^tape.Document,
	spec := Spec.Parquet,
	opts := Write_Options{},
	enc := Encode_Options{},
	allocator := context.allocator,
) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	if spec > max(Spec) { return nil, {}, tape.Bad_Option{"spec"} }
	if enc.codec != .Uncompressed && enc.codec != .Gzip && enc.codec != .Lz4_Raw {
		return nil, {}, tape.Bad_Option{"codec"}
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
	if spec > max(Spec) { return {}, tape.Bad_Option{"spec"} }
	if enc.codec != .Uncompressed && enc.codec != .Gzip && enc.codec != .Lz4_Raw {
		return {}, tape.Bad_Option{"codec"}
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

// ============================================================================
// Schema Inference from Flat `tape.Document`
// ============================================================================

@(private)
Col_Infer :: struct {
	name:        string,
	phys:        Physical_Type,
	is_utf8:     bool,
	unsigned:    bool,
	has_neg_int: bool,
	nullable:    bool,
	seen:        bool,
}

@(private, require_results)
read_key_string :: proc(
	doc: ^tape.Document,
	r: tape.Reader,
	c: tape.Children,
	key: tape.Node_Index,
	stack_buf: []u8,
	a: runtime.Allocator,
) -> (s: string, heap_buf: []u8, err: Write_Error) {
	tok := tape.cell_key(r, c) if key == tape.NO_NODE else doc.nodes[key]
	if text, ok := tape.node_text(doc, tok, stack_buf); ok {
		return text, nil, nil
	}
	room := tape.text_room(doc, tok)
	if room <= 0 {
		return "", nil, ops_write.Refused{key if key != tape.NO_NODE else 0, .No_Spelling}
	}
	heap := make([]u8, room, a) or_return
	text, ok := tape.node_text(doc, tok, heap)
	if !ok {
		delete(heap, a)
		return "", nil, ops_write.Refused{key if key != tape.NO_NODE else 0, .No_Spelling}
	}
	return text, heap, nil
}

@(private, require_results)
infer_parquet_columns :: proc(doc: ^tape.Document, rows: []tape.Node_Index, a: runtime.Allocator) -> (cols: []Col_Infer, err: Write_Error) {
	list := make([dynamic]Col_Infer, a)
	defer if err != nil {
		for c in list { delete(c.name, a) }
		delete(list)
	}
	seen_row := make([dynamic]bool, a)
	defer delete(seen_row)

	r := tape.Reader{doc = doc}
	buf: [256]u8 = ---
	for row_at, ri in rows {
		if doc.nodes[row_at].kind != .Object {
			return nil, ops_write.Refused{row_at, .Not_A_Table}
		}
		c, p, cerr := tape.children(r, row_at, a)
		if cerr != nil { return nil, cerr }
		if p != .Found { return nil, ops_write.Refused{row_at, .Partial} }
		defer tape.destroy_children(&c)

		prev_cols := len(list)
		if rerr := resize(&seen_row, prev_cols); rerr != nil { return nil, rerr }
		for j in 0 ..< prev_cols { seen_row[j] = false }

		for {
			key, val, cp := tape.next_child(r, &c)
			if cp == .Missing { break }
			if cp != .Found { return nil, ops_write.Refused{row_at, .Partial} }
			kname, kheap := read_key_string(doc, r, c, key, buf[:], a) or_return
			defer if kheap != nil { delete(kheap, a) }

			ci := -1
			for existing, j in list {
				if existing.name == kname {
					ci = j
					break
				}
			}
			if ci < 0 {
				name_cp := strings.clone(kname, a) or_return
				if _, aerr := append(&list, Col_Infer{name = name_cp, nullable = ri > 0}); aerr != nil {
					delete(name_cp, a)
					return nil, aerr
				}
				ci = len(list) - 1
			} else if ci < len(seen_row) {
				seen_row[ci] = true
			}

			col := &list[ci]
			t := doc.nodes[val]
			#partial switch t.kind {
			case .Null:
				col.nullable = true
			case .True, .False:
				if !col.seen {
					col.phys, col.seen = .Boolean, true
				} else if col.phys != .Boolean {
					return nil, ops_write.Refused{val, .No_Spelling}
				}
			case .Number:
				num, ok := tape.node_number(doc, val)
				if !ok || num.kind == .Wide { return nil, ops_write.Refused{val, .No_Spelling} }
				#partial switch num.kind {
				case .Int:
					is_neg := i64(num.bits) < 0
					if is_neg { col.has_neg_int = true }
					if !col.seen {
						col.phys, col.unsigned, col.seen = .Int64, false, true
					} else if col.phys == .Int64 && col.unsigned {
						if is_neg {
							col.phys, col.unsigned = .Double, false
						}
					} else if col.phys != .Int64 && col.phys != .Double {
						return nil, ops_write.Refused{val, .No_Spelling}
					}
				case .Uint:
					if !col.seen {
						col.phys, col.unsigned, col.seen = .Int64, true, true
					} else if col.phys == .Int64 && !col.unsigned {
						if col.has_neg_int {
							col.phys, col.unsigned = .Double, false
						} else {
							col.unsigned = true
						}
					} else if col.phys != .Int64 && col.phys != .Double {
						return nil, ops_write.Refused{val, .No_Spelling}
					}
				case .Float:
					if !col.seen || col.phys == .Int64 {
						col.phys, col.unsigned, col.seen = .Double, false, true
					} else if col.phys != .Double {
						return nil, ops_write.Refused{val, .No_Spelling}
					}
				}
			case .String, .Plain:
				if !col.seen {
					col.phys, col.is_utf8, col.seen = .Byte_Array, true, true
				} else if col.phys != .Byte_Array || !col.is_utf8 {
					return nil, ops_write.Refused{val, .No_Spelling}
				}
			case .Bytes:
				if !col.seen {
					col.phys, col.is_utf8, col.seen = .Byte_Array, false, true
				} else if col.phys != .Byte_Array || col.is_utf8 {
					return nil, ops_write.Refused{val, .No_Spelling}
				}
			case:
				return nil, ops_write.Refused{val, .Not_A_Table}
			}
		}
		for seen, j in seen_row {
			if !seen { list[j].nullable = true }
		}
	}

	// Columns that saw only nulls default to optional `INT32` (Parquet has no physical null type).
	for &col in list {
		if !col.seen {
			col.phys = .Int32
			col.nullable = true
		}
	}
	shrink(&list)
	return list[:], nil
}

// ============================================================================
// Column Chunk Encoding (PLAIN + RLE_DICTIONARY + Statistics)
// ============================================================================

@(private)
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
	root := opts.node
	rn := doc.nodes[root]
	if rn.role != .Value { return {}, tape.Bad_Option{"node"} }
	if rn.kind >= .Array && rn.spelling & tape.CONTAINER_PARTIAL != 0 {
		return {}, ops_write.Refused{root, .Partial}
	}

	rows := make([dynamic]tape.Node_Index, a)
	defer delete(rows)
	r := tape.Reader{doc = doc}
	if rn.kind == .Array {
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
	} else if rn.kind == .Object {
		append(&rows, root) or_return
	} else {
		return {}, ops_write.Refused{root, .Not_A_Table}
	}

	inferred := infer_parquet_columns(doc, rows[:], a) or_return
	defer {
		for c in inferred { delete(c.name, a) }
		delete(inferred, a)
	}
	if opts.sort_keys && len(inferred) > 1 {
		slice.sort_by(inferred, proc(a, b: Col_Infer) -> bool { return a.name < b.name })
	}

	ncols := len(inferred)
	schema := make([]Schema_Element, 1 + ncols, a) or_return
	defer delete(schema, a)
	schema[0] = {
		name         = "schema",
		repetition   = .None,
		converted    = .None,
		num_children = i32(ncols),
		has_children = true,
	}
	for &inf, ci in inferred {
		se := Schema_Element{
			name       = inf.name,
			has_type   = true,
			phys_type  = inf.phys,
			repetition = .Optional if inf.nullable else .Required,
			converted  = .None,
		}
		if inf.phys == .Byte_Array && inf.is_utf8 {
			se.converted = .Utf8
			se.logical = {kind = .String}
		} else if inf.phys == .Int64 && inf.unsigned {
			se.converted = .Uint_64
			se.logical = {kind = .Integer, bit_width = 64, is_signed = false}
		}
		schema[1 + ci] = se
	}

	// Leading magic `"PAR1"`.
	ops_write.put(out, transmute([]u8)string(MAGIC))
	file_pos := i64(4)

	rg_size := enc.row_group_rows if enc.row_group_rows > 0 else DEFAULT_ROW_GROUP_ROWS
	row_groups := make([dynamic]Row_Group, a)
	defer {
		for rg in row_groups {
			for cc in rg.columns {
				delete(cc.meta_data.encodings, a)
				delete(cc.meta_data.path_in_schema, a)
				delete(cc.meta_data.statistics.min_value, a)
				delete(cc.meta_data.statistics.max_value, a)
			}
			delete(rg.columns, a)
		}
		delete(row_groups)
	}

	comp_scratch := make([dynamic]u8, a)
	defer delete(comp_scratch)
	page_buf := make([dynamic]u8, a)
	defer delete(page_buf)
	def_levels := make([dynamic]u32, a)
	defer delete(def_levels)
	def_rle := make([dynamic]u8, a)
	defer delete(def_rle)

	for start := 0; start < len(rows); start += rg_size {
		end := min(start + rg_size, len(rows))
		rg_rows := end - start
		rg_start_off := file_pos

		chunks := make([]Column_Chunk, ncols, a) or_return
		rg := Row_Group{
			columns     = chunks,
			num_rows    = i64(rg_rows),
			file_offset = rg_start_off,
		}
		if _, aerr := append(&row_groups, rg); aerr != nil {
			delete(chunks, a)
			return {}, aerr
		}
		cur_rg := &row_groups[len(row_groups) - 1]

		for &inf, ci in inferred {
			se := &schema[1 + ci]
			cc := write_column_chunk(
				out,
				&file_pos,
				doc,
				r,
				rows[start:end],
				se,
				inf,
				enc,
				&page_buf,
				&comp_scratch,
				&def_levels,
				&def_rle,
				a,
			) or_return
			cur_rg.columns[ci] = cc
			cur_rg.total_byte_size += cc.meta_data.total_uncompressed_size
			cur_rg.total_compressed_size += cc.meta_data.total_compressed_size
			if out.err != nil { return {}, out.err }
		}
	}

	// Write Thrift Compact `FileMetaData` footer + u32le length + `"PAR1"`.
	fmd := File_Meta_Data{
		version    = 2,
		schema     = schema,
		num_rows   = i64(len(rows)),
		row_groups = row_groups[:],
		created_by = "stury",
	}
	tw: Thrift_Writer
	tw_init(&tw, a)
	defer tw_destroy(&tw)
	encode_file_meta_data(&tw, &fmd)
	if tw.err != nil { return {}, tw.err }

	ops_write.put(out, tw.buf[:])
	flen: [4]u8 = ---
	intrinsics.unaligned_store((^u32le)(&flen[0]), u32le(u32(len(tw.buf))))
	ops_write.put(out, flen[:])
	ops_write.put(out, transmute([]u8)string(MAGIC))
	if out.err != nil { return {}, out.err }
	return doc.present, nil
}

@(private, require_results)
write_column_chunk :: proc(
	out: ^ops_write.Out,
	file_pos: ^i64,
	doc: ^tape.Document,
	r: tape.Reader,
	rows: []tape.Node_Index,
	se: ^Schema_Element,
	inf: Col_Infer,
	enc: Encode_Options,
	page_buf: ^[dynamic]u8,
	comp_scratch: ^[dynamic]u8,
	def_levels: ^[dynamic]u32,
	def_rle: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (cc: Column_Chunk, err: Write_Error) {
	nv := len(rows)
	is_optional := se.repetition == .Optional
	clear(def_levels)
	clear(def_rle)
	clear(page_buf)

	if is_optional {
		resize(def_levels, nv) or_return
	}

	// Gather column cells and compute statistics.
	vals := make([dynamic]tape.Node_Index, 0, nv, a) or_return
	defer delete(vals)
	null_count := i64(0)
	for row_at, i in rows {
		v, p := tape.member(r, row_at, inf.name)
		if p != .Found || doc.nodes[v].kind == .Null {
			null_count += 1
			if is_optional { def_levels[i] = 0 }
		} else {
			if is_optional { def_levels[i] = 1 }
			append(&vals, v) or_return
		}
	}

	// Build Statistics (`min_value`, `max_value`, `null_count`).
	st := Statistics{has_null_count = true, null_count = null_count}
	defer if err != nil {
		delete(st.min_value, a)
		delete(st.max_value, a)
	}

	chunk_start := file_pos^
	has_dict := false
	dict_off := i64(0)
	total_uncomp := i64(0)
	total_comp := i64(0)
	data_enc := Encoding.Plain

	// Optional RLE_DICTIONARY encoding for `BYTE_ARRAY` columns!
	if enc.use_dictionary && se.phys_type == .Byte_Array && len(vals) > 0 {
		dict_map := make(map[string]u32, 64, a)
		defer delete(dict_map)
		dict_entries := make([dynamic]string, a)
		defer {
			for s in dict_entries { delete(s, a) }
			delete(dict_entries)
		}
		dict_indices := make([dynamic]u32, 0, len(vals), a)
		defer delete(dict_indices)

		stack_b: [512]u8 = ---
		for v in vals {
			s, heap := read_scalar_bytes(doc, v, stack_b[:], a) or_return
			defer if heap != nil { delete(heap, a) }
			if existing, ok := dict_map[s]; ok {
				append(&dict_indices, existing) or_return
			} else {
				cp := strings.clone(s, a) or_return
				id := u32(len(dict_entries))
				if _, aerr := append(&dict_entries, cp); aerr != nil {
					delete(cp, a)
					return {}, aerr
				}
				dict_map[cp] = id
				append(&dict_indices, id) or_return
			}
		}
		// Copy min/max from owned `dict_entries` safely (since `min_s`/`max_s` may have pointed into `stack_b`).
		if len(dict_entries) > 0 {
			mn := dict_entries[0]
			mx := dict_entries[0]
			for s in dict_entries[1:] {
				if s < mn { mn = s }
				if s > mx { mx = s }
			}
			st.min_value = clone_bytes(transmute([]u8)mn, a) or_return
			st.max_value = clone_bytes(transmute([]u8)mx, a) or_return
			st.has_min, st.has_max = true, true
			st.has_distinct = true
			st.distinct_count = i64(len(dict_entries))
		}

		// Emit Dictionary Page (PLAIN-encoded unique byte arrays).
		dict_buf := make([dynamic]u8, a)
		defer delete(dict_buf)
		for s in dict_entries {
			lraw: [4]u8 = ---
			intrinsics.unaligned_store((^u32le)(&lraw[0]), u32le(u32(len(s))))
			append(&dict_buf, ..lraw[:]) or_return
			append(&dict_buf, ..transmute([]u8)s) or_return
		}
		dict_comp := compress_page(comp_scratch, enc.codec, dict_buf[:], a) or_return
		if len(dict_buf) > int(max(i32)) || len(dict_comp) > int(max(i32)) || len(dict_entries) > int(max(i32)) {
			return {}, ops_write.Refused{0, .No_Spelling}
		}
		dph := Page_Header{
			type                   = .Dictionary_Page,
			uncompressed_page_size = i32(len(dict_buf)),
			compressed_page_size   = i32(len(dict_comp)),
			has_dict               = true,
			dict                   = {num_values = i32(len(dict_entries)), encoding = .Plain},
		}
		tw: Thrift_Writer
		tw_init(&tw, a)
		defer tw_destroy(&tw)
		encode_page_header(&tw, &dph)
		if tw.err != nil { return {}, tw.err }

		dict_off = file_pos^
		has_dict = true
		ops_write.put(out, tw.buf[:])
		ops_write.put(out, dict_comp)
		file_pos^ += i64(len(tw.buf) + len(dict_comp))
		total_uncomp += i64(len(tw.buf) + len(dict_buf))
		total_comp += i64(len(tw.buf) + len(dict_comp))

		// Build Data Page payload: [optional def levels] + [1B bit_width] + [RLE indices].
		if is_optional {
			rle_encode(def_rle, def_levels[:], 1) or_return
			dl_raw: [4]u8 = ---
			intrinsics.unaligned_store((^u32le)(&dl_raw[0]), u32le(u32(len(def_rle))))
			append(page_buf, ..dl_raw[:]) or_return
			append(page_buf, ..def_rle[:]) or_return
		}
		bw := bit_width_for(u32(max(len(dict_entries) - 1, 0)))
		append(page_buf, bw) or_return
		rle_encode(page_buf, dict_indices[:], bw) or_return
		data_enc = .Rle_Dictionary
	} else {
		// PLAIN Data Page payload.
		if is_optional {
			rle_encode(def_rle, def_levels[:], 1) or_return
			dl_raw: [4]u8 = ---
			intrinsics.unaligned_store((^u32le)(&dl_raw[0]), u32le(u32(len(def_rle))))
			append(page_buf, ..dl_raw[:]) or_return
			append(page_buf, ..def_rle[:]) or_return
		}
		encode_plain_column_values(doc, vals[:], se, inf, page_buf, &st, a) or_return
		data_enc = .Plain
	}

	data_comp := compress_page(comp_scratch, enc.codec, page_buf[:], a) or_return
	if len(page_buf) > int(max(i32)) || len(data_comp) > int(max(i32)) || nv > int(max(i32)) {
		return {}, ops_write.Refused{0, .No_Spelling}
	}
	ph := Page_Header{
		type                   = .Data_Page,
		uncompressed_page_size = i32(len(page_buf)),
		compressed_page_size   = i32(len(data_comp)),
		has_data_v1            = true,
		data_v1 = {
			num_values                = i32(nv),
			encoding                  = data_enc,
			definition_level_encoding = .Rle,
			repetition_level_encoding = .Rle,
		},
	}
	tw: Thrift_Writer
	tw_init(&tw, a)
	defer tw_destroy(&tw)
	encode_page_header(&tw, &ph)
	if tw.err != nil { return {}, tw.err }

	data_off := file_pos^
	ops_write.put(out, tw.buf[:])
	ops_write.put(out, data_comp)
	file_pos^ += i64(len(tw.buf) + len(data_comp))
	total_uncomp += i64(len(tw.buf) + len(page_buf))
	total_comp += i64(len(tw.buf) + len(data_comp))

	encs := make([]Encoding, 2 if has_dict else 1, a) or_return
	defer if err != nil { delete(encs, a) }
	if has_dict {
		encs[0] = .Plain
		encs[1] = .Rle_Dictionary
	} else {
		encs[0] = .Plain
	}
	path_in_schema := make([]string, 1, a) or_return
	path_in_schema[0] = se.name

	cc = Column_Chunk{
		file_offset = chunk_start,
		has_meta    = true,
		meta_data = {
			phys_type               = se.phys_type,
			encodings               = encs,
			path_in_schema          = path_in_schema,
			codec                   = enc.codec,
			num_values              = i64(nv),
			total_uncompressed_size = total_uncomp,
			total_compressed_size   = total_comp,
			data_page_offset        = data_off,
			dictionary_page_offset  = dict_off,
			has_dictionary_page     = has_dict,
			statistics              = st,
			has_statistics          = true,
		},
	}
	return cc, nil
}

@(private, require_results)
read_scalar_bytes :: proc(doc: ^tape.Document, at: tape.Node_Index, stack: []u8, a: runtime.Allocator) -> (s: string, heap: []u8, err: Write_Error) {
	if text, ok := tape.node_text(doc, at, stack); ok {
		return text, nil, nil
	}
	room := tape.text_room(doc, at)
	if room <= 0 { return "", nil, ops_write.Refused{at, .No_Spelling} }
	h := make([]u8, room, a) or_return
	text, ok := tape.node_text(doc, at, h)
	if !ok {
		delete(h, a)
		return "", nil, ops_write.Refused{at, .No_Spelling}
	}
	return text, h, nil
}

@(private, require_results)
encode_plain_column_values :: proc(
	doc: ^tape.Document,
	vals: []tape.Node_Index,
	se: ^Schema_Element,
	inf: Col_Infer,
	out: ^[dynamic]u8,
	st: ^Statistics,
	a: runtime.Allocator,
) -> Write_Error {
	if len(vals) == 0 { return nil }
	#partial switch se.phys_type {
	case .Boolean:
		nbytes := (len(vals) + 7) >> 3
		base := len(out^)
		resize(out, base + nbytes) or_return
		has_false, has_true := false, false
		for v, i in vals {
			b := doc.nodes[v].kind == .True
			if b {
				out[base + (i >> 3)] |= u8(1) << uint(i & 7)
				has_true = true
			} else {
				has_false = true
			}
		}
		mn := [1]u8{0 if has_false else 1}
		mx := [1]u8{1 if has_true else 0}
		st.min_value = clone_bytes(mn[:], a) or_return
		st.max_value = clone_bytes(mx[:], a) or_return
		st.has_min, st.has_max = true, true
		return nil

	case .Int32:
		mn, mx := max(i32), min(i32)
		raw: [4]u8 = ---
		for v in vals {
			num, ok := tape.node_number(doc, v)
			if !ok { return ops_write.Refused{v, .No_Spelling} }
			x := i32(i64(num.bits))
			if x < mn { mn = x }
			if x > mx { mx = x }
			intrinsics.unaligned_store((^i32le)(&raw[0]), i32le(x))
			append(out, ..raw[:]) or_return
		}
		mn_b, mx_b: [4]u8 = ---, ---
		intrinsics.unaligned_store((^i32le)(&mn_b[0]), i32le(mn))
		intrinsics.unaligned_store((^i32le)(&mx_b[0]), i32le(mx))
		st.min_value = clone_bytes(mn_b[:], a) or_return
		st.max_value = clone_bytes(mx_b[:], a) or_return
		st.has_min, st.has_max = true, true
		return nil

	case .Int64:
		if inf.unsigned {
			mn, mx := max(u64), u64(0)
			raw: [8]u8 = ---
			for v in vals {
				num, ok := tape.node_number(doc, v)
				if !ok { return ops_write.Refused{v, .No_Spelling} }
				x := num.bits
				if x < mn { mn = x }
				if x > mx { mx = x }
				intrinsics.unaligned_store((^u64le)(&raw[0]), u64le(x))
				append(out, ..raw[:]) or_return
			}
			mn_b, mx_b: [8]u8 = ---, ---
			intrinsics.unaligned_store((^u64le)(&mn_b[0]), u64le(mn))
			intrinsics.unaligned_store((^u64le)(&mx_b[0]), u64le(mx))
			st.min_value = clone_bytes(mn_b[:], a) or_return
			st.max_value = clone_bytes(mx_b[:], a) or_return
			st.has_min, st.has_max = true, true
			return nil
		}
		mn, mx := max(i64), min(i64)
		raw: [8]u8 = ---
		for v in vals {
			num, ok := tape.node_number(doc, v)
			if !ok { return ops_write.Refused{v, .No_Spelling} }
			x := i64(num.bits)
			if x < mn { mn = x }
			if x > mx { mx = x }
			intrinsics.unaligned_store((^i64le)(&raw[0]), i64le(x))
			append(out, ..raw[:]) or_return
		}
		mn_b, mx_b: [8]u8 = ---, ---
		intrinsics.unaligned_store((^i64le)(&mn_b[0]), i64le(mn))
		intrinsics.unaligned_store((^i64le)(&mx_b[0]), i64le(mx))
		st.min_value = clone_bytes(mn_b[:], a) or_return
		st.max_value = clone_bytes(mx_b[:], a) or_return
		st.has_min, st.has_max = true, true
		return nil

	case .Double:
		has_mm := false
		mn, mx: f64
		has_nan := false
		raw: [8]u8 = ---
		for v in vals {
			num, ok := tape.node_number(doc, v)
			if !ok { return ops_write.Refused{v, .No_Spelling} }
			fv: f64
			switch num.kind {
			case .Int:   fv = f64(i64(num.bits))
			case .Uint:  fv = f64(num.bits)
			case .Float: fv = transmute(f64)num.bits
			case .Wide:  return ops_write.Refused{v, .No_Spelling}
			}
			if math.is_nan(fv) {
				has_nan = true
			} else if !has_mm {
				mn, mx, has_mm = fv, fv, true
			} else {
				if fv < mn { mn = fv }
				if fv > mx { mx = fv }
			}
			intrinsics.unaligned_store((^u64le)(&raw[0]), u64le(transmute(u64)fv))
			append(out, ..raw[:]) or_return
		}
		if has_mm && !has_nan {
			if mn == 0 { mn = -0.0 }
			if mx == 0 { mx = +0.0 }
			mn_b, mx_b: [8]u8 = ---, ---
			intrinsics.unaligned_store((^u64le)(&mn_b[0]), u64le(transmute(u64)mn))
			intrinsics.unaligned_store((^u64le)(&mx_b[0]), u64le(transmute(u64)mx))
			st.min_value = clone_bytes(mn_b[:], a) or_return
			st.max_value = clone_bytes(mx_b[:], a) or_return
			st.has_min, st.has_max = true, true
		}
		return nil

	case .Byte_Array:
		has_mm := false
		mn_owned, mx_owned: []u8
		defer {
			delete(mn_owned, a)
			delete(mx_owned, a)
		}
		stack_b: [512]u8 = ---
		lraw: [4]u8 = ---
		for v in vals {
			s, heap := read_scalar_bytes(doc, v, stack_b[:], a) or_return
			defer if heap != nil { delete(heap, a) }
			intrinsics.unaligned_store((^u32le)(&lraw[0]), u32le(u32(len(s))))
			append(out, ..lraw[:]) or_return
			append(out, ..transmute([]u8)s) or_return
			if !has_mm {
				mn_owned = clone_bytes(transmute([]u8)s, a) or_return
				mx_owned = clone_bytes(transmute([]u8)s, a) or_return
				has_mm = true
			} else {
				if s < string(mn_owned) {
					tmp := clone_bytes(transmute([]u8)s, a) or_return
					delete(mn_owned, a)
					mn_owned = tmp
				}
				if s > string(mx_owned) {
					tmp := clone_bytes(transmute([]u8)s, a) or_return
					delete(mx_owned, a)
					mx_owned = tmp
				}
			}
		}
		if has_mm {
			st.min_value = mn_owned
			st.max_value = mx_owned
			mn_owned, mx_owned = nil, nil
			st.has_min, st.has_max = true, true
		}
		return nil
	}
	return ops_write.Refused{0, .No_Spelling}
}
