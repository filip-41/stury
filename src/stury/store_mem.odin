package stury

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// In-memory `tape.Store_IO` implementation with deterministic fault/crash injection for
// freestanding/Wasm/library tests and crash-recovery verification.
// Zero `core:os`, zero `context.temp_allocator`, zero mutable globals.

Mem_Store_Op :: enum u8 {
	None,
	Read_File,
	Write_New,
	Write_Atomic,
	Remove,
	List_Dir,
	Stat_Path,
	Mkdir_All,
	Lock_Shared,
	Lock_Exclusive,
}

Mem_Store_IO :: struct {
	files:            map[string][]u8,
	dirs:             map[string]bool,
	allocator:        runtime.Allocator,
	shared_locks:     int,
	exclusive_locked: bool,
	next_lock_id:     uintptr,
	// Deterministic fault / crash injection controls:
	fail_on_op:       Mem_Store_Op,       // if != .None, fail next matching op with `fail_err`
	fail_path_prefix: string,             // optional rel_path prefix filter for `fail_on_op`
	fail_after_writes: int,               // if > 0, fail the Nth write (`write_new` or `write_atomic`) with `fail_err`
	write_count:      int,                // total write calls observed since init/reset
	fail_err:         tape.Store_IO_Error, // error returned when a fault fires (default `.IO_Failed`)
	fault_fired:      bool,
}

// Initializes `m` and returns a `tape.Store_IO` vtable backed by `m`.
// `m` must remain pinned in memory until `mem_store_io_destroy(m)`.
@(require_results)
mem_store_io_init :: proc(m: ^Mem_Store_IO, allocator := context.allocator) -> tape.Store_IO {
	m^ = {
		files        = make(map[string][]u8, 16, allocator),
		dirs         = make(map[string]bool, 8, allocator),
		allocator    = allocator,
		next_lock_id = 1,
		fail_err     = .IO_Failed,
	}
	return mem_store_io_vtable(m)
}

mem_store_io_destroy :: proc(m: ^Mem_Store_IO) {
	if m == nil {
		return
	}
	for k, v in m.files {
		delete(k, m.allocator)
		delete(v, m.allocator)
	}
	delete(m.files)
	for k in m.dirs {
		delete(k, m.allocator)
	}
	delete(m.dirs)
	m^ = {}
}

mem_store_io_reset_faults :: proc(m: ^Mem_Store_IO) {
	if m == nil { return }
	m.fail_on_op = .None
	m.fail_path_prefix = ""
	m.fail_after_writes = 0
	m.write_count = 0
	m.fail_err = .IO_Failed
	m.fault_fired = false
}

@(require_results)
mem_store_io_vtable :: proc "contextless" (m: ^Mem_Store_IO) -> tape.Store_IO {
	return tape.Store_IO {
		ctx            = m,
		read_file      = mem_sio_read_file,
		write_new      = mem_sio_write_new,
		write_atomic   = mem_sio_write_atomic,
		remove         = mem_sio_remove,
		list_dir       = mem_sio_list_dir,
		stat_path      = mem_sio_stat_path,
		mkdir_all      = mem_sio_mkdir_all,
		lock_shared    = mem_sio_lock_shared,
		lock_exclusive = mem_sio_lock_exclusive,
		unlock         = mem_sio_unlock,
	}
}

@(private = "file")
mem_check_fault :: proc(m: ^Mem_Store_IO, op: Mem_Store_Op, rel_path: string) -> tape.Store_IO_Error {
	err_out := m.fail_err if m.fail_err != .None else tape.Store_IO_Error.IO_Failed
	if op == .Write_New || op == .Write_Atomic {
		m.write_count += 1
		if m.fail_after_writes > 0 && m.write_count == m.fail_after_writes {
			m.fault_fired = true
			return err_out
		}
	}
	if m.fail_on_op == op {
		if len(m.fail_path_prefix) == 0 || strings.has_prefix(rel_path, m.fail_path_prefix) {
			m.fault_fired = true
			return err_out
		}
	}
	return .None
}

@(private = "file")
mem_parent_dir :: proc "contextless" (rel: string) -> string {
	for i := len(rel) - 1; i >= 0; i -= 1 {
		if rel[i] == '/' {
			return rel[:i]
		}
	}
	return ""
}

@(private = "file")
mem_sio_read_file :: proc(ctx: rawptr, rel_path: string, allocator: runtime.Allocator) -> (data: []u8, err: tape.Store_IO_Error) {
	m := (^Mem_Store_IO)(ctx)
	if !tape.store_rel_path_valid(rel_path, false) { return nil, .Invalid_Path }
	if ferr := mem_check_fault(m, .Read_File, rel_path); ferr != .None { return nil, ferr }
	raw, ok := m.files[rel_path]
	if !ok {
		if _, is_d := m.dirs[rel_path]; is_d { return nil, .Is_Dir }
		return nil, .Not_Found
	}
	if len(raw) == 0 {
		return nil, .None
	}
	cp, cerr := make([]u8, len(raw), allocator)
	if cerr != nil { return nil, .Out_Of_Memory }
	copy(cp, raw)
	return cp, .None
}

