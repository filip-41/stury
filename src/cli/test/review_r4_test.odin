package cli_tests

import "core:encoding/endian"
import "core:hash"
import "core:io"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:testkit"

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

// M2: CLI CSV/TSV `edit` splices via `dsv/edit.odin`, preserving BOM, header quotes, CRLF, and comments.
@(test)
r4_m2_csv_tsv_surgical_edit :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	orig_csv := "\xef\xbb\xbf\"name\",\"note\"\r\nann,x\r\n"
	ecsv := write_tmp_file(t, dir, "e.csv", transmute([]u8)orig_csv); defer delete(ecsv)

	// Identity edit `--check` MUST exit 0 (no-op).
	rc := invoke({"edit", "--check", "--from", "csv", ".", ecsv}); defer run_out_destroy(&rc)
	testing.expect_value(t, rc.code, 0)
	testing.expect_value(t, rc.stderr, "")

	// Identity edit output is byte-for-byte identical.
	ri := invoke({"edit", "--from", "csv", ".", ecsv}); defer run_out_destroy(&ri)
	testing.expect_value(t, ri.code, 0)
	testing.expect_value(t, ri.stdout, orig_csv)

	// Editing one cell preserves BOM, comment lines, header quotes, CRLF, and untouched row quoting.
	orig_c := "\xef\xbb\xbf# lead comment\r\n\"name\",\"note\"\r\nann,x\r\nbob,\"hello\"\r\n"
	ccsv := write_tmp_file(t, dir, "c.csv", transmute([]u8)orig_c); defer delete(ccsv)
	re := invoke({"edit", "--from", "csv", "--comment", "#", `if .name == "ann" then .note = "y" else . end`, ccsv}); defer run_out_destroy(&re)
	testing.expect_value(t, re.code, 0)
	testing.expect_value(t, re.stdout, "\xef\xbb\xbf# lead comment\r\n\"name\",\"note\"\r\nann,y\r\nbob,\"hello\"\r\n")

	// TSV identity edit preserves BOM and CRLF.
	orig_tsv := "\xef\xbb\xbfa\tb\r\n1\t2\r\n"
	etsv := write_tmp_file(t, dir, "e.tsv", transmute([]u8)orig_tsv); defer delete(etsv)
	rt := invoke({"edit", "--check", "--from", "tsv", ".", etsv}); defer run_out_destroy(&rt)
	testing.expect_value(t, rt.code, 0)

	// `--no-header` and custom `--delimiter` identity edits preserve bytes.
	rnh := invoke_str({"edit", "--from", "csv", "--no-header", "."}, "1,2\r\n3,4\r\n"); defer run_out_destroy(&rnh)
	testing.expect_value(t, rnh.code, 0)
	testing.expect_value(t, rnh.stdout, "1,2\r\n3,4\r\n")

	rdel := invoke_str({"edit", "--from", "csv", "--delimiter", ";", "."}, "a;b\r\n1;2\r\n"); defer run_out_destroy(&rdel)
	testing.expect_value(t, rdel.code, 0)
	testing.expect_value(t, rdel.stdout, "a;b\r\n1;2\r\n")

	// Row deletion and slurp sort_by work cleanly without aliasing overlay handles.
	rsel := invoke_str({"edit", "--from", "csv", `select(.a != "1")`}, "a,b\n1,9\n2,5\n"); defer run_out_destroy(&rsel)
	testing.expect_value(t, rsel.code, 0)
	testing.expect_value(t, rsel.stdout, "a,b\n2,5\n")

	rsort := invoke_str({"edit", "--from", "csv", "-s", "sort_by(.b)"}, "a,b\n1,9\n2,5\n"); defer run_out_destroy(&rsort)
	testing.expect_value(t, rsort.code, 0)
	testing.expect_value(t, rsort.stdout, "a,b\n2,5\n1,9\n")
}

