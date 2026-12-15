package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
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
	root_dir: string,            // canonical root directory (owned)
	by_id:    map[string]string, // normalized `$id` (without `#fragment`) -> canonical file path (both owned)
	scanned:  bool,
	alloc:    runtime.Allocator,
	// Caps hit during the scan (truncation must be diagnosable, never silent).
	trunc:    bit_set[Schema_Ref_Trunc],
	warned:   bool,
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
			if strings.builder_len(sb) > 0 {
				strings.write_string(&sb, ", ")
			}
			strings.write_string(&sb, SCHEMA_REF_TRUNC_LABELS[kind])
		}
	}
	return strings.to_string(sb)
}

// Warns once (per index) when a scan was truncated by a cap, so a successful compile is
// never silently missing `$id` entries beyond the cap.
@(private, optimization_mode = "favor_size")
schema_ref_index_maybe_warn :: proc(idx: ^Schema_Ref_Index, stderr_w: io.Writer, dir: string) {
	if idx == nil || idx.warned || !schema_ref_index_truncated(idx) {
		return
	}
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
	if idx == nil || idx.alloc.procedure == nil {
		return
	}
	a := idx.alloc
	for k, v in idx.by_id {
		delete(k, a)
		delete(v, a)
	}
	delete(idx.by_id)
	if idx.root_dir != "" {
		delete(idx.root_dir, a)
	}
	idx^ = {}
}

@(private, optimization_mode = "favor_size")
schema_ref_index_lookup :: proc(
	idx: ^Schema_Ref_Index,
	lock: ^sync.Mutex,
	dir: string,
	uri: string,
	dups: tape.Duplicates,
	budget: tape.Budget,
	yaml_schema: tape.Yaml_Dialect,
	yaml_schema_set: bool,
	alloc: runtime.Allocator,
) -> (path: string, ok: bool) {
	if idx == nil || dir == "" || uri == "" {
		return "", false
	}
	if lock != nil { sync.mutex_lock(lock) }
	defer if lock != nil { sync.mutex_unlock(lock) }

	if !idx.scanned {
		schema_ref_index_scan(idx, dir, dups, budget, yaml_schema, yaml_schema_set)
	}
	if len(idx.by_id) == 0 {
		return "", false
	}
	clean, _, _ := strings.partition(uri, "#")
	if clean == "" {
		return "", false
	}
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
	if a.procedure == nil {
		return
	}
	base, bok := canonical_path_of(dir, a)
	if !bok || base == "" {
		return
	}
	idx.root_dir = base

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
		for k in st.visited_dirs {
			delete(k, a)
		}
		delete(st.visited_dirs)
	}
	scan_schema_dir(&st, base, 0)
}

@(private = "file", optimization_mode = "favor_size")
is_indexable_schema_format :: proc(path: string) -> (engine.Format_Entry, bool) {
	sp, _, ok := detect_path_format(path)
	if !ok {
		return {}, false
	}
	te, has := engine.entry_of_spec(sp)
	if !has {
		return {}, false
	}
	if te.id == .Json || te.id == .Jsonc || te.id == .Json5 || te.family == .Yaml || te.family == .Toml {
		return te, true
	}
	return {}, false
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
	if !rok || real_dir == "" {
		return
	}
	if !path_is_within(st.base, real_dir) || real_dir in st.visited_dirs {
		delete(real_dir, a)
		return
	}
	if _, merr := map_insert(&st.visited_dirs, real_dir, struct{}{}); merr != nil {
		delete(real_dir, a)
		return
	}

	entries, err := walk_list_dir(real_dir, a)
	if err != nil {
		return
	}
	defer {
		for e in entries {
			delete(e.name, a)
		}
		delete(entries)
	}
	base_sort.by(entries[:], proc(x, y: Walk_Dir_Entry) -> bool {
		return x.name < y.name
	})

	for e in entries {
		if scan_at_cap(st) { return }
		if e.name == "" || e.name == "." || e.name == ".." {
			continue
		}
		switch e.name {
		case ".git", ".hg", ".svn", ".jj", "node_modules":
			continue
		}
		full, jerr := filepath.join({real_dir, e.name}, a)
		if jerr != nil {
			continue
		}
		defer delete(full, a)

		switch e.kind {
		case .Dir:
			scan_schema_dir(st, full, depth + 1)
		case .File:
			scan_schema_file(st, full)
		case .Unknown, .Other:
			target, tok := canonical_path_of(full, a)
			if !tok || target == "" {
				continue
			}
			defer delete(target, a)
			if !path_is_within(st.base, target) {
				continue
			}
			if os.is_dir(target) {
				scan_schema_dir(st, target, depth + 1)
			} else {
				scan_schema_file(st, target)
			}
		}
	}
}

