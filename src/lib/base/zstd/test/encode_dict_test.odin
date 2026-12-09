package zstd_tests

import "base:runtime"
import "core:bytes"
import "core:io"
import "core:testing"
import "stury:lib/base/zstd"
import testkit "stury:testkit/util"

// Reference 512-byte RFC 8878 §5 formatted dictionary trained with `zstd --train --maxdict=512`.
@(private = "file", rodata)
TEST_DICT_512 := [?]u8 {
	0x37, 0xa4, 0x30, 0xec, 0xa5, 0x5f, 0x28, 0x6f, 0x18, 0x10, 0xe8, 0x2a, 0x1d, 0x00, 0x00, 0x00,
	0x00, 0xc0, 0x8a, 0x7b, 0xef, 0x2d, 0xf7, 0x4e, 0x03, 0x6b, 0x11, 0x42, 0x08, 0x21, 0x84, 0x10,
	0x12, 0xf3, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x9c, 0xf5, 0x06, 0x00, 0x00, 0x34, 0xa0, 0xc2,
	0xc0, 0xc0, 0x40, 0x07, 0x82, 0x81, 0x01, 0x90, 0x84, 0x01, 0x8f, 0x81, 0x81, 0x01, 0x82, 0x81,
	0x81, 0x81, 0x81, 0x81, 0x81, 0x81, 0x82, 0x82, 0x81, 0x81, 0x81, 0x81, 0x81, 0x8a, 0x13, 0x8c,
	0x81, 0x81, 0x43, 0xcd, 0x30, 0x0c, 0xc3, 0x60, 0x8b, 0x33, 0xb3, 0x6d, 0x03, 0xa4, 0x52, 0xc6,
	0x06, 0xaa, 0x86, 0x61, 0x8c, 0x31, 0xc6, 0x18, 0x63, 0x8c, 0x31, 0xc6, 0x18, 0x63, 0x66, 0x66,
	0x66, 0x66, 0xdb, 0x06, 0x01, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00,
	0x5f, 0x30, 0x30, 0x33, 0x31, 0x22, 0x2c, 0x22, 0x63, 0x75, 0x72, 0x72, 0x63, 0x75, 0x73, 0x74,
	0x5f, 0x30, 0x30, 0x33, 0x34, 0x22, 0x2c, 0x22, 0x63, 0x75, 0x72, 0x72, 0x65, 0x6e, 0x63, 0x79,
	0x22, 0x3a, 0x22, 0x45, 0x55, 0x52, 0x22, 0x2c, 0x22, 0x61, 0x6d, 0x6f, 0x75, 0x6e, 0x74, 0x5f,
	0x63, 0x65, 0x6e, 0x74, 0x73, 0x22, 0x3a, 0x32, 0x32, 0x35, 0x38, 0x2c, 0x22, 0x6f, 0x63, 0x75,
	0x73, 0x74, 0x5f, 0x30, 0x30, 0x32, 0x39, 0x22, 0x2c, 0x22, 0x63, 0x75, 0x72, 0x72, 0x65, 0x6e,
	0x63, 0x79, 0x22, 0x3a, 0x22, 0x45, 0x55, 0x52, 0x22, 0x2c, 0x22, 0x61, 0x6d, 0x6f, 0x75, 0x6e,
	0x74, 0x5f, 0x63, 0x65, 0x6e, 0x74, 0x73, 0x22, 0x3a, 0x32, 0x30, 0x37, 0x33, 0x2c, 0x22, 0x6f,
	0x63, 0x75, 0x73, 0x74, 0x5f, 0x30, 0x30, 0x31, 0x33, 0x22, 0x2c, 0x22, 0x63, 0x75, 0x72, 0x72,
	0x65, 0x6e, 0x63, 0x79, 0x22, 0x3a, 0x22, 0x45, 0x55, 0x52, 0x22, 0x2c, 0x22, 0x61, 0x6d, 0x6f,
	0x75, 0x6e, 0x74, 0x5f, 0x63, 0x65, 0x6e, 0x74, 0x73, 0x22, 0x3a, 0x31, 0x34, 0x38, 0x31, 0x2c,
	0x22, 0x6f, 0x7d, 0x0a, 0x7b, 0x22, 0x73, 0x65, 0x72, 0x76, 0x69, 0x63, 0x65, 0x22, 0x3a, 0x22,
	0x62, 0x69, 0x6c, 0x6c, 0x69, 0x6e, 0x67, 0x2d, 0x61, 0x70, 0x69, 0x22, 0x2c, 0x22, 0x72, 0x65,
	0x67, 0x69, 0x6f, 0x6e, 0x22, 0x3a, 0x22, 0x65, 0x75, 0x2d, 0x63, 0x65, 0x6e, 0x74, 0x72, 0x61,
	0x6c, 0x2d, 0x31, 0x22, 0x72, 0x76, 0x69, 0x63, 0x65, 0x22, 0x3a, 0x22, 0x62, 0x69, 0x6c, 0x6c,
	0x69, 0x6e, 0x67, 0x2d, 0x61, 0x70, 0x69, 0x22, 0x2c, 0x22, 0x72, 0x65, 0x67, 0x69, 0x6f, 0x6e,
	0x22, 0x3a, 0x22, 0x65, 0x75, 0x2d, 0x63, 0x65, 0x6e, 0x74, 0x72, 0x61, 0x6c, 0x2d, 0x32, 0x22,
	0x2c, 0x22, 0x65, 0x76, 0x65, 0x6e, 0x72, 0x76, 0x69, 0x63, 0x65, 0x22, 0x3a, 0x22, 0x62, 0x69,
	0x6c, 0x6c, 0x69, 0x6e, 0x67, 0x2d, 0x61, 0x70, 0x69, 0x22, 0x2c, 0x22, 0x72, 0x65, 0x67, 0x69,
	0x6f, 0x6e, 0x22, 0x3a, 0x22, 0x65, 0x75, 0x2d, 0x63, 0x65, 0x6e, 0x74, 0x72, 0x61, 0x6c, 0x2d,
	0x30, 0x22, 0x2c, 0x22, 0x65, 0x76, 0x65, 0x6e, 0x63, 0x75, 0x72, 0x72, 0x65, 0x6e, 0x63, 0x79,
	0x22, 0x3a, 0x22, 0x45, 0x55, 0x52, 0x22, 0x2c, 0x22, 0x61, 0x6d, 0x6f, 0x75, 0x6e, 0x74, 0x5f,
	0x63, 0x65, 0x6e, 0x74, 0x73, 0x22, 0x3a, 0x31, 0x37, 0x30, 0x33, 0x2c, 0x22, 0x6f, 0x6b, 0x22,
	0x3a, 0x74, 0x72, 0x75, 0x65, 0x7d, 0x0a, 0x7b, 0x22, 0x73, 0x22, 0x2c, 0x22, 0x63, 0x75, 0x72,
	0x72, 0x65, 0x6e, 0x63, 0x79, 0x22, 0x3a, 0x22, 0x45, 0x55, 0x52, 0x22, 0x2c, 0x22, 0x61, 0x6d,
}

