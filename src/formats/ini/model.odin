package ini

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/model"

// Streaming INI JSON Schema validation (`check`) and model loading (`load`).

@(private = "file")
READ_STACK :: 48 * 1024

// Validates INI text `src` against compiled JSON Schema `plan` by streaming tokens into `schema_check.Checker`.
@(require_results)
check :: proc(src: []u8, plan: ^schema_check.Plan, spec := Spec.Ini, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	hook.probe_stack(READ_STACK)
	if spec > max(Spec) {
		return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
	}
	if opts.dups == .All || opts.dups > max(tape.Duplicates) {
		refused := tape.Error(tape.Bad_Option{"dups"})
		return {valid = false, err = {kind = .Bad_Option, keyword = "dups", walk_err = refused}}
	}
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch}
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		o := opts
		o.budget.nodes = 0
		return walk_text(src, o, h, regs, a, ctx, schema_check.checker_hook)
	}
	build_last :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		return build(src, .Ini, opts, a)
	}
	return schema_check.check_stream(src, plan, &FORMATS[spec], opts, walk_opts, sink, allocator, schema_check.Checker, walk_fn, build_last)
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
	hook.probe_stack(READ_STACK)
	if spec > max(Spec) {
		return model.Model_Error{kind = .Bad_Option, want = {text = "spec"}}
	}
	refuse := opts.dups == .Default || opts.dups == .Refuse
	if refuse {
		return load_run(mv, src, out, spec, model.Refusing_Loader, sink, opts, allocator)
	}
	return load_run(mv, src, out, spec, model.Stream_Loader, sink, opts, allocator)
}

@(private = "file")
load_run :: #force_no_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	spec: Spec, $H: typeid, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch}
	build_fb :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		return build(src, .Ini, opts, a)
	}
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		on :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
			return model.loader_hook(h, s, t, tape.number_strict)
		}
		o := opts
		o.budget.nodes = 0
		return walk_text(src, o, h, regs, a, ctx, on)
	}
	return model.load_stream_one(mv, src, &FORMATS[spec], out, sink, opts, walk_opts, allocator, H, walk_fn, build_fb)
}
