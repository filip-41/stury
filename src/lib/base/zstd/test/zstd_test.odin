package zstd_tests

import "base:runtime"
import "core:bytes"
import "core:mem"
import "core:testing"
import "stury:lib/base/zstd"
import testkit "stury:testkit/util"

// Reference vectors produced by Yann Collet's Zstandard CLI v1.5.7 with `--check`.

// "" (-3 --check)
@(private = "file", rodata)
ZSTD_EMPTY := [?]u8{0x28, 0xb5, 0x2f, 0xfd, 0x24, 0x00, 0x01, 0x00, 0x00, 0x99, 0xe9, 0xd8, 0x51}

// "hello, stury zstd!" (-3 --check)
@(private = "file", rodata)
ZSTD_HELLO := [?]u8{
	0x28, 0xb5, 0x2f, 0xfd, 0x24, 0x12, 0x91, 0x00, 0x00, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0x2c, 0x20,
	0x73, 0x74, 0x75, 0x72, 0x79, 0x20, 0x7a, 0x73, 0x74, 0x64, 0x21, 0x56, 0xc6, 0x25, 0xfb,
}

// 319-byte JSON payload (-19 --check, exercises 2-byte FCS + 256 rule and compressed sequences)
@(private = "file", rodata)
ZSTD_JSON_319 := [?]u8{
	0x28, 0xb5, 0x2f, 0xfd, 0x64, 0x3f, 0x00, 0xbd, 0x01, 0x00, 0xc4, 0x02, 0x7b, 0x22, 0x6b, 0x22,
	0x3a, 0x22, 0x76, 0x61, 0x6c, 0x75, 0x65, 0x5f, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
	0x38, 0x39, 0x22, 0x2c, 0x22, 0x6e, 0x22, 0x3a, 0x2c, 0x22, 0x6f, 0x6b, 0x22, 0x3a, 0x74, 0x72,
	0x75, 0x65, 0x7d, 0x0a, 0x65, 0x6e, 0x64, 0x21, 0x02, 0x00, 0x0b, 0x50, 0xa9, 0x84, 0x08, 0xd3,
	0x09, 0x37, 0xdc, 0xe3, 0x8b,
}

// Stdin streaming mode (no FCS, Window_Descriptor present, -3 --check)
@(private = "file", rodata)
ZSTD_STREAM_NO_FCS := [?]u8{
	0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x58, 0x5d, 0x01, 0x00, 0x24, 0x02, 0x61, 0x6c, 0x70, 0x68, 0x61,
	0x2c, 0x62, 0x65, 0x74, 0x61, 0x2c, 0x67, 0x61, 0x6d, 0x6d, 0x61, 0x2c, 0x64, 0x65, 0x6c, 0x74,
	0x61, 0x2c, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x0a, 0x01, 0x00, 0x5a,
	0xa9, 0xfc, 0xea, 0x09, 0x5c, 0xb1, 0x19, 0x04,
}

// 50,000 copies of 'Q' in stdin streaming mode (no FCS, -3 --check)
@(private = "file", rodata)
ZSTD_RLE_50K_NO_FCS := [?]u8{
	0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x58, 0x55, 0x00, 0x00, 0x10, 0x51, 0x51, 0x01, 0x00, 0x4b, 0x43,
	0x1d, 0x60, 0x01, 0x31, 0x72, 0xe0, 0xf8,
}

// 2,537-byte varied JSON compressed with -19 --check (4-stream Huffman + FSE weights + FSE sequences)
@(private = "file", rodata)
ZSTD_4STREAM_L19 := [?]u8{
	0x28, 0xb5, 0x2f, 0xfd, 0x64, 0xe9, 0x08, 0x6d, 0x0b, 0x00, 0x06, 0x50, 0x2f, 0x1d, 0x40, 0x73,
	0x73, 0x0c, 0x45, 0x41, 0xff, 0x7e, 0x0e, 0xc5, 0xf2, 0x8d, 0xc4, 0x18, 0xc6, 0xac, 0x09, 0x91,
	0x22, 0xb7, 0xcc, 0x94, 0xfb, 0x9f, 0x9c, 0x67, 0xba, 0x02, 0x13, 0x32, 0x00, 0x26, 0x00, 0x20,
	0x00, 0x99, 0xc2, 0x43, 0x49, 0x50, 0x25, 0x52, 0x93, 0x04, 0x42, 0x69, 0x28, 0x26, 0x50, 0x97,
	0x28, 0xa1, 0x22, 0x96, 0x48, 0x32, 0x28, 0xc7, 0x81, 0x41, 0x99, 0x28, 0x68, 0x41, 0x58, 0xcf,
	0x52, 0x4c, 0x90, 0x35, 0x58, 0x8c, 0xb2, 0x9e, 0x25, 0x41, 0x13, 0x65, 0x0d, 0xd8, 0xb3, 0x10,
	0x8c, 0xa5, 0x09, 0xbb, 0x6f, 0xaa, 0xaa, 0x89, 0x99, 0x99, 0xae, 0xb5, 0xb6, 0x0e, 0xfa, 0x88,
	0xe8, 0xbc, 0xf9, 0x7f, 0xde, 0xf1, 0xda, 0x06, 0x6c, 0x98, 0xc3, 0x9e, 0x05, 0x49, 0xd1, 0x61,
	0x5a, 0x83, 0x15, 0x60, 0x4a, 0x11, 0x21, 0x14, 0x26, 0x5e, 0xe7, 0xa7, 0xcc, 0xb7, 0x53, 0xd5,
	0x25, 0x73, 0xcb, 0x5c, 0x87, 0xad, 0xa9, 0xdf, 0x11, 0xb3, 0x39, 0xff, 0xf6, 0xda, 0x5e, 0xdb,
	0x46, 0x7d, 0xef, 0x59, 0xd3, 0x39, 0xe7, 0xde, 0x6e, 0x80, 0x4d, 0xae, 0x83, 0xf8, 0x1c, 0xf3,
	0x1e, 0xef, 0xda, 0xd3, 0x63, 0x2e, 0xba, 0xa3, 0x7e, 0x7f, 0xb5, 0xf1, 0x6f, 0xc9, 0xae, 0xdb,
	0xfc, 0xb3, 0xf6, 0x90, 0x1d, 0x11, 0xdd, 0xdf, 0xaf, 0x0f, 0x80, 0x84, 0xa8, 0x31, 0xc0, 0x3c,
	0xfb, 0xff, 0x06, 0x30, 0x2d, 0xb3, 0x30, 0x0f, 0x12, 0x50, 0x10, 0x40, 0x30, 0x80, 0xa4, 0xa8,
	0xf0, 0x39, 0x6a, 0xc4, 0x6a, 0x95, 0x72, 0x35, 0x10, 0xa4, 0xf9, 0xda, 0x93, 0x88, 0xd9, 0x6b,
	0x25, 0x33, 0x32, 0xb8, 0x45, 0xf2, 0x7c, 0xc0, 0x2a, 0x1c, 0x43, 0x66, 0x0c, 0x5c, 0x45, 0x98,
	0xc5, 0x4d, 0x7f, 0x9f, 0x79, 0x30, 0x7d, 0x71, 0x13, 0x8f, 0xd2, 0xf3, 0xf3, 0x29, 0x9c, 0x5e,
	0xc5, 0x0f, 0x67, 0xf4, 0xc6, 0x36, 0x25, 0x72, 0x58, 0x61, 0xe3, 0x9e, 0x6b, 0x87, 0x79, 0x59,
	0x4d, 0x2e, 0x70, 0xd5, 0x23, 0x3f, 0x29, 0xdc, 0x3b, 0x02, 0xc9, 0xc6, 0xed, 0xfa, 0x5b, 0x56,
	0xc8, 0x09, 0xf5, 0x62, 0x0f, 0x41, 0x43, 0x2d, 0xc6, 0x9b, 0x42, 0x3b, 0x67, 0xd5, 0xff, 0x45,
	0xbf, 0x42, 0x33, 0x81, 0xaf, 0xf6, 0x5e, 0x65, 0xf4, 0xaa, 0xbc, 0xe2, 0xb3, 0x27, 0xae, 0xe3,
	0xc6, 0xc7, 0xf4, 0x21, 0x56, 0x6c, 0x0b, 0x76, 0x10, 0xda, 0x2b, 0x65, 0xfe, 0x40, 0x37, 0x43,
	0xd6, 0x98, 0xb9, 0x8f, 0x21, 0x6d, 0x1f, 0x79, 0xda, 0xb8, 0x0b, 0x01, 0xc5, 0x7c, 0xb3, 0x10,
	0x75, 0x0c, 0x76, 0x69, 0x00, 0x54, 0x05, 0xe1, 0xa8, 0x83, 0x58,
}

