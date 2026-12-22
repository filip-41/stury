package bstury_test

import "base:intrinsics"
import "core:mem"
import "core:testing"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:formats/sheet"
import "stury:formats/bstury"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

@(private = "file")
wr_u32 :: proc "contextless" (b: []u8, at: int, v: u32) {
	intrinsics.unaligned_store((^u32le)(raw_data(b)[at:]), u32le(v))
}

@(private = "file")
rd_u64_c :: proc "contextless" (b: []u8, at: int) -> u64 {
	return u64(intrinsics.unaligned_load((^u64le)(raw_data(b)[at:])))
}

@(test)
corruption_truncation_crc_and_limits :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Empty and short inputs.
	_, err_empty := bstury.load_document(nil)
	testing.expect_value(t, err_empty.kind, bstury.Error_Kind.Bad_Header)

	_, err_short := bstury.load_document(transmute([]u8)string("BSTURY\r\n"))
	testing.expect_value(t, err_short.kind, bstury.Error_Kind.Bad_Header)

	// Build a valid tree blob and a valid tabular blob (both raw and zstd).
	jdoc, _ := json.build(transmute([]u8)string(`{"a":"hello","b":[1,2,3],"c":{"d":true}}`))
	defer tape.destroy(&jdoc)
	raw_blob, s1 := bstury.save_document(&jdoc)
	testing.expect_value(t, s1.kind, bstury.Error_Kind.None)
	defer delete(raw_blob)

	zstd_blob, s2 := bstury.save_document(&jdoc, {compression = .Zstd})
	testing.expect_value(t, s2.kind, bstury.Error_Kind.None)
	defer delete(zstd_blob)

	cdoc, _ := dsv.build(transmute([]u8)string("a,b,c\n1,x,true\n2,y,false\n"), .Csv, {format = tape.Dsv_Options{infer = true}})
	defer tape.destroy(&cdoc)
	tab_blob, s3 := bstury.save_document(&cdoc)
	testing.expect_value(t, s3.kind, bstury.Error_Kind.None)
	defer delete(tab_blob)

	// Every strict prefix of raw_blob and tab_blob must fail cleanly without leaking.
	for blob in ([2][]u8{raw_blob, tab_blob}) {
		for n in 0 ..< len(blob) {
			loaded, err := bstury.load_document(blob[:n])
			if err.kind == .None { bstury.destroy(&loaded) }
			testing.expect(t, err.kind != .None)
		}
	}

	// Bad magic.
	mut := make([]u8, len(raw_blob))
	defer delete(mut)
	copy(mut, raw_blob)
	mut[0] = 'X'
	_, err_magic := bstury.load_document(mut)
	testing.expect_value(t, err_magic.kind, bstury.Error_Kind.Bad_Magic)

	// Bad version.
	copy(mut, raw_blob)
	mut[8] = 99
	_, err_ver := bstury.load_document(mut)
	testing.expect_value(t, err_ver.kind, bstury.Error_Kind.Unsupported_Version)

	// Single bit flip in every byte of header or body must be caught by CRC.
	for i in 0 ..< len(raw_blob) {
		copy(mut, raw_blob)
		mut[i] ~= 0x01
		loaded, err := bstury.load_document(mut)
		if err.kind == .None {
			bstury.destroy_loaded(&loaded)
		}
		testing.expect(t, err.kind != .None)
	}

	// Out-of-bounds doc index.
	_, err_oob := bstury.load_document_at(raw_blob, 1)
	testing.expect_value(t, err_oob.kind, bstury.Error_Kind.Bad_Directory)

	// Enforce limits cleanly: max_nodes, max_arena_bytes, max_depth, max_cols.
	_, err_nodes := bstury.load_document(raw_blob, {limits = {max_nodes = 2}})
	testing.expect_value(t, err_nodes.kind, bstury.Error_Kind.Limit)

	_, err_arena := bstury.load_document(raw_blob, {limits = {max_arena_bytes = 2}})
	testing.expect_value(t, err_arena.kind, bstury.Error_Kind.Limit)

	_, err_depth := bstury.load_document(raw_blob, {limits = {max_depth = 1}})
	testing.expect_value(t, err_depth.kind, bstury.Error_Kind.Limit)

	_, err_cols := bstury.load_document(tab_blob, {limits = {max_cols = 2}})
	testing.expect_value(t, err_cols.kind, bstury.Error_Kind.Limit)

	// Invalid UTF-8 injected into string stream (with CRC disabled on load) must be caught by SIMD UTF-8 check!
	copy(mut, raw_blob)
	hello_at := -1
	for i := 64; i + 5 <= len(mut); i += 1 {
		if string(mut[i : i + 5]) == "hello" {
			hello_at = i
			break
		}
	}
	testing.expect(t, hello_at >= 0)
	mut[hello_at] = 0xFF
	mut[hello_at + 1] = 0xFE
	loaded_bad_utf8, err_utf8 := bstury.load_document(mut, {skip_crc = true})
	if err_utf8.kind == .None {
		bstury.destroy(&loaded_bad_utf8)
	}
	testing.expect_value(t, err_utf8.kind, bstury.Error_Kind.Bad_Utf8)

	// Zstd blob CRC & truncation check.
	zmut := make([]u8, len(zstd_blob))
	defer delete(zmut)
	copy(zmut, zstd_blob)
	zmut[len(zmut) - 1] ~= 0x80
	_, err_zcrc := bstury.load_document(zmut)
	testing.expect_value(t, err_zcrc.kind, bstury.Error_Kind.Bad_Checksum)

	// Corrupt header CRC fails even when all header flags are zeroed (no flag-based CRC bypass).
	copy(mut, raw_blob)
	dir_off := int(rd_u64_c(mut, 16))
	testing.expect(t, dir_off >= 64)
	mut[10] = 0
	mut[11] = 0
	wr_u32(mut, 28, 0)
	_, err_crc := bstury.load_document(mut)
	testing.expect_value(t, err_crc.kind, bstury.Error_Kind.Bad_Checksum)

	// Forged huge `arena_bytes` (unaligned or exceeding stream sizes) is rejected BEFORE allocation (no OOM/overflow).
	copy(mut, raw_blob)
	doc_off := int(rd_u64_c(mut, 64))
	// Unaligned arena_bytes = 5.
	intrinsics.unaligned_store((^u64le)(raw_data(mut)[doc_off + 24:]), u64le(5))
	_, err_unaligned := bstury.load_document(mut, {skip_crc = true})
	testing.expect_value(t, err_unaligned.kind, bstury.Error_Kind.Bad_Header)
	// Huge 512 MiB arena_bytes on a tiny ~200 B file.
	intrinsics.unaligned_store((^u64le)(raw_data(mut)[doc_off + 24:]), u64le(512 * 1024 * 1024))
	_, err_dos := bstury.load_document(mut, {skip_crc = true})
	testing.expect_value(t, err_dos.kind, bstury.Error_Kind.Bad_Stream)

	// Forged huge `node_count` exceeding `len(tree_raw)` is rejected BEFORE allocating `nodes`.
	copy(mut, raw_blob)
	wr_u32(mut, doc_off + 8, 10_000_000)
	_, err_node_dos := bstury.load_document(mut, {skip_crc = true})
	testing.expect_value(t, err_node_dos.kind, bstury.Error_Kind.Bad_Stream)

	// Borrowed mode also rejects invalid UTF-8 and truncation cleanly without leaking.
	copy(mut, raw_blob)
	mut[hello_at] = 0xFF
	_, err_butf8 := bstury.load_document(mut, {skip_crc = true, borrow = true})
	testing.expect_value(t, err_butf8.kind, bstury.Error_Kind.Bad_Utf8)

	// C3: Limit errors carry typed `budget` and zero `doc_count` is `.Bad_Header`.
	_, err_cols_t := bstury.load_document(tab_blob, {limits = {max_cols = 2}})
	testing.expect_value(t, bstury.tape_error_of(err_cols_t), tape.Error(tape.Exceeded{kind = .Nodes}))
	copy(mut, raw_blob)
	wr_u32(mut, 12, 0)
	_, err_zero_docs := bstury.load_document(mut, {skip_crc = true})
	testing.expect_value(t, err_zero_docs.kind, bstury.Error_Kind.Bad_Header)
	// C4/D1: validate runs without heap allocations on valid uncompressed raw and tabular blobs.
	for blob in ([2][]u8{raw_blob, tab_blob}) {
		tr: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tr, context.allocator)
		defer mem.tracking_allocator_destroy(&tr)
		testing.expect_value(t, bstury.validate(blob, .Bstury, {}, mem.tracking_allocator(&tr)), tape.Error(nil))
		testing.expect_value(t, tr.total_allocation_count, 0)
	}
	// C5: same_text rejects OOB `.String` vs empty `.Bytes` key.
	oob_str := tape.Token{lo = 999, n = 5, kind = .String, role = .Key}
	empty_bk := tape.Token{lo = 0, n = 0, kind = .Bytes, role = .Key}
	testing.expect(t, !bstury.as().same_text(nil, oob_str, nil, empty_bk))
	// C6: save_document under nil_allocator returns Out_Of_Memory cleanly.
	_, err_oom := bstury.save_document(&jdoc, {}, mem.nil_allocator())
	testing.expect_value(t, err_oom.kind, bstury.Error_Kind.Out_Of_Memory)

	// Forged `OP_VAL_NUM_TEXT` containing non-number bytes (`1,"x":2`) is rejected on load.
	num_doc, _ := json.build(transmute([]u8)string(`{"n":123456789012345678901234567890}`))
	defer tape.destroy(&num_doc)
	nblob, _ := bstury.save_document(&num_doc, {exact_numbers = true})
	defer delete(nblob)
	nmut := make([]u8, len(nblob))
	defer delete(nmut)
	copy(nmut, nblob)
	found_num := false
	for i := 64; i + 10 <= len(nmut); i += 1 {
		if string(nmut[i : i + 10]) == "1234567890" {
			copy(nmut[i : i + 10], `1,"pwn":1 `)
			found_num = true
			break
		}
	}
	testing.expect(t, found_num)
	_, err_inj := bstury.load_document(nmut, {skip_crc = true})
	testing.expect_value(t, err_inj.kind, bstury.Error_Kind.Bad_Data)

	// Overlapping directory entries in a multi-doc container are rejected by `load_documents`.
	d0, _ := json.build(transmute([]u8)string(`{"a":1}`))
	defer tape.destroy(&d0)
	d1, _ := json.build(transmute([]u8)string(`{"b":2}`))
	defer tape.destroy(&d1)
	mdocs := [2]tape.Document{d0, d1}
	mblob, _ := bstury.save_documents(mdocs[:])
	defer delete(mblob)
	mmut := make([]u8, len(mblob))
	defer delete(mmut)
	copy(mmut, mblob)
	// Point directory entry 1 to the exact same block as entry 0.
	copy(mmut[64 + 16 : 64 + 32], mmut[64 : 64 + 16])
	_, err_overlap := bstury.load_documents(mmut, {skip_crc = true})
	testing.expect_value(t, err_overlap.kind, bstury.Error_Kind.Bad_Directory)

	// B033 C2: max_depth = max(u32) does not overflow signed int on wasm32.
	d_max, err_maxd := bstury.load_document(raw_blob, {limits = {max_depth = max(u32)}})
	testing.expect_value(t, err_maxd.kind, bstury.Error_Kind.None)
	bstury.destroy(&d_max)

	// B033 C5: invalid UTF-8 inside STREAM_SHEET view.bytes is rejected.
	sh_src_doc, _ := json.build(transmute([]u8)string(`[{"name":"Alice"}]`))
	defer tape.destroy(&sh_src_doc)
	xlsx_b, _, _ := sheet.write(&sh_src_doc, .Xlsx)
	defer delete(xlsx_b)
	sdoc, _ := sheet.build(xlsx_b, .Xlsx)
	defer tape.destroy(&sdoc)
	sh_blob, _ := bstury.save_document(&sdoc)
	defer delete(sh_blob)
	smut := make([]u8, len(sh_blob)); defer delete(smut); copy(smut, sh_blob)
	for i := 64; i + 6 <= len(smut); i += 1 {
		if string(smut[i:i+6]) == "Sheet1" { smut[i] = 0xFF; break }
	}
	_, err_sh_utf8 := bstury.load_document(smut, {skip_crc = true})
	testing.expect_value(t, err_sh_utf8.kind, bstury.Error_Kind.Bad_Utf8)

	// B033 C7: chained STREAM_MARKUP_NS scopes exceeding max_depth return .Limit even on a flat tree (depth 1).
	ns_doc, _ := json.build(transmute([]u8)string(`{"a":1,"b":2,"c":3}`))
	defer tape.destroy(&ns_doc)
	ns_blob, _ := bstury.save_document(&ns_doc)
	defer delete(ns_blob)
	ns_mut := make([dynamic]u8); defer delete(ns_mut); append(&ns_mut, ..ns_blob)
	// Insert a STREAM_MARKUP_NS (kind 8) descriptor (24 B) + 48 B padded payload (5 + 3*12 = 41 B).
	ns_hdr := int(rd_u64_c(ns_mut[:], 64))
	ns_sc := int(ns_mut[ns_hdr + 23])
	ns_tbl_end := ns_hdr + int((u64(64 + ns_sc * 24) + 7) & ~u64(7))
	ns_new_tbl_end := ns_hdr + int((u64(64 + (ns_sc + 1) * 24) + 7) & ~u64(7))
	ns_shift := ns_new_tbl_end - ns_tbl_end
	ns_pay: [48]u8
	ns_pay[1] = 3
	ns_scopes := [9]u32{0, 7, tape.NO_SCOPE, 1, 6, 0, 2, 5, 1}
	for sv, si in ns_scopes { wr_u32(ns_pay[:], 5 + si * 4, sv) }
	ns_entry: [24]u8
	ns_entry[0] = 8
	wr_u32(ns_entry[:], 8, 41); wr_u32(ns_entry[:], 16, 41)
	ns_out := make([dynamic]u8); defer delete(ns_out)
	append(&ns_out, ..ns_mut[:ns_hdr + 64 + ns_sc * 24])
	append(&ns_out, ..ns_entry[:])
	for len(ns_out) < ns_new_tbl_end { append(&ns_out, 0) }
	append(&ns_out, ..ns_mut[ns_tbl_end:])
	append(&ns_out, ..ns_pay[:])
	ns_out[ns_hdr + 23] = u8(ns_sc + 1)
	wr_u32(ns_out[:], 16, u32(len(ns_out)))
	wr_u32(ns_out[:], 72, u32(int(rd_u64_c(ns_mut[:], 72)) + ns_shift + 48))
	_, err_ns_only := bstury.load_document(ns_out[:], {skip_crc = true, limits = {max_depth = 2}})
	testing.expect_value(t, err_ns_only.kind, bstury.Error_Kind.Limit)
	testing.expect_value(t, err_ns_only.budget, tape.Budget_Kind.Depth)

	// B033 C8: splitting a 2-byte UTF-8 codepoint across adjacent string tokens is rejected.
	u2doc, _ := json.build(transmute([]u8)string(`["é","x"]`))
	defer tape.destroy(&u2doc)
	u2blob, _ := bstury.save_document(&u2doc)
	defer delete(u2blob)
	u2mut := make([]u8, len(u2blob)); defer delete(u2mut); copy(u2mut, u2blob)
	for i := 64; i + 3 <= len(u2mut); i += 1 {
		if u2mut[i] == 0x92 && u2mut[i+1] == 0x61 && u2mut[i+2] == 0x60 {
			u2mut[i+1], u2mut[i+2] = 0x60, 0x61
			break
		}
	}
	_, err_split := bstury.load_document(u2mut, {skip_crc = true})
	testing.expect_value(t, err_split.kind, bstury.Error_Kind.Bad_Utf8)

	// B034 C2: invalid save option enums return .Bad_Option.
	_, err_op1 := bstury.save_document(&jdoc, {origin_framing = bstury.Framing(99)})
	testing.expect_value(t, err_op1.kind, bstury.Error_Kind.Bad_Option)
	_, err_op2 := bstury.save_documents(mdocs[:], {compression = bstury.Compression(99)})
	testing.expect_value(t, err_op2.kind, bstury.Error_Kind.Bad_Option)

	// B034 C5: sanitized attribute name expanding past ATTRIBUTE_NAME_MAX returns .Bad_Data.
	big_attr := make([]u8, tape.ATTRIBUTE_NAME_MAX); defer delete(big_attr)
	for &b in big_attr { b = 0xFF }
	af_doc := tape.Document{src = big_attr, nodes = []tape.Node{{kind = .Null, role = .Value}}, facts = []tape.Fact{{lo = 0, n = u32(len(big_attr)), spelling = u16(len(big_attr)), node = 0, kind = .Attribute}}}
	_, err_attr_len := bstury.save_document(&af_doc)
	testing.expect_value(t, err_attr_len.kind, bstury.Error_Kind.Bad_Data)

	// B034 C7: out-of-range .Style fact returns .Bad_Data.
	st_doc := tape.Document{nodes = []tape.Node{{kind = .Null, role = .Value}}, facts = []tape.Fact{{node = 0, kind = .Style, value_at = u32(max(tape.Style)) + 1}}}
	_, err_style := bstury.save_document(&st_doc)
	testing.expect_value(t, err_style.kind, bstury.Error_Kind.Bad_Data)

	// B034 C11: Tabular_Ext with keys_lo/keys_n past len(keys) returns .Bad_Data without OOB.
	k11_tbl := [1]tape.Table{{node = tape.ROOT, keys_lo = 1, keys_n = 1}}
	k11_doc, _ := json.build(transmute([]u8)string(`[{}]`))
	defer tape.destroy(&k11_doc)
	k11_doc.ext, _ = tape.ext_make({format = tape.Tabular_Ext{tables = k11_tbl[:]}}, context.allocator)
	_, err_k11 := bstury.save_document(&k11_doc)
	testing.expect_value(t, err_k11.kind, bstury.Error_Kind.Bad_Data)

	// B034 C12: SPELLING_PLACED column key with lo == 0 returns .Bad_Data.
	p0_nodes := make([]tape.Node, 3)
	p0_nodes[0] = {n = 3, kind = .Array, role = .Value, spelling = 1}
	p0_nodes[1] = {n = 2, kind = .Object, role = .Value, spelling = 1}
	p0_nodes[2] = {kind = .Null, role = .Value}
	p0_keys := [1]tape.Token{{lo = 0, n = 0, kind = .String, role = .Key, spelling = tape.SPELLING_PLACED | tape.SPELLING_DECODE}}
	p0_tbl := [1]tape.Table{{node = tape.ROOT, keys_lo = 0, keys_n = 1, first_row = 1, width = 1}}
	p0_ext, _ := tape.ext_make({format = tape.Tabular_Ext{tables = p0_tbl[:], keys = p0_keys[:]}}, context.allocator)
	p0_doc := tape.Document{nodes = p0_nodes, ext = p0_ext, allocator = context.allocator}
	defer tape.destroy(&p0_doc)
	p0_b, err_p0 := bstury.save_document(&p0_doc)
	defer if len(p0_b) > 0 { delete(p0_b) }
	testing.expect_value(t, err_p0.kind, bstury.Error_Kind.Bad_Data)
}

