package binary

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/ops/typed"

// True iff the IEEE-754 float64 bit pattern `bits` round-trips identically through float32
// (including Inf, -0.0, and NaN payloads whose low 29 bits are zero).
@(require_results)
double_fits_single :: #force_inline proc "contextless" (bits: u64) -> bool {
	if transmute(u64)f64(f32(transmute(f64)bits)) == bits {
		return true
	}
	return intrinsics.expect((bits >> 52) & 0x7ff == 0x7ff && bits & 0x1fff_ffff == 0, false)
}

// Parallel chunk planning and multi-threaded validate, build, and unmarshal for binary formats.

@(private = "file")
WARM_BYTES  :: 256
@(private = "file")
WARM_TRIES  :: 8
@(private = "file")
GUESS_BYTES :: 4096
@(private = "file")
INLINE_META :: 16

@(private)
finish_trailing :: #force_inline proc "contextless" (r: hook.Walk_Result, src_len: u64, codes: Detail_Codes) -> hook.Walk_Result {
	if u8(r) == 0 && u64(r) >> 16 < src_len {
		return hook.walk_result(u64(r) >> 16, u8(tape.Fault_Kind.Bad_Char), codes.trailing)
	}
	return r
}

// Where a binary parallel part starts: `d` walk levels stored as 64-bit words at `Plan.levels[at:]` and innermost frame `top`.
@(private)
Seam :: struct {
	d, top: u64,
	at:     int,
}

// Planned parallel parts of a binary text, where each starts, and the container kinds open at each seam.
Plan :: struct {
	want:   int,
	parts:  [dynamic]build.Part,
	seams:  [dynamic]Seam,
	levels: [dynamic]u64,
	kinds:  [dynamic]tape.Kind,
}

// Outcome of a binary header pass: reached its stop, ended at an item boundary/refusal, or failed (OOM / nest limit).
Pass_End :: enum u8 {
	Stopped,
	Ended,
	Failed,
}

// What the innermost level of an absolute header pass took of the items completed in a relative chunk.
@(private = "file")
Receipt :: struct {
	wait0:  u64,
	items:  u64,
	closed: bool,
	child:  bool,
}

#assert(size_of(Receipt) == 24)

// Next seam byte offset for an absolute binary header pass (`max(u64)` when `plan == nil` or all parts are placed).
seam_cut :: #force_inline proc "contextless" (plan: ^Plan, n: u64) -> u64 {
	return max(u64) if plan == nil || len(plan.parts) >= plan.want else n / u64(plan.want) * u64(len(plan.parts))
}

// Releases the arrays held by `plan`.
@(private = "file")
plan_destroy :: proc(plan: ^Plan) {
	delete(plan.parts)
	delete(plan.seams)
	delete(plan.levels)
	delete(plan.kinds)
}

// Initializes `plan`'s arrays under `opts`'s memory budget and runs `plan_parts_fn` to split `src` into at most `want` parts.
@(private = "file")
plan_parallel :: proc(
	src: []u8,
	want: int,
	opts: tape.Options,
	backing: runtime.Allocator,
	plan: ^Plan,
	m: ^hook.Read_Budget,
	$plan_parts_fn: proc(src: []u8, want: int, plan: ^Plan, runner: ^tape.Runner) -> bool,
) -> (allocator: runtime.Allocator, ok: bool) {
	if want < 2 || backing.procedure == nil {
		return {}, false
	}
	allocator, _ = hook.read_budget(m, opts, backing)
	plan^ = {
		parts  = make([dynamic]build.Part, allocator),
		seams  = make([dynamic]Seam, allocator),
		levels = make([dynamic]u64, allocator),
		kinds  = make([dynamic]tape.Kind, allocator),
	}
	if !plan_parts_fn(src, want, plan, opts.runner) || len(plan.parts) < 2 {
		plan_destroy(plan)
		return allocator, false
	}
	return allocator, true
}

