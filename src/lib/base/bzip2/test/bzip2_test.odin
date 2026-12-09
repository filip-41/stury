package bzip2_tests

import "base:runtime"
import "core:bytes"
import "core:testing"
import "stury:lib/base/bzip2"
import testkit "stury:testkit/util"

// Reference vectors produced by Python `bz2.compress`.

@(private = "file", rodata)
BZ2_EMPTY := [?]u8 {
	0x42, 0x5a, 0x68, 0x39, 0x17, 0x72, 0x45, 0x38, 0x50, 0x90, 0x00, 0x00, 0x00, 0x00,
}

@(private = "file", rodata)
BZ2_HELLO := [?]u8 {
	0x42, 0x5a, 0x68, 0x39, 0x31, 0x41, 0x59, 0x26, 0x53, 0x59, 0xee, 0xef, 0xf8, 0xaf, 0x00, 0x00,
	0x03, 0x99, 0x80, 0x60, 0x04, 0x10, 0x00, 0x12, 0x64, 0xde, 0x30, 0x20, 0x00, 0x22, 0x80, 0x69,
	0x93, 0x26, 0xf5, 0x42, 0x86, 0x9a, 0x60, 0x02, 0x71, 0x96, 0xee, 0x95, 0x06, 0x7a, 0x38, 0x92,
	0x07, 0xc5, 0xdc, 0x91, 0x4e, 0x14, 0x24, 0x3b, 0xbb, 0xfe, 0x2b, 0xc0,
}

@(private = "file", rodata)
BZ2_RLE1 := [?]u8 {
	0x42, 0x5a, 0x68, 0x39, 0x31, 0x41, 0x59, 0x26, 0x53, 0x59, 0x0d, 0x11, 0x9f, 0x33, 0x00, 0x00,
	0x03, 0xc4, 0x00, 0xe0, 0x00, 0x3e, 0x00, 0x00, 0x08, 0x20, 0x00, 0x22, 0xbf, 0x54, 0xf0, 0xa7,
	0xa8, 0x43, 0x02, 0x15, 0x95, 0x9e, 0x65, 0x86, 0xc8, 0xc2, 0x8f, 0xe2, 0xee, 0x48, 0xa7, 0x0a,
	0x12, 0x01, 0xa2, 0x33, 0xe6, 0x60,
}

@(private = "file", rodata)
BZ2_JSON := [?]u8 {
	0x42, 0x5a, 0x68, 0x31, 0x31, 0x41, 0x59, 0x26, 0x53, 0x59, 0x90, 0xb1, 0x38, 0xc0, 0x00, 0x00,
	0xdb, 0xdb, 0x80, 0x00, 0x10, 0x10, 0x04, 0x7f, 0xf0, 0x00, 0x00, 0xa2, 0x0d, 0x97, 0x0a, 0x20,
	0x00, 0x90, 0x29, 0xa3, 0x40, 0x1a, 0x00, 0x00, 0x29, 0x55, 0x00, 0x06, 0x83, 0x40, 0x3d, 0x4c,
	0x26, 0x49, 0x9a, 0x79, 0x4d, 0x09, 0x84, 0xdc, 0x4e, 0xe9, 0xbd, 0x3a, 0x26, 0x69, 0xa9, 0x39,
	0x27, 0x32, 0x64, 0x4e, 0x84, 0xea, 0x4d, 0xc9, 0xd9, 0x3b, 0xa6, 0x69, 0xc9, 0x57, 0x94, 0xc2,
	0x60, 0x9a, 0x93, 0xea, 0x7c, 0x4d, 0x24, 0xc2, 0x76, 0x4f, 0xc9, 0x84, 0xd6, 0x98, 0x4e, 0x29,
	0xfc, 0x5d, 0xc9, 0x14, 0xe1, 0x42, 0x42, 0x42, 0xc4, 0xe3, 0x00,
}

