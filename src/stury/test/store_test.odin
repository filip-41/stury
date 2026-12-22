package stury_tests

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/bstury"
import "stury:formats/json"
import "stury:formats/parquet"
import "stury:formats/sheet"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"
import "stury:testkit"

@(test)
store_crud_lifecycle_and_compaction :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mem_io: stury.Mem_Store_IO
	vt := stury.mem_store_io_init(&mem_io, context.allocator)
	defer stury.mem_store_io_destroy(&mem_io)

	s, ierr := stury.store_init(vt, context.allocator)
	testing.expect_value(t, ierr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s)

	// Re-init fails with Already_Exists.
	_, ierr2 := stury.store_init(vt, context.allocator)
	testing.expect_value(t, ierr2.kind, stury.Store_Error_Kind.Already_Exists)

	// Put JSONC + YAML + CSV.
	jsonc_src := "// auth config\n{\n  \"host\": \"localhost\",\n  \"port\": 8080\n}\n"
	tags := [?]string{"prod", "core"}
	fid1, perr1 := stury.store_put(&s, "services/auth.jsonc", transmute([]u8)jsonc_src, {tags = tags[:]})
	testing.expect_value(t, perr1.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, fid1, u32(1))

	csv_src := "id,name,score\n1,ada,95\n2,bob,70\n"
	_, perr2 := stury.store_put(&s, "data/users.csv", transmute([]u8)csv_src, {infer = true})
	testing.expect_value(t, perr2.kind, stury.Store_Error_Kind.None)

	// Verbatim get returns raw JSONC byte-identically by alias.
	got_raw, gerr1 := stury.store_get(&s, "auth", nil, context.allocator)
	testing.expect_value(t, gerr1.kind, stury.Store_Error_Kind.None)
	defer delete(got_raw)
	testing.expect_value(t, string(got_raw), jsonc_src)

	// Cross-format get (--to json) converts from .bstury.
	got_json, gerr2 := stury.store_get(&s, "auth", json.Spec.Json, context.allocator)
	testing.expect_value(t, gerr2.kind, stury.Store_Error_Kind.None)
	defer delete(got_json)
	testing.expect(t, strings.contains(string(got_json), `"port": 8080`))

	// List with prefix & glob filtering (manifest only).
	ls_all, lerr1 := stury.store_ls(&s, {}, context.allocator)
	testing.expect_value(t, lerr1.kind, stury.Store_Error_Kind.None)
	defer stury.store_destroy_entries(ls_all)
	testing.expect_value(t, len(ls_all), 2)
	testing.expect_value(t, ls_all[0].path, "data/users.csv")
	testing.expect_value(t, ls_all[0].record_mode, query.Store_Record_Mode.Tabular_Rows)
	testing.expect_value(t, ls_all[0].row_count, u64(2))
	testing.expect_value(t, len(ls_all[0].columns), 3)

	ls_pref, lerr2 := stury.store_ls(&s, {prefix = "services/"}, context.allocator)
	testing.expect_value(t, lerr2.kind, stury.Store_Error_Kind.None)
	defer stury.store_destroy_entries(ls_pref)
	testing.expect_value(t, len(ls_pref), 1)
	testing.expect_value(t, ls_pref[0].alias, "auth")

	// Move preserves origin_format even when new extension differs.
	mverr := stury.store_mv(&s, "auth", "services/auth_renamed.cfg", "auth2")
	testing.expect_value(t, mverr.kind, stury.Store_Error_Kind.None)
	fst, sterr := stury.store_stat(&s, "auth2", context.allocator)
	testing.expect_value(t, sterr.kind, stury.Store_Error_Kind.None)
	defer stury.store_stat_destroy(&fst)
	testing.expect_value(t, fst.file.origin_format, tape.Format_Id(tape.FORMAT_ID_JSON + 1))

	// Replace file (bumps gen to 2), then rm second file, then compact reclaims old blobs & tmp files.
	_, perr3 := stury.store_put(&s, "services/auth_renamed.cfg", transmute([]u8)jsonc_src, {spec = json.Spec.Jsonc, alias = "auth2"})
	testing.expect_value(t, perr3.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_rm(&s, "users").kind, stury.Store_Error_Kind.None)

	// Plant an orphan .tmp file in root and verify compact deletes it without touching LOCK or manifest.stdb.
	testing.expect_value(t, vt.write_new(vt.ctx, ".stdb-orphan.tmp", transmute([]u8)string("junk")), tape.Store_IO_Error.None)

	cstats, cerr := stury.store_compact(&s)
	testing.expect_value(t, cerr.kind, stury.Store_Error_Kind.None)
	testing.expect(t, cstats.blobs_removed >= 4, "expected old gen + removed file blobs reclaimed")
	testing.expect_value(t, cstats.temps_removed, u64(1))

	lock_st, _ := vt.stat_path(vt.ctx, "LOCK")
	man_st, _ := vt.stat_path(vt.ctx, "manifest.stdb")
	testing.expect(t, lock_st.exists && man_st.exists, "LOCK and manifest.stdb must never be removed by compact")

	// Second handle sees updated manifest via store_open / store_refresh.
	s2, oerr := stury.store_open(vt, context.allocator)
	testing.expect_value(t, oerr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s2)
	testing.expect_value(t, len(s2.manifest.files), 1)
}