// Guesses a synchronized start byte in `src[cut:stop]` for a relative binary header pass.
// When `SETTLE` is true, settles out of a nested container (`stop_below_d = 1`) when `sm.d > 0`.
@(private = "file")
guess_start :: proc(
	src: []u8,
	sm: ^$Rel_Pass,
	cut, stop: u64,
	lax_utf8: bool,
	$SETTLE: bool,
	$is_container: proc "contextless" (b: u8) -> bool,
	$start_rel: proc "contextless" (st: ^Rel_Pass, i: u64),
	$run_rel: proc(src: []u8, st: ^Rel_Pass, stop: u64, lax_utf8: bool, stop_below_d: u64) -> Pass_End,
) -> u64 #no_bounds_check {
	end := min(cut + GUESS_BYTES, stop)
	tries := 0
	for at in cut ..< end {
		if is_container(src[at]) {
			start_rel(sm, at)
			if run_rel(src, sm, min(at + WARM_BYTES, stop), lax_utf8, 0) == .Stopped {
				when SETTLE {
					if sm.d > 0 {
						_ = run_rel(src, sm, min(sm.i + GUESS_BYTES, stop), lax_utf8, 1)
					}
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
		start_rel(sm, cut + t)
		if run_rel(src, sm, min(cut + t + WARM_BYTES, stop), lax_utf8, 0) == .Stopped {
			when SETTLE {
				if sm.d > 0 {
					_ = run_rel(src, sm, min(sm.i + GUESS_BYTES, stop), lax_utf8, 1)
				}
			}
			return sm.i
		}
	}
	return 0
}

// Allocates relative-pass metadata buffers, using caller-owned stack storage when `want <= INLINE_META`.
@(private = "file", require_results)
alloc_pass_meta :: proc(
	$Rel_Pass: typeid,
	want: int,
	alloc: runtime.Allocator,
	starts_buf: ^[INLINE_META]u64,
	ends_buf: ^[INLINE_META]Pass_End,
) -> (sums: []Rel_Pass, starts: []u64, ends: []Pass_End, heap_starts: []u64, heap_ends: []Pass_End, ok: bool) {
	serr: runtime.Allocator_Error
	sums, serr = tape.alloc_slice(Rel_Pass, want, alloc, zero = false)
	if serr != nil {
		return
	}
	if want <= INLINE_META {
		starts = starts_buf[:want]
		ends = ends_buf[:want]
		return sums, starts, ends, nil, nil, true
	}
	terr, eerr: runtime.Allocator_Error
	heap_starts, terr = tape.alloc_slice(u64, want, alloc, zero = false)
	if terr != nil {
		delete(sums, alloc)
		return nil, nil, nil, nil, nil, false
	}
	heap_ends, eerr = tape.alloc_slice(Pass_End, want, alloc, zero = false)
	if eerr != nil {
		delete(heap_starts, alloc)
		delete(sums, alloc)
		return nil, nil, nil, nil, nil, false
	}
	return sums, heap_starts, heap_ends, heap_starts, heap_ends, true
}

// Splices open relative frames from `sm` onto absolute state `st`.
@(private = "file", require_results)
splice_rel_frames :: #force_inline proc "contextless" (
	st: ^$Abs_Pass,
	sm: ^$Rel_Pass,
	max_d: u64,
	$UPDATE_C: bool,
	$FLAG_TAG: u64,
) -> bool #no_bounds_check {
	for j in 0 ..< sm.d {
		if st.d >= max_d {
			return false
		}
		frame := sm.stack[j + 1].frame if j + 1 < sm.d else sm.top
		lv := sm.stack[j]
		lv.frame = st.top
		st.stack[st.d] = lv
		st.d += 1
		st.top = frame
		when UPDATE_C {
			when FLAG_TAG != 0 {
				st.c += int(frame & FLAG_TAG == 0)
			} else {
				st.c += 1
			}
		}
	}
	return true
}

@(private = "file")
dispatch_rel_chunks :: proc(
	$Abs_Pass, $Rel_Pass: typeid,
	src: []u8, want: int, lax_utf8: bool, runner: ^tape.Runner,
	st0: ^Abs_Pass, sums: []Rel_Pass, starts: []u64, ends: []Pass_End,
	$SETTLE: bool,
	$is_container: proc "contextless" (b: u8) -> bool,
	$start_rel: proc "contextless" (st: ^Rel_Pass, i: u64),
	$run_rel: proc(src: []u8, st: ^Rel_Pass, stop: u64, lax_utf8: bool, min_d: u64) -> Pass_End,
	$start_abs: proc "contextless" (st: ^Abs_Pass, i: u64),
	$run_abs: proc(src: []u8, st: ^Abs_Pass, stop: u64, lax_utf8: bool) -> Pass_End,
) {
	Job :: struct {
		src:      []u8,
		want:     int,
		lax_utf8: bool,
		st0:      ^Abs_Pass,
		sums:     []Rel_Pass,
		starts:   []u64,
		ends:     []Pass_End,
	}
	job := Job{src = src, want = want, lax_utf8 = lax_utf8, st0 = st0, sums = sums, starts = starts, ends = ends}
	tape.fan_job(runner, want, &job, proc(j: ^Job, k: int) {
		cut := u64(len(j.src) / j.want * k)
		stop := u64(len(j.src) / j.want * (k + 1)) if k + 1 < j.want else u64(len(j.src))
		sm := &j.sums[k]
		if k == 0 {
			when SETTLE {
				start_abs(j.st0, 0)
				j.ends[0] = run_abs(j.src, j.st0, stop, j.lax_utf8)
				return
			}
			j.starts[0] = 0
		} else {
			start := guess_start(j.src, sm, cut, stop, j.lax_utf8, SETTLE, is_container, start_rel, run_rel)
			j.starts[k] = start
			if start == 0 {
				when SETTLE { j.ends[k] = .Failed }
				return
			}
		}
		start_rel(sm, j.starts[k])
		j.ends[k] = run_rel(j.src, sm, stop, j.lax_utf8, 0)
	})
}

