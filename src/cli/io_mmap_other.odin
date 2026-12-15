#+build !darwin
#+build !linux
#+build !freebsd
#+build !openbsd
#+build !netbsd
#+build !windows
package cli

import "base:runtime"
import "core:os"
import "core:strings"

@(private)
stdout_terminal_width :: proc() -> int {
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
map_readonly_file :: proc(_: string, _: ^os.File, _: int, _: runtime.Allocator) -> (data: []u8, handle: rawptr, ok: bool) {
	return nil, nil, false
}

@(private)
unmap_readonly_file :: proc(_: []u8, _: rawptr) {}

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

@(private)
canonical_path_of :: proc(path: string, alloc: runtime.Allocator) -> (real: string, ok: bool) {
	if path == "" || strings.index_byte(path, 0) >= 0 {
		return "", false
	}
	if ap, aerr := os.get_absolute_path(path, alloc); aerr == nil && ap != "" {
		return ap, true
	}
	return "", false
}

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
