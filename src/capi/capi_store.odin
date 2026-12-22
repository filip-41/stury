package capi

import "base:runtime"
import "core:c"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:stury"

// Filestore C ABI (`stury_store_*`): opaque `stury_store_t` backed by `stury.Store`
// (100% `core:os`-free in `libstury`), pluggable `stury_store_io_t` callback vtable,
// built-in in-memory backend, CRUD, in-place jq/sq editing, compaction, equality hash
// indexes, trigram fuzzy search, and SQL/sq/jq catalog queries.

STURY_STORE_IO_OK             :: u32(0)
STURY_STORE_IO_NOT_FOUND      :: u32(1)
STURY_STORE_IO_ALREADY_EXISTS :: u32(2)
STURY_STORE_IO_PERMISSION     :: u32(3)
STURY_STORE_IO_INVALID_PATH   :: u32(4)
STURY_STORE_IO_NOT_DIR        :: u32(5)
STURY_STORE_IO_IS_DIR         :: u32(6)
STURY_STORE_IO_BUSY           :: u32(7)
STURY_STORE_IO_FAILED         :: u32(8)
STURY_STORE_IO_NO_MEMORY      :: u32(9)
STURY_STORE_IO_UNSUPPORTED    :: u32(10)

STURY_STORE_KEEP_RAW_AUTO   :: u32(0)
STURY_STORE_KEEP_RAW_ALWAYS :: u32(1)
STURY_STORE_KEEP_RAW_NEVER  :: u32(2)

STURY_STORE_SEARCH_KEYS_ONLY   :: u32(1) << 0
STURY_STORE_SEARCH_VALUES_ONLY :: u32(1) << 1

#assert(
	u32(tape.Store_IO_Error.None) == STURY_STORE_IO_OK &&
	u32(tape.Store_IO_Error.Not_Found) == STURY_STORE_IO_NOT_FOUND &&
	u32(tape.Store_IO_Error.Already_Exists) == STURY_STORE_IO_ALREADY_EXISTS &&
	u32(tape.Store_IO_Error.Permission) == STURY_STORE_IO_PERMISSION &&
	u32(tape.Store_IO_Error.Invalid_Path) == STURY_STORE_IO_INVALID_PATH &&
	u32(tape.Store_IO_Error.Not_Dir) == STURY_STORE_IO_NOT_DIR &&
	u32(tape.Store_IO_Error.Is_Dir) == STURY_STORE_IO_IS_DIR &&
	u32(tape.Store_IO_Error.Busy) == STURY_STORE_IO_BUSY &&
	u32(tape.Store_IO_Error.IO_Failed) == STURY_STORE_IO_FAILED &&
	u32(tape.Store_IO_Error.Out_Of_Memory) == STURY_STORE_IO_NO_MEMORY &&
	u32(tape.Store_IO_Error.Unsupported) == STURY_STORE_IO_UNSUPPORTED &&
	len(tape.Store_IO_Error) == 11,
)
#assert(
	u32(stury.Keep_Raw_Policy.Auto) == STURY_STORE_KEEP_RAW_AUTO &&
	u32(stury.Keep_Raw_Policy.Always) == STURY_STORE_KEEP_RAW_ALWAYS &&
	u32(stury.Keep_Raw_Policy.Never) == STURY_STORE_KEEP_RAW_NEVER &&
	len(stury.Keep_Raw_Policy) == 3,
)

Store_Stat_C :: struct {
	size:     u64,
	mtime_ns: i64,
	is_dir:   u8,
	exists:   u8,
	_pad:     [6]u8,
}

Store_Alloc_Fn :: #type proc "c" (alloc_ctx: rawptr, len: c.size_t) -> [^]u8
Store_Dir_Emit_Fn :: #type proc "c" (emit_ctx: rawptr, name: [^]u8, name_len: c.size_t, is_dir: bool) -> bool

Store_IO_C :: struct {
	ctx:            rawptr,
	read_file:      proc "c" (ctx: rawptr, rel_path: [^]u8, rel_path_len: c.size_t, alloc_fn: Store_Alloc_Fn, alloc_ctx: rawptr, out_data: ^[^]u8, out_len: ^c.size_t) -> u32,
	write_new:      proc "c" (ctx: rawptr, rel_path: [^]u8, rel_path_len: c.size_t, data: [^]u8, data_len: c.size_t) -> u32,
	write_atomic:   proc "c" (ctx: rawptr, rel_path: [^]u8, rel_path_len: c.size_t, data: [^]u8, data_len: c.size_t) -> u32,
	remove_file:    proc "c" (ctx: rawptr, rel_path: [^]u8, rel_path_len: c.size_t) -> u32,
	list_dir:       proc "c" (ctx: rawptr, rel_dir: [^]u8, rel_dir_len: c.size_t, emit_fn: Store_Dir_Emit_Fn, emit_ctx: rawptr) -> u32,
	stat_path:      proc "c" (ctx: rawptr, rel_path: [^]u8, rel_path_len: c.size_t, out_stat: ^Store_Stat_C) -> u32,
	mkdir_all:      proc "c" (ctx: rawptr, rel_dir: [^]u8, rel_dir_len: c.size_t) -> u32,
	lock_shared:    proc "c" (ctx: rawptr, out_handle: ^u64) -> u32,
	lock_exclusive: proc "c" (ctx: rawptr, out_handle: ^u64) -> u32,
	unlock:         proc "c" (ctx: rawptr, handle: u64, exclusive: u8) -> u32,
	destroy_ctx:    proc "c" (ctx: rawptr),
}

