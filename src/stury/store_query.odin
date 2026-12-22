package stury

import "base:runtime"
import "core:strings"
import "stury:engine"
import "stury:lang/jq"
import "stury:lang/sq"
import "stury:lang/sql"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

// Catalog-backed store queries (`store_query_sql`, `store_query_sq`, `store_query_jq`) and the
// `query.Store_Join_Provider` implementation enabling batched lazy join-index probing without
// materializing 100% of build-side files.

Store_Query_Stats :: struct {
	tables_loaded_full:  u64,
	index_probes:        u64,
	index_rows_fetched:  u64,
	virtual_files_built: u64,
}

Store_Query_Options :: struct {
	budget:          tape.Budget,
	cancel:          ^u32,
	file_ref:        string,       // for `store_query_jq`: optional single file path or alias
	globs:           []string,     // for `store_query_jq`: optional glob filters when `file_ref == ""`
	compiled_globs:  []spell.Glob, // optional pre-compiled globs
	json_opts:            query.Json_Options,
	null_missing_columns: bool, // SQL: treat missing object keys as NULL instead of unknown-column error
	disable_indexes:      bool, // disables persistent hash index acceleration (for differential parity testing)
	stats:                ^Store_Query_Stats,
}

@(private = "file")
framing_name :: proc "contextless" (fr: u8) -> string {
	if fr > u8(engine.Framing.Concatenated) {
		return "single"
	}
	switch engine.Framing(fr) {
	case .Single:       return "single"
	case .Lines:        return "lines"
	case .Seq:          return "seq"
	case .Elements:     return "elements"
	case .Members:      return "members"
	case .Concatenated: return "concatenated"
	}
	return "single"
}

@(private = "file")
format_name_of_tid :: proc "contextless" (tid: tape.Format_Id) -> string {
	if fe, ok := engine.entry_of_tape_id(tid); ok {
		return fe.name
	}
	return "unknown"
}

// Resolves a table name against `m` for SQL (exact case-sensitive path/alias first, then
// unambiguous ASCII case-folded path/alias fallback) or `sq` (exact path, then exact alias).
@(private = "file")
resolve_catalog_entry :: proc "contextless" (
	m: ^query.Store_Manifest,
	ref: string,
	allow_case_fold: bool,
) -> (idx: int, ok: bool) {
	if m == nil || len(ref) == 0 {
		return -1, false
	}
	// 1. Exact path match.
	for &f, i in m.files {
		if f.path == ref { return i, true }
	}
	// 2. Exact alias match.
	for &f, i in m.files {
		if len(f.alias) > 0 && f.alias == ref { return i, true }
	}
	if !allow_case_fold {
		return -1, false
	}
	// 3. Unambiguous case-folded path match.
	hit := -1
	hits := 0
	for &f, i in m.files {
		if spell.ascii_eq_fold(f.path, ref) {
			hit = i
			hits += 1
		}
	}
	if hits == 1 { return hit, true }
	if hits > 1  { return -1, false }
	// 4. Unambiguous case-folded alias match.
	hit = -1
	hits = 0
	for &f, i in m.files {
		if len(f.alias) > 0 && spell.ascii_eq_fold(f.alias, ref) {
			hit = i
			hits += 1
		}
	}
	if hits == 1 { return hit, true }
	return -1, false
}

@(private = "file")
is_rfc6901_array_index :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	if len(s) == 1 {
		return s[0] >= '0' && s[0] <= '9'
	}
	if s[0] < '1' || s[0] > '9' {
		return false
	}
	for i in 1 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

// Matches a store index `ix.path_expr` against query `path_expr` (handling plain-vs-single-segment
// RFC 6901 pointer equivalence like `"id"` <-> `"/id"`, plus optional ASCII case-folding for SQL).
// When `allow_numeric_equiv` is false (non-tabular files), `"0"` and `"/0"` are not equated because
// RFC 6901 `"/0"` matches array elements as well as object keys.
@(private = "file")
index_path_matches :: proc "contextless" (ix_path, q_path: string, case_fold: bool, allow_numeric_equiv := true) -> bool {
	eq :: proc "contextless" (a, b: string, fold: bool) -> bool {
		return spell.ascii_eq_fold(a, b) if fold else (a == b)
	}
	if eq(ix_path, q_path, case_fold) {
		return true
	}
	// Plain column `"col"` <-> single-segment JSON Pointer `"/col"` when no escapes/extra slashes.
	if len(ix_path) > 1 && ix_path[0] == '/' && len(q_path) > 0 && q_path[0] != '/' {
		rest := ix_path[1:]
		if strings.index_byte(rest, '/') < 0 && strings.index_byte(rest, '~') < 0 {
			if !allow_numeric_equiv && is_rfc6901_array_index(rest) {
				return false
			}
			return eq(rest, q_path, case_fold)
		}
	}
	if len(q_path) > 1 && q_path[0] == '/' && len(ix_path) > 0 && ix_path[0] != '/' {
		rest := q_path[1:]
		if strings.index_byte(rest, '/') < 0 && strings.index_byte(rest, '~') < 0 {
			if !allow_numeric_equiv && is_rfc6901_array_index(rest) {
				return false
			}
			return eq(ix_path, rest, case_fold)
		}
	}
	return false
}

// --- Store_Join_Provider Implementation ------------------------------------------------------------------

@(private = "file")
Seg_Cache_Key :: struct {
	idx_id:  u32,
	seg_gen: u64,
}

@(private = "file")
Store_Catalog_Provider :: struct {
	store:           ^Store,
	budget:          tape.Budget,
	disable_indexes: bool,
	stats:           ^Store_Query_Stats,
	allocator:       runtime.Allocator,
	seg_cache:       map[Seg_Cache_Key]query.Store_Hash_Segment,
	blob_cache:      map[u32][]u8, // file_id -> raw `.bstury` bytes (valid under held shared lock)
}

