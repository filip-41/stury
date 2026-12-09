package cli_tests

import "core:encoding/endian"
import "core:hash"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:engine"
import "stury:testkit"

@(private, rodata)
SAMPLE_BZ2_JSON := [?]u8{
	0x42, 0x5a, 0x68, 0x39, 0x31, 0x41, 0x59, 0x26, 0x53, 0x59, 0x8e, 0x71, 0x5a, 0x38, 0x00, 0x00,
	0x0a, 0x59, 0x80, 0x00, 0x10, 0x10, 0x04, 0x14, 0x10, 0x0e, 0x09, 0x80, 0x0a, 0x20, 0x00, 0x22,
	0x9e, 0x53, 0x43, 0x35, 0x36, 0xa1, 0x00, 0x00, 0x1a, 0x9f, 0x3e, 0xa9, 0x44, 0xe2, 0xc3, 0x60,
	0xd0, 0xb7, 0xf1, 0x77, 0x24, 0x53, 0x85, 0x09, 0x08, 0xe7, 0x15, 0xa3, 0x80,
}

@(private, rodata)
SAMPLE_XZ_JSON := [?]u8{
	0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x04, 0xe6, 0xd6, 0xb4, 0x46, 0x02, 0x00, 0x21, 0x01,
	0x16, 0x00, 0x00, 0x00, 0x74, 0x2f, 0xe5, 0xa3, 0x01, 0x00, 0x15, 0x7b, 0x22, 0x63, 0x6f, 0x64,
	0x65, 0x63, 0x22, 0x3a, 0x22, 0x6f, 0x6b, 0x22, 0x2c, 0x22, 0x6e, 0x22, 0x3a, 0x34, 0x32, 0x7d,
	0x0a, 0x00, 0x00, 0x00, 0x16, 0x67, 0xf4, 0xbb, 0x64, 0x73, 0x5e, 0x22, 0x00, 0x01, 0x2e, 0x16,
	0x56, 0x09, 0x55, 0xdf, 0x1f, 0xb6, 0xf3, 0x7d, 0x01, 0x00, 0x00, 0x00, 0x00, 0x04, 0x59, 0x5a,
}

@(private, rodata)
SAMPLE_ZLIB_JSON := [?]u8{
	0x78, 0x9c, 0xab, 0x56, 0x4a, 0xce, 0x4f, 0x49, 0x4d, 0x56, 0xb2, 0x52, 0xca, 0xcf, 0x56, 0xd2,
	0x51, 0xca, 0x53, 0xb2, 0x32, 0x31, 0xaa, 0xe5, 0x02, 0x00, 0x4d, 0x53, 0x06, 0x1b,
}

// Encodes `raw` as a valid RFC 1952 gzip member using stored deflate blocks (no external tools required).
@(private = "file")
make_gzip_bytes :: proc(raw: []u8, alloc := context.allocator) -> []u8 {
	out := make([dynamic]u8, 0, len(raw) + 32, alloc)
	// GZIP header: ID1, ID2, CM=8(deflate), FLG=0, MTIME=0, XFL=0, OS=255.
	append(&out, 0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff)
	// Deflate stored blocks (max 65535 bytes each).
	pos := 0
	for {
		rem := len(raw) - pos
		chunk := min(rem, 65535)
		is_last := pos + chunk == len(raw)
		append(&out, u8(1 if is_last else 0))
		len16 := u16(chunk)
		nlen16 := ~len16
		hdr: [4]u8
		endian.unchecked_put_u16le(hdr[0:2], len16)
		endian.unchecked_put_u16le(hdr[2:4], nlen16)
		append(&out, ..hdr[:])
		if chunk > 0 {
			append(&out, ..raw[pos:pos + chunk])
		}
		pos += chunk
		if is_last { break }
	}
	// GZIP trailer: CRC32 (LE) and ISIZE mod 2^32 (LE).
	trl: [8]u8
	endian.unchecked_put_u32le(trl[0:4], hash.crc32(raw))
	endian.unchecked_put_u32le(trl[4:8], u32(len(raw)))
	append(&out, ..trl[:])
	return out[:]
}

