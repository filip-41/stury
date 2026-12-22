package bstury_test

import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/bstury"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:formats/sheet"
import "stury:formats/xml"
import "stury:lib/core/tape"
import ops_edit "stury:lib/ops/edit"
import testkit "stury:testkit/util"

@(private = "file")
row_obj_json :: proc(t: ^testing.T, doc: ^tape.Document) -> string {
	out, _, werr := json.write(doc, .Json, {indent = 0}, context.allocator)
	testing.expect(t, werr == nil, "json.write failed")
	return string(out)
}

@(test)
fetch_rows_sorted_unsorted_dups_projected_and_zstd :: proc(t: ^testing.T) {
	testkit.deadline(t)

	csv_src := `id,name,active,score,note
1,ada,true,95.5,first
2,bob,false,,second
3,ada,true,80,
4,cy,false,100.25,fourth
5,dan,true,0,fifth
`
	doc, berr := dsv.build(transmute([]u8)csv_src, .Csv, {format = tape.Dsv_Options{infer = true}}, context.allocator)
	testing.expect(t, berr == nil)
	defer tape.destroy_document(&doc)

	for comp in ([?]bstury.Compression{.None, .Zstd}) {
		blob, serr := bstury.save_document(&doc, {compression = comp, origin_format_id = tape.FORMAT_ID_DSV}, context.allocator)
		testing.expect(t, serr.kind == .None)
		defer delete(blob)

		// Unsorted + duplicate row_refs with all columns (col_names == nil).
		refs := [?]u32{3, 1, 3, 0}
		fdoc, ferr := bstury.fetch_rows(blob, refs[:], nil, bstury.DEFAULT_LOAD_LIMITS, context.allocator)
		testing.expectf(t, ferr.kind == .None, "fetch_rows failed: %v (%s)", ferr.kind, ferr.detail)
		defer tape.destroy_document(&fdoc)

		got := row_obj_json(t, &fdoc)
		defer delete(got)
		want := `[{"id":4,"name":"cy","active":false,"score":100.25,"note":"fourth"},{"id":2,"name":"bob","active":false,"score":null,"note":"second"},{"id":4,"name":"cy","active":false,"score":100.25,"note":"fourth"},{"id":1,"name":"ada","active":true,"score":95.5,"note":"first"}]`
		testing.expect_value(t, got, want)

		// Projected & reordered columns.
		cols := [?]string{"note", "id"}
		pdoc, pferr := bstury.fetch_rows(blob, refs[:2], cols[:], bstury.DEFAULT_LOAD_LIMITS, context.allocator)
		testing.expect(t, pferr.kind == .None)
		defer tape.destroy_document(&pdoc)
		pgot := row_obj_json(t, &pdoc)
		defer delete(pgot)
		testing.expect_value(t, pgot, `[{"note":"fourth","id":4},{"note":"second","id":2}]`)

		// Empty row_refs -> valid empty array document.
		edoc, eferr := bstury.fetch_rows(blob, nil, cols[:], bstury.DEFAULT_LOAD_LIMITS, context.allocator)
		testing.expect(t, eferr.kind == .None)
		defer tape.destroy_document(&edoc)
		egot := row_obj_json(t, &edoc)
		defer delete(egot)
		testing.expect_value(t, egot, `[]`)

		// Out-of-range row_ref rejected cleanly.
		bad_refs := [?]u32{0, 5}
		_, bad_err := bstury.fetch_rows(blob, bad_refs[:], nil, bstury.DEFAULT_LOAD_LIMITS, context.allocator)
		testing.expect_value(t, bad_err.kind, bstury.Error_Kind.Bad_Data)
	}

	// Non-tabular document rejected cleanly.
	jdoc, jberr := json.build(transmute([]u8)string(`{"a":1}`), .Json, {}, context.allocator)
	testing.expect(t, jberr == nil)
	defer tape.destroy_document(&jdoc)
	jblob, jserr := bstury.save_document(&jdoc, {}, context.allocator)
	testing.expect(t, jserr.kind == .None)
	defer delete(jblob)
	_, nt_err := bstury.fetch_rows(jblob, []u32{0}, nil, bstury.DEFAULT_LOAD_LIMITS, context.allocator)
	testing.expect_value(t, nt_err.kind, bstury.Error_Kind.Bad_Data)
}

