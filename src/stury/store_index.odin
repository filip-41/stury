package stury

import "base:runtime"
import "core:strings"
import "stury:engine"
import "stury:lib/base/kernel"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"
import "stury:lib/query"

// Store equality hash index management (`store_index_add`, `store_index_rm`, `store_index_ls`),
// incremental delta updates on `put`/`edit`/`sync`, auto-compaction when `len(delta_segs) > 16`,
// and full delta merging for `store_compact`.

// Allocates the next non-zero segment generation counter inside `next_man`.
@(private)
store_alloc_seg_gen :: proc "contextless" (next_man: ^query.Store_Manifest) -> u64 {
	g := next_man.next_seg_gen
	if g == 0 { g = 1 }
	next_man.next_seg_gen = g + 1
	return g
}

// Appends `extra` delta entries to `ix.delta_segs` using `alloc`.
@(private)
store_append_index_deltas :: proc(
	ix: ^query.Store_Index_Entry,
	extra: []query.Store_Delta_Seg,
	alloc: runtime.Allocator,
) -> Store_Error {
	if len(extra) == 0 {
		return {}
	}
	old_n := len(ix.delta_segs)
	new_ds, derr := make([]query.Store_Delta_Seg, old_n + len(extra), alloc)
	if derr != nil {
		return serr_static(.Out_Of_Memory, "out of memory recording index delta")
	}
	if old_n > 0 {
		copy(new_ds[:old_n], ix.delta_segs)
		delete(ix.delta_segs, alloc)
	}
	copy(new_ds[old_n:], extra)
	ix.delta_segs = new_ds
	return {}
}

@(private = "file")
validate_index_name :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 || len(name) > 256 {
		return false
	}
	raw := transmute([]u8)name
	if valid, _ := kernel.utf8_valid(raw); !valid {
		return false
	}
	for b in raw {
		if b < 0x20 || b == 0x7F || b == '/' || b == '\\' {
			return false
		}
	}
	return true
}

@(private = "file")
index_one_record :: proc(
	b: ^query.Store_Hash_Builder,
	h: ^query.Heap,
	rec: query.Value,
	kp: ^query.Store_Key_Path,
	posting: query.Store_Posting,
	is_index_add: bool,
) -> Store_Error {
	kv, kst := query.store_extract_key_value(h, rec, kp)
	if kst != .Ok {
		return serr_static(.Out_Of_Memory, "out of memory extracting index key")
	}
	defer query.release(h, kv)
	if aerr := query.store_hash_builder_add_value(b, h, kv, posting); aerr != .None {
		return serr_from_hash_index(aerr, is_index_add = is_index_add)
	}
	return {}
}