@(test)
store_crash_injection_at_every_write_boundary :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mem_io: stury.Mem_Store_IO
	vt := stury.mem_store_io_init(&mem_io, context.allocator)
	defer stury.mem_store_io_destroy(&mem_io)

	s, ierr := stury.store_init(vt, context.allocator)
	testing.expect_value(t, ierr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s)

	v1 := `{"version": 1}`
	_, perr := stury.store_put(&s, "cfg.json", transmute([]u8)v1)
	testing.expect_value(t, perr.kind, stury.Store_Error_Kind.None)
	gen_before := s.manifest.manifest_gen

	// `store_put` performs 4 writes when has_raw:
	//   1: write_atomic blobs/1.2.bstury
	//   2: write_atomic blobs/1.2.raw.zst
	//   3: write_atomic indexes/1.<seg_gen>.idx (trigram delta)
	//   4: write_atomic manifest.stdb
	// Inject a crash at EACH write boundary (1..4) and verify prior generation remains 100% intact!
	v2 := `{"version": 2}`
	for fail_at in 1 ..= 4 {
		stury.mem_store_io_reset_faults(&mem_io)
		mem_io.fail_after_writes = fail_at

		_, cerr := stury.store_put(&s, "cfg.json", transmute([]u8)v2)
		testing.expect(t, cerr.kind == .IO_Error, "injected crash must fail put")
		testing.expect(t, mem_io.fault_fired)

		stury.mem_store_io_reset_faults(&mem_io)

		// Freshly opened store must still read v1 cleanly at gen_before!
		s_check, oerr := stury.store_open(vt, context.allocator)
		testing.expect_value(t, oerr.kind, stury.Store_Error_Kind.None)
		testing.expect_value(t, s_check.manifest.manifest_gen, gen_before)
		got, gerr := stury.store_get(&s_check, "cfg.json", nil, context.allocator)
		testing.expect_value(t, gerr.kind, stury.Store_Error_Kind.None)
		testing.expect_value(t, string(got), v1)
		delete(got)
		stury.store_close(&s_check)
	}

	// Direct retry WITHOUT calling store_compact first must succeed (no crash-recovery wedge!).
	_, ok_err := stury.store_put(&s, "cfg.json", transmute([]u8)v2)
	testing.expect_value(t, ok_err.kind, stury.Store_Error_Kind.None)
	got2, gerr2 := stury.store_get(&s, "cfg.json", nil, context.allocator)
	testing.expect_value(t, gerr2.kind, stury.Store_Error_Kind.None)
	defer delete(got2)
	testing.expect_value(t, string(got2), v2)
}

