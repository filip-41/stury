package bstury_test

import "base:intrinsics"
import "core:fmt"
import "core:hash"
import "core:testing"
import "core:strings"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:lib/core/bstury"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"
import testkit "stury:testkit/util"

// Writes a node value as canonical JSON (handles scalars, arrays, objects) for parity comparisons.
@(private = "file")
node_json_str :: proc(doc: ^tape.Document, at: tape.Node_Index, allocator := context.allocator) -> string {
	out, _, err := json.write(doc, .Json, {node = at}, allocator)
	if err != nil {
		return ""
	}
	return string(out)
}

@(private = "file")
assert_scan_matches_build :: proc(
	t: ^testing.T,
	label: string,
	blob: []u8,
	paths: [][]tape.Step,
	grains: []tape.Grain = nil,
	limits: []int = nil,
	facts := false,
	read := tape.Read_Options{},
	opts := tape.Options{},
	expect_pruned := false,
	loc := #caller_location,
) {
	dem, derr := tape.demand_of(paths, grains, limits, facts)
	testing.expect_value(t, derr, nil, loc = loc)
	defer tape.destroy_demand(&dem)

	built, berr := bstury.build(blob, .Bstury, opts)
	testing.expect_value(t, berr, tape.Error(nil), loc = loc)
	defer tape.destroy(&built)

	qdoc, qerr := ops_build.query(tape.Reader{doc = &built}, &dem, opts)
	testing.expect_value(t, qerr, tape.Error(nil), loc = loc)
	defer tape.destroy(&qdoc)

	sdoc, serr := bstury.scan(blob, &dem, .Bstury, read, opts)
	testing.expect_value(t, serr, tape.Error(nil), loc = loc)
	defer tape.destroy(&sdoc)

	testing.expectf(t, sdoc.partial != nil, "%s: expected doc.partial != nil", label, loc = loc)
	if sdoc.partial == nil { return }

	if expect_pruned {
		testing.expectf(t, len(sdoc.nodes) < len(built.nodes), "%s: expected pruned nodes %d < built %d", label, len(sdoc.nodes), len(built.nodes), loc = loc)
	}

	br := tape.Reader{doc = &qdoc}
	sr := tape.Reader{doc = &sdoc}
	for p in 0 ..< len(paths) {
		b_lo := int(qdoc.partial.starts[p])
		b_hi := int(qdoc.partial.starts[p + 1])
		s_lo := int(sdoc.partial.starts[p])
		s_hi := int(sdoc.partial.starts[p + 1])
		testing.expectf(t, (s_hi - s_lo) == (b_hi - b_lo), "%s path %d: answer count got=%d want=%d", label, p, s_hi - s_lo, b_hi - b_lo, loc = loc)
		n := min(s_hi - s_lo, b_hi - b_lo)
		for k in 0 ..< n {
			bn, bp, bok := tape.answer(br, p, k)
			sn, sp, sok := tape.answer(sr, p, k)
			testing.expectf(t, sok && bok, "%s path %d[%d]: answer ok mismatch", label, p, k, loc = loc)
			testing.expectf(t, sp == bp, "%s path %d[%d]: presence got=%v want=%v", label, p, k, sp, bp, loc = loc)
			if sp == .Found && bp == .Found {
				bs := node_json_str(&built, bn)
				ss := node_json_str(&sdoc, sn)
				defer delete(bs)
				defer delete(ss)
				testing.expectf(t, ss == bs, "%s path %d[%d]: value got=%s want=%s", label, p, k, ss, bs, loc = loc)
			}
		}
	}
}

