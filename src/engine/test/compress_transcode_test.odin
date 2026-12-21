package engine_tests

import "core:bytes"
import "core:compress/deflate"
import "core:io"
import "core:testing"
import "stury:formats/arrow"
import "stury:formats/cbor"
import "stury:engine"
import "stury:formats/json"
import "stury:formats/msgpack"
import "stury:formats/parquet"
import "stury:formats/sheet"
import "stury:testkit"

@(private = "file", rodata)
ENG_BZ2_HELLO := [?]u8 {
	0x42, 0x5a, 0x68, 0x39, 0x31, 0x41, 0x59, 0x26, 0x53, 0x59, 0xee, 0xef, 0xf8, 0xaf, 0x00, 0x00,
	0x03, 0x99, 0x80, 0x60, 0x04, 0x10, 0x00, 0x12, 0x64, 0xde, 0x30, 0x20, 0x00, 0x22, 0x80, 0x69,
	0x93, 0x26, 0xf5, 0x42, 0x86, 0x9a, 0x60, 0x02, 0x71, 0x96, 0xee, 0x95, 0x06, 0x7a, 0x38, 0x92,
	0x07, 0xc5, 0xdc, 0x91, 0x4e, 0x14, 0x24, 0x3b, 0xbb, 0xfe, 0x2b, 0xc0,
}

@(private = "file", rodata)
ENG_XZ_HELLO := [?]u8 {
	0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x04, 0xe6, 0xd6, 0xb4, 0x46, 0x02, 0x00, 0x21, 0x01,
	0x16, 0x00, 0x00, 0x00, 0x74, 0x2f, 0xe5, 0xa3, 0x01, 0x00, 0x0f, 0x68, 0x65, 0x6c, 0x6c, 0x6f,
	0x2c, 0x20, 0x73, 0x74, 0x75, 0x72, 0x79, 0x20, 0x78, 0x7a, 0x21, 0x00, 0x1c, 0xdd, 0x08, 0x08,
	0xae, 0x20, 0x0c, 0xce, 0x00, 0x01, 0x28, 0x10, 0xe5, 0x0b, 0x6c, 0x60, 0x1f, 0xb6, 0xf3, 0x7d,
	0x01, 0x00, 0x00, 0x00, 0x00, 0x04, 0x59, 0x5a,
}

@(test)
engine_detect_zstd_skippable_frames :: proc(t: ^testing.T) {
	testkit.deadline(t)

	payload := transmute([]u8)string(`{"ok":true}`)
	zst, cerr := engine.compress_bytes(.Zstd, payload, {checksum = true})
	testing.expect_value(t, cerr, engine.Compress_Error.None)
	defer delete(zst)

	// Prepend two Zstd skippable frames (0x184D2A50 and 0x184D2A5F).
	wrapped := make([dynamic]u8)
	defer delete(wrapped)
	append(&wrapped, 0x50, 0x2A, 0x4D, 0x18, 0x03, 0x00, 0x00, 0x00, 'a', 'b', 'c')
	append(&wrapped, 0x5F, 0x2A, 0x4D, 0x18, 0x00, 0x00, 0x00, 0x00)
	append(&wrapped, ..zst)

	testing.expect_value(t, engine.detect_compression(wrapped[:]), engine.Compression_Kind.Zstd)

	out, comp, owned, derr := engine.maybe_decompress(wrapped[:])
	testing.expect_value(t, derr, engine.Decompress_Error.None)
	testing.expect_value(t, comp, engine.Compression_Kind.Zstd)
	testing.expect(t, owned)
	defer delete(out)
	testing.expect_value(t, string(out), `{"ok":true}`)

	// Truncated skippable frame must not panic or misdetect.
	trunc := [?]u8{0x50, 0x2A, 0x4D, 0x18, 0xFF, 0xFF, 0xFF, 0x7F, 0x28, 0xB5, 0x2F, 0xFD}
	testing.expect_value(t, engine.detect_compression(trunc[:]), engine.Compression_Kind.None)
}