@(test)
cli_compression_and_encoding :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `--compress gz|zst|lz4` round-tripped through auto-detect & explicit `--decompress`.
	Codec_Case :: struct {
		name, payload, want: string,
	}
	for cc in ([3]Codec_Case{
		{"gz",  `{"codec":"gz","v":7}`,  "\"gz\"\n"},
		{"zst", `{"codec":"zst","v":7}`, "\"zst\"\n"},
		{"lz4", `{"codec":"lz4","v":7}`, "\"lz4\"\n"},
	}) {
		rc := invoke_str({"-c", "--compress", cc.name, "--compress-level", "3", "."}, cc.payload); defer run_out_destroy(&rc)
		testing.expectf(t, rc.code == 0, "--compress %s failed: %s", cc.name, rc.stderr)
		testing.expect(t, len(rc.stdout) > 4, "expected compressed bytes")

		rd_auto := invoke({"-c", ".v"}, transmute([]u8)rc.stdout); defer run_out_destroy(&rd_auto)
		testing.expectf(t, rd_auto.code == 0, "auto decompress %s failed: %s", cc.name, rd_auto.stderr)
		testing.expect_value(t, rd_auto.stdout, "7\n")

		rd_exp := invoke({"-c", "--decompress", cc.name, ".codec"}, transmute([]u8)rc.stdout); defer run_out_destroy(&rd_exp)
		testing.expectf(t, rd_exp.code == 0, "--decompress %s failed: %s", cc.name, rd_exp.stderr)
		testing.expect_value(t, rd_exp.stdout, cc.want)
	}

	// 2. `--decompress bz2|xz|zlib` + auto-detect.
	{
		bz := SAMPLE_BZ2_JSON
		rbz := invoke({"-c", "--decompress", "bz2", ".n"}, bz[:]); defer run_out_destroy(&rbz)
		testing.expectf(t, rbz.code == 0, "bz2 failed: %s", rbz.stderr)
		testing.expect_value(t, rbz.stdout, "42\n")

		xz := SAMPLE_XZ_JSON
		rxz := invoke({"-c", "--decompress", "xz", ".n"}, xz[:]); defer run_out_destroy(&rxz)
		testing.expectf(t, rxz.code == 0, "xz failed: %s", rxz.stderr)
		testing.expect_value(t, rxz.stdout, "42\n")

		zl := SAMPLE_ZLIB_JSON
		rzl := invoke({"-c", "--decompress", "zlib", ".n"}, zl[:]); defer run_out_destroy(&rzl)
		testing.expectf(t, rzl.code == 0, "zlib failed: %s", rzl.stderr)
		testing.expect_value(t, rzl.stdout, "42\n")
	}

	// 3. Plain text starting with zlib ("x "), bzip2 ("BZh9"), or lzip ("LZIP") prefixes must not trigger decompression.
	{
		f_toml := write_tmp_file(t, dir, "x.toml", transmute([]u8)string("x = 1\n")); defer delete(f_toml)
		f_csv := write_tmp_file(t, dir, "x.csv", transmute([]u8)string("x ,y\n1 ,2\n")); defer delete(f_csv)
		f_bz := write_tmp_file(t, dir, "b.toml", transmute([]u8)string("BZh9 = 1\n")); defer delete(f_bz)

		r1 := invoke({"-c", ".", f_toml}); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)
		testing.expect_value(t, r1.stdout, "{\"x\":1}\n")

		r2 := invoke({"-c", ".", f_csv}); defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)
		testing.expect_value(t, r2.stdout, "{\"x \":\"1 \",\"y\":\"2\"}\n")

		r3 := invoke({"-c", ".", f_bz}); defer run_out_destroy(&r3)
		testing.expect_value(t, r3.code, 0)
		testing.expect_value(t, r3.stdout, "{\"BZh9\":1}\n")

		r4 := invoke_str({"--from", "toml", "-c", "."}, "LZIP = 1\n"); defer run_out_destroy(&r4)
		testing.expect_value(t, r4.code, 0)
		testing.expect_value(t, r4.stdout, "{\"LZIP\":1}\n")
	}

	// 4. `--zstd-dict PATH` compress + decompress.
	{
		dict_f := write_tmp_file(t, dir, "sample.dict", transmute([]u8)string(`{"service":"billing","region":"us-east-1","status":"ok"}`)); defer delete(dict_f)
		rc := invoke_str({"-c", "--compress", "zst", "--zstd-dict", dict_f, "."}, `{"service":"billing","region":"us-east-1","status":"ok","id":9}`); defer run_out_destroy(&rc)
		testing.expectf(t, rc.code == 0, "--zstd-dict compress failed: %s", rc.stderr)

		rd := invoke({"-c", "--zstd-dict", dict_f, ".id"}, transmute([]u8)rc.stdout); defer run_out_destroy(&rd)
		testing.expectf(t, rd.code == 0, "--zstd-dict decompress failed: %s", rd.stderr)
		testing.expect_value(t, rd.stdout, "9\n")
	}

	// 5. `--compress auto` with `--in-place` on `.json.gz`.
	{
		rc := invoke_str({"-c", "--compress", "gz", "."}, `{"a":1}`); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		gz_f := write_tmp_file(t, dir, "edit.json.gz", transmute([]u8)rc.stdout); defer delete(gz_f)

		re := invoke({"edit", "-i", "--compress", "auto", ".a = 99", gz_f}); defer run_out_destroy(&re)
		testing.expectf(t, re.code == 0, "edit -i --compress auto failed: %s", re.stderr)

		raw_after, rerr := os.read_entire_file_from_path(gz_f, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(raw_after)
		testing.expect(t, len(raw_after) >= 2 && raw_after[0] == 0x1F && raw_after[1] == 0x8B, "expected gzip output on disk")

		rchk := invoke({"-c", ".a", gz_f}); defer run_out_destroy(&rchk)
		testing.expect_value(t, rchk.code, 0)
		testing.expect_value(t, rchk.stdout, "99\n")
	}

	// 6. TTY safety guard refuses compressed output to a terminal.
	{
		rtty := invoke({"--compress", "zst", "."}, transmute([]u8)string(`{"a":1}`), stdout_tty = true); defer run_out_destroy(&rtty)
		testing.expect_value(t, rtty.code, 2)
		testing.expect(t, strings.contains(rtty.stderr, "terminal"), rtty.stderr)
	}

	// 7. `--encoding` (utf-16le, windows-1252, latin1), BOM auto-detect, `--encoding-lossy`, and binary rejection.
	{
		u16_bom := []u8{0xFF, 0xFE, '{', 0, '"', 0, 'a', 0, '"', 0, ':', 0, '"', 0, 'h', 0, 'i', 0, '"', 0, '}', 0}
		r_bom := invoke({"-r", ".a"}, u16_bom); defer run_out_destroy(&r_bom)
		testing.expectf(t, r_bom.code == 0, "UTF-16LE BOM auto-detect failed: %s", r_bom.stderr)
		testing.expect_value(t, r_bom.stdout, "hi\n")

		r_u16 := invoke({"-r", "--encoding", "utf-16le", ".a"}, u16_bom[2:]); defer run_out_destroy(&r_u16)
		testing.expectf(t, r_u16.code == 0, "--encoding utf-16le failed: %s", r_u16.stderr)
		testing.expect_value(t, r_u16.stdout, "hi\n")

		w1252 := []u8{'{', '"', 'p', '"', ':', '"', 0x80, '9', '"', '}'}
		r_w := invoke({"-r", "--encoding", "windows-1252", ".p"}, w1252); defer run_out_destroy(&r_w)
		testing.expectf(t, r_w.code == 0, "--encoding windows-1252 failed: %s", r_w.stderr)
		testing.expect_value(t, r_w.stdout, "€9\n")

		lat1 := []u8{'{', '"', 's', '"', ':', '"', 'c', 'a', 'f', 0xE9, '"', '}'}
		r_l := invoke({"-r", "--encoding", "latin1", ".s"}, lat1); defer run_out_destroy(&r_l)
		testing.expectf(t, r_l.code == 0, "--encoding latin1 failed: %s", r_l.stderr)
		testing.expect_value(t, r_l.stdout, "café\n")

		bad_u8 := []u8{'{', '"', 's', '"', ':', '"', 'a', 0xFF, 'b', '"', '}'}
		r_lossy := invoke({"-r", "--encoding", "utf-8", "--encoding-lossy", ".s"}, bad_u8); defer run_out_destroy(&r_lossy)
		testing.expectf(t, r_lossy.code == 0, "--encoding-lossy failed: %s", r_lossy.stderr)
		testing.expect_value(t, r_lossy.stdout, "a\uFFFD" + "b\n")

		r_bin := invoke_str({"--from", "parquet", "--encoding", "latin1", "."}, ""); defer run_out_destroy(&r_bin)
		testing.expect_value(t, r_bin.code, 2)
	}

	// 8. Validation rules (EXIT_USAGE == 2) and typo suggestions for compression and encoding flags.
	{
		jf := write_tmp_file(t, dir, "v.json", transmute([]u8)string(`{"a":1}`)); defer delete(jf)
		for args in ([?][]string{
			{"fmt", "--check", "--compress", "gz", jf},
			{"fmt", "--diff", "--compress", "zst", jf},
			{"--compress", "auto", ".", jf},
			{"--encoding", "latin1", ".", "data.parquet"},
		}) {
			rv := invoke(args); defer run_out_destroy(&rv)
			testing.expectf(t, rv.code == 2, "expected EXIT_USAGE (2) for %v, got %d (stderr: %s)", args, rv.code, rv.stderr)
		}

		for pair in ([?][2]string{
			{"--compress", "gzz"},
			{"--decompress", "xzz"},
			{"--encoding", "latin"},
		}) {
			r_dym := invoke_str({pair[0], pair[1], "."}, `{}`); defer run_out_destroy(&r_dym)
			testing.expect_value(t, r_dym.code, 2)
			testing.expect(t, strings.contains(r_dym.stderr, "did you mean"), r_dym.stderr)
		}
	}
}

