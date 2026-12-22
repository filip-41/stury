package host

import "base:runtime"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Native OS `tape.Store_IO` implementation for `stury db` directory-backed stores.
//
// Crash-safety & concurrency invariants:
// - `LOCK` is created once during store initialization and never unlinked (`remove` refuses `"LOCK"`).
// - Each `lock_shared` / `lock_exclusive` opens a fresh handle to `<root>/LOCK` and applies
//   `flock` (`LOCK_SH`/`LOCK_EX`) on POSIX or `LockFileEx` on Windows, safe across both threads
//   and separate processes.
// - `write_new` creates an immutable file (`O_EXCL`), writes all bytes, `fsync`s, closes, and
//   `fsync`s its parent directory on POSIX.
// - `write_atomic` creates a unique temp file in the same directory, writes, `fsync`s, closes,
//   atomically replaces target (`rename` / `MoveFileExW(MOVEFILE_REPLACE_EXISTING)`), and `fsync`s
//   the parent directory on POSIX.

OS_Store_IO :: struct {
	root:      string,
	allocator: runtime.Allocator,
}

// Initializes `s` for directory `root_dir` and returns a `tape.Store_IO` vtable bound to `s`.
// `s` must remain pinned in memory until `os_store_io_destroy(s)` is called.
@(require_results)
os_store_io_init :: proc(s: ^OS_Store_IO, root_dir: string, allocator := context.allocator) -> (vtable: tape.Store_IO, err: tape.Store_IO_Error) {
	if s == nil || len(root_dir) == 0 {
		return {}, .Invalid_Path
	}
	trimmed := strings.trim_right(root_dir, "/\\")
	if len(trimmed) == 0 {
		trimmed = root_dir
	} else if len(trimmed) == 2 && trimmed[1] == ':' && len(root_dir) > 2 {
		// Preserve trailing separator on Windows drive roots (`C:\` / `C:/`).
		trimmed = root_dir[:3]
	}
	cl, cerr := strings.clone(trimmed, allocator)
	if cerr != nil {
		return {}, .Out_Of_Memory
	}
	s^ = {
		root      = cl,
		allocator = allocator,
	}
	return os_store_io_vtable(s), .None
}

os_store_io_destroy :: proc(s: ^OS_Store_IO) {
	if s == nil {
		return
	}
	if len(s.root) > 0 {
		delete(s.root, s.allocator)
	}
	s^ = {}
}

@(require_results)
os_store_io_vtable :: proc "contextless" (s: ^OS_Store_IO) -> tape.Store_IO {
	return tape.Store_IO {
		ctx            = s,
		read_file      = os_sio_read_file,
		write_new      = os_sio_write_new,
		write_atomic   = os_sio_write_atomic,
		remove         = os_sio_remove,
		list_dir       = os_sio_list_dir,
		stat_path      = os_sio_stat_path,
		mkdir_all      = os_sio_mkdir_all,
		lock_shared    = os_sio_lock_shared,
		lock_exclusive = os_sio_lock_exclusive,
		unlock         = os_sio_unlock,
	}
}

@(private)
sio_map_os_err :: proc "contextless" (err: os.Error) -> tape.Store_IO_Error {
	if err == nil {
		return .None
	}
	#partial switch e in err {
	case os.General_Error:
		#partial switch e {
		case .Not_Exist:    return .Not_Found
		case .Exist:        return .Already_Exists
		case .Invalid_Path: return .Invalid_Path
		case .Invalid_Dir:  return .Not_Dir
		case .Is_Dir:       return .Is_Dir
		case .Timeout:      return .Busy
		}
	case os.Platform_Error:
		return sio_map_platform_err(e)
	case io.Error:
		#partial switch e {
		case .Permission_Denied: return .Permission
		case .Unsupported:       return .Unsupported
		}
	case runtime.Allocator_Error:
		return .Out_Of_Memory
	}
	return .IO_Failed
}

@(private)
sio_join_path :: proc(s: ^OS_Store_IO, rel: string, allow_empty: bool, alloc: runtime.Allocator) -> (full: string, err: tape.Store_IO_Error) {
	if s == nil || len(s.root) == 0 || !tape.store_rel_path_valid(rel, allow_empty) {
		return "", .Invalid_Path
	}
	if len(rel) == 0 {
		cl, cerr := strings.clone(s.root, alloc)
		if cerr != nil { return "", .Out_Of_Memory }
		return cl, .None
	}
	sep := "" if (s.root[len(s.root) - 1] == '/' || s.root[len(s.root) - 1] == '\\') else "/"
	out, cerr := strings.concatenate({s.root, sep, rel}, alloc)
	if cerr != nil {
		return "", .Out_Of_Memory
	}
	return out, .None
}