// Single-pass speculative parallel validator shared by binary formats: validates all chunks in one pass
// and returns `true` only when every chunk reconciles to a valid whole item.
// Any fault, depth-limit hit, or unverified seam returns `false` so the caller runs exact fault reporting.
validate_single_pass :: #force_no_inline proc(
	src: []u8,
	opts: tape.Options,
	caller: runtime.Allocator,
	$Abs_Pass: typeid,
	$Rel_Pass: typeid,
	$MAX_LEVELS: u64,
	$VAL_LEVELS: u64,
	$is_container: proc "contextless" (b: u8) -> bool,
	$start_abs: proc "contextless" (st: ^Abs_Pass, i: u64),
	$start_rel: proc "contextless" (st: ^Rel_Pass, i: u64),
	$run_abs: proc(src: []u8, st: ^Abs_Pass, stop: u64, lax_utf8: bool) -> Pass_End,
	$run_rel: proc(src: []u8, st: ^Rel_Pass, stop: u64, lax_utf8: bool, stop_below_d: u64) -> Pass_End,
	$carry_safe: proc(src: []u8, st: ^Abs_Pass, sm: ^Rel_Pass, limit: u64, lax_utf8: bool) -> (ok, closed: bool),
) -> bool {
	if opts.budget.memory != 0 || caller.procedure == nil {
		return false
	}
	threads, rok := tape.runner_ready(opts.runner)
	if !rok {
		return false
	}
	workers := min(threads, max(int) - 1) + 1
	want := min(workers, len(src) / max(tape.PARALLEL_FROM, 1))
	if want < 2 {
		return false
	}
	limit := min(tape.read_depth(opts), MAX_LEVELS)
	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	alloc := opts.scratch if opts.scratch.procedure != nil else caller

	st0: Abs_Pass = ---
	starts_buf: [INLINE_META]u64 = ---
	ends_buf: [INLINE_META]Pass_End = ---
	sums, starts, ends, heap_starts, heap_ends, mok := alloc_pass_meta(Rel_Pass, want, alloc, &starts_buf, &ends_buf)
	if !mok {
		return false
	}
	defer {
		delete(sums, alloc)
		delete(heap_starts, alloc)
		delete(heap_ends, alloc)
	}

	dispatch_rel_chunks(Abs_Pass, Rel_Pass, src, want, lax_utf8, opts.runner, &st0, sums, starts, ends, true, is_container, start_rel, run_rel, start_abs, run_abs)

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
			if run_abs(src, &st0, starts[k], lax_utf8) != .Stopped || u64(st0.c) > limit {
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
		ok, closed := carry_safe(src, &st0, sm, limit, lax_utf8)
		if !ok {
			return false
		}
		if !splice_rel_frames(&st0, sm, min(limit, VAL_LEVELS), false, 0) {
			return false
		}
		st0.i = sm.i
		if closed {
			return st0.d == 0 && st0.i == n
		}
	}
	return st0.d == 0 && st0.i == n
}

// Retires `m` completed items into `st` without crossing a guarded container (map/tag) unless closing a child.
val_complete_safe :: #force_inline proc "contextless" (st: ^$Abs_Pass, m: u64, from_child: bool, $COUNT_MASK, $FLAG_GUARD: u64) -> (ok, closed: bool) #no_bounds_check {
	rem, child := m, from_child
	for rem > 0 {
		if st.d == 0 { return false, true }
		if rem > u64(child) && st.top & FLAG_GUARD != 0 { return false, false }
		waits := st.top & COUNT_MASK
		if rem < waits {
			st.top -= rem
			return true, false
		}
		rem -= waits
		st.d -= 1
		st.top = st.stack[st.d].frame
		if st.d == 0 { return rem == 0, true }
		rem += 1
		child = true
	}
	return true, false
}