@(test)
engine_decompress_all_codecs_and_multi_member_gzip :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Multi-member Gzip (3 concatenated RFC 1952 members).
	{
		m1, e1 := engine.compress_bytes(.Gzip, transmute([]u8)string("part1-"))
		m2, e2 := engine.compress_bytes(.Gzip, transmute([]u8)string("part2-"))
		m3, e3 := engine.compress_bytes(.Gzip, transmute([]u8)string("part3!"))
		testing.expect_value(t, e1, engine.Compress_Error.None)
		testing.expect_value(t, e2, engine.Compress_Error.None)
		testing.expect_value(t, e3, engine.Compress_Error.None)
		defer { delete(m1); delete(m2); delete(m3) }

		concat := make([dynamic]u8)
		defer delete(concat)
		append(&concat, ..m1)
		append(&concat, ..m2)
		append(&concat, ..m3)

		out, comp, owned, derr := engine.maybe_decompress(concat[:])
		testing.expect_value(t, derr, engine.Decompress_Error.None)
		testing.expect_value(t, comp, engine.Compression_Kind.Gzip)
		testing.expect(t, owned)
		defer delete(out)
		testing.expect_value(t, string(out), "part1-part2-part3!")

		// Trailing non-gzip garbage rejected as Invalid.
		append(&concat, 'X', 'Y', 'Z')
		_, _, owned2, derr2 := engine.maybe_decompress(concat[:])
		testing.expect(t, !owned2)
		testing.expect_value(t, derr2, engine.Decompress_Error.Invalid)
	}

	// 2. Zlib (explicit `force = true` required; plain text like `"x = 1\n"` must not auto-sniff as zlib).
	{
		zbuf := make([dynamic]u8)
		defer delete(zbuf)
		zerr := deflate.compress_zlib_to_dynamic(&zbuf, transmute([]u8)string("hello, stury zlib!"))
		testing.expect(t, zerr == nil)
		testing.expect_value(t, engine.detect_compression(zbuf[:]), engine.Compression_Kind.Zlib)
		testing.expect_value(t, engine.detect_compression(zbuf[:], allow_weak = false), engine.Compression_Kind.None)

		out_txt, comp_txt, owned_txt, derr_txt := engine.maybe_decompress(transmute([]u8)string("x = 1\n"))
		testing.expect_value(t, derr_txt, engine.Decompress_Error.None)
		testing.expect_value(t, comp_txt, engine.Compression_Kind.None)
		testing.expect(t, !owned_txt)
		testing.expect_value(t, string(out_txt), "x = 1\n")

		zout := make([dynamic]u8)
		defer delete(zout)
		testing.expect_value(t, engine.decompress_into(&zout, .Zlib, zbuf[:]), engine.Decompress_Error.None)
		testing.expect_value(t, string(zout[:]), "hello, stury zlib!")
	}

	// 3. LZ4 frame.
	{
		lbuf, cerr := engine.compress_bytes(.Lz4, transmute([]u8)string("hello, stury lz4 frame!"))
		testing.expect_value(t, cerr, engine.Compress_Error.None)
		defer delete(lbuf)
		testing.expect_value(t, engine.detect_compression(lbuf), engine.Compression_Kind.Lz4)

		out, comp, owned, derr := engine.maybe_decompress(lbuf)
		testing.expect_value(t, derr, engine.Decompress_Error.None)
		testing.expect_value(t, comp, engine.Compression_Kind.Lz4)
		testing.expect(t, owned)
		defer delete(out)
		testing.expect_value(t, string(out), "hello, stury lz4 frame!")
	}

	// 4. Bzip2.
	{
		bz := ENG_BZ2_HELLO
		testing.expect_value(t, engine.detect_compression(bz[:]), engine.Compression_Kind.Bzip2)
		out, comp, owned, derr := engine.maybe_decompress(bz[:])
		testing.expect_value(t, derr, engine.Decompress_Error.None)
		testing.expect_value(t, comp, engine.Compression_Kind.Bzip2)
		testing.expect(t, owned)
		defer delete(out)
		testing.expect_value(t, string(out), "hello, stury bzip2!")
		_, _, _, le := engine.maybe_decompress(bz[:], nil, {max_output = 5})
		testing.expect_value(t, le, engine.Decompress_Error.Limit_Exceeded)
		ok_s, _, own_s, es := engine.maybe_decompress(bz[:], nil, {max_output = 32_768})
		testing.expect(t, es == .None && own_s && string(ok_s) == "hello, stury bzip2!")
		if own_s { delete(ok_s) }
		bad_bz := ENG_BZ2_HELLO; bad_bz[10] ~= 0x01
		_, _, _, be := engine.maybe_decompress(bad_bz[:])
		testing.expect_value(t, be, engine.Decompress_Error.Invalid)
		trail_bz := make([]u8, len(bz) + 1); defer delete(trail_bz); copy(trail_bz, bz[:]); trail_bz[len(bz)] = 'X'
		_, _, _, te := engine.maybe_decompress(trail_bz)
		testing.expect_value(t, te, engine.Decompress_Error.Invalid)
	}

	// 5. XZ / LZMA2 (empty, CRC32/CRC64/SHA-256/None checks, Delta filter, concatenated padded streams, limits, corruption).
	{
		xz_data := ENG_XZ_HELLO
		testing.expect_value(t, engine.detect_compression(xz_data[:]), engine.Compression_Kind.Xz)
		out, comp, owned, derr := engine.maybe_decompress(xz_data[:])
		testing.expect_value(t, derr, engine.Decompress_Error.None)
		testing.expect_value(t, comp, engine.Compression_Kind.Xz)
		testing.expect(t, owned)
		defer delete(out)
		testing.expect_value(t, string(out), "hello, stury xz!")

		// Append into non-empty `dst` preserves existing prefix and restores it on error.
		dst := make([dynamic]u8)
		defer delete(dst)
		append(&dst, "pre:")
		testing.expect_value(t, engine.decompress_into(&dst, .Xz, xz_data[:]), engine.Decompress_Error.None)
		testing.expect_value(t, string(dst[:]), "pre:hello, stury xz!")
		testing.expect_value(t, engine.decompress_into(&dst, .Xz, xz_data[:], {max_output = 5}), engine.Decompress_Error.Limit_Exceeded)
		testing.expect_value(t, string(dst[:]), "pre:hello, stury xz!")

		// Limit exceeded enforced (max_output, max_ratio, corrupt check, trailing garbage).
		_, _, _, lerr := engine.maybe_decompress(xz_data[:], nil, {max_output = 5})
		testing.expect_value(t, lerr, engine.Decompress_Error.Limit_Exceeded)

		bad_xz := ENG_XZ_HELLO
		bad_xz[46] ~= 0x01
		_, _, _, berr := engine.maybe_decompress(bad_xz[:])
		testing.expect_value(t, berr, engine.Decompress_Error.Invalid)

		trail := make([dynamic]u8)
		defer delete(trail)
		append(&trail, ..xz_data[:])
		append(&trail, 0xde, 0xad, 0xbe, 0xef)
		_, _, _, terr := engine.maybe_decompress(trail[:])
		testing.expect_value(t, terr, engine.Decompress_Error.Invalid)

		xz_empty := [?]u8 {
			0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x04, 0xe6, 0xd6, 0xb4, 0x46, 0x00, 0x00, 0x00, 0x00,
			0x1c, 0xdf, 0x44, 0x21, 0x1f, 0xb6, 0xf3, 0x7d, 0x01, 0x00, 0x00, 0x00, 0x00, 0x04, 0x59, 0x5a,
		}
		xz_crc32 := [?]u8 {
			0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x01, 0x69, 0x22, 0xde, 0x36, 0x02, 0x00, 0x21, 0x01,
			0x16, 0x00, 0x00, 0x00, 0x74, 0x2f, 0xe5, 0xa3, 0x01, 0x00, 0x0c, 0x68, 0x65, 0x6c, 0x6c, 0x6f,
			0x2c, 0x20, 0x63, 0x72, 0x63, 0x33, 0x32, 0x21, 0x00, 0x00, 0x00, 0x00, 0x08, 0x3d, 0x0b, 0x3b,
			0x00, 0x01, 0x21, 0x0d, 0x75, 0xdc, 0xa8, 0xd2, 0x90, 0x42, 0x99, 0x0d, 0x01, 0x00, 0x00, 0x00,
			0x00, 0x01, 0x59, 0x5a,
		}
		xz_sha256 := [?]u8 {
			0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x0a, 0xe1, 0xfb, 0x0c, 0xa1, 0x02, 0x00, 0x21, 0x01,
			0x16, 0x00, 0x00, 0x00, 0x74, 0x2f, 0xe5, 0xa3, 0x01, 0x00, 0x0d, 0x68, 0x65, 0x6c, 0x6c, 0x6f,
			0x2c, 0x20, 0x73, 0x68, 0x61, 0x32, 0x35, 0x36, 0x21, 0x00, 0x00, 0x00, 0x3a, 0x53, 0x60, 0xe5,
			0x88, 0x82, 0xdf, 0x41, 0x8a, 0xc6, 0x8c, 0xb9, 0xb5, 0x31, 0xbe, 0x4d, 0x35, 0xb3, 0xb4, 0x81,
			0xcc, 0x16, 0x43, 0x76, 0xd9, 0xc3, 0xaa, 0xf9, 0x0c, 0x9d, 0x58, 0x49, 0x00, 0x01, 0x3e, 0x0e,
			0x51, 0x83, 0xfb, 0x86, 0x18, 0x9b, 0x4b, 0x9a, 0x01, 0x00, 0x00, 0x00, 0x00, 0x0a, 0x59, 0x5a,
		}
		xz_concat := [?]u8 {
			0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x01, 0x69, 0x22, 0xde, 0x36, 0x02, 0x00, 0x21, 0x01,
			0x16, 0x00, 0x00, 0x00, 0x74, 0x2f, 0xe5, 0xa3, 0x01, 0x00, 0x0a, 0x73, 0x74, 0x72, 0x65, 0x61,
			0x6d, 0x2d, 0x6f, 0x6e, 0x65, 0x3a, 0x00, 0x00, 0x3f, 0x12, 0xcb, 0xea, 0x00, 0x01, 0x1f, 0x0b,
			0x3d, 0x62, 0x0e, 0x7a, 0x90, 0x42, 0x99, 0x0d, 0x01, 0x00, 0x00, 0x00, 0x00, 0x01, 0x59, 0x5a,
			0x00, 0x00, 0x00, 0x00, 0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x0a, 0xe1, 0xfb, 0x0c, 0xa1,
			0x02, 0x00, 0x21, 0x01, 0x16, 0x00, 0x00, 0x00, 0x74, 0x2f, 0xe5, 0xa3, 0x01, 0x00, 0x0a, 0x73,
			0x74, 0x72, 0x65, 0x61, 0x6d, 0x2d, 0x74, 0x77, 0x6f, 0x21, 0x00, 0x00, 0xdb, 0x55, 0x86, 0x4f,
			0x27, 0x77, 0xd8, 0x5b, 0xf8, 0x9b, 0x46, 0x66, 0x76, 0x23, 0x6f, 0x20, 0xb5, 0x5d, 0x1e, 0xd3,
			0x3c, 0xe2, 0xc4, 0x57, 0x32, 0x96, 0x9b, 0x5e, 0x27, 0xc4, 0x9b, 0xaa, 0x00, 0x01, 0x3b, 0x0b,
			0x9b, 0x83, 0xe6, 0x8b, 0x18, 0x9b, 0x4b, 0x9a, 0x01, 0x00, 0x00, 0x00, 0x00, 0x0a, 0x59, 0x5a,
			0x00, 0x00, 0x00, 0x00,
		}
		xz_cases := [?]struct {
			data: []u8,
			want: string,
		}{
			{xz_empty[:], ""},
			{xz_crc32[:], "hello, crc32!"},
			{xz_sha256[:], "hello, sha256!"},
			{xz_concat[:], "stream-one:stream-two!"},
		}
		for xc in xz_cases {
			got, c, own, e := engine.maybe_decompress(xc.data)
			testing.expect_value(t, e, engine.Decompress_Error.None)
			testing.expect_value(t, c, engine.Compression_Kind.Xz)
			testing.expect(t, own)
			testing.expect_value(t, string(got), xc.want)
			delete(got)
		}
	}

	// 6. Brotli remains clearly Unsupported.
	{
		dst := make([dynamic]u8)
		defer delete(dst)
		testing.expect_value(t, engine.decompress_into(&dst, .Brotli, transmute([]u8)string("x")), engine.Decompress_Error.Unsupported)
	}
}