@(private = "file")
sio_parent_dir :: proc "contextless" (path: string) -> string {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' || path[i] == '\\' {
			if i == 0 { return path[:1] }
			if i == 2 && path[1] == ':' { return path[:3] }
			return path[:i]
		}
	}
	return "."
}

@(private = "file")
sio_open_file :: proc(path: string, flags: os.File_Flags, perm: os.Permissions) -> (f: ^os.File, err: os.Error) {
	for {
		f, err = os.open(path, flags, perm)
		if err == nil || !sio_is_eintr(err) {
			return f, err
		}
	}
}

@(private = "file")
sio_sync_file :: proc(f: ^os.File) -> os.Error {
	for {
		serr := os.sync(f)
		if serr == nil || serr == io.Error.Unsupported {
			return nil
		}
		if sio_is_eintr(serr) {
			continue
		}
		return serr
	}
}

@(private = "file")
sio_write_all :: proc(f: ^os.File, data: []u8) -> os.Error {
	rem := data
	for len(rem) > 0 {
		n, err := os.write(f, rem)
		if n > 0 {
			rem = rem[n:]
			if err == nil { continue }
		}
		if err != nil {
			if sio_is_eintr(err) { continue }
			return err
		}
		return io.Error.Short_Write
	}
	return nil
}

@(private = "file")
os_sio_read_file :: proc(ctx: rawptr, rel_path: string, allocator: runtime.Allocator) -> (data: []u8, err: tape.Store_IO_Error) {
	s := (^OS_Store_IO)(ctx)
	full := sio_join_path(s, rel_path, false, s.allocator) or_return
	defer delete(full, s.allocator)
	raw, rerr := os.read_entire_file_from_path(full, allocator)
	if rerr != nil {
		return nil, sio_map_os_err(rerr)
	}
	return raw, .None
}

@(private = "file")
os_sio_write_new :: proc(ctx: rawptr, rel_path: string, data: []u8) -> tape.Store_IO_Error {
	s := (^OS_Store_IO)(ctx)
	full := sio_join_path(s, rel_path, false, s.allocator) or_return
	defer delete(full, s.allocator)

	perm := os.Permissions{.Read_User, .Write_User, .Read_Group, .Read_Other}
	f, oerr := sio_open_file(full, {.Write, .Create, .Excl}, perm)
	if oerr != nil {
		return sio_map_os_err(oerr)
	}
	werr := sio_write_all(f, data)
	if werr == nil {
		werr = sio_sync_file(f)
	}
	cerr := os.close(f)
	if werr == nil && cerr != nil {
		werr = cerr
	}
	if werr != nil {
		_ = os.remove(full)
		return sio_map_os_err(werr)
	}
	sio_sync_dir(sio_parent_dir(full), s.allocator)
	return .None
}

@(private = "file")
os_sio_write_atomic :: proc(ctx: rawptr, rel_path: string, data: []u8) -> tape.Store_IO_Error {
	s := (^OS_Store_IO)(ctx)
	full := sio_join_path(s, rel_path, false, s.allocator) or_return
	defer delete(full, s.allocator)

	dir := sio_parent_dir(full)
	dir_stem := strings.trim_right(dir, "/\\")
	perm := os.Permissions{.Read_User, .Write_User, .Read_Group, .Read_Other}

	f: ^os.File
	tmp: string
	oerr: os.Error
	digits: [24]u8
	for _ in 0 ..< 64 {
		rv: u64
		runtime.rand_bytes((^[8]u8)(&rv)[:])
		cand, aerr := strings.concatenate({dir_stem, "/.stdb-", strconv.write_uint(digits[:], rv, 10), ".tmp"}, s.allocator)
		if aerr != nil {
			return .Out_Of_Memory
		}
		f, oerr = sio_open_file(cand, {.Write, .Create, .Excl}, perm)
		if oerr == nil {
			tmp = cand
			break
		}
		delete(cand, s.allocator)
		if oerr != os.General_Error.Exist {
			return sio_map_os_err(oerr)
		}
	}
	if f == nil {
		return .IO_Failed
	}
	defer delete(tmp, s.allocator)

	werr := sio_write_all(f, data)
	if werr == nil {
		werr = sio_sync_file(f)
	}
	cerr := os.close(f)
	if werr == nil && cerr != nil {
		werr = cerr
	}
	if werr != nil {
		_ = os.remove(tmp)
		return sio_map_os_err(werr)
	}

	if rerr := sio_atomic_replace(tmp, full, s.allocator); rerr != .None {
		_ = os.remove(tmp)
		return rerr
	}
	sio_sync_dir(dir, s.allocator)
	return .None
}