// Reconciles `rem_in` definite virtual items from relative chunk `sm` into absolute state `st`,
// running `run_abs_stop` directly through any straddling guarded container (map/tag) to verify key/tag rules.
val_carry_definite :: #force_inline proc(
	src: []u8, st: ^$Abs_Pass, sm: ^$Rel_Pass, rem_in, limit: u64, lax_utf8: bool,
	$COUNT_MASK, $FLAG_GUARD, $FLAG_INDEF, $FLAG_TAG: u64,
	$key_is_due: proc "contextless" (top: u64) -> bool,
	$run_abs_stop: proc(src: []u8, st: ^Abs_Pass, stop: u64, lax_utf8: bool, stop_below_d: u64) -> Pass_End,
) -> (ok, closed: bool) #no_bounds_check {
	rem := rem_in
	for rem > 0 && st.d > 0 && st.top & FLAG_GUARD != 0 {
		when FLAG_INDEF != 0 {
			if st.top & FLAG_INDEF != 0 { return false, false }
		}
		waits := st.top & COUNT_MASK
		if waits > rem { return false, false }
		stop_d := st.d
		res := run_abs_stop(src, st, sm.i, lax_utf8, stop_d)
		if u64(st.c) > limit { return false, false }
		rem -= waits
		if res == .Ended {
			if st.d == 0 { return rem == 0 && sm.d == 0 && st.i == sm.i, true }
			return false, false
		}
		if res != .Stopped || st.d >= stop_d { return false, false }
	}
	step_ok, step_closed := val_complete_safe(st, rem, false, COUNT_MASK, FLAG_GUARD)
	if !step_ok { return false, false }
	if step_closed { return sm.d == 0, true }
	if sm.d > 0 {
		if st.d == 0 || key_is_due(st.top) { return false, false }
		when FLAG_TAG != 0 {
			if st.top & FLAG_TAG != 0 { return false, false }
		}
	}
	return true, false
}

// Gives `m` completed items to the innermost level of absolute pass `st`, closing each exhausted frame.
pass_complete :: proc "contextless" (st: ^$Abs_Pass, m: u64, $COUNT_MASK: u64, $FLAG_TAG: u64) -> (r: Receipt) {
	rem := m
	for rem > 0 {
		if st.d == 0 {
			r.closed = true
			return
		}
		waits := st.top & COUNT_MASK
		if rem < waits {
			st.top -= rem
			r.wait0, r.items = waits, rem - u64(r.child)
			return
		}
		rem -= waits
		when FLAG_TAG != 0 {
			st.c -= int(st.top & FLAG_TAG == 0)
		} else {
			st.c -= 1
		}
		st.d -= 1
		st.top = st.stack[st.d].frame
		rem += 1
		r.child = true
	}
	return
}

