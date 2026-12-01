#+build !darwin
#+build !linux
#+build !freebsd
#+build !openbsd
#+build !netbsd
#+build !windows
package cli

import "core:os"

@(private)
map_readonly_file :: proc(_: ^os.File, _: int) -> (data: []u8, handle: rawptr, ok: bool) {
	return nil, nil, false
}

@(private)
unmap_readonly_file :: proc(_: []u8, _: rawptr) {}
