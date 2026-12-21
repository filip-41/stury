package arrow

import "base:runtime"
import "core:io"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"

// Format-surface helpers: `error_message`, `check`, `plan_make`/`plan_destroy`, and `unmarshal`/`marshal`/`marshal_to`.

Plan :: typed.Plan
Unmarshal_Options :: typed.Unmarshal_Options
plan_destroy :: typed.plan_destroy

error_message :: proc "contextless" (buf: []u8, err: tape.Error, src: []u8, spec := Spec.File) -> string {
	return tape.error_message(buf, err, src, as(spec))
}

@(private = "file")
TAG :: "arrow"

// Precompiles a typed plan for `T` reusing it across `unmarshal` and `marshal` calls.
@(require_results)
plan_make :: proc($T: typeid, opts := typed.Plan_Options{}, allocator := context.allocator) -> (Plan, tape.Error) {
	return typed.plan_make(T, TAG, opts, allocator)
}

// Schema validation over an Arrow IPC buffer against a compiled `schema_check.Plan`.
@(require_results)
check :: proc(
	src: []u8,
	plan: ^schema_check.Plan,
	spec := Spec.File,
	opts := schema_check.Options{},
	sink: ^schema_check.Sink = nil,
	allocator := context.allocator,
) -> schema_check.Result {
	return schema_check.check_via_build(src, plan, spec, opts, sink, allocator, build)
}

// Unmarshals an Arrow IPC File or Stream into an Odin target value (typically `[]Row_Struct` or `[dynamic]Row_Struct`).
@(require_results)
unmarshal :: proc(
	src: []u8,
	target: ^$T,
	spec := Spec.File,
	read := Unmarshal_Options{},
	opts := Options{},
	allocator := context.allocator,
) -> tape.Error {
	return typed.read_via_build(src, target, T, spec, &FORMATS, tape.FORMAT_ID_ARROW, TAG, read, opts, allocator, build, tape.binary_number_value)
}

@(private = "file")
marshal_emit :: proc(w: ^ops_write.Token_Tape, v: rawptr, Ti: typeid, p: ^Plan, a: runtime.Allocator) -> (Write_Error, tape.Error) {
	return typed.marshal(v, Ti, TAG, p, w, ops_write.token_tape_take, a)
}

// Marshals an Odin slice/array of structs or maps into Arrow IPC File or Stream bytes.
// Note: default `enc := Encode_Options{}` writes uncompressed `.None`; CLI/engine passes `DEFAULT_ENCODE_OPTIONS` (`.LZ4_Frame`).
@(require_results)
marshal :: proc(
	value: ^$T,
	spec := Spec.File,
	opts := Write_Options{},
	enc := Encode_Options{},
	plan: ^Plan = nil,
	allocator := context.allocator,
) -> (out: []u8, err: Write_Error) {
	return ops_write.marshal_via_token_tape({}, false, value, T, spec, opts, {.Sort_Keys}, enc, plan, allocator, marshal_emit, write, write_to)
}

// Marshals an Odin value into Arrow IPC File or Stream and writes to `sink`.
// Note: default `enc := Encode_Options{}` writes uncompressed `.None`; CLI/engine passes `DEFAULT_ENCODE_OPTIONS` (`.LZ4_Frame`).
@(require_results)
marshal_to :: proc(
	sink: io.Writer,
	value: ^$T,
	spec := Spec.File,
	opts := Write_Options{},
	enc := Encode_Options{},
	plan: ^Plan = nil,
	allocator := context.allocator,
) -> Write_Error {
	_, err := ops_write.marshal_via_token_tape(sink, true, value, T, spec, opts, {.Sort_Keys}, enc, plan, allocator, marshal_emit, write, write_to)
	return err
}