// M3: `--dups first` is honored across stdin, file, projections, multi-file, NDJSON, YAML, CSV, and threads.
@(test)
r4_m3_dups_first_all_routes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	djson := write_tmp_file(t, dir, "d.json", transmute([]u8)string(`{"a":1,"a":2}`)); defer delete(djson)
	djson2 := write_tmp_file(t, dir, "d2.json", transmute([]u8)string(`{"b":10,"b":20}`)); defer delete(djson2)
	dnest := write_tmp_file(t, dir, "nest.json", transmute([]u8)string(`{"x":{"k":1,"k":2}}`)); defer delete(dnest)
	dnd := write_tmp_file(t, dir, "d.ndjson", transmute([]u8)string("{\"a\":1,\"a\":2}\n{\"a\":3,\"a\":4}\n")); defer delete(dnd)
	dyaml := write_tmp_file(t, dir, "d.yaml", transmute([]u8)string("a: 1\na: 2\n")); defer delete(dyaml)

	// Stdin, file, --threads 1, --threads 4.
	r1 := invoke_str({"-c", "--dups", "first", "."}, `{"a":1,"a":2}`); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r1.stdout, "{\"a\":1}\n")

	for args in ([][]string{
		{"-c", "--dups", "first", ".", djson},
		{"-c", "--threads", "1", "--dups", "first", ".", djson},
		{"-c", "--threads", "4", "--dups", "first", ".", djson},
	}) {
		rf := invoke(args); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 0)
		testing.expect_value(t, rf.stdout, "{\"a\":1}\n")
	}

	// Field projection and nested object projection.
	rp := invoke({"-c", "--dups", "first", ".a", djson}); defer run_out_destroy(&rp)
	testing.expect_value(t, rp.code, 0)
	testing.expect_value(t, rp.stdout, "1\n")

	rn := invoke({"-c", "--dups", "first", ".x", dnest}); defer run_out_destroy(&rn)
	testing.expect_value(t, rn.code, 0)
	testing.expect_value(t, rn.stdout, "{\"k\":1}\n")

	// Multi-file, slurp, NDJSON (file & stdin), YAML, CSV.
	rm := invoke({"-c", "--dups", "first", ".", djson, djson2}); defer run_out_destroy(&rm)
	testing.expect_value(t, rm.code, 0)
	testing.expect_value(t, rm.stdout, "{\"a\":1}\n{\"b\":10}\n")

	rs := invoke({"-c", "-s", "--dups", "first", ".", djson}); defer run_out_destroy(&rs)
	testing.expect_value(t, rs.code, 0)
	testing.expect_value(t, rs.stdout, "[{\"a\":1}]\n")

	rndf := invoke({"-c", "--dups", "first", ".", dnd}); defer run_out_destroy(&rndf)
	testing.expect_value(t, rndf.code, 0)
	testing.expect_value(t, rndf.stdout, "{\"a\":1}\n{\"a\":3}\n")

	rnds := invoke_str({"-c", "--from", "ndjson", "--dups", "first", "."}, "{\"a\":1,\"a\":2}\n{\"a\":3,\"a\":4}\n"); defer run_out_destroy(&rnds)
	testing.expect_value(t, rnds.code, 0)
	testing.expect_value(t, rnds.stdout, "{\"a\":1}\n{\"a\":3}\n")

	ry := invoke({"-c", "--dups", "first", ".", dyaml}); defer run_out_destroy(&ry)
	testing.expect_value(t, ry.code, 0)
	testing.expect_value(t, ry.stdout, "{\"a\":1}\n")

	rcsv := invoke_str({"-c", "--from", "csv", "--dups", "first", "."}, "a,a\n1,2\n"); defer run_out_destroy(&rcsv)
	testing.expect_value(t, rcsv.code, 0)
	testing.expect_value(t, rcsv.stdout, "{\"a\":\"1\"}\n")

	// `--dups refuse` on query fails on duplicate keys.
	rref := invoke({"--dups", "refuse", ".", djson}); defer run_out_destroy(&rref)
	testing.expect_value(t, rref.code, 5)
}

// M4: `stury check --dups refuse` and `--dups all` succeed on clean JSON/YAML/NDJSON and catch duplicates.
@(test)
r4_m4_check_dups_refuse_and_all :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	ok_json := write_tmp_file(t, dir, "ok.json", transmute([]u8)string(`{"a":1,"b":2}`)); defer delete(ok_json)
	dup_json := write_tmp_file(t, dir, "dup.json", transmute([]u8)string(`{"a":1,"a":2}`)); defer delete(dup_json)
	ok_yaml := write_tmp_file(t, dir, "ok.yaml", transmute([]u8)string("a: 1\nb: 2\n")); defer delete(ok_yaml)
	dup_yaml := write_tmp_file(t, dir, "dup.yaml", transmute([]u8)string("a: 1\na: 2\n")); defer delete(dup_yaml)
	ok_nd := write_tmp_file(t, dir, "ok.ndjson", transmute([]u8)string("{\"a\":1}\n{\"b\":2}\n")); defer delete(ok_nd)
	dup_nd := write_tmp_file(t, dir, "dup.ndjson", transmute([]u8)string("{\"a\":1}\n{\"a\":1,\"a\":2}\n")); defer delete(dup_nd)

	Case :: struct { args: []string, want: int }
	cases := []Case{
		{{"check", "--dups", "refuse", ok_json}, 0},
		{{"check", "--dups", "all", ok_json}, 0},
		{{"check", "--dups", "refuse", dup_json}, 5},
		{{"check", "--dups", "all", dup_json}, 0},
		{{"check", "--dups", "refuse", ok_yaml}, 0},
		{{"check", "--dups", "all", ok_yaml}, 0},
		{{"check", "--dups", "refuse", dup_yaml}, 5},
		{{"check", "--dups", "refuse", ok_nd}, 0},
		{{"check", "--dups", "refuse", dup_nd}, 5},
	}
	for c in cases {
		r := invoke(c.args); defer run_out_destroy(&r)
		testing.expectf(t, r.code == c.want, "args=%v got=%d want=%d stderr=%s", c.args, r.code, c.want, r.stderr)
	}

	// Stdin check with `--dups refuse`.
	rs_ok := invoke_str({"check", "--dups", "refuse"}, `{"a":1}`); defer run_out_destroy(&rs_ok)
	testing.expect_value(t, rs_ok.code, 0)
	rs_dup := invoke_str({"check", "--dups", "refuse"}, `{"a":1,"a":2}`); defer run_out_destroy(&rs_dup)
	testing.expect_value(t, rs_dup.code, 5)
}

