package cbor

import "base:intrinsics"
import "base:runtime"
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
CONCAT_SKIP_DEPTH :: 256
@(private = "file")
CONCAT_VALIDATE_CHUNKS_PER_WORKER :: 4
@(private = "file")
CONCAT_CACHE_LINE :: 128 when ODIN_ARCH == .arm64 else 64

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

@(private = "file")
is_cbor_container :: #force_inline proc "contextless" (b: u8, $S: Spec) -> bool {
	return (b >> 5 | 1) == 5 && (b & 31 <= 27 || (S == .Cbor && b & 31 == 31))
}

// Header-only single-item skipper for `.Concatenated` boundary synchronization and record counting.
// Returns `(end, true)` only when a complete top-level item starting at `pos` closes cleanly at depth 0.
@(private = "file")
skip_one_item :: proc "contextless" (src: []u8, pos: u64, $S: Spec) -> (u64, bool) #no_bounds_check {
	STRICT :: S != .Cbor
	n := u64(len(src))
	i, d, top := pos, u64(0), u64(0)
	stack: [CONCAT_SKIP_DEPTH]u64 = ---
	for {
		if i >= n {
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
				arg, hl, ok := read_head_wide(src, i, ai)
				if !ok || (STRICT && !shortest(ai, arg)) {
					return 0, false
				}
				i += hl
			}
		case .Bytes, .Text:
			arg, hl, ok := read_head(src, i, ai)
			if !ok || arg > n - i - hl || (STRICT && ai >= 24 && !shortest(ai, arg)) {
				return 0, false
			}
			i += hl + arg
		case .Array, .Map:
			arg, hl: u64
			if ai < 24 {
				arg, hl = u64(ai), 1
			} else {
				ok: bool
				arg, hl, ok = read_head_wide(src, i, ai)
				if !ok || (STRICT && !shortest(ai, arg)) {
					return 0, false
				}
			}
			pair := u64(b >> 5) & 1
			if arg > (n - i - hl) >> pair || d >= CONCAT_SKIP_DEPTH {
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
			if i + 2 > n || src[i + 1] < 32 {
				return 0, false
			}
			i += 2
		case .Float:
			wide := u64(1) << (ai - 24)
			if i + 1 + wide > n {
				return 0, false
			}
			i += 1 + wide
		case .Tag:
			tag, hl, ok := read_head(src, i, ai)
			if !ok || (STRICT && !shortest(ai, tag)) || i + hl >= n {
				return 0, false
			}
			i += hl
			if tag >= 2 && tag <= 5 {
				r := folded(src, i, tag, STRICT)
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
				if i >= n {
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
				arg, hl, ok := read_head(src, i, cai)
				if !ok || arg > n - i - hl {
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

@(private = "file")
warm_top_items :: proc "contextless" (src: []u8, from, stop: u64, $S: Spec) -> bool #no_bounds_check {
	warm_to := min(from + CONCAT_WARM_BYTES, stop)
	p := from
	for p < warm_to {
		next, ok := skip_one_item(src, p, S)
		if !ok {
			return false
		}
		p = next
	}
	return p > from
}

// Guesses a top-level item boundary in `src[cut:stop]`, preferring container-followed-by-container boundaries so nested
// containers inside map values are skipped before locking on.
@(private = "file")
guess_top_start :: proc "contextless" (src: []u8, cut, stop: u64, $S: Spec) -> u64 #no_bounds_check {
	end := min(cut + CONCAT_GUESS_BYTES, stop)
	fallback := u64(0)
	tries := 0
	for at := cut; at < end; at += 1 {
		if is_cbor_container(src[at], S) {
			p1, ok1 := skip_one_item(src, at, S)
			if ok1 {
				if p1 >= stop || is_cbor_container(src[p1], S) {
					if p1 >= min(at + CONCAT_WARM_BYTES, stop) || warm_top_items(src, p1, stop, S) {
						return at
					}
				} else if fallback == 0 {
					fallback = at
				}
			}
			tries += 1
			if tries == CONCAT_WARM_TRIES {
				break
			}
		}
	}
	if fallback != 0 && warm_top_items(src, fallback, stop, S) {
		return fallback
	}
	scalar_tries := min(u64(8), stop - cut) if stop > cut else u64(0)
	for t in 0 ..< scalar_tries {
		if warm_top_items(src, cut + t, stop, S) {
			return cut + t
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
		src:       []u8,
		pos:       u64,
		rem:       u64,
		nc:        int,
		opts:      Options,
		max_bytes: u64,
		alloc:     runtime.Allocator,
		chunks:    []Chunk,
	}
	job := Job{
		src       = r.src,
		pos       = pos,
		rem       = rem,
		nc        = nc,
		opts      = r.opts,
		max_bytes = r.max_bytes,
		alloc     = alloc,
		chunks    = chunks[:nc],
	}
	concat_fan_job(r.opts.runner, nc, &job, proc(raw: rawptr, k: int) {
		j := (^Job)(raw)
		cut := j.pos + j.rem * u64(k) / u64(j.nc)
		stop := j.pos + j.rem * u64(k + 1) / u64(j.nc) if k + 1 < j.nc else u64(len(j.src))
		c := &j.chunks[k]
		c^ = {}
		start := cut
		if k > 0 {
			start = guess_top_start(j.src, cut, stop, S)
			if start == 0 {
				c.astray = true
				return
			}
		}
		c.lo = start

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

		cur := start
		count := u64(0)
		for cur < stop {
			w.tolerated = false
			res := run(&w, cur, 0, 0, &regs, hook.no_hook)
			if intrinsics.expect(w.owned, false) {
				hook.levels_free(&w)
				w.stack, w.room, w.depth, w.owned = raw_data(stack[:]), WALK_LEVELS, base_depth, false
			}
			if intrinsics.expect(u8(res) != 0, false) {
				_, c.fatal, _ = hook.walk_error(res, &RULES)
				c.count, c.end_pos = count, cur
				return
			}
			hi := u64(res) >> 16
			if intrinsics.expect(j.max_bytes != 0 && hi - cur > j.max_bytes, false) {
				c.fatal = tape.Fault{at = cur, rules = &tape.RECORDS_RULES, kind = .Too_Wide, detail = 1}
				c.count, c.end_pos = count, cur
				return
			}
			cur = hi
			count += 1
		}
		c.count, c.end_pos = count, cur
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

@(private = "file")
Concat_Batch_Head :: struct {
	ctx:     Concat_Chunk_Ctx,
	pos:     u64,
	seen:    u64,
	attempt: int,
	out:     []tape.Record,
	read:    tape.Read_Options,
}

// Cuts and reconciles a bounded window of `.Concatenated` CBOR records in parallel, populating exact `[lo, hi)` and
// `count` per chunk for `build.records_find_chunks` / `build.records_scan_chunks`.
@(private = "file")
concat_cut_window_for :: #force_inline proc "contextless" ($S: Spec) -> proc(rawptr, u64, int, []tape.Record_Chunk) -> int {
	return proc(data: rawptr, _: u64, cap: int, chunks: []tape.Record_Chunk) -> int {
		d := (^Concat_Batch_Head)(data)
		src := d.ctx.src
		n := u64(len(src))
		pos := d.pos
		if pos >= n || cap <= 0 {
			return 0
		}
		rem := n - pos
		win_end := n
		if d.attempt == 0 {
			avg := u64(0)
			if d.seen >= 16 && pos > 0 {
				avg = max(pos / d.seen, 1)
			} else {
				p := pos
				samples := u64(0)
				for p < n && samples < 16 {
					next, ok := skip_one_item(src, p, S)
					if !ok {
						break
					}
					p = next
					samples += 1
				}
				if samples > 0 {
					avg = max((p - pos) / samples, 1)
				}
			}
			if avg > 0 && u64(cap) <= rem / avg {
				est := u64(cap) * avg
				pad := est / 8 if d.seen >= 64 else est / 3
				target := rem if est >= rem - pad else est + pad
				if target < rem - rem / 4 {
					win_end = pos + target
				}
			}
		}
		d.attempt += 1

		win_rem := win_end - pos
		want := min(tape.record_chunk_count(d.ctx.opts.runner, int(win_rem), cap), len(chunks))
		if want < 2 {
			return 0
		}
		Raw_Part :: struct {
			lo, hi: u64,
			count:  u64,
			ok:     bool,
		}
		parts: [tape.MAX_RECORD_CHUNKS]Raw_Part = ---
		Plan_Job :: struct {
			src:   []u8,
			pos:   u64,
			rem:   u64,
			want:  int,
			parts: []Raw_Part,
		}
		pj := Plan_Job{src = src, pos = pos, rem = win_rem, want = want, parts = parts[:want]}
		concat_fan_job(d.ctx.opts.runner, want, &pj, proc(raw: rawptr, k: int) {
			j := (^Plan_Job)(raw)
			cut := j.pos + j.rem * u64(k) / u64(j.want)
			stop := j.pos + j.rem * u64(k + 1) / u64(j.want) if k + 1 < j.want else j.pos + j.rem
			p := &j.parts[k]
			start := cut
			if k > 0 {
				start = guess_top_start(j.src, cut, stop, S)
				if start == 0 {
					p^ = {}
					return
				}
			}
			cur := start
			cnt := u64(0)
			for cur < stop {
				next, ok := skip_one_item(j.src, cur, S)
				if !ok {
					p^ = {lo = start, hi = cur, count = cnt, ok = false}
					return
				}
				cur = next
				cnt += 1
			}
			p^ = {lo = start, hi = cur, count = cnt, ok = true}
		})

		// Reconcile speculative chunk boundaries sequentially so every emitted chunk has exact `[lo, hi)` and `count`.
		nc := 0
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
					next, ok := skip_one_item(src, cur, S)
					if !ok {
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
		return nc
	}
}

@(private = "file")
concat_count_noop :: proc(_: rawptr, _: ^tape.Record_Chunk, _: int) {}

@(private)
can_parallel_concat :: #force_inline proc "contextless" (r: ^Records, cap: int) -> bool {
	return r.framing == .Concatenated && r.opts.runner != nil && r.opts.runner.threads > 0 && r.opts.pieces == nil && r.quarantine == nil && r.at != .Done && cap >= 64 && len(r.src) - int(r.pos) >= tape.PARALLEL_RECORDS_FROM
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

@(private)
records_find_parallel :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, cap: int, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> (int, bool) {
	Find_Data :: struct {
		using head: Concat_Batch_Head,
		path:       []tape.Step,
		answers:    []tape.Span_Answer,
	}
	run_worker :: proc(data: rawptr, w: ^build.Find_Worker) {
		d := (^Find_Data)(data)
		lr: Records = ---
		for {
			k, ok := build.find_worker_next(w)
			if !ok {
				break
			}
			chunk := &w.chunks[k]
			if chunk.limit == 0 {
				chunk.end_pos = chunk.lo
				continue
			}
			concat_prepare_local(&lr, d.ctx, chunk, S, w.scratch)
			chunk.done = records_find_one(&lr, d.path, d.out[chunk.offset:][:chunk.limit], d.answers[chunk.offset:][:chunk.limit], S, LAX, d.read, w.alloc)
			chunk.end_pos, chunk.fatal = lr.pos, lr.err
		}
	}
	fd := Find_Data{
		head = {
			ctx  = {src = r.src, opts = r.opts, max_bytes = r.max_bytes},
			pos  = r.pos,
			seen = r.index,
			out  = out,
			read = read,
		},
		path    = path,
		answers = answers,
	}
	return build.records_find_chunks(r, &FORMATS[S], path, 0, cap, caller, &fd, concat_cut_window_for(S), concat_count_noop, run_worker)
}

@(private)
records_scan_parallel :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, cap: int, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> (int, bool) {
	Scan_Data :: struct {
		using head: Concat_Batch_Head,
		demand:     ^tape.Demand,
		docs:       []tape.Document,
	}
	run_worker :: proc(data: rawptr, w: ^build.Scan_Worker, wid: int) {
		d := (^Scan_Data)(data)
		block := &w.blocks[wid]
		lr: Records = ---
		inited := false
		lent: []tape.Node
		whole_fast := false
		when !LAX {
			whole_fast = d.ctx.opts.budget.memory == 0 && is_whole_root_demand(d.demand)
		}
		for {
			k, ok := build.scan_worker_next(w)
			if !ok {
				break
			}
			chunk := &w.chunks[k]
			if chunk.limit == 0 {
				chunk.end_pos = chunk.lo
				continue
			}
			if whole_fast {
				concat_prepare_local(&lr, d.ctx, chunk, S, w.scratch)
				chunk.done = records_scan_whole_concat(&lr, block, d.out[chunk.offset:][:chunk.limit], d.docs[chunk.offset:][:chunk.limit], S, block.backing, w.batch_alloc, true)
			} else {
				saved_block := lr.block if inited else block^
				concat_prepare_local(&lr, d.ctx, chunk, S, w.scratch)
				lr.block = saved_block
				inited = true
				chunk.done = records_scan_one(&lr, d.demand, d.out[chunk.offset:][:chunk.limit], d.docs[chunk.offset:][:chunk.limit], S, LAX, d.read, block.backing, w.batch_alloc, true, &lent)
			}
			chunk.end_pos, chunk.fatal = lr.pos, lr.err
		}
		if inited {
			block^ = lr.block
		}
	}
	sd := Scan_Data{
		head = {
			ctx  = {src = r.src, opts = r.opts, max_bytes = r.max_bytes},
			pos  = r.pos,
			seen = r.index,
			out  = out,
			read = read,
		},
		demand = demand,
		docs   = docs,
	}
	return build.records_scan_chunks(r, &FORMATS[S], demand, docs, 0, cap, caller, &sd, concat_cut_window_for(S), concat_count_noop, run_worker)
}