// Runs parallel relative header passes over `want` chunks of `src`, reconciles seams with one absolute pass, and
// closes the final part and open-kind slices.
plan_chunks :: proc(
	src: []u8,
	want: int,
	plan: ^Plan,
	runner: ^tape.Runner,
	$Rel_Pass: typeid,
	$Abs_Pass: typeid,
	$SEAM_LEVELS: u64,
	$FLAG_TAG: u64,
	$is_container: proc "contextless" (b: u8) -> bool,
	$start_rel: proc "contextless" (st: ^Rel_Pass, i: u64),
	$start_abs: proc "contextless" (st: ^Abs_Pass, i: u64),
	$run_rel: proc(src: []u8, st: ^Rel_Pass, stop: u64) -> Pass_End,
	$run_abs: proc(src: []u8, st: ^Abs_Pass, stop: u64, plan: ^Plan) -> Pass_End,
	$carry: proc(st: ^Abs_Pass, sm: ^Rel_Pass) -> bool,
) -> bool {
	if want <= 0 {
		return false
	}
	plan.want = want
	if tape.try_append(&plan.parts, build.Part{}) != nil || tape.try_append(&plan.seams, Seam{}) != nil {
		return false
	}
	n := len(src)
	allocator := plan.parts.allocator
	starts_buf: [INLINE_META]u64 = ---
	ends_buf: [INLINE_META]Pass_End = ---
	sums, starts, ends, heap_starts, heap_ends, mok := alloc_pass_meta(Rel_Pass, want, allocator, &starts_buf, &ends_buf)
	if !mok {
		return false
	}
	defer {
		delete(sums, allocator)
		delete(heap_starts, allocator)
		delete(heap_ends, allocator)
	}
	run_rel_wrap :: #force_inline proc(src: []u8, st: ^Rel_Pass, stop: u64, _: bool, _: u64) -> Pass_End {
		return run_rel(src, st, stop)
	}
	noop_start_abs :: #force_inline proc "contextless" (_: ^Abs_Pass, _: u64) {}
	noop_run_abs :: #force_inline proc(_: []u8, _: ^Abs_Pass, _: u64, _: bool) -> Pass_End { return .Failed }
	dispatch_rel_chunks(Abs_Pass, Rel_Pass, src, want, false, runner, nil, sums, starts, ends, false, is_container, start_rel, run_rel_wrap, noop_start_abs, noop_run_abs)
	st: Abs_Pass = ---
	start_abs(&st, 0)
	chunks: for k := 0; k < want; k += 1 {
		if k == 0 || starts[k] != 0 {
			if st.i < starts[k] {
				switch run_abs(src, &st, starts[k], plan) {
				case .Failed:
					return false
				case .Ended:
					break chunks
				case .Stopped:
				}
			}
			if st.i == starts[k] {
				if ends[k] == .Failed {
					return false
				}
				sm := &sums[k]
				part := &plan.parts[len(plan.parts) - 1]
				part.nodes += sm.counts[0].nodes
				part.comments += sm.counts[0].comments
				part.levels = max(part.levels, st.c + sm.counts[0].levels)
				if carry(&st, sm) {
					break chunks
				}
				if !splice_rel_frames(&st, sm, SEAM_LEVELS, true, FLAG_TAG) {
					return false
				}
				st.i = sm.i
				if ends[k] == .Ended {
					break chunks
				}
				continue
			}
		}
		stop := u64(n / want * (k + 1)) if k + 1 < want else u64(n)
		if st.i < stop {
			switch run_abs(src, &st, stop, plan) {
			case .Failed:
				return false
			case .Ended:
				break chunks
			case .Stopped:
			}
		}
	}
	plan.parts[len(plan.parts) - 1].to = len(src)
	build.parts_opens(plan.parts[:], plan.kinds[:])
	return true
}

// Appends a seam at byte `i` with open levels `stack` and innermost frame `top` into `plan`.
plan_seam :: proc(
	plan: ^Plan,
	i, top: u64,
	c: int,
	stack: []$Level,
	$FLAG_OBJECT: u64,
	$FLAG_TAG: u64,
) -> bool {
	#assert(size_of(Level) % size_of(u64) == 0 && align_of(Level) <= align_of(u64))
	words := len(stack) * (size_of(Level) / size_of(u64))
	at := len(plan.levels)
	need := at + words
	if cap(plan.levels) < need {
		_ = non_zero_reserve(&plan.levels, max(need, cap(plan.levels) * 2))
	}
	if non_zero_resize(&plan.levels, need) != nil || len(plan.levels) < need {
		return false
	}
	if words > 0 {
		intrinsics.mem_copy_non_overlapping(&plan.levels[at], raw_data(stack), words * size_of(u64))
	}
	kinds := len(plan.kinds)
	for m in 1 ..= len(stack) {
		frame := stack[m].frame if m < len(stack) else top
		when FLAG_TAG != 0 {
			if frame & FLAG_TAG != 0 {
				continue
			}
		}
		if tape.try_append(&plan.kinds, tape.Kind.Object if frame & FLAG_OBJECT != 0 else .Array) != nil {
			return false
		}
	}
	if tape.try_append(&plan.seams, Seam{d = u64(len(stack)), top = top, at = at}) != nil {
		return false
	}
	return tape.try_append(&plan.parts, build.Part{from = int(i), opens_at = kinds, opens_n = len(plan.kinds) - kinds, levels = c}) == nil
}

