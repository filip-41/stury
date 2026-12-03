// Delimited-text (CSV/TSV/Plain) model loading and dumping (`load`, `dump`, `dump_to`).
package dsv

import "base:runtime"
import "core:io"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import "stury:lib/schema/model"

// Loads `src`, a delimited text of `spec`, into `out` according to compiled model `m` with full
// header/positional row decoding, cell coercion, defaults, and model validation.
@(require_results)
load :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Csv,
	sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator,
	dsv_opts := tape.Dsv_Options{},
) -> model.Error {
	if m == nil || out == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	return load_raw(model.model_view(m), src, rawptr(out), spec, sink, opts, dsv_opts, allocator)
}

@(private)
load_raw :: #force_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	spec: Spec, sink: ^model.Sink, opts: model.Load_Opts, dsv_opts: tape.Dsv_Options, allocator: runtime.Allocator,
) -> model.Error {
	switch spec {
	case .Csv:   return load_run(mv, src, out, .Csv, sink, opts, dsv_opts, allocator)
	case .Tsv:   return load_run(mv, src, out, .Tsv, sink, opts, dsv_opts, allocator)
	case .Plain: return load_run(mv, src, out, .Plain, sink, opts, dsv_opts, allocator)
	}
	return model.Model_Error{kind = .Bad_Option, want = {text = "spec"}}
}

@(private = "file")
load_run :: #force_no_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, sink: ^model.Sink, opts: model.Load_Opts, dsv_opts: tape.Dsv_Options, allocator: runtime.Allocator,
) -> model.Error {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch, format = dsv_opts}
	build_doc :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		return build(src, S, opts, a)
	}
	return model.load_via_build(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, build_doc)
}

// Dumps `v` according to compiled model `m` as delimited text of `spec` in a buffer from `allocator`.
@(require_results)
dump :: #force_inline proc(
	m: ^model.Model($T), v: ^T, spec := Spec.Csv, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> (text: []u8, err: model.Error) {
	if m == nil || v == nil { return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := check_dsv_write_opts(spec, wopts); werr != nil { return nil, werr }
	return model.dump(m, v, DUMP_WRITERS[spec], opts, wopts, sink, allocator)
}

// `dump` into `w`, through a buffer of `write.SINK_BYTES` from `allocator`. On a refusal or a failed sink
// the sink may hold a prefix of the text.
@(require_results)
dump_to :: #force_inline proc(
	w: io.Writer, m: ^model.Model($T), v: ^T, spec := Spec.Csv, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> model.Error {
	if w.procedure == nil { return Write_Error(tape.Bad_Option{"sink"}) }
	if m == nil || v == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := check_dsv_write_opts(spec, wopts); werr != nil { return werr }
	return model.dump_stream(w, m, v, DUMP_SINK_WRITERS[spec], opts, wopts, sink, allocator)
}

@(private = "file")
check_dsv_write_opts :: proc(spec: Spec, opts: Write_Options) -> Write_Error {
	if spec > max(Spec) {
		return tape.Bad_Option{"spec"}
	}
	if opts.indent != 0 || opts.tab || opts.ascii || opts.framing != .None || opts.grow_header || len(opts.header) > 0 {
		opt := "indent" if opts.indent != 0 || opts.tab else "ascii" if opts.ascii else "framing" if opts.framing != .None else "header"
		return tape.Bad_Option{opt}
	}
	_, _, _, err := resolve_options(spec, opts, nil)
	return err
}

@(private = "file", rodata)
DUMP_WRITERS := [Spec]model.Format_Write_Proc{
	.Csv   = proc(doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) { return ops_write.to_buffer(doc, u8(Spec.Csv), opts, a, write_out) },
	.Tsv   = proc(doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) { return ops_write.to_buffer(doc, u8(Spec.Tsv), opts, a, write_out) },
	.Plain = proc(doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) { return ops_write.to_buffer(doc, u8(Spec.Plain), opts, a, write_out) },
}

@(private = "file", rodata)
DUMP_SINK_WRITERS := [Spec]model.Format_Write_To_Proc{
	.Csv   = proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> (tape.Facts, Write_Error) { return ops_write.to_sink(w, doc, u8(Spec.Csv), opts, a, write_out) },
	.Tsv   = proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> (tape.Facts, Write_Error) { return ops_write.to_sink(w, doc, u8(Spec.Tsv), opts, a, write_out) },
	.Plain = proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> (tape.Facts, Write_Error) { return ops_write.to_sink(w, doc, u8(Spec.Plain), opts, a, write_out) },
}
