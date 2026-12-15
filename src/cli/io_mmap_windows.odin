#+build windows
package cli

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sys/windows"

@(private)
stdout_terminal_width :: proc() -> int {
	info: windows.CONSOLE_SCREEN_BUFFER_INFO
	if windows.GetConsoleScreenBufferInfo(windows.HANDLE(os.fd(os.stdout)), &info) {
		cols := int(info.srWindow.Right) - int(info.srWindow.Left) + 1
		if cols > 0 {
			return cols
		}
	}
	return 0
}

@(private)
env_lookup_fast :: proc(key: cstring, alloc: runtime.Allocator) -> (val: string, owned: bool, ok: bool) {
	v, found := os.lookup_env(string(key), alloc)
	return v, found, found
}

@(private)
path_exists_fast :: proc(path: string, _: runtime.Allocator) -> bool {
	return os.exists(path)
}

@(private)
cwd_into_buf :: proc(_: []u8) -> (dir: string, ok: bool) {
	return "", false
}

@(private)
map_readonly_file :: proc(_: string, f: ^os.File, size: int, _: runtime.Allocator) -> (data: []u8, handle: rawptr, ok: bool) {
	if size <= 0 {
		return nil, nil, false
	}
	fh := windows.HANDLE(os.fd(f))
	mh := windows.CreateFileMappingW(fh, nil, windows.PAGE_READONLY, 0, 0, nil)
	if mh == nil {
		return nil, nil, false
	}
	p := windows.MapViewOfFile(mh, windows.FILE_MAP_READ, 0, 0, uint(size))
	if p == nil {
		windows.CloseHandle(mh)
		return nil, nil, false
	}
	return ([^]u8)(p)[:size], rawptr(mh), true
}

@(private)
unmap_readonly_file :: proc(data: []u8, handle: rawptr) {
	if len(data) > 0 {
		_ = windows.UnmapViewOfFile(raw_data(data))
	}
	if handle != nil {
		_ = windows.CloseHandle(windows.HANDLE(handle))
	}
}

@(private)
release_readonly_file_prefix :: proc(_: []u8, _: ^u64, _: u64) {}

@(private)
restore_readonly_file_prefix :: proc(_: []u8, _: u64) {}

@(private)
fd_has_buffered_data :: proc(_: ^os.File) -> bool {
	return false
}

@(private)
open_input_path :: proc(path: string, _: runtime.Allocator) -> (^os.File, os.Error) {
	return os.open(path)
}

@(private)
write_stdout_direct :: proc(_: []u8) -> (bool, os.Error) {
	return false, nil
}

@(private)
sync_parent_dir :: proc(_: string, _: runtime.Allocator) {}

format_os_error :: proc(err: os.Error) -> string {
	if ge, is_ge := err.(os.General_Error); is_ge {
		#partial switch ge {
		case .Broken_Pipe:  return "Broken pipe"
		case .Invalid_File: return "Bad file descriptor"
		}
	}
	return os.error_string(err)
}