@(private = "file")
catalog_provider_init :: proc(
	p: ^Store_Catalog_Provider,
	s: ^Store,
	budget: tape.Budget,
	disable_indexes: bool,
	stats: ^Store_Query_Stats,
	alloc: runtime.Allocator,
) {
	p^ = {
		store           = s,
		budget          = budget,
		disable_indexes = disable_indexes,
		stats           = stats,
		allocator       = alloc,
		seg_cache       = make(map[Seg_Cache_Key]query.Store_Hash_Segment, 8, alloc),
		blob_cache      = make(map[u32][]u8, 8, alloc),
	}
}

@(private = "file")
catalog_provider_destroy :: proc(p: ^Store_Catalog_Provider) {
	if p == nil { return }
	for _, &seg in p.seg_cache {
		query.destroy_store_hash_segment(&seg)
	}
	delete(p.seg_cache)
	for _, blob in p.blob_cache {
		delete(blob, p.allocator)
	}
	delete(p.blob_cache)
	p^ = {}
}

@(private = "file")
catalog_provider_vtable :: proc(p: ^Store_Catalog_Provider) -> query.Store_Join_Provider {
	return {
		ctx         = p,
		find_index  = catalog_find_index,
		probe_batch = catalog_probe_batch,
		load_table  = catalog_load_table,
	}
}

@(private = "file")
catalog_get_blob :: proc(p: ^Store_Catalog_Provider, fe: ^query.Store_File_Entry) -> (blob: []u8, ok: bool) {
	if cached, hit := p.blob_cache[fe.file_id]; hit {
		return cached, true
	}
	rel, rok := store_blob_rel_path(fe.file_id, fe.generation, ".bstury", p.allocator)
	if !rok { return nil, false }
	defer delete(rel, p.allocator)
	raw, rerr := p.store.io.read_file(p.store.io.ctx, rel, p.allocator)
	if rerr != .None { return nil, false }
	p.blob_cache[fe.file_id] = raw
	return raw, true
}

@(private = "file")
catalog_get_segment :: proc(p: ^Store_Catalog_Provider, idx_id: u32, seg_gen: u64) -> (seg: ^query.Store_Hash_Segment, ok: bool) {
	key := Seg_Cache_Key{idx_id = idx_id, seg_gen = seg_gen}
	if cached, hit := &p.seg_cache[key]; hit {
		return cached, true
	}
	dec, derr := store_read_hash_segment_locked(p.store, idx_id, seg_gen, p.allocator)
	if derr.kind != .None {
		return nil, false
	}
	p.seg_cache[key] = dec
	return &p.seg_cache[key], true
}

// Resolves a SQL unquoted column name against tabular `columns` using SQL's exact rule:
// exact match first, else first ASCII case-folded match.
@(private = "file")
resolve_tabular_column :: proc "contextless" (columns: []string, name: string) -> (resolved: string, ok: bool) {
	for c in columns {
		if c == name { return c, true }
	}
	for c in columns {
		if spell.ascii_eq_fold(c, name) { return c, true }
	}
	return "", false
}

@(private = "file")
catalog_index_is_empty :: proc(p: ^Store_Catalog_Provider, fe: ^query.Store_File_Entry, ix: ^query.Store_Index_Entry) -> bool {
	if fe.row_count == 0 {
		return true
	}
	last_delta_idx := -1
	for ds, di in ix.delta_segs {
		if ds.file_id == fe.file_id {
			last_delta_idx = di
		}
	}
	if last_delta_idx < 0 {
		if ix.base_seg_gen == 0 { return true }
		if bs, bok := catalog_get_segment(p, ix.idx_id, ix.base_seg_gen); bok && bs != nil {
			return len(bs.entries) == 0
		}
		return false
	}
	ds := ix.delta_segs[last_delta_idx]
	if ds.tombstone || ds.file_gen != fe.generation || ds.seg_gen == 0 {
		return true
	}
	if dseg, dok := catalog_get_segment(p, ix.idx_id, ds.seg_gen); dok && dseg != nil {
		return len(dseg.entries) == 0
	}
	return false
}

