package bench_harness

import "core:sys/darwin"
import "core:sys/posix"

Counters :: struct {
	instructions: u64,
	cycles:       u64,
}

// `rusage_info_v4` of `<sys/resource.h>`: Odin's binding declares only v0.
@(private = "file")
Rusage_Info_V4 :: struct {
	uuid:          [16]u8,
	_:             [29]u64,
	instructions:  u64,
	cycles:        u64,
	_:             [5]u64,
}

// Reads the process's retired instructions and cycles, counted by the kernel for every thread.
counters_read :: proc "contextless" () -> (Counters, bool) {
	info: Rusage_Info_V4
	if darwin.proc_pid_rusage(posix.getpid(), .V4, &info) != 0 {
		return {}, false
	}
	return {instructions = info.instructions, cycles = info.cycles}, info.instructions != 0
}
