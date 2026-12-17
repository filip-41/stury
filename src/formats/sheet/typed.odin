package sheet

import "base:runtime"
import "core:io"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"

// Schema validation (`check`), and typed struct `unmarshal`/`marshal`/`marshal_to`
// over XLSX and ODS spreadsheets.

@(private)
TAG :: "sheet"

@(private = "file", require_results)
build_no_map :: proc(src: []u8, spec: Spec, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
	return build_internal(src, spec, opts, a, attach_map = false)
}

// Schema validation over an XLSX or ODS buffer against a compiled `schema_check.Plan`.
@(require_results)
check :: proc(
	src: []u8,
	plan: ^schema_check.Plan,
	spec := Spec.Xlsx,
	opts := schema_check.Options{},
	sink: ^schema_check.Sink = nil,
	allocator := context.allocator,
) -> schema_check.Result {
	if spec > max(Spec) {
		return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
	}
	sheet_opts, ok := opts.format.(tape.Sheet_Options)
	if !ok && opts.format != nil {
		return {valid = false, err = {kind = .Bad_Option, keyword = "format", walk_err = tape.Bad_Option{"format"}}}
	}
	fopts: tape.Format_Options
	if ok {
		fopts = sheet_opts
	}
	return schema_check.check_via_build(src, plan, spec, opts, sink, allocator, build_no_map, fopts)
}

// Unmarshals an XLSX or ODS spreadsheet into an Odin target value (typically `[]Row_Struct` or `[dynamic]Row_Struct`).
@(require_results)
unmarshal :: proc(
	src: []u8,
	target: ^$T,
	spec := Spec.Xlsx,
	read := Unmarshal_Options{},
	opts := Options{},
	allocator := context.allocator,
) -> tape.Error {
	return typed.read_via_build(src, target, T, spec, &FORMATS, tape.FORMAT_ID_SHEET, TAG, read, opts, allocator, build_no_map, number_value)
}

// Marshals an Odin slice/array of structs or maps into XLSX or ODS bytes.
@(require_results)
marshal :: proc(
	value: ^$T,
	spec := Spec.Xlsx,
	opts := Write_Options{},
	plan: ^Plan = nil,
	allocator := context.allocator,
) -> (out: []u8, err: Write_Error) {
	return marshal_run({}, value, T, spec, opts, plan, allocator)
}

// Marshals an Odin value into XLSX or ODS and writes to `sink`.
@(require_results)
marshal_to :: proc(
	sink: io.Writer,
	value: ^$T,
	spec := Spec.Xlsx,
	opts := Write_Options{},
	plan: ^Plan = nil,
	allocator := context.allocator,
) -> Write_Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, spec, opts, plan, allocator)
	return err
}

@(private = "file")
marshal_run :: proc(
	sink: io.Writer,
	value: rawptr,
	T: typeid,
	spec: Spec,
	opts: Write_Options,
	plan: ^Plan,
	allocator: runtime.Allocator,
) -> (out: []u8, err: Write_Error) {
	emit :: proc(w: ^ops_write.Token_Tape, v: rawptr, Ti: typeid, p: ^Plan, a: runtime.Allocator) -> (Write_Error, tape.Error) {
		return typed.marshal(v, Ti, TAG, p, w, ops_write.token_tape_take, a)
	}
	write_buf :: proc(doc: ^tape.Document, s: Spec, o: Write_Options, _: struct{}, a: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) {
		return write(doc, s, o, a)
	}
	write_sink :: proc(sk: io.Writer, doc: ^tape.Document, s: Spec, o: Write_Options, _: struct{}, a: runtime.Allocator) -> (tape.Facts, Write_Error) {
		return write_to(sk, doc, s, o, a)
	}
	return ops_write.marshal_via_token_tape(sink, value, T, spec, opts, {.Sort_Keys, .Sheet_Format}, struct{}{}, plan, allocator, emit, write_buf, write_sink)
}
