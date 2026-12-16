package arrow

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Apache Arrow IPC File & Stream writer from any `tape.Document`.

Write_Options :: ops_write.Options
Write_Error :: ops_write.Error

// Columnar-specific tuning options for Arrow IPC writing.
Encode_Options :: struct {
	batch_rows:  int, // rows per RecordBatch (0 = default 65,536)
	compression: Compression_Codec, // .None, .LZ4_Frame, or .Zstd
	schema:      ^Schema, // optional explicit schema (nil = infer from document)
}

// Recommended default encoding for CLI/engine Arrow IPC output: LZ4_FRAME body compression.
DEFAULT_ENCODE_OPTIONS :: Encode_Options{
	compression = .LZ4_Frame,
}

@(private)
DEFAULT_BATCH_ROWS :: 65_536
@(private)
MAX_WRITE_DEPTH :: 128

// Writes `doc` (an array of row objects or a single row object) as Apache Arrow IPC File or Stream.
@(require_results)
write :: proc(
	doc: ^tape.Document,
	spec := Spec.File,
	opts := Write_Options{},
	enc := Encode_Options{},
	allocator := context.allocator,
) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	if cerr := ops_write.check_options(u8(spec), u8(max(Spec)), opts, {.Sort_Keys, .Node}); cerr != nil {
		return nil, {}, cerr
	}
	if enc.compression > max(Compression_Codec) {
		return nil, {}, tape.Bad_Option{"compression"}
	}
	out: ops_write.Out
	if serr := ops_write.out_start(&out, allocator, {}, 4096); serr != nil {
		return nil, {}, serr
	}
	dropped, err = write_doc_to_out(&out, doc, spec, opts, enc, allocator)
	if err != nil {
		ops_write.out_drop(&out)
		return nil, {}, err
	}
	text, err = ops_write.out_finish(&out)
	if err != nil {
		dropped = {}
	}
	return text, dropped, err
}

// Writes `doc` as Arrow IPC File or Stream directly to an `io.Writer` sink.
@(require_results)
write_to :: proc(
	sink: io.Writer,
	doc: ^tape.Document,
	spec := Spec.File,
	opts := Write_Options{},
	enc := Encode_Options{},
	allocator := context.allocator,
) -> (dropped: tape.Facts, err: Write_Error) {
	if sink.procedure == nil {
		return {}, tape.Bad_Option{"sink"}
	}
	if cerr := ops_write.check_options(u8(spec), u8(max(Spec)), opts, {.Sort_Keys, .Node}); cerr != nil {
		return {}, cerr
	}
	if enc.compression > max(Compression_Codec) {
		return {}, tape.Bad_Option{"compression"}
	}
	out: ops_write.Out
	if serr := ops_write.out_start(&out, allocator, sink, 0); serr != nil {
		return {}, serr
	}
	dropped, err = write_doc_to_out(&out, doc, spec, opts, enc, allocator)
	if err != nil {
		ops_write.out_drop(&out)
		return {}, err
	}
	_, err = ops_write.out_finish(&out)
	if err != nil {
		dropped = {}
	}
	return dropped, err
}

@(private)
Field_Check :: enum u8 {
	Ok,
	Bad,
	Excluded, // valid Arrow kind unsupported by flat streaming writer
}

@(private, require_results)
validate_write_fields :: proc(fields: []Field, depth: int, allow_nested := true) -> Field_Check {
	if depth > MAX_WRITE_DEPTH { return .Bad }
	for &f in fields {
		#partial switch f.kind {
		case .Null, .Bool, .Utf8, .Binary:
			if len(f.children) != 0 { return .Bad }
		case .Int:
			if len(f.children) != 0 || (f.bit_width != 8 && f.bit_width != 16 && f.bit_width != 32 && f.bit_width != 64) {
				return .Bad
			}
		case .Floating_Point:
			if len(f.children) != 0 || f.precision < .Half || f.precision > .Double { return .Bad }
		case .Fixed_Size_Bin:
			if len(f.children) != 0 || f.bit_width < 0 { return .Bad }
		case .Date:
			if len(f.children) != 0 || (f.date_unit != .Day && f.date_unit != .Millisecond) { return .Bad }
		case .Time:
			if len(f.children) != 0 || f.time_unit < .Second || f.time_unit > .Nanosecond { return .Bad }
			want_w := i32(32) if (f.time_unit == .Second || f.time_unit == .Millisecond) else i32(64)
			if f.bit_width != want_w { return .Bad }
		case .Timestamp:
			if len(f.children) != 0 || f.time_unit < .Second || f.time_unit > .Nanosecond { return .Bad }
		case .List:
			if !allow_nested { return .Excluded }
			if len(f.children) != 1 || validate_write_fields(f.children, depth + 1, true) != .Ok { return .Bad }
		case .Struct:
			if !allow_nested { return .Excluded }
			if validate_write_fields(f.children, depth + 1, true) != .Ok { return .Bad }
		case .Decimal, .Interval, .Duration, .Union, .Map, .Fixed_Size_List, .Large_List:
			return .Excluded if !allow_nested else .Bad
		case:
			return .Bad
		}
	}
	return .Ok
}

