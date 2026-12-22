package stury

import "base:runtime"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"

// Shared compact JSON serializers for filestore inspection results (`ls`, `stat`, `index ls`, `search`),
// consumed by both `stury:cli` (`stury db`) and `stury:capi` (`stury_store_*_json`) so CLI and C ABI
// report identical schemas and field spellings.

@(private = "file")
store_json_fmt_name :: proc "contextless" (tid: tape.Format_Id) -> string {
	if fe, ok := engine.entry_of_tape_id(tid); ok {
		return fe.name
	}
	return "unknown"
}

@(private = "file")
store_json_mode_name :: proc "contextless" (m: query.Store_Record_Mode) -> string {
	switch m {
	case .Single_Doc:   return "single"
	case .Tabular_Rows: return "tabular"
	case .Framed_Docs:  return "framed"
	}
	return "single"
}

// Serializes `store_ls` entries as a compact JSON array. Caller owns the returned slice (`delete(out, allocator)`).
@(require_results)
store_ls_json :: proc(entries: []Store_File_Entry, allocator := context.allocator) -> (out: []u8, err: runtime.Allocator_Error) {
	buf := make([dynamic]u8, 0, 256, allocator) or_return
	ok := false
	defer if !ok { delete(buf) }

	engine.jb_byte(&buf, '[') or_return
	for &e, i in entries {
		if i > 0 { engine.jb_byte(&buf, ',') or_return }
		engine.jb_byte(&buf, '{') or_return
		first := true
		engine.jb_field_str(&buf, &first, "path", e.path) or_return
		engine.jb_field_str(&buf, &first, "alias", e.alias) or_return
		engine.jb_field_str(&buf, &first, "format", store_json_fmt_name(e.origin_format)) or_return
		engine.jb_field_str(&buf, &first, "mode", store_json_mode_name(e.record_mode)) or_return
		engine.jb_field_u64(&buf, &first, "rows", e.row_count) or_return
		engine.jb_field_u64(&buf, &first, "bytes", e.byte_size) or_return
		engine.jb_field_u64(&buf, &first, "bstury_bytes", e.bstury_size) or_return
		engine.jb_field_bool(&buf, &first, "has_raw", e.has_raw) or_return
		engine.jb_field_u64(&buf, &first, "gen", e.generation) or_return
		engine.jb_field_str_array(&buf, &first, "tags", e.tags) or_return
		engine.jb_byte(&buf, '}') or_return
	}
	engine.jb_byte(&buf, ']') or_return

	exact := make([]u8, len(buf), allocator) or_return
	copy(exact, buf[:])
	delete(buf)
	ok = true
	return exact, nil
}

// Serializes `store_stat` output (file or whole-store summary) as a compact JSON object.
@(require_results)
store_stat_json :: proc(st: ^Store_Stat_Info, allocator := context.allocator) -> (out: []u8, err: runtime.Allocator_Error) {
	buf := make([dynamic]u8, 0, 256, allocator) or_return
	ok := false
	defer if !ok { delete(buf) }

	engine.jb_byte(&buf, '{') or_return
	first := true
	if st.is_file {
		f := &st.file
		engine.jb_field_str(&buf, &first, "path", f.path) or_return
		engine.jb_field_str(&buf, &first, "alias", f.alias) or_return
		engine.jb_field_u64(&buf, &first, "file_id", u64(f.file_id)) or_return
		engine.jb_field_u64(&buf, &first, "gen", f.generation) or_return
		engine.jb_field_u64(&buf, &first, "synced_gen", f.synced_gen) or_return
		engine.jb_field_u64(&buf, &first, "exported_gen", f.exported_gen) or_return
		engine.jb_field_str(&buf, &first, "format", store_json_fmt_name(f.origin_format)) or_return
		engine.jb_field_str(&buf, &first, "mode", store_json_mode_name(f.record_mode)) or_return
		engine.jb_field_u64(&buf, &first, "rows", f.row_count) or_return
		engine.jb_field_u64(&buf, &first, "bytes", f.byte_size) or_return
		engine.jb_field_u64(&buf, &first, "bstury_bytes", f.bstury_size) or_return
		engine.jb_field_bool(&buf, &first, "has_raw", f.has_raw) or_return
		engine.jb_field_str_array(&buf, &first, "tags", f.tags) or_return
		engine.jb_field_str_array(&buf, &first, "columns", f.columns) or_return
	} else {
		engine.jb_field_u64(&buf, &first, "manifest_gen", st.manifest_gen) or_return
		engine.jb_field_u64(&buf, &first, "files", st.file_count) or_return
		engine.jb_field_u64(&buf, &first, "indexes", st.index_count) or_return
		engine.jb_field_u64(&buf, &first, "rows", st.total_rows) or_return
		engine.jb_field_u64(&buf, &first, "bytes", st.total_bytes) or_return
		engine.jb_field_u64(&buf, &first, "bstury_bytes", st.total_bstury_bytes) or_return
		engine.jb_field_u64(&buf, &first, "raw_files", st.raw_count) or_return
		engine.jb_field_u64(&buf, &first, "raw_cap_bytes", st.raw_cap_bytes) or_return
	}
	engine.jb_byte(&buf, '}') or_return

	exact := make([]u8, len(buf), allocator) or_return
	copy(exact, buf[:])
	delete(buf)
	ok = true
	return exact, nil
}

