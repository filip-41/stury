package ini

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/model"

// Streaming INI JSON Schema validation (`check`) and model loading (`load`).

@(private = "file")
build_ini :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
	return build(src, .Ini, opts, a)
}

// Validates INI text `src` against compiled JSON Schema `plan` by streaming tokens into `schema_check.Checker`.
@(require_results)
check :: proc(src: []u8, plan: ^schema_check.Plan, spec := Spec.Ini, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	if spec > max(Spec) {
		return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
	}
	if opts.dups == .Refuse {
		return check_as(src, plan, spec, opts, sink, allocator, schema_check.Refusing_Checker, schema_check.refusing_hook)
	}
	return check_as(src, plan, spec, opts, sink, allocator, schema_check.Checker, schema_check.checker_hook)
}

@(private = "file")
check_as :: proc(
	src: []u8, plan: ^schema_check.Plan, spec: Spec, opts: schema_check.Options, sink: ^schema_check.Sink, allocator: runtime.Allocator,
	$H: typeid,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> schema_check.Result {
	walk_opts := Options{dups = .Default if H == schema_check.Refusing_Checker else opts.dups, budget = opts.budget, scratch = opts.scratch, seed = opts.seed}
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, opts, h, regs, a, ctx, on)
	}
	return schema_check.check_stream(src, plan, &FORMATS[spec], opts, walk_opts, sink, allocator, H, walk_fn, build_ini, refuse_all_dups = true)
}

// Loads INI text `src` into `out` according to compiled model `m` by streaming tokens without building a document.
@(require_results)
load :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Ini,
	sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator,
) -> model.Error {
	if m == nil || out == nil {
		return model.Model_Error{kind = .Bad_Option, want = {text = "target"}}
	}
	return load_raw(model.model_view(m), src, rawptr(out), spec, sink, opts, allocator)
}

@(private = "file")
load_raw :: proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	spec: Spec, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	if spec > max(Spec) {
		return model.Model_Error{kind = .Bad_Option, want = {text = "spec"}}
	}
	if opts.dups == .Default || opts.dups == .Refuse {
		return load_run(mv, src, out, spec, model.Refusing_Loader, sink, opts, allocator)
	}
	return load_run(mv, src, out, spec, model.Stream_Loader, sink, opts, allocator)
}

@(private = "file")
load_run :: #force_no_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	spec: Spec, $H: typeid, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		on :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
			return model.loader_hook(h, s, t, tape.number_strict)
		}
		o := opts
		when H == model.Refusing_Loader {
			o.dups = .Default
		}
		return walk_text(src, o, h, regs, a, ctx, on)
	}
	return model.load_stream_checked(mv, src, &FORMATS[spec], out, sink, opts, allocator, H, walk_fn, build_ini)
}
