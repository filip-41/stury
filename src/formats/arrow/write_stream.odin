package arrow

import "base:runtime"
import "core:io"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Streaming Arrow IPC writer: each chunk encodes as RecordBatch(es) written
// straight to the sink. Payload memory is bounded by one RecordBatch plus
// O(#batches) retained metadata (File spec), instead of buffering the whole
// table; the current chunk's rows are still collected in memory (see
// `ops_write.collect_table_rows`). Explicit or nested schemas report `ok=false`
// at begin so callers fall back to the buffered writer.

Stream_Writer :: struct {
	out:            ops_write.Out,
	spec:           Spec,
	enc:            Encode_Options,
	schema:         Schema,
	builders:       []Col_Builder,
	row_vals:       []tape.Node_Index,
	fbb:            Fb_Builder,
	fnodes:         [dynamic]Field_Node,
	fbufs:          [dynamic]Buffer_Desc,
	body:           [dynamic]u8,
	comp_buf:       [dynamic]u8,
	text_scratch:   [dynamic]u8,
	blocks:         [dynamic]Block_Desc,
	written_offset: i64,
	batches:        int,
	started:        bool,
	finished:       bool,
	allocator:      runtime.Allocator,
}

@(private = "file", require_results)
stream_begin_sink_arrow :: proc(sw: ^Stream_Writer, sink: io.Writer, spec: Spec, schema: ^Schema, first_batch_rows: int) -> Write_Error {
	allocator := sw.allocator
	if serr := ops_write.out_start(&sw.out, allocator, sink, 0); serr != nil {
		return serr
	}
	sw.started = true
	write_ipc_header_and_schema(&sw.out, spec, &sw.fbb, schema, &sw.written_offset, allocator) or_return
	ncols := len(schema.fields)
	builders := alloc_slice(Col_Builder, ncols, allocator) or_return
	sw.builders = builders
	for &fld, ci in schema.fields {
		init_col_builder(&builders[ci], &fld, first_batch_rows, allocator) or_return
	}
	sw.row_vals = alloc_slice(tape.Node_Index, ncols, allocator) or_return
	sw.fnodes = make([dynamic]Field_Node, 0, ncols * 2, allocator) or_return
	sw.fbufs = make([dynamic]Buffer_Desc, 0, ncols * 3, allocator) or_return
	sw.body = make([dynamic]u8, allocator) or_return
	sw.comp_buf = make([dynamic]u8, allocator) or_return
	if spec == .File {
		sw.blocks = make([dynamic]Block_Desc, 0, 4, allocator) or_return
	}
	return nil
}

// Begins a streaming write with a pre-merged schema (see `schema_accum_finish`).
// On `ok == true`, ownership of `schema` transfers to `sw` (zeroing `schema^`);
// on `ok == false` or error, `schema` remains owned by the caller.
stream_writer_begin_schema :: proc(
	sw: ^Stream_Writer,
	sink: io.Writer,
	spec: Spec,
	opts: Write_Options,
	enc: Encode_Options,
	schema: ^Schema,
	allocator: runtime.Allocator,
) -> (ok: bool, err: Write_Error) {
	if sink.procedure == nil {
		return false, tape.Bad_Option{"sink"}
	}
	if cerr := ops_write.check_options(u8(spec), u8(max(Spec)), opts, {.Sort_Keys, .Node}); cerr != nil {
		return false, cerr
	}
	if enc.compression > max(Compression_Codec) {
		return false, tape.Bad_Option{"compression"}
	}
	if schema == nil {
		return false, nil
	}
	if schema.big_endian {
		return false, tape.Bad_Option{"schema"}
	}
	if enc.schema != nil || len(schema.fields) == 0 || schema.has_nested {
		return false, nil
	}
	switch validate_write_fields(schema.fields, 0, false) {
	case .Ok:
	case .Excluded:
		return false, nil
	case .Bad:
		return false, tape.Bad_Option{"schema"}
	}
	sw^ = {}
	sw.allocator = allocator
	sw.spec = spec
	sw.enc = enc
	ts, tserr := make([dynamic]u8, 0, 256, allocator)
	if tserr != nil {
		stream_writer_destroy(sw)
		return false, tserr
	}
	sw.text_scratch = ts
	if opts.sort_keys && len(schema.fields) > 1 {
		base_sort.by(schema.fields, proc(a, b: Field) -> bool { return a.name < b.name })
	}
	batch_hint := enc.batch_rows if enc.batch_rows > 0 else DEFAULT_BATCH_ROWS
	if serr := stream_begin_sink_arrow(sw, sink, spec, schema, min(batch_hint, 256)); serr != nil {
		stream_writer_destroy(sw)
		return false, serr
	}
	sw.schema = schema^
	schema^ = {}
	return true, nil
}