@(private = "file")
catalog_find_index :: proc(
	ctx: rawptr,
	table_name: string,
	path_expr: string,
	case_fold_path: bool,
	strict_path: bool,
	dialect: query.Store_Join_Dialect,
	permissive: bool,
	req_cols: []query.Store_Join_Col_Req,
) -> (handle: query.Store_Join_Index_Handle, ok: bool) {
	p := (^Store_Catalog_Provider)(ctx)
	if p == nil || p.disable_indexes || p.store == nil {
		return {}, false
	}
	// Guard virtual `_files` table in SQL: never let a case-folded file like `_FILES.csv` hijack `_files`.
	if dialect == .Sql && spell.ascii_eq_fold(table_name, "_files") {
		if _, exact_file := resolve_catalog_entry(&p.store.manifest, table_name, false); !exact_file {
			return {}, false
		}
	}
	allow_fold := dialect == .Sql
	fidx, found := resolve_catalog_entry(&p.store.manifest, table_name, allow_fold)
	if !found {
		return {}, false
	}
	fe := &p.store.manifest.files[fidx]
	// `sq` joins iterate arrays; single non-array objects cannot be iterated directly.
	// Also skip empty tables in `sq` so unindexed empty-table short-circuit semantics stay exact.
	if dialect == .Sq && ((fe.record_mode == .Single_Doc && fe.root_kind != .Array) || fe.row_count == 0) {
		return {}, false
	}

	eff_path := path_expr
	if dialect == .Sql {
		if !permissive {
			// Strict SQL raises missing-column errors on non-uniform rows; restrict acceleration
			// to uniform `.Tabular_Rows` and verify all right-side composite-ON columns exist.
			if fe.record_mode != .Tabular_Rows || len(fe.columns) == 0 || (len(path_expr) > 0 && path_expr[0] == '/') {
				return {}, false
			}
			for rc in req_cols {
				if rc.case_fold {
					if _, rok := resolve_tabular_column(fe.columns, rc.name); !rok {
						return {}, false
					}
				} else {
					exact_found := false
					for c in fe.columns {
						if c == rc.name {
							exact_found = true
							break
						}
					}
					if !exact_found {
						return {}, false
					}
				}
			}
		}
		if case_fold_path {
			// Unquoted SQL column: ONLY accelerate on tabular files where `fe.columns` defines the
			// exact schema, resolving the column via SQL's exact-then-first-case-fold rule.
			// Schemaless files (`.Single_Doc`, `.Framed_Docs`) or multi-step JSON Pointers require a
			// quoted SQL identifier (`!case_fold_path`) so mixed-case rows like `{"id":1},{"ID":2}`
			// or `{"id":99,"ID":1}` never diverge from unindexed SQL.
			if fe.record_mode != .Tabular_Rows || len(fe.columns) == 0 || (len(path_expr) > 0 && path_expr[0] == '/') {
				return {}, false
			}
			resolved, rok := resolve_tabular_column(fe.columns, path_expr)
			if !rok {
				return {}, false
			}
			eff_path = resolved
		} else if !permissive {
			exact_found := false
			for c in fe.columns {
				if c == path_expr {
					exact_found = true
					break
				}
			}
			if !exact_found {
				return {}, false
			}
		}
		// Reject SQL acceleration on non-tabular files for synthetic scalar `"value"` column.
		if fe.record_mode != .Tabular_Rows && (spell.ascii_eq_fold(eff_path, "value") || spell.ascii_eq_fold(eff_path, "/value")) {
			return {}, false
		}
	} else if dialect == .Sq && strict_path {
		// On schemaless non-tabular files, strict `.Member`/`.Index` raises a type error on non-object
		// rows, whereas optional `.Opt_Member`/`.Opt_Index` returns absent (matching index extraction).
		// Only allow strict sq paths on uniform `.Tabular_Rows` files.
		if fe.record_mode != .Tabular_Rows || len(fe.columns) == 0 || (len(path_expr) > 0 && path_expr[0] == '/') {
			return {}, false
		}
		found_col := false
		for c in fe.columns {
			if c == path_expr {
				found_col = true
				break
			}
		}
		if !found_col {
			return {}, false
		}
	}

	allow_num_equiv := fe.record_mode == .Tabular_Rows
	for &ix in p.store.manifest.indexes {
		if ix.kind != .Hash || ix.file_id != fe.file_id {
			continue
		}
		if index_path_matches(ix.path_expr, eff_path, false, allow_num_equiv) {
			is_empty := catalog_index_is_empty(p, fe, &ix)
			return {file_id = fe.file_id, idx_id = ix.idx_id, empty = is_empty}, true
		}
	}
	return {}, false
}

@(private = "file")
proj_cols_exact_in_entry :: proc "contextless" (fe: ^query.Store_File_Entry, proj_cols: []string) -> bool {
	if len(proj_cols) == 0 || len(fe.columns) == 0 {
		return false
	}
	for pc in proj_cols {
		found := false
		for fc in fe.columns {
			if fc == pc {
				found = true
				break
			}
		}
		if !found {
			return false
		}
	}
	return true
}