@(private = "file", rodata)
TEST_DICT_TINY_ZST := [?]u8 {
	0x28, 0xb5, 0x2f, 0xfd, 0x27, 0xa5, 0x5f, 0x28, 0x6f, 0x8f, 0xa5, 0x01, 0x00, 0xd8, 0x7b, 0x74,
	0x69, 0x6e, 0x76, 0x6f, 0x69, 0x63, 0x65, 0x2e, 0x70, 0x61, 0x69, 0x64, 0x6f, 0x6d, 0x65, 0x72,
	0x39, 0x39, 0x39, 0x39, 0x34, 0x32, 0x30, 0x30, 0x2c, 0x09, 0xf0, 0x2b, 0x31, 0x12, 0x7f, 0xd6,
	0x79, 0x65, 0x03, 0xb9, 0x22, 0xe8, 0x27, 0x05, 0xa6, 0x80, 0x81, 0x19, 0xff, 0x9a, 0x49, 0xfe,
	0x03, 0x20, 0xb5, 0x18, 0x65,
}

@(private = "file", rodata)
TEST_DICT_STREAM_ZST := [?]u8 {
	0x28, 0xb5, 0x2f, 0xfd, 0x07, 0x58, 0xa5, 0x5f, 0x28, 0x6f, 0xcd, 0x01, 0x00, 0x04, 0x02, 0x74,
	0x22, 0x3a, 0x22, 0x69, 0x6e, 0x76, 0x6f, 0x69, 0x63, 0x65, 0x2e, 0x70, 0x61, 0x69, 0x64, 0x73,
	0x74, 0x6f, 0x6d, 0x65, 0x72, 0x22, 0x3a, 0x5f, 0x39, 0x39, 0x39, 0x34, 0x32, 0x30, 0x30, 0x07,
	0xf0, 0x36, 0x24, 0x2a, 0x58, 0xed, 0x80, 0x4c, 0x58, 0x22, 0xea, 0x7e, 0xd9, 0xf4, 0x79, 0x07,
	0x0c, 0xfb, 0x46, 0x49, 0x11, 0x02, 0xa3, 0xa3, 0x94, 0x5a,
}

@(private = "file", rodata)
TEST_RAW_DICT_ZST := [?]u8 {
	0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x60, 0x65, 0x01, 0x00, 0xd8, 0x73, 0x74, 0x6f, 0x6d, 0x65, 0x72,
	0x22, 0x3a, 0x5f, 0x39, 0x39, 0x39, 0x39, 0x61, 0x6d, 0x6f, 0x75, 0x6e, 0x74, 0x5f, 0x73, 0x22,
	0x3a, 0x34, 0x32, 0x30, 0x30, 0x05, 0x00, 0x12, 0x63, 0x53, 0x85, 0x65, 0xfc, 0x40, 0xb5, 0x4b,
	0x60, 0x3c, 0xd1, 0x10, 0x04, 0x20, 0xb5, 0x18, 0x65,
}

