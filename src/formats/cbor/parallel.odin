package cbor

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
	plan_fn :: proc(src: []u8, want: int, plan: ^Part_Plan, runner: ^tape.Runner) -> bool {
		return plan_parts(src, S, want, plan, runner)
	}
	walk_fn :: proc "contextless" (src: []u8, from, to: int, opts: Options, plan: ^Part_Plan, k: int, h: ^hook.No_Hooks, regs: ^hook.Regs) -> (hook.Walk_Result, bool) {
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
	complete_safe :: #force_inline proc "contextless" (st: ^Pass(S, false, true), m: u64, from_child: bool) -> (ok, closed: bool) #no_bounds_check {
		rem := m
		child := from_child
		for rem > 0 {
			if st.d == 0 {
				return false, true
			}
			if rem > u64(child) && st.top & (FLAG_OBJECT | FLAG_TAG) != 0 {
				return false, false
			}
			waits := st.top & COUNT_MASK
			if rem < waits {
				st.top -= rem
				return true, false
			}
			rem -= waits
			st.d -= 1
			st.top = st.stack[st.d].frame
			if st.d == 0 {
				return rem == 0, true
			}
			rem += 1
			child = true
		}
		return true, false
	}

	virtual := sm.top if sm.d == 0 else sm.stack[0].frame
	breaks := sm.breaks[0]
	if breaks == 0 {
		rem := INDEF_COUNT - (virtual & COUNT_MASK)
		for rem > 0 && st.d > 0 && st.top & (FLAG_OBJECT | FLAG_TAG) != 0 {
			if st.top & FLAG_INDEF != 0 {
				return false, false
			}
			waits := st.top & COUNT_MASK
			if waits > rem {
				return false, false
			}
			stop_d := st.d
			res := pass_run(src, S, false, true, st, sm.i, lax_utf8 = lax_utf8, stop_below_d = stop_d)
			if u64(st.c) > limit {
				return false, false
			}
			rem -= waits
			if res == .Ended {
				if st.d == 0 {
					return rem == 0 && sm.d == 0 && st.i == sm.i, true
				}
				return false, false
			}
			if res != .Stopped || st.d >= stop_d {
				return false, false
			}
		}
		step_ok, step_closed := complete_safe(st, rem, false)
		if !step_ok {
			return false, false
		}
		if step_closed {
			return sm.d == 0, true
		}
		if sm.d > 0 && (st.d == 0 || st.top & FLAG_TAG != 0 || key_is_due(st.top)) {
			return false, false
		}
		return true, false
	}
	for k in 0 ..= breaks {
		m := sm.runs[k] if k < breaks else INDEF_COUNT - (virtual & COUNT_MASK)
		step_ok, step_closed := complete_safe(st, m, false)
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
			brk_ok, brk_closed := complete_safe(st, 1, true)
			if !brk_ok {
				return false, false
			}
			if brk_closed {
				tail_items := INDEF_COUNT - (virtual & COUNT_MASK)
				return k == breaks - 1 && sm.d == 0 && tail_items == 0, true
			}
		}
	}
	if sm.d > 0 && (st.d == 0 || st.top & FLAG_TAG != 0 || key_is_due(st.top)) {
		return false, false
	}
	return true, false
}

@(private = "file")
validate_single_pass :: #force_inline proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> bool {
	is_cont :: #force_inline proc "contextless" (b: u8) -> bool { return b >> 5 | 1 == 5 }
	start_abs :: #force_inline proc "contextless" (st: ^Pass(S, false, true), i: u64) { pass_start(st, i) }
	start_rel :: #force_inline proc "contextless" (st: ^Pass(S, true, true), i: u64) { pass_start(st, i) }
	run_abs :: proc(src: []u8, st: ^Pass(S, false, true), stop: u64, lax_utf8: bool) -> Pass_End {
		return pass_run(src, S, false, true, st, stop, lax_utf8 = lax_utf8)
	}
	run_rel :: proc(src: []u8, st: ^Pass(S, true, true), stop: u64, lax_utf8: bool, stop_below_d: u64) -> Pass_End {
		return pass_run(src, S, true, true, st, stop, lax_utf8 = lax_utf8, stop_below_d = stop_below_d)
	}
	carry :: proc(src: []u8, st: ^Pass(S, false, true), sm: ^Pass(S, true, true), limit: u64, lax_utf8: bool) -> (bool, bool) {
		return val_carry_safe(src, st, sm, limit, lax_utf8)
	}
	return binary.validate_single_pass(src, opts, caller, Pass(S, false, true), Pass(S, true, true), MAX_LEVELS, VAL_LEVELS, is_cont, start_abs, start_rel, run_abs, run_rel, carry)
}

@(private)
build_parallel :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	plan_fn :: proc(src: []u8, want: int, plan: ^Part_Plan, runner: ^tape.Runner) -> bool {
		return plan_parts(src, S, want, plan, runner)
	}
	walk_fn :: proc "contextless" (src: []u8, from, to: int, opts: Options, plan: ^Part_Plan, k: int, h: ^build.Builder, regs: ^hook.Regs) -> (hook.Walk_Result, bool) {
		return walk_part(src, from, to, S, opts, plan, k, h, regs, build.builder_hook_facts)
	}
	fallback_fn :: proc(src: []u8, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
		if opts.budget.steps != 0 { return build_as(src, S, true, opts, caller) }
		return build_as(src, S, false, opts, caller)
	}
	return binary.build_parallel(src, &FORMATS[S], &RULES, opts, caller, plan_fn, walk_fn, fallback_fn, DETAILS)
}

@(private)
walk_part :: proc "contextless" (src: []u8, from, to: int, $S: Spec, opts: Options, plan: ^Part_Plan, k: int, h: ^$H, regs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (hook.Walk_Result, bool) {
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
		head_len = 1
	} else {
		arg, hl, ok := read_head(src, 0, src[0] & 31)
		if !ok || arg == 0 {
			return false
		}
		head_len = hl
	}
	want := min(tape.chunk_count(opts.runner, len(src)), typed.MAX_PARALLEL_PARTS)
	scratch := hook.scratch_backing(opts, caller)
	plan_fn :: proc(src: []u8, want: int, plan: ^Part_Plan, runner: ^tape.Runner) -> bool {
		return plan_parts(src, S, want, plan, runner)
	}
	run_abs :: proc(src: []u8, st: ^Pass(S, false), stop: u64, plan: ^Part_Plan) -> Pass_End {
		return pass_run(src, S, false, false, st, stop, plan)
	}
	parts: [typed.MAX_PARALLEL_PARTS]typed.Parallel_Part
	n_parts, last_top, dok := binary.depth1_parts(src, want, opts, scratch, head_len, parts[:], Level(S), Pass(S, false), FLAG_OBJECT | FLAG_TAG, plan_fn, run_abs)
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
		err, astray := binary.walk_part_typed(W, Level(S), WALK_LEVELS, MAX_LEVELS, d.src, p.from, p.to, k == d.n_parts - 1, d.last_top, indefinite_frame(0), d.opts, hk, regs, &hk.sp, &RULES, DETAILS, walk_init, run_fn)
		return {err = err, astray = astray}
	}
	td := Typed_Data{src = src, opts = opts, n_parts = n_parts, last_top = last_top}
	return typed.read_parallel_list(src, target, T, &FORMATS[S], &RULES, TAG, opts, read, caller, parts[:n_parts], H, walk_part_typed, &td)
}
