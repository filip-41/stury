package testkit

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
