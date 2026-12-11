#+build !darwin
#+build !linux
#+build !windows
package util

thread_instructions :: proc() -> (u64, bool) {
	return 0, false
}

thread_cpu_ns :: proc() -> (u64, bool) {
	return 0, false
}