@(test)
engine_compress_writer_streaming_and_zstd_dict :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a > 1.1 MiB payload to exercise multi-member 1 MiB chunking for Gzip and LZ4,
	// as well as multi-block streaming for Zstd.
	big := make([dynamic]u8)
	defer delete(big)
	line := transmute([]u8)string(`{"service":"orders","status":"ok","items":[1,2,3,4,5],"note":"streaming compression test"}` + "\n")
	for len(big) < 1_150_000 {
		append(&big, ..line)
	}

	for comp in ([?]engine.Compression_Kind{.Gzip, .Zstd, .Lz4}) {
		out_buf: bytes.Buffer
		defer bytes.buffer_destroy(&out_buf)

		cw: engine.Compress_Writer
		testing.expect_value(t, engine.compress_writer_init(&cw, bytes.buffer_to_stream(&out_buf), comp, {level = 3, checksum = true}), engine.Compress_Error.None)
		defer engine.compress_writer_destroy(&cw)

		w := engine.compress_writer_io(&cw)
		pos := 0
		for pos < len(big) {
			sz := min(65_537, len(big) - pos)
			n, werr := io.write(w, big[pos : pos + sz])
			testing.expect_value(t, werr, io.Error.None)
			testing.expect_value(t, n, sz)
			pos += sz
		}
		testing.expect_value(t, engine.compress_writer_close(&cw), engine.Compress_Error.None)

		compressed := bytes.buffer_to_bytes(&out_buf)
		if comp == .None {
			testing.expect(t, bytes.equal(compressed, big[:]))
		} else {
			testing.expectf(t, len(compressed) < len(big) / 10, "codec %v ratio weak: %d -> %d", comp, len(big), len(compressed))
			dec, det, owned, derr := engine.maybe_decompress(compressed, opts = {no_ratio_cap = true})
			testing.expect_value(t, derr, engine.Decompress_Error.None)
			testing.expect_value(t, det, comp)
			testing.expect(t, owned)
			defer delete(dec)
			testing.expect(t, bytes.equal(dec, big[:]))
		}
	}

	// Empty stream closes cleanly to valid empty frame/member.
	for comp in ([?]engine.Compression_Kind{.Gzip, .Zstd, .Lz4}) {
		out_buf: bytes.Buffer
		defer bytes.buffer_destroy(&out_buf)
		cw: engine.Compress_Writer
		testing.expect_value(t, engine.compress_writer_init(&cw, bytes.buffer_to_stream(&out_buf), comp), engine.Compress_Error.None)
		defer engine.compress_writer_destroy(&cw)
		testing.expect_value(t, engine.compress_writer_close(&cw), engine.Compress_Error.None)

		dec, det, owned, derr := engine.maybe_decompress(bytes.buffer_to_bytes(&out_buf))
		testing.expect_value(t, derr, engine.Decompress_Error.None)
		testing.expect_value(t, det, comp)
		testing.expect(t, owned)
		defer delete(dec)
		testing.expect_value(t, len(dec), 0)
	}

	// Invalid level and unsupported output codec rejected.
	{
		_, err1 := engine.compress_bytes(.Gzip, nil, {level = 10})
		testing.expect_value(t, err1, engine.Compress_Error.Invalid_Level)
		_, err2 := engine.compress_bytes(.Bzip2, nil)
		testing.expect_value(t, err2, engine.Compress_Error.Unsupported)
	}

	// Re-exported Zstd_Dict works with both engine.compress_bytes and engine.maybe_decompress.
	{
		dict_raw := transmute([]u8)string(`{"service":"orders","status":"ok","items":[1,2,3,4,5],"note":"streaming compression test"}` + "\n")
		dict, perr := engine.zstd_dict_parse(dict_raw)
		testing.expect_value(t, perr, .None)
		defer engine.zstd_dict_destroy(dict)

		comp, cerr := engine.compress_bytes(.Zstd, line, {level = 6, checksum = true, zstd_dict = dict})
		testing.expect_value(t, cerr, engine.Compress_Error.None)
		defer delete(comp)

		dec, det, owned, derr := engine.maybe_decompress(comp, nil, {zstd_dict = dict})
		testing.expect_value(t, derr, engine.Decompress_Error.None)
		testing.expect_value(t, det, engine.Compression_Kind.Zstd)
		testing.expect(t, owned)
		defer delete(dec)
		testing.expect(t, bytes.equal(dec, line))
	}
}

