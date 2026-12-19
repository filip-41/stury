#+build darwin, linux, freebsd, openbsd, netbsd
package cli

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:io"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

@(private = "file")
SERVE_POLL_MS :: i32(25)

@(private = "file", optimization_mode = "favor_size")
serve_sig_handler :: proc "c" (sig: posix.Signal) {
	sync.atomic_store(&serve_stop_flag, i32(sig))
}

@(private, optimization_mode = "favor_size")
serve_max_socket_path_len :: proc "contextless" () -> int {
	return len(posix.sockaddr_un{}.sun_path) - 1
}

@(private = "file", optimization_mode = "favor_size")
make_unix_addr :: proc(path: string) -> (addr: posix.sockaddr_un, addr_len: posix.socklen_t) {
	addr.sun_family = .UNIX
	copy(addr.sun_path[:], path)
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		addr.sun_len = c.uchar(size_of(addr))
	}
	return addr, posix.socklen_t(size_of(addr))
}

@(private = "file", optimization_mode = "favor_size")
set_fd_nonblock :: proc(fd: posix.FD) {
	fl := posix.fcntl(fd, .GETFL)
	if fl >= 0 {
		_ = posix.fcntl(fd, .SETFL, fl | posix.O_NONBLOCK)
	}
}

@(private = "file")
SERVE_UNIX_INVALID_HANDLE :: ~uintptr(0)

@(private = "file")
Serve_Fd_Ctx :: struct {
	srv: ^Serve_State,
	fd:  posix.FD,
}

@(private = "file", optimization_mode = "favor_size")
serve_fd_write_all :: proc(ctx_raw: rawptr, data: []u8) -> bool {
	fc := (^Serve_Fd_Ctx)(ctx_raw)
	left := data
	write_start := time.tick_now()
	for len(left) > 0 {
		n := posix.send(fc.fd, raw_data(left), c.size_t(len(left)), {})
		if n > 0 {
			left = left[int(n):]
			write_start = time.tick_now()
			continue
		}
		if n == 0 {
			return false
		}
		err := posix.errno()
		if err == .EINTR {
			if serve_conn_aborted(fc.srv) || serve_conn_timed_out(fc.srv, write_start) {
				return false
			}
			continue
		}
		if err == .EAGAIN || err == .EWOULDBLOCK {
			if serve_conn_timed_out(fc.srv, write_start) {
				return false
			}
			pfd := [1]posix.pollfd{{fd = fc.fd, events = {.OUT}}}
			pr := posix.poll(raw_data(pfd[:]), 1, SERVE_POLL_MS)
			if (pr < 0 && posix.errno() != .EINTR) || serve_conn_aborted(fc.srv) || serve_conn_timed_out(fc.srv, write_start) {
				return false
			}
			continue
		}
		return false
	}
	return true
}

@(private = "file", optimization_mode = "favor_size")
serve_fd_read_chunk :: proc(ctx_raw: rawptr, dst: []u8, idle_start: time.Tick) -> (n: int, st: Serve_Read_Status) {
	fc := (^Serve_Fd_Ctx)(ctx_raw)
	pfd := [1]posix.pollfd{{fd = fc.fd, events = {.IN}}}
	pr := posix.poll(raw_data(pfd[:]), 1, SERVE_POLL_MS)
	if pr < 0 {
		return 0, .Retry if posix.errno() == .EINTR else .Error
	}
	if pr == 0 {
		return 0, .Error if serve_conn_timed_out(fc.srv, idle_start) else .Retry
	}
	got := posix.recv(fc.fd, raw_data(dst), c.size_t(len(dst)), {})
	if got < 0 {
		err := posix.errno()
		return 0, .Retry if (err == .EINTR || err == .EAGAIN || err == .EWOULDBLOCK) else .Error
	}
	if got == 0 {
		return 0, .Eof
	}
	return int(got), .Data
}

@(private = "file", optimization_mode = "favor_size")
serve_conn_worker :: proc(th: ^thread.Thread) {
	slot := (^Serve_Conn_Slot)(th.data)
	srv := slot.srv
	fd := posix.FD(int(slot.handle))
	context.allocator = srv.lalloc

	// LIFO defer order: close fd -> decrement active_conns -> mark slot done.
	defer sync.atomic_store(&slot.done, 1)
	defer sync.atomic_sub(&srv.active_conns, 1)
	defer posix.close(fd)

	fctx := Serve_Fd_Ctx{srv = srv, fd = fd}
	writer := Serve_Writer{fn = serve_fd_write_all, ctx = &fctx}
	serve_conn_read_loop(slot, &writer, serve_fd_read_chunk, &fctx)
}