@(test)
save_documents_per_doc_compression_is_o1_indexed :: proc(t: ^testing.T) {
	testkit.deadline(t)

	inputs := [?]string{
		`{"id":0,"msg":"alpha alpha alpha alpha alpha alpha alpha alpha alpha alpha"}`,
		`{"id":1,"msg":"bravo bravo bravo bravo bravo bravo bravo bravo bravo bravo"}`,
		`{"id":2,"msg":"charlie charlie charlie charlie charlie charlie charlie charlie"}`,
		`{"id":3,"msg":"delta delta delta delta delta delta delta delta delta delta"}`,
	}
	docs: [len(inputs)]tape.Document
	for s, i in inputs {
		d, berr := json.build(transmute([]u8)s, .Json, {}, context.allocator)
		testing.expect(t, berr == nil)
		docs[i] = d
	}
	defer for &d in docs { tape.destroy_document(&d) }

	// Monolithic default sets FILE_FLAG_BODY_ZSTD (bit 0 of header flags at offset 10).
	mono, merr := bstury.save_documents(docs[:], {compression = .Zstd, origin_framing = .Lines}, context.allocator)
	testing.expect(t, merr.kind == .None)
	defer delete(mono)
	testing.expect(t, (mono[10] & 1) != 0, "default multi-doc zstd should set FILE_FLAG_BODY_ZSTD")

	// per_doc_compression = true keeps directory uncompressed (FILE_FLAG_BODY_ZSTD == 0) for O(1) load_document_at.
	per_doc, perr := bstury.save_documents(docs[:], {compression = .Zstd, origin_framing = .Lines, per_doc_compression = true}, context.allocator)
	testing.expect(t, perr.kind == .None)
	defer delete(per_doc)
	testing.expect(t, (per_doc[10] & 1) == 0, "per_doc_compression must NOT set FILE_FLAG_BODY_ZSTD")

	ld2, lerr := bstury.load_document_at(per_doc, 2, {}, context.allocator)
	testing.expect(t, lerr.kind == .None)
	defer bstury.destroy(&ld2)
	s2 := row_obj_json(t, &ld2.document)
	defer delete(s2)
	testing.expect_value(t, s2, inputs[2])

	// Batch fetch_documents in arbitrary order.
	want_idxs := [?]u32{3, 0, 2}
	fetched, ferr := bstury.fetch_documents(per_doc, want_idxs[:], {}, context.allocator)
	testing.expect(t, ferr.kind == .None)
	defer {
		for &fd in fetched { bstury.destroy(&fd) }
		delete(fetched)
	}
	testing.expect_value(t, len(fetched), 3)
	for idx, i in want_idxs {
		s := row_obj_json(t, &fetched[i].document)
		defer delete(s)
		testing.expect_value(t, s, inputs[idx])
	}
}

