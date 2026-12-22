package stury_tests

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:engine"
import "stury:formats/parquet"
import "stury:lib/core/tape"
import "stury:stury"
import "stury:testkit"

@(private = "file")
Collect_Ctx :: struct {
	lines: [dynamic]string,
	alloc: runtime.Allocator,
}

@(private = "file")
collect_emit :: proc(raw: rawptr, b: []u8) -> bool {
	c := (^Collect_Ctx)(raw)
	cl, err := strings.clone(string(b), c.alloc)
	if err != nil {
		return false
	}
	append(&c.lines, cl)
	return true
}

@(private = "file")
collect_destroy :: proc(c: ^Collect_Ctx) {
	for s in c.lines {
		delete(s, c.alloc)
	}
	delete(c.lines)
}

@(private = "file")
run_sql_collect :: proc(
	t: ^testing.T,
	s: ^stury.Store,
	sql_src: string,
	disable_indexes: bool,
	stats: ^stury.Store_Query_Stats = nil,
	null_missing := false,
) -> (lines: [dynamic]string) {
	ctx := Collect_Ctx{alloc = context.allocator}
	ctx.lines.allocator = context.allocator
	qerr := stury.store_query_sql(s, sql_src, collect_emit, &ctx, {
		null_missing_columns = null_missing,
		disable_indexes      = disable_indexes,
		stats                = stats,
	}, context.allocator)
	if qerr.kind != .None {
		defer stury.store_error_destroy(&qerr)
		testing.expectf(t, false, "store_query_sql (%s) failed: %v %s", sql_src, qerr.kind, qerr.message)
	}
	return ctx.lines
}

@(private = "file")
run_sq_collect :: proc(
	t: ^testing.T,
	s: ^stury.Store,
	sq_src: string,
	disable_indexes: bool,
	stats: ^stury.Store_Query_Stats = nil,
) -> (lines: [dynamic]string) {
	ctx := Collect_Ctx{alloc = context.allocator}
	ctx.lines.allocator = context.allocator
	qerr := stury.store_query_sq(s, sq_src, collect_emit, &ctx, {
		disable_indexes = disable_indexes,
		stats           = stats,
	}, context.allocator)
	if qerr.kind != .None {
		defer stury.store_error_destroy(&qerr)
		testing.expectf(t, false, "store_query_sq (%s) failed: %v %s", sq_src, qerr.kind, qerr.message)
	}
	return ctx.lines
}

@(private = "file")
destroy_lines :: proc(lines: ^[dynamic]string) {
	for s in lines^ { delete(s) }
	delete(lines^)
}

@(private = "file")
expect_lines_equal :: proc(t: ^testing.T, label: string, got, want: []string) {
	if len(got) != len(want) {
		testing.expectf(t, false, "%s: row count mismatch: indexed=%d unindexed=%d", label, len(got), len(want))
		return
	}
	for i in 0 ..< len(got) {
		testing.expectf(t, got[i] == want[i], "%s: row[%d] mismatch:\n  indexed  =%s\n  unindexed=%s", label, i, got[i], want[i])
	}
}

