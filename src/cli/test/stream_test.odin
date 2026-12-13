package cli_tests

import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "stury:cli"
import "stury:engine"
import "stury:testkit"

@(private = "package")
pipe_stdin_lock: sync.Mutex

@(private = "file")
invoke_pipe_stdin :: proc(t: ^testing.T, args: []string, input: []u8) -> Run_Out {
	sync.mutex_guard(&pipe_stdin_lock)
	r, w, perr := os.pipe()
	testing.expectf(t, perr == nil && r != nil && w != nil, "os.pipe failed: %v", perr)
	if perr != nil || r == nil || w == nil {
		return {}
	}
	for left := input; len(left) > 0; {
		n, werr := os.write(w, left)
		testing.expectf(t, werr == nil && n > 0, "pipe write failed: %v", werr)
		if werr != nil || n <= 0 { break }
		left = left[n:]
	}
	_ = os.close(w)

	prev_stdin := os.stdin
	os.stdin = r
	defer {
		os.stdin = prev_stdin
		_ = os.close(r)
	}

	ob := strings.builder_make(context.allocator)
	eb := strings.builder_make(context.allocator)
	code := cli.run_cli(args, nil, strings.to_writer(&ob), strings.to_writer(&eb), false, false, context.allocator)
	return {code = code, stdout = strings.to_string(ob), stderr = strings.to_string(eb)}
}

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
	//    non-RS leading bytes exit 2 across query/check/fmt unless `--skip-bad` (or `--stream-errors`);
	//    corrupt records AFTER a valid 0x1E still follow RFC 7464 / jq-1.8.2 semantics.
	not_seq := write_tmp_file(t, dir, "not-a-seq.json", transmute([]u8)string(`{"a":1}`)); defer delete(not_seq)
	nd_file := write_tmp_file(t, dir, "a.ndjson", transmute([]u8)string("{\"a\":1}\n{\"a\":2}\n")); defer delete(nd_file)
	mixed_seq := write_tmp_file(t, dir, "mixed.seq", transmute([]u8)string("{\"a\":1}\n\x1e{\"a\":2}\n")); defer delete(mixed_seq)
	bad_after_rs := write_tmp_file(t, dir, "bad-after-rs.seq", transmute([]u8)string("\x1e[bad\n")); defer delete(bad_after_rs)

	rq := invoke({"--seq", "-c", ".", not_seq}); defer run_out_destroy(&rq)
	testing.expect_value(t, rq.code, 2)
	testing.expect_value(t, rq.stdout, "")
	testing.expect(t, strings.contains(rq.stderr, "0x1E"), rq.stderr)

	rq_nd := invoke({"--seq", "-c", ".", nd_file}); defer run_out_destroy(&rq_nd)
	testing.expect_value(t, rq_nd.code, 2)
	testing.expect_value(t, rq_nd.stdout, "")
	testing.expect(t, strings.contains(rq_nd.stderr, "0x1E"), rq_nd.stderr)

	// `--seq --skip-bad` skips the bad leading non-RS record and processes valid framed records.
	rq_mix := invoke({"--seq", "--skip-bad", "-c", ".", mixed_seq}); defer run_out_destroy(&rq_mix)
	testing.expect_value(t, rq_mix.code, 5)
	testing.expect_value(t, rq_mix.stdout, "\x1e{\"a\":2}\n")
	testing.expect(t, strings.contains(rq_mix.stderr, "1 bad record skipped"), rq_mix.stderr)

	rq_nd_skip := invoke({"--seq", "--skip-bad", "-c", ".", nd_file}); defer run_out_destroy(&rq_nd_skip)
	testing.expect_value(t, rq_nd_skip.code, 5)
	testing.expect_value(t, rq_nd_skip.stdout, "")
	testing.expect(t, strings.contains(rq_nd_skip.stderr, "1 bad record skipped"), rq_nd_skip.stderr)

	// Corrupt record AFTER a valid leading RS still warns + exits 0 (or 4 under `-e`), while `check --seq` exits 5.
	rqe := invoke({"--seq", "-e", "-c", ".", bad_after_rs}); defer run_out_destroy(&rqe)
	testing.expect_value(t, rqe.code, 4)

	rc := invoke({"--seq", "check", not_seq}); defer run_out_destroy(&rc)
	testing.expect_value(t, rc.code, 2)
	testing.expect(t, strings.contains(rc.stderr, "0x1E"), rc.stderr)

	rc_bad := invoke({"--seq", "check", bad_after_rs}); defer run_out_destroy(&rc_bad)
	testing.expect_value(t, rc_bad.code, 5)
	testing.expect(t, strings.contains(rc_bad.stderr, "parse error"), rc_bad.stderr)

	rf_bad := invoke({"--seq", "fmt", not_seq}); defer run_out_destroy(&rf_bad)
	testing.expect_value(t, rf_bad.code, 2)
	testing.expect_value(t, rf_bad.stdout, "")

	// `--seq --stream` rejects non-RS leading bytes with exit 2, while `--stream-errors` reports them as events.
	rs_bad := invoke({"--seq", "--stream", "-c", ".", nd_file}); defer run_out_destroy(&rs_bad)
	testing.expect_value(t, rs_bad.code, 2)
	testing.expect_value(t, rs_bad.stdout, "")

	// The abandoned (non-RS) text yields only an error event and no valid
	// stream event, so the `--stream-errors` all-corrupt contract exits 5.
	rse := invoke({"--seq", "--stream-errors", "-c", ".", nd_file}); defer run_out_destroy(&rse)
	testing.expect_value(t, rse.code, 5)
	testing.expect(t, strings.contains(rse.stdout, "Unfinished abandoned text"), rse.stdout)

	// `--seq` rejects non-JSON `--to` formats at argument validation time (exit 2), while allowing `--to json` / `--to json-seq`.
	r_yaml := invoke_str({"--seq", "--to", "yaml", "."}, "\x1e{\"a\":1}\n"); defer run_out_destroy(&r_yaml)
	testing.expect_value(t, r_yaml.code, 2)
	testing.expect(t, strings.contains(r_yaml.stderr, "--seq"), r_yaml.stderr)

	r_toml := invoke_str({"--seq", "--to", "toml", "."}, "\x1e{\"a\":1}\n"); defer run_out_destroy(&r_toml)
	testing.expect_value(t, r_toml.code, 2)

	r_nd := invoke_str({"--seq", "--to", "ndjson", "."}, "\x1e{\"a\":1}\n"); defer run_out_destroy(&r_nd)
	testing.expect_value(t, r_nd.code, 2)

	r_json := invoke_str({"--seq", "--to", "json", "-c", "."}, "\x1e{\"a\":1}\n"); defer run_out_destroy(&r_json)
	testing.expect_value(t, r_json.code, 0)
	testing.expect_value(t, r_json.stdout, "\x1e{\"a\":1}\n")

	r_jseq := invoke_str({"--seq", "--to", "json-seq", "-c", "."}, "\x1e{\"a\":1}\n"); defer run_out_destroy(&r_jseq)
	testing.expect_value(t, r_jseq.code, 0)
	testing.expect_value(t, r_jseq.stdout, "\x1e{\"a\":1}\n")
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
	r_nums := invoke_str({"--seq", "-c", "."}, "\x1e1 2\n"); defer run_out_destroy(&r_nums)
	testing.expect_value(t, r_nums.code, 0)
	testing.expect_value(t, r_nums.stdout, "\x1e1\n\x1e2\n")
	r_nums_pipe := invoke_pipe_stdin(t, {"--seq", "-c", "."}, transmute([]u8)string("\x1e1 2\n")); defer run_out_destroy(&r_nums_pipe)
	testing.expect_value(t, r_nums_pipe.code, 0)
	testing.expect_value(t, r_nums_pipe.stdout, "\x1e1\n\x1e2\n")

	// Maximal-munch scalars are not split into two values.
	r_tf := invoke_str({"--seq", "-c", "."}, "\x1etruefalse\n"); defer run_out_destroy(&r_tf)
	testing.expect_value(t, r_tf.code, 0)
	testing.expect_value(t, r_tf.stdout, "")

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
	rs1 := invoke_str({"-c", "--stream", "."}, `[1,2,x]`); defer run_out_destroy(&rs1)
	testing.expect_value(t, rs1.code, 5)
	testing.expect_value(t, rs1.stdout, "[[0],1]\n[[1],2]\n")

	// `--stream-errors` reports error with exact path and exits 0.
	rs2 := invoke_str({"-c", "--stream-errors", "."}, `[1,x]`); defer run_out_destroy(&rs2)
	testing.expect_value(t, rs2.code, 0)
	testing.expect(t, strings.has_prefix(rs2.stdout, "[[0],1]\n[\""), rs2.stdout)
	testing.expect(t, strings.contains(rs2.stdout, ",[1]]\n"), rs2.stdout)

	// Preserves duplicate keys in `--stream`.
	rs3 := invoke_str({"-c", "--stream", "."}, `{"a":1,"a":2}`); defer run_out_destroy(&rs3)
	testing.expect_value(t, rs3.code, 0)
	testing.expect_value(t, rs3.stdout, "[[\"a\"],1]\n[[\"a\"],2]\n[[\"a\"]]\n")

	// `--stream` works on CSV and TOML inputs.
	rsc := invoke_str({"--from", "csv", "-c", "--stream", "."}, "a,b\n1,2\n"); defer run_out_destroy(&rsc)
	testing.expect_value(t, rsc.code, 0)
	testing.expect(t, strings.contains(rsc.stdout, `[["a"],"1"]`), rsc.stdout)

	rst := invoke_str({"--from", "toml", "-c", "--stream", "."}, "a = 1\n"); defer run_out_destroy(&rst)
	testing.expect_value(t, rst.code, 0)
	testing.expect(t, strings.contains(rst.stdout, `[["a"],1]`), rst.stdout)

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
	ra := invoke_str({"-c", "--stream", "if length == 2 then .[1] += 1 else . end"}, "[123456789012345678901]"); defer run_out_destroy(&ra)
	testing.expect_value(t, ra.code, 0)
	testing.expect_value(t, ra.stdout, "[[0],123456789012345678902]\n[[0]]\n")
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

	// `--stream-errors` surfaces invalid UTF-8 / lone surrogate as error events.
	rse := invoke_str({"--stream-errors", "-c", "."}, "\"\\uD800\"\n1\n"); defer run_out_destroy(&rse)
	testing.expect_value(t, rse.code, 0)
	testing.expect(t, strings.contains(rse.stdout, "Invalid escape"), rse.stdout)
	testing.expect(t, strings.contains(rse.stdout, "[[],1]\n"), rse.stdout)
}