when size_of(rawptr) == 8 {
	#assert(size_of(Store_Stat_C) == 24)
	#assert(offset_of(Store_Stat_C, size) == 0)
	#assert(offset_of(Store_Stat_C, mtime_ns) == 8)
	#assert(offset_of(Store_Stat_C, is_dir) == 16)
	#assert(offset_of(Store_Stat_C, exists) == 17)

	#assert(size_of(Store_IO_C) == 96)
	#assert(offset_of(Store_IO_C, ctx) == 0)
	#assert(offset_of(Store_IO_C, read_file) == 8)
	#assert(offset_of(Store_IO_C, write_new) == 16)
	#assert(offset_of(Store_IO_C, write_atomic) == 24)
	#assert(offset_of(Store_IO_C, remove_file) == 32)
	#assert(offset_of(Store_IO_C, list_dir) == 40)
	#assert(offset_of(Store_IO_C, stat_path) == 48)
	#assert(offset_of(Store_IO_C, mkdir_all) == 56)
	#assert(offset_of(Store_IO_C, lock_shared) == 64)
	#assert(offset_of(Store_IO_C, lock_exclusive) == 72)
	#assert(offset_of(Store_IO_C, unlock) == 80)
	#assert(offset_of(Store_IO_C, destroy_ctx) == 88)
}

@(private = "file")
C_Store_IO_Bridge :: struct {
	io: Store_IO_C,
}

Store_Handle :: struct {
	store:     stury.Store,
	mem_io:    ^stury.Mem_Store_IO,
	c_bridge:  ^C_Store_IO_Bridge,
	allocator: runtime.Allocator,
}

// ---- `Store_IO_C` -> `tape.Store_IO` bridge

@(private = "file")
io_err_from_c :: #force_inline proc "contextless" (code: u32) -> tape.Store_IO_Error {
	if code <= STURY_STORE_IO_UNSUPPORTED {
		return tape.Store_IO_Error(code)
	}
	return .IO_Failed
}

// Stack-backed NUL-terminated path buffer (511 B inline, heap fallback) so C callbacks
// can use either `(ptr, len)` or pass `ptr` straight to C/POSIX string APIs.
@(private = "file")
Nul_Path :: struct {
	stack: [512]u8,
	ptr:   [^]u8,
	owned: []u8,
	alloc: runtime.Allocator,
}

@(private = "file")
nul_path_init :: proc(np: ^Nul_Path, s: string, alloc: runtime.Allocator) -> bool {
	np.owned = nil
	np.alloc = alloc
	if len(s) < len(np.stack) {
		if len(s) > 0 { copy(np.stack[:len(s)], s) }
		np.stack[len(s)] = 0
		np.ptr = &np.stack[0]
		return true
	}
	buf, aerr := make([]u8, len(s) + 1, alloc)
	if aerr != nil {
		return false
	}
	copy(buf[:len(s)], s)
	buf[len(s)] = 0
	np.ptr = raw_data(buf)
	np.owned = buf
	return true
}

@(private = "file")
nul_path_destroy :: proc(np: ^Nul_Path) {
	if np.owned != nil {
		delete(np.owned, np.alloc)
		np.owned = nil
	}
}

@(private = "file")
C_Read_Alloc_Ctx :: struct {
	allocator: runtime.Allocator,
	buf:       []u8,
	req_len:   c.size_t,
	oom:       bool,
}

@(private = "file")
c_store_read_alloc_cb :: proc "c" (raw_ctx: rawptr, n: c.size_t) -> [^]u8 {
	if raw_ctx == nil || n > MAX_C_LEN {
		return nil
	}
	context = runtime.default_context()
	actx := (^C_Read_Alloc_Ctx)(raw_ctx)
	if actx.buf != nil {
		delete(actx.buf, actx.allocator)
		actx.buf = nil
		actx.req_len = 0
	}
	alloc_n := int(n) if n > 0 else 1
	buf, aerr := make([]u8, alloc_n, actx.allocator)
	if aerr != nil {
		actx.oom = true
		return nil
	}
	actx.buf = buf
	actx.req_len = n
	actx.oom = false
	return raw_data(buf)
}

