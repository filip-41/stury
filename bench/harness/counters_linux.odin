package bench_harness

import "core:sys/linux"

Counters :: struct {
	instructions: u64,
	cycles:       u64,
}

@(private = "file")
perf_fds: [2]linux.Fd = {-2, -2}

// Reads user-space instructions and cycles of this thread through `perf_event_open`. The counters open on first
// use, and a machine that refuses them (`perf_event_paranoid`, a VM) reports none.
counters_read :: proc "contextless" () -> (Counters, bool) {
	if perf_fds[0] == -2 {
		ids := [2]linux.Perf_Hardware_Id{.INSTRUCTIONS, .CPU_CYCLES}
		for id, i in ids {
			attr := linux.Perf_Event_Attr {
				type  = .HARDWARE,
				size  = size_of(linux.Perf_Event_Attr),
				flags = {.Exclude_Kernel, .Exclude_HV},
			}
			attr.config.hw = id
			fd, err := linux.perf_event_open(&attr, 0, -1, -1, {.FD_CLOEXEC})
			perf_fds[i] = fd if err == nil else -1
		}
	}
	if perf_fds[0] < 0 || perf_fds[1] < 0 {
		return {}, false
	}
	vals: [2]u64
	for fd, i in perf_fds {
		n, err := linux.read(fd, ([^]u8)(&vals[i])[:size_of(u64)])
		if err != nil || n != size_of(u64) {
			return {}, false
		}
	}
	return {instructions = vals[0], cycles = vals[1]}, true
}
