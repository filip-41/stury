#+build linux
package cli

import "core:os"
import "core:strings"
import "core:sys/linux"

// Direct Linux syscalls for `os.File` descriptors opened by `core:os` so TSan's libc fd shadow
// table never tracks raw `core:os` fds across concurrent threads.

@(private)
fd_has_buffered_data :: proc(f: ^os.File) -> bool {
	if f == nil {
		return false
	}
	pfd := [1]linux.Poll_Fd{{fd = linux.Fd(os.fd(f)), events = {.IN}}}
	n, err := linux.poll(pfd[:], 0)
	return err == .NONE && n > 0 && (.IN in pfd[0].revents || .HUP in pfd[0].revents)
}

@(private)
follow_fd_ready :: proc(f: ^os.File, ms: i32) -> (ready, interrupted: bool) {
	pfd := [1]linux.Poll_Fd{{fd = linux.Fd(os.fd(f)), events = {.IN}}}
	n, err := linux.poll(pfd[:], ms)
	if err == .NONE && n > 0 {
		return true, false
	}
	if err == .EINTR {
		return false, true
	}
	if err != .NONE {
		return true, false
	}
	return false, false
}

@(private)
follow_fd_identity :: proc(f: ^os.File) -> Follow_File_Id {
	st: linux.Stat = ---
	if linux.fstat(linux.Fd(os.fd(f)), &st) == .NONE {
		return {dev = u64(st.dev), ino = u64(st.ino), valid = true}
	}
	return {}
}

@(private)
follow_is_named_fifo :: proc(path: string, f: ^os.File) -> bool {
	if f == nil || path == "/dev/stdin" || strings.has_prefix(path, "/dev/fd/") {
		return false
	}
	if strings.has_prefix(path, "/proc/") && strings.contains(path, "/fd/") {
		return false
	}
	st: linux.Stat = ---
	if linux.fstat(linux.Fd(os.fd(f)), &st) != .NONE {
		return false
	}
	return linux.S_ISFIFO(st.mode) && st.nlink > 0
}

@(private)
stdin_is_null_device :: proc(f: ^os.File) -> bool {
	if f == nil {
		return false
	}
	fst, nst: linux.Stat = ---, ---
	if linux.fstat(linux.Fd(os.fd(f)), &fst) != .NONE {
		return false
	}
	if !linux.S_ISCHR(fst.mode) {
		return false
	}
	if linux.stat("/dev/null", &nst) != .NONE {
		return false
	}
	return (fst.dev == nst.dev && fst.ino == nst.ino) || (linux.S_ISCHR(nst.mode) && fst.rdev == nst.rdev)
}
