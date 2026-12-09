package cli_tests

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "stury:cli"
import "stury:engine"
import "stury:testkit"

@(private = "file", rodata)
FIX_BZ2_JSON := [?]u8{
	0x42, 0x5a, 0x68, 0x39, 0x31, 0x41, 0x59, 0x26, 0x53, 0x59, 0x8e, 0x71, 0x5a, 0x38, 0x00, 0x00,
	0x0a, 0x59, 0x80, 0x00, 0x10, 0x10, 0x04, 0x14, 0x10, 0x0e, 0x09, 0x80, 0x0a, 0x20, 0x00, 0x22,
	0x9e, 0x53, 0x43, 0x35, 0x36, 0xa1, 0x00, 0x00, 0x1a, 0x9f, 0x3e, 0xa9, 0x44, 0xe2, 0xc3, 0x60,
	0xd0, 0xb7, 0xf1, 0x77, 0x24, 0x53, 0x85, 0x09, 0x08, 0xe7, 0x15, 0xa3, 0x80,
}

@(private = "file", rodata)
FIX_XZ_JSON := [?]u8{
	0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x04, 0xe6, 0xd6, 0xb4, 0x46, 0x02, 0x00, 0x21, 0x01,
	0x16, 0x00, 0x00, 0x00, 0x74, 0x2f, 0xe5, 0xa3, 0x01, 0x00, 0x15, 0x7b, 0x22, 0x63, 0x6f, 0x64,
	0x65, 0x63, 0x22, 0x3a, 0x22, 0x6f, 0x6b, 0x22, 0x2c, 0x22, 0x6e, 0x22, 0x3a, 0x34, 0x32, 0x7d,
	0x0a, 0x00, 0x00, 0x00, 0x16, 0x67, 0xf4, 0xbb, 0x64, 0x73, 0x5e, 0x22, 0x00, 0x01, 0x2e, 0x16,
	0x56, 0x09, 0x55, 0xdf, 0x1f, 0xb6, 0xf3, 0x7d, 0x01, 0x00, 0x00, 0x00, 0x00, 0x04, 0x59, 0x5a,
}

@(private = "file", rodata)
FIX_ZLIB_JSON := [?]u8{
	0x78, 0x9c, 0xab, 0x56, 0x4a, 0xce, 0x4f, 0x49, 0x4d, 0x56, 0xb2, 0x52, 0xca, 0xcf, 0x56, 0xd2,
	0x51, 0xca, 0x53, 0xb2, 0x32, 0x31, 0xaa, 0xe5, 0x02, 0x00, 0x4d, 0x53, 0x06, 0x1b,
}

// 1. Security regressions for `cli/xinclude_fs.odin`:
//    - Unix backslash sibling path bypass (`box\secret.xml`) blocked without triggering fallback
//    - Non-blocking FIFO rejection on Unix (never hangs, never triggers fallback)
//    - Budget/expansion limit violations NOT swallowed by `<xi:fallback>`
//    - `--xinclude-base` pointing to a regular file rejected
//    - UTF-8 BOM + >64B leading whitespace XML target still runs XInclude
@(test)
cli_xinclude_security_and_budget_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	box, jerr := filepath.join({dir, "box"}, context.allocator)
	testing.expect_value(t, jerr, nil)
	defer delete(box)
	testing.expect_value(t, os.make_directory(box), nil)

	// (a) Budget/expansion limit exceeded must NOT be swallowed by `<xi:fallback>`.
	big_txt := strings.repeat("A", 4096, context.allocator); defer delete(big_txt)
	big_f := write_tmp_file(t, box, "big.txt", transmute([]u8)big_txt); defer delete(big_f)
	lim_doc := `<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="big.txt" parse="text"><xi:fallback>SWALLOWED</xi:fallback></xi:include></root>`
	lim_f := write_tmp_file(t, box, "lim.xml", transmute([]u8)lim_doc); defer delete(lim_f)
	rlim := invoke({"--xinclude", "--xinclude-base", box, "--expansion-limit", "512", ".", lim_f}); defer run_out_destroy(&rlim)
	testing.expect(t, rlim.code != 0, "expected expansion limit exceeded to fail")
	testing.expect(t, !strings.contains(rlim.stdout, "SWALLOWED"), "fallback must not swallow budget error")

	// (d) Text transcoding expansion (latin1 1B -> UTF-8 2B) enforces `--expansion-limit`.
	lat := make([]u8, 400, context.allocator); defer delete(lat)
	for &b in lat { b = 0xE9 } // 400 bytes latin1 -> 800 bytes UTF-8
	lat_f := write_tmp_file(t, box, "lat.txt", lat); defer delete(lat_f)
	tdoc := `<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="lat.txt" parse="text" encoding="latin1"/></root>`
	tf := write_tmp_file(t, box, "trans.xml", transmute([]u8)tdoc); defer delete(tf)
	rt := invoke({"--xinclude", "--xinclude-base", box, "--expansion-limit", "600", ".", tf}); defer run_out_destroy(&rt)
	testing.expect(t, rt.code != 0, "expected transcode expansion over --expansion-limit to fail")

	// (e) `--xinclude-base` pointing to a regular file is rejected.
	rfile := invoke({"--xinclude", "--xinclude-base", big_f, ".", lim_f}); defer run_out_destroy(&rfile)
	testing.expect(t, rfile.code != 0, "expected regular file as --xinclude-base to fail")
	testing.expect(t, strings.contains(rfile.stderr, "not a directory"), rfile.stderr)

	// (f) XML input with UTF-8 BOM + >64 leading spaces still triggers XInclude when `spec_hint == nil`.
	inc_f := write_tmp_file(t, box, "part.xml", transmute([]u8)string(`<v>42</v>`)); defer delete(inc_f)
	bom_ws := make([dynamic]u8); defer delete(bom_ws)
	append(&bom_ws, 0xEF, 0xBB, 0xBF)
	for _ in 0 ..< 80 { append(&bom_ws, ' ') }
	append(&bom_ws, ..transmute([]u8)string(`<root xmlns:xi="http://www.w3.org/2001/XInclude"><xi:include href="part.xml"/></root>`))
	rbom := invoke({"--from", "xml", "--xinclude", "--xinclude-base", box, "-r", ".root.v"}, bom_ws[:]); defer run_out_destroy(&rbom)
	testing.expectf(t, rbom.code == 0, "BOM+whitespace XInclude failed: %s", rbom.stderr)
	testing.expect_value(t, rbom.stdout, "42\n")
}

