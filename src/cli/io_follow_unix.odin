#+build darwin, linux, freebsd, openbsd, netbsd
package cli

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"

@(private)
Follow_Sig_State :: struct {
	prev_int:  posix.sigaction_t,
	prev_term: posix.sigaction_t,
	prev_pipe: posix.sigaction_t,
	has_int:   bool,
	has_term:  bool,
	has_pipe:  bool,
}

@(private = "file", optimization_mode = "favor_size")
follow_sig_handler :: proc "c" (sig: posix.Signal) {
	sync.atomic_store(&follow_stop_flag, i32(sig))
}

@(private = "file")
to_u64 :: #force_inline proc "contextless" (v: $T) -> u64 {
	when T == u64 {
		return v
	} else {
		return u64(v)
	}
}

@(private, optimization_mode = "favor_size")
posix_install_stop_signals :: proc(handler: proc "c" (posix.Signal), ignore_sigpipe := false) -> (st: Follow_Sig_State) {
	// Omit SA_RESTART so blocking poll/accept/open/read wakes immediately with EINTR on SIGINT/SIGTERM.
	act := posix.sigaction_t{sa_handler = handler}
	if posix.sigaction(.SIGINT, &act, &st.prev_int) == .OK {
		st.has_int = true
	}
	if posix.sigaction(.SIGTERM, &act, &st.prev_term) == .OK {
		st.has_term = true
	}
	if ignore_sigpipe {
		ign := posix.sigaction_t{sa_handler = transmute(proc "c" (posix.Signal))uintptr(1)}
		if posix.sigaction(.SIGPIPE, &ign, &st.prev_pipe) == .OK {
			st.has_pipe = true
		}
	}
	return st
}

@(private, optimization_mode = "favor_size")
posix_restore_stop_signals :: proc(st: ^Follow_Sig_State) {
	if st == nil { return }
	if st.has_int {
		_ = posix.sigaction(.SIGINT, &st.prev_int, nil)
		st.has_int = false
	}
	if st.has_term {
		_ = posix.sigaction(.SIGTERM, &st.prev_term, nil)
		st.has_term = false
	}
	if st.has_pipe {
		_ = posix.sigaction(.SIGPIPE, &st.prev_pipe, nil)
		st.has_pipe = false
	}
}

@(private, optimization_mode = "favor_size")
follow_install_stop_signals :: proc() -> Follow_Sig_State {
	return posix_install_stop_signals(follow_sig_handler)
}

@(private, optimization_mode = "favor_size")
follow_restore_stop_signals :: proc(st: ^Follow_Sig_State) {
	posix_restore_stop_signals(st)
}

@(private, optimization_mode = "favor_size")
follow_sleep_poll :: proc(ms: i32) {
	_ = posix.poll(nil, 0, ms)
}

when ODIN_OS != .Linux {
	@(private)
	follow_fd_ready :: proc(f: ^os.File, ms: i32) -> (ready, interrupted: bool) {
		pfd := [1]posix.pollfd{{fd = posix.FD(os.fd(f)), events = {.IN}}}
		n := posix.poll(raw_data(pfd[:]), 1, ms)
		if n > 0 {
			return true, false
		}
		if n < 0 {
			if posix.errno() == .EINTR {
				return false, true
			}
			return true, false
		}
		return false, false
	}

	@(private)
	follow_fd_identity :: proc(f: ^os.File) -> Follow_File_Id {
		st: posix.stat_t
		if posix.fstat(posix.FD(os.fd(f)), &st) == .OK {
			return {dev = to_u64(st.st_dev), ino = to_u64(st.st_ino), valid = true}
		}
		return {}
	}
}

@(private, optimization_mode = "favor_size")
follow_path_identity :: proc(path: string, alloc: runtime.Allocator) -> Follow_File_Id {
	if path == "" || strings.index_byte(path, 0) >= 0 {
		return {}
	}
	cpath, cerr := strings.clone_to_cstring(path, alloc)
	if cerr != nil {
		return {}
	}
	defer delete(cpath, alloc)
	st: posix.stat_t
	if posix.stat(cpath, &st) == .OK {
		return {dev = to_u64(st.st_dev), ino = to_u64(st.st_ino), valid = true}
	}
	return {}
}

@(private, optimization_mode = "favor_size")
follow_is_eintr :: proc(err: os.Error) -> bool {
	if pe, ok := err.(os.Platform_Error); ok {
		return posix.Errno(i32(pe)) == .EINTR
	}
	return false
}

when ODIN_OS != .Linux {
	@(private)
	follow_is_named_fifo :: proc(path: string, f: ^os.File) -> bool {
		if f == nil || path == "/dev/stdin" || strings.has_prefix(path, "/dev/fd/") {
			return false
		}
		if strings.has_prefix(path, "/proc/") && strings.contains(path, "/fd/") {
			return false
		}
		st: posix.stat_t
		if posix.fstat(posix.FD(os.fd(f)), &st) != .OK {
			return false
		}
		return posix.S_ISFIFO(st.st_mode) && st.st_nlink > 0
	}

	@(private)
	stdin_is_null_device :: proc(f: ^os.File) -> bool {
		if f == nil {
			return false
		}
		fst, nst: posix.stat_t
		if posix.fstat(posix.FD(os.fd(f)), &fst) != .OK {
			return false
		}
		if !posix.S_ISCHR(fst.st_mode) {
			return false
		}
		if posix.stat("/dev/null", &nst) != .OK {
			return false
		}
		return (fst.st_dev == nst.st_dev && fst.st_ino == nst.st_ino) || (posix.S_ISCHR(nst.st_mode) && fst.st_rdev == nst.st_rdev)
	}
}