@(private = "file")
c_bridge_read_file :: proc(ctx: rawptr, rel_path: string, allocator: runtime.Allocator) -> (data: []u8, err: tape.Store_IO_Error) {
	b := (^C_Store_IO_Bridge)(ctx)
	np: Nul_Path
	if !nul_path_init(&np, rel_path, allocator) { return nil, .Out_Of_Memory }
	defer nul_path_destroy(&np)

	actx := C_Read_Alloc_Ctx{allocator = allocator}
	out_p: [^]u8
	out_n: c.size_t
	rc := b.io.read_file(b.io.ctx, np.ptr, c.size_t(len(rel_path)), c_store_read_alloc_cb, &actx, &out_p, &out_n)
	if rc != STURY_STORE_IO_OK {
		if actx.buf != nil { delete(actx.buf, allocator) }
		return nil, io_err_from_c(rc)
	}
	if actx.oom {
		if actx.buf != nil { delete(actx.buf, allocator) }
		return nil, .Out_Of_Memory
	}
	if out_n == 0 {
		if actx.buf != nil { delete(actx.buf, allocator) }
		return nil, .None
	}
	if out_n > MAX_C_LEN {
		if actx.buf != nil { delete(actx.buf, allocator) }
		return nil, .IO_Failed
	}
	// Return `actx.buf` zero-copy only when the callback used `alloc_fn` for the exact byte length
	// so callers' sized `delete(data, allocator)` always matches the original allocation size.
	if actx.buf != nil && out_p == raw_data(actx.buf) {
		if actx.req_len > 0 && int(out_n) == len(actx.buf) {
			return actx.buf, .None
		}
		if int(out_n) > int(actx.req_len) {
			delete(actx.buf, allocator)
			return nil, .IO_Failed
		}
		cp, cerr := make([]u8, int(out_n), allocator)
		if cerr != nil {
			delete(actx.buf, allocator)
			return nil, .Out_Of_Memory
		}
		copy(cp, actx.buf[:int(out_n)])
		delete(actx.buf, allocator)
		return cp, .None
	}
	if actx.buf != nil {
		delete(actx.buf, allocator)
		actx.buf = nil
	}
	if out_p == nil {
		return nil, .IO_Failed
	}
	cp, cerr := make([]u8, int(out_n), allocator)
	if cerr != nil { return nil, .Out_Of_Memory }
	copy(cp, out_p[:int(out_n)])
	return cp, .None
}

@(private = "file")
c_bridge_path_op :: proc(ctx: rawptr, rel_path: string, fn: proc "c" (rawptr, [^]u8, c.size_t) -> u32) -> tape.Store_IO_Error {
	b := (^C_Store_IO_Bridge)(ctx)
	np: Nul_Path
	if !nul_path_init(&np, rel_path, runtime.default_allocator()) { return .Out_Of_Memory }
	defer nul_path_destroy(&np)
	return io_err_from_c(fn(b.io.ctx, np.ptr, c.size_t(len(rel_path))))
}

@(private = "file")
c_bridge_write_op :: proc(ctx: rawptr, rel_path: string, data: []u8, fn: proc "c" (rawptr, [^]u8, c.size_t, [^]u8, c.size_t) -> u32) -> tape.Store_IO_Error {
	b := (^C_Store_IO_Bridge)(ctx)
	np: Nul_Path
	if !nul_path_init(&np, rel_path, runtime.default_allocator()) { return .Out_Of_Memory }
	defer nul_path_destroy(&np)
	return io_err_from_c(fn(b.io.ctx, np.ptr, c.size_t(len(rel_path)), raw_data(data), c.size_t(len(data))))
}

@(private = "file")
c_bridge_write_new :: proc(ctx: rawptr, rel_path: string, data: []u8) -> tape.Store_IO_Error {
	return c_bridge_write_op(ctx, rel_path, data, (^C_Store_IO_Bridge)(ctx).io.write_new)
}

@(private = "file")
c_bridge_write_atomic :: proc(ctx: rawptr, rel_path: string, data: []u8) -> tape.Store_IO_Error {
	return c_bridge_write_op(ctx, rel_path, data, (^C_Store_IO_Bridge)(ctx).io.write_atomic)
}

@(private = "file")
c_bridge_remove :: proc(ctx: rawptr, rel_path: string) -> tape.Store_IO_Error {
	return c_bridge_path_op(ctx, rel_path, (^C_Store_IO_Bridge)(ctx).io.remove_file)
}

@(private = "file")
c_bridge_mkdir_all :: proc(ctx: rawptr, rel_dir: string) -> tape.Store_IO_Error {
	return c_bridge_path_op(ctx, rel_dir, (^C_Store_IO_Bridge)(ctx).io.mkdir_all)
}

@(private = "file")
C_List_Dir_Ctx :: struct {
	out:       [dynamic]tape.Store_Dir_Entry,
	allocator: runtime.Allocator,
	oom:       bool,
	bad_arg:   bool,
}

@(private = "file")
c_store_dir_emit_cb :: proc "c" (raw_ctx: rawptr, name: [^]u8, name_len: c.size_t, is_dir: bool) -> bool {
	if raw_ctx == nil {
		return false
	}
	context = runtime.default_context()
	lctx := (^C_List_Dir_Ctx)(raw_ctx)
	s, ok := c_string(name, name_len, allow_null = true)
	if !ok {
		lctx.bad_arg = true
		return false
	}
	cl, cerr := strings.clone(s, lctx.allocator)
	if cerr != nil {
		lctx.oom = true
		return false
	}
	if _, aerr := append(&lctx.out, tape.Store_Dir_Entry{name = cl, is_dir = is_dir}); aerr != nil {
		delete(cl, lctx.allocator)
		lctx.oom = true
		return false
	}
	return true
}

