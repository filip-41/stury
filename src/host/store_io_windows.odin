#+build windows
package host

import "base:runtime"
import "core:os"
import "core:sys/windows"
import "stury:lib/core/tape"

@(private)
sio_is_eintr :: proc(_: os.Error) -> bool {
	return false
}

@(private)
sio_map_platform_err :: proc "contextless" (pe: os.Platform_Error) -> tape.Store_IO_Error {
	switch windows.DWORD(pe) {
	case windows.ERROR_FILE_NOT_FOUND, windows.ERROR_PATH_NOT_FOUND: return .Not_Found
	case windows.ERROR_ALREADY_EXISTS, windows.ERROR_FILE_EXISTS:    return .Already_Exists
	case windows.ERROR_ACCESS_DENIED:                                return .Permission
	case windows.ERROR_SHARING_VIOLATION:                            return .Busy
	}
	return .IO_Failed
}

@(private)
sio_sync_dir :: proc(_: string, _: runtime.Allocator) {}

@(private)
sio_atomic_replace :: proc(tmp_path, final_path: string, alloc: runtime.Allocator) -> tape.Store_IO_Error {
	wtmp := windows.utf8_to_wstring(tmp_path, alloc)
	if wtmp == nil { return .Out_Of_Memory }
	defer delete(wtmp, alloc)
	wdst := windows.utf8_to_wstring(final_path, alloc)
	if wdst == nil { return .Out_Of_Memory }
	defer delete(wdst, alloc)
	if !windows.MoveFileExW(wtmp, wdst, windows.MOVEFILE_REPLACE_EXISTING | windows.MOVEFILE_WRITE_THROUGH) {
		e := windows.GetLastError()
		if e == windows.ERROR_ACCESS_DENIED { return .Permission }
		if e == windows.ERROR_SHARING_VIOLATION { return .Busy }
		return .IO_Failed
	}
	return .None
}

@(private)
sio_lock_file :: proc(lock_path: string, exclusive: bool, alloc: runtime.Allocator) -> (tok: tape.Store_Lock_Token, err: tape.Store_IO_Error) {
	wpath := windows.utf8_to_wstring(lock_path, alloc)
	if wpath == nil { return {}, .Out_Of_Memory }
	defer delete(wpath, alloc)

	h := windows.CreateFileW(
		wpath,
		windows.GENERIC_READ | windows.GENERIC_WRITE,
		windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE,
		nil,
		windows.OPEN_ALWAYS,
		windows.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	if h == nil || h == windows.INVALID_HANDLE_VALUE {
		e := windows.GetLastError()
		if e == windows.ERROR_FILE_NOT_FOUND || e == windows.ERROR_PATH_NOT_FOUND { return {}, .Not_Found }
		if e == windows.ERROR_ACCESS_DENIED { return {}, .Permission }
		return {}, .IO_Failed
	}

	ov: windows.OVERLAPPED
	flags := windows.LOCKFILE_EXCLUSIVE_LOCK if exclusive else windows.DWORD(0)
	if !windows.LockFileEx(h, flags, 0, 1, 0, &ov) {
		windows.CloseHandle(h)
		return {}, .IO_Failed
	}
	return tape.Store_Lock_Token{handle = u64(uintptr(h)), exclusive = exclusive}, .None
}

@(private)
sio_unlock_file :: proc(tok: tape.Store_Lock_Token) -> tape.Store_IO_Error {
	if tok.handle == 0 {
		return .None
	}
	h := windows.HANDLE(uintptr(tok.handle))
	ov: windows.OVERLAPPED
	_ = windows.UnlockFileEx(h, 0, 1, 0, &ov)
	windows.CloseHandle(h)
	return .None
}