@(test)
scan_tabular_encodings_and_pruning :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a wide typed CSV covering bool, i32, f64, dict string, unique string, nulls, and extra columns.
	sb := strings.builder_make(0, 8192)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "id,flag,score,tag,note,c5,c6,c7,c8,c9,c10,c11\n")
	tags := [3]string{"alpha", "beta", "gamma"}
	for i in 0 ..< 80 {
		if i % 5 == 0 {
			fmt.sbprintf(&sb, "%d,,%.2f,%s,row-%d-é,a,b,c,d,e,f,g\n", i, f64(i) * 1.25, tags[i % 3], i)
		} else {
			fmt.sbprintf(&sb, "%d,%s,%.2f,%s,row-%d-text,a,b,c,d,e,f,g\n", i, "true" if i % 2 == 0 else "false", f64(i) * 1.25, tags[i % 3], i)
		}
	}
	csv_doc, cerr := dsv.build(transmute([]u8)strings.to_string(sb), .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect_value(t, cerr, tape.Error(nil))
	defer tape.destroy(&csv_doc)

	for comp in ([2]bstury.Compression{.None, .Zstd}) {
		blob, serr := bstury.save_document(&csv_doc, {compression = comp})
		testing.expect_value(t, serr.kind, bstury.Error_Kind.None)
		defer delete(blob)

		p_score := []tape.Step{tape.All{}, tape.Name("score")}
		p_multi := [][]tape.Step{
			{tape.All{}, tape.Name("id")},
			{tape.All{}, tape.Name("flag")},
			{tape.All{}, tape.Name("tag")},
			{tape.All{}, tape.Name("note")},
		}
		p_row5 := []tape.Step{tape.Index(5), tape.Name("score")}
		p_neg := []tape.Step{tape.Index(-1), tape.Name("id")}
		p_oob := []tape.Step{tape.Index(9999), tape.Name("id")}
		p_slice := []tape.Step{tape.Slice{lo = 10, hi = 25}, tape.Name("note")}
		p_miss := []tape.Step{tape.All{}, tape.Name("no_such_col")}
		p_mixed_miss := [][]tape.Step{
			{tape.All{}, tape.Name("id")},
			{tape.All{}, tape.Name("no_such_col")},
		}
		// Cost-guard fallback: 8/12 columns => 1+2*8 = 17 >= 13 => falls back to Tabular_Ext.
		p_wide_fallback := [][]tape.Step{
			{tape.All{}, tape.Name("id")},
			{tape.All{}, tape.Name("flag")},
			{tape.All{}, tape.Name("score")},
			{tape.All{}, tape.Name("tag")},
			{tape.All{}, tape.Name("note")},
			{tape.All{}, tape.Name("c5")},
			{tape.All{}, tape.Name("c6")},
			{tape.All{}, tape.Name("c7")},
		}

		assert_scan_matches_build(t, "tab_1col", blob, {p_score}, expect_pruned = true)
		assert_scan_matches_build(t, "tab_multi", blob, p_multi, expect_pruned = true)
		assert_scan_matches_build(t, "tab_row5", blob, {p_row5}, expect_pruned = true)
		assert_scan_matches_build(t, "tab_neg", blob, {p_neg}, expect_pruned = true)
		assert_scan_matches_build(t, "tab_oob", blob, {p_oob}, expect_pruned = true)
		assert_scan_matches_build(t, "tab_slice", blob, {p_slice}, expect_pruned = true)
		assert_scan_matches_build(t, "tab_miss", blob, {p_miss}, expect_pruned = true)
		assert_scan_matches_build(t, "tab_mixed_miss", blob, p_mixed_miss, expect_pruned = true)
		assert_scan_matches_build(t, "tab_wide_fb", blob, p_wide_fallback, expect_pruned = false)
		// `stop_early` on slice.
		assert_scan_matches_build(t, "tab_stop_early", blob, {p_slice}, read = {stop_early = true}, expect_pruned = true)
	}

	// Cover All_Null, Bytes, U64, I64, F32, Mixed tabular columns via a synthetic CBOR array of flat objects.
	raw_cbor := make([dynamic]u8); defer delete(raw_cbor)
	append(&raw_cbor, 0x82) // array(2)
	// Row 0
	append(&raw_cbor, 0xA6)
	append(&raw_cbor, 0x61, 'n', 0xF6)                                              // n: null
	append(&raw_cbor, 0x61, 'b', 0x42, 0xDE, 0xAD)                                  // b: h'DEAD'
	append(&raw_cbor, 0x61, 'u', 0x1B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF) // u: max u64
	append(&raw_cbor, 0x61, 'i', 0x3B, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF) // i: min i64
	append(&raw_cbor, 0x61, 'm', 0x62, 'h', 'i')                                    // m: "hi"
	append(&raw_cbor, 0x61, 'x', 0x01)                                              // x: 1
	// Row 1
	append(&raw_cbor, 0xA6)
	append(&raw_cbor, 0x61, 'n', 0xF6)
	append(&raw_cbor, 0x61, 'b', 0xF6)                                              // b: null
	append(&raw_cbor, 0x61, 'u', 0x07)
	append(&raw_cbor, 0x61, 'i', 0x25)
	append(&raw_cbor, 0x61, 'm', 0x09)                                              // m: 9 (mixed)
	append(&raw_cbor, 0x61, 'x', 0x02)

	cbdoc, cberr := cbor.build(raw_cbor[:], .Cbor)
	testing.expect_value(t, cberr, tape.Error(nil))
	defer tape.destroy(&cbdoc)
	cb_blob, cbs_err := bstury.save_document(&cbdoc)
	testing.expect_value(t, cbs_err.kind, bstury.Error_Kind.None)
	defer delete(cb_blob)

	assert_scan_matches_build(t, "cbor_tab_allnull_bytes_mixed", cb_blob, {
		{tape.All{}, tape.Name("n")},
		{tape.All{}, tape.Name("b")},
		{tape.All{}, tape.Name("u")},
		{tape.All{}, tape.Name("i")},
		{tape.All{}, tape.Name("m")},
	})
}

