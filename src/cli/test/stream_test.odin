package cli_tests

import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:cli"
import "stury:engine"
import "stury:testkit"

// Streams > 96 KiB of varied lines from a real file through `Byte_Stream` across multiple 32 KiB
// compactions and 64 KiB read refills, verifying every byte of every returned slice stays intact.
@(test)
byte_stream_raw_line_compaction_integrity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	expected := make([dynamic]string, 0, 2000)
	defer {
		for s in expected {
			delete(s)
		}
		delete(expected)
	}
	payload := strings.builder_make()
	defer strings.builder_destroy(&payload)

	// Generate > 96 KiB of lines with varying lengths, CRLF and LF endings, and no-newline final line.
	alpha := "abcdefghijklmnopqrstuvwxyz0123456789"
	for i in 0 ..< 2400 {
		line := fmt.aprintf("line-%04d-payload-%08x-%s", i, u32(i * 2654435761), alpha[:(i % len(alpha)) + 1])
		if i == 2399 {
			// Final line intentionally omits trailing newline.
			append(&expected, line)
			strings.write_string(&payload, line)
		} else if i % 7 == 0 {
			when ODIN_OS == .Windows {
				append(&expected, line)
			} else {
				with_cr := strings.concatenate({line, "\r"})
				delete(line)
				append(&expected, with_cr)
			}
			strings.write_string(&payload, expected[len(expected) - 1])
			when ODIN_OS == .Windows {
				strings.write_string(&payload, "\r\n")
			} else {
				strings.write_byte(&payload, '\n')
			}
		} else {
			append(&expected, line)
			strings.write_string(&payload, line)
			strings.write_byte(&payload, '\n')
		}
	}
	testing.expect(t, strings.builder_len(payload) > 96 * 1024, "expected > 96 KiB test stream")

	path := write_tmp_file(t, dir, "lines.txt", transmute([]u8)strings.to_string(payload))
	defer delete(path)

	bs, ok := cli.byte_stream_open(path, nil, io.Writer{}, context.allocator)
	testing.expect(t, ok, "byte_stream_open")
	defer cli.byte_stream_close(&bs)

	got_idx := 0
	for {
		line: string
		has, had_nl, err := cli.byte_stream_next_raw_line(&bs, &line)
		testing.expect_value(t, err, os.Error(nil))
		if !has {
			break
		}
		testing.expectf(t, got_idx < len(expected), "extra line at %d", got_idx)
		if got_idx < len(expected) {
			testing.expect_value(t, line, expected[got_idx])
			testing.expect_value(t, had_nl, got_idx != len(expected) - 1)
		}
		got_idx += 1
	}
	testing.expect_value(t, got_idx, len(expected))

	// Also exercise `-R` end-to-end on the same > 96 KiB file.
	r := invoke({"-R", "-r", ".", path})
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 0)
	lines_out := strings.split(strings.trim_right(r.stdout, "\n"), "\n")
	defer delete(lines_out)
	testing.expect_value(t, len(lines_out), len(expected))
	if len(lines_out) == len(expected) {
		for want, idx in expected {
			testing.expect_value(t, lines_out[idx], want)
		}
	}
}

@(test)
stream_seq_chunk_boundary_and_error_modes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Consecutive RS (0x1e) bytes straddling the 65536-byte read chunk boundary collapse cleanly.
	buf := make([dynamic]u8, 0, 66000)
	defer delete(buf)
	append(&buf, 0x1e)
	append(&buf, `{"pad":"`)
	for len(buf) < 65531 {
		append(&buf, 'a')
	}
	append(&buf, `"}` + "\n")
	for len(buf) < 65535 {
		append(&buf, ' ')
	}
	append(&buf, 0x1e) // index 65535 (last byte of chunk 1)
	append(&buf, 0x1e) // index 65536 (first byte of chunk 2)
	append(&buf, `{"ok":true}` + "\n")

	p := write_tmp_file(t, dir, "boundary.jsonseq", buf[:]); defer delete(p)

	// Direct `Byte_Stream` check exercising the exact 65536-byte `byte_stream_fill` boundary.
	{
		eb := strings.builder_make()
		defer strings.builder_destroy(&eb)
		bs, bok := cli.byte_stream_open(p, nil, strings.to_writer(&eb), context.allocator)
		testing.expect(t, bok, strings.to_string(eb))
		defer cli.byte_stream_close(&bs)

		copy_buf := make([dynamic]u8)
		defer delete(copy_buf)
		span: []u8
		has1, rs1, err1 := cli.byte_stream_next_delim_span(&bs, 0x1e, &span, &copy_buf)
		testing.expect(t, has1 && rs1 && err1 == nil)
		testing.expect(t, strings.has_prefix(string(span), `{"pad":"`), string(span))

		has2, rs2, err2 := cli.byte_stream_next_delim_span(&bs, 0x1e, &span, &copy_buf)
		testing.expect(t, has2 && rs2 && err2 == nil)
		testing.expect_value(t, string(span), "{\"ok\":true}\n")

		has3, _, err3 := cli.byte_stream_next_delim_span(&bs, 0x1e, &span, &copy_buf)
		testing.expect(t, !has3 && err3 == nil)
	}

	r := invoke({"--seq", "-c", ".ok // false", p})
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, r.stderr, "")
	testing.expect_value(t, r.stdout, "\x1efalse\n\x1etrue\n")

	// 2. Strict RFC 7464 `--seq` framing & `--to` validation:
	//    non-RS leading bytes exit 2 across query/check/fmt unless `--skip-bad` (or `--stream --stream-errors`);
	//    corrupt records AFTER a valid 0x1E still follow RFC 7464 / jq-1.8.2 semantics.
	not_seq := write_tmp_file(t, dir, "not-a-seq.json", transmute([]u8)string(`{"a":1}`)); defer delete(not_seq)
	nd_file := write_tmp_file(t, dir, "a.ndjson", transmute([]u8)string("{\"a\":1}\n{\"a\":2}\n")); defer delete(nd_file)
	mixed_seq := write_tmp_file(t, dir, "mixed.seq", transmute([]u8)string("{\"a\":1}\n\x1e{\"a\":2}\n")); defer delete(mixed_seq)
	bad_after_rs := write_tmp_file(t, dir, "bad-after-rs.seq", transmute([]u8)string("\x1e[bad\n")); defer delete(bad_after_rs)

	Seq_Case :: struct {
		args:        []string,
		stdin_text:  Maybe(string),
		want_code:   int,
		want_stdout: Maybe(string),
		stdout_sub:  string,
		stderr_sub:  string,
	}
	for sc in ([?]Seq_Case{
		{{"--seq", "-c", ".", not_seq}, nil, 2, "", "", "0x1E"},
		{{"--seq", "-c", ".", nd_file}, nil, 2, "", "", "0x1E"},
		{{"--seq", "--skip-bad", "-c", ".", mixed_seq}, nil, 5, "\x1e{\"a\":2}\n", "", "1 bad record skipped"},
		{{"--seq", "--skip-bad", "-c", ".", nd_file}, nil, 5, "", "", "1 bad record skipped"},
		{{"--seq", "-e", "-c", ".", bad_after_rs}, nil, 4, nil, "", ""},
		{{"--seq", "check", not_seq}, nil, 2, nil, "", "0x1E"},
		{{"--seq", "check", bad_after_rs}, nil, 5, nil, "", "parse error"},
		{{"--seq", "fmt", not_seq}, nil, 2, "", "", ""},
		{{"--seq", "--stream", "-c", ".", nd_file}, nil, 2, "", "", ""},
		{{"--seq", "--stream", "--stream-errors", "-c", ".", nd_file}, nil, 5, nil, "Unfinished abandoned text", ""},
		{{"--seq", "--to", "yaml", "."}, "\x1e{\"a\":1}\n", 2, nil, "", "--seq"},
		{{"--seq", "--to", "toml", "."}, "\x1e{\"a\":1}\n", 2, nil, "", ""},
		{{"--seq", "--to", "ndjson", "."}, "\x1e{\"a\":1}\n", 2, nil, "", ""},
		{{"--seq", "--to", "json", "-c", "."}, "\x1e{\"a\":1}\n", 0, "\x1e{\"a\":1}\n", "", ""},
		{{"--seq", "--to", "json-seq", "-c", "."}, "\x1e{\"a\":1}\n", 0, "\x1e{\"a\":1}\n", "", ""},
	}) {
		expect_cli(t, sc.args, stdin_text = sc.stdin_text, want_code = sc.want_code, want_stdout = sc.want_stdout, stdout_contains = sc.stdout_sub, stderr_contains = sc.stderr_sub)
	}
}

