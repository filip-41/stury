package sheet

import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/ops/typed"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"

// Schema validation (`check`), rewrite-only edit refusal (`commit`/`commit_document`),
// and typed struct `unmarshal`/`marshal`/`marshal_to` over XLSX and ODS spreadsheets.

@(private)
TAG :: "sheet"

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

@(private = "file")
COMMIT_UNSUPPORTED_MSG :: "XLSX/ODS is a rewrite-only binary container format; lossless edit is unsupported"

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
	return {}, edit.refuse(.Unsupported, COMMIT_UNSUPPORTED_MSG)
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
	return {}, {}, edit.refuse(.Unsupported, COMMIT_UNSUPPORTED_MSG)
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

@(private = "file")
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