@(private = "file")
catalog_probe_batch :: proc(
	ctx: rawptr,
	handle: query.Store_Join_Index_Handle,
	dialect: query.Store_Join_Dialect,
	h: ^query.Heap,
	keys: []query.Value,
	proj_cols: []string,
) -> (res: query.Store_Join_Batch_Result, status: query.Status) {
	p := (^Store_Catalog_Provider)(ctx)
	if p == nil || p.store == nil {
		return {}, .Error
	}
	if p.stats != nil {
		p.stats.index_probes += 1
	}
	if len(keys) == 0 {
		return {}, .Ok
	}

	fe: ^query.Store_File_Entry
	for &f in p.store.manifest.files {
		if f.file_id == handle.file_id {
			fe = &f
			break
		}
	}
	ix: ^query.Store_Index_Entry
	for &entry in p.store.manifest.indexes {
		if entry.idx_id == handle.idx_id {
			ix = &entry
			break
		}
	}
	if fe == nil || ix == nil {
		return {}, .Ok
	}

	alloc := query.heap_allocator(h)
	// Load base & live deltas lazily through the provider cache and probe via `store_hash_probe_layered`.
	active := [1]query.Store_Active_File{{file_id = fe.file_id, file_gen = fe.generation}}
	loaded_deltas, lderr := make([]query.Store_Loaded_Delta, len(ix.delta_segs), alloc)
	if lderr != nil {
		return {}, query.fail_memory(h)
	}
	defer delete(loaded_deltas, alloc)

	last_delta_idx := -1
	for ds, di in ix.delta_segs {
		loaded_deltas[di].meta = ds
		if ds.file_id == fe.file_id {
			last_delta_idx = di
		}
	}
	base_seg: ^query.Store_Hash_Segment = nil
	if last_delta_idx < 0 {
		if ix.base_seg_gen > 0 {
			bs, bok := catalog_get_segment(p, ix.idx_id, ix.base_seg_gen)
			if !bok || bs == nil {
				return {}, query.raise_text(h, "failed to read store hash index segment")
			}
			base_seg = bs
		}
	} else {
		ds := ix.delta_segs[last_delta_idx]
		if !ds.tombstone && ds.file_gen == fe.generation && ds.seg_gen > 0 {
			dseg, dok := catalog_get_segment(p, ix.idx_id, ds.seg_gen)
			if !dok || dseg == nil {
				return {}, query.raise_text(h, "failed to read store hash index segment")
			}
			loaded_deltas[last_delta_idx].seg = dseg
		}
	}

	postings := make([dynamic]query.Store_Posting, 0, len(keys), alloc)
	defer delete(postings)

	probe_mode := query.Key_Mode{.Temporal} if dialect == .Sql else query.STORE_HASH_KEY_MODE
	skip_null := dialect == .Sql
	sql_cross_temp := dialect == .Sql

	for k in keys {
		if st := query.store_hash_probe_layered(base_seg, loaded_deltas, active[:], h, k, probe_mode, skip_null, sql_cross_temp, &postings); st != .Ok {
			return {}, st
		}
	}
	if len(postings) == 0 {
		return {}, .Ok
	}

	// Deduplicate and sort matched `record_ref`s ascending for a single sequential batch gather.
	refs := make([dynamic]u32, 0, len(postings), alloc)
	for post in postings {
		if post.file_id != fe.file_id { continue }
		if _, aerr := append(&refs, post.record_ref); aerr != nil {
			delete(refs)
			return {}, query.fail_memory(h)
		}
	}
	if len(refs) == 0 {
		delete(refs)
		return {}, .Ok
	}
	if len(refs) > 1 {
		base_sort.by(refs[:], proc(a, b: u32) -> bool { return a < b })
		w := 1
		for i in 1 ..< len(refs) {
			if refs[i] != refs[w - 1] {
				refs[w] = refs[i]
				w += 1
			}
		}
		resize(&refs, w)
	}
	shrink(&refs)
	unique_refs := refs[:]

	blob, bok := catalog_get_blob(p, fe)
	if !bok {
		delete(unique_refs, alloc)
		return {}, query.raise_text(h, "failed to read stored document blob")
	}

	limits := engine.bstury_limits_from_budget(p.budget)
	lopts := engine.Bstury_Load_Options{limits = limits}

	out_rows, rerr := make([]query.Value, len(unique_refs), alloc)
	if rerr != nil {
		delete(unique_refs, alloc)
		return {}, query.fail_memory(h)
	}
	n_filled := 0
	defer if status != .Ok {
		for i in 0 ..< n_filled { query.release(h, out_rows[i]) }
		delete(out_rows, alloc)
		delete(unique_refs, alloc)
	}

	switch fe.record_mode {
	case .Tabular_Rows:
		eff_cols := proj_cols if proj_cols_exact_in_entry(fe, proj_cols) else nil
		doc, ferr := engine.bstury_fetch_rows(blob, unique_refs, eff_cols, limits, alloc)
		if ferr.kind == .Unsupported {
			// Tabular blob carries extra metadata streams (`Facts`, `Sheet`, `Origin`):
			// fall back to full document decode so facts are validated and preserved.
			ld, lerr := engine.bstury_load_document(blob, lopts, alloc)
			if lerr.kind != .None {
				return {}, query.raise_text(h, "failed to decode stored tabular document")
			}
			dv, dst := query.document_value(h, ld.document, owned = true)
			if dst != .Ok {
				tape.destroy_document(&ld.document)
				return {}, dst
			}
			defer query.release(h, dv)
			arr_len := u64(max(query.length_of(h, dv), 0))
			for ref, i in unique_refs {
				if u64(ref) >= arr_len {
					return {}, query.raise_text(h, "corrupt index record reference out of bounds")
				}
				el, est := query.element(h, dv, int(ref))
				if est != .Ok { return {}, est }
				out_rows[i] = el
				n_filled = i + 1
			}
		} else if ferr.kind != .None {
			return {}, query.raise_text(h, "failed to fetch matched rows from tabular blob")
		} else {
			dv, dst := query.document_value(h, doc, owned = true)
			if dst != .Ok {
				tape.destroy_document(&doc)
				return {}, dst
			}
			defer query.release(h, dv)
			for i in 0 ..< len(unique_refs) {
				el, est := query.element(h, dv, i)
				if est != .Ok { return {}, est }
				out_rows[i] = el
				n_filled = i + 1
			}
		}

	case .Framed_Docs:
		docs, ferr := engine.bstury_fetch_documents(blob, unique_refs, lopts, alloc)
		if ferr.kind != .None {
			return {}, query.raise_text(h, "failed to fetch matched documents from framed blob")
		}
		defer {
			for i in n_filled ..< len(docs) {
				tape.destroy_document(&docs[i].document)
			}
			delete(docs, alloc)
		}
		for i in 0 ..< len(docs) {
			dv, dst := query.document_value(h, docs[i].document, owned = true)
			if dst != .Ok { return {}, dst }
			docs[i].document = {}
			out_rows[i] = dv
			n_filled = i + 1
		}

	case .Single_Doc:
		ld, lerr := engine.bstury_load_document(blob, lopts, alloc)
		if lerr.kind != .None {
			return {}, query.raise_text(h, "failed to decode stored document")
		}
		dv, dst := query.document_value(h, ld.document, owned = true)
		if dst != .Ok {
			tape.destroy_document(&ld.document)
			return {}, dst
		}
		defer query.release(h, dv)
		if fe.root_kind == .Array {
			arr_len := u64(max(query.length_of(h, dv), 0))
			for ref, i in unique_refs {
				if u64(ref) >= arr_len {
					return {}, query.raise_text(h, "corrupt index record reference out of bounds")
				}
				el, est := query.element(h, dv, int(ref))
				if est != .Ok { return {}, est }
				out_rows[i] = el
				n_filled = i + 1
			}
		} else {
			for i in 0 ..< len(unique_refs) {
				out_rows[i] = query.retain(dv)
				n_filled = i + 1
			}
		}
	}

	if p.stats != nil {
		p.stats.index_rows_fetched += u64(len(out_rows))
	}
	return {rows = out_rows, refs = unique_refs}, .Ok
}