@(test)
seq_prefix_recovery_stdin_file :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Good record + abandoned text in the same RS span: the good record is emitted and the bad
	// tail reported (exit 0), identically for stdin override (records), a real stdin pipe
	// (delimited spans), and a file.
	good_bad := "\x1e{\"a\":1}\nnot a record\n"
	r_str := invoke_str({"--seq", "-c", "."}, good_bad); defer run_out_destroy(&r_str)
	testing.expect_value(t, r_str.code, 0)
	testing.expect_value(t, r_str.stdout, "\x1e{\"a\":1}\n")
	testing.expect(t, strings.contains(r_str.stderr, "ignoring parse error"), r_str.stderr)

	r_pipe := invoke_pipe_stdin(t, {"--seq", "-c", "."}, transmute([]u8)string(good_bad)); defer run_out_destroy(&r_pipe)
	testing.expect_value(t, r_pipe.code, 0)
	testing.expect_value(t, r_pipe.stdout, "\x1e{\"a\":1}\n")
	testing.expect(t, strings.contains(r_pipe.stderr, "ignoring parse error"), r_pipe.stderr)
	testing.expect(t, strings.contains(r_pipe.stderr, "Invalid literal"), r_pipe.stderr)
	testing.expect(t, strings.contains(r_pipe.stderr, "<stdin>:2:"), r_pipe.stderr)

	good_bad_file := write_tmp_file(t, dir, "good-bad.seq", transmute([]u8)string(good_bad)); defer delete(good_bad_file)
	r_file := invoke({"--seq", "-c", ".", good_bad_file}); defer run_out_destroy(&r_file)
	testing.expect_value(t, r_file.code, 0)
	testing.expect_value(t, r_file.stdout, "\x1e{\"a\":1}\n")
	testing.expect(t, strings.contains(r_file.stderr, "ignoring parse error"), r_file.stderr)

	// The good tail after a following RS is still reached.
	r_next := invoke_str({"--seq", "-c", "."}, "\x1e{\"a\":1}\nnot a record\n\x1e{\"b\":2}\n"); defer run_out_destroy(&r_next)
	testing.expect_value(t, r_next.code, 0)
	testing.expect_value(t, r_next.stdout, "\x1e{\"a\":1}\n\x1e{\"b\":2}\n")

	// `--skip-bad` still counts the bad tail as one bad record (exit 5) while emitting the prefix.
	r_skip := invoke_pipe_stdin(t, {"--seq", "--skip-bad", "-c", "."}, transmute([]u8)string(good_bad)); defer run_out_destroy(&r_skip)
	testing.expect_value(t, r_skip.code, 5)
	testing.expect_value(t, r_skip.stdout, "\x1e{\"a\":1}\n")
	testing.expect(t, strings.contains(r_skip.stderr, "1 bad record skipped"), r_skip.stderr)

	// 2. Multiple complete values with no RS between them are each emitted, with no error.
	for src_case in ([]string{"\x1e{\"a\":1}{\"b\":2}\n", "\x1e{\"a\":1} {\"b\":2}\n"}) {
		r_multi_str := invoke_str({"--seq", "-c", "."}, src_case); defer run_out_destroy(&r_multi_str)
		testing.expect_value(t, r_multi_str.code, 0)
		testing.expect_value(t, r_multi_str.stdout, "\x1e{\"a\":1}\n\x1e{\"b\":2}\n")
		testing.expect_value(t, r_multi_str.stderr, "")

		r_multi_pipe := invoke_pipe_stdin(t, {"--seq", "-c", "."}, transmute([]u8)string(src_case)); defer run_out_destroy(&r_multi_pipe)
		testing.expect_value(t, r_multi_pipe.code, 0)
		testing.expect_value(t, r_multi_pipe.stdout, "\x1e{\"a\":1}\n\x1e{\"b\":2}\n")
		testing.expect_value(t, r_multi_pipe.stderr, "")
	}
	expect_cli(t, {"--seq", "-c", "."}, stdin_text = "\x1e1 2\n", want_stdout = "\x1e1\n\x1e2\n")
	r_nums_pipe := invoke_pipe_stdin(t, {"--seq", "-c", "."}, transmute([]u8)string("\x1e1 2\n")); defer run_out_destroy(&r_nums_pipe)
	testing.expect_value(t, r_nums_pipe.code, 0)
	testing.expect_value(t, r_nums_pipe.stdout, "\x1e1\n\x1e2\n")

	// Maximal-munch scalars are not split into two values.
	expect_cli(t, {"--seq", "-c", "."}, stdin_text = "\x1etruefalse\n", want_stdout = "")

	// 3. Truncated final record: earlier records are emitted, the truncated tail is reported.
	for trunc_case in ([]string{"\x1e{\"a\":1}\n\x1e{\"b\":", "\x1e{\"a\":1} {\"b\":"}) {
		r_trunc_str := invoke_str({"--seq", "-c", "."}, trunc_case); defer run_out_destroy(&r_trunc_str)
		testing.expect_value(t, r_trunc_str.code, 0)
		testing.expect_value(t, r_trunc_str.stdout, "\x1e{\"a\":1}\n")
		testing.expect(t, strings.contains(r_trunc_str.stderr, "ignoring parse error"), r_trunc_str.stderr)

		r_trunc_pipe := invoke_pipe_stdin(t, {"--seq", "-c", "."}, transmute([]u8)string(trunc_case)); defer run_out_destroy(&r_trunc_pipe)
		testing.expect_value(t, r_trunc_pipe.code, 0)
		testing.expect_value(t, r_trunc_pipe.stdout, "\x1e{\"a\":1}\n")
	}
	trunc_file := write_tmp_file(t, dir, "trunc.seq", transmute([]u8)string("\x1e{\"a\":1}\n\x1e{\"b\":")); defer delete(trunc_file)
	r_trunc_file := invoke({"--seq", "-c", ".", trunc_file}); defer run_out_destroy(&r_trunc_file)
	testing.expect_value(t, r_trunc_file.code, 0)
	testing.expect_value(t, r_trunc_file.stdout, "\x1e{\"a\":1}\n")

	// 4. Normal multi-record `--seq` is unchanged, and the phantom `--stream` fix holds: a
	// container cut at EOF fabricates no leaf event for its unfinished final value.
	r_ok := invoke_str({"--seq", "-c", "."}, "\x1e{\"a\":1}\n\x1e{\"b\":2}\n"); defer run_out_destroy(&r_ok)
	testing.expect_value(t, r_ok.code, 0)
	testing.expect_value(t, r_ok.stdout, "\x1e{\"a\":1}\n\x1e{\"b\":2}\n")
	testing.expect_value(t, r_ok.stderr, "")

	r_phantom := invoke_str({"--seq", "--stream", "-c", "."}, "\x1e{\"a\":1"); defer run_out_destroy(&r_phantom)
	testing.expect_value(t, r_phantom.code, 0)
	testing.expect_value(t, r_phantom.stdout, "")

	r_phantom2 := invoke_str({"--stream", "-c", "."}, "{\"a\":1"); defer run_out_destroy(&r_phantom2)
	testing.expect_value(t, r_phantom2.code, 5)
	testing.expect_value(t, r_phantom2.stdout, "")
}

@(test)
stream_bulk_ascii_strings_and_snippets :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Long >512-byte ASCII strings, escapes, UTF-8, and 64 KiB boundary parity with non-stream jq.
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `{"long":"`)
	for _ in 0 ..< 600 { strings.write_byte(&sb, 'x') }
	strings.write_string(&sb, `","esc":"a\"b\\c\n\u0041\uD83D\uDE00","utf8":"Prague-Česká","arr":[`)
	for i in 0 ..< 1400 {
		if i > 0 { strings.write_byte(&sb, ',') }
		fmt.sbprintf(&sb, `"item_%04d_0123456789abcdefghijklmnopqrstuvwxyz0123456789"`, i)
	}
	strings.write_string(&sb, `]}` + "\n")
	payload := strings.to_string(sb)
	testing.expect(t, len(payload) > 70 * 1024, "expected >70 KiB payload")

	p := write_tmp_file(t, dir, "stream_ascii.json", transmute([]u8)payload); defer delete(p)
	rs := invoke({"-c", "--stream", "fromstream(inputs)", "-n", p})
	defer run_out_destroy(&rs)
	testing.expect_value(t, rs.code, 0)

	rn := invoke({"-c", ".", p})
	defer run_out_destroy(&rn)
	testing.expect_value(t, rn.code, 0)
	testing.expect_value(t, rs.stdout, rn.stdout)

	// 2. Parse error immediately after a >300-byte ASCII string reports exact line, col, and caret snippet.
	esb := strings.builder_make()
	defer strings.builder_destroy(&esb)
	strings.write_string(&esb, `{"long":"`)
	for _ in 0 ..< 320 { strings.write_byte(&esb, 'q') }
	strings.write_string(&esb, `","bad":@}` + "\n")
	re := invoke_str({"-c", "--stream", "."}, strings.to_string(esb))
	defer run_out_destroy(&re)
	testing.expect_value(t, re.code, 5)
	testing.expect(t, strings.contains(re.stderr, ":1:339:"), re.stderr)
	testing.expect(t, strings.contains(re.stderr, `"bad":@}`), re.stderr)
	testing.expect(t, strings.contains(re.stderr, "^\n"), re.stderr)
}

