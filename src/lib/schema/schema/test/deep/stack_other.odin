#+build !darwin
#+build !linux
#+build !freebsd
#+build !openbsd
#+build !netbsd
package schema_deep

import "core:testing"
import "stury:testkit/util"

// Deep-stack tests require POSIX pthread stack sizing; keep a placeholder test so
// `odin test` and `-define:TEST_TIMEOUT_SECONDS` succeed on non-POSIX targets.
@(test)
deep_stack_requires_posix :: proc(t: ^testing.T) {
	util.deadline(t)
}
