package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"

// Bounded, symlink-contained `$id` registry over a `--schema-ref` directory (or schema directory).
// Built lazily on the first external `$ref` lookup that needs `$id` resolution, and reused across
// compilations in `Schema_Cache` and `Serve_State`.

@(private)
SCHEMA_REF_INDEX_MAX_FILES :: 512
@(private)
SCHEMA_REF_INDEX_MAX_BYTES :: u64(16 * 1024 * 1024) // 16 MiB total
@(private)
SCHEMA_REF_INDEX_MAX_DEPTH :: 32

@(private)
Schema_Ref_Trunc :: enum u8 {
	Files,
	Bytes,
	Depth,
	Budget,
}

@(private)
Schema_Ref_Index :: struct {
	by_id:   map[string]string, // normalized `$id` (without `#fragment`) -> canonical file path (both owned)
	scanned: bool,
	alloc:   runtime.Allocator,
	// Caps hit during the scan (truncation must be diagnosable, never silent).
	trunc:   bit_set[Schema_Ref_Trunc],
	warned:  bool,
}

@(private, optimization_mode = "favor_size")
schema_ref_index_truncated :: proc(idx: ^Schema_Ref_Index) -> bool {
	return idx != nil && idx.trunc != {}
}

@(private = "file", rodata)
SCHEMA_REF_TRUNC_LABELS := [Schema_Ref_Trunc]string{
	.Files  = "512-file limit",
	.Bytes  = "16 MiB limit",
	.Depth  = "depth limit",
	.Budget = "--max-memory limit",
}

// Comma-joined names of the caps the scan hit, written into `buf` ("" when none).
@(private, optimization_mode = "favor_size")
schema_ref_truncation_parts :: proc(buf: []u8, idx: ^Schema_Ref_Index) -> string {
	sb := strings.builder_from_bytes(buf)
	for kind in Schema_Ref_Trunc {
		if kind in idx.trunc {
			if strings.builder_len(sb) > 0 { strings.write_string(&sb, ", ") }
			strings.write_string(&sb, SCHEMA_REF_TRUNC_LABELS[kind])
		}
	}
	return strings.to_string(sb)
}

// Warns once (per index) when a scan was truncated by a cap, so a successful compile is
// never silently missing `$id` entries beyond the cap.
@(private, optimization_mode = "favor_size")
schema_ref_index_maybe_warn :: proc(idx: ^Schema_Ref_Index, stderr_w: io.Writer, dir: string) {
	if idx == nil || idx.warned || !schema_ref_index_truncated(idx) { return }
	idx.warned = true
	if stderr_w.procedure != nil {
		buf: [256]u8
		fmt.wprintf(stderr_w, "stury: warning: --schema-ref %s index truncated (%s); some $id entries may be missing\n", dir, schema_ref_truncation_parts(buf[:], idx))
	}
}

@(private, optimization_mode = "favor_size")
schema_ref_index_init :: proc(idx: ^Schema_Ref_Index, alloc: runtime.Allocator) {
	idx^ = {alloc = alloc}
	idx.by_id.allocator = alloc
}

@(private, optimization_mode = "favor_size")
schema_ref_index_destroy :: proc(idx: ^Schema_Ref_Index) {
	if idx == nil || idx.alloc.procedure == nil { return }
	a := idx.alloc
	for k, v in idx.by_id {
		delete(k, a)
		delete(v, a)
	}
	delete(idx.by_id)
	idx^ = {}
}