@(test)
stream_incremental_dups_exact_numbers_and_non_json :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Emits pre-error events incrementally before failing on invalid token.
	expect_cli(t, {"-c", "--stream", "."}, stdin_text = `[1,2,x]`, want_code = 5, want_stdout = "[[0],1]\n[[1],2]\n")

	// `--stream --stream-errors` reports error with exact path and exits 0.
	rs2 := invoke_str({"-c", "--stream", "--stream-errors", "."}, `[1,x]`); defer run_out_destroy(&rs2)
	testing.expect_value(t, rs2.code, 0)
	testing.expect(t, strings.has_prefix(rs2.stdout, "[[0],1]\n[\""), rs2.stdout)
	testing.expect(t, strings.contains(rs2.stdout, ",[1]]\n"), rs2.stdout)

	// Preserves duplicate keys in `--stream`.
	rs3 := invoke_str({"-c", "--stream", "."}, `{"a":1,"a":2}`); defer run_out_destroy(&rs3)
	testing.expect_value(t, rs3.code, 0)
	testing.expect_value(t, rs3.stdout, "[[\"a\"],1]\n[[\"a\"],2]\n[[\"a\"]]\n")

	// `--stream` works on CSV and TOML inputs.
	expect_cli(t, {"--from", "csv", "-c", "--stream", "."}, stdin_text = "a,b\n1,2\n", stdout_contains = `[["a"],"1"]`)

	expect_cli(t, {"--from", "toml", "-c", "--stream", "."}, stdin_text = "a = 1\n", stdout_contains = `[["a"],1]`)

	// `--stream` preserves exact big integers and decimal/exponent spellings across stdin and file.
	src := "[123456789012345678901, 1.10, -0, 1e5, 1e9999, -123456789012345678901]"
	want := "[[0],123456789012345678901]\n[[1],1.10]\n[[2],-0]\n[[3],1e5]\n[[4],1e9999]\n[[5],-123456789012345678901]\n[[5]]\n"

	rn_s := invoke_str({"-c", "--stream", "."}, src); defer run_out_destroy(&rn_s)
	testing.expect_value(t, rn_s.code, 0)
	testing.expect_value(t, rn_s.stdout, want)

	f := write_tmp_file(t, dir, "nums.json", transmute([]u8)src); defer delete(f)
	rn_f := invoke({"-c", "--stream", ".", f}); defer run_out_destroy(&rn_f)
	testing.expect_value(t, rn_f.code, 0)
	testing.expect_value(t, rn_f.stdout, want)

	// Exact big integer arithmetic under `--stream`.
	expect_cli(t, {"-c", "--stream", "if length == 2 then .[1] += 1 else . end"}, stdin_text = "[123456789012345678901]", want_stdout = "[[0],123456789012345678902]\n[[0]]\n")
}

@(test)
stream_strict_utf8_and_surrogates :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Invalid UTF-8 sequences must fail with exit 5 (no U+FFFD substitution).
	bad_utf8_1 := []u8{'"', 0xff, '"'}
	r1 := invoke({"--stream", "-c", "."}, bad_utf8_1); defer run_out_destroy(&r1)
	testing.expectf(t, r1.code == 5, "stream 0xff: code=%d stdout=%q stderr=%q", r1.code, r1.stdout, r1.stderr)
	testing.expect(t, strings.contains(r1.stderr, "Invalid UTF-8"), r1.stderr)

	// UTF-8-encoded surrogate U+D800 (ED A0 80) must fail with exit 5.
	bad_utf8_2 := []u8{'"', 0xed, 0xa0, 0x80, '"'}
	r2 := invoke({"--stream", "-c", "."}, bad_utf8_2); defer run_out_destroy(&r2)
	testing.expectf(t, r2.code == 5, "stream utf8 surrogate: code=%d stdout=%q stderr=%q", r2.code, r2.stdout, r2.stderr)
	testing.expect(t, strings.contains(r2.stderr, "Invalid UTF-8"), r2.stderr)

	// Lone high surrogate, lone low surrogate, and high surrogate + non-low escape must fail with exit 5.
	for bad_esc in ([3]string{`"\uD800"`, `"\uDC00"`, `"\uD800\u0041"`}) {
		re := invoke_str({"--stream", "-c", "."}, bad_esc); defer run_out_destroy(&re)
		testing.expectf(t, re.code == 5, "stream %s: code=%d stdout=%q stderr=%q", bad_esc, re.code, re.stdout, re.stderr)
		testing.expect(t, strings.contains(re.stderr, "Invalid escape"), re.stderr)
	}

	// Valid surrogate pair and literal valid UTF-8 U+FFFD must still succeed.
	rok1 := invoke_str({"--stream", "-c", "."}, `"\uD83D\uDE00"`); defer run_out_destroy(&rok1)
	testing.expect_value(t, rok1.code, 0)
	testing.expect_value(t, rok1.stdout, "[[],\"😀\"]\n")

	valid_fffd := []u8{'"', 0xef, 0xbf, 0xbd, '"'}
	rok2 := invoke({"--stream", "-c", "."}, valid_fffd); defer run_out_destroy(&rok2)
	testing.expect_value(t, rok2.code, 0)
	testing.expect_value(t, rok2.stdout, "[[],\"\uFFFD\"]\n")

	// `--stream --stream-errors` surfaces invalid UTF-8 / lone surrogate as error events.
	rse := invoke_str({"--stream", "--stream-errors", "-c", "."}, "\"\\uD800\"\n1\n"); defer run_out_destroy(&rse)
	testing.expect_value(t, rse.code, 0)
	testing.expect(t, strings.contains(rse.stdout, "Invalid escape"), rse.stdout)
	testing.expect(t, strings.contains(rse.stdout, "[[],1]\n"), rse.stdout)
}

@(test)
stream_all_codecs_and_bom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `--stream` routes through `byte_stream_decompress_if_needed` across codecs, skippable Zstd frames, and UTF-16LE BOM.
	bz, xz, zl := SAMPLE_BZ2_JSON, SAMPLE_XZ_JSON, SAMPLE_ZLIB_JSON
	lz4_b := compress_test_bytes(t, .Lz4, transmute([]u8)string(`{"n":42}` + "\n")); defer delete(lz4_b)
	zst_b := compress_test_bytes(t, .Zstd, transmute([]u8)string(`{"n":42}` + "\n")); defer delete(zst_b)
	zst_skip := make([dynamic]u8); defer delete(zst_skip)
	append(&zst_skip, 0x50, 0x2A, 0x4D, 0x18, 32, 0, 0, 0)
	for _ in 0 ..< 32 { append(&zst_skip, 's') }
	append(&zst_skip, ..zst_b)
	u16 := [?]u8{0xFF, 0xFE, '{', 0, '"', 0, 'n', 0, '"', 0, ':', 0, '7', 0, '}', 0}

	FILT :: `select(length == 2 and .[0] == ["n"]) | .[1]`
	Stream_Codec :: struct { label: string, args: []string, data: []u8, want: string }
	for sc in ([6]Stream_Codec{
		{"bz2", {"--stream", "-c", FILT}, bz[:], "42\n"},
		{"xz", {"--stream", "-c", FILT}, xz[:], "42\n"},
		{"zlib", {"--stream", "--decompress", "zlib", "-c", FILT}, zl[:], "42\n"},
		{"lz4", {"--stream", "-c", FILT}, lz4_b, "42\n"},
		{"zstd skippable", {"--stream", "-c", FILT}, zst_skip[:], "42\n"},
		{"utf-16le", {"--stream", "-c", FILT}, u16[:], "7\n"},
	}) {
		r := invoke(sc.args, sc.data); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "--stream %s failed: %s", sc.label, r.stderr)
		testing.expect_value(t, r.stdout, sc.want)
	}
}

@(test)
stream_multi_skippable_pipe_and_file_probe :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a Zstd stream preceded by 3 consecutive skippable frames: 64 KiB, 1 KiB, and 0 B.
	zst_b := compress_test_bytes(t, .Zstd, transmute([]u8)string(`{"n":42}` + "\n")); defer delete(zst_b)

	payload := make([dynamic]u8); defer delete(payload)
	append(&payload, 0x50, 0x2A, 0x4D, 0x18, 0x00, 0x00, 0x01, 0x00) // 65536 B
	for _ in 0 ..< 65536 { append(&payload, 'a') }
	append(&payload, 0x51, 0x2A, 0x4D, 0x18, 0x00, 0x04, 0x00, 0x00) // 1024 B
	for _ in 0 ..< 1024 { append(&payload, 'b') }
	append(&payload, 0x5F, 0x2A, 0x4D, 0x18, 0x00, 0x00, 0x00, 0x00) // 0 B
	append(&payload, ..zst_b)

	// Feed via a real pipe in 1024-byte chunks to exercise multi-chunk probing across skippable frames.
	{
		r := invoke_pipe_stdin(t, {"--stream", "-c", `select(length == 2 and .[0] == ["n"]) | .[1]`}, payload[:], chunk_size = 1024)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "chunked pipe multi-skippable --stream failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, "42\n")
	}

	// Verify file probing (`fmt -i`) also walks past >=64 KiB + consecutive skippable frames.
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	f := write_tmp_file(t, dir, "multi_skip.json", payload[:]); defer delete(f)
	rip := invoke({"fmt", "-i", f}); defer run_out_destroy(&rip)
	testing.expect(t, rip.code != 0, "expected fmt -i without --compress to refuse skippable-framed zstd file")
}

