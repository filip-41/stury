#+build darwin, linux, freebsd, openbsd, netbsd
package testkit

import "base:runtime"
import "core:mem"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Stack_Job :: struct {
	ctx:  runtime.Context,
	run:  Stack_Read,
	read: int,
	text: []u8,
	ok:   bool,
}

@(private = "file")
stack_job :: proc "c" (arg: rawptr) -> rawptr {
	job := (^Stack_Job)(arg)
	context = job.ctx
	job.ok = job.run(job.read, job.text)
	return nil
}

// Runs `run(read, text)` for each `read` below `reads`, each on a thread of `stack` bytes, and expects it to give true.
// A `stack` below the system's least thread stack (128 KiB on Linux arm64) is raised to it, rounded up to a page
// boundary, and a sanitizer's build adds `SANITIZER_STACK`. `what` names the text in a failure.
expect_reads_on_thread :: proc(t: ^testing.T, stack: uint, reads: int, text: []u8, what: string, run: Stack_Read, loc := #caller_location) {
	page := uint(mem.PAGE_SIZE)
	size := stack
	if least := posix.sysconf(._THREAD_STACK_MIN); least > 0 {
		size = max(size, uint(least))
	}
	size += SANITIZER_STACK
	size = (size + page - 1) & ~(page - 1)
	attr: posix.pthread_attr_t
	if !testing.expect_value(t, posix.pthread_attr_init(&attr), posix.Errno.NONE, loc = loc) {
		return
	}
	defer posix.pthread_attr_destroy(&attr)
	if !testing.expect_value(t, posix.pthread_attr_setstacksize(&attr, size), posix.Errno.NONE, loc = loc) {
		return
	}
	for read in 0 ..< reads {
		job := Stack_Job{context, run, read, text, false}
		thread: posix.pthread_t
		if testing.expect_value(t, posix.pthread_create(&thread, &attr, stack_job, &job), posix.Errno.NONE, loc = loc) {
			posix.pthread_join(thread, nil)
			testing.expectf(t, job.ok, "read %d %s stack %d", read, what, size, loc = loc)
		}
	}
}