// Builds a sealed `query.Store_Hash_Segment` over all records of a single `.bstury` blob according
// to `record_mode` (`.Single_Doc`, `.Tabular_Rows`, or `.Framed_Docs`).
@(private)
store_build_hash_segment_from_blob :: proc(
	file_id: u32,
	record_mode: query.Store_Record_Mode,
	blob: []u8,
	kp: ^query.Store_Key_Path,
	seed: u64,
	unique: bool,
	budget: tape.Budget,
	allocator: runtime.Allocator,
	is_index_add := false,
) -> (seg: query.Store_Hash_Segment, err: Store_Error) {
	b: query.Store_Hash_Builder
	query.store_hash_builder_init(&b, seed, unique, allocator)
	defer query.store_hash_builder_destroy(&b)

	h: query.Heap
	query.heap_init(&h, allocator, budget.memory, clamp_depth(budget.depth))
	defer query.heap_destroy(&h)

	lopts := engine.Bstury_Load_Options{limits = engine.bstury_limits_from_budget(budget)}

	if record_mode == .Framed_Docs {
		stream, lerr := engine.bstury_load_documents(blob, lopts, allocator)
		if lerr.kind != .None {
			return {}, serr_static(.Corrupt_Blob, "failed to decode stored framed document for indexing")
		}
		defer engine.bstury_destroy(&stream)
		for i in 0 ..< len(stream.docs) {
			dv, dst := query.document_value(&h, stream.docs[i].document, owned = false)
			if dst != .Ok {
				return {}, serr_static(.Out_Of_Memory, "out of memory indexing framed document")
			}
			ierr := index_one_record(&b, &h, dv, kp, {file_id = file_id, record_ref = u32(i)}, is_index_add)
			query.release(&h, dv)
			if ierr.kind != .None {
				return {}, ierr
			}
		}
	} else {
		ld, lerr := engine.bstury_load_document(blob, lopts, allocator)
		if lerr.kind != .None {
			return {}, serr_static(.Corrupt_Blob, "failed to decode stored document for indexing")
		}
		defer engine.bstury_destroy(&ld)
		dv, dst := query.document_value(&h, ld.document, owned = false)
		if dst != .Ok {
			return {}, serr_static(.Out_Of_Memory, "out of memory indexing document")
		}
		defer query.release(&h, dv)

		is_array_records := record_mode == .Tabular_Rows || (len(ld.document.nodes) > 0 && ld.document.nodes[0].kind == .Array)
		if is_array_records {
			cur, cst := query.cursor_open(&h, dv)
			if cst != .Ok {
				return {}, serr_static(.Out_Of_Memory, "out of memory iterating rows for indexing")
			}
			defer query.cursor_close(&cur)
			ref := u32(0)
			for {
				k, row, more, nst := query.cursor_next(&h, &cur)
				query.release(&h, k)
				if nst != .Ok {
					query.release(&h, row)
					return {}, serr_static(.Out_Of_Memory, "out of memory reading row for indexing")
				}
				if !more {
					break
				}
				ierr := index_one_record(&b, &h, row, kp, {file_id = file_id, record_ref = ref}, is_index_add)
				query.release(&h, row)
				if ierr.kind != .None {
					return {}, ierr
				}
				ref += 1
			}
		} else {
			if ierr := index_one_record(&b, &h, dv, kp, {file_id = file_id, record_ref = 0}, is_index_add); ierr.kind != .None {
				return {}, ierr
			}
		}
	}

	built, ferr := query.store_hash_builder_finish(&b, allocator)
	if ferr != .None {
		return {}, serr_from_hash_index(ferr)
	}
	return built, {}
}

@(private)
store_write_hash_segment_locked :: proc(
	s: ^Store,
	idx_id: u32,
	seg_gen: u64,
	seg: ^query.Store_Hash_Segment,
) -> Store_Error {
	encoded, eerr := query.encode_store_hash_segment(seg, s.allocator)
	if eerr != .None {
		return serr_from_hash_index(eerr)
	}
	defer delete(encoded, s.allocator)

	rel, rok := store_index_rel_path(idx_id, seg_gen, s.allocator)
	if !rok {
		return serr_static(.Out_Of_Memory, "out of memory formatting index segment path")
	}
	defer delete(rel, s.allocator)

	if werr := s.io.write_atomic(s.io.ctx, rel, encoded); werr != .None {
		return serr_from_io(werr, "failed to write index segment")
	}
	return {}
}

@(private)
store_read_hash_segment_locked :: proc(
	s: ^Store,
	idx_id: u32,
	seg_gen: u64,
	allocator: runtime.Allocator,
) -> (seg: query.Store_Hash_Segment, err: Store_Error) {
	rel, rok := store_index_rel_path(idx_id, seg_gen, allocator)
	if !rok {
		return {}, serr_static(.Out_Of_Memory, "out of memory formatting index segment path")
	}
	defer delete(rel, allocator)

	raw, rerr := s.io.read_file(s.io.ctx, rel, allocator)
	if rerr != .None {
		return {}, serr_from_io(rerr, "failed to read index segment")
	}
	defer delete(raw, allocator)

	dec, derr := query.decode_store_hash_segment(raw, allocator)
	if derr != .None {
		return {}, serr_from_hash_index(derr)
	}
	return dec, {}
}

