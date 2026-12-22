package stury

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "stury:engine"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

// Incremental directory synchronization (`store_sync`) and safe store export (`store_export`).
//
// Invariants:
// - Freestanding (`freestanding_wasm32` clean): zero `core:os`, zero `context.temp_allocator`,
//   zero mutable globals. File reads/writes flow through injected callbacks.
// - `store_sync` checks ALL conflict guards (`generation > synced_gen` unless `force`) before
//   writing any blob or committing `manifest.stdb`, and commits all added/updated/deleted files
//   plus incremental index updates in ONE atomic manifest commit.
// - `store_export` validates every logical path and checks for case-folded path collisions and
//   file/directory prefix collisions BEFORE writing any output file.

Store_Sync_Entry :: struct {
	logical_path: string, // normalized POSIX path relative to sync root
	source_path:  string, // display/OS path stored in manifest metadata & passed to `read_file`
	mtime_ns:     i64,
	size:         u64,
	data:         []u8, // optional pre-loaded bytes (used when `read_file == nil` or non-empty)
}

Store_Sync_Read_Proc :: #type proc(ctx: rawptr, source_path: string, allocator: runtime.Allocator) -> (data: []u8, ok: bool)

Store_Sync_Options :: struct {
	delete_missing: bool,
	force:          bool,
	keep_raw:       Keep_Raw_Policy,
	infer:          bool,
	globs:          []string,
	compiled_globs: []spell.Glob,
	budget:         tape.Budget,
	read_ctx:       rawptr,
	read_file:      Store_Sync_Read_Proc,
}

Store_Sync_Stats :: struct {
	added:     u64,
	updated:   u64,
	unchanged: u64,
	deleted:   u64,
}

Store_Export_Write_Proc :: #type proc(ctx: rawptr, rel_path: string, data: []u8) -> tape.Store_IO_Error

Store_Export_Options :: struct {
	changed_only:     bool,
	case_insensitive: bool,
	budget:           tape.Budget,
	write_ctx:        rawptr,
	write_file:       Store_Export_Write_Proc,
}

Store_Export_Stats :: struct {
	exported: u64,
	skipped:  u64,
	bytes:    u64,
}

@(private = "file")
store_sync_content_hash :: proc "contextless" (data: []u8) -> u64 {
	c32 := u64(hash.crc32(data))
	f64 := hash.fnv64a(data)
	h := f64 ~ ((c32 << 32) | c32)
	return h if h != 0 else 1
}

@(private = "file")
store_sync_raw_policy_contradicts :: proc "contextless" (ex: ^query.Store_File_Entry, policy: Keep_Raw_Policy) -> bool {
	if policy == .Never && ex.has_raw {
		return true
	}
	if policy == .Always && !ex.has_raw {
		if fe, ok := engine.entry_of_tape_id(ex.origin_format); !ok || !fe.binary {
			return true
		}
	}
	return false
}

@(private = "file")
Pending_Sync_Item :: struct {
	entry:        Store_Sync_Entry,
	raw:          []u8,
	raw_owned:    bool,
	raw_deferred: bool, // true when Pass 1 dropped `raw` to stay under memory cap; Pass 2 re-reads via `read_file`
	content_hash: u64,
	existing_idx: int, // -1 if new
}

