#+build !darwin
#+build !linux
#+build !freebsd
#+build !openbsd
#+build !netbsd
package jsonpath_deep

import "core:testing"
import "stury:testkit"

// Deep-stack tests require POSIX pthread stack sizing; keep a placeholder test so
// `odin test` and `-define:TEST_TIMEOUT_SECONDS` succeed on non-POSIX targets.
@(test)
deep_stack_requires_posix :: proc(t: ^testing.T) {
	testkit.deadline(t)
}