@(test)
scan_tree_pruning_dups_stop_early_and_fallbacks :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a wide nested JSON tree.
	sb := strings.builder_make(0, 8192)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `{"meta":{"id":42,"name":"svc-é"},"logs":[`)
	for i in 0 ..< 40 {
		if i > 0 { strings.write_byte(&sb, ',') }
		fmt.sbprintf(&sb, `{{"id":%d,"status":%d,"msg":"entry-%d"}}`, i, 200 if i % 4 != 0 else 500, i)
	}
	strings.write_string(&sb, `],"scalar":99,"empty_arr":[],"empty_obj":{}`)
	for i in 0 ..< 80 {
		fmt.sbprintf(&sb, `,"pad_%d":{{"a":%d,"b":"junk-%d"}}`, i, i, i)
	}
	strings.write_byte(&sb, '}')

	jdoc, jerr := json.build(transmute([]u8)strings.to_string(sb))
	testing.expect_value(t, jerr, tape.Error(nil))
	defer tape.destroy(&jdoc)

	for comp in ([2]bstury.Compression{.None, .Zstd}) {
		blob, serr := bstury.save_document(&jdoc, {compression = comp})
		testing.expect_value(t, serr.kind, bstury.Error_Kind.None)
		defer delete(blob)

		assert_scan_matches_build(t, "tree_nested", blob, {
			{tape.Name("meta"), tape.Name("id")},
			{tape.Name("meta"), tape.Name("name")},
		}, expect_pruned = true)

		assert_scan_matches_build(t, "tree_array_idx_slice", blob, {
			{tape.Name("logs"), tape.Index(0), tape.Name("msg")},
			{tape.Name("logs"), tape.Slice{lo = 2, hi = 5}, tape.Name("status")},
			{tape.Name("logs"), tape.Index(999), tape.Name("id")},
		}, expect_pruned = true)

		assert_scan_matches_build(t, "tree_array_all", blob, {
			{tape.Name("logs"), tape.All{}, tape.Name("id")},
		}, expect_pruned = true)

		assert_scan_matches_build(t, "tree_missing_wrongkind_empty", blob, {
			{tape.Name("does_not_exist")},
			{tape.Name("scalar"), tape.Name("child")},
			{tape.Name("empty_arr"), tape.Index(0)},
			{tape.Name("empty_obj"), tape.Name("x")},
		}, expect_pruned = true)

		// Fallbacks: Descend, negative Index, overlapping prefix+child paths.
		assert_scan_matches_build(t, "tree_fb_descend", blob, {
			{tape.Descend{}, tape.Name("status")},
		})
		assert_scan_matches_build(t, "tree_fb_neg", blob, {
			{tape.Name("logs"), tape.Index(-1), tape.Name("id")},
		})
		assert_scan_matches_build(t, "tree_fb_overlap", blob, {
			{tape.Name("meta")},
			{tape.Name("meta"), tape.Name("id")},
		})
	}

	// Duplicate keys under `.First` vs `.Last`.
	dup_src := `{"a":1,"b":2,"a":3}`
	for pol in ([2]tape.Duplicates{.First, .Last}) {
		ddoc, derr := json.build(transmute([]u8)dup_src, .Json, {dups = pol})
		testing.expect_value(t, derr, tape.Error(nil))
		defer tape.destroy(&ddoc)
		dblob, dserr := bstury.save_document(&ddoc)
		testing.expect_value(t, dserr.kind, bstury.Error_Kind.None)
		defer delete(dblob)
		assert_scan_matches_build(t, "tree_dups", dblob, {{tape.Name("a")}})
	}

	// `stop_early = true` under `.First` tolerates corrupt trailing bytes past settled path; `stop_early = false` rejects them!
	early_src := `{"target":"ok","bad":"TRAILING_CORRUPT_STR"}`
	edoc, eerr := json.build(transmute([]u8)early_src, .Json, {dups = .First})
	testing.expect_value(t, eerr, tape.Error(nil))
	defer tape.destroy(&edoc)
	eblob, eserr := bstury.save_document(&edoc)
	testing.expect_value(t, eserr.kind, bstury.Error_Kind.None)
	defer delete(eblob)

	// Verify `stop_early` sets `.Stopped` cleanly on a valid blob.
	dem_early, _ := tape.demand_of({{tape.Name("target")}})
	defer tape.destroy_demand(&dem_early)
	early_doc, early_err := bstury.scan(eblob, &dem_early, .Bstury, {stop_early = true}, {dups = .First})
	testing.expect_value(t, early_err, tape.Error(nil))
	defer tape.destroy(&early_doc)
	testing.expect(t, .Stopped in early_doc.flags)
	sn, sp, sok := tape.answer(tape.Reader{doc = &early_doc}, 0, 0)
	testing.expect(t, sok && sp == .Found)
	got_s := node_json_str(&early_doc, sn)
	defer delete(got_s)
	testing.expect_value(t, got_s, `"ok"`)

	// Tree with facts: `facts = false` validates side stream without retaining facts; `facts = true` falls back.
	jc_doc, jcerr := json.build(transmute([]u8)string("// head\n{\"a\":1,\"b\":2}\n"), .Jsonc)
	testing.expect_value(t, jcerr, tape.Error(nil))
	defer tape.destroy(&jc_doc)
	jc_blob, jc_serr := bstury.save_document(&jc_doc)
	testing.expect_value(t, jc_serr.kind, bstury.Error_Kind.None)
	defer delete(jc_blob)
	assert_scan_matches_build(t, "tree_facts_false", jc_blob, {{tape.Name("a")}}, facts = false, expect_pruned = true)
	assert_scan_matches_build(t, "tree_facts_true", jc_blob, {{tape.Name("a")}}, facts = true)
}