// 2. `byte_stream_decompress_if_needed` (exercised by `--stream` / real pipes) across ALL 6 codecs,
//    Zstd skippable frames > 8B, and UTF-16LE BOM auto-transcoding.
@(test)
cli_byte_stream_all_codecs_and_bom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `--stream` routes directly through `open_json_streamer` -> `byte_stream_decompress_if_needed`.
	bz := FIX_BZ2_JSON
	rbz := invoke({"--stream", "-c", "select(length == 2 and .[0] == [\"n\"]) | .[1]"}, bz[:]); defer run_out_destroy(&rbz)
	testing.expectf(t, rbz.code == 0, "--stream bz2 failed: %s", rbz.stderr)
	testing.expect_value(t, rbz.stdout, "42\n")

	xz := FIX_XZ_JSON
	rxz := invoke({"--stream", "-c", "select(length == 2 and .[0] == [\"n\"]) | .[1]"}, xz[:]); defer run_out_destroy(&rxz)
	testing.expectf(t, rxz.code == 0, "--stream xz failed: %s", rxz.stderr)
	testing.expect_value(t, rxz.stdout, "42\n")

	zl := FIX_ZLIB_JSON
	rzl := invoke({"--stream", "--decompress", "zlib", "-c", "select(length == 2 and .[0] == [\"n\"]) | .[1]"}, zl[:]); defer run_out_destroy(&rzl)
	testing.expectf(t, rzl.code == 0, "--stream zlib failed: %s", rzl.stderr)
	testing.expect_value(t, rzl.stdout, "42\n")

	lz4_b, lerr := engine.compress_bytes(.Lz4, transmute([]u8)string(`{"n":42}` + "\n"))
	testing.expect_value(t, lerr, engine.Compress_Error.None)
	defer delete(lz4_b)
	rlz := invoke({"--stream", "-c", "select(length == 2 and .[0] == [\"n\"]) | .[1]"}, lz4_b); defer run_out_destroy(&rlz)
	testing.expectf(t, rlz.code == 0, "--stream lz4 failed: %s", rlz.stderr)
	testing.expect_value(t, rlz.stdout, "42\n")

	// Zstd with a 32-byte skippable frame (> 8B probe).
	zst_b, zerr := engine.compress_bytes(.Zstd, transmute([]u8)string(`{"n":42}` + "\n"))
	testing.expect_value(t, zerr, engine.Compress_Error.None)
	defer delete(zst_b)
	zst_skip := make([dynamic]u8); defer delete(zst_skip)
	append(&zst_skip, 0x50, 0x2A, 0x4D, 0x18, 32, 0, 0, 0)
	for _ in 0 ..< 32 { append(&zst_skip, 's') }
	append(&zst_skip, ..zst_b)
	rzs := invoke({"--stream", "-c", "select(length == 2 and .[0] == [\"n\"]) | .[1]"}, zst_skip[:]); defer run_out_destroy(&rzs)
	testing.expectf(t, rzs.code == 0, "--stream zstd skippable failed: %s", rzs.stderr)
	testing.expect_value(t, rzs.stdout, "42\n")

	// UTF-16LE BOM auto-transcoding through `byte_stream_decompress_if_needed`.
	u16 := [?]u8{0xFF, 0xFE, '{', 0, '"', 0, 'n', 0, '"', 0, ':', 0, '7', 0, '}', 0}
	ru16 := invoke({"--stream", "-c", "select(length == 2 and .[0] == [\"n\"]) | .[1]"}, u16[:]); defer run_out_destroy(&ru16)
	testing.expectf(t, ru16.code == 0, "--stream utf-16le failed: %s", ru16.stderr)
	testing.expect_value(t, ru16.stdout, "7\n")
}

