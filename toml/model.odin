// Streaming TOML schema validation (`check`) and model loading/dumping (`load`, `dump`, `dump_to`).
package toml

import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/model"

// The stack room a TOML schema read probes up front (matching `json`/`xml`/`cbor`).
@(private = "file")
READ_STACK :: 48 * 1024

// Validates `src`, a TOML text of `spec`, against compiled schema `plan` by streaming tokens
// directly into `schema_check.Checker` with zero intermediate `tape.Document` allocation.
// Preserves per-spec dead-stripping. Duplicate keys are natively refused by the TOML walk.
@(require_results)
check :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, spec := Spec.Toml_1_1, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	hook.probe_stack(READ_STACK)
	lax := opts.budget.steps != 0
	switch spec {
	case .Toml_1_0:
		return check_as(src, plan, .Toml_1_0, true, opts, sink, allocator) if lax else check_as(src, plan, .Toml_1_0, false, opts, sink, allocator)
	case .Toml_1_1:
		return check_as(src, plan, .Toml_1_1, true, opts, sink, allocator) if lax else check_as(src, plan, .Toml_1_1, false, opts, sink, allocator)
	}
	return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
}

@(private = "file")
check_as :: #force_no_inline proc(src: []u8, plan: ^schema_check.Plan, $S: Spec, $LAX: bool, opts: schema_check.Options, sink: ^schema_check.Sink, allocator: runtime.Allocator) -> schema_check.Result {
	if opts.dups == .All {
		refused := tape.Error(tape.Bad_Option{"dups"})
		return {valid = false, err = {kind = .Bad_Option, keyword = "dups", walk_err = refused}}
	}
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch}
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, schema_check.checker_hook)
	}
	build_last :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		return build(src, S, opts, a)
	}
	return schema_check.check_stream(src, plan, &FORMATS[S], opts, walk_opts, sink, allocator, schema_check.Checker, walk, build_last)
}

// Loads `src`, a TOML text of `spec`, directly into `out` according to compiled model `m`
// by streaming tokens over the format walk with zero intermediate `tape.Document` allocation.
@(require_results)
load :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Toml_1_1,
	sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator,
) -> model.Error {
	if m == nil || out == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	return load_raw(model.model_view(m), src, rawptr(out), spec, sink, opts, allocator)
}

@(private = "file")
load_raw :: #force_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	spec: Spec, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	hook.probe_stack(READ_STACK)
	lax := opts.budget.steps != 0
	refuse := opts.dups == .Default || opts.dups == .Refuse
	switch spec {
	case .Toml_1_0: return load_as(mv, src, out, .Toml_1_0, lax, refuse, sink, opts, allocator)
	case .Toml_1_1: return load_as(mv, src, out, .Toml_1_1, lax, refuse, sink, opts, allocator)
	}
	return model.Model_Error{kind = .Bad_Option, want = {text = "spec"}}
}

@(private = "file")
load_as :: #force_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, lax, refuse: bool, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	if refuse {
		return load_run(mv, src, out, S, true, model.Refusing_Loader, sink, opts, allocator) if lax else load_run(mv, src, out, S, false, model.Refusing_Loader, sink, opts, allocator)
	}
	return load_run(mv, src, out, S, true, model.Stream_Loader, sink, opts, allocator) if lax else load_run(mv, src, out, S, false, model.Stream_Loader, sink, opts, allocator)
}

@(private = "file")
load_run :: #force_no_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, $LAX: bool, $H: typeid, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch}
	build_fb :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) { return build(src, S, opts, a) }
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		on :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return model.loader_hook(h, s, t, number_value) }
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, on)
	}
	return model.load_stream_one(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, H, walk, build_fb)
}

// Dumps `v` according to compiled model `m` as TOML of `spec` in a buffer from `allocator`.
@(require_results)
dump :: #force_inline proc(
	m: ^model.Model($T), v: ^T, spec := Spec.Toml_1_1, opts := model.Dump_Opts{}, wopts := Write_Options{},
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
	w: io.Writer, m: ^model.Model($T), v: ^T, spec := Spec.Toml_1_1, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> model.Error {
	if w.procedure == nil { return Write_Error(tape.Bad_Option{"sink"}) }
	if m == nil || v == nil { return model.Model_Error{kind = .Bad_Option, want = {text = "value"}} }
	if werr := write_check(u8(spec), wopts); werr != nil { return werr }
	return model.dump_stream(w, m, v, DUMP_SINK_WRITERS[spec], opts, wopts, sink, allocator)
}

@(private = "file", rodata)
DUMP_WRITERS := [Spec]model.Format_Write_Proc{
	.Toml_1_0 = proc(doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) { return ops_write.to_buffer(doc, u8(Spec.Toml_1_0), opts, a, write_out) },
	.Toml_1_1 = proc(doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) { return ops_write.to_buffer(doc, u8(Spec.Toml_1_1), opts, a, write_out) },
}

@(private = "file", rodata)
DUMP_SINK_WRITERS := [Spec]model.Format_Write_To_Proc{
	.Toml_1_0 = proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> (tape.Facts, Write_Error) { return ops_write.to_sink(w, doc, u8(Spec.Toml_1_0), opts, a, write_out) },
	.Toml_1_1 = proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> (tape.Facts, Write_Error) { return ops_write.to_sink(w, doc, u8(Spec.Toml_1_1), opts, a, write_out) },
}