@(test)
store_sync_conflict_guard_and_export :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mem_io: stury.Mem_Store_IO
	vt := stury.mem_store_io_init(&mem_io, context.allocator)
	defer stury.mem_store_io_destroy(&mem_io)

	s, ierr := stury.store_init(vt, context.allocator)
	testing.expect_value(t, ierr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s)

	f1_v1 := "// keep comment\n{\"port\": 8080}\n"
	f2_v1 := "id,name\n1,ada\n2,bob\n"

	// 1. Initial sync adds 2 files.
	in1 := [?]stury.Store_Sync_Entry{
		{logical_path = "services/auth.jsonc", source_path = "src/services/auth.jsonc", mtime_ns = 100, size = u64(len(f1_v1)), data = transmute([]u8)f1_v1},
		{logical_path = "data/users.csv", source_path = "src/data/users.csv", mtime_ns = 200, size = u64(len(f2_v1)), data = transmute([]u8)f2_v1},
	}
	st1, err1 := stury.store_sync(&s, in1[:], {infer = true})
	testing.expect_value(t, err1.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, st1.added, u64(2))
	testing.expect_value(t, st1.updated, u64(0))
	testing.expect_value(t, st1.unchanged, u64(0))
	gen_after_sync1 := s.manifest.manifest_gen

	// 2. Re-sync unchanged files: skips all, manifest_gen does NOT bump.
	st2, err2 := stury.store_sync(&s, in1[:], {infer = true})
	testing.expect_value(t, err2.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, st2.unchanged, u64(2))
	testing.expect_value(t, st2.added, u64(0))
	testing.expect_value(t, st2.updated, u64(0))
	testing.expect_value(t, s.manifest.manifest_gen, gen_after_sync1)

	// 3. Re-sync when mtime bumps but content bytes are identical: skipped by content hash.
	in_same_content := [?]stury.Store_Sync_Entry{
		{logical_path = "services/auth.jsonc", source_path = "src/services/auth.jsonc", mtime_ns = 999, size = u64(len(f1_v1)), data = transmute([]u8)f1_v1},
		{logical_path = "data/users.csv", source_path = "src/data/users.csv", mtime_ns = 200, size = u64(len(f2_v1)), data = transmute([]u8)f2_v1},
	}
	st3, err3 := stury.store_sync(&s, in_same_content[:], {infer = true})
	testing.expect_value(t, err3.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, st3.unchanged, u64(2))
	testing.expect_value(t, st3.updated, u64(0))

	// 4. Local edit bumps generation > synced_gen -> sync MUST refuse overwrite & delete unless force=true.
	ed_err := stury.store_edit(&s, "services/auth.jsonc", `.port = 9090`)
	testing.expect_value(t, ed_err.kind, stury.Store_Error_Kind.None)

	f1_v2 := "// keep comment\n{\"port\": 7070}\n"
	in_conflict := [?]stury.Store_Sync_Entry{
		{logical_path = "services/auth.jsonc", source_path = "src/services/auth.jsonc", mtime_ns = 1000, size = u64(len(f1_v2)), data = transmute([]u8)f1_v2},
		{logical_path = "data/users.csv", source_path = "src/data/users.csv", mtime_ns = 200, size = u64(len(f2_v1)), data = transmute([]u8)f2_v1},
	}
	_, cerr1 := stury.store_sync(&s, in_conflict[:], {infer = true})
	defer stury.store_error_destroy(&cerr1)
	testing.expect_value(t, cerr1.kind, stury.Store_Error_Kind.Conflict)

	// Also refuse --delete on locally edited entry.
	in_only_users := [?]stury.Store_Sync_Entry{
		{logical_path = "data/users.csv", source_path = "src/data/users.csv", mtime_ns = 200, size = u64(len(f2_v1)), data = transmute([]u8)f2_v1},
	}
	_, cerr2 := stury.store_sync(&s, in_only_users[:], {delete_missing = true, infer = true})
	defer stury.store_error_destroy(&cerr2)
	testing.expect_value(t, cerr2.kind, stury.Store_Error_Kind.Conflict)

	// With force = true, overwrite succeeds and drops users.csv when delete_missing = true.
	in_force := [?]stury.Store_Sync_Entry{
		{logical_path = "services/auth.jsonc", source_path = "src/services/auth.jsonc", mtime_ns = 1000, size = u64(len(f1_v2)), data = transmute([]u8)f1_v2},
	}
	st4, err4 := stury.store_sync(&s, in_force[:], {delete_missing = true, force = true, infer = true})
	testing.expect_value(t, err4.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, st4.updated, u64(1))
	testing.expect_value(t, st4.deleted, u64(1))

	// 5. Export + --changed + case-collision guard (must write 0 files on collision).
	Export_Sink :: struct {
		files: map[string][]u8,
		alloc: runtime.Allocator,
	}
	export_write :: proc(raw: rawptr, rel: string, data: []u8) -> tape.Store_IO_Error {
		es := (^Export_Sink)(raw)
		if rel in es.files {
			old_k, old_v := delete_key(&es.files, rel)
			delete(old_k, es.alloc)
			delete(old_v, es.alloc)
		}
		k, _ := strings.clone(rel, es.alloc)
		v := make([]u8, len(data), es.alloc)
		copy(v, data)
		es.files[k] = v
		return .None
	}

	sink := Export_Sink{files = make(map[string][]u8), alloc = context.allocator}
	defer {
		for k, v in sink.files { delete(k); delete(v) }
		delete(sink.files)
	}

	// Put a second entry with --no-keep-raw so export tests both verbatim raw and bstury->origin export.
	_, perr_nr := stury.store_put(&s, "plain.json", transmute([]u8)string(`{"x":1}`), {keep_raw = .Never})
	testing.expect_value(t, perr_nr.kind, stury.Store_Error_Kind.None)

	ex1, exerr1 := stury.store_export(&s, {write_ctx = &sink, write_file = export_write})
	testing.expect_value(t, exerr1.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, ex1.exported, u64(2))
	testing.expect_value(t, string(sink.files["services/auth.jsonc"]), f1_v2)
	testing.expect(t, strings.contains(string(sink.files["plain.json"]), `"x"`))

	// --changed now skips both because exported_gen == generation.
	ex2, exerr2 := stury.store_export(&s, {changed_only = true, write_ctx = &sink, write_file = export_write})
	testing.expect_value(t, exerr2.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, ex2.exported, u64(0))
	testing.expect_value(t, ex2.skipped, u64(2))

	// Edit one file -> --changed exports ONLY that file.
	testing.expect_value(t, stury.store_edit(&s, "plain.json", `.x = 99`).kind, stury.Store_Error_Kind.None)
	ex3, exerr3 := stury.store_export(&s, {changed_only = true, write_ctx = &sink, write_file = export_write})
	testing.expect_value(t, exerr3.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, ex3.exported, u64(1))
	testing.expect_value(t, ex3.skipped, u64(1))

	// Case-collision guard: add `Plain.json` and export with case_insensitive=true -> refuses BEFORE writing any file
	// (including under `--changed` where `plain.json` is already exported and unchanged!).
	_, perr_cc := stury.store_put(&s, "Plain.json", transmute([]u8)string(`{"y":2}`), {alias = "plain_upper"})
	testing.expect_value(t, perr_cc.kind, stury.Store_Error_Kind.None)

	sink_col := Export_Sink{files = make(map[string][]u8), alloc = context.allocator}
	defer {
		for k, v in sink_col.files { delete(k); delete(v) }
		delete(sink_col.files)
	}
	_, exerr_cc := stury.store_export(&s, {changed_only = true, case_insensitive = true, write_ctx = &sink_col, write_file = export_write})
	defer stury.store_error_destroy(&exerr_cc)
	testing.expect_value(t, exerr_cc.kind, stury.Store_Error_Kind.Conflict)
	testing.expect_value(t, len(sink_col.files), 0)

	// Remove colliding entry, test `store_mv` resets exported_gen/synced_gen when path changes.
	testing.expect_value(t, stury.store_rm(&s, "Plain.json").kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_mv(&s, "plain.json", "moved/plain.json").kind, stury.Store_Error_Kind.None)
	mv_st, mv_err := stury.store_stat(&s, "moved/plain.json", context.allocator)
	testing.expect_value(t, mv_err.kind, stury.Store_Error_Kind.None)
	defer stury.store_stat_destroy(&mv_st)
	testing.expect_value(t, mv_st.file.exported_gen, u64(0))
	testing.expect_value(t, mv_st.file.synced_gen, u64(0))

	// Glob-scoped `sync --delete` only deletes missing entries matching the active glob.
	y1 := "k: 1\n"
	y2 := "k: 2\n"
	in_y := [?]stury.Store_Sync_Entry{
		{logical_path = "a.yaml", source_path = "a.yaml", mtime_ns = 10, size = u64(len(y1)), data = transmute([]u8)y1},
		{logical_path = "b.yaml", source_path = "b.yaml", mtime_ns = 10, size = u64(len(y2)), data = transmute([]u8)y2},
	}
	_, sy_y1 := stury.store_sync(&s, in_y[:])
	testing.expect_value(t, sy_y1.kind, stury.Store_Error_Kind.None)

	// Sync only `a.yaml` with `globs = ["*.yaml"]` and `delete_missing = true`: deletes `b.yaml`, keeps `services/auth.jsonc` & `moved/plain.json`!
	sy_gd, err_gd := stury.store_sync(&s, in_y[:1], {delete_missing = true, globs = []string{"*.yaml"}})
	testing.expect_value(t, err_gd.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, sy_gd.deleted, u64(1))
	kept_st, st_kept := stury.store_stat(&s, "services/auth.jsonc", context.allocator)
	testing.expect_value(t, st_kept.kind, stury.Store_Error_Kind.None)
	stury.store_stat_destroy(&kept_st)

	// Compressed `.json.gz` round-trip: `sync -> export -> sync` re-compresses gzip cleanly.
	gz_plain := `{"compressed":true}`
	gz_bytes, gz_cerr := engine.compress_bytes(.Gzip, transmute([]u8)gz_plain, {}, context.allocator)
	testing.expect_value(t, gz_cerr, engine.Compress_Error.None)
	defer delete(gz_bytes)

	in_gz := [?]stury.Store_Sync_Entry{
		{logical_path = "packed.json.gz", source_path = "packed.json.gz", mtime_ns = 50, size = u64(len(gz_bytes)), data = gz_bytes},
	}
	_, sy_gz1 := stury.store_sync(&s, in_gz[:])
	testing.expect_value(t, sy_gz1.kind, stury.Store_Error_Kind.None)

	gz_sink := Export_Sink{files = make(map[string][]u8), alloc = context.allocator}
	defer {
		for k, v in gz_sink.files { delete(k); delete(v) }
		delete(gz_sink.files)
	}
	_, ex_gz := stury.store_export(&s, {changed_only = true, write_ctx = &gz_sink, write_file = export_write})
	testing.expect_value(t, ex_gz.kind, stury.Store_Error_Kind.None)
	exported_gz := gz_sink.files["packed.json.gz"]
	testing.expect(t, len(exported_gz) >= 2 && exported_gz[0] == 0x1f && exported_gz[1] == 0x8b, "exported .json.gz must have gzip magic header")

	// Re-sync the exported gzip bytes into a fresh store and verify decoded content matches.
	mem_io2: stury.Mem_Store_IO
	vt2 := stury.mem_store_io_init(&mem_io2, context.allocator)
	defer stury.mem_store_io_destroy(&mem_io2)
	s2, ierr2 := stury.store_init(vt2, context.allocator)
	testing.expect_value(t, ierr2.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s2)
	in_gz2 := [?]stury.Store_Sync_Entry{
		{logical_path = "packed.json.gz", source_path = "packed.json.gz", mtime_ns = 60, size = u64(len(exported_gz)), data = exported_gz},
	}
	_, sy_gz2 := stury.store_sync(&s2, in_gz2[:])
	testing.expect_value(t, sy_gz2.kind, stury.Store_Error_Kind.None)
	got_gz, gerr_gz := stury.store_get(&s2, "packed.json.gz", nil, context.allocator)
	testing.expect_value(t, gerr_gz.kind, stury.Store_Error_Kind.None)
	defer delete(got_gz)
	testing.expect_value(t, string(got_gz), gz_plain)
}

