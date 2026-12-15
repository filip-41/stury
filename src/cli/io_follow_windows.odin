#+build windows
package cli

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/windows"
import "core:time"

@(private)
Follow_Sig_State :: struct {
	installed: bool,
}

@(private = "file", optimization_mode = "favor_size")
follow_ctrl_handler :: proc "system" (kind: windows.DWORD) -> windows.BOOL {
	if kind != windows.CTRL_C_EVENT && kind != windows.CTRL_BREAK_EVENT {
		return false
	}
	sync.atomic_store(&follow_stop_flag, 1)
	return true
}

@(private, optimization_mode = "favor_size")
follow_install_stop_signals :: proc() -> (st: Follow_Sig_State) {
	if windows.SetConsoleCtrlHandler(follow_ctrl_handler, true) {
		st.installed = true
	}
	return st
}

@(private, optimization_mode = "favor_size")
follow_restore_stop_signals :: proc(st: ^Follow_Sig_State) {
	if st != nil && st.installed {
		_ = windows.SetConsoleCtrlHandler(follow_ctrl_handler, false)
		st.installed = false
	}
}

@(private, optimization_mode = "favor_size")
follow_sleep_poll :: proc(ms: i32) {
	if ms > 0 {
		time.sleep(time.Duration(ms) * time.Millisecond)
	}
}

@(private, optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
follow_handle_identity :: proc(h: windows.HANDLE) -> Follow_File_Id {
	if h == nil || h == windows.INVALID_HANDLE_VALUE {
		return {}
	}
	info: windows.BY_HANDLE_FILE_INFORMATION
	if !windows.GetFileInformationByHandle(h, &info) {
		return {}
	}
	return {
		dev   = u64(info.dwVolumeSerialNumber),
		ino   = (u64(info.nFileIndexHigh) << 32) | u64(info.nFileIndexLow),
		valid = true,
	}
}

@(private, optimization_mode = "favor_size")
follow_fd_identity :: proc(f: ^os.File) -> Follow_File_Id {
	if f == nil {
		return {}
	}
	return follow_handle_identity(windows.HANDLE(os.fd(f)))
}

@(private, optimization_mode = "favor_size")
follow_path_identity :: proc(path: string, alloc: runtime.Allocator) -> Follow_File_Id {
	if path == "" || strings.index_byte(path, 0) >= 0 {
		return {}
	}
	wbuf := windows.utf8_to_utf16_alloc(path, alloc)
	if len(wbuf) == 0 {
		return {}
	}
	defer delete(wbuf, alloc)
	share := windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE | windows.FILE_SHARE_DELETE
	h := windows.CreateFileW(
		windows.wstring(raw_data(wbuf)),
		windows.FILE_READ_ATTRIBUTES,
		share,
		nil,
		windows.OPEN_EXISTING,
		windows.FILE_FLAG_BACKUP_SEMANTICS,
		nil,
	)
	if h == windows.INVALID_HANDLE_VALUE {
		return {}
	}
	defer windows.CloseHandle(h)
	return follow_handle_identity(h)
}

@(private, optimization_mode = "favor_size")
follow_is_eintr :: proc(_: os.Error) -> bool {
	return false
}

@(private, optimization_mode = "favor_size")
follow_is_named_fifo :: proc(_: string, _: ^os.File) -> bool {
	return false
}

@(private, optimization_mode = "favor_size")
stdin_is_null_device :: proc(f: ^os.File) -> bool {
	if f == nil {
		return false
	}
	h := windows.HANDLE(os.fd(f))
	if h == nil || h == windows.INVALID_HANDLE_VALUE {
		return false
	}
	if windows.GetFileType(h) != windows.FILE_TYPE_CHAR {
		return false
	}
	mode: windows.DWORD
	return !windows.GetConsoleMode(h, &mode)
}