@(test)
piped_stdin_tabular_refusal_csv_header_and_stderr_flush :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `--to csv`/`tsv` with piped stdin and file input exits 5 on refusal with zero partial row bytes.
	BAD_ROW :: `{"a":1,"h":[1,2]}`
	bad_file := write_tmp_file(t, dir, "bad_row.json", transmute([]u8)string(BAD_ROW + "\n")); defer delete(bad_file)

	for fmt_name in ([2]string{"csv", "tsv"}) {
		rp := invoke_pipe_stdin(t, {"--to", fmt_name, "."}, transmute([]u8)string(BAD_ROW)); defer run_out_destroy(&rp)
		testing.expectf(t, rp.code == 5, "piped --to %s: code=%d stdout=%q stderr=%q", fmt_name, rp.code, rp.stdout, rp.stderr)
		testing.expectf(t, rp.stdout == "", "piped --to %s leaked partial row: %q", fmt_name, rp.stdout)
		testing.expect(t, len(rp.stderr) > 0, "expected error message on stderr")

		rf := invoke({"--to", fmt_name, ".", bad_file}); defer run_out_destroy(&rf)
		testing.expectf(t, rf.code == 5, "file --to %s: code=%d stdout=%q stderr=%q", fmt_name, rf.code, rf.stdout, rf.stderr)
		testing.expectf(t, rf.stdout == "", "file --to %s leaked partial row: %q", fmt_name, rf.stdout)
		testing.expect(t, len(rf.stderr) > 0, "expected error message on stderr")

		two_rows := "{\"a\":1,\"b\":2}\n{\"a\":3,\"b\":[4,5]}\n"
		r2p := invoke_pipe_stdin(t, {"--to", fmt_name, "."}, transmute([]u8)two_rows); defer run_out_destroy(&r2p)
		testing.expectf(t, r2p.code == 5, "piped 2-row --to %s: code=%d stdout=%q", fmt_name, r2p.code, r2p.stdout)
		testing.expectf(t, !strings.contains(r2p.stdout, "3,"), "piped 2-row --to %s leaked partial row 2: %q", fmt_name, r2p.stdout)
		testing.expectf(t, !strings.contains(r2p.stdout, "3\t"), "piped 2-row --to %s leaked partial row 2: %q", fmt_name, r2p.stdout)
	}

	// 2. CSV duplicate-header refusal on piped stdin reports line 1 (header), not the data row.
	rcsv_dup := invoke_pipe_stdin(t, {"--from", "csv", "--dups", "refuse", "."}, transmute([]u8)string("a,a\n1,2\n")); defer run_out_destroy(&rcsv_dup)
	testing.expect_value(t, rcsv_dup.code, 5)
	testing.expect(t, strings.contains(rcsv_dup.stderr, "<stdin>:1:3:"), rcsv_dup.stderr)
	testing.expect(t, strings.contains(rcsv_dup.stderr, "a,a"), rcsv_dup.stderr)

	rcsv_hdr_only := invoke_pipe_stdin(t, {"--from", "csv", "--dups", "refuse", "."}, transmute([]u8)string("a,a\n")); defer run_out_destroy(&rcsv_hdr_only)
	testing.expect_value(t, rcsv_hdr_only.code, 5)
	testing.expect(t, strings.contains(rcsv_hdr_only.stderr, "<stdin>:1:3:"), rcsv_hdr_only.stderr)

	// 3. `stderr_file_writer` does not advertise `.Flush` (avoiding fsync on stderr).
	sw := cli.stderr_file_writer(os.stderr)
	_, has_flush := io.to_flusher(sw)
	testing.expect(t, !has_flush, "stderr_file_writer must not expose .Flush (fsync)")
}

@(test)
stream_dups_refuse_and_stream_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. JSON `--stream --dups refuse` rejects duplicate keys with exit 5.
	expect_cli(t, {"--stream", "--dups", "refuse", "-c", "."}, stdin_text = `{"a":1,"a":2}`, want_code = 5, stderr_contains = "Duplicate key")

	// Nested object duplicate key is also refused; sibling objects with same key name are allowed.
	expect_cli(t, {"--stream", "--dups", "refuse", "-c", "."}, stdin_text = `[{"a":1},{"a":2}]`)

	expect_cli(t, {"--stream", "--dups", "refuse", "-c", "."}, stdin_text = `{"x":{"k":1,"k":2}}`, want_code = 5, stderr_contains = "Duplicate key")

	// 2. JSON `--stream --stream-errors --dups refuse` emits an error event and resyncs on the next line.
	r2 := invoke_str({"--stream", "--stream-errors", "--dups", "refuse", "-c", "."}, "{\"a\":1,\"a\":2}\n{\"b\":3}\n"); defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 0)
	testing.expect(t, strings.contains(r2.stdout, "Duplicate key"), r2.stdout)
	testing.expect(t, strings.contains(r2.stdout, `[["b"],3]`), r2.stdout)

	// 3. Multi-doc YAML `--stream --stream-errors --dups refuse` emits stream error instead of hard-exiting.
	r3 := invoke_str({"--from", "yaml", "--stream", "--stream-errors", "--dups", "refuse", "-c", "."}, "a: 1\na: 2\n---\nb: 3\n"); defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 0)
	testing.expect(t, strings.contains(r3.stdout, "Duplicate key"), r3.stdout)
	testing.expect(t, strings.contains(r3.stdout, `[["b"],3]`), r3.stdout)
}

@(test)
stream_errors_all_corrupt_exit_status :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Err_Case :: struct {
		args:        []string,
		input:       string,
		want_code:   int,
		want_stdout: Maybe(string),
		out_sub1:    string,
		out_sub2:    string,
		err_sub:     string,
	}
	for ec in ([?]Err_Case{
		{{"--stream-errors", "-c", "."}, "x", 5, nil, "Invalid numeric literal", "", ""},
		{{"--stream", "--stream-errors", "-c", "."}, "x", 5, nil, "Invalid numeric literal", "", ""},
		{{"--stream", "--stream-errors", "-s", "-c", "."}, "x", 5, nil, "Invalid numeric literal", "", ""},
		{{"--stream", "--stream-errors", "-c", "."}, "[1,x]", 0, nil, `[[0],1]`, "Invalid numeric literal", ""},
		{{"--stream", "--stream-errors", "-c", "."}, "", 0, "", "", "", ""},
		{{"--from", "yaml", "--stream", "--stream-errors", "--dups", "refuse", "-c", "."}, "a: 1\na: 2\n", 5, nil, "Duplicate key", "", ""},
		{{"--from", "ndjson", "--stream-errors", "-c", "."}, "{\"a\":1}\nxx\n{\"a\":2}\n", 0, nil, `[["a"],1]`, "Invalid numeric literal", ""},
		{{"--stream", "--stream-errors", "--skip-bad", "-c", "."}, "x", 2, nil, "", "", "cannot be combined with --skip-bad"},
		{{"--seq", "--stream", "--stream-errors", "-c", "."}, "\x1e{\"a\":1}\n{\"a\":2}\n", 0, nil, `[["a"],1]`, "", ""},
	}) {
		r := invoke_str(ec.args, ec.input); defer run_out_destroy(&r)
		testing.expectf(t, r.code == ec.want_code, "args=%v code=%d want=%d stderr=%q", ec.args, r.code, ec.want_code, r.stderr)
		if ws, ok := ec.want_stdout.?; ok { testing.expect_value(t, r.stdout, ws) }
		if ec.out_sub1 != "" { testing.expect(t, strings.contains(r.stdout, ec.out_sub1), r.stdout) }
		if ec.out_sub2 != "" { testing.expect(t, strings.contains(r.stdout, ec.out_sub2), r.stdout) }
		if ec.err_sub != "" { testing.expect(t, strings.contains(r.stderr, ec.err_sub), r.stderr) }
	}
}