@(test)
store_index_lifecycle_unique_and_auto_merge :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mem_io: stury.Mem_Store_IO
	vt := stury.mem_store_io_init(&mem_io, context.allocator)
	defer stury.mem_store_io_destroy(&mem_io)

	s, ierr := stury.store_init(vt, context.allocator)
	testing.expect_value(t, ierr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s)

	_, perr := stury.store_put(&s, "users.json", transmute([]u8)string(`[{"id":1,"name":"ada"},{"id":2,"name":"bob"}]`))
	testing.expect_value(t, perr.kind, stury.Store_Error_Kind.None)

	// Add unique index.
	idx_id, aerr := stury.store_index_add(&s, "users_id", "users", "id", unique = true)
	testing.expect_value(t, aerr.kind, stury.Store_Error_Kind.None)
	testing.expect(t, idx_id > 0)

	// Duplicate index name refused.
	_, aerr_dup := stury.store_index_add(&s, "users_id", "users", "id")
	defer stury.store_error_destroy(&aerr_dup)
	testing.expect_value(t, aerr_dup.kind, stury.Store_Error_Kind.Already_Exists)

	// Unique violation refused on put and edit.
	_, uerr_put := stury.store_put(&s, "users.json", transmute([]u8)string(`[{"id":1,"name":"a"},{"id":1.0,"name":"b"}]`))
	defer stury.store_error_destroy(&uerr_put)
	testing.expect_value(t, uerr_put.kind, stury.Store_Error_Kind.Unique_Violation)

	uerr_edit := stury.store_edit(&s, "users", `.[1].id = 1`)
	defer stury.store_error_destroy(&uerr_edit)
	testing.expect_value(t, uerr_edit.kind, stury.Store_Error_Kind.Unique_Violation)

	find_ix_by_name :: proc(ixs: []stury.Store_Index_Entry, name: string) -> (res: stury.Store_Index_Entry, ok: bool) {
		for ix in ixs {
			if ix.name == name { return ix, true }
		}
		return {}, false
	}

	// Perform 9 valid edits -> each edit adds 2 delta entries (tombstone + new gen), so on edit #9
	// len(delta_segs) hits 18 > 16 and MUST auto-merge into a fresh base segment.
	init_ix, init_ok := find_ix_by_name(s.manifest.indexes[:], "users_id")
	testing.expect(t, init_ok)
	initial_base_gen := init_ix.base_seg_gen
	saw_deltas := false
	auto_merged := false
	for step in 1 ..= 9 {
		expr := fmt.aprintf(`.[0].name = "ada_%d"`, step)
		ee := stury.store_edit(&s, "users", expr)
		delete(expr)
		testing.expect_value(t, ee.kind, stury.Store_Error_Kind.None)

		ixs, lerr := stury.store_index_ls(&s, context.allocator)
		testing.expect_value(t, lerr.kind, stury.Store_Error_Kind.None)
		cur_ix, cur_ok := find_ix_by_name(ixs, "users_id")
		testing.expect(t, cur_ok)
		if len(cur_ix.delta_segs) > 0 {
			saw_deltas = true
		}
		if len(cur_ix.delta_segs) == 0 && cur_ix.base_seg_gen > initial_base_gen {
			auto_merged = true
		}
		stury.store_destroy_index_entries(ixs)
	}
	testing.expect(t, saw_deltas, "expected incremental deltas before hitting threshold 16")
	testing.expect(t, auto_merged, "expected auto-merge when delta_segs exceeded 16")

	// One more edit creates 2 deltas; compact merges them and GCs old index segments.
	testing.expect_value(t, stury.store_edit(&s, "users", `.[1].name = "bob_final"`).kind, stury.Store_Error_Kind.None)
	pre_ix, pre_ok := find_ix_by_name(s.manifest.indexes[:], "users_id")
	testing.expect(t, pre_ok && len(pre_ix.delta_segs) == 2)

	cstats, cerr := stury.store_compact(&s)
	testing.expect_value(t, cerr.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, cstats.indexes_merged, u64(2)) // users_id + built-in _trigram
	testing.expect(t, cstats.indexes_removed >= 1, "expected old index segments GC'd")
	post_ix, post_ok := find_ix_by_name(s.manifest.indexes[:], "users_id")
	testing.expect(t, post_ok && len(post_ix.delta_segs) == 0)

	// Remove hash index; built-in _trigram remains and cannot be removed.
	testing.expect_value(t, stury.store_index_rm(&s, "users_id").kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_index_rm(&s, stury.STORE_TRIGRAM_INDEX_NAME).kind, stury.Store_Error_Kind.Invalid_Option)
	ixs_after, _ := stury.store_index_ls(&s, context.allocator)
	defer stury.store_destroy_index_entries(ixs_after)
	testing.expect_value(t, len(ixs_after), 1)
	testing.expect_value(t, ixs_after[0].name, stury.STORE_TRIGRAM_INDEX_NAME)
}