// Materializes the virtual `_files` catalog table lazily for SQL queries.
@(private = "file")
materialize_virtual_files_table :: proc(
	s: ^Store,
	h: ^query.Heap,
) -> (val: query.Value, status: query.Status) {
	alloc := query.heap_allocator(h)
	n := len(s.manifest.files)
	Sort_Entry :: struct { idx: int, path: string }
	order, oerr := make([]Sort_Entry, n, alloc)
	if oerr != nil { return query.ABSENT, query.fail_memory(h) }
	defer delete(order, alloc)
	for &f, i in s.manifest.files { order[i] = {idx = i, path = f.path} }
	if n > 1 {
		base_sort.by(order, proc(a, b: Sort_Entry) -> bool { return a.path < b.path })
	}

	arr, ast := query.make_array(h, n)
	if ast != .Ok { return query.ABSENT, ast }
	defer if status != .Ok { query.release(h, arr) }

	put_str :: proc(h: ^query.Heap, obj: ^query.Value, k, v: string) -> query.Status {
		kv, kst := query.text_value(h, k)
		if kst != .Ok { return kst }
		vv, vst := query.text_value(h, v)
		if vst != .Ok { query.release(h, kv); return vst }
		return query.object_put_fresh(h, obj, kv, vv)
	}
	put_val :: proc(h: ^query.Heap, obj: ^query.Value, k: string, v: query.Value) -> query.Status {
		kv, kst := query.text_value(h, k)
		if kst != .Ok { query.release(h, v); return kst }
		return query.object_put_fresh(h, obj, kv, v)
	}

	for ord in order {
		fe := &s.manifest.files[ord.idx]
		row, rst := query.make_object(h, 10)
		if rst != .Ok { return query.ABSENT, rst }
		row_ok := false
		defer if !row_ok { query.release(h, row) }

		put_str(h, &row, "path", fe.path) or_return
		put_str(h, &row, "alias", fe.alias) or_return
		put_str(h, &row, "format", format_name_of_tid(fe.origin_format)) or_return
		put_str(h, &row, "framing", framing_name(fe.origin_framing)) or_return
		put_val(h, &row, "rows", query.int_value(i64(fe.row_count))) or_return
		put_val(h, &row, "bytes", query.int_value(i64(fe.byte_size))) or_return
		put_val(h, &row, "has_raw", query.bool_value(fe.has_raw)) or_return

		tags_arr, tst := query.make_array(h, len(fe.tags))
		if tst != .Ok { return query.ABSENT, tst }
		for tg in fe.tags {
			tv, tvst := query.text_value(h, tg)
			if tvst != .Ok {
				query.release(h, tags_arr)
				return query.ABSENT, tvst
			}
			if qst := query.append_owned(h, &tags_arr, tv); qst != .Ok {
				query.release(h, tags_arr)
				return query.ABSENT, qst
			}
		}
		put_val(h, &row, "tags", tags_arr) or_return
		put_str(h, &row, "source_path", fe.source_path) or_return
		put_val(h, &row, "mtime", query.int_value(fe.source_mtime)) or_return

		if qst := query.append_owned(h, &arr, row); qst != .Ok {
			return query.ABSENT, qst
		}
		row_ok = true
	}
	return arr, .Ok
}

// Loads one catalog file's complete `.bstury` representation onto `h`.
@(private = "file")
load_catalog_entry_value :: proc(
	p: ^Store_Catalog_Provider,
	fe: ^query.Store_File_Entry,
	h: ^query.Heap,
) -> (val: query.Value, status: query.Status) {
	if p.stats != nil {
		p.stats.tables_loaded_full += 1
	}
	blob, bok := catalog_get_blob(p, fe)
	if !bok {
		return query.ABSENT, query.raise_text(h, "failed to read stored document blob")
	}
	alloc := query.heap_allocator(h)
	lopts := engine.Bstury_Load_Options{limits = engine.bstury_limits_from_budget(p.budget)}

	if fe.record_mode == .Framed_Docs {
		stream, lerr := engine.bstury_load_documents(blob, lopts, alloc)
		if lerr.kind != .None {
			return query.ABSENT, query.raise_text(h, "failed to decode stored framed document")
		}
		arr, ast := query.make_array(h, len(stream.docs))
		if ast != .Ok {
			engine.bstury_destroy(&stream)
			return query.ABSENT, ast
		}
		filled := 0
		defer if status != .Ok {
			query.release(h, arr)
			for i in filled ..< len(stream.docs) {
				tape.destroy_document(&stream.docs[i].document)
			}
			delete(stream.docs, stream.allocator)
		}
		for i in 0 ..< len(stream.docs) {
			dv, dst := query.document_value(h, stream.docs[i].document, owned = true)
			if dst != .Ok { return query.ABSENT, dst }
			stream.docs[i].document = {}
			filled = i + 1
			if qst := query.append_owned(h, &arr, dv); qst != .Ok {
				return query.ABSENT, qst
			}
		}
		delete(stream.docs, stream.allocator)
		return arr, .Ok
	}

	ld, lerr := engine.bstury_load_document(blob, lopts, alloc)
	if lerr.kind != .None {
		return query.ABSENT, query.raise_text(h, "failed to decode stored document")
	}
	dv, dst := query.document_value(h, ld.document, owned = true)
	if dst != .Ok {
		tape.destroy_document(&ld.document)
		return query.ABSENT, dst
	}
	return dv, .Ok
}