@(test)
stream_all_codecs_and_bom :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `--stream` routes through `byte_stream_decompress_if_needed` across codecs, skippable Zstd frames, and UTF-16LE BOM.
	bz := SAMPLE_BZ2_JSON
	rbz := invoke({"--stream", "-c", "select(length == 2 and .[0] == [\"n\"]) | .[1]"}, bz[:]); defer run_out_destroy(&rbz)
	testing.expectf(t, rbz.code == 0, "--stream bz2 failed: %s", rbz.stderr)
	testing.expect_value(t, rbz.stdout, "42\n")

	xz := SAMPLE_XZ_JSON
	rxz := invoke({"--stream", "-c", "select(length == 2 and .[0] == [\"n\"]) | .[1]"}, xz[:]); defer run_out_destroy(&rxz)
	testing.expectf(t, rxz.code == 0, "--stream xz failed: %s", rxz.stderr)
	testing.expect_value(t, rxz.stdout, "42\n")

	zl := SAMPLE_ZLIB_JSON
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

@(test)
stream_multi_skippable_pipe_and_file_probe :: proc(t: ^testing.T) {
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
	r1 := invoke_str({"--stream", "--dups", "refuse", "-c", "."}, `{"a":1,"a":2}`); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 5)
	testing.expect(t, strings.contains(r1.stderr, "Duplicate key"), r1.stderr)

	// Nested object duplicate key is also refused; sibling objects with same key name are allowed.
	r_ok := invoke_str({"--stream", "--dups", "refuse", "-c", "."}, `[{"a":1},{"a":2}]`); defer run_out_destroy(&r_ok)
	testing.expect_value(t, r_ok.code, 0)

	r_nested := invoke_str({"--stream", "--dups", "refuse", "-c", "."}, `{"x":{"k":1,"k":2}}`); defer run_out_destroy(&r_nested)
	testing.expect_value(t, r_nested.code, 5)
	testing.expect(t, strings.contains(r_nested.stderr, "Duplicate key"), r_nested.stderr)

	// 2. JSON `--stream-errors --dups refuse` emits an error event and resyncs on the next line.
	r2 := invoke_str({"--stream-errors", "--dups", "refuse", "-c", "."}, "{\"a\":1,\"a\":2}\n{\"b\":3}\n"); defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 0)
	testing.expect(t, strings.contains(r2.stdout, "Duplicate key"), r2.stdout)
	testing.expect(t, strings.contains(r2.stdout, `[["b"],3]`), r2.stdout)

	// 3. Multi-doc YAML `--stream-errors --dups refuse` emits stream error instead of hard-exiting.
	r3 := invoke_str({"--from", "yaml", "--stream-errors", "--dups", "refuse", "-c", "."}, "a: 1\na: 2\n---\nb: 3\n"); defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 0)
	testing.expect(t, strings.contains(r3.stdout, "Duplicate key"), r3.stdout)
	testing.expect(t, strings.contains(r3.stdout, `[["b"],3]`), r3.stdout)
}

