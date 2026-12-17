// Streaming TOML schema validation (`check`) and model loading (`load`).
package toml

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/model"

// The stack room a TOML schema read probes up front (matching `json`/`xml`/`cbor`).
@(private = "file")
READ_STACK :: 48 * 1024

// Validates `src`, a TOML text of `spec`, against compiled schema `plan` by streaming tokens
// directly into `schema_check.Checker` without building a `tape.Document`.
// Duplicate keys are refused by the TOML walk.
@(require_results)
check :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, spec := Spec.Toml_1_1, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	hook.probe_stack(READ_STACK)
	switch spec {
	case .Toml_1_0:
		return check_as(src, plan, .Toml_1_0, true, opts, sink, allocator)
	case .Toml_1_1:
		return check_as(src, plan, .Toml_1_1, true, opts, sink, allocator) if opts.budget.steps != 0 else check_as(src, plan, .Toml_1_1, false, opts, sink, allocator)
	}
	return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
}

@(private = "file")
check_as :: #force_no_inline proc(src: []u8, plan: ^schema_check.Plan, $S: Spec, $LAX: bool, opts: schema_check.Options, sink: ^schema_check.Sink, allocator: runtime.Allocator) -> schema_check.Result {
	if opts.dups == .All {
		refused := tape.Error(tape.Bad_Option{"dups"})
		return {valid = false, err = {kind = .Bad_Option, keyword = "dups", walk_err = refused}}
	}
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch, seed = opts.seed}
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, schema_check.checker_hook)
	}
	build_last :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		return build(src, S, opts, a)
	}
	return schema_check.check_stream(src, plan, &FORMATS[S], opts, walk_opts, sink, allocator, schema_check.Checker, walk, build_last)
}

// Loads `src`, a TOML text of `spec`, into `out` according to compiled model `m`
// by streaming tokens over the format walk without building a `tape.Document`.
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
	switch spec {
	case .Toml_1_0: return load_run(mv, src, out, .Toml_1_0, true, sink, opts, allocator) if lax else load_run(mv, src, out, .Toml_1_0, false, sink, opts, allocator)
	case .Toml_1_1: return load_run(mv, src, out, .Toml_1_1, true, sink, opts, allocator) if lax else load_run(mv, src, out, .Toml_1_1, false, sink, opts, allocator)
	}
	return model.Model_Error{kind = .Bad_Option, want = {text = "spec"}}
}

@(private = "file")
load_run :: #force_no_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$S: Spec, $LAX: bool, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch}
	build_fb :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) { return build(src, S, opts, a) }
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^model.Stream_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		on :: #force_inline proc "contextless" (h: ^model.Stream_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) { return model.loader_hook(h, s, t, number_value) }
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, on)
	}
	return model.load_stream_one(mv, src, &FORMATS[S], out, sink, opts, walk_opts, allocator, model.Stream_Loader, walk, build_fb)
}