@(private = "file")
c_bridge_list_dir :: proc(ctx: rawptr, rel_dir: string, allocator: runtime.Allocator) -> (entries: []tape.Store_Dir_Entry, err: tape.Store_IO_Error) {
	b := (^C_Store_IO_Bridge)(ctx)
	np: Nul_Path
	if !nul_path_init(&np, rel_dir, allocator) { return nil, .Out_Of_Memory }
	defer nul_path_destroy(&np)

	lctx := C_List_Dir_Ctx{allocator = allocator}
	lctx.out.allocator = allocator
	rc := b.io.list_dir(b.io.ctx, np.ptr, c.size_t(len(rel_dir)), c_store_dir_emit_cb, &lctx)
	if rc != STURY_STORE_IO_OK || lctx.oom || lctx.bad_arg {
		for e in lctx.out {
			delete(e.name, allocator)
		}
		delete(lctx.out)
		if lctx.oom { return nil, .Out_Of_Memory }
		if lctx.bad_arg { return nil, .IO_Failed }
		return nil, io_err_from_c(rc)
	}
	if len(lctx.out) == 0 {
		delete(lctx.out)
		return nil, .None
	}
	// Copy into an exact-length slice so callers' sized `delete(entries, allocator)` always matches.
	exact, eerr := make([]tape.Store_Dir_Entry, len(lctx.out), allocator)
	if eerr != nil {
		for e in lctx.out {
			delete(e.name, allocator)
		}
		delete(lctx.out)
		return nil, .Out_Of_Memory
	}
	copy(exact, lctx.out[:])
	delete(lctx.out)
	return exact, .None
}

@(private = "file")
c_bridge_stat_path :: proc(ctx: rawptr, rel_path: string) -> (st: tape.Store_Stat, err: tape.Store_IO_Error) {
	b := (^C_Store_IO_Bridge)(ctx)
	np: Nul_Path
	if !nul_path_init(&np, rel_path, runtime.default_allocator()) { return {}, .Out_Of_Memory }
	defer nul_path_destroy(&np)
	cst: Store_Stat_C
	rc := b.io.stat_path(b.io.ctx, np.ptr, c.size_t(len(rel_path)), &cst)
	if rc == STURY_STORE_IO_NOT_FOUND {
		return {exists = false}, .None
	}
	if rc != STURY_STORE_IO_OK {
		return {}, io_err_from_c(rc)
	}
	return {
		size     = cst.size,
		mtime_ns = cst.mtime_ns,
		is_dir   = cst.is_dir != 0,
		exists   = cst.exists != 0,
	}, .None
}

@(private = "file")
c_bridge_lock_shared :: proc(ctx: rawptr) -> (tok: tape.Store_Lock_Token, err: tape.Store_IO_Error) {
	b := (^C_Store_IO_Bridge)(ctx)
	h: u64
	rc := b.io.lock_shared(b.io.ctx, &h)
	if rc != STURY_STORE_IO_OK {
		return {}, io_err_from_c(rc)
	}
	return {handle = h, exclusive = false}, .None
}

@(private = "file")
c_bridge_lock_exclusive :: proc(ctx: rawptr) -> (tok: tape.Store_Lock_Token, err: tape.Store_IO_Error) {
	b := (^C_Store_IO_Bridge)(ctx)
	h: u64
	rc := b.io.lock_exclusive(b.io.ctx, &h)
	if rc != STURY_STORE_IO_OK {
		return {}, io_err_from_c(rc)
	}
	return {handle = h, exclusive = true}, .None
}

@(private = "file")
c_bridge_unlock :: proc(ctx: rawptr, tok: tape.Store_Lock_Token) -> tape.Store_IO_Error {
	b := (^C_Store_IO_Bridge)(ctx)
	return io_err_from_c(b.io.unlock(b.io.ctx, tok.handle, 1 if tok.exclusive else 0))
}

@(private = "file")
c_store_io_vtable :: proc "contextless" (b: ^C_Store_IO_Bridge) -> tape.Store_IO {
	return tape.Store_IO{
		ctx            = b,
		read_file      = c_bridge_read_file,
		write_new      = c_bridge_write_new,
		write_atomic   = c_bridge_write_atomic,
		remove         = c_bridge_remove,
		list_dir       = c_bridge_list_dir,
		stat_path      = c_bridge_stat_path,
		mkdir_all      = c_bridge_mkdir_all,
		lock_shared    = c_bridge_lock_shared,
		lock_exclusive = c_bridge_lock_exclusive,
		unlock         = c_bridge_unlock,
	}
}

