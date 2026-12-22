package stury

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"
import "stury:engine"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

// Store-wide trigram index maintenance and ranked fuzzy search (`store_search`).
//
// Invariants:
// - Freestanding (`freestanding_wasm32` clean): zero `core:os`, zero `context.temp_allocator`,
//   zero mutable globals.
// - Queries with >= 3 runes (and no < 3-rune tokens) probe the layered trigram index first and cap
//   candidates at `top_k = max(limit * 8, 256)` BEFORE opening any `.bstury` blobs.
// - Short queries (`< 3` runes, multi-token queries with `< 3`-rune tokens, or `<= 6`-rune queries
//   with zero trigram hits) use a bounded direct scan so short CJK, typos, and subsequences stay
//   searchable while longer absent queries (`> 6` runes) open zero blobs.
// - Results are sorted deterministically by `(score DESC, path ASC, record_ref ASC, field_path ASC, matched_kind ASC)`.

@(private = "file")
STORE_SEARCH_DEFAULT_LIMIT :: 20
@(private = "file")
STORE_SEARCH_MAX_LIMIT :: 10_000
@(private = "file")
STORE_SEARCH_DEFAULT_FALLBACK_RECORDS :: u64(100_000)

Store_Search_Scope :: enum u8 {
	All,
	Keys_Only,
	Values_Only,
}

Store_Search_Stats :: struct {
	blobs_opened:      u64,
	candidates_scored: u64,
	used_trigram:      bool,
}

Store_Search_Options :: struct {
	limit:          int, // default 20 when <= 0; clamped to 10_000
	globs:          []string,
	compiled_globs: []spell.Glob,
	scope:          Store_Search_Scope,
	snippet_width:  int, // default 80 runes when <= 0
	budget:         tape.Budget,
	stats:          ^Store_Search_Stats,
}

Store_Search_Hit :: struct {
	path:         string,
	alias:        string,
	record_ref:   u32,
	field_path:   string, // RFC 6901 JSON Pointer
	matched_kind: string, // static `"key"` or `"value"`
	score:        i32,
	snippet:      string,
}

@(private)
Store_Trigram_Batch_Item :: struct {
	file_id: u32,
	old_gen: u64,
}

@(private = "file")
store_destroy_search_hit :: proc(hit: ^Store_Search_Hit, allocator := context.allocator) {
	if hit == nil { return }
	if len(hit.path) > 0       { delete(hit.path, allocator) }
	if len(hit.alias) > 0      { delete(hit.alias, allocator) }
	if len(hit.field_path) > 0 { delete(hit.field_path, allocator) }
	if len(hit.snippet) > 0    { delete(hit.snippet, allocator) }
	hit^ = {}
}

store_destroy_search_hits :: proc(hits: []Store_Search_Hit, allocator := context.allocator) {
	for &h in hits {
		store_destroy_search_hit(&h, allocator)
	}
	if len(hits) > 0 {
		delete(hits, allocator)
	}
}

// --- Shared Budget, Error Mapping, Layer Loading & Blob Indexing Helpers ---------------------------------

@(private = "file")
serr_from_bstury :: proc "contextless" (err: engine.Bstury_Error, fallback: string) -> Store_Error {
	#partial switch err.kind {
	case .None:          return {}
	case .Out_Of_Memory: return serr_static(.Out_Of_Memory, "out of memory decoding stored document")
	case .Limit:         return serr_static(.Query_Error, "stored document decode exceeded resource budget")
	case:                return serr_static(.Corrupt_Blob, fallback)
	}
}

@(private = "file")
store_read_bounded_locked :: proc(
	s: ^Store,
	rel_path: string,
	budget: tape.Budget,
	mem_used: ^u64,
	err_msg: string,
	allocator: runtime.Allocator,
) -> (data: []u8, err: Store_Error) {
	if budget.memory > 0 {
		if st, serr := s.io.stat_path(s.io.ctx, rel_path); serr == .None && st.exists {
			if st.size > budget.memory || (mem_used != nil && st.size > budget.memory - mem_used^) {
				return nil, serr_static(.Query_Error, "store search exceeded memory budget")
			}
		}
	}
	raw, rerr := s.io.read_file(s.io.ctx, rel_path, allocator)
	if rerr != .None {
		return nil, serr_from_io(rerr, err_msg)
	}
	if budget.memory > 0 {
		sz := u64(len(raw))
		if sz > budget.memory || (mem_used != nil && sz > budget.memory - mem_used^) {
			delete(raw, allocator)
			return nil, serr_static(.Query_Error, "store search exceeded memory budget")
		}
		if mem_used != nil {
			mem_used^ += sz
		}
	}
	return raw, {}
}

@(private)
store_find_trigram_index :: proc "contextless" (m: ^query.Store_Manifest) -> (idx: int, ok: bool) {
	if m == nil {
		return -1, false
	}
	for &ix, i in m.indexes {
		if ix.kind == .Trigram && ix.file_id == 0 {
			return i, true
		}
	}
	return -1, false
}

@(private = "file")
store_index_blob_into_trigram_builder :: proc(
	b: ^query.Store_Trigram_Builder,
	file_id: u32,
	record_mode: query.Store_Record_Mode,
	blob: []u8,
	budget: tape.Budget,
	allocator: runtime.Allocator,
) -> Store_Error {
	lopts := engine.Bstury_Load_Options{limits = engine.bstury_limits_from_budget(budget)}
	if record_mode == .Framed_Docs {
		stream, lerr := engine.bstury_load_documents(blob, lopts, allocator)
		if lerr.kind != .None {
			return serr_from_bstury(lerr, "failed to decode stored framed document for trigram indexing")
		}
		defer engine.bstury_destroy(&stream)
		for i in 0 ..< len(stream.docs) {
			if ierr := query.store_trigram_builder_index_document(b, &stream.docs[i].document, file_id, .Framed_Docs, u32(i)); ierr != .None {
				return serr_from_trigram_index(ierr)
			}
		}
		return {}
	}
	ld, lerr := engine.bstury_load_document(blob, lopts, allocator)
	if lerr.kind != .None {
		return serr_from_bstury(lerr, "failed to decode stored document for trigram indexing")
	}
	defer engine.bstury_destroy(&ld)
	if ierr := query.store_trigram_builder_index_document(b, &ld.document, file_id, record_mode, 0); ierr != .None {
		return serr_from_trigram_index(ierr)
	}
	return {}
}

