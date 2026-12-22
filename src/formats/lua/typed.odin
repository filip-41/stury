package lua

import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed reads (`unmarshal`) and typed writes (`marshal`, `marshal_to`) for data-only Lua 5.4 configs.
// Struct members are named by their `lua` tag, falling back to `stury` or field name.

Plan :: typed.Plan
Unmarshal_Options :: typed.Unmarshal_Options
plan_destroy :: typed.plan_destroy

@(private)
TAG :: "lua"

@(require_results)
plan_make :: proc($T: typeid, opts := typed.Plan_Options{}, allocator := context.allocator) -> (Plan, tape.Error) {
	return typed.plan_make(T, TAG, opts, allocator)
}

@(require_results)
unmarshal :: #force_inline proc(src: []u8, target: ^$T, spec := Spec.Lua, read := Unmarshal_Options{}, opts := Options{}, allocator := context.allocator) -> tape.Error {
	return unmarshal_type(src, target, T, spec, read, opts, allocator)
}

@(private = "file")
unmarshal_type :: #force_inline proc(src: []u8, target: rawptr, T: typeid, spec: Spec, read: Unmarshal_Options, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	if spec > max(Spec) {
		return tape.Bad_Option{"spec"}
	}
	lax := tape.read_lax(opts)
	return unmarshal_as(src, target, T, true, read, opts, allocator) if lax else unmarshal_as(src, target, T, false, read, opts, allocator)
}

@(private = "file")
unmarshal_as :: #force_no_inline proc(src: []u8, target: rawptr, T: typeid, $LAX: bool, read: Unmarshal_Options, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^typed.Text_Reader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		on :: #force_inline proc "contextless" (h: ^typed.Text_Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
			return typed.text_hook(h, s, t, lua_number)
		}
		return walk_text(src, LAX, opts, h, regs, a, ctx, on)
	}
	return typed.read(src, target, T, &FORMATS[.Lua], TAG, opts, read, allocator, typed.Text_Reader, walk)
}

@(require_results)
marshal :: proc(value: ^$T, spec := Spec.Lua, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: write.Error) {
	return marshal_run({}, value, T, spec, opts, plan, allocator)
}

@(require_results)
marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Lua, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> write.Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, spec, opts, plan, allocator)
	return err
}

@(private = "file")
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: write.Error) {
	write_check(u8(spec), opts) or_return
	emit :: proc(w: ^write.Tape_Writer, v: rawptr, Ti: typeid, p: ^Plan, a: runtime.Allocator) -> (write.Error, tape.Error) {
		return typed.marshal(v, Ti, TAG, p, w, write.tape_writer_take, a)
	}
	return write.marshal_via_tape_writer(u8(spec), opts, sink, allocator, write_out, value, T, plan, emit)
}