// Plans seams and collects depth-1 element parts into `out` for parallel root-array unmarshal.
@(private)
depth1_parts :: proc(
	src: []u8,
	want: int,
	opts: tape.Options,
	backing: runtime.Allocator,
	head_len: u64,
	out: []$Part_T,
	$Level: typeid,
	$Abs_Pass: typeid,
	$FLAG_SKIP: u64,
	$plan_parts_fn: proc(src: []u8, want: int, plan: ^Plan, runner: ^tape.Runner) -> bool,
	$run_abs: proc(src: []u8, st: ^Abs_Pass, stop: u64, plan: ^Plan) -> Pass_End,
) -> (n_parts: int, last_top: u64, ok: bool) {
	m: hook.Read_Budget
	plan: Plan
	if _, pok := plan_parallel(src, want, opts, backing, &plan, &m, plan_parts_fn); !pok {
		return 0, 0, false
	}
	defer plan_destroy(&plan)
	st: Abs_Pass
	cur := int(head_len)
	for k in 1 ..< len(plan.parts) {
		s := plan.seams[k]
		pos := u64(plan.parts[k].from)
		top := s.top
		if s.d > 1 {
			st.i, st.d, st.top, st.c = pos, s.d, s.top, 0
			intrinsics.mem_copy_non_overlapping(&st.stack[0], raw_data(plan.levels[s.at:]), int(s.d) * size_of(Level))
			for st.d > 1 && st.i < u64(len(src)) {
				if run_abs(src, &st, st.i + 1, nil) != .Stopped {
					st.d = 0
					break
				}
			}
			if st.d != 1 || st.i >= u64(len(src)) {
				continue
			}
			pos, top = st.i, st.top
		}
		if s.d == 0 || top & FLAG_SKIP != 0 {
			continue
		}
		if int(pos) > cur && int(pos) < len(src) && n_parts + 1 < len(out) {
			out[n_parts] = {from = cur, to = int(pos)}
			n_parts += 1
			cur = int(pos)
			last_top = top
		}
	}
	if n_parts < 1 || cur >= len(src) {
		return 0, 0, false
	}
	out[n_parts] = {from = cur, to = len(src)}
	return n_parts + 1, last_top, true
}

// Walks one planned parallel binary part from `from` to `to`, seeding its level stack from `plan.seams[k]`.
walk_part :: #force_inline proc "contextless" (
	$W, $L: typeid,
	$WALK_LEVELS: int,
	$MAX_LEVELS: u64,
	src: []u8,
	from, to: int,
	opts: tape.Options,
	plan: ^Plan,
	k: int,
	h: ^$H,
	regs: ^hook.Regs,
	$init_fn: proc "contextless" (w: ^W, src: []u8, h: ^H, stack: [^]L, limit, room: u64, opts: tape.Options),
	$run_fn: proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result,
) -> (hook.Walk_Result, bool) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	stack: [WALK_LEVELS]L = ---
	w: W
	init_fn(&w, src[:to], h, raw_data(stack[:]), min(tape.read_depth(opts), MAX_LEVELS), u64(WALK_LEVELS), opts)
	w.whole = u64(len(src))
	when .Rooms in C {
		w.rooms = hook.rooms_end(h)
	}
	w.depth = min(w.limit, u64(WALK_LEVELS))
	s := plan.seams[k]
	if s.d > u64(WALK_LEVELS) {
		return hook.walk_result(u64(from), hook.WALK_NO_MEMORY), false
	}
	if s.d > 0 {
		held := ([^]L)(raw_data(plan.levels[s.at:]))
		intrinsics.mem_copy_non_overlapping(w.stack, held, int(s.d) * size_of(L))
	}
	return run_fn(&w, u64(from), s.d, s.top, regs), w.tolerated
}

// Walks one depth-1 part of a root binary array for parallel typed unmarshal and settles its `(err, astray)` verdict.
walk_part_typed :: #force_inline proc "contextless" (
	$W, $L: typeid,
	$WALK_LEVELS: int,
	$MAX_LEVELS: u64,
	src: []u8,
	from, to: int,
	end: bool,
	last_top, open_top: u64,
	opts: tape.Options,
	hk: ^$H,
	regs: ^hook.Regs,
	sp: ^int,
	rules: ^tape.Rules,
	codes: Detail_Codes,
	$init_fn: proc "contextless" (w: ^W, src: []u8, h: ^H, stack: [^]L, limit, room: u64, opts: tape.Options),
	$run_fn: proc "contextless" (w: ^W, i, d, top: u64, hs: ^hook.Regs) -> hook.Walk_Result,
) -> (err: tape.Error, astray: bool) {
	stack: [WALK_LEVELS]L = ---
	stack[0] = {}
	w: W
	init_fn(&w, src[:to], hk, raw_data(stack[:]), min(tape.read_depth(opts), MAX_LEVELS), u64(WALK_LEVELS), opts)
	w.whole = u64(len(src))
	w.depth = min(w.limit, u64(WALK_LEVELS))
	r := run_fn(&w, u64(from), 1, last_top if end else open_top, regs)
	return typed_part_verdict(r, u64(len(src)), to, end, sp^, rules, codes)
}