@(test)
zstd_reference_vectors_decode_exact :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Empty frame.
	{
		src := ZSTD_EMPTY
		got, err := zstd.decompress(src[:])
		testing.expect_value(t, err, zstd.Error.None)
		defer delete(got)
		testing.expect_value(t, len(got), 0)
	}

	// 2. Tiny raw frame with checksum.
	{
		src := ZSTD_HELLO
		got, err := zstd.decompress(src[:])
		testing.expect_value(t, err, zstd.Error.None)
		defer delete(got)
		testing.expect_value(t, string(got), "hello, stury zstd!")
	}

	// 3. 319-byte JSON frame (2-byte FCS + 256 rule, compressed sequences).
	{
		src := ZSTD_JSON_319
		got, err := zstd.decompress(src[:])
		testing.expect_value(t, err, zstd.Error.None)
		defer delete(got)
		want := make([dynamic]u8)
		defer delete(want)
		for _ in 0 ..< 7 {
			append(&want, ..transmute([]u8)string("{\"k\":\"value_0123456789\",\"n\":12345,\"ok\":true}\n"))
		}
		append(&want, ..transmute([]u8)string("end!"))
		testing.expect(t, bytes.equal(got, want[:]))
	}

	// 4. Stdin streaming frame (no FCS, window descriptor).
	{
		src := ZSTD_STREAM_NO_FCS
		got, err := zstd.decompress(src[:])
		testing.expect_value(t, err, zstd.Error.None)
		defer delete(got)
		want := make([dynamic]u8)
		defer delete(want)
		for _ in 0 ..< 40 {
			append(&want, ..transmute([]u8)string("alpha,beta,gamma,delta,0123456789\n"))
		}
		testing.expect(t, bytes.equal(got, want[:]))
	}

	// 5. 50,000-byte RLE frame (no FCS).
	{
		src := ZSTD_RLE_50K_NO_FCS
		got, err := zstd.decompress(src[:])
		testing.expect_value(t, err, zstd.Error.None)
		defer delete(got)
		testing.expect_value(t, len(got), 50_000)
		all_q := true
		for b in got {
			if b != 'Q' { all_q = false; break }
		}
		testing.expect(t, all_q)
	}

	// 6. 4-stream Huffman + FSE-compressed weights + FSE sequences (-19 --check).
	{
		src := ZSTD_4STREAM_L19
		got, err := zstd.decompress(src[:])
		testing.expect_value(t, err, zstd.Error.None)
		defer delete(got)
		testing.expect_value(t, len(got), 2537)
		testing.expect(t, bytes.has_prefix(got, transmute([]u8)string("{\"id\":0,\"user\":\"u0\",\"msg\":\"The quick brown fox #0 jumps over lazy dog 0!\",\"score\":0.0}\n")))
		testing.expect(t, bytes.has_suffix(got, transmute([]u8)string("{\"id\":27,\"user\":\"u10\",\"msg\":\"The quick brown fox #5 jumps over lazy dog 189!\",\"score\":33.75}\n")))
	}
}

@(test)
zstd_multiframe_and_skippable_frames :: proc(t: ^testing.T) {
	testkit.deadline(t)
	stream := make([dynamic]u8)
	defer delete(stream)

	// Skippable frame (magic 0x184D2A53, 5 payload bytes) + ZSTD_HELLO + empty frame + ZSTD_HELLO.
	append(&stream, 0x53, 0x2a, 0x4d, 0x18, 0x05, 0x00, 0x00, 0x00, 's', 'k', 'i', 'p', '!')
	h := ZSTD_HELLO
	e := ZSTD_EMPTY
	append(&stream, ..h[:])
	append(&stream, ..e[:])
	append(&stream, ..h[:])

	got, err := zstd.decompress(stream[:])
	testing.expect_value(t, err, zstd.Error.None)
	defer delete(got)
	testing.expect_value(t, string(got), "hello, stury zstd!hello, stury zstd!")

	// `decompress_exact` matches exact size and rejects wrong expected size.
	exact_buf := make([dynamic]u8)
	defer delete(exact_buf)
	testing.expect_value(t, zstd.decompress_exact_with(nil, stream[:], len("hello, stury zstd!") * 2, &exact_buf), zstd.Error.None)
	testing.expect_value(t, string(exact_buf[:]), "hello, stury zstd!hello, stury zstd!")
	testing.expect_value(t, zstd.decompress_exact_with(nil, stream[:], 10, &exact_buf), zstd.Error.Output_Limit_Exceeded)
	testing.expect_value(t, zstd.decompress_exact_with(nil, stream[:], 999, &exact_buf), zstd.Error.Content_Size_Mismatch)
}

@(test)
zstd_bomb_and_limit_protection :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a compact ~800-byte streaming ZSTD RLE bomb expanding to 200 * 128 KiB = 25 MiB (NO FCS!).
	bomb := make([dynamic]u8)
	defer delete(bomb)
	// Magic + FHD(0x00: no single_segment, no checksum, no dict, no FCS) + Window_Descriptor(0x58 = 16 MiB).
	append(&bomb, 0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x58)
	for i in 0 ..< 200 {
		last := u32(1) if i == 199 else u32(0)
		// Block_Type = 1 (RLE), Block_Size = 128 KiB (131072).
		bh := last | (u32(1) << 1) | (u32(128 * 1024) << 3)
		append(&bomb, u8(bh), u8(bh >> 8), u8(bh >> 16), 'X')
	}

	// Output cap (1 MiB) stops bomb cleanly without leaking or allocating 25 MiB.
	out, err := zstd.decompress(bomb[:], {max_output_size = 1 << 20})
	testing.expect_value(t, err, zstd.Error.Output_Limit_Exceeded)
	testing.expect_value(t, len(out), 0)

	// Expansion ratio cap also rejects bomb.
	out2, err2 := zstd.decompress(bomb[:], {max_ratio = 200})
	testing.expect_value(t, err2, zstd.Error.Output_Limit_Exceeded)
	testing.expect_value(t, len(out2), 0)

	// Window size cap rejects Window_Descriptor > max_window_size immediately.
	out3, err3 := zstd.decompress(bomb[:], {max_window_size = 1 << 20})
	testing.expect_value(t, err3, zstd.Error.Window_Too_Large)
	testing.expect_value(t, len(out3), 0)
}

@(test)
zstd_adversarial_and_corrupt_inputs :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Empty and bad magic.
	{
		_, e0 := zstd.decompress(nil)
		testing.expect_value(t, e0, zstd.Error.Truncated_Input)
		bad := [?]u8{0x00, 0x01, 0x02, 0x03}
		_, e1 := zstd.decompress(bad[:])
		testing.expect_value(t, e1, zstd.Error.Bad_Magic)
	}

	// 2. Every proper prefix of a real compressed frame must fail cleanly without panic or leak.
	{
		src := ZSTD_4STREAM_L19
		for cut in 0 ..< len(src) {
			out, err := zstd.decompress(src[:cut], {max_output_size = 64 * 1024})
			testing.expectf(t, err != .None, "cut=%d unexpectedly succeeded", cut)
			delete(out)
		}
	}

	// 3. Corrupted checksum must fail with .Checksum_Mismatch.
	{
		mut := ZSTD_HELLO
		mut[len(mut) - 1] ~= 0x01
		out, err := zstd.decompress(mut[:])
		testing.expect_value(t, err, zstd.Error.Checksum_Mismatch)
		delete(out)
	}

	// 4. Reserved/unused header bits must fail with .Malformed_Header.
	{
		mut := ZSTD_HELLO
		mut[4] |= 0x08 // Reserved_Bit
		out, err := zstd.decompress(mut[:])
		testing.expect_value(t, err, zstd.Error.Malformed_Header)
		delete(out)
	}

	// 5. Non-zero Dictionary_ID must fail cleanly with .Unsupported_Dictionary.
	{
		dict_frame := [?]u8{0x28, 0xb5, 0x2f, 0xfd, 0x21, 0x42, 0x00, 0x01, 0x00, 0x00}
		out, err := zstd.decompress(dict_frame[:])
		testing.expect_value(t, err, zstd.Error.Unsupported_Dictionary)
		delete(out)
	}

	// 6. Reserved block type 3 must fail cleanly with .Malformed_Block.
	{
		res_blk := [?]u8{0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x04, 0x07, 0x00, 0x00}
		out, err := zstd.decompress(res_blk[:])
		testing.expect_value(t, err, zstd.Error.Malformed_Block)
		delete(out)
	}

	// 7. Declared FCS mismatch: larger FCS fails with .Content_Size_Mismatch; smaller Single_Segment FCS fails .Malformed_Block.
	{
		mut := ZSTD_HELLO
		mut[5] = 0x14 // says 20 bytes instead of 18
		out, err := zstd.decompress(mut[:])
		testing.expect_value(t, err, zstd.Error.Content_Size_Mismatch)
		delete(out)

		mut2 := ZSTD_HELLO
		mut2[5] = 0x10 // says 16 bytes -> window_size=16 < 18-byte block
		out2, err2 := zstd.decompress(mut2[:])
		testing.expect_value(t, err2, zstd.Error.Malformed_Block)
		delete(out2)
	}
}