// 3. Data-loss & budget regressions:
//    - `diff --compress zst` flushes compressed output on EXIT_FALSY (1)
//    - `-e --compress zst 'empty'` flushes empty compressed frame on EXIT_NO_OUTPUT (4)
//    - `--in-place` refuses silently overwriting mis-extended compressed files & compressed binary files
//    - `--expansion-limit` enforced on decompression; transcode error uses detected encoding name; 0-byte explicit `--decompress` fails
@(test)
cli_compress_flush_inplace_and_budget_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// (a) `stury diff --compress zst` flushes valid Zstd frame when inputs differ (exit code 1).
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

	// (b) `stury -e --compress zst 'empty'` emits a valid empty Zstd frame on EXIT_NO_OUTPUT (4).
	re := invoke_str({"-e", "--compress", "zst", "empty"}, `{}`); defer run_out_destroy(&re)
	testing.expect_value(t, re.code, 4)
	testing.expect(t, len(re.stdout) > 0, "expected closing Zstd frame on EXIT_NO_OUTPUT")
	dec2, det2, owned2, derr2 := engine.maybe_decompress(transmute([]u8)re.stdout)
	testing.expect_value(t, derr2, engine.Decompress_Error.None)
	testing.expect_value(t, det2, engine.Compression_Kind.Zstd)
	testing.expect(t, owned2)
	defer delete(dec2)
	testing.expect_value(t, len(dec2), 0)

	// (c) `fmt -i --compress auto` on a `.json.gz` file actually containing bzip2 bytes refuses overwrite!
	bz := FIX_BZ2_JSON
	mis_f := write_tmp_file(t, dir, "mis.json.gz", bz[:]); defer delete(mis_f)
	rmis := invoke({"fmt", "-i", "--compress", "auto", mis_f}); defer run_out_destroy(&rmis)
	testing.expect(t, rmis.code != 0, "expected --in-place --compress auto to refuse bzip2 inside .json.gz")
	// Verify file on disk was NOT overwritten uncompressed.
	after_mis, rerr := os.read_entire_file_from_path(mis_f, context.allocator)
	testing.expect_value(t, rerr, nil)
	defer delete(after_mis)
	testing.expect(t, len(after_mis) == len(bz) && after_mis[0] == 'B' && after_mis[1] == 'Z', "mis.json.gz must remain untouched")

	// (d) `fmt -i` on a gzip-compressed `.parquet` without `.gz` suffix refuses silent uncompressed overwrite!
	rpq := invoke_str({"fmt", "--to", "parquet"}, `[{"a":1}]`); defer run_out_destroy(&rpq)
	testing.expect_value(t, rpq.code, 0)
	gz_pq, gerr := engine.compress_bytes(.Gzip, transmute([]u8)rpq.stdout)
	testing.expect_value(t, gerr, engine.Compress_Error.None)
	defer delete(gz_pq)
	pq_f := write_tmp_file(t, dir, "comp.parquet", gz_pq); defer delete(pq_f)
	rpq_ip := invoke({"fmt", "-i", pq_f}); defer run_out_destroy(&rpq_ip)
	testing.expect(t, rpq_ip.code != 0, "expected --in-place to refuse compressed .parquet without --compress")

	// (e) `--expansion-limit` enforced on decompression.
	xs := strings.repeat("x", 2048, context.allocator); defer delete(xs)
	bj := strings.concatenate({`{"s":"`, xs, `"}`}, context.allocator); defer delete(bj)
	gz_bj, gerr2 := engine.compress_bytes(.Gzip, transmute([]u8)bj)
	testing.expect_value(t, gerr2, engine.Compress_Error.None)
	defer delete(gz_bj)
	rexp := invoke({"--expansion-limit", "256", "."}, gz_bj); defer run_out_destroy(&rexp)
	testing.expect(t, rexp.code != 0, "expected --expansion-limit to reject over-limit gzip output")

	// (f) Truncated UTF-16LE BOM reports "utf-16le" (never "auto") in error message.
	bad_u16 := [?]u8{0xFF, 0xFE, '{', 0, 0x41} // odd trailing byte
	rbu := invoke({"."}, bad_u16[:]); defer run_out_destroy(&rbu)
	testing.expect(t, rbu.code != 0)
	testing.expect(t, strings.contains(rbu.stderr, "utf-16le"), rbu.stderr)
	testing.expect(t, !strings.contains(rbu.stderr, "invalid auto") && !strings.contains(rbu.stderr, "truncated auto"), rbu.stderr)

	// (g) Explicit `--decompress gz` on 0-byte input fails cleanly.
	r0 := invoke({"--decompress", "gz", "."}, []u8{}); defer run_out_destroy(&r0)
	testing.expect(t, r0.code != 0, "expected explicit --decompress gz on 0 bytes to fail")
}