// Plans depth-1 seams and runs `typed.read_parallel_list` for a root binary array (`cbor`, `msgpack`).
unmarshal_parallel_list :: proc(
	src: []u8, target: rawptr, T: typeid, f: ^tape.Format, rules: ^tape.Rules, tag: string, head_len: u64,
	$H, $Level, $Abs_Pass: typeid, $FLAG_SKIP: u64,
	read: typed.Unmarshal_Options, opts: tape.Options, caller: runtime.Allocator,
	$plan_parts_fn: proc(src: []u8, want: int, plan: ^Plan, runner: ^tape.Runner) -> bool,
	$run_abs: proc(src: []u8, st: ^Abs_Pass, stop: u64, plan: ^Plan) -> Pass_End,
	$walk_fn: proc "contextless" (src: []u8, from, to: int, end: bool, last_top: u64, opts: tape.Options, hk: ^H, regs: ^hook.Regs) -> (tape.Error, bool),
) -> bool {
	want := min(tape.chunk_count(opts.runner, len(src)), typed.MAX_PARALLEL_PARTS)
	scratch := hook.scratch_backing(opts, caller)
	parts: [typed.MAX_PARALLEL_PARTS]typed.Parallel_Part
	n_parts, last_top, dok := depth1_parts(src, want, opts, scratch, head_len, parts[:], Level, Abs_Pass, FLAG_SKIP, plan_parts_fn, run_abs)
	if !dok { return false }
	Typed_Data :: struct { src: []u8, opts: tape.Options, n_parts: int, last_top: u64 }
	walk_part_fn :: proc(k: int, p: typed.Parallel_Part, hk: ^H, regs: ^hook.Regs, data: rawptr) -> typed.Part_Result {
		d := (^Typed_Data)(data)
		err, astray := walk_fn(d.src, p.from, p.to, k == d.n_parts - 1, d.last_top, d.opts, hk, regs)
		return {err = err, astray = astray}
	}
	td := Typed_Data{src = src, opts = opts, n_parts = n_parts, last_top = last_top}
	return typed.read_parallel_list(src, target, T, f, rules, tag, opts, read, caller, parts[:n_parts], H, walk_part_fn, &td)
}

// Converts a parallel typed-part walk result into `(err, astray)` for root-array parallel unmarshal.
@(private = "file")
typed_part_verdict :: proc "contextless" (
	r: hook.Walk_Result,
	src_len: u64,
	to: int,
	end: bool,
	sp: int,
	rules: ^tape.Rules,
	codes: Detail_Codes,
) -> (err: tape.Error, astray: bool) {
	r := finish_trailing(r, src_len, codes) if end else r
	_, err, _ = hook.walk_error(r, rules)
	if !end {
		if f, is_fault := err.(tape.Fault); is_fault && f.kind == .Truncated && f.at == u64(to) {
			return nil, false
		}
		if err == nil {
			return nil, true
		}
	} else if err == nil && (u64(r) >> 16 != u64(to) || sp != 1) {
		return nil, true
	}
	return err, false
}

@(private = "file")
Part_Ctx :: struct {
	plan:  ^Plan,
	rules: ^tape.Rules,
	codes: Detail_Codes,
}

@(private = "file")
part_settle :: #force_inline proc "contextless" (p: ^build.Part, k, total_parts, src_len: int, r: hook.Walk_Result, tolerated: bool, rules: ^tape.Rules, codes: Detail_Codes) {
	res := finish_trailing(r, u64(src_len), codes) if k == total_parts - 1 else r
	p.close, p.err, _ = hook.walk_error(res, rules)
	p.tolerated = tolerated
	if k < total_parts - 1 {
		build.part_cut_short(p)
	}
}