@(test)
cli_transparent_gzip_and_unsupported_codecs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	gz_json_bytes := make_gzip_bytes(transmute([]u8)string(`{"hello":"gzip","n":42}` + "\n")); defer delete(gz_json_bytes)
	gz_json := write_tmp_file(t, dir, "data.json.gz", gz_json_bytes); defer delete(gz_json)

	// File .json.gz and stdin gzip.
	rf := invoke({"-c", ".hello", gz_json}); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 0)
	testing.expect_value(t, rf.stdout, "\"gzip\"\n")

	rs := invoke({"-c", ".n"}, gz_json_bytes); defer run_out_destroy(&rs)
	testing.expect_value(t, rs.code, 0)
	testing.expect_value(t, rs.stdout, "42\n")

	// Multi-member .ndjson.gz + `check`.
	m1 := make_gzip_bytes(transmute([]u8)string("{\"a\":1}\n")); defer delete(m1)
	m2 := make_gzip_bytes(transmute([]u8)string("{\"a\":2}\n")); defer delete(m2)
	mm := make([dynamic]u8, 0, len(m1) + len(m2)); defer delete(mm)
	append(&mm, ..m1)
	append(&mm, ..m2)
	gz_nd := write_tmp_file(t, dir, "mm.ndjson.gz", mm[:]); defer delete(gz_nd)

	rmm := invoke({"-c", ".a", gz_nd}); defer run_out_destroy(&rmm)
	testing.expect_value(t, rmm.code, 0)
	testing.expect_value(t, rmm.stdout, "1\n2\n")

	rchk := invoke({"check", gz_nd}); defer run_out_destroy(&rchk)
	testing.expect_value(t, rchk.code, 0)

	// .csv.gz
	gz_csv_bytes := make_gzip_bytes(transmute([]u8)string("a,b\n1,2\n")); defer delete(gz_csv_bytes)
	gz_csv := write_tmp_file(t, dir, "t.csv.gz", gz_csv_bytes); defer delete(gz_csv)
	rcsv := invoke({"-c", ".b", gz_csv}); defer run_out_destroy(&rcsv)
	testing.expect_value(t, rcsv.code, 0)
	testing.expect_value(t, rcsv.stdout, "\"2\"\n")

	// Gzip into `--stream` and `-R`.
	gz_arr := make_gzip_bytes(transmute([]u8)string("[1,2]\n")); defer delete(gz_arr)
	rst := invoke({"-c", "--stream", "."}, gz_arr); defer run_out_destroy(&rst)
	testing.expect_value(t, rst.code, 0)
	testing.expect(t, strings.contains(rst.stdout, "[[0],1]"), rst.stdout)

	gz_raw := make_gzip_bytes(transmute([]u8)string("hi\nthere\n")); defer delete(gz_raw)
	rraw := invoke({"-R", "."}, gz_raw); defer run_out_destroy(&rraw)
	testing.expect_value(t, rraw.code, 0)
	testing.expect_value(t, rraw.stdout, "\"hi\"\n\"there\"\n")

	// `--in-place` refused on compressed files.
	rip := invoke({"edit", "-i", ".n = 1", gz_json}); defer run_out_destroy(&rip)
	testing.expect_value(t, rip.code, 2)
	testing.expect(t, strings.contains(rip.stderr, "compressed"), rip.stderr)

	// Gzip `--max-memory` enforcement.
	big_raw := make([]u8, 120 * 1024); defer delete(big_raw)
	big_raw[0], big_raw[1] = '[', '"'
	for i in 2 ..< len(big_raw) - 2 { big_raw[i] = 'a' }
	big_raw[len(big_raw) - 2], big_raw[len(big_raw) - 1] = '"', ']'
	big_gz := make_gzip_bytes(big_raw); defer delete(big_gz)
	big_f := write_tmp_file(t, dir, "big.json.gz", big_gz); defer delete(big_f)
	rmem := invoke({"--max-memory", "32768", ".", big_f}); defer run_out_destroy(&rmem)
	testing.expect_value(t, rmem.code, 5)
	testing.expect(t, strings.contains(rmem.stderr, "memory"), rmem.stderr)

	// Corrupt gzip exits 5 with clean error.
	bad_gz := write_tmp_file(t, dir, "bad.json.gz", []u8{0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 'b', 'a', 'd'}); defer delete(bad_gz)
	rbad := invoke({".", bad_gz}); defer run_out_destroy(&rbad)
	testing.expect_value(t, rbad.code, 5)
	testing.expect(t, len(rbad.stderr) > 0, "expected stderr on corrupt gzip")

	// Unsupported compression formats (lzip, lzma-alone) report "compressed input not supported",
	// while corrupt xz/bzip2/lz4 streams report "invalid <codec> input".
	Unsupported :: struct {
		name:  string,
		magic: []u8,
	}
	unsup := []Unsupported{
		{"f.json.lz",   {'L', 'Z', 'I', 'P', 0x01, 0x0c, 0x00, 0x00}},
		{"f.json.lzma", {0x5d, 0x00, 0x00, 0x80, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00}},
	}
	for u in unsup {
		uf := write_tmp_file(t, dir, u.name, u.magic); defer delete(uf)
		ru1 := invoke({".", uf}); defer run_out_destroy(&ru1)
		testing.expect_value(t, ru1.code, 5)
		testing.expect(t, strings.contains(ru1.stderr, "compressed input not supported"), ru1.stderr)

		ru2 := invoke({"."}, u.magic); defer run_out_destroy(&ru2)
		testing.expect_value(t, ru2.code, 5)
		testing.expect(t, strings.contains(ru2.stderr, "compressed input not supported"), ru2.stderr)
	}
	corrupt := []Unsupported{
		{"f.json.xz",  {0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x00}},
		{"f.json.bz2", {'B', 'Z', 'h', '9', '1', 'A', 'Y', '&', 'S', 'Y'}},
		{"f.json.lz4", {0x04, 0x22, 0x4d, 0x18, 0x00, 0x00, 0x00, 0x00}},
	}
	for u in corrupt {
		uf := write_tmp_file(t, dir, u.name, u.magic); defer delete(uf)
		ru1 := invoke({".", uf}); defer run_out_destroy(&ru1)
		testing.expect_value(t, ru1.code, 5)
		testing.expect(t, strings.contains(ru1.stderr, "invalid"), ru1.stderr)

		ru2 := invoke({"."}, u.magic); defer run_out_destroy(&ru2)
		testing.expect_value(t, ru2.code, 5)
		testing.expect(t, strings.contains(ru2.stderr, "invalid"), ru2.stderr)
	}

	// Raw CBOR without compression suffix is NOT falsely rejected as compressed.
	// CBOR map {"a": 1} = a1 61 61 01
	rcbor := invoke({"--from", "cbor", "-c", ".a"}, []u8{0xa1, 0x61, 'a', 0x01}); defer run_out_destroy(&rcbor)
	testing.expect_value(t, rcbor.code, 0)
	testing.expect_value(t, rcbor.stdout, "1\n")
}

