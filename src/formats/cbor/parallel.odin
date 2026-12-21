package cbor

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/binary"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/ops/typed"

// Multi-threaded `validate`, `build`, and root-array `unmarshal` over `binary.Plan`.

@(private)
validate_parallel :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> tape.Error {
	if validate_single_pass(src, S, opts, caller) {
		return nil
	}
	plan_fn :: proc(src: []u8, want: int, plan: ^binary.Plan, runner: ^tape.Runner) -> bool {
		return plan_parts(src, S, want, plan, runner)
	}
	walk_fn :: proc "contextless" (src: []u8, from, to: int, opts: Options, plan: ^binary.Plan, k: int, h: ^hook.No_Hooks, regs: ^hook.Regs) -> (hook.Walk_Result, bool) {
		return walk_part(src, from, to, S, opts, plan, k, h, regs, hook.no_hook)
	}
	fallback_fn :: proc(src: []u8, opts: Options, caller: runtime.Allocator) -> tape.Error {
		return validate_as(src, S, false, opts, caller)
	}
	return binary.validate_parallel(src, opts, &RULES, caller, plan_fn, walk_fn, fallback_fn, DETAILS)
}

// Reconciles a validated relative chunk `sm` into absolute state `st`. If `st` enters `sm` inside a definite map or
// tag (when `sm` has no virtual-level breaks), closes the straddling level(s) in `st` so key/tag rules are verified
// exactly, then retires the remaining virtual items in O(1).
@(private = "file")
val_carry_safe :: proc(src: []u8, st: ^Pass($S, false, true), sm: ^Pass(S, true, true), limit: u64, lax_utf8: bool) -> (ok, closed: bool) #no_bounds_check {
	virtual := sm.top if sm.d == 0 else sm.stack[0].frame
	tail_items := INDEF_COUNT - (virtual & COUNT_MASK)
	breaks := sm.breaks[0]
	run_stop :: proc(src: []u8, st: ^Pass(S, false, true), stop: u64, lax_utf8: bool, stop_below_d: u64) -> binary.Pass_End {
		return pass_run(src, S, false, true, st, stop, lax_utf8 = lax_utf8, stop_below_d = stop_below_d, STOP_AT_ITEM = false)
	}
	if breaks == 0 {
		return binary.val_carry_definite(src, st, sm, tail_items, limit, lax_utf8, COUNT_MASK, FLAG_OBJECT | FLAG_TAG, FLAG_INDEF, FLAG_TAG, key_is_due, run_stop)
	}
	for k in 0 ..= breaks {
		m := sm.runs[k] if k < breaks else tail_items
		step_ok, step_closed := binary.val_complete_safe(st, m, false, COUNT_MASK, FLAG_OBJECT | FLAG_TAG)
		if !step_ok {
			return false, false
		}
		if step_closed {
			return k == breaks && sm.d == 0, true
		}
		if k < breaks {
			if break_refused(st.top) {
				return false, false
			}
			st.top = st.top & ~COUNT_MASK | 1
			brk_ok, brk_closed := binary.val_complete_safe(st, 1, true, COUNT_MASK, FLAG_OBJECT | FLAG_TAG)
			if !brk_ok {
				return false, false
			}
			if brk_closed {
				return k == breaks - 1 && sm.d == 0 && tail_items == 0, true
			}
		}
	}
	return binary.val_carry_definite(src, st, sm, 0, limit, lax_utf8, COUNT_MASK, FLAG_OBJECT | FLAG_TAG, FLAG_INDEF, FLAG_TAG, key_is_due, run_stop)
}

@(private = "file")
validate_single_pass :: #force_inline proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> bool {
	start_abs :: #force_inline proc "contextless" (st: ^Pass(S, false, true), i: u64) { pass_start(st, i) }
	start_rel :: #force_inline proc "contextless" (st: ^Pass(S, true, true), i: u64) { pass_start(st, i) }
	run_abs :: proc(src: []u8, st: ^Pass(S, false, true), stop: u64, lax_utf8: bool) -> binary.Pass_End {
		return pass_run(src, S, false, true, st, stop, lax_utf8 = lax_utf8, STOP_AT_ITEM = false)
	}
	run_rel :: proc(src: []u8, st: ^Pass(S, true, true), stop: u64, lax_utf8: bool, stop_below_d: u64) -> binary.Pass_End {
		return pass_run(src, S, true, true, st, stop, lax_utf8 = lax_utf8, stop_below_d = stop_below_d, STOP_AT_ITEM = false)
	}
	carry :: proc(src: []u8, st: ^Pass(S, false, true), sm: ^Pass(S, true, true), limit: u64, lax_utf8: bool) -> (bool, bool) {
		return val_carry_safe(src, st, sm, limit, lax_utf8)
	}
	return binary.validate_single_pass(src, opts, caller, Pass(S, false, true), Pass(S, true, true), MAX_LEVELS, VAL_LEVELS, is_container_head, start_abs, start_rel, run_abs, run_rel, carry)
}