@(test)
store_edit_raw_surgical_and_bstury_fallback_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mem_io: stury.Mem_Store_IO
	vt := stury.mem_store_io_init(&mem_io, context.allocator)
	defer stury.mem_store_io_destroy(&mem_io)

	s, ierr := stury.store_init(vt, context.allocator)
	testing.expect_value(t, ierr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s)

	// 1. JSONC raw surgical edit (jq + sq) preserves comments verbatim!
	jsonc := "// keep me\n{\n  \"port\": 8080,\n  \"name\": \"auth\"\n}\n"
	_, e1 := stury.store_put(&s, "app.jsonc", transmute([]u8)jsonc)
	testing.expect_value(t, e1.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_edit(&s, "app.jsonc", `.port = 9090`).kind, stury.Store_Error_Kind.None)
	sq_err := stury.store_edit(&s, "app.jsonc", `update { set input.name = "gateway" }`, {is_sq = true})
	defer stury.store_error_destroy(&sq_err)
	testing.expect_value(t, sq_err.kind, stury.Store_Error_Kind.None)
	got_jsonc, _ := stury.store_get(&s, "app.jsonc", nil, context.allocator)
	defer delete(got_jsonc)
	testing.expect(t, strings.contains(string(got_jsonc), "// keep me"))
	testing.expect(t, strings.contains(string(got_jsonc), `"port": 9090`))
	testing.expect(t, strings.contains(string(got_jsonc), `"name": "gateway"`))

	// 2. YAML raw surgical edit preserves comments.
	yaml_s := "# service config\nport: 8080\nenv: dev\n"
	_, e2 := stury.store_put(&s, "svc.yaml", transmute([]u8)yaml_s)
	testing.expect_value(t, e2.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_edit(&s, "svc.yaml", `.env = "prod"`).kind, stury.Store_Error_Kind.None)
	got_yaml, _ := stury.store_get(&s, "svc.yaml", nil, context.allocator)
	defer delete(got_yaml)
	testing.expect(t, strings.contains(string(got_yaml), "# service config"))
	testing.expect(t, strings.contains(string(got_yaml), "env: prod"))

	// 3. TOML raw surgical edit preserves comments.
	toml_s := "# server\n[server]\nport = 8080\n"
	_, e3 := stury.store_put(&s, "srv.toml", transmute([]u8)toml_s)
	testing.expect_value(t, e3.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_edit(&s, "srv.toml", `.server.port = 9443`).kind, stury.Store_Error_Kind.None)
	got_toml, _ := stury.store_get(&s, "srv.toml", nil, context.allocator)
	defer delete(got_toml)
	testing.expect(t, strings.contains(string(got_toml), "# server"))
	testing.expect(t, strings.contains(string(got_toml), "port = 9443"))

	// 4. XML raw edit + no-raw .bstury fallback edit preserve namespaces.
	xml_s := `<ns:cfg xmlns:ns="urn:test"><ns:v>1</ns:v></ns:cfg>`
	_, e4 := stury.store_put(&s, "cfg.xml", transmute([]u8)xml_s, {keep_raw = .Never})
	testing.expect_value(t, e4.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_edit(&s, "cfg.xml", `.["ns:cfg"]["ns:v"] = "2"`).kind, stury.Store_Error_Kind.None)
	got_xml, _ := stury.store_get(&s, "cfg.xml", nil, context.allocator)
	defer delete(got_xml)
	testing.expect(t, strings.contains(string(got_xml), `xmlns:ns="urn:test"`))
	testing.expect(t, strings.contains(string(got_xml), `<ns:v>2</ns:v>`))

	// 5. .properties & Lua raw surgical edits.
	props_s := "! app props\napp.port = 8080\n"
	_, e5 := stury.store_put(&s, "app.properties", transmute([]u8)props_s)
	testing.expect_value(t, e5.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_edit(&s, "app.properties", `.["app.port"] = "9000"`).kind, stury.Store_Error_Kind.None)
	got_props, _ := stury.store_get(&s, "app.properties", nil, context.allocator)
	defer delete(got_props)
	testing.expect(t, strings.contains(string(got_props), "! app props"))
	testing.expect(t, strings.contains(string(got_props), "9000"))

	lua_s := "-- lua cfg\nreturn {\n  port = 8080,\n}\n"
	_, e6 := stury.store_put(&s, "cfg.lua", transmute([]u8)lua_s)
	testing.expect_value(t, e6.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_edit(&s, "cfg.lua", `.port = 7777`).kind, stury.Store_Error_Kind.None)
	got_lua, _ := stury.store_get(&s, "cfg.lua", nil, context.allocator)
	defer delete(got_lua)
	testing.expect(t, strings.contains(string(got_lua), "-- lua cfg"))
	testing.expect(t, strings.contains(string(got_lua), "7777"))

	// 6. CSV with keep_raw=.Never (.bstury fallback edit).
	csv_s := "id,name\n1,ada\n2,bob\n"
	_, e7 := stury.store_put(&s, "people.csv", transmute([]u8)csv_s, {keep_raw = .Never, infer = true})
	testing.expect_value(t, e7.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_edit(&s, "people.csv", `.[0].name = "grace"`).kind, stury.Store_Error_Kind.None)
	got_csv, _ := stury.store_get(&s, "people.csv", json.Spec.Json, context.allocator)
	defer delete(got_csv)
	testing.expect(t, strings.contains(string(got_csv), `"grace"`))

	// 7. XLSX (embedded archive surgical sheet.commit via .bstury).
	sdoc, sberr := json.build(transmute([]u8)string(`[{"item":"bolt","qty":10}]`), .Json, {}, context.allocator)
	testing.expect(t, sberr == nil)
	defer tape.destroy_document(&sdoc)
	xlsx_b, _, xwerr := sheet.write(&sdoc, .Xlsx, {}, context.allocator)
	testing.expect(t, xwerr == nil)
	defer delete(xlsx_b)
	_, e8 := stury.store_put(&s, "inv.xlsx", xlsx_b)
	testing.expect_value(t, e8.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_edit(&s, "inv.xlsx", `.[0].qty = 42`).kind, stury.Store_Error_Kind.None)
	got_xlsx, gxerr := stury.store_get(&s, "inv.xlsx", nil, context.allocator)
	testing.expect_value(t, gxerr.kind, stury.Store_Error_Kind.None)
	defer delete(got_xlsx)
	testing.expect(t, len(got_xlsx) > 4 && got_xlsx[0] == 'P' && got_xlsx[1] == 'K')
	got_xlsx_json, _ := stury.store_get(&s, "inv.xlsx", json.Spec.Json, context.allocator)
	defer delete(got_xlsx_json)
	testing.expect(t, strings.contains(string(got_xlsx_json), `42`))

	// 8. Parquet (binary, no raw sidecar, .bstury edit preserving origin_format == Parquet & Tabular_Rows!).
	pq_b, _, pqwerr := parquet.write(&sdoc, .Parquet, {}, allocator = context.allocator)
	testing.expect(t, pqwerr == nil)
	defer delete(pq_b)
	_, e9 := stury.store_put(&s, "inv.parquet", pq_b)
	testing.expect_value(t, e9.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_edit(&s, "inv.parquet", `.[0].qty = 99`).kind, stury.Store_Error_Kind.None)
	pq_st, _ := stury.store_stat(&s, "inv.parquet", context.allocator)
	defer stury.store_stat_destroy(&pq_st)
	testing.expect_value(t, pq_st.file.origin_format, tape.Format_Id(tape.FORMAT_ID_PARQUET))
	testing.expect_value(t, pq_st.file.record_mode, query.Store_Record_Mode.Tabular_Rows)
	got_pq_json, _ := stury.store_get(&s, "inv.parquet", json.Spec.Json, context.allocator)
	defer delete(got_pq_json)
	testing.expect(t, strings.contains(string(got_pq_json), `99`))

	// 9. Small (<48 B) multi-doc NDJSON with --no-keep-raw (verifies own_src no-UAF!).
	ndjson_s := "{\"id\":1,\"ok\":false}\n{\"id\":2,\"ok\":false}\n"
	_, e10 := stury.store_put(&s, "events.ndjson", transmute([]u8)ndjson_s, {keep_raw = .Never})
	testing.expect_value(t, e10.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_edit(&s, "events.ndjson", `.ok = true`).kind, stury.Store_Error_Kind.None)
	got_nd, gnderr := stury.store_get(&s, "events.ndjson", engine.spec_of_id(.Json), context.allocator)
	testing.expect_value(t, gnderr.kind, stury.Store_Error_Kind.None)
	defer delete(got_nd)
	testing.expect_value(t, strings.count(string(got_nd), `"ok":true`), 2)
}