@(test)
zstd_dictionary_reference_decode_and_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	dict_raw := TEST_DICT_512
	dict, derr := zstd.dict_parse(dict_raw[:])
	testing.expect_value(t, derr, zstd.Error.None)
	testing.expect(t, dict != nil)
	defer zstd.dict_destroy(dict)
	testing.expect(t, dict.has_tables)
	testing.expect(t, dict.dict_id != 0)

	want_tiny := `{"service":"billing-api","region":"eu-central-1","event":"invoice.paid","customer":"cust_9999","currency":"EUR","amount_cents":4200,"ok":true}` + "\n"

	// Missing dictionary fails with Unsupported_Dictionary.
	tiny_zst := TEST_DICT_TINY_ZST
	_, err := zstd.decompress(tiny_zst[:])
	testing.expect_value(t, err, zstd.Error.Unsupported_Dictionary)

	// Decode reference single-segment frame (dict_size > fcs, repeat FSE modes on block 0).
	got, gerr := zstd.decompress(tiny_zst[:], {dict = dict})
	testing.expect_value(t, gerr, zstd.Error.None)
	defer delete(got)
	testing.expect_value(t, string(got), want_tiny)

	// Decode reference streaming frame (no FCS, repeat FSE modes on block 0).
	stream_zst := TEST_DICT_STREAM_ZST
	got_s, serr := zstd.decompress(stream_zst[:], {dict = dict})
	testing.expect_value(t, serr, zstd.Error.None)
	defer delete(got_s)
	want_stream := make([dynamic]u8)
	defer delete(want_stream)
	for _ in 0 ..< 5 {
		append(&want_stream, ..transmute([]u8)want_tiny)
	}
	testing.expect(t, bytes.equal(got_s, want_stream[:]))

	// Raw content dictionary decode & mismatch check.
	raw_dict_bytes := make([dynamic]u8)
	defer delete(raw_dict_bytes)
	for _ in 0 ..< 4 {
		append(&raw_dict_bytes, ..transmute([]u8)string(`{"service":"billing-api","region":"eu-central-1","event":"invoice.paid","currency":"EUR","ok":true}` + "\n"))
	}
	rdict, rerr := zstd.dict_parse(raw_dict_bytes[:])
	testing.expect_value(t, rerr, zstd.Error.None)
	defer zstd.dict_destroy(rdict)
	testing.expect(t, !rdict.has_tables)
	testing.expect_value(t, rdict.dict_id, u32(0))

	// Using wrong dict for formatted frame returns Dictionary_Mismatch.
	_, merr := zstd.decompress(tiny_zst[:], {dict = rdict})
	testing.expect_value(t, merr, zstd.Error.Dictionary_Mismatch)

	raw_zst := TEST_RAW_DICT_ZST
	got_r, rgerr := zstd.decompress(raw_zst[:], {dict = rdict})
	testing.expect_value(t, rgerr, zstd.Error.None)
	defer delete(got_r)
	testing.expect_value(t, string(got_r), want_tiny)

	// Pure-Odin compress + decompress with formatted dict and raw dict.
	for lvl in ([?]int{1, 3, 6, 9}) {
		comp, cerr := zstd.compress(transmute([]u8)want_tiny, {level = lvl, checksum = true, dict = dict})
		testing.expect_value(t, cerr, zstd.Error.None)
		defer delete(comp)
		testing.expectf(t, len(comp) < len(want_tiny), "dict compress level %d did not shrink payload (%d >= %d)", lvl, len(comp), len(want_tiny))

		dec, dcer := zstd.decompress(comp, {dict = dict})
		testing.expect_value(t, dcer, zstd.Error.None)
		defer delete(dec)
		testing.expect_value(t, string(dec), want_tiny)
	}

	// Malformed formatted dictionary rejected cleanly.
	bad_dict := [?]u8{0x37, 0xa4, 0x30, 0xec, 0x00, 0x00, 0x00, 0x00}
	_, bderr := zstd.dict_parse(bad_dict[:])
	testing.expect_value(t, bderr, zstd.Error.Malformed_Dictionary)
}

@(test)
zstd_encode_roundtrip_all_shapes_and_levels :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Empty payload.
	{
		comp, err := zstd.compress(nil, {checksum = true})
		testing.expect_value(t, err, zstd.Error.None)
		defer delete(comp)
		dec, derr := zstd.decompress(comp)
		testing.expect_value(t, derr, zstd.Error.None)
		defer delete(dec)
		testing.expect_value(t, len(dec), 0)
	}

	// 2. RLE payload (64 KiB of 'Z').
	{
		rle := make([]u8, 65536)
		defer delete(rle)
		for i in 0 ..< len(rle) { rle[i] = 'Z' }
		comp, err := zstd.compress(rle, {checksum = true})
		testing.expect_value(t, err, zstd.Error.None)
		defer delete(comp)
		testing.expect(t, len(comp) < 32)
		dec, derr := zstd.decompress(comp)
		testing.expect_value(t, derr, zstd.Error.None)
		defer delete(dec)
		testing.expect(t, bytes.equal(dec, rle))
	}

	// 3. Repetitive JSON + high-byte UTF-8 (forces FSE-compressed Huffman weights and normalized FSE sequences).
	{
		payload := make([dynamic]u8)
		defer delete(payload)
		for i in 0 ..< 120 {
			append(&payload, ..transmute([]u8)string(`{"user":"René","city":"München","note":"café 🚀 naïve — €`))
			append(&payload, u8('0' + (i % 10)), u8('0' + ((i / 10) % 10)))
			append(&payload, ..transmute([]u8)string(`","tags":["alpha","beta","gamma"]}` + "\n"))
		}
		for lvl in ([?]int{1, 3, 5, 7, 9}) {
			comp, err := zstd.compress(payload[:], {level = lvl, checksum = (lvl & 1) == 1})
			testing.expect_value(t, err, zstd.Error.None)
			defer delete(comp)
			testing.expectf(t, len(comp) < len(payload) / 4, "level %d ratio too weak: %d -> %d", lvl, len(payload), len(comp))
			dec, derr := zstd.decompress(comp)
			testing.expect_value(t, derr, zstd.Error.None)
			defer delete(dec)
			testing.expect(t, bytes.equal(dec, payload[:]))
		}
	}

	// 4. Pseudo-random incompressible data (exercises Raw block fallback + multi-block).
	{
		rnd := make([]u8, 150_000)
		defer delete(rnd)
		state := u64(0x9E3779B97F4A7C15)
		for i in 0 ..< len(rnd) {
			state ~= state >> 12
			state ~= state << 25
			state ~= state >> 27
			rnd[i] = u8((state * 0x2545F4914F6CDD1D) >> 56)
		}
		comp, err := zstd.compress(rnd, {level = 3, checksum = true})
		testing.expect_value(t, err, zstd.Error.None)
		defer delete(comp)
		dec, derr := zstd.decompress(comp)
		testing.expect_value(t, derr, zstd.Error.None)
		defer delete(dec)
		testing.expect(t, bytes.equal(dec, rnd))
	}

	// 5. Multi-block (> 300 KiB) structured payload crossing 3 blocks + treeless/repeat paths.
	{
		big := make([dynamic]u8)
		defer delete(big)
		for i in 0 ..< 4500 {
			append(&big, ..transmute([]u8)string(`{"seq":`))
			append(&big, u8('0' + (i / 1000) % 10), u8('0' + (i / 100) % 10), u8('0' + (i / 10) % 10), u8('0' + i % 10))
			append(&big, ..transmute([]u8)string(`,"kind":"event","status":"ok","msg":"the quick brown fox jumps over the lazy dog"}` + "\n"))
		}
		testing.expect(t, len(big) > 300_000)
		comp, err := zstd.compress(big[:], {level = 6, checksum = true})
		testing.expect_value(t, err, zstd.Error.None)
		defer delete(comp)
		testing.expect(t, len(comp) < len(big) / 8)
		dec, derr := zstd.decompress(comp)
		testing.expect_value(t, derr, zstd.Error.None)
		defer delete(dec)
		testing.expect(t, bytes.equal(dec, big[:]))
	}
}

