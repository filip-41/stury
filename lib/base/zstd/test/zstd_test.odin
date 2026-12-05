package zstd_tests

import "core:bytes"
import "core:testing"
import "stury:lib/base/zstd"
import testkit "stury:test/util"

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
		testing.expect(t, zstd.is_zstd_magic(src[:]))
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

	testing.expect(t, zstd.is_frame_magic(stream[:]))
	got, err := zstd.decompress(stream[:])
	testing.expect_value(t, err, zstd.Error.None)
	defer delete(got)
	testing.expect_value(t, string(got), "hello, stury zstd!hello, stury zstd!")

	// `decompress_exact` matches exact size and rejects wrong expected size.
	exact_buf := make([dynamic]u8)
	defer delete(exact_buf)
	testing.expect_value(t, zstd.decompress_exact(stream[:], len("hello, stury zstd!") * 2, &exact_buf), zstd.Error.None)
	testing.expect_value(t, string(exact_buf[:]), "hello, stury zstd!hello, stury zstd!")
	testing.expect_value(t, zstd.decompress_exact(stream[:], 10, &exact_buf), zstd.Error.Output_Limit_Exceeded)
	testing.expect_value(t, zstd.decompress_exact(stream[:], 999, &exact_buf), zstd.Error.Content_Size_Mismatch)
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
		err := zstd.decompress_exact(ZSTD_HELLO[:], 0, &dst)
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
		err_b := zstd.decompress_exact(rle_bomb[:], 0, &dst)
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
