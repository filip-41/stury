package mock_tape

import "core:thread"
import "stury:lib/core/tape"

// Self-contained threaded `tape.Runner` (`core:thread`, zero `stury:host` or format imports)
// shared by Layer 2–4 parallel test suites.

MAX_MOCK_WORKERS :: 18

Mock_Runner :: struct {
	threads:  [MAX_MOCK_WORKERS]^thread.Thread,
	active:   int,
	starts:   int,
	finishes: int,
	task:     proc(arg: rawptr),
	arg:      rawptr,
}

@(private = "file")
mock_runner_entry :: proc(th: ^thread.Thread) {
	r := (^Mock_Runner)(th.data)
	r.task(r.arg)
}

@(private = "file")
mock_runner_start :: proc(data: rawptr, n: int, task: proc(arg: rawptr), arg: rawptr) {
	r := (^Mock_Runner)(data)
	r.starts += 1
	r.task = task
	r.arg = arg
	k := min(n, MAX_MOCK_WORKERS)
	r.active = k
	for i in 0 ..< k {
		th := thread.create(mock_runner_entry)
		th.data = r
		r.threads[i] = th
		thread.start(th)
	}
}

@(private = "file")
mock_runner_finish :: proc(data: rawptr) {
	r := (^Mock_Runner)(data)
	for i in 0 ..< r.active {
		thread.join(r.threads[i])
		thread.destroy(r.threads[i])
		r.threads[i] = nil
	}
	r.active = 0
	r.finishes += 1
}

mock_runner_init :: proc(mr: ^Mock_Runner, threads: int) -> tape.Runner {
	mr^ = {}
	return {
		data    = mr,
		threads = threads,
		start   = mock_runner_start,
		finish  = mock_runner_finish,
	}
}
