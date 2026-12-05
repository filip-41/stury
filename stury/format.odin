package stury

import "core:io"
import "stury:engine"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Format specification union, lookup, detection, route planning/explain, and cross-format conversion over the engine registry.

Spec :: engine.Spec
Format_Error :: engine.Format_Error
Diff_Error :: engine.Diff_Error
Compression_Kind :: engine.Compression_Kind

// Query routing and explain types.
Route_Options :: engine.Route_Options
Decision :: engine.Decision

// Format lookup, compression detection, and content sniffing.
format_by_name :: engine.format_by_name
format_of_path :: engine.format_of_path
detect_format :: engine.detect_format
detect_compression :: engine.detect_compression
strip_compression_suffix :: engine.strip_compression_suffix

// Route planning and human/JSON explain formatting.
decide :: engine.decide
explain :: engine.explain
explain_plan :: engine.explain_plan
route_kind_name :: engine.route_kind_name
route_why_text :: engine.route_why_text
plan_pin_of :: engine.plan_pin_of
explain_pin_json :: engine.explain_pin_json
parse_plan_pin_json :: engine.parse_plan_pin_json
compare_plan_pin :: engine.compare_plan_pin

// Cross-format conversion (buffer or streaming `io.Writer`), with transparent gzip/zstd decompression.
format :: proc {
	format_bytes,
	format_to_writer,
}

@(private = "file", require_results)
format_bytes :: proc(
	src: []u8,
	from, to: Spec,
	read := tape.Options{},
	opts := ops_write.Options{},
	allocator := context.allocator,
) -> (text: []u8, dropped: tape.Facts, err: Format_Error) {
	if from == nil { return nil, {}, tape.Error(tape.Bad_Option{"from"}) }
	if to == nil { return nil, {}, ops_write.Error(tape.Bad_Option{"to"}) }
	doc, rerr := build(src, from, read, allocator)
	if rerr != nil { return nil, {}, rerr }
	defer tape.destroy_document(&doc)
	wtext, wdropped, werr := engine.write(&doc, to, opts, allocator)
	if werr != nil { return nil, {}, werr }
	return wtext, wdropped, nil
}

@(private = "file", require_results)
format_to_writer :: proc(
	sink: io.Writer,
	src: []u8,
	from, to: Spec,
	read := tape.Options{},
	opts := ops_write.Options{},
	allocator := context.allocator,
) -> (dropped: tape.Facts, err: Format_Error) {
	if from == nil { return {}, tape.Error(tape.Bad_Option{"from"}) }
	if to == nil { return {}, ops_write.Error(tape.Bad_Option{"to"}) }
	doc, rerr := build(src, from, read, allocator)
	if rerr != nil { return {}, rerr }
	defer tape.destroy_document(&doc)
	wdropped, werr := engine.write_to(sink, &doc, to, opts, allocator)
	if werr != nil { return {}, werr }
	return wdropped, nil
}