stream_writer_write_doc :: proc(sw: ^Stream_Writer, doc: ^tape.Document, root: tape.Node_Index) -> Write_Error {
	if !sw.started || sw.finished {
		return ops_write.Refused{root, .Not_A_Table}
	}
	if doc == nil || len(doc.nodes) == 0 || u64(root) >= u64(len(doc.nodes)) {
		return ops_write.Refused{root, .Not_A_Table}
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
	batch_size := sw.enc.batch_rows if sw.enc.batch_rows > 0 else DEFAULT_BATCH_ROWS
	dups_policy := tape.read_dups(doc.format, .Default) if doc.format != nil else .Last
	keep_first_dup := dups_policy == .First || dups_policy == .Group
	r := tape.Reader{doc = doc}
	for start := 0; start < len(rows); {
		end := min(start + batch_size, len(rows))
		batch_rows := end - start
		if sw.batches > 0 {
			for &cb in sw.builders {
				reset_col_builder(&cb) or_return
			}
		}
		append_object_rows_to_builders(doc, r, rows[start:end], sw.builders, sw.row_vals, &sw.text_scratch, keep_first_dup, true, a) or_return
		flush_record_batch(&sw.out, sw.spec, sw.enc.compression, batch_rows, sw.builders, &sw.fbb, &sw.fnodes, &sw.fbufs, &sw.body, &sw.comp_buf, &sw.blocks, &sw.written_offset, a) or_return
		sw.batches += 1
		start = end
	}
	return nil
}

stream_writer_finish :: proc(sw: ^Stream_Writer) -> Write_Error {
	if !sw.started || sw.finished {
		return ops_write.Refused{0, .Not_A_Table}
	}
	write_ipc_footer(&sw.out, sw.spec, &sw.fbb, &sw.schema, sw.blocks[:], &sw.written_offset, sw.allocator) or_return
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
	destroy_schema(&sw.schema)
	a := sw.allocator
	if a.procedure == nil {
		sw^ = {}
		return
	}
	if sw.started && !sw.finished {
		ops_write.out_drop(&sw.out)
	}
	for &cb in sw.builders {
		destroy_col_builder(&cb, a)
	}
	delete(sw.builders, a)
	delete(sw.row_vals, a)
	delete(sw.fnodes)
	delete(sw.fbufs)
	delete(sw.body)
	delete(sw.comp_buf)
	delete(sw.text_scratch)
	delete(sw.blocks)
	fbb_destroy(&sw.fbb)
	sw^ = {}
}

// Whole-input schema prescan for streaming writes: accumulates the buffered
// writer's per-cell inference (`infer_object_rows`) directly into inferred
// fields so the frozen schema matches whole-table inference by construction.
// Nested values abandon the prescan (the stream writer is flat-only).
Schema_Accum :: struct {
	inferred:     [dynamic]^Inferred_Field,
	row_vals:     [dynamic]tape.Node_Index,
	rows_seen:    u64,
	text_scratch: [dynamic]u8,
	allocator:    runtime.Allocator,
}

schema_accum_init :: proc(acc: ^Schema_Accum, allocator: runtime.Allocator) {
	acc.allocator = allocator
	acc.inferred = make([dynamic]^Inferred_Field, 0, 16, allocator)
	acc.row_vals = make([dynamic]tape.Node_Index, 0, 16, allocator)
	acc.rows_seen = 0
	acc.text_scratch = make([dynamic]u8, 0, 256, allocator)
}

// Accumulates one document's rows into the prescan. Returns `false` on
// inference refusals or nested values.
schema_accum_add :: proc(acc: ^Schema_Accum, doc: ^tape.Document, root := tape.ROOT) -> bool {
	a := acc.allocator
	if doc == nil || len(doc.nodes) == 0 || u64(root) >= u64(len(doc.nodes)) {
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
	return infer_object_rows(doc, rows, &acc.inferred, &acc.row_vals, &acc.rows_seen, false, &acc.text_scratch, a) == nil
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

schema_accum_finish :: proc(acc: ^Schema_Accum) -> Schema {
	a := acc.allocator
	s := Schema{allocator = a}
	fields, ferr := alloc_slice(Field, len(acc.inferred), a)
	if ferr != nil {
		schema_accum_destroy(acc)
		return s
	}
	s.fields = fields
	for f, i in acc.inferred {
		mf, merr := materialize_inferred_field(f, a)
		if merr != nil {
			destroy_schema(&s)
			schema_accum_destroy(acc)
			return Schema{allocator = a}
		}
		s.fields[i] = mf
	}
	schema_accum_destroy(acc)
	return s
}

schema_accum_destroy :: proc(acc: ^Schema_Accum) {
	if acc == nil {
		return
	}
	a := acc.allocator
	for f in acc.inferred {
		destroy_inferred_field(f, a)
	}
	delete(acc.inferred)
	delete(acc.row_vals)
	delete(acc.text_scratch)
	acc^ = {}
}