@(test)
zstd_stream_writer_roundtrip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Empty stream.
	{
		out_buf: bytes.Buffer
		defer bytes.buffer_destroy(&out_buf)
		sw: zstd.Stream_Writer
		testing.expect_value(t, zstd.stream_writer_init(&sw, bytes.buffer_to_stream(&out_buf), {checksum = true}), zstd.Error.None)
		defer zstd.stream_writer_destroy(&sw)
		testing.expect_value(t, zstd.stream_writer_close(&sw), zstd.Error.None)

		dec, derr := zstd.decompress(bytes.buffer_to_bytes(&out_buf))
		testing.expect_value(t, derr, zstd.Error.None)
		defer delete(dec)
		testing.expect_value(t, len(dec), 0)
	}

	// 2. Multi-block chunked stream (> 300 KiB written in irregular chunk sizes) with checksum + dict.
	{
		dict_raw := TEST_DICT_512
		dict, derr := zstd.dict_parse(dict_raw[:])
		testing.expect_value(t, derr, zstd.Error.None)
		defer zstd.dict_destroy(dict)

		src := make([dynamic]u8)
		defer delete(src)
		for i in 0 ..< 2500 {
			append(&src, ..transmute([]u8)string(`{"service":"billing-api","region":"eu-central-1","event":"invoice.paid","customer":"cust_`))
			append(&src, u8('0' + (i / 1000) % 10), u8('0' + (i / 100) % 10), u8('0' + (i / 10) % 10), u8('0' + i % 10))
			append(&src, ..transmute([]u8)string(`","currency":"EUR","amount_cents":1234,"ok":true}` + "\n"))
		}
		testing.expect(t, len(src) > 300_000)

		out_buf: bytes.Buffer
		defer bytes.buffer_destroy(&out_buf)
		sw: zstd.Stream_Writer
		testing.expect_value(t, zstd.stream_writer_init(&sw, bytes.buffer_to_stream(&out_buf), {level = 5, checksum = true, dict = dict}), zstd.Error.None)
		defer zstd.stream_writer_destroy(&sw)

		pos := 0
		chunk_sizes := [?]int{17, 1023, 50_000, 131_072, 4099}
		ci := 0
		for pos < len(src) {
			sz := min(chunk_sizes[ci % len(chunk_sizes)], len(src) - pos)
			n, werr := zstd.stream_writer_write(&sw, src[pos : pos + sz])
			testing.expect_value(t, werr, io.Error.None)
			testing.expect_value(t, n, sz)
			pos += sz
			ci += 1
		}
		testing.expect_value(t, zstd.stream_writer_close(&sw), zstd.Error.None)

		dec, dcerr := zstd.decompress(bytes.buffer_to_bytes(&out_buf), {dict = dict})
		testing.expect_value(t, dcerr, zstd.Error.None)
		defer delete(dec)
		testing.expect(t, bytes.equal(dec, src[:]))
	}
}

@(test)
zstd_window_log_and_nil_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a > 8 KiB structured payload to exercise multi-block window_log < 17 (RFC 8878 §3.1.1.2.3).
	src := make([dynamic]u8)
	defer delete(src)
	for i in 0 ..< 250 {
		append(&src, ..transmute([]u8)string(`{"k":"value_`))
		append(&src, u8('0' + (i / 100) % 10), u8('0' + (i / 10) % 10), u8('0' + i % 10))
		append(&src, ..transmute([]u8)string(`","flag":true,"pad":"abcdefgh"}` + "\n"))
	}

	// 1. compress() honors explicit window_log = 10 (1 KiB) even when len(src) > 1 KiB.
	for wlog in ([?]u8{10, 12, 16}) {
		win_sz := u64(1) << wlog
		comp, cerr := zstd.compress(src[:], {level = 3, checksum = true, window_log = wlog})
		testing.expect_value(t, cerr, zstd.Error.None)
		defer delete(comp)

		dec, derr := zstd.decompress(comp, {max_window_size = win_sz})
		testing.expect_value(t, derr, zstd.Error.None)
		defer delete(dec)
		testing.expect(t, bytes.equal(dec, src[:]))
	}

	// 2. Stream_Writer with window_log < 17 caps block sizes to min(128 KiB, window_size).
	for wlog in ([?]u8{10, 12}) {
		win_sz := u64(1) << wlog
		out_buf: bytes.Buffer
		defer bytes.buffer_destroy(&out_buf)
		sw: zstd.Stream_Writer
		testing.expect_value(t, zstd.stream_writer_init(&sw, bytes.buffer_to_stream(&out_buf), {level = 4, checksum = true, window_log = wlog}), zstd.Error.None)
		defer zstd.stream_writer_destroy(&sw)

		pos := 0
		for pos < len(src) {
			sz := min(333, len(src) - pos)
			n, werr := zstd.stream_writer_write(&sw, src[pos : pos + sz])
			testing.expect_value(t, werr, io.Error.None)
			testing.expect_value(t, n, sz)
			pos += sz
		}
		testing.expect_value(t, zstd.stream_writer_close(&sw), zstd.Error.None)

		dec, derr := zstd.decompress(bytes.buffer_to_bytes(&out_buf), {max_window_size = win_sz})
		testing.expect_value(t, derr, zstd.Error.None)
		defer delete(dec)
		testing.expect(t, bytes.equal(dec, src[:]))
	}

	// 3. runtime.nil_allocator() returns .Out_Of_Memory (never silent empty/truncated output).
	{
		_, e0 := zstd.compress(nil, {checksum = true}, runtime.nil_allocator())
		testing.expect_value(t, e0, zstd.Error.Out_Of_Memory)

		_, e1 := zstd.compress(src[:], {}, runtime.nil_allocator())
		testing.expect_value(t, e1, zstd.Error.Out_Of_Memory)

		_, e2 := zstd.compress(src[:], {level = 3, checksum = true}, runtime.nil_allocator())
		testing.expect_value(t, e2, zstd.Error.Out_Of_Memory)

		tiny := [?]u8{'a', 'b'}
		_, e2b := zstd.compress(tiny[:], {checksum = true}, runtime.nil_allocator())
		testing.expect_value(t, e2b, zstd.Error.Out_Of_Memory)

		dict_raw := TEST_DICT_512
		_, e3 := zstd.dict_parse(dict_raw[:], runtime.nil_allocator())
		testing.expect_value(t, e3, zstd.Error.Out_Of_Memory)
	}
}