@(private = "file", optimization_mode = "favor_size")
scan_schema_file :: proc(st: ^Ref_Scan_State, path: string) {
	if scan_at_cap(st) { return }
	if is_unc_or_device_path(path) && ODIN_OS != .Windows {
		return
	}
	te, fmt_ok := is_indexable_schema_format(path)
	if !fmt_ok {
		return
	}
	a := st.alloc

	// Pre-open canonical symlink-resolved containment on ALL platforms before opening for reading.
	real_path, rpok := canonical_path_of(path, a)
	if !rpok || real_path == "" {
		return
	}
	defer delete(real_path, a)
	if !path_is_within(st.base, real_path) {
		return
	}

	open_flags := os.File_Flags{.Read, .Non_Blocking} when ODIN_OS != .Windows else os.O_RDONLY
	tf, terr := os.open(real_path, open_flags)
	if terr != nil {
		return
	}
	defer os.close(tf)

	tfi, tferr := os.fstat(tf, a)
	if tferr != nil {
		return
	}
	defer os.file_info_delete(tfi, a)

	if tfi.type != .Regular || tfi.fullpath == "" || !path_is_within(st.base, tfi.fullpath) {
		return
	}
	rem_bytes := SCHEMA_REF_INDEX_MAX_BYTES - st.bytes_scanned
	if tfi.size <= 0 {
		return
	}
	if u64(tfi.size) > rem_bytes {
		st.idx.trunc += {.Bytes}
		return
	}
	max_mem := rem_bytes
	if st.budget.memory > 0 && st.budget.memory < max_mem {
		max_mem = st.budget.memory
	}
	if u64(tfi.size) > max_mem {
		st.idx.trunc += {.Budget}
		return
	}

	raw, rok := read_open_file_heap(tf, path, int(tfi.size), {}, a, max_mem)
	if !rok {
		return
	}
	defer delete(raw, a)

	st.files_scanned += 1
	st.bytes_scanned += u64(len(raw))

	// Fast pre-check: skip parsing files that cannot possibly contain an `$id` or Draft-4 `id` key.
	raw_str := string(raw)
	if !strings.contains(raw_str, "id") && !strings.contains(raw_str, "\\u") {
		return
	}

	bo := tape.Options{budget = st.budget, dups = st.dups}
	sp_load := te.spec
	if te.family == .Yaml && st.yaml_schema_set {
		bo.format = tape.Yaml_Options{dialect = st.yaml_schema}
		if st.yaml_schema == .Yaml_1_1 {
			sp_load = engine.spec_of_id(.Yaml_Merge)
		}
	}
	doc, berr := engine.build(raw, sp_load, bo, a)
	if berr != nil {
		return
	}
	defer tape.destroy_document(&doc)

	if len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object {
		return
	}
	index_schema_object(st.idx, &doc, tape.ROOT, "", tfi.fullpath, 0, a)
}

