// XML schema validation (`check`) and model loading/dumping (`load`, `dump`, `dump_to`).
package xml

import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/model"

// Validates `src`, an XML 1.0 text of `spec`, against compiled schema `plan` by streaming tokens
// directly into `schema_check.Checker` with zero intermediate `tape.Document` allocation.
// Loads lazy DTD entity definitions via `FORMATS[.Xml].text_ext` when needed.
@(require_results)
check :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, spec := Spec.Xml, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator, xml_opts := tape.Xml_Options{}) -> schema_check.Result {
	hook.probe_stack(READ_STACK)
	switch spec {
	case .Xml:
		if xml_opts.arrays != .Auto {
			return {valid = false, err = {kind = .Bad_Option, keyword = "format", walk_err = tape.Bad_Option{"format"}}}
		}
		lax := opts.budget.steps != 0
		if opts.dups == .Refuse {
			return check_as(src, plan, .Xml, true, true, opts, xml_opts, sink, allocator) if lax else check_as(src, plan, .Xml, false, true, opts, xml_opts, sink, allocator)
		}
		return check_as(src, plan, .Xml, true, false, opts, xml_opts, sink, allocator) if lax else check_as(src, plan, .Xml, false, false, opts, xml_opts, sink, allocator)
	}
	return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
}

@(private = "file")
check_as :: #force_no_inline proc(src: []u8, plan: ^schema_check.Plan, $S: Spec, $LAX, $REFUSE: bool, opts: schema_check.Options, xml_opts: tape.Xml_Options, sink: ^schema_check.Sink, allocator: runtime.Allocator) -> schema_check.Result {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch, format = xml_opts}
	when REFUSE {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Refusing_Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return walk_text(src, S, LAX, opts, h, regs, a, ctx, schema_check.refusing_hook)
		}
		return schema_check.check_stream(src, plan, &FORMATS[S], opts, walk_opts, sink, allocator, schema_check.Refusing_Checker, walk)
	} else {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return walk_text(src, S, LAX, opts, h, regs, a, ctx, schema_check.checker_hook)
		}
		build_last :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return build(src, S, opts, a)
		}
		return schema_check.check_stream(src, plan, &FORMATS[S], opts, walk_opts, sink, allocator, schema_check.Checker, walk, build_last)
	}
}

// Loads `src`, an XML text of `spec`, into `out` according to compiled model `m` with full
// markup `.Group` repeated-element grouping, attributes, `#text`, DTD entities, and model validation.
@(require_results)
load :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Xml,
	sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator,
	xml_opts := tape.Xml_Options{},
) -> model.Error {
	if m == nil || out == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	return load_raw(model.model_view(m), src, rawptr(out), spec, sink, opts, xml_opts, allocator)
}

@(private = "file")
load_raw :: #force_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	spec: Spec, sink: ^model.Sink, opts: model.Load_Opts, xml_opts: tape.Xml_Options, allocator: runtime.Allocator,
) -> model.Error {
	hook.probe_stack(READ_STACK)
	switch spec {
	case .Xml: return load_run(mv, src, out, .Xml, sink, opts, xml_opts, allocator)
	}
	return model.Model_Error{kind = .Bad_Option, want = {text = "spec"}}
}

@(private = "file")
load_run :: #force_no_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, sink: ^model.Sink, opts: model.Load_Opts, xml_opts: tape.Xml_Options, allocator: runtime.Allocator,
) -> model.Error {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch, format = xml_opts}
	build_doc :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		return build(src, S, opts, a)
	}
	return model.load_via_build(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, build_doc)
}

// Dumps `v` according to compiled model `m` as XML of `spec` in a buffer from `allocator`.
@(require_results)
dump :: #force_inline proc(
	m: ^model.Model($T), v: ^T, spec := Spec.Xml, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> (text: []u8, err: model.Error) {
	if m == nil || v == nil { return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := write_check(u8(spec), wopts); werr != nil { return nil, werr }
	return model.dump(m, v, DUMP_WRITERS[spec], opts, wopts, sink, allocator)
}

// `dump` into `w`, through a buffer of `write.SINK_BYTES` from `allocator`. On a refusal or a failed sink
// the sink may hold a prefix of the text.
@(require_results)
dump_to :: #force_inline proc(
	w: io.Writer, m: ^model.Model($T), v: ^T, spec := Spec.Xml, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> model.Error {
	if w.procedure == nil { return Write_Error(tape.Bad_Option{"sink"}) }
	if m == nil || v == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := write_check(u8(spec), wopts); werr != nil { return werr }
	return model.dump_stream(w, m, v, DUMP_SINK_WRITERS[spec], opts, wopts, sink, allocator)
}

@(private = "file", rodata)
DUMP_WRITERS := [Spec]model.Format_Write_Proc{
	.Xml = proc(doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) { return ops_write.to_buffer_raw(doc, u8(Spec.Xml), opts, a, write_out) },
}

@(private = "file", rodata)
DUMP_SINK_WRITERS := [Spec]model.Format_Write_To_Proc{
	.Xml = proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> (tape.Facts, Write_Error) { return ops_write.to_sink_raw(w, doc, u8(Spec.Xml), opts, a, write_out) },
}