@(private = "file")
mem_store_put_bytes :: proc(m: ^Mem_Store_IO, rel_path: string, data: []u8, overwrite: bool) -> tape.Store_IO_Error {
	parent := mem_parent_dir(rel_path)
	if len(parent) > 0 {
		if _, ok := m.dirs[parent]; !ok {
			return .Not_Found
		}
	} else {
		if _, ok := m.dirs[""]; !ok {
			return .Not_Found
		}
	}
	if _, is_d := m.dirs[rel_path]; is_d {
		return .Is_Dir
	}
	if old, exists := m.files[rel_path]; exists {
		if !overwrite {
			return .Already_Exists
		}
		cp, cerr := make([]u8, len(data), m.allocator)
		if cerr != nil { return .Out_Of_Memory }
		copy(cp, data)
		delete(old, m.allocator)
		m.files[rel_path] = cp
		return .None
	}
	key, kerr := strings.clone(rel_path, m.allocator)
	if kerr != nil { return .Out_Of_Memory }
	cp, cerr := make([]u8, len(data), m.allocator)
	if cerr != nil {
		delete(key, m.allocator)
		return .Out_Of_Memory
	}
	copy(cp, data)
	m.files[key] = cp
	return .None
}

@(private = "file")
mem_sio_write_new :: proc(ctx: rawptr, rel_path: string, data: []u8) -> tape.Store_IO_Error {
	m := (^Mem_Store_IO)(ctx)
	if !tape.store_rel_path_valid(rel_path, false) { return .Invalid_Path }
	if ferr := mem_check_fault(m, .Write_New, rel_path); ferr != .None { return ferr }
	return mem_store_put_bytes(m, rel_path, data, false)
}

@(private = "file")
mem_sio_write_atomic :: proc(ctx: rawptr, rel_path: string, data: []u8) -> tape.Store_IO_Error {
	m := (^Mem_Store_IO)(ctx)
	if !tape.store_rel_path_valid(rel_path, false) { return .Invalid_Path }
	if ferr := mem_check_fault(m, .Write_Atomic, rel_path); ferr != .None { return ferr }
	return mem_store_put_bytes(m, rel_path, data, true)
}

@(private = "file")
mem_sio_remove :: proc(ctx: rawptr, rel_path: string) -> tape.Store_IO_Error {
	m := (^Mem_Store_IO)(ctx)
	if spell.ascii_eq_fold(rel_path, "LOCK") { return .Permission }
	if !tape.store_rel_path_valid(rel_path, false) { return .Invalid_Path }
	if ferr := mem_check_fault(m, .Remove, rel_path); ferr != .None { return ferr }
	for k, v in m.files {
		if k == rel_path {
			delete_key(&m.files, k)
			delete(k, m.allocator)
			delete(v, m.allocator)
			return .None
		}
	}
	return .Not_Found
}

@(private = "file")
mem_sio_list_dir :: proc(ctx: rawptr, rel_dir: string, allocator: runtime.Allocator) -> (entries: []tape.Store_Dir_Entry, err: tape.Store_IO_Error) {
	m := (^Mem_Store_IO)(ctx)
	if !tape.store_rel_path_valid(rel_dir, true) { return nil, .Invalid_Path }
	if ferr := mem_check_fault(m, .List_Dir, rel_dir); ferr != .None { return nil, ferr }
	if _, ok := m.dirs[rel_dir]; !ok {
		return nil, .Not_Found
	}
	out, oerr := make([dynamic]tape.Store_Dir_Entry, 0, 16, allocator)
	if oerr != nil { return nil, .Out_Of_Memory }
	defer if err != .None {
		for e in out {
			delete(e.name, allocator)
		}
		delete(out)
	}
	prefix := ""
	if len(rel_dir) > 0 {
		p, perr := strings.concatenate({rel_dir, "/"}, allocator)
		if perr != nil { return nil, .Out_Of_Memory }
		prefix = p
	}
	defer if len(prefix) > 0 { delete(prefix, allocator) }

	for k in m.files {
		if !strings.has_prefix(k, prefix) { continue }
		rest := k[len(prefix):]
		if len(rest) == 0 || strings.index_byte(rest, '/') >= 0 { continue }
		cl, cerr := strings.clone(rest, allocator)
		if cerr != nil { return nil, .Out_Of_Memory }
		if _, aerr := append(&out, tape.Store_Dir_Entry{name = cl, is_dir = false}); aerr != nil {
			delete(cl, allocator)
			return nil, .Out_Of_Memory
		}
	}
	for k in m.dirs {
		if len(k) == 0 || !strings.has_prefix(k, prefix) { continue }
		rest := k[len(prefix):]
		if len(rest) == 0 || strings.index_byte(rest, '/') >= 0 { continue }
		cl, cerr := strings.clone(rest, allocator)
		if cerr != nil { return nil, .Out_Of_Memory }
		if _, aerr := append(&out, tape.Store_Dir_Entry{name = cl, is_dir = true}); aerr != nil {
			delete(cl, allocator)
			return nil, .Out_Of_Memory
		}
	}
	if len(out) == 0 {
		delete(out)
		return nil, .None
	}
	shrink(&out)
	return out[:], .None
}

