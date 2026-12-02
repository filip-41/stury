package cbor

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Parallel speculative chunking for `.Concatenated` CBOR sequences (RFC 8742) across `Options.runner`.
// Guarantees identical records, errors, order, `Records.index`, `Records.pos`, and `Budget` behavior to serial runs.

@(private = "file")
CONCAT_GUESS_BYTES :: 4096
@(private = "file")
CONCAT_WARM_BYTES :: 256
@(private = "file")
CONCAT_WARM_TRIES :: 16
@(private = "file")
CONCAT_PROBE_MIN_BYTES :: 8192
@(private = "file")
CONCAT_PROBE_MAX_BYTES :: 65536
@(private = "file")
CONCAT_SKIP_DEPTH :: 256
@(private = "file")
CONCAT_VALIDATE_CHUNKS_PER_WORKER :: 6
@(private = "file")
CONCAT_MIN_RECORDS :: 64
@(private = "file")
CONCAT_CACHE_LINE :: 128 when ODIN_ARCH == .arm64 else 64
@(private = "file")
CONCAT_SCAN_SLAB_OVERHEAD :: (64 * size_of(tape.Node) + 256) &~ 63

// Runs `task(job, k)` for `k in 0 ..< count` across `runner`'s threads and the calling thread.
@(private)
concat_fan_job :: proc(runner: ^tape.Runner, count: int, job: rawptr, task: proc(j: rawptr, k: int)) {
	if count <= 1 || runner == nil || runner.threads <= 0 || runner.start == nil || runner.finish == nil {
		for k in 0 ..< count {
			task(job, k)
		}
		return
	}
	Wrap :: struct {
		job:         rawptr,
		task:        proc(j: rawptr, k: int),
		count:       uint,
		_cursor_pad: [CONCAT_CACHE_LINE]u8,
		next:        uint,
		_tail_pad:   [CONCAT_CACHE_LINE - size_of(uint)]u8,
	}
	run :: proc(arg: rawptr) {
		w := (^Wrap)(arg)
		for {
			k := intrinsics.atomic_add(&w.next, 1)
			if k >= w.count {
				return
			}
			w.task(w.job, int(k))
		}
	}
	w := Wrap{job = job, task = task, count = uint(count)}
	runner.start(runner.data, min(runner.threads, count - 1), run, &w)
	run(&w)
	runner.finish(runner.data)
}

// Runs `worker(job, wid)` once per participating thread (up to `max_workers`), specializing on `$worker` so each
// workload keeps its own `host.Pool` trampoline address and initializes per-worker state once.
@(private = "file")
concat_fan_workers :: #force_inline proc(runner: ^tape.Runner, max_workers: int, job: ^$J, $worker: proc(j: ^J, wid: int)) {
	if max_workers <= 1 || runner == nil || runner.threads <= 0 || runner.start == nil || runner.finish == nil {
		worker(job, 0)
		return
	}
	Wrap :: struct {
		job:         ^J,
		limit:       uint,
		_cursor_pad: [CONCAT_CACHE_LINE]u8,
		next:        uint,
		_tail_pad:   [CONCAT_CACHE_LINE - size_of(uint)]u8,
	}
	run :: proc(arg: rawptr) {
		w := (^Wrap)(arg)
		wid := intrinsics.atomic_add(&w.next, 1)
		if wid < w.limit {
			worker(w.job, int(wid))
		}
	}
	w := Wrap{job = job, limit = uint(max_workers)}
	runner.start(runner.data, min(runner.threads, max_workers - 1), run, &w)
	run(&w)
	runner.finish(runner.data)
}

@(private = "file")
is_cbor_container :: #force_inline proc "contextless" (b: u8, $S: Spec) -> bool {
	return (b >> 5 | 1) == 5 && (b & 31 <= 27 || (S == .Cbor && b & 31 == 31))
}

