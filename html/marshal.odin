package html

import "base:runtime"
import "core:io"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

Plan :: typed.Plan
plan_destroy :: typed.plan_destroy

@(private)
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
	emit :: proc(w: ^Writer, v: rawptr, T: typeid, plan: ^Plan, a: runtime.Allocator) -> (Write_Error, tape.Error) {
		return typed.marshal(v, T, TAG, plan, w, token, a)
	}
	return write.marshal_via_writer(Writer, spec, opts, sink, allocator, writer_start, writer_drop, writer_end, emit, value, T, plan)
}