@(private = "file", rodata)
BZ2_MULTI := [?]u8 {
	0x42, 0x5a, 0x68, 0x39, 0x31, 0x41, 0x59, 0x26, 0x53, 0x59, 0xeb, 0x86, 0x32, 0xe5, 0x00, 0x00,
	0x01, 0x99, 0x80, 0x00, 0x02, 0x20, 0x00, 0x20, 0x00, 0x54, 0x00, 0x20, 0x00, 0x21, 0x80, 0x0c,
	0x01, 0x6b, 0x2e, 0xe2, 0xee, 0x48, 0xa7, 0x0a, 0x12, 0x1d, 0x70, 0xc6, 0x5c, 0xa0, 0x42, 0x5a,
	0x68, 0x39, 0x31, 0x41, 0x59, 0x26, 0x53, 0x59, 0x99, 0x6d, 0x6d, 0x36, 0x00, 0x00, 0x01, 0x99,
	0x80, 0x00, 0x02, 0x10, 0x00, 0x20, 0x00, 0x54, 0x00, 0x20, 0x00, 0x21, 0x80, 0x0c, 0x01, 0x6b,
	0x2e, 0xe2, 0xee, 0x48, 0xa7, 0x0a, 0x12, 0x13, 0x2d, 0xad, 0xa6, 0xc0, 0x42, 0x5a, 0x68, 0x39,
	0x31, 0x41, 0x59, 0x26, 0x53, 0x59, 0x7e, 0x78, 0x37, 0x8e, 0x00, 0x00, 0x01, 0x99, 0x80, 0x20,
	0x00, 0x08, 0x00, 0x20, 0x00, 0x54, 0x00, 0x20, 0x00, 0x21, 0x80, 0x0c, 0x01, 0x6b, 0x2e, 0xe2,
	0xee, 0x48, 0xa7, 0x0a, 0x12, 0x0f, 0xcf, 0x06, 0xf1, 0xc0,
}

// 152,095-byte multi-block (level 1, 2 blocks in 1 stream) compressed to 194 bytes.
@(private = "file", rodata)
BZ2_MULTIBLOCK := [?]u8 {
	0x42, 0x5a, 0x68, 0x31, 0x31, 0x41, 0x59, 0x26, 0x53, 0x59, 0x97, 0x24, 0xdc, 0xf2, 0x00, 0x0c,
	0x51, 0x49, 0x00, 0x00, 0x10, 0x7f, 0xe0, 0x3f, 0x00, 0x30, 0x00, 0xb8, 0x0a, 0x1a, 0x69, 0x80,
	0x02, 0x86, 0x9a, 0x60, 0x00, 0x29, 0x52, 0x8d, 0x34, 0x32, 0x6d, 0x35, 0x34, 0x88, 0x53, 0x18,
	0x44, 0x92, 0xc4, 0xab, 0x5e, 0x64, 0x50, 0x5b, 0x48, 0xa0, 0xbd, 0x48, 0xa0, 0xb7, 0x91, 0x41,
	0x7b, 0x91, 0x41, 0x7c, 0x91, 0x41, 0x7d, 0x91, 0x41, 0x71, 0x22, 0x82, 0xe6, 0x45, 0x05, 0xfa,
	0x45, 0x05, 0xd4, 0x8a, 0x0b, 0x32, 0x28, 0x2e, 0xe4, 0x50, 0x5a, 0x91, 0x41, 0x64, 0x8a, 0x0b,
	0xf9, 0x8a, 0x0a, 0xc9, 0x32, 0x9a, 0xca, 0x6b, 0xb2, 0xce, 0x48, 0x03, 0x17, 0xc6, 0x48, 0x00,
	0x00, 0x83, 0xff, 0x01, 0xf8, 0x01, 0x80, 0x05, 0x80, 0xa1, 0xa6, 0x98, 0x00, 0x13, 0x55, 0x28,
	0xd3, 0x02, 0x60, 0x28, 0x69, 0xa6, 0x00, 0x3c, 0xa8, 0x4a, 0x62, 0xaa, 0xf8, 0x22, 0x53, 0xe8,
	0x89, 0x4c, 0x84, 0x4a, 0x7e, 0x11, 0x29, 0x98, 0x89, 0x4d, 0x04, 0x4a, 0x6a, 0x22, 0x53, 0x61,
	0x12, 0x9b, 0x88, 0x94, 0xe0, 0x44, 0xa7, 0xf1, 0x12, 0x9c, 0x88, 0x94, 0xe8, 0x44, 0xa7, 0x62,
	0x25, 0x3c, 0x12, 0xa3, 0xbc, 0x55, 0x48, 0xbd, 0x17, 0x72, 0x45, 0x38, 0x50, 0x90, 0x63, 0x3f,
	0xe0, 0x2c,
}

