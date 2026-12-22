package stury_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/parquet"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"
import "stury:testkit"

@(test)
store_search_multiformat_typos_scopes_globs_and_short_cjk :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mem_io: stury.Mem_Store_IO
	vt := stury.mem_store_io_init(&mem_io, context.allocator)
	defer stury.mem_store_io_destroy(&mem_io)

	s, ierr := stury.store_init(vt, context.allocator)
	testing.expect_value(t, ierr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s)

	// 1. JSON with long log message (> 120 B) containing "timeout".
	json_src := `{"service":"gateway","detail":"2026-12-22T02:00:00Z [WARN] shard=eu-west-1 request_id=abc-9999 connection timeout after 30s on upstream auth-service"}`
	_, e1 := stury.store_put(&s, "logs/gateway.json", transmute([]u8)json_src)
	testing.expect_value(t, e1.kind, stury.Store_Error_Kind.None)

	// 2. YAML with key named "timeout_ms" and CJK city value.
	yaml_src := "service: auth\ntimeout_ms: \"5000\"\nlocation: \"東京タワー\"\n"
	_, e2 := stury.store_put(&s, "services/auth.yaml", transmute([]u8)yaml_src)
	testing.expect_value(t, e2.kind, stury.Store_Error_Kind.None)

	// 3. CSV tabular rows.
	csv_src := "id,region,note\n1,us-east,healthy\n2,ap-east,東京オフィス\n3,eu-west,upstream timeout detected\n"
	_, e3 := stury.store_put(&s, "data/nodes.csv", transmute([]u8)csv_src, {infer = true})
	testing.expect_value(t, e3.kind, stury.Store_Error_Kind.None)

	// 4. Parquet tabular rows.
	pdoc, pberr := engine.build(transmute([]u8)string(`[{"sku":"A1","desc":"titanium bolt"},{"sku":"B2","desc":"copper washer"}]`), engine.spec_of_id(.Json), {}, context.allocator)
	testing.expect(t, pberr == nil)
	defer tape.destroy_document(&pdoc)
	pq_bytes, _, pqerr := parquet.write(&pdoc, .Parquet, {}, allocator = context.allocator)
	testing.expect(t, pqerr == nil)
	defer delete(pq_bytes)
	_, e4 := stury.store_put(&s, "data/parts.parquet", pq_bytes)
	testing.expect_value(t, e4.kind, stury.Store_Error_Kind.None)

	// 5. NDJSON framed docs.
	ndjson_src := "{\"event\":\"boot\",\"msg\":\"ready\"}\n{\"event\":\"alert\",\"msg\":\"quasar_spike alert\"}\n"
	_, e5 := stury.store_put(&s, "events/stream.ndjson", transmute([]u8)ndjson_src)
	testing.expect_value(t, e5.kind, stury.Store_Error_Kind.None)

	// 6. Java .properties.
	props_src := "! app properties\nhttp.keepalive = enabled\napp.motto = fast-structured-store\n"
	_, e6 := stury.store_put(&s, "conf/app.properties", transmute([]u8)props_src)
	testing.expect_value(t, e6.kind, stury.Store_Error_Kind.None)

	// 7. Lua config.
	lua_src := "return { worker = \"scheduler\", mode = \"parallel-pipeline\" }\n"
	_, e7 := stury.store_put(&s, "conf/runtime.lua", transmute([]u8)lua_src)
	testing.expect_value(t, e7.kind, stury.Store_Error_Kind.None)

	// Empty / whitespace query returns empty cleanly and opens 0 blobs.
	st_empty: stury.Store_Search_Stats
	h_empty, err_empty := stury.store_search(&s, "   \t\n ", {stats = &st_empty}, context.allocator)
	testing.expect_value(t, err_empty.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, len(h_empty), 0)
	testing.expect_value(t, st_empty.blobs_opened, u64(0))

	// Typo query "timout" matches long log in logs/gateway.json, key in services/auth.yaml, and row 2 in data/nodes.csv
	// WITHOUT opening unrelated Parquet/NDJSON/properties/Lua blobs!
	st_typo: stury.Store_Search_Stats
	h_typo, err_typo := stury.store_search(&s, "timout", {stats = &st_typo}, context.allocator)
	testing.expect_value(t, err_typo.kind, stury.Store_Error_Kind.None)
	defer stury.store_destroy_search_hits(h_typo)
	testing.expect(t, st_typo.used_trigram)
	testing.expectf(t, st_typo.blobs_opened == 3, "expected exactly 3 matching blobs opened (skipping 4 non-matching files), got %d", st_typo.blobs_opened)
	testing.expect(t, len(h_typo) >= 3)

	found_log := false
	found_yaml_key := false
	found_csv_row := false
	for h in h_typo {
		if h.path == "logs/gateway.json" && h.field_path == "/detail" && h.matched_kind == "value" {
			found_log = true
			testing.expect(t, strings.contains(h.snippet, "timeout"))
		}
		if h.path == "services/auth.yaml" && h.field_path == "/timeout_ms" && h.matched_kind == "key" {
			found_yaml_key = true
		}
		if h.path == "data/nodes.csv" && h.record_ref == 2 && h.field_path == "/note" && h.matched_kind == "value" {
			found_csv_row = true
		}
	}
	testing.expect(t, found_log, "expected typo match inside long JSON log value")
	testing.expect(t, found_yaml_key, "expected typo match on YAML key")
	testing.expect(t, found_csv_row, "expected typo match on CSV row 2")

	// --keys-only vs --values-only filtering BEFORE opening blobs!
	st_keys: stury.Store_Search_Stats
	h_keys, err_keys := stury.store_search(&s, "timeout", {scope = .Keys_Only, stats = &st_keys}, context.allocator)
	testing.expect_value(t, err_keys.kind, stury.Store_Error_Kind.None)
	defer stury.store_destroy_search_hits(h_keys)
	testing.expect_value(t, st_keys.blobs_opened, u64(1))
	testing.expect_value(t, len(h_keys), 1)
	testing.expect_value(t, h_keys[0].path, "services/auth.yaml")
	testing.expect_value(t, h_keys[0].matched_kind, "key")

	st_vals: stury.Store_Search_Stats
	h_vals, err_vals := stury.store_search(&s, "timeout", {scope = .Values_Only, stats = &st_vals}, context.allocator)
	testing.expect_value(t, err_vals.kind, stury.Store_Error_Kind.None)
	defer stury.store_destroy_search_hits(h_vals)
	testing.expect_value(t, st_vals.blobs_opened, u64(2))
	for h in h_vals {
		testing.expect_value(t, h.matched_kind, "value")
	}

	// Verify Parquet, NDJSON, .properties, and Lua all match via trigram index opening only 1 blob each!
	for q_case in ([4]struct{q, want_path: string, want_ref: u32}{
		{"titanium", "data/parts.parquet", 0},
		{"quasar_spike", "events/stream.ndjson", 1},
		{"keepalive", "conf/app.properties", 0},
		{"parallel-pipeline", "conf/runtime.lua", 0},
	}) {
		st_q: stury.Store_Search_Stats
		hq, eq := stury.store_search(&s, q_case.q, {stats = &st_q}, context.allocator)
		testing.expect_value(t, eq.kind, stury.Store_Error_Kind.None)
		testing.expectf(t, st_q.used_trigram && st_q.blobs_opened == 1, "query %q opened %d blobs (want 1)", q_case.q, st_q.blobs_opened)
		testing.expectf(t, len(hq) >= 1 && hq[0].path == q_case.want_path && hq[0].record_ref == q_case.want_ref,
			"query %q hit mismatch: got %v", q_case.q, hq)
		stury.store_destroy_search_hits(hq)
	}

	// -g/--glob restricts search to matching paths only.
	globs := [?]string{"services/*.yaml"}
	st_glob: stury.Store_Search_Stats
	h_glob, err_glob := stury.store_search(&s, "timeout", {globs = globs[:], stats = &st_glob}, context.allocator)
	testing.expect_value(t, err_glob.kind, stury.Store_Error_Kind.None)
	defer stury.store_destroy_search_hits(h_glob)
	testing.expect_value(t, st_glob.blobs_opened, u64(1))
	testing.expect_value(t, len(h_glob), 1)
	testing.expect_value(t, h_glob[0].path, "services/auth.yaml")

	// Short < 3-rune CJK fallback ("東京") finds both YAML and CSV row 1!
	st_cjk: stury.Store_Search_Stats
	h_cjk, err_cjk := stury.store_search(&s, "東京", {stats = &st_cjk}, context.allocator)
	testing.expect_value(t, err_cjk.kind, stury.Store_Error_Kind.None)
	defer stury.store_destroy_search_hits(h_cjk)
	testing.expect(t, !st_cjk.used_trigram)
	testing.expect_value(t, len(h_cjk), 2)
	found_yaml_cjk := false
	found_csv_cjk := false
	for h in h_cjk {
		if h.path == "services/auth.yaml" && h.field_path == "/location" { found_yaml_cjk = true }
		if h.path == "data/nodes.csv" && h.record_ref == 1 && h.field_path == "/note" { found_csv_cjk = true }
	}
	testing.expect(t, found_yaml_cjk && found_csv_cjk)
}

