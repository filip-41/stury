// Format-adapter helpers for `dump` and `dump_to` backed by `write.to_buffer*` / `write.to_sink*`.
package model

import "base:runtime"
import "core:io"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Format writer proc matching `write.to_buffer` / `write.to_sink`.
@(private)
Write_Out_Proc :: #type proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: write.Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error)

// Dumps `v` under compiled model `m` into a newly allocated buffer via a format's `write_out` proc.
// Set `raw = true` for markup formats (`xml`, `html`) that emit via `write.to_buffer_raw`.
@(require_results)
dump_out :: #force_inline proc(
	m: ^Model($T), v: ^T, spec: u8, write_out: Write_Out_Proc,
	opts := Dump_Opts{}, wopts := write.Options{}, sink: ^Sink = nil, allocator := context.allocator,
	raw := false,
) -> (text: []u8, err: Error) {
	if write_out == nil { return nil, Model_Error{kind = .Bad_Option, want = {text = "write_out"}} }
	doc := dump_document(m, v, opts, sink, allocator) or_return
	defer tape.destroy(&doc)
	bytes: []u8
	werr: write.Error
	if raw {
		bytes, _, werr = write.to_buffer_raw(&doc, spec, wopts, allocator, write_out)
	} else {
		bytes, _, werr = write.to_buffer(&doc, spec, wopts, allocator, write_out)
	}
	return bytes, lift_write_error(werr) if werr != nil else nil
}

// Dumps `v` under compiled model `m` into `w` via a format's `write_out` proc.
// Set `raw = true` for markup formats (`xml`, `html`) that emit via `write.to_sink_raw`.
@(require_results)
dump_to_out :: #force_inline proc(
	w: io.Writer, m: ^Model($T), v: ^T, spec: u8, write_out: Write_Out_Proc,
	opts := Dump_Opts{}, wopts := write.Options{}, sink: ^Sink = nil, allocator := context.allocator,
	raw := false,
) -> Error {
	if w.procedure == nil { return write.Error(tape.Bad_Option{"sink"}) }
	if write_out == nil { return Model_Error{kind = .Bad_Option, want = {text = "write_out"}} }
	doc := dump_document(m, v, opts, sink, allocator) or_return
	defer tape.destroy(&doc)
	werr: write.Error
	if raw {
		_, werr = write.to_sink_raw(w, &doc, spec, wopts, allocator, write_out)
	} else {
		_, werr = write.to_sink(w, &doc, spec, wopts, allocator, write_out)
	}
	return lift_write_error(werr) if werr != nil else nil
}