@(test)
bzip2_reference_vectors_decode :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Empty stream.
	{
		src := BZ2_EMPTY
		got, err := bzip2.decompress(src[:])
		testing.expect_value(t, err, bzip2.Error.None)
		defer delete(got)
		testing.expect_value(t, len(got), 0)
	}

	// 2. Simple text.
	{
		src := BZ2_HELLO
		got, err := bzip2.decompress(src[:])
		testing.expect_value(t, err, bzip2.Error.None)
		defer delete(got)
		testing.expect_value(t, string(got), "hello, stury bzip2!")
	}

	// 3. RLE1 boundaries (4, 5, 260, 4, 1).
	{
		src := BZ2_RLE1
		got, err := bzip2.decompress(src[:])
		testing.expect_value(t, err, bzip2.Error.None)
		defer delete(got)
		want := make([dynamic]u8)
		defer delete(want)
		for _ in 0 ..< 4 { append(&want, u8('A')) }
		for _ in 0 ..< 5 { append(&want, u8('B')) }
		for _ in 0 ..< 260 { append(&want, u8('C')) }
		for _ in 0 ..< 4 { append(&want, u8('D')) }
		append(&want, u8('E'))
		testing.expect(t, bytes.equal(got, want[:]))
	}

	// 4. JSON payload.
	{
		src := BZ2_JSON
		got, err := bzip2.decompress(src[:])
		testing.expect_value(t, err, bzip2.Error.None)
		defer delete(got)
		want := make([dynamic]u8)
		defer delete(want)
		for _ in 0 ..< 10 {
			append(&want, ..transmute([]u8)string(`{"k":"value_0123456789","n":12345,"ok":true}` + "\n"))
		}
		testing.expect(t, bytes.equal(got, want[:]))
	}

	// 5. Multi-stream (3 concatenated streams).
	{
		src := BZ2_MULTI
		got, err := bzip2.decompress(src[:])
		testing.expect_value(t, err, bzip2.Error.None)
		defer delete(got)
		testing.expect_value(t, string(got), "part1-part2-part3!")
	}

	// 6. Multi-block (152,095 bytes across 2 blocks in 1 stream).
	{
		src := BZ2_MULTIBLOCK
		got, err := bzip2.decompress(src[:])
		testing.expect_value(t, err, bzip2.Error.None)
		defer delete(got)
		testing.expect_value(t, len(got), 152_095)
		testing.expect(t, bytes.has_prefix(got, transmute([]u8)string("0123456789abcdef0123456789abcdef")))
	}
}

@(test)
bzip2_limits_and_hostile_inputs :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Output size limit enforced.
	{
		src := BZ2_MULTIBLOCK
		_, err := bzip2.decompress(src[:], {max_output_size = 1000})
		testing.expect_value(t, err, bzip2.Error.Output_Limit_Exceeded)
	}

	// Ratio bomb guard enforced (194 -> 152,095 = 784x > 100x with 64 KiB floor).
	{
		src := BZ2_MULTIBLOCK
		_, err := bzip2.decompress(src[:], {max_ratio = 100})
		testing.expect_value(t, err, bzip2.Error.Output_Limit_Exceeded)
	}

	// Corrupted CRC rejected.
	{
		bad := BZ2_HELLO
		bad[10] ~= 0x01
		_, err := bzip2.decompress(bad[:])
		testing.expect_value(t, err, bzip2.Error.Checksum_Mismatch)
	}

	// Bad magic / header / truncated inputs rejected without panic.
	{
		_, e1 := bzip2.decompress(nil)
		testing.expect_value(t, e1, bzip2.Error.Truncated_Input)

		bad_magic := [?]u8{'N', 'O', 'P', 'E'}
		_, e2 := bzip2.decompress(bad_magic[:])
		testing.expect_value(t, e2, bzip2.Error.Bad_Magic)

		bad_lvl := [?]u8{'B', 'Z', 'h', '0'}
		_, e3 := bzip2.decompress(bad_lvl[:])
		testing.expect_value(t, e3, bzip2.Error.Malformed_Header)

		hello := BZ2_HELLO
		for cut in 1 ..< len(hello) {
			_, et := bzip2.decompress(hello[:cut])
			testing.expectf(t, et == .Truncated_Input, "truncated at %d: expected .Truncated_Input, got %v", cut, et)
		}
	}
}

