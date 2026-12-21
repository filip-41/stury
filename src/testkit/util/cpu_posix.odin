#+build darwin, linux
package util

import "core:sys/posix"

// The calling thread's CPU time in nanoseconds, unaffected by preemption from other threads.
thread_cpu_ns :: proc() -> (u64, bool) {
	ts: posix.timespec
	if posix.clock_gettime(.THREAD_CPUTIME_ID, &ts) != .OK { return 0, false }
	return u64(ts.tv_sec) * 1_000_000_000 + u64(ts.tv_nsec), true
}