// M5: `--stream` preserves exact big integers and decimal/exponent spellings.
@(test)
r4_m5_stream_exact_numbers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	src := "[123456789012345678901, 1.10, -0, 1e5, 1e9999, -123456789012345678901]"
	want := "[[0],123456789012345678901]\n[[1],1.10]\n[[2],-0]\n[[3],1e5]\n[[4],1e9999]\n[[5],-123456789012345678901]\n[[5]]\n"

	rs := invoke_str({"-c", "--stream", "."}, src); defer run_out_destroy(&rs)
	testing.expect_value(t, rs.code, 0)
	testing.expect_value(t, rs.stdout, want)

	f := write_tmp_file(t, dir, "nums.json", transmute([]u8)src); defer delete(f)
	rf := invoke({"-c", "--stream", ".", f}); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 0)
	testing.expect_value(t, rf.stdout, want)

	// Exact big integer arithmetic under `--stream`.
	ra := invoke_str({"-c", "--stream", "if length == 2 then .[1] += 1 else . end"}, "[123456789012345678901]"); defer run_out_destroy(&ra)
	testing.expect_value(t, ra.code, 0)
	testing.expect_value(t, ra.stdout, "[[0],123456789012345678902]\n[[0]]\n")
}

// M6: `halt_error` prints its message consistently across all query routes.
@(test)
r4_m6_halt_error_all_routes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	hf := write_tmp_file(t, dir, "h.json", transmute([]u8)string("\"x\"\n")); defer delete(hf)
	rf_txt := write_tmp_file(t, dir, "h.txt", transmute([]u8)string("x\n")); defer delete(rf_txt)

	check_halt :: proc(t: ^testing.T, label: string, r: Run_Out, want_code: int, want_out, want_err: string) {
		testing.expectf(t, r.code == want_code, "%s: code got %d want %d (stderr=%q)", label, r.code, want_code, r.stderr)
		testing.expectf(t, r.stdout == want_out, "%s: stdout got %q want %q", label, r.stdout, want_out)
		testing.expectf(t, r.stderr == want_err, "%s: stderr got %q want %q", label, r.stderr, want_err)
	}

	r_n := invoke({"-n", `"x" | halt_error`}); defer run_out_destroy(&r_n)
	check_halt(t, "-n", r_n, 5, "", "x")

	r_f := invoke({"halt_error", hf}); defer run_out_destroy(&r_f)
	check_halt(t, "file", r_f, 5, "", "x")

	r_t4 := invoke({"--threads", "4", "halt_error", hf}); defer run_out_destroy(&r_t4)
	check_halt(t, "threads 4", r_t4, 5, "", "x")

	r_s := invoke_str({"halt_error"}, "\"x\"\n"); defer run_out_destroy(&r_s)
	check_halt(t, "stdin", r_s, 5, "", "x")

	r_rs := invoke_str({"-R", "halt_error"}, "x\n"); defer run_out_destroy(&r_rs)
	check_halt(t, "-R stdin", r_rs, 5, "", "x")

	r_rf := invoke({"-R", "halt_error", rf_txt}); defer run_out_destroy(&r_rf)
	check_halt(t, "-R file", r_rf, 5, "", "x")

	r_st := invoke_str({"--stream", `"x" | halt_error`}, "[1]\n"); defer run_out_destroy(&r_st)
	check_halt(t, "--stream stdin", r_st, 5, "", "x")

	r_stf := invoke({"--stream", `"x" | halt_error`, hf}); defer run_out_destroy(&r_stf)
	check_halt(t, "--stream file", r_stf, 5, "", "x")

	r_csv := invoke_str({"--from", "csv", `"x" | halt_error`}, "a\n1\n"); defer run_out_destroy(&r_csv)
	check_halt(t, "csv stdin", r_csv, 5, "", "x")

	r_slurp := invoke_str({"-s", `"x" | halt_error`}, "1 2\n"); defer run_out_destroy(&r_slurp)
	check_halt(t, "-s stdin", r_slurp, 5, "", "x")

	r_c7 := invoke_str({"halt_error(7)"}, "\"boom\"\n"); defer run_out_destroy(&r_c7)
	check_halt(t, "halt_error(7)", r_c7, 7, "", "boom")

	r_c0 := invoke_str({"halt_error(0)"}, "\"ok\"\n"); defer run_out_destroy(&r_c0)
	check_halt(t, "halt_error(0)", r_c0, 0, "", "ok")

	r_null := invoke_str({"null | halt_error"}, "1\n"); defer run_out_destroy(&r_null)
	check_halt(t, "null | halt_error", r_null, 5, "", "")

	r_flush := invoke_str({`1, ("err" | halt_error)`}, "0\n"); defer run_out_destroy(&r_flush)
	check_halt(t, "stdout flushed before halt_error", r_flush, 5, "1\n", "err")
}

