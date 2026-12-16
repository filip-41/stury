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
	if opts.budget.memory == 0 && caller.procedure != nil {
		if validate_single_pass(src, S, opts, caller) {
			return nil
		}
	}
	walk_fn :: proc "contextless" (src: []u8, from, to: int, opts: Options, plan: ^Part_Plan, k: int, h: ^hook.No_Hooks, regs: ^hook.Regs) -> (hook.Walk_Result, bool) {
		return walk_part(src, from, to, S, opts, plan, k, h, regs, hook.no_hook)
	}
	fallback_fn :: proc(src: []u8, opts: Options, caller: runtime.Allocator) -> tape.Error {
		return validate_as(src, S, false, opts, caller)
	}
	return binary.validate_parallel(src, opts, &RULES, caller, plan_parts, walk_fn, fallback_fn, DETAILS)
}

// Reconciles a validated relative chunk `sm` into absolute state `st`. If `st` enters `sm` inside a map,
// closes the straddling map level(s) directly in `st` so key rules are verified exactly, then retires
// remaining virtual items in O(1).
@(private = "file")
val_carry_safe :: proc(src: []u8, $S: Spec, st: ^Pass(false, true), sm: ^Pass(true, true), limit: u64, lax_utf8: bool) -> (ok, closed: bool) #no_bounds_check {
	run_stop :: proc(src: []u8, st: ^Pass(false, true), stop: u64, lax_utf8: bool, stop_below_d: u64) -> Pass_End {
		return pass_run(src, S, false, true, st, stop, lax_utf8 = lax_utf8, stop_below_d = stop_below_d)
	}
	return binary.val_carry_definite(src, st, sm, sm.closed[0], limit, lax_utf8, COUNT_MASK, FLAG_OBJECT, 0, 0, key_is_due, run_stop)
}

@(private = "file")
validate_single_pass :: #force_inline proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> bool {
	start_abs :: #force_inline proc "contextless" (st: ^Pass(false, true), i: u64) { pass_start(st, i) }
	start_rel :: #force_inline proc "contextless" (st: ^Pass(true, true), i: u64) { pass_start(st, i) }
	run_abs :: proc(src: []u8, st: ^Pass(false, true), stop: u64, lax_utf8: bool) -> Pass_End {
		return pass_run(src, S, false, true, st, stop, lax_utf8 = lax_utf8)
	}
	run_rel :: proc(src: []u8, st: ^Pass(true, true), stop: u64, lax_utf8: bool, stop_below_d: u64) -> Pass_End {
		return pass_run(src, S, true, true, st, stop, lax_utf8 = lax_utf8, stop_below_d = stop_below_d)
	}
	carry :: proc(src: []u8, st: ^Pass(false, true), sm: ^Pass(true, true), limit: u64, lax_utf8: bool) -> (bool, bool) {
		return val_carry_safe(src, S, st, sm, limit, lax_utf8)
	}
	return binary.validate_single_pass(src, opts, caller, Pass(false, true), Pass(true, true), MAX_LEVELS, VAL_LEVELS, is_mp_container, start_abs, start_rel, run_abs, run_rel, carry)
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

@(private = "file")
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
	H :: typed.Refusing_Reader when REFUSE else typed.Text_Reader
	run_abs :: proc(src: []u8, st: ^Pass(false), stop: u64, plan: ^Part_Plan) -> Pass_End {
		return plan_run(src, false, st, stop, plan)
	}
	walk_fn :: #force_inline proc "contextless" (src: []u8, from, to: int, end: bool, last_top: u64, opts: Options, hk: ^H, regs: ^hook.Regs) -> (tape.Error, bool) {
		C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
		on :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
			when REFUSE { return typed.refusing_hook(h, s, t, number_in_place) }
			else        { return typed.text_hook(h, s, t, number_in_place) }
		}
		W :: Walk(S, H, false, C)
		run_fn :: #force_inline proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result { return run(w, i, d, top, hs, on) }
		return binary.walk_part_typed(W, Level, WALK_LEVELS, MAX_LEVELS, src, from, to, end, last_top, frame_of(1 << 50, 0), opts, hk, regs, &hk.sp, &RULES, DETAILS, walk_init, run_fn)
	}
	return binary.unmarshal_parallel_list(src, target, T, &FORMATS[S], &RULES, TAG, head_len, H, Level, Pass(false), FLAG_OBJECT, read, opts, caller, plan_parts, run_abs, walk_fn)
}
