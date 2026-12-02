#+build darwin, linux, freebsd, openbsd, netbsd
package cli

import "base:runtime"
import "core:c"
import "core:os"
import "core:strings"
import "core:sys/posix"

@(private)
map_readonly_file :: proc(f: ^os.File, size: int) -> (data: []u8, handle: rawptr, ok: bool) {
	if size <= 0 {
		return nil, nil, false
	}
	fd := posix.FD(os.fd(f))
	p := posix.mmap(nil, c.size_t(size), {.READ}, {.PRIVATE}, fd, 0)
	if p == nil || p == posix.MAP_FAILED {
		return nil, nil, false
	}
	_ = posix.posix_madvise(p, c.size_t(size), .SEQUENTIAL)
	return ([^]u8)(p)[:size], nil, true
}

@(private)
unmap_readonly_file :: proc(data: []u8, _: rawptr) {
	if len(data) == 0 {
		return
	}
	_ = posix.munmap(raw_data(data), c.size_t(len(data)))
}

// Opens a path for reading, handling pipes/sockets reached via `/dev/stdin` or `/dev/fd/N`
// where `core:os.open` fails with `Invalid_File` on macOS (`F_GETPATH`).
@(private)
open_input_path :: proc(path: string, alloc: runtime.Allocator) -> (f: ^os.File, err: os.Error) {
	if !strings.has_prefix(path, "/dev/") {
		return os.open(path)
	}
	cpath, cerr := strings.clone_to_cstring(path, alloc)
	if cerr != nil {
		return nil, cerr
	}
	defer delete(cpath, alloc)
	st: posix.stat_t
	if posix.stat(cpath, &st) != .OK || !(posix.S_ISFIFO(st.st_mode) || posix.S_ISSOCK(st.st_mode)) {
		f, err = os.open(path)
		if err != os.General_Error.Invalid_File {
			return f, err
		}
	}
	fd := posix.open(cpath, {.NOCTTY, .CLOEXEC})
	if fd < 0 {
		return nil, os.Platform_Error(i32(posix.errno()))
	}
	if f, err = os.open("/dev/null"); err != nil {
		posix.close(fd)
		return nil, err
	}
	target := posix.FD(os.fd(f))
	if posix.dup2(fd, target) < 0 {
		err = os.Platform_Error(i32(posix.errno()))
		os.close(f)
		f = nil
	} else {
		_ = posix.fcntl(target, .SETFD, i32(posix.FD_CLOEXEC))
	}
	posix.close(fd)
	return f, err
}

// Writes all of `p` directly to `STDOUT_FILENO`, retrying `EINTR` and polling on `EAGAIN`/`EWOULDBLOCK`.
@(private)
write_stdout_direct :: proc(p: []u8) -> (handled: bool, err: os.Error) {
	rem := p
	for len(rem) > 0 {
		n := posix.write(posix.STDOUT_FILENO, raw_data(rem), c.size_t(min(len(rem), 1 << 30)))
		if n > 0 {
			rem = rem[n:]
			continue
		}
		e := posix.errno() if n < 0 else posix.Errno.EIO
		#partial switch e {
		case .EINTR:
		case .EAGAIN:
			fd := posix.pollfd{fd = posix.STDOUT_FILENO, events = {.OUT}}
			_ = posix.poll(&fd, 1, -1)
		case .EPIPE:
			posix.raise(.SIGPIPE)
			return true, os.Platform_Error(i32(e))
		case:
			return true, os.Platform_Error(i32(e))
		}
	}
	return true, nil
}

@(private)
sync_parent_dir :: proc(dir: string, alloc: runtime.Allocator) {
	cdir, cerr := strings.clone_to_cstring(dir, alloc)
	if cerr != nil {
		return
	}
	defer delete(cdir, alloc)
	dfd := posix.open(cdir, {.DIRECTORY, .CLOEXEC})
	if dfd < 0 {
		return
	}
	_ = posix.fsync(dfd)
	posix.close(dfd)
}

format_os_error :: proc(err: os.Error) -> string {
	if pe, is_pe := err.(os.Platform_Error); is_pe {
		if s := posix.strerror(posix.Errno(i32(pe))); s != nil {
			return string(s)
		}
	}
	if ge, is_ge := err.(os.General_Error); is_ge {
		#partial switch ge {
		case .Broken_Pipe:  return "Broken pipe"
		case .Invalid_File: return "Bad file descriptor"
		}
	}
	return os.error_string(err)
}