@(test)
scan_records_multidoc_corruption_and_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Multi-doc `records_scan` with `demand != nil`.
	d0, _ := json.build(transmute([]u8)string(`{"id":10,"pad":"aaaa","ok":true}`))
	defer tape.destroy(&d0)
	d1, _ := dsv.build(transmute([]u8)string("id,a,b,c,d,e,f,g\n20,1,2,3,4,5,6,7\n21,1,2,3,4,5,6,7\n"), .Csv, {format = tape.Dsv_Options{infer = true}})
	defer tape.destroy(&d1)
	docs := [2]tape.Document{d0, d1}
	mblob, mserr := bstury.save_documents(docs[:])
	testing.expect_value(t, mserr.kind, bstury.Error_Kind.None)
	defer delete(mblob)

	dem, _ := tape.demand_of({{tape.Name("id")}})
	defer tape.destroy_demand(&dem)

	recs := bstury.records_open(mblob, .Concatenated, .Bstury)
	defer tape.destroy_records(&recs)
	out_r: [4]tape.Record
	out_d: [4]tape.Document
	got := bstury.records_scan(&recs, &dem, out_r[:], out_d[:], {}, context.allocator)
	testing.expect_value(t, recs.err, tape.Error(nil))
	testing.expect_value(t, got, 2)
	testing.expect(t, out_d[0].partial != nil && out_d[1].partial != nil)
	testing.expect(t, len(out_d[0].nodes) < len(d0.nodes))
	// Verify caller calling `tape.destroy_document` on yielded `.Borrowed` docs does not double-free `partial`.
	for i in 0 ..< got {
		tape.destroy_document(&out_d[i])
	}

	// 2. Goal 1: corrupting an UNKEPT column's UTF-8 in `STREAM_TABULAR` must still be refused when `stop_early = false`!
	tcsv := "keep,drop,c2,c3,c4,c5,c6,c7,c8,c9\n1,BADUTF8,x,x,x,x,x,x,x,x\n2,OKTEXT1,x,x,x,x,x,x,x,x\n"
	tdoc, _ := dsv.build(transmute([]u8)tcsv, .Csv, {format = tape.Dsv_Options{infer = true}})
	defer tape.destroy(&tdoc)
	tblob, tserr := bstury.save_document(&tdoc)
	testing.expect_value(t, tserr.kind, bstury.Error_Kind.None)
	defer delete(tblob)

	tmut := make([]u8, len(tblob)); defer delete(tmut); copy(tmut, tblob)
	bad_at := -1
	for i := 64; i + 7 <= len(tmut); i += 1 {
		if string(tmut[i : i + 7]) == "BADUTF8" {
			bad_at = i
			break
		}
	}
	testing.expect(t, bad_at >= 0)
	tmut[bad_at] = 0xFF
	tmut[bad_at + 1] = 0xFE
	doc_off := int(intrinsics.unaligned_load((^u64le)(raw_data(tmut)[64:])))
	doc_len := int(intrinsics.unaligned_load((^u64le)(raw_data(tmut)[72:])))
	new_crc := hash.crc32(tmut[doc_off + 4 : doc_off + doc_len])
	intrinsics.unaligned_store((^u32le)(raw_data(tmut)[doc_off:]), u32le(new_crc))

	dem_keep, _ := tape.demand_of({{tape.All{}, tape.Name("keep")}})
	defer tape.destroy_demand(&dem_keep)
	verr_tab := bstury.validate(tmut, .Bstury)
	testing.expect(t, verr_tab != nil)
	_, serr_tab := bstury.scan(tmut, &dem_keep, .Bstury, {stop_early = false})
	testing.expect(t, serr_tab != nil)

	// 2b. Goal 1: corrupting an UNKEPT subtree string's UTF-8 in `STREAM_TREE` must fail when `stop_early = false`!
	tr_doc, _ := json.build(transmute([]u8)string(`{"keep":"ok","drop":"BADTREE","p1":1,"p2":2,"p3":3,"p4":4,"p5":5}`), .Json, {dups = .First})
	defer tape.destroy(&tr_doc)
	tr_blob, tr_serr := bstury.save_document(&tr_doc)
	testing.expect_value(t, tr_serr.kind, bstury.Error_Kind.None)
	defer delete(tr_blob)
	tr_mut := make([]u8, len(tr_blob)); defer delete(tr_mut); copy(tr_mut, tr_blob)
	tb_at := -1
	for i := 64; i + 7 <= len(tr_mut); i += 1 {
		if string(tr_mut[i : i + 7]) == "BADTREE" {
			tb_at = i
			break
		}
	}
	testing.expect(t, tb_at >= 0)
	tr_mut[tb_at] = 0xFF
	tr_mut[tb_at + 1] = 0xFE
	td_off := int(intrinsics.unaligned_load((^u64le)(raw_data(tr_mut)[64:])))
	td_len := int(intrinsics.unaligned_load((^u64le)(raw_data(tr_mut)[72:])))
	tr_crc := hash.crc32(tr_mut[td_off + 4 : td_off + td_len])
	intrinsics.unaligned_store((^u32le)(raw_data(tr_mut)[td_off:]), u32le(tr_crc))
	dem_tr_keep, _ := tape.demand_of({{tape.Name("keep")}})
	defer tape.destroy_demand(&dem_tr_keep)
	testing.expect(t, bstury.validate(tr_mut, .Bstury) != nil)
	_, serr_tr := bstury.scan(tr_mut, &dem_tr_keep, .Bstury, {stop_early = false})
	testing.expect(t, serr_tr != nil)

	// 2c. Lazy UTF-8 under `stop_early = true` + `dups = .First`:
	// corrupt UTF-8 BEFORE stop point must fail; corrupt UTF-8 ONLY AFTER stop point must succeed with `.Stopped`.
	{
		patch_str_and_crc :: proc(blob: []u8, needle: string) -> []u8 {
			buf := make([]u8, len(blob))
			copy(buf, blob)
			at := -1
			for i := 64; i + len(needle) <= len(buf); i += 1 {
				if string(buf[i : i + len(needle)]) == needle {
					at = i
					break
				}
			}
			if at >= 0 {
				buf[at] = 0xFF
				buf[at + 1] = 0xFE
			}
			d_off := int(intrinsics.unaligned_load((^u64le)(raw_data(buf)[64:])))
			d_len := int(intrinsics.unaligned_load((^u64le)(raw_data(buf)[72:])))
			crc := hash.crc32(buf[d_off + 4 : d_off + d_len])
			intrinsics.unaligned_store((^u32le)(raw_data(buf)[d_off:]), u32le(crc))
			return buf
		}

		lz_src := `{"head":"HEADSTR","keep":"ok","tail":"TAILSTR"}`
		lz_doc, _ := json.build(transmute([]u8)lz_src, .Json, {dups = .First})
		defer tape.destroy(&lz_doc)
		lz_blob, lz_serr := bstury.save_document(&lz_doc)
		testing.expect_value(t, lz_serr.kind, bstury.Error_Kind.None)
		defer delete(lz_blob)

		bad_head := patch_str_and_crc(lz_blob, "HEADSTR")
		defer delete(bad_head)
		_, bad_head_err := bstury.scan(bad_head, &dem_tr_keep, .Bstury, {stop_early = true}, {dups = .First})
		testing.expect(t, bad_head_err != nil)

		bad_tail := patch_str_and_crc(lz_blob, "TAILSTR")
		defer delete(bad_tail)
		ok_tail_doc, ok_tail_err := bstury.scan(bad_tail, &dem_tr_keep, .Bstury, {stop_early = true}, {dups = .First})
		testing.expect_value(t, ok_tail_err, tape.Error(nil))
		defer tape.destroy(&ok_tail_doc)
		testing.expect(t, .Stopped in ok_tail_doc.flags)
	}

	// 3. Goal 1: verify `scan` rejects `demand == nil`, `deep_back`, and enforces `Budget.nodes`.
	_, err_nil_dem := bstury.scan(tblob, nil, .Bstury)
	testing.expect(t, err_nil_dem != nil)

	dem_deep_back, _ := tape.demand_of({{tape.Descend{}, tape.Index(-1)}})
	defer tape.destroy_demand(&dem_deep_back)
	_, err_db := bstury.scan(tblob, &dem_deep_back, .Bstury)
	testing.expect(t, err_db != nil)

	_, err_lim := bstury.scan(tblob, &dem_keep, .Bstury, {}, {budget = {nodes = 2}})
	testing.expect(t, err_lim != nil)

	// 4. Countdown OOM sweep on tree scan and tabular scan (zero leaks under ASan/LSan).
	jdoc, _ := json.build(transmute([]u8)string(`{"a":1,"b":{"c":"hello","d":[1,2,3]},"z":99,"p1":1,"p2":2,"p3":3,"p4":4,"p5":5,"p6":6}`))
	defer tape.destroy(&jdoc)
	jblob, _ := bstury.save_document(&jdoc)
	defer delete(jblob)
	jdem, _ := tape.demand_of({{tape.Name("b"), tape.Name("c")}})
	defer tape.destroy_demand(&jdem)

	for fail_at := 0; fail_at < 32; fail_at += 1 {
		f := testkit.Failing{backing = context.allocator, fail_at = fail_at}
		d, err := bstury.scan(jblob, &jdem, .Bstury, {}, {}, testkit.failing_allocator(&f))
		if err == nil {
			tape.destroy(&d)
		}
		if !f.failed { break }
	}
	for fail_at := 0; fail_at < 32; fail_at += 1 {
		f := testkit.Failing{backing = context.allocator, fail_at = fail_at}
		d, err := bstury.scan(tblob, &dem_keep, .Bstury, {}, {}, testkit.failing_allocator(&f))
		if err == nil {
			tape.destroy(&d)
		}
		if !f.failed { break }
	}
}

