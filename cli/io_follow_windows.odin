#+build windows
package cli

import "base:runtime"
import "core:os"
import "core:sync"
import "core:sys/windows"
import "core:time"

@(private)
Follow_Sig_State :: struct {
	installed: bool,
}

@(private = "file")
follow_ctrl_handler :: proc "system" (kind: windows.DWORD) -> windows.BOOL {
	if kind != windows.CTRL_C_EVENT && kind != windows.CTRL_BREAK_EVENT {
		return false
	}
	sync.atomic_store(&follow_stop_flag, 1)
	return true
}

@(private)
follow_install_stop_signals :: proc() -> (st: Follow_Sig_State) {
	if windows.SetConsoleCtrlHandler(follow_ctrl_handler, true) {
		st.installed = true
	}
	return st
}

@(private)
follow_restore_stop_signals :: proc(st: ^Follow_Sig_State) {
	if st != nil && st.installed {
		_ = windows.SetConsoleCtrlHandler(follow_ctrl_handler, false)
		st.installed = false
	}
}

@(private)
follow_sleep_poll :: proc(ms: i32) {
	if ms > 0 {
		time.sleep(time.Duration(ms) * time.Millisecond)
	}
}

@(private)
follow_fd_ready :: proc(f: ^os.File, ms: i32) -> (ready, interrupted: bool) {
	held: u32
	h := windows.HANDLE(os.fd(f))
	if !windows.PeekNamedPipe(h, nil, 0, nil, &held, nil) || held > 0 {
		return true, false
	}
	if ms > 0 {
		time.sleep(time.Duration(ms) * time.Millisecond)
		if !windows.PeekNamedPipe(h, nil, 0, nil, &held, nil) || held > 0 {
			return true, false
		}
	}
	return false, false
}

@(private)
follow_fd_identity :: proc(_: ^os.File) -> Follow_File_Id {
	return {}
}

@(private)
follow_path_identity :: proc(_: string, _: runtime.Allocator) -> Follow_File_Id {
	return {}
}

@(private)
follow_is_eintr :: proc(_: os.Error) -> bool {
	return false
}