// Header-only single-item skipper for `.Concatenated` boundary synchronization and record counting, bounded by `lim`.
// Returns `(end, true)` only when a complete top-level item starting at `pos` closes cleanly within `src[:lim]`.
@(private = "file")
skip_one_item :: proc "contextless" (src: []u8, pos, lim: u64, $S: Spec) -> (u64, bool) #no_bounds_check {
	STRICT :: S != .Cbor
	i, d, top := pos, u64(0), u64(0)
	stack: [CONCAT_SKIP_DEPTH]u64 = ---
	for {
		if i >= lim {
			return 0, false
		}
		b := src[i]
		ai := b & 31
		key_due := key_is_due(top)
		if key_due && b - 0x80 < 0x7f {
			return 0, false
		}
		switch Class(u8(CLASS[b]) & 15) {
		case .Int:
			if ai < 24 {
				i += 1
			} else {
				arg, hl, ok := read_head_wide(src[:lim], i, ai)
				if !ok || (STRICT && !shortest(ai, arg)) {
					return 0, false
				}
				i += hl
			}
		case .Bytes, .Text:
			arg, hl: u64
			if ai < 24 {
				arg, hl = u64(ai), 1
			} else {
				ok: bool
				arg, hl, ok = read_head_wide(src[:lim], i, ai)
				if !ok || (STRICT && !shortest(ai, arg)) {
					return 0, false
				}
			}
			if arg > lim - i - hl {
				return 0, false
			}
			i += hl + arg
		case .Array, .Map:
			arg, hl: u64
			if ai < 24 {
				arg, hl = u64(ai), 1
			} else {
				ok: bool
				arg, hl, ok = read_head_wide(src[:lim], i, ai)
				if !ok || (STRICT && !shortest(ai, arg)) {
					return 0, false
				}
			}
			pair := u64(b >> 5) & 1
			if arg > (lim - i - hl) >> pair || d >= CONCAT_SKIP_DEPTH {
				return 0, false
			}
			i += hl
			stack[d] = top
			d += 1
			top = frame_of(arg, pair)
			if arg != 0 {
				continue
			}
		case .Indefinite_Container:
			if STRICT || d >= CONCAT_SKIP_DEPTH {
				return 0, false
			}
			pair := u64(b >> 5) & 1
			i += 1
			stack[d] = top
			d += 1
			top = indefinite_frame(pair)
			continue
		case .False, .True, .Null, .Simple:
			i += 1
		case .Simple_8:
			if i + 2 > lim || src[i + 1] < 32 {
				return 0, false
			}
			i += 2
		case .Float:
			wide := u64(1) << (ai - 24)
			if i + 1 + wide > lim {
				return 0, false
			}
			i += 1 + wide
		case .Tag:
			tag, hl, ok := read_head(src[:lim], i, ai)
			if !ok || (STRICT && !shortest(ai, tag)) || i + hl >= lim {
				return 0, false
			}
			i += hl
			if tag >= 2 && tag <= 5 {
				r := folded(src[:lim], i, tag, STRICT)
				if r.fault != 0 {
					return 0, false
				}
				i = r.end
				break
			}
			if d >= CONCAT_SKIP_DEPTH {
				return 0, false
			}
			stack[d] = top
			d += 1
			top = FLAG_TAG | 1
			continue
		case .Indefinite_String:
			if STRICT {
				return 0, false
			}
			major := b >> 5
			i += 1
			for {
				if i >= lim {
					return 0, false
				}
				if src[i] == 0xff {
					i += 1
					break
				}
				cai := src[i] & 31
				if src[i] >> 5 != major || cai > 27 {
					return 0, false
				}
				arg, hl, ok := read_head(src[:lim], i, cai)
				if !ok || arg > lim - i - hl {
					return 0, false
				}
				i += hl + arg
			}
		case .Break:
			if break_refused(top) {
				return 0, false
			}
			i += 1
			top = top & ~COUNT_MASK | 1
		case .Reserved:
			return 0, false
		}
		for d > 0 {
			top -= 1
			if top & COUNT_MASK != 0 {
				break
			}
			d -= 1
			top = stack[d]
		}
		if d == 0 {
			return i, true
		}
	}
}

// Stream shape sampled from the first few records at `pos` to guide bounded speculative boundary guessing.
@(private = "file")
Concat_Hint :: struct {
	lead:        u8,
	major:       u8,
	same_lead:   bool,
	same_major:  bool,
	avg_bytes:   u64,
	probe_bytes: u64,
}

@(private = "file")
sample_concat_hint :: proc "contextless" (src: []u8, pos: u64, $S: Spec) -> (h: Concat_Hint) #no_bounds_check {
	n := u64(len(src))
	h.probe_bytes = CONCAT_PROBE_MIN_BYTES
	if pos >= n {
		return
	}
	lead := src[pos]
	major := lead >> 5
	h.lead = lead
	h.major = major
	same_lead := true
	same_major := true
	p := pos
	samples := u64(0)
	max_rec := u64(0)
	for p < n && samples < 4 {
		b := src[p]
		if b != lead {
			same_lead = false
		}
		if b >> 5 != major {
			same_major = false
		}
		next, ok := skip_one_item(src, p, n, S)
		if !ok {
			break
		}
		rec_len := next - p
		if rec_len > max_rec {
			max_rec = rec_len
		}
		p = next
		samples += 1
	}
	if samples > 0 {
		h.avg_bytes = max((p - pos) / samples, 1)
		h.probe_bytes = clamp(max_rec * 8, CONCAT_PROBE_MIN_BYTES, CONCAT_PROBE_MAX_BYTES)
	}
	if samples >= 2 {
		h.same_lead = same_lead
		h.same_major = same_major
	}
	return
}

@(private = "file")
warm_top_items_sync :: proc "contextless" (src: []u8, from, stop, budget: u64, $S: Spec) -> (u64, bool) #no_bounds_check {
	n := u64(len(src))
	warm_to := min(from + CONCAT_WARM_BYTES, stop)
	p := from
	for p < warm_to {
		lim := min(p + budget, n)
		next, ok := skip_one_item(src, p, lim, S)
		if !ok {
			return 0, false
		}
		p = next
	}
	return p, p > from
}