@(test)
test_zstd_zero_limit_unused_bit_and_decoder_reuse :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. decompress_exact(..., expected_size = 0) MUST reject a non-empty frame with .Output_Limit_Exceeded.
	{
		dst := make([dynamic]u8)
		defer delete(dst)
		err := zstd.decompress_exact_with(nil, ZSTD_HELLO[:], 0, &dst)
		testing.expect_value(t, err, zstd.Error.Output_Limit_Exceeded)
		testing.expect_value(t, len(dst), 0)

		// Also reject an RLE bomb with no FCS declared when expected_size == 0.
		rle_bomb := [?]u8{
			0x28, 0xB5, 0x2F, 0xFD,
			0x00, // FHD: no FCS, window descriptor present
			0x00, // WD: 1 KiB window
			0x03 | (0x08 << 3), 0x00, 0x00, // last_block=1, type=RLE (1), size=8
			0x41, // 'A'
		}
		err_b := zstd.decompress_exact_with(nil, rle_bomb[:], 0, &dst)
		testing.expect_value(t, err_b, zstd.Error.Output_Limit_Exceeded)
		testing.expect_value(t, len(dst), 0)
	}

	// 2. max_total saturation when dst already has bytes and max_output_size is near max(u64).
	{
		dst := make([dynamic]u8)
		defer delete(dst)
		append(&dst, 'X', 'Y', 'Z')
		err := zstd.decompress_into(&dst, ZSTD_HELLO[:], {max_output_size = max(u64) - 1})
		testing.expect_value(t, err, zstd.Error.None)
		testing.expect_value(t, string(dst[:3]), "XYZ")
		testing.expect_value(t, len(dst), 3 + 18)
	}

	// 3. RFC 8878 Unused_Bit (bit 4) must be ignored by decoders, while Reserved_Bit (bit 3) is rejected.
	{
		mut := ZSTD_HELLO
		mut[4] |= 0x10 // Unused_Bit
		out, err := zstd.decompress(mut[:])
		defer delete(out)
		testing.expect_value(t, err, zstd.Error.None)
		testing.expect_value(t, string(out), "hello, stury zstd!")
	}

	// 4. Compressed_Block larger than max_block_out (window_size) must be rejected with .Malformed_Block.
	{
		// Single_Segment=1, fcs=4 (window_size=4 -> max_block_out=4), Compressed_Block size=5.
		bad_cblk := [?]u8{
			0x28, 0xB5, 0x2F, 0xFD,
			0x20, 0x04,
			0x05 | (5 << 3), 0x00, 0x00,
			0x00, 0x00, 0x00, 0x00, 0x00,
		}
		out, err := zstd.decompress(bad_cblk[:])
		defer delete(out)
		testing.expect_value(t, err, zstd.Error.Malformed_Block)
	}

	// 5. Reusable Decoder across multiple frames & decompress_exact calls.
	{
		dec, derr := zstd.decoder_init()
		testing.expect_value(t, derr, zstd.Error.None)
		defer zstd.decoder_destroy(&dec)

		dst := make([dynamic]u8)
		defer delete(dst)
		for _ in 0 ..< 4 {
			err := zstd.decoder_decompress_exact(&dec, ZSTD_HELLO[:], 18, &dst)
			testing.expect_value(t, err, zstd.Error.None)
			testing.expect_value(t, string(dst[:]), "hello, stury zstd!")
		}
	}
}

