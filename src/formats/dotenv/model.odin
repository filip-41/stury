// Streaming dotenv schema validation (`check`) and model loading (`load`).
package dotenv

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/model"

// Validates dotenv `src` against compiled JSON Schema `plan` by streaming tokens directly into `schema_check.Checker`
// (or `Refusing_Checker` for `.Refuse`, falling back to `build_dotenv` for `.Last`/`.Group` duplicates).
@(require_results)
check :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, spec := Spec.Dotenv, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	if spec > max(Spec) {
		return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
	}
	lax := opts.budget.steps != 0
	if opts.dups == .Refuse {
		return check_as(src, plan, true, true, opts, sink, allocator) if lax else check_as(src, plan, false, true, opts, sink, allocator)
	}
	return check_as(src, plan, true, false, opts, sink, allocator) if lax else check_as(src, plan, false, false, opts, sink, allocator)
}

@(private = "file")
check_as :: #force_no_inline proc(src: []u8, plan: ^schema_check.Plan, $LAX, $REFUSE: bool, opts: schema_check.Options, sink: ^schema_check.Sink, allocator: runtime.Allocator) -> schema_check.Result {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch, seed = opts.seed}
	when REFUSE {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Refusing_Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			o := opts
			o.budget.nodes = 0
			return walk_text(src, LAX, o, h, regs, a, ctx, schema_check.refusing_hook)
		}
		return schema_check.check_stream(src, plan, &FORMATS[.Dotenv], opts, walk_opts, sink, allocator, schema_check.Refusing_Checker, walk, refuse_all_dups = true)
	} else {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			o := opts
			o.budget.nodes = 0
			return walk_text(src, LAX, o, h, regs, a, ctx, schema_check.checker_hook)
		}
		return schema_check.check_stream(src, plan, &FORMATS[.Dotenv], opts, walk_opts, sink, allocator, schema_check.Checker, walk, build_dotenv, refuse_all_dups = true)
	}
}

@(private = "file")
build_dotenv :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
	return build(src, .Dotenv, opts, a)
}

// Loads dotenv `src` into `out` according to compiled model `m` by streaming tokens over the walk.
@(require_results)
load :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Dotenv,
	sink: ^model.Sink = nil, opts := model.Load_Opts{}, allocator := context.allocator,
) -> model.Error {
	if m == nil || out == nil {
		return model.Model_Error{kind = .Bad_Option, want = {text = "target"}}
	}
	return load_raw(model.model_view(m), src, rawptr(out), spec, sink, opts, allocator)
}

@(private = "file")
load_raw :: #force_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	spec: Spec, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	if spec > max(Spec) {
		return model.Model_Error{kind = .Bad_Option, want = {text = "spec"}}
	}
	lax := opts.budget.steps != 0
	refuse := opts.dups == .Default || opts.dups == .Refuse
	if refuse {
		return load_run(mv, src, out, true, model.Refusing_Loader, sink, opts, allocator) if lax else load_run(mv, src, out, false, model.Refusing_Loader, sink, opts, allocator)
	}
	return load_run(mv, src, out, true, model.Stream_Loader, sink, opts, allocator) if lax else load_run(mv, src, out, false, model.Stream_Loader, sink, opts, allocator)
}

@(private = "file")
load_run :: #force_no_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$LAX: bool, $H: typeid, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		on :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
			return model.loader_hook(h, s, t, tape.number_strict)
		}
		o := opts
		o.budget.nodes = 0
		return walk_text(src, LAX, o, h, regs, a, ctx, on)
	}
	return model.load_stream_checked(mv, src, &FORMATS[.Dotenv], out, sink, opts, allocator, H, walk, build_dotenv)
}