@(test)
stream_errors_all_corrupt_exit_status :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. All-corrupt input emits only error events and exits 5 (standalone
	// `--stream-errors` implies `--stream` on non-framed input).
	for args in ([2][]string{
		{"--stream-errors", "-c", "."},
		{"--stream", "--stream-errors", "-c", "."},
	}) {
		r := invoke_str(args, "x"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stdout, "Invalid numeric literal"), r.stdout)
	}

	// 2. Slurped all-corrupt input also exits 5.
	rslurp := invoke_str({"--stream-errors", "-s", "-c", "."}, "x"); defer run_out_destroy(&rslurp)
	testing.expect_value(t, rslurp.code, 5)
	testing.expect(t, strings.contains(rslurp.stdout, "Invalid numeric literal"), rslurp.stdout)

	// 3. Mixed valid + error input keeps the jq-compatible exit 0.
	rmix := invoke_str({"--stream-errors", "-c", "."}, "[1,x]"); defer run_out_destroy(&rmix)
	testing.expect_value(t, rmix.code, 0)
	testing.expect(t, strings.contains(rmix.stdout, `[[0],1]`), rmix.stdout)
	testing.expect(t, strings.contains(rmix.stdout, "Invalid numeric literal"), rmix.stdout)

	// 4. Empty input is not an error.
	rempty := invoke_str({"--stream-errors", "-c", "."}, ""); defer run_out_destroy(&rempty)
	testing.expect_value(t, rempty.code, 0)
	testing.expect_value(t, rempty.stdout, "")

	// 5. Single-document YAML with only a duplicate-key error exits 5.
	ryaml := invoke_str({"--from", "yaml", "--stream-errors", "--dups", "refuse", "-c", "."}, "a: 1\na: 2\n"); defer run_out_destroy(&ryaml)
	testing.expect_value(t, ryaml.code, 5)
	testing.expect(t, strings.contains(ryaml.stdout, "Duplicate key"), ryaml.stdout)

	// 6. Standalone `--stream-errors --skip-bad` on framed NDJSON keeps its
	// exit-5-on-any-bad-record in-band contract.
	rnd := invoke_str({"--from", "ndjson", "--stream-errors", "-c", "."}, "{\"a\":1}\nxx\n{\"a\":2}\n"); defer run_out_destroy(&rnd)
	testing.expect_value(t, rnd.code, 5)
	testing.expect(t, strings.contains(rnd.stdout, "\"record\":2"), rnd.stdout)

	// 7. `--stream --stream-errors --skip-bad` remains a usage conflict.
	rconf := invoke_str({"--stream", "--stream-errors", "--skip-bad", "-c", "."}, "x"); defer run_out_destroy(&rconf)
	testing.expect_value(t, rconf.code, 2)
	testing.expect(t, strings.contains(rconf.stderr, "cannot be combined with --skip-bad"), rconf.stderr)

	// 8. `--seq --stream-errors` with a valid record before abandoned text
	// keeps exit 0 (at least one valid stream event was seen).
	rseq := invoke_str({"--seq", "--stream-errors", "-c", "."}, "\x1e{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&rseq)
	testing.expect_value(t, rseq.code, 0)
	testing.expect(t, strings.contains(rseq.stdout, `[["a"],1]`), rseq.stdout)
}

@(test)
cli_seq_pipe_prefix_recovery_tail_offset_and_rec_no :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Record 1 has a valid leading value `{"a":1}` followed by a malformed tail `{bad` on line 2,
	// followed by a second clean RS record `{"a":2}`. Prefix recovery with `--skip-bad --stream-errors`
	// must emit `1`, report the tail fault at line 2 (not line 1) with record=2, and then emit `2`.
	in_bytes := transmute([]u8)string("\x1e{\"a\":1}\n{bad\x1e{\"a\":2}\n")
	r := invoke_pipe_stdin_async(t, {"--seq", "--skip-bad", "--stream-errors", "-c", ".a"}, in_bytes)
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 5)
	testing.expect(t, strings.contains(r.stdout, "\x1e1\n"), r.stdout)
	testing.expect(t, strings.contains(r.stdout, "\x1e2\n"), r.stdout)
	testing.expect(t, strings.contains(r.stdout, `"record":2`), r.stdout)
	testing.expect(t, strings.contains(r.stdout, `<stdin>:2:`), r.stdout)
	testing.expect(t, strings.contains(r.stderr, `<stdin>:2:`), r.stderr)
}
