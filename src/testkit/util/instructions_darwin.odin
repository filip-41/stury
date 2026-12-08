package util

import "core:sys/posix"

foreign import system "system:System"

@(private = "file", default_calling_convention = "c")
foreign system {
	// `THSC_CPI` (1) fills the calling thread's retired instructions and cycles.
	thread_selfcounts :: proc(kind: i32, buf: rawptr, size: uint) -> i32 ---
}

// The calling thread's retired instructions so far, which another thread's work does not move, or false where the
// machine counts none.
thread_instructions :: proc() -> (u64, bool) {
	counts: [2]u64
	if thread_selfcounts(1, &counts, size_of(counts)) != 0 { return 0, false }
	return counts[0], counts[0] != 0
}

// The calling thread's CPU time in nanoseconds, unaffected by preemption from other threads.
thread_cpu_ns :: proc() -> (u64, bool) {
	ts: posix.timespec
	if posix.clock_gettime(.THREAD_CPUTIME_ID, &ts) != .OK { return 0, false }
	return u64(ts.tv_sec) * 1_000_000_000 + u64(ts.tv_nsec), true
}