@(test)
zstd_xxh64_boundaries_overlaps_and_1stream_huffman :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. XXH64 checksum boundaries across 31, 32, 33, 40, 44, 47 bytes (zstd v1.5.7 -1 --check).
	RAW_CHK_31 := [?]u8{0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x48, 0xf9, 0x00, 0x00, 0x0d, 0x32, 0x57, 0x7c, 0xa1, 0xc6, 0xeb, 0x10, 0x35, 0x5a, 0x7f, 0xa4, 0xc9, 0xee, 0x13, 0x38, 0x5d, 0x82, 0xa7, 0xcc, 0xf1, 0x16, 0x3b, 0x60, 0x85, 0xaa, 0xcf, 0xf4, 0x19, 0x3e, 0x63, 0xb1, 0x67, 0x01, 0xa2}
	RAW_CHK_32 := [?]u8{0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x48, 0x01, 0x01, 0x00, 0x0d, 0x32, 0x57, 0x7c, 0xa1, 0xc6, 0xeb, 0x10, 0x35, 0x5a, 0x7f, 0xa4, 0xc9, 0xee, 0x13, 0x38, 0x5d, 0x82, 0xa7, 0xcc, 0xf1, 0x16, 0x3b, 0x60, 0x85, 0xaa, 0xcf, 0xf4, 0x19, 0x3e, 0x63, 0x88, 0x72, 0x9c, 0xee, 0xae}
	RAW_CHK_33 := [?]u8{0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x48, 0x09, 0x01, 0x00, 0x0d, 0x32, 0x57, 0x7c, 0xa1, 0xc6, 0xeb, 0x10, 0x35, 0x5a, 0x7f, 0xa4, 0xc9, 0xee, 0x13, 0x38, 0x5d, 0x82, 0xa7, 0xcc, 0xf1, 0x16, 0x3b, 0x60, 0x85, 0xaa, 0xcf, 0xf4, 0x19, 0x3e, 0x63, 0x88, 0xad, 0xba, 0x0a, 0x2e, 0x2e}
	RAW_CHK_40 := [?]u8{0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x48, 0x41, 0x01, 0x00, 0x0d, 0x32, 0x57, 0x7c, 0xa1, 0xc6, 0xeb, 0x10, 0x35, 0x5a, 0x7f, 0xa4, 0xc9, 0xee, 0x13, 0x38, 0x5d, 0x82, 0xa7, 0xcc, 0xf1, 0x16, 0x3b, 0x60, 0x85, 0xaa, 0xcf, 0xf4, 0x19, 0x3e, 0x63, 0x88, 0xad, 0xd2, 0xf7, 0x1c, 0x41, 0x66, 0x8b, 0xb0, 0x50, 0xe8, 0xb2, 0x02}
	RAW_CHK_44 := [?]u8{0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x48, 0x61, 0x01, 0x00, 0x0d, 0x32, 0x57, 0x7c, 0xa1, 0xc6, 0xeb, 0x10, 0x35, 0x5a, 0x7f, 0xa4, 0xc9, 0xee, 0x13, 0x38, 0x5d, 0x82, 0xa7, 0xcc, 0xf1, 0x16, 0x3b, 0x60, 0x85, 0xaa, 0xcf, 0xf4, 0x19, 0x3e, 0x63, 0x88, 0xad, 0xd2, 0xf7, 0x1c, 0x41, 0x66, 0x8b, 0xb0, 0xd5, 0xfa, 0x1f, 0x44, 0x96, 0xfa, 0x72, 0xfb}
	RAW_CHK_47 := [?]u8{0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x48, 0x79, 0x01, 0x00, 0x0d, 0x32, 0x57, 0x7c, 0xa1, 0xc6, 0xeb, 0x10, 0x35, 0x5a, 0x7f, 0xa4, 0xc9, 0xee, 0x13, 0x38, 0x5d, 0x82, 0xa7, 0xcc, 0xf1, 0x16, 0x3b, 0x60, 0x85, 0xaa, 0xcf, 0xf4, 0x19, 0x3e, 0x63, 0x88, 0xad, 0xd2, 0xf7, 0x1c, 0x41, 0x66, 0x8b, 0xb0, 0xd5, 0xfa, 0x1f, 0x44, 0x69, 0x8e, 0xb3, 0x76, 0xdf, 0x56, 0x43}

	chk_cases := [?]struct {
		frame: []u8,
		n:     int,
	}{
		{RAW_CHK_31[:], 31},
		{RAW_CHK_32[:], 32},
		{RAW_CHK_33[:], 33},
		{RAW_CHK_40[:], 40},
		{RAW_CHK_44[:], 44},
		{RAW_CHK_47[:], 47},
	}
	for tc in chk_cases {
		got, err := zstd.decompress(tc.frame)
		testing.expect_value(t, err, zstd.Error.None)
		defer delete(got)
		testing.expect_value(t, len(got), tc.n)
		for i in 0 ..< tc.n {
			testing.expect_value(t, got[i], u8((i * 37 + 13) & 0xFF))
		}
	}

	// 2. Overlapping match periods (2, 3, 7, 8, 16, 17) decoded both one-shot and into exact-capacity buffer (0 slack).
	OVERLAP_PAT := [?]u8{
		0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x58, 0x25, 0x02, 0x00, 0x64, 0x02, 0x41, 0x42, 0x58, 0x59, 0x5a,
		0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x30, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
		0x69, 0x6a, 0x6b, 0x6c, 0x6d, 0x6e, 0x6f, 0x70, 0x38, 0x39, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46,
		0x47, 0x08, 0x00, 0x40, 0x34, 0xd5, 0xed, 0x11, 0x2f, 0xd0, 0x32, 0x53, 0xdd, 0x9a, 0x95, 0x82,
		0xad, 0xe5, 0x5e, 0x2a, 0x15, 0xd5, 0x98, 0xe8, 0xd4, 0x71, 0x92, 0xea, 0xb0, 0x23, 0x82, 0xee,
		0x59,
	}
	want_ov := make([dynamic]u8)
	defer delete(want_ov)
	for _ in 0 ..< 150 { append(&want_ov, 'A', 'B') }
	for _ in 0 ..< 100 { append(&want_ov, 'X', 'Y', 'Z') }
	for _ in 0 ..< 50  { append(&want_ov, ..transmute([]u8)string("1234567")) }
	for _ in 0 ..< 40  { append(&want_ov, ..transmute([]u8)string("01234567")) }
	for _ in 0 ..< 20  { append(&want_ov, ..transmute([]u8)string("abcdefghijklmnop")) }
	for _ in 0 ..< 20  { append(&want_ov, ..transmute([]u8)string("0123456789ABCDEFG")) }

	got_ov, err_ov := zstd.decompress(OVERLAP_PAT[:])
	testing.expect_value(t, err_ov, zstd.Error.None)
	defer delete(got_ov)
	testing.expect(t, bytes.equal(got_ov, want_ov[:]))

	exact_dst := make([dynamic]u8, 0, len(want_ov))
	defer delete(exact_dst)
	testing.expect_value(t, zstd.decompress_exact_with(nil, OVERLAP_PAT[:], len(want_ov), &exact_dst), zstd.Error.None)
	testing.expect(t, bytes.equal(exact_dst[:], want_ov[:]))

	// 3. 1-stream Huffman literals + direct 4-bit weights + every prefix truncation.
	HUF_1STREAM := [?]u8{
		0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x68, 0x05, 0x03, 0x00, 0x22, 0x86, 0x15, 0x17, 0x50, 0x59, 0x63,
		0xff, 0xb7, 0x18, 0x42, 0xf4, 0x3f, 0x36, 0xa1, 0xab, 0xcd, 0xcc, 0xb4, 0x00, 0x2e, 0xe6, 0x2d,
		0x33, 0x4d, 0xca, 0x04, 0x0e, 0xc0, 0x2c, 0x4a, 0x82, 0x1c, 0x46, 0x41, 0x0c, 0x07, 0x1d, 0x55,
		0xab, 0xb9, 0xad, 0x1b, 0xbd, 0xce, 0xe4, 0xb8, 0xd2, 0xf2, 0xa3, 0xd3, 0xd3, 0xa3, 0xe0, 0xe1,
		0x42, 0x8b, 0xd8, 0x56, 0xf4, 0x34, 0x0b, 0xd4, 0x4a, 0x8b, 0xe3, 0x73, 0x2d, 0xa7, 0x37, 0x27,
		0xbf, 0xbd, 0xd3, 0xb0, 0x5a, 0x1d, 0xee, 0x74, 0x06, 0x2e, 0x07, 0x6d, 0x45, 0xb4, 0x6e, 0xcb,
		0xe9, 0x04, 0x01, 0x00, 0x62, 0x93, 0x53, 0x88, 0x02, 0x07, 0xa0, 0x5f, 0x9f,
	}
	want_1s := "The quick brown fox jumps over the lazy dog. Pack my box with five dozen liquor jugs! 0123456789\nThe quick brown fox jumps over the lazy dog. Pack my box with five dozen liquor jugs! 0123456789\n"
	got_1s, err_1s := zstd.decompress(HUF_1STREAM[:])
	testing.expect_value(t, err_1s, zstd.Error.None)
	defer delete(got_1s)
	testing.expect_value(t, string(got_1s), want_1s)

	for cut in 0 ..< len(HUF_1STREAM) {
		p, perr := zstd.decompress(HUF_1STREAM[:cut], {max_output_size = 64 * 1024})
		testing.expectf(t, perr != .None, "HUF_1STREAM cut=%d unexpectedly succeeded", cut)
		delete(p)
	}
}

