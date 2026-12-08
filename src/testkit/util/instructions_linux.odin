package util

import "core:sys/linux"

@(private = "file", thread_local)
counter: struct {
	fd:     linux.Fd,
	opened: bool,
}

// The calling thread's retired user instructions so far, which another thread's work does not move, or false where the
// machine counts none (`perf_event_paranoid`, a VM). The thread's counter opens on its first call.
thread_instructions :: proc() -> (u64, bool) {
	if !counter.opened {
		attr := linux.Perf_Event_Attr{type = .HARDWARE, size = size_of(linux.Perf_Event_Attr), flags = {.Exclude_Kernel, .Exclude_HV}}
		attr.config.hw = .INSTRUCTIONS
		fd, err := linux.perf_event_open(&attr, 0, -1, -1, {.FD_CLOEXEC})
		counter = {fd if err == nil else -1, true}
	}
	if counter.fd < 0 { return 0, false }
	n: u64
	read, err := linux.read(counter.fd, ([^]u8)(&n)[:size_of(n)])
	return n, err == nil && read == size_of(n)
}

// The calling thread's CPU time in nanoseconds, unaffected by preemption from other threads.
thread_cpu_ns :: proc() -> (u64, bool) {
	ts, err := linux.clock_gettime(.THREAD_CPUTIME_ID)
	if err != .NONE { return 0, false }
	return u64(ts.time_sec) * 1_000_000_000 + u64(ts.time_nsec), true
}
