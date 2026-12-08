// Threads kept between parallel calls, for the reads that take a `tape.Runner`.
package host

import "base:intrinsics"
import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"
import "stury:lib/core/tape"

@(private = "file")
CACHE_LINE :: 128 when ODIN_ARCH == .arm64 else 64

// Helper threads kept between calls, so a caller that makes many calls starts the threads once. Pass `&pool.runner`.
//
//	- Helpers spin briefly after a call, when the calls come close together, then sleep.
//	- The caller owns the pool. The first call starts the threads, so a pool that runs no call starts none, and
//	  `pool_destroy` joins them. The pool must not move between `pool_init` and `pool_destroy`; if another call
//	  arrives while one is already active (nested or concurrent), it falls back to running serially on the
//	  calling thread without touching pool state.
Pool :: struct {
	runner:       tape.Runner,
	helpers:      []Helper,
	live:         []^Helper,
	live_count:   int,
	// The current call, and how many helpers it was handed to.
	task:         proc(arg: rawptr),
	arg:          rawptr,
	handed:       int,
	// How many helpers each recent task gets (16-slot move-to-front LRU), and when the current call started.
	widths:       [16]Width,
	current:      ^Width,
	began:        time.Tick,
	// When the last call finished, and flags: whether the first non-empty call started helpers, whether this call is
	// the initial lazy-spawn call (skipped by `adapt_width`), whether idle helpers spin before they sleep (true on the
	// first call and when a call starts within `SPIN` of the previous end), whether dead helper slots have been
	// compacted out after lazy spawn settled, and single-flight active guard.
	ended:        time.Tick,
	spawned:      bool,
	spawning:     bool,
	compacted:    bool,
	spin:         bool,
	active:       bool,
	// Handed helpers that have not returned or been taken back, isolated on its own cache line from read-mostly fields.
	_pad_pending: [CACHE_LINE]u8,
	pending:      int,
	// How many helpers have been started or refused, isolated from `pending`.
	_pad_settled: [CACHE_LINE]u8,
	settled:      int,
}

when ODIN_TEST {
	@(private = "file")
	Test_Spawn_Hook :: struct {
		pool: uintptr,
		fn:   proc(procedure: thread.Thread_Proc) -> ^thread.Thread,
	}
	@(private = "file")
	test_spawn_mu: sync.Mutex
	@(private = "file")
	test_spawn_hooks: [16]Test_Spawn_Hook

	// Installs or clears (`fn == nil`) a per-pool thread-creation hook in tests to exercise `thread.create` failures.
	set_spawn_thread_for_test :: proc(pool: ^Pool, fn: proc(procedure: thread.Thread_Proc) -> ^thread.Thread) {
		if pool == nil {
			return
		}
		key := uintptr(pool)
		sync.mutex_guard(&test_spawn_mu)
		for &e in test_spawn_hooks {
			if e.pool == key {
				e = {} if fn == nil else {pool = key, fn = fn}
				return
			}
		}
		if fn != nil {
			for &e in test_spawn_hooks {
				if e.pool == 0 {
					e = {pool = key, fn = fn}
					return
				}
			}
		}
	}
}

// Per-thread ownership bitstack for nested/concurrent `start`..`finish` pairs on a busy pool: top 16 bits hold the
// nesting depth and low 48 bits hold per-level ownership (a call that loses the `pool.active` CAS records a 0 bit so
// its matching `finish` returns without touching `pool`).
@(private = "file")
OWN_BITS :: 48
@(private = "file", thread_local)
tl_own: u64

// A helper that has taken a task can lose its core to another process, and the caller then waits for it. On a loaded
// host that wait can exceed what the extra helpers save. Each task's width shrinks by a quarter when the wait is over
// a quarter of the call, and grows by one after `CALM` calm calls (reset on shrink).
@(private = "file")
Width :: struct {
	task:  proc(arg: rawptr),
	width: int,
	calm:  int,
}

// How long an idle helper spins before it sleeps: a sleeping thread takes longer to wake than a small call takes
// to run.
@(private = "file")
SPIN :: 200 * time.Microsecond

@(private = "file")
Helper :: struct #align(CACHE_LINE) {
	thread: ^thread.Thread,
	pool:   ^Pool,
	index:  int,
	ready:  sync.Futex,
}

#assert(size_of(Helper) >= CACHE_LINE)

// The states of a helper's `ready`: idle (spinning or about to park), handed the pool's task, running it, or sleeping
// in `futex_wait`. `finish` sets a helper it takes a task back from to `IDLE`.
@(private = "file")
IDLE :: 0
@(private = "file")
HANDED :: 1
@(private = "file")
TAKEN :: 2
@(private = "file")
SLEEPING :: 3