@(test)
cli_compress_flush_inplace_and_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `stury diff --compress zst` flushes valid Zstd frame when inputs differ (exit code 1).
	f1 := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"a":1}`)); defer delete(f1)
	f2 := write_tmp_file(t, dir, "b.json", transmute([]u8)string(`{"a":2}`)); defer delete(f2)
	rd := invoke({"diff", "--compress", "zst", f1, f2}); defer run_out_destroy(&rd)
	testing.expect_value(t, rd.code, 1)
	testing.expect(t, len(rd.stdout) > 0, "expected compressed diff output on exit 1")
	dec, det, owned, derr := engine.maybe_decompress(transmute([]u8)rd.stdout)
	testing.expect_value(t, derr, engine.Decompress_Error.None)
	testing.expect_value(t, det, engine.Compression_Kind.Zstd)
	testing.expect(t, owned)
	defer delete(dec)
	testing.expect(t, len(dec) > 0, "expected non-empty decompressed diff")

	// 2. `stury -e --compress zst 'empty'` emits a valid empty Zstd frame on EXIT_NO_OUTPUT (4).
	re := invoke_str({"-e", "--compress", "zst", "empty"}, `{}`); defer run_out_destroy(&re)
	testing.expect_value(t, re.code, 4)
	testing.expect(t, len(re.stdout) > 0, "expected closing Zstd frame on EXIT_NO_OUTPUT")
	dec2, det2, owned2, derr2 := engine.maybe_decompress(transmute([]u8)re.stdout)
	testing.expect_value(t, derr2, engine.Decompress_Error.None)
	testing.expect_value(t, det2, engine.Compression_Kind.Zstd)
	testing.expect(t, owned2)
	defer delete(dec2)
	testing.expect_value(t, len(dec2), 0)

	// 3. `fmt -i --compress auto` on a `.json.gz` file actually containing bzip2 bytes refuses overwrite.
	bz := SAMPLE_BZ2_JSON
	mis_f := write_tmp_file(t, dir, "mis.json.gz", bz[:]); defer delete(mis_f)
	rmis := invoke({"fmt", "-i", "--compress", "auto", mis_f}); defer run_out_destroy(&rmis)
	testing.expect(t, rmis.code != 0, "expected --in-place --compress auto to refuse bzip2 inside .json.gz")
	after_mis, rerr := os.read_entire_file_from_path(mis_f, context.allocator)
	testing.expect_value(t, rerr, nil)
	defer delete(after_mis)
	testing.expect(t, len(after_mis) == len(bz) && after_mis[0] == 'B' && after_mis[1] == 'Z', "mis.json.gz must remain untouched")

	// 4. `fmt -i` on a gzip-compressed `.parquet` without `.gz` suffix refuses silent uncompressed overwrite.
	rpq := invoke_str({"fmt", "--to", "parquet"}, `[{"a":1}]`); defer run_out_destroy(&rpq)
	testing.expect_value(t, rpq.code, 0)
	gz_pq, gerr := engine.compress_bytes(.Gzip, transmute([]u8)rpq.stdout)
	testing.expect_value(t, gerr, engine.Compress_Error.None)
	defer delete(gz_pq)
	pq_f := write_tmp_file(t, dir, "comp.parquet", gz_pq); defer delete(pq_f)
	rpq_ip := invoke({"fmt", "-i", pq_f}); defer run_out_destroy(&rpq_ip)
	testing.expect(t, rpq_ip.code != 0, "expected --in-place to refuse compressed .parquet without --compress")

	// 5. `--expansion-limit` enforced on decompression.
	xs := strings.repeat("x", 2048, context.allocator); defer delete(xs)
	bj := strings.concatenate({`{"s":"`, xs, `"}`}, context.allocator); defer delete(bj)
	gz_bj, gerr2 := engine.compress_bytes(.Gzip, transmute([]u8)bj)
	testing.expect_value(t, gerr2, engine.Compress_Error.None)
	defer delete(gz_bj)
	rexp := invoke({"--expansion-limit", "256", "."}, gz_bj); defer run_out_destroy(&rexp)
	testing.expect(t, rexp.code != 0, "expected --expansion-limit to reject over-limit gzip output")

	// 6. Truncated UTF-16LE BOM reports "utf-16le" (never "auto") in error message.
	bad_u16 := [?]u8{0xFF, 0xFE, '{', 0, 0x41} // odd trailing byte
	rbu := invoke({"."}, bad_u16[:]); defer run_out_destroy(&rbu)
	testing.expect(t, rbu.code != 0)
	testing.expect(t, strings.contains(rbu.stderr, "utf-16le"), rbu.stderr)
	testing.expect(t, !strings.contains(rbu.stderr, "invalid auto") && !strings.contains(rbu.stderr, "truncated auto"), rbu.stderr)

	// 7. Explicit `--decompress gz` on 0-byte input fails cleanly.
	r0 := invoke({"--decompress", "gz", "."}, []u8{}); defer run_out_destroy(&r0)
	testing.expect(t, r0.code != 0, "expected explicit --decompress gz on 0 bytes to fail")
}

@(test)
cli_uncompressed_transcode_limit :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Uncompressed transcoding has no 256 MiB default cap when neither limit is set.
	testing.expect_value(t, cli.effective_transcode_limit(0, nil), u64(0))
	empty_opts := cli.Options{}
	testing.expect_value(t, cli.effective_transcode_limit(0, &empty_opts), u64(0))

	// Explicit limits pick the smallest positive bound across `max_memory`, `budget.memory`, and `budget.expansion`.
	testing.expect_value(t, cli.effective_transcode_limit(1024, nil), u64(1024))
	mem_opts := cli.Options{}
	mem_opts.budget.memory = 4096
	testing.expect_value(t, cli.effective_transcode_limit(0, &mem_opts), u64(4096))

	exp_opts := cli.Options{}
	exp_opts.budget.expansion = 2048
	testing.expect_value(t, cli.effective_transcode_limit(0, &exp_opts), u64(2048))

	both_opts := cli.Options{}
	both_opts.budget.memory = 4096
	both_opts.budget.expansion = 2048
	testing.expect_value(t, cli.effective_transcode_limit(8192, &both_opts), u64(2048))
	testing.expect_value(t, cli.effective_transcode_limit(512, &both_opts), u64(512))

	both_opts.budget.memory = 1024
	testing.expect_value(t, cli.effective_transcode_limit(8192, &both_opts), u64(1024))
}
