#+build !darwin
#+build !linux
#+build !freebsd
#+build !openbsd
#+build !netbsd
package cli

import "base:runtime"
import "core:os"
import "core:time"

// Shared fallback implementations for non-Unix targets (Windows, WASI, etc.).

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
	return format_os_error_common(err)
}

@(private, optimization_mode = "favor_size")
follow_sleep_poll :: proc(ms: i32) {
	if ms > 0 {
		time.sleep(time.Duration(ms) * time.Millisecond)
	}
}

@(private)
os_is_eintr :: proc(_: os.Error) -> bool {
	return false
}

@(private)
follow_is_named_fifo :: proc(_: string, _: ^os.File) -> bool {
	return false
}
