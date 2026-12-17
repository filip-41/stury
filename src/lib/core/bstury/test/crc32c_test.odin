package bstury_test

import "base:intrinsics"
import "core:testing"
import "stury:formats/json"
import "stury:lib/core/bstury"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

@(private = "file")
ref_crc32c :: proc "contextless" (data: []u8) -> u32 {
	c := u32(0xFFFF_FFFF)
	for b in data {
		c ~= u32(b)
		for _ in 0 ..< 8 {
			if c & 1 != 0 {
				c = (c >> 1) ~ 0x82F6_3B78
			} else {
				c >>= 1
			}
		}
	}
	return ~c
}

@(private = "file")
rd_u32 :: proc "contextless" (b: []u8, at: int) -> u32 {
	return u32(intrinsics.unaligned_load((^u32le)(raw_data(b)[at:])))
}

@(private = "file")
rd_u64 :: proc "contextless" (b: []u8, at: int) -> u64 {
	return u64(intrinsics.unaligned_load((^u64le)(raw_data(b)[at:])))
}

@(test)
crc32c_small_and_large_payloads :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Reference sanity check on the canonical Castagnoli vector "123456789" == 0xE3069283.
	testing.expect_value(t, ref_crc32c(transmute([]u8)string("123456789")), u32(0xE306_9283))

	// Exercise both single-lane (< 6144 B) and 6-way parallel (>= 6144 B, varying tails)
	// hardware CRC-32C paths via real saved `.bstury` containers, comparing stored CRCs to `ref_crc32c`.
	sizes := [?]int{16, 127, 2900, 3072, 6100, 6143, 6144, 6145, 6200, 9999, 16385, 65537}
	for sz in sizes {
		buf := make([]u8, sz + 2)
		defer delete(buf)
		buf[0] = '"'
		for i in 0 ..< sz {
			buf[1 + i] = u8('a' + (i * 7 + 3) % 26)
		}
		buf[sz + 1] = '"'

		doc, berr := json.build(buf)
		testing.expect_value(t, berr, tape.Error(nil))
		defer tape.destroy(&doc)

		blob, serr := bstury.save_document(&doc)
		testing.expect_value(t, serr.kind, bstury.Error_Kind.None)
		defer delete(blob)

		// Verify file header CRC at bytes [28..32) (computed with bytes [28..32) zeroed).
		hdr_copy: [64]u8
		copy(hdr_copy[:], blob[:64])
		hdr_copy[28] = 0
		hdr_copy[29] = 0
		hdr_copy[30] = 0
		hdr_copy[31] = 0
		testing.expect_value(t, rd_u32(blob, 28), ref_crc32c(hdr_copy[:]))

		// Verify document block CRC at `doc_off + 0` over `blob[doc_off+4 : doc_off+doc_len]`.
		// Directory starts immediately after the 64-byte file header.
		doc_off := int(rd_u64(blob, 64))
		doc_len := int(rd_u64(blob, 72))
		want_doc_crc := ref_crc32c(blob[doc_off + 4 : doc_off + doc_len])
		testing.expect_value(t, rd_u32(blob, doc_off), want_doc_crc)

		// Verify load succeeds with CRC check on.
		loaded, lerr := bstury.load_document(blob)
		testing.expect_value(t, lerr.kind, bstury.Error_Kind.None)
		defer bstury.destroy_loaded(&loaded)
	}
}