@(test)
store_regressions_compressed_suffix_high_ratio_and_index_rm :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mem_io: stury.Mem_Store_IO
	vt := stury.mem_store_io_init(&mem_io, context.allocator)
	defer stury.mem_store_io_destroy(&mem_io)

	s, ierr := stury.store_init(vt, context.allocator)
	testing.expect_value(t, ierr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s)

	// 1. Compressed-suffix stored file (`data/events.json.gz`): put -> edit -> get succeeds!
	gz_plain := `{"status":"old"}`
	gz_bytes, gz_err := engine.compress_bytes(.Gzip, transmute([]u8)gz_plain, {}, context.allocator)
	testing.expect_value(t, gz_err, engine.Compress_Error.None)
	defer delete(gz_bytes)
	_, pgz := stury.store_put(&s, "data/events.json.gz", gz_bytes)
	testing.expect_value(t, pgz.kind, stury.Store_Error_Kind.None)
	egz := stury.store_edit(&s, "events", `.status = "new"`)
	defer stury.store_error_destroy(&egz)
	testing.expect_value(t, egz.kind, stury.Store_Error_Kind.None)
	ggz, ggz_err := stury.store_get(&s, "events", nil, context.allocator)
	testing.expect_value(t, ggz_err.kind, stury.Store_Error_Kind.None)
	defer delete(ggz)
	testing.expect(t, strings.contains(string(ggz), `"new"`))

	// 2. Highly compressible (>100x) 200 KiB text file: put -> get -> edit must NOT trip ratio cap!
	big_sb := strings.builder_make(0, 210_000, context.allocator)
	defer strings.builder_destroy(&big_sb)
	strings.write_string(&big_sb, `{"pad":"`)
	for _ in 0 ..< 200_000 { strings.write_byte(&big_sb, 'a') }
	strings.write_string(&big_sb, `","v":1}`)
	big_json := strings.to_string(big_sb)
	_, pbig := stury.store_put(&s, "big.json", transmute([]u8)big_json)
	testing.expect_value(t, pbig.kind, stury.Store_Error_Kind.None)
	gbig, gbig_err := stury.store_get(&s, "big.json", nil, context.allocator)
	testing.expect_value(t, gbig_err.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, len(gbig), len(big_json))
	delete(gbig)
	ebig := stury.store_edit(&s, "big.json", `.v = 2`)
	defer stury.store_error_destroy(&ebig)
	testing.expect_value(t, ebig.kind, stury.Store_Error_Kind.None)

	// 3. Invalid UTF-8 alias / tag rejected up front.
	bad_utf8_bytes := [2]u8{0xFF, 0xFE}
	bad_utf8 := string(bad_utf8_bytes[:])
	_, ba_err := stury.store_put(&s, "bad_a.json", transmute([]u8)string(`{}`), {alias = bad_utf8})
	testing.expect_value(t, ba_err.kind, stury.Store_Error_Kind.Invalid_Option)
	bad_tags := [?]string{bad_utf8}
	_, bt_err := stury.store_put(&s, "bad_t.json", transmute([]u8)string(`{}`), {tags = bad_tags[:]})
	testing.expect_value(t, bt_err.kind, stury.Store_Error_Kind.Invalid_Option)

	// 4. Non-raw CSV edit stays Tabular_Rows.
	csv_s := "id,name\n1,ada\n2,bob\n"
	_, pcsv := stury.store_put(&s, "tbl.csv", transmute([]u8)csv_s, {keep_raw = .Never, infer = true})
	testing.expect_value(t, pcsv.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_edit(&s, "tbl.csv", `.[0].name = "grace"`).kind, stury.Store_Error_Kind.None)
	cst, _ := stury.store_stat(&s, "tbl.csv", context.allocator)
	defer stury.store_stat_destroy(&cst)
	testing.expect_value(t, cst.file.record_mode, query.Store_Record_Mode.Tabular_Rows)

	// 5. store_rm prunes file-scoped indexes and appends tombstones to store-wide trigram index.
	fid_t, _ := stury.store_put(&s, "idx_target.json", transmute([]u8)string(`{"k":1}`))
	file_idx_id := s.manifest.next_idx_id
	append(&s.manifest.indexes, query.Store_Index_Entry{
		idx_id    = file_idx_id,
		kind      = .Hash,
		name      = strings.clone("file_idx"),
		file_id   = fid_t,
		path_expr = strings.clone(".k"),
	})
	s.manifest.next_idx_id = file_idx_id + 1
	s.manifest.manifest_gen += 1
	enc, _ := query.encode_manifest(&s.manifest, context.allocator)
	testing.expect_value(t, vt.write_atomic(vt.ctx, "manifest.stdb", enc), tape.Store_IO_Error.None)
	delete(enc)

	testing.expect_value(t, stury.store_rm(&s, "idx_target.json").kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, len(s.manifest.indexes), 1)
	testing.expect_value(t, s.manifest.indexes[0].kind, query.Store_Index_Kind.Trigram)
	last_ds := s.manifest.indexes[0].delta_segs[len(s.manifest.indexes[0].delta_segs) - 1]
	testing.expect_value(t, last_ds.file_id, fid_t)
	testing.expect_value(t, last_ds.tombstone, true)

	// 6. Putting a path equal to an existing entry's auto-alias never bricks manifest reopen.
	_, pa1 := stury.store_put(&s, "users.json", transmute([]u8)string(`{"v":1}`))
	testing.expect_value(t, pa1.kind, stury.Store_Error_Kind.None)
	_, pa2 := stury.store_put(&s, "users", transmute([]u8)string(`{"v":2}`), {spec = json.Spec.Json})
	testing.expect_value(t, pa2.kind, stury.Store_Error_Kind.None)

	s2, roerr := stury.store_open(vt, context.allocator)
	testing.expect_value(t, roerr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s2)
	g_exact, ge1 := stury.store_get(&s2, "users", {}, context.allocator)
	testing.expect_value(t, ge1.kind, stury.Store_Error_Kind.None)
	defer delete(g_exact)
	testing.expect_value(t, string(g_exact), `{"v":2}`)
	g_json, ge2 := stury.store_get(&s2, "users.json", {}, context.allocator)
	testing.expect_value(t, ge2.kind, stury.Store_Error_Kind.None)
	defer delete(g_json)
	testing.expect_value(t, string(g_json), `{"v":1}`)
}

