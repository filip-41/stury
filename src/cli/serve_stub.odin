#+build !darwin
#+build !linux
#+build !freebsd
#+build !openbsd
#+build !netbsd
#+build !windows
package cli

import "base:runtime"
import "core:fmt"
import "core:io"

@(private)
serve_platform_supported :: proc "contextless" () -> bool {
	return false
}

@(private)
serve_max_socket_path_len :: proc "contextless" () -> int {
	return 103
}

@(private)
run_serve :: proc(_: ^Options, _: io.Writer, stderr_w: io.Writer, _: runtime.Allocator) -> int {
	fmt.wprintln(stderr_w, "stury: error: serve is only supported on Unix (domain sockets) and Windows (named pipes)")
	return EXIT_USAGE
}
