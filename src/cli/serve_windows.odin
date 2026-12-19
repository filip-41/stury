#+build windows
package cli

import "base:runtime"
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

@(private = "file", optimization_mode = "favor_size")
serve_win_ctrl_handler :: proc "system" (kind: windows.DWORD) -> windows.BOOL {
	if kind != windows.CTRL_C_EVENT && kind != windows.CTRL_BREAK_EVENT {
		return false
	}
	sync.atomic_store(&serve_stop_flag, 1)
	return true
}

@(private, optimization_mode = "favor_size")
serve_max_socket_path_len :: proc "contextless" () -> int {
	return SERVE_WINDOWS_MAX_PIPE_NAME
}

@(private = "file")
Serve_Win_Owner_Security :: struct {
	sa: windows.SECURITY_ATTRIBUTES,
	sd: windows.LPVOID,
}

@(private = "file", optimization_mode = "favor_size")
serve_win_owner_security_destroy :: proc(sec: ^Serve_Win_Owner_Security) {
	if sec != nil && sec.sd != nil {
		_ = windows.LocalFree(sec.sd)
		sec.sd = nil
		sec.sa = {}
	}
}

// Builds a `SECURITY_ATTRIBUTES` restricting the named pipe to the current process owner SID only.
@(private = "file", optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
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
Serve_Win_Pipe_Ctx :: struct {
	srv:      ^Serve_State,
	pipe_h:   windows.HANDLE,
	read_ev:  windows.HANDLE,
	write_ev: windows.HANDLE,
}

@(private = "file", optimization_mode = "favor_size")
serve_win_wait_overlapped :: proc(
	srv: ^Serve_State,
	pipe_h, ev: windows.HANDLE,
	ov: ^windows.OVERLAPPED,
	start: time.Tick,
) -> (transferred: windows.DWORD, err: windows.DWORD, ok: bool) {
	for {
		wr := windows.WaitForSingleObject(ev, SERVE_WIN_POLL_MS)
		if wr == windows.WAIT_OBJECT_0 {
			if windows.GetOverlappedResult(pipe_h, ov, &transferred, false) {
				return transferred, 0, true
			}
			return 0, windows.GetLastError(), false
		}
		if wr != windows.WAIT_TIMEOUT || serve_conn_aborted(srv) || serve_conn_timed_out(srv, start) {
			_ = windows.CancelIoEx(pipe_h, ov)
			_ = windows.GetOverlappedResult(pipe_h, ov, &transferred, true)
			return 0, 0, false
		}
	}
}

@(private = "file", optimization_mode = "favor_size")
serve_win_write_all :: proc(ctx_raw: rawptr, data: []u8) -> bool {
	pc := (^Serve_Win_Pipe_Ctx)(ctx_raw)
	left := data
	write_start := time.tick_now()

	for len(left) > 0 {
		if serve_conn_aborted(pc.srv) {
			return false
		}
		chunk_len := windows.DWORD(min(len(left), 1 << 20))
		ov := windows.OVERLAPPED{hEvent = pc.write_ev}
		_ = windows.ResetEvent(pc.write_ev)
		wrote: windows.DWORD
		if !windows.WriteFile(pc.pipe_h, raw_data(left), chunk_len, &wrote, &ov) {
			if windows.GetLastError() != windows.ERROR_IO_PENDING {
				return false
			}
			ok: bool
			wrote, _, ok = serve_win_wait_overlapped(pc.srv, pc.pipe_h, pc.write_ev, &ov, write_start)
			if !ok {
				return false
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

@(private = "file", optimization_mode = "favor_size")
serve_win_read_chunk :: proc(ctx_raw: rawptr, dst: []u8, idle_start: time.Tick) -> (n: int, st: Serve_Read_Status) {
	pc := (^Serve_Win_Pipe_Ctx)(ctx_raw)
	ov := windows.OVERLAPPED{hEvent = pc.read_ev}
	_ = windows.ResetEvent(pc.read_ev)
	got: windows.DWORD
	if !windows.ReadFile(pc.pipe_h, raw_data(dst), windows.DWORD(len(dst)), &got, &ov) {
		err := windows.GetLastError()
		if err == windows.ERROR_BROKEN_PIPE || err == windows.ERROR_NO_DATA {
			return 0, .Eof
		}
		if err != windows.ERROR_IO_PENDING {
			return 0, .Error
		}
		werr: windows.DWORD
		ok: bool
		got, werr, ok = serve_win_wait_overlapped(pc.srv, pc.pipe_h, pc.read_ev, &ov, idle_start)
		if !ok {
			if werr == windows.ERROR_BROKEN_PIPE || werr == windows.ERROR_NO_DATA {
				return 0, .Eof
			}
			return 0, .Error
		}
	}
	if got == 0 {
		return 0, .Eof
	}
	return int(got), .Data
}

@(private = "file", optimization_mode = "favor_size")
serve_win_conn_worker :: proc(th: ^thread.Thread) {
	slot := (^Serve_Conn_Slot)(th.data)
	srv := slot.srv
	pipe_h := windows.HANDLE(slot.handle)
	context.allocator = srv.lalloc

	// LIFO defer order: disconnect+close pipe -> decrement active_conns -> mark slot done.
	// Never call synchronous `FlushFileBuffers` here: responses are already written to the kernel
	// pipe buffer by `serve_win_write_all`, and blocking on an uncooperative client would deadlock
	// worker teardown and server shutdown.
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

	pctx := Serve_Win_Pipe_Ctx{srv = srv, pipe_h = pipe_h, read_ev = read_ev, write_ev = write_ev}
	writer := Serve_Writer{fn = serve_win_write_all, ctx = &pctx}
	serve_conn_read_loop(slot, &writer, serve_win_read_chunk, &pctx)
}

@(private, optimization_mode = "favor_size")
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

	sec, sec_ok := serve_win_make_owner_security(alloc)
	if !sec_ok {
		fmt.wprintf(stderr_w, "stury: error: failed to construct owner-only security descriptor for pipe %s\n", pipe_name)
		return EXIT_RUNTIME
	}
	defer serve_win_owner_security_destroy(&sec)

	// Rely on `FILE_FLAG_FIRST_PIPE_INSTANCE` returning `ERROR_ACCESS_DENIED` atomically
	// when another server already owns this pipe name (never actively connect/probe it).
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

	serve_announce_listening(stderr_w, pipe_name)

	ctrl_state := win_install_ctrl(serve_win_ctrl_handler)
	defer win_restore_ctrl(&ctrl_state, serve_win_ctrl_handler)

	srv: Serve_State
	serve_state_init(&srv, o, alloc)
	defer serve_state_destroy(&srv)

	old_alloc := context.allocator
	context.allocator = srv.lalloc
	defer context.allocator = old_alloc

	invalid_handle := uintptr(windows.INVALID_HANDLE_VALUE)
	slots, slots_ok := serve_alloc_slots(&srv, invalid_handle, stderr_w)
	if !slots_ok {
		windows.CloseHandle(listen_h)
		return EXIT_RUNTIME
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
		serve_shutdown_slots(&srv, slots)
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

	open_next_pipe :: proc(wname: windows.LPCWSTR, sa: windows.LPSECURITY_ATTRIBUTES, ev: windows.HANDLE, ov: ^windows.OVERLAPPED) -> (h: windows.HANDLE, is_conn, is_pending: bool) {
		h = serve_win_create_pipe_instance(wname, sa, first = false)
		if h == windows.INVALID_HANDLE_VALUE { return h, false, false }
		cok: bool
		is_conn, is_pending, cok = start_connect(h, ev, ov)
		if !cok {
			windows.CloseHandle(h)
			return windows.INVALID_HANDLE_VALUE, false, false
		}
		return h, is_conn, is_pending
	}

	{
		is_c, is_p, cok := start_connect(listen_h, connect_ev, &connect_ov)
		if !cok {
			return EXIT_RUNTIME
		}
		connected, connect_pending = is_c, is_p
	}

	last_activity := time.tick_now()

	poll_ms := windows.DWORD(min(max(srv.request_timeout_ms / 2, u64(1)), u64(SERVE_WIN_POLL_MS))) if srv.request_timeout_ms > 0 else windows.DWORD(SERVE_WIN_POLL_MS)

	for !serve_is_stopped() {
		if !serve_loop_tick(&srv, slots, invalid_handle, &last_activity) {
			break
		}

		if listen_h == windows.INVALID_HANDLE_VALUE {
			listen_h, connected, connect_pending = open_next_pipe(wname_ptr, &sec.sa, connect_ev, &connect_ov)
			if listen_h == windows.INVALID_HANDLE_VALUE {
				time.sleep(time.Duration(poll_ms) * time.Millisecond)
				continue
			}
		}

		if !connected && connect_pending {
			wr := windows.WaitForSingleObject(connect_ev, poll_ms)
			if wr == windows.WAIT_TIMEOUT {
				continue
			}
			if wr == windows.WAIT_OBJECT_0 {
				transferred: windows.DWORD
				connect_pending = false
				if windows.GetOverlappedResult(listen_h, &connect_ov, &transferred, false) {
					connected = true
				} else {
					if windows.GetLastError() == SERVE_WIN_ERROR_OPERATION_ABORTED {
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

		slot := serve_find_free_slot(slots)
		if slot == nil {
			time.sleep(time.Duration(SERVE_WIN_POLL_MS) * time.Millisecond)
			continue
		}

		// Create the next listening pipe instance BEFORE handing off `client_h` so there is
		// never a zero-instance gap where concurrent clients observe `ERROR_FILE_NOT_FOUND`.
		client_h := listen_h
		listen_h, connected, connect_pending = open_next_pipe(wname_ptr, &sec.sa, connect_ev, &connect_ov)

		if !serve_spawn_conn(&srv, slot, uintptr(client_h), serve_win_conn_worker, invalid_handle, &last_activity) {
			_ = windows.DisconnectNamedPipe(client_h)
			windows.CloseHandle(client_h)
			continue
		}
	}

	return EXIT_OK
}