// Makes a pool of `workers - 1` helpers (for `workers <= 0`, one worker per core, counting the caller), whose threads
// the first call starts. A failed allocation returns its error and leaves a pool that runs calls on the caller alone.
//
//	- The caller starts two threads and each helper starts two more, so the caller does not wait for every start.
//	  A call may begin before every helper has started. A helper handed a call before it starts takes it when it
//	  starts.
//	- A helper the system refuses never runs: a call handed to it is taken back by `finish`.
//	- A pool with none still runs calls, on the caller alone.
pool_init :: proc(pool: ^Pool, workers := 0) -> runtime.Allocator_Error {
	if pool == nil {
		return .Invalid_Argument
	}
	pool^ = {runner = {data = pool, start = start, finish = finish}}
	// Single-threaded WASI has no OS threads or runtime.heap_allocator; run calls serially on the caller.
	when ODIN_OS == .WASI {
		return nil
	}
	w := workers > 0 ? workers : effective_core_count()
	n := max(w - 1, 0)
	// Reject counts whose byte size would overflow `int` inside `make` (also keeps `2*index + 4` in range).
	if n > max(int) / size_of(Helper) {
		return .Out_Of_Memory
	}
	pool.helpers = make([]Helper, n, runtime.heap_allocator()) or_return
	live, live_err := make([]^Helper, n, runtime.heap_allocator())
	if live_err != nil {
		delete(pool.helpers, runtime.heap_allocator())
		pool.helpers = nil
		return live_err
	}
	pool.live = live
	pool.live_count = n
	pool.runner.threads = n
	for &h, i in pool.helpers {
		h = {pool = pool, index = i}
		pool.live[i] = &h
	}
	return nil
}

// Counts `index` and its descendants in the binary spawn tree below `total`.
@(private = "file")
subtree_size :: proc(index, total: int) -> int {
	n := 1
	for j in min(2 * index + 2, total) ..< min(2 * index + 4, total) {
		n += subtree_size(j, total)
	}
	return n
}

// Starts the two children of helper `index` in the binary spawn tree (`index` -1 is the caller; waking uses a flat loop).
// If the system refuses a child, its subtree is marked settled without spawning its descendants.
@(private = "file")
spawn_children :: proc(pool: ^Pool, index: int) {
	when ODIN_OS == .WASI {
		return
	}
	// The pool allocates from the heap, never from the caller's arena.
	context.allocator = runtime.heap_allocator()
	for &h in pool.helpers[min(2 * index + 2, len(pool.helpers)):min(2 * index + 4, len(pool.helpers))] {
		when ODIN_TEST {
			key := uintptr(pool)
			sync.mutex_lock(&test_spawn_mu)
			fn: proc(procedure: thread.Thread_Proc) -> ^thread.Thread
			for e in test_spawn_hooks {
				if e.pool == key {
					fn = e.fn
					break
				}
			}
			sync.mutex_unlock(&test_spawn_mu)
			h.thread = fn(helper_main) if fn != nil else thread.create(helper_main)
		} else {
			h.thread = thread.create(helper_main)
		}
		if h.thread != nil {
			h.thread.data = &h
			thread.start(h.thread)
			intrinsics.atomic_add_explicit(&pool.settled, 1, .Release)
		} else {
			intrinsics.atomic_add_explicit(&pool.settled, subtree_size(h.index, len(pool.helpers)), .Release)
		}
	}
}

// Once every lazy spawn attempt has settled, compacts `pool.live` to the actually spawned helpers and shrinks
// `pool.runner.threads` and cached widths so refused slots are never handed work again.
@(private = "file")
compact_live_helpers :: #force_no_inline proc(pool: ^Pool) {
	if intrinsics.atomic_load_explicit(&pool.settled, .Acquire) < len(pool.helpers) {
		return
	}
	alive := 0
	for &h in pool.helpers {
		if h.thread != nil {
			pool.live[alive] = &h
			alive += 1
		}
	}
	if alive < pool.live_count {
		pool.live_count = alive
		intrinsics.atomic_store_explicit(&pool.runner.threads, alive, .Relaxed)
		for &w in pool.widths {
			if w.task != nil && w.width > alive {
				w.width = alive
			}
		}
	}
	pool.compacted = true
}