// Serializes `store_index_ls` entries as a compact JSON array, resolving file paths from `s.manifest`.
@(require_results)
store_index_ls_json :: proc(s: ^Store, indexes: []Store_Index_Entry, allocator := context.allocator) -> (out: []u8, err: runtime.Allocator_Error) {
	buf := make([dynamic]u8, 0, 256, allocator) or_return
	ok := false
	defer if !ok { delete(buf) }

	engine.jb_byte(&buf, '[') or_return
	for &ix, i in indexes {
		if i > 0 { engine.jb_byte(&buf, ',') or_return }
		file_path := ""
		if s != nil {
			for &fe in s.manifest.files {
				if fe.file_id == ix.file_id {
					file_path = fe.path
					break
				}
			}
		}
		engine.jb_byte(&buf, '{') or_return
		first := true
		kind_name := "trigram" if ix.kind == .Trigram else "hash"
		engine.jb_field_str(&buf, &first, "name", ix.name) or_return
		engine.jb_field_str(&buf, &first, "kind", kind_name) or_return
		engine.jb_field_str(&buf, &first, "file", file_path) or_return
		engine.jb_field_u64(&buf, &first, "file_id", u64(ix.file_id)) or_return
		engine.jb_field_str(&buf, &first, "path", ix.path_expr) or_return
		engine.jb_field_bool(&buf, &first, "unique", ix.unique) or_return
		engine.jb_field_u64(&buf, &first, "base_seg_gen", ix.base_seg_gen) or_return
		engine.jb_field_u64(&buf, &first, "deltas", u64(len(ix.delta_segs))) or_return
		engine.jb_byte(&buf, '}') or_return
	}
	engine.jb_byte(&buf, ']') or_return

	exact := make([]u8, len(buf), allocator) or_return
	copy(exact, buf[:])
	delete(buf)
	ok = true
	return exact, nil
}

// Serializes `store_search` hits as a compact JSON array.
@(require_results)
store_search_json :: proc(hits: []Store_Search_Hit, allocator := context.allocator) -> (out: []u8, err: runtime.Allocator_Error) {
	buf := make([dynamic]u8, 0, 256, allocator) or_return
	ok := false
	defer if !ok { delete(buf) }

	engine.jb_byte(&buf, '[') or_return
	for &h, i in hits {
		if i > 0 { engine.jb_byte(&buf, ',') or_return }
		engine.jb_byte(&buf, '{') or_return
		first := true
		engine.jb_field_str(&buf, &first, "path", h.path) or_return
		engine.jb_field_str(&buf, &first, "alias", h.alias) or_return
		engine.jb_field_u64(&buf, &first, "record_ref", u64(h.record_ref)) or_return
		engine.jb_field_str(&buf, &first, "field_path", h.field_path) or_return
		engine.jb_field_str(&buf, &first, "matched_kind", h.matched_kind) or_return
		engine.jb_field_i64(&buf, &first, "score", i64(h.score)) or_return
		engine.jb_field_str(&buf, &first, "snippet", h.snippet) or_return
		engine.jb_byte(&buf, '}') or_return
	}
	engine.jb_byte(&buf, ']') or_return

	exact := make([]u8, len(buf), allocator) or_return
	copy(exact, buf[:])
	delete(buf)
	ok = true
	return exact, nil
}
