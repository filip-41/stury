#+build linux
package cli

import "core:os"
import "core:sys/linux"

// Direct Linux syscalls for `os.File` descriptors opened by `core:os` so TSan's libc fd shadow
// table never tracks raw `core:os` fds across concurrent threads.

@(private)
unix_poll_in :: proc(f: ^os.File, ms: i32) -> (in_or_hup, any_or_err, eintr: bool) {
	pfd := [1]linux.Poll_Fd{{fd = linux.Fd(os.fd(f)), events = {.IN}}}
	n, perr := linux.poll(pfd[:], ms)
	if perr == .EINTR { return false, false, true }
	if perr != .NONE { return false, true, false }
	if n <= 0 { return false, false, false }
	return (.IN in pfd[0].revents || .HUP in pfd[0].revents), true, false
}

@(private = "file")
linux_stat_to_info :: proc "contextless" (st: linux.Stat) -> Unix_Stat_Info {
	return {
		dev     = u64(st.dev),
		ino     = u64(st.ino),
		rdev    = u64(st.rdev),
		nlink   = u64(st.nlink),
		is_fifo = linux.S_ISFIFO(st.mode),
		is_chr  = linux.S_ISCHR(st.mode),
	}
}

@(private)
unix_fstat_info :: proc(f: ^os.File) -> (Unix_Stat_Info, bool) {
	st: linux.Stat = ---
	if linux.fstat(linux.Fd(os.fd(f)), &st) != .NONE { return {}, false }
	return linux_stat_to_info(st), true
}

@(private)
unix_stat_info :: proc(cpath: cstring) -> (Unix_Stat_Info, bool) {
	st: linux.Stat = ---
	if linux.stat(cpath, &st) != .NONE { return {}, false }
	return linux_stat_to_info(st), true
}
