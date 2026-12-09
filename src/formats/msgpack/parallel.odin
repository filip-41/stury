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
	complete_safe :: #force_inline proc "contextless" (st: ^Pass(false, true), m: u64, from_child: bool) -> (ok, closed: bool) #no_bounds_check {
		rem := m
		child := from_child
		for rem > 0 {
			if st.d == 0 {
				return false, true
			}
			if rem > u64(child) && st.top & FLAG_OBJECT != 0 {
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

	rem := sm.closed[0]
	for rem > 0 && st.d > 0 && st.top & FLAG_OBJECT != 0 {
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
	if sm.d > 0 && (st.d == 0 || key_is_due(st.top)) {
		return false, false
	}
	return true, false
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
