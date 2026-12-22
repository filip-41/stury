// Streaming data-only Lua 5.4 schema validation (`check`) and model loading (`load`).
package lua

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/model"

@(require_results)
check :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, spec := Spec.Lua, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	if spec > max(Spec) {
		return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
	}
	lax := opts.budget.steps != 0 || opts.budget.nodes != 0
	return check_as(src, plan, true, opts, sink, allocator) if lax else check_as(src, plan, false, opts, sink, allocator)
}

@(private = "file")
check_as :: #force_no_inline proc(src: []u8, plan: ^schema_check.Plan, $LAX: bool, opts: schema_check.Options, sink: ^schema_check.Sink, allocator: runtime.Allocator) -> schema_check.Result {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch, seed = opts.seed}
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, LAX, opts, h, regs, a, ctx, schema_check.checker_hook)
	}
	return schema_check.check_stream(src, plan, &FORMATS[.Lua], opts, walk_opts, sink, allocator, schema_check.Checker, walk, build_lua, refuse_all_dups = true)
}

@(private = "file")
build_lua :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
	return build(src, .Lua, opts, a)
}

@(require_results)
load :: #force_inline proc(
	m: ^model.Model($T), src: []u8, out: ^T, spec := Spec.Lua,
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
	lax := opts.budget.steps != 0 || opts.budget.nodes != 0
	return load_run(mv, src, out, true, sink, opts, allocator) if lax else load_run(mv, src, out, false, sink, opts, allocator)
}

@(private = "file")
load_run :: #force_no_inline proc(
	mv: model.Model_View, src: []u8, out: rawptr,
	$LAX: bool, sink: ^model.Sink, opts: model.Load_Opts, allocator: runtime.Allocator,
) -> model.Error {
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^model.Stream_Loader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		on :: #force_inline proc "contextless" (h: ^model.Stream_Loader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
			return model.loader_hook(h, s, t, lua_number)
		}
		wopts := opts
		if wopts.dups == .Default {
			wopts.dups = .Refuse
		}
		return walk_text(src, LAX, wopts, h, regs, a, ctx, on)
	}
	return model.load_stream_checked(mv, src, &FORMATS[.Lua], out, sink, opts, allocator, model.Stream_Loader, walk, build_lua)
}
