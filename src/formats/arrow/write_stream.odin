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
	scratch:        Batch_Scratch,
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
	write_ipc_header_and_schema(&sw.out, spec, &sw.scratch.fbb, schema, &sw.written_offset, allocator) or_return
	batch_scratch_init(&sw.scratch, schema, first_batch_rows, true, 4 if spec == .File else 0, allocator) or_return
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
	if cerr := check_write_options(spec, opts, enc); cerr != nil {
		return false, cerr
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
	if opts.sort_keys && len(schema.fields) > 1 {
		sorted_fields, serr := make([]Field, len(schema.fields), allocator)
		if serr != nil {
			stream_writer_destroy(sw)
			return false, serr
		}
		defer delete(sorted_fields, allocator)
		copy(sorted_fields, schema.fields)
		base_sort.by(sorted_fields, proc(a, b: Field) -> bool { return a.name < b.name })
		sorted_schema := Schema{fields = sorted_fields, allocator = allocator}
		batch_hint := enc.batch_rows if enc.batch_rows > 0 else DEFAULT_BATCH_ROWS
		if berr := stream_begin_sink_arrow(sw, sink, spec, &sorted_schema, min(batch_hint, 256)); berr != nil {
			stream_writer_destroy(sw)
			return false, berr
		}
		copy(schema.fields, sorted_fields)
	} else {
		batch_hint := enc.batch_rows if enc.batch_rows > 0 else DEFAULT_BATCH_ROWS
		if berr := stream_begin_sink_arrow(sw, sink, spec, schema, min(batch_hint, 256)); berr != nil {
			stream_writer_destroy(sw)
			return false, berr
		}
	}
	sw.schema = schema^
	schema^ = {}
	return true, nil
}

stream_writer_write_doc :: proc(sw: ^Stream_Writer, doc: ^tape.Document, root: tape.Node_Index) -> (err: Write_Error) {
	if !sw.started || sw.finished {
		return ops_write.Refused{root, .Not_A_Table}
	}
	if doc == nil || len(doc.nodes) == 0 || u64(root) >= u64(len(doc.nodes)) {
		return ops_write.Refused{root, .Not_A_Table}
	}
	a := sw.allocator
	grouped: ops_write.Grouped_Doc
	eff_doc, eff_root, gerr := ops_write.group_doc_enter(&grouped, doc, root, a)
	if gerr != nil { return gerr }
	defer {
		if err != nil {
			err = ops_write.group_doc_remap_err(&grouped, err)
			for &cb in sw.scratch.builders {
				_ = reset_col_builder(&cb)
			}
		}
		ops_write.destroy_grouped_doc(&grouped, a)
	}
	rows_dyn, rerr := ops_write.collect_table_rows(eff_doc, eff_root, a)
	if rerr != nil {
		return rerr
	}
	defer delete(rows_dyn)
	rows := rows_dyn[:]
	if len(rows) == 0 {
		return nil
	}
	batch_size := sw.enc.batch_rows if sw.enc.batch_rows > 0 else DEFAULT_BATCH_ROWS
	r := tape.Reader{doc = eff_doc}
	for start := 0; start < len(rows); {
		end := min(start + batch_size, len(rows))
		batch_rows := end - start
		if sw.batches > 0 {
			for &cb in sw.scratch.builders {
				reset_col_builder(&cb) or_return
			}
		}
		// Streaming commits the schema before writing chunks, so an unexpected key must be refused.
		append_object_rows_to_builders(eff_doc, r, rows[start:end], sw.scratch.builders, sw.scratch.row_vals, sw.scratch.col_map, &sw.scratch.text_scratch, true, a) or_return
		flush_record_batch(&sw.out, sw.spec, sw.enc.compression, batch_rows, &sw.scratch, &sw.written_offset, a) or_return
		sw.batches += 1
		start = end
	}
	return nil
}

stream_writer_finish :: proc(sw: ^Stream_Writer) -> Write_Error {
	if !sw.started || sw.finished {
		return ops_write.Refused{0, .Not_A_Table}
	}
	write_ipc_footer(&sw.out, sw.spec, &sw.scratch.fbb, &sw.schema, sw.scratch.blocks[:], sw.allocator) or_return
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
	batch_scratch_destroy(&sw.scratch, a)
	sw^ = {}
}

// Whole-input schema prescan for streaming writes, backed by `ops_write.Columnar_Accum`.
schema_accum_init :: proc(acc: ^ops_write.Columnar_Accum, allocator: runtime.Allocator) {
	ops_write.columnar_accum_init(acc, ARROW_FLAT_INFER_CFG, false, allocator)
}

@(require_results)
schema_accum_finish :: proc(acc: ^ops_write.Columnar_Accum) -> (schema: Schema, err: runtime.Allocator_Error) {
	a := acc.allocator
	s := Schema{allocator = a}
	fields, ferr := tape.alloc_slice(Field, len(acc.root.children), a)
	if ferr != nil {
		ops_write.columnar_accum_destroy(acc)
		return {}, ferr
	}
	s.fields = fields
	for f, i in acc.root.children {
		mf, merr := materialize_inferred_field(f, a)
		if merr != nil {
			destroy_schema(&s)
			ops_write.columnar_accum_destroy(acc)
			return {}, merr
		}
		s.fields[i] = mf
	}
	ops_write.columnar_accum_destroy(acc)
	return s, nil
}