// M7: `-r` on a file without `-c` pretty-prints containers, matching stdin and jq.
@(test)
r4_m7_raw_output_containers_pretty :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	src := `{"s":"hi","v":{"k":[1]}}`
	f := write_tmp_file(t, dir, "s.json", transmute([]u8)src); defer delete(f)

	want_pretty := "{\n  \"k\": [\n    1\n  ]\n}\n"
	want_tab := "{\n\t\"k\": [\n\t\t1\n\t]\n}\n"

	r_file := invoke({"-r", ".v", f}); defer run_out_destroy(&r_file)
	testing.expect_value(t, r_file.code, 0)
	testing.expect_value(t, r_file.stdout, want_pretty)

	r_stdin := invoke_str({"-r", ".v"}, src); defer run_out_destroy(&r_stdin)
	testing.expect_value(t, r_stdin.code, 0)
	testing.expect_value(t, r_stdin.stdout, want_pretty)

	r_tab := invoke({"--tab", "-r", ".v", f}); defer run_out_destroy(&r_tab)
	testing.expect_value(t, r_tab.code, 0)
	testing.expect_value(t, r_tab.stdout, want_tab)

	r_compact := invoke({"-rc", ".v", f}); defer run_out_destroy(&r_compact)
	testing.expect_value(t, r_compact.code, 0)
	testing.expect_value(t, r_compact.stdout, "{\"k\":[1]}\n")

	r_str := invoke({"-r", ".s", f}); defer run_out_destroy(&r_str)
	testing.expect_value(t, r_str.code, 0)
	testing.expect_value(t, r_str.stdout, "hi\n")
}

// Low 1: `-n` combined with `-s` slurps input for `input` / `inputs`, matching jq.
@(test)
r4_low1_null_slurp_inputs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	r1 := invoke_str({"-snc", "input"}, "1 2\n"); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r1.stdout, "[1,2]\n")

	r2 := invoke_str({"-snc", "[inputs]"}, "1 2\n"); defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 0)
	testing.expect_value(t, r2.stdout, "[[1,2]]\n")

	r3 := invoke_str({"-snc", "input"}, ""); defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 0)
	testing.expect_value(t, r3.stdout, "[]\n")

	r4 := invoke_str({"-snRc", "input"}, "a\nb\n"); defer run_out_destroy(&r4)
	testing.expect_value(t, r4.code, 0)
	testing.expect_value(t, r4.stdout, "\"a\\nb\\n\"\n")

	f1 := write_tmp_file(t, dir, "f1.json", transmute([]u8)string("1 2\n")); defer delete(f1)
	f2 := write_tmp_file(t, dir, "f2.json", transmute([]u8)string("3\n")); defer delete(f2)
	rf := invoke({"-snc", "input", f1, f2}); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 0)
	testing.expect_value(t, rf.stdout, "[1,2,3]\n")

	// Second `input` errors with no more inputs.
	r_two := invoke({"-snc", "input, input", f1}); defer run_out_destroy(&r_two)
	testing.expect_value(t, r_two.code, 5)
	testing.expect_value(t, r_two.stdout, "[1,2]\n")
}