@(private, optimization_mode = "favor_size")
schema_ref_index_lookup :: proc(rc: ^Ref_Ctx, uri: string, alloc: runtime.Allocator) -> (path: string, ok: bool) {
	if rc == nil || rc.index == nil || rc.dir == "" || uri == "" { return "", false }
	idx := rc.index
	if rc.index_lock != nil { sync.mutex_lock(rc.index_lock) }
	defer if rc.index_lock != nil { sync.mutex_unlock(rc.index_lock) }

	if !idx.scanned {
		// Shared server indexes (`index_lock != nil`) scan with server-level budget and `.Last`
		// so one tight request cannot poison `srv.ref_index` for all subsequent requests.
		is_shared := rc.index_lock != nil
		scan_budget := rc.index_budget if is_shared else rc.budget
		scan_dups := tape.Duplicates.Last if is_shared else rc.dups
		schema_ref_index_scan(idx, rc.dir, scan_dups, scan_budget, rc.yaml_schema, rc.yaml_schema_set)
	}
	if len(idx.by_id) == 0 { return "", false }
	clean, _, _ := strings.partition(uri, "#")
	if clean == "" { return "", false }
	if hit, found := idx.by_id[clean]; found {
		cp, err := strings.clone(hit, alloc)
		return cp, err == nil
	}
	norm := schema.uri_resolve(clean, "", alloc)
	defer delete(norm, alloc)
	if norm != clean {
		if hit, found := idx.by_id[norm]; found {
			cp, err := strings.clone(hit, alloc)
			return cp, err == nil
		}
	}
	return "", false
}

@(private = "file")
Ref_Scan_State :: struct {
	idx:             ^Schema_Ref_Index,
	base:            string,
	visited_dirs:    map[string]struct{},
	files_scanned:   int,
	bytes_scanned:   u64,
	dups:            tape.Duplicates,
	budget:          tape.Budget,
	yaml_schema:     tape.Yaml_Dialect,
	yaml_schema_set: bool,
	alloc:           runtime.Allocator,
}

@(private = "file", optimization_mode = "favor_size")
schema_ref_index_scan :: proc(
	idx: ^Schema_Ref_Index,
	dir: string,
	dups: tape.Duplicates,
	budget: tape.Budget,
	yaml_schema: tape.Yaml_Dialect,
	yaml_schema_set: bool,
) {
	idx.scanned = true
	a := idx.alloc
	if a.procedure == nil { return }
	base, bok := canonical_path_of(dir, a)
	if !bok || base == "" { return }
	defer delete(base, a)

	st := Ref_Scan_State{
		idx             = idx,
		base            = base,
		visited_dirs    = make(map[string]struct{}, 16, a),
		dups            = dups,
		budget          = budget,
		yaml_schema     = yaml_schema,
		yaml_schema_set = yaml_schema_set,
		alloc           = a,
	}
	defer {
		for k in st.visited_dirs { delete(k, a) }
		delete(st.visited_dirs)
	}
	scan_schema_dir(&st, base, 0)
}

@(private = "file", optimization_mode = "favor_size")
is_indexable_schema_format :: proc(path: string) -> (engine.Format_Entry, bool) {
	sp, _, ok := detect_path_format(path)
	if !ok { return {}, false }
	te, has := engine.entry_of_spec(sp)
	if !has || !is_json_schema_entry(te) { return {}, false }
	return te, true
}

@(private = "file", optimization_mode = "favor_size")
scan_at_cap :: proc(st: ^Ref_Scan_State) -> bool {
	if st.files_scanned >= SCHEMA_REF_INDEX_MAX_FILES { st.idx.trunc += {.Files}; return true }
	if st.bytes_scanned >= SCHEMA_REF_INDEX_MAX_BYTES { st.idx.trunc += {.Bytes}; return true }
	return false
}