@(private = "file")
catalog_load_table :: proc(
	ctx: rawptr,
	table_name: string,
	dialect: query.Store_Join_Dialect,
	h: ^query.Heap,
) -> (val: query.Value, found: bool, status: query.Status) {
	p := (^Store_Catalog_Provider)(ctx)
	if p == nil || p.store == nil {
		return query.ABSENT, false, .Error
	}
	// Bare `sources` dynamic reference in `sq`: load entire catalog object on demand.
	// Populate aliases first and exact paths second so exact paths always win after `store_mv`.
	if dialect == .Sq && len(table_name) == 0 {
		n_files := len(p.store.manifest.files)
		obj, ost := query.make_object(h, n_files * 2)
		if ost != .Ok { return query.ABSENT, false, ost }
		vals, verr := make([]query.Value, n_files, query.heap_allocator(h))
		if verr != nil {
			query.release(h, obj)
			return query.ABSENT, false, query.fail_memory(h)
		}
		loaded_n := 0
		defer {
			for i in 0 ..< loaded_n { query.release(h, vals[i]) }
			delete(vals, query.heap_allocator(h))
		}
		for &fe, i in p.store.manifest.files {
			v, vst := load_catalog_entry_value(p, &fe, h)
			if vst != .Ok {
				query.release(h, obj)
				return query.ABSENT, false, vst
			}
			vals[i] = v
			loaded_n = i + 1
		}
		for &fe, i in p.store.manifest.files {
			if len(fe.alias) > 0 && fe.alias != fe.path {
				ak, akst := query.text_value(h, fe.alias)
				if akst != .Ok {
					query.release(h, obj)
					return query.ABSENT, false, akst
				}
				if pst := query.object_put(h, &obj, ak, query.retain(vals[i])); pst != .Ok {
					query.release(h, obj)
					return query.ABSENT, false, pst
				}
			}
		}
		for &fe, i in p.store.manifest.files {
			pk, pkst := query.text_value(h, fe.path)
			if pkst != .Ok {
				query.release(h, obj)
				return query.ABSENT, false, pkst
			}
			if pst := query.object_put(h, &obj, pk, query.retain(vals[i])); pst != .Ok {
				query.release(h, obj)
				return query.ABSENT, false, pst
			}
		}
		return obj, true, .Ok
	}

	// Virtual `_files` table for SQL (materialized lazily ONLY when referenced).
	if dialect == .Sql && spell.ascii_eq_fold(table_name, "_files") {
		if _, exact_file := resolve_catalog_entry(&p.store.manifest, table_name, false); !exact_file {
			if p.stats != nil { p.stats.virtual_files_built += 1 }
			v, st := materialize_virtual_files_table(p.store, h)
			return v, st == .Ok, st
		}
	}

	fidx, ok := resolve_catalog_entry(&p.store.manifest, table_name, dialect == .Sql)
	if !ok {
		return query.ABSENT, false, .Ok
	}
	v, vst := load_catalog_entry_value(p, &p.store.manifest.files[fidx], h)
	return v, vst == .Ok, vst
}

// --- Emit Bridge Helper ----------------------------------------------------------------------------------

@(private = "file")
Store_Emit_Bridge :: struct {
	h:         ^query.Heap,
	emit:      Query_Emit_Proc,
	emit_ctx:  rawptr,
	json_opts: query.Json_Options,
	buf:       [dynamic]u8,
	stopped:   bool,
	failed:    bool,
}

@(private = "file")
store_emit_value :: proc(b: ^Store_Emit_Bridge, v: query.Value) -> bool {
	if b.emit == nil {
		return true
	}
	clear(&b.buf)
	if st := query.write_json(b.h, &b.buf, v, b.json_opts); st != .Ok {
		b.failed = true
		return false
	}
	if !b.emit(b.emit_ctx, b.buf[:]) {
		b.stopped = true
		return false
	}
	return true
}

// --- Public Catalog-Backed Query Entry Points ------------------------------------------------------------