@(private, require_results)
write_ipc_header_and_schema :: proc(
	out: ^ops_write.Out,
	spec: Spec,
	fbb: ^Fb_Builder,
	schema: ^Schema,
	written_offset: ^i64,
	allocator: runtime.Allocator,
) -> Write_Error {
	if spec == .File {
		magic_hdr := [FILE_HEADER_LEN]u8{'A', 'R', 'R', 'O', 'W', '1', 0, 0}
		ops_write.put(out, magic_hdr[:])
		written_offset^ += FILE_HEADER_LEN
	}
	fbb_init(fbb, 512, allocator) or_return
	encode_schema_message(fbb, schema, allocator) or_return
	sm_len, _ := write_encapsulated_message(out, fbb_bytes(fbb), nil)
	written_offset^ += i64(sm_len)
	return out.err
}

@(private, require_results)
append_object_rows_to_builders :: proc(
	doc: ^tape.Document,
	r: tape.Reader,
	rows: []tape.Node_Index,
	builders: []Col_Builder,
	row_vals: []tape.Node_Index,
	text_scratch: ^[dynamic]u8,
	keep_first_dup: bool,
	refuse_unknown: bool,
	a: runtime.Allocator,
) -> Write_Error {
	ncols := len(builders)
	for row_at in rows {
		for ci in 0 ..< ncols {
			row_vals[ci] = tape.NO_NODE
		}
		c, p, cerr := tape.children(r, row_at, a)
		if cerr != nil { return cerr }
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
			kname, kerr := ops_write.columnar_read_key_into(doc, r, c, key, text_scratch)
			if kerr != nil {
				tape.destroy_children(&c)
				return kerr
			}
			ci := -1
			if hint < ncols && builders[hint].field.name == kname {
				ci = hint
				hint += 1
			} else {
				for &cb, j in builders {
					if cb.field.name == kname {
						ci = j
						hint = j + 1
						break
					}
				}
			}
			if ci < 0 {
				if refuse_unknown {
					tape.destroy_children(&c)
					return ops_write.Refused{key if key != tape.NO_NODE else row_at, .No_Spelling}
				}
				continue
			}
			if !keep_first_dup || row_vals[ci] == tape.NO_NODE {
				row_vals[ci] = val
			}
		}
		tape.destroy_children(&c)
		for &cb, ci in builders {
			col_append_node(&cb, doc, row_vals[ci], text_scratch, a) or_return
		}
	}
	return nil
}

@(private, require_results)
flush_record_batch :: proc(
	out: ^ops_write.Out,
	spec: Spec,
	compression: Compression_Codec,
	batch_rows: int,
	builders: []Col_Builder,
	fbb: ^Fb_Builder,
	fnodes: ^[dynamic]Field_Node,
	fbufs: ^[dynamic]Buffer_Desc,
	body: ^[dynamic]u8,
	comp_buf: ^[dynamic]u8,
	blocks: ^[dynamic]Block_Desc,
	written_offset: ^i64,
	a: runtime.Allocator,
) -> Write_Error {
	clear(fnodes)
	clear(fbufs)
	blk_off := written_offset^
	mlen: i32
	blen: i64
	if compression == .None {
		// Zero-copy uncompressed RecordBatch streaming: plan 8-byte aligned offsets, write header, then stream columns directly.
		body_len := i64(0)
		for &cb in builders {
			plan_builder_buffers(&cb, fnodes, fbufs, &body_len) or_return
		}
		bpad := int((-body_len) & 7)
		body_len += i64(bpad)
		fbb_reset(fbb)
		encode_record_batch_message(fbb, i64(batch_rows), fnodes[:], fbufs[:], body_len, .None) or_return
		mlen, _ = write_encapsulated_message(out, fbb_bytes(fbb), nil)
		stream_off := i64(0)
		for &cb in builders {
			stream_builder_buffers(out, &cb, &stream_off)
		}
		if bpad > 0 {
			zeros: [8]u8
			ops_write.put(out, zeros[:bpad])
		}
		blen = body_len
	} else {
		clear(body)
		for &cb in builders {
			collect_builder_buffers(&cb, fnodes, fbufs, body, comp_buf, compression, a) or_return
		}
		if bpad := (-len(body^)) & 7; bpad > 0 {
			zeros: [8]u8
			append(body, ..zeros[:bpad]) or_return
		}
		fbb_reset(fbb)
		encode_record_batch_message(fbb, i64(batch_rows), fnodes[:], fbufs[:], i64(len(body^)), compression) or_return
		mlen, blen = write_encapsulated_message(out, fbb_bytes(fbb), body[:])
	}
	written_offset^ += i64(mlen) + blen
	if spec == .File {
		append(blocks, Block_Desc{offset = blk_off, meta_length = mlen, body_length = blen}) or_return
	}
	return out.err
}