@(private = "file", optimization_mode = "favor_size")
scan_schema_dir :: proc(st: ^Ref_Scan_State, cur_dir: string, depth: int) {
	if depth > SCHEMA_REF_INDEX_MAX_DEPTH {
		st.idx.trunc += {.Depth}
		return
	}
	if scan_at_cap(st) { return }
	a := st.alloc
	real_dir, rok := canonical_path_of(cur_dir, a)
	if !rok || real_dir == "" { return }
	if !path_is_within(st.base, real_dir) || real_dir in st.visited_dirs {
		delete(real_dir, a)
		return
	}
	if _, merr := map_insert(&st.visited_dirs, real_dir, struct{}{}); merr != nil {
		delete(real_dir, a)
		return
	}

	entries, err := walk_list_dir(real_dir, a)
	if err != nil { return }
	defer walk_entries_delete(&entries, a)
	sep := path_join_sep(real_dir)
	walk_resolve_unknown_kinds(real_dir, sep, entries[:], a)
	base_sort.by(entries[:], proc(x, y: Walk_Dir_Entry) -> bool {
		return x.name < y.name
	})

	for e in entries {
		if scan_at_cap(st) { return }
		if e.name == "" || is_vcs_dir(e.name) || e.name == "node_modules" {
			continue
		}
		if e.kind != .Dir && e.kind != .File { continue }
		full, jerr := strings.concatenate({real_dir, sep, e.name}, a)
		if jerr != nil { continue }
		if e.kind == .Dir {
			scan_schema_dir(st, full, depth + 1)
		} else {
			scan_schema_file(st, full)
		}
		delete(full, a)
	}
}

@(private = "file", optimization_mode = "favor_size")
scan_schema_file :: proc(st: ^Ref_Scan_State, path: string) {
	if scan_at_cap(st) { return }
	te, fmt_ok := is_indexable_schema_format(path)
	if !fmt_ok { return }
	a := st.alloc

	rem_bytes := SCHEMA_REF_INDEX_MAX_BYTES - st.bytes_scanned
	budget_capped := st.budget.memory > 0 && st.budget.memory < rem_bytes
	max_mem := st.budget.memory if budget_capped else rem_bytes

	tf, real_path, tfi, ost := open_contained_regular_file(st.base, path, max_mem, a)
	if ost != .Ok {
		if ost == .Too_Large {
			st.idx.trunc += {.Budget} if budget_capped else {.Bytes}
		}
		return
	}
	defer os.close(tf)
	defer delete(real_path, a)
	defer os.file_info_delete(tfi, a)
	if tfi.size <= 0 { return }

	exceeded := false
	raw, rok := read_open_file_heap(tf, path, int(tfi.size), {}, a, max_mem, &exceeded)
	if !rok {
		if exceeded {
			st.idx.trunc += {.Budget} if budget_capped else {.Bytes}
		}
		return
	}
	defer delete(raw, a)

	st.files_scanned += 1
	st.bytes_scanned += u64(len(raw))

	// Fast pre-check: skip parsing files that cannot possibly contain an `$id` or Draft-4 `id` key.
	raw_str := string(raw)
	if !strings.contains(raw_str, "id") && !strings.contains(raw_str, "\\u") { return }

	bo := tape.Options{budget = st.budget, dups = st.dups}
	sp_load := te.spec
	if te.family == .Yaml && st.yaml_schema_set {
		bo.format = tape.Yaml_Options{dialect = st.yaml_schema}
		if st.yaml_schema == .Yaml_1_1 { sp_load = engine.spec_of_id(.Yaml_Merge) }
	}
	doc, berr := engine.build(raw, sp_load, bo, a)
	if berr != nil { return }
	defer tape.destroy_document(&doc)

	Record_Ctx :: struct { idx: ^Schema_Ref_Index, file_path: string, alloc: runtime.Allocator }
	rc := Record_Ctx{idx = st.idx, file_path = tfi.fullpath, alloc = a}
	schema.each_document_id(&doc, st.dups, int(st.budget.depth), a, &rc, proc(user: rawptr, uri: string) {
		c := (^Record_Ctx)(user)
		index_record_id(c.idx, uri, c.file_path, c.alloc)
	})
}

@(private = "file", optimization_mode = "favor_size")
index_record_id :: proc(idx: ^Schema_Ref_Index, id_uri, file_path: string, alloc: runtime.Allocator) {
	if id_uri == "" || id_uri in idx.by_id { return }
	k, kerr := strings.clone(id_uri, alloc)
	v, verr := strings.clone(file_path, alloc)
	if kerr != nil || verr != nil {
		delete(k, alloc)
		delete(v, alloc)
		return
	}
	if _, merr := map_insert(&idx.by_id, k, v); merr != nil {
		delete(k, alloc)
		delete(v, alloc)
	}
}