@(test)
bstury_commit_preserves_provenance_xml_ns_and_sheet_archive :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Zstd-loaded JSON doc preserves origin_format_id, origin_framing, and Zstd codec across bstury.commit.
	j_src := `{"service":"auth","port":8080,"padding":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}`
	jdoc, jberr := json.build(transmute([]u8)j_src, .Json, {}, context.allocator)
	testing.expect(t, jberr == nil)
	defer tape.destroy_document(&jdoc)

	zblob, zserr := bstury.save_document(&jdoc, {
		compression      = .Zstd,
		origin_format_id = tape.FORMAT_ID_JSON + 1, // jsonc
		origin_framing   = .Lines,
	}, context.allocator)
	testing.expect(t, zserr.kind == .None)
	defer delete(zblob)

	zld, zlerr := bstury.load_document(zblob, {}, context.allocator)
	testing.expect(t, zlerr.kind == .None)
	defer bstury.destroy(&zld)
	testing.expect(t, .Owns_Src in zld.document.flags, "zstd load should own decompressed arena")

	ov: ops_edit.Overlay
	testing.expect(t, ops_edit.init(&ov, &zld.document, context.allocator) == nil)
	defer ops_edit.destroy(&ov)
	port_path := [?]tape.Step{tape.Name("port")}
	_, serr_p := ops_edit.set_path(&ov, port_path[:], ops_edit.val_int(9090))
	testing.expect(t, serr_p == nil)

	_, cres, cerr := bstury.commit(false, &ov, .Bstury, {}, context.allocator)
	testing.expect(t, cerr == nil)
	defer ops_edit.destroy_commit_result(&cres)

	info, perr := bstury.peek(cres.bytes)
	testing.expect(t, perr.kind == .None)
	testing.expect_value(t, info.origin_format_id, tape.Format_Id(tape.FORMAT_ID_JSON + 1))
	testing.expect_value(t, info.origin_framing, bstury.Framing.Lines)
	testing.expect_value(t, info.codec, bstury.Compression.Zstd)

	// 2. XML doc with namespaces preserves Markup_Ext & .Namespace across bstury.commit.
	x_src := `<ns:root xmlns:ns="urn:example:ns"><ns:val>old</ns:val></ns:root>`
	xdoc, xberr := xml.build(transmute([]u8)x_src, .Xml, {}, context.allocator)
	testing.expect(t, xberr == nil)
	defer tape.destroy_document(&xdoc)

	xblob, xserr := bstury.save_document(&xdoc, {compression = .Zstd, preserve_styles = true}, context.allocator)
	testing.expect(t, xserr.kind == .None)
	defer delete(xblob)

	xld, xlerr := bstury.load_document(xblob, {}, context.allocator)
	testing.expect(t, xlerr.kind == .None)
	defer bstury.destroy(&xld)

	xov: ops_edit.Overlay
	testing.expect(t, ops_edit.init(&xov, &xld.document, context.allocator) == nil)
	defer ops_edit.destroy(&xov)
	xp := [?]tape.Step{tape.Name("ns:root"), tape.Name("ns:val")}
	_, xserr_p := ops_edit.set_path(&xov, xp[:], ops_edit.val_string("new"))
	testing.expect(t, xserr_p == nil)

	xrebuilt, xcres, xcerr := bstury.commit(true, &xov, .Bstury, {}, context.allocator)
	testing.expect(t, xcerr == nil)
	defer ops_edit.destroy_commit_result(&xcres)
	defer tape.destroy_document(&xrebuilt)

	testing.expect(t, .Namespace in xrebuilt.present, "edited XML .bstury must retain .Namespace")
	testing.expect(t, xrebuilt.ext != nil)
	_, has_markup := xrebuilt.ext.format.(tape.Markup_Ext)
	testing.expect(t, has_markup, "edited XML .bstury must retain Markup_Ext")

	xout, _, xwerr := xml.write(&xrebuilt, .Xml, {}, context.allocator)
	testing.expect(t, xwerr == nil)
	defer delete(xout)
	testing.expect(t, strings.contains(string(xout), `xmlns:ns="urn:example:ns"`))
	testing.expect(t, strings.contains(string(xout), `<ns:val>new</ns:val>`))

	// 3. XLSX saved to .bstury with preserve_archive preserves sheet.archive on bstury.commit
	//    AND dispatches directly to sheet.commit via engine.edit_commit(&ov, sheet.Spec.Xlsx)!
	rows_json := `[{"name":"ada","score":95},{"name":"bob","score":70}]`
	rjdoc, rjerr := json.build(transmute([]u8)rows_json, .Json, {}, context.allocator)
	testing.expect(t, rjerr == nil)
	defer tape.destroy_document(&rjdoc)
	xlsx_bytes, _, swerr := sheet.write(&rjdoc, .Xlsx, {}, context.allocator)
	testing.expect(t, swerr == nil)
	defer delete(xlsx_bytes)

	sdoc, sberr := sheet.build(xlsx_bytes, .Xlsx, {}, context.allocator)
	testing.expect(t, sberr == nil)
	defer tape.destroy_document(&sdoc)
	testing.expect(t, sdoc.ext != nil && len(sdoc.ext.sheet.archive) > 0)

	sblob, sserr := bstury.save_document(&sdoc, {preserve_archive = true, preserve_styles = true}, context.allocator)
	testing.expect(t, sserr.kind == .None)
	defer delete(sblob)

	sld, slerr := bstury.load_document(sblob, {}, context.allocator)
	testing.expect(t, slerr.kind == .None)
	defer bstury.destroy(&sld)
	testing.expect(t, sld.document.ext != nil && len(sld.document.ext.sheet.archive) > 0)

	// 3a. Clean bstury.commit keeps sheet.archive & sheet.meta; dirty direct bstury.commit drops stale archive!
	sov_clean: ops_edit.Overlay
	testing.expect(t, ops_edit.init(&sov_clean, &sld.document, context.allocator) == nil)
	defer ops_edit.destroy(&sov_clean)
	sclean_rebuilt, scres0, scerr0 := bstury.commit(true, &sov_clean, .Bstury, {own_src = true}, context.allocator)
	testing.expect(t, scerr0 == nil)
	ops_edit.destroy_commit_result(&scres0) // freed BEFORE inspecting sclean_rebuilt (verifies own_src no-UAF!)
	defer tape.destroy_document(&sclean_rebuilt)
	testing.expect(t, sclean_rebuilt.ext != nil && len(sclean_rebuilt.ext.sheet.archive) > 0 && len(sclean_rebuilt.ext.sheet.meta) > 0)

	sov1: ops_edit.Overlay
	testing.expect(t, ops_edit.init(&sov1, &sld.document, context.allocator) == nil)
	defer ops_edit.destroy(&sov1)
	sp1 := [?]tape.Step{tape.Index(0), tape.Name("score")}
	_, sserr_p1 := ops_edit.set_path(&sov1, sp1[:], ops_edit.val_int(99))
	testing.expect(t, sserr_p1 == nil)

	srebuilt, scres1, scerr1 := bstury.commit(true, &sov1, .Bstury, {own_src = true}, context.allocator)
	testing.expect(t, scerr1 == nil)
	ops_edit.destroy_commit_result(&scres1)
	defer tape.destroy_document(&srebuilt)
	testing.expect(t, srebuilt.ext == nil || len(srebuilt.ext.sheet.archive) == 0, "dirty direct bstury.commit must drop stale unedited sheet.archive")

	// 3b. engine.edit_commit_document(&ov, sheet.Spec.Xlsx) surgically patches the embedded ZIP archive!
	sov2: ops_edit.Overlay
	testing.expect(t, ops_edit.init(&sov2, &sld.document, context.allocator) == nil)
	defer ops_edit.destroy(&sov2)
	_, sserr_p2 := ops_edit.set_path(&sov2, sp1[:], ops_edit.val_int(100))
	testing.expect(t, sserr_p2 == nil)

	patched_sdoc, ecres, ecerr := engine.edit_commit_document(&sov2, sheet.Spec.Xlsx, {own_src = true}, context.allocator)
	testing.expect(t, ecerr == nil)
	defer ops_edit.destroy_commit_result(&ecres)
	defer tape.destroy_document(&patched_sdoc)
	testing.expect(t, patched_sdoc.ext != nil && len(patched_sdoc.ext.sheet.archive) > 4 && patched_sdoc.ext.sheet.archive[0] == 'P' && patched_sdoc.ext.sheet.archive[1] == 'K')
	pjson := row_obj_json(t, &patched_sdoc)
	defer delete(pjson)
	testing.expect_value(t, pjson, `[{"name":"ada","score":100},{"name":"bob","score":70}]`)
}