// Low 2: `try ([inputs]|length) catch .` returns the actual parse error instead of `"unknown error"`.
@(test)
r4_low2_try_inputs_parse_error :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	bad := "1\n{bad}\n"
	rs := invoke_str({"-nc", "try ([inputs]|length) catch ."}, bad); defer run_out_destroy(&rs)
	testing.expect_value(t, rs.code, 0)
	testing.expect_value(t, rs.stderr, "")
	testing.expect(t, !strings.contains(rs.stdout, "unknown error"), rs.stdout)
	testing.expect(t, len(strings.trim_space(rs.stdout)) > 2, rs.stdout)

	bf := write_tmp_file(t, dir, "bad.json", transmute([]u8)bad); defer delete(bf)
	rf := invoke({"-nc", "try ([inputs]|length) catch .", bf}); defer run_out_destroy(&rf)
	testing.expect_value(t, rf.code, 0)
	testing.expect_value(t, rf.stderr, "")
	testing.expect(t, !strings.contains(rf.stdout, "unknown error"), rf.stdout)

	// Uncaught `[inputs]` still exits 5 and prints an error.
	ru := invoke_str({"-nc", "[inputs]"}, bad); defer run_out_destroy(&ru)
	testing.expect_value(t, ru.code, 5)
	testing.expect(t, len(ru.stderr) > 0, "expected stderr on uncaught inputs parse error")
}

// Low 3: Runtime errors on multi-record streams include record/line number `(at file:N)`.
@(test)
r4_low3_runtime_error_record_number :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	nd := "{\"a\":1}\n{\"a\":\"x\"}\n"
	f := write_tmp_file(t, dir, "rt.ndjson", transmute([]u8)nd); defer delete(f)

	for args in ([][]string{
		{".a + 1", f},
		{"--threads", "1", ".a + 1", f},
		{"--threads", "4", ".a + 1", f},
	}) {
		r := invoke(args); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, ":2):"), r.stderr)
	}

	rs := invoke_str({"--from", "ndjson", ".a + 1"}, nd); defer run_out_destroy(&rs)
	testing.expect_value(t, rs.code, 5)
	testing.expect(t, strings.contains(rs.stderr, ":2):"), rs.stderr)

	rr := invoke_str({"-R", `if . == "b" then error("bad") else . end`}, "a\nb\n"); defer run_out_destroy(&rr)
	testing.expect_value(t, rr.code, 5)
	testing.expect(t, strings.contains(rr.stderr, ":2):"), rr.stderr)

	// `-n` should not print `<null>:0`.
	rn := invoke({"-n", `error("boom")`}); defer run_out_destroy(&rn)
	testing.expect_value(t, rn.code, 5)
	testing.expect(t, !strings.contains(rn.stderr, ":0"), rn.stderr)
}

// Low 4: Parse-error column on stdin and streaming JSON values is line-relative, not record-relative.
@(test)
r4_low4_parse_error_column_line_relative :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	r1 := invoke_str({"."}, "1 2 xyz"); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 5)
	testing.expect(t, strings.contains(r1.stderr, ":1:5:"), r1.stderr)

	r2 := invoke_str({"."}, "1\n2 3 xyz"); defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 5)
	testing.expect(t, strings.contains(r2.stderr, ":2:5:"), r2.stderr)

	r3 := invoke_str({"."}, `{"a":1} {"b":}`); defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 5)
	testing.expect(t, strings.contains(r3.stderr, ":1:14:"), r3.stderr)

	// Verify `Byte_Stream` streaming JSON value reader tracks line-relative `start_col` directly.
	f := write_tmp_file(t, dir, "stream_cols.json", transmute([]u8)string("1 2 xyz\n  [1] bad")); defer delete(f)
	bs, ok := cli.byte_stream_open(f, nil, io.Writer{}, context.allocator)
	testing.expect(t, ok, "byte_stream_open")
	defer cli.byte_stream_close(&bs)

	rec := make([dynamic]u8); defer delete(rec)
	lines_before, col_before := i64(0), i64(0)
	Want :: struct { text: string, line, col: i64 }
	wants := []Want{
		{"1", 0, 0},
		{"2", 0, 2},
		{"xyz", 0, 4},
		{"[1]", 1, 2},
		{"bad", 1, 6},
	}
	for w in wants {
		has, sl, sc, err := cli.byte_stream_next_json_value(&bs, &rec, &lines_before, &col_before)
		testing.expect_value(t, err, os.Error(nil))
		testing.expect(t, has, "expected token")
		testing.expect_value(t, string(rec[:]), w.text)
		testing.expect_value(t, sl, w.line)
		testing.expect_value(t, sc, w.col)
	}
}

