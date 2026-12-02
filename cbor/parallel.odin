package cbor

import "base:intrinsics"
import "base:runtime"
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
	return build.binary_validate_parallel(src, opts, &RULES, caller, plan_fn, walk_fn, fallback_fn, u8(Detail.Trailing))
}

@(private = "file")
VAL_LEVELS :: 128

@(private = "file")
Val_Pass :: struct($S: Spec, $RELATIVE: bool) {
	i, d, top: u64,
	max_d:     u64,
	stack:     [VAL_LEVELS]Level(S),
	runs:      [int(RELATIVE) * (VAL_LEVELS + 1)]u64,
	breaks:    [int(RELATIVE)]int,
}

@(private = "file")
val_pass_start :: proc "contextless" (st: ^Val_Pass($S, $RELATIVE), i: u64) {
	st.i, st.d, st.max_d = i, 0, 0
	when RELATIVE {
		st.top = VIRTUAL
		st.breaks[0] = 0
	} else {
		st.top = 0
	}
}

@(private = "file")
val_guess_start :: proc(src: []u8, sm: ^Val_Pass($S, true), cut, stop: u64, lax_utf8: bool) -> u64 #no_bounds_check {
	WARM_BYTES :: 256
	WARM_TRIES :: 8
	GUESS_BYTES :: 4096
	end := min(cut + GUESS_BYTES, stop)
	tries := 0
	for at in cut ..< end {
		if src[at] >> 5 | 1 == 5 {
			val_pass_start(sm, at)
			if val_pass_run(src, S, true, sm, min(at + WARM_BYTES, stop), lax_utf8) == .Stopped {
				if sm.d > 0 {
					_ = val_pass_run(src, S, true, sm, min(sm.i + GUESS_BYTES, stop), lax_utf8, 1)
				}
				return sm.i
			}
			tries += 1
			if tries == WARM_TRIES {
				break
			}
		}
	}
	tries_left := min(u64(WARM_TRIES), stop - cut) if stop > cut else u64(0)
	for t in 0 ..< tries_left {
		val_pass_start(sm, cut + t)
		if val_pass_run(src, S, true, sm, min(cut + t + WARM_BYTES, stop), lax_utf8) == .Stopped {
			return sm.i
		}
	}
	return 0
}