@(private = "file")
os_sio_remove :: proc(ctx: rawptr, rel_path: string) -> tape.Store_IO_Error {
	if spell.ascii_eq_fold(rel_path, "LOCK") {
		return .Permission
	}
	s := (^OS_Store_IO)(ctx)
	full := sio_join_path(s, rel_path, false, s.allocator) or_return
	defer delete(full, s.allocator)
	if rerr := os.remove(full); rerr != nil {
		return sio_map_os_err(rerr)
	}
	return .None
}

@(private = "file")
os_sio_list_dir :: proc(ctx: rawptr, rel_dir: string, allocator: runtime.Allocator) -> (entries: []tape.Store_Dir_Entry, err: tape.Store_IO_Error) {
	s := (^OS_Store_IO)(ctx)
	full := sio_join_path(s, rel_dir, true, s.allocator) or_return
	defer delete(full, s.allocator)
	infos, rerr := os.read_all_directory_by_path(full, allocator)
	if rerr != nil {
		return nil, sio_map_os_err(rerr)
	}
	defer os.file_info_slice_delete(infos, allocator)
	if len(infos) == 0 {
		return nil, .None
	}
	out, merr := make([]tape.Store_Dir_Entry, len(infos), allocator)
	if merr != nil {
		return nil, .Out_Of_Memory
	}
	for fi, i in infos {
		cl, cerr := strings.clone(fi.name, allocator)
		if cerr != nil {
			for j in 0 ..< i {
				delete(out[j].name, allocator)
			}
			delete(out, allocator)
			return nil, .Out_Of_Memory
		}
		out[i] = {name = cl, is_dir = fi.type == .Directory}
	}
	return out, .None
}

@(private = "file")
os_sio_stat_path :: proc(ctx: rawptr, rel_path: string) -> (st: tape.Store_Stat, err: tape.Store_IO_Error) {
	s := (^OS_Store_IO)(ctx)
	full := sio_join_path(s, rel_path, true, s.allocator) or_return
	defer delete(full, s.allocator)
	fi, serr := os.stat(full, s.allocator)
	if serr != nil {
		if serr == os.General_Error.Not_Exist {
			return {exists = false}, .None
		}
		return {}, sio_map_os_err(serr)
	}
	defer os.file_info_delete(fi, s.allocator)
	return tape.Store_Stat {
		size     = u64(max(fi.size, 0)),
		mtime_ns = fi.modification_time._nsec,
		is_dir   = fi.type == .Directory,
		exists   = true,
	}, .None
}

@(private = "file")
os_sio_mkdir_all :: proc(ctx: rawptr, rel_dir: string) -> tape.Store_IO_Error {
	s := (^OS_Store_IO)(ctx)
	full := sio_join_path(s, rel_dir, true, s.allocator) or_return
	defer delete(full, s.allocator)
	if merr := os.make_directory_all(full); merr != nil && merr != os.General_Error.Exist {
		return sio_map_os_err(merr)
	}
	return .None
}

@(private = "file")
os_sio_lock_shared :: proc(ctx: rawptr) -> (tok: tape.Store_Lock_Token, err: tape.Store_IO_Error) {
	s := (^OS_Store_IO)(ctx)
	full := sio_join_path(s, "LOCK", false, s.allocator) or_return
	defer delete(full, s.allocator)
	return sio_lock_file(full, false, s.allocator)
}

@(private = "file")
os_sio_lock_exclusive :: proc(ctx: rawptr) -> (tok: tape.Store_Lock_Token, err: tape.Store_IO_Error) {
	s := (^OS_Store_IO)(ctx)
	full := sio_join_path(s, "LOCK", false, s.allocator) or_return
	defer delete(full, s.allocator)
	return sio_lock_file(full, true, s.allocator)
}

@(private = "file")
os_sio_unlock :: proc(ctx: rawptr, tok: tape.Store_Lock_Token) -> tape.Store_IO_Error {
	_ = ctx
	return sio_unlock_file(tok)
}
