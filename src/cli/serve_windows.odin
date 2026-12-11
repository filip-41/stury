#+build windows
package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:sync"
import "core:sys/windows"
import "core:thread"
import "core:time"

// Windows Named Pipe transport for `stury serve`:
// - Restricts pipe access to the current user via an explicit protected DACL (`D:P(A;;GA;;;<SID>)`)
//   combined with `PIPE_REJECT_REMOTE_CLIENTS` (Windows equivalent of Unix owner-only 0600).
// - Enforces single-owner binding via `FILE_FLAG_FIRST_PIPE_INSTANCE`.
// - Uses overlapped I/O (`FILE_FLAG_OVERLAPPED`) for responsive stop signals, idle timeouts,
//   per-connection timeouts, and per-request cancellation.

foreign import serve_advapi32 "system:Advapi32.lib"

@(default_calling_convention = "system")
foreign serve_advapi32 {
	ConvertSidToStringSidW :: proc(Sid: windows.PSID, StringSid: ^windows.LPWSTR) -> windows.BOOL ---
	ConvertStringSecurityDescriptorToSecurityDescriptorW :: proc(
		StringSecurityDescriptor: windows.LPCWSTR,
		StringSDRevision: windows.DWORD,
		SecurityDescriptor: ^windows.LPVOID,
		SecurityDescriptorSize: ^windows.DWORD,
	) -> windows.BOOL ---
}

@(private = "file")
SERVE_WIN_POLL_MS :: windows.DWORD(25)
@(private = "file")
SERVE_WIN_PIPE_BUF_SIZE :: windows.DWORD(65536)
@(private = "file")
SERVE_WIN_PIPE_UNLIMITED_INSTANCES :: windows.DWORD(255)
@(private = "file")
SERVE_WIN_SDDL_REVISION_1 :: windows.DWORD(1)
@(private = "file")
SERVE_WIN_ERROR_OPERATION_ABORTED :: windows.DWORD(995)

@(private = "file")
Serve_Win_Ctrl_State :: struct {
	installed: bool,
}

@(private = "file")
serve_win_ctrl_handler :: proc "system" (kind: windows.DWORD) -> windows.BOOL {
	if kind != windows.CTRL_C_EVENT && kind != windows.CTRL_BREAK_EVENT {
		return false
	}
	sync.atomic_store(&serve_stop_flag, 1)
	return true
}

@(private = "file")
serve_win_install_ctrl :: proc() -> (st: Serve_Win_Ctrl_State) {
	if windows.SetConsoleCtrlHandler(serve_win_ctrl_handler, true) {
		st.installed = true
	}
	return st
}

@(private = "file")
serve_win_restore_ctrl :: proc(st: ^Serve_Win_Ctrl_State) {
	if st != nil && st.installed {
		_ = windows.SetConsoleCtrlHandler(serve_win_ctrl_handler, false)
		st.installed = false
	}
}

@(private)
serve_platform_supported :: proc "contextless" () -> bool {
	return true
}

@(private)
serve_max_socket_path_len :: proc "contextless" () -> int {
	return SERVE_WINDOWS_MAX_PIPE_NAME
}

@(private = "file")
Serve_Win_Owner_Security :: struct {
	sa: windows.SECURITY_ATTRIBUTES,
	sd: windows.LPVOID,
}

@(private = "file")
serve_win_owner_security_destroy :: proc(sec: ^Serve_Win_Owner_Security) {
	if sec != nil && sec.sd != nil {
		_ = windows.LocalFree(sec.sd)
		sec.sd = nil
		sec.sa = {}
	}
}

