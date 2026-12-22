#+build !darwin
#+build !linux
#+build !freebsd
#+build !openbsd
#+build !netbsd
#+build !windows
package host

import "base:runtime"
import "core:os"
import "stury:lib/core/tape"

@(private)
sio_is_eintr :: proc(_: os.Error) -> bool {
	return false
}

@(private)
sio_map_platform_err :: proc "contextless" (_: os.Platform_Error) -> tape.Store_IO_Error {
	return .IO_Failed
}

@(private)
sio_sync_dir :: proc(_: string, _: runtime.Allocator) {}

@(private)
sio_atomic_replace :: proc(tmp_path, final_path: string, _: runtime.Allocator) -> tape.Store_IO_Error {
	if rerr := os.rename(tmp_path, final_path); rerr != nil {
		return sio_map_os_err(rerr)
	}
	return .None
}

@(private)
sio_lock_file :: proc(_: string, exclusive: bool, _: runtime.Allocator) -> (tok: tape.Store_Lock_Token, err: tape.Store_IO_Error) {
	return tape.Store_Lock_Token{handle = 1, exclusive = exclusive}, .None
}

@(private)
sio_unlock_file :: proc(_: tape.Store_Lock_Token) -> tape.Store_IO_Error {
	return .None
}
