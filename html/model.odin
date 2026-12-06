// HTML5 model loading and dumping (`load`, `load_fragment`, `dump`, `dump_to`).
package html

import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import "stury:lib/schema/model"

// Loads `src`, an HTML5 text of `spec`, into `out` according to compiled model `m` with full
// markup `.Group` repeated-element grouping, attributes, `#text`, and model validation.
@(require_results)
load :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Html,
	sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator,
	xml_opts := tape.Xml_Options{},
) -> model.Error {
	if m == nil || out == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	return load_raw(model.model_view(m), src, rawptr(out), spec, {}, sink, opts, xml_opts, allocator)
}

// Loads `src`, an HTML5 fragment parsed with `fopts`, into `out` according to compiled model `m`.
@(require_results)
load_fragment :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, fopts := Fragment_Options{},
	sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator,
	xml_opts := tape.Xml_Options{},
) -> model.Error {
	if m == nil || out == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	return load_raw(model.model_view(m), src, rawptr(out), .Fragment, fopts, sink, opts, xml_opts, allocator)
}

@(private = "file")
Html_Load_Opts :: struct {
	using opts: Options,
	fopts:      Fragment_Options,
}

@(private = "file")
load_raw :: #force_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	spec: Spec, fopts: Fragment_Options, sink: ^model.Sink, opts: model.Load_Opts, xml_opts: tape.Xml_Options, allocator: runtime.Allocator,
) -> model.Error {
	hook.probe_stack(READ_STACK)
	switch spec {
	case .Html:     return load_run(mv, src, out, .Html, fopts, sink, opts, xml_opts, allocator)
	case .Fragment: return load_run(mv, src, out, .Fragment, fopts, sink, opts, xml_opts, allocator)
	}
	return model.Model_Error{kind = .Bad_Option, want = {text = "spec"}}
}

@(private = "file")
load_run :: #force_no_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, fopts: Fragment_Options, sink: ^model.Sink, opts: model.Load_Opts, xml_opts: tape.Xml_Options, allocator: runtime.Allocator,
) -> model.Error {
	walk_opts := Html_Load_Opts{
		opts  = Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch, format = xml_opts},
		fopts = fopts,
	}
	build_doc :: proc(src: []u8, wopts: Html_Load_Opts, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		when S == .Fragment {
			return build_fragment(src, wopts.fopts, wopts.opts, a)
		} else {
			return build(src, S, wopts.opts, a)
		}
	}
	return model.load_via_build(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, build_doc)
}

// Dumps `v` according to compiled model `m` as HTML5 of `spec` in a buffer from `allocator`.
@(require_results)
dump :: #force_inline proc(
	m: ^model.Model($T), v: ^T, spec := Spec.Html, opts := model.Dump_Opts{}, wopts := Write_Options{},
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
	w: io.Writer, m: ^model.Model($T), v: ^T, spec := Spec.Html, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> model.Error {
	if w.procedure == nil { return Write_Error(tape.Bad_Option{"sink"}) }
	if m == nil || v == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := write_check(u8(spec), wopts); werr != nil { return werr }
	return model.dump_stream(w, m, v, DUMP_SINK_WRITERS[spec], opts, wopts, sink, allocator)
}

@(private = "file", rodata)
DUMP_WRITERS := [Spec]model.Format_Write_Proc{
	.Html     = proc(doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) { return ops_write.to_buffer_raw(doc, u8(Spec.Html), opts, a, write_out) },
	.Fragment = proc(doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) { return ops_write.to_buffer_raw(doc, u8(Spec.Fragment), opts, a, write_out) },
}

@(private = "file", rodata)
DUMP_SINK_WRITERS := [Spec]model.Format_Write_To_Proc{
	.Html     = proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> (tape.Facts, Write_Error) { return ops_write.to_sink_raw(w, doc, u8(Spec.Html), opts, a, write_out) },
	.Fragment = proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> (tape.Facts, Write_Error) { return ops_write.to_sink_raw(w, doc, u8(Spec.Fragment), opts, a, write_out) },
}
