package arrow

import "base:runtime"
import "core:io"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/ops/typed"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"

// Format-surface helpers: `error_message`, `check`, `commit` (rewrite-only refusal),
// `plan_make`/`plan_destroy`, and `unmarshal`/`marshal`/`marshal_to`.

Reader :: tape.Reader
answer :: tape.answer
destroy :: tape.destroy
demand_of :: tape.demand_of

Plan :: typed.Plan
Unmarshal_Options :: typed.Unmarshal_Options
plan_destroy :: typed.plan_destroy

error_message :: proc "contextless" (buf: []u8, err: tape.Error, src: []u8) -> string {
	return tape.error_message(buf, err, src, as(.File))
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

// Lossless byte-preserving edit is unsupported on immutable columnar Arrow IPC; callers must rewrite via `write`.
@(require_results)
commit :: proc(
	ov: ^edit.Overlay,
	spec := Spec.File,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (edit.Commit_Result, edit.Error) {
	_, _, _ = ov, opts, allocator
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	return {}, edit.refuse(.Unsupported, "Arrow IPC is a rewrite-only columnar format; lossless edit is unsupported")
}

@(require_results)
commit_document :: proc(
	ov: ^edit.Overlay,
	spec := Spec.File,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (tape.Document, edit.Commit_Result, edit.Error) {
	res, err := commit(ov, spec, opts, allocator)
	return {}, res, err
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
	return typed.read_via_build(src, target, T, spec, &FORMATS, tape.FORMAT_ID_ARROW, TAG, read, opts, allocator, build, number_value)
}

@(private = "file")
marshal_emit :: proc(w: ^ops_write.Token_Tape, v: rawptr, Ti: typeid, p: ^Plan, a: runtime.Allocator) -> (Write_Error, tape.Error) {
	return typed.marshal(v, Ti, TAG, p, w, ops_write.token_tape_take, a)
}

// Marshals an Odin slice/array of structs or maps into Arrow IPC File or Stream bytes.
@(require_results)
marshal :: proc(
	value: ^$T,
	spec := Spec.File,
	opts := Write_Options{},
	enc := Encode_Options{},
	plan: ^Plan = nil,
	allocator := context.allocator,
) -> (out: []u8, err: Write_Error) {
	return ops_write.marshal_via_token_tape({}, value, T, spec, opts, {.Sort_Keys}, enc, plan, allocator, marshal_emit, write, write_to)
}

// Marshals an Odin value into Arrow IPC File or Stream and writes to `sink`.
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
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := ops_write.marshal_via_token_tape(sink, value, T, spec, opts, {.Sort_Keys}, enc, plan, allocator, marshal_emit, write, write_to)
	return err
}
