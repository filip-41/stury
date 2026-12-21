#+build darwin, linux, freebsd, openbsd, netbsd
package util

import "core:c"
import "core:mem"
import "core:sys/posix"

// Reserves `readable_bytes + guard_bytes` (rounding `readable_bytes` up to `mem.PAGE_SIZE`) of read/write anonymous
// memory via libc `mmap` and revokes access on the trailing `guard_bytes` page(s) so overruns fault without bypassing
// sanitizer interposition.
map_guarded :: proc(readable_bytes, guard_bytes: uint) -> (buf: []u8, total_bytes: uint, ok: bool) {
	if readable_bytes == 0 {
		return nil, 0, false
	}
	page := uint(mem.PAGE_SIZE)
	rounded := (readable_bytes + page - 1) & ~(page - 1)
	if rounded < readable_bytes || rounded + guard_bytes < rounded {
		return nil, 0, false
	}
	total := rounded + guard_bytes
	addr := posix.mmap(nil, c.size_t(total), {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS})
	if addr == nil || addr == posix.MAP_FAILED {
		return nil, 0, false
	}
	if guard_bytes > 0 {
		if posix.mprotect(rawptr(uintptr(addr) + uintptr(rounded)), c.size_t(guard_bytes), {}) != .OK {
			_ = posix.munmap(addr, c.size_t(total))
			return nil, 0, false
		}
	}
	return ([^]u8)(addr)[:rounded], total, true
}

// Releases a mapping previously returned by `map_guarded`.
unmap_guarded :: proc(base: rawptr, total_bytes: uint) {
	if base != nil && total_bytes > 0 {
		_ = posix.munmap(base, c.size_t(total_bytes))
	}
}
