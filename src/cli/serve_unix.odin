#+build darwin, linux, freebsd, openbsd, netbsd
package cli

import "base:runtime"
import "core:bytes"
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
Serve_Conn_Slot :: struct {
	srv:             ^Serve_State,
	fd:              posix.FD,
	th:              ^thread.Thread,
	in_use:          bool,
	done:            i32,
	req_mu:          sync.Mutex, // serializes deadline/cancel transitions between worker and main loop
	req_active:      bool,
	req_cancel:      u32,
	req_timed_out:   u32,
	req_deadline_ns: i64,
}

@(private = "file")
serve_dispatch_slot_line :: proc(slot: ^Serve_Conn_Slot, line: []u8, w: ^Serve_Writer) {
	srv := slot.srv
	{
		sync.mutex_lock(&slot.req_mu)
		defer sync.mutex_unlock(&slot.req_mu)
		sync.atomic_store(&slot.req_timed_out, 0)
		sync.atomic_store(&slot.req_cancel, sync.atomic_load(&srv.cancel))
		if srv.request_timeout_ms > 0 {
			now := time.tick_now()._nsec
			max_add := max(i64) - now if now >= 0 else max(i64)
			dur := i64(min(srv.request_timeout_ms, u64(max_add) / 1_000_000)) * 1_000_000
			slot.req_deadline_ns = now + dur
		} else {
			slot.req_deadline_ns = 0
		}
		slot.req_active = true
	}
	defer {
		sync.mutex_lock(&slot.req_mu)
		slot.req_active = false
		slot.req_deadline_ns = 0
		sync.mutex_unlock(&slot.req_mu)
	}
	serve_handle_request(srv, line, w, &slot.req_cancel, &slot.req_timed_out)
}

@(private = "file")
check_slot_deadlines :: proc(srv: ^Serve_State, slots: []Serve_Conn_Slot) {
	now := time.tick_now()._nsec
	srv_cancelled := sync.atomic_load(&srv.cancel) != 0
	for &s in slots {
		if !s.in_use || sync.atomic_load(&s.done) != 0 {
			continue
		}
		sync.mutex_lock(&s.req_mu)
		if srv_cancelled {
			sync.atomic_store(&s.req_cancel, 1)
		} else if s.req_active && s.req_deadline_ns > 0 && now >= s.req_deadline_ns {
			sync.atomic_store(&s.req_timed_out, 1)
			sync.atomic_store(&s.req_cancel, 1)
		}
		sync.mutex_unlock(&s.req_mu)
	}
}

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
	fd := slot.fd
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
	max_req := srv.max_request_bytes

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
			// EOF: dispatch final trailing frame if non-empty.
			if len(buf) > 0 {
				if u64(len(buf)) > max_req {
					serve_write_error(&writer, "", "REQUEST_TOO_LARGE", "request exceeds --max-request-bytes limit", alloc = srv.lalloc)
				} else {
					line := buf[:]
					if len(line) > 0 && line[len(line) - 1] == '\r' {
						line = line[:len(line) - 1]
					}
					serve_dispatch_slot_line(slot, line, &writer)
				}
			}
			return
		}

		idle_start = time.tick_now()
		chunk := tmp[:int(n)]

		// Check framing overflow before appending unbounded bytes.
		nl_in_chunk := bytes.index_byte(chunk, '\n')
		if nl_in_chunk < 0 {
			if u64(len(buf)) + u64(len(chunk)) > max_req {
				serve_write_error(&writer, "", "REQUEST_TOO_LARGE", "request exceeds --max-request-bytes limit", alloc = srv.lalloc)
				return
			}
			if _, aerr := append(&buf, ..chunk); aerr != nil {
				serve_write_error(&writer, "", "INTERNAL_ERROR", "out of memory reading request", alloc = srv.lalloc)
				return
			}
			continue
		}

		if _, aerr := append(&buf, ..chunk); aerr != nil {
			serve_write_error(&writer, "", "INTERNAL_ERROR", "out of memory reading request", alloc = srv.lalloc)
			return
		}

		for {
			nl := bytes.index_byte(buf[:], '\n')
			if nl < 0 {
				if u64(len(buf)) > max_req {
					serve_write_error(&writer, "", "REQUEST_TOO_LARGE", "request exceeds --max-request-bytes limit", alloc = srv.lalloc)
					return
				}
				break
			}
			line := buf[:nl]
			if u64(len(line)) > max_req {
				serve_write_error(&writer, "", "REQUEST_TOO_LARGE", "request exceeds --max-request-bytes limit", alloc = srv.lalloc)
				return
			}
			if len(line) > 0 && line[len(line) - 1] == '\r' {
				line = line[:len(line) - 1]
			}
			serve_dispatch_slot_line(slot, line, &writer)
			if writer.failed {
				return
			}
			rem := len(buf) - (nl + 1)
			if rem > 0 {
				copy(buf[:rem], buf[nl + 1:])
				resize(&buf, rem)
			} else if cap(buf) > 64 << 10 {
				delete(buf)
				buf = make([dynamic]u8, 0, 4096, srv.lalloc)
			} else {
				clear(&buf)
			}
			if serve_is_stopped() || sync.atomic_load(&srv.cancel) != 0 {
				return
			}
		}
	}
}

@(private = "file")
reap_done_slots :: proc(slots: []Serve_Conn_Slot) {
	for &s in slots {
		if s.in_use && sync.atomic_load(&s.done) != 0 {
			if s.th != nil {
				thread.join(s.th)
				thread.destroy(s.th)
			}
			s.th = nil
			s.fd = -1
			s.in_use = false
			s.done = 0
		}
	}
}

@(private = "file")
find_free_slot :: proc(slots: []Serve_Conn_Slot) -> ^Serve_Conn_Slot {
	for &s in slots {
		if !s.in_use {
			return &s
		}
	}
	return nil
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
		s.fd = -1
	}
	defer {
		sync.atomic_store(&srv.cancel, 1)
		check_slot_deadlines(&srv, slots)
		for &s in slots {
			if s.in_use && s.th != nil {
				thread.join(s.th)
				thread.destroy(s.th)
				s.th = nil
				s.in_use = false
			}
		}
		delete(slots, srv.lalloc)
	}

	last_activity := time.tick_now()
	idle_limit := time.Duration(srv.idle_timeout_ms) * time.Millisecond

	for !serve_is_stopped() {
		reap_done_slots(slots)
		check_slot_deadlines(&srv, slots)

		active := sync.atomic_load(&srv.active_conns)
		if active > 0 {
			last_activity = time.tick_now()
		} else if srv.idle_timeout_ms > 0 && time.tick_since(last_activity) >= idle_limit {
			break
		}

		free_slot := find_free_slot(slots)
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
			reap_done_slots(slots)
			slot := find_free_slot(slots)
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
				fd     = cfd,
				in_use = true,
				done   = 0,
			}
			sync.atomic_add(&srv.active_conns, 1)
			th := thread.create(serve_conn_worker)
			if th == nil {
				sync.atomic_sub(&srv.active_conns, 1)
				posix.close(cfd)
				slot.fd = -1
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
