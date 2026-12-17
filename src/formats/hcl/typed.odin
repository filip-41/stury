package hcl

import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed reads (`unmarshal`) and typed writes (`marshal`, `marshal_to`) for HCL2.
// Struct fields are named by their `hcl` tag, or else `stury`, or else their Odin field name.

Plan :: typed.Plan
Unmarshal_Options :: typed.Unmarshal_Options
plan_destroy :: typed.plan_destroy

@(private)
TAG :: "hcl"

// Compiles a reusable `Plan` for type `T` under tag `"hcl"`.
@(require_results)
plan_make :: proc($T: typeid, opts := typed.Plan_Options{}, allocator := context.allocator) -> (Plan, tape.Error) {
	return typed.plan_make(T, TAG, opts, allocator)
}

// Decodes HCL2 text `src` directly into `target` during the walk without building a `tape.Document`.
@(require_results)
unmarshal :: #force_inline proc(src: []u8, target: ^$T, spec := Spec.Hcl, read := Unmarshal_Options{}, opts := Options{}, allocator := context.allocator) -> tape.Error {
	return unmarshal_type(src, target, T, spec, read, opts, allocator)
}

@(private = "file")
unmarshal_type :: #force_inline proc(src: []u8, target: rawptr, T: typeid, spec: Spec, read: Unmarshal_Options, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	if spec > max(Spec) {
		return tape.Bad_Option{"spec"}
	}
	return unmarshal_as(src, target, T, true, read, opts, allocator) if opts.budget.steps != 0 else unmarshal_as(src, target, T, false, read, opts, allocator)
}

@(private = "file")
unmarshal_as :: #force_no_inline proc(src: []u8, target: rawptr, T: typeid, $LAX: bool, read: Unmarshal_Options, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^typed.Text_Reader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		on :: #force_inline proc "contextless" (h: ^typed.Text_Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
			return typed.text_hook(h, s, t, tape.number_strict)
		}
		return walk_text(src, LAX, opts, h, regs, a, ctx, on)
	}
	return typed.read(src, target, T, &FORMATS[.Hcl], TAG, opts, read, allocator, typed.Text_Reader, walk)
}

// Serializes `value` as HCL2 text into a caller-owned buffer from `allocator`.
@(require_results)
marshal :: proc(value: ^$T, spec := Spec.Hcl, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: Write_Error) {
	return marshal_run({}, value, T, spec, opts, plan, allocator)
}

// Serializes `value` as HCL2 text into `sink`.
@(require_results)
marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Hcl, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, spec, opts, plan, allocator)
	return err
}

@(private = "file")
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	write_check(u8(spec), opts, allow_node = false) or_return
	w: write.Tape_Writer
	write.tape_writer_start(&w, u8(spec), opts, sink, allocator, write_out) or_return
	take :: proc(tw: ^write.Tape_Writer, kind: write.Token_Kind, text := "") -> Write_Error {
		return write.token_tape_take(&tw.tokens, kind, text)
	}
	werr, terr := typed.marshal(value, T, TAG, plan, &w, take, allocator)
	if werr != nil || terr != nil {
		write.tape_writer_drop(&w)
		return nil, werr if werr != nil else write.typed_error(terr)
	}
	return write.tape_writer_end(&w)
}