@(test)
zstd_oom_limits_and_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. nil_allocator must fail cleanly with .Out_Of_Memory and never panic.
	{
		_, derr := zstd.decoder_init(runtime.nil_allocator())
		testing.expect_value(t, derr, zstd.Error.Out_Of_Memory)

		_, e1 := zstd.decompress(ZSTD_HELLO[:], {}, runtime.nil_allocator())
		testing.expect_value(t, e1, zstd.Error.Out_Of_Memory)

		nil_buf := make([dynamic]u8, runtime.nil_allocator())
		e2 := zstd.decompress_into(&nil_buf, ZSTD_HELLO[:])
		testing.expect_value(t, e2, zstd.Error.Out_Of_Memory)

		e3 := zstd.decompress_into(&nil_buf, ZSTD_RLE_50K_NO_FCS[:])
		testing.expect_value(t, e3, zstd.Error.Out_Of_Memory)

		e4 := zstd.decompress_into(&nil_buf, ZSTD_JSON_319[:])
		testing.expect_value(t, e4, zstd.Error.Out_Of_Memory)
	}

	// 2. Uninitialized Decoder and stricter opts on decompress_exact.
	{
		zero_dec: zstd.Decoder
		dst := make([dynamic]u8)
		defer delete(dst)
		testing.expect_value(t, zstd.decoder_decompress_into(&zero_dec, &dst, ZSTD_HELLO[:]), zstd.Error.Out_Of_Memory)
		testing.expect_value(t, zstd.decompress_exact_with(nil, ZSTD_HELLO[:], -1, &dst), zstd.Error.Output_Limit_Exceeded)
		testing.expect_value(t, zstd.decompress_exact_with(nil, ZSTD_HELLO[:], 18, &dst, opts = {max_output_size = 10}), zstd.Error.Output_Limit_Exceeded)
		testing.expect_value(t, zstd.decompress_exact_with(nil, ZSTD_HELLO[:], 18, &dst, opts = {enforce_output_limit = true, max_output_size = 0}), zstd.Error.Output_Limit_Exceeded)
	}

	// 3. Skippable-only stream and zero Dictionary_ID (1/2/4 bytes) are valid per RFC 8878.
	{
		skip_only := [?]u8{0x50, 0x2a, 0x4d, 0x18, 0x03, 0x00, 0x00, 0x00, 1, 2, 3}
		out, err := zstd.decompress(skip_only[:])
		defer delete(out)
		testing.expect_value(t, err, zstd.Error.None)
		testing.expect_value(t, len(out), 0)

		// Single_Segment=1, dict_flag=3 (4-byte zero dict_id), fcs=0, empty raw last block.
		zero_dict := [?]u8{0x28, 0xb5, 0x2f, 0xfd, 0x23, 0, 0, 0, 0, 0, 0x01, 0, 0}
		out2, err2 := zstd.decompress(zero_dict[:])
		defer delete(out2)
		testing.expect_value(t, err2, zstd.Error.None)
		testing.expect_value(t, len(out2), 0)
	}

	// 4. Multi-frame with FCS (exercises geometric non_zero_reserve) and rollback preserving prefix on error.
	{
		multi := make([dynamic]u8)
		defer delete(multi)
		h := ZSTD_HELLO
		for _ in 0 ..< 5 {
			append(&multi, ..h[:])
		}
		got, err := zstd.decompress(multi[:])
		defer delete(got)
		testing.expect_value(t, err, zstd.Error.None)
		testing.expect_value(t, len(got), 5 * 18)

		// Append trailing corrupt magic and ensure `out` rolls back to its initial prefix.
		append(&multi, 0x00, 0x00, 0x00, 0x00)
		dst := make([dynamic]u8)
		defer delete(dst)
		append(&dst, 'P', 'R', 'E')
		testing.expect_value(t, zstd.decompress_into(&dst, multi[:]), zstd.Error.Bad_Magic)
		testing.expect_value(t, string(dst[:]), "PRE")
	}

	// 5. Compressed_Block edge cases: RLE literals with num_seqs==0, trailing junk after num_seqs==0,
	// treeless without prior tree, repeat FSE without prior table, reserved mode bits, and rep_idx==4 underflow.
	{
		// RLE literals ('Z' x 5), num_seqs=0: lh0 = lit_type(1) | size_fmt(0)<<2 | (5<<3) = 0x29.
		rle_lit := [?]u8{
			0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x05,
			0x05 | (3 << 3), 0x00, 0x00, // last=1, Compressed_Block(2), block_size=3
			0x29, 'Z', 0x00,             // RLE lit len=5 ('Z'), num_seqs=0
		}
		out, err := zstd.decompress(rle_lit[:])
		defer delete(out)
		testing.expect_value(t, err, zstd.Error.None)
		testing.expect_value(t, string(out), "ZZZZZ")

		// Trailing extra byte after num_seqs==0 -> .Malformed_Sequences.
		junk_seq0 := [?]u8{
			0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x05,
			0x05 | (4 << 3), 0x00, 0x00,
			0x29, 'Z', 0x00, 0xFF,
		}
		_, err_j := zstd.decompress(junk_seq0[:])
		testing.expect_value(t, err_j, zstd.Error.Malformed_Sequences)

		// Treeless literals in first block -> .Malformed_Huffman.
		treeless_first := [?]u8{
			0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x10,
			0x05 | (6 << 3), 0x00, 0x00,
			0x13, 0x40, 0x00, 0x01, 0x01, 0x00, // lit_type=3 (treeless), size_fmt=0, regen=1, comp=1
		}
		_, err_tl := zstd.decompress(treeless_first[:])
		testing.expect_value(t, err_tl, zstd.Error.Malformed_Huffman)

		// Repeat LL FSE table mode (3) in first block -> .Malformed_Fse.
		rep_fse_first := [?]u8{
			0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x10,
			0x05 | (5 << 3), 0x00, 0x00,
			0x08, 'A', 0x01, 0xC0, 0x01, // raw lit len=1 ('A'), num_seqs=1, ll_mode=3 (repeat)
		}
		_, err_rf := zstd.decompress(rep_fse_first[:])
		testing.expect_value(t, err_rf, zstd.Error.Malformed_Fse)

		// Reserved low 2 bits in Symbol_Compression_Modes -> .Malformed_Sequences.
		res_modes := [?]u8{
			0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x10,
			0x05 | (5 << 3), 0x00, 0x00,
			0x08, 'A', 0x01, 0x01, 0x01,
		}
		_, err_rm := zstd.decompress(res_modes[:])
		testing.expect_value(t, err_rm, zstd.Error.Malformed_Sequences)

		// Repeat-offset rep_idx==4 underflow when rep[0]==1 (initial rep={1,4,8}):
		// All 3 tables RLE: ll_sym=0 (ll=0), of_sym=1 (of_bits=1), ml_sym=0 (ml=3).
		// Bitstream: sentinel(bit 1) + of extra bit 1 -> of_val=3, ll==0 => rep_idx=4 => rep[0]-1 == 0 -> .Malformed_Sequences.
		rep4_underflow := [?]u8{
			0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x00, // FHD: streaming, WD=0 (1 KiB window)
			0x05 | (7 << 3), 0x00, 0x00,
			0x00,       // raw lit len=0
			0x01,       // num_seqs=1
			0x54,       // modes: ll=RLE(1), of=RLE(1), ml=RLE(1) -> (1<<6)|(1<<4)|(1<<2) = 0x54
			0x00, 0x01, 0x00, // ll=0, of=1, ml=0
			0x03,       // bitstream: 0b11 -> sentinel bit 1, 1 payload bit = 1 -> of_val = 2 + 1 = 3
		}
		_, err_r4 := zstd.decompress(rep4_underflow[:])
		testing.expect_value(t, err_r4, zstd.Error.Malformed_Sequences)

		// Missing sentinel (last == 0) in sequence bitstream -> .Malformed_Sequences.
		no_sentinel := [?]u8{
			0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x00,
			0x05 | (7 << 3), 0x00, 0x00,
			0x00, 0x01, 0x54, 0x00, 0x00, 0x00, 0x00,
		}
		_, err_ns := zstd.decompress(no_sentinel[:])
		testing.expect_value(t, err_ns, zstd.Error.Malformed_Sequences)

		// Leftover unread bit in sequence bitstream -> .Malformed_Sequences.
		// ll=1 ('A'), of=0 (rep[0]=1 -> 'A'), ml=3 -> total 4 bytes "AAAA", consumes 0 bits,
		// so bitstream 0x02 (1 leftover payload bit) must fail.
		leftover_bit := [?]u8{
			0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x00,
			0x05 | (8 << 3), 0x00, 0x00,
			0x08, 'A', 0x01, 0x54, 0x01, 0x00, 0x00, 0x02,
		}
		_, err_lb := zstd.decompress(leftover_bit[:])
		testing.expect_value(t, err_lb, zstd.Error.Malformed_Sequences)

		// Same frame with exact bitstream 0x01 (0 bits) must succeed and produce "AAAA"!
		exact_bit := leftover_bit
		exact_bit[len(exact_bit) - 1] = 0x01
		out_eb, err_eb := zstd.decompress(exact_bit[:])
		defer delete(out_eb)
		testing.expect_value(t, err_eb, zstd.Error.None)
		testing.expect_value(t, string(out_eb), "AAAA")
	}
}

@(test)
zstd_decoder_streaming_rle_raw_nil_and_1byte_cblk :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Streaming multi-block alternating RLE & Raw blocks (no FCS -> exercises grow_out geometric growth).
	{
		frame := make([dynamic]u8)
		defer delete(frame)
		want := make([dynamic]u8)
		defer delete(want)

		// Magic + FHD(0x00: streaming, no FCS) + WD(0x00: 1 KiB window).
		append(&frame, 0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00)
		num_blocks :: 12
		for i in 0 ..< num_blocks {
			last := u32(1) if i == num_blocks - 1 else u32(0)
			if (i & 1) == 0 {
				// RLE block of 512 bytes.
				b := u8('A' + (i / 2))
				bh := last | (u32(1) << 1) | (u32(512) << 3)
				append(&frame, u8(bh), u8(bh >> 8), u8(bh >> 16), b)
				for _ in 0 ..< 512 {
					append(&want, b)
				}
			} else {
				// Raw block of 128 bytes.
				bh := last | (u32(0) << 1) | (u32(128) << 3)
				append(&frame, u8(bh), u8(bh >> 8), u8(bh >> 16))
				for k in 0 ..< 128 {
					b := u8((i * 31 + k) & 0xFF)
					append(&frame, b)
					append(&want, b)
				}
			}
		}

		got, err := zstd.decompress(frame[:])
		testing.expect_value(t, err, zstd.Error.None)
		defer delete(got)
		testing.expect(t, bytes.equal(got, want[:]))
	}

	// 2. decoder_destroy(nil) is nil-safe.
	zstd.decoder_destroy(nil)

	// 3. 1-byte Compressed_Block rejected cleanly with .Malformed_Block.
	{
		one_byte_cblk := [?]u8{
			0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x10,
			0x05 | (1 << 3), 0x00, 0x00, // last=1, Compressed_Block(2), block_size=1
			0x00,
		}
		_, err := zstd.decompress(one_byte_cblk[:])
		testing.expect_value(t, err, zstd.Error.Malformed_Block)
	}

	// 4. decoder_decompress_exact with zero or nil Decoder fails without clearing dst.
	{
		dst := make([dynamic]u8)
		defer delete(dst)
		append(&dst, 'K', 'E', 'E', 'P')

		zero_dec: zstd.Decoder
		testing.expect_value(t, zstd.decoder_decompress_exact(&zero_dec, ZSTD_HELLO[:], 18, &dst), zstd.Error.Out_Of_Memory)
		testing.expect_value(t, string(dst[:]), "KEEP")

		testing.expect_value(t, zstd.decoder_decompress_exact(nil, ZSTD_HELLO[:], 18, &dst), zstd.Error.Out_Of_Memory)
		testing.expect_value(t, string(dst[:]), "KEEP")
	}
}