// Single-pass CBOR validator over `src[st.i:stop]` for relative chunks or absolute reconciliation.
// When `!RELATIVE` and `stop_below_d != 0`, stops as soon as `d < stop_below_d` (closing one straddling level).
@(private = "file")
val_pass_run :: proc "contextless" (src: []u8, $S: Spec, $RELATIVE: bool, st: ^Val_Pass(S, RELATIVE), stop: u64, lax_utf8: bool, stop_below_d: u64 = 0) -> Pass_End #no_bounds_check {
	STRICT :: S != .Cbor
	n := u64(len(src))
	i, d, top, max_d := st.i, st.d, st.top, st.max_d
	defer st.i, st.d, st.top, st.max_d = i, d, top, max_d
	stack := &st.stack
	for i < stop {
		when S >= .Deterministic {
			start := i
		}
		b := src[i]
		ai := b & 31
		key_due := key_is_due(top)
		if key_due && b - 0x80 < 0x7f {
			return .Ended
		}
		switch Class(u8(CLASS[b]) & 15) {
		case .Int:
			if ai < 24 {
				i += 1
			} else {
				arg, hl, ok := read_head_wide(src, i, ai)
				if !ok || (STRICT && !shortest(ai, arg)) {
					return .Ended
				}
				i += hl
			}
		case .Text:
			arg, hl: u64
			if ai < 24 {
				arg, hl = u64(ai), 1
			} else {
				ok: bool
				arg, hl, ok = read_head_wide(src, i, ai)
				if !ok || (STRICT && !shortest(ai, arg)) {
					return .Ended
				}
			}
			if arg > n - i - hl || arg > u64(max(u32)) {
				return .Ended
			}
			q := i + hl
			if !ascii_16(src, q, arg) {
				if bad, _ := text_scan(src, q, arg, lax_utf8); bad >= 0 {
					return .Ended
				}
			}
			i = q + arg
		case .Bytes:
			arg, hl, ok := read_head(src, i, ai)
			if !ok || arg > n - i - hl || arg > u64(max(u32)) || (STRICT && ai >= 24 && !shortest(ai, arg)) {
				return .Ended
			}
			i += hl + arg
		case .Array, .Map:
			if d == VAL_LEVELS {
				return .Failed
			}
			arg, hl: u64
			if ai < 24 {
				arg, hl = u64(ai), 1
			} else {
				ok: bool
				arg, hl, ok = read_head_wide(src, i, ai)
				if !ok || (STRICT && !shortest(ai, arg)) {
					return .Ended
				}
			}
			pair := u64(b >> 5) & 1
			if arg > (n - i - hl) >> pair {
				return .Ended
			}
			i += hl
			stack[d] = {frame = top}
			d += 1
			max_d = max(max_d, d)
			top = frame_of(arg, pair)
			if arg != 0 {
				continue
			}
		case .Indefinite_Container:
			if STRICT {
				return .Ended
			}
			if d == VAL_LEVELS {
				return .Failed
			}
			pair := u64(b >> 5) & 1
			i += 1
			stack[d] = {frame = top}
			d += 1
			max_d = max(max_d, d)
			top = indefinite_frame(pair)
			continue
		case .False, .True, .Null, .Simple:
			i += 1
		case .Simple_8:
			if i + 2 > n || src[i + 1] < 32 {
				return .Ended
			}
			i += 2
		case .Float:
			wide := u64(1) << (ai - 24)
			if i + 1 + wide > n {
				return .Ended
			}
			if STRICT {
				if float_fault(src[i + 1:i + 1 + wide], S) != .None {
					return .Ended
				}
			}
			i += 1 + wide
		case .Tag:
			tag, hl, ok := read_head(src, i, ai)
			if !ok || (STRICT && !shortest(ai, tag)) || i + hl >= n {
				return .Ended
			}
			i += hl
			if tag >= 2 && tag <= 5 {
				r := folded(src, i, tag, STRICT)
				if r.fault != 0 {
					return .Ended
				}
				i = r.end
				break
			}
			if tag_content_fault(src, i, tag) != NO_FAULT {
				return .Ended
			}
			if d == VAL_LEVELS {
				return .Failed
			}
			stack[d] = {frame = top}
			d += 1
			max_d = max(max_d, d)
			top = FLAG_TAG | 1
			continue
		case .Indefinite_String:
			if STRICT {
				return .Ended
			}
			s := string_item(src, i, b >> 5, lax_utf8)
			if s.fault != 0 {
				return .Ended
			}
			i = s.end
		case .Break:
			when RELATIVE {
				if d == 0 {
					k := st.breaks[0]
					if k == len(st.runs) {
						return .Ended
					}
					st.runs[k] = INDEF_COUNT - (top & COUNT_MASK)
					st.breaks[0] += 1
					top = VIRTUAL
					i += 1
					continue
				}
			}
			if break_refused(top) {
				return .Ended
			}
			i += 1
			top = top & ~COUNT_MASK | 1
		case .Reserved:
			return .Ended
		}
		when S >= .Deterministic {
			if key_due && !keys_ordered(src, &stack[d - 1].prev[0], start, i, S) {
				return .Ended
			}
		}
		for d > 0 {
			top -= 1
			if top & COUNT_MASK != 0 {
				break
			}
			d -= 1
			top = stack[d].frame
		}
		if d == 0 {
			when RELATIVE {
				top -= 1
			} else {
				return .Ended
			}
		}
		if stop_below_d != 0 && d < stop_below_d {
			return .Stopped
		}
	}
	return .Stopped
}