// Stops the helper threads and frees what `pool_init` allocated. Call it once, after the last call has returned. The
// pool is not usable afterwards.
pool_destroy :: proc(pool: ^Pool) {
	if pool == nil {
		return
	}
	assert(!intrinsics.atomic_load_explicit(&pool.active, .Acquire), "host.Pool destroyed while a call is active")
	// Until every start has been tried, a helper's `thread` does not show whether it runs.
	for pool.spawned && intrinsics.atomic_load_explicit(&pool.settled, .Acquire) < len(pool.helpers) {
		thread.yield()
	}
	pool.task = nil
	for &h in pool.helpers {
		if h.thread != nil {
			if intrinsics.atomic_exchange_explicit(&h.ready, HANDED, .Release) == SLEEPING {
				sync.futex_signal(&h.ready)
			}
		}
	}
	for &h in pool.helpers {
		if h.thread != nil {
			thread.destroy(h.thread)
		}
	}
	when ODIN_TEST {
		set_spawn_thread_for_test(pool, nil)
	}
	when ODIN_OS != .WASI {
		delete(pool.live, runtime.heap_allocator())
		delete(pool.helpers, runtime.heap_allocator())
	}
	pool^ = {}
}

// Hands the task to the first `n` helpers, none for a negative `n` or a nil task, waking only helpers that have
// transitioned to `SLEEPING` (skipping futex syscalls when helpers are still spinning). If another call is already
// active on `pool` (nested or concurrent), falls back serially on the calling thread without touching `pool`.
@(private = "file")
start :: proc(data: rawptr, n: int, task: proc(arg: rawptr), arg: rawptr) {
	pool := (^Pool)(data)
	own := tl_own
	depth := own >> OWN_BITS
	owned := false
	if depth < OWN_BITS {
		_, owned = intrinsics.atomic_compare_exchange_strong_explicit(&pool.active, false, true, .Acquire, .Relaxed)
		bit := u64(1) << depth
		if owned {
			own |= bit
		} else {
			own &~= bit
		}
	}
	own += u64(1) << OWN_BITS
	tl_own = own
	if !owned {
		return
	}
	if pool.spawned && !pool.compacted {
		compact_live_helpers(pool)
	}
	pool.began = time.tick_now()
	intrinsics.atomic_store_explicit(&pool.spin, pool.ended == {} || time.tick_diff(pool.ended, pool.began) < SPIN, .Relaxed)
	pool.task, pool.arg = task, arg
	// A helper that takes a nil task stops, which is how `pool_destroy` ends them.
	if task != nil {
		pool.current = width_of(pool, task)
		pool.handed = clamp(n, 0, pool.current.width)
	} else {
		pool.current = nil
		pool.handed = 0
	}
	pool.spawning = !pool.spawned && pool.handed > 0
	intrinsics.atomic_store_explicit(&pool.pending, pool.handed, .Relaxed)
	if pool.spawning {
		for h in pool.live[:pool.handed] {
			intrinsics.atomic_store_explicit(&h.ready, HANDED, .Release)
		}
		pool.spawned = true
		spawn_children(pool, -1)
	} else {
		for h in pool.live[:pool.handed] {
			if intrinsics.atomic_exchange_explicit(&h.ready, HANDED, .Release) == SLEEPING {
				sync.futex_signal(&h.ready)
			}
		}
	}
}

// Takes back every handed task whose helper has not started, because waiting for it to wake would cost more than the
// call, then waits for the rest and adapts the width to how long that took.
@(private = "file")
finish :: proc(data: rawptr) {
	FINISH_SPINS :: 1024
	own := tl_own
	depth := own >> OWN_BITS
	if depth == 0 {
		assert(false, "host.Pool finish without start")
		return
	}
	depth -= 1
	own -= u64(1) << OWN_BITS
	owned := false
	if depth < OWN_BITS {
		bit := u64(1) << depth
		owned = (own & bit) != 0
		own &~= bit
	}
	tl_own = own
	if !owned {
		return
	}
	pool := (^Pool)(data)
	pending := intrinsics.atomic_load_explicit(&pool.pending, .Acquire)
	if pending > 0 {
		for h in pool.live[:pool.handed] {
			if intrinsics.atomic_load_explicit(&h.ready, .Relaxed) == HANDED {
				if _, took := intrinsics.atomic_compare_exchange_strong_explicit(&h.ready, HANDED, IDLE, .Relaxed, .Relaxed); took {
					if intrinsics.atomic_sub_explicit(&pool.pending, 1, .Relaxed) == 1 {
						break
					}
				}
			}
		}
		pending = intrinsics.atomic_load_explicit(&pool.pending, .Acquire)
	}
	now: time.Tick
	wait: time.Duration
	if pending > 0 {
		waited := time.tick_now()
		for spins := 0; intrinsics.atomic_load_explicit(&pool.pending, .Relaxed) > 0; spins += 1 {
			if spins < FINISH_SPINS {
				intrinsics.cpu_relax()
			} else {
				thread.yield()
			}
		}
		_ = intrinsics.atomic_load_explicit(&pool.pending, .Acquire)
		now = time.tick_now()
		wait = time.tick_diff(waited, now)
	} else {
		now = time.tick_now()
	}
	if pool.spawned && !pool.compacted {
		compact_live_helpers(pool)
	}
	if pool.current != nil && !pool.spawning {
		adapt_width(pool, time.tick_diff(pool.began, now), wait)
	}
	pool.spawning = false
	pool.ended = now
	intrinsics.atomic_store_explicit(&pool.active, false, .Release)
}