@(private, optimization_mode = "favor_size")
run_serve :: proc(o: ^Options, _: io.Writer, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	sock_path := o.serve_socket
	if sock_path == "" || len(sock_path) > serve_max_socket_path_len() {
		fmt.wprintln(stderr_w, "stury: error: invalid --socket path")
		return EXIT_USAGE
	}

	cpath, cerr := strings.clone_to_cstring(sock_path, alloc)
	if cerr != nil {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME
	}
	defer delete(cpath, alloc)

	addr, addr_len := make_unix_addr(sock_path)

	// Refuse to clobber existing non-socket paths or active listening sockets.
	st: posix.stat_t
	if posix.lstat(cpath, &st) == .OK {
		if !posix.S_ISSOCK(st.st_mode) {
			fmt.wprintf(stderr_w, "stury: error: socket path %s already exists and is not a socket\n", sock_path)
			return EXIT_USAGE
		}
		probe_fd := posix.socket(.UNIX, .STREAM)
		if probe_fd < 0 {
			fmt.wprintf(stderr_w, "stury: error: cannot probe existing socket %s\n", sock_path)
			return EXIT_USAGE
		}
		set_fd_nonblock(probe_fd)
		probe_res := posix.connect(probe_fd, (^posix.sockaddr)(&addr), addr_len)
		probe_err := posix.errno()
		posix.close(probe_fd)
		if probe_res == .OK || probe_err == .EINPROGRESS || probe_err == .EAGAIN {
			fmt.wprintf(stderr_w, "stury: error: socket %s is already in use\n", sock_path)
			return EXIT_USAGE
		}
		if probe_err == .ECONNREFUSED {
			if posix.unlink(cpath) != .OK {
				fmt.wprintf(stderr_w, "stury: error: failed to remove stale socket %s\n", sock_path)
				return EXIT_USAGE
			}
		} else if probe_err != .ENOENT {
			fmt.wprintf(stderr_w, "stury: error: socket %s is already in use or inaccessible\n", sock_path)
			return EXIT_USAGE
		}
	}

	listen_fd := posix.socket(.UNIX, .STREAM)
	if listen_fd < 0 {
		fmt.wprintln(stderr_w, "stury: error: failed to create Unix domain socket")
		return EXIT_RUNTIME
	}

	// Set a restrictive umask around `bind` so the Unix socket is created owner-only (0600) with no TOCTOU window.
	old_mask := posix.umask({.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH})
	bind_res := posix.bind(listen_fd, (^posix.sockaddr)(&addr), addr_len)
	bind_err := posix.errno()
	_ = posix.umask(old_mask)
	if bind_res != .OK {
		posix.close(listen_fd)
		fmt.wprintf(stderr_w, "stury: error: failed to bind socket %s (%v)\n", sock_path, bind_err)
		return EXIT_USAGE
	}

	// Restrict socket permissions to owner-only (0600) before accepting connections.
	if posix.chmod(cpath, {.IRUSR, .IWUSR}) != .OK {
		posix.close(listen_fd)
		_ = posix.unlink(cpath)
		fmt.wprintf(stderr_w, "stury: error: failed to set 0600 permissions on socket %s\n", sock_path)
		return EXIT_RUNTIME
	}

	backlog := c.int(clamp(o.serve_max_conns * 2, 16, 1024))
	if posix.listen(listen_fd, backlog) != .OK {
		posix.close(listen_fd)
		_ = posix.unlink(cpath)
		fmt.wprintf(stderr_w, "stury: error: failed to listen on socket %s\n", sock_path)
		return EXIT_RUNTIME
	}
	set_fd_nonblock(listen_fd)

	serve_announce_listening(stderr_w, sock_path)

	defer {
		posix.close(listen_fd)
		_ = posix.unlink(cpath)
	}

	// Ignore SIGPIPE so abrupt client disconnects return EPIPE instead of killing the server.
	sig_state := posix_install_stop_signals(serve_sig_handler, ignore_sigpipe = true)
	defer posix_restore_stop_signals(&sig_state)

	srv: Serve_State
	serve_state_init(&srv, o, alloc)
	defer serve_state_destroy(&srv)

	// Run thread creation/destruction under `srv.lalloc` so non-thread-safe allocators do not race.
	old_alloc := context.allocator
	context.allocator = srv.lalloc
	defer context.allocator = old_alloc

	slots, slots_ok := serve_alloc_slots(&srv, SERVE_UNIX_INVALID_HANDLE, stderr_w)
	if !slots_ok { return EXIT_RUNTIME }
	defer {
		serve_shutdown_slots(&srv, slots)
		delete(slots, srv.lalloc)
	}

	last_activity := time.tick_now()

	poll_ms := c.int(min(max(srv.request_timeout_ms / 2, u64(1)), u64(SERVE_POLL_MS))) if srv.request_timeout_ms > 0 else c.int(SERVE_POLL_MS)

	for !serve_is_stopped() {
		if !serve_loop_tick(&srv, slots, SERVE_UNIX_INVALID_HANDLE, &last_activity) {
			break
		}

		if serve_find_free_slot(slots) == nil {
			// At `--max-conns` capacity: wait briefly before re-checking for completed workers.
			_ = posix.poll(nil, 0, poll_ms)
			continue
		}

		pfd := [1]posix.pollfd{{fd = listen_fd, events = {.IN}}}
		pr := posix.poll(raw_data(pfd[:]), 1, poll_ms)
		if pr < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		if pr == 0 {
			continue
		}

		for !serve_is_stopped() {
			serve_reap_done_slots(slots, SERVE_UNIX_INVALID_HANDLE)
			slot := serve_find_free_slot(slots)
			if slot == nil {
				break
			}
			cfd := posix.accept(listen_fd, nil, nil)
			if cfd < 0 {
				break
			}
			set_fd_nonblock(cfd)

			if !serve_spawn_conn(&srv, slot, uintptr(int(cfd)), serve_conn_worker, SERVE_UNIX_INVALID_HANDLE, &last_activity) {
				posix.close(cfd)
				break
			}
		}
	}

	return EXIT_OK
}