@(private)
store_build_trigram_segment_from_blob :: proc(
	file_id: u32,
	record_mode: query.Store_Record_Mode,
	blob: []u8,
	budget: tape.Budget,
	allocator: runtime.Allocator,
) -> (seg: query.Store_Trigram_Segment, err: Store_Error) {
	b: query.Store_Trigram_Builder
	query.store_trigram_builder_init(&b, allocator)
	defer query.store_trigram_builder_destroy(&b)

	if ierr := store_index_blob_into_trigram_builder(&b, file_id, record_mode, blob, budget, allocator); ierr.kind != .None {
		return {}, ierr
	}
	built, ferr := query.store_trigram_builder_finish(&b, allocator)
	if ferr != .None {
		return {}, serr_from_trigram_index(ferr)
	}
	return built, {}
}

@(private = "file")
store_write_trigram_segment_locked :: proc(
	s: ^Store,
	idx_id: u32,
	seg_gen: u64,
	seg: ^query.Store_Trigram_Segment,
) -> Store_Error {
	encoded, eerr := query.encode_store_trigram_segment(seg, s.allocator)
	if eerr != .None {
		return serr_from_trigram_index(eerr)
	}
	defer delete(encoded, s.allocator)

	rel, rok := store_index_rel_path(idx_id, seg_gen, s.allocator)
	if !rok {
		return serr_static(.Out_Of_Memory, "out of memory formatting trigram index segment path")
	}
	defer delete(rel, s.allocator)

	if werr := s.io.write_atomic(s.io.ctx, rel, encoded); werr != .None {
		return serr_from_io(werr, "failed to write trigram index segment")
	}
	return {}
}

@(private = "file")
store_read_trigram_segment_locked :: proc(
	s: ^Store,
	idx_id: u32,
	seg_gen: u64,
	budget: tape.Budget,
	mem_used: ^u64,
	allocator: runtime.Allocator,
) -> (seg: query.Store_Trigram_Segment, err: Store_Error) {
	rel, rok := store_index_rel_path(idx_id, seg_gen, allocator)
	if !rok {
		return {}, serr_static(.Out_Of_Memory, "out of memory formatting trigram index segment path")
	}
	defer delete(rel, allocator)

	raw, rerr := store_read_bounded_locked(s, rel, budget, mem_used, "failed to read trigram index segment", allocator)
	if rerr.kind != .None {
		return {}, rerr
	}
	defer delete(raw, allocator)

	dec, derr := query.decode_store_trigram_segment(raw, allocator)
	if derr != .None {
		return {}, serr_from_trigram_index(derr)
	}
	return dec, {}
}

@(private = "file")
Store_Trigram_Layers :: struct {
	base:         query.Store_Trigram_Segment,
	has_base:     bool,
	delta_owned:  []query.Store_Trigram_Segment,
	delta_loaded: []bool,
	deltas:       []query.Store_Trigram_Loaded_Delta,
	allocator:    runtime.Allocator,
}

@(private = "file")
store_destroy_trigram_layers :: proc(l: ^Store_Trigram_Layers) {
	if l == nil { return }
	a := l.allocator
	if l.has_base {
		query.destroy_store_trigram_segment(&l.base)
	}
	n_loaded := min(len(l.delta_owned), len(l.delta_loaded))
	for i in 0 ..< n_loaded {
		if l.delta_loaded[i] {
			query.destroy_store_trigram_segment(&l.delta_owned[i])
		}
	}
	if len(l.deltas) > 0       { delete(l.deltas, a) }
	if len(l.delta_loaded) > 0 { delete(l.delta_loaded, a) }
	if len(l.delta_owned) > 0  { delete(l.delta_owned, a) }
	l^ = {}
}

// Loads ONLY the base/delta trigram segments that own at least one file in `active_files`.
@(private = "file")
store_load_trigram_layers_locked :: proc(
	s: ^Store,
	ix: ^query.Store_Index_Entry,
	active_files: []query.Store_Active_File,
	budget: tape.Budget,
	mem_used: ^u64,
	allocator: runtime.Allocator,
) -> (layers: Store_Trigram_Layers, err: Store_Error) {
	res := Store_Trigram_Layers{allocator = allocator}
	if len(active_files) == 0 {
		return res, {}
	}
	owners, need_base, ook := query.store_trigram_owner_map(ix.delta_segs, active_files, allocator)
	if !ook {
		return {}, serr_static(.Out_Of_Memory, "out of memory building trigram owner table")
	}
	defer delete(owners)
	defer if err.kind != .None {
		store_destroy_trigram_layers(&res)
	}

	if need_base && ix.base_seg_gen > 0 {
		bs, berr := store_read_trigram_segment_locked(s, ix.idx_id, ix.base_seg_gen, budget, mem_used, allocator)
		if berr.kind != .None { return {}, berr }
		res.base = bs
		res.has_base = true
	}

	if len(ix.delta_segs) > 0 {
		d_owned, e1 := make([]query.Store_Trigram_Segment, len(ix.delta_segs), allocator)
		if e1 != nil { return {}, serr_static(.Out_Of_Memory, "out of memory loading trigram deltas") }
		res.delta_owned = d_owned

		d_loaded, e2 := make([]bool, len(ix.delta_segs), allocator)
		if e2 != nil { return {}, serr_static(.Out_Of_Memory, "out of memory tracking trigram deltas") }
		res.delta_loaded = d_loaded

		d_list, e3 := make([]query.Store_Trigram_Loaded_Delta, len(ix.delta_segs), allocator)
		if e3 != nil { return {}, serr_static(.Out_Of_Memory, "out of memory allocating trigram delta table") }
		res.deltas = d_list

		for ds, di in ix.delta_segs {
			res.deltas[di].meta = ds
			if !ds.tombstone && ds.seg_gen > 0 {
				if layer, is_act := owners[ds.file_id]; is_act && layer == di + 1 {
					dseg, derr := store_read_trigram_segment_locked(s, ix.idx_id, ds.seg_gen, budget, mem_used, allocator)
					if derr.kind != .None { return {}, derr }
					res.delta_owned[di] = dseg
					res.delta_loaded[di] = true
					res.deltas[di].seg = &res.delta_owned[di]
				}
			}
		}
	}
	return res, {}
}

