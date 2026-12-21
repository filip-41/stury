#+build !darwin
#+build !linux
#+build !freebsd
#+build !openbsd
#+build !netbsd
package sq_deep

import "core:testing"
import "stury:testkit"

@(test)
deep_stack_requires_posix :: proc(t: ^testing.T) {
	testkit.deadline(t)
}
