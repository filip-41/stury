#+build !darwin
#+build !linux
#+build !freebsd
#+build !openbsd
#+build !netbsd
#+build !windows
package cli

import "base:runtime"
import "core:os"
import "core:time"

@(private)
Follow_Sig_State :: struct {}

@(private)
follow_install_stop_signals :: proc() -> Follow_Sig_State {
	return {}
}

@(private)
follow_restore_stop_signals :: proc(_: ^Follow_Sig_State) {}

@(private)
follow_sleep_poll :: proc(ms: i32) {
	if ms > 0 {
		time.sleep(time.Duration(ms) * time.Millisecond)
	}
}

@(private)
follow_fd_ready :: proc(_: ^os.File, ms: i32) -> (ready, interrupted: bool) {
	if ms > 0 {
		time.sleep(time.Duration(ms) * time.Millisecond)
	}
	return true, false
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

@(private)
follow_is_named_fifo :: proc(_: string, _: ^os.File) -> bool {
	return false
}

@(private)
stdin_is_null_device :: proc(_: ^os.File) -> bool {
	return false
}
