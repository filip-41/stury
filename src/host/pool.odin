// Threads kept between parallel calls, for the reads that take a `tape.Runner`.
package host

import "base:intrinsics"
import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"
import "stury:lib/core/tape"

@(private = "file")
CACHE_LINE :: tape.CACHE_LINE

// Helper threads kept between calls, so a caller that makes many calls starts the threads once. Pass `&pool.runner`.
//
//	- Helpers spin briefly after a call, when the calls come close together, then sleep.
//	- The caller owns the pool and runs one call at a time. The first parallel call starts the threads, so a pool that
//	  runs no call starts none, and `pool_destroy` joins them. The pool must not move between `pool_init` and
//	  `pool_destroy`.
Pool :: struct {
	runner:       tape.Runner,
	helpers:      []Helper,
	// The current call, and how many helpers it was handed to.
	task:         proc(arg: rawptr),
	arg:          rawptr,
	handed:       int,
	// When the last call finished, whether the first non-empty call started helpers, whether idle helpers spin before
	// they sleep (true on the first call and when a call starts within `SPIN` of the previous end), and single-flight
	// active guard.
	ended:        time.Tick,
	spawned:      bool,
	spin:         bool,
	active:       bool,
	// Handed helpers that have not returned or been taken back, isolated on its own cache line from read-mostly fields.
	_pad_pending: [CACHE_LINE]u8,
	pending:      sync.Futex,
	lock:         sync.Mutex,
}

// How long an idle helper spins before it sleeps: a sleeping thread takes longer to wake than a small call takes
// to run.
@(private = "file")
SPIN :: 200 * time.Microsecond

@(private = "file")
Helper :: struct #align(CACHE_LINE) {
	thread: ^thread.Thread,
	pool:   ^Pool,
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
// the first parallel call starts. A failed allocation returns its error and leaves a pool that runs calls on the
// caller alone. A pool with no helpers still runs calls, on the caller alone.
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
	// Reject counts whose byte size would overflow `int` inside `make`.
	if n > max(int) / size_of(Helper) {
		return .Out_Of_Memory
	}
	pool.helpers = make([]Helper, n, runtime.heap_allocator()) or_return
	pool.runner.threads = n
	for &h in pool.helpers {
		h = {pool = pool}
	}
	return nil
}

// Starts the helper threads on the first parallel call. If `thread.create` fails partway through, shrinks
// `pool.runner.threads` to the helpers that were created so dead slots are never handed work.
@(private = "file")
spawn_helpers :: proc(pool: ^Pool, n: int) {
	when ODIN_OS == .WASI {
		return
	}
	// The pool allocates from the heap, never from the caller's arena.
	context.allocator = runtime.heap_allocator()
	alive := 0
	for &h in pool.helpers {
		h.thread = thread.create(helper_main)
		if h.thread == nil {
			break
		}
		h.thread.data = &h
		alive += 1
	}
	pool.spawned = true
	if alive < len(pool.helpers) {
		pool.runner.threads = alive
	}
	pool.handed = clamp(n, 0, alive)
	intrinsics.atomic_store_explicit(&pool.pending, sync.Futex(pool.handed), .Relaxed)
	for &h in pool.helpers[:pool.handed] {
		intrinsics.atomic_store_explicit(&h.ready, HANDED, .Release)
	}
	for &h in pool.helpers[:alive] {
		thread.start(h.thread)
	}
}

// Stops the helper threads and frees what `pool_init` allocated. Call it once, after the last call has returned. The
// pool is not usable afterwards.
pool_destroy :: proc(pool: ^Pool) {
	if pool == nil {
		return
	}
	assert(!intrinsics.atomic_load_explicit(&pool.active, .Relaxed), "host.Pool destroyed while a call is active")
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
	when ODIN_OS != .WASI {
		delete(pool.helpers, runtime.heap_allocator())
	}
	pool^ = {}
}

// Hands the task to the first `n` helpers, none for a non-positive `n` or a nil task, waking only helpers that have
// transitioned to `SLEEPING` (skipping futex syscalls when helpers are still spinning).
@(private = "file")
start :: proc(data: rawptr, n: int, task: proc(arg: rawptr), arg: rawptr) {
	pool := (^Pool)(data)
	sync.mutex_lock(&pool.lock)
	assert(!intrinsics.atomic_exchange_explicit(&pool.active, true, .Acquire), "host.Pool concurrent or nested call")
	intrinsics.atomic_store_explicit(&pool.spin, pool.ended == {} || time.tick_since(pool.ended) < SPIN, .Relaxed)
	pool.task, pool.arg = task, arg
	// A helper that takes a nil task stops, which is how `pool_destroy` ends them.
	if task == nil || n <= 0 || len(pool.helpers) == 0 {
		pool.handed = 0
		intrinsics.atomic_store_explicit(&pool.pending, 0, .Relaxed)
		return
	}
	if !pool.spawned {
		spawn_helpers(pool, n)
		return
	}
	pool.handed = clamp(n, 0, pool.runner.threads)
	intrinsics.atomic_store_explicit(&pool.pending, sync.Futex(pool.handed), .Relaxed)
	for &h in pool.helpers[:pool.handed] {
		if intrinsics.atomic_exchange_explicit(&h.ready, HANDED, .Release) == SLEEPING {
			sync.futex_signal(&h.ready)
		}
	}
}

// Takes back every handed task whose helper has not started, because waiting for it to wake would cost more than the
// call, then waits for the rest.
@(private = "file")
finish :: proc(data: rawptr) {
	FINISH_SPINS :: 1024
	pool := (^Pool)(data)
	assert(intrinsics.atomic_load_explicit(&pool.active, .Relaxed), "host.Pool finish without start")
	pending := intrinsics.atomic_load_explicit(&pool.pending, .Acquire)
	if pending > 0 {
		for &h in pool.helpers[:pool.handed] {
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
	if pending > 0 {
		for spins := 0; ; spins += 1 {
			cur := intrinsics.atomic_load_explicit(&pool.pending, .Acquire)
			if cur == 0 {
				break
			}
			if spins < FINISH_SPINS {
				intrinsics.cpu_relax()
			} else {
				sync.futex_wait(&pool.pending, u32(cur))
			}
		}
	}
	pool.ended = time.tick_now()
	assert(intrinsics.atomic_exchange_explicit(&pool.active, false, .Release), "host.Pool finish without start")
	sync.mutex_unlock(&pool.lock)
}

@(private = "file")
helper_main :: proc(t: ^thread.Thread) {
	h := (^Helper)(t.data)
	pool := h.pool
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
		if intrinsics.atomic_sub_explicit(&pool.pending, 1, .Release) == 1 {
			sync.futex_signal(&pool.pending)
		}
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
