#+build darwin, linux, freebsd, openbsd, netbsd
package host

import "base:runtime"
import "core:c"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "stury:lib/core/tape"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	flock :: proc(fd: c.int, operation: c.int) -> c.int ---
}

@(private = "file")
FLOCK_SH :: c.int(1)
@(private = "file")
FLOCK_EX :: c.int(2)
@(private = "file")
FLOCK_UN :: c.int(8)

@(private)
sio_is_eintr :: proc(err: os.Error) -> bool {
	if pe, ok := err.(os.Platform_Error); ok {
		return posix.Errno(i32(pe)) == .EINTR
	}
	return false
}

@(private)
sio_map_platform_err :: proc "contextless" (pe: os.Platform_Error) -> tape.Store_IO_Error {
	#partial switch posix.Errno(i32(pe)) {
	case .ENOENT:          return .Not_Found
	case .EEXIST:          return .Already_Exists
	case .EACCES, .EPERM:  return .Permission
	case .ENOTDIR:         return .Not_Dir
	case .EISDIR:          return .Is_Dir
	case .EBUSY, .EAGAIN:  return .Busy
	}
	return .IO_Failed
}

@(private)
sio_sync_dir :: proc(dir: string, alloc: runtime.Allocator) {
	cdir, cerr := strings.clone_to_cstring(dir, alloc)
	if cerr != nil {
		return
	}
	defer delete(cdir, alloc)
	dfd: posix.FD
	for {
		dfd = posix.open(cdir, {.DIRECTORY, .CLOEXEC})
		if dfd >= 0 || posix.errno() != .EINTR {
			break
		}
	}
	if dfd < 0 {
		return
	}
	for {
		if posix.fsync(dfd) == .OK || posix.errno() != .EINTR {
			break
		}
	}
	posix.close(dfd)
}

@(private)
sio_atomic_replace :: proc(tmp_path, final_path: string, _: runtime.Allocator) -> tape.Store_IO_Error {
	if rerr := os.rename(tmp_path, final_path); rerr != nil {
		return sio_map_os_err(rerr)
	}
	return .None
}

// Opens `<root>/LOCK` (creating it once if absent; never unlinked) and acquires `flock`
// `LOCK_SH` or `LOCK_EX` on the fresh open file description.
@(private)
sio_lock_file :: proc(lock_path: string, exclusive: bool, alloc: runtime.Allocator) -> (tok: tape.Store_Lock_Token, err: tape.Store_IO_Error) {
	cpath, cerr := strings.clone_to_cstring(lock_path, alloc)
	if cerr != nil {
		return {}, .Out_Of_Memory
	}
	defer delete(cpath, alloc)

	mode := posix.mode_t{.IRUSR, .IWUSR, .IRGRP, .IROTH}
	fd := posix.FD(-1)
	if !exclusive {
		// Try read-only first so shared locks succeed on read-only stores; create only on ENOENT.
		for {
			fd = posix.open(cpath, {.CLOEXEC})
			if fd >= 0 || posix.errno() != .EINTR {
				break
			}
		}
		if fd < 0 {
			e := posix.errno()
			if e != .ENOENT {
				if e == .EACCES || e == .EPERM { return {}, .Permission }
				return {}, .IO_Failed
			}
		}
	}
	if fd < 0 {
		for {
			fd = posix.open(cpath, {.RDWR, .CREAT, .CLOEXEC}, mode)
			if fd >= 0 || posix.errno() != .EINTR {
				break
			}
		}
	}
	if fd < 0 {
		e := posix.errno()
		if e == .ENOENT { return {}, .Not_Found }
		if e == .EACCES || e == .EPERM { return {}, .Permission }
		return {}, .IO_Failed
	}

	op := FLOCK_EX if exclusive else FLOCK_SH
	for {
		if flock(c.int(fd), op) == 0 {
			return tape.Store_Lock_Token{handle = u64(int(fd) + 1), exclusive = exclusive}, .None
		}
		e := posix.errno()
		if e == .EINTR {
			continue
		}
		posix.close(fd)
		return {}, .IO_Failed
	}
}

@(private)
sio_unlock_file :: proc(tok: tape.Store_Lock_Token) -> tape.Store_IO_Error {
	if tok.handle == 0 {
		return .None
	}
	fd := posix.FD(int(tok.handle) - 1)
	_ = flock(c.int(fd), FLOCK_UN)
	posix.close(fd)
	return .None
}