@(test)
store_search_incremental_crud_automerge_compact_and_crash :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mem_io: stury.Mem_Store_IO
	vt := stury.mem_store_io_init(&mem_io, context.allocator)
	defer stury.mem_store_io_destroy(&mem_io)

	s, ierr := stury.store_init(vt, context.allocator)
	testing.expect_value(t, ierr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s)

	// 1. Add 18 files so trigram delta_segs exceeds 16 and triggers automatic merge into a fresh base segment.
	saw_automerge := false
	for i in 1 ..= 18 {
		path := fmt.aprintf("items/item_%02d.json", i)
		body: string
		if i == 7 {
			body = fmt.aprintf(`{{"name":"cobalt_quartz","tag":"inventory"}}`)
		} else {
			body = fmt.aprintf(`{{"name":"marble_%02d","tag":"inventory"}}`, i)
		}
		_, perr := stury.store_put(&s, path, transmute([]u8)body)
		delete(path)
		delete(body)
		testing.expect_value(t, perr.kind, stury.Store_Error_Kind.None)
		if perr.kind != .None {
			stury.store_error_destroy(&perr)
		}
		if len(s.manifest.indexes) > 0 && s.manifest.indexes[0].base_seg_gen > 0 && len(s.manifest.indexes[0].delta_segs) == 0 {
			saw_automerge = true
		}
	}
	testing.expect(t, saw_automerge, "expected trigram auto-merge once delta_segs exceeded 16")

	// Searching for cobalt_quartz opens ONLY 1 of the 18 blobs!
	st1: stury.Store_Search_Stats
	h1, err1 := stury.store_search(&s, "cobalt_quartz", {stats = &st1}, context.allocator)
	testing.expect_value(t, err1.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, st1.blobs_opened, u64(1))
	testing.expect_value(t, len(h1), 1)
	testing.expect_value(t, h1[0].path, "items/item_07.json")
	stury.store_destroy_search_hits(h1)

	// 2. Edit item_07: old value "cobalt_quartz" disappears, new value "nebula_core" appears!
	testing.expect_value(t, stury.store_edit(&s, "items/item_07.json", `.name = "nebula_core"`).kind, stury.Store_Error_Kind.None)

	h_old, _ := stury.store_search(&s, "cobalt_quartz", {}, context.allocator)
	testing.expect_value(t, len(h_old), 0)
	stury.store_destroy_search_hits(h_old)

	h_new, _ := stury.store_search(&s, "nebula_core", {}, context.allocator)
	testing.expect_value(t, len(h_new), 1)
	testing.expect_value(t, h_new[0].path, "items/item_07.json")
	stury.store_destroy_search_hits(h_new)

	// 3. Move item_07 -> renamed path appears in search hit!
	testing.expect_value(t, stury.store_mv(&s, "items/item_07.json", "archive/nebula.json", "nebula").kind, stury.Store_Error_Kind.None)
	h_mv, _ := stury.store_search(&s, "nebula_core", {}, context.allocator)
	testing.expect_value(t, len(h_mv), 1)
	testing.expect_value(t, h_mv[0].path, "archive/nebula.json")
	testing.expect_value(t, h_mv[0].alias, "nebula")
	stury.store_destroy_search_hits(h_mv)

	// 4. Remove archive/nebula.json -> tombstoned and immediately invisible to search!
	testing.expect_value(t, stury.store_rm(&s, "nebula").kind, stury.Store_Error_Kind.None)
	st_rm: stury.Store_Search_Stats
	h_rm, _ := stury.store_search(&s, "nebula_core", {stats = &st_rm}, context.allocator)
	testing.expect_value(t, len(h_rm), 0)
	testing.expect_value(t, st_rm.blobs_opened, u64(0))
	stury.store_destroy_search_hits(h_rm)

	// 5. Sync adds new file and deletes removed file atomically, updating trigram index.
	sync_src := `{"role":"aurora_gateway"}`
	sync_in := [?]stury.Store_Sync_Entry{
		{logical_path = "synced/aurora.json", source_path = "aurora.json", mtime_ns = 10, size = u64(len(sync_src)), data = transmute([]u8)sync_src},
	}
	_, syerr := stury.store_sync(&s, sync_in[:])
	testing.expect_value(t, syerr.kind, stury.Store_Error_Kind.None)
	h_sy, _ := stury.store_search(&s, "aurora_gateway", {}, context.allocator)
	testing.expect_value(t, len(h_sy), 1)
	testing.expect_value(t, h_sy[0].path, "synced/aurora.json")
	stury.store_destroy_search_hits(h_sy)

	// 6. Compact merges remaining trigram deltas and reclaims old segments.
	cstats, cerr := stury.store_compact(&s)
	testing.expect_value(t, cerr.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, cstats.indexes_merged, u64(1))
	testing.expect(t, cstats.indexes_removed >= 1)
	testing.expect_value(t, len(s.manifest.indexes[0].delta_segs), 0)

	// Search still finds aurora_gateway cleanly after compact!
	h_after_cmp, _ := stury.store_search(&s, "aurora_gateway", {}, context.allocator)
	testing.expect_value(t, len(h_after_cmp), 1)
	stury.store_destroy_search_hits(h_after_cmp)

	// 7. Crash injection specifically on trigram delta segment write (`indexes/` prefix):
	//    prior state stays 100% intact and retry succeeds without compact!
	gen_before := s.manifest.manifest_gen
	stury.mem_store_io_reset_faults(&mem_io)
	mem_io.fail_on_op = .Write_Atomic
	mem_io.fail_path_prefix = "indexes/"

	_, crash_err := stury.store_put(&s, "synced/aurora.json", transmute([]u8)string(`{"role":"crashed_value"}`))
	testing.expect_value(t, crash_err.kind, stury.Store_Error_Kind.IO_Error)
	testing.expect(t, mem_io.fault_fired)

	stury.mem_store_io_reset_faults(&mem_io)

	s_reopen, roerr := stury.store_open(vt, context.allocator)
	testing.expect_value(t, roerr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s_reopen)
	testing.expect_value(t, s_reopen.manifest.manifest_gen, gen_before)

	h_intact, _ := stury.store_search(&s_reopen, "aurora_gateway", {}, context.allocator)
	testing.expect_value(t, len(h_intact), 1)
	stury.store_destroy_search_hits(h_intact)

	h_ghost, _ := stury.store_search(&s_reopen, "crashed_value", {}, context.allocator)
	testing.expect_value(t, len(h_ghost), 0)
	stury.store_destroy_search_hits(h_ghost)

	// Retry succeeds directly!
	_, retry_err := stury.store_put(&s, "synced/aurora.json", transmute([]u8)string(`{"role":"recovered_value"}`))
	testing.expect_value(t, retry_err.kind, stury.Store_Error_Kind.None)
	h_rec, _ := stury.store_search(&s, "recovered_value", {}, context.allocator)
	testing.expect_value(t, len(h_rec), 1)
	stury.store_destroy_search_hits(h_rec)
}