@(test)
zstd_dict_edge_cases_and_streaming_offsets :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Truncated formatted dictionaries, zero/out-of-range repeat offsets, and empty raw dict.
	{
		dict_raw := TEST_DICT_512
		for cut in ([?]int{4, 7, 8, 20, 115, 120, 127, 128}) {
			_, err := zstd.dict_parse(dict_raw[:cut])
			testing.expectf(t, err == .Malformed_Dictionary, "formatted dict truncated at %d should fail, got %v", cut, err)
		}

		// Nil destroy and < 4-byte raw dictionaries.
		zstd.dict_destroy(nil)
		for raw_len in 1 ..= 3 {
			small_raw := [3]u8{'x', 'y', 'z'}
			sd, sderr := zstd.dict_parse(small_raw[:raw_len])
			testing.expect_value(t, sderr, zstd.Error.None)
			defer zstd.dict_destroy(sd)
			testing.expect(t, !sd.has_tables)
			testing.expect_value(t, sd.dict_id, u32(0))
			testing.expect_value(t, len(sd.content), raw_len)
		}

		// Zero repeat offset at bytes 116..119 (right after entropy tables).
		bad_rep0 := TEST_DICT_512
		bad_rep0[116] = 0
		bad_rep0[117] = 0
		bad_rep0[118] = 0
		bad_rep0[119] = 0
		_, e_zero := zstd.dict_parse(bad_rep0[:])
		testing.expect_value(t, e_zero, zstd.Error.Malformed_Dictionary)

		// Repeat offset larger than dict content.
		bad_rep_big := TEST_DICT_512
		bad_rep_big[116] = 0xFF
		bad_rep_big[117] = 0xFF
		_, e_big := zstd.dict_parse(bad_rep_big[:])
		testing.expect_value(t, e_big, zstd.Error.Malformed_Dictionary)

		// Empty raw dictionary succeeds cleanly.
		empty_d, e_empty := zstd.dict_parse(nil)
		testing.expect_value(t, e_empty, zstd.Error.None)
		defer zstd.dict_destroy(empty_d)
		testing.expect(t, !empty_d.has_tables)
		testing.expect_value(t, len(empty_d.content), 0)
	}

	// 2. RFC 8878 §3.1.1.5 streaming dictionary offset rules (window_size = 1024 < dict_size = 2048).
	{
		raw_dict := make([]u8, 2048)
		defer delete(raw_dict)
		for i in 0 ..< len(raw_dict) {
			raw_dict[i] = u8('a' + (i % 26))
		}
		// Place distinctive markers at dict_back=1500 (idx 548), dict_back=476 (idx 1572), and end (idx 2046..2048).
		copy(raw_dict[548:], "OFF1500!")
		copy(raw_dict[1572:], "AT_WINEQ")
		raw_dict[2046] = 'A'
		raw_dict[2047] = 'B'

		rdict, rerr := zstd.dict_parse(raw_dict)
		testing.expect_value(t, rerr, zstd.Error.None)
		defer zstd.dict_destroy(rdict)

		// (a) Streaming (!single_segment) with offset=1500 > window_size=1024 while frame_written=0 <= 1024 -> valid.
		frame_gt := [?]u8{0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x00, 0x45, 0x00, 0x00, 0x00, 0x01, 0x54, 0x00, 0x0a, 0x05, 0xdf, 0x05}
		got_a, ea := zstd.decompress(frame_gt[:], {dict = rdict})
		testing.expect_value(t, ea, zstd.Error.None)
		defer delete(got_a)
		testing.expect_value(t, string(got_a), "OFF1500!")

		// (b) Streaming with frame_written == window_size (1024) referencing dict at offset=1500 (dict_back=476) -> valid.
		frame_eq := [?]u8{0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x00, 0x02, 0x20, 0x00, 0x58, 0x45, 0x00, 0x00, 0x00, 0x01, 0x54, 0x00, 0x0a, 0x05, 0xdf, 0x05}
		got_b, eb := zstd.decompress(frame_eq[:], {dict = rdict})
		testing.expect_value(t, eb, zstd.Error.None)
		defer delete(got_b)
		testing.expect_value(t, len(got_b), 1032)
		testing.expect_value(t, string(got_b[1024:]), "AT_WINEQ")

		// (c) Streaming with frame_written == 1025 > window_size (1024) referencing dict -> rejected.
		frame_past := [?]u8{0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x00, 0x02, 0x20, 0x00, 0x58, 0x08, 0x00, 0x00, 0x59, 0x45, 0x00, 0x00, 0x00, 0x01, 0x54, 0x00, 0x0a, 0x05, 0xdf, 0x05}
		_, ec := zstd.decompress(frame_past[:], {dict = rdict})
		testing.expect_value(t, ec, zstd.Error.Malformed_Sequences)

		// (d) Dictionary-to-frame straddling overlapping match (offset=2 < ml=8, dict ends with "AB" -> "ABABABAB").
		frame_wrap := [?]u8{0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x00, 0x3d, 0x00, 0x00, 0x00, 0x01, 0x54, 0x00, 0x02, 0x05, 0x05}
		got_d, ed := zstd.decompress(frame_wrap[:], {dict = rdict})
		testing.expect_value(t, ed, zstd.Error.None)
		defer delete(got_d)
		testing.expect_value(t, string(got_d), "ABABABAB")
	}
}