@(private, require_results)
write_ipc_footer :: proc(
	out: ^ops_write.Out,
	spec: Spec,
	fbb: ^Fb_Builder,
	schema: ^Schema,
	blocks: []Block_Desc,
	written_offset: ^i64,
	a: runtime.Allocator,
) -> Write_Error {
	// Write EOS marker (8 bytes: 0xFFFFFFFF 0x00000000).
	eos: [8]u8
	intrinsics.unaligned_store((^u32le)(&eos[0]), u32le(CONTINUATION))
	ops_write.put(out, eos[:])
	written_offset^ += 8
	if spec == .File {
		fbb_reset(fbb)
		encode_footer(fbb, schema, blocks, a) or_return
		fbytes := fbb_bytes(fbb)
		ops_write.put(out, fbytes)
		flen_raw: [4]u8 = ---
		intrinsics.unaligned_store((^i32le)(&flen_raw[0]), i32le(i32(len(fbytes))))
		ops_write.put(out, flen_raw[:])
		ops_write.put(out, transmute([]u8)string(MAGIC))
	}
	return out.err
}

@(private)
write_encapsulated_message :: proc(out: ^ops_write.Out, fb_bytes: []u8, body: []u8) -> (meta_total: i32, body_padded: i64) {
	pad_meta := (-len(fb_bytes)) & 7
	meta_size := i32(len(fb_bytes) + pad_meta)

	hdr: [8]u8 = ---
	intrinsics.unaligned_store((^u32le)(&hdr[0]), u32le(CONTINUATION))
	intrinsics.unaligned_store((^i32le)(&hdr[4]), i32le(meta_size))
	ops_write.put(out, hdr[:])
	ops_write.put(out, fb_bytes)
	if pad_meta > 0 {
		zeros: [8]u8
		ops_write.put(out, zeros[:pad_meta])
	}

	pad_body := (-len(body)) & 7
	if len(body) > 0 {
		ops_write.put(out, body)
		if pad_body > 0 {
			zeros: [8]u8
			ops_write.put(out, zeros[:pad_body])
		}
	}
	return 8 + meta_size, i64(len(body) + pad_body)
}