@(private = "file")
c_store_io_valid :: proc "contextless" (io: ^Store_IO_C) -> bool {
	if io == nil {
		return false
	}
	return io.read_file != nil &&
		io.write_new != nil &&
		io.write_atomic != nil &&
		io.remove_file != nil &&
		io.list_dir != nil &&
		io.stat_path != nil &&
		io.mkdir_all != nil &&
		io.lock_shared != nil &&
		io.lock_exclusive != nil &&
		io.unlock != nil
}

// ---- Error mapping & helpers

@(private = "file")
err_from_store :: proc(a: ^Arena, serr: ^stury.Store_Error, fallback: cstring) -> Err {
	defer stury.store_error_destroy(serr)
	code: Err_Code
	switch serr.kind {
	case .None:
		return err_ok()
	case .Invalid_Path, .Invalid_Option:
		code = .Invalid_Arg
	case .Parse_Error, .Compile_Error, .Corrupt_Manifest, .Corrupt_Blob, .Corrupt_Index:
		code = .Syntax
	case .Edit_Error:
		code = .Edit_Refused
	case .Write_Error:
		code = .Unspellable
	case .Out_Of_Memory:
		return err_static(.No_Memory, "out of memory")
	case .Not_Found, .Already_Exists, .Alias_Conflict, .Conflict, .Unique_Violation, .Query_Error, .IO_Error:
		code = .Query_Runtime
	}
	return {code = code, at = tape.NO_BYTE, message = arena_cstring(a, serr.message, fallback)}
}

@(private = "file")
cstr_opt :: proc "contextless" (s: cstring) -> string {
	return string(s) if s != nil else ""
}

// ---- Lifecycle

@(export)
stury_store_open_memory :: proc "c" (
	a: ^Arena,
	out_store: ^^Store_Handle,
) -> Err {
	context = runtime.default_context()
	if out_store == nil {
		return err_static(.Invalid_Arg, "null output store pointer")
	}
	out_store^ = nil

	alloc := runtime.default_allocator()
	mem_io, merr := new(stury.Mem_Store_IO, alloc)
	if merr != nil || mem_io == nil {
		return err_static(.No_Memory, "out of memory")
	}
	vtable := stury.mem_store_io_init(mem_io, alloc)
	s, serr := stury.store_init(vtable, alloc)
	if serr.kind != .None {
		stury.mem_store_io_destroy(mem_io)
		free(mem_io, alloc)
		return err_from_store(a, &serr, "failed to initialize memory store")
	}
	h, herr := new(Store_Handle, alloc)
	if herr != nil || h == nil {
		stury.store_close(&s)
		stury.mem_store_io_destroy(mem_io)
		free(mem_io, alloc)
		return err_static(.No_Memory, "out of memory")
	}
	h^ = {store = s, mem_io = mem_io, allocator = alloc}
	out_store^ = h
	return err_ok()
}

@(export)
stury_store_open_io :: proc "c" (
	a: ^Arena,
	io: ^Store_IO_C,
	create_if_missing: bool,
	out_store: ^^Store_Handle,
) -> Err {
	context = runtime.default_context()
	if out_store == nil {
		return err_static(.Invalid_Arg, "null output store pointer")
	}
	out_store^ = nil
	if !c_store_io_valid(io) {
		return err_static(.Invalid_Arg, "incomplete stury_store_io_t vtable")
	}

	alloc := runtime.default_allocator()
	bridge, berr := new(C_Store_IO_Bridge, alloc)
	if berr != nil || bridge == nil {
		return err_static(.No_Memory, "out of memory")
	}
	bridge.io = io^
	vtable := c_store_io_vtable(bridge)

	s, serr := stury.store_open(vtable, alloc)
	if serr.kind == .Not_Found && create_if_missing {
		stury.store_error_destroy(&serr)
		s, serr = stury.store_init(vtable, alloc)
	}
	if serr.kind != .None {
		free(bridge, alloc)
		return err_from_store(a, &serr, "failed to open store")
	}

	h, herr := new(Store_Handle, alloc)
	if herr != nil || h == nil {
		stury.store_close(&s)
		free(bridge, alloc)
		return err_static(.No_Memory, "out of memory")
	}
	h^ = {store = s, c_bridge = bridge, allocator = alloc}
	out_store^ = h
	return err_ok()
}

@(export)
stury_store_free :: proc "c" (h: ^Store_Handle) {
	if h == nil {
		return
	}
	context = runtime.default_context()
	alloc := h.allocator
	stury.store_close(&h.store)
	if h.mem_io != nil {
		stury.mem_store_io_destroy(h.mem_io)
		free(h.mem_io, alloc)
	}
	if h.c_bridge != nil {
		if h.c_bridge.io.destroy_ctx != nil {
			h.c_bridge.io.destroy_ctx(h.c_bridge.io.ctx)
		}
		free(h.c_bridge, alloc)
	}
	free(h, alloc)
}

// ---- CRUD & Editing

