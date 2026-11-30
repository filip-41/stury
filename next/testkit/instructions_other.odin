#+build !darwin
#+build !linux
package testkit

thread_instructions :: proc() -> (u64, bool) {
	return 0, false
}
