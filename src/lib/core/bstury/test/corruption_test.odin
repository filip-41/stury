package bstury_test

import "base:intrinsics"
import "core:testing"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:lib/core/bstury"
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
	for n in 0 ..< len(raw_blob) {
		loaded, err := bstury.load_document(raw_blob[:n])
		if err.kind == .None {
			bstury.destroy_loaded(&loaded)
		}
		testing.expect(t, err.kind != .None)
	}
	for n in 0 ..< len(tab_blob) {
		loaded, err := bstury.load_document(tab_blob[:n])
		if err.kind == .None {
			bstury.destroy_loaded(&loaded)
		}
		testing.expect(t, err.kind != .None)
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
	// Locate "hello" inside `mut` and overwrite with invalid UTF-8 0xFF 0xFE.
	found_hello := false
	for i := 64; i + 5 <= len(mut); i += 1 {
		if string(mut[i : i + 5]) == "hello" {
			mut[i] = 0xFF
			mut[i + 1] = 0xFE
			found_hello = true
			break
		}
	}
	testing.expect(t, found_hello)
	loaded_bad_utf8, err_utf8 := bstury.load_document(mut, {skip_crc = true})
	if err_utf8.kind == .None {
		bstury.destroy_loaded(&loaded_bad_utf8)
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
	testing.expect_value(t, err_unaligned.kind, bstury.Error_Kind.Limit)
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
	for i := 64; i + 5 <= len(mut); i += 1 {
		if string(mut[i : i + 5]) == "hello" {
			mut[i] = 0xFF
			break
		}
	}
	_, err_butf8 := bstury.load_document(mut, {skip_crc = true, borrow = true})
	testing.expect_value(t, err_butf8.kind, bstury.Error_Kind.Bad_Utf8)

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
}