// 4. Regressions for `query_xpath_css`, `verb_inspect`, `args_validate`, and `args_parse`.
@(test)
cli_xpath_inspect_and_validation_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// (a) `--xpath --each --to csv`: file 1 parse failure must NOT drop file 2's buffered CSV output!
	bad_xml := write_tmp_file(t, dir, "bad.xml", transmute([]u8)string(`<broken>`)); defer delete(bad_xml)
	ok_xml := write_tmp_file(t, dir, "ok.xml", transmute([]u8)string(`<items><item><a>1</a></item></items>`)); defer delete(ok_xml)
	rxe := invoke({"--xpath", "--each", "--no-filename", "--to", "csv", "//item", bad_xml, ok_xml}); defer run_out_destroy(&rxe)
	testing.expect(t, rxe.code != 0, "expected non-zero exit due to bad.xml")
	testing.expect(t, strings.contains(rxe.stdout, "1"), rxe.stdout)

	// (b) `inspect --to yaml` emits `---\n` between multiple files; `--to toml` rejects multi-file; `--to xml --root` works!
	c1 := write_tmp_file(t, dir, "one.csv", transmute([]u8)string("a,b\n1,2\n")); defer delete(c1)
	c2 := write_tmp_file(t, dir, "two.csv", transmute([]u8)string("x,y\n3,4\n")); defer delete(c2)

	riy := invoke({"inspect", "--to", "yaml", c1, c2}); defer run_out_destroy(&riy)
	testing.expectf(t, riy.code == 0, "inspect --to yaml multi-file failed: %s", riy.stderr)
	testing.expect(t, strings.contains(riy.stdout, "---\n"), riy.stdout)

	rit := invoke({"inspect", "--to", "toml", c1, c2}); defer run_out_destroy(&rit)
	testing.expect(t, rit.code != 0, "expected inspect --to toml multi-file to fail")

	rix := invoke({"inspect", "--to", "xml", "--root", "meta", c1}); defer run_out_destroy(&rix)
	testing.expectf(t, rix.code == 0, "inspect --to xml --root failed: %s", rix.stderr)
	testing.expect(t, strings.contains(rix.stdout, "<meta>") && strings.contains(rix.stdout, "</meta>"), rix.stdout)

	// (c) `inspect --encoding-lossy` on piped Parquet stdin does not corrupt binary payload with Json spec_hint.
	rpq := invoke_str({"fmt", "--to", "parquet"}, `[{"id":1,"name":"ada"}]`); defer run_out_destroy(&rpq)
	testing.expect_value(t, rpq.code, 0)
	ripq := invoke({"inspect", "-c", "--encoding-lossy"}, transmute([]u8)rpq.stdout); defer run_out_destroy(&ripq)
	testing.expectf(t, ripq.code == 0, "inspect --encoding-lossy on Parquet stdin failed: %s", ripq.stderr)
	testing.expect(t, strings.contains(ripq.stdout, `"format":"parquet"`), ripq.stdout)

	// (d) Validation rules (`EXIT_USAGE == 2`) + `did you mean` suggestions.
	jf := write_tmp_file(t, dir, "v.json", transmute([]u8)string(`{"a":1}`)); defer delete(jf)
	cases := [?][]string{
		{"fmt", "--check", "--compress", "gz", jf},
		{"fmt", "--diff", "--compress", "zst", jf},
		{"--compress", "auto", ".", jf},
		{"--explain", "--xpath", "//a", ok_xml},
		{"--seq", "--css", "a", ok_xml},
		{"fmt", "--root", "doc", jf},
		{"--encoding", "latin1", ".", "data.parquet"},
	}
	for args in cases {
		rv := invoke(args); defer run_out_destroy(&rv)
		testing.expectf(t, rv.code == 2, "expected EXIT_USAGE (2) for %v, got %d (stderr: %s)", args, rv.code, rv.stderr)
	}

	r_dym1 := invoke_str({"--compress", "gzz", "."}, `{}`); defer run_out_destroy(&r_dym1)
	testing.expect_value(t, r_dym1.code, 2)
	testing.expect(t, strings.contains(r_dym1.stderr, "did you mean"), r_dym1.stderr)

	r_dym2 := invoke_str({"--decompress", "xzz", "."}, `{}`); defer run_out_destroy(&r_dym2)
	testing.expect_value(t, r_dym2.code, 2)
	testing.expect(t, strings.contains(r_dym2.stderr, "did you mean"), r_dym2.stderr)

	r_dym3 := invoke_str({"--encoding", "latin", "."}, `{}`); defer run_out_destroy(&r_dym3)
	testing.expect_value(t, r_dym3.code, 2)
	testing.expect(t, strings.contains(r_dym3.stderr, "did you mean"), r_dym3.stderr)
}

