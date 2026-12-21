// `tape` is referenced only inside polymorphic `dump_out` / `dump_to_out`.
#+vet !unused-imports
// Format-adapter helpers for `dump` and `dump_to` backed by `write.to_buffer` / `write.to_sink`.
package model

import "core:io"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Dumps `v` under compiled model `m` into a newly allocated buffer via a format's `write_out` proc.
@(require_results)
dump_out :: proc(
	m: ^Model($T), v: ^T, spec: u8, write_out: write.Write_Out,
	opts := Dump_Opts{}, wopts := write.Options{}, sink: ^Sink = nil, allocator := context.allocator,
) -> (text: []u8, err: Error) {
	if write_out == nil { return nil, Model_Error{kind = .Bad_Option, want = {text = "write_out"}} }
	doc := dump_document(m, v, opts, sink, allocator) or_return
	defer tape.destroy(&doc)
	bytes, _, werr := write.to_buffer(&doc, spec, wopts, allocator, write_out)
	return bytes, lift_write_error(werr) if werr != nil else nil
}

// Dumps `v` under compiled model `m` into `w` via a format's `write_out` proc.
@(require_results)
dump_to_out :: proc(
	w: io.Writer, m: ^Model($T), v: ^T, spec: u8, write_out: write.Write_Out,
	opts := Dump_Opts{}, wopts := write.Options{}, sink: ^Sink = nil, allocator := context.allocator,
) -> Error {
	if write_out == nil { return Model_Error{kind = .Bad_Option, want = {text = "write_out"}} }
	doc := dump_document(m, v, opts, sink, allocator) or_return
	defer tape.destroy(&doc)
	_, werr := write.to_sink(w, &doc, spec, wopts, allocator, write_out)
	return lift_write_error(werr) if werr != nil else nil
}