// Evaluates a SQL query against the store catalog under `lock_shared`:
// - Resolves both `'path'` and `"path"` / alias (exact match first, unambiguous case-folded fallback).
// - Materializes virtual `_files` lazily ONLY when referenced.
// - Lazily loads ONLY referenced tables and accelerates equi-joins via persistent equality hash indexes.
@(require_results)
store_query_sql :: proc(
	s: ^Store,
	sql_src: string,
	emit: Query_Emit_Proc,
	emit_ctx: rawptr = nil,
	opts := Store_Query_Options{},
	allocator := context.allocator,
) -> Store_Error {
	if s == nil || !s.opened {
		return serr_static(.Invalid_Option, "store is not open")
	}
	if len(sql_src) == 0 {
		return serr_static(.Compile_Error, "SQL query is empty")
	}

	prog, cerr := sql_compile(sql_src, {
		max_depth   = int(opts.budget.depth),
		dynamic_aux = true,
		permissive  = opts.null_missing_columns,
	}, allocator)
	if cerr.kind != .None || prog == nil {
		defer query.destroy_compile_error(&cerr)
		if prog != nil { sql_destroy(prog) }
		if len(cerr.message) > 0 {
			if cl, cl_err := strings.clone(cerr.message, allocator); cl_err == nil {
				return serr_owned(.Compile_Error, cl, allocator)
			}
		}
		return serr_static(.Compile_Error, "failed to compile SQL query")
	}
	defer sql_destroy(prog)

	tok, lerr := s.io.lock_shared(s.io.ctx)
	if lerr != .None {
		return serr_from_io(lerr, "failed to acquire shared store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return rerr
	}

	provider: Store_Catalog_Provider
	catalog_provider_init(&provider, s, opts.budget, opts.disable_indexes, opts.stats, allocator)
	defer catalog_provider_destroy(&provider)
	vtable := catalog_provider_vtable(&provider)

	h: query.Heap
	query.heap_init(&h, allocator, opts.budget.memory, clamp_depth(opts.budget.depth))
	defer query.heap_destroy(&h)

	run: sql.Run
	iend := sql.run_init(&run, prog, &h, nil, {
		budget     = opts.budget,
		cancel     = opts.cancel,
		store_join = &vtable,
	})
	defer sql.run_destroy(&run)
	if iend != .Done {
		msg := sql.run_error_message(&run)
		if len(msg) > 0 {
			if cl, cl_err := strings.clone(msg, allocator); cl_err == nil {
				return serr_owned(.Query_Error, cl, allocator)
			}
		}
		return serr_static(.Query_Error, "SQL query initialization failed")
	}

	bridge := Store_Emit_Bridge{h = &h, emit = emit, emit_ctx = emit_ctx, json_opts = opts.json_opts}
	bridge.buf.allocator = allocator
	defer delete(bridge.buf)

	sql_sink :: proc(raw: rawptr, v: query.Value) -> bool {
		b := (^Store_Emit_Bridge)(raw)
		defer query.release(b.h, v)
		return store_emit_value(b, v)
	}

	end := sql.run_doc(&run, query.NULL, false, sql_sink, &bridge)
	if end == .Done && prog.exec_mode == .Pipeline && !run.finished {
		end = sql.run_finish(&run, sql_sink, &bridge)
	}
	if end == .Stopped && (run.limit_reached || bridge.stopped) {
		return {}
	}
	if end != .Done {
		msg := sql.run_error_message(&run)
		if len(msg) == 0 && h.err.kind != .None {
			msg = query.error_summary(&h.err, "SQL query evaluation failed")
		}
		if len(msg) > 0 {
			if cl, cl_err := strings.clone(msg, allocator); cl_err == nil {
				return serr_owned(.Query_Error, cl, allocator)
			}
		}
		return serr_static(.Query_Error, "SQL query evaluation failed")
	}
	return {}
}

// Evaluates an `sq` query against the store catalog under `lock_shared`:
// - Lazily resolves `sources.<alias>` and `sources["path/with/slashes.yaml"]` on demand (never eagerly
//   loading the entire store unless bare `sources` is evaluated dynamically).
// - Accelerates equi-joins via persistent equality hash indexes.
@(require_results)
store_query_sq :: proc(
	s: ^Store,
	sq_src: string,
	emit: Query_Emit_Proc,
	emit_ctx: rawptr = nil,
	opts := Store_Query_Options{},
	allocator := context.allocator,
) -> Store_Error {
	if s == nil || !s.opened {
		return serr_static(.Invalid_Option, "store is not open")
	}
	if len(sq_src) == 0 {
		return serr_static(.Compile_Error, "sq query is empty")
	}

	prog, qerr, msg := sq_compile(sq_src, {}, allocator)
	if qerr != .None || prog == nil {
		if prog != nil { sq_destroy(prog) }
		if len(msg) > 0 {
			return serr_owned(.Compile_Error, msg, allocator)
		}
		return serr_static(.Compile_Error, "failed to compile sq query")
	}
	if len(msg) > 0 { delete(msg, allocator) }
	defer sq_destroy(prog)

	tok, lerr := s.io.lock_shared(s.io.ctx)
	if lerr != .None {
		return serr_from_io(lerr, "failed to acquire shared store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return rerr
	}

	provider: Store_Catalog_Provider
	catalog_provider_init(&provider, s, opts.budget, opts.disable_indexes, opts.stats, allocator)
	defer catalog_provider_destroy(&provider)
	vtable := catalog_provider_vtable(&provider)

	h: query.Heap
	query.heap_init(&h, allocator, opts.budget.memory, clamp_depth(opts.budget.depth))
	defer query.heap_destroy(&h)

	steps := query.step_budget_init(opts.budget.steps, opts.cancel)

	bridge := Store_Emit_Bridge{h = &h, emit = emit, emit_ctx = emit_ctx, json_opts = opts.json_opts}
	bridge.buf.allocator = allocator
	defer delete(bridge.buf)

	sq_sink :: proc(raw: rawptr, v: query.Value) -> (bool, query.Status) {
		b := (^Store_Emit_Bridge)(raw)
		keep := store_emit_value(b, v)
		query.release(b.h, v)
		if b.failed { return false, .Error }
		return keep, .Ok
	}

	st := sq.eval(prog.prog, &h, {
		input      = query.NULL,
		inputs     = query.NULL,
		store_join = &vtable,
		steps      = &steps,
		max_depth  = clamp_depth(opts.budget.depth),
	}, sq_sink, &bridge)
	if st != .Ok && !bridge.stopped {
		e := query.take_error(&h)
		defer query.destroy_error(&h, &e)
		emsg := query.error_summary(&e, "sq query evaluation failed")
		if len(emsg) > 0 {
			if cl, cl_err := strings.clone(emsg, allocator); cl_err == nil {
				return serr_owned(.Query_Error, cl, allocator)
			}
		}
		return serr_static(.Query_Error, "sq query evaluation failed")
	}
	return {}
}

// Evaluates a `jq` filter over either a single target file (`opts.file_ref`) or all stored files
// matching optional `opts.globs` / `opts.compiled_globs`, setting `input_filename` to each file's
// logical store path.
@(require_results)
store_query_jq :: proc(
	s: ^Store,
	jq_src: string,
	emit: Query_Emit_Proc,
	emit_ctx: rawptr = nil,
	opts := Store_Query_Options{},
	allocator := context.allocator,
) -> Store_Error {
	if s == nil || !s.opened {
		return serr_static(.Invalid_Option, "store is not open")
	}
	if len(jq_src) == 0 {
		return serr_static(.Compile_Error, "jq filter is empty")
	}

	prog, jerrs := jq_compile(jq_src, {}, allocator)
	if len(jerrs) > 0 || prog == nil {
		msg := jq_compile_error_message(jerrs, allocator, jq_src)
		if prog != nil { jq_destroy(prog) }
		if len(msg) > 0 {
			return serr_owned(.Compile_Error, msg, allocator)
		}
		return serr_static(.Compile_Error, "failed to compile jq filter")
	}
	defer jq_destroy(prog)

	tok, lerr := s.io.lock_shared(s.io.ctx)
	if lerr != .None {
		return serr_from_io(lerr, "failed to acquire shared store lock")
	}
	defer _ = s.io.unlock(s.io.ctx, tok)

	if _, rerr := store_reload_locked(s); rerr.kind != .None {
		return rerr
	}

	compiled_globs := opts.compiled_globs
	owned_globs: []spell.Glob
	if len(compiled_globs) == 0 && len(opts.globs) > 0 {
		cg, cgerr := make([]spell.Glob, len(opts.globs), allocator)
		if cgerr != nil { return serr_static(.Out_Of_Memory, "out of memory compiling globs") }
		for g, gi in opts.globs { cg[gi] = spell.glob_of(g) }
		owned_globs = cg
		compiled_globs = cg
	}
	defer if len(owned_globs) > 0 { delete(owned_globs, allocator) }

	Target_Entry :: struct { idx: int, path: string }
	target_indices := make([dynamic]Target_Entry, 0, len(s.manifest.files), allocator)
	defer delete(target_indices)

	if len(opts.file_ref) > 0 {
		idx, found := query.store_find_entry(&s.manifest, opts.file_ref)
		if !found {
			return serr_static(.Not_Found, "entry not found in store")
		}
		append(&target_indices, Target_Entry{idx = idx, path = s.manifest.files[idx].path})
	} else {
		for &f, i in s.manifest.files {
			if len(compiled_globs) > 0 && !spell.glob_list_matches(compiled_globs, f.path, false) {
				continue
			}
			append(&target_indices, Target_Entry{idx = i, path = f.path})
		}
		if len(target_indices) > 1 {
			base_sort.by(target_indices[:], proc(a, b: Target_Entry) -> bool { return a.path < b.path })
		}
	}

	Jq_Hook_Ctx :: struct {
		cur_path: string,
		file_idx: i64,
		doc_idx:  i64,
	}
	hctx: Jq_Hook_Ctx
	hooks := jq.Hooks {
		data = &hctx,
		input_filename = proc(d: rawptr, hp: ^query.Heap) -> (query.Value, query.Status) {
			c := (^Jq_Hook_Ctx)(d)
			return query.text_value(hp, c.cur_path)
		},
		file_index = proc(d: rawptr) -> i64 { return (^Jq_Hook_Ctx)(d).file_idx },
		doc_index  = proc(d: rawptr) -> i64 { return (^Jq_Hook_Ctx)(d).doc_idx },
	}

	h: query.Heap
	query.heap_init(&h, allocator, opts.budget.memory, clamp_depth(opts.budget.depth))
	defer query.heap_destroy(&h)

	run: jq.Run
	jq_steps := int(min(opts.budget.steps, u64(max(int))))
	jq.run_init(&run, prog.prog, &h, nil, {
		hooks            = &hooks,
		steps            = jq_steps,
		cumulative_steps = opts.budget.steps > 0,
		cancel           = opts.cancel,
	})
	defer jq.run_destroy(&run)

	bridge := Store_Emit_Bridge{h = &h, emit = emit, emit_ctx = emit_ctx, json_opts = opts.json_opts}
	bridge.buf.allocator = allocator
	defer delete(bridge.buf)

	jq_sink :: proc(raw: rawptr, v: query.Value, _: ^query.Heap) -> bool {
		b := (^Store_Emit_Bridge)(raw)
		defer query.release(b.h, v)
		return store_emit_value(b, v)
	}

	run_one_jq_doc :: proc(
		run: ^jq.Run,
		h: ^query.Heap,
		doc: tape.Document,
		bridge: ^Store_Emit_Bridge,
		allocator: runtime.Allocator,
	) -> (stop: bool, err: Store_Error) {
		dv, dst := query.document_value(h, doc, owned = false)
		if dst != .Ok {
			return true, serr_static(.Out_Of_Memory, "out of memory wrapping document")
		}
		end := jq.run_value(run, dv, jq_sink, bridge)
		if end == .Stopped && bridge.stopped {
			return true, {}
		}
		if end == .Halted {
			hs := jq.run_halt(run)
			if hs.code != 0 {
				return true, serr_static(.Query_Error, "jq filter halted with non-zero exit code")
			}
			return true, {}
		}
		if end != .Done {
			e := query.take_error(h)
			defer query.destroy_error(h, &e)
			emsg := query.error_summary(&e, "jq evaluation failed")
			if len(emsg) > 0 {
				if cl, cerr2 := strings.clone(emsg, allocator); cerr2 == nil {
					return true, serr_owned(.Query_Error, cl, allocator)
				}
			}
			return true, serr_static(.Query_Error, "jq evaluation failed")
		}
		return false, {}
	}

	lopts := engine.Bstury_Load_Options{limits = engine.bstury_limits_from_budget(opts.budget)}

	for te, ti in target_indices {
		fe := &s.manifest.files[te.idx]
		hctx.cur_path = fe.path
		hctx.file_idx = i64(ti)
		hctx.doc_idx = 0

		bst_rel, brok := store_blob_rel_path(fe.file_id, fe.generation, ".bstury", allocator)
		if !brok { return serr_static(.Out_Of_Memory, "out of memory formatting blob path") }
		blob, bread_err := s.io.read_file(s.io.ctx, bst_rel, allocator)
		delete(bst_rel, allocator)
		if bread_err != .None {
			return serr_from_io(bread_err, "failed to read stored document")
		}
		defer delete(blob, allocator)

		if fe.record_mode == .Framed_Docs {
			stream, lerr2 := engine.bstury_load_documents(blob, lopts, allocator)
			if lerr2.kind != .None {
				return serr_static(.Corrupt_Blob, "failed to decode stored framed document")
			}
			defer engine.bstury_destroy(&stream)
			for di in 0 ..< len(stream.docs) {
				hctx.doc_idx = i64(di)
				stop, jerr2 := run_one_jq_doc(&run, &h, stream.docs[di].document, &bridge, allocator)
				if stop { return jerr2 }
			}
		} else {
			ld, lerr2 := engine.bstury_load_document(blob, lopts, allocator)
			if lerr2.kind != .None {
				return serr_static(.Corrupt_Blob, "failed to decode stored document")
			}
			defer engine.bstury_destroy(&ld)
			stop, jerr2 := run_one_jq_doc(&run, &h, ld.document, &bridge, allocator)
			if stop { return jerr2 }
		}
	}
	return {}
}
