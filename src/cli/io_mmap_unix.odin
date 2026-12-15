#+build darwin, linux, freebsd, openbsd, netbsd
package cli

import "base:runtime"
import "core:c"
import "core:os"
import "core:strings"
import "core:sys/posix"

when ODIN_OS == .Darwin {
	foreign import _cli_libc "system:System"
} else {
	foreign import _cli_libc "system:c"
}

@(private = "file")
foreign _cli_libc {
	@(link_name = "ioctl")
	_cli_ioctl :: proc "c" (fd: c.int, request: c.ulong, #c_vararg args: ..any) -> c.int ---
}

when ODIN_OS == .Linux {
	@(private = "file")
	_MADV_DONTNEED :: c.int(4)

	@(private = "file")
	foreign _cli_libc {
		@(link_name = "madvise")
		_cli_madvise :: proc "c" (addr: rawptr, length: c.size_t, advice: c.int) -> c.int ---
	}
}

@(private = "file")
_Winsize :: struct {
	ws_row:    u16,
	ws_col:    u16,
	ws_xpixel: u16,
	ws_ypixel: u16,
}

@(private = "file")
_TIOCGWINSZ :: c.ulong(0x40087468) when (ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD) else c.ulong(0x5413)

@(private)
stdout_terminal_width :: proc() -> int {
	ws: _Winsize
	if _cli_ioctl(c.int(posix.STDOUT_FILENO), _TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 {
		return int(ws.ws_col)
	}
	return 0
}

// Fast environment lookup via `getenv`: returns a borrowed view (`owned = false`) without
// initializing `core:os`'s 4 MiB temp arena on startup.
@(private)
env_lookup_fast :: proc(key: cstring, _: runtime.Allocator) -> (val: string, owned: bool, ok: bool) {
	p := posix.getenv(key)
	if p == nil {
		return "", false, false
	}
	return string(p), false, true
}

// Fast existence check via stack-buffered `stat`, avoiding `core:os`'s 4 MiB temp arena on startup.
@(private)
path_exists_fast :: proc(path: string, _: runtime.Allocator) -> bool {
	if path == "" || strings.index_byte(path, 0) >= 0 {
		return false
	}
	buf: [4096]u8 = ---
	if len(path) < len(buf) {
		copy(buf[:], path)
		buf[len(path)] = 0
		st: posix.stat_t = ---
		return posix.stat(cstring(&buf[0]), &st) == .OK
	}
	return os.exists(path)
}

// Writes the current working directory into `buf` without touching `core:os`'s temp arena.
@(private)
cwd_into_buf :: proc(buf: []u8) -> (dir: string, ok: bool) {
	if len(buf) == 0 {
		return "", false
	}
	if posix.getcwd(raw_data(buf), len(buf)) == nil {
		return "", false
	}
	return string(cstring(raw_data(buf))), true
}

@(private = "file")
unix_page_size :: proc() -> int {
	p := posix.sysconf(._PAGESIZE)
	return int(p) if p > 0 else 4096
}

@(private)
map_readonly_file :: proc(path: string, f: ^os.File, size: int, alloc: runtime.Allocator) -> (data: []u8, handle: rawptr, ok: bool) {
	if size <= 0 {
		return nil, nil, false
	}
	when ODIN_OS == .Linux {
		_ = f
		if path == "" || strings.index_byte(path, 0) >= 0 {
			return nil, nil, false
		}
		stack_buf: [1024]u8 = ---
		cpath: cstring
		owned_cpath: cstring
		if len(path) < len(stack_buf) {
			copy(stack_buf[:], path)
			stack_buf[len(path)] = 0
			cpath = cstring(&stack_buf[0])
		} else {
			cerr: runtime.Allocator_Error
			owned_cpath, cerr = strings.clone_to_cstring(path, alloc)
			if cerr != nil {
				return nil, nil, false
			}
			cpath = owned_cpath
		}
		defer if owned_cpath != nil { delete(owned_cpath, alloc) }

		// Open and close via libc so TSan sees a balanced fd lifecycle around `mmap`.
		pfd := posix.open(cpath, {.NOCTTY, .CLOEXEC})
		if pfd < 0 {
			return nil, nil, false
		}
		defer posix.close(pfd)

		st: posix.stat_t = ---
		if posix.fstat(pfd, &st) != .OK || !posix.S_ISREG(st.st_mode) || int(st.st_size) != size {
			return nil, nil, false
		}
		p := posix.mmap(nil, c.size_t(size), {.READ}, {.PRIVATE}, pfd, 0)
		if p == nil || p == posix.MAP_FAILED {
			return nil, nil, false
		}
		_ = posix.posix_madvise(p, c.size_t(size), .SEQUENTIAL)
		return ([^]u8)(p)[:size], nil, true
	} else {
		_ = path
		_ = alloc
		fd := posix.FD(os.fd(f))
		p := posix.mmap(nil, c.size_t(size), {.READ}, {.PRIVATE}, fd, 0)
		if p == nil || p == posix.MAP_FAILED {
			return nil, nil, false
		}
		_ = posix.posix_madvise(p, c.size_t(size), .SEQUENTIAL)
		return ([^]u8)(p)[:size], nil, true
	}
}

@(private)
unmap_readonly_file :: proc(data: []u8, _: rawptr) {
	if len(data) == 0 {
		return
	}
	_ = posix.munmap(rawptr(raw_data(data)), c.size_t(len(data)))
}

// Drops RSS for page-aligned consumed prefixes once at least `MMAP_RELEASE_STEP` new bytes are dead.
// Darwin uses `mprotect(PROT_NONE)` (restored on error/fallback); Linux uses `madvise(MADV_DONTNEED)`
// directly so prefix pages can still re-fault cleanly without revoking read permissions.
@(private)
release_readonly_file_prefix :: proc(data: []u8, prev_released: ^u64, upto: u64) {
	if prev_released == nil || len(data) == 0 {
		return
	}
	prev := prev_released^
	if upto <= prev || upto - prev < MMAP_RELEASE_STEP {
		return
	}
	page := u64(unix_page_size())
	from := ((prev + page - 1) / page) * page
	capped := min(upto, u64(len(data)))
	to := (capped / page) * page
	if to <= from {
		return
	}
	p := raw_data(data[from:])
	n := c.size_t(to - from)
	when ODIN_OS == .Darwin {
		_ = posix.mprotect(p, n, {})
	} else when ODIN_OS == .Linux {
		_ = _cli_madvise(p, n, _MADV_DONTNEED)
	}
	prev_released^ = to
}

@(private)
restore_readonly_file_prefix :: proc(data: []u8, released: u64) {
	when ODIN_OS == .Darwin {
		if released == 0 || len(data) == 0 {
			return
		}
		n := min(released, u64(len(data)))
		_ = posix.mprotect(raw_data(data), c.size_t(n), {.READ})
	}
}

when ODIN_OS != .Linux {
	@(private)
	fd_has_buffered_data :: proc(f: ^os.File) -> bool {
		if f == nil {
			return false
		}
		pfd := posix.pollfd{fd = posix.FD(os.fd(f)), events = {.IN}}
		r := posix.poll(&pfd, 1, 0)
		return r > 0 && (.IN in pfd.revents || .HUP in pfd.revents)
	}
}

// Opens a path for reading, handling pipes/sockets reached via `/dev/stdin` or `/dev/fd/N`
// where `core:os.open` fails with `Invalid_File` on macOS (`F_GETPATH`).
@(private)
open_input_path :: proc(path: string, alloc: runtime.Allocator) -> (f: ^os.File, err: os.Error) {
	when ODIN_OS == .Linux {
		_ = alloc
		return os.open(path)
	} else {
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

@(private)
canonical_path_of :: proc(path: string, alloc: runtime.Allocator) -> (real: string, ok: bool) {
	if path == "" || strings.index_byte(path, 0) >= 0 {
		return "", false
	}
	// Resolve symlinks before opening the target (`os.get_absolute_path` uses `realpath` / `O_PATH`,
	// never `open(O_RDONLY)` on untrusted targets).
	if ap, aerr := os.get_absolute_path(path, alloc); aerr == nil && ap != "" {
		return ap, true
	}
	return "", false
}

@(private)
walk_list_dir :: proc(path: string, alloc: runtime.Allocator) -> (entries: [dynamic]Walk_Dir_Entry, err: os.Error) {
	cpath, cerr := strings.clone_to_cstring(path, alloc)
	if cerr != nil {
		return nil, cerr
	}
	defer delete(cpath, alloc)
	dir := posix.opendir(cpath)
	if dir == nil {
		return nil, os.Platform_Error(i32(posix.errno()))
	}
	defer posix.closedir(dir)
	entries = make([dynamic]Walk_Dir_Entry, alloc)
	for {
		posix.set_errno(.NONE)
		e := posix.readdir(dir)
		if e == nil {
			if errno := posix.errno(); errno != .NONE {
				for item in entries { delete(item.name, alloc) }
				delete(entries)
				return nil, os.Platform_Error(i32(errno))
			}
			return entries, nil
		}
		name := string(cstring(raw_data(e.d_name[:])))
		if name == "." || name == ".." {
			continue
		}
		kind := Walk_Entry_Kind.Other
		#partial switch e.d_type {
		case .REG:     kind = .File
		case .DIR:     kind = .Dir
		case .UNKNOWN: kind = .Unknown
		}
		if kind == .Other {
			continue
		}
		cloned, aerr := strings.clone(name, alloc)
		if aerr != nil {
			for item in entries { delete(item.name, alloc) }
			delete(entries)
			return nil, aerr
		}
		append(&entries, Walk_Dir_Entry{name = cloned, kind = kind})
	}
}
