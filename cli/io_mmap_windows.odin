#+build windows
package cli

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sys/windows"

@(private)
map_readonly_file :: proc(f: ^os.File, size: int) -> (data: []u8, handle: rawptr, ok: bool) {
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

@(private)
walk_list_dir :: proc(path: string, alloc: runtime.Allocator) -> (entries: [dynamic]Walk_Dir_Entry, err: os.Error) {
	infos, rerr := os.read_all_directory_by_path(path, alloc)
	if rerr != nil {
		return nil, rerr
	}
	defer os.file_info_slice_delete(infos, alloc)
	entries = make([dynamic]Walk_Dir_Entry, 0, len(infos), alloc)
	for fi in infos {
		kind := Walk_Entry_Kind.Other
		#partial switch fi.type {
		case .Regular:   kind = .File
		case .Directory: kind = .Dir
		}
		if kind == .Other {
			continue
		}
		cloned, aerr := strings.clone(fi.name, alloc)
		if aerr != nil {
			for item in entries { delete(item.name, alloc) }
			delete(entries)
			return nil, aerr
		}
		append(&entries, Walk_Dir_Entry{name = cloned, kind = kind})
	}
	return entries, nil
}