@(private = "file", require_results)
write_doc_to_out :: proc(
	out: ^ops_write.Out,
	doc: ^tape.Document,
	spec: Spec,
	opts: Write_Options,
	enc: Encode_Options,
	allocator: runtime.Allocator,
) -> (dropped: tape.Facts, err: Write_Error) {
	if doc == nil || len(doc.nodes) == 0 || u64(opts.node) >= u64(len(doc.nodes)) {
		return {}, ops_write.Refused{opts.node, .Not_A_Table}
	}
	root := opts.node
	rn := doc.nodes[root]
	if rn.role != .Value {
		return {}, tape.Bad_Option{"node"}
	}
	if rn.kind >= .Array && rn.spelling & tape.CONTAINER_PARTIAL != 0 {
		return {}, ops_write.Refused{root, .Partial}
	}

	// Detect `Tabular_Ext` once upfront for row pre-sizing, schema inference, and column-major encoding.
	tab_tbl_val: tape.Table
	tab_tbl: ^tape.Table
	tab_keys: []tape.Node
	if doc.ext != nil {
		if tab_ext, is_tab := &doc.ext.format.(tape.Tabular_Ext); is_tab {
			for tbl in tab_ext.tables {
				if tbl.node == root && tbl.width > 0 && tbl.keys_n == tbl.width && bool(tbl.unique_keys) &&
					int(tbl.keys_lo) + int(tbl.keys_n) <= len(tab_ext.keys) {
					tab_tbl_val = tbl
					tab_tbl = &tab_tbl_val
					tab_keys = tab_ext.keys[tbl.keys_lo:][:tbl.keys_n]
					break
				}
			}
		}
	}

	// Fast uniform `Tabular_Ext` detection avoids allocating `rows` and walking `tape.children` / `tape.next_child`.
	uniform_all := false
	total_rows := 0
	rows: [dynamic]tape.Node_Index
	rows.allocator = allocator
	defer delete(rows)
	r := tape.Reader{doc = doc}
	if rn.kind == .Array {
		if tab_tbl != nil && rn.n >= 1 && tab_tbl.first_row == root + 1 {
			stride := tape.Node_Index(tab_tbl.width + 1)
			rem := rn.n - 1
			if stride > 0 && rem % u32(stride) == 0 {
				nrows := int(rem / u32(stride))
				ok_u := true
				nodes := raw_data(doc.nodes)
				at := tab_tbl.first_row
				#no_bounds_check for _ in 0 ..< nrows {
					t := nodes[at]
					if t.kind != .Object || t.n != u32(stride) || t.spelling & tape.CONTAINER_PARTIAL != 0 {
						ok_u = false
						break
					}
					at += stride
				}
				if ok_u {
					uniform_all = true
					total_rows = nrows
				}
			}
		}
		if !uniform_all {
			rows_hint := 64
			if tab_tbl != nil {
				rows_hint = max(int(rn.n) / (int(tab_tbl.width) + 1), 16)
			} else {
				c_cnt := int(rn.spelling & tape.MAX_CHILDREN)
				rows_hint = c_cnt if c_cnt > 0 && c_cnt < int(tape.MAX_CHILDREN) else 64
			}
			reserve(&rows, rows_hint) or_return
			c, p, cerr := tape.children(r, root, allocator)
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
			total_rows = len(rows)
		}
	} else if rn.kind == .Object {
		append(&rows, root) or_return
		total_rows = 1
	} else {
		return {}, ops_write.Refused{root, .Not_A_Table}
	}

	text_scratch, tserr := make([dynamic]u8, 0, 256, allocator)
	if tserr != nil { return {}, tserr }
	defer delete(text_scratch)

	// Infer schema unless caller provided one.
	inferred: Schema
	schema := enc.schema
	if schema == nil {
		inferred = infer_table_schema(doc, rows[:], total_rows if uniform_all else 0, opts.sort_keys, tab_tbl, tab_keys, &text_scratch, allocator) or_return
		schema = &inferred
	} else if schema.big_endian || validate_write_fields(schema.fields, 0, true) != .Ok {
		return {}, tape.Bad_Option{"schema"}
	}
	defer if enc.schema == nil {
		destroy_schema(&inferred)
	}
	if enc.schema == nil && len(schema.fields) == 0 {
		return {}, ops_write.Refused{root, .No_Spelling}
	}

	written_offset := i64(0)
	fbb: Fb_Builder
	defer fbb_destroy(&fbb)
	write_ipc_header_and_schema(out, spec, &fbb, schema, &written_offset, allocator) or_return

	batch_size := enc.batch_rows if enc.batch_rows > 0 else DEFAULT_BATCH_ROWS
	nbatches := (total_rows + batch_size - 1) / batch_size if total_rows > 0 else 0
	blocks: [dynamic]Block_Desc
	blocks.allocator = allocator
	if spec == .File && nbatches > 0 {
		reserve(&blocks, nbatches) or_return
	}
	defer delete(blocks)

	// Fast O(1) positional cell index map when source document has `Tabular_Ext` with fixed-width flat rows.
	tab_col_map: []int
	has_tab := false
	if tab_tbl != nil {
		tmap, tmerr := alloc_slice(int, len(schema.fields), allocator)
		if tmerr != nil { return {}, tmerr }
		all_fit := true
		for &fld, ci in schema.fields {
			tmap[ci] = -1
			for htok, hi in tab_keys {
				hname, st := tape.decode_text_into(doc, htok, &text_scratch)
				if st == .Out_Of_Memory {
					delete(tmap, allocator)
					return {}, runtime.Allocator_Error.Out_Of_Memory
				}
				if st != .Ok {
					all_fit = false
					break
				}
				if hname == fld.name {
					tmap[ci] = hi
					break
				}
			}
			if !all_fit { break }
		}
		if all_fit {
			tab_col_map = tmap
			has_tab = true
		} else {
			delete(tmap, allocator)
		}
	}
	defer delete(tab_col_map, allocator)
	if uniform_all && !has_tab {
		reserve(&rows, total_rows) or_return
		at := tab_tbl.first_row
		stride := tape.Node_Index(tab_tbl.width + 1)
		for _ in 0 ..< total_rows {
			append(&rows, at) or_return
			at += stride
		}
		uniform_all = false
	}

	// Allocate reusable per-batch builders and scratch buffers once outside the batch loop.
	first_batch_rows := min(batch_size, total_rows)
	builders := alloc_slice(Col_Builder, len(schema.fields), allocator) or_return
	defer {
		for &cb in builders {
			destroy_col_builder(&cb, allocator)
		}
		delete(builders, allocator)
	}
	for &fld, ci in schema.fields {
		init_col_builder(&builders[ci], &fld, first_batch_rows, allocator) or_return
	}

	fnodes, fnerr := make([dynamic]Field_Node, 0, len(schema.fields) * 2, allocator)
	if fnerr != nil { return {}, fnerr }
	defer delete(fnodes)
	fbufs, fberr := make([dynamic]Buffer_Desc, 0, len(schema.fields) * 3, allocator)
	if fberr != nil { return {}, fberr }
	defer delete(fbufs)
	body := make([dynamic]u8, allocator)
	defer delete(body)
	comp_buf := make([dynamic]u8, allocator)
	defer delete(comp_buf)
	row_vals: []tape.Node_Index
	if !has_tab && len(schema.fields) > 0 {
		rv, rverr := alloc_slice(tape.Node_Index, len(schema.fields), allocator)
		if rverr != nil { return {}, rverr }
		row_vals = rv
	}
	defer delete(row_vals, allocator)

	tab_stride := tape.Node_Index(tab_tbl.width + 1) if has_tab else 0

	for start := 0; start < total_rows; start += batch_size {
		end := min(start + batch_size, total_rows)
		batch_rows := end - start
		if start > 0 {
			for &cb in builders {
				reset_col_builder(&cb) or_return
			}
		}

		// Check if every row in this batch is a uniform fixed-stride tabular row.
		uniform_tab := has_tab && batch_rows > 0
		if uniform_tab && !uniform_all {
			expected := tab_tbl.first_row + tape.Node_Index(start) * tab_stride
			nodes := raw_data(doc.nodes)
			#no_bounds_check for ri in start ..< end {
				row_at := rows[ri]
				if row_at != expected || tape.Node_Index(nodes[row_at].n) != tab_stride {
					uniform_tab = false
					break
				}
				expected += tab_stride
			}
		}

		if uniform_tab {
			first_row := tab_tbl.first_row + tape.Node_Index(start) * tab_stride if uniform_all else rows[start]
			for &cb, ci in builders {
				tci := tab_col_map[ci]
				if tci >= 0 {
					append_tabular_column(&cb, doc, first_row + 1 + tape.Node_Index(tci), tab_stride, batch_rows, &text_scratch, allocator) or_return
				} else {
					if !cb.field.nullable {
						return {}, ops_write.Refused{first_row, .No_Spelling}
					}
					for _ in 0 ..< batch_rows {
						col_append_null(&cb) or_return
					}
				}
			}
		} else if has_tab {
			for ri in start ..< end {
				row_at := tab_tbl.first_row + tape.Node_Index(ri) * tab_stride if uniform_all else rows[ri]
				use_tab := row_at == tab_tbl.first_row + tape.Node_Index(ri) * tab_stride &&
					int(doc.nodes[row_at].n) == int(tab_stride)
				if use_tab {
					for &cb, ci in builders {
						tci := tab_col_map[ci]
						cell := row_at + 1 + tape.Node_Index(tci) if tci >= 0 else tape.NO_NODE
						col_append_node(&cb, doc, cell, &text_scratch, allocator) or_return
					}
				} else {
					for &cb in builders {
						val, p := tape.member(r, row_at, cb.field.name)
						cell := val if p == .Found else tape.NO_NODE
						col_append_node(&cb, doc, cell, &text_scratch, allocator) or_return
					}
				}
			}
		} else {
			dups_policy := tape.read_dups(doc.format, .Default) if doc.format != nil else .Last
			keep_first_dup := dups_policy == .First || dups_policy == .Group
			append_object_rows_to_builders(doc, r, rows[start:end], builders, row_vals, &text_scratch, keep_first_dup, false, allocator) or_return
		}

		flush_record_batch(out, spec, enc.compression, batch_rows, builders, &fbb, &fnodes, &fbufs, &body, &comp_buf, &blocks, &written_offset, allocator) or_return
	}

	write_ipc_footer(out, spec, &fbb, schema, blocks[:], &written_offset, allocator) or_return
	return doc.present, nil
}