@(private = "file")
doc_block_bounds :: proc "contextless" (blob: []u8) -> (off: int, len_b: int) {
	off = int(intrinsics.unaligned_load((^u64le)(raw_data(blob)[64:])))
	len_b = int(intrinsics.unaligned_load((^u64le)(raw_data(blob)[72:])))
	return
}

@(private = "file")
recompute_doc_crc :: proc "contextless" (blob: []u8) {
	off, len_b := doc_block_bounds(blob)
	crc := hash.crc32(blob[off + 4 : off + len_b])
	intrinsics.unaligned_store((^u32le)(raw_data(blob)[off:]), u32le(crc))
}

@(private = "file")
find_stream_payload :: proc "contextless" (blob: []u8, want_kind: u8) -> (at: int, stored_len: int, ok: bool) {
	off, _ := doc_block_bounds(blob)
	stream_count := int(blob[off + 23])
	cur := off + ((64 + stream_count * 24 + 7) & ~int(7))
	for i in 0 ..< stream_count {
		e := off + 64 + i * 24
		kb := blob[e]
		slen := int(intrinsics.unaligned_load((^u64le)(raw_data(blob)[e + 16:])))
		if kb == want_kind {
			return cur, slen, true
		}
		cur += (slen + 7) & ~int(7)
	}
	return 0, 0, false
}