// Merges `ix.base_seg_gen + ix.delta_segs` into a single clean base segment and updates `ix` in `next_man`.
// Caller holds `lock_exclusive`.
@(private)
store_merge_hash_index_locked :: proc(
	s: ^Store,
	next_man: ^query.Store_Manifest,
	ix: ^query.Store_Index_Entry,
) -> Store_Error {
	if ix.kind != .Hash || len(ix.delta_segs) == 0 {
		return {}
	}
	alloc := s.allocator

	active_files, aferr := make([]query.Store_Active_File, len(next_man.files), alloc)
	if aferr != nil {
		return serr_static(.Out_Of_Memory, "out of memory building active file table")
	}
	defer delete(active_files, alloc)
	for &f, i in next_man.files {
		active_files[i] = {file_id = f.file_id, file_gen = f.generation}
	}

	base_seg: query.Store_Hash_Segment
	has_base := false
	defer if has_base { query.destroy_store_hash_segment(&base_seg) }
	if ix.base_seg_gen > 0 {
		bs, berr := store_read_hash_segment_locked(s, ix.idx_id, ix.base_seg_gen, alloc)
		if berr.kind != .None {
			return berr
		}
		base_seg = bs
		has_base = true
	}

	delta_segs_owned, dserr := make([]query.Store_Hash_Segment, len(ix.delta_segs), alloc)
	if dserr != nil {
		return serr_static(.Out_Of_Memory, "out of memory loading delta segments")
	}
	delta_loaded, dlerr := make([]bool, len(ix.delta_segs), alloc)
	if dlerr != nil {
		delete(delta_segs_owned, alloc)
		return serr_static(.Out_Of_Memory, "out of memory tracking delta segments")
	}
	loaded_deltas, lderr := make([]query.Store_Loaded_Delta, len(ix.delta_segs), alloc)
	if lderr != nil {
		delete(delta_loaded, alloc)
		delete(delta_segs_owned, alloc)
		return serr_static(.Out_Of_Memory, "out of memory loading delta descriptors")
	}
	defer {
		for i in 0 ..< len(delta_segs_owned) {
			if delta_loaded[i] {
				query.destroy_store_hash_segment(&delta_segs_owned[i])
			}
		}
		delete(loaded_deltas, alloc)
		delete(delta_loaded, alloc)
		delete(delta_segs_owned, alloc)
	}

	for ds, i in ix.delta_segs {
		loaded_deltas[i].meta = ds
		if !ds.tombstone && ds.seg_gen > 0 {
			dseg, derr := store_read_hash_segment_locked(s, ix.idx_id, ds.seg_gen, alloc)
			if derr.kind != .None {
				return derr
			}
			delta_segs_owned[i] = dseg
			delta_loaded[i] = true
			loaded_deltas[i].seg = &delta_segs_owned[i]
		}
	}

	merged, merr := query.store_hash_merge_segments(
		&base_seg if has_base else nil,
		loaded_deltas,
		active_files,
		ix.seed,
		ix.unique,
		alloc,
	)
	if merr != .None {
		return serr_from_hash_index(merr)
	}
	defer query.destroy_store_hash_segment(&merged)

	new_gen := store_alloc_seg_gen(next_man)

	if werr := store_write_hash_segment_locked(s, ix.idx_id, new_gen, &merged); werr.kind != .None {
		return werr
	}
	ix.base_seg_gen = new_gen
	delete(ix.delta_segs, alloc)
	ix.delta_segs = nil
	return {}
}

// Updates every active hash index targeting `entry.file_id` (and optionally the store-wide trigram
// index when `!defer_trigram`) inside `next_man` under `lock_exclusive`.
@(private)
store_update_indexes_for_file_locked :: proc(
	s: ^Store,
	next_man: ^query.Store_Manifest,
	entry: ^query.Store_File_Entry,
	old_gen: u64,
	bstury_bytes: []u8,
	budget: tape.Budget,
	defer_trigram := false,
) -> Store_Error {
	alloc := s.allocator
	for &ix in next_man.indexes {
		if ix.kind != .Hash || ix.file_id != entry.file_id {
			continue
		}
		kp, perr := query.store_parse_key_path(ix.path_expr, alloc)
		if perr != .None {
			return serr_from_hash_index(perr)
		}
		defer query.store_key_path_destroy(&kp)

		new_seg, berr := store_build_hash_segment_from_blob(
			entry.file_id,
			entry.record_mode,
			bstury_bytes,
			&kp,
			ix.seed,
			ix.unique,
			budget,
			alloc,
		)
		if berr.kind != .None {
			return berr
		}
		defer query.destroy_store_hash_segment(&new_seg)

		seg_gen := store_alloc_seg_gen(next_man)

		if werr := store_write_hash_segment_locked(s, ix.idx_id, seg_gen, &new_seg); werr.kind != .None {
			return werr
		}

		// Append tombstone (for old_gen) + live delta entry, then auto-merge if > 16 deltas.
		add_n := 2 if old_gen > 0 else 1
		if len(ix.delta_segs) + add_n > query.STORE_INDEX_MAX_DELTAS {
			// Single-file hash index: `new_seg` already represents the complete clean base segment.
			ix.base_seg_gen = seg_gen
			if len(ix.delta_segs) > 0 {
				delete(ix.delta_segs, alloc)
				ix.delta_segs = nil
			}
		} else {
			buf: [2]query.Store_Delta_Seg
			n := 0
			if old_gen > 0 {
				buf[n] = {seg_gen = 0, file_id = entry.file_id, file_gen = old_gen, tombstone = true}
				n += 1
			}
			buf[n] = {seg_gen = seg_gen, file_id = entry.file_id, file_gen = entry.generation, tombstone = false}
			n += 1
			if derr := store_append_index_deltas(&ix, buf[:n], alloc); derr.kind != .None {
				return derr
			}
		}
	}
	if !defer_trigram {
		if terr := store_update_trigram_for_file_locked(s, next_man, entry, old_gen, bstury_bytes, budget); terr.kind != .None {
			return terr
		}
	}
	return {}
}