@(test)
bstury_commit_own_src_small_doc_and_tabular_preservation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Small (<48 B) doc committed with want_doc=true, own_src=true must NOT UAF after freeing cres!
	small_json := `{"id":1,"ok":false}`
	sdoc, serr := json.build(transmute([]u8)small_json, .Json, {}, context.allocator)
	testing.expect(t, serr == nil)
	defer tape.destroy_document(&sdoc)
	sblob, sb_err := bstury.save_document(&sdoc, {compression = .Zstd}, context.allocator)
	testing.expect(t, sb_err.kind == .None)
	defer delete(sblob)
	sld, sl_err := bstury.load_document(sblob, {}, context.allocator)
	testing.expect(t, sl_err.kind == .None)
	defer bstury.destroy(&sld)

	ov: ops_edit.Overlay
	testing.expect(t, ops_edit.init(&ov, &sld.document, context.allocator) == nil)
	defer ops_edit.destroy(&ov)
	p_ok := [?]tape.Step{tape.Name("ok")}
	_, sp_err := ops_edit.set_path(&ov, p_ok[:], ops_edit.val_bool(true))
	testing.expect(t, sp_err == nil)

	rebuilt, cres, cerr := bstury.commit(true, &ov, .Bstury, {own_src = true}, context.allocator)
	testing.expect(t, cerr == nil)
	ops_edit.destroy_commit_result(&cres) // immediately free committed blob
	defer tape.destroy_document(&rebuilt)
	testing.expect(t, .Owns_Src in rebuilt.flags)
	got := row_obj_json(t, &rebuilt)
	defer delete(got)
	testing.expect_value(t, got, `{"id":1,"ok":true}`)

	// 2. Editing a tabular CSV doc via bstury.commit preserves STREAM_TABULAR so fetch_rows still works!
	csv := "id,name\n1,ada\n2,bob\n"
	cdoc, cberr := dsv.build(transmute([]u8)csv, .Csv, {format = tape.Dsv_Options{infer = true}}, context.allocator)
	testing.expect(t, cberr == nil)
	defer tape.destroy_document(&cdoc)
	cblob, cs_err := bstury.save_document(&cdoc, {compression = .Zstd}, context.allocator)
	testing.expect(t, cs_err.kind == .None)
	defer delete(cblob)
	cld, cl_err := bstury.load_document(cblob, {}, context.allocator)
	testing.expect(t, cl_err.kind == .None)
	defer bstury.destroy(&cld)

	cov: ops_edit.Overlay
	testing.expect(t, ops_edit.init(&cov, &cld.document, context.allocator) == nil)
	defer ops_edit.destroy(&cov)
	cp := [?]tape.Step{tape.Index(1), tape.Name("name")}
	_, cp_err := ops_edit.set_path(&cov, cp[:], ops_edit.val_string("grace"))
	testing.expect(t, cp_err == nil)

	crebuilt, ccres, ccerr := bstury.commit(true, &cov, .Bstury, {own_src = true}, context.allocator)
	testing.expect(t, ccerr == nil)
	defer ops_edit.destroy_commit_result(&ccres)
	defer tape.destroy_document(&crebuilt)
	testing.expect(t, bstury.is_tabular_doc(&crebuilt), "edited uniform table must stay tabular")

	refs := [?]u32{1}
	fdoc, ferr := bstury.fetch_rows(ccres.bytes, refs[:], nil, bstury.DEFAULT_LOAD_LIMITS, context.allocator)
	testing.expect_value(t, ferr.kind, bstury.Error_Kind.None)
	defer tape.destroy_document(&fdoc)
	fjson := row_obj_json(t, &fdoc)
	defer delete(fjson)
	testing.expect_value(t, fjson, `[{"id":2,"name":"grace"}]`)
}

