#+build !darwin
#+build !linux
#+build !freebsd
#+build !openbsd
#+build !netbsd
package msgpack_deep

import "stury:testkit"

// Reference testkit so the runner's -define:TEST_TIMEOUT_SECONDS is used on non-POSIX targets.
_ :: testkit.deadline