@(test)
corruption_html_ext_and_attr_marks :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. DOC_FLAG_HTML_INFER without DOC_FLAG_HTML_EXT -> .Bad_Header.
	jdoc, _ := json.build(transmute([]u8)string(`{"a":1}`))
	defer tape.destroy(&jdoc)
	jblob, s1 := bstury.save_document(&jdoc)
	testing.expect_value(t, s1.kind, bstury.Error_Kind.None)
	defer delete(jblob)

	mut := make([]u8, len(jblob)); defer delete(mut); copy(mut, jblob)
	doc_off := int(rd_u64_c(mut, 64))
	wr_u32(mut, doc_off + 4, u32(1 << 19)) // DOC_FLAG_HTML_INFER only
	_, err_infer := bstury.load_document(mut, {skip_crc = true})
	testing.expect_value(t, err_infer.kind, bstury.Error_Kind.Bad_Header)

	// 1b. DOC_FLAG_HTML_SCRIPTING without DOC_FLAG_HTML_EXT -> .Bad_Header.
	wr_u32(mut, doc_off + 4, u32(1 << 20)) // DOC_FLAG_HTML_SCRIPTING only
	_, err_script := bstury.load_document(mut, {skip_crc = true})
	testing.expect_value(t, err_script.kind, bstury.Error_Kind.Bad_Header)

	// 2. DOC_FLAG_HTML_EXT combined with STREAM_TABULAR -> .Bad_Stream.
	cdoc, _ := dsv.build(transmute([]u8)string("a,b\n1,2\n"), .Csv, {format = tape.Dsv_Options{infer = true}})
	defer tape.destroy(&cdoc)
	tblob, s2 := bstury.save_document(&cdoc)
	testing.expect_value(t, s2.kind, bstury.Error_Kind.None)
	defer delete(tblob)

	tmut := make([]u8, len(tblob)); defer delete(tmut); copy(tmut, tblob)
	tdoc_off := int(rd_u64_c(tmut, 64))
	old_flags := u32(intrinsics.unaligned_load((^u32le)(raw_data(tmut)[tdoc_off + 4:])))
	wr_u32(tmut, tdoc_off + 4, old_flags | u32(1 << 18)) // DOC_FLAG_HTML_EXT
	_, err_h_tab := bstury.load_document(tmut, {skip_crc = true})
	testing.expect_value(t, err_h_tab.kind, bstury.Error_Kind.Bad_Stream)

	// 3. Attribute aflags reserved bits 1..3 set -> .Bad_Stream.
	attr_src := `k="v"`
	adoc := tape.Document{
		src     = transmute([]u8)attr_src,
		nodes   = []tape.Node{{n = 1, kind = .Object, role = .Value, spelling = 0}},
		facts   = []tape.Fact{{lo = 0, n = 5, spelling = 1, node = 0, kind = .Attribute}},
		present = {.Attribute},
	}
	ablob, s3 := bstury.save_document(&adoc)
	testing.expect_value(t, s3.kind, bstury.Error_Kind.None)
	defer delete(ablob)

	amut := make([]u8, len(ablob)); defer delete(amut); copy(amut, ablob)
	adoc_off := int(rd_u64_c(amut, 64))
	ns := int(amut[adoc_off + 23])
	cur := adoc_off + int((u64(64 + ns * 24) + 7) & ~u64(7))
	facts_off := -1
	for i in 0 ..< ns {
		e_at := adoc_off + 64 + i * 24
		kb := amut[e_at]
		slen := int(rd_u64_c(amut, e_at + 16))
		if kb == 7 { // Stream_Kind.Facts
			facts_off = cur
			break
		}
		cur += int((u64(slen) + 7) & ~u64(7))
	}
	testing.expect(t, facts_off >= 0)
	// Facts layout: [fact_count:u32][slab_len:u64][kind:u8][node_varint:u8][aflags:u8]...
	amut[facts_off + 12 + 2] = 0x02 // reserved bit 1
	_, err_aflags := bstury.load_document(amut, {skip_crc = true})
	testing.expect_value(t, err_aflags.kind, bstury.Error_Kind.Bad_Stream)

	// 4. `fetch_rows` rejects tabular blobs with extra metadata streams (`Facts`, valid or corrupt).
	fdoc, fberr := dsv.build(transmute([]u8)string("a,b\n1,2\n"), .Csv, {format = tape.Dsv_Options{infer = true}})
	testing.expect_value(t, fberr, nil)
	defer tape.destroy(&fdoc)
	fsrc := "a,b\n1,2\n# trailing note\n"
	orig_src := fdoc.src
	orig_facts := fdoc.facts
	orig_present := fdoc.present
	note_lo := u64(8)
	note_n := u32(len("# trailing note"))
	manual_facts := [1]tape.Fact{{lo = note_lo, n = note_n, node = 0, kind = .Comment}}
	fdoc.src = transmute([]u8)fsrc
	fdoc.facts = manual_facts[:]
	fdoc.present = {.Comment}
	fblob, s4 := bstury.save_document(&fdoc, {compression = .None})
	fdoc.src = orig_src
	fdoc.facts = orig_facts
	fdoc.present = orig_present
	testing.expect_value(t, s4.kind, bstury.Error_Kind.None)
	defer delete(fblob)

	refs := [1]u32{0}
	_, ferr_valid := bstury.fetch_rows(fblob, refs[:])
	testing.expect_value(t, ferr_valid.kind, bstury.Error_Kind.Unsupported)

	// Corrupt the `Facts` stream inside the tabular blob: `fetch_rows` must still refuse it (never bypass validation).
	fmut := make([]u8, len(fblob)); defer delete(fmut); copy(fmut, fblob)
	fdoc_off := int(rd_u64_c(fmut, 64))
	fns := int(fmut[fdoc_off + 23])
	fcur := fdoc_off + int((u64(64 + fns * 24) + 7) & ~u64(7))
	ffacts_off := -1
	for i in 0 ..< fns {
		e_at := fdoc_off + 64 + i * 24
		kb := fmut[e_at]
		slen := int(rd_u64_c(fmut, e_at + 16))
		if kb == 7 { // Stream_Kind.Facts
			ffacts_off = fcur
			break
		}
		fcur += int((u64(slen) + 7) & ~u64(7))
	}
	testing.expect(t, ffacts_off >= 0)
	fmut[ffacts_off + 12] = 0xFF // invalid fact kind
	_, ferr_corrupt := bstury.fetch_rows(fmut, refs[:])
	testing.expect(t, ferr_corrupt.kind != .None)
}