@(private)
build_parallel :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	plan_fn :: proc(src: []u8, want: int, plan: ^binary.Plan, runner: ^tape.Runner) -> bool {
		return plan_parts(src, S, want, plan, runner)
	}
	walk_fn :: proc "contextless" (src: []u8, from, to: int, opts: Options, plan: ^binary.Plan, k: int, h: ^build.Builder, regs: ^hook.Regs) -> (hook.Walk_Result, bool) {
		return walk_part(src, from, to, S, opts, plan, k, h, regs, build.builder_hook_facts)
	}
	fallback_fn :: proc(src: []u8, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
		if opts.budget.steps != 0 { return build_as(src, S, true, opts, caller) }
		return build_as(src, S, false, opts, caller)
	}
	return binary.build_parallel(src, &FORMATS[S], &RULES, opts, caller, plan_fn, walk_fn, fallback_fn, DETAILS)
}

@(private = "file")
walk_part :: proc "contextless" (src: []u8, from, to: int, $S: Spec, opts: Options, plan: ^binary.Plan, k: int, h: ^$H, regs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (hook.Walk_Result, bool) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	W :: Walk(S, H, false, C)
	run_fn :: #force_inline proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result { return run(w, i, d, top, hs, on) }
	return binary.walk_part(W, Level(S), WALK_LEVELS, MAX_LEVELS, src, from, to, opts, plan, k, h, regs, walk_init, run_fn)
}

// Parallel typed unmarshal for root CBOR arrays using `plan_parts` seams aligned to depth 1.
@(private)
unmarshal_parallel :: #force_no_inline proc(src: []u8, target: rawptr, T: typeid, $S: Spec, $REFUSE: bool, read: Unmarshal_Options, opts: Options, caller: runtime.Allocator) -> bool {
	if len(src) == 0 || src[0] >> 5 != 4 || (src[0] != 0x9f && src[0] & 31 >= 28) {
		return false
	}
	if !typed.parallel_list_ready(target, T, &FORMATS[S], TAG, opts, read, caller) {
		return false
	}
	head_len: u64
	if src[0] == 0x9f {
		if S != .Cbor {
			return false
		}
		head_len = 1
	} else {
		arg, hl, ok := pass_head(src, 0, src[0] & 31, S != .Cbor)
		if !ok || arg == 0 || arg > u64(len(src)) - hl {
			return false
		}
		head_len = hl
	}
	H :: typed.Refusing_Reader when REFUSE else typed.Text_Reader
	plan_fn :: proc(src: []u8, want: int, plan: ^binary.Plan, runner: ^tape.Runner) -> bool {
		return plan_parts(src, S, want, plan, runner)
	}
	run_abs :: proc(src: []u8, st: ^Pass(S, false), stop: u64, plan: ^binary.Plan) -> binary.Pass_End {
		return pass_run(src, S, false, false, st, stop, plan, STOP_AT_ITEM = false)
	}
	walk_fn :: #force_inline proc "contextless" (src: []u8, from, to: int, end: bool, last_top: u64, opts: Options, hk: ^H, regs: ^hook.Regs) -> (tape.Error, bool) {
		C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
		on :: #force_inline proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
			when REFUSE { return typed.refusing_hook(h, s, t, number_in_place) }
			else        { return typed.text_hook(h, s, t, number_in_place) }
		}
		W :: Walk(S, H, false, C)
		run_fn :: #force_inline proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result { return run(w, i, d, top, hs, on) }
		return binary.walk_part_typed(W, Level(S), WALK_LEVELS, MAX_LEVELS, src, from, to, end, last_top, indefinite_frame(0) if src[0] == 0x9f else INDEF_COUNT, opts, hk, regs, &hk.sp, &RULES, DETAILS, walk_init, run_fn)
	}
	return binary.unmarshal_parallel_list(src, target, T, &FORMATS[S], &RULES, TAG, head_len, H, Level(S), Pass(S, false), FLAG_OBJECT | FLAG_TAG, read, opts, caller, plan_fn, run_abs, walk_fn)
}