@(private = "file")
Fault_Writer_Mode :: enum {
	Fail_EOF,
	Zero_Write,
	Over_Write,
}

@(private = "file")
fault_writer_proc :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
	_ = offset
	_ = whence
	fmode := (^Fault_Writer_Mode)(stream_data)^
	#partial switch mode {
	case .Write:
		switch fmode {
		case .Fail_EOF:
			return 0, .EOF
		case .Zero_Write:
			return 0, nil
		case .Over_Write:
			return i64(len(p)) + 1, nil
		}
	case .Query:
		return io.query_utility({.Write})
	}
	return 0, .Empty
}

@(test)
zstd_encode_bounded_window_tiny_and_dict_larger_than_window :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Default window_log=0 (18 = 256 KiB) on > 256 KiB input must NOT declare Single_Segment > 256 KiB.
	{
		big := make([dynamic]u8, 0, 310_000)
		defer delete(big)
		for i in 0 ..< 4500 {
			append(&big, ..transmute([]u8)string(`{"seq":`))
			append(&big, u8('0' + (i / 1000) % 10), u8('0' + (i / 100) % 10), u8('0' + (i / 10) % 10), u8('0' + i % 10))
			append(&big, ..transmute([]u8)string(`,"kind":"event","status":"ok","msg":"bounded window compliance"}` + "\n"))
		}
		testing.expect(t, len(big) > 300_000)

		comp, cerr := zstd.compress(big[:], {checksum = true})
		testing.expect_value(t, cerr, zstd.Error.None)
		defer delete(comp)

		// Must decode cleanly under both 512 KiB and exact 256 KiB window caps.
		dec512, d512 := zstd.decompress(comp, {max_window_size = 512 * 1024})
		testing.expect_value(t, d512, zstd.Error.None)
		defer delete(dec512)
		testing.expect(t, bytes.equal(dec512, big[:]))

		dec256, d256 := zstd.decompress(comp, {max_window_size = 256 * 1024})
		testing.expect_value(t, d256, zstd.Error.None)
		defer delete(dec256)
		testing.expect(t, bytes.equal(dec256, big[:]))

		_, d128 := zstd.decompress(comp, {max_window_size = 128 * 1024})
		testing.expect_value(t, d128, zstd.Error.Window_Too_Large)
	}

	// 2. 1..3-byte inputs (zero-alloc Raw fast path) + 4-byte boundary across levels, checksums, and dict.
	{
		dict_raw := TEST_DICT_512
		dict, derr := zstd.dict_parse(dict_raw[:])
		testing.expect_value(t, derr, zstd.Error.None)
		defer zstd.dict_destroy(dict)

		sample := [4]u8{'A', 'B', 'C', 'D'}
		for n in 1 ..= 4 {
			for lvl in ([?]int{1, 3, 6, 9}) {
				comp, cerr := zstd.compress(sample[:n], {level = lvl, checksum = (lvl & 1) == 1})
				testing.expect_value(t, cerr, zstd.Error.None)
				defer delete(comp)
				dec, dcerr := zstd.decompress(comp)
				testing.expect_value(t, dcerr, zstd.Error.None)
				defer delete(dec)
				testing.expect(t, bytes.equal(dec, sample[:n]))
			}
			comp_d, cderr := zstd.compress(sample[:n], {checksum = true, dict = dict})
			testing.expect_value(t, cderr, zstd.Error.None)
			defer delete(comp_d)
			dec_d, dderr := zstd.decompress(comp_d, {dict = dict})
			testing.expect_value(t, dderr, zstd.Error.None)
			defer delete(dec_d)
			testing.expect(t, bytes.equal(dec_d, sample[:n]))
		}
	}

	// 3. Multi-block compression & streaming when len(dict.content) > window_size (2 KiB dict, 1 KiB window).
	{
		raw_dict := make([]u8, 2048)
		defer delete(raw_dict)
		for i in 0 ..< len(raw_dict) {
			raw_dict[i] = u8('a' + (i % 26))
		}
		copy(raw_dict[1800:], "SHARED_DICT_TAIL_MARKER_0123456789")
		rdict, rerr := zstd.dict_parse(raw_dict)
		testing.expect_value(t, rerr, zstd.Error.None)
		defer zstd.dict_destroy(rdict)

		src := make([dynamic]u8)
		defer delete(src)
		for i in 0 ..< 120 {
			append(&src, ..transmute([]u8)string("SHARED_DICT_TAIL_MARKER_0123456789:"))
			append(&src, u8('0' + (i / 10) % 10), u8('0' + i % 10), '\n')
		}

		comp, cerr := zstd.compress(src[:], {level = 5, checksum = true, dict = rdict, window_log = 10})
		testing.expect_value(t, cerr, zstd.Error.None)
		defer delete(comp)
		dec, derr := zstd.decompress(comp, {dict = rdict, max_window_size = 1024})
		testing.expect_value(t, derr, zstd.Error.None)
		defer delete(dec)
		testing.expect(t, bytes.equal(dec, src[:]))

		out_buf: bytes.Buffer
		defer bytes.buffer_destroy(&out_buf)
		sw: zstd.Stream_Writer
		testing.expect_value(t, zstd.stream_writer_init(&sw, bytes.buffer_to_stream(&out_buf), {level = 5, checksum = true, dict = rdict, window_log = 10}), zstd.Error.None)
		defer zstd.stream_writer_destroy(&sw)
		wn, werr := zstd.stream_writer_write(&sw, src[:])
		testing.expect_value(t, werr, io.Error.None)
		testing.expect_value(t, wn, len(src))
		testing.expect_value(t, zstd.stream_writer_close(&sw), zstd.Error.None)

		dec_s, dserr := zstd.decompress(bytes.buffer_to_bytes(&out_buf), {dict = rdict, max_window_size = 1024})
		testing.expect_value(t, dserr, zstd.Error.None)
		defer delete(dec_s)
		testing.expect(t, bytes.equal(dec_s, src[:]))
	}
}

