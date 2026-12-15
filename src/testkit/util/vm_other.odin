#+build !darwin
#+build !linux
#+build !freebsd
#+build !openbsd
#+build !netbsd
package util

import "core:mem/virtual"

// Non-POSIX fallback for `map_guarded`: reserves `readable_bytes + guard_bytes` and commits only `readable_bytes`.
map_guarded :: proc(readable_bytes, guard_bytes: uint) -> (buf: []u8, total_bytes: uint, ok: bool) {
	if readable_bytes == 0 {
		return nil, 0, false
	}
	total := readable_bytes + guard_bytes
	region, err := virtual.reserve(total)
	if err != nil {
		return nil, 0, false
	}
	if virtual.commit(raw_data(region), readable_bytes) != nil {
		virtual.release(raw_data(region), total)
		return nil, 0, false
	}
	return region[:readable_bytes], total, true
}

// Releases a mapping previously returned by `map_guarded`.
unmap_guarded :: proc(base: rawptr, total_bytes: uint) {
	if base != nil && total_bytes > 0 {
		virtual.release(base, total_bytes)
	}
}