// Lazily creates and backfills the store-wide `_trigram` index if absent on an older manifest.
// Caller holds `lock_exclusive`.
@(private = "file")
store_ensure_trigram_index_locked :: proc(
	s: ^Store,
	next_man: ^query.Store_Manifest,
	exclude_file_id: u32,
	budget: tape.Budget,
) -> (ix_idx: int, created_fresh: bool, err: Store_Error) {
	if existing, ok := store_find_trigram_index(next_man); ok {
		return existing, false, {}
	}
	alloc := s.allocator
	if next_man.next_idx_id == max(u32) {
		return -1, false, serr_static(.Invalid_Option, "store index ID space exhausted")
	}
	assigned_id := next_man.next_idx_id
	if assigned_id == 0 { assigned_id = 1 }
	next_man.next_idx_id = assigned_id + 1

	base_gen := u64(0)
	has_existing := false
	for &f in next_man.files {
		if f.file_id != exclude_file_id {
			has_existing = true
			break
		}
	}
	if has_existing {
		b: query.Store_Trigram_Builder
		query.store_trigram_builder_init(&b, alloc)
		defer query.store_trigram_builder_destroy(&b)

		for &f in next_man.files {
			if f.file_id == exclude_file_id { continue }
			bst_rel, brok := store_blob_rel_path(f.file_id, f.generation, ".bstury", alloc)
			if !brok { return -1, false, serr_static(.Out_Of_Memory, "out of memory formatting blob path") }
			blob, berr := s.io.read_file(s.io.ctx, bst_rel, alloc)
			delete(bst_rel, alloc)
			if berr != .None { return -1, false, serr_from_io(berr, "failed to read stored document for trigram backfill") }
			ierr := store_index_blob_into_trigram_builder(&b, f.file_id, f.record_mode, blob, budget, alloc)
			delete(blob, alloc)
			if ierr.kind != .None { return -1, false, ierr }
		}

		base_seg, ferr := query.store_trigram_builder_finish(&b, alloc)
		if ferr != .None { return -1, false, serr_from_trigram_index(ferr) }
		defer query.destroy_store_trigram_segment(&base_seg)

		base_gen = store_alloc_seg_gen(next_man)
		if werr := store_write_trigram_segment_locked(s, assigned_id, base_gen, &base_seg); werr.kind != .None {
			return -1, false, werr
		}
	}

	nm_cl, nerr := strings.clone(STORE_TRIGRAM_INDEX_NAME, alloc)
	if nerr != nil { return -1, false, serr_static(.Out_Of_Memory, "out of memory cloning trigram index name") }
	if _, aerr := append(&next_man.indexes, query.Store_Index_Entry{
		idx_id       = assigned_id,
		kind         = .Trigram,
		name         = nm_cl,
		file_id      = 0,
		base_seg_gen = base_gen,
	}); aerr != nil {
		delete(nm_cl, alloc)
		return -1, false, serr_static(.Out_Of_Memory, "out of memory registering trigram index")
	}
	return len(next_man.indexes) - 1, true, {}
}

// Merges `ix.base_seg_gen + ix.delta_segs` for a `.Trigram` index into a fresh base segment.
// Caller holds `lock_exclusive`.
@(private)
store_merge_trigram_index_locked :: proc(
	s: ^Store,
	next_man: ^query.Store_Manifest,
	ix: ^query.Store_Index_Entry,
) -> Store_Error {
	if ix.kind != .Trigram || len(ix.delta_segs) == 0 {
		return {}
	}
	alloc := s.allocator

	active_files, aferr := make([]query.Store_Active_File, len(next_man.files), alloc)
	if aferr != nil { return serr_static(.Out_Of_Memory, "out of memory building active file table") }
	defer delete(active_files, alloc)
	for &f, i in next_man.files {
		active_files[i] = {file_id = f.file_id, file_gen = f.generation}
	}

	layers, lerr := store_load_trigram_layers_locked(s, ix, active_files, {}, nil, alloc)
	if lerr.kind != .None { return lerr }
	defer store_destroy_trigram_layers(&layers)

	merged, merr := query.store_trigram_merge_segments(
		&layers.base if layers.has_base else nil,
		layers.deltas,
		active_files,
		alloc,
	)
	if merr != .None { return serr_from_trigram_index(merr) }
	defer query.destroy_store_trigram_segment(&merged)

	new_gen := store_alloc_seg_gen(next_man)
	if werr := store_write_trigram_segment_locked(s, ix.idx_id, new_gen, &merged); werr.kind != .None {
		return werr
	}
	ix.base_seg_gen = new_gen
	delete(ix.delta_segs, alloc)
	ix.delta_segs = nil
	return {}
}

// Updates the store-wide trigram index for a single new or replaced file inside `next_man` under
// `lock_exclusive`. Auto-merges into a fresh base segment whenever `len(ix.delta_segs) > 16`.
@(private)
store_update_trigram_for_file_locked :: proc(
	s: ^Store,
	next_man: ^query.Store_Manifest,
	entry: ^query.Store_File_Entry,
	old_gen: u64,
	bstury_bytes: []u8,
	budget: tape.Budget,
) -> Store_Error {
	alloc := s.allocator
	ix_idx, _, eerr := store_ensure_trigram_index_locked(s, next_man, entry.file_id, budget)
	if eerr.kind != .None {
		return eerr
	}
	ix := &next_man.indexes[ix_idx]

	delta_seg, berr := store_build_trigram_segment_from_blob(
		entry.file_id,
		entry.record_mode,
		bstury_bytes,
		budget,
		alloc,
	)
	if berr.kind != .None { return berr }
	defer query.destroy_store_trigram_segment(&delta_seg)

	seg_gen := store_alloc_seg_gen(next_man)
	if werr := store_write_trigram_segment_locked(s, ix.idx_id, seg_gen, &delta_seg); werr.kind != .None {
		return werr
	}

	buf: [2]query.Store_Delta_Seg
	n := 0
	if old_gen > 0 {
		buf[n] = {seg_gen = 0, file_id = entry.file_id, file_gen = old_gen, tombstone = true}
		n += 1
	}
	buf[n] = {seg_gen = seg_gen, file_id = entry.file_id, file_gen = entry.generation, tombstone = false}
	n += 1
	if derr := store_append_index_deltas(ix, buf[:n], alloc); derr.kind != .None {
		return derr
	}

	if len(ix.delta_segs) > query.STORE_INDEX_MAX_DELTAS {
		return store_merge_trigram_index_locked(s, next_man, ix)
	}
	return {}
}

