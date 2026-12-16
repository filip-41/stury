package stury

import "core:io"
import "stury:engine"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Format specification union, lookup, detection, route planning/explain, and cross-format conversion over the engine registry.

Spec :: engine.Spec
Format_Error :: engine.Format_Error
Diff_Error :: engine.Diff_Error

// Format lookup and content sniffing.
format_by_name :: engine.format_by_name
format_of_path :: engine.format_of_path
detect_format :: engine.detect_format

// Cross-format conversion (buffer or streaming `io.Writer`), with transparent gzip/zstd decompression.
format :: proc {
	format_bytes,
	format_to_writer,
}

@(private = "file", require_results)
format_bytes :: proc(
	src: []u8, from, to: Spec,
	read := tape.Options{}, opts := ops_write.Options{}, allocator := context.allocator,
) -> (text: []u8, dropped: tape.Facts, err: Format_Error) {
	if from == nil { return nil, {}, tape.Error(tape.Bad_Option{"from"}) }
	if to == nil { return nil, {}, ops_write.Error(tape.Bad_Option{"to"}) }
	eff, owned, derr := maybe_decompress_opt(src, from, read, allocator)
	if derr != nil { return nil, {}, derr }
	defer if owned { delete(eff, allocator) }
	return engine.format(eff, from, to, read, opts, allocator)
}

@(private = "file", require_results)
format_to_writer :: proc(
	sink: io.Writer, src: []u8, from, to: Spec,
	read := tape.Options{}, opts := ops_write.Options{}, allocator := context.allocator,
) -> (dropped: tape.Facts, err: Format_Error) {
	if from == nil { return {}, tape.Error(tape.Bad_Option{"from"}) }
	if to == nil { return {}, ops_write.Error(tape.Bad_Option{"to"}) }
	eff, owned, derr := maybe_decompress_opt(src, from, read, allocator)
	if derr != nil { return {}, derr }
	defer if owned { delete(eff, allocator) }
	return engine.format_to(sink, eff, from, to, read, opts, allocator)
}