// Shrinks the current task's width when the call spent too long in `wait` of its `span`, and grows it after `CALM`
// calm calls (reset on shrink).
@(private = "file")
adapt_width :: proc(pool: ^Pool, span, wait: time.Duration) {
	CALM :: 16
	WAIT_HIGH :: 4
	WAIT_LOW :: 8
	SHRINK :: 4
	// A call that handed fewer helpers than the width says nothing about the width. A width of 0 is not shrunk, since
	// below 0 the next call would hand out a negative count of helpers.
	w := &pool.current.width
	if pool.handed != w^ {
		return
	}
	if wait * WAIT_HIGH > span && w^ > 0 {
		w^ -= max(w^ / SHRINK, 1)
		pool.current.calm = 0
	} else if w^ < pool.live_count && wait * WAIT_LOW < span {
		pool.current.calm += 1
		if pool.current.calm >= CALM {
			w^ += 1
			pool.current.calm = 0
		}
	}
}

// The width record of `task` (promoted to the front on hit), or a new one, all live helpers wide, in place of the
// least recently used slot.
@(private = "file")
width_of :: proc(pool: ^Pool, task: proc(arg: rawptr)) -> ^Width {
	for i in 0 ..< len(pool.widths) {
		if pool.widths[i].task == task {
			if i > 0 {
				hit := pool.widths[i]
				copy(pool.widths[1:i + 1], pool.widths[:i])
				pool.widths[0] = hit
			}
			return &pool.widths[0]
		}
	}
	copy(pool.widths[1:], pool.widths[:len(pool.widths) - 1])
	pool.widths[0] = {task = task, width = pool.live_count}
	return &pool.widths[0]
}

@(private = "file")
helper_main :: proc(t: ^thread.Thread) {
	h := (^Helper)(t.data)
	pool := h.pool
	spawn_children(pool, h.index)
	for {
		if intrinsics.atomic_load_explicit(&h.ready, .Relaxed) == IDLE {
			park(&h.ready, intrinsics.atomic_load_explicit(&pool.spin, .Relaxed))
		}
		if _, took := intrinsics.atomic_compare_exchange_strong_explicit(&h.ready, HANDED, TAKEN, .Acquire, .Relaxed); !took {
			continue
		}
		if pool.task == nil {
			return
		}
		pool.task(pool.arg)
		free_all(context.temp_allocator)
		// Set to idle before the helper counts as done, so the next `start` cannot hand it a task that this store
		// overwrites. The `.Release` decrement below orders this store and task writes before `finish` returns.
		intrinsics.atomic_store_explicit(&h.ready, IDLE, .Relaxed)
		intrinsics.atomic_sub_explicit(&pool.pending, 1, .Release)
	}
}

// Waits for `ready` to leave `IDLE`: spins for `SPIN` first when `spin` is set, then transitions `IDLE -> SLEEPING`
// and sleeps in `futex_wait` until woken.
@(private = "file")
park :: proc(ready: ^sync.Futex, spin: bool) {
	if spin {
		for _ in 0 ..< 64 {
			if intrinsics.atomic_load_explicit(ready, .Relaxed) != IDLE {
				return
			}
			intrinsics.cpu_relax()
		}
		began := time.tick_now()
		for spins := 1; ; spins += 1 {
			if intrinsics.atomic_load_explicit(ready, .Relaxed) != IDLE {
				return
			}
			if spins & 63 == 0 && time.tick_since(began) > SPIN {
				break
			}
			intrinsics.cpu_relax()
		}
	}
	if _, ok := intrinsics.atomic_compare_exchange_strong_explicit(ready, IDLE, SLEEPING, .Relaxed, .Relaxed); ok {
		for intrinsics.atomic_load_explicit(ready, .Relaxed) == SLEEPING {
			sync.futex_wait(ready, SLEEPING)
		}
	}
}