@(test)
zstd_adversarial_fse_and_huffman_headers :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Helper to wrap a single Compressed_Block payload inside a streaming 1 KiB-window frame.
	wrap_cblk :: proc(payload: []u8, out: ^[dynamic]u8) {
		clear(out)
		append(out, 0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00)
		bh := u32(1) | (u32(2) << 1) | (u32(len(payload)) << 3)
		append(out, u8(bh), u8(bh >> 8), u8(bh >> 16))
		append(out, ..payload)
	}

	buf := make([dynamic]u8)
	defer delete(buf)

	// 1. FSE accuracy_log > max_log: LL log=10 (> 9) and OF log=9 (> 8).
	{
		ll_hi_log := [?]u8{0x00, 0x01, 0x94, 0x05, 0x00, 0x00, 0x01}
		wrap_cblk(ll_hi_log[:], &buf)
		_, e1 := zstd.decompress(buf[:])
		testing.expect_value(t, e1, zstd.Error.Malformed_Fse)

		of_hi_log := [?]u8{0x00, 0x01, 0x64, 0x00, 0x04, 0x00, 0x01}
		wrap_cblk(of_hi_log[:], &buf)
		_, e2 := zstd.decompress(buf[:])
		testing.expect_value(t, e2, zstd.Error.Malformed_Fse)
	}

	// 2. All-(-1) FSE table: valid log=5 (32 symbols) decodes cleanly; log=6 (64 > 36 LL syms) rejected.
	{
		all_neg1_ok := [?]u8{
			0x08, 'A', 0x01, 0x94,
			0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 15 zero bytes (116 bits) = log 5, 32 symbols all prob=-1
			0x00, 0x00, 0x3E, // of_rle=0, ml_rle=0, init LL state=30 (sym=1 -> ll=1)
		}
		wrap_cblk(all_neg1_ok[:], &buf)
		got, err := zstd.decompress(buf[:])
		testing.expect_value(t, err, zstd.Error.None)
		defer delete(got)
		testing.expect_value(t, string(got), "AAAA")

		all_neg1_bad := [?]u8{
			0x00, 0x01, 0x94,
			0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
			0x00, 0x00, 0x01,
		}
		wrap_cblk(all_neg1_bad[:], &buf)
		_, e_bad := zstd.decompress(buf[:])
		testing.expect_value(t, e_bad, zstd.Error.Malformed_Fse)
	}

	// 3. Single-symbol FSE table with prob == table_size (log=5, probs={32}, num_bits=0) decodes cleanly.
	{
		single_sym := [?]u8{
			0x08, 'A', 0x01, 0x64,
			0x01,       // ll_rle = 1
			0xF0, 0x03, // of FSE: log=5, sym 0 prob=32
			0x00,       // ml_rle = 0
			0x20,       // init OF state = 0 (5 bits + sentinel)
		}
		wrap_cblk(single_sym[:], &buf)
		got, err := zstd.decompress(buf[:])
		testing.expect_value(t, err, zstd.Error.None)
		defer delete(got)
		testing.expect_value(t, string(got), "AAAA")
	}

	// 4. Repeat-zero overrun and truncated FSE header.
	{
		rep_zero_overrun := [?]u8{0x00, 0x01, 0x94, 0x10, 0xFE, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x01}
		wrap_cblk(rep_zero_overrun[:], &buf)
		_, e_rz := zstd.decompress(buf[:])
		testing.expect_value(t, e_rz, zstd.Error.Malformed_Fse)

		trunc_fse := [?]u8{0x00, 0x01, 0x94, 0x00}
		wrap_cblk(trunc_fse[:], &buf)
		_, e_tr := zstd.decompress(buf[:])
		testing.expect_value(t, e_tr, zstd.Error.Malformed_Fse)
	}

	// 5. Adversarial Huffman headers: weight > 11, truncated direct, zero weights, bad Kraft sum,
	// comp_size == 0, truncated FSE weights, and FSE weight accuracy_log > 6.
	{
		huf_cases := [?][]u8{
			{0x80, 0xC0},             // direct weight = 12 > HUF_MAX_LOG
			{0x87, 0x11, 0x11},       // direct num_weights=8 truncated to 2 bytes
			{0x80, 0x00},             // all-zero weights (weight_sum == 0)
			{0x83, 0x31, 0x00},       // Kraft remainder = 3 (not power of two)
			{0x00, 0x01},             // FSE weights comp_size == 0
			{0x0A, 0x00, 0x01},       // FSE weights comp_size=10 > payload
			{0x02, 0x02, 0x01},       // FSE weights accuracy_log = 7 > 6
		}
		blk := make([dynamic]u8)
		defer delete(blk)
		for tc in huf_cases {
			clear(&blk)
			lh := u32(2) | (u32(4) << 4) | (u32(len(tc)) << 14) // Compressed_Literals, 1-stream, regen=4
			append(&blk, u8(lh), u8(lh >> 8), u8(lh >> 16))
			append(&blk, ..tc)
			append(&blk, 0x00) // num_seqs = 0
			wrap_cblk(blk[:], &buf)
			_, err := zstd.decompress(buf[:])
			testing.expect_value(t, err, zstd.Error.Malformed_Huffman)
		}
	}
}

@(private = "file")
test_encode_ll :: proc(ll: int) -> (code: u8, bits: u8, extra: u64) {
	if ll < 16 {
		return u8(ll), 0, 0
	}
	if ll < 24 {
		c := (ll - 16) >> 1
		return u8(16 + c), 1, u64((ll - 16) & 1)
	}
	if ll < 32 {
		c := (ll - 24) >> 2
		return u8(20 + c), 2, u64((ll - 24) & 3)
	}
	return 22, 3, u64(ll - 32)
}

@(private = "file")
test_encode_ml :: proc(ml: int) -> (code: u8, bits: u8, extra: u64) {
	if ml <= 34 { return u8(ml - 3), 0, 0 }
	if ml <= 42 { return u8(32 + ((ml - 35) >> 1)), 1, u64((ml - 35) & 1) }
	if ml <= 50 { return u8(36 + ((ml - 43) >> 2)), 2, u64((ml - 43) & 3) }
	if ml <= 66 { return u8(38 + ((ml - 51) >> 3)), 3, u64((ml - 51) & 7) }
	if ml <= 98 { return u8(40 + ((ml - 67) >> 4)), 4, u64((ml - 67) & 15) }
	if ml <= 130 { return 42, 5, u64(ml - 99) }
	if ml <= 258 { return 43, 7, u64(ml - 131) }
	return 44, 8, u64(ml - 259)
}

@(private = "file")
test_encode_of :: proc(off: int) -> (code: u8, bits: u8, extra: u64) {
	v := u64(off + 3)
	c := u8(0)
	for (u64(1) << (c + 1)) <= v {
		c += 1
	}
	return c, c, v - (u64(1) << c)
}

@(private = "file")
test_push_bits :: proc(acc: ^u64, bit_cnt: ^uint, val: u64, nbits: u8) {
	if nbits == 0 {
		return
	}
	acc^ |= (val & ((u64(1) << nbits) - 1)) << bit_cnt^
	bit_cnt^ += uint(nbits)
}