@(test)
store_framed_zstd_raw_boundaries_bstury_origin_and_sync_export :: proc(t: ^testing.T) {
	testkit.deadline(t)

	mem_io: stury.Mem_Store_IO
	vt := stury.mem_store_io_init(&mem_io, context.allocator)
	defer stury.mem_store_io_destroy(&mem_io)

	s, ierr := stury.store_init(vt, context.allocator)
	testing.expect_value(t, ierr.kind, stury.Store_Error_Kind.None)
	defer stury.store_close(&s)

	// 1. Large small-doc NDJSON stream (200 lines) uses monolithic Zstd rather than 200 tiny per-doc Zstd frames.
	sb := strings.builder_make(0, 12_000, context.allocator)
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 200 {
		fmt.sbprintf(&sb, "{{\"id\":%d,\"msg\":\"repeated_payload_text\"}}\n", i)
	}
	nd_bytes := transmute([]u8)strings.to_string(sb)
	_, pnd := stury.store_put(&s, "logs.ndjson", nd_bytes, {keep_raw = .Never})
	testing.expect_value(t, pnd.kind, stury.Store_Error_Kind.None)
	st_nd, _ := stury.store_stat(&s, "logs.ndjson", context.allocator)
	defer stury.store_stat_destroy(&st_nd)
	testing.expectf(t, st_nd.file.bstury_size < u64(len(nd_bytes)) / 2,
		"expected monolithic Zstd compression on 200-line NDJSON: blob=%d plain=%d", st_nd.file.bstury_size, len(nd_bytes))

	// 2. Raw-sidecar multi-doc edit preserves concatenated JSON token separation & YAML doc newline + dups/infer options.
	_, pcj := stury.store_put(&s, "concat.json", transmute([]u8)string("1 2"), {keep_raw = .Always})
	testing.expect_value(t, pcj.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, stury.store_edit(&s, "concat.json", `. + 10`).kind, stury.Store_Error_Kind.None)
	gcj, gcj_err := stury.store_get(&s, "concat.json", nil, context.allocator)
	testing.expect_value(t, gcj_err.kind, stury.Store_Error_Kind.None)
	defer delete(gcj)
	testing.expect(t, strings.contains(string(gcj), "11") && strings.contains(string(gcj), "12") && string(gcj) != "1112", string(gcj))

	_, py := stury.store_put(&s, "multi.yaml", transmute([]u8)string("a: 1\n---\na: 2\n"), {keep_raw = .Never})
	testing.expect_value(t, py.kind, stury.Store_Error_Kind.None)
	gy, gy_err := stury.store_get(&s, "multi.yaml", yaml.Spec.Yaml_1_2, context.allocator)
	testing.expect_value(t, gy_err.kind, stury.Store_Error_Kind.None)
	defer delete(gy)
	testing.expect(t, !strings.contains(string(gy), "---\n---\n"), string(gy))

	// `!has_raw` RFC 7464 `.jsonseq` emits 0x1E before each record.
	seq_in := "\x1e{\"a\":1}\n\x1e{\"a\":2}\n"
	_, pseq := stury.store_put(&s, "stream.jsonseq", transmute([]u8)seq_in, {keep_raw = .Never})
	testing.expect_value(t, pseq.kind, stury.Store_Error_Kind.None)
	gseq, gseq_err := stury.store_get(&s, "stream.jsonseq", nil, context.allocator)
	testing.expect_value(t, gseq_err.kind, stury.Store_Error_Kind.None)
	defer delete(gseq)
	testing.expect_value(t, strings.count(string(gseq), "\x1e"), 2)

	// 3. Native `.bstury` ingest preserves origin_format == FORMAT_ID_BSTURY.
	jdoc, jberr := json.build(transmute([]u8)string(`{"snap":1}`), .Json, {}, context.allocator)
	testing.expect(t, jberr == nil)
	defer tape.destroy_document(&jdoc)
	bblob, bserr := bstury.save_document(&jdoc, {origin_format_id = tape.FORMAT_ID_JSON}, context.allocator)
	testing.expect_value(t, bserr.kind, bstury.Error_Kind.None)
	defer delete(bblob)
	_, pbst := stury.store_put(&s, "snap.bstury", bblob)
	testing.expect_value(t, pbst.kind, stury.Store_Error_Kind.None)
	st_bst, _ := stury.store_stat(&s, "snap.bstury", context.allocator)
	defer stury.store_stat_destroy(&st_bst)
	testing.expect_value(t, st_bst.file.origin_format, tape.Format_Id(tape.FORMAT_ID_BSTURY))
	gbst, gbst_err := stury.store_get(&s, "snap.bstury", nil, context.allocator)
	testing.expect_value(t, gbst_err.kind, stury.Store_Error_Kind.None)
	defer delete(gbst)
	testing.expect(t, len(gbst) >= 8 && string(gbst[:6]) == "BSTURY", "native .bstury get must emit binary .bstury")

	// 4. `.msgpack` ingest succeeds cleanly with `origin_compression == .None`.
	mp_bytes := [3]u8{0x92, 0x01, 0x02}
	_, pmp := stury.store_put(&s, "vals.msgpack", mp_bytes[:])
	testing.expect_value(t, pmp.kind, stury.Store_Error_Kind.None)
	st_mp, _ := stury.store_stat(&s, "vals.msgpack", context.allocator)
	defer stury.store_stat_destroy(&st_mp)
	testing.expect_value(t, st_mp.file.origin_compression, u8(engine.Compression_Kind.None))

	// 5. `store_sync` applies `globs` to incoming entries (not only `--delete`).
	inc := [2]stury.Store_Sync_Entry{
		{logical_path = "inc/a.json", source_path = "inc/a.json", mtime_ns = 1, size = 7, data = transmute([]u8)string(`{"k":1}`)},
		{logical_path = "inc/b.yaml", source_path = "inc/b.yaml", mtime_ns = 1, size = 5, data = transmute([]u8)string("k: 2\n")},
	}
	sy_globs := [1]string{"*.json"}
	sy_st, sy_err := stury.store_sync(&s, inc[:], {globs = sy_globs[:]})
	testing.expect_value(t, sy_err.kind, stury.Store_Error_Kind.None)
	testing.expect_value(t, sy_st.added, u64(1))
	_, no_yaml := stury.store_stat(&s, "inc/b.yaml", context.allocator)
	testing.expect_value(t, no_yaml.kind, stury.Store_Error_Kind.Not_Found)

	// 6. `store_export` pre-flight rejects read-only compression (`.Bzip2`) BEFORE writing any file!
	{
		bz_io: stury.Mem_Store_IO
		bz_vt := stury.mem_store_io_init(&bz_io, context.allocator)
		defer stury.mem_store_io_destroy(&bz_io)
		sbz, _ := stury.store_init(bz_vt, context.allocator)
		defer stury.store_close(&sbz)
		_, _ = stury.store_put(&sbz, "a.json", transmute([]u8)string(`{"a":1}`), {keep_raw = .Never})
		_, _ = stury.store_put(&sbz, "b.json", transmute([]u8)string(`{"b":2}`), {keep_raw = .Never})
		sbz.manifest.files[1].origin_compression = u8(engine.Compression_Kind.Bzip2)

		exp_cnt := 0
		exp_sink :: proc(ctx: rawptr, rel: string, data: []u8) -> tape.Store_IO_Error {
			(^int)(ctx)^ += 1
			return .None
		}
		_, exp_err := stury.store_export(&sbz, {write_ctx = &exp_cnt, write_file = exp_sink})
		defer stury.store_error_destroy(&exp_err)
		testing.expect_value(t, exp_err.kind, stury.Store_Error_Kind.Write_Error)
		testing.expect_value(t, exp_cnt, 0)
	}

	// 7. `store_init` succeeds when `stat_path` returns `.Not_Found` for missing `manifest.stdb`.
	{
		NF_Ctx :: struct {
			inner: tape.Store_IO,
		}
		nf_ctx := NF_Ctx{inner = vt}
		nf_io: stury.Mem_Store_IO
		nf_base := stury.mem_store_io_init(&nf_io, context.allocator)
		defer stury.mem_store_io_destroy(&nf_io)
		nf_ctx.inner = nf_base
		nf_vt := nf_base
		nf_vt.ctx = &nf_ctx
		nf_vt.stat_path = proc(ctx: rawptr, rel: string) -> (tape.Store_Stat, tape.Store_IO_Error) {
			c := (^NF_Ctx)(ctx)
			st, err := c.inner.stat_path(c.inner.ctx, rel)
			if err == .None && !st.exists {
				return {}, .Not_Found
			}
			return st, err
		}
		nf_vt.read_file = proc(ctx: rawptr, rel: string, alloc: runtime.Allocator) -> ([]u8, tape.Store_IO_Error) {
			c := (^NF_Ctx)(ctx); return c.inner.read_file(c.inner.ctx, rel, alloc)
		}
		nf_vt.write_new = proc(ctx: rawptr, rel: string, data: []u8) -> tape.Store_IO_Error {
			c := (^NF_Ctx)(ctx); return c.inner.write_new(c.inner.ctx, rel, data)
		}
		nf_vt.write_atomic = proc(ctx: rawptr, rel: string, data: []u8) -> tape.Store_IO_Error {
			c := (^NF_Ctx)(ctx); return c.inner.write_atomic(c.inner.ctx, rel, data)
		}
		nf_vt.remove = proc(ctx: rawptr, rel: string) -> tape.Store_IO_Error {
			c := (^NF_Ctx)(ctx); return c.inner.remove(c.inner.ctx, rel)
		}
		nf_vt.mkdir_all = proc(ctx: rawptr, rel: string) -> tape.Store_IO_Error {
			c := (^NF_Ctx)(ctx); return c.inner.mkdir_all(c.inner.ctx, rel)
		}
		nf_vt.list_dir = proc(ctx: rawptr, rel: string, alloc: runtime.Allocator) -> ([]tape.Store_Dir_Entry, tape.Store_IO_Error) {
			c := (^NF_Ctx)(ctx); return c.inner.list_dir(c.inner.ctx, rel, alloc)
		}
		nf_vt.lock_shared = proc(ctx: rawptr) -> (tape.Store_Lock_Token, tape.Store_IO_Error) {
			c := (^NF_Ctx)(ctx); return c.inner.lock_shared(c.inner.ctx)
		}
		nf_vt.lock_exclusive = proc(ctx: rawptr) -> (tape.Store_Lock_Token, tape.Store_IO_Error) {
			c := (^NF_Ctx)(ctx); return c.inner.lock_exclusive(c.inner.ctx)
		}
		nf_vt.unlock = proc(ctx: rawptr, tok: tape.Store_Lock_Token) -> tape.Store_IO_Error {
			c := (^NF_Ctx)(ctx); return c.inner.unlock(c.inner.ctx, tok)
		}
		snf, snf_err := stury.store_init(nf_vt, context.allocator)
		testing.expect_value(t, snf_err.kind, stury.Store_Error_Kind.None)
		if snf_err.kind == .None { stury.store_close(&snf) }
	}
}