// Low 13 + Bucket C: Transparent gzip decompression, memory budget enforcement, in-place refusal, and unsupported compression errors.
@(test)
r4_low13_compression_gzip_and_unsupported :: proc(t: ^testing.T) {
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

	// Gzip into --stream, -R, -s, -n [inputs].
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
	Unsupported :: struct { name: string, magic: []u8 }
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

// Low 16: In-place atomic edits preserve file mode on Unix.
@(test)
r4_low16_in_place_mode_preservation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	when ODIN_OS != .Windows {
		dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
		p := write_tmp_file(t, dir, "m.json", transmute([]u8)string("{\"a\":1}\n")); defer delete(p)
		pm := write_tmp_file(t, dir, "pm.json", transmute([]u8)string("{\"a\":3}")); defer delete(pm)

		testing.expect_value(t, os.chmod(p, {.Read_User, .Write_User, .Read_Group}), os.ERROR_NONE)
		r1 := invoke({"edit", "-i", ".a = 2", p}); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)
		fi1, serr1 := os.stat(p, context.allocator)
		testing.expect_value(t, serr1, os.ERROR_NONE)
		defer os.file_info_delete(fi1, context.allocator)
		testing.expect_value(t, fi1.mode & os.Permissions_All, os.Permissions{.Read_User, .Write_User, .Read_Group})

		testing.expect_value(t, os.chmod(p, {.Read_User, .Write_User}), os.ERROR_NONE)
		r2 := invoke({"edit", "-i", "--merge-patch", pm, p}); defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)
		fi2, serr2 := os.stat(p, context.allocator)
		testing.expect_value(t, serr2, os.ERROR_NONE)
		defer os.file_info_delete(fi2, context.allocator)
		testing.expect_value(t, fi2.mode & os.Permissions_All, os.Permissions{.Read_User, .Write_User})
	}
}