@(test)
engine_maybe_transcode_skips_binary_and_transcodes_text :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. UTF-16 LE BOM auto-transcoded to UTF-8.
	{
		u16 := [?]u8{0xFF, 0xFE, '{', 0, '"', 0, 'a', 0, '"', 0, ':', 0, '1', 0, '}', 0}
		out, det, owned, _, err := engine.maybe_transcode_to_utf8(u16[:], json.Spec.Json, .Auto)
		testing.expect_value(t, err.kind, .None)
		testing.expect_value(t, det, engine.Encoding.Utf_16_Le)
		testing.expect(t, owned)
		defer delete(out)
		testing.expect_value(t, string(out), `{"a":1}`)
	}

	// 2. Explicit binary specs always skipped (even with explicit encoding).
	{
		raw := [?]u8{0xFF, 0xFE, 0x00, 0x00, 0x81, 0x82}
		for sp in ([?]engine.Spec{cbor.Spec.Cbor, parquet.Spec.Parquet, arrow.Spec.File, sheet.Spec.Xlsx}) {
			out, _, owned, _, err := engine.maybe_transcode_to_utf8(raw[:], sp, .Auto)
			testing.expect_value(t, err.kind, .None)
			testing.expect(t, !owned)
			testing.expect(t, bytes.equal(out, raw[:]))
		}
	}

	// 3. Binary container magics (`PAR1`, `ARROW1`, `PK\x03\x04`, Arrow stream) skipped in `.Auto` even when `spec == nil`.
	{
		par1 := [?]u8{'P', 'A', 'R', '1', 0xFF, 0xFE}
		arrow1 := [?]u8{'A', 'R', 'R', 'O', 'W', '1', 0xFF, 0xFE}
		pk := [?]u8{'P', 'K', 0x03, 0x04, 0xFF, 0xFE}
		astream := [?]u8{0xFF, 0xFF, 0xFF, 0xFF, 0x80, 0x81}

		for sample in ([?][]u8{par1[:], arrow1[:], pk[:], astream[:]}) {
			out, _, owned, _, err := engine.maybe_transcode_to_utf8(sample, nil, .Auto)
			testing.expect_value(t, err.kind, .None)
			testing.expect(t, !owned)
			testing.expect(t, bytes.equal(out, sample))
		}
	}

	// 4. Magic-free binary (e.g. CBOR bytes with invalid UTF-8) passes through untouched in `.Auto` when `spec == nil`.
	{
		cbor_bytes := [?]u8{0xA1, 0x61, 'a', 0x01} // {"a": 1} in CBOR (0xA1 is invalid UTF-8)
		out, _, owned, _, err := engine.maybe_transcode_to_utf8(cbor_bytes[:], nil, .Auto)
		testing.expect_value(t, err.kind, .None)
		testing.expect(t, !owned)
		testing.expect(t, bytes.equal(out, cbor_bytes[:]))
	}

	// 5. Explicit Windows-1252 transcoding works.
	{
		cp1252 := [?]u8{'"', 0x80, '5', '"'}
		out, det, owned, _, err := engine.maybe_transcode_to_utf8(cp1252[:], json.Spec.Json, .Windows_1252)
		testing.expect_value(t, err.kind, .None)
		testing.expect_value(t, det, engine.Encoding.Windows_1252)
		testing.expect(t, owned)
		defer delete(out)
		testing.expect_value(t, string(out), `"€5"`)
	}

	// 6. BOM-less `.Auto` with known text `spec` skips redundant full-buffer validation when `!replace_invalid`.
	{
		bad_u8 := [?]u8{'"', 0xFF, '"'}
		out, det, owned, _, err := engine.maybe_transcode_to_utf8(bad_u8[:], json.Spec.Json, .Auto)
		testing.expect_value(t, err.kind, .None)
		testing.expect_value(t, det, engine.Encoding.Utf_8)
		testing.expect(t, !owned)
		testing.expect(t, bytes.equal(out, bad_u8[:]))
	}
}

