package build

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "stury:lib/core/tape"

// Generic parallel worker cursor, arena retention, and thread fan-out helpers shared across `build`, formats, and codecs.

@(private = "file")
CACHE_LINE :: tape.CACHE_LINE

// Cache-line-isolated atomic claim cursor embedded in parallel worker states.
Worker_Cursor :: struct {
	_cursor_pad: [CACHE_LINE]u8,
	cursor:      uint,
	_tail_pad:   [CACHE_LINE - size_of(uint)]u8,
}

// Atomically claims the next index below `limit` from `c`, returning `ok = false` once exhausted.
@(require_results)
worker_cursor_next :: #force_inline proc "contextless" (c: ^Worker_Cursor, limit: int) -> (int, bool) {
	k := int(intrinsics.atomic_add(&c.cursor, 1))
	return k, k < limit
}

@(private = "file")
WORKER_ARENA_BLOCK_SIZE :: 256 * 1024
@(private = "file")
WORKER_ARENA_OUT_BAND :: 64 * 1024
@(private = "file")
WORKER_ARENA_MAX_RETAIN :: 4
@(private = "file")
WORKER_BUF_RETAIN_CAP :: 4 << 20

// Clears `buf` while releasing buffers that grew beyond `cap_bytes` back to their allocator.
reset_buf_capped :: #force_inline proc(buf: ^[dynamic]$T, cap_bytes := WORKER_BUF_RETAIN_CAP) {
	if cap(buf^) * size_of(T) > cap_bytes {
		a := buf.allocator
		delete(buf^)
		buf^ = {}
		buf.allocator = a
	} else {
		clear(buf)
	}
}

worker_arena_init :: #force_inline proc(a: ^mem.Dynamic_Arena, backing: runtime.Allocator) {
	mem.dynamic_arena_init(a, backing, backing, WORKER_ARENA_BLOCK_SIZE, WORKER_ARENA_OUT_BAND, 16)
}

// Resets `a` between tasks while retaining up to `WORKER_ARENA_MAX_RETAIN` warm blocks per worker.
worker_arena_reset :: proc(a: ^mem.Dynamic_Arena) {
	mem.dynamic_arena_reset(a)
	for len(a.unused_blocks) > WORKER_ARENA_MAX_RETAIN {
		blk := pop(&a.unused_blocks)
		free(blk, a.block_allocator)
	}
}

// Runs `worker(job, wid)` once per participating thread (up to `max_workers`, each receiving a unique `wid` in
// `0 ..< max_workers`). Specializing on `$worker` gives `host.Pool` a distinct trampoline address per workload.
fan_workers :: #force_inline proc(runner: ^tape.Runner, max_workers: int, job: ^$J, $worker: proc(j: ^J, wid: int)) {
	threads, ok := tape.runner_ready(runner)
	if max_workers <= 1 || !ok {
		worker(job, 0)
		return
	}
	Wrap :: struct {
		job:   ^J,
		limit: int,
		claim: Worker_Cursor,
	}
	run :: proc(arg: rawptr) {
		w := (^Wrap)(arg)
		if wid, ok := worker_cursor_next(&w.claim, w.limit); ok {
			worker(w.job, wid)
		}
	}
	w := Wrap{job = job, limit = max_workers}
	runner.start(runner.data, min(threads, max_workers - 1), run, &w)
	run(&w)
	runner.finish(runner.data)
}