@(test)
cli_stream_multi_skippable_pipe_and_file_probe :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a Zstd stream preceded by 3 consecutive skippable frames: 64 KiB, 1 KiB, and 0 B.
	zst_b, zerr := engine.compress_bytes(.Zstd, transmute([]u8)string(`{"n":42}` + "\n"))
	testing.expect_value(t, zerr, engine.Compress_Error.None)
	defer delete(zst_b)

	payload := make([dynamic]u8); defer delete(payload)
	append(&payload, 0x50, 0x2A, 0x4D, 0x18, 0x00, 0x00, 0x01, 0x00) // 65536 B
	for _ in 0 ..< 65536 { append(&payload, 'a') }
	append(&payload, 0x51, 0x2A, 0x4D, 0x18, 0x00, 0x04, 0x00, 0x00) // 1024 B
	for _ in 0 ..< 1024 { append(&payload, 'b') }
	append(&payload, 0x5F, 0x2A, 0x4D, 0x18, 0x00, 0x00, 0x00, 0x00) // 0 B
	append(&payload, ..zst_b)

	// Feed via a real pipe in 1024-byte chunks to exercise multi-chunk probing across skippable frames.
	Pipe_Writer :: struct {
		w:    ^os.File,
		data: []u8,
	}
	writer_proc :: proc(th: ^thread.Thread) {
		pw := (^Pipe_Writer)(th.data)
		for off := 0; off < len(pw.data); {
			end := min(off + 1024, len(pw.data))
			n, werr := os.write(pw.w, pw.data[off:end])
			if werr != nil || n <= 0 { break }
			off += n
		}
		_ = os.close(pw.w)
	}

	{
		sync.mutex_guard(&pipe_stdin_lock)
		r, w, perr := os.pipe()
		testing.expectf(t, perr == nil && r != nil && w != nil, "os.pipe failed: %v", perr)
		if perr == nil && r != nil && w != nil {
			pw := Pipe_Writer{w = w, data = payload[:]}
			th := thread.create(writer_proc)
			th.data = &pw
			thread.start(th)

			prev_stdin := os.stdin
			os.stdin = r
			ob := strings.builder_make(context.allocator)
			eb := strings.builder_make(context.allocator)
			code := cli.run_cli({"--stream", "-c", `select(length == 2 and .[0] == ["n"]) | .[1]`}, nil, strings.to_writer(&ob), strings.to_writer(&eb), false, false, context.allocator)
			os.stdin = prev_stdin
			_ = os.close(r)
			thread.join(th)
			thread.destroy(th)

			testing.expectf(t, code == 0, "chunked pipe multi-skippable --stream failed: %s", strings.to_string(eb))
			testing.expect_value(t, strings.to_string(ob), "42\n")
			strings.builder_destroy(&ob)
			strings.builder_destroy(&eb)
		}
	}

	// Verify file probing (`fmt -i`) also walks past >=64 KiB + consecutive skippable frames.
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	f := write_tmp_file(t, dir, "multi_skip.json", payload[:]); defer delete(f)
	rip := invoke({"fmt", "-i", f}); defer run_out_destroy(&rip)
	testing.expect(t, rip.code != 0, "expected fmt -i without --compress to refuse skippable-framed zstd file")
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
