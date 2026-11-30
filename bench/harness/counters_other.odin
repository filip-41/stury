#+build !darwin
#+build !linux
package bench_harness

Counters :: struct {
	instructions: u64,
	cycles:       u64,
}

counters_read :: proc "contextless" () -> (Counters, bool) {
	return {}, false
}
