package html

import "base:runtime"
import "core:io"
import "stury:lib/codec/markup"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed HTML5 marshaling (`plan_make`, `marshal`, `marshal_to`) and unmarshaling (`unmarshal`).

Plan :: typed.Plan
plan_destroy :: typed.plan_destroy
Unmarshal_Options :: typed.Unmarshal_Options
Raw :: typed.Raw
Typed_Refusal :: typed.Typed_Refusal

@(private = "file")
TAG :: "html"

@(require_results)
plan_make :: proc($T: typeid, opts := typed.Plan_Options{}, allocator := context.allocator) -> (Plan, tape.Error) {
	return typed.plan_make(T, TAG, opts, allocator)
}

marshal :: proc(value: ^$T, spec := Spec.Html, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: Write_Error) {
	return marshal_run({}, value, T, spec, opts, plan, allocator)
}

marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Html, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, spec, opts, plan, allocator)
	return err
}

@(private = "file")
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	write_check(u8(spec), opts) or_return
	w: write.Tape_Writer
	write.tape_writer_start(&w, u8(spec), opts, sink, allocator, write_out) or_return
	take :: proc(tw: ^write.Tape_Writer, kind: write.Token_Kind, text := "") -> Write_Error {
		return write.token_tape_take(&tw.tokens, kind, text)
	}
	werr, terr := typed.marshal(value, T, TAG, plan, &w, take, allocator)
	if werr != nil || terr != nil {
		write.tape_writer_drop(&w)
		return nil, werr if werr != nil else write.typed_error(terr)
	}
	return write.tape_writer_end(&w)
}

@(require_results)
unmarshal :: proc(src: []u8, target: ^$T, spec := Spec.Html, read := Unmarshal_Options{}, opts := Options{}, allocator := context.allocator) -> tape.Error {
	return unmarshal_into(src, target, T, spec, read, opts, allocator)
}

@(private = "file")
html_build_doc :: proc(src: []u8, opts: tape.Options, scratch: runtime.Allocator, ctx: rawptr) -> (tape.Document, tape.Error) {
	spec := (^Spec)(ctx)^
	return build(src, spec, opts, scratch)
}

@(private = "file")
unmarshal_into :: proc(src: []u8, target: rawptr, T: typeid, spec: Spec, read: Unmarshal_Options, opts: Options, caller: runtime.Allocator) -> tape.Error {
	if spec > max(Spec) { return tape.Bad_Option{"spec"} }
	s := spec
	cfg := markup.Unmarshal_Config{tag = TAG, rules = &RULES, table_key = table_key_text}
	return markup.unmarshal_doc(src, target, T, &FORMATS[spec], read, opts, cfg, html_build_doc, &s, caller)
}