@(export)
stury_store_put :: proc "c" (
	a: ^Arena,
	h: ^Store_Handle,
	path: [^]u8,
	path_len: c.size_t,
	data: [^]u8,
	data_len: c.size_t,
	fmt_id: u32,
	alias_opt: cstring,
	keep_raw_mode: u32,
	out_file_id: ^u32,
) -> Err {
	context = runtime.default_context()
	if out_file_id != nil { out_file_id^ = 0 }
	if h == nil {
		return err_static(.Invalid_Arg, "null store")
	}
	path_s, pok := c_string(path, path_len)
	if !pok || len(path_s) == 0 {
		return err_static(.Invalid_Arg, "invalid store path")
	}
	bytes, bok := c_bytes(data, data_len)
	if !bok {
		return err_static(.Invalid_Arg, "invalid data buffer or length")
	}
	if keep_raw_mode > STURY_STORE_KEEP_RAW_NEVER {
		return err_static(.Invalid_Arg, "invalid keep_raw_mode")
	}

	put_opts := stury.Store_Put_Options{
		alias    = cstr_opt(alias_opt),
		keep_raw = stury.Keep_Raw_Policy(keep_raw_mode),
	}
	if fmt_id != FORMAT_UNKNOWN {
		id, fmt_ok := format_id_from_c(fmt_id)
		if !fmt_ok {
			return err_static(.Invalid_Arg, "unknown format id")
		}
		put_opts.spec = engine.spec_of_id(id)
	}

	fid, serr := stury.store_put(&h.store, path_s, bytes, put_opts)
	if serr.kind != .None {
		return err_from_store(a, &serr, "store put failed")
	}
	if out_file_id != nil {
		out_file_id^ = fid
	}
	return err_ok()
}

@(export)
stury_store_get :: proc "c" (
	a: ^Arena,
	h: ^Store_Handle,
	ref: [^]u8,
	ref_len: c.size_t,
	to_fmt: u32,
	out_bytes: ^[^]u8,
	out_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out_bytes, out_len, nil); perr.code != .Ok {
		return perr
	}
	if h == nil {
		return err_static(.Invalid_Arg, "null store")
	}
	ref_s, rok := c_string(ref, ref_len)
	if !rok || len(ref_s) == 0 {
		return err_static(.Invalid_Arg, "invalid entry reference")
	}
	to_spec: engine.Spec
	if to_fmt != FORMAT_UNKNOWN {
		id, fmt_ok := format_id_from_c(to_fmt)
		if !fmt_ok {
			return err_static(.Invalid_Arg, "unknown target format id")
		}
		to_spec = engine.spec_of_id(id)
	}
	heap_alloc := runtime.default_allocator()
	data, serr := stury.store_get(&h.store, ref_s, to_spec, heap_alloc)
	if serr.kind != .None {
		return err_from_store(a, &serr, "store get failed")
	}
	defer delete(data, heap_alloc)
	return finish_arena_out(a, data, {}, out_bytes, out_len, nil)
}

@(export)
stury_store_edit :: proc "c" (
	a: ^Arena,
	h: ^Store_Handle,
	ref: [^]u8,
	ref_len: c.size_t,
	expr: [^]u8,
	expr_len: c.size_t,
	query_lang: u32,
) -> Err {
	context = runtime.default_context()
	if h == nil {
		return err_static(.Invalid_Arg, "null store")
	}
	ref_s, rok := c_string(ref, ref_len)
	if !rok || len(ref_s) == 0 {
		return err_static(.Invalid_Arg, "invalid entry reference")
	}
	expr_s, eok := c_string(expr, expr_len)
	if !eok || len(expr_s) == 0 {
		return err_static(.Invalid_Arg, "invalid edit expression")
	}
	if query_lang != STURY_QUERY_JQ && query_lang != STURY_QUERY_SQ {
		return err_static(.Invalid_Arg, "store_edit requires STURY_QUERY_JQ or STURY_QUERY_SQ")
	}
	serr := stury.store_edit(&h.store, ref_s, expr_s, {is_sq = query_lang == STURY_QUERY_SQ})
	if serr.kind != .None {
		return err_from_store(a, &serr, "store edit failed")
	}
	return err_ok()
}

@(export)
stury_store_rm :: proc "c" (
	a: ^Arena,
	h: ^Store_Handle,
	ref: [^]u8,
	ref_len: c.size_t,
) -> Err {
	context = runtime.default_context()
	if h == nil {
		return err_static(.Invalid_Arg, "null store")
	}
	ref_s, rok := c_string(ref, ref_len)
	if !rok || len(ref_s) == 0 {
		return err_static(.Invalid_Arg, "invalid entry reference")
	}
	serr := stury.store_rm(&h.store, ref_s)
	if serr.kind != .None {
		return err_from_store(a, &serr, "store rm failed")
	}
	return err_ok()
}

