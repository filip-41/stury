package ini

import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import ops_write "stury:lib/ops/write"

// Typed INI decoding (`unmarshal`) and encoding (`marshal`, `marshal_to`).
// Struct fields are named by their `ini` tag, falling back to `stury` or the Odin field name.

Plan :: typed.Plan
Unmarshal_Options :: typed.Unmarshal_Options
Raw :: typed.Raw
plan_destroy :: typed.plan_destroy

@(private)
TAG :: "ini"

// Builds a reusable typed plan for `T` under the `"ini"` tag.
@(require_results)
plan_make :: proc($T: typeid, opts := typed.Plan_Options{}, allocator := context.allocator) -> (Plan, tape.Error) {
	return typed.plan_make(T, TAG, opts, allocator)
}

// Decodes `src`, an INI text, directly into `target` without building a `tape.Document`.
@(require_results)
unmarshal :: #force_inline proc(src: []u8, target: ^$T, spec := Spec.Ini, read := Unmarshal_Options{}, opts := Options{}, allocator := context.allocator) -> tape.Error {
	return unmarshal_type(src, target, T, spec, read, opts, allocator)
}

@(private = "file")
unmarshal_type :: #force_no_inline proc(src: []u8, target: rawptr, T: typeid, spec: Spec, read: Unmarshal_Options, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	if spec > max(Spec) {
		return tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^typed.Text_Reader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		on :: #force_inline proc "contextless" (h: ^typed.Text_Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
			return typed.text_hook(h, s, t, tape.number_strict)
		}
		return walk_text(src, opts, h, regs, a, ctx, on)
	}
	return typed.read(src, target, T, &FORMATS[spec], TAG, opts, read, allocator, typed.Text_Reader, walk_fn)
}

// Encodes `value` as INI text in a caller-owned buffer from `allocator`.
@(require_results)
marshal :: proc(value: ^$T, spec := Spec.Ini, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: Write_Error) {
	return marshal_run({}, value, T, spec, opts, plan, allocator)
}

// Encodes `value` as INI text into `sink`.
@(require_results)
marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Ini, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, spec, opts, plan, allocator)
	return err
}

@(private = "file")
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	if err = write_check(u8(spec), opts); err != nil {
		return nil, err
	}
	if opts.node != tape.ROOT {
		return nil, tape.Bad_Option{"node"}
	}
	w: ops_write.Tape_Writer
	ops_write.tape_writer_start(&w, u8(spec), opts, sink, allocator, write_out) or_return
	take :: proc(tw: ^ops_write.Tape_Writer, kind: ops_write.Token_Kind, text := "") -> Write_Error {
		return ops_write.token_tape_take(&tw.tokens, kind, text)
	}
	werr, terr := typed.marshal(value, T, TAG, plan, &w, take, allocator)
	if werr != nil || terr != nil {
		ops_write.tape_writer_drop(&w)
		return nil, werr if werr != nil else ops_write.typed_error(terr)
	}
	return ops_write.tape_writer_end(&w)
}