// Guesses a synchronized top-level item boundary in `src[cut:stop]`. Bounds every speculative item skip by
// `hint.probe_bytes` so random `0x99`/`0x9a`/`0x9f` bytes inside numeric payloads fail in O(1) instead of scanning to
// EOF, and returns the synchronized start of the second verified item (`p1`) so false prefixes and trailing inner
// containers never lock on.
@(private = "file")
guess_top_start :: proc "contextless" (src: []u8, cut, stop: u64, hint: Concat_Hint, $S: Spec) -> u64 #no_bounds_check {
	n := u64(len(src))
	end := min(cut + CONCAT_GUESS_BYTES, stop)
	budget := hint.probe_bytes

	// Tier 1: homogeneous lead container byte (e.g. `0xa8` fixed-field maps) via SIMD `index_byte`.
	if hint.same_lead && is_cbor_container(hint.lead, S) {
		scan := cut
		tries := 0
		for scan < end {
			idx := kernel.index_byte(src[scan:end], hint.lead)
			if idx < 0 {
				break
			}
			at := scan + u64(idx)
			p1, ok1 := skip_one_item(src, at, min(at + budget, n), S)
			if ok1 {
				if p1 >= n {
					return at
				}
				if src[p1] == hint.lead {
					p2, ok2 := skip_one_item(src, p1, min(p1 + budget, n), S)
					if ok2 && (p2 >= n || src[p2] == hint.lead) {
						return p1 if p1 < stop else at
					}
				}
			}
			tries += 1
			if tries == CONCAT_WARM_TRIES {
				break
			}
			scan = at + 1
		}
	}

	// Tier 2: homogeneous container major type (all maps or all arrays with varying lengths).
	if hint.same_major && (hint.major == 4 || hint.major == 5) {
		tries := 0
		for at := cut; at < end; at += 1 {
			b := src[at]
			if b >> 5 == hint.major && is_cbor_container(b, S) {
				p1, ok1 := skip_one_item(src, at, min(at + budget, n), S)
				if ok1 {
					if p1 >= n {
						return at
					}
					b1 := src[p1]
					if b1 >> 5 == hint.major && is_cbor_container(b1, S) {
						p2, ok2 := skip_one_item(src, p1, min(p1 + budget, n), S)
						if ok2 && (p2 >= n || (src[p2] >> 5 == hint.major && is_cbor_container(src[p2], S))) {
							if p2 >= min(at + CONCAT_WARM_BYTES, stop) {
								return p1 if p1 < stop else at
							}
							if _, wok := warm_top_items_sync(src, p2, stop, budget, S); wok {
								return p1 if p1 < stop else at
							}
						}
					}
				}
				tries += 1
				if tries == CONCAT_WARM_TRIES {
					break
				}
			}
		}
	}

	// Tier 3: general container or scalar fallback.
	if hint.major == 4 || hint.major == 5 || hint.avg_bytes == 0 {
		fallback := u64(0)
		fallback_p1 := u64(0)
		tries := 0
		for at := cut; at < end; at += 1 {
			if is_cbor_container(src[at], S) {
				p1, ok1 := skip_one_item(src, at, min(at + budget, n), S)
				if ok1 {
					if p1 >= stop || is_cbor_container(src[p1], S) {
						if p1 >= min(at + CONCAT_WARM_BYTES, stop) {
							return p1 if p1 < stop else at
						}
						if _, wok := warm_top_items_sync(src, p1, stop, budget, S); wok {
							return p1 if p1 < stop else at
						}
					} else if fallback == 0 {
						fallback, fallback_p1 = at, p1
					}
				}
				tries += 1
				if tries == CONCAT_WARM_TRIES {
					break
				}
			}
		}
		if fallback != 0 {
			if p_sync, wok := warm_top_items_sync(src, fallback_p1, stop, budget, S); wok {
				return p_sync if p_sync < stop else fallback
			}
		}
	}

	scalar_tries := min(u64(8), stop - cut) if stop > cut else u64(0)
	for t in 0 ..< scalar_tries {
		if p_sync, wok := warm_top_items_sync(src, cut + t, stop, budget, S); wok {
			return p_sync if p_sync < stop else cut + t
		}
	}
	return 0
}

