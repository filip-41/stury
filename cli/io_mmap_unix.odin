#+build darwin, linux, freebsd, openbsd, netbsd
package cli

import "core:c"
import "core:os"
import "core:sys/posix"

@(private)
map_readonly_file :: proc(f: ^os.File, size: int) -> (data: []u8, handle: rawptr, ok: bool) {
	if size <= 0 {
		return nil, nil, false
	}
	fd := posix.FD(os.fd(f))
	p := posix.mmap(nil, c.size_t(size), {.READ}, {.PRIVATE}, fd, 0)
	if p == nil || p == posix.MAP_FAILED {
		return nil, nil, false
	}
	_ = posix.posix_madvise(p, c.size_t(size), .SEQUENTIAL)
	return ([^]u8)(p)[:size], nil, true
}

@(private)
unmap_readonly_file :: proc(data: []u8, _: rawptr) {
	if len(data) == 0 {
		return
	}
	_ = posix.munmap(raw_data(data), c.size_t(len(data)))
}
