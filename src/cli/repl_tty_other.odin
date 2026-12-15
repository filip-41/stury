#+build !darwin
#+build !linux
#+build !freebsd
#+build !openbsd
#+build !netbsd
package cli

import "core:io"
import "core:os"

@(private, optimization_mode = "favor_size")
repl_read_line_tty :: proc(
	_: ^os.File,
	_: io.Writer,
	_: string,
	_: []string,
	_: ^[dynamic]u8,
) -> (line: string, st: Repl_Read_Status, used_tty: bool) {
	return "", .Ok, false
}