// Validates a `.Concatenated` CBOR sequence in one speculative parallel pass across `r.opts.runner`, reconciling chunk
// boundaries in source order to preserve exact earliest-fault, `max_bytes`, `r.index`, and `r.pos` semantics.
@(private)
records_validate_parallel :: #force_no_inline proc(r: ^Records, $S: Spec, caller: runtime.Allocator) -> bool {
	n := u64(len(r.src))
	pos := r.pos
	rem := n - pos
	workers := min(r.opts.runner.threads, max(int) / CONCAT_VALIDATE_CHUNKS_PER_WORKER - 1) + 1
	min_bytes := max(tape.PARALLEL_RECORDS_FROM / 16, 1)
	nc := min(workers * CONCAT_VALIDATE_CHUNKS_PER_WORKER, int(rem) / min_bytes, tape.MAX_RECORD_CHUNKS)
	if nc < 2 {
		return false
	}

	hint := sample_concat_hint(r.src, pos, S)

	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, caller)
	alloc := hook.locked_allocator(&locked)

	Chunk :: struct {
		lo, end_pos: u64,
		count:       u64,
		fatal:       tape.Error,
		astray:      bool,
	}
	chunks: [tape.MAX_RECORD_CHUNKS]Chunk = ---

	Job :: struct {
		src:         []u8,
		pos:         u64,
		rem:         u64,
		nc:          int,
		hint:        Concat_Hint,
		opts:        Options,
		max_bytes:   u64,
		alloc:       runtime.Allocator,
		chunks:      []Chunk,
		_cursor_pad: [CONCAT_CACHE_LINE]u8,
		cursor:      uint,
		_tail_pad:   [CONCAT_CACHE_LINE - size_of(uint)]u8,
	}
	job := Job{
		src       = r.src,
		pos       = pos,
		rem       = rem,
		nc        = nc,
		hint      = hint,
		opts      = r.opts,
		max_bytes = r.max_bytes,
		alloc     = alloc,
		chunks    = chunks[:nc],
	}
	concat_fan_workers(r.opts.runner, min(workers, nc), &job, proc(j: ^Job, _: int) {
		stack: [WALK_LEVELS]Level(S) = ---
		h: hook.No_Hooks
		regs: hook.Regs
		ctx := context
		w: Walk(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS)
		limit := min(tape.read_depth(j.opts), MAX_LEVELS)
		walk_init(&w, j.src, &h, raw_data(stack[:]), limit, WALK_LEVELS, j.opts)
		w.allocator, w.ctx = j.alloc, &ctx
		base_depth := min(w.limit, WALK_LEVELS)
		w.depth = base_depth

		for {
			k := int(intrinsics.atomic_add(&j.cursor, 1))
			if k >= j.nc {
				return
			}
			cut := j.pos + j.rem * u64(k) / u64(j.nc)
			stop := j.pos + j.rem * u64(k + 1) / u64(j.nc) if k + 1 < j.nc else u64(len(j.src))
			start := cut
			if k > 0 {
				start = guess_top_start(j.src, cut, stop, j.hint, S)
				if start == 0 {
					j.chunks[k] = {astray = true}
					continue
				}
			}
			cur := start
			count := u64(0)
			fatal: tape.Error
			for cur < stop {
				w.tolerated = false
				res := run(&w, cur, 0, 0, &regs, hook.no_hook)
				if intrinsics.expect(w.owned, false) {
					hook.levels_free(&w)
					w.stack, w.room, w.depth, w.owned = raw_data(stack[:]), WALK_LEVELS, base_depth, false
				}
				if intrinsics.expect(u8(res) != 0, false) {
					_, fatal, _ = hook.walk_error(res, &RULES)
					break
				}
				hi := u64(res) >> 16
				if intrinsics.expect(j.max_bytes != 0 && hi - cur > j.max_bytes, false) {
					fatal = tape.Fault{at = cur, rules = &tape.RECORDS_RULES, kind = .Too_Wide, detail = 1}
					break
				}
				cur = hi
				count += 1
			}
			j.chunks[k] = {lo = start, end_pos = cur, count = count, fatal = fatal}
		}
	})

	// Reconcile chunks in order; lazily initialize a main-thread Walk only if a gap or misguess needs serial repair.
	repair_stack: [WALK_LEVELS]Level(S) = ---
	repair_h: hook.No_Hooks
	repair_regs: hook.Regs
	repair_ctx := context
	repair_w: Walk(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS)
	repair_ready := false
	repair_limit := min(tape.read_depth(r.opts), MAX_LEVELS)
	repair_base_depth := min(repair_limit, WALK_LEVELS)

	validate_gap :: #force_inline proc(
		r: ^Records, cur: ^u64, target: u64, total: ^u64,
		w: ^Walk(S, hook.No_Hooks, false, hook.NO_HOOKS_CAPS),
		stack: ^[WALK_LEVELS]Level(S), h: ^hook.No_Hooks, regs: ^hook.Regs,
		ctx: ^runtime.Context, caller: runtime.Allocator,
		limit, base_depth: u64, ready: ^bool,
	) -> bool {
		if !ready^ {
			walk_init(w, r.src, h, raw_data(stack[:]), limit, WALK_LEVELS, r.opts)
			w.allocator, w.ctx, w.depth = caller, ctx, base_depth
			ready^ = true
		}
		for cur^ < target {
			w.tolerated = false
			res := run(w, cur^, 0, 0, regs, hook.no_hook)
			if intrinsics.expect(w.owned, false) {
				hook.levels_free(w)
				w.stack, w.room, w.depth, w.owned = raw_data(stack[:]), WALK_LEVELS, base_depth, false
			}
			if intrinsics.expect(u8(res) != 0, false) {
				_, r.err, _ = hook.walk_error(res, &RULES)
				r.index += total^
				r.pos, r.at = cur^, .Done
				return false
			}
			hi := u64(res) >> 16
			if intrinsics.expect(r.max_bytes != 0 && hi - cur^ > r.max_bytes, false) {
				r.err = tape.Fault{at = cur^, rules = &tape.RECORDS_RULES, kind = .Too_Wide, detail = 1}
				r.index += total^
				r.pos, r.at = cur^, .Done
				return false
			}
			cur^ = hi
			total^ += 1
		}
		return true
	}

	cur := pos
	total := u64(0)
	for k in 0 ..< nc {
		c := &chunks[k]
		stop := pos + rem * u64(k + 1) / u64(nc) if k + 1 < nc else n
		if !c.astray && cur <= c.lo {
			if cur < c.lo {
				if !validate_gap(r, &cur, c.lo, &total, &repair_w, &repair_stack, &repair_h, &repair_regs, &repair_ctx, caller, repair_limit, repair_base_depth, &repair_ready) {
					return true
				}
			}
			if cur == c.lo {
				total += c.count
				cur = c.end_pos
				if c.fatal != nil {
					r.index += total
					r.pos, r.err, r.at = cur, c.fatal, .Done
					return true
				}
				continue
			}
		}
		if cur < stop {
			if !validate_gap(r, &cur, stop, &total, &repair_w, &repair_stack, &repair_h, &repair_regs, &repair_ctx, caller, repair_limit, repair_base_depth, &repair_ready) {
				return true
			}
		}
	}
	r.index += total
	r.pos, r.at = cur, .Done
	return true
}