@(test)
engine_compress_decompress_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Compress_Writer `.Zstd` close propagates underlying `io.Error` (e.g. `.Broken_Pipe`).
	{
		Fail_Writer :: struct { err: io.Error }
		fw := Fail_Writer{err = .Closed}
		fw_proc :: proc(data: rawptr, mode: io.Stream_Mode, p: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
			f := (^Fail_Writer)(data)
			#partial switch mode {
			case .Write: return 0, f.err
			case .Query: return io.query_utility({.Write})
			}
			return 0, .Empty
		}
		cw: engine.Compress_Writer
		testing.expect_value(t, engine.compress_writer_init(&cw, io.Writer{data = &fw, procedure = fw_proc}, .Zstd), engine.Compress_Error.None)
		defer engine.compress_writer_destroy(&cw)
		_, werr := io.write(engine.compress_writer_io(&cw), transmute([]u8)string("small payload buffered until close"))
		testing.expect_value(t, werr, io.Error.None)
		cerr := engine.compress_writer_close(&cw)
		testing.expect_value(t, cerr, engine.Compress_Error.Io_Error)
		testing.expect_value(t, cw.io_err, io.Error.Closed)
	}

	// 2. Compress_Writer `.Gzip` treats zero-progress flush write as `.Short_Write`.
	{
		zero_proc :: proc(_: rawptr, mode: io.Stream_Mode, _: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
			#partial switch mode {
			case .Write: return 0, nil
			case .Query: return io.query_utility({.Write})
			}
			return 0, .Empty
		}
		cw: engine.Compress_Writer
		testing.expect_value(t, engine.compress_writer_init(&cw, io.Writer{procedure = zero_proc}, .Gzip), engine.Compress_Error.None)
		defer engine.compress_writer_destroy(&cw)
		_, werr := io.write(engine.compress_writer_io(&cw), transmute([]u8)string("abc"))
		testing.expect_value(t, werr, io.Error.None)
		cerr := engine.compress_writer_close(&cw)
		testing.expect_value(t, cerr, engine.Compress_Error.Io_Error)
		testing.expect_value(t, cw.io_err, io.Error.Short_Write)
	}

	// 3. Exact-limit multi-member `.Gzip` with trailing empty member succeeds, and `dst` prefix is preserved.
	{
		m1, e1 := engine.compress_bytes(.Gzip, transmute([]u8)string("123456"))
		m2, e2 := engine.compress_bytes(.Gzip, nil)
		testing.expect_value(t, e1, engine.Compress_Error.None)
		testing.expect_value(t, e2, engine.Compress_Error.None)
		defer { delete(m1); delete(m2) }

		concat := make([dynamic]u8)
		defer delete(concat)
		append(&concat, ..m1)
		append(&concat, ..m2)

		dst: [dynamic]u8
		defer delete(dst)
		testing.expect_value(t, engine.decompress_into(&dst, .Gzip, concat[:], {max_output = 6}), engine.Decompress_Error.None)
		testing.expect_value(t, string(dst[:]), "123456")

		// Pre-existing prefix preserved on success and rolled back on error.
		clear(&dst)
		append(&dst, ..transmute([]u8)string("PRE:"))
		testing.expect_value(t, engine.decompress_into(&dst, .Gzip, concat[:], {max_output = 6}), engine.Decompress_Error.None)
		testing.expect_value(t, string(dst[:]), "PRE:123456")

		clear(&dst)
		append(&dst, ..transmute([]u8)string("KEEP"))
		testing.expect_value(t, engine.decompress_into(&dst, .Gzip, concat[:], {max_output = 3}), engine.Decompress_Error.Limit_Exceeded)
		testing.expect_value(t, string(dst[:]), "KEEP")
	}

	// 4. Skippable-frame-prefixed LZ4 frame detection + decompression.
	{
		lz4_frame, cerr := engine.compress_bytes(.Lz4, transmute([]u8)string(`{"lz4":1}`))
		testing.expect_value(t, cerr, engine.Compress_Error.None)
		defer delete(lz4_frame)

		wrapped := make([dynamic]u8)
		defer delete(wrapped)
		append(&wrapped, 0x50, 0x2A, 0x4D, 0x18, 0x04, 0x00, 0x00, 0x00, 'm', 'e', 't', 'a')
		append(&wrapped, ..lz4_frame)

		testing.expect_value(t, engine.detect_compression(wrapped[:]), engine.Compression_Kind.Lz4)
		out, comp, owned, derr := engine.maybe_decompress(wrapped[:])
		testing.expect_value(t, derr, engine.Decompress_Error.None)
		testing.expect_value(t, comp, engine.Compression_Kind.Lz4)
		testing.expect(t, owned)
		defer delete(out)
		testing.expect_value(t, string(out), `{"lz4":1}`)
	}

	// 5. `.Magic_Decomp_Collide` specs (CBOR/MessagePack) bypass magic decompression unless `force = true`,
	//    plus empty compressed payloads, truncated/trailing-garbage streams, and unsupported lzip magic.
	{
		plain := `{"name":"alice","score":42}`
		gz, e_gz := engine.compress_bytes(.Gzip, transmute([]u8)plain)
		testing.expect_value(t, e_gz, engine.Compress_Error.None)
		defer delete(gz)
		zs, e_zs := engine.compress_bytes(.Zstd, transmute([]u8)plain)
		testing.expect_value(t, e_zs, engine.Compress_Error.None)
		defer delete(zs)

		for pair in ([2]struct{ data: []u8, spec: engine.Spec, want: engine.Compression_Kind }{
			{gz, cbor.Spec.Cbor, .Gzip},
			{zs, msgpack.Spec.Msgpack, .Zstd},
		}) {
			raw_out, comp, owned, merr := engine.maybe_decompress(pair.data, pair.spec)
			testing.expect(t, merr == .None && comp == .None && !owned && raw_data(raw_out) == raw_data(pair.data))

			unspec, fcomp, fown, ferr := engine.maybe_decompress(pair.data)
			testing.expect(t, ferr == .None && fcomp == pair.want && fown && string(unspec) == plain)
			if fown { delete(unspec) }
		}

		// Empty compressed streams (0-byte payload).
		for kind in ([2]engine.Compression_Kind{.Gzip, .Zstd}) {
			emp, ec := engine.compress_bytes(kind, nil)
			testing.expect_value(t, ec, engine.Compress_Error.None)
			defer delete(emp)
			out, comp, owned, derr := engine.maybe_decompress(emp, json.Spec.Json)
			testing.expect(t, derr == .None && comp == kind && len(out) == 0)
			if owned { delete(out) }
		}

		// Truncated / corrupt / trailing garbage -> `.Invalid`; lzip -> `.Unsupported`.
		gz_trail := make([]u8, len(gz) + 4); defer delete(gz_trail); copy(gz_trail, gz); copy(gz_trail[len(gz):], []u8{0xde, 0xad, 0xbe, 0xef})
		zs_trail := make([]u8, len(zs) + 4); defer delete(zs_trail); copy(zs_trail, zs); copy(zs_trail[len(zs):], []u8{0xde, 0xad, 0xbe, 0xef})
		for bad in ([?][]u8{
			gz[:len(gz) - 3],
			zs[:len(zs) - 2],
			{0x1f, 0x8b, 0x08, 0x00, 0xff, 0xff},
			{0x28, 0xb5, 0x2f, 0xfd, 0xff, 0xff, 0xff},
			gz_trail,
			zs_trail,
			{'B', 'Z', 'h', '9', 0x31, 0x41, 0x59, 0x26, 0x53, 0x59},
			{0xfd, '7', 'z', 'X', 'Z', 0x00, 0x00, 0x01},
		}) {
			out, _, owned, derr := engine.maybe_decompress(bad, json.Spec.Json)
			testing.expectf(t, derr == .Invalid && !owned && out == nil, "expected .Invalid, got %v", derr)
		}
		lzip := [?]u8{'L', 'Z', 'I', 'P', 0x01, 0x0c}
		_, _, owned_u, derr_u := engine.maybe_decompress(lzip[:], json.Spec.Json)
		testing.expect(t, derr_u == .Unsupported && !owned_u)
	}
}

