#+build darwin, linux, freebsd, openbsd, netbsd
package cli

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"

@(private)
Stop_Sig_State :: struct {
	prev_int:  posix.sigaction_t,
	prev_term: posix.sigaction_t,
	prev_pipe: posix.sigaction_t,
	has_int:   bool,
	has_term:  bool,
	has_pipe:  bool,
}

@(private)
Unix_Stat_Info :: struct {
	dev, ino, rdev, nlink: u64,
	is_fifo, is_chr:       bool,
}

@(private = "file", optimization_mode = "favor_size")
follow_sig_handler :: proc "c" (sig: posix.Signal) {
	sync.atomic_store(&follow_stop_flag, i32(sig))
}

@(private, optimization_mode = "favor_size")
posix_install_stop_signals :: proc(handler: proc "c" (posix.Signal), ignore_sigpipe := false) -> (st: Stop_Sig_State) {
	// Omit SA_RESTART so blocking poll/accept/open/read wakes immediately with EINTR on SIGINT/SIGTERM.
	act := posix.sigaction_t{sa_handler = handler}
	if posix.sigaction(.SIGINT, &act, &st.prev_int) == .OK { st.has_int = true }
	if posix.sigaction(.SIGTERM, &act, &st.prev_term) == .OK { st.has_term = true }
	if ignore_sigpipe {
		ign := posix.sigaction_t{sa_handler = transmute(proc "c" (posix.Signal))uintptr(1)}
		if posix.sigaction(.SIGPIPE, &ign, &st.prev_pipe) == .OK { st.has_pipe = true }
	}
	return st
}

@(private, optimization_mode = "favor_size")
posix_restore_stop_signals :: proc(st: ^Stop_Sig_State) {
	if st == nil { return }
	if st.has_int  { _ = posix.sigaction(.SIGINT, &st.prev_int, nil); st.has_int = false }
	if st.has_term { _ = posix.sigaction(.SIGTERM, &st.prev_term, nil); st.has_term = false }
	if st.has_pipe { _ = posix.sigaction(.SIGPIPE, &st.prev_pipe, nil); st.has_pipe = false }
}

@(private, optimization_mode = "favor_size")
follow_install_stop_signals :: proc() -> Stop_Sig_State {
	return posix_install_stop_signals(follow_sig_handler)
}

@(private, optimization_mode = "favor_size")
follow_restore_stop_signals :: proc(st: ^Stop_Sig_State) {
	posix_restore_stop_signals(st)
}

@(private, optimization_mode = "favor_size")
follow_sleep_poll :: proc(ms: i32) {
	_ = posix.poll(nil, 0, ms)
}

when ODIN_OS != .Linux {
	@(private)
	unix_poll_in :: proc(f: ^os.File, ms: i32) -> (in_or_hup, any_or_err, eintr: bool) {
		pfd := posix.pollfd{fd = posix.FD(os.fd(f)), events = {.IN}}
		n := posix.poll(&pfd, 1, ms)
		if n > 0 { return (.IN in pfd.revents || .HUP in pfd.revents), true, false }
		if n < 0 {
			if posix.errno() == .EINTR { return false, false, true }
			return false, true, false
		}
		return false, false, false
	}

	@(private = "file")
	posix_stat_to_info :: proc "contextless" (st: posix.stat_t) -> Unix_Stat_Info {
		return {
			dev     = u64(st.st_dev),
			ino     = u64(st.st_ino),
			rdev    = u64(st.st_rdev),
			nlink   = u64(st.st_nlink),
			is_fifo = posix.S_ISFIFO(st.st_mode),
			is_chr  = posix.S_ISCHR(st.st_mode),
		}
	}

	@(private)
	unix_fstat_info :: proc(f: ^os.File) -> (Unix_Stat_Info, bool) {
		st: posix.stat_t
		if posix.fstat(posix.FD(os.fd(f)), &st) != .OK { return {}, false }
		return posix_stat_to_info(st), true
	}

	@(private)
	unix_stat_info :: proc(cpath: cstring) -> (Unix_Stat_Info, bool) {
		st: posix.stat_t
		if posix.stat(cpath, &st) != .OK { return {}, false }
		return posix_stat_to_info(st), true
	}
}

@(private)
fd_has_buffered_data :: proc(f: ^os.File) -> bool {
	if f == nil { return false }
	in_or_hup, _, _ := unix_poll_in(f, 0)
	return in_or_hup
}

@(private)
follow_fd_ready :: proc(f: ^os.File, ms: i32) -> (ready, interrupted: bool) {
	if f == nil { return false, false }
	_, any_or_err, eintr := unix_poll_in(f, ms)
	if eintr { return false, true }
	return any_or_err, false
}

@(private)
fd_identity :: proc(f: ^os.File) -> File_Identity {
	if f == nil { return {} }
	if st, ok := unix_fstat_info(f); ok {
		return {dev = st.dev, ino = st.ino, valid = true}
	}
	return {}
}

@(private, optimization_mode = "favor_size")
path_identity :: proc(path: string, alloc: runtime.Allocator) -> File_Identity {
	if path == "" || strings.index_byte(path, 0) >= 0 { return {} }
	buf: [4096]u8 = ---
	if len(path) < len(buf) {
		copy(buf[:], path)
		buf[len(path)] = 0
		if st, ok := unix_stat_info(cstring(&buf[0])); ok {
			return {dev = st.dev, ino = st.ino, valid = true}
		}
		return {}
	}
	cpath, cerr := strings.clone_to_cstring(path, alloc)
	if cerr != nil { return {} }
	defer delete(cpath, alloc)
	if st, ok := unix_stat_info(cpath); ok {
		return {dev = st.dev, ino = st.ino, valid = true}
	}
	return {}
}

@(private, optimization_mode = "favor_size")
os_is_eintr :: proc(err: os.Error) -> bool {
	if pe, ok := err.(os.Platform_Error); ok {
		return posix.Errno(i32(pe)) == .EINTR
	}
	return false
}

@(private)
follow_is_named_fifo :: proc(path: string, f: ^os.File) -> bool {
	if f == nil || path == "/dev/stdin" || strings.has_prefix(path, "/dev/fd/") { return false }
	if strings.has_prefix(path, "/proc/") && strings.contains(path, "/fd/") { return false }
	st, ok := unix_fstat_info(f)
	return ok && st.is_fifo && st.nlink > 0
}

@(private)
stdin_is_null_device :: proc(f: ^os.File) -> bool {
	if f == nil { return false }
	fst, fok := unix_fstat_info(f)
	if !fok || !fst.is_chr { return false }
	nst, nok := unix_stat_info("/dev/null")
	if !nok { return false }
	return (fst.dev == nst.dev && fst.ino == nst.ino) || (nst.is_chr && fst.rdev == nst.rdev)
}