// Applies a batch of added/updated files from `store_sync` to the trigram index in O(N) time:
// when the resulting delta count exceeds `STORE_INDEX_MAX_DELTAS`, builds ONE merged base segment
// directly (zero intermediate delta files and zero quadratic re-merges).
@(private)
store_apply_trigram_batch_locked :: proc(
	s: ^Store,
	next_man: ^query.Store_Manifest,
	items: []Store_Trigram_Batch_Item,
	budget: tape.Budget,
) -> Store_Error {
	alloc := s.allocator
	// If `_trigram` was missing on an older manifest, backfill ALL active files into one base segment and return.
	ix_idx, created_fresh, eerr := store_ensure_trigram_index_locked(s, next_man, 0, budget)
	if eerr.kind != .None {
		return eerr
	}
	if created_fresh {
		return {}
	}
	ix := &next_man.indexes[ix_idx]

	added_deltas := 0
	for it in items {
		added_deltas += 2 if it.old_gen > 0 else 1
	}

	// Fast path: small batch staying within delta cap -> write per-file deltas as usual.
	if len(ix.delta_segs) + added_deltas <= query.STORE_INDEX_MAX_DELTAS {
		for it in items {
			fe: ^query.Store_File_Entry
			for &f in next_man.files {
				if f.file_id == it.file_id {
					fe = &f
					break
				}
			}
			if fe == nil { continue }
			bst_rel, brok := store_blob_rel_path(fe.file_id, fe.generation, ".bstury", alloc)
			if !brok { return serr_static(.Out_Of_Memory, "out of memory formatting blob path") }
			blob, berr := s.io.read_file(s.io.ctx, bst_rel, alloc)
			delete(bst_rel, alloc)
			if berr != .None { return serr_from_io(berr, "failed to read synced document for trigram indexing") }
			uerr := store_update_trigram_for_file_locked(s, next_man, fe, it.old_gen, blob, budget)
			delete(blob, alloc)
			if uerr.kind != .None { return uerr }
		}
		return {}
	}

	// Batched direct rebuild: merge unchanged active files from existing layers + all batch items into ONE base segment.
	batch_set := make(map[u32]bool, len(items) * 2 + 4, alloc)
	defer delete(batch_set)
	for it in items { batch_set[it.file_id] = true }

	unchanged_active := make([dynamic]query.Store_Active_File, 0, len(next_man.files), alloc)
	defer delete(unchanged_active)
	for &f in next_man.files {
		if !(f.file_id in batch_set) {
			if _, aerr := append(&unchanged_active, query.Store_Active_File{file_id = f.file_id, file_gen = f.generation}); aerr != nil {
				return serr_static(.Out_Of_Memory, "out of memory building unchanged active list")
			}
		}
	}

	// Build one in-memory segment covering all newly added/updated files in this batch.
	b_new: query.Store_Trigram_Builder
	query.store_trigram_builder_init(&b_new, alloc)
	defer query.store_trigram_builder_destroy(&b_new)
	for &f in next_man.files {
		if !(f.file_id in batch_set) { continue }
		bst_rel, brok := store_blob_rel_path(f.file_id, f.generation, ".bstury", alloc)
		if !brok { return serr_static(.Out_Of_Memory, "out of memory formatting blob path") }
		blob, berr := s.io.read_file(s.io.ctx, bst_rel, alloc)
		delete(bst_rel, alloc)
		if berr != .None { return serr_from_io(berr, "failed to read synced document for trigram rebuild") }
		ierr := store_index_blob_into_trigram_builder(&b_new, f.file_id, f.record_mode, blob, budget, alloc)
		delete(blob, alloc)
		if ierr.kind != .None { return ierr }
	}
	// If there are unchanged active files, merge their live postings directly into `b_new` in O(total postings).
	if len(unchanged_active) > 0 {
		layers, lerr := store_load_trigram_layers_locked(s, ix, unchanged_active[:], {}, nil, alloc)
		if lerr.kind != .None { return lerr }
		defer store_destroy_trigram_layers(&layers)
		if merr := query.store_trigram_builder_merge_layers(
			&b_new,
			&layers.base if layers.has_base else nil,
			layers.deltas,
			unchanged_active[:],
		); merr != .None {
			return serr_from_trigram_index(merr)
		}
	}

	final_seg, fmerr := query.store_trigram_builder_finish(&b_new, alloc)
	if fmerr != .None { return serr_from_trigram_index(fmerr) }
	defer query.destroy_store_trigram_segment(&final_seg)

	new_gen := store_alloc_seg_gen(next_man)
	if werr := store_write_trigram_segment_locked(s, ix.idx_id, new_gen, &final_seg); werr.kind != .None {
		return werr
	}
	ix.base_seg_gen = new_gen
	if len(ix.delta_segs) > 0 {
		delete(ix.delta_segs, alloc)
		ix.delta_segs = nil
	}
	return {}
}

@(private)
store_maybe_automerge_trigram_locked :: proc(s: ^Store, next_man: ^query.Store_Manifest) -> Store_Error {
	for &ix in next_man.indexes {
		if ix.kind == .Trigram && len(ix.delta_segs) > query.STORE_INDEX_MAX_DELTAS {
			if merr := store_merge_trigram_index_locked(s, next_man, &ix); merr.kind != .None {
				return merr
			}
		}
	}
	return {}
}

// --- Document Re-Ranking & RFC 6901 Path Formatting ------------------------------------------------------