// Per-call metadata copied by value for parallel `.Concatenated` find/scan chunks.
@(private)
Concat_Chunk_Ctx :: struct {
	src:       []u8,
	opts:      Options,
	max_bytes: u64,
}

// Cuts, counts, and reconciles a bounded window of `.Concatenated` CBOR records in one parallel pass per attempt,
// assigning exact `[lo, hi)`, `count`, `offset`, and `limit` per chunk. Returns `ok = true` only when at least two
// active chunks cover `>= CONCAT_MIN_RECORDS` records and either fill `cap` or reach EOF.
@(private = "file", require_results)
concat_plan_window :: proc(r: ^Records, cap: int, chunks: []tape.Record_Chunk, $S: Spec) -> (nc, active, total: int, ok: bool) {
	src := r.src
	n := u64(len(src))
	pos := r.pos
	if pos >= n || cap < CONCAT_MIN_RECORDS || r.opts.runner == nil || r.opts.runner.threads <= 0 {
		return 0, 0, 0, false
	}
	hint := sample_concat_hint(src, pos, S)
	avg := hint.avg_bytes
	if r.index >= 16 && pos > 0 {
		avg = max(pos / r.index, 1)
	}
	rem := n - pos
	win_end := n
	if avg > 0 && u64(cap) <= rem / avg {
		est := u64(cap) * avg
		pad := est / 8 if r.index >= 64 else est / 3
		target := rem if est >= rem - pad else est + pad
		if target < rem - rem / 4 {
			win_end = pos + target
		}
	}

	Raw_Part :: struct {
		lo, hi: u64,
		count:  u64,
		ok:     bool,
	}
	parts: [tape.MAX_RECORD_CHUNKS]Raw_Part = ---
	Plan_Job :: struct {
		src:         []u8,
		pos:         u64,
		rem:         u64,
		want:        int,
		hint:        Concat_Hint,
		parts:       []Raw_Part,
		_cursor_pad: [CONCAT_CACHE_LINE]u8,
		cursor:      uint,
		_tail_pad:   [CONCAT_CACHE_LINE - size_of(uint)]u8,
	}

	for attempt in 0 ..< 2 {
		win_rem := win_end - pos
		want := min(tape.record_chunk_count(r.opts.runner, int(win_rem), cap), len(chunks))
		if want < 2 {
			if win_end < n {
				win_end = n
				continue
			}
			return 0, 0, 0, false
		}
		pj := Plan_Job{src = src, pos = pos, rem = win_rem, want = want, hint = hint, parts = parts[:want]}
		workers := min(r.opts.runner.threads, want - 1) + 1
		concat_fan_workers(r.opts.runner, workers, &pj, proc(j: ^Plan_Job, _: int) {
			n_all := u64(len(j.src))
			for {
				k := int(intrinsics.atomic_add(&j.cursor, 1))
				if k >= j.want {
					return
				}
				cut := j.pos + j.rem * u64(k) / u64(j.want)
				stop := j.pos + j.rem * u64(k + 1) / u64(j.want) if k + 1 < j.want else j.pos + j.rem
				start := cut
				if k > 0 {
					start = guess_top_start(j.src, cut, stop, j.hint, S)
					if start == 0 {
						j.parts[k] = {}
						continue
					}
				}
				cur := start
				cnt := u64(0)
				good := true
				for cur < stop {
					next, sok := skip_one_item(j.src, cur, n_all, S)
					if !sok {
						good = false
						break
					}
					cur = next
					cnt += 1
				}
				j.parts[k] = {lo = start, hi = cur, count = cnt, ok = good}
			}
		})

		// Reconcile speculative chunk boundaries sequentially so every emitted chunk has exact `[lo, hi)` and `count`.
		nc = 0
		cur := pos
		for k in 0 ..< want {
			p := parts[k]
			if p.count == 0 {
				break
			}
			if cur < p.lo {
				gap_cnt := u64(0)
				gap_ok := true
				for cur < p.lo {
					next, sok := skip_one_item(src, cur, n, S)
					if !sok {
						gap_ok = false
						break
					}
					cur = next
					gap_cnt += 1
				}
				if !gap_ok || cur != p.lo {
					break
				}
				if nc > 0 {
					chunks[nc - 1].hi = cur
					chunks[nc - 1].end_pos = cur
					chunks[nc - 1].count += gap_cnt
				}
			}
			if cur != p.lo {
				break
			}
			chunks[nc] = {lo = p.lo, hi = p.hi, count = p.count, end_pos = p.hi}
			nc += 1
			cur = p.hi
			if !p.ok {
				break
			}
		}

		if nc < 2 {
			if win_end < n {
				win_end = n
				continue
			}
			return 0, 0, 0, false
		}
		active, total = 0, 0
		non_empty := 0
		for &c, k in chunks[:nc] {
			if total >= cap {
				break
			}
			take := int(min(c.count, u64(cap - total)))
			c.offset = total
			c.limit = take
			total += take
			non_empty += int(take > 0)
			active = k + 1
		}
		last_hi := chunks[nc - 1].hi
		if total < cap && last_hi < n {
			if attempt == 0 && total > 0 && win_end < n {
				span := last_hi - pos
				est := rem if span > rem / u64(cap) * u64(total) else span * u64(cap) / u64(total)
				next_span := rem if est >= rem - est / 2 else est + est / 2
				cand := min(pos + next_span, n)
				win_end = n if cand <= win_end || cand >= n - rem / 4 else cand
				continue
			}
			// A fault or misguess stopped reconciliation before `cap` records and before EOF; let serial handle it.
			return 0, 0, 0, false
		}
		if non_empty < 2 || total < CONCAT_MIN_RECORDS {
			if attempt == 0 && chunks[0].count >= u64(cap) && chunks[0].hi < win_end && chunks[0].hi - chunks[0].lo >= u64(max(tape.PARALLEL_RECORDS_FROM / 8, 2)) {
				win_end = chunks[0].hi
				continue
			}
			return 0, 0, 0, false
		}
		return nc, active, total, true
	}
	return 0, 0, 0, false
}