@(private = "file", optimization_mode = "favor_size")
index_record_id :: proc(idx: ^Schema_Ref_Index, id_uri, file_path: string, alloc: runtime.Allocator) {
	if id_uri == "" {
		return
	}
	clean, _, _ := strings.partition(id_uri, "#")
	if clean == "" || clean in idx.by_id {
		return
	}
	k, kerr := strings.clone(clean, alloc)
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

@(private = "file", optimization_mode = "favor_size")
index_schema_object :: proc(idx: ^Schema_Ref_Index, doc: ^tape.Document, at: tape.Node_Index, cur_base, file_path: string, depth: int, alloc: runtime.Allocator) {
	if depth > 16 || at == tape.NO_NODE || uint(at) >= uint(len(doc.nodes)) || doc.nodes[at].kind != .Object {
		return
	}
	rd := tape.Reader{doc = doc}
	next_base := cur_base
	next_base_owned := false
	defer if next_base_owned { delete(next_base, alloc) }

	// Check `$id` first, then Draft-4 `id` (at root or when no `$id` is present).
	id_node, has_id := tape.member(rd, at, "$id", .Last)
	if has_id != .Found {
		id_node, has_id = tape.member(rd, at, "id", .Last)
	}
	if has_id == .Found && id_node != tape.NO_NODE && uint(id_node) < uint(len(doc.nodes)) {
		id_tok := doc.nodes[id_node]
		if id_tok.kind == .String || id_tok.kind == .Plain {
			id_buf: [256]u8 = ---
			if id_raw, id_owned, id_st := tape.decode_text(doc, id_tok, id_buf[:], alloc); id_st == .Ok {
				defer delete(id_owned, alloc)
				if len(id_raw) > 0 && id_raw[0] != '#' {
					resolved := schema.uri_resolve(cur_base, id_raw, alloc)
					res_clean, _, _ := strings.partition(resolved, "#")
					index_record_id(idx, res_clean, file_path, alloc)
					if res_clean != "" {
						next_base = resolved
						next_base_owned = true
					} else {
						delete(resolved, alloc)
					}
				}
			}
		}
	}

	// Descend into schema map containers (`$defs`, `definitions`, `properties`, `patternProperties`, `dependentSchemas`)
	// and schema array containers (`allOf`, `anyOf`, `oneOf`, `prefixItems`) to index embedded `$id` resources.
	for map_kw in ([?]string{"$defs", "definitions", "properties", "patternProperties", "dependentSchemas"}) {
		mn, mp := tape.member(rd, at, map_kw, .Last)
		if mp != .Found || doc.nodes[mn].kind != .Object { continue }
		it, cp, cerr := tape.children(rd, mn, alloc, .Last)
		if cerr != nil || cp != .Found { continue }
		for {
			_, vn, np := tape.next_child(rd, &it, .Last)
			if np != .Found { break }
			if doc.nodes[vn].kind == .Object {
				index_schema_object(idx, doc, vn, next_base, file_path, depth + 1, alloc)
			}
		}
		tape.destroy_children(&it)
	}
	for list_kw in ([?]string{"allOf", "anyOf", "oneOf", "prefixItems"}) {
		ln, lp := tape.member(rd, at, list_kw, .Last)
		if lp != .Found || doc.nodes[ln].kind != .Array { continue }
		it, cp, cerr := tape.children(rd, ln, alloc)
		if cerr != nil || cp != .Found { continue }
		for {
			_, vn, np := tape.next_child(rd, &it)
			if np != .Found { break }
			if doc.nodes[vn].kind == .Object {
				index_schema_object(idx, doc, vn, next_base, file_path, depth + 1, alloc)
			}
		}
		tape.destroy_children(&it)
	}
	for single_kw in ([?]string{"items", "additionalProperties", "additionalItems", "contains", "if", "then", "else", "not", "propertyNames", "unevaluatedProperties", "unevaluatedItems"}) {
		sn, sp := tape.member(rd, at, single_kw, .Last)
		if sp != .Found || doc.nodes[sn].kind != .Object { continue }
		index_schema_object(idx, doc, sn, next_base, file_path, depth + 1, alloc)
	}
}