@(test)
zstd_stream_writer_errors_lifecycle_and_xxh64_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Nil safety, double-close, write-after-close, and nil_allocator OOM.
	{
		zstd.stream_writer_destroy(nil)
		testing.expect_value(t, zstd.stream_writer_close(nil), zstd.Error.None)
		n_nil, err_nil := zstd.stream_writer_write(nil, transmute([]u8)string("hi"))
		testing.expect_value(t, n_nil, 0)
		testing.expect_value(t, err_nil, io.Error.Closed)

		out_buf: bytes.Buffer
		defer bytes.buffer_destroy(&out_buf)
		sw: zstd.Stream_Writer
		testing.expect_value(t, zstd.stream_writer_init(&sw, bytes.buffer_to_stream(&out_buf), {}, runtime.nil_allocator()), zstd.Error.Out_Of_Memory)

		testing.expect_value(t, zstd.stream_writer_init(&sw, bytes.buffer_to_stream(&out_buf), {checksum = true}), zstd.Error.None)
		defer zstd.stream_writer_destroy(&sw)
		wn, werr := zstd.stream_writer_write(&sw, transmute([]u8)string("hello stream"))
		testing.expect_value(t, werr, io.Error.None)
		testing.expect_value(t, wn, 12)
		testing.expect_value(t, zstd.stream_writer_close(&sw), zstd.Error.None)
		// Double-close is idempotent; write-after-close returns .Closed.
		testing.expect_value(t, zstd.stream_writer_close(&sw), zstd.Error.None)
		n_after, err_after := zstd.stream_writer_write(&sw, transmute([]u8)string("more"))
		testing.expect_value(t, n_after, 0)
		testing.expect_value(t, err_after, io.Error.Closed)
	}

	// 2. Underlying io.Writer failures: .EOF, short (0, nil), and invalid n > len(rem).
	{
		block := make([]u8, 1025)
		defer delete(block)
		for i in 0 ..< len(block) {
			block[i] = u8(i & 0xFF)
		}

		cases := [?]struct {
			mode:     Fault_Writer_Mode,
			want_err: io.Error,
		}{
			{.Fail_EOF, .EOF},
			{.Zero_Write, .Short_Write},
			{.Over_Write, .Short_Write},
		}
		for tc in cases {
			fmode := tc.mode
			fw := io.Writer{data = &fmode, procedure = fault_writer_proc}
			sw: zstd.Stream_Writer
			testing.expect_value(t, zstd.stream_writer_init(&sw, fw, {window_log = 10}), zstd.Error.None)
			defer zstd.stream_writer_destroy(&sw)

			// Writing 1025 bytes with window_log=10 (max_block=1024) triggers flush inside write.
			wn, werr := zstd.stream_writer_write(&sw, block)
			testing.expect_value(t, wn, 1024)
			testing.expect_value(t, werr, tc.want_err)

			// Sticky error persists on subsequent write and close / double-close.
			wn2, werr2 := zstd.stream_writer_write(&sw, block[:4])
			testing.expect_value(t, wn2, 0)
			testing.expect_value(t, werr2, tc.want_err)
			testing.expect_value(t, zstd.stream_writer_close(&sw), zstd.Error.Io_Error)
			testing.expect_value(t, zstd.stream_writer_close(&sw), zstd.Error.Io_Error)
		}
	}

	// 3. XXH64 streaming chunk-boundary parity vs one-shot compress across tiny/odd/31/32/33-byte chunks.
	{
		chunk_plan := [?]int{1, 2, 3, 7, 13, 31, 32, 33, 5, 19}
		for length in ([?]int{0, 1, 3, 15, 31, 32, 33, 63, 64, 65, 100, 500}) {
			src := make([]u8, length)
			defer delete(src)
			for i in 0 ..< length {
				src[i] = u8((i * 53 + 17) & 0xFF)
			}

			oneshot, oerr := zstd.compress(src, {checksum = true})
			testing.expect_value(t, oerr, zstd.Error.None)
			defer delete(oneshot)

			out_buf: bytes.Buffer
			defer bytes.buffer_destroy(&out_buf)
			sw: zstd.Stream_Writer
			testing.expect_value(t, zstd.stream_writer_init(&sw, bytes.buffer_to_stream(&out_buf), {checksum = true}), zstd.Error.None)
			defer zstd.stream_writer_destroy(&sw)

			pos := 0
			ci := 0
			for pos < len(src) {
				sz := min(chunk_plan[ci % len(chunk_plan)], len(src) - pos)
				wn, werr := zstd.stream_writer_write(&sw, src[pos : pos + sz])
				testing.expect_value(t, werr, io.Error.None)
				testing.expect_value(t, wn, sz)
				pos += sz
				ci += 1
			}
			testing.expect_value(t, zstd.stream_writer_close(&sw), zstd.Error.None)

			streamed := bytes.buffer_to_bytes(&out_buf)
			testing.expect(t, len(oneshot) >= 4 && len(streamed) >= 4)
			// Trailing 4 bytes are the RFC 8878 XXH64 low-32 content checksum.
			testing.expect(t, bytes.equal(streamed[len(streamed) - 4:], oneshot[len(oneshot) - 4:]))

			dec, derr := zstd.decompress(streamed)
			testing.expect_value(t, derr, zstd.Error.None)
			defer delete(dec)
			testing.expect(t, bytes.equal(dec, src))
		}
	}
}

