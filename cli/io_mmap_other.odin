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

@(private)
sync_parent_dir :: proc(_: string, _: runtime.Allocator) {}

format_os_error :: proc(err: os.Error) -> string {
	if ge, is_ge := err.(os.General_Error); is_ge {
		#partial switch ge {
		case .Broken_Pipe:  return "Broken pipe"
		case .Invalid_File: return "Bad file descriptor"
		}
	}
	return os.error_string(err)
}
