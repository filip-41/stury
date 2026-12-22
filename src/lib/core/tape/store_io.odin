package tape

import "base:runtime"

// Layer-1 storage I/O vtable for directory-backed stores (`stury db`), following the same
// dependency-inversion pattern as `tape.Runner`: freestanding (`freestanding_wasm32` clean),
// zero `core:os`, zero `context.temp_allocator`, zero mutable globals.
//
// Implementations live in `stury:host` (native OS POSIX/Windows) and `stury:stury` (in-memory
// test & crash-injection backend) or are injected across the C ABI.

Store_IO_Error :: enum u8 {
	None,
	Not_Found,
	Already_Exists,
	Permission,
	Invalid_Path,
	Not_Dir,
	Is_Dir,
	Busy,
	IO_Failed,
	Out_Of_Memory,
	Unsupported,
}

Store_Stat :: struct {
	size:     u64,
	mtime_ns: i64,
	is_dir:   bool,
	exists:   bool,
}

Store_Dir_Entry :: struct {
	name:   string,
	is_dir: bool,
}

Store_Lock_Token :: struct {
	handle:    uintptr,
	exclusive: bool,
}

// Pluggable storage backend for a single store root directory.
// All `rel_path` / `rel_dir` arguments are store-relative POSIX paths (empty string `""` names the store root).
//
// Locking invariants enforced by implementations:
// - `LOCK` is created once during store initialization and never unlinked.
// - Writers acquire `lock_exclusive` before creating any temp file, blob, or index segment.
// - Readers acquire `lock_shared` before reading `manifest.stdb` and referenced blobs/segments.
// - `write_new` writes an immutable new file (fsync'd before returning); `write_atomic` stages to a
//   temp file, fsyncs, and atomically renames over `rel_path` (fsyncing the parent directory on POSIX).
Store_IO :: struct {
	ctx:            rawptr,
	read_file:      proc(ctx: rawptr, rel_path: string, allocator: runtime.Allocator) -> (data: []u8, err: Store_IO_Error),
	write_new:      proc(ctx: rawptr, rel_path: string, data: []u8) -> Store_IO_Error,
	write_atomic:   proc(ctx: rawptr, rel_path: string, data: []u8) -> Store_IO_Error,
	remove:         proc(ctx: rawptr, rel_path: string) -> Store_IO_Error,
	list_dir:       proc(ctx: rawptr, rel_dir: string, allocator: runtime.Allocator) -> (entries: []Store_Dir_Entry, err: Store_IO_Error),
	stat_path:      proc(ctx: rawptr, rel_path: string) -> (st: Store_Stat, err: Store_IO_Error),
	mkdir_all:      proc(ctx: rawptr, rel_dir: string) -> Store_IO_Error,
	lock_shared:    proc(ctx: rawptr) -> (tok: Store_Lock_Token, err: Store_IO_Error),
	lock_exclusive: proc(ctx: rawptr) -> (tok: Store_Lock_Token, err: Store_IO_Error),
	unlock:         proc(ctx: rawptr, tok: Store_Lock_Token) -> Store_IO_Error,
}

// Reports whether all required callbacks in `io` are populated.
store_io_ready :: proc "contextless" (io: ^Store_IO) -> bool {
	if io == nil {
		return false
	}
	return io.read_file != nil &&
		io.write_new != nil &&
		io.write_atomic != nil &&
		io.remove != nil &&
		io.list_dir != nil &&
		io.stat_path != nil &&
		io.mkdir_all != nil &&
		io.lock_shared != nil &&
		io.lock_exclusive != nil &&
		io.unlock != nil
}

// Validates a store-relative POSIX path (`""` allowed only when `allow_empty` is true).
// Shared by all `Store_IO` backends (`host.OS_Store_IO`, `stury.Mem_Store_IO`).
@(require_results)
store_rel_path_valid :: proc "contextless" (rel: string, allow_empty: bool) -> bool {
	if len(rel) == 0 {
		return allow_empty
	}
	if rel[0] == '/' || rel[len(rel) - 1] == '/' {
		return false
	}
	for i in 0 ..< len(rel) {
		if rel[i] == 0 || rel[i] == '\\' {
			return false
		}
	}
	seg_start := 0
	for i := 0; i <= len(rel); i += 1 {
		if i < len(rel) && rel[i] != '/' {
			continue
		}
		seg := rel[seg_start:i]
		if len(seg) == 0 || seg == "." || seg == ".." {
			return false
		}
		seg_start = i + 1
	}
	return true
}

// Frees every entry's owned `name` string and the slice returned by `Store_IO.list_dir`.
destroy_store_dir_entries :: proc(entries: []Store_Dir_Entry, allocator: runtime.Allocator) {
	for e in entries {
		if len(e.name) > 0 {
			delete(e.name, allocator)
		}
	}
	if len(entries) > 0 {
		delete(entries, allocator)
	}
}