@(test)
store_indexed_joins_differential_parity_and_probe_counters :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mem_io: stury.Mem_Store_IO
	vt := stury.mem_store_io_init(&mem_io, context.allocator)
	defer stury.mem_store_io_destroy(&mem_io)

	s, ierr := stury.store_init(vt, context.allocator)
	testing.expect_value(t, ierr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s)

	// 1. Tabular CSV (120 rows, id 1..120) + Parquet (same 120 rows) + Framed NDJSON (120 rows) + JSON array with
	//    edge-case keys (42 vs 42.0, duplicates, null, missing/absent, nested /meta/owner) + YAML timestamps & NaN.
	csv_sb := strings.builder_make(0, 4096)
	defer strings.builder_destroy(&csv_sb)
	strings.write_string(&csv_sb, "id,name,tier\n")
	nd_sb := strings.builder_make(0, 4096)
	defer strings.builder_destroy(&nd_sb)
	for i in 1 ..= 120 {
		fmt.sbprintf(&csv_sb, "%d,user_%d,t%d\n", i, i, i % 3)
		strings.write_string(&nd_sb, `{"id":`)
		fmt.sbprintf(&nd_sb, `%d,"label":"nd_%d"`, i, i)
		strings.write_string(&nd_sb, "}\n")
	}

	_, err_u := stury.store_put(&s, "data/users.csv", csv_sb.buf[:], {infer = true})
	testing.expect_value(t, err_u.kind, stury.Store_Error_Kind.None)

	// Convert CSV to Parquet and store as Parquet (tabular).
	pq_bytes, pq_gerr := stury.store_get(&s, "data/users.csv", parquet.Spec{}, context.allocator)
	testing.expect_value(t, pq_gerr.kind, stury.Store_Error_Kind.None)
	defer delete(pq_bytes)
	_, err_pq := stury.store_put(&s, "data/users_pq.parquet", pq_bytes, {alias = "users_pq"})
	testing.expect_value(t, err_pq.kind, stury.Store_Error_Kind.None)

	// Store framed NDJSON.
	_, err_nd := stury.store_put(&s, "data/profiles.ndjson", nd_sb.buf[:], {alias = "profiles"})
	testing.expect_value(t, err_nd.kind, stury.Store_Error_Kind.None)

	// Small probe table referencing only 2 ids (7 and 42.0) plus an unmatched id (999), a null id, and a missing key.
	events_json := `[
		{"eid": 1, "user_id": 7, "kind": "click"},
		{"eid": 2, "user_id": 42.0, "kind": "buy"},
		{"eid": 3, "user_id": 999, "kind": "ghost"},
		{"eid": 4, "user_id": null, "kind": "anon"},
		{"eid": 5, "kind": "absent_key"}
	]`
	_, err_ev := stury.store_put(&s, "data/events.json", transmute([]u8)events_json, {alias = "events"})
	testing.expect_value(t, err_ev.kind, stury.Store_Error_Kind.None)

	// Right-side edge table (single-doc JSON array) with duplicate keys (42 & 42.0), null, absent, and nested /meta/owner.
	items_json := `[
		{"iid": "a", "k": 42,   "meta": {"owner": "ops"}},
		{"iid": "b", "k": 42.0, "meta": {"owner": "ops"}},
		{"iid": "c", "k": 7,    "meta": {"owner": "sec"}},
		{"iid": "d", "k": null, "meta": {"owner": "nobody"}},
		{"iid": "e",            "meta": {"owner": "missing_k"}}
	]`
	_, err_it := stury.store_put(&s, "data/items.json", transmute([]u8)items_json, {alias = "items"})
	testing.expect_value(t, err_it.kind, stury.Store_Error_Kind.None)

	// Temporal & NaN YAML tables across different UTC offsets + plain ISO string + `.nan`.
	ts_left_yaml := "- id: 1\n  at: 2026-03-04T14:00:00+02:00\n  v: .nan\n- id: 2\n  at: \"2026-03-04T12:00:00Z\"\n  v: 1.5\n"
	ts_right_yaml := "- tag: utc_hit\n  at: 2026-03-04T12:00:00Z\n  v: .nan\n- tag: other\n  at: 2026-03-05T00:00:00Z\n  v: 1.5\n"
	_, err_tl := stury.store_put(&s, "ts/left.yaml", transmute([]u8)ts_left_yaml, {alias = "ts_left"})
	testing.expect_value(t, err_tl.kind, stury.Store_Error_Kind.None)
	_, err_tr := stury.store_put(&s, "ts/right.yaml", transmute([]u8)ts_right_yaml, {alias = "ts_right"})
	testing.expect_value(t, err_tr.kind, stury.Store_Error_Kind.None)

	// Extra unrelated file to prove lazy loading skips unreferenced catalog files.
	_, err_unused := stury.store_put(&s, "unused/big.json", transmute([]u8)string(`{"ignored": true}`))
	testing.expect_value(t, err_unused.kind, stury.Store_Error_Kind.None)

	// Create persistent equality hash indexes on CSV, Parquet, NDJSON, JSON array (plain & JSON Pointer), and YAML temporal + NaN.
	_, ix1 := stury.store_index_add(&s, "idx_users_id", "users", "id", unique = true)
	testing.expect_value(t, ix1.kind, stury.Store_Error_Kind.None)
	_, ix2 := stury.store_index_add(&s, "idx_users_pq_id", "users_pq", "id", unique = true)
	testing.expect_value(t, ix2.kind, stury.Store_Error_Kind.None)
	_, ix3 := stury.store_index_add(&s, "idx_profiles_id", "profiles", "id", unique = true)
	testing.expect_value(t, ix3.kind, stury.Store_Error_Kind.None)
	_, ix4 := stury.store_index_add(&s, "idx_items_k", "items", "k", unique = false)
	testing.expect_value(t, ix4.kind, stury.Store_Error_Kind.None)
	_, ix5 := stury.store_index_add(&s, "idx_items_owner", "items", "/meta/owner", unique = false)
	testing.expect_value(t, ix5.kind, stury.Store_Error_Kind.None)
	_, ix6 := stury.store_index_add(&s, "idx_ts_right_at", "ts_right", "at", unique = false)
	testing.expect_value(t, ix6.kind, stury.Store_Error_Kind.None)
	_, ix7 := stury.store_index_add(&s, "idx_ts_right_v", "ts_right", "v", unique = false)
	testing.expect_value(t, ix7.kind, stury.Store_Error_Kind.None)

	// A. Probe-counter assertions proving indexed SQL & sq joins do NOT scan/materialize all 120 build rows.
	{
		// SQL on CSV tabular build table:
		st_csv: stury.Store_Query_Stats
		idx_rows := run_sql_collect(t, &s, `SELECT e.eid, u.name FROM events e JOIN users u ON e.user_id = u.id ORDER BY e.eid`, false, &st_csv, null_missing = true)
		defer destroy_lines(&idx_rows)
		raw_rows := run_sql_collect(t, &s, `SELECT e.eid, u.name FROM events e JOIN users u ON e.user_id = u.id ORDER BY e.eid`, true, nil, null_missing = true)
		defer destroy_lines(&raw_rows)
		expect_lines_equal(t, "sql csv inner join", idx_rows[:], raw_rows[:])
		testing.expect_value(t, len(idx_rows), 2)
		testing.expect(t, st_csv.index_probes >= 1, "expected SQL join to probe persistent hash index")
		testing.expect_value(t, st_csv.tables_loaded_full, u64(1)) // only `events` loaded full, NOT `users`
		testing.expect_value(t, st_csv.index_rows_fetched, u64(2)) // only 2 matched rows out of 120
		testing.expect_value(t, st_csv.virtual_files_built, u64(0))

		// SQL on Parquet tabular build table:
		st_pq: stury.Store_Query_Stats
		pq_idx := run_sql_collect(t, &s, `SELECT e.eid, u.name FROM events e JOIN users_pq u ON e.user_id = u.id ORDER BY e.eid`, false, &st_pq, null_missing = true)
		defer destroy_lines(&pq_idx)
		pq_raw := run_sql_collect(t, &s, `SELECT e.eid, u.name FROM events e JOIN users_pq u ON e.user_id = u.id ORDER BY e.eid`, true, nil, null_missing = true)
		defer destroy_lines(&pq_raw)
		expect_lines_equal(t, "sql parquet inner join", pq_idx[:], pq_raw[:])
		testing.expect(t, st_pq.index_probes >= 1)
		testing.expect_value(t, st_pq.tables_loaded_full, u64(1))
		testing.expect_value(t, st_pq.index_rows_fetched, u64(2))

		// SQL on Framed NDJSON build table (quoted `"id"` accelerates schemaless NDJSON):
		st_nd: stury.Store_Query_Stats
		nd_idx := run_sql_collect(t, &s, `SELECT e.eid, p.label FROM events e JOIN profiles p ON e.user_id = p."id" ORDER BY e.eid`, false, &st_nd, null_missing = true)
		defer destroy_lines(&nd_idx)
		nd_raw := run_sql_collect(t, &s, `SELECT e.eid, p.label FROM events e JOIN profiles p ON e.user_id = p."id" ORDER BY e.eid`, true, nil, null_missing = true)
		defer destroy_lines(&nd_raw)
		expect_lines_equal(t, "sql ndjson inner join", nd_idx[:], nd_raw[:])
		testing.expect(t, st_nd.index_probes >= 1)
		testing.expect_value(t, st_nd.tables_loaded_full, u64(1))
		testing.expect_value(t, st_nd.index_rows_fetched, u64(2))

		// sq on CSV tabular build table:
		st_sq: stury.Store_Query_Stats
		sq_q := `for e in sources.events { join u in sources.users on e.user_id == u.id; order by e.eid; yield { eid: e.eid, name: u.name } }`
		sq_idx := run_sq_collect(t, &s, sq_q, false, &st_sq)
		defer destroy_lines(&sq_idx)
		sq_raw := run_sq_collect(t, &s, sq_q, true)
		defer destroy_lines(&sq_raw)
		expect_lines_equal(t, "sq csv inner join", sq_idx[:], sq_raw[:])
		testing.expect(t, st_sq.index_probes >= 1, "expected sq join to probe persistent hash index")
		testing.expect_value(t, st_sq.tables_loaded_full, u64(1)) // only `events` loaded full, NOT `users`
		testing.expect_value(t, st_sq.index_rows_fetched, u64(2)) // only 2 matched rows out of 120
	}

	// B. Exhaustive differential parity across SQL join kinds (INNER, LEFT, RIGHT, FULL, SEMI, ANTI,
	//    duplicates, 42==42.0, NULL/absent/NaN, temporal UTC offsets + temporal-vs-plain, 3-table chain).
	sql_cases := [?]struct { label, sql: string }{
		{"sql inner dups+null+absent", `SELECT e.eid, i.iid FROM events e JOIN items i ON e.user_id = i.k ORDER BY e.eid, i.iid`},
		{"sql left dups+null+absent",  `SELECT e.eid, i.iid FROM events e LEFT JOIN items i ON e.user_id = i.k ORDER BY e.eid, i.iid`},
		{"sql right fallback",         `SELECT e.eid, i.iid FROM events e RIGHT JOIN items i ON e.user_id = i.k ORDER BY i.iid, e.eid`},
		{"sql full fallback",          `SELECT e.eid, i.iid FROM events e FULL OUTER JOIN items i ON e.user_id = i.k ORDER BY e.eid, i.iid`},
		{"sql semi exists",            `SELECT e.eid FROM events e WHERE EXISTS (SELECT 1 FROM items i WHERE i.k = e.user_id) ORDER BY e.eid`},
		{"sql anti not exists",        `SELECT e.eid FROM events e WHERE NOT EXISTS (SELECT 1 FROM items i WHERE i.k = e.user_id) ORDER BY e.eid`},
		{"sql temporal offset+plain",  `SELECT l.id, r.tag FROM ts_left l JOIN ts_right r ON l.at = r.at ORDER BY l.id, r.tag`},
		{"sql nan skipped",            `SELECT l.id, r.tag FROM ts_left l JOIN ts_right r ON l.v = r.v ORDER BY l.id, r.tag`},
		{"sql 3-table chained join",   `SELECT e.eid, u.name, p.label FROM events e JOIN users u ON e.user_id = u.id JOIN profiles p ON u.id = p.id ORDER BY e.eid`},
		{"sql quoted path ref",        `SELECT e.eid, u.name FROM 'data/events.json' e JOIN 'data/users.csv' u ON e.user_id = u.id ORDER BY e.eid`},
	}
	for c in sql_cases {
		g_idx := run_sql_collect(t, &s, c.sql, false, nil, null_missing = true)
		g_raw := run_sql_collect(t, &s, c.sql, true, nil, null_missing = true)
		expect_lines_equal(t, c.label, g_idx[:], g_raw[:])
		destroy_lines(&g_idx)
		destroy_lines(&g_raw)
	}

	// C. Exhaustive differential parity across sq join kinds (join, left_join, semi_join, anti_join,
	//    duplicates, null/absent distinction, NaN, JSON Pointer index /meta/owner, temporal offsets, path-with-slashes).
	sq_cases := [?]struct { label, sq: string }{
		{"sq inner dups+null+absent", `for e in sources.events { join i in sources.items on e.user_id == i.k; order by e.eid, i.iid; yield { eid: e.eid, iid: i.iid } }`},
		{"sq left dups+null+absent",  `for e in sources.events { left_join i in sources.items on e.user_id == i.k; order by e.eid, i.iid ?? ""; yield { eid: e.eid, iid: i.iid ?? null } }`},
		{"sq semi join",              `for e in sources.events { semi_join i in sources.items on e.user_id == i.k; order by e.eid; yield e.eid }`},
		{"sq anti join",              `for e in sources.events { anti_join i in sources.items on e.user_id == i.k; order by e.eid; yield e.eid }`},
		{"sq json pointer index",     `for o in ["ops", "sec", "none"] { join i in sources.items on o == i.meta.owner; order by o, i.iid; yield { o, iid: i.iid } }`},
		{"sq temporal offset",        `for l in sources.ts_left { join r in sources.ts_right on l.at == r.at; order by l.id, r.tag; yield { id: l.id, tag: r.tag } }`},
		{"sq nan matched",            `for l in sources.ts_left { join r in sources.ts_right on l.v == r.v; order by l.id, r.tag; yield { id: l.id, tag: r.tag } }`},
		{"sq path bracket lookup",    `for e in sources["data/events.json"] { join u in sources["data/users.csv"] on e.user_id == u.id; order by e.eid; yield { eid: e.eid, name: u.name } }`},
		{"sq 3-table chained join",   `for e in sources.events { join u in sources.users on e.user_id == u.id; join p in sources.profiles on u.id == p.id; order by e.eid; yield { eid: e.eid, name: u.name, label: p.label } }`},
	}
	for c in sq_cases {
		g_idx := run_sq_collect(t, &s, c.sq, false)
		g_raw := run_sq_collect(t, &s, c.sq, true)
		expect_lines_equal(t, c.label, g_idx[:], g_raw[:])
		destroy_lines(&g_idx)
		destroy_lines(&g_raw)
	}

	// Verify sq JSON Pointer index with optional path (`?.`) accelerates schemaless JSON joins (does NOT load `items` full).
	{
		st_ptr: stury.Store_Query_Stats
		ptr_rows := run_sq_collect(t, &s, `for o in ["sec"] { join i in sources.items on o == i?.meta?.owner; yield i.iid }`, false, &st_ptr)
		defer destroy_lines(&ptr_rows)
		testing.expect_value(t, len(ptr_rows), 1)
		testing.expect_value(t, ptr_rows[0], `"c"`)
		testing.expect(t, st_ptr.index_probes >= 1)
		testing.expect_value(t, st_ptr.tables_loaded_full, u64(0))
		testing.expect_value(t, st_ptr.index_rows_fetched, u64(1))
	}

	// Verify SQL quoted identifier (`"id"`) accelerates schemaless NDJSON joins, and mixed-case schemaless
	// JSON (`[{"id":1},{"ID":2}]` and `[{"id":99,"ID":1}]`) matches unindexed SQL identically.
	{
		_, em1 := stury.store_put(&s, "edge/mixed1.json", transmute([]u8)string(`[{"id":1,"v":"low"},{"ID":2,"v":"up"}]`), {alias = "mixed1"})
		testing.expect_value(t, em1.kind, stury.Store_Error_Kind.None)
		_, em2 := stury.store_put(&s, "edge/mixed2.json", transmute([]u8)string(`[{"id":99,"ID":1,"v":"both"}]`), {alias = "mixed2"})
		testing.expect_value(t, em2.kind, stury.Store_Error_Kind.None)
		_, em_ix1 := stury.store_index_add(&s, "idx_mixed1_id", "mixed1", "id")
		testing.expect_value(t, em_ix1.kind, stury.Store_Error_Kind.None)
		_, em_ix2 := stury.store_index_add(&s, "idx_mixed2_id", "mixed2", "id")
		testing.expect_value(t, em_ix2.kind, stury.Store_Error_Kind.None)
		_, em_l := stury.store_put(&s, "edge/probes.json", transmute([]u8)string(`[{"k":1},{"k":2},{"k":99}]`), {alias = "probes"})
		testing.expect_value(t, em_l.kind, stury.Store_Error_Kind.None)

		for mc in ([?]struct { label, sql: string }{
			{"mixed1 unquoted", `SELECT p.k, m.v FROM probes p JOIN mixed1 m ON p.k = m.id ORDER BY p.k`},
			{"mixed1 quoted",   `SELECT p.k, m.v FROM probes p JOIN mixed1 m ON p.k = m."id" ORDER BY p.k`},
			{"mixed2 unquoted", `SELECT p.k, m.v FROM probes p JOIN mixed2 m ON p.k = m.id ORDER BY p.k`},
			{"mixed2 upper",    `SELECT p.k, m.v FROM probes p JOIN mixed2 m ON p.k = m.ID ORDER BY p.k`},
			{"ndjson quoted",   `SELECT e.eid, p.label FROM events e JOIN profiles p ON e.user_id = p."id" ORDER BY e.eid`},
		}) {
			gi := run_sql_collect(t, &s, mc.sql, false, nil, null_missing = true)
			gu := run_sql_collect(t, &s, mc.sql, true, nil, null_missing = true)
			expect_lines_equal(t, mc.label, gi[:], gu[:])
			destroy_lines(&gi)
			destroy_lines(&gu)
		}

		// Verify quoted `"id"` on framed NDJSON still uses persistent index without loading full build table!
		st_qnd: stury.Store_Query_Stats
		qnd_rows := run_sql_collect(t, &s, `SELECT e.eid, p.label FROM events e JOIN profiles p ON e.user_id = p."id" ORDER BY e.eid`, false, &st_qnd, null_missing = true)
		defer destroy_lines(&qnd_rows)
		testing.expect_value(t, len(qnd_rows), 2)
		testing.expect(t, st_qnd.index_probes >= 1)
		testing.expect_value(t, st_qnd.tables_loaded_full, u64(1))
		testing.expect_value(t, st_qnd.index_rows_fetched, u64(2))
	}

	// Verify chained sq lazy store joins probing borrowed `.Node` keys across clause 1 have zero UAF/leaks
	// and match unindexed sq bit-for-bit.
	{
		sq_node_q := `for e in sources.events { join p in sources.profiles on e?.user_id == p?.id; join u in sources.users on p.id == u.id; yield { eid: e.eid, label: p.label, name: u.name } }`
		st_ch: stury.Store_Query_Stats
		gi := run_sq_collect(t, &s, sq_node_q, false, &st_ch)
		gu := run_sq_collect(t, &s, sq_node_q, true)
		expect_lines_equal(t, "sq chained lazy Node probe keys", gi[:], gu[:])
		testing.expect(t, st_ch.index_probes >= 2, "expected indexed probes across chained sq joins")
		destroy_lines(&gi)
		destroy_lines(&gu)
	}

	// Verify SQL LIMIT 1 short-circuits lazily without scanning all left rows / materializing build table.
	{
		st_lim: stury.Store_Query_Stats
		lim_idx := run_sql_collect(t, &s, `SELECT e.eid, u.name FROM events e JOIN users u ON e.user_id = u.id LIMIT 1`, false, &st_lim, null_missing = true)
		defer destroy_lines(&lim_idx)
		lim_raw := run_sql_collect(t, &s, `SELECT e.eid, u.name FROM events e JOIN users u ON e.user_id = u.id LIMIT 1`, true, nil, null_missing = true)
		defer destroy_lines(&lim_raw)
		expect_lines_equal(t, "sql limit 1", lim_idx[:], lim_raw[:])
		testing.expect_value(t, len(lim_idx), 1)
		testing.expect_value(t, st_lim.tables_loaded_full, u64(1))
		testing.expect_value(t, st_lim.index_rows_fetched, u64(1))
	}

	// Verify sq heterogeneous array strict `.Member` raises the same error indexed vs unindexed.
	{
		_, eh := stury.store_put(&s, "edge/hetero.json", transmute([]u8)string(`[42, {"k":1}]`), {alias = "hetero"})
		testing.expect_value(t, eh.kind, stury.Store_Error_Kind.None)
		_, eh_ix := stury.store_index_add(&s, "idx_hetero_k", "hetero", "k")
		testing.expect_value(t, eh_ix.kind, stury.Store_Error_Kind.None)
		herr_i := stury.store_query_sq(&s, `for x in [1] { join h in sources.hetero on x == h.k; yield h }`, nil, nil, {disable_indexes = false}, context.allocator)
		defer stury.store_error_destroy(&herr_i)
		herr_u := stury.store_query_sq(&s, `for x in [1] { join h in sources.hetero on x == h.k; yield h }`, nil, nil, {disable_indexes = true}, context.allocator)
		defer stury.store_error_destroy(&herr_u)
		testing.expect(t, herr_i.kind != .None && herr_u.kind != .None, "strict member access on heterogeneous array must fail identically")
	}

	// Clean up extra edge files before bare `sources` count check.
	testing.expect_value(t, stury.store_rm(&s, "edge/mixed1.json").kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_rm(&s, "edge/mixed2.json").kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_rm(&s, "edge/probes.json").kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_rm(&s, "edge/hetero.json").kind, stury.Store_Error_Kind.None)

	// D. Virtual `_files` table is built lazily ONLY when referenced.
	{
		st_vf: stury.Store_Query_Stats
		vf_rows := run_sql_collect(t, &s, `SELECT path, alias FROM _files WHERE alias = 'users'`, false, &st_vf)
		defer destroy_lines(&vf_rows)
		testing.expect_value(t, len(vf_rows), 1)
		testing.expect(t, strings.contains(vf_rows[0], `"data/users.csv"`))
		testing.expect_value(t, st_vf.virtual_files_built, u64(1))
		testing.expect_value(t, st_vf.tables_loaded_full, u64(0))
	}

	// E. sq bare `sources` dynamic access loads catalog on demand (exposing both path and alias keys).
	{
		bare_rows := run_sq_collect(t, &s, `count(keys(sources))`, false)
		defer destroy_lines(&bare_rows)
		testing.expect_value(t, len(bare_rows), 1)
		if len(bare_rows) == 1 {
			testing.expect_value(t, bare_rows[0], "16")
		}
	}

	// F. jq mode: --file single target AND -g glob streaming with `input_filename`.
	{
		jctx := Collect_Ctx{alloc = context.allocator}
		jctx.lines.allocator = context.allocator
		defer collect_destroy(&jctx)
		jerr := stury.store_query_jq(&s, `{file: input_filename, n: length}`, collect_emit, &jctx, {
			globs = []string{"data/*.json"},
		}, context.allocator)
		testing.expect_value(t, jerr.kind, stury.Store_Error_Kind.None)
		testing.expect_value(t, len(jctx.lines), 2)
		testing.expect(t, strings.contains(jctx.lines[0], `"data/events.json"`))
		testing.expect(t, strings.contains(jctx.lines[1], `"data/items.json"`))
	}
}

