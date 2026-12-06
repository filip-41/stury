package sheet

import "base:runtime"
import "core:io"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"
import "stury:lib/ops/edit"
import "stury:lib/ops/typed"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"

// Re-exports of `tape` types and readers, plus `check`, `commit` (rewrite-only refusal),
// and `unmarshal`/`marshal`/`marshal_to` matching stury's standard format surface.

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
	return tape.error_message(buf, err, src, as(.Xlsx))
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

@(private)
TAG :: "sheet"

// Precompiles a typed plan for `T` reusing it across `unmarshal` and `marshal` calls.
@(require_results)
plan_make :: proc($T: typeid, opts := typed.Plan_Options{}, allocator := context.allocator) -> (Plan, tape.Error) {
	return typed.plan_make(T, TAG, opts, allocator)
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
	sheet_opts := Sheet_Options{},
) -> schema_check.Result {
	if spec > max(Spec) {
		return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
	}
	read_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch}
	if sheet_opts.sheet != "" || sheet_opts.no_header || sheet_opts.all_sheets {
		read_opts.format = sheet_opts
	}
	doc, berr := build(src, spec, read_opts, allocator)
	if berr != nil {
		_, is_ex := berr.(tape.Exceeded)
		_, is_oom := berr.(runtime.Allocator_Error)
		k := schema_check.Error_Kind.Exceeded if is_ex else .No_Memory if is_oom else .Walk
		return {valid = false, err = {kind = k, walk_err = berr}, allocator = allocator}
	}
	defer tape.destroy(&doc)
	return schema_check.check_document(&doc, plan, opts, sink, allocator)
}

// Lossless byte-preserving edit is unsupported on ZIP-compressed spreadsheets; callers must rewrite via `write`.
@(require_results)
commit :: proc(
	ov: ^edit.Overlay,
	spec := Spec.Xlsx,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (edit.Commit_Result, edit.Error) {
	_, _, _ = ov, opts, allocator
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	return {}, edit.refuse(.Unsupported, "XLSX/ODS is a rewrite-only binary container format; lossless edit is unsupported")
}

@(require_results)
commit_document :: proc(
	ov: ^edit.Overlay,
	spec := Spec.Xlsx,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (tape.Document, edit.Commit_Result, edit.Error) {
	_, _, _ = ov, opts, allocator
	if spec > max(Spec) {
		return {}, {}, tape.Bad_Option{"spec"}
	}
	return {}, {}, edit.refuse(.Unsupported, "XLSX/ODS is a rewrite-only binary container format; lossless edit is unsupported")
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
	eff_read := read
	eff_read.borrow_strings = false
	switch spec {
	case .Xlsx:
		return unmarshal_spec(src, target, T, .Xlsx, eff_read, opts, allocator)
	case .Ods:
		return unmarshal_spec(src, target, T, .Ods, eff_read, opts, allocator)
	}
	return tape.Bad_Option{"spec"}
}

@(private = "file")
unmarshal_walk_doc :: proc(
	doc: ^tape.Document,
	h: ^typed.Text_Reader,
	regs: ^hook.Regs,
	a: runtime.Allocator,
) -> (u64, tape.Error, bool) {
	h.base = raw_data(doc.src)
	h.len = u64(len(doc.src))
	act: hook.Action
	emit_err: tape.Error
	typed.emit_doc_subtree(doc, tape.ROOT, h, regs, &act, number_value, a, &emit_err)
	if emit_err != nil {
		return 0, emit_err, false
	}
	return u64(len(doc.src)), nil, .Tolerated in doc.flags
}

@(private)
unmarshal_spec :: proc(
	src: []u8,
	target: rawptr,
	T: typeid,
	$S: Spec,
	read: Unmarshal_Options,
	opts: Options,
	allocator: runtime.Allocator,
) -> tape.Error {
	walk :: proc "contextless" (
		src: []u8,
		opts: Options,
		h: ^typed.Text_Reader,
		regs: ^hook.Regs,
		a: runtime.Allocator,
		ctx: ^runtime.Context,
	) -> (u64, tape.Error, bool) {
		context = ctx^
		doc, berr := build(src, S, opts, a)
		if berr != nil {
			return 0, berr, false
		}
		defer tape.destroy(&doc)
		return unmarshal_walk_doc(&doc, h, regs, a)
	}
	return typed.read(src, target, T, &FORMATS[S], TAG, opts, read, allocator, typed.Text_Reader, walk)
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

@(private)
marshal_run :: proc(
	sink: io.Writer,
	value: rawptr,
	T: typeid,
	spec: Spec,
	opts: Write_Options,
	plan: ^Plan,
	allocator: runtime.Allocator,
) -> (out: []u8, err: Write_Error) {
	if cerr := ops_write.check_options(u8(spec), u8(max(Spec)), opts, {.Sort_Keys, .Sheet_Format}); cerr != nil {
		return nil, cerr
	}
	tt: ops_write.Token_Tape
	if serr := ops_write.token_tape_start(&tt, false, 0, allocator); serr != nil {
		return nil, serr
	}
	defer ops_write.token_tape_drop(&tt)
	werr, merr := typed.marshal(value, T, TAG, plan, &tt, ops_write.token_tape_take, allocator)
	if werr != nil {
		return nil, werr
	}
	if merr != nil {
		return nil, ops_write.typed_error(merr)
	}
	if !ops_write.token_tape_done(&tt) {
		return nil, ops_write.Refused{0, .Malformed}
	}
	doc, derr := ops_write.token_tape_document(&tt)
	if derr != nil {
		return nil, derr
	}
	if sink.procedure != nil {
		_, aerr := write_to(sink, &doc, spec, opts, allocator)
		return nil, aerr
	}
	bytes, _, aerr := write(&doc, spec, opts, allocator)
	return bytes, aerr
}
