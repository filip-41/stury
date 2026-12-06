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

@(private = "file")
val_guess_start :: proc(src: []u8, $S: Spec, sm: ^Pass(true, true), cut, stop: u64, lax_utf8: bool) -> u64 #no_bounds_check {
	end := min(cut + binary.GUESS_BYTES, stop)
	tries := 0
	for at in cut ..< end {
		if is_mp_container(src[at]) {
			pass_start(sm, at)
			if pass_run(src, S, true, true, sm, min(at + binary.WARM_BYTES, stop), lax_utf8 = lax_utf8) == .Stopped {
				if sm.d > 0 {
					_ = pass_run(src, S, true, true, sm, min(sm.i + binary.GUESS_BYTES, stop), lax_utf8 = lax_utf8, stop_below_d = 1)
				}
				return sm.i
			}
			tries += 1
			if tries == binary.WARM_TRIES {
				break
			}
		}
	}
	tries_left := min(u64(binary.WARM_TRIES), stop - cut) if stop > cut else u64(0)
	for t in 0 ..< tries_left {
		pass_start(sm, cut + t)
		if pass_run(src, S, true, true, sm, min(cut + t + binary.WARM_BYTES, stop), lax_utf8 = lax_utf8) == .Stopped {
			return sm.i
		}
	}
	return 0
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

// Single-pass speculative parallel validator: validates all chunks in one pass (including UTF-8, `.Compact`
// rules, timestamps, and inner map keys) and returns `true` only when every chunk reconciles cleanly to a valid
// whole item. Any fault, depth-limit hit, or unverified map seam returns `false` so the caller reports the exact fault.
@(private = "file")
validate_single_pass :: #force_no_inline proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> bool {
	MAX_VAL_WORKERS :: 32
	workers := min(opts.runner.threads, max(int) - 1) + 1
	want := min(workers, len(src) / max(tape.PARALLEL_FROM, 1), MAX_VAL_WORKERS)
	if want < 2 {
		return false
	}
	limit := min(tape.read_depth(opts), MAX_LEVELS)
	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	alloc := opts.scratch if opts.scratch.procedure != nil else caller

	st0: Pass(false, true) = ---
	sums_raw, serr := runtime.mem_alloc_non_zeroed(want * size_of(Pass(true, true)), align_of(Pass(true, true)), alloc)
	if serr != nil || len(sums_raw) < want * size_of(Pass(true, true)) {
		if sums_raw != nil {
			runtime.mem_free_with_size(raw_data(sums_raw), len(sums_raw), alloc)
		}
		return false
	}
	defer runtime.mem_free_with_size(raw_data(sums_raw), len(sums_raw), alloc)
	sums := ([^]Pass(true, true))(raw_data(sums_raw))[:want]

	starts_buf: [MAX_VAL_WORKERS]u64 = ---
	ends_buf: [MAX_VAL_WORKERS]Pass_End = ---
	starts := starts_buf[:want]
	ends := ends_buf[:want]

	Job :: struct {
		src:      []u8,
		want:     int,
		lax_utf8: bool,
		st0:      ^Pass(false, true),
		sums:     []Pass(true, true),
		starts:   []u64,
		ends:     []Pass_End,
	}
	job := Job{
		src      = src,
		want     = want,
		lax_utf8 = lax_utf8,
		st0      = &st0,
		sums     = sums,
		starts   = starts,
		ends     = ends,
	}
	tape.fan_each(opts.runner, want, proc(raw: rawptr, k: int) {
		j := (^Job)(raw)
		cut := u64(len(j.src) / j.want * k)
		stop := u64(len(j.src) / j.want * (k + 1)) if k + 1 < j.want else u64(len(j.src))
		if k == 0 {
			pass_start(j.st0, 0)
			j.ends[0] = pass_run(j.src, S, false, true, j.st0, stop, lax_utf8 = j.lax_utf8)
			return
		}
		sm := &j.sums[k]
		start := val_guess_start(j.src, S, sm, cut, stop, j.lax_utf8)
		j.starts[k] = start
		if start == 0 {
			j.ends[k] = .Failed
			return
		}
		pass_start(sm, start)
		j.ends[k] = pass_run(j.src, S, true, true, sm, stop, lax_utf8 = j.lax_utf8)
	}, &job)

	if u64(st0.c) > limit {
		return false
	}
	if ends[0] != .Stopped {
		return ends[0] == .Ended && st0.d == 0 && st0.i == u64(len(src))
	}
	n := u64(len(src))
	for k in 1 ..< want {
		if starts[k] == 0 || ends[k] != .Stopped {
			return false
		}
		if st0.i < starts[k] {
			if pass_run(src, S, false, true, &st0, starts[k], lax_utf8 = lax_utf8) != .Stopped || u64(st0.c) > limit {
				return false
			}
		}
		if st0.i != starts[k] {
			return false
		}
		sm := &sums[k]
		if st0.d + u64(sm.c) > limit {
			return false
		}
		ok, closed := val_carry_safe(src, S, &st0, sm, limit, lax_utf8)
		if !ok {
			return false
		}
		for j in 0 ..< sm.d {
			if st0.d >= min(limit, VAL_LEVELS) {
				return false
			}
			frame := sm.stack[j + 1].frame if j + 1 < sm.d else sm.top
			st0.stack[st0.d] = {frame = st0.top}
			st0.d += 1
			st0.top = frame
		}
		st0.i = sm.i
		if closed {
			return st0.d == 0 && st0.i == n
		}
	}
	return st0.d == 0 && st0.i == n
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
