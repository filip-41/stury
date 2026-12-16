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

// Fallback platform shims for non-Unix, non-Windows targets (e.g. WASI).

@(private)
stdout_terminal_width :: proc() -> int { return 0 }

@(private)
map_readonly_file :: proc(_: string, _: ^os.File, _: int, _: runtime.Allocator) -> (data: []u8, handle: rawptr, ok: bool) {
	return nil, nil, false
}

@(private)
unmap_readonly_file :: proc(_: []u8, _: rawptr) {}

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
		case .Regular:      kind = .File
		case .Directory:    kind = .Dir
		case .Undetermined: kind = .Unknown
		}
		if kind == .Other {
			continue
		}
		cloned, aerr := strings.clone(fi.name, alloc)
		if aerr == nil { _, aerr = append(&entries, Walk_Dir_Entry{name = cloned, kind = kind}) }
		if aerr != nil {
			delete(cloned, alloc)
			walk_entries_delete(&entries, alloc)
			return nil, aerr
		}
	}
	return entries, nil
}

@(private)
Stop_Sig_State :: struct {}

@(private)
follow_install_stop_signals :: proc() -> Stop_Sig_State { return {} }

@(private)
follow_restore_stop_signals :: proc(_: ^Stop_Sig_State) {}

@(private)
follow_fd_ready :: proc(_: ^os.File, ms: i32) -> (ready, interrupted: bool) {
	follow_sleep_poll(ms)
	return true, false
}

@(private)
fd_identity :: proc(_: ^os.File) -> File_Identity { return {} }

@(private)
path_identity :: proc(_: string, _: runtime.Allocator) -> File_Identity { return {} }

@(private)
stdin_is_null_device :: proc(_: ^os.File) -> bool { return false }