@(test)
fetch_rows_validation_dup_col_and_arena_cap :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Duplicate column names respect `.Last` policy in `col_names` projection.
	dup_csv := "k,k\n1,10\n2,20\n"
	ddoc, dberr := dsv.build(transmute([]u8)dup_csv, .Csv, {dups = .Last, format = tape.Dsv_Options{infer = true}}, context.allocator)
	testing.expect(t, dberr == nil)
	defer tape.destroy_document(&ddoc)
	dblob, dserr := bstury.save_document(&ddoc, {compression = .None}, context.allocator)
	testing.expect(t, dserr.kind == .None)
	defer delete(dblob)

	refs := [?]u32{0, 1}
	proj := [?]string{"k"}
	fdoc, ferr := bstury.fetch_rows(dblob, refs[:], proj[:], bstury.DEFAULT_LOAD_LIMITS, context.allocator)
	testing.expect_value(t, ferr.kind, bstury.Error_Kind.None)
	defer tape.destroy_document(&fdoc)
	fjson := row_obj_json(t, &fdoc)
	defer delete(fjson)
	testing.expect_value(t, fjson, `[{"k":10},{"k":20}]`)

	// 2. `max_arena_bytes` cap is enforced cleanly (no OOM/overflow).
	lim := bstury.DEFAULT_LOAD_LIMITS
	lim.max_arena_bytes = 4
	_, lim_err := bstury.fetch_rows(dblob, refs[:], nil, lim, context.allocator)
	testing.expect_value(t, lim_err.kind, bstury.Error_Kind.Limit)
}

