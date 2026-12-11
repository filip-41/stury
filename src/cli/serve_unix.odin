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

@(private = "file")
Serve_Sig_State :: struct {
	prev_int:  posix.sigaction_t,
	prev_term: posix.sigaction_t,
	prev_pipe: posix.sigaction_t,
	has_int:   bool,
	has_term:  bool,
	has_pipe:  bool,
}

@(private = "file")
serve_sig_handler :: proc "c" (sig: posix.Signal) {
	sync.atomic_store(&serve_stop_flag, i32(sig))
}

@(private = "file")
serve_install_signals :: proc() -> (st: Serve_Sig_State) {
	// Omit SA_RESTART so blocking poll/accept wakes immediately with EINTR on SIGINT/SIGTERM.
	act := posix.sigaction_t{sa_handler = serve_sig_handler}
	if posix.sigaction(.SIGINT, &act, &st.prev_int) == .OK {
		st.has_int = true
	}
	if posix.sigaction(.SIGTERM, &act, &st.prev_term) == .OK {
		st.has_term = true
	}
	// Ignore SIGPIPE so abrupt client disconnects return EPIPE instead of killing the server.
	ign := posix.sigaction_t{sa_handler = transmute(proc "c" (posix.Signal))uintptr(1)}
	if posix.sigaction(.SIGPIPE, &ign, &st.prev_pipe) == .OK {
		st.has_pipe = true
	}
	return st
}

@(private = "file")
serve_restore_signals :: proc(st: ^Serve_Sig_State) {
	if st == nil {
		return
	}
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

@(private)
serve_platform_supported :: proc "contextless" () -> bool {
	return true
}

@(private)
serve_max_socket_path_len :: proc "contextless" () -> int {
	return len(posix.sockaddr_un{}.sun_path) - 1
}

@(private = "file")
make_unix_addr :: proc(path: string) -> (addr: posix.sockaddr_un, addr_len: posix.socklen_t) {
	addr.sun_family = .UNIX
	copy(addr.sun_path[:], path)
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		addr.sun_len = c.uchar(size_of(addr))
	}
	return addr, posix.socklen_t(size_of(addr))
}

@(private = "file")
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

@(private = "file")
serve_fd_write_all :: proc(ctx_raw: rawptr, data: []u8) -> bool {
	fc := (^Serve_Fd_Ctx)(ctx_raw)
	left := data
	write_start := time.tick_now()
	conn_timeout := time.Duration(fc.srv.conn_timeout_ms) * time.Millisecond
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
			if serve_is_stopped() || sync.atomic_load(&fc.srv.cancel) != 0 {
				return false
			}
			if fc.srv.conn_timeout_ms > 0 && time.tick_since(write_start) >= conn_timeout {
				return false
			}
			continue
		}
		if err == .EAGAIN || err == .EWOULDBLOCK {
			if fc.srv.conn_timeout_ms > 0 && time.tick_since(write_start) >= conn_timeout {
				return false
			}
			pfd := [1]posix.pollfd{{fd = fc.fd, events = {.OUT}}}
			pr := posix.poll(raw_data(pfd[:]), 1, SERVE_POLL_MS)
			if pr < 0 && posix.errno() != .EINTR {
				return false
			}
			if serve_is_stopped() || sync.atomic_load(&fc.srv.cancel) != 0 {
				return false
			}
			if fc.srv.conn_timeout_ms > 0 && time.tick_since(write_start) >= conn_timeout {
				return false
			}
			continue
		}
		return false
	}
	return true
}

@(private = "file")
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

	buf := make([dynamic]u8, 0, 4096, srv.lalloc)
	defer delete(buf)

	tmp: [4096]u8
	idle_start := time.tick_now()
	conn_timeout := time.Duration(srv.conn_timeout_ms) * time.Millisecond

	for {
		if writer.failed || serve_is_stopped() || sync.atomic_load(&srv.cancel) != 0 {
			return
		}

		pfd := [1]posix.pollfd{{fd = fd, events = {.IN}}}
		pr := posix.poll(raw_data(pfd[:]), 1, SERVE_POLL_MS)
		if pr < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return
		}
		if pr == 0 {
			if srv.conn_timeout_ms > 0 && time.tick_since(idle_start) >= conn_timeout {
				return
			}
			continue
		}

		n := posix.recv(fd, raw_data(tmp[:]), c.size_t(len(tmp)), {})
		if n < 0 {
			err := posix.errno()
			if err == .EINTR || err == .EAGAIN || err == .EWOULDBLOCK {
				continue
			}
			return
		}
		if n == 0 {
			serve_conn_flush_eof(slot, buf[:], &writer)
			return
		}

		idle_start = time.tick_now()
		if !serve_conn_feed_chunk(slot, &buf, tmp[:int(n)], &writer) {
			return
		}
	}
}

@(private)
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

	if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "listening on %s\n", sock_path)
		if f, has_f := io.to_flusher(stderr_w); has_f {
			_ = io.flush(f)
		}
	}

	defer {
		posix.close(listen_fd)
		_ = posix.unlink(cpath)
	}

	sig_state := serve_install_signals()
	defer serve_restore_signals(&sig_state)

	srv: Serve_State
	serve_state_init(&srv, o, alloc)
	defer serve_state_destroy(&srv)

	// Run thread creation/destruction under `srv.lalloc` so non-thread-safe allocators do not race.
	old_alloc := context.allocator
	context.allocator = srv.lalloc
	defer context.allocator = old_alloc

	slots, serr := make([]Serve_Conn_Slot, srv.max_conns, srv.lalloc)
	if serr != nil {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME
	}
	for &s in slots {
		s.handle = SERVE_UNIX_INVALID_HANDLE
	}
	defer {
		serve_shutdown_slots(&srv, slots)
		delete(slots, srv.lalloc)
	}

	last_activity := time.tick_now()
	idle_limit := time.Duration(srv.idle_timeout_ms) * time.Millisecond

	for !serve_is_stopped() {
		serve_reap_done_slots(slots, SERVE_UNIX_INVALID_HANDLE)
		serve_check_slot_deadlines(&srv, slots)

		active := sync.atomic_load(&srv.active_conns)
		if active > 0 {
			last_activity = time.tick_now()
		} else if srv.idle_timeout_ms > 0 && time.tick_since(last_activity) >= idle_limit {
			break
		}

		free_slot := serve_find_free_slot(slots)
		if free_slot == nil {
			// At `--max-conns` capacity: wait briefly before re-checking for completed workers.
			_ = posix.poll(nil, 0, SERVE_POLL_MS)
			continue
		}

		pfd := [1]posix.pollfd{{fd = listen_fd, events = {.IN}}}
		pr := posix.poll(raw_data(pfd[:]), 1, SERVE_POLL_MS)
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
				err := posix.errno()
				if err == .EAGAIN || err == .EWOULDBLOCK || err == .EINTR {
					break
				}
				break
			}
			set_fd_nonblock(cfd)

			slot^ = {
				srv    = &srv,
				handle = uintptr(int(cfd)),
				in_use = true,
				done   = 0,
			}
			sync.atomic_add(&srv.active_conns, 1)
			th := thread.create(serve_conn_worker)
			if th == nil {
				sync.atomic_sub(&srv.active_conns, 1)
				posix.close(cfd)
				slot.handle = SERVE_UNIX_INVALID_HANDLE
				slot.in_use = false
				break
			}
			th.data = slot
			slot.th = th
			last_activity = time.tick_now()
			thread.start(th)
		}
	}

	return EXIT_OK
}
