package dotenv

import "base:runtime"
import "core:io"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"

// Typed reads (`unmarshal`) and typed writes (`marshal`, `marshal_to`) for dotenv.
// Struct members are named by their `dotenv` tag, falling back to `stury` or field name.

Plan :: typed.Plan
Unmarshal_Options :: typed.Unmarshal_Options
Raw :: typed.Raw
plan_destroy :: typed.plan_destroy

@(private)
TAG :: "dotenv"

// Builds a reusable plan of `T` for dotenv `unmarshal` and `marshal`.
@(require_results)
plan_make :: proc($T: typeid, opts := typed.Plan_Options{}, allocator := context.allocator) -> (Plan, tape.Error) {
	return typed.plan_make(T, TAG, opts, allocator)
}

// Reads dotenv `src` directly into `target` in a single streaming pass without building a `tape.Document`.
@(require_results)
unmarshal :: #force_inline proc(src: []u8, target: ^$T, spec := Spec.Dotenv, read := Unmarshal_Options{}, opts := Options{}, allocator := context.allocator) -> tape.Error {
	return unmarshal_type(src, target, T, spec, read, opts, allocator)
}

@(private = "file")
unmarshal_type :: #force_inline proc(src: []u8, target: rawptr, T: typeid, spec: Spec, read: Unmarshal_Options, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	if spec > max(Spec) {
		return tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	lax := walk_lax(opts)
	if opts.dups == .Refuse {
		return unmarshal_as(src, target, T, true, true, read, opts, allocator) if lax else unmarshal_as(src, target, T, false, true, read, opts, allocator)
	}
	return unmarshal_as(src, target, T, true, false, read, opts, allocator) if lax else unmarshal_as(src, target, T, false, false, read, opts, allocator)
}

@(private = "file")
unmarshal_as :: #force_no_inline proc(src: []u8, target: rawptr, T: typeid, $LAX, $REFUSE: bool, read: Unmarshal_Options, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	when REFUSE {
		refusing :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^typed.Refusing_Reader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			on :: #force_inline proc "contextless" (h: ^typed.Refusing_Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
				return typed.refusing_hook(h, s, t, tape.number_strict)
			}
			end, err, tolerated := walk_text(src, LAX, opts, h, regs, a, ctx, on)
			return end, typed.refusing_end(h, err, &RULES), tolerated
		}
		return typed.read(src, target, T, &FORMATS[.Dotenv], TAG, opts, read, allocator, typed.Refusing_Reader, refusing)
	} else {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^typed.Text_Reader, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			on :: #force_inline proc "contextless" (h: ^typed.Text_Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
				return typed.text_hook(h, s, t, tape.number_strict)
			}
			return walk_text(src, LAX, opts, h, regs, a, ctx, on)
		}
		return typed.read(src, target, T, &FORMATS[.Dotenv], TAG, opts, read, allocator, typed.Text_Reader, walk)
	}
}

// Writes `value` as dotenv text into a caller-owned buffer from `allocator`.
@(require_results)
marshal :: proc(value: ^$T, spec := Spec.Dotenv, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> (text: []u8, err: Write_Error) {
	return marshal_run({}, value, T, spec, opts, plan, allocator)
}

// Writes `value` as dotenv text into `sink`.
@(require_results)
marshal_to :: proc(sink: io.Writer, value: ^$T, spec := Spec.Dotenv, opts := Write_Options{}, plan: ^Plan = nil, allocator := context.allocator) -> Write_Error {
	if sink.procedure == nil {
		return tape.Bad_Option{"sink"}
	}
	_, err := marshal_run(sink, value, T, spec, opts, plan, allocator)
	return err
}

@(private = "file")
marshal_run :: proc(sink: io.Writer, value: rawptr, T: typeid, spec: Spec, opts: Write_Options, plan: ^Plan, allocator: runtime.Allocator) -> (text: []u8, err: Write_Error) {
	write_check(u8(spec), opts) or_return
	if opts.node != tape.ROOT {
		return nil, tape.Bad_Option{"node"}
	}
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