@(test)
bstury_commit_dates_zero_row_and_fetch_rows_dup_policies :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Tabular document with date-typed cells keeps DOC_FLAG_DATES + STYLE_DATED + STREAM_TABULAR across bstury.commit!
	//    Construct a tabular doc with a canonical date cell (like Parquet/Arrow/TOML date).
	d_csv := "id,when\n1,2026-05-01\n2,2026-05-02\n"
	ddoc, dberr := dsv.build(transmute([]u8)d_csv, .Csv, {format = tape.Dsv_Options{infer = true}}, context.allocator)
	testing.expect(t, dberr == nil)
	defer tape.destroy_document(&ddoc)
	// Tag both date string nodes with canonical Local_Date bits so DOC_FLAG_DATES is set.
	ddoc.flags += {.Dates}
	for i in 0 ..< len(ddoc.nodes) {
		if ddoc.nodes[i].kind == .String {
			tok := ddoc.nodes[i]
			s := ddoc.src[tok.lo : tok.lo + u64(tok.n)]
			if strings.has_prefix(string(s), "2026-05-") {
				ddoc.nodes[i].spelling |= tape.date_bits(.Local_Date)
			}
		}
	}
	dblob, dserr := bstury.save_document(&ddoc, {compression = .Zstd}, context.allocator)
	testing.expect_value(t, dserr.kind, bstury.Error_Kind.None)
	defer delete(dblob)
	dld, dlerr := bstury.load_document(dblob, {}, context.allocator)
	testing.expect_value(t, dlerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy(&dld)
	testing.expect(t, .Dates in dld.document.flags)

	dov: ops_edit.Overlay
	testing.expect(t, ops_edit.init(&dov, &dld.document, context.allocator) == nil)
	defer ops_edit.destroy(&dov)
	dp := [?]tape.Step{tape.Index(0), tape.Name("id")}
	_, dperr := ops_edit.set_path(&dov, dp[:], ops_edit.val_int(99))
	testing.expect(t, dperr == nil)

	drebuilt, dcres, dcerr := bstury.commit(true, &dov, .Bstury, {own_src = true}, context.allocator)
	testing.expect(t, dcerr == nil)
	defer ops_edit.destroy_commit_result(&dcres)
	defer tape.destroy_document(&drebuilt)
	testing.expect(t, .Dates in drebuilt.flags, "edited doc must preserve DOC_FLAG_DATES")
	testing.expect(t, bstury.is_tabular_doc(&drebuilt), "edited dated tabular doc must stay STREAM_TABULAR")
	found_dated := false
	for i in 0 ..< len(drebuilt.nodes) {
		if drebuilt.nodes[i].kind == .String && tape.date_kind(&drebuilt, tape.Node_Index(i)) == .Local_Date {
			found_dated = true
		}
	}
	testing.expect(t, found_dated, "edited doc must preserve STYLE_DATED on date cells")

	// 2. 0-row tabular document with escaped header (`"a""b",c\n`) decodes header cleanly on bstury.commit.
	z_csv := "\"a\"\"b\",c\n"
	zdoc, zberr := dsv.build(transmute([]u8)z_csv, .Csv, {}, context.allocator)
	testing.expect(t, zberr == nil)
	defer tape.destroy_document(&zdoc)
	zblob, zserr := bstury.save_document(&zdoc, {compression = .None}, context.allocator)
	testing.expect_value(t, zserr.kind, bstury.Error_Kind.None)
	defer delete(zblob)
	zld, zlerr := bstury.load_document(zblob, {}, context.allocator)
	testing.expect_value(t, zlerr.kind, bstury.Error_Kind.None)
	defer bstury.destroy(&zld)

	zov: ops_edit.Overlay
	testing.expect(t, ops_edit.init(&zov, &zld.document, context.allocator) == nil)
	defer ops_edit.destroy(&zov)
	zrebuilt, zcres, zcerr := bstury.commit(true, &zov, .Bstury, {own_src = true}, context.allocator)
	testing.expect(t, zcerr == nil)
	defer ops_edit.destroy_commit_result(&zcres)
	defer tape.destroy_document(&zrebuilt)
	testing.expect(t, zrebuilt.ext != nil)
	if zrebuilt.ext != nil {
		if te, ok := zrebuilt.ext.format.(tape.Tabular_Ext); ok && len(te.keys) > 0 {
			k0 := te.keys[0]
			hdr0 := zrebuilt.src[k0.lo : k0.lo + u64(k0.n)]
			testing.expect_value(t, string(hdr0), `a"b`)
		}
	}

	// 3. `fetch_rows` duplicate header parity: `.Refuse` checks ALL ncols even with `col_names`; `.All` keeps all matching dup columns.
	dup3_csv := "u,k,k\n1,10,100\n"
	d3doc, d3berr := dsv.build(transmute([]u8)dup3_csv, .Csv, {dups = .All, format = tape.Dsv_Options{infer = true}}, context.allocator)
	testing.expect(t, d3berr == nil)
	defer tape.destroy_document(&d3doc)
	d3blob, d3serr := bstury.save_document(&d3doc, {compression = .None}, context.allocator)
	testing.expect_value(t, d3serr.kind, bstury.Error_Kind.None)
	defer delete(d3blob)

	// Under .All, projecting "k" keeps both k columns in document order!
	refs := [?]u32{0}
	proj_k := [?]string{"k"}
	d3_all, d3_all_err := bstury.fetch_rows(d3blob, refs[:], proj_k[:], bstury.DEFAULT_LOAD_LIMITS, context.allocator)
	testing.expect_value(t, d3_all_err.kind, bstury.Error_Kind.None)
	defer tape.destroy_document(&d3_all)
	j_all := row_obj_json(t, &d3_all)
	defer delete(j_all)
	testing.expect_value(t, j_all, `[{"k":10,"k":100}]`)

	// Save the same duplicate-header tabular doc with `dups = .Refuse` metadata:
	// projecting only non-duplicate column "u" must STILL reject the duplicate "k" header!
	if te3, ok := &d3doc.ext.format.(tape.Tabular_Ext); ok {
		te3.dups = .Refuse
	}
	d3ref_blob, d3ref_serr := bstury.save_document(&d3doc, {compression = .None}, context.allocator)
	testing.expect_value(t, d3ref_serr.kind, bstury.Error_Kind.None)
	defer delete(d3ref_blob)
	proj_u := [?]string{"u"}
	d3_ref_doc, d3_ref_err := bstury.fetch_rows(d3ref_blob, refs[:], proj_u[:], bstury.DEFAULT_LOAD_LIMITS, context.allocator)
	if d3_ref_err.kind == .None { tape.destroy_document(&d3_ref_doc) }
	testing.expect_value(t, d3_ref_err.kind, bstury.Error_Kind.Bad_Data)
}