@(private = "file")
append_rfc6901_segment :: proc(buf: ^[dynamic]u8, seg: string) -> bool {
	if _, err := append(buf, '/'); err != nil { return false }
	for b in transmute([]u8)seg {
		switch b {
		case '~':
			if _, err := append(buf, '~', '0'); err != nil { return false }
		case '/':
			if _, err := append(buf, '~', '1'); err != nil { return false }
		case:
			if _, err := append(buf, b); err != nil { return false }
		}
	}
	return true
}

@(private = "file")
append_rfc6901_index :: proc(buf: ^[dynamic]u8, idx: int) -> bool {
	nbuf: [24]u8 = ---
	s := fmt.bprintf(nbuf[:], "/%d", idx)
	_, err := append(buf, ..(transmute([]u8)s))
	return err == nil
}

@(private = "file")
search_hit_less :: proc(a, b: Store_Search_Hit) -> bool {
	if a.score != b.score { return a.score > b.score }
	if a.path != b.path { return a.path < b.path }
	if a.record_ref != b.record_ref { return a.record_ref < b.record_ref }
	if a.field_path != b.field_path { return a.field_path < b.field_path }
	return a.matched_kind < b.matched_kind
}

@(private = "file")
prune_hits_to_limit :: proc(hits: ^[dynamic]Store_Search_Hit, keep: int, allocator: runtime.Allocator) {
	if len(hits) <= keep { return }
	base_sort.by(hits[:], search_hit_less)
	for i in keep ..< len(hits) {
		store_destroy_search_hit(&hits[i], allocator)
	}
	resize(hits, keep)
}

@(private = "file")
record_match_hit :: proc(
	hits: ^[dynamic]Store_Search_Hit,
	fe: ^query.Store_File_Entry,
	record_ref: u32,
	field_path: string,
	matched_kind: string,
	text: string,
	query_str: string,
	snippet_width: int,
	prune_at: int,
	prune_keep: int,
	allocator: runtime.Allocator,
) -> Store_Error {
	m := query.store_fuzzy_score(query_str, text, allocator)
	if !m.matched {
		return {}
	}
	snip, sok := query.store_fuzzy_snippet(text, m.match_lo, m.match_hi, snippet_width, allocator)
	if !sok {
		return serr_static(.Out_Of_Memory, "out of memory formatting search snippet")
	}

	hit := Store_Search_Hit {
		record_ref   = record_ref,
		matched_kind = matched_kind,
		score        = m.score,
		snippet      = snip,
	}
	hit_ok := false
	defer if !hit_ok { store_destroy_search_hit(&hit, allocator) }

	if len(fe.path) > 0 {
		pcl, perr := strings.clone(fe.path, allocator)
		if perr != nil { return serr_static(.Out_Of_Memory, "out of memory cloning hit path") }
		hit.path = pcl
	}
	if len(fe.alias) > 0 {
		acl, aerr := strings.clone(fe.alias, allocator)
		if aerr != nil { return serr_static(.Out_Of_Memory, "out of memory cloning hit alias") }
		hit.alias = acl
	}
	if len(field_path) > 0 {
		fcl, ferr := strings.clone(field_path, allocator)
		if ferr != nil { return serr_static(.Out_Of_Memory, "out of memory cloning field path") }
		hit.field_path = fcl
	}
	if _, aerr := append(hits, hit); aerr != nil {
		return serr_static(.Out_Of_Memory, "out of memory collecting search hit")
	}
	hit_ok = true
	if prune_at > 0 && len(hits) >= prune_at {
		prune_hits_to_limit(hits, prune_keep, allocator)
	}
	return {}
}