@(private = "file")
with_parallel_parts :: #force_inline proc(
	src: []u8,
	opts: tape.Options,
	rules: ^tape.Rules,
	caller: runtime.Allocator,
	codes: Detail_Codes,
	$plan_parts_fn: proc(src: []u8, want: int, plan: ^Plan, runner: ^tape.Runner) -> bool,
	$run: proc(src: []u8, ctx: ^Part_Ctx, opts: tape.Options, allocator, caller: runtime.Allocator, out: ^$Out) -> bool,
	out: ^Out,
) -> bool {
	if opts.budget.steps != 0 {
		return false
	}
	m: hook.Read_Budget
	plan: Plan
	allocator, ok := plan_parallel(src, tape.chunk_count(opts.runner, len(src)), opts, caller, &plan, &m, plan_parts_fn)
	if !ok {
		return false
	}
	defer plan_destroy(&plan)
	ctx := Part_Ctx{plan = &plan, rules = rules, codes = codes}
	return run(src, &ctx, opts, allocator, caller, out)
}

// Validates `src` in parallel over `plan_parts_fn`'s parts, falling back to `fallback_fn` on one thread.
validate_parallel :: proc(
	src: []u8,
	opts: tape.Options,
	rules: ^tape.Rules,
	caller: runtime.Allocator,
	$plan_parts_fn: proc(src: []u8, want: int, plan: ^Plan, runner: ^tape.Runner) -> bool,
	$walk_fn: proc "contextless" (src: []u8, from, to: int, opts: tape.Options, plan: ^Plan, k: int, h: ^hook.No_Hooks, regs: ^hook.Regs) -> (hook.Walk_Result, bool),
	$fallback_fn: proc(src: []u8, opts: tape.Options, caller: runtime.Allocator) -> tape.Error,
	codes: Detail_Codes,
) -> tape.Error {
	run_val :: proc(src: []u8, ctx: ^Part_Ctx, opts: tape.Options, _, _: runtime.Allocator, out: ^tape.Error) -> bool {
		part_walk :: proc(src: []u8, parts: []build.Part, k: int, opts: tape.Options, data: rawptr) {
			c := (^Part_Ctx)(data)
			p := &parts[k]
			h: hook.No_Hooks
			regs: hook.Regs
			r, tolerated := walk_fn(src, p.from, p.to, opts, c.plan, k, &h, &regs)
			part_settle(p, k, len(parts), len(src), r, tolerated, c.rules, c.codes)
		}
		err, done := build.parts_validate(src, ctx.plan.parts[:], opts, ctx, part_walk)
		out^ = err
		return done
	}
	out: tape.Error
	if with_parallel_parts(src, opts, rules, caller, codes, plan_parts_fn, run_val, &out) {
		return out
	}
	one := opts
	one.runner = nil
	return fallback_fn(src, one, caller)
}

// Builds `src` in parallel over `plan_parts_fn`'s parts, falling back to `fallback_fn` on one thread.
build_parallel :: proc(
	src: []u8,
	f: ^tape.Format,
	rules: ^tape.Rules,
	opts: tape.Options,
	caller: runtime.Allocator,
	$plan_parts_fn: proc(src: []u8, want: int, plan: ^Plan, runner: ^tape.Runner) -> bool,
	$walk_fn: proc "contextless" (src: []u8, from, to: int, opts: tape.Options, plan: ^Plan, k: int, h: ^build.Builder, regs: ^hook.Regs) -> (hook.Walk_Result, bool),
	$fallback_fn: proc(src: []u8, opts: tape.Options, caller: runtime.Allocator) -> (tape.Document, tape.Error),
	codes: Detail_Codes,
) -> (tape.Document, tape.Error) {
	Build_Out :: struct {
		f:   ^tape.Format,
		doc: tape.Document,
		err: tape.Error,
	}
	run_build :: proc(src: []u8, ctx: ^Part_Ctx, opts: tape.Options, allocator, caller: runtime.Allocator, out: ^Build_Out) -> bool {
		part_walk :: proc(src: []u8, parts: []build.Part, k: int, s: ^build.Segment, opts: tape.Options, data: rawptr) {
			c := (^Part_Ctx)(data)
			p := &parts[k]
			r, tolerated := walk_fn(src, p.from, p.to, opts, c.plan, k, &s.b, &s.regs)
			part_settle(p, k, len(parts), len(src), r, tolerated, c.rules, c.codes)
		}
		doc, err, built := build.parts_build(src, out.f, ctx.rules, ctx.plan.parts[:], opts, 0, allocator, caller, part_walk, nil, ctx)
		out.doc, out.err = doc, err
		return built
	}
	out := Build_Out{f = f}
	if with_parallel_parts(src, opts, rules, caller, codes, plan_parts_fn, run_build, &out) {
		return out.doc, out.err
	}
	one := opts
	one.runner = nil
	return fallback_fn(src, one, caller)
}
