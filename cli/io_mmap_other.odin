#+build !darwin
#+build !linux
#+build !freebsd
#+build !openbsd
#+build !netbsd
#+build !windows
package cli

import "base:runtime"
import "core:os"

@(private)
map_readonly_file :: proc(_: ^os.File, _: int) -> (data: []u8, handle: rawptr, ok: bool) {
	return nil, nil, false
}

@(private)
unmap_readonly_file :: proc(_: []u8, _: rawptr) {}

@(private)
open_input_path :: proc(path: string, _: runtime.Allocator) -> (^os.File, os.Error) {
	return os.open(path)
}

@(private)
write_stdout_direct :: proc(_: []u8) -> (bool, os.Error) {
	return false, nil
}

format_os_error :: proc(err: os.Error) -> string {
	return os.error_string(err)
}