// Reconciles a validated relative chunk `sm` into absolute state `st`. If `st` enters `sm` inside a definite map or
// tag (when `sm` has no virtual-level breaks), closes the straddling level(s) in `st` so key/tag rules are verified
// exactly, then retires the remaining virtual items in O(1).
@(private = "file")
val_carry_safe :: proc "contextless" (src: []u8, st: ^Val_Pass($S, false), sm: ^Val_Pass(S, true), limit: u64, lax_utf8: bool) -> (ok, closed: bool) #no_bounds_check {
	complete_safe :: #force_inline proc "contextless" (st: ^Val_Pass(S, false), m: u64, from_child: bool) -> (ok, closed: bool) #no_bounds_check {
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
			res := val_pass_run(src, S, false, st, sm.i, lax_utf8, stop_d)
			if st.max_d > limit {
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

// Single-pass speculative parallel validator: validates all chunks in one pass (including UTF-8, floats, shortest
// heads, tags, and inner map keys) and returns `true` only when every chunk reconciles cleanly to a valid whole item.
// Any fault, depth-limit hit, or unverified map/tag seam returns `false` so the caller runs exact fault reporting.
@(private = "file")
validate_single_pass :: #force_no_inline proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> bool {
	INLINE_META :: 16
	workers := min(opts.runner.threads, max(int) - 1) + 1
	want := min(workers, len(src) / max(tape.PARALLEL_FROM, 1))
	if want < 2 {
		return false
	}
	limit := min(tape.read_depth(opts), MAX_LEVELS)
	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	alloc := opts.scratch if opts.scratch.procedure != nil else caller

	st0: Val_Pass(S, false) = ---
	sums_raw, serr := runtime.mem_alloc_non_zeroed(want * size_of(Val_Pass(S, true)), align_of(Val_Pass(S, true)), alloc)
	if serr != nil || len(sums_raw) < want * size_of(Val_Pass(S, true)) {
		if sums_raw != nil {
			runtime.mem_free_with_size(raw_data(sums_raw), len(sums_raw), alloc)
		}
		return false
	}
	defer runtime.mem_free_with_size(raw_data(sums_raw), len(sums_raw), alloc)
	sums := ([^]Val_Pass(S, true))(raw_data(sums_raw))[:want]

	starts_buf: [INLINE_META]u64 = ---
	ends_buf: [INLINE_META]Pass_End = ---
	starts: []u64
	ends: []Pass_End
	heap_starts: []u64
	heap_ends: []u8
	defer {
		if heap_starts != nil {
			delete(heap_starts, alloc)
		}
		if heap_ends != nil {
			runtime.mem_free_with_size(raw_data(heap_ends), len(heap_ends), alloc)
		}
	}
	if want <= INLINE_META {
		starts = starts_buf[:want]
		ends = ends_buf[:want]
	} else {
		terr, eerr: runtime.Allocator_Error
		heap_starts, terr = make([]u64, want, alloc)
		if terr != nil {
			return false
		}
		heap_ends, eerr = runtime.mem_alloc_non_zeroed(want * size_of(Pass_End), align_of(Pass_End), alloc)
		if eerr != nil || len(heap_ends) < want * size_of(Pass_End) {
			return false
		}
		starts = heap_starts
		ends = ([^]Pass_End)(raw_data(heap_ends))[:want]
	}

	Job :: struct {
		src:      []u8,
		want:     int,
		lax_utf8: bool,
		st0:      ^Val_Pass(S, false),
		sums:     []Val_Pass(S, true),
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
	concat_fan_job(opts.runner, want, &job, proc(raw: rawptr, k: int) {
		j := (^Job)(raw)
		cut := u64(len(j.src) / j.want * k)
		stop := u64(len(j.src) / j.want * (k + 1)) if k + 1 < j.want else u64(len(j.src))
		if k == 0 {
			val_pass_start(j.st0, 0)
			j.ends[0] = val_pass_run(j.src, S, false, j.st0, stop, j.lax_utf8)
			return
		}
		sm := &j.sums[k]
		start := val_guess_start(j.src, sm, cut, stop, j.lax_utf8)
		j.starts[k] = start
		if start == 0 {
			j.ends[k] = .Failed
			return
		}
		val_pass_start(sm, start)
		j.ends[k] = val_pass_run(j.src, S, true, sm, stop, j.lax_utf8)
	})

	if st0.max_d > limit {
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
			if val_pass_run(src, S, false, &st0, starts[k], lax_utf8) != .Stopped || st0.max_d > limit {
				return false
			}
		}
		if st0.i != starts[k] {
			return false
		}
		sm := &sums[k]
		if st0.d + sm.max_d > limit {
			return false
		}
		ok, closed := val_carry_safe(src, &st0, sm, limit, lax_utf8)
		if !ok {
			return false
		}
		for j in 0 ..< sm.d {
			if st0.d >= min(limit, VAL_LEVELS) {
				return false
			}
			frame := sm.stack[j + 1].frame if j + 1 < sm.d else sm.top
			lv := sm.stack[j]
			lv.frame = st0.top
			st0.stack[st0.d] = lv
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
	return build.binary_build_parallel(src, &FORMATS[S], &RULES, opts, caller, plan_fn, walk_fn, fallback_fn, u8(Detail.Trailing))
}

@(private)
walk_part :: proc "contextless" (src: []u8, from, to: int, $S: Spec, opts: Options, plan: ^Part_Plan, k: int, h: ^$H, regs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (hook.Walk_Result, bool) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	stack: [WALK_LEVELS]Level(S) = ---
	w: Walk(S, H, false, C)
	walk_init(&w, src[:to], h, raw_data(stack[:]), min(tape.read_depth(opts), MAX_LEVELS), WALK_LEVELS, opts)
	w.whole = u64(len(src))
	when .Rooms in C {
		w.rooms = hook.rooms_end(h)
	}
	w.depth = min(w.limit, WALK_LEVELS)
	s := plan.seams[k]
	held := ([^]Level(S))(raw_data(plan.levels[s.at:]))
	intrinsics.mem_copy_non_overlapping(w.stack, held, int(s.d) * size_of(Level(S)))
	r := run(&w, u64(from), s.d, s.top, regs, on)
	return r, w.tolerated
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
		return plan_run(src, S, false, st, stop, plan)
	}
	parts: [typed.MAX_PARALLEL_PARTS]typed.Parallel_Part
	n_parts, last_top, dok := build.binary_depth1_parts(src, want, opts, scratch, head_len, parts[:], Level(S), Pass(S, false), FLAG_OBJECT | FLAG_TAG, plan_fn, run_abs)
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
		stack: [WALK_LEVELS]Level(S) = ---
		stack[0] = {}
		w: Walk(S, H, false, C)
		walk_init(&w, d.src[:p.to], hk, raw_data(stack[:]), min(tape.read_depth(d.opts), MAX_LEVELS), WALK_LEVELS, d.opts)
		w.whole = u64(len(d.src))
		w.depth = min(w.limit, WALK_LEVELS)
		end := k == d.n_parts - 1
		top := d.last_top if end else indefinite_frame(0)
		r := run(&w, u64(p.from), 1, top, regs, on)
		err, astray := build.binary_typed_part_verdict(r, u64(len(d.src)), p.to, end, hk.sp, &RULES, u8(Detail.Trailing))
		return {err = err, astray = astray}
	}
	td := Typed_Data{src = src, opts = opts, n_parts = n_parts, last_top = last_top}
	return typed.read_parallel_list(src, target, T, &FORMATS[S], &RULES, TAG, opts, read, caller, parts[:n_parts], H, walk_part_typed, &td)
}