// Builds a `SECURITY_ATTRIBUTES` restricting the named pipe to the current process owner SID only.
@(private = "file")
serve_win_make_owner_security :: proc(alloc: runtime.Allocator) -> (sec: Serve_Win_Owner_Security, ok: bool) {
	tok: windows.HANDLE
	if !windows.OpenProcessToken(windows.GetCurrentProcess(), windows.TOKEN_QUERY, &tok) {
		return {}, false
	}
	defer windows.CloseHandle(tok)

	needed: windows.DWORD
	_ = windows.GetTokenInformation(tok, .TokenUser, nil, 0, &needed)
	if needed == 0 {
		return {}, false
	}
	tbuf, terr := make([]u8, int(needed), alloc)
	if terr != nil {
		return {}, false
	}
	defer delete(tbuf, alloc)

	if !windows.GetTokenInformation(tok, .TokenUser, raw_data(tbuf), needed, &needed) {
		return {}, false
	}
	tu := (^windows.TOKEN_USER)(raw_data(tbuf))
	sid_w: windows.LPWSTR
	if !ConvertSidToStringSidW(tu.User.Sid, &sid_w) || sid_w == nil {
		return {}, false
	}
	defer _ = windows.LocalFree(rawptr(sid_w))

	sid_utf8, serr := windows.wstring_to_utf8_alloc(windows.wstring(sid_w), -1, alloc)
	if serr != nil || len(sid_utf8) == 0 {
		delete(sid_utf8, alloc)
		return {}, false
	}
	defer delete(sid_utf8, alloc)

	// Protected DACL granting Generic All exclusively to the current user SID.
	sddl := fmt.aprintf("D:P(A;;GA;;;%s)", sid_utf8, allocator = alloc)
	defer delete(sddl, alloc)

	sddl_w := windows.utf8_to_utf16_alloc(sddl, alloc)
	if len(sddl_w) == 0 {
		return {}, false
	}
	defer delete(sddl_w, alloc)

	sd: windows.LPVOID
	if !ConvertStringSecurityDescriptorToSecurityDescriptorW(windows.LPCWSTR(raw_data(sddl_w)), SERVE_WIN_SDDL_REVISION_1, &sd, nil) || sd == nil {
		return {}, false
	}

	sec.sd = sd
	sec.sa = windows.SECURITY_ATTRIBUTES{
		nLength              = size_of(windows.SECURITY_ATTRIBUTES),
		lpSecurityDescriptor = sd,
		bInheritHandle       = false,
	}
	return sec, true
}

@(private = "file")
serve_win_probe_pipe_exists :: proc(wname: windows.LPCWSTR) -> bool {
	h := windows.CreateFileW(
		wname,
		windows.GENERIC_READ | windows.GENERIC_WRITE,
		0,
		nil,
		windows.OPEN_EXISTING,
		0,
		nil,
	)
	if h != windows.INVALID_HANDLE_VALUE {
		windows.CloseHandle(h)
		return true
	}
	err := windows.GetLastError()
	return err == windows.ERROR_PIPE_BUSY || err == windows.ERROR_ACCESS_DENIED
}

@(private = "file")
serve_win_create_pipe_instance :: proc(wname: windows.LPCWSTR, sa: windows.LPSECURITY_ATTRIBUTES, first: bool) -> windows.HANDLE {
	open_mode := windows.PIPE_ACCESS_DUPLEX | windows.FILE_FLAG_OVERLAPPED
	if first {
		open_mode |= windows.FILE_FLAG_FIRST_PIPE_INSTANCE
	}
	pipe_mode := windows.PIPE_TYPE_BYTE | windows.PIPE_READMODE_BYTE | windows.PIPE_WAIT | windows.PIPE_REJECT_REMOTE_CLIENTS
	return windows.CreateNamedPipeW(
		wname,
		open_mode,
		pipe_mode,
		SERVE_WIN_PIPE_UNLIMITED_INSTANCES,
		SERVE_WIN_PIPE_BUF_SIZE,
		SERVE_WIN_PIPE_BUF_SIZE,
		0,
		sa,
	)
}

@(private = "file")
Serve_Win_Slot :: struct {
	srv:             ^Serve_State,
	pipe_h:          windows.HANDLE,
	th:              ^thread.Thread,
	in_use:          bool,
	done:            i32,
	req_mu:          sync.Mutex,
	req_active:      bool,
	req_cancel:      u32,
	req_timed_out:   u32,
	req_deadline_ns: i64,
}