// Declares and builds a persistent equality hash index on `file_ref` at `path_expr`
// (plain column name or RFC 6901 JSON Pointer) under `lock_exclusive`.
@(require_results)
store_index_add :: proc(
	s: ^Store,
	name: string,
	file_ref: string,
	path_expr: string,
	unique := false,
	budget := tape.Budget{},
) -> (idx_id: u32, err: Store_Error) {
	if s == nil || !s.opened {
		return 0, serr_static(.Invalid_Option, "store is not open")
	}
	if !validate_index_name(name) {
		return 0, serr_static(.Invalid_Option, "invalid index name")
	}
	if name == STORE_TRIGRAM_INDEX_NAME {
		return 0, serr_static(.Invalid_Option, "index name \"_trigram\" is reserved for the built-in trigram search index")
	}
	kp, perr := query.store_parse_key_path(path_expr, s.allocator)
	if perr != .None {
		return 0, serr_from_hash_index(perr, is_index_add = true)
	}
	defer query.store_key_path_destroy(&kp)

	tok, lerr := s.io.lock_exclusive(s.io.ctx)
	if lerr != .None {
		return 0, serr_from_io(lerr, "failed to acquire exclusive store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return 0, rerr
	}
	next_man, cerr := query.clone_manifest(&s.manifest, s.allocator)
	if cerr != .None {
		return 0, serr_from_manifest(cerr)
	}
	defer query.destroy_manifest(&next_man)

	for &existing in next_man.indexes {
		if existing.name == name {
			return 0, serr_static(.Already_Exists, "index with that name already exists")
		}
	}

	fidx, found := query.store_find_entry(&next_man, file_ref)
	if !found {
		return 0, serr_static(.Not_Found, "target file not found in store")
	}
	fe := &next_man.files[fidx]

	if next_man.next_idx_id == max(u32) {
		return 0, serr_static(.Invalid_Option, "store index ID space exhausted")
	}
	assigned_id := next_man.next_idx_id
	if assigned_id == 0 { assigned_id = 1 }
	next_man.next_idx_id = assigned_id + 1

	seg_gen := store_alloc_seg_gen(&next_man)

	seed := query.store_hash_default_seed(assigned_id)

	bst_rel, brok := store_blob_rel_path(fe.file_id, fe.generation, ".bstury", s.allocator)
	if !brok {
		return 0, serr_static(.Out_Of_Memory, "out of memory formatting blob path")
	}
	defer delete(bst_rel, s.allocator)

	blob, bread_err := s.io.read_file(s.io.ctx, bst_rel, s.allocator)
	if bread_err != .None {
		return 0, serr_from_io(bread_err, "failed to read stored document for indexing")
	}
	defer delete(blob, s.allocator)

	seg, berr := store_build_hash_segment_from_blob(fe.file_id, fe.record_mode, blob, &kp, seed, unique, budget, s.allocator, is_index_add = true)
	if berr.kind != .None {
		return 0, berr
	}
	defer query.destroy_store_hash_segment(&seg)

	if werr := store_write_hash_segment_locked(s, assigned_id, seg_gen, &seg); werr.kind != .None {
		return 0, werr
	}

	ix := query.Store_Index_Entry {
		idx_id       = assigned_id,
		kind         = .Hash,
		file_id      = fe.file_id,
		unique       = unique,
		key_mode     = transmute(u8)query.STORE_HASH_KEY_MODE,
		seed         = seed,
		base_seg_gen = seg_gen,
	}
	ix_ok := false
	defer if !ix_ok { query.destroy_index_entry(&ix, s.allocator) }

	nm_cl, nerr := strings.clone(name, s.allocator)
	if nerr != nil { return 0, serr_static(.Out_Of_Memory, "out of memory cloning index name") }
	ix.name = nm_cl

	pe_cl, peerr := strings.clone(path_expr, s.allocator)
	if peerr != nil { return 0, serr_static(.Out_Of_Memory, "out of memory cloning index path") }
	ix.path_expr = pe_cl

	if _, aerr := append(&next_man.indexes, ix); aerr != nil {
		return 0, serr_static(.Out_Of_Memory, "out of memory appending index entry")
	}
	ix_ok = true
	next_man.manifest_gen += 1

	if com_err := store_commit_manifest_locked(s, &next_man); com_err.kind != .None {
		return 0, com_err
	}
	query.destroy_manifest(&s.manifest)
	s.manifest = next_man
	next_man = {}
	return assigned_id, {}
}

// Drops a declared index by name under `lock_exclusive` (segments are reclaimed by `store_compact`).
@(require_results)
store_index_rm :: proc(s: ^Store, name: string) -> Store_Error {
	if s == nil || !s.opened {
		return serr_static(.Invalid_Option, "store is not open")
	}
	if len(name) == 0 {
		return serr_static(.Invalid_Option, "index name is empty")
	}
	tok, lerr := s.io.lock_exclusive(s.io.ctx)
	if lerr != .None {
		return serr_from_io(lerr, "failed to acquire exclusive store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return rerr
	}
	next_man, cerr := query.clone_manifest(&s.manifest, s.allocator)
	if cerr != .None {
		return serr_from_manifest(cerr)
	}
	defer query.destroy_manifest(&next_man)

	found_idx := -1
	for &ix, i in next_man.indexes {
		if ix.name == name {
			found_idx = i
			break
		}
	}
	if found_idx < 0 {
		return serr_static(.Not_Found, "index not found in store")
	}
	if next_man.indexes[found_idx].kind == .Trigram {
		return serr_static(.Invalid_Option, "cannot remove built-in trigram search index")
	}
	query.destroy_index_entry(&next_man.indexes[found_idx], s.allocator)
	ordered_remove(&next_man.indexes, found_idx)
	next_man.manifest_gen += 1

	if com_err := store_commit_manifest_locked(s, &next_man); com_err.kind != .None {
		return com_err
	}
	query.destroy_manifest(&s.manifest)
	s.manifest = next_man
	next_man = {}
	return {}
}

// Lists declared indexes from `manifest.stdb` only under `lock_shared` (sorted by `name` ascending).
// Caller frees with `store_destroy_index_entries`.
@(require_results)
store_index_ls :: proc(
	s: ^Store,
	allocator := context.allocator,
) -> (entries: []query.Store_Index_Entry, err: Store_Error) {
	if s == nil || !s.opened {
		return nil, serr_static(.Invalid_Option, "store is not open")
	}
	tok, lerr := s.io.lock_shared(s.io.ctx)
	if lerr != .None {
		return nil, serr_from_io(lerr, "failed to acquire shared store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return nil, rerr
	}
	if len(s.manifest.indexes) == 0 {
		return nil, {}
	}
	out, aerr := make([]query.Store_Index_Entry, len(s.manifest.indexes), allocator)
	if aerr != nil {
		return nil, serr_static(.Out_Of_Memory, "out of memory listing indexes")
	}
	for &ix, i in s.manifest.indexes {
		cl, cerr := query.clone_index_entry(&ix, allocator)
		if cerr != .None {
			for j in 0 ..< i { query.destroy_index_entry(&out[j], allocator) }
			delete(out, allocator)
			return nil, serr_from_manifest(cerr)
		}
		out[i] = cl
	}
	if len(out) > 1 {
		base_sort.by(out, proc(a, b: query.Store_Index_Entry) -> bool { return a.name < b.name })
	}
	return out, {}
}

store_destroy_index_entries :: proc(entries: []query.Store_Index_Entry, allocator := context.allocator) {
	for &e in entries {
		query.destroy_index_entry(&e, allocator)
	}
	if len(entries) > 0 {
		delete(entries, allocator)
	}
}
