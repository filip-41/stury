package cli

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:slice"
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
Schema_Ref_Index :: struct {
	root_dir: string,            // canonical root directory (owned)
	by_id:    map[string]string, // normalized `$id` (without `#fragment`) -> canonical file path (both owned)
	scanned:  bool,
	alloc:    runtime.Allocator,
}

@(private)
schema_ref_index_init :: proc(idx: ^Schema_Ref_Index, alloc: runtime.Allocator) {
	idx^ = {alloc = alloc}
	idx.by_id.allocator = alloc
}

@(private)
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

@(private)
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
scan_schema_dir :: proc(st: ^Ref_Scan_State, cur_dir: string, depth: int) {
	if depth > SCHEMA_REF_INDEX_MAX_DEPTH || st.files_scanned >= SCHEMA_REF_INDEX_MAX_FILES || st.bytes_scanned >= SCHEMA_REF_INDEX_MAX_BYTES {
		return
	}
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
	slice.sort_by(entries[:], proc(x, y: Walk_Dir_Entry) -> bool {
		return x.name < y.name
	})

	for e in entries {
		if st.files_scanned >= SCHEMA_REF_INDEX_MAX_FILES || st.bytes_scanned >= SCHEMA_REF_INDEX_MAX_BYTES {
			return
		}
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
				scan_schema_file(st, full)
			}
		}
	}
}

@(private = "file")
scan_schema_file :: proc(st: ^Ref_Scan_State, path: string) {
	if st.files_scanned >= SCHEMA_REF_INDEX_MAX_FILES || st.bytes_scanned >= SCHEMA_REF_INDEX_MAX_BYTES {
		return
	}
	te, fmt_ok := is_indexable_schema_format(path)
	if !fmt_ok {
		return
	}
	a := st.alloc

	// Pre-check canonical containment on Unix before opening so FIFOs/devices outside `base` are never opened.
	when ODIN_OS != .Windows {
		if ap, aerr := os.get_absolute_path(path, a); aerr == nil {
			defer delete(ap, a)
			if !path_is_within(st.base, ap) {
				return
			}
		} else {
			return
		}
	}

	open_flags := os.File_Flags{.Read, .Non_Blocking} when ODIN_OS != .Windows else os.O_RDONLY
	tf, terr := os.open(path, open_flags)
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
	if tfi.size <= 0 || u64(tfi.size) > rem_bytes {
		return
	}
	max_mem := rem_bytes
	if st.budget.memory > 0 && st.budget.memory < max_mem {
		max_mem = st.budget.memory
	}
	if u64(tfi.size) > max_mem {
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

@(private = "file")
index_doc_string :: proc(doc: ^tape.Document, at: tape.Node_Index, alloc: runtime.Allocator) -> (string, bool) {
	if at == tape.NO_NODE || uint(at) >= uint(len(doc.nodes)) {
		return "", false
	}
	t := doc.nodes[at]
	if t.kind != .String && t.kind != .Plain {
		return "", false
	}
	buf: [256]u8 = ---
	if txt, ok := tape.node_text(doc, t, buf[:]); ok {
		cp, err := strings.clone(txt, alloc)
		return cp, err == nil
	}
	room := tape.text_room(doc, t)
	if room <= 0 { room = int(t.n) }
	tmp, err := make([]u8, room, alloc)
	if err != nil { return "", false }
	txt, ok := tape.node_text(doc, t, tmp)
	if !ok {
		delete(tmp, alloc)
		return "", false
	}
	if raw_data(txt) == raw_data(tmp) && len(txt) == len(tmp) {
		return txt, true
	}
	cp, cerr := strings.clone(txt, alloc)
	delete(tmp, alloc)
	return cp, cerr == nil
}

@(private = "file")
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

@(private = "file")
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
	if has_id == .Found {
		if id_raw, iok := index_doc_string(doc, id_node, alloc); iok {
			defer delete(id_raw, alloc)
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