@(test)
store_search_legacy_manifest_without_trigram_fallback_and_backfill :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mem_io: stury.Mem_Store_IO
	vt := stury.mem_store_io_init(&mem_io, context.allocator)
	defer stury.mem_store_io_destroy(&mem_io)

	s, ierr := stury.store_init(vt, context.allocator)
	testing.expect_value(t, ierr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s)

	_, p1 := stury.store_put(&s, "alpha.json", transmute([]u8)string(`{"service":"kronos_billing"}`))
	testing.expect_value(t, p1.kind, stury.Store_Error_Kind.None)

	// Simulate an older manifest that had no `_trigram` index entry.
	for &ix in s.manifest.indexes {
		query.destroy_index_entry(&ix, context.allocator)
	}
	clear(&s.manifest.indexes)
	s.manifest.manifest_gen += 1
	enc, _ := query.encode_manifest(&s.manifest, context.allocator)
	testing.expect_value(t, vt.write_atomic(vt.ctx, "manifest.stdb", enc), tape.Store_IO_Error.None)
	delete(enc)

	// Search works via read-only direct fallback even before any new write!
	st_fb: stury.Store_Search_Stats
	h_fb, e_fb := stury.store_search(&s, "kronos_billing", {stats = &st_fb}, context.allocator)
	testing.expect_value(t, e_fb.kind, stury.Store_Error_Kind.None)
	testing.expect(t, !st_fb.used_trigram)
	testing.expect_value(t, len(h_fb), 1)
	stury.store_destroy_search_hits(h_fb)

	// Next put lazily re-creates `_trigram` AND backfills pre-existing `alpha.json`!
	// Before backfill, attempting to claim reserved name "_trigram" on legacy manifest must also fail.
	_, res_leg := stury.store_index_add(&s, stury.STORE_TRIGRAM_INDEX_NAME, "alpha.json", "service")
	testing.expect_value(t, res_leg.kind, stury.Store_Error_Kind.Invalid_Option)

	_, p2 := stury.store_put(&s, "beta.json", transmute([]u8)string(`{"service":"zephyr_cache"}`))
	testing.expect_value(t, p2.kind, stury.Store_Error_Kind.None)

	// Reserved name "_trigram" is rejected on fresh manifests too.
	_, res_fresh := stury.store_index_add(&s, stury.STORE_TRIGRAM_INDEX_NAME, "alpha.json", "service")
	testing.expect_value(t, res_fresh.kind, stury.Store_Error_Kind.Invalid_Option)

	st_bf: stury.Store_Search_Stats
	h_bf, e_bf := stury.store_search(&s, "kronos_billing", {stats = &st_bf}, context.allocator)
	testing.expect_value(t, e_bf.kind, stury.Store_Error_Kind.None)
	testing.expect(t, st_bf.used_trigram)
	testing.expect_value(t, st_bf.blobs_opened, u64(1))
	testing.expect_value(t, len(h_bf), 1)
	testing.expect_value(t, h_bf[0].path, "alpha.json")
	stury.store_destroy_search_hits(h_bf)
}

