package engine

import "stury:formats/arrow"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Arrow C Data Interface & C Stream Interface forwarding layer so `src/capi` accesses
// Arrow export/stream/import without importing `src/formats/arrow` directly.

Arrow_Schema       :: arrow.C_Arrow_Schema
Arrow_Array        :: arrow.C_Arrow_Array
Arrow_Array_Stream :: arrow.C_Arrow_Array_Stream
Arrow_Export_Flag  :: arrow.C_Export_Flag
Arrow_Export_Flags :: arrow.C_Export_Flags

arrow_schema_release :: arrow.c_schema_release
arrow_array_release  :: arrow.c_array_release
arrow_stream_release :: arrow.c_stream_release

@(require_results)
arrow_export_doc :: proc(
	doc: ^tape.Document,
	flags: Arrow_Export_Flags,
	out_schema: ^Arrow_Schema,
	out_array: ^Arrow_Array,
	allocator := context.allocator,
) -> ops_write.Error {
	return arrow.c_export_doc(doc, flags, out_schema, out_array, allocator)
}

@(require_results)
arrow_export_doc_stream :: proc(
	doc: ^tape.Document,
	flags: Arrow_Export_Flags,
	batch_rows: int,
	out_stream: ^Arrow_Array_Stream,
	take_doc := false,
	allocator := context.allocator,
) -> ops_write.Error {
	return arrow.c_export_doc_stream(doc, flags, batch_rows, out_stream, take_doc, allocator)
}

@(require_results)
arrow_open_ipc_stream :: proc(
	src: []u8,
	is_stream_ipc: bool,
	flags: Arrow_Export_Flags,
	opts: tape.Options,
	out_stream: ^Arrow_Array_Stream,
	allocator := context.allocator,
) -> tape.Error {
	spec := arrow.Spec.Stream if is_stream_ipc else arrow.Spec.File
	return arrow.c_open_ipc_stream(src, spec, flags, opts, out_stream, allocator)
}

@(require_results)
arrow_import_doc :: proc(
	schema: ^Arrow_Schema,
	array: ^Arrow_Array,
	allocator := context.allocator,
) -> (doc: tape.Document, err: tape.Error) {
	return arrow.c_import_doc(schema, array, allocator)
}