@(private)
can_parallel_concat :: #force_inline proc "contextless" (r: ^Records, cap: int) -> bool {
	return r.framing == .Concatenated && r.opts.runner != nil && r.opts.runner.threads > 0 && r.opts.pieces == nil && r.quarantine == nil && r.at != .Done && cap >= CONCAT_MIN_RECORDS && len(r.src) - int(r.pos) >= tape.PARALLEL_RECORDS_FROM
}

@(private = "file")
concat_prepare_local :: #force_inline proc "contextless" (lr: ^Records, ctx: Concat_Chunk_Ctx, chunk: ^tape.Record_Chunk, $S: Spec, scratch: runtime.Allocator) {
	lr.records = {
		src       = ctx.src[:chunk.hi],
		opts      = ctx.opts,
		framing   = .Concatenated,
		pos       = chunk.lo,
		at        = .Open,
		max_bytes = ctx.max_bytes,
	}
	lr.opts.runner = nil
	lr.opts.scratch = scratch
	lr.spec = S
	lr.steps = tape.read_steps(lr.opts)
	lr.took = false
	lr.frame = {}
	lr.next = {}
}

@(private = "file", require_results)
concat_locked_scratch :: proc "contextless" (r: ^Records, alloc_wrap, l: ^hook.Locked_Allocator) -> runtime.Allocator {
	if r.opts.scratch.procedure == nil {
		return {}
	}
	if hook.same_backing(nil, r.opts.scratch, alloc_wrap.backing) {
		return hook.locked_allocator(alloc_wrap)
	}
	hook.locked_allocator_init(l, r.opts.scratch)
	return hook.locked_allocator(l)
}

@(private = "file", require_results)
concat_settle_chunks :: proc "contextless" (r: ^Records, chunks: []tape.Record_Chunk, reached_end: bool) -> (n: int, done: bool) {
	for c in chunks {
		if c.astray {
			r.pos = c.lo
			r.at = .Open
			return n, false
		}
		n += c.done
		r.index += u64(c.done)
		r.pos = c.hi if c.limit == 0 else c.end_pos
		if c.fatal != nil {
			r.err, r.at = c.fatal, .Done
			return n, true
		}
		if c.done < c.limit {
			r.at = .Done if reached_end && r.pos >= u64(len(r.src)) else .Open
			return n, true
		}
	}
	if reached_end && r.pos >= u64(len(r.src)) {
		r.pos = u64(len(r.src))
		r.at = .Done
	} else {
		r.at = .Open
	}
	return n, true
}

@(private = "file", require_results)
concat_find_refused :: proc "contextless" (format: ^tape.Format, opts: Options, path: []tape.Step) -> bool {
	if tape.options_refused(format, opts) != nil || !tape.path_dups(format, opts) {
		return true
	}
	n := len(path)
	for n > 0 {
		if _, descends := path[n - 1].(tape.Descend); !descends {
			break
		}
		n -= 1
	}
	for s in path[:n] {
		if _, descends := s.(tape.Descend); descends {
			return true
		}
	}
	return false
}

