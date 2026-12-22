package stury

import "base:runtime"
import "core:fmt"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/query"

// `stury db` directory-backed indexed multi-format filestore facade: handle lifecycle, locking,
// manifest reload, and shared error/path helpers.
//
// Invariants:
// - Freestanding (`freestanding_wasm32` clean): zero `core:os`, zero `context.temp_allocator`,
//   zero mutable globals. All storage I/O flows through the injected `tape.Store_IO` vtable.
// - `LOCK` is created once during `store_init` and never unlinked.
// - Every write acquires `lock_exclusive` before writing any blob/segment or swapping `manifest.stdb`.
// - Every read acquires `lock_shared` around manifest reload and blob reads.

STORE_TRIGRAM_INDEX_NAME :: "_trigram"

Store_IO          :: tape.Store_IO
Store_IO_Error    :: tape.Store_IO_Error
Store_Manifest    :: query.Store_Manifest
Store_File_Entry  :: query.Store_File_Entry
Store_Index_Entry :: query.Store_Index_Entry
Store_Record_Mode :: query.Store_Record_Mode

Store_Error_Kind :: enum u8 {
	None,
	Not_Found,
	Already_Exists,
	Invalid_Path,
	Invalid_Option,
	Alias_Conflict,
	Conflict,
	Unique_Violation,
	Corrupt_Manifest,
	Corrupt_Blob,
	Corrupt_Index,
	Parse_Error,
	Compile_Error,
	Edit_Error,
	Query_Error,
	Write_Error,
	IO_Error,
	Out_Of_Memory,
}

Store_Error :: struct {
	kind:          Store_Error_Kind,
	io_err:        tape.Store_IO_Error,
	message:       string,
	message_owned: bool,
	allocator:     runtime.Allocator,
}

Keep_Raw_Policy :: enum u8 {
	Auto,
	Always,
	Never,
}

Store :: struct {
	io:        tape.Store_IO,
	manifest:  query.Store_Manifest,
	allocator: runtime.Allocator,
	opened:    bool,
}

store_error_destroy :: proc(e: ^Store_Error) {
	if e == nil {
		return
	}
	if e.message_owned && len(e.message) > 0 {
		delete(e.message, e.allocator)
	}
	e^ = {}
}

@(private)
serr_static :: proc "contextless" (kind: Store_Error_Kind, msg: string, io_err: tape.Store_IO_Error = .None) -> Store_Error {
	return {kind = kind, io_err = io_err, message = msg}
}

@(private)
serr_owned :: proc(kind: Store_Error_Kind, msg: string, allocator: runtime.Allocator, io_err: tape.Store_IO_Error = .None) -> Store_Error {
	return {kind = kind, io_err = io_err, message = msg, message_owned = len(msg) > 0, allocator = allocator}
}

@(private)
serr_from_io :: proc "contextless" (err: tape.Store_IO_Error, ctx_msg: string) -> Store_Error {
	#partial switch err {
	case .None:           return {}
	case .Not_Found:      return serr_static(.Not_Found, ctx_msg, err)
	case .Already_Exists: return serr_static(.Already_Exists, ctx_msg, err)
	case .Invalid_Path:   return serr_static(.Invalid_Path, ctx_msg, err)
	case .Out_Of_Memory:  return serr_static(.Out_Of_Memory, ctx_msg, err)
	case:                 return serr_static(.IO_Error, ctx_msg, err)
	}
}

@(private)
serr_from_manifest :: proc "contextless" (err: query.Store_Manifest_Error) -> Store_Error {
	switch err {
	case .None:                return {}
	case .Out_Of_Memory:       return serr_static(.Out_Of_Memory, "out of memory decoding manifest")
	case .Bad_Magic:           return serr_static(.Corrupt_Manifest, "manifest bad magic")
	case .Unsupported_Version: return serr_static(.Corrupt_Manifest, "unsupported manifest version")
	case .Bad_Checksum:        return serr_static(.Corrupt_Manifest, "manifest checksum mismatch")
	case .Truncated:           return serr_static(.Corrupt_Manifest, "manifest truncated")
	case .Trailing_Bytes:      return serr_static(.Corrupt_Manifest, "manifest has trailing bytes")
	case .Bad_Data:            return serr_static(.Corrupt_Manifest, "manifest contains invalid data")
	case .Bad_Path:            return serr_static(.Invalid_Path, "manifest contains invalid path")
	case .Bad_Utf8:            return serr_static(.Corrupt_Manifest, "manifest contains invalid UTF-8")
	}
	return serr_static(.Corrupt_Manifest, "corrupt manifest")
}

@(private)
serr_from_tape_parse :: proc(err: tape.Error, src: []u8, fmt_info: ^tape.Format, fallback: string, allocator: runtime.Allocator) -> Store_Error {
	if err == nil {
		return serr_static(.Parse_Error, fallback)
	}
	buf: [256]u8 = ---
	msg := tape.error_message(buf[:], err, src, fmt_info)
	if len(msg) > 0 {
		if cl, cerr := strings.clone(msg, allocator); cerr == nil {
			return serr_owned(.Parse_Error, cl, allocator)
		}
	}
	return serr_static(.Parse_Error, fallback)
}

