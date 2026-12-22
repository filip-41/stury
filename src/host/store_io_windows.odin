#+build windows
package host

import "base:runtime"
import "core:os"
import "core:strings"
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
	case windows.ERROR_SHARING_VIOLATION, windows.ERROR_LOCK_VIOLATION: return .Busy
	case windows.ERROR_NOT_ENOUGH_MEMORY:                            return .Out_Of_Memory
	}
	return .IO_Failed
}

@(private = "file")
sio_win_has_dot_seg :: proc "contextless" (p: string) -> bool {
	i := 0
	for i < len(p) {
		for i < len(p) && p[i] == '\\' { i += 1 }
		start := i
		for i < len(p) && p[i] != '\\' { i += 1 }
		seg := p[start:i]
		if seg == "." || seg == ".." {
			return true
		}
	}
	return false
}

// Normalizes `'/' -> '\\'` and prepends `\\?\` (or `\\?\UNC\`) for long absolute paths.
@(private = "file")
sio_win_path_w :: proc(path: string, alloc: runtime.Allocator) -> cstring16 {
	norm, nerr := make([]u8, len(path), alloc)
	if nerr != nil { return nil }
	defer delete(norm, alloc)
	for i in 0 ..< len(path) {
		norm[i] = '\\' if path[i] == '/' else path[i]
	}
	s := string(norm)
	prefixed: string
	prefixed_owned := false
	defer if prefixed_owned { delete(prefixed, alloc) }
	if len(s) >= 240 && !strings.has_prefix(s, `\\?\`) && !strings.has_prefix(s, `\\.\`) && !sio_win_has_dot_seg(s) {
		if strings.has_prefix(s, `\\`) {
			p, perr := strings.concatenate({`\\?\UNC\`, s[2:]}, alloc)
			if perr != nil { return nil }
			prefixed = p
			prefixed_owned = true
		} else if len(s) >= 3 && s[1] == ':' && s[2] == '\\' {
			p, perr := strings.concatenate({`\\?\`, s}, alloc)
			if perr != nil { return nil }
			prefixed = p
			prefixed_owned = true
		}
	}
	target := prefixed if prefixed_owned else s
	return windows.utf8_to_wstring(target, alloc)
}

@(private)
sio_sync_dir :: proc(_: string, _: runtime.Allocator) {}

@(private)
sio_atomic_replace :: proc(tmp_path, final_path: string, alloc: runtime.Allocator) -> tape.Store_IO_Error {
	wtmp := sio_win_path_w(tmp_path, alloc)
	if wtmp == nil { return .Out_Of_Memory }
	defer delete(wtmp, alloc)
	wdst := sio_win_path_w(final_path, alloc)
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
	wpath := sio_win_path_w(lock_path, alloc)
	if wpath == nil { return {}, .Out_Of_Memory }
	defer delete(wpath, alloc)

	h := windows.INVALID_HANDLE_VALUE
	if !exclusive {
		// Try read-only first so shared locks succeed on read-only stores; create only on FILE_NOT_FOUND.
		h = windows.CreateFileW(
			wpath,
			windows.GENERIC_READ,
			windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE,
			nil,
			windows.OPEN_EXISTING,
			windows.FILE_ATTRIBUTE_NORMAL,
			nil,
		)
		if h == nil || h == windows.INVALID_HANDLE_VALUE {
			e := windows.GetLastError()
			if e != windows.ERROR_FILE_NOT_FOUND {
				if e == windows.ERROR_PATH_NOT_FOUND { return {}, .Not_Found }
				if e == windows.ERROR_ACCESS_DENIED { return {}, .Permission }
				return {}, .IO_Failed
			}
		}
	}
	if h == nil || h == windows.INVALID_HANDLE_VALUE {
		h = windows.CreateFileW(
			wpath,
			windows.GENERIC_READ | windows.GENERIC_WRITE,
			windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE,
			nil,
			windows.OPEN_ALWAYS,
			windows.FILE_ATTRIBUTE_NORMAL,
			nil,
		)
	}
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