@(test)
cli_seq_pipe_prefix_recovery_tail_offset_and_rec_no :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	qpath := join_path(t, dir, "seq_q.jsonl"); defer delete(qpath)

	// Record 1 has a valid leading value `{"a":1}` followed by a malformed tail `{bad` on line 2,
	// followed by a second clean RS record `{"a":2}`. Prefix recovery with `--skip-bad --quarantine`
	// must emit `1`, report the tail fault at line 2 (not line 1) with record=2, and then emit `2`.
	in_bytes := transmute([]u8)string("\x1e{\"a\":1}\n{bad\x1e{\"a\":2}\n")
	r := invoke_pipe_stdin(t, {"--seq", "--skip-bad", "--quarantine", qpath, "-c", ".a"}, in_bytes)
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 5)
	testing.expect(t, strings.contains(r.stdout, "\x1e1\n"), r.stdout)
	testing.expect(t, strings.contains(r.stdout, "\x1e2\n"), r.stdout)
	qraw, qerr := os.read_entire_file_from_path(qpath, context.allocator); testing.expect(t, qerr == nil)
	defer delete(qraw)
	testing.expect(t, strings.contains(string(qraw), `"record":2`), string(qraw))
	testing.expect(t, strings.contains(string(qraw), `<stdin>:2:`), string(qraw))
	testing.expect(t, strings.contains(r.stderr, `<stdin>:2:`), r.stderr)
}

@(test)
cli_binary_stream_queries_emit_exact_records :: proc(t: ^testing.T) {
	testkit.deadline(t)

	for tc in ([?]struct {
		args: []string,
		src:  []u8,
		want: []u8,
	}{
		{{"--from", "cbor", "--to", "cbor", "."}, {0x01, 0x02, 0x03}, {0x01, 0x02, 0x03}},
		{{"--from", "cbor", "--to", "cbor", "if . == 3 then . else empty end"}, {0x01, 0x02, 0x03}, {0x03}},
		{{"--from", "cbor", "--to", "cbor", "if . > 0 then . end"}, {0x01, 0x02, 0x03}, {0x01, 0x02, 0x03}},
		{{"--from", "cbor", "--to", "cbor", "select(.v == 3)"}, testkit.hex("a1 61 76 01 a1 61 76 02 a1 61 76 03"), testkit.hex("a1 61 76 03")},
		{{"--from", "cbor", "--to", "cbor", "."}, testkit.hex("c1 01 c1 02"), testkit.hex("c1 01 c1 02")},
		{{"--from", "cbor", "--to", "cbor", "select(. + 0 == 2)"}, testkit.hex("c1 01 c1 02"), testkit.hex("c1 02")},
		{{"--from", "cbor", "--to", "cbor:preferred", "."}, {0x18, 0x01, 0x18, 0x02}, {0x01, 0x02}},
		{{"--from", "msgpack", "--to", "msgpack", "."}, {0x01, 0x02, 0x03}, {0x01, 0x02, 0x03}},
		{{"--from", "msgpack", "--to", "msgpack", "if . == 3 then . else empty end"}, {0x01, 0x02, 0x03}, {0x03}},
		{{"--from", "msgpack", "--to", "msgpack", "if . > 0 then . end"}, {0x01, 0x02, 0x03}, {0x01, 0x02, 0x03}},
		{{"--from", "msgpack", "--to", "msgpack:compact", "."}, {0xCC, 0x01, 0xCC, 0x02}, {0x01, 0x02}},
		{{"--from", "msgpack", "--to", "msgpack", "."}, testkit.hex("d4 07 42 d6 ff 51 4b 67 b0 c7 01 09 aa"), testkit.hex("d4 07 42 d6 ff 51 4b 67 b0 c7 01 09 aa")},
	}) {
		r := invoke(tc.args, tc.src); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0 && r.stdout == string(tc.want), "%v: code=%d got=% x want=% x stderr=%s", tc.args, r.code, transmute([]u8)r.stdout, tc.want, r.stderr)
	}
}

@(test)
cli_each_default_compact_json_and_jsonc_json5_streams :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	f1 := write_tmp_str(t, dir, "a.json", `{"a": 1, "b": [2, 3]}`); defer delete(f1)
	f2 := write_tmp_str(t, dir, "b.json", `{"x": "hi"}`); defer delete(f2)

	// `--each` with default JSON forces compact single-line JSON so each `FILE:<json>` line is valid.
	re := invoke({"--each", ".", f1, f2}); defer run_out_destroy(&re)
	testing.expect_value(t, re.code, 0)
	want_each := fmt.tprintf("%s:{{\"a\":1,\"b\":[2,3]}}\n%s:{{\"x\":\"hi\"}}\n", f1, f2)
	testing.expect_value(t, re.stdout, want_each)

	// `--each --no-filename` keeps pretty multi-line JSON.
	rnf := invoke({"--each", "--no-filename", ".", f1, f2}); defer run_out_destroy(&rnf)
	testing.expect_value(t, rnf.code, 0)
	testing.expect(t, strings.contains(rnf.stdout, "{\n  \"a\": 1"), rnf.stdout)

	// `--each` with `--xpath` on XML files also produces single-line `FILE:<json>`.
	x1 := write_tmp_str(t, dir, "x1.xml", `<r><item a="1">one</item></r>`); defer delete(x1)
	x2 := write_tmp_str(t, dir, "x2.xml", `<r><item a="2">two</item></r>`); defer delete(x2)
	rx := invoke({"--each", "--xpath", "//item", x1, x2}); defer run_out_destroy(&rx)
	testing.expect_value(t, rx.code, 0)
	lines := strings.split_lines(strings.trim_suffix(rx.stdout, "\n")); defer delete(lines)
	testing.expect_value(t, len(lines), 2)
	testing.expect(t, strings.has_prefix(lines[0], fmt.tprintf("%s:", x1)), rx.stdout)
	testing.expect(t, strings.has_prefix(lines[1], fmt.tprintf("%s:", x2)), rx.stdout)

	// Multi-document JSONC and JSON5 streams work coherently across check, fmt, query, and diff.
	jc := write_tmp_str(t, dir, "stream.jsonc", "/* c1 */\n{\"a\":1}\n{\"a\":2}\n"); defer delete(jc)
	jc2 := write_tmp_str(t, dir, "stream2.jsonc", "/* c1 */\n{\"a\":1}\n{\"a\":9}\n"); defer delete(jc2)
	j5 := write_tmp_str(t, dir, "stream.json5", "{a:1,}\n{a:2,}\n"); defer delete(j5)

	for p in ([2]string{jc, j5}) {
		rchk := invoke({"check", p}); defer run_out_destroy(&rchk)
		testing.expectf(t, rchk.code == 0, "check %s failed: %s", p, rchk.stderr)

		rfmt := invoke({"fmt", p}); defer run_out_destroy(&rfmt)
		testing.expectf(t, rfmt.code == 0, "fmt %s failed: %s", p, rfmt.stderr)
		testing.expect(t, strings.contains(rfmt.stdout, "1") && strings.contains(rfmt.stdout, "2"), rfmt.stdout)

		rq := invoke({".a", p}); defer run_out_destroy(&rq)
		testing.expectf(t, rq.code == 0 && rq.stdout == "1\n2\n", "query %s: code=%d out=%q err=%s", p, rq.code, rq.stdout, rq.stderr)
	}

	expect_cli(t, {"diff", jc, jc})
	expect_cli(t, {"diff", jc, jc2}, want_code = 1)

	// Comment-only JSONC/JSON5 fails non-zero across `fmt`, `check`, and `query` rather than silently succeeding with 0 records.
	for tc in ([?][]string{
		{"fmt", "--from", "jsonc"},
		{"check", "--from", "jsonc"},
		{"check", "--from", "jsonc", "--skip-bad"},
		{"check", "--from", "json5"},
		{"--from", "jsonc", "."},
		{"--from", "json5", "."},
	}) {
		rc := invoke_str(tc, "/* only a comment */\n"); defer run_out_destroy(&rc)
		testing.expectf(t, rc.code == 5, "args=%v code=%d stdout=%q stderr=%q", tc, rc.code, rc.stdout, rc.stderr)
		testing.expectf(t, strings.contains(rc.stderr, "Unfinished input"), "args=%v stderr=%q", tc, rc.stderr)
	}
}