@(test)
store_search_limit_clamp_short_recall_batch_sync_and_budgets :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mem_io: stury.Mem_Store_IO
	vt := stury.mem_store_io_init(&mem_io, context.allocator)
	defer stury.mem_store_io_destroy(&mem_io)

	s, ierr := stury.store_init(vt, context.allocator)
	testing.expect_value(t, ierr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s)

	// 1. Batched `store_sync` of 25 files writes ONE base trigram segment with zero orphan delta `.idx` files!
	sync_entries := make([]stury.Store_Sync_Entry, 25)
	sync_paths := make([]string, 25)
	sync_bodies := make([]string, 25)
	defer {
		for i in 0 ..< 25 {
			delete(sync_paths[i])
			delete(sync_bodies[i])
		}
		delete(sync_entries)
		delete(sync_paths)
		delete(sync_bodies)
	}
	for i in 0 ..< 25 {
		sync_paths[i] = fmt.aprintf("batch/doc_%02d.json", i)
		switch i {
		case 0:
			sync_bodies[i] = strings.clone(`{"service":"auth","setting":"connection_timeout"}`)
		case 1:
			sync_bodies[i] = strings.clone(`{"status":"timeout"}`)
		case:
			sync_bodies[i] = fmt.aprintf(`{{"label":"record_%02d"}}`, i)
		}
		sync_entries[i] = {
			logical_path = sync_paths[i],
			source_path  = sync_paths[i],
			mtime_ns     = i64(100 + i),
			size         = u64(len(sync_bodies[i])),
			data         = transmute([]u8)sync_bodies[i],
		}
	}
	sy_stats, sy_err := stury.store_sync(&s, sync_entries)
	testing.expect_value(t, sy_err.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, sy_stats.added, u64(25))
	testing.expect_value(t, len(s.manifest.indexes), 1)
	testing.expect(t, s.manifest.indexes[0].base_seg_gen > 0)
	testing.expect_value(t, len(s.manifest.indexes[0].delta_segs), 0)

	idx_dir, lerr := vt.list_dir(vt.ctx, "indexes", context.allocator)
	testing.expect_value(t, lerr, tape.Store_IO_Error.None)
	testing.expectf(t, len(idx_dir) == 1, "expected exactly 1 merged base .idx file from 25-file batch sync, got %d", len(idx_dir))
	tape.destroy_store_dir_entries(idx_dir, context.allocator)

	// 2. Huge `limit = max(int)` clamps safely without signed overflow.
	h_max, err_max := stury.store_search(&s, "record_12", {limit = max(int)}, context.allocator)
	testing.expect_value(t, err_max.kind, stury.Store_Error_Kind.None)
	testing.expect(t, len(h_max) >= 1)
	testing.expect_value(t, h_max[0].path, "batch/doc_12.json")
	stury.store_destroy_search_hits(h_max)

	// 3. Short typo ("auht" -> "auth"), subsequence ("tmo" -> "timeout"), and short-token ("co ti" -> "connection_timeout")
	//    recall via bounded fallback, while longer absent query ("nonexistent_needle") opens 0 blobs!
	for rc in ([3]struct{q, want_path: string}{
		{"auht", "batch/doc_00.json"},
		{"tmo", "batch/doc_01.json"},
		{"co ti", "batch/doc_00.json"},
	}) {
		hr, er := stury.store_search(&s, rc.q, {}, context.allocator)
		testing.expect_value(t, er.kind, stury.Store_Error_Kind.None)
		found_want := false
		for h in hr {
			if h.path == rc.want_path { found_want = true; break }
		}
		testing.expectf(t, found_want, "expected query %q to match %s, got %d hits", rc.q, rc.want_path, len(hr))
		stury.store_destroy_search_hits(hr)
	}

	st_abs: stury.Store_Search_Stats
	h_abs, err_abs := stury.store_search(&s, "nonexistent_needle", {stats = &st_abs}, context.allocator)
	testing.expect_value(t, err_abs.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, len(h_abs), 0)
	testing.expect_value(t, st_abs.blobs_opened, u64(0))

	// 4. Budget enforcement: tight `budget.memory` and `budget.steps` fail cleanly with `.Query_Error`.
	_, err_mem := stury.store_search(&s, "record_12", {budget = {memory = 16}}, context.allocator)
	testing.expect_value(t, err_mem.kind, stury.Store_Error_Kind.Query_Error)

	_, err_steps := stury.store_search(&s, "co ti", {budget = {steps = 2}}, context.allocator)
	testing.expect_value(t, err_steps.kind, stury.Store_Error_Kind.Query_Error)

	// Separator-delimited short token ("a/timeout") uses store_fuzzy_is_sep and recalls cleanly; tight trigram step budget fails cleanly.
	_, p_sep := stury.store_put(&s, "sep/path.json", transmute([]u8)string(`{"endpoint":"v1/timeout/api"}`))
	testing.expect_value(t, p_sep.kind, stury.Store_Error_Kind.None)
	h_sep, err_sep := stury.store_search(&s, "v1/timeout", {}, context.allocator)
	testing.expect_value(t, err_sep.kind, stury.Store_Error_Kind.None)
	testing.expect(t, len(h_sep) >= 1)
	stury.store_destroy_search_hits(h_sep)

	_, err_tsteps := stury.store_search(&s, "record_12", {budget = {steps = 1}}, context.allocator)
	testing.expect_value(t, err_tsteps.kind, stury.Store_Error_Kind.Query_Error)
}