@(private)
records_find_parallel :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, cap: int, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> (int, bool) {
	if concat_find_refused(&FORMATS[S], r.opts, path) {
		return 0, false
	}
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc, active, _, ok := concat_plan_window(r, cap, chunks[:], S)
	if !ok {
		return 0, false
	}
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, caller)
	locked_scratch: hook.Locked_Allocator
	Find_Job :: struct {
		ctx:         Concat_Chunk_Ctx,
		path:        []tape.Step,
		out:         []tape.Record,
		answers:     []tape.Span_Answer,
		read:        tape.Read_Options,
		chunks:      []tape.Record_Chunk,
		alloc:       runtime.Allocator,
		scratch:     runtime.Allocator,
		_cursor_pad: [CONCAT_CACHE_LINE]u8,
		cursor:      uint,
		_tail_pad:   [CONCAT_CACHE_LINE - size_of(uint)]u8,
	}
	fj := Find_Job{
		ctx     = {src = r.src, opts = r.opts, max_bytes = r.max_bytes},
		path    = path,
		out     = out,
		answers = answers,
		read    = read,
		chunks  = chunks[:active],
		alloc   = hook.locked_allocator(&locked),
		scratch = concat_locked_scratch(r, &locked, &locked_scratch),
	}
	workers := min(r.opts.runner.threads, active - 1) + 1
	concat_fan_workers(r.opts.runner, workers, &fj, proc(j: ^Find_Job, _: int) {
		lr: Records = ---
		for {
			k := int(intrinsics.atomic_add(&j.cursor, 1))
			if k >= len(j.chunks) {
				return
			}
			chunk := &j.chunks[k]
			if chunk.limit == 0 {
				chunk.end_pos = chunk.lo
				continue
			}
			concat_prepare_local(&lr, j.ctx, chunk, S, j.scratch)
			chunk.done = records_find_one(&lr, j.path, j.out[chunk.offset:][:chunk.limit], j.answers[chunk.offset:][:chunk.limit], S, LAX, j.read, j.alloc)
			chunk.end_pos, chunk.fatal = lr.pos, lr.err
		}
	})
	return concat_settle_chunks(r, chunks[:active], active == nc && chunks[nc - 1].hi >= u64(len(r.src)))
}

@(private = "file", require_results)
prepare_concat_slab :: proc(b: ^tape.Record_Block, demand: ^tape.Demand, whole_fast: bool, workers, total: int, win_bytes: u64, backing: runtime.Allocator) -> []u8 {
	per_rec := 112 + 56 * max(len(demand.paths), 1)
	over := workers * CONCAT_SCAN_SLAB_OVERHEAD
	if workers <= 0 || total <= 0 || total > (max(int) - over - 64) / per_rec {
		return b.chunk
	}
	body := total * per_rec
	if whole_fast {
		// Whole-root CBOR nodes with dynamic work stealing need headroom per worker so no worker overflows into `Locked_Allocator`.
		max_body := u64(max(int) - over - 64)
		whole_u := win_bytes * 2 + u64(total) * 64
		whole_est := int(min(whole_u, max_body))
		if whole_est > body {
			body = whole_est
		}
	}
	est := body + over
	prev := b.want + b.want / 8 if b.want <= max(int) - b.want / 8 - 64 else max(int) - 64
	want := (max(est, prev) + 63) &~ 63
	if len(b.chunk) >= want {
		return b.chunk
	}
	data, err := runtime.mem_alloc_non_zeroed(want, 64, backing)
	if err != nil || len(data) < want {
		if data != nil {
			runtime.mem_free_with_size(raw_data(data), len(data), backing)
		}
		return b.chunk
	}
	if b.chunk != nil {
		runtime.mem_free_with_size(raw_data(b.chunk), len(b.chunk), backing)
	}
	b.chunk, b.want = data, 0
	return b.chunk
}

@(private = "file")
carve_concat_slab :: proc "contextless" (slab: []u8, blocks: []tape.Record_Block) {
	w := len(blocks)
	slab_len := len(slab) &~ 63
	if w == 0 || slab_len < w * CONCAT_SCAN_SLAB_OVERHEAD {
		return
	}
	extra := slab_len - w * CONCAT_SCAN_SLAB_OVERHEAD
	each := (extra / w) &~ 63
	cursor := 0
	for &b, i in blocks {
		share := CONCAT_SCAN_SLAB_OVERHEAD + (extra if i == w - 1 else each)
		b.chunk = slab[cursor : cursor + share]
		b.borrowed = true
		cursor += share
		extra -= each
	}
}