@(test)
cli_fold_and_f3_piped_ndjson_parallel :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. jq -s structural fold: length, first, last, .[i], Count_If, invalid trailing bytes, -e, type-error fallback, --dups refuse, --max-steps.
	nd := "{\"id\":0,\"x\":2,\"s\":\"bad\"}\n{\"id\":1,\"x\":10,\"s\":\"ok\"}\n{\"id\":2,\"x\":7,\"s\":\"nope\"}\n{\"id\":3,\"x\":1,\"s\":\"ok\"}\n{\"id\":4,\"x\":9,\"s\":\"ok\"}\n"
	{
		r := invoke_str({"--explain", "-s", "length"}, nd); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "5\n")
		testing.expect(t, strings.contains(r.stderr, "route: fold (hint=fold"), r.stderr)

		r_bad := invoke_str({"-s", "first"}, "{\"a\":1}\n{bad\n"); defer run_out_destroy(&r_bad)
		testing.expect(t, r_bad.code != 0)
		testing.expect_value(t, r_bad.stdout, "")

		expect_cli(t, {"-s", "-e", "first"}, stdin_text = "", want_code = 1, want_stdout = "null\n")

		expect_cli(t, {"-s", "-e", "length"}, stdin_text = "", want_stdout = "0\n")

		r_taint := invoke_pipe_stdin(t, {"-s", "map(select(.x > 5)) | length"}, transmute([]u8)string("{\"x\":10}\n123\n"))
		defer run_out_destroy(&r_taint)
		testing.expect_value(t, r_taint.code, 5)
		testing.expect_value(t, r_taint.stdout, "")

		r_dup := invoke_str({"--dups", "refuse", "-s", "length"}, "{\"a\":1,\"a\":2}\n"); defer run_out_destroy(&r_dup)
		testing.expect(t, r_dup.code != 0)
		testing.expect_value(t, r_dup.stdout, "")

		r_steps := invoke_str({"--explain", "--max-steps", "100", "-s", "length"}, nd); defer run_out_destroy(&r_steps)
		testing.expect_value(t, r_steps.code, 0)
		testing.expect_value(t, r_steps.stdout, "5\n")
		testing.expect(t, !strings.contains(r_steps.stderr, "route: fold"), r_steps.stderr)
	}

	// 2. F3: piped NDJSON > 64 KiB with --jsonpath and --sql (order parity vs --threads 1, LIMIT/OFFSET, -e, parse error line numbers).
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 2000 {
		fmt.sbprintf(&sb, "{{\"id\":%d,\"v\":%d,\"flag\":%s,\"pad\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}}\n", i, i % 13, "true" if i % 2 == 0 else "false")
	}
	big_nd := transmute([]u8)strings.to_string(sb)
	testing.expect(t, len(big_nd) > 100_000)

	{
		rp := invoke_pipe_stdin(t, {"--from", "ndjson", "--jsonpath", "$.id"}, big_nd); defer run_out_destroy(&rp)
		rs := invoke_pipe_stdin(t, {"--threads", "1", "--from", "ndjson", "--jsonpath", "$.id"}, big_nd); defer run_out_destroy(&rs)
		testing.expect_value(t, rp.code, 0)
		testing.expect_value(t, rs.code, 0)
		testing.expect_value(t, rp.stdout, rs.stdout)

		re := invoke_pipe_stdin(t, {"-e", "--from", "ndjson", "--jsonpath", "$.flag"}, big_nd); defer run_out_destroy(&re)
		testing.expect_value(t, re.code, 1)

		rsp := invoke_pipe_stdin(t, {"-c", "--from", "ndjson", "--sql", "SELECT id, v FROM _ WHERE v > 9"}, big_nd); defer run_out_destroy(&rsp)
		rss := invoke_pipe_stdin(t, {"-c", "--threads", "1", "--from", "ndjson", "--sql", "SELECT id, v FROM _ WHERE v > 9"}, big_nd); defer run_out_destroy(&rss)
		testing.expect_value(t, rsp.code, 0)
		testing.expect_value(t, rss.code, 0)
		testing.expect_value(t, rsp.stdout, rss.stdout)

		rlp := invoke_pipe_stdin(t, {"-c", "--from", "ndjson", "--sql", "SELECT id FROM _ WHERE id >= 1500 LIMIT 3 OFFSET 2"}, big_nd); defer run_out_destroy(&rlp)
		rls := invoke_pipe_stdin(t, {"-c", "--threads", "1", "--from", "ndjson", "--sql", "SELECT id FROM _ WHERE id >= 1500 LIMIT 3 OFFSET 2"}, big_nd); defer run_out_destroy(&rls)
		testing.expect_value(t, rlp.code, 0)
		testing.expect_value(t, rls.code, 0)
		testing.expect_value(t, rlp.stdout, rls.stdout)
		testing.expect_value(t, rlp.stdout, "{\"id\":1502}\n{\"id\":1503}\n{\"id\":1504}\n")
	}
}

@(test)
cli_f2_conditional_parallel_jsonc_json5 :: proc(t: ^testing.T) {
	testkit.deadline(t)

	jc := strings.builder_make()
	defer strings.builder_destroy(&jc)
	j5 := strings.builder_make()
	defer strings.builder_destroy(&j5)
	pad := "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
	for i := 0; strings.builder_len(jc) <= engine.RECORDS_PARALLEL_FROM + 8192; i += 1 {
		status := 503 if i % 11 == 0 else 200
		fmt.sbprintf(&jc, "\x1e/* row %d */ {{\"id\":%d,\"status\":%d,\"pad\":\"%s\"}}\n", i, i, status, pad)
		fmt.sbprintf(&j5, "\x1e{{id:%d,status:%d,pad:\"%s\",}}\n", i, status, pad)
	}
	testing.expect(t, strings.builder_len(jc) > engine.RECORDS_PARALLEL_FROM)
	testing.expect(t, strings.builder_len(j5) > engine.RECORDS_PARALLEL_FROM)

	for tc in ([?]struct {
		name: string,
		src:  string,
	}{
		{"jsonc", strings.to_string(jc)},
		{"json5", strings.to_string(j5)},
	}) {
		serial := invoke_str({"--from", tc.name, "--seq", "--threads", "1", "-c", `select(.status == 503)`}, tc.src)
		defer run_out_destroy(&serial)
		parallel := invoke_str({"--from", tc.name, "--seq", "--threads", "4", "--explain", "-c", `select(.status == 503)`}, tc.src)
		defer run_out_destroy(&parallel)
		testing.expectf(t, serial.code == 0, "%s serial: code=%d stderr=%q", tc.name, serial.code, serial.stderr)
		testing.expectf(t, parallel.code == 0, "%s parallel: code=%d stderr=%q", tc.name, parallel.code, parallel.stderr)
		testing.expectf(t, parallel.stdout == serial.stdout, "%s: parallel output mismatch", tc.name)
		testing.expect(t, len(serial.stdout) > 0, tc.name)
		testing.expectf(t, strings.contains(parallel.stderr, "route: conditional_whole (hint=conditional_whole, parallel=yes"), "%s: explain=%q", tc.name, parallel.stderr)
	}
}

@(test)
cli_f4_piped_dsv_stdin_all_languages_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)

	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "id,x,flag\n")
	for i in 0 ..< 200 {
		fmt.sbprintf(&sb, "%d,%d,%s\n", i, i * 3, "true" if i % 2 == 0 else "false")
	}
	csv := transmute([]u8)strings.to_string(sb)

	// JSONPath and jq select the same cell and whole row; SQL emits the row object for `SELECT *`.
	for jp_args in ([?]struct {
		jpath: string,
		jq:    string,
		sql:   string,
	}{
		{`$`, `.`, `SELECT * FROM _`},
		{`$.x`, `.x`, `SELECT x FROM _`},
	}) {
		r_jp := invoke_pipe_stdin(t, {"--from", "csv", "-c", "--jsonpath", jp_args.jpath}, csv)
		defer run_out_destroy(&r_jp)
		r_jq := invoke_pipe_stdin(t, {"--from", "csv", "-c", jp_args.jq}, csv)
		defer run_out_destroy(&r_jq)
		r_sql := invoke_pipe_stdin(t, {"--from", "csv", "-c", "--sql", jp_args.sql}, csv)
		defer run_out_destroy(&r_sql)
		testing.expectf(t, r_jp.code == 0, "jsonpath %s: code=%d stderr=%q", jp_args.jpath, r_jp.code, r_jp.stderr)
		testing.expectf(t, r_jq.code == 0, "jq %s: code=%d stderr=%q", jp_args.jq, r_jq.code, r_jq.stderr)
		testing.expectf(t, r_sql.code == 0, "sql %s: code=%d stderr=%q", jp_args.sql, r_sql.code, r_sql.stderr)
		testing.expect_value(t, r_jp.stdout, r_jq.stdout)
		testing.expect(t, len(r_jp.stdout) > 0)
		if jp_args.jpath == `$` {
			testing.expect_value(t, r_sql.stdout, r_jq.stdout)
		}
	}
}

