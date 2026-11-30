#+build !darwin
#+build !linux
package util

thread_instructions :: proc() -> (u64, bool) {
	return 0, false
}