@(private = "file")
win_find_pattern :: proc(path: string, alloc: runtime.Allocator) -> (pat: string, err: runtime.Allocator_Error) {
	// `FindFirstFileW` fails past MAX_PATH (260 UTF-16 units) unless prefixed with `\\?\` and `\` separators.
	base := path
	owned_abs := false
	is_ext := strings.has_prefix(path, `\\?\`)
	is_drive := len(path) >= 3 && path[1] == ':' && os.is_path_separator(path[2])
	is_unc := !is_ext && strings.has_prefix(path, `\\`)
	if len(path) >= 200 && !is_ext && !is_drive && !is_unc {
		if abs, aerr := os.get_absolute_path(path, alloc); aerr == nil && len(abs) > 0 {
			base = abs
			owned_abs = true
			is_ext = strings.has_prefix(base, `\\?\`)
			is_drive = len(base) >= 3 && base[1] == ':' && os.is_path_separator(base[2])
			is_unc = !is_ext && strings.has_prefix(base, `\\`)
		}
	}
	defer if owned_abs { delete(base, alloc) }

	needs_prefix := len(base) >= 200 && !is_ext && (is_drive || is_unc)
	sb: strings.Builder
	strings.builder_init_len_cap(&sb, 0, len(base) + 12, alloc) or_return
	defer if err != nil { strings.builder_destroy(&sb) }
	if needs_prefix {
		if is_unc {
			strings.write_string(&sb, `\\?\UNC\`)
			base = base[2:]
		} else {
			strings.write_string(&sb, `\\?\`)
		}
	}
	prev_sep := false
	for i in 0 ..< len(base) {
		b := base[i]
		if needs_prefix && b == '/' {
			b = '\\'
		}
		if needs_prefix && b == '\\' {
			if prev_sep { continue }
			prev_sep = true
		} else {
			prev_sep = false
		}
		strings.write_byte(&sb, b)
	}
	if len(base) == 0 || !os.is_path_separator(base[len(base) - 1]) {
		strings.write_byte(&sb, '\\')
	}
	strings.write_byte(&sb, '*')
	return strings.to_string(sb), nil
}

@(private)
canonical_path_of :: proc(path: string, alloc: runtime.Allocator) -> (real: string, ok: bool) {
	if path == "" || strings.index_byte(path, 0) >= 0 {
		return "", false
	}
	wpath := windows.utf8_to_utf16_alloc(path, alloc)
	if len(wpath) == 0 {
		return "", false
	}
	defer delete(wpath, alloc)
	// Metadata-only handle (`dwDesiredAccess = 0`) resolves symlinks/junctions via
	// `GetFinalPathNameByHandleW` without opening the target for reading.
	share := windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE | windows.FILE_SHARE_DELETE
	h := windows.CreateFileW(windows.wstring(raw_data(wpath)), 0, share, nil, windows.OPEN_EXISTING, windows.FILE_FLAG_BACKUP_SEMANTICS, nil)
	if h == windows.INVALID_HANDLE_VALUE {
		return "", false
	}
	defer windows.CloseHandle(h)

	strip_win_ext_drive :: proc(s: string, alloc: runtime.Allocator) -> (string, bool) {
		if len(s) >= 6 && s[0] == '\\' && s[1] == '\\' && s[2] == '?' && s[3] == '\\' && s[5] == ':' {
			trimmed, cerr := strings.clone(s[4:], alloc)
			delete(s, alloc)
			if cerr != nil {
				return "", false
			}
			return trimmed, true
		}
		return s, true
	}

	FILE_NAME_NORMALIZED :: windows.DWORD(0)

	stack_buf: [512]u16 = ---
	n := windows.GetFinalPathNameByHandleW(h, windows.wstring(raw_data(stack_buf[:])), u32(len(stack_buf)), FILE_NAME_NORMALIZED)
	if n == 0 {
		return "", false
	}
	if int(n) < len(stack_buf) {
		s, err := windows.utf16_to_utf8_alloc(stack_buf[:n], alloc)
		if err != nil || s == "" {
			delete(s, alloc)
			return "", false
		}
		return strip_win_ext_drive(s, alloc)
	}
	heap_buf, herr := make([]u16, int(n) + 1, alloc)
	if herr != nil {
		return "", false
	}
	defer delete(heap_buf, alloc)
	n2 := windows.GetFinalPathNameByHandleW(h, windows.wstring(raw_data(heap_buf)), u32(len(heap_buf)), FILE_NAME_NORMALIZED)
	if n2 == 0 || int(n2) >= len(heap_buf) {
		return "", false
	}
	s, err := windows.utf16_to_utf8_alloc(heap_buf[:n2], alloc)
	if err != nil || s == "" {
		delete(s, alloc)
		return "", false
	}
	return strip_win_ext_drive(s, alloc)
}

@(private)
walk_list_dir :: proc(path: string, alloc: runtime.Allocator) -> (entries: [dynamic]Walk_Dir_Entry, err: os.Error) {
	pat, perr := win_find_pattern(path, alloc)
	if perr != nil {
		return nil, perr
	}
	defer delete(pat, alloc)
	wbuf := windows.utf8_to_utf16_alloc(pat, alloc)
	if len(wbuf) == 0 {
		return nil, os.General_Error.Invalid_Path
	}
	defer delete(wbuf, alloc)

	data: windows.WIN32_FIND_DATAW
	h := windows.FindFirstFileW(windows.wstring(raw_data(wbuf)), &data)
	if h == windows.INVALID_HANDLE_VALUE {
		werr := windows.GetLastError()
		if werr == windows.ERROR_FILE_NOT_FOUND || werr == windows.ERROR_NO_MORE_FILES {
			return make([dynamic]Walk_Dir_Entry, alloc), nil
		}
		return nil, os.Platform_Error(i32(werr))
	}
	defer windows.FindClose(h)

	entries = make([dynamic]Walk_Dir_Entry, alloc)
	for {
		nlen := 0
		for nlen < len(data.cFileName) && data.cFileName[nlen] != 0 {
			nlen += 1
		}
		is_dot := (nlen == 1 && data.cFileName[0] == '.') || (nlen == 2 && data.cFileName[0] == '.' && data.cFileName[1] == '.')
		if !is_dot {
			attrs := data.dwFileAttributes
			// Skip all reparse points (symlinks, NTFS junctions, mount points) to avoid directory cycles.
			if attrs & (windows.FILE_ATTRIBUTE_REPARSE_POINT | windows.FILE_ATTRIBUTE_DEVICE) == 0 {
				kind := Walk_Entry_Kind.Dir if (attrs & windows.FILE_ATTRIBUTE_DIRECTORY != 0) else Walk_Entry_Kind.File
				name, uerr := windows.utf16_to_utf8_alloc(data.cFileName[:nlen], alloc)
				if uerr != nil {
					for item in entries { delete(item.name, alloc) }
					delete(entries)
					return nil, uerr
				}
				append(&entries, Walk_Dir_Entry{name = name, kind = kind})
			}
		}
		if !windows.FindNextFileW(h, &data) {
			werr := windows.GetLastError()
			if werr != windows.ERROR_NO_MORE_FILES {
				for item in entries { delete(item.name, alloc) }
				delete(entries)
				return nil, os.Platform_Error(i32(werr))
			}
			break
		}
	}
	return entries, nil
}