@(test)
zstd_short_offsets_all_1_to_16_and_slack_boundaries :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ml_cases := [?]int{3, 4, 9, 15, 16, 17, 32, 65, 128, 129, 260}
	slacks := [?]int{0, 1, 8, 15, 16}

	frame := make([dynamic]u8)
	defer delete(frame)
	want := make([dynamic]u8)
	defer delete(want)
	exact := make([dynamic]u8)
	defer delete(exact)

	for prefix_len in ([?]int{-1, 24}) {
		for off in 1 ..= 16 {
			plen := off if prefix_len < 0 else prefix_len
			ll_code, ll_bits, ll_extra := test_encode_ll(plen)
			of_code, of_bits, of_extra := test_encode_of(off)

			for ml in ml_cases {
				ml_code, ml_bits, ml_extra := test_encode_ml(ml)

				// 1. Single-sequence RLE block (`len(seq_src) < 8`).
				clear(&frame)
				clear(&want)
				for i in 0 ..< plen {
					b := u8(0x20 + ((i * 19 + off * 7) & 0x5F))
					append(&want, b)
				}
				for i in 0 ..< ml {
					append(&want, want[plen - off + (i % off)])
				}

				bit_acc := u64(0)
				bit_cnt := uint(0)
				test_push_bits(&bit_acc, &bit_cnt, ll_extra, ll_bits)
				test_push_bits(&bit_acc, &bit_cnt, ml_extra, ml_bits)
				test_push_bits(&bit_acc, &bit_cnt, of_extra, of_bits)
				test_push_bits(&bit_acc, &bit_cnt, 1, 1) // sentinel
				n_bs := (bit_cnt + 7) / 8

				blk_sz := 1 + plen + 1 + 1 + 3 + int(n_bs)
				append(&frame, 0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00) // streaming, 1 KiB window
				bh := u32(1) | (u32(2) << 1) | (u32(blk_sz) << 3)
				append(&frame, u8(bh), u8(bh >> 8), u8(bh >> 16))
				append(&frame, u8(plen << 3)) // Raw_Literals, size_fmt=0
				append(&frame, ..want[:plen])
				append(&frame, 0x01, 0x54, ll_code, of_code, ml_code)
				for bi in 0 ..< n_bs {
					append(&frame, u8((bit_acc >> (bi * 8)) & 0xFF))
				}

				got, err := zstd.decompress(frame[:])
				testing.expectf(t, err == .None, "off=%d ml=%d plen=%d err=%v", off, ml, plen, err)
				testing.expectf(t, bytes.equal(got, want[:]), "mismatch off=%d ml=%d plen=%d", off, ml, plen)
				delete(got)

				// Boundary buffer slacks near end-of-block (0..16 bytes past want length).
				for slack in slacks {
					clear(&exact)
					shrink(&exact)
					reserve(&exact, len(want) + slack)
					derr := zstd.decompress_exact_with(nil, frame[:], len(want), &exact)
					testing.expectf(t, derr == .None, "slack=%d off=%d ml=%d err=%v", slack, off, ml, derr)
					testing.expect(t, bytes.equal(exact[:], want[:]))
				}
			}

			// 2. Multi-sequence RLE block (`>= 8 B` sequence bitstream) exercising the `ml > 128` fallback path.
			clear(&frame)
			clear(&want)
			ml_big :: 260
			ml_code, ml_bits, ml_extra := test_encode_ml(ml_big)
			n_seqs :: 8
			for s in 0 ..< n_seqs {
				base_idx := len(want)
				for i in 0 ..< plen {
					b := u8(0x21 + ((i * 23 + s * 11 + off) & 0x5E))
					append(&want, b)
				}
				for i in 0 ..< ml_big {
					append(&want, want[base_idx + plen - off + (i % off)])
				}
			}

			// Build backward bitstream across 8 sequences (note: sequences consume bits in forward seq order,
			// so sequence 0 sits at the top near the sentinel).
			bs_words: [4]u64
			bs_bits := uint(0)
			push_wide :: proc(words: ^[4]u64, cnt: ^uint, val: u64, nbits: u8) {
				for b in 0 ..< uint(nbits) {
					if ((val >> b) & 1) != 0 {
						idx := cnt^ >> 6
						words[idx] |= u64(1) << (cnt^ & 63)
					}
					cnt^ += 1
				}
			}
			for _ in 0 ..< n_seqs {
				push_wide(&bs_words, &bs_bits, ll_extra, ll_bits)
				push_wide(&bs_words, &bs_bits, ml_extra, ml_bits)
				push_wide(&bs_words, &bs_bits, of_extra, of_bits)
			}
			push_wide(&bs_words, &bs_bits, 1, 1) // sentinel
			n_bs2 := (bs_bits + 7) / 8
			testing.expect(t, n_bs2 >= 8)

			lit_len := n_seqs * plen
			lit_hdr_len := 1 if lit_len < 32 else 2
			blk_sz2 := lit_hdr_len + lit_len + 1 + 1 + 3 + int(n_bs2)
			append(&frame, 0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x58) // streaming, 16 MiB window
			bh2 := u32(1) | (u32(2) << 1) | (u32(blk_sz2) << 3)
			append(&frame, u8(bh2), u8(bh2 >> 8), u8(bh2 >> 16))
			if lit_len < 32 {
				append(&frame, u8(lit_len << 3))
			} else {
				// Raw_Literals, size_fmt=1 (12-bit length).
				append(&frame, u8(0x04 | ((lit_len & 0x0F) << 4)), u8(lit_len >> 4))
			}
			for s in 0 ..< n_seqs {
				for i in 0 ..< plen {
					append(&frame, u8(0x21 + ((i * 23 + s * 11 + off) & 0x5E)))
				}
			}
			append(&frame, u8(n_seqs), 0x54, ll_code, of_code, ml_code)
			for bi in 0 ..< n_bs2 {
				w := bs_words[bi >> 3]
				append(&frame, u8((w >> ((bi & 7) * 8)) & 0xFF))
			}

			got2, err2 := zstd.decompress(frame[:])
			testing.expectf(t, err2 == .None, "multi off=%d plen=%d err=%v", off, plen, err2)
			testing.expectf(t, bytes.equal(got2, want[:]), "multi mismatch off=%d plen=%d", off, plen)
			delete(got2)

			// Verify 0-slack exact buffer on the multi-sequence stream too.
			clear(&exact)
			shrink(&exact)
			reserve(&exact, len(want))
			testing.expect_value(t, zstd.decompress_exact_with(nil, frame[:], len(want), &exact), zstd.Error.None)
			testing.expect(t, bytes.equal(exact[:], want[:]))
		}
	}

	// 3. Dictionary-straddling short matches exercising `ml = 1, 2, 3..20` in `copy_from_dict` -> `copy_match_slow`.
	{
		dict_raw := [16]u8{'D', '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E'}
		rdict, derr := zstd.dict_parse(dict_raw[:])
		testing.expect_value(t, derr, zstd.Error.None)
		defer zstd.dict_destroy(rdict)

		for rem in 1 ..= 20 {
			// Emit 1 literal 'X', then match offset=4, ml=3+rem -> 3 bytes from dict_raw[13..16] ('C','D','E'),
			// followed by 'X' + remaining `rem - 1` bytes overlapping `offset=4`.
			ml := 3 + rem
			ml_code, ml_bits, ml_extra := test_encode_ml(ml)
			of_code, of_bits, of_extra := test_encode_of(4)

			bit_acc := u64(0)
			bit_cnt := uint(0)
			test_push_bits(&bit_acc, &bit_cnt, ml_extra, ml_bits)
			test_push_bits(&bit_acc, &bit_cnt, of_extra, of_bits)
			test_push_bits(&bit_acc, &bit_cnt, 1, 1)
			n_bs := (bit_cnt + 7) / 8

			clear(&frame)
			blk_sz := 2 + 1 + 1 + 3 + int(n_bs)
			append(&frame, 0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00)
			bh := u32(1) | (u32(2) << 1) | (u32(blk_sz) << 3)
			append(&frame, u8(bh), u8(bh >> 8), u8(bh >> 16))
			append(&frame, 0x08, 'X', 0x01, 0x54, 0x01, of_code, ml_code)
			for bi in 0 ..< n_bs {
				append(&frame, u8((bit_acc >> (bi * 8)) & 0xFF))
			}

			clear(&want)
			append(&want, 'X', 'C', 'D', 'E')
			for i in 0 ..< rem {
				append(&want, want[i])
			}

			got, gerr := zstd.decompress(frame[:], {dict = rdict})
			testing.expectf(t, gerr == .None, "dict rem=%d err=%v", rem, gerr)
			testing.expect(t, bytes.equal(got, want[:]))
			delete(got)
		}
	}
}