@(private = "file")
mem_sio_stat_path :: proc(ctx: rawptr, rel_path: string) -> (st: tape.Store_Stat, err: tape.Store_IO_Error) {
	m := (^Mem_Store_IO)(ctx)
	if !tape.store_rel_path_valid(rel_path, true) { return {}, .Invalid_Path }
	if ferr := mem_check_fault(m, .Stat_Path, rel_path); ferr != .None { return {}, ferr }
	if raw, ok := m.files[rel_path]; ok {
		return {size = u64(len(raw)), is_dir = false, exists = true}, .None
	}
	if _, ok := m.dirs[rel_path]; ok {
		return {is_dir = true, exists = true}, .None
	}
	return {exists = false}, .None
}

@(private = "file")
mem_sio_mkdir_all :: proc(ctx: rawptr, rel_dir: string) -> tape.Store_IO_Error {
	m := (^Mem_Store_IO)(ctx)
	if !tape.store_rel_path_valid(rel_dir, true) { return .Invalid_Path }
	if ferr := mem_check_fault(m, .Mkdir_All, rel_dir); ferr != .None { return ferr }
	// Ensure root dir exists.
	if _, ok := m.dirs[""]; !ok {
		rk, rerr := strings.clone("", m.allocator)
		if rerr != nil { return .Out_Of_Memory }
		m.dirs[rk] = true
	}
	if len(rel_dir) == 0 {
		return .None
	}
	for i := 0; i <= len(rel_dir); i += 1 {
		if i < len(rel_dir) && rel_dir[i] != '/' {
			continue
		}
		sub := rel_dir[:i]
		if _, is_f := m.files[sub]; is_f {
			return .Not_Dir
		}
		if _, ok := m.dirs[sub]; !ok {
			sk, serr := strings.clone(sub, m.allocator)
			if serr != nil { return .Out_Of_Memory }
			m.dirs[sk] = true
		}
	}
	return .None
}

@(private = "file")
mem_sio_lock_shared :: proc(ctx: rawptr) -> (tok: tape.Store_Lock_Token, err: tape.Store_IO_Error) {
	m := (^Mem_Store_IO)(ctx)
	if ferr := mem_check_fault(m, .Lock_Shared, "LOCK"); ferr != .None { return {}, ferr }
	if m.exclusive_locked {
		return {}, .Busy
	}
	if _, ok := m.dirs[""]; !ok {
		return {}, .Not_Found
	}
	if _, ok := m.files["LOCK"]; !ok {
		_ = mem_store_put_bytes(m, "LOCK", nil, false)
	}
	m.shared_locks += 1
	id := m.next_lock_id
	m.next_lock_id += 1
	return {handle = id, exclusive = false}, .None
}

@(private = "file")
mem_sio_lock_exclusive :: proc(ctx: rawptr) -> (tok: tape.Store_Lock_Token, err: tape.Store_IO_Error) {
	m := (^Mem_Store_IO)(ctx)
	if ferr := mem_check_fault(m, .Lock_Exclusive, "LOCK"); ferr != .None { return {}, ferr }
	if m.exclusive_locked || m.shared_locks > 0 {
		return {}, .Busy
	}
	if _, ok := m.dirs[""]; !ok {
		return {}, .Not_Found
	}
	if _, ok := m.files["LOCK"]; !ok {
		_ = mem_store_put_bytes(m, "LOCK", nil, false)
	}
	m.exclusive_locked = true
	id := m.next_lock_id
	m.next_lock_id += 1
	return {handle = id, exclusive = true}, .None
}

@(private = "file")
mem_sio_unlock :: proc(ctx: rawptr, tok: tape.Store_Lock_Token) -> tape.Store_IO_Error {
	m := (^Mem_Store_IO)(ctx)
	if tok.handle == 0 {
		return .None
	}
	if tok.exclusive {
		m.exclusive_locked = false
	} else if m.shared_locks > 0 {
		m.shared_locks -= 1
	}
	return .None
}
