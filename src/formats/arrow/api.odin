package arrow

import "base:runtime"
import "core:io"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"
import "stury:lib/ops/edit"
import "stury:lib/ops/typed"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"

// Re-exports of `tape` types and readers, plus `check`, `commit` (rewrite-only refusal),
// and `unmarshal`/`marshal`/`marshal_to` so Arrow callers match stury's standard format surface.

Document :: tape.Document
Doc_Flag :: tape.Doc_Flag
Doc_Flags :: tape.Doc_Flags
Node :: tape.Node
Node_Index :: tape.Node_Index
Kind :: tape.Kind
ROOT :: tape.ROOT
NO_NODE :: tape.NO_NODE
Format :: tape.Format
Reads :: tape.Reads

Fact :: tape.Fact
Fact_Kind :: tape.Fact_Kind
Facts :: tape.Facts
facts_of :: tape.facts_of
fact_number :: tape.fact_number
Date_Kind :: tape.Date_Kind
date_kind :: tape.date_kind

Budget :: tape.Budget
Budget_Kind :: tape.Budget_Kind
Tolerance :: tape.Tolerance
Tolerances :: tape.Tolerances
Pieces :: tape.Pieces
Runner :: tape.Runner
Read_Options :: tape.Read_Options
Duplicates :: tape.Duplicates

Step :: tape.Step
Name :: tape.Name
Index :: tape.Index
All :: tape.All
Slice :: tape.Slice
Descend :: tape.Descend
Grain :: tape.Grain
Demand :: tape.Demand
demand_of :: tape.demand_of

Error :: tape.Error
Fault :: tape.Fault
Fault_Kind :: tape.Fault_Kind
Bad_Option :: tape.Bad_Option
Exceeded :: tape.Exceeded
Piece_Gap :: tape.Piece_Gap
Span_Answer :: tape.Span_Answer
Presence :: tape.Presence
Framing :: tape.Framing
Record :: tape.Record
Bad_Record :: tape.Bad_Record

error_message :: proc "contextless" (buf: []u8, err: Error, src: []u8) -> string {
	return tape.error_message(buf, err, src, as(.File))
}

Reader :: tape.Reader
Doc_Index :: tape.Doc_Index
Children :: tape.Children
root :: tape.root
answer :: tape.answer
query :: ops_build.query
member :: tape.member
element :: tape.element
length :: tape.length
children :: tape.children
next_child :: tape.next_child
named :: tape.named
answer_node :: tape.answer_node
node_text :: tape.node_text
node_number :: tape.node_number
text_room :: tape.text_room
key_raw :: tape.key_raw
span_bytes :: tape.span_bytes
Number :: spell.Number
Number_Kind :: spell.Number_Kind
Number_Form :: tape.Number_Form
number_form :: tape.number_form
number_exact :: tape.number_exact
text_is_ascii :: tape.text_is_ascii
destroy :: tape.destroy
clone_document :: tape.clone_document
records_window :: tape.records_window
records_skip :: tape.records_skip

Plan :: typed.Plan
Unmarshal_Options :: typed.Unmarshal_Options
Raw :: typed.Raw
Typed_Refusal :: typed.Typed_Refusal
plan_destroy :: typed.plan_destroy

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
	_, _, _ = ov, opts, allocator
	if spec > max(Spec) {
		return {}, {}, tape.Bad_Option{"spec"}
	}
	return {}, {}, edit.refuse(.Unsupported, "Arrow IPC is a rewrite-only columnar format; lossless edit is unsupported")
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

// Marshals an Odin slice/array of structs or maps into Arrow IPC File or Stream bytes.
@(require_results)
marshal :: proc(
	value: ^$T,
	spec := Spec.File,
	opts := Write_Options{},
	plan: ^Plan = nil,
	allocator := context.allocator,
	enc := Encode_Options{},
) -> (out: []u8, err: Write_Error) {
	return marshal_run({}, value, T, spec, opts, enc, plan, allocator)
}

// Marshals an Odin value into Arrow IPC File or Stream and writes to `sink`.
@(require_results)
marshal_to :: proc(
	sink: io.Writer,
	value: ^$T,
	spec := Spec.File,
	opts := Write_Options{},
	plan: ^Plan = nil,
	allocator := context.allocator,
	enc := Encode_Options{},
) -> Write_Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, spec, opts, enc, plan, allocator)
	return err
}

@(private = "file")
marshal_run :: proc(
	sink: io.Writer,
	value: rawptr,
	T: typeid,
	spec: Spec,
	opts: Write_Options,
	enc: Encode_Options,
	plan: ^Plan,
	allocator: runtime.Allocator,
) -> (out: []u8, err: Write_Error) {
	emit :: proc(w: ^ops_write.Token_Tape, v: rawptr, Ti: typeid, p: ^Plan, a: runtime.Allocator) -> (Write_Error, tape.Error) {
		return typed.marshal(v, Ti, TAG, p, w, ops_write.token_tape_take, a)
	}
	return ops_write.marshal_via_token_tape(sink, value, T, spec, opts, {.Sort_Keys}, enc, plan, allocator, emit, write, write_to)
}
