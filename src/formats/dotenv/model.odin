// Streaming dotenv schema validation (`check`) and model loading/dumping (`load`, `dump`, `dump_to`).
package dotenv

import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import schema_check "stury:lib/schema/check"
import "stury:lib/schema/model"

@(private = "file")
READ_STACK :: 48 * 1024

// Validates dotenv `src` against compiled JSON Schema `plan` by streaming tokens directly into `schema_check.Checker`.
@(require_results)
check :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, spec := Spec.Dotenv, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	hook.probe_stack(READ_STACK)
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
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch}
	when REFUSE {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Refusing_Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			o := opts
			o.budget.nodes = 0
			return walk_text(src, LAX, o, h, regs, a, ctx, schema_check.refusing_hook)
		}
		return schema_check.check_stream(src, plan, &FORMATS[.Dotenv], opts, walk_opts, sink, allocator, schema_check.Refusing_Checker, walk)
	} else {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			o := opts
			o.budget.nodes = 0
			return walk_text(src, LAX, o, h, regs, a, ctx, schema_check.checker_hook)
		}
		build_last :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return build(src, .Dotenv, opts, a)
		}
		return schema_check.check_stream(src, plan, &FORMATS[.Dotenv], opts, walk_opts, sink, allocator, schema_check.Checker, walk, build_last)
	}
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
	hook.probe_stack(READ_STACK)
	if spec > max(Spec) {
		return model.Model_Error{kind = .Bad_Option, want = {text = "spec"}}
	}
	lax := opts.budget.steps != 0
	refuse := opts.dups == .Refuse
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
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch}
	build_fb :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
		return build(src, .Dotenv, opts, a)
	}
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		on :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
			return model.loader_hook(h, s, t, tape.number_strict)
		}
		o := opts
		o.budget.nodes = 0
		return walk_text(src, LAX, o, h, regs, a, ctx, on)
	}
	return model.load_stream_one(mv, src, &FORMATS[.Dotenv], out, sink, opts, walk_opts, allocator, H, walk, build_fb)
}

// Dumps `v` according to compiled model `m` as dotenv in a caller-owned buffer from `allocator`.
@(require_results)
dump :: #force_inline proc(
	m: ^model.Model($T), v: ^T, spec := Spec.Dotenv, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> (text: []u8, err: model.Error) {
	if m == nil || v == nil {
		return nil, model.Model_Error{kind = .Bad_Option, want = {text = "value"}}
	}
	if werr := write_check(u8(spec), wopts); werr != nil {
		return nil, werr
	}
	return model.dump(m, v, DUMP_WRITERS[spec], opts, wopts, sink, allocator)
}

// Dumps `v` according to compiled model `m` as dotenv into `w`.
@(require_results)
dump_to :: #force_inline proc(
	w: io.Writer, m: ^model.Model($T), v: ^T, spec := Spec.Dotenv, opts := model.Dump_Opts{}, wopts := Write_Options{},
	sink: ^model.Sink = nil, allocator := context.allocator,
) -> model.Error {
	if w.procedure == nil {
		return Write_Error(tape.Bad_Option{"sink"})
	}
	if m == nil || v == nil {
		return model.Model_Error{kind = .Bad_Option, want = {text = "value"}}
	}
	if werr := write_check(u8(spec), wopts); werr != nil {
		return werr
	}
	return model.dump_stream(w, m, v, DUMP_SINK_WRITERS[spec], opts, wopts, sink, allocator)
}

@(private = "file", rodata)
DUMP_WRITERS := [Spec]model.Format_Write_Proc{
	.Dotenv = proc(doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> ([]u8, tape.Facts, Write_Error) {
		return ops_write.to_buffer(doc, u8(Spec.Dotenv), opts, a, write_out)
	},
}

@(private = "file", rodata)
DUMP_SINK_WRITERS := [Spec]model.Format_Write_To_Proc{
	.Dotenv = proc(w: io.Writer, doc: ^tape.Document, opts: Write_Options, a: runtime.Allocator) -> (tape.Facts, Write_Error) {
		return ops_write.to_sink(w, doc, u8(Spec.Dotenv), opts, a, write_out)
	},
}