// Bucket C: RFC 6902 `--patch` and RFC 7396 `--merge-patch` on `stury edit` and `stury diff`.
@(test)
r4_bucket_c_patch_and_merge_patch :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	jc := write_tmp_file(t, dir, "c.jsonc", transmute([]u8)string("{\n  // keep\n  \"a\": 1,\n  \"b\": 2\n}\n")); defer delete(jc)
	yf := write_tmp_file(t, dir, "c.yaml", transmute([]u8)string("# keep\na: 1\nb: 2\n")); defer delete(yf)
	tf := write_tmp_file(t, dir, "c.toml", transmute([]u8)string("# keep\na = 1\nb = 2\n")); defer delete(tf)
	cf := write_tmp_file(t, dir, "c.csv", transmute([]u8)string("\xef\xbb\xbf\"a\",\"b\"\r\n1,2\r\n3,4\r\n")); defer delete(cf)

	p6902 := write_tmp_file(t, dir, "p6902.json", transmute([]u8)string(`[{"op":"replace","path":"/b","value":20},{"op":"add","path":"/c","value":3}]`)); defer delete(p6902)
	p7396 := write_tmp_file(t, dir, "p7396.json", transmute([]u8)string(`{"b":null,"c":99}`)); defer delete(p7396)
	pcsv := write_tmp_file(t, dir, "pcsv.json", transmute([]u8)string(`[{"op":"replace","path":"/0/b","value":"99"}]`)); defer delete(pcsv)
	pfail := write_tmp_file(t, dir, "pfail.json", transmute([]u8)string(`[{"op":"replace","path":"/a","value":99},{"op":"test","path":"/b","value":999}]`)); defer delete(pfail)
	pnoop := write_tmp_file(t, dir, "pnoop.json", transmute([]u8)string(`{"a":1}`)); defer delete(pnoop)

	// RFC 6902 on JSONC preserves comments.
	r1 := invoke({"edit", "--patch", p6902, jc}); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect(t, strings.contains(r1.stdout, "// keep"), r1.stdout)
	testing.expect(t, strings.contains(r1.stdout, "\"b\": 20"), r1.stdout)
	testing.expect(t, strings.contains(r1.stdout, "\"c\": 3"), r1.stdout)

	// RFC 6902 on CSV preserves BOM, header quotes, CRLF.
	rcsv := invoke({"edit", "--patch", pcsv, cf}); defer run_out_destroy(&rcsv)
	testing.expect_value(t, rcsv.code, 0)
	testing.expect_value(t, rcsv.stdout, "\xef\xbb\xbf\"a\",\"b\"\r\n1,99\r\n3,4\r\n")

	// Failing `test` op is atomic on `--in-place`.
	orig_jc, _ := os.read_entire_file(jc, context.allocator); defer delete(orig_jc)
	rfail := invoke({"edit", "-i", "--patch", pfail, jc}); defer run_out_destroy(&rfail)
	testing.expect_value(t, rfail.code, 5)
	after_jc, _ := os.read_entire_file(jc, context.allocator); defer delete(after_jc)
	testing.expect_value(t, string(after_jc), string(orig_jc))

	// RFC 7396 on YAML & TOML preserves comments.
	ry := invoke({"edit", "--merge-patch", p7396, yf}); defer run_out_destroy(&ry)
	testing.expect_value(t, ry.code, 0)
	testing.expect(t, strings.contains(ry.stdout, "# keep"), ry.stdout)
	testing.expect(t, !strings.contains(ry.stdout, "b:"), ry.stdout)
	testing.expect(t, strings.contains(ry.stdout, "c: 99"), ry.stdout)

	rt := invoke({"edit", "--merge-patch", p7396, tf}); defer run_out_destroy(&rt)
	testing.expect_value(t, rt.code, 0)
	testing.expect(t, strings.contains(rt.stdout, "# keep"), rt.stdout)
	testing.expect(t, !strings.contains(rt.stdout, "b ="), rt.stdout)
	testing.expect(t, strings.contains(rt.stdout, "c = 99"), rt.stdout)

	// Cross-format `--to yaml`, `--check`, `--diff`, stdin patch, stdin doc.
	rx := invoke({"edit", "--merge-patch", p7396, "--to", "yaml", jc}); defer run_out_destroy(&rx)
	testing.expect_value(t, rx.code, 0)
	testing.expect(t, strings.contains(rx.stdout, "c: 99"), rx.stdout)

	rchk1 := invoke({"edit", "--check", "--merge-patch", p7396, jc}); defer run_out_destroy(&rchk1)
	testing.expect_value(t, rchk1.code, 1)
	rchk0 := invoke({"edit", "--check", "--merge-patch", pnoop, jc}); defer run_out_destroy(&rchk0)
	testing.expect_value(t, rchk0.code, 0)

	rdiff := invoke({"edit", "--diff", "--merge-patch", p7396, jc}); defer run_out_destroy(&rdiff)
	testing.expect_value(t, rdiff.code, 0)
	testing.expect(t, strings.contains(rdiff.stdout, "- .b"), rdiff.stdout)
	testing.expect(t, strings.contains(rdiff.stdout, "+ .c"), rdiff.stdout)

	rpin := invoke_str({"edit", "--patch", "-", jc}, `[{"op":"replace","path":"/a","value":42}]`); defer run_out_destroy(&rpin)
	testing.expect_value(t, rpin.code, 0)
	testing.expect(t, strings.contains(rpin.stdout, "\"a\": 42"), rpin.stdout)

	rdin := invoke_str({"edit", "--patch", p6902}, `{"a":1,"b":2}`); defer run_out_destroy(&rdin)
	testing.expect_value(t, rdin.code, 0)
	testing.expect(t, strings.contains(rdin.stdout, "\"b\":20"), rdin.stdout)

	// Mutually exclusive flags rejected.
	rmut := invoke({"edit", "--patch", p6902, "--merge-patch", p7396, jc}); defer run_out_destroy(&rmut)
	testing.expect_value(t, rmut.code, 2)

	// `stury diff --merge-patch` and round-trip.
	da := write_tmp_file(t, dir, "da.json", transmute([]u8)string(`{"a":1,"b":2}`)); defer delete(da)
	db := write_tmp_file(t, dir, "db.json", transmute([]u8)string(`{"a":1,"c":99}`)); defer delete(db)
	dnull := write_tmp_file(t, dir, "dnull.json", transmute([]u8)string(`{"a":null,"b":2}`)); defer delete(dnull)

	dmp := invoke({"diff", "--merge-patch", "-c", da, db}); defer run_out_destroy(&dmp)
	testing.expect_value(t, dmp.code, 1)
	testing.expect_value(t, dmp.stdout, "{\"b\":null,\"c\":99}\n")

	dmp0 := invoke({"diff", "--merge-patch", "-c", da, da}); defer run_out_destroy(&dmp0)
	testing.expect_value(t, dmp0.code, 0)
	testing.expect_value(t, dmp0.stdout, "{}\n")

	dmp_null := invoke({"diff", "--merge-patch", da, dnull}); defer run_out_destroy(&dmp_null)
	testing.expect_value(t, dmp_null.code, 5)

	// Round-trip `diff --merge-patch` -> `edit --merge-patch`.
	mp_rt := write_tmp_file(t, dir, "mp_rt.json", transmute([]u8)dmp.stdout); defer delete(mp_rt)
	rapplied := invoke({"edit", "--merge-patch", mp_rt, da}); defer run_out_destroy(&rapplied)
	testing.expect_value(t, rapplied.code, 0)
	rverify := invoke_str({"diff", db, "-"}, rapplied.stdout); defer run_out_destroy(&rverify)
	testing.expect_value(t, rverify.code, 0)

	// Round-trip `diff --patch` -> `edit --patch`.
	dp := invoke({"diff", "--patch", da, db}); defer run_out_destroy(&dp)
	testing.expect_value(t, dp.code, 1)
	p_rt := write_tmp_file(t, dir, "p_rt.json", transmute([]u8)dp.stdout); defer delete(p_rt)
	rapplied2 := invoke({"edit", "--patch", p_rt, da}); defer run_out_destroy(&rapplied2)
	testing.expect_value(t, rapplied2.code, 0)
	rverify2 := invoke_str({"diff", db, "-"}, rapplied2.stdout); defer run_out_destroy(&rverify2)
	testing.expect_value(t, rverify2.code, 0)

	// Help text mentions new flags.
	rh1 := invoke({"edit", "--help"}); defer run_out_destroy(&rh1)
	testing.expect(t, strings.contains(rh1.stdout, "--patch") && strings.contains(rh1.stdout, "--merge-patch"), rh1.stdout)
	rh2 := invoke({"diff", "--help"}); defer run_out_destroy(&rh2)
	testing.expect(t, strings.contains(rh2.stdout, "--merge-patch"), rh2.stdout)
}