@(test)
zstd_repeat_offsets_and_tracking_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Level 1..9 roundtrips on interleaved short-offset runs (`1..16`) with `ll == 0` and `ll > 0` gaps.
	{
		src := make([dynamic]u8)
		defer delete(src)
		for round in 0 ..< 6 {
			for i in 0 ..< 24 {
				append(&src, u8('a' + ((i + round * 3) % 26)))
			}
			for off in 1 ..= 16 {
				base := len(src)
				for k in 0 ..< (12 + off * 3) {
					append(&src, src[base - off + (k % off)])
				}
				if (off & 1) == 0 {
					append(&src, u8('!' + off))
				}
			}
		}

		for lvl in ([?]int{1, 3, 6, 9}) {
			comp, cerr := zstd.compress(src[:], {level = lvl, checksum = true})
			testing.expectf(t, cerr == .None, "compress lvl=%d err=%v", lvl, cerr)
			defer delete(comp)

			dec, derr := zstd.decompress(comp)
			testing.expectf(t, derr == .None, "decompress lvl=%d err=%v", lvl, derr)
			defer delete(dec)
			testing.expect(t, bytes.equal(dec, src[:]))
		}
	}

	// Shared minimal formatted dictionary (`rep = {5, 4, 8}`, content = "0123456789ABCDEF") and `rep_idx == 4` frame.
	fmt_dict := [?]u8{
		0x37, 0xA4, 0x30, 0xEC, 0x44, 0x33, 0x22, 0x11,
		0x80, 0x10,
		0xF0, 0x03, 0xF0, 0x03, 0xF0, 0x03,
		0x05, 0x00, 0x00, 0x00,
		0x04, 0x00, 0x00, 0x00,
		0x08, 0x00, 0x00, 0x00,
		'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F',
	}
	rep4_ok := [?]u8{
		0x28, 0xB5, 0x2F, 0xFD, 0x03, 0x00,
		0x44, 0x33, 0x22, 0x11,
		0x05 | (7 << 3), 0x00, 0x00,
		0x00, 0x01, 0x54, 0x00, 0x01, 0x00, 0x03,
	}

	// 2. Deterministic single-sequence repeat-offset edge checks:
	// (a) `of_code=0, ll=1` -> `rep_idx=1` -> `rep0` (1 -> repeats 'Z' 3 times -> "ZZZZ").
	// (b) `of_code=0, ll=0` -> `rep_idx=2` -> `rep1` (4 -> repeats "EFG").
	// (c) `of_code=1, of_val=2, ll=1` -> `rep_idx=2` -> `rep1` (4 -> repeats "FGH").
	// (d) `of_code=1, of_val=2, ll=0` -> `rep_idx=3` -> `rep2` (8 -> repeats "ABC").
	// (e) `of_code=1, of_val=3, ll=1` -> `rep_idx=3` -> `rep2` (8 -> repeats "BCD").
	// (f) `of_code=1, of_val=3, ll=0` with `rep0=5` -> `rep_idx=4` -> `rep0 - 1 = 4` ("CDE").
	// (g) `of_bits > 24` in `< 8 B` and `>= 8 B` sequence bitstreams fails with `.Malformed_Sequences`.
	{
		build_2blk_rep :: proc(ll_bytes: []u8, of_code, of_extra, of_bits: u8, out: ^[dynamic]u8) {
			clear(out)
			append(out, 0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00)
			bh0 := u32(0) | (u32(0) << 1) | (u32(8) << 3)
			append(out, u8(bh0), u8(bh0 >> 8), u8(bh0 >> 16))
			append(out, 'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H')

			bit_acc := u64(of_extra) | (u64(1) << uint(of_bits))
			bit_cnt := uint(of_bits) + 1
			n_bs := (bit_cnt + 7) / 8

			blk_sz := 1 + len(ll_bytes) + 1 + 1 + 3 + int(n_bs)
			bh1 := u32(1) | (u32(2) << 1) | (u32(blk_sz) << 3)
			append(out, u8(bh1), u8(bh1 >> 8), u8(bh1 >> 16))
			append(out, u8(len(ll_bytes) << 3))
			append(out, ..ll_bytes)
			append(out, 0x01, 0x54, u8(len(ll_bytes)), of_code, 0x00)
			for bi in 0 ..< n_bs {
				append(out, u8((bit_acc >> (bi * 8)) & 0xFF))
			}
		}

		buf := make([dynamic]u8)
		defer delete(buf)

		build_2blk_rep({'Z'}, 0, 0, 0, &buf)
		g_a, e_a := zstd.decompress(buf[:])
		testing.expect_value(t, e_a, zstd.Error.None)
		testing.expect_value(t, string(g_a), "ABCDEFGHZZZZ")
		delete(g_a)

		build_2blk_rep(nil, 0, 0, 0, &buf)
		g_b, e_b := zstd.decompress(buf[:])
		testing.expect_value(t, e_b, zstd.Error.None)
		testing.expect_value(t, string(g_b), "ABCDEFGHEFG")
		delete(g_b)

		build_2blk_rep({'Z'}, 1, 0, 1, &buf)
		g_c, e_c := zstd.decompress(buf[:])
		testing.expect_value(t, e_c, zstd.Error.None)
		testing.expect_value(t, string(g_c), "ABCDEFGHZFGH")
		delete(g_c)

		build_2blk_rep(nil, 1, 0, 1, &buf)
		g_d, e_d := zstd.decompress(buf[:])
		testing.expect_value(t, e_d, zstd.Error.None)
		testing.expect_value(t, string(g_d), "ABCDEFGHABC")
		delete(g_d)

		build_2blk_rep({'Z'}, 1, 1, 1, &buf)
		g_e, e_e := zstd.decompress(buf[:])
		testing.expect_value(t, e_e, zstd.Error.None)
		testing.expect_value(t, string(g_e), "ABCDEFGHZBCD")
		delete(g_e)

		fdict, fderr := zstd.dict_parse(fmt_dict[:])
		testing.expect_value(t, fderr, zstd.Error.None)
		defer zstd.dict_destroy(fdict)
		g_f, e_f := zstd.decompress(rep4_ok[:], {dict = fdict})
		testing.expect_value(t, e_f, zstd.Error.None)
		testing.expect_value(t, string(g_f), "CDE")
		delete(g_f)

		// (g) `of_bits > 24` in `< 8 B` (1 byte, `of_bits = 30`) and `>= 8 B` (10 bytes, `of_bits = 25`) streams.
		clear(&buf)
		append(&buf, 0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00)
		bh_tiny := u32(1) | (u32(2) << 1) | (u32(7) << 3)
		append(&buf, u8(bh_tiny), u8(bh_tiny >> 8), u8(bh_tiny >> 16))
		append(&buf, 0x00, 0x01, 0x54, 0x00, 30, 0x00, 0x80)
		_, e_tiny := zstd.decompress(buf[:])
		testing.expect_value(t, e_tiny, zstd.Error.Malformed_Sequences)

		clear(&buf)
		append(&buf, 0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x00)
		bh := u32(1) | (u32(2) << 1) | (u32(16) << 3)
		append(&buf, u8(bh), u8(bh >> 8), u8(bh >> 16))
		append(&buf, 0x00, 0x03, 0x54, 0x00, 25, 0x00)
		append(&buf, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x08)
		_, e_g := zstd.decompress(buf[:])
		testing.expect_value(t, e_g, zstd.Error.Malformed_Sequences)
	}

	// 3. Tracking_Allocator leak & bad-free verification across one-shot, reusable decoder, compress, dict, and error paths.
	{
		ta: mem.Tracking_Allocator
		mem.tracking_allocator_init(&ta, context.allocator)
		defer mem.tracking_allocator_destroy(&ta)
		alloc := mem.tracking_allocator(&ta)

		sample := make([]u8, 4096, alloc)
		for i in 0 ..< len(sample) {
			sample[i] = u8('A' + ((i * 7 + (i >> 3)) & 15))
		}
		comp, cerr := zstd.compress(sample, {level = 3, checksum = true}, alloc)
		testing.expect_value(t, cerr, zstd.Error.None)

		dec1, derr1 := zstd.decompress(comp, {}, alloc)
		testing.expect_value(t, derr1, zstd.Error.None)
		testing.expect(t, bytes.equal(dec1, sample))
		delete(dec1, alloc)

		into := make([dynamic]u8, alloc)
		testing.expect_value(t, zstd.decompress_into(&into, comp, {}, alloc), zstd.Error.None)
		testing.expect(t, bytes.equal(into[:], sample))

		d, iderr := zstd.decoder_init(alloc)
		testing.expect_value(t, iderr, zstd.Error.None)
		testing.expect_value(t, zstd.decoder_decompress_exact(&d, comp, len(sample), &into), zstd.Error.None)
		testing.expect(t, bytes.equal(into[:], sample))

		_, terr := zstd.decompress(comp[:len(comp) / 2], {}, alloc)
		testing.expect(t, terr != .None)
		testing.expect_value(t, zstd.decoder_decompress_into(&d, &into, comp[:3]), zstd.Error.Truncated_Input)
		testing.expect_value(t, len(into), len(sample))

		zstd.decoder_destroy(&d)
		delete(into)
		delete(comp, alloc)
		delete(sample, alloc)

		dict, dderr := zstd.dict_parse(fmt_dict[:], alloc)
		testing.expect_value(t, dderr, zstd.Error.None)
		ddec, dde := zstd.decompress(rep4_ok[:], {dict = dict}, alloc)
		testing.expect_value(t, dde, zstd.Error.None)
		testing.expect_value(t, string(ddec), "CDE")
		delete(ddec, alloc)
		zstd.dict_destroy(dict)

		testing.expect_value(t, len(ta.allocation_map), 0)
		testing.expect_value(t, len(ta.bad_free_array), 0)
	}
}
