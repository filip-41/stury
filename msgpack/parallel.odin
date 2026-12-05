package msgpack

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/binary"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/ops/typed"

// Multi-threaded `validate`, `build`, and root-array `unmarshal` over `Part_Plan`.

@(private)
validate_parallel :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> tape.Error {
	walk_fn :: proc "contextless" (src: []u8, from, to: int, opts: Options, plan: ^Part_Plan, k: int, h: ^hook.No_Hooks, regs: ^hook.Regs) -> (hook.Walk_Result, bool) {
		return walk_part(src, from, to, S, opts, plan, k, h, regs, hook.no_hook)
	}
	fallback_fn :: proc(src: []u8, opts: Options, caller: runtime.Allocator) -> tape.Error {
		return validate_as(src, S, false, opts, caller)
	}
	return binary.validate_parallel(src, opts, &RULES, caller, plan_parts, walk_fn, fallback_fn, DETAILS)
}

@(private)
build_parallel :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	walk_fn :: proc "contextless" (src: []u8, from, to: int, opts: Options, plan: ^Part_Plan, k: int, h: ^build.Builder, regs: ^hook.Regs) -> (hook.Walk_Result, bool) {
		return walk_part(src, from, to, S, opts, plan, k, h, regs, build.builder_hook_facts)
	}
	fallback_fn :: proc(src: []u8, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
		if opts.budget.steps != 0 { return build_as(src, S, true, opts, caller) }
		return build_as(src, S, false, opts, caller)
	}
	doc, err := binary.build_parallel(src, &FORMATS[S], &RULES, opts, caller, plan_parts, walk_fn, fallback_fn, DETAILS)
	if err == nil && doc.format != nil {
		mark_dates(&doc)
	}
	return doc, err
}

@(private)
walk_part :: proc "contextless" (src: []u8, from, to: int, $S: Spec, opts: Options, plan: ^Part_Plan, k: int, h: ^$H, regs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (hook.Walk_Result, bool) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	W :: Walk(S, H, false, C)
	run_fn :: #force_inline proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result { return run(w, i, d, top, hs, on) }
	return binary.walk_part(W, Level, WALK_LEVELS, MAX_LEVELS, src, from, to, opts, plan, k, h, regs, walk_init, run_fn)
}

// Parallel typed unmarshal for root MessagePack arrays using `plan_parts` seams aligned to depth 1.
@(private)
unmarshal_parallel :: #force_no_inline proc(src: []u8, target: rawptr, T: typeid, $S: Spec, $REFUSE: bool, read: Unmarshal_Options, opts: Options, caller: runtime.Allocator) -> bool {
	if len(src) == 0 {
		return false
	}
	b := src[0]
	is_fix := b >= 0x90 && b <= 0x9f
	if !is_fix && b != 0xdc && b != 0xdd {
		return false
	}
	if !typed.parallel_list_ready(target, T, &FORMATS[S], TAG, opts, read, caller) {
		return false
	}
	arg, head_len: u64
	if is_fix {
		arg, head_len = u64(b & 0x0f), 1
	} else {
		wlen := arg_width(b)
		ok: bool
		arg, ok = read_arg(src, 0, wlen)
		if !ok {
			return false
		}
		head_len = u64(1 + wlen)
	}
	if arg == 0 || (S == .Compact && !compact_container_ok(b, arg)) {
		return false
	}
	want := min(tape.chunk_count(opts.runner, len(src)), typed.MAX_PARALLEL_PARTS)
	scratch := hook.scratch_backing(opts, caller)
	run_abs :: proc(src: []u8, st: ^Pass(false), stop: u64, plan: ^Part_Plan) -> Pass_End {
		return plan_run(src, false, st, stop, plan)
	}
	parts: [typed.MAX_PARALLEL_PARTS]typed.Parallel_Part
	n_parts, last_top, dok := binary.depth1_parts(src, want, opts, scratch, head_len, parts[:], Level, Pass(false), FLAG_OBJECT, plan_parts, run_abs)
	if !dok {
		return false
	}
	H :: typed.Refusing_Reader when REFUSE else typed.Text_Reader
	Typed_Data :: struct {
		src:      []u8,
		opts:     Options,
		n_parts:  int,
		last_top: u64,
	}
	walk_part_typed :: proc(k: int, p: typed.Parallel_Part, hk: ^H, regs: ^hook.Regs, data: rawptr) -> typed.Part_Result {
		d := (^Typed_Data)(data)
		C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
		on :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
			when REFUSE {
				return typed.refusing_hook(h, s, t, number_in_place)
			} else {
				return typed.text_hook(h, s, t, number_in_place)
			}
		}
		W :: Walk(S, H, false, C)
		run_fn :: #force_inline proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result { return run(w, i, d, top, hs, on) }
		err, astray := binary.walk_part_typed(W, Level, WALK_LEVELS, MAX_LEVELS, d.src, p.from, p.to, k == d.n_parts - 1, d.last_top, frame_of(1 << 50, 0), d.opts, hk, regs, &hk.sp, &RULES, DETAILS, walk_init, run_fn)
		return {err = err, astray = astray}
	}
	td := Typed_Data{src = src, opts = opts, n_parts = n_parts, last_top = last_top}
	return typed.read_parallel_list(src, target, T, &FORMATS[S], &RULES, TAG, opts, read, caller, parts[:n_parts], H, walk_part_typed, &td)
}