// Walks a single record subtree (`root_idx` inside `doc`), computing exact fuzzy scores,
// RFC 6901 field paths, `matched_kind`, and UTF-8-safe snippets for all matching keys/values.
@(private = "file")
score_tape_record :: proc(
	doc: ^tape.Document,
	root_idx: tape.Node_Index,
	fe: ^query.Store_File_Entry,
	record_ref: u32,
	query_str: string,
	scope: Store_Search_Scope,
	snippet_width: int,
	max_depth: int,
	step_limit: u64,
	steps_used: ^u64,
	prune_at: int,
	prune_keep: int,
	scratch: ^[dynamic]u8,
	path_buf: ^[dynamic]u8,
	hits: ^[dynamic]Store_Search_Hit,
	allocator: runtime.Allocator,
) -> Store_Error {
	if doc == nil || uint(root_idx) >= uint(len(doc.nodes)) {
		return {}
	}
	if step_limit > 0 {
		if steps_used^ >= step_limit {
			return serr_static(.Query_Error, "store search exceeded step budget")
		}
		steps_used^ += 1
	}

	clear(path_buf)
	root_tok := doc.nodes[root_idx]
	if root_tok.kind == .String || root_tok.kind == .Plain {
		if scope != .Keys_Only {
			txt, st := tape.decode_text_into(doc, root_tok, scratch)
			if st == .Out_Of_Memory { return serr_static(.Out_Of_Memory, "out of memory decoding text for search") }
			if st == .Ok && len(txt) > 0 {
				return record_match_hit(hits, fe, record_ref, "", "value", txt, query_str, snippet_width, prune_at, prune_keep, allocator)
			}
		}
		return {}
	}
	if root_tok.kind != .Object && root_tok.kind != .Array {
		return {}
	}

	Frame :: struct {
		ch:          tape.Children,
		is_obj:      bool,
		arr_idx:     int,
		restore_len: int,
	}
	r := tape.Reader{doc = doc}
	stack := make([dynamic]Frame, 0, 16, allocator)
	defer {
		for &fr in stack { tape.destroy_children(&fr.ch) }
		delete(stack)
	}

	ch0, pres0, cerr0 := tape.children(r, root_idx, allocator)
	if cerr0 != nil { return serr_static(.Out_Of_Memory, "out of memory walking search document") }
	if pres0 != .Found { return {} }
	if _, aerr := append(&stack, Frame{ch = ch0, is_obj = root_tok.kind == .Object, restore_len = 0}); aerr != nil {
		tape.destroy_children(&ch0)
		return serr_static(.Out_Of_Memory, "out of memory pushing search walk frame")
	}

	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		kn, vn, np := tape.next_child(r, &top.ch)
		if np != .Found {
			restore := top.restore_len
			tape.destroy_children(&top.ch)
			pop(&stack)
			resize(path_buf, restore)
			continue
		}
		if step_limit > 0 {
			if steps_used^ >= step_limit {
				return serr_static(.Query_Error, "store search exceeded step budget")
			}
			steps_used^ += 1
		}

		saved_len := len(path_buf)
		if top.is_obj {
			ktok := tape.cell_key(r, top.ch) if kn == tape.NO_NODE else doc.nodes[kn]
			ks, kst := tape.decode_text_into(doc, ktok, scratch)
			if kst == .Out_Of_Memory {
				return serr_static(.Out_Of_Memory, "out of memory decoding key for search")
			}
			if kst != .Ok {
				continue
			}
			if !append_rfc6901_segment(path_buf, ks) {
				return serr_static(.Out_Of_Memory, "out of memory building RFC 6901 path")
			}
			if scope != .Values_Only && len(ks) > 0 {
				if herr := record_match_hit(hits, fe, record_ref, string(path_buf[:]), "key", ks, query_str, snippet_width, prune_at, prune_keep, allocator); herr.kind != .None {
					return herr
				}
			}
		} else {
			idx := top.arr_idx
			top.arr_idx += 1
			if !append_rfc6901_index(path_buf, idx) {
				return serr_static(.Out_Of_Memory, "out of memory building RFC 6901 array path")
			}
		}

		if vn == tape.NO_NODE || uint(vn) >= uint(len(doc.nodes)) {
			resize(path_buf, saved_len)
			continue
		}
		vtok := doc.nodes[vn]
		if vtok.kind == .String || vtok.kind == .Plain {
			if scope != .Keys_Only {
				vs, vst := tape.decode_text_into(doc, vtok, scratch)
				if vst == .Out_Of_Memory {
					return serr_static(.Out_Of_Memory, "out of memory decoding value for search")
				}
				if vst == .Ok && len(vs) > 0 {
					if herr := record_match_hit(hits, fe, record_ref, string(path_buf[:]), "value", vs, query_str, snippet_width, prune_at, prune_keep, allocator); herr.kind != .None {
						return herr
					}
				}
			}
			resize(path_buf, saved_len)
		} else if (vtok.kind == .Object || vtok.kind == .Array) && len(stack) < max_depth {
			cch, cpres, ccerr := tape.children(r, vn, allocator)
			if ccerr != nil { return serr_static(.Out_Of_Memory, "out of memory descending search document") }
			if cpres == .Found {
				if _, aerr := append(&stack, Frame{ch = cch, is_obj = vtok.kind == .Object, restore_len = saved_len}); aerr != nil {
					tape.destroy_children(&cch)
					return serr_static(.Out_Of_Memory, "out of memory pushing nested search frame")
				}
			} else {
				resize(path_buf, saved_len)
			}
		} else {
			resize(path_buf, saved_len)
		}
	}
	return {}
}

// Reports whether `q` contains any separator-delimited token shorter than 3 runes
// (e.g. `"co ti"` or `"a_b"`), which cannot rely on 3-gram matching across token separators.
@(private = "file")
query_has_short_token :: proc(q: string) -> bool {
	tok_runes := 0
	for r in q {
		if query.store_fuzzy_is_sep(r) {
			if tok_runes > 0 && tok_runes < 3 {
				return true
			}
			tok_runes = 0
		} else {
			tok_runes += 1
		}
	}
	return tok_runes > 0 && tok_runes < 3
}

@(private = "file")
search_direct_scan_locked :: proc(
	s: ^Store,
	allowed_indices: []int,
	q: string,
	opts: Store_Search_Options,
	snip_w: int,
	max_depth: int,
	step_limit: u64,
	steps_used: ^u64,
	mem_used: ^u64,
	prune_at: int,
	prune_keep: int,
	scratch: ^[dynamic]u8,
	path_buf: ^[dynamic]u8,
	collected: ^[dynamic]Store_Search_Hit,
	allocator: runtime.Allocator,
) -> Store_Error {
	lopts := engine.Bstury_Load_Options{limits = engine.bstury_limits_from_budget(opts.budget)}
	records_scanned := u64(0)

	for slot in allowed_indices {
		if step_limit > 0 {
			if steps_used^ >= step_limit {
				return serr_static(.Query_Error, "store search exceeded step budget")
			}
			steps_used^ += 1
		} else if records_scanned >= STORE_SEARCH_DEFAULT_FALLBACK_RECORDS {
			break
		}
		records_scanned += 1
		fe := &s.manifest.files[slot]
		bst_rel, brok := store_blob_rel_path(fe.file_id, fe.generation, ".bstury", allocator)
		if !brok { return serr_static(.Out_Of_Memory, "out of memory formatting blob path") }
		blob, berr := store_read_bounded_locked(s, bst_rel, opts.budget, mem_used, "failed to read stored document for search", allocator)
		delete(bst_rel, allocator)
		if berr.kind != .None { return berr }
		defer delete(blob, allocator)

		if opts.stats != nil {
			opts.stats.blobs_opened += 1
		}

		switch fe.record_mode {
		case .Framed_Docs:
			stream, lerr2 := engine.bstury_load_documents(blob, lopts, allocator)
			if lerr2.kind != .None {
				return serr_from_bstury(lerr2, "failed to load framed documents for search")
			}
			defer engine.bstury_destroy(&stream)
			for i in 0 ..< len(stream.docs) {
				if step_limit == 0 && records_scanned >= STORE_SEARCH_DEFAULT_FALLBACK_RECORDS { break }
				records_scanned += 1
				if opts.stats != nil { opts.stats.candidates_scored += 1 }
				if serr := score_tape_record(&stream.docs[i].document, tape.ROOT, fe, u32(i), q, opts.scope, snip_w, max_depth, step_limit, steps_used, prune_at, prune_keep, scratch, path_buf, collected, allocator); serr.kind != .None {
					return serr
				}
			}

		case .Tabular_Rows:
			ld, lerr2 := engine.bstury_load_document(blob, lopts, allocator)
			if lerr2.kind != .None {
				return serr_from_bstury(lerr2, "failed to load tabular document for search")
			}
			defer engine.bstury_destroy(&ld)
			if len(ld.document.nodes) > 0 && ld.document.nodes[tape.ROOT].kind == .Array {
				r := tape.Reader{doc = &ld.document}
				ch, pres, cerr := tape.children(r, tape.ROOT, allocator)
				if cerr != nil { return serr_static(.Out_Of_Memory, "out of memory iterating rows for search") }
				if pres == .Found {
					defer tape.destroy_children(&ch)
					row_ref := u32(0)
					for {
						if step_limit == 0 && records_scanned >= STORE_SEARCH_DEFAULT_FALLBACK_RECORDS { break }
						_, vn, np := tape.next_child(r, &ch)
						if np != .Found { break }
						records_scanned += 1
						if opts.stats != nil { opts.stats.candidates_scored += 1 }
						if serr := score_tape_record(&ld.document, vn, fe, row_ref, q, opts.scope, snip_w, max_depth, step_limit, steps_used, prune_at, prune_keep, scratch, path_buf, collected, allocator); serr.kind != .None {
							return serr
						}
						row_ref += 1
					}
				}
			}

		case .Single_Doc:
			ld, lerr2 := engine.bstury_load_document(blob, lopts, allocator)
			if lerr2.kind != .None {
				return serr_from_bstury(lerr2, "failed to load document for search")
			}
			defer engine.bstury_destroy(&ld)
			records_scanned += 1
			if opts.stats != nil { opts.stats.candidates_scored += 1 }
			if serr := score_tape_record(&ld.document, tape.ROOT, fe, 0, q, opts.scope, snip_w, max_depth, step_limit, steps_used, prune_at, prune_keep, scratch, path_buf, collected, allocator); serr.kind != .None {
				return serr
			}
		}
	}
	return {}
}