// Route-matrix test exercising stdin, file, `-R`, `--stream`, `-n`, `--threads 1`, and `--threads 4`.
@(test)
r4_route_matrix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	jfile := write_tmp_file(t, dir, "m.json", transmute([]u8)string("{\"a\":1,\"a\":2}\n")); defer delete(jfile)
	rfile := write_tmp_file(t, dir, "r.txt", transmute([]u8)string("alpha\nbeta\n")); defer delete(rfile)

	// 1. Consistent value output across stdin, file, --threads 1, --threads 4.
	for r in ([]Run_Out{
		invoke_str({"-c", "--dups", "first", ".a"}, "{\"a\":1,\"a\":2}\n"),
		invoke({"-c", "--dups", "first", ".a", jfile}),
		invoke({"-c", "--threads", "1", "--dups", "first", ".a", jfile}),
		invoke({"-c", "--threads", "4", "--dups", "first", ".a", jfile}),
	}) {
		ro := r; defer run_out_destroy(&ro)
		testing.expect_value(t, ro.code, 0)
		testing.expect_value(t, ro.stdout, "1\n")
	}

	// 2. Consistent `-R` output across stdin and file.
	for r in ([]Run_Out{
		invoke_str({"-R", "-c", "."}, "alpha\nbeta\n"),
		invoke({"-R", "-c", ".", rfile}),
	}) {
		ro := r; defer run_out_destroy(&ro)
		testing.expect_value(t, ro.code, 0)
		testing.expect_value(t, ro.stdout, "\"alpha\"\n\"beta\"\n")
	}

	// 3. Consistent `--stream` output across stdin and file.
	for r in ([]Run_Out{
		invoke_str({"--stream", "-c", "."}, "[123456789012345678901]"),
		invoke({"--stream", "-c", ".", jfile}),
	}) {
		ro := r; defer run_out_destroy(&ro)
		testing.expect_value(t, ro.code, 0)
		testing.expect(t, len(ro.stdout) > 0, "expected stream output")
	}

	// 4. Consistent `-n` and `-sn` routes.
	rn := invoke({"-nc", "1 + 2"}); defer run_out_destroy(&rn)
	testing.expect_value(t, rn.code, 0)
	testing.expect_value(t, rn.stdout, "3\n")

	rsn := invoke({"-snc", "input", jfile}); defer run_out_destroy(&rsn)
	testing.expect_value(t, rsn.code, 0)
	testing.expect_value(t, rsn.stdout, "[{\"a\":2}]\n")

	// 5. Consistent `halt_error(9)` across every route in the matrix.
	for r in ([]Run_Out{
		invoke_str({`"stop" | halt_error(9)`}, "{\"a\":1}\n"),
		invoke({`"stop" | halt_error(9)`, jfile}),
		invoke({"--threads", "1", `"stop" | halt_error(9)`, jfile}),
		invoke({"--threads", "4", `"stop" | halt_error(9)`, jfile}),
		invoke_str({"-R", `"stop" | halt_error(9)`}, "alpha\n"),
		invoke_str({"--stream", `"stop" | halt_error(9)`}, "[1]\n"),
		invoke({"-n", `"stop" | halt_error(9)`}),
	}) {
		ro := r; defer run_out_destroy(&ro)
		testing.expect_value(t, ro.code, 9)
		testing.expect_value(t, ro.stderr, "stop")
	}
}