@(private = "file")
Bit_Writer :: struct {
	buf:   [dynamic]u8,
	acc:   u64,
	nbits: uint,
}

@(private = "file")
bw_write :: proc(w: ^Bit_Writer, val: u64, n: uint) {
	w.acc = (w.acc << n) | (val & ((u64(1) << n) - 1))
	w.nbits += n
	for w.nbits >= 8 {
		w.nbits -= 8
		append(&w.buf, u8(w.acc >> w.nbits))
	}
}

@(private = "file")
bw_flush :: proc(w: ^Bit_Writer) {
	if w.nbits > 0 {
		append(&w.buf, u8(w.acc << (8 - w.nbits)))
		w.nbits = 0
	}
}

@(private = "file")
bw_block_prefix :: proc(w: ^Bit_Writer, crc: u32 = 0) {
	bw_write(w, ('B' << 24) | ('Z' << 16) | ('h' << 8) | '9', 32)
	bw_write(w, 0x314159265359, 48)
	bw_write(w, u64(crc), 32)
	bw_write(w, 0, 1)  // rand_bit = 0
	bw_write(w, 0, 24) // orig_ptr = 0
}

@(private = "file")
bw_single_symbol_tables :: proc(w: ^Bit_Writer, sym_byte: u8, n_selectors: int) {
	// Mark only `sym_byte` in the 16x16 bitmap.
	hi := sym_byte >> 4
	lo := sym_byte & 0xF
	bw_write(w, u64(1) << uint(15 - hi), 16)
	bw_write(w, u64(1) << uint(15 - lo), 16)
	bw_write(w, 2, 3)               // n_groups = 2
	bw_write(w, u64(n_selectors), 15)
	for _ in 0 ..< n_selectors {
		bw_write(w, 0, 1) // selector 0
	}
	// Two identical groups with lengths [RUNA=2, RUNB=2, EOB=1] -> codes EOB=0, RUNA=10, RUNB=11.
	for _ in 0 ..< 2 {
		bw_write(w, 2, 5) // start len = 2
		bw_write(w, 0, 1) // RUNA = 2
		bw_write(w, 0, 1) // RUNB = 2
		bw_write(w, 1, 1) // change
		bw_write(w, 1, 1) // -1 -> 1
		bw_write(w, 0, 1) // EOB = 1
	}
}