@(private)
records_scan_parallel :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, cap: int, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> (int, bool) {
	if build.lines_scan_refused(&FORMATS[S], r.opts, demand) != nil {
		return 0, false
	}
	chunks: [tape.MAX_RECORD_CHUNKS]tape.Record_Chunk = ---
	nc, active, total, ok := concat_plan_window(r, cap, chunks[:], S)
	if !ok {
		return 0, false
	}
	batch_alloc := tape.record_block_batch(&r.block, caller)
	block_backing := r.block.backing
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, block_backing)
	backing := hook.locked_allocator(&locked)
	locked_scratch: hook.Locked_Allocator
	workers := min(r.opts.runner.threads, active - 1) + 1
	whole_fast := false
	when !LAX {
		whole_fast = r.opts.budget.memory == 0 && is_whole_root_demand(demand)
	}
	slab := prepare_concat_slab(&r.block, demand, whole_fast, workers, total, chunks[active - 1].hi - chunks[0].lo, block_backing)
	blocks: [tape.MAX_RECORD_CHUNKS]tape.Record_Block = ---
	for w in 0 ..< workers {
		blocks[w] = {bump = {last = -1}, backing = backing}
		blocks[w].outgrown.allocator = backing
	}
	carve_concat_slab(slab, blocks[:workers])

	Scan_Job :: struct {
		ctx:         Concat_Chunk_Ctx,
		demand:      ^tape.Demand,
		out:         []tape.Record,
		docs:        []tape.Document,
		read:        tape.Read_Options,
		chunks:      []tape.Record_Chunk,
		blocks:      []tape.Record_Block,
		batch_alloc: runtime.Allocator,
		scratch:     runtime.Allocator,
		whole_fast:  bool,
		_cursor_pad: [CONCAT_CACHE_LINE]u8,
		cursor:      uint,
		_tail_pad:   [CONCAT_CACHE_LINE - size_of(uint)]u8,
	}
	sj := Scan_Job{
		ctx         = {src = r.src, opts = r.opts, max_bytes = r.max_bytes},
		demand      = demand,
		out         = out,
		docs        = docs,
		read        = read,
		chunks      = chunks[:active],
		blocks      = blocks[:workers],
		batch_alloc = batch_alloc,
		scratch     = concat_locked_scratch(r, &locked, &locked_scratch),
		whole_fast  = whole_fast,
	}
	concat_fan_workers(r.opts.runner, workers, &sj, proc(j: ^Scan_Job, wid: int) {
		block := &j.blocks[wid]
		if j.whole_fast {
			when !LAX {
				opts := j.ctx.opts
				opts.runner = nil
				opts.scratch = j.scratch
				scratch := j.scratch if j.scratch.procedure != nil else block.backing
				blk_alloc := tape.record_block_allocator(block)
				records_scan_whole_chunks(
					j.ctx.src, opts, j.ctx.max_bytes, block, blk_alloc, j.batch_alloc, scratch,
					j.chunks, &j.cursor, j.out, j.docs, S,
				)
				return
			}
		}
		lr: Records = ---
		inited := false
		lent: []tape.Node
		for {
			k := int(intrinsics.atomic_add(&j.cursor, 1))
			if k >= len(j.chunks) {
				break
			}
			chunk := &j.chunks[k]
			if chunk.limit == 0 {
				chunk.end_pos = chunk.lo
				continue
			}
			saved_block := lr.block if inited else block^
			concat_prepare_local(&lr, j.ctx, chunk, S, j.scratch)
			lr.block = saved_block
			inited = true
			chunk.done = records_scan_one(&lr, j.demand, j.out[chunk.offset:][:chunk.limit], j.docs[chunk.offset:][:chunk.limit], S, LAX, j.read, block.backing, j.batch_alloc, true, &lent)
			chunk.end_pos, chunk.fatal = lr.pos, lr.err
		}
		if inited {
			block^ = lr.block
		}
	})

	// Pre-reserve `r.block.outgrown` for any overflow chunks outside `slab` so an OOM never frees live Document memory.
	need_chunks := 0
	for &b in blocks[:workers] {
		need_chunks += int(b.chunk != nil && !b.borrowed) + len(b.outgrown)
	}
	if need_chunks > 0 {
		want_chunks := len(r.block.outgrown) + need_chunks
		if err := reserve(&r.block.outgrown, want_chunks); err != nil {
			for &b in blocks[:workers] {
				if b.chunk != nil && !b.borrowed {
					runtime.mem_free_with_size(raw_data(b.chunk), len(b.chunk), block_backing)
				}
				for c in b.outgrown {
					runtime.mem_free_with_size(raw_data(c), len(c), block_backing)
				}
				delete(b.outgrown)
			}
			for i in 0 ..< min(total, len(docs)) {
				docs[i] = {}
			}
			r.err, r.at = err, .Done
			return 0, true
		}
		for &b in blocks[:workers] {
			if b.chunk != nil && !b.borrowed {
				append(&r.block.outgrown, b.chunk)
			}
			for c in b.outgrown {
				append(&r.block.outgrown, c)
			}
			r.block.spent = max(int) if b.used > max(int) - r.block.spent else r.block.spent + b.used
			r.block.spent = max(int) if b.spent > max(int) - r.block.spent else r.block.spent + b.spent
			delete(b.outgrown)
		}
		if len(slab) > r.block.spent {
			r.block.spent = len(slab)
		}
	}
	return concat_settle_chunks(r, chunks[:active], active == nc && chunks[nc - 1].hi >= u64(len(r.src)))
}
