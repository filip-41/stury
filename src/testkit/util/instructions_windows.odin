package util

import win32 "core:sys/windows"

foreign import kernel32 "system:Kernel32.lib"

@(private = "file", default_calling_convention = "system")
foreign kernel32 {
	QueryThreadCycleTime :: proc(ThreadHandle: win32.HANDLE, CycleTime: ^u64) -> win32.BOOL ---
}

// Retired instruction counters are not queried on Windows.
thread_instructions :: proc() -> (u64, bool) {
	return 0, false
}

// Returns invariant-TSC cycles via `QueryThreadCycleTime` (not nanoseconds), unaffected by sibling test threads.
// Name is preserved for cross-platform callers that only compute relative scaling ratios.
thread_cpu_ns :: proc() -> (u64, bool) {
	cycles: u64
	if !QueryThreadCycleTime(win32.GetCurrentThread(), &cycles) { return 0, false }
	return cycles, cycles != 0
}