// Incrementally syncs `entries` into `s` in ONE atomic manifest commit under `lock_exclusive`.
// Skips unchanged files by `(source_mtime, source_size)` + 64-bit content hash, refuses to
// overwrite or delete locally edited entries (`generation > synced_gen`) unless `opts.force`,
// and maintains all active equality hash indexes atomically.
@(require_results)
store_sync :: proc(
	s: ^Store,
	entries: []Store_Sync_Entry,
	opts := Store_Sync_Options{},
) -> (stats: Store_Sync_Stats, err: Store_Error) {
	if s == nil || !s.opened {
		return {}, serr_static(.Invalid_Option, "store is not open")
	}
	alloc := s.allocator

	compiled_globs := opts.compiled_globs
	owned_globs: []spell.Glob
	if len(compiled_globs) == 0 && len(opts.globs) > 0 {
		cg, cgerr := make([]spell.Glob, len(opts.globs), alloc)
		if cgerr != nil { return {}, serr_static(.Out_Of_Memory, "out of memory compiling sync globs") }
		for g, gi in opts.globs { cg[gi] = spell.glob_of(g) }
		owned_globs = cg
		compiled_globs = cg
	}
	defer if len(owned_globs) > 0 { delete(owned_globs, alloc) }

	// Pre-validate all matching incoming logical paths and reject duplicates before locking.
	incoming_set := make(map[string]struct{}, len(entries) + 4, alloc)
	defer delete(incoming_set)
	for e in entries {
		if len(compiled_globs) > 0 && !spell.glob_list_matches(compiled_globs, e.logical_path, false) {
			continue
		}
		if !query.validate_store_path(e.logical_path) {
			msg := fmt.aprintf("invalid store path %q in sync", e.logical_path, allocator = alloc)
			return {}, serr_owned(.Invalid_Path, msg, alloc)
		}
		if e.logical_path in incoming_set {
			msg := fmt.aprintf("duplicate logical path %q in sync input", e.logical_path, allocator = alloc)
			return {}, serr_owned(.Invalid_Path, msg, alloc)
		}
		incoming_set[e.logical_path] = {}
	}

	tok, lerr := s.io.lock_exclusive(s.io.ctx)
	if lerr != .None {
		return {}, serr_from_io(lerr, "failed to acquire exclusive store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return {}, rerr
	}
	next_man, cerr := query.clone_manifest(&s.manifest, alloc)
	if cerr != .None {
		return {}, serr_from_manifest(cerr)
	}
	defer query.destroy_manifest(&next_man)

	// Pass 1: Classify incoming entries (unchanged vs add/update) and enforce ALL conflict guards
	// before writing any blob or mutating the manifest.
	pending := make([dynamic]Pending_Sync_Item, 0, len(entries), alloc)
	defer {
		for item in pending {
			if item.raw_owned && len(item.raw) > 0 {
				delete(item.raw, alloc)
			}
		}
		delete(pending)
	}

	stage_mem_cap := opts.budget.memory if opts.budget.memory > 0 else u64(64 << 20)
	staged_bytes := u64(0)
	mtime_updated := false

	for e in entries {
		if len(compiled_globs) > 0 && !spell.glob_list_matches(compiled_globs, e.logical_path, false) {
			continue
		}
		ex_idx, exists := query.store_find_by_path(&next_man, e.logical_path)
		bypass_skip := false
		if exists {
			ex := &next_man.files[ex_idx]
			bypass_skip = (opts.force && ex.generation > ex.synced_gen) || store_sync_raw_policy_contradicts(ex, opts.keep_raw)
			// Fast skip when `(mtime, size)` match a previously synced entry and bytes are not pre-supplied.
			if !bypass_skip && ex.synced_gen > 0 && ex.source_hash != 0 &&
			   e.mtime_ns != 0 && ex.source_mtime == e.mtime_ns &&
			   ex.source_size == e.size && len(e.data) == 0 {
				stats.unchanged += 1
				continue
			}
		}

		// Load file bytes (either pre-supplied or via lazy reader callback).
		raw := e.data
		raw_owned := false
		if len(raw) == 0 && opts.read_file != nil {
			src_p := e.source_path if len(e.source_path) > 0 else e.logical_path
			loaded, ok := opts.read_file(opts.read_ctx, src_p, alloc)
			if !ok {
				msg := fmt.aprintf("failed to read sync source %q", src_p, allocator = alloc)
				return {}, serr_owned(.IO_Error, msg, alloc, .IO_Failed)
			}
			raw = loaded
			raw_owned = true
		}
		chash := store_sync_content_hash(raw)

		if exists {
			ex := &next_man.files[ex_idx]
			if !bypass_skip && ex.synced_gen > 0 && ex.source_hash != 0 && ex.source_size == u64(len(raw)) && ex.source_hash == chash {
				if raw_owned && len(raw) > 0 { delete(raw, alloc) }
				if e.mtime_ns != 0 && ex.source_mtime != e.mtime_ns {
					ex.source_mtime = e.mtime_ns
					mtime_updated = true
				}
				stats.unchanged += 1
				continue
			}
			if ex.generation > ex.synced_gen && !opts.force {
				if raw_owned && len(raw) > 0 { delete(raw, alloc) }
				msg := fmt.aprintf("refusing to overwrite locally edited entry %q (pass --force to override)", ex.path, allocator = alloc)
				return {}, serr_owned(.Conflict, msg, alloc)
			}
		}

		raw_deferred := false
		if raw_owned && opts.read_file != nil && staged_bytes + u64(len(raw)) > stage_mem_cap {
			delete(raw, alloc)
			raw = nil
			raw_owned = false
			raw_deferred = true
		} else if raw_owned {
			staged_bytes += u64(len(raw))
		}

		if _, aerr := append(&pending, Pending_Sync_Item{
			entry        = e,
			raw          = raw,
			raw_owned    = raw_owned,
			raw_deferred = raw_deferred,
			content_hash = chash,
			existing_idx = ex_idx if exists else -1,
		}); aerr != nil {
			if raw_owned && len(raw) > 0 { delete(raw, alloc) }
			return {}, serr_static(.Out_Of_Memory, "out of memory staging sync item")
		}
	}

	// Check conflict guards for `--delete` BEFORE writing any blobs (scoped to active globs when set).
	delete_ids := make([dynamic]u32, 0, 8, alloc)
	defer delete(delete_ids)
	if opts.delete_missing {
		for &f in next_man.files {
			if f.path in incoming_set {
				continue
			}
			if len(compiled_globs) > 0 && !spell.glob_list_matches(compiled_globs, f.path, false) {
				continue
			}
			if f.generation > f.synced_gen && !opts.force {
				msg := fmt.aprintf("refusing to delete locally edited entry %q (pass --force to override)", f.path, allocator = alloc)
				return {}, serr_owned(.Conflict, msg, alloc)
			}
			if _, aerr := append(&delete_ids, f.file_id); aerr != nil {
				return {}, serr_static(.Out_Of_Memory, "out of memory collecting sync deletions")
			}
		}
	}

	// Nothing changed (and no mtime metadata refresh needed): leave manifest untouched.
	if len(pending) == 0 && len(delete_ids) == 0 {
		if mtime_updated {
			next_man.manifest_gen += 1
			if com_err := store_commit_manifest_locked(s, &next_man); com_err.kind != .None {
				return {}, com_err
			}
			query.destroy_manifest(&s.manifest)
			s.manifest = next_man
			next_man = {}
		}
		return stats, {}
	}

	// Pass 2: Ingest and stage blobs + hash index updates (deferring trigram index to one batch pass).
	staged_trigram := make([dynamic]Store_Trigram_Batch_Item, 0, len(pending), alloc)
	defer delete(staged_trigram)
	for &item in pending {
		cur_raw := item.raw
		cur_owned := item.raw_owned
		item.raw = nil
		item.raw_owned = false
		if item.raw_deferred && opts.read_file != nil {
			src_p := item.entry.source_path if len(item.entry.source_path) > 0 else item.entry.logical_path
			loaded, ok := opts.read_file(opts.read_ctx, src_p, alloc)
			if !ok {
				msg := fmt.aprintf("failed to re-read sync source %q", src_p, allocator = alloc)
				return {}, serr_owned(.IO_Error, msg, alloc, .IO_Failed)
			}
			cur_raw = loaded
			cur_owned = true
		}
		defer if cur_owned && len(cur_raw) > 0 { delete(cur_raw, alloc) }

		put_opts := Store_Put_Options {
			keep_raw     = opts.keep_raw,
			infer        = opts.infer,
			budget       = opts.budget,
			source_path  = item.entry.source_path,
			source_mtime = item.entry.mtime_ns,
			source_size  = u64(len(cur_raw)),
			source_hash  = store_sync_content_hash(cur_raw) if item.raw_deferred else item.content_hash,
			is_sync      = true,
		}
		ib, plain, plain_owned, ierr := store_ingest_bytes(item.entry.logical_path, cur_raw, put_opts, alloc)
		if ierr.kind != .None {
			return {}, ierr
		}
		defer destroy_ingested_blob(&ib)
		defer if plain_owned { delete(plain, alloc) }

		assigned_id, old_gen, was_existing, serr := store_stage_entry_locked(s, &next_man, item.entry.logical_path, &ib, plain, nil, false, put_opts, preserve_prev_meta = true, defer_trigram = true)
		if serr.kind != .None {
			return {}, serr
		}
		if _, aerr := append(&staged_trigram, Store_Trigram_Batch_Item{file_id = assigned_id, old_gen = old_gen}); aerr != nil {
			return {}, serr_static(.Out_Of_Memory, "out of memory batching trigram updates")
		}
		if was_existing {
			stats.updated += 1
		} else {
			stats.added += 1
		}
	}

	// Pass 3: Apply `--delete` removals via shared `store_remove_entry_locked`.
	for del_id in delete_ids {
		fidx := -1
		for &f, i in next_man.files {
			if f.file_id == del_id {
				fidx = i
				break
			}
		}
		if fidx < 0 { continue }
		if rerr := store_remove_entry_locked(&next_man, fidx, alloc); rerr.kind != .None {
			return {}, rerr
		}
		stats.deleted += 1
	}

	// Pass 4: Apply all trigram index additions, updates, and tombstones in one non-quadratic batch.
	if len(staged_trigram) > 0 {
		if terr := store_apply_trigram_batch_locked(s, &next_man, staged_trigram[:], opts.budget); terr.kind != .None {
			return {}, terr
		}
	} else if len(delete_ids) > 0 {
		if merr := store_maybe_automerge_trigram_locked(s, &next_man); merr.kind != .None {
			return {}, merr
		}
	}

	// Single atomic manifest commit for the entire sync batch.
	next_man.manifest_gen += 1
	if com_err := store_commit_manifest_locked(s, &next_man); com_err.kind != .None {
		return {}, com_err
	}
	query.destroy_manifest(&s.manifest)
	s.manifest = next_man
	next_man = {}
	return stats, {}
}

// --- Export ----------------------------------------------------------------------------------------------

@(private = "file")
fold_path_utf8 :: proc(path: string, alloc: runtime.Allocator) -> (string, bool) {
	sb := strings.builder_make(0, len(path), alloc)
	for r in path {
		lr := unicode.to_lower(r)
		buf, n := utf8.encode_rune(lr)
		if _, err := strings.write_bytes(&sb, buf[:n]); err != nil {
			strings.builder_destroy(&sb)
			return "", false
		}
	}
	return strings.to_string(sb), true
}

@(private = "file")
Export_Target :: struct {
	file_idx: int,
	path:     string,
}

// Exports stored files via `opts.write_file`, guarding path traversal, file/dir prefix clashes,
// and case-folded path collisions BEFORE writing any file. Updates `exported_gen` atomically.
@(require_results)
store_export :: proc(
	s: ^Store,
	opts := Store_Export_Options{},
) -> (stats: Store_Export_Stats, err: Store_Error) {
	if s == nil || !s.opened {
		return {}, serr_static(.Invalid_Option, "store is not open")
	}
	if opts.write_file == nil {
		return {}, serr_static(.Invalid_Option, "export write callback is nil")
	}
	alloc := s.allocator

	tok, lerr := s.io.lock_exclusive(s.io.ctx)
	if lerr != .None {
		return {}, serr_from_io(lerr, "failed to acquire exclusive store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return {}, rerr
	}
	next_man, cerr := query.clone_manifest(&s.manifest, alloc)
	if cerr != .None {
		return {}, serr_from_manifest(cerr)
	}
	defer query.destroy_manifest(&next_man)

	targets := make([dynamic]Export_Target, 0, len(next_man.files), alloc)
	defer delete(targets)

	for &f, i in next_man.files {
		if opts.changed_only && f.generation <= f.exported_gen {
			stats.skipped += 1
			continue
		}
		if _, aerr := append(&targets, Export_Target{file_idx = i, path = f.path}); aerr != nil {
			return {}, serr_static(.Out_Of_Memory, "out of memory collecting export targets")
		}
	}
	if len(targets) == 0 {
		return stats, {}
	}
	if len(targets) > 1 {
		base_sort.by(targets[:], proc(a, b: Export_Target) -> bool { return a.path < b.path })
	}

	// Pre-flight validation across ALL catalog entries BEFORE writing a single file so `--changed`
	// still detects case-folded or file/dir prefix collisions against already-exported entries.
	seen_paths := make(map[string]string, len(next_man.files) * 2 + 4, alloc)
	defer {
		for k in seen_paths { delete(k, alloc) }
		delete(seen_paths)
	}
	seen_dirs := make(map[string]struct{}, len(next_man.files) * 2 + 4, alloc)
	defer {
		for k in seen_dirs { delete(k, alloc) }
		delete(seen_dirs)
	}

	for &fe in next_man.files {
		if !query.validate_store_path(fe.path) {
			msg := fmt.aprintf("refusing to export invalid store path %q", fe.path, allocator = alloc)
			return {}, serr_owned(.Invalid_Path, msg, alloc)
		}
		key: string
		if opts.case_insensitive {
			fk, fok := fold_path_utf8(fe.path, alloc)
			if !fok { return {}, serr_static(.Out_Of_Memory, "out of memory folding export path") }
			key = fk
		} else {
			ck, cok := strings.clone(fe.path, alloc)
			if cok != nil { return {}, serr_static(.Out_Of_Memory, "out of memory cloning export path") }
			key = ck
		}
		if prev, dup := seen_paths[key]; dup {
			delete(key, alloc)
			msg := fmt.aprintf("case-insensitive path collision on export between %q and %q", prev, fe.path, allocator = alloc)
			return {}, serr_owned(.Conflict, msg, alloc)
		}
		seen_paths[key] = fe.path

		for ci in 0 ..< len(key) {
			if key[ci] == '/' {
				dir_pref := key[:ci]
				if !(dir_pref in seen_dirs) {
					dcl, derr := strings.clone(dir_pref, alloc)
					if derr != nil { return {}, serr_static(.Out_Of_Memory, "out of memory tracking export directories") }
					seen_dirs[dcl] = {}
				}
			}
		}
	}
	for k, orig in seen_paths {
		if k in seen_dirs {
			msg := fmt.aprintf("export path %q collides with a directory prefix of another entry", orig, allocator = alloc)
			return {}, serr_owned(.Conflict, msg, alloc)
		}
	}

	// Pre-flight check that every target's `origin_compression` is compressible before writing any file.
	for tgt in targets {
		fe := &next_man.files[tgt.file_idx]
		if fe.origin_compression != 0 {
			if fe.origin_compression > u8(max(engine.Compression_Kind)) {
				msg := fmt.aprintf("cannot re-compress %q: unknown compression codec", fe.path, allocator = alloc)
				return {}, serr_owned(.Write_Error, msg, alloc)
			}
			comp := engine.Compression_Kind(fe.origin_compression)
			#partial switch comp {
			case .None, .Gzip, .Zstd, .Lz4:
			case:
				msg := fmt.aprintf("cannot re-compress %q: compression codec %v is read-only", fe.path, comp, allocator = alloc)
				return {}, serr_owned(.Write_Error, msg, alloc)
			}
		}
	}

	// Write every target file (verbatim from `.raw.zst` when `has_raw`, else encoded in `origin_format`,
	// re-compressed when `origin_compression != .None`).
	any_gen_updated := false
	for tgt in targets {
		fe := &next_man.files[tgt.file_idx]
		bytes, rerr := store_read_entry_bytes_locked(s, fe, nil, alloc, opts.budget)
		if rerr.kind != .None {
			return {}, rerr
		}
		out_bytes := bytes
		comp_owned := false
		if fe.origin_compression != 0 && fe.origin_compression <= u8(max(engine.Compression_Kind)) {
			comp := engine.Compression_Kind(fe.origin_compression)
			if comp != .None {
				cbytes, cerr2 := engine.compress_bytes(comp, bytes, {}, alloc)
				if cerr2 != .None {
					delete(bytes, alloc)
					return {}, serr_static(.Write_Error, "failed to re-compress exported file")
				}
				out_bytes = cbytes
				comp_owned = true
			}
		}
		werr := opts.write_file(opts.write_ctx, fe.path, out_bytes)
		nbytes := u64(len(out_bytes))
		if comp_owned { delete(out_bytes, alloc) }
		delete(bytes, alloc)
		if werr != .None {
			msg := fmt.aprintf("failed to export %q", fe.path, allocator = alloc)
			return {}, serr_owned(.IO_Error, msg, alloc, werr)
		}
		if fe.exported_gen != fe.generation {
			fe.exported_gen = fe.generation
			any_gen_updated = true
		}
		stats.exported += 1
		stats.bytes += nbytes
	}

	if any_gen_updated {
		next_man.manifest_gen += 1
		if com_err := store_commit_manifest_locked(s, &next_man); com_err.kind != .None {
			return {}, com_err
		}
		query.destroy_manifest(&s.manifest)
		s.manifest = next_man
		next_man = {}
	}
	return stats, {}
}