// --- Public `store_search` Entry Point -------------------------------------------------------------------

// Performs ranked UTF-8 fuzzy search across stored files under `lock_shared`.
// Caller frees returned hits via `store_destroy_search_hits(hits, allocator)`.
@(require_results)
store_search :: proc(
	s: ^Store,
	query_str: string,
	opts := Store_Search_Options{},
	allocator := context.allocator,
) -> (hits: []Store_Search_Hit, err: Store_Error) {
	if s == nil || !s.opened {
		return nil, serr_static(.Invalid_Option, "store is not open")
	}
	if opts.stats != nil {
		opts.stats^ = {}
	}

	q := strings.trim_space(query_str)
	if len(q) == 0 {
		return nil, {}
	}
	limit := opts.limit if opts.limit > 0 else STORE_SEARCH_DEFAULT_LIMIT
	if limit > STORE_SEARCH_MAX_LIMIT {
		limit = STORE_SEARCH_MAX_LIMIT
	}
	snip_w := opts.snippet_width if opts.snippet_width > 0 else query.STORE_FUZZY_DEFAULT_SNIPPET_RUNES
	max_depth := int(opts.budget.depth) if (opts.budget.depth > 0 && opts.budget.depth < 512) else 512
	step_limit := opts.budget.steps
	steps_used := u64(0)
	mem_used := u64(0)

	tok, lerr := s.io.lock_shared(s.io.ctx)
	if lerr != .None {
		return nil, serr_from_io(lerr, "failed to acquire shared store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return nil, rerr
	}
	if len(s.manifest.files) == 0 {
		return nil, {}
	}

	// Resolve optional glob filter.
	compiled_globs := opts.compiled_globs
	owned_globs: []spell.Glob
	if len(compiled_globs) == 0 && len(opts.globs) > 0 {
		cg, cgerr := make([]spell.Glob, len(opts.globs), allocator)
		if cgerr != nil { return nil, serr_static(.Out_Of_Memory, "out of memory compiling search globs") }
		for g, gi in opts.globs { cg[gi] = spell.glob_of(g) }
		owned_globs = cg
		compiled_globs = cg
	}
	defer if len(owned_globs) > 0 { delete(owned_globs, allocator) }

	// Filter catalog entries by glob and map file_id -> manifest slot.
	allowed_indices := make([dynamic]int, 0, len(s.manifest.files), allocator)
	defer delete(allowed_indices)
	file_slot := make(map[u32]int, len(s.manifest.files) * 2 + 4, allocator)
	defer delete(file_slot)

	for &f, i in s.manifest.files {
		if len(compiled_globs) > 0 && !spell.glob_list_matches(compiled_globs, f.path, false) {
			continue
		}
		if _, aerr := append(&allowed_indices, i); aerr != nil {
			return nil, serr_static(.Out_Of_Memory, "out of memory filtering search catalog")
		}
		file_slot[f.file_id] = i
	}
	if len(allowed_indices) == 0 {
		return nil, {}
	}

	collected := make([dynamic]Store_Search_Hit, 0, min(limit, 64) * 4, allocator)
	defer if err.kind != .None {
		for &h in collected { store_destroy_search_hit(&h, allocator) }
		delete(collected)
	}
	scratch := make([dynamic]u8, 0, 256, allocator)
	defer delete(scratch)
	path_buf := make([dynamic]u8, 0, 128, allocator)
	defer delete(path_buf)

	prune_keep := max(limit * 4, 128)
	prune_at := max(limit * 16, 1024)
	limits := engine.bstury_limits_from_budget(opts.budget)
	lopts := engine.Bstury_Load_Options{limits = limits}

	q_runes := utf8.rune_count_in_string(q)
	has_short_tok := query_has_short_token(q)
	tri_idx, has_tri := store_find_trigram_index(&s.manifest)

	need_direct_scan := q_runes < 3 || has_short_tok || !has_tri

	if !need_direct_scan {
		ix := &s.manifest.indexes[tri_idx]

		active_files, aferr := make([]query.Store_Active_File, len(allowed_indices), allocator)
		if aferr != nil { return nil, serr_static(.Out_Of_Memory, "out of memory building active search files") }
		defer delete(active_files, allocator)
		for slot, i in allowed_indices {
			f := &s.manifest.files[slot]
			active_files[i] = {file_id = f.file_id, file_gen = f.generation}
		}

		layers, lyerr := store_load_trigram_layers_locked(s, ix, active_files, opts.budget, &mem_used, allocator)
		if lyerr.kind != .None { return nil, lyerr }
		defer store_destroy_trigram_layers(&layers)

		flag_mask: query.Store_Trigram_Flags
		switch opts.scope {
		case .All:         flag_mask = query.STORE_TRIGRAM_ALL_FLAGS
		case .Keys_Only:   flag_mask = {.Key}
		case .Values_Only: flag_mask = {.Value}
		}
		top_k := max(limit * 8, 256)

		cands, perr := query.store_trigram_probe_layered(
			&layers.base if layers.has_base else nil,
			layers.deltas,
			active_files,
			q,
			flag_mask,
			top_k,
			allocator,
			step_limit,
			&steps_used,
		)
		if perr != .None { return nil, serr_from_trigram_index(perr) }
		defer delete(cands, allocator)

		if opts.stats != nil {
			opts.stats.used_trigram = true
			opts.stats.candidates_scored = u64(len(cands))
		}

		if len(cands) == 0 {
			if q_runes <= 6 {
				need_direct_scan = true
			} else {
				delete(collected)
				return nil, {}
			}
		} else {
			// Group top-K candidates by `(file_id ASC, record_ref ASC)` so each candidate blob is opened ONCE.
			if len(cands) > 1 {
				base_sort.by(cands, proc(a, b: query.Store_Trigram_Candidate) -> bool {
					if a.file_id != b.file_id { return a.file_id < b.file_id }
					return a.record_ref < b.record_ref
				})
			}

			refs_buf := make([dynamic]u32, 0, 32, allocator)
			defer delete(refs_buf)

			ci := 0
			for ci < len(cands) {
				fid := cands[ci].file_id
				clear(&refs_buf)
				for ci < len(cands) && cands[ci].file_id == fid {
					rref := cands[ci].record_ref
					if len(refs_buf) == 0 || refs_buf[len(refs_buf) - 1] != rref {
						if _, aerr := append(&refs_buf, rref); aerr != nil {
							return nil, serr_static(.Out_Of_Memory, "out of memory grouping candidate refs")
						}
					}
					ci += 1
				}
				slot, ok_slot := file_slot[fid]
				if !ok_slot { continue }
				fe := &s.manifest.files[slot]

				bst_rel, brok := store_blob_rel_path(fe.file_id, fe.generation, ".bstury", allocator)
				if !brok { return nil, serr_static(.Out_Of_Memory, "out of memory formatting blob path") }
				blob, berr := store_read_bounded_locked(s, bst_rel, opts.budget, &mem_used, "failed to read stored document for search", allocator)
				delete(bst_rel, allocator)
				if berr.kind != .None { return nil, berr }
				defer delete(blob, allocator)

				if opts.stats != nil {
					opts.stats.blobs_opened += 1
				}

				switch fe.record_mode {
				case .Tabular_Rows:
					doc, ferr := engine.bstury_fetch_rows(blob, refs_buf[:], nil, limits, allocator)
					if ferr.kind != .None {
						return nil, serr_from_bstury(ferr, "failed to fetch candidate rows for search")
					}
					defer tape.destroy_document(&doc)
					if len(doc.nodes) > 0 && doc.nodes[tape.ROOT].kind == .Array {
						r := tape.Reader{doc = &doc}
						ch, pres, cerr := tape.children(r, tape.ROOT, allocator)
						if cerr != nil { return nil, serr_static(.Out_Of_Memory, "out of memory iterating fetched rows") }
						if pres == .Found {
							defer tape.destroy_children(&ch)
							ri := 0
							for ri < len(refs_buf) {
								_, vn, np := tape.next_child(r, &ch)
								if np != .Found { break }
								if serr := score_tape_record(&doc, vn, fe, refs_buf[ri], q, opts.scope, snip_w, max_depth, step_limit, &steps_used, prune_at, prune_keep, &scratch, &path_buf, &collected, allocator); serr.kind != .None {
									return nil, serr
								}
								ri += 1
							}
						}
					}

				case .Framed_Docs:
					docs, ferr := engine.bstury_fetch_documents(blob, refs_buf[:], lopts, allocator)
					if ferr.kind != .None {
						return nil, serr_from_bstury(ferr, "failed to fetch candidate framed docs for search")
					}
					defer {
						for &d in docs { tape.destroy_document(&d.document) }
						delete(docs, allocator)
					}
					for i in 0 ..< min(len(docs), len(refs_buf)) {
						if serr := score_tape_record(&docs[i].document, tape.ROOT, fe, refs_buf[i], q, opts.scope, snip_w, max_depth, step_limit, &steps_used, prune_at, prune_keep, &scratch, &path_buf, &collected, allocator); serr.kind != .None {
							return nil, serr
						}
					}

				case .Single_Doc:
					ld, lerr2 := engine.bstury_load_document(blob, lopts, allocator)
					if lerr2.kind != .None {
						return nil, serr_from_bstury(lerr2, "failed to load stored document for search")
					}
					defer engine.bstury_destroy(&ld)
					if serr := score_tape_record(&ld.document, tape.ROOT, fe, 0, q, opts.scope, snip_w, max_depth, step_limit, &steps_used, prune_at, prune_keep, &scratch, &path_buf, &collected, allocator); serr.kind != .None {
						return nil, serr
					}
				}
			}
			// Short query (<= 6 runes) whose trigram candidates yielded 0 fuzzy matches: fall back to direct scan.
			if len(collected) == 0 && q_runes <= 6 {
				need_direct_scan = true
			}
		}
	}

	if need_direct_scan {
		if opts.stats != nil {
			opts.stats.used_trigram = false
		}
		if derr := search_direct_scan_locked(s, allowed_indices[:], q, opts, snip_w, max_depth, step_limit, &steps_used, &mem_used, prune_at, prune_keep, &scratch, &path_buf, &collected, allocator); derr.kind != .None {
			return nil, derr
		}
	}

	if len(collected) == 0 {
		delete(collected)
		return nil, {}
	}
	if len(collected) > 1 {
		base_sort.by(collected[:], search_hit_less)
	}
	if len(collected) > limit {
		for i in limit ..< len(collected) {
			store_destroy_search_hit(&collected[i], allocator)
		}
		resize(&collected, limit)
	}
	shrink(&collected)
	return collected[:], {}
}