@(private)
serr_from_hash_index :: proc "contextless" (err: query.Store_Hash_Index_Error, is_index_add := false) -> Store_Error {
	switch err {
	case .None:                return {}
	case .Out_Of_Memory:       return serr_static(.Out_Of_Memory, "out of memory processing hash index")
	case .Bad_Path:            return serr_static(.Invalid_Option, "invalid index path expression")
	case .Non_Scalar_Key:      return serr_static(.Invalid_Option if is_index_add else .Parse_Error, "index key must evaluate to a scalar value")
	case .Unique_Violation:    return serr_static(.Unique_Violation, "duplicate non-null key violates unique index constraint")
	case .Bad_Magic:           return serr_static(.Corrupt_Index, "index segment bad magic")
	case .Unsupported_Version: return serr_static(.Corrupt_Index, "unsupported index segment version")
	case .Bad_Checksum:        return serr_static(.Corrupt_Index, "index segment checksum mismatch")
	case .Truncated:           return serr_static(.Corrupt_Index, "index segment truncated")
	case .Trailing_Bytes:      return serr_static(.Corrupt_Index, "index segment has trailing bytes")
	case .Bad_Data:            return serr_static(.Corrupt_Index, "index segment contains invalid data")
	}
	return serr_static(.Corrupt_Index, "corrupt index segment")
}

@(private)
serr_from_trigram_index :: proc "contextless" (err: query.Store_Trigram_Error) -> Store_Error {
	switch err {
	case .None:                return {}
	case .Out_Of_Memory:       return serr_static(.Out_Of_Memory, "out of memory processing trigram index")
	case .Bad_Magic:           return serr_static(.Corrupt_Index, "trigram index segment bad magic")
	case .Unsupported_Version: return serr_static(.Corrupt_Index, "unsupported trigram index segment version")
	case .Bad_Checksum:        return serr_static(.Corrupt_Index, "trigram index segment checksum mismatch")
	case .Truncated:           return serr_static(.Corrupt_Index, "trigram index segment truncated")
	case .Trailing_Bytes:      return serr_static(.Corrupt_Index, "trigram index segment has trailing bytes")
	case .Bad_Data:            return serr_static(.Corrupt_Index, "trigram index segment contains invalid data")
	case .Budget_Exceeded:     return serr_static(.Query_Error, "store search exceeded step budget")
	}
	return serr_static(.Corrupt_Index, "corrupt trigram index segment")
}

@(private)
store_blob_rel_path :: proc(file_id: u32, gen: u64, suffix: string, allocator: runtime.Allocator) -> (string, bool) {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, "blobs/%d.%d%s", file_id, gen, suffix)
	if len(sb.buf) == 0 {
		strings.builder_destroy(&sb)
		return "", false
	}
	return strings.to_string(sb), true
}

@(private)
store_index_rel_path :: proc(idx_id: u32, seg_gen: u64, allocator: runtime.Allocator) -> (string, bool) {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, "indexes/%d.%d.idx", idx_id, seg_gen)
	if len(sb.buf) == 0 {
		strings.builder_destroy(&sb)
		return "", false
	}
	return strings.to_string(sb), true
}

@(private)
store_read_manifest_locked :: proc(io: ^tape.Store_IO, allocator: runtime.Allocator) -> (m: query.Store_Manifest, err: Store_Error) {
	raw, ierr := io.read_file(io.ctx, "manifest.stdb", allocator)
	if ierr != .None {
		return {}, serr_from_io(ierr, "failed to read manifest.stdb")
	}
	defer delete(raw, allocator)
	dec, merr := query.decode_manifest(raw, allocator)
	if merr != .None {
		return {}, serr_from_manifest(merr)
	}
	return dec, {}
}

@(private)
store_reload_locked :: proc(s: ^Store) -> (changed: bool, err: Store_Error) {
	if s == nil || !s.opened {
		return false, serr_static(.Invalid_Option, "store is not open")
	}
	disk, rerr := store_read_manifest_locked(&s.io, s.allocator)
	if rerr.kind != .None {
		return false, rerr
	}
	if disk.manifest_gen != s.manifest.manifest_gen {
		query.destroy_manifest(&s.manifest)
		s.manifest = disk
		return true, {}
	}
	query.destroy_manifest(&disk)
	return false, {}
}

@(private)
store_commit_manifest_locked :: proc(s: ^Store, next_man: ^query.Store_Manifest) -> Store_Error {
	encoded, eerr := query.encode_manifest(next_man, s.allocator)
	if eerr != .None {
		return serr_from_manifest(eerr)
	}
	defer delete(encoded, s.allocator)
	if werr := s.io.write_atomic(s.io.ctx, "manifest.stdb", encoded); werr != .None {
		return serr_from_io(werr, "failed to commit manifest.stdb")
	}
	return {}
}

