// Streaming MessagePack model loading (zero intermediate `tape.Document`) and MessagePack model dumping.
package msgpack

import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/model"

// Loads `src`, a MessagePack item of `spec`, directly into `out` according to compiled model `m`
// by streaming tokens over the format walk with zero intermediate `tape.Document` allocation.
@(require_results)
load :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Msgpack,
	sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator,
) -> model.Error {
	if m == nil || out == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	return load_raw(model.model_view(m), src, rawptr(out), spec, sink, opts, allocator)
}

@(private)
load_raw :: #force_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	spec: Spec, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	hook.probe_stack(READ_STACK)
	lax := opts.budget.steps != 0
	refuse := opts.dups == .Default || opts.dups == .Refuse
	switch spec {
	case .Msgpack: return load_as(mv, src, out, .Msgpack, lax, refuse, sink, opts, allocator)
	case .Compact: return load_as(mv, src, out, .Compact, lax, refuse, sink, opts, allocator)
	}
	return model.Model_Error{kind = .Bad_Option, want = {text = "spec"}}
}

@(private)
load_as :: #force_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, lax, refuse: bool, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	if refuse {
		return load_run(mv, src, out, S, true, true, sink, opts, allocator) if lax else load_run(mv, src, out, S, false, true, sink, opts, allocator)
	}
	return load_run(mv, src, out, S, true, false, sink, opts, allocator) if lax else load_run(mv, src, out, S, false, false, sink, opts, allocator)
}

@(private)
load_run :: #force_no_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, $LAX, $REFUSE: bool, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch}
	build_fb :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) { return build(src, S, opts, a) }
	when REFUSE {
		walk_unused :: proc "contextless" (src: []u8, opts: Options, h: ^model.Stream_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return 0, nil, false
		}
		walk_refusing :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^model.Refusing_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			on :: #force_inline proc "contextless" (h: ^model.Refusing_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return model.refusing_loader_hook(h, s, t, number_in_place) }
			return walk_text(src, S, LAX, opts, h, regs, a, ctx, on)
		}
		return model.load_stream_raw(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, walk_unused, walk_refusing, build_fb)
	} else {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^model.Stream_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			on :: #force_inline proc "contextless" (h: ^model.Stream_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return model.stream_loader_hook(h, s, t, number_in_place) }
			return walk_text(src, S, LAX, opts, h, regs, a, ctx, on)
		}
		walk_refusing_unused :: proc "contextless" (src: []u8, opts: Options, h: ^model.Refusing_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return 0, nil, false
		}
		return model.load_stream_raw(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, walk, walk_refusing_unused, build_fb)
	}
}

// Dumps `v` according to compiled model `m` as MessagePack of `spec` in a buffer from `allocator`.
@(require_results)
dump :: proc(
	m: ^model.Model($T), v: ^T, spec := Spec.Msgpack, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> (item: []u8, err: model.Error) {
	if m == nil || v == nil { return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := check_write_opts(u8(spec), wopts); werr != nil { return nil, werr }
	fn := dump_write_compact if spec == .Compact else dump_write_msgpack
	return model.dump(m, v, fn, opts, wopts, sink, allocator)
}

// `dump` into `w`, through a buffer of `write.SINK_BYTES` from `allocator`.
@(require_results)
dump_to :: proc(
	w: io.Writer, m: ^model.Model($T), v: ^T, spec := Spec.Msgpack, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> model.Error {
	if w.procedure == nil { return Write_Error(tape.Bad_Option{"sink"}) }
	if m == nil || v == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := check_write_opts(u8(spec), wopts); werr != nil { return werr }
	fn := dump_write_compact_to if spec == .Compact else dump_write_msgpack_to
	return model.dump_stream(w, m, v, fn, opts, wopts, sink, allocator)
}

@(private = "file")
dump_write_msgpack :: proc(doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) {
	return write(doc, .Msgpack, opts, allocator)
}

@(private = "file")
dump_write_compact :: proc(doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) {
	return write(doc, .Compact, opts, allocator)
}

@(private = "file")
dump_write_msgpack_to :: proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, Write_Error) {
	return write_to(w, doc, .Msgpack, opts, allocator)
}

@(private = "file")
dump_write_compact_to :: proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, Write_Error) {
	return write_to(w, doc, .Compact, opts, allocator)
}