@(test)
cli_agnostic_special_modes_and_piped_framing :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `--jsonpath -n` (null input + `-e` exit status).
	{
		expect_cli(t, {"--jsonpath", "-n", "$"}, want_stdout = "null\n")

		expect_cli(t, {"--jsonpath", "-n", "-e", "$.a"}, want_code = 4, want_stdout = "")
	}

	// 2. `--jsonpath -s` on NDJSON, CSV, and YAML.
	{
		r_nd := invoke_str({"--from", "ndjson", "--jsonpath", "-s", "$[?@.x > 5].id"}, "{\"id\":1,\"x\":2}\n{\"id\":2,\"x\":10}\n{\"id\":3,\"x\":7}\n")
		defer run_out_destroy(&r_nd)
		testing.expectf(t, r_nd.code == 0, "jp -s ndjson: code=%d stderr=%q", r_nd.code, r_nd.stderr)
		testing.expect_value(t, r_nd.stdout, "2\n3\n")

		r_csv := invoke_str({"--from", "csv", "--infer", "--jsonpath", "-s", "$[?@.x > 5].id"}, "id,x\n1,2\n2,10\n3,7\n")
		defer run_out_destroy(&r_csv)
		testing.expectf(t, r_csv.code == 0, "jp -s csv: code=%d stderr=%q", r_csv.code, r_csv.stderr)
		testing.expect_value(t, r_csv.stdout, "2\n3\n")

		r_yaml := invoke_str({"--from", "yaml", "--jsonpath", "-s", "$[?@.x > 5].id"}, "id: 1\nx: 2\n---\nid: 2\nx: 10\n---\nid: 3\nx: 7\n")
		defer run_out_destroy(&r_yaml)
		testing.expectf(t, r_yaml.code == 0, "jp -s yaml: code=%d stderr=%q", r_yaml.code, r_yaml.stderr)
		testing.expect_value(t, r_yaml.stdout, "2\n3\n")
	}

	// 3. `--jsonpath --stream` and `--jsonpath --stream --stream-errors` on JSON & YAML.
	{
		r_js := invoke_str({"--jsonpath", "--stream", "-c", "$[1]"}, `{"a":1,"b":[2,3]}`)
		defer run_out_destroy(&r_js)
		testing.expectf(t, r_js.code == 0, "jp --stream json: code=%d stderr=%q", r_js.code, r_js.stderr)
		testing.expect_value(t, r_js.stdout, "1\n2\n3\n")

		r_ys := invoke_str({"--from", "yaml", "--jsonpath", "--stream", "-c", "$[1]"}, "a: 1\nb:\n  - 2\n  - 3\n")
		defer run_out_destroy(&r_ys)
		testing.expectf(t, r_ys.code == 0, "jp --stream yaml: code=%d stderr=%q", r_ys.code, r_ys.stderr)
		testing.expect_value(t, r_ys.stdout, "1\n2\n3\n")

		r_jse := invoke_str({"--jsonpath", "--stream", "--stream-errors", "-c", "$"}, `[1,bad]`)
		defer run_out_destroy(&r_jse)
		testing.expectf(t, r_jse.code == 0, "jp --stream-errors json: code=%d stderr=%q", r_jse.code, r_jse.stderr)
		testing.expect(t, strings.has_prefix(r_jse.stdout, "[[0],1]\n[\""), r_jse.stdout)
		testing.expect(t, strings.contains(r_jse.stdout, ",[1]]\n"), r_jse.stdout)

		r_yse := invoke_str({"--from", "yaml", "--jsonpath", "--stream", "--stream-errors", "--dups", "refuse", "-c", "$"}, "a: 1\na: 2\n---\nb: 3\n")
		defer run_out_destroy(&r_yse)
		testing.expectf(t, r_yse.code == 0, "jp --stream-errors yaml: code=%d stderr=%q", r_yse.code, r_yse.stderr)
		testing.expect(t, strings.contains(r_yse.stdout, "Duplicate key"), r_yse.stdout)
		testing.expect(t, strings.contains(r_yse.stdout, `[["b"],3]`), r_yse.stdout)
	}

	// 4. `--sql --stream` (row-streaming + pipeline aggregate + `--stream-errors`).
	{
		r_ss := invoke_str({"--sql", "--stream", "-c", "SELECT * FROM _"}, `{"a":1,"b":2}`)
		defer run_out_destroy(&r_ss)
		testing.expectf(t, r_ss.code == 0, "sql --stream select *: code=%d stderr=%q", r_ss.code, r_ss.stderr)
		testing.expect_value(t, r_ss.stdout, "{\"value\":[[\"a\"],1]}\n{\"value\":[[\"b\"],2]}\n{\"value\":[[\"b\"]]}\n")

		r_cnt := invoke_str({"--sql", "--stream", "-c", "SELECT COUNT(*) AS n FROM _"}, `{"a":1,"b":2}`)
		defer run_out_destroy(&r_cnt)
		testing.expectf(t, r_cnt.code == 0, "sql --stream count: code=%d stderr=%q", r_cnt.code, r_cnt.stderr)
		testing.expect_value(t, r_cnt.stdout, "{\"n\":3}\n")

		r_sse := invoke_str({"--sql", "--stream", "--stream-errors", "-c", "SELECT * FROM _"}, `[1,x]`)
		defer run_out_destroy(&r_sse)
		testing.expectf(t, r_sse.code == 0, "sql --stream-errors: code=%d stderr=%q", r_sse.code, r_sse.stderr)
		testing.expect(t, strings.has_prefix(r_sse.stdout, "{\"value\":[[0],1]}\n{\"value\":[\""), r_sse.stdout)
		testing.expect(t, strings.contains(r_sse.stdout, ",[1]]}\n"), r_sse.stdout)

		r_each := invoke_str({"--each", "--no-filename", "--sql", "--stream", "-c", "SELECT COUNT(*) AS n FROM _"}, `{"a":1,"b":2}`)
		defer run_out_destroy(&r_each)
		testing.expectf(t, r_each.code == 0, "each sql --stream count: code=%d stderr=%q", r_each.code, r_each.stderr)
		testing.expect_value(t, r_each.stdout, "{\"n\":3}\n")
	}

	// 5. Piped JSONC and JSON5 `.Seq` streaming.
	{
		jc_seq := "\x1e/* c1 */ {\"a\":1,}\n\x1e// c2\n{\"a\":2}\n"
		r_jc := invoke_pipe_stdin(t, {"--from", "jsonc", "--seq", "-c", ".a"}, transmute([]u8)string(jc_seq))
		defer run_out_destroy(&r_jc)
		testing.expectf(t, r_jc.code == 0, "piped jsonc --seq: code=%d stderr=%q", r_jc.code, r_jc.stderr)
		testing.expect_value(t, r_jc.stdout, "\x1e1\n\x1e2\n")

		j5_seq := "\x1e{a:10,}\n\x1e{a:20,}\n"
		r_j5 := invoke_pipe_stdin(t, {"--from", "json5", "--seq", "-c", ".a"}, transmute([]u8)string(j5_seq))
		defer run_out_destroy(&r_j5)
		testing.expectf(t, r_j5.code == 0, "piped json5 --seq: code=%d stderr=%q", r_j5.code, r_j5.stderr)
		testing.expect_value(t, r_j5.stdout, "\x1e10\n\x1e20\n")
	}

	// 6. Piped CSV streaming: `#` comments, quoted multiline fields (`""\n`), `--skip-bad`,
	//    `--to csv` header emitted ONLY ONCE across multi-batch pipe, and `--grow-header`.
	{
		csv_src := "# leading comment\na,b\n1,\"hello \"\"world\"\"\nline2\"\n# mid comment\n2,\"ok\"\n"
		r_csv := invoke_pipe_stdin(t, {"--from", "csv", "--comment", "#", "-c", "."}, transmute([]u8)string(csv_src), chunk_size = 16, chunk_delay = 2 * time.Millisecond)
		defer run_out_destroy(&r_csv)
		testing.expectf(t, r_csv.code == 0, "piped csv comments+multiline: code=%d stderr=%q", r_csv.code, r_csv.stderr)
		testing.expect_value(t, r_csv.stdout, "{\"a\":\"1\",\"b\":\"hello \\\"world\\\"\\nline2\"}\n{\"a\":\"2\",\"b\":\"ok\"}\n")

		csv_bad := "a,b\n1,2\n3,\"unclosed\n"
		r_skip := invoke_pipe_stdin(t, {"--from", "csv", "--skip-bad", "-c", "."}, transmute([]u8)string(csv_bad))
		defer run_out_destroy(&r_skip)
		testing.expect_value(t, r_skip.code, 5)
		testing.expect_value(t, r_skip.stdout, "{\"a\":\"1\",\"b\":\"2\"}\n")
		testing.expect(t, strings.contains(r_skip.stderr, "1 bad record skipped"), r_skip.stderr)

		// Multi-batch piped `--from csv --to csv`: header `a,b` must appear ONLY ONCE.
		csv_multi := "a,b\n1,2\n3,4\n5,6\n7,8\n9,10\n"
		r_to := invoke_pipe_stdin(t, {"--from", "csv", "--to", "csv", "."}, transmute([]u8)string(csv_multi), chunk_size = 10, chunk_delay = 3 * time.Millisecond)
		defer run_out_destroy(&r_to)
		testing.expectf(t, r_to.code == 0, "piped csv --to csv: code=%d stderr=%q", r_to.code, r_to.stderr)
		testing.expect_value(t, r_to.stdout, csv_multi)

		// Direct projection `--to csv` across multi-batch NDJSON pipe: header emitted ONLY ONCE.
		nd_multi := "{\"a\":1,\"b\":2}\n{\"a\":3,\"b\":4}\n{\"a\":5,\"b\":6}\n{\"a\":7,\"b\":8}\n"
		r_nd_to := invoke_pipe_stdin(t, {"--from", "ndjson", "--to", "csv", "{a, b}"}, transmute([]u8)string(nd_multi), chunk_size = 16, chunk_delay = 3 * time.Millisecond)
		defer run_out_destroy(&r_nd_to)
		testing.expectf(t, r_nd_to.code == 0, "piped ndjson --to csv: code=%d stderr=%q", r_nd_to.code, r_nd_to.stderr)
		testing.expect_value(t, r_nd_to.stdout, "a,b\n1,2\n3,4\n5,6\n7,8\n")

		// `--grow-header` on piped NDJSON across multiple chunks merges late columns cleanly.
		nd_grow := "{\"a\":1}\n{\"a\":2,\"b\":3}\n{\"a\":4,\"c\":5}\n"
		r_grow := invoke_pipe_stdin(t, {"--from", "ndjson", "--to", "csv", "--grow-header", "."}, transmute([]u8)string(nd_grow), chunk_size = 10, chunk_delay = 3 * time.Millisecond)
		defer run_out_destroy(&r_grow)
		testing.expectf(t, r_grow.code == 0, "piped --grow-header: code=%d stderr=%q", r_grow.code, r_grow.stderr)
		testing.expect_value(t, r_grow.stdout, "a,b,c\n1,,\n2,3,\n4,,5\n")
	}

	// 7. Regression coverage for piped `.Json_Values`, `--each --sql`, SQL `--stream` early stop,
	//    CSV `--skip-bad` header parity, mid-stream BOM, and piped CSV `--dups first`.
	{
		// Piped JSON values `input_line_number` stays 1, 2, 3.
		r_ln := invoke_pipe_stdin(t, {"input_line_number"}, transmute([]u8)string("1\n2\n3\n"))
		defer run_out_destroy(&r_ln)
		testing.expectf(t, r_ln.code == 0, "piped input_line_number: code=%d stderr=%q", r_ln.code, r_ln.stderr)
		testing.expect_value(t, r_ln.stdout, "1\n2\n3\n")

		// Piped JSON values with `--skip-bad` on `.Projection_Direct` (`.a`) skips corrupt record.
		r_sb := invoke_pipe_stdin(t, {"--skip-bad", "-c", ".a"}, transmute([]u8)string("{\"a\":1,}\n{\"a\":2}\n"))
		defer run_out_destroy(&r_sb)
		testing.expect_value(t, r_sb.code, 5)
		testing.expect_value(t, r_sb.stdout, "2\n")
		testing.expect(t, strings.contains(r_sb.stderr, "1 bad record skipped"), r_sb.stderr)

		// `--each --sql 'SELECT 1 AS x'` executes without blocking on stdin.
		r_esql := invoke({"--each", "-c", "--sql", "SELECT 1 AS x"})
		defer run_out_destroy(&r_esql)
		testing.expectf(t, r_esql.code == 0, "--each --sql SELECT 1: code=%d stderr=%q", r_esql.code, r_esql.stderr)
		testing.expect_value(t, r_esql.stdout, "{\"x\":1}\n")

		// `--sql --stream -e 'SELECT * FROM _ LIMIT 0'` exits 4 (empty under `-e`).
		r_lim0 := invoke_str({"--sql", "--stream", "-e", "SELECT * FROM _ LIMIT 0"}, `{"a":1,"b":2}`)
		defer run_out_destroy(&r_lim0)
		testing.expectf(t, r_lim0.code == 4, "--sql --stream -e LIMIT 0: code=%d stdout=%q stderr=%q", r_lim0.code, r_lim0.stdout, r_lim0.stderr)
		testing.expect_value(t, r_lim0.stdout, "")

		// Regular CSV file vs piped CSV `--skip-bad --quarantine` report identical 1-based data record number.
		dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
		csv_bad_src := "a,b\n1,2\n3,\"unclosed\n"
		csv_bad_f := write_tmp_file(t, dir, "bad_recno.csv", transmute([]u8)string(csv_bad_src)); defer delete(csv_bad_f)
		q_f := join_path(t, dir, "q_f.jsonl"); defer delete(q_f)
		q_p := join_path(t, dir, "q_p.jsonl"); defer delete(q_p)
		r_csv_f := invoke({"--skip-bad", "--quarantine", q_f, "-c", ".", csv_bad_f}); defer run_out_destroy(&r_csv_f)
		r_csv_p := invoke_pipe_stdin(t, {"--from", "csv", "--skip-bad", "--quarantine", q_p, "-c", "."}, transmute([]u8)string(csv_bad_src)); defer run_out_destroy(&r_csv_p)
		testing.expect_value(t, r_csv_f.code, 5)
		testing.expect_value(t, r_csv_p.code, 5)
		qf_raw, qf_err := os.read_entire_file_from_path(q_f, context.allocator); testing.expect(t, qf_err == nil); defer delete(qf_raw)
		qp_raw, qp_err := os.read_entire_file_from_path(q_p, context.allocator); testing.expect(t, qp_err == nil); defer delete(qp_raw)
		testing.expect(t, strings.contains(string(qf_raw), `"record":2`), string(qf_raw))
		testing.expect(t, strings.contains(string(qp_raw), `"record":2`), string(qp_raw))

		// Double leading BOM on piped `--seq --skip-bad` is reported as a bad record rather than silently stripped.
		dbl_bom_seq := []u8{0xEF, 0xBB, 0xBF, 0xEF, 0xBB, 0xBF, 0x1E, '{', '"', 'a', '"', ':', '1', '}', '\n'}
		r_seq_bom := invoke_pipe_stdin(t, {"--seq", "--skip-bad", "-c", ".a"}, dbl_bom_seq); defer run_out_destroy(&r_seq_bom)
		testing.expect_value(t, r_seq_bom.code, 5)
		testing.expect_value(t, r_seq_bom.stdout, "\x1e1\n")
		testing.expect(t, strings.contains(r_seq_bom.stderr, "1 bad record skipped"), r_seq_bom.stderr)

		// Piped CSV `--dups first --to csv` across multiple batches emits header only once.
		csv_dup_multi := "a,a\n1,2\n3,4\n5,6\n7,8\n"
		r_dup_to := invoke_pipe_stdin(t, {"--from", "csv", "--dups", "first", "--to", "csv", "."}, transmute([]u8)string(csv_dup_multi), chunk_size = 8, chunk_delay = 3 * time.Millisecond)
		defer run_out_destroy(&r_dup_to)
		testing.expectf(t, r_dup_to.code == 0, "piped csv --dups first --to csv: code=%d stderr=%q", r_dup_to.code, r_dup_to.stderr)
		testing.expect_value(t, r_dup_to.stdout, "a\n1\n3\n5\n7\n")

		// Headerless piped CSV preserves literal mid-stream UTF-8 BOM on batch > 0.
		csv_mid_bom := []u8{'1', ',', '2', '\n', 0xEF, 0xBB, 0xBF, '3', ',', '4', '\n'}
		r_mid_bom := invoke_pipe_stdin(t, {"--from", "csv", "--no-header", "-c", "."}, csv_mid_bom, chunk_size = 4, chunk_delay = 3 * time.Millisecond)
		defer run_out_destroy(&r_mid_bom)
		testing.expectf(t, r_mid_bom.code == 0, "piped csv mid-stream BOM: code=%d stderr=%q", r_mid_bom.code, r_mid_bom.stderr)
		testing.expect_value(t, r_mid_bom.stdout, "[\"1\",\"2\"]\n[\"\uFEFF3\",\"4\"]\n")

		// G221-F01: piped JSON values `input_line_number` stays 1, 2, 3 across tiny chunks.
		r_ln_ch := invoke_pipe_stdin(t, {"input_line_number"}, transmute([]u8)string("1\n2\n3\n"), chunk_size = 1, chunk_delay = 1 * time.Millisecond); defer run_out_destroy(&r_ln_ch)
		testing.expect(t, r_ln_ch.code == 0 && r_ln_ch.stdout == "1\n2\n3\n", r_ln_ch.stdout)

		// G212-F01/F02 & G238-F01: `--seq --stream` leading 0xEF skips cleanly without Malformed BOM or `(need RS to resync)`.
		r_ef := invoke_pipe_stdin(t, {"--seq", "--stream", "--stream-errors", "-c", "."}, []u8{0xEF, 0x1E, '1', '\n', 0x1E, '{', '\n'}); defer run_out_destroy(&r_ef)
		testing.expect(t, !strings.contains(r_ef.stderr, "Malformed BOM") && !strings.contains(r_ef.stdout, "need RS to resync") && strings.contains(r_ef.stdout, "[[],1]"), r_ef.stdout)

		// G213-F02: `--stream --skip-bad` reports skipped count.
		r_ssb := invoke_pipe_stdin(t, {"--stream", "--skip-bad", "-c", "."}, transmute([]u8)string("{\"a\":1}\n{bad}\n")); defer run_out_destroy(&r_ssb)
		testing.expect(t, r_ssb.code == 5 && strings.contains(r_ssb.stderr, "bad record skipped"), r_ssb.stderr)

		// G030-F01: piped CSV lone-CR header faults instead of being masked by synthetic '\n'.
		r_lcr := invoke_pipe_stdin(t, {"--from", "csv", "."}, transmute([]u8)string("a,b\r1,2\n")); defer run_out_destroy(&r_lcr)
		testing.expect_value(t, r_lcr.code, 5)
	}
}