@(test)
scan_review_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `stop_early` + `.First` where the matched path ends at a non-empty array or object must keep the whole subtree.
	for src in ([2]string{`{"x":[1,2,3],"y":4}`, `{"x":{"a":1,"b":2},"y":4}`}) {
		d, err := json.build(transmute([]u8)src, .Json, {dups = .First})
		testing.expect_value(t, err, tape.Error(nil))
		defer tape.destroy(&d)
		blob, serr := bstury.save_document(&d)
		testing.expect_value(t, serr.kind, bstury.Error_Kind.None)
		defer delete(blob)
		assert_scan_matches_build(t, "stop_early_container_whole", blob, {{tape.Name("x")}}, read = {stop_early = true}, opts = {dups = .First})
	}

	// 2. `stop_early` + `.First` with OOB array index must emit `.Missing` for the OOB path.
	{
		d, err := json.build(transmute([]u8)string(`{"b":1,"a":[10,20]}`), .Json, {dups = .First})
		testing.expect_value(t, err, tape.Error(nil))
		defer tape.destroy(&d)
		blob, serr := bstury.save_document(&d)
		testing.expect_value(t, serr.kind, bstury.Error_Kind.None)
		defer delete(blob)
		assert_scan_matches_build(t, "stop_early_oob_array", blob, {
			{tape.Name("a"), tape.Index(0)},
			{tape.Name("a"), tape.Index(5)},
			{tape.Name("b")},
		}, read = {stop_early = true}, opts = {dups = .First})
	}

	// 3. Tree scan with `borrow = true`: non-dict string keys, CBOR typed keys (int, 40 B bytes), and `.First` dup skipping.
	{
		raw := make([dynamic]u8); defer delete(raw)
		// Map with 3 entries: 42:"int", h'40 bytes':"bin", "unique_key":"str" (strict CBOR forbids bool keys).
		append(&raw, 0xA3)
		append(&raw, 0x18, 42, 0x63, 'i', 'n', 't')
		append(&raw, 0x58, 40)
		for i in 0 ..< 40 { append(&raw, u8('a' + (i % 26))) }
		append(&raw, 0x63, 'b', 'i', 'n')
		uk := "unique_non_dict_key_xyz"
		append(&raw, 0x60 + u8(len(uk)))
		for b in transmute([]u8)uk { append(&raw, b) }
		append(&raw, 0x63, 's', 't', 'r')
		cd, cerr := cbor.build(raw[:], .Cbor)
		testing.expect_value(t, cerr, tape.Error(nil))
		defer tape.destroy(&cd)
		cb_blob, cbs_err := bstury.save_document(&cd)
		testing.expect_value(t, cbs_err.kind, bstury.Error_Kind.None)
		defer delete(cb_blob)
		assert_scan_matches_build(t, "tree_typed_keys_borrow", cb_blob, {
			{tape.Name("42")},
			{tape.Name(uk)},
			{tape.Name("not_present")},
		})
		// Duplicate key stored on wire (built with `.All`), scanned under `.First`, must set `CONTAINER_PARTIAL` and match `child_count == 3`.
		dup_d, derr := json.build(transmute([]u8)string(`{"k":1,"x":2,"k":3}`), .Json, {dups = .All})
		testing.expect_value(t, derr, tape.Error(nil))
		defer tape.destroy(&dup_d)
		dup_blob, dserr := bstury.save_document(&dup_d)
		testing.expect_value(t, dserr.kind, bstury.Error_Kind.None)
		defer delete(dup_blob)
		assert_scan_matches_build(t, "tree_dup_first_partial", dup_blob, {{tape.Name("k")}}, opts = {dups = .First})
		ddem, _ := tape.demand_of({{tape.Name("k")}})
		defer tape.destroy_demand(&ddem)
		sdoc, s_err := bstury.scan(dup_blob, &ddem, .Bstury, {}, {dups = .First})
		testing.expect_value(t, s_err, tape.Error(nil))
		defer tape.destroy(&sdoc)
		testing.expect(t, sdoc.nodes[0].spelling & tape.CONTAINER_PARTIAL != 0)
		testing.expect_value(t, tape.child_count(&sdoc, tape.ROOT, sdoc.nodes[0]), 3)
		kn, kp, kok := tape.answer(tape.Reader{doc = &sdoc}, 0, 0)
		testing.expect(t, kok && kp == .Found)
		kv := node_json_str(&sdoc, kn)
		defer delete(kv)
		testing.expect_value(t, kv, "1")
	}

	// 4. Wrong-kind non-empty container (`.a.b` on `{"a":[1,2,3]}`) sets `CONTAINER_PARTIAL` on `a`.
	{
		d, err := json.build(transmute([]u8)string(`{"a":[1,2,3],"p":0}`))
		testing.expect_value(t, err, tape.Error(nil))
		defer tape.destroy(&d)
		blob, serr := bstury.save_document(&d)
		testing.expect_value(t, serr.kind, bstury.Error_Kind.None)
		defer delete(blob)
		dem, _ := tape.demand_of({{tape.Name("a"), tape.Name("b")}})
		defer tape.destroy_demand(&dem)
		sdoc, s_err := bstury.scan(blob, &dem, .Bstury)
		testing.expect_value(t, s_err, tape.Error(nil))
		defer tape.destroy(&sdoc)
		an, sp, sok := tape.answer(tape.Reader{doc = &sdoc}, 0, 0)
		testing.expect(t, sok && sp == .Wrong_Kind)
		testing.expect(t, sdoc.nodes[an].spelling & tape.CONTAINER_PARTIAL != 0)
	}

	// 5a. Tabular scan `dups` policy matches `tape.row_policy_ext`:
	//     - `.All`-saved table defers to caller `opts.dups` (`.First` => 10, 20; `.Last` => 99, 88).
	//     - `.Last`-saved table locks in `.Last` even when caller passes `.First` (=> 99, 88).
	{
		dup_csv := "id,x,x,c0,c1,c2,c3,c4\n1,10,99,a,b,c,d,e\n2,20,88,a,b,c,d,e\n"
		dem_x, _ := tape.demand_of({{tape.All{}, tape.Name("x")}})
		defer tape.destroy_demand(&dem_x)

		acsv, aerr := dsv.build(transmute([]u8)dup_csv, .Csv, {dups = .All, format = tape.Dsv_Options{infer = true}})
		testing.expect_value(t, aerr, tape.Error(nil))
		defer tape.destroy(&acsv)
		ablob, aserr := bstury.save_document(&acsv)
		testing.expect_value(t, aserr.kind, bstury.Error_Kind.None)
		defer delete(ablob)
		assert_scan_matches_build(t, "tab_all_dups_first", ablob, {{tape.All{}, tape.Name("x")}}, opts = {dups = .First})
		assert_scan_matches_build(t, "tab_all_dups_last", ablob, {{tape.All{}, tape.Name("x")}}, opts = {dups = .Last})
		sf, sferr := bstury.scan(ablob, &dem_x, .Bstury, {}, {dups = .First})
		testing.expect_value(t, sferr, tape.Error(nil))
		defer tape.destroy(&sf)
		nf, pf, okf := tape.answer(tape.Reader{doc = &sf}, 0, 0)
		testing.expect(t, okf && pf == .Found)
		vf := node_json_str(&sf, nf); defer delete(vf)
		testing.expect_value(t, vf, "10")

		dcsv, derr := dsv.build(transmute([]u8)dup_csv, .Csv, {dups = .Last, format = tape.Dsv_Options{infer = true}})
		testing.expect_value(t, derr, tape.Error(nil))
		defer tape.destroy(&dcsv)
		dblob, dserr := bstury.save_document(&dcsv)
		testing.expect_value(t, dserr.kind, bstury.Error_Kind.None)
		defer delete(dblob)
		assert_scan_matches_build(t, "tab_last_locks_dups", dblob, {{tape.All{}, tape.Name("x")}}, opts = {dups = .First})
		sl, slerr := bstury.scan(dblob, &dem_x, .Bstury, {}, {dups = .First})
		testing.expect_value(t, slerr, tape.Error(nil))
		defer tape.destroy(&sl)
		nl, pl, okl := tape.answer(tape.Reader{doc = &sl}, 0, 0)
		testing.expect(t, okl && pl == .Found)
		vl := node_json_str(&sl, nl); defer delete(vl)
		testing.expect_value(t, vl, "99")
	}

	// 5b. Tabular scan: `row_lo > 0` with corrupted `.Dict_Str` index at row 0 must fail when `stop_early = false`.
	{
		sb := strings.builder_make(0, 1024); defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "k,v,c2,c3,c4,c5,c6\n")
		for i in 0 ..< 20 {
			fmt.sbprintf(&sb, "%s,%d,x,x,x,x,x\n", "alpha" if i % 2 == 0 else "beta", i)
		}
		dcsv, _ := dsv.build(transmute([]u8)strings.to_string(sb), .Csv, {format = tape.Dsv_Options{infer = true}})
		defer tape.destroy(&dcsv)
		blob, _ := bstury.save_document(&dcsv)
		defer delete(blob)
		mut := make([]u8, len(blob)); defer delete(mut); copy(mut, blob)
		tab_at, _, ok := find_stream_payload(mut, 6) // Stream_Kind.Tabular
		testing.expect(t, ok)
		testing.expect_value(t, mut[tab_at + 12 + 1], u8(7)) // Col_Encoding.Dict_Str
		// Column 0 (`k`, len=1): hdr(12) + col_hdr(4: flags, enc, date, reserved) + key_len(1) + key("k",1) + non_nulls(4) + payload_len(8)
		p := tab_at + 12 + 4 + 1 + 1 // non_nulls of col 0
		plen := int(intrinsics.unaligned_load((^u64le)(raw_data(mut)[p + 4:])))
		cp_start := p + 12
		// Corrupt the 1-byte dict index for row 0 (last 20 bytes of col 0 payload are indices[0..20]).
		mut[cp_start + plen - 20] = 99
		recompute_doc_crc(mut)
		dem_row2, _ := tape.demand_of({{tape.Index(2), tape.Name("k")}})
		defer tape.destroy_demand(&dem_row2)
		sd, serr := bstury.scan(mut, &dem_row2, .Bstury, {stop_early = false})
		if serr == nil { tape.destroy(&sd) }
		testing.expect(t, serr != nil)
	}

	// 5c. Tabular scan: crafted `has_nulls = false, non_nulls < nrows` must fail on both kept and unkept columns.
	{
		csv := "k,u,c2,c3,c4,c5,c6\n1,10,x,x,x,x,x\n2,20,x,x,x,x,x\n3,30,x,x,x,x,x\n"
		dcsv, _ := dsv.build(transmute([]u8)csv, .Csv, {format = tape.Dsv_Options{infer = true}})
		defer tape.destroy(&dcsv)
		blob, _ := bstury.save_document(&dcsv)
		defer delete(blob)
		// Corrupt col 0 (`k`, kept) non_nulls = 2 (< 3) with has_nulls = false.
		mut0 := make([]u8, len(blob)); defer delete(mut0); copy(mut0, blob)
		tab_at, _, ok := find_stream_payload(mut0, 6) // Stream_Kind.Tabular
		testing.expect(t, ok)
		nn0 := tab_at + 12 + 4 + 1 + 1
		intrinsics.unaligned_store((^u32le)(raw_data(mut0)[nn0:]), u32le(2))
		recompute_doc_crc(mut0)
		dem_k, _ := tape.demand_of({{tape.All{}, tape.Name("k")}})
		defer tape.destroy_demand(&dem_k)
		_, e0 := bstury.scan(mut0, &dem_k, .Bstury)
		testing.expect(t, e0 != nil)
		// Corrupt col 1 (`u`, unkept) non_nulls = 2 (< 3) with has_nulls = false.
		mut1 := make([]u8, len(blob)); defer delete(mut1); copy(mut1, blob)
		plen0 := int(intrinsics.unaligned_load((^u64le)(raw_data(mut1)[nn0 + 4:])))
		nn1 := nn0 + 12 + plen0 + 4 + 1 + 1
		intrinsics.unaligned_store((^u32le)(raw_data(mut1)[nn1:]), u32le(2))
		recompute_doc_crc(mut1)
		_, e1 := bstury.scan(mut1, &dem_k, .Bstury)
		testing.expect(t, e1 != nil)
	}

	// 5d. Tabular scan: crafted `fast_1b_lens` overflow under `stop_early = true` must fail.
	{
		csv := "s,c1,c2,c3,c4,c5,c6\nhello1,a,b,c,d,e,f\nworld2,a,b,c,d,e,f\nhello3,a,b,c,d,e,f\n"
		dcsv, _ := dsv.build(transmute([]u8)csv, .Csv, {format = tape.Dsv_Options{infer = true}})
		defer tape.destroy(&dcsv)
		blob, _ := bstury.save_document(&dcsv)
		defer delete(blob)
		mut := make([]u8, len(blob)); defer delete(mut); copy(mut, blob)
		tab_at, _, ok := find_stream_payload(mut, 6) // Stream_Kind.Tabular
		testing.expect(t, ok)
		cp0 := tab_at + 12 + 4 + 1 + 1 + 12
		// `.Str` payload: blen(8) + lens[3] + data bytes. Inflate lens[0] to 120 (< 0x80, > blen=18).
		mut[cp0 + 8] = 120
		recompute_doc_crc(mut)
		dem_s, _ := tape.demand_of({{tape.Slice{lo = 0, hi = 2}, tape.Name("s")}})
		defer tape.destroy_demand(&dem_s)
		_, serr := bstury.scan(mut, &dem_s, .Bstury, {stop_early = true}, {dups = .First})
		testing.expect(t, serr != nil)
	}

	// 6. Zstd + `Facts` container with forged `arena_bytes > max_possible_arena` must fail.
	{
		jc_doc, jcerr := json.build(transmute([]u8)string("// head comment\n{\"a\":1,\"b\":2}\n"), .Jsonc)
		testing.expect_value(t, jcerr, tape.Error(nil))
		defer tape.destroy(&jc_doc)
		zblob, zerr := bstury.save_document(&jc_doc, {compression = .Zstd})
		testing.expect_value(t, zerr.kind, bstury.Error_Kind.None)
		defer delete(zblob)
		mut := make([]u8, len(zblob)); defer delete(mut); copy(mut, zblob)
		off, _ := doc_block_bounds(mut)
		// Forge aligned `arena_bytes` well above sum of declared stream raw lengths.
		intrinsics.unaligned_store((^u64le)(raw_data(mut)[off + 24:]), u64le(64 * 1024 * 1024))
		recompute_doc_crc(mut)
		dem_a, _ := tape.demand_of({{tape.Name("a")}})
		defer tape.destroy_demand(&dem_a)
		_, serr := bstury.scan(mut, &dem_a, .Bstury)
		testing.expect(t, serr != nil)
	}

	// 7. Tabular `.Mixed` column with `DOC_FLAG_DATES` sets `.Tag` in `doc.present`.
	{
		raw := make([dynamic]u8); defer delete(raw)
		append(&raw, 0x82) // array(2)
		ts := "2026-01-01T00:00:00Z"
		append(&raw, 0xA7)
		append(&raw, 0x61, 'm', 0x60 + u8(len(ts)))
		for b in transmute([]u8)ts { append(&raw, b) }
		for j in 0 ..< 6 { append(&raw, 0x62, 'p', u8('0' + j), u8(j)) }
		append(&raw, 0xA7)
		append(&raw, 0x61, 'm', 0x01)
		for j in 0 ..< 6 { append(&raw, 0x62, 'p', u8('0' + j), u8(j)) }
		cbdoc, cberr := cbor.build(raw[:], .Cbor)
		testing.expect_value(t, cberr, tape.Error(nil))
		defer tape.destroy(&cbdoc)
		// Mark `.Dates` + `.Date_Time` spelling on row 0's `m` string so `save_document` writes `DOC_FLAG_DATES` + mixed date op.
		cbdoc.flags += {.Dates}
		cbdoc.nodes[3].spelling |= tape.date_bits(.Datetime)
		blob, bserr := bstury.save_document(&cbdoc)
		testing.expect_value(t, bserr.kind, bstury.Error_Kind.None)
		defer delete(blob)
		dem_m, _ := tape.demand_of({{tape.All{}, tape.Name("m")}})
		defer tape.destroy_demand(&dem_m)
		sdoc, serr := bstury.scan(blob, &dem_m, .Bstury)
		testing.expect_value(t, serr, tape.Error(nil))
		defer tape.destroy(&sdoc)
		testing.expect(t, .Tag in sdoc.present)
	}
}