@(export)
stury_store_mv :: proc "c" (
	a: ^Arena,
	h: ^Store_Handle,
	old_ref: [^]u8,
	old_len: c.size_t,
	new_path: [^]u8,
	new_len: c.size_t,
	alias_opt: cstring,
) -> Err {
	context = runtime.default_context()
	if h == nil {
		return err_static(.Invalid_Arg, "null store")
	}
	old_s, ook := c_string(old_ref, old_len)
	if !ook || len(old_s) == 0 {
		return err_static(.Invalid_Arg, "invalid source reference")
	}
	new_s, nok := c_string(new_path, new_len)
	if !nok || len(new_s) == 0 {
		return err_static(.Invalid_Arg, "invalid destination path")
	}
	serr := stury.store_mv(&h.store, old_s, new_s, cstr_opt(alias_opt))
	if serr.kind != .None {
		return err_from_store(a, &serr, "store mv failed")
	}
	return err_ok()
}

@(export)
stury_store_ls_json :: proc "c" (
	a: ^Arena,
	h: ^Store_Handle,
	prefix_opt: cstring,
	out_json: ^[^]u8,
	out_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out_json, out_len, nil); perr.code != .Ok {
		return perr
	}
	if h == nil {
		return err_static(.Invalid_Arg, "null store")
	}
	heap_alloc := runtime.default_allocator()
	entries, serr := stury.store_ls(&h.store, {prefix = cstr_opt(prefix_opt)}, heap_alloc)
	if serr.kind != .None {
		return err_from_store(a, &serr, "store ls failed")
	}
	defer stury.store_destroy_entries(entries, heap_alloc)

	json_bytes, jerr := stury.store_ls_json(entries, heap_alloc)
	if jerr != nil {
		return err_static(.No_Memory, "out of memory")
	}
	defer delete(json_bytes, heap_alloc)
	return finish_arena_out(a, json_bytes, {}, out_json, out_len, nil)
}

@(export)
stury_store_stat_json :: proc "c" (
	a: ^Arena,
	h: ^Store_Handle,
	ref_opt: cstring,
	out_json: ^[^]u8,
	out_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out_json, out_len, nil); perr.code != .Ok {
		return perr
	}
	if h == nil {
		return err_static(.Invalid_Arg, "null store")
	}
	heap_alloc := runtime.default_allocator()
	st, serr := stury.store_stat(&h.store, cstr_opt(ref_opt), heap_alloc)
	if serr.kind != .None {
		return err_from_store(a, &serr, "store stat failed")
	}
	defer stury.store_stat_destroy(&st)

	json_bytes, jerr := stury.store_stat_json(&st, heap_alloc)
	if jerr != nil {
		return err_static(.No_Memory, "out of memory")
	}
	defer delete(json_bytes, heap_alloc)
	return finish_arena_out(a, json_bytes, {}, out_json, out_len, nil)
}

@(export)
stury_store_compact :: proc "c" (
	a: ^Arena,
	h: ^Store_Handle,
) -> Err {
	context = runtime.default_context()
	if h == nil {
		return err_static(.Invalid_Arg, "null store")
	}
	_, serr := stury.store_compact(&h.store)
	if serr.kind != .None {
		return err_from_store(a, &serr, "store compact failed")
	}
	return err_ok()
}

// ---- Indexes, Search, and Queries

@(export)
stury_store_index_add :: proc "c" (
	a: ^Arena,
	h: ^Store_Handle,
	name: cstring,
	file_ref: cstring,
	path_expr: cstring,
	unique_flag: bool,
) -> Err {
	context = runtime.default_context()
	if h == nil {
		return err_static(.Invalid_Arg, "null store")
	}
	if name == nil || file_ref == nil || path_expr == nil {
		return err_static(.Invalid_Arg, "null index parameter")
	}
	_, serr := stury.store_index_add(&h.store, string(name), string(file_ref), string(path_expr), unique_flag)
	if serr.kind != .None {
		return err_from_store(a, &serr, "store index_add failed")
	}
	return err_ok()
}

@(export)
stury_store_index_rm :: proc "c" (
	a: ^Arena,
	h: ^Store_Handle,
	name: cstring,
) -> Err {
	context = runtime.default_context()
	if h == nil {
		return err_static(.Invalid_Arg, "null store")
	}
	if name == nil {
		return err_static(.Invalid_Arg, "null index name")
	}
	serr := stury.store_index_rm(&h.store, string(name))
	if serr.kind != .None {
		return err_from_store(a, &serr, "store index_rm failed")
	}
	return err_ok()
}

@(export)
stury_store_index_ls_json :: proc "c" (
	a: ^Arena,
	h: ^Store_Handle,
	out_json: ^[^]u8,
	out_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out_json, out_len, nil); perr.code != .Ok {
		return perr
	}
	if h == nil {
		return err_static(.Invalid_Arg, "null store")
	}
	heap_alloc := runtime.default_allocator()
	indexes, serr := stury.store_index_ls(&h.store, heap_alloc)
	if serr.kind != .None {
		return err_from_store(a, &serr, "store index_ls failed")
	}
	defer stury.store_destroy_index_entries(indexes, heap_alloc)

	json_bytes, jerr := stury.store_index_ls_json(&h.store, indexes, heap_alloc)
	if jerr != nil {
		return err_static(.No_Memory, "out of memory")
	}
	defer delete(json_bytes, heap_alloc)
	return finish_arena_out(a, json_bytes, {}, out_json, out_len, nil)
}