@(test)
zstd_encode_huffman_clamping_1stream_rle_and_fse_weights :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Fibonacci-frequency literals (18 symbols -> unclamped depth > 11 -> Kraft depth clamping to 11).
	{
		fib := [18]int{1, 1, 2, 3, 5, 8, 13, 21, 34, 55, 89, 144, 233, 377, 610, 987, 1597, 2584}
		src := make([dynamic]u8, 0, 6764)
		defer delete(src)
		for cnt, sym in fib {
			for _ in 0 ..< cnt {
				append(&src, u8('A' + sym))
			}
		}
		// Deterministic Fisher-Yates shuffle so LZ77 leaves skewed literals for Huffman.
		rng := u64(0x123456789ABCDEF1)
		for i := len(src) - 1; i > 0; i -= 1 {
			rng ~= rng >> 12
			rng ~= rng << 25
			rng ~= rng >> 27
			j := int((rng * 0x2545F4914F6CDD1D) % u64(i + 1))
			src[i], src[j] = src[j], src[i]
		}

		comp, cerr := zstd.compress(src[:], {level = 1, checksum = true})
		testing.expect_value(t, cerr, zstd.Error.None)
		defer delete(comp)
		testing.expect(t, len(comp) < len(src))

		dec, derr := zstd.decompress(comp)
		testing.expect_value(t, derr, zstd.Error.None)
		defer delete(dec)
		testing.expect(t, bytes.equal(dec, src[:]))
	}

	// 2. 1-stream compressed literals (32..255 B non-repeating skewed small alphabet).
	{
		src := make([]u8, 160)
		defer delete(src)
		rng := u64(0xCAFEBABE1337C0DE)
		for i in 0 ..< len(src) {
			rng ~= rng >> 12
			rng ~= rng << 25
			rng ~= rng >> 27
			r := (rng * 0x2545F4914F6CDD1D) >> 56
			src[i] = 'a' if r < 140 else ('b' if r < 210 else ('c' if r < 240 else 'd'))
		}
		comp, cerr := zstd.compress(src, {level = 1, checksum = true})
		testing.expect_value(t, cerr, zstd.Error.None)
		defer delete(comp)
		testing.expect(t, len(comp) < len(src))
		dec, derr := zstd.decompress(comp)
		testing.expect_value(t, derr, zstd.Error.None)
		defer delete(dec)
		testing.expect(t, bytes.equal(dec, src))
	}

	// 3. RLE literals inside a compressed block (distinct dict matches leave 10 identical 'A' literals).
	{
		dict_bytes := make([dynamic]u8)
		defer delete(dict_bytes)
		src := make([dynamic]u8)
		defer delete(src)
		for k in 0 ..< 10 {
			ch := u8('0' + k)
			seg := [16]u8{ch, ch, ch, ch, '_', 'P', 'A', 'T', 'T', 'E', 'R', 'N', '_', 'X', 'Y', 'Z'}
			append(&dict_bytes, ..seg[:])
			append(&src, 'A')
			append(&src, ..seg[:])
		}
		rdict, rerr := zstd.dict_parse(dict_bytes[:])
		testing.expect_value(t, rerr, zstd.Error.None)
		defer zstd.dict_destroy(rdict)

		comp, cerr := zstd.compress(src[:], {level = 3, checksum = true, dict = rdict})
		testing.expect_value(t, cerr, zstd.Error.None)
		defer delete(comp)
		testing.expect(t, len(comp) < len(src) / 2)

		dec, derr := zstd.decompress(comp, {dict = rdict})
		testing.expect_value(t, derr, zstd.Error.None)
		defer delete(dec)
		testing.expect(t, bytes.equal(dec, src[:]))
	}

	// 4. Even and odd `num_weights` FSE weight headers (`max_sym == 200` and `201` force FSE weights since > 128).
	for hi in ([?]u8{200, 201}) {
		src := make([]u8, 2000)
		defer delete(src)
		rng := u64(0x9E3779B97F4A7C15) ~ u64(hi)
		for i in 0 ..< len(src) {
			rng ~= rng >> 12
			rng ~= rng << 25
			rng ~= rng >> 27
			r := (rng * 0x2545F4914F6CDD1D) >> 56
			src[i] = 'a' if r < 140 else ('b' if r < 210 else ('c' if r < 242 else 'd'))
		}
		src[0] = hi
		src[len(src) / 2] = hi - 1

		comp, cerr := zstd.compress(src, {level = 1, checksum = true})
		testing.expect_value(t, cerr, zstd.Error.None)
		defer delete(comp)
		testing.expect(t, len(comp) < len(src))

		dec, derr := zstd.decompress(comp)
		testing.expect_value(t, derr, zstd.Error.None)
		defer delete(dec)
		testing.expect(t, bytes.equal(dec, src))
	}
}