@(private = "file")
serve_win_dispatch_slot_line :: proc(slot: ^Serve_Win_Slot, line: []u8, w: ^Serve_Writer) {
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
serve_win_check_slot_deadlines :: proc(srv: ^Serve_State, slots: []Serve_Win_Slot) {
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
Serve_Win_Pipe_Ctx :: struct {
	srv:      ^Serve_State,
	pipe_h:   windows.HANDLE,
	write_ev: windows.HANDLE,
}

@(private = "file")
serve_win_write_all :: proc(ctx_raw: rawptr, data: []u8) -> bool {
	pc := (^Serve_Win_Pipe_Ctx)(ctx_raw)
	left := data
	write_start := time.tick_now()
	conn_timeout := time.Duration(pc.srv.conn_timeout_ms) * time.Millisecond

	for len(left) > 0 {
		if serve_is_stopped() || sync.atomic_load(&pc.srv.cancel) != 0 {
			return false
		}
		chunk_len := windows.DWORD(min(len(left), 1 << 20))
		ov := windows.OVERLAPPED{hEvent = pc.write_ev}
		_ = windows.ResetEvent(pc.write_ev)
		wrote: windows.DWORD
		ok := windows.WriteFile(pc.pipe_h, raw_data(left), chunk_len, &wrote, &ov)
		if !ok {
			err := windows.GetLastError()
			if err != windows.ERROR_IO_PENDING {
				return false
			}
			for {
				wr := windows.WaitForSingleObject(pc.write_ev, SERVE_WIN_POLL_MS)
				if wr == windows.WAIT_OBJECT_0 {
					if !windows.GetOverlappedResult(pc.pipe_h, &ov, &wrote, false) {
						return false
					}
					break
				}
				if wr != windows.WAIT_TIMEOUT {
					_ = windows.CancelIoEx(pc.pipe_h, &ov)
					_ = windows.GetOverlappedResult(pc.pipe_h, &ov, &wrote, true)
					return false
				}
				if serve_is_stopped() || sync.atomic_load(&pc.srv.cancel) != 0 ||
				   (pc.srv.conn_timeout_ms > 0 && time.tick_since(write_start) >= conn_timeout) {
					_ = windows.CancelIoEx(pc.pipe_h, &ov)
					_ = windows.GetOverlappedResult(pc.pipe_h, &ov, &wrote, true)
					return false
				}
			}
		}
		if wrote == 0 {
			return false
		}
		left = left[int(wrote):]
		write_start = time.tick_now()
	}
	return true
}

@(private = "file")
serve_win_read_chunk :: proc(
	srv: ^Serve_State,
	pipe_h: windows.HANDLE,
	read_ev: windows.HANDLE,
	dst: []u8,
	idle_start: time.Tick,
	conn_timeout: time.Duration,
) -> (n: int, eof: bool, ok: bool) {
	ov := windows.OVERLAPPED{hEvent = read_ev}
	_ = windows.ResetEvent(read_ev)
	got: windows.DWORD
	rok := windows.ReadFile(pipe_h, raw_data(dst), windows.DWORD(len(dst)), &got, &ov)
	if !rok {
		err := windows.GetLastError()
		if err == windows.ERROR_BROKEN_PIPE || err == windows.ERROR_NO_DATA {
			return 0, true, true
		}
		if err != windows.ERROR_IO_PENDING {
			return 0, false, false
		}
		for {
			wr := windows.WaitForSingleObject(read_ev, SERVE_WIN_POLL_MS)
			if wr == windows.WAIT_OBJECT_0 {
				if !windows.GetOverlappedResult(pipe_h, &ov, &got, false) {
					gerr := windows.GetLastError()
					if gerr == windows.ERROR_BROKEN_PIPE || gerr == windows.ERROR_NO_DATA {
						return 0, true, true
					}
					return 0, false, false
				}
				break
			}
			if wr != windows.WAIT_TIMEOUT {
				_ = windows.CancelIoEx(pipe_h, &ov)
				_ = windows.GetOverlappedResult(pipe_h, &ov, &got, true)
				return 0, false, false
			}
			if serve_is_stopped() || sync.atomic_load(&srv.cancel) != 0 ||
			   (srv.conn_timeout_ms > 0 && time.tick_since(idle_start) >= conn_timeout) {
				_ = windows.CancelIoEx(pipe_h, &ov)
				_ = windows.GetOverlappedResult(pipe_h, &ov, &got, true)
				return 0, false, false
			}
		}
	}
	if got == 0 {
		return 0, true, true
	}
	return int(got), false, true
}

@(private = "file")
serve_win_conn_worker :: proc(th: ^thread.Thread) {
	slot := (^Serve_Win_Slot)(th.data)
	srv := slot.srv
	pipe_h := slot.pipe_h
	context.allocator = srv.lalloc

	// LIFO defer order: flush+disconnect+close pipe -> decrement active_conns -> mark slot done.
	defer sync.atomic_store(&slot.done, 1)
	defer sync.atomic_sub(&srv.active_conns, 1)
	defer {
		_ = windows.DisconnectNamedPipe(pipe_h)
		windows.CloseHandle(pipe_h)
	}

	read_ev := windows.CreateEventW(nil, true, false, nil)
	if read_ev == nil {
		return
	}
	defer windows.CloseHandle(read_ev)

	write_ev := windows.CreateEventW(nil, true, false, nil)
	if write_ev == nil {
		return
	}
	defer windows.CloseHandle(write_ev)

	pctx := Serve_Win_Pipe_Ctx{srv = srv, pipe_h = pipe_h, write_ev = write_ev}
	writer := Serve_Writer{fn = serve_win_write_all, ctx = &pctx}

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

		n, eof, rok := serve_win_read_chunk(srv, pipe_h, read_ev, tmp[:], idle_start, conn_timeout)
		if !rok {
			return
		}
		if eof {
			if len(buf) > 0 {
				if u64(len(buf)) > max_req {
					serve_write_error(&writer, "", "REQUEST_TOO_LARGE", "request exceeds --max-request-bytes limit", alloc = srv.lalloc)
				} else {
					line := buf[:]
					if len(line) > 0 && line[len(line) - 1] == '\r' {
						line = line[:len(line) - 1]
					}
					serve_win_dispatch_slot_line(slot, line, &writer)
				}
			}
			if !writer.failed {
				_ = windows.FlushFileBuffers(pipe_h)
			}
			return
		}

		idle_start = time.tick_now()
		chunk := tmp[:n]

		nl_in_chunk := bytes.index_byte(chunk, '\n')
		if nl_in_chunk < 0 {
			if u64(len(buf)) + u64(len(chunk)) > max_req {
				serve_write_error(&writer, "", "REQUEST_TOO_LARGE", "request exceeds --max-request-bytes limit", alloc = srv.lalloc)
				_ = windows.FlushFileBuffers(pipe_h)
				return
			}
			if _, aerr := append(&buf, ..chunk); aerr != nil {
				serve_write_error(&writer, "", "INTERNAL_ERROR", "out of memory reading request", alloc = srv.lalloc)
				_ = windows.FlushFileBuffers(pipe_h)
				return
			}
			continue
		}

		if _, aerr := append(&buf, ..chunk); aerr != nil {
			serve_write_error(&writer, "", "INTERNAL_ERROR", "out of memory reading request", alloc = srv.lalloc)
			_ = windows.FlushFileBuffers(pipe_h)
			return
		}

		for {
			nl := bytes.index_byte(buf[:], '\n')
			if nl < 0 {
				if u64(len(buf)) > max_req {
					serve_write_error(&writer, "", "REQUEST_TOO_LARGE", "request exceeds --max-request-bytes limit", alloc = srv.lalloc)
					_ = windows.FlushFileBuffers(pipe_h)
					return
				}
				break
			}
			line := buf[:nl]
			if u64(len(line)) > max_req {
				serve_write_error(&writer, "", "REQUEST_TOO_LARGE", "request exceeds --max-request-bytes limit", alloc = srv.lalloc)
				_ = windows.FlushFileBuffers(pipe_h)
				return
			}
			if len(line) > 0 && line[len(line) - 1] == '\r' {
				line = line[:len(line) - 1]
			}
			serve_win_dispatch_slot_line(slot, line, &writer)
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
serve_win_reap_done_slots :: proc(slots: []Serve_Win_Slot) {
	for &s in slots {
		if s.in_use && sync.atomic_load(&s.done) != 0 {
			if s.th != nil {
				thread.join(s.th)
				thread.destroy(s.th)
			}
			s.th = nil
			s.pipe_h = windows.INVALID_HANDLE_VALUE
			s.in_use = false
			s.done = 0
		}
	}
}

@(private = "file")
serve_win_find_free_slot :: proc(slots: []Serve_Win_Slot) -> ^Serve_Win_Slot {
	for &s in slots {
		if !s.in_use {
			return &s
		}
	}
	return nil
}

@(private)
run_serve :: proc(o: ^Options, _: io.Writer, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	pipe_name, norm_ok := serve_normalize_pipe_name(o.serve_socket, alloc)
	if !norm_ok {
		fmt.wprintf(stderr_w, "stury: error: invalid Windows named pipe --socket %q\n", o.serve_socket)
		return EXIT_USAGE
	}
	defer delete(pipe_name, alloc)

	wname := windows.utf8_to_utf16_alloc(pipe_name, alloc)
	if len(wname) == 0 {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME
	}
	defer delete(wname, alloc)
	wname_ptr := windows.LPCWSTR(raw_data(wname))

	if serve_win_probe_pipe_exists(wname_ptr) {
		fmt.wprintf(stderr_w, "stury: error: pipe %s is already in use\n", pipe_name)
		return EXIT_USAGE
	}

	sec, sec_ok := serve_win_make_owner_security(alloc)
	if !sec_ok {
		fmt.wprintf(stderr_w, "stury: error: failed to construct owner-only security descriptor for pipe %s\n", pipe_name)
		return EXIT_RUNTIME
	}
	defer serve_win_owner_security_destroy(&sec)

	listen_h := serve_win_create_pipe_instance(wname_ptr, &sec.sa, first = true)
	if listen_h == windows.INVALID_HANDLE_VALUE {
		err := windows.GetLastError()
		if err == windows.ERROR_ACCESS_DENIED {
			fmt.wprintf(stderr_w, "stury: error: pipe %s is already in use\n", pipe_name)
		} else {
			fmt.wprintf(stderr_w, "stury: error: failed to create named pipe %s (win32 error %d)\n", pipe_name, err)
		}
		return EXIT_USAGE
	}

	connect_ev := windows.CreateEventW(nil, true, false, nil)
	if connect_ev == nil {
		windows.CloseHandle(listen_h)
		fmt.wprintln(stderr_w, "stury: error: failed to create named pipe event")
		return EXIT_RUNTIME
	}
	defer windows.CloseHandle(connect_ev)

	if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "listening on %s\n", pipe_name)
		if f, has_f := io.to_flusher(stderr_w); has_f {
			_ = io.flush(f)
		}
	}

	ctrl_state := serve_win_install_ctrl()
	defer serve_win_restore_ctrl(&ctrl_state)

	srv: Serve_State
	serve_state_init(&srv, o, alloc)
	defer serve_state_destroy(&srv)

	old_alloc := context.allocator
	context.allocator = srv.lalloc
	defer context.allocator = old_alloc

	slots, serr := make([]Serve_Win_Slot, srv.max_conns, srv.lalloc)
	if serr != nil {
		windows.CloseHandle(listen_h)
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME
	}
	for &s in slots {
		s.pipe_h = windows.INVALID_HANDLE_VALUE
	}

	connect_ov := windows.OVERLAPPED{hEvent = connect_ev}
	connect_pending := false
	connected := false

	defer {
		if listen_h != windows.INVALID_HANDLE_VALUE {
			if connect_pending {
				_ = windows.CancelIoEx(listen_h, &connect_ov)
				transferred: windows.DWORD
				_ = windows.GetOverlappedResult(listen_h, &connect_ov, &transferred, true)
			}
			windows.CloseHandle(listen_h)
			listen_h = windows.INVALID_HANDLE_VALUE
		}
		sync.atomic_store(&srv.cancel, 1)
		serve_win_check_slot_deadlines(&srv, slots)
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

	start_connect :: proc(h: windows.HANDLE, ev: windows.HANDLE, ov: ^windows.OVERLAPPED) -> (is_conn, is_pending, ok: bool) {
		ov^ = {hEvent = ev}
		_ = windows.ResetEvent(ev)
		if windows.ConnectNamedPipe(h, ov) {
			return true, false, true
		}
		err := windows.GetLastError()
		if err == windows.ERROR_PIPE_CONNECTED {
			return true, false, true
		}
		if err == windows.ERROR_IO_PENDING {
			return false, true, true
		}
		return false, false, false
	}

	{
		is_c, is_p, cok := start_connect(listen_h, connect_ev, &connect_ov)
		if !cok {
			return EXIT_RUNTIME
		}
		connected, connect_pending = is_c, is_p
	}

	last_activity := time.tick_now()
	idle_limit := time.Duration(srv.idle_timeout_ms) * time.Millisecond

	for !serve_is_stopped() {
		serve_win_reap_done_slots(slots)
		serve_win_check_slot_deadlines(&srv, slots)

		active := sync.atomic_load(&srv.active_conns)
		if active > 0 {
			last_activity = time.tick_now()
		} else if srv.idle_timeout_ms > 0 && time.tick_since(last_activity) >= idle_limit {
			break
		}

		if listen_h == windows.INVALID_HANDLE_VALUE {
			listen_h = serve_win_create_pipe_instance(wname_ptr, &sec.sa, first = false)
			if listen_h == windows.INVALID_HANDLE_VALUE {
				time.sleep(time.Duration(SERVE_WIN_POLL_MS) * time.Millisecond)
				continue
			}
			is_c, is_p, cok := start_connect(listen_h, connect_ev, &connect_ov)
			if !cok {
				windows.CloseHandle(listen_h)
				listen_h = windows.INVALID_HANDLE_VALUE
				time.sleep(time.Duration(SERVE_WIN_POLL_MS) * time.Millisecond)
				continue
			}
			connected, connect_pending = is_c, is_p
		}

		if !connected && connect_pending {
			wr := windows.WaitForSingleObject(connect_ev, SERVE_WIN_POLL_MS)
			if wr == windows.WAIT_TIMEOUT {
				continue
			}
			if wr == windows.WAIT_OBJECT_0 {
				transferred: windows.DWORD
				connect_pending = false
				if windows.GetOverlappedResult(listen_h, &connect_ov, &transferred, false) {
					connected = true
				} else {
					err := windows.GetLastError()
					if err == SERVE_WIN_ERROR_OPERATION_ABORTED {
						break
					}
					windows.CloseHandle(listen_h)
					listen_h = windows.INVALID_HANDLE_VALUE
					continue
				}
			} else {
				break
			}
		}

		if !connected {
			continue
		}

		slot := serve_win_find_free_slot(slots)
		if slot == nil {
			time.sleep(time.Duration(SERVE_WIN_POLL_MS) * time.Millisecond)
			continue
		}

		client_h := listen_h
		listen_h = windows.INVALID_HANDLE_VALUE
		connected = false
		connect_pending = false

		slot^ = {
			srv    = &srv,
			pipe_h = client_h,
			in_use = true,
			done   = 0,
		}
		sync.atomic_add(&srv.active_conns, 1)
		th := thread.create(serve_win_conn_worker)
		if th == nil {
			sync.atomic_sub(&srv.active_conns, 1)
			_ = windows.DisconnectNamedPipe(client_h)
			windows.CloseHandle(client_h)
			slot.pipe_h = windows.INVALID_HANDLE_VALUE
			slot.in_use = false
			continue
		}
		th.data = slot
		slot.th = th
		last_activity = time.tick_now()
		thread.start(th)
	}

	return EXIT_OK
}