@(export)
stury_store_search_json :: proc "c" (
	a: ^Arena,
	h: ^Store_Handle,
	query_ptr: [^]u8,
	query_len: c.size_t,
	limit: u32,
	flags: u32,
	out_json: ^[^]u8,
	out_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out_json, out_len, nil); perr.code != .Ok {
		return perr
	}
	if h == nil {
		return err_static(.Invalid_Arg, "null store")
	}
	qstr, qok := c_string(query_ptr, query_len)
	if !qok {
		return err_static(.Invalid_Arg, "invalid search query buffer or length")
	}
	known_flags :: STURY_STORE_SEARCH_KEYS_ONLY | STURY_STORE_SEARCH_VALUES_ONLY
	if (flags & ~known_flags) != 0 || (flags == known_flags) {
		return err_static(.Invalid_Arg, "invalid search flags")
	}
	scope := stury.Store_Search_Scope.All
	if (flags & STURY_STORE_SEARCH_KEYS_ONLY) != 0 {
		scope = .Keys_Only
	} else if (flags & STURY_STORE_SEARCH_VALUES_ONLY) != 0 {
		scope = .Values_Only
	}
	heap_alloc := runtime.default_allocator()
	hits, serr := stury.store_search(&h.store, qstr, {
		limit = int(min(u64(limit), u64(max(int)))),
		scope = scope,
	}, heap_alloc)
	if serr.kind != .None {
		return err_from_store(a, &serr, "store search failed")
	}
	defer stury.store_destroy_search_hits(hits, heap_alloc)

	json_bytes, jerr := stury.store_search_json(hits, heap_alloc)
	if jerr != nil {
		return err_static(.No_Memory, "out of memory")
	}
	defer delete(json_bytes, heap_alloc)
	return finish_arena_out(a, json_bytes, {}, out_json, out_len, nil)
}

@(private = "file")
Store_Query_Collector :: struct {
	buf:   [dynamic]u8,
	count: int,
	oom:   bool,
}

@(private = "file")
store_query_collect_emit :: proc(raw_ctx: rawptr, bytes: []u8) -> bool {
	c_ptr := (^Store_Query_Collector)(raw_ctx)
	if c_ptr.count > 0 {
		if _, cerr := append(&c_ptr.buf, ','); cerr != nil {
			c_ptr.oom = true
			return false
		}
	}
	if len(bytes) > 0 {
		if _, aerr := append(&c_ptr.buf, ..bytes); aerr != nil {
			c_ptr.oom = true
			return false
		}
	}
	c_ptr.count += 1
	return true
}

@(export)
stury_store_query_json :: proc "c" (
	a: ^Arena,
	h: ^Store_Handle,
	query_ptr: [^]u8,
	query_len: c.size_t,
	query_lang: u32,
	file_opt: cstring,
	out_json: ^[^]u8,
	out_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out_json, out_len, nil); perr.code != .Ok {
		return perr
	}
	if h == nil {
		return err_static(.Invalid_Arg, "null store")
	}
	qstr, qok := c_string(query_ptr, query_len)
	if !qok || len(qstr) == 0 {
		return err_static(.Invalid_Arg, "invalid query buffer or length")
	}
	if query_lang != STURY_QUERY_SQL && query_lang != STURY_QUERY_SQ && query_lang != STURY_QUERY_JQ {
		return err_static(.Invalid_Arg, "store_query_json supports STURY_QUERY_SQL, STURY_QUERY_SQ, or STURY_QUERY_JQ")
	}
	if len(file_opt) > 0 && query_lang != STURY_QUERY_JQ {
		return err_static(.Invalid_Arg, "file_opt is only supported for STURY_QUERY_JQ")
	}

	heap_alloc := runtime.default_allocator()
	col := Store_Query_Collector{}
	col.buf.allocator = heap_alloc
	defer delete(col.buf)
	if _, aerr := append(&col.buf, '['); aerr != nil {
		return err_static(.No_Memory, "out of memory")
	}

	qopts := stury.Store_Query_Options{
		file_ref = cstr_opt(file_opt),
	}
	serr: stury.Store_Error
	switch query_lang {
	case STURY_QUERY_SQL:
		serr = stury.store_query_sql(&h.store, qstr, store_query_collect_emit, &col, qopts, heap_alloc)
	case STURY_QUERY_SQ:
		serr = stury.store_query_sq(&h.store, qstr, store_query_collect_emit, &col, qopts, heap_alloc)
	case STURY_QUERY_JQ:
		serr = stury.store_query_jq(&h.store, qstr, store_query_collect_emit, &col, qopts, heap_alloc)
	}
	if col.oom {
		stury.store_error_destroy(&serr)
		return err_static(.No_Memory, "out of memory")
	}
	if serr.kind != .None {
		return err_from_store(a, &serr, "store query failed")
	}
	if _, aerr := append(&col.buf, ']'); aerr != nil {
		return err_static(.No_Memory, "out of memory")
	}
	return finish_arena_out(a, col.buf[:], {}, out_json, out_len, nil)
}