@(test)
bzip2_regression_edges :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Single-symbol alphabet (`n_in_use == 1`, "AAA").
	{
		aaa := [?]u8{
			0x42, 0x5a, 0x68, 0x39, 0x31, 0x41, 0x59, 0x26, 0x53, 0x59, 0x9c, 0x70, 0xcf, 0xe8, 0x00, 0x00,
			0x01, 0x04, 0x00, 0x20, 0x00, 0x20, 0x00, 0x30, 0x8c, 0x14, 0x18, 0xbb, 0x92, 0x29, 0xc2, 0x84,
			0x84, 0xe3, 0x86, 0x7f, 0x40,
		}
		got, err := bzip2.decompress(aaa[:])
		testing.expect_value(t, err, bzip2.Error.None)
		defer delete(got)
		testing.expect_value(t, string(got), "AAA")
	}

	// 2. rand_bit == 1 rejected with .Unsupported_Feature (byte 14 bit 7).
	{
		rand_bz2 := BZ2_HELLO
		rand_bz2[14] |= 0x80
		_, err := bzip2.decompress(rand_bz2[:])
		testing.expect_value(t, err, bzip2.Error.Unsupported_Feature)
	}

	// 3. orig_ptr >= block_len rejected with .Malformed_Block (bytes 14..16 low 24 bits).
	{
		bad_ptr := BZ2_HELLO
		bad_ptr[14] = 0x7F
		bad_ptr[15] = 0xFF
		bad_ptr[16] = 0xFF
		_, err := bzip2.decompress(bad_ptr[:])
		testing.expect_value(t, err, bzip2.Error.Malformed_Block)
	}

	// 4. runtime.nil_allocator() on `out` (with valid scratch_allocator) fails cleanly with .Out_Of_Memory.
	{
		dst := make([dynamic]u8, runtime.nil_allocator())
		hello := BZ2_HELLO
		testing.expect_value(t, bzip2.decompress_into(&dst, hello[:], {}, context.allocator), bzip2.Error.Out_Of_Memory)

		rle1 := BZ2_RLE1
		testing.expect_value(t, bzip2.decompress_into(&dst, rle1[:], {}, context.allocator), bzip2.Error.Out_Of_Memory)
	}

	// 5. enforce_output_limit = true with max_output_size = 0 allows empty stream and rejects any output.
	{
		zero_opts := bzip2.Options{enforce_output_limit = true, max_output_size = 0}
		empty := BZ2_EMPTY
		got, e0 := bzip2.decompress(empty[:], zero_opts)
		testing.expect_value(t, e0, bzip2.Error.None)
		defer delete(got)
		testing.expect_value(t, len(got), 0)

		hello := BZ2_HELLO
		_, e1 := bzip2.decompress(hello[:], zero_opts)
		testing.expect_value(t, e1, bzip2.Error.Output_Limit_Exceeded)

		// 1-byte output ("A") passes the 4/5 BWT pre-check and is caught in the RLE1 output loop.
		bz2_a := [?]u8{
			0x42, 0x5a, 0x68, 0x39, 0x31, 0x41, 0x59, 0x26, 0x53, 0x59, 0x81, 0xb0, 0x2d, 0x8b, 0x00, 0x00,
			0x00, 0x04, 0x00, 0x20, 0x00, 0x20, 0x00, 0x21, 0x18, 0x46, 0x82, 0xee, 0x48, 0xa7, 0x0a, 0x12,
			0x10, 0x36, 0x05, 0xb1, 0x60,
		}
		_, e2 := bzip2.decompress(bz2_a[:], zero_opts)
		testing.expect_value(t, e2, bzip2.Error.Output_Limit_Exceeded)
	}

	// 6. Non-empty `out` preserves prefix on success and rolls back on error.
	{
		dst := make([dynamic]u8)
		defer delete(dst)
		append(&dst, ..transmute([]u8)string("prefix:"))

		hello := BZ2_HELLO
		testing.expect_value(t, bzip2.decompress_into(&dst, hello[:]), bzip2.Error.None)
		testing.expect_value(t, string(dst[:]), "prefix:hello, stury bzip2!")

		// Limit applies to newly appended bytes, not the existing prefix.
		testing.expect_value(t, bzip2.decompress_into(&dst, hello[:], {max_output_size = 18}), bzip2.Error.Output_Limit_Exceeded)
		testing.expect_value(t, string(dst[:]), "prefix:hello, stury bzip2!")

		bad := BZ2_HELLO
		bad[10] ~= 0x01
		testing.expect_value(t, bzip2.decompress_into(&dst, bad[:]), bzip2.Error.Checksum_Mismatch)
		testing.expect_value(t, string(dst[:]), "prefix:hello, stury bzip2!")
	}

	// 7. Lazy scratch allocation: nil scratch_allocator works on empty/rejected streams, fails on blocks.
	{
		dst := make([dynamic]u8)
		defer delete(dst)

		empty := BZ2_EMPTY
		testing.expect_value(t, bzip2.decompress_into(&dst, empty[:], {}, runtime.nil_allocator()), bzip2.Error.None)

		bad_magic := [?]u8{'N', 'O', 'P', 'E'}
		testing.expect_value(t, bzip2.decompress_into(&dst, bad_magic[:], {}, runtime.nil_allocator()), bzip2.Error.Bad_Magic)

		hello := BZ2_HELLO
		testing.expect_value(t, bzip2.decompress_into(&dst, hello[:], {}, runtime.nil_allocator()), bzip2.Error.Out_Of_Memory)
	}

	// 8. EOS stream CRC mismatch (both empty stream and after a valid block).
	{
		bad_empty := BZ2_EMPTY
		bad_empty[len(bad_empty) - 1] ~= 0x01
		_, e1 := bzip2.decompress(bad_empty[:])
		testing.expect_value(t, e1, bzip2.Error.Checksum_Mismatch)

		bad_eos := BZ2_HELLO
		bad_eos[len(bad_eos) - 2] ~= 0x01
		_, e2 := bzip2.decompress(bad_eos[:])
		testing.expect_value(t, e2, bzip2.Error.Checksum_Mismatch)
	}

	// 9. Trailing garbage after a valid stream (1..3 B -> .Truncated_Input, 4+ B -> .Bad_Magic).
	{
		buf := make([dynamic]u8)
		defer delete(buf)
		empty := BZ2_EMPTY
		append(&buf, ..empty[:])
		for extra in 1 ..= 3 {
			append(&buf, u8('X'))
			_, err := bzip2.decompress(buf[:])
			testing.expectf(t, err == .Truncated_Input, "%d trailing bytes: expected .Truncated_Input, got %v", extra, err)
		}
		append(&buf, u8('X'))
		_, err4 := bzip2.decompress(buf[:])
		testing.expect_value(t, err4, bzip2.Error.Bad_Magic)
	}

	// 10. Malformed block & Huffman table edges, plus excess selectors (CVE-2019-12900).
	{
		// n_in_use == 0 -> .Malformed_Block.
		w := Bit_Writer{}
		defer delete(w.buf)
		bw_block_prefix(&w)
		bw_write(&w, 0, 16)
		bw_flush(&w)
		_, e0 := bzip2.decompress(w.buf[:])
		testing.expect_value(t, e0, bzip2.Error.Malformed_Block)

		// Code length 0 and 21 -> .Malformed_Huffman.
		for bad_len in ([2]u64{0, 21}) {
			clear(&w.buf)
			bw_block_prefix(&w)
			bw_write(&w, 1 << 15, 16)
			bw_write(&w, 1 << 15, 16)
			bw_write(&w, 2, 3)
			bw_write(&w, 1, 15)
			bw_write(&w, 0, 1)
			bw_write(&w, bad_len, 5)
			bw_flush(&w)
			_, el := bzip2.decompress(w.buf[:])
			testing.expect_value(t, el, bzip2.Error.Malformed_Huffman)
		}

		// Oversubscribed Huffman tree (3 symbols all of length 1) -> .Malformed_Huffman.
		clear(&w.buf)
		bw_block_prefix(&w)
		bw_write(&w, 1 << 15, 16)
		bw_write(&w, 1 << 15, 16)
		bw_write(&w, 2, 3)
		bw_write(&w, 1, 15)
		bw_write(&w, 0, 1)
		bw_write(&w, 1, 5)
		bw_write(&w, 0, 3) // 3 symbols, no delta
		bw_flush(&w)
		_, eo := bzip2.decompress(w.buf[:])
		testing.expect_value(t, eo, bzip2.Error.Malformed_Huffman)

		// Immediate EOB (block_len == 0) -> .Malformed_Block.
		clear(&w.buf)
		bw_block_prefix(&w)
		bw_single_symbol_tables(&w, 'A', 1)
		bw_write(&w, 0, 1) // EOB
		bw_flush(&w)
		_, eeob := bzip2.decompress(w.buf[:])
		testing.expect_value(t, eeob, bzip2.Error.Malformed_Block)

		// Trailing run_count == 4 without count byte (RUNB + RUNA = 4 copies of 'A', then EOB) -> .Malformed_Block.
		clear(&w.buf)
		bw_block_prefix(&w)
		bw_single_symbol_tables(&w, 'A', 1)
		bw_write(&w, 0b11, 2) // RUNB (2 * 1 = 2)
		bw_write(&w, 0b10, 2) // RUNA (1 * 2 = 2 -> total 4)
		bw_write(&w, 0, 1)    // EOB
		bw_flush(&w)
		_, erun := bzip2.decompress(w.buf[:])
		testing.expect_value(t, erun, bzip2.Error.Malformed_Block)

		// Excess selectors (18005 > MAX_SELECTORS) consumed cleanly when actual symbols fit.
		clear(&w.buf)
		bw_block_prefix(&w, 0x81b02d8b)
		bw_single_symbol_tables(&w, 'A', 18005)
		bw_write(&w, 0b10, 2) // RUNA -> 1 copy of 'A'
		bw_write(&w, 0, 1)    // EOB
		bw_write(&w, 0x177245385090, 48)
		bw_write(&w, 0x81b02d8b, 32)
		bw_flush(&w)
		got, ex := bzip2.decompress(w.buf[:])
		testing.expect_value(t, ex, bzip2.Error.None)
		defer delete(got)
		testing.expect_value(t, string(got), "A")
	}
}