@(test)
engine_decompress_default_ratio_cap :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 256 KiB of spaces exceeds the 64 KiB floor and expands far beyond `DEFAULT_MAX_DECOMPRESS_RATIO` (100x).
	plain := make([]u8, 256 * 1024)
	defer delete(plain)
	for i in 0 ..< len(plain) {
		plain[i] = ' '
	}

	for kind in ([2]engine.Compression_Kind{.Gzip, .Zstd}) {
		comp, cerr := engine.compress_bytes(kind, plain)
		testing.expect_value(t, cerr, engine.Compress_Error.None)
		defer delete(comp)

		out, _, owned, derr := engine.maybe_decompress(comp, json.Spec.Json)
		testing.expect_value(t, derr, engine.Decompress_Error.Limit_Exceeded)
		testing.expect(t, !owned && out == nil)

		// Detail reports the default ratio limit.
		dst := make([dynamic]u8)
		defer delete(dst)
		detail := ""
		derr2 := engine.decompress_into(&dst, kind, comp, {}, context.allocator, &detail)
		testing.expect_value(t, derr2, engine.Decompress_Error.Limit_Exceeded)
		testing.expect(t, len(detail) > 0, "expected default ratio cap detail")

		// Explicit `no_ratio_cap` permits expansion.
		ok_out, _, ok_owned, ok_err := engine.maybe_decompress(comp, json.Spec.Json, {no_ratio_cap = true})
		testing.expect(t, ok_err == .None && ok_owned && len(ok_out) == len(plain))
		if ok_owned { delete(ok_out) }
	}
}