// Initializes a new store directory (`blobs/`, `indexes/`, `LOCK`, `manifest.stdb`) and returns
// an opened `Store` handle. Fails with `.Already_Exists` if `manifest.stdb` already exists.
@(require_results)
store_init :: proc(io: tape.Store_IO, allocator := context.allocator) -> (s: Store, err: Store_Error) {
	io_val := io
	if !tape.store_io_ready(&io_val) {
		return {}, serr_static(.Invalid_Option, "store I/O vtable is incomplete")
	}
	if merr := io.mkdir_all(io.ctx, ""); merr != .None {
		return {}, serr_from_io(merr, "failed to create store root directory")
	}
	if merr := io.mkdir_all(io.ctx, "blobs"); merr != .None {
		return {}, serr_from_io(merr, "failed to create blobs directory")
	}
	if merr := io.mkdir_all(io.ctx, "indexes"); merr != .None {
		return {}, serr_from_io(merr, "failed to create indexes directory")
	}

	// Acquire exclusive lock first (creates `LOCK` once and never unlinks it).
	tok, lerr := io.lock_exclusive(io.ctx)
	if lerr != .None {
		return {}, serr_from_io(lerr, "failed to acquire exclusive store lock")
	}
	defer _ = io.unlock(io.ctx, tok)

	st, serr := io.stat_path(io.ctx, "manifest.stdb")
	if serr != .None {
		if serr == .Not_Found {
			st = {exists = false}
		} else {
			return {}, serr_from_io(serr, "failed to stat manifest.stdb")
		}
	}
	if st.exists {
		return {}, serr_static(.Already_Exists, "store already initialized")
	}

	man := query.store_manifest_init(allocator)
	man.manifest_gen = 1
	// Register built-in store-wide trigram index (`file_id == 0`, empty base until first file write).
	tri_name, tnerr := strings.clone(STORE_TRIGRAM_INDEX_NAME, allocator)
	if tnerr != nil {
		query.destroy_manifest(&man)
		return {}, serr_static(.Out_Of_Memory, "out of memory initializing trigram index entry")
	}
	if _, aerr := append(&man.indexes, query.Store_Index_Entry{
		idx_id       = 1,
		kind         = .Trigram,
		name         = tri_name,
		file_id      = 0,
		base_seg_gen = 0,
	}); aerr != nil {
		delete(tri_name, allocator)
		query.destroy_manifest(&man)
		return {}, serr_static(.Out_Of_Memory, "out of memory registering trigram index")
	}
	man.next_idx_id = 2
	encoded, eerr := query.encode_manifest(&man, allocator)
	if eerr != .None {
		query.destroy_manifest(&man)
		return {}, serr_from_manifest(eerr)
	}
	defer delete(encoded, allocator)

	if werr := io.write_atomic(io.ctx, "manifest.stdb", encoded); werr != .None {
		query.destroy_manifest(&man)
		return {}, serr_from_io(werr, "failed to write initial manifest.stdb")
	}

	return Store {
		io        = io,
		manifest  = man,
		allocator = allocator,
		opened    = true,
	}, {}
}

// Opens an existing store, verifying `manifest.stdb` under `lock_shared`.
@(require_results)
store_open :: proc(io: tape.Store_IO, allocator := context.allocator) -> (s: Store, err: Store_Error) {
	io_val := io
	if !tape.store_io_ready(&io_val) {
		return {}, serr_static(.Invalid_Option, "store I/O vtable is incomplete")
	}
	st, serr := io.stat_path(io.ctx, "manifest.stdb")
	if serr != .None {
		if serr == .Not_Found || serr == .Not_Dir {
			return {}, serr_static(.Not_Found, "store not initialized (manifest.stdb missing)", serr)
		}
		return {}, serr_from_io(serr, "failed to stat manifest.stdb")
	}
	if !st.exists {
		return {}, serr_static(.Not_Found, "store not initialized (manifest.stdb missing)")
	}
	tok, lerr := io.lock_shared(io.ctx)
	if lerr != .None {
		return {}, serr_from_io(lerr, "failed to acquire shared store lock")
	}
	defer _ = io.unlock(io.ctx, tok)

	man, rerr := store_read_manifest_locked(&io_val, allocator)
	if rerr.kind != .None {
		return {}, rerr
	}
	return Store {
		io        = io,
		manifest  = man,
		allocator = allocator,
		opened    = true,
	}, {}
}

store_close :: proc(s: ^Store) {
	if s == nil {
		return
	}
	query.destroy_manifest(&s.manifest)
	s^ = {}
}

// Reloads `manifest.stdb` under `lock_shared` if `manifest_gen` changed on disk.
@(require_results)
store_refresh :: proc(s: ^Store) -> (changed: bool, err: Store_Error) {
	if s == nil || !s.opened {
		return false, serr_static(.Invalid_Option, "store is not open")
	}
	tok, lerr := s.io.lock_shared(s.io.ctx)
	if lerr != .None {
		return false, serr_from_io(lerr, "failed to acquire shared store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)
	return store_reload_locked(s)
}