@(test)
store_indexed_join_parity_edge_cases_and_jq_halt_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mem_io: stury.Mem_Store_IO
	vt := stury.mem_store_io_init(&mem_io, context.allocator)
	defer stury.mem_store_io_destroy(&mem_io)

	s, ierr := stury.store_init(vt, context.allocator)
	testing.expect_value(t, ierr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s)

	// 1. `_FILES.csv` must NOT hijack virtual `_files` table in SQL indexed joins!
	_, e1 := stury.store_put(&s, "_FILES.csv", transmute([]u8)string("alias,extra\nusers,wrong\n"), {alias = "files_csv"})
	testing.expect_value(t, e1.kind, stury.Store_Error_Kind.None)
	_, e2 := stury.store_put(&s, "data/users.csv", transmute([]u8)string("id,name\n1,ada\n2,bob\n"), {infer = true})
	testing.expect_value(t, e2.kind, stury.Store_Error_Kind.None)
	_, e3 := stury.store_put(&s, "data/events.json", transmute([]u8)string(`[{"eid":10,"user_id":1,"alias":"users"}]`))
	testing.expect_value(t, e3.kind, stury.Store_Error_Kind.None)
	_, ix1 := stury.store_index_add(&s, "idx_fcsv_alias", "files_csv", "alias")
	testing.expect_value(t, ix1.kind, stury.Store_Error_Kind.None)

	q_vf := `SELECT e.eid, f.path FROM events e JOIN _files f ON e.alias = f.alias`
	vf_i := run_sql_collect(t, &s, q_vf, false, nil, null_missing = true)
	vf_u := run_sql_collect(t, &s, q_vf, true, nil, null_missing = true)
	expect_lines_equal(t, "virtual _files vs _FILES.csv", vf_i[:], vf_u[:])
	testing.expect_value(t, len(vf_i), 1)
	testing.expect(t, strings.contains(vf_i[0], `"data/users.csv"`))
	destroy_lines(&vf_i); destroy_lines(&vf_u)

	// 2. Non-tabular JSON array with column `"value"` must match unindexed SQL identically (not falsely accelerated).
	_, ev := stury.store_put(&s, "vals.json", transmute([]u8)string(`[1, 2]`))
	testing.expect_value(t, ev.kind, stury.Store_Error_Kind.None)
	_, ixv := stury.store_index_add(&s, "idx_vals_v", "vals", "value")
	testing.expect_value(t, ixv.kind, stury.Store_Error_Kind.None)
	q_val := `SELECT e.eid, v.value FROM events e JOIN vals v ON e.user_id = v.value`
	vi := run_sql_collect(t, &s, q_val, false, nil, null_missing = true)
	vu := run_sql_collect(t, &s, q_val, true, nil, null_missing = true)
	expect_lines_equal(t, "non-tabular value column", vi[:], vu[:])
	destroy_lines(&vi); destroy_lines(&vu)

	// 3. Strict SQL (!permissive) with missing column in composite ON fails identically indexed vs unindexed.
	_, ixu := stury.store_index_add(&s, "idx_users_id", "users", "id")
	testing.expect_value(t, ixu.kind, stury.Store_Error_Kind.None)
	q_strict := `SELECT e.eid FROM events e JOIN users u ON e.user_id = u.id AND e.eid = u.missing_col`
	se_i := stury.store_query_sql(&s, q_strict, nil, nil, {disable_indexes = false, null_missing_columns = false}, context.allocator)
	se_u := stury.store_query_sql(&s, q_strict, nil, nil, {disable_indexes = true, null_missing_columns = false}, context.allocator)
	defer stury.store_error_destroy(&se_i)
	defer stury.store_error_destroy(&se_u)
	testing.expect(t, se_i.kind != .None && se_u.kind != .None, "strict SQL missing composite-ON column must error both indexed and unindexed")

	// 4. Earlier equi-key NULL skips later error-prone equi-key identically indexed vs unindexed.
	_, el2 := stury.store_put(&s, "null_left.json", transmute([]u8)string(`[{"a":null,"b":0,"id":1}]`))
	testing.expect_value(t, el2.kind, stury.Store_Error_Kind.None)
	q_ek := `SELECT l.id FROM null_left l JOIN users u ON l.a = u.name AND (1 / l.b) = u.id`
	ek_i := run_sql_collect(t, &s, q_ek, false, nil, null_missing = true)
	ek_u := run_sql_collect(t, &s, q_ek, true, nil, null_missing = true)
	expect_lines_equal(t, "earlier equi-key NULL short-circuits later error", ek_i[:], ek_u[:])
	destroy_lines(&ek_i); destroy_lines(&ek_u)

	// 5. `sq` nested path containing array-index token (`arr?['0']?.id` vs RFC 6901 `/arr/0/id`) and empty indexed table match unindexed.
	_, earr := stury.store_put(&s, "nested_arr.json", transmute([]u8)string(`[{"arr":[{"id":1}],"tag":"arr"},{"arr":{"0":{"id":1}},"tag":"obj"}]`))
	testing.expect_value(t, earr.kind, stury.Store_Error_Kind.None)
	_, ix_arr := stury.store_index_add(&s, "idx_narr", "nested_arr", "/arr/0/id")
	testing.expect_value(t, ix_arr.kind, stury.Store_Error_Kind.None)
	sq_arr_q := `for x in [1] { join n in sources.nested_arr on x == n?.arr?['0']?.id; yield n.tag }`
	sqa_i := run_sq_collect(t, &s, sq_arr_q, false)
	sqa_u := run_sq_collect(t, &s, sq_arr_q, true)
	expect_lines_equal(t, "sq nested array index path", sqa_i[:], sqa_u[:])
	testing.expect_value(t, len(sqa_i), 1)
	if len(sqa_i) == 1 { testing.expect_value(t, sqa_i[0], `"obj"`) }
	destroy_lines(&sqa_i); destroy_lines(&sqa_u)

	_, eemp := stury.store_put(&s, "empty_tbl.json", transmute([]u8)string(`[]`))
	testing.expect_value(t, eemp.kind, stury.Store_Error_Kind.None)
	_, ix_emp := stury.store_index_add(&s, "idx_emp", "empty_tbl", "id")
	testing.expect_value(t, ix_emp.kind, stury.Store_Error_Kind.None)
	sq_emp_q := `for x in [1] { join m in sources.empty_tbl on x == m?.id; yield m?.name }`
	sqe_i := run_sq_collect(t, &s, sq_emp_q, false)
	sqe_u := run_sq_collect(t, &s, sq_emp_q, true)
	expect_lines_equal(t, "sq empty indexed table", sqe_i[:], sqe_u[:])
	destroy_lines(&sqe_i); destroy_lines(&sqe_u)

	// 6. Bare `sources`: exact path takes precedence over another file's alias after `store_mv`.
	_, emv1 := stury.store_put(&s, "dir/foo.json", transmute([]u8)string(`{"who":"alias_foo"}`), {alias = "bar"})
	testing.expect_value(t, emv1.kind, stury.Store_Error_Kind.None)
	_, emv2 := stury.store_put(&s, "tmp_bar", transmute([]u8)string(`{"who":"exact_bar"}`), {spec = json.Spec.Json, alias = "tmp_bar_alias"})
	testing.expect_value(t, emv2.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_mv(&s, "tmp_bar", "bar").kind, stury.Store_Error_Kind.None)
	bare_who := run_sq_collect(t, &s, `sources["bar"].who`, false)
	defer destroy_lines(&bare_who)
	testing.expect_value(t, len(bare_who), 1)
	if len(bare_who) == 1 {
		testing.expect_value(t, bare_who[0], `"exact_bar"`)
	}

	// 7. `store_query_jq` returns `.Query_Error` on `halt_error(1)` and enforces cumulative `budget.steps`.
	hctx := Collect_Ctx{alloc = context.allocator}
	hctx.lines.allocator = context.allocator
	defer collect_destroy(&hctx)
	herr := stury.store_query_jq(&s, `halt_error(1)`, collect_emit, &hctx, {file_ref = "data/events.json"}, context.allocator)
	defer stury.store_error_destroy(&herr)
	testing.expect_value(t, herr.kind, stury.Store_Error_Kind.Query_Error)

	bctx := Collect_Ctx{alloc = context.allocator}
	bctx.lines.allocator = context.allocator
	defer collect_destroy(&bctx)
	berr := stury.store_query_jq(&s, `[range(1000)] | length`, collect_emit, &bctx, {
		file_ref = "data/events.json",
		budget   = {steps = 5},
	}, context.allocator)
	defer stury.store_error_destroy(&berr)
	testing.expect_value(t, berr.kind, stury.Store_Error_Kind.Query_Error)

	// 8. `sq` indexed join over tabular `.bstury` with `Facts` falls back cleanly and preserves `@comment`/`@formula`/`facts()`.
	{
		csv_src := "id,val\n1,10\n2,20\n// row comment\n=SUM(A1:A2)\n"
		// Build a 2-row tabular doc from the first 3 lines and attach `.Comment` + `.Formula` facts from the full buffer.
		cdoc, cerr := dsv.build(transmute([]u8)string("id,val\n1,10\n2,20\n"), .Csv, {format = tape.Dsv_Options{infer = true}})
		testing.expect_value(t, cerr, nil)
		defer tape.destroy_document(&cdoc)

		r0, p0 := tape.element(tape.Reader{doc = &cdoc}, tape.ROOT, 0)
		r1, p1 := tape.element(tape.Reader{doc = &cdoc}, tape.ROOT, 1)
		v0, pv0 := tape.member(tape.Reader{doc = &cdoc}, r0, "val")
		v1, pv1 := tape.member(tape.Reader{doc = &cdoc}, r1, "val")
		testing.expect(t, p0 == .Found && p1 == .Found && pv0 == .Found && pv1 == .Found)

		// Append fact text onto a combined buffer so `cdoc.src` holds both CSV and fact text spans.
		full_buf := make([]u8, len(csv_src))
		defer delete(full_buf)
		copy(full_buf, csv_src)
		orig_src := cdoc.src
		orig_facts := cdoc.facts
		orig_present := cdoc.present
		c_off := u64(strings.index(csv_src, "// row comment"))
		f_off := u64(strings.index(csv_src, "=SUM(A1:A2)"))
		facts := [2]tape.Fact{
			{lo = c_off, n = u32(len("// row comment")), node = v0, kind = .Comment},
			{lo = f_off, n = u32(len("=SUM(A1:A2)")), node = v1, kind = .Formula},
		}
		cdoc.src = full_buf
		cdoc.facts = facts[:]
		cdoc.present = {.Comment, .Formula}
		tblob, tserr := engine.bstury_save_document(&cdoc, {compression = .Zstd}, context.allocator)
		cdoc.src = orig_src
		cdoc.facts = orig_facts
		cdoc.present = orig_present
		testing.expect(t, tserr.kind == .None)
		defer delete(tblob)

		_, ep_tf := stury.store_put(&s, "tab_facts.bstury", tblob, {alias = "tab_facts"})
		testing.expect_value(t, ep_tf.kind, stury.Store_Error_Kind.None)
		_, ix_tf := stury.store_index_add(&s, "idx_tab_facts_id", "tab_facts", "id")
		testing.expect_value(t, ix_tf.kind, stury.Store_Error_Kind.None)

		sq_fq := `for k in [1, 2] { join u in sources.tab_facts on k == u.id; yield { id: u.id, c: u.val.@comment ?? "", f: u.val.@formula ?? "" } }`
		st_fq: stury.Store_Query_Stats
		fq_i := run_sq_collect(t, &s, sq_fq, false, &st_fq)
		fq_u := run_sq_collect(t, &s, sq_fq, true)
		expect_lines_equal(t, "sq indexed join tabular facts preservation", fq_i[:], fq_u[:])
		testing.expect(t, st_fq.index_probes >= 1)
		testing.expect_value(t, len(fq_i), 2)
		if len(fq_i) == 2 {
			testing.expect(t, strings.contains(fq_i[0], "row comment"), fq_i[0])
			testing.expect(t, strings.contains(fq_i[1], "=SUM(A1:A2)"), fq_i[1])
		}
		destroy_lines(&fq_i); destroy_lines(&fq_u)
	}

	// 9. `sq` single-segment numeric-string path `u?["0"]` vs `/0` hash index matches unindexed `sq`.
	{
		_, ep_num := stury.store_put(&s, "num_key_arr.json", transmute([]u8)string(`[[10], {"0": 20}]`), {alias = "num_key_arr"})
		testing.expect_value(t, ep_num.kind, stury.Store_Error_Kind.None)
		_, ix_num := stury.store_index_add(&s, "idx_num_zero", "num_key_arr", "/0")
		testing.expect_value(t, ix_num.kind, stury.Store_Error_Kind.None)

		sq_num_q := `for k in [10, 20] { join u in sources.num_key_arr on k == u?["0"]; yield u }`
		ni := run_sq_collect(t, &s, sq_num_q, false)
		nu := run_sq_collect(t, &s, sq_num_q, true)
		expect_lines_equal(t, "sq single-segment numeric-string path vs /0 index", ni[:], nu[:])
		testing.expect_value(t, len(ni), 1)
		if len(ni) == 1 {
			testing.expect_value(t, ni[0], `{"0":20}`)
		}
		destroy_lines(&ni); destroy_lines(&nu)
	}

	// 10. SQL lazy store-indexed join evaluates trailing composite-ON left keys on 0-row probe (division by zero parity + NULL short-circuit).
	{
		_, ep_tr := stury.store_put(&s, "trail_left.json", transmute([]u8)string(`[{"k1":999,"z":0,"n":null}]`), {alias = "trail_left"})
		testing.expect_value(t, ep_tr.kind, stury.Store_Error_Kind.None)

		q_div0 := `SELECT l.k1 FROM trail_left l JOIN users u ON l.k1 = u.id AND (1 / l.z) = u.name LIMIT 10`
		de_i := stury.store_query_sql(&s, q_div0, nil, nil, {disable_indexes = false, null_missing_columns = true}, context.allocator)
		de_u := stury.store_query_sql(&s, q_div0, nil, nil, {disable_indexes = true, null_missing_columns = true}, context.allocator)
		defer stury.store_error_destroy(&de_i)
		defer stury.store_error_destroy(&de_u)
		testing.expect(t, de_i.kind != .None && de_u.kind != .None, "trailing composite-ON left div-by-zero must fail identically on 0-row probe")

		q_tnull := `SELECT l.k1 FROM trail_left l JOIN users u ON l.k1 = u.id AND l.n = u.name LIMIT 10`
		st_tn: stury.Store_Query_Stats
		tn_i := run_sql_collect(t, &s, q_tnull, false, &st_tn, null_missing = true)
		tn_u := run_sql_collect(t, &s, q_tnull, true, nil, null_missing = true)
		expect_lines_equal(t, "trailing composite-ON NULL short-circuit", tn_i[:], tn_u[:])
		testing.expect_value(t, len(tn_i), 0)
		testing.expect_value(t, st_tn.index_probes, u64(0))
		destroy_lines(&tn_i); destroy_lines(&tn_u)
	}

	// 11. `store_edit` on non-raw multi-doc native `.bstury` preserves inner `origin_format_id`.
	{
		d1, e_d1 := json.build(transmute([]u8)string(`{"v":1}`), .Json)
		d2, e_d2 := json.build(transmute([]u8)string(`{"v":2}`), .Json)
		testing.expect(t, e_d1 == nil && e_d2 == nil)
		defer tape.destroy_document(&d1)
		defer tape.destroy_document(&d2)
		docs := [2]tape.Document{d1, d2}
		mblob, mserr := engine.bstury_save_documents(docs[:], {
			compression      = .Zstd,
			origin_format_id = tape.FORMAT_ID_JSON,
			origin_framing   = .Lines,
		}, context.allocator)
		testing.expect(t, mserr.kind == .None)
		defer delete(mblob)

		_, ep_mb := stury.store_put(&s, "multi_origin.bstury", mblob, {keep_raw = .Never})
		testing.expect_value(t, ep_mb.kind, stury.Store_Error_Kind.None)
		ee_mb := stury.store_edit(&s, "multi_origin.bstury", `.v = .v + 10`)
		testing.expect_value(t, ee_mb.kind, stury.Store_Error_Kind.None)

		got_mb, eg_mb := stury.store_get(&s, "multi_origin.bstury", {}, context.allocator)
		testing.expect_value(t, eg_mb.kind, stury.Store_Error_Kind.None)
		defer delete(got_mb)
		pinfo, perr := engine.bstury_peek(got_mb)
		testing.expect(t, perr.kind == .None)
		testing.expect_value(t, pinfo.origin_format_id, tape.FORMAT_ID_JSON)
		testing.expect_value(t, pinfo.doc_count, u32(2))
	}
}
