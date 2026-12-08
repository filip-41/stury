package cli_tests

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:cli"
import "stury:testkit"

@(private = "file")
invoke_tty_review :: proc(args: []string, stdin_bytes: Maybe([]u8) = nil, stderr_tty := false, alloc := context.allocator) -> Run_Out {
	ob := strings.builder_make(alloc)
	eb := strings.builder_make(alloc)
	code := cli.run_cli(args, stdin_bytes, strings.to_writer(&ob), strings.to_writer(&eb), alloc = alloc, stderr_is_tty = stderr_tty)
	return {code = code, stdout = strings.to_string(ob), stderr = strings.to_string(eb)}
}

@(test)
cli_review_tty_hint_tabular_csv_tsv :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Previously panicked with OOB index on `NO_NODE` when scanning CSV/TSV header-keyed row objects.
	csv_in := transmute([]u8)string("user,role\nalice,admin\n")
	r_csv_tty := invoke_tty_review({"--from", "csv", ".usre"}, csv_in, stderr_tty = true)
	defer run_out_destroy(&r_csv_tty)
	testing.expect_value(t, r_csv_tty.code, 0)
	testing.expect_value(t, r_csv_tty.stdout, "null\n")
	testing.expect(t, strings.contains(r_csv_tty.stderr, `did you mean ".user"`), r_csv_tty.stderr)

	r_csv_pipe := invoke_tty_review({"--from", "csv", ".usre"}, csv_in, stderr_tty = false)
	defer run_out_destroy(&r_csv_pipe)
	testing.expect_value(t, r_csv_pipe.code, 0)
	testing.expect_value(t, r_csv_pipe.stderr, "")

	tsv_in := transmute([]u8)string("user\trole\nalice\tadmin\n")
	r_tsv_tty := invoke_tty_review({"--from", "tsv", ".rol"}, tsv_in, stderr_tty = true)
	defer run_out_destroy(&r_tsv_tty)
	testing.expect_value(t, r_tsv_tty.code, 0)
	testing.expect_value(t, r_tsv_tty.stdout, "null\n")
	testing.expect(t, strings.contains(r_tsv_tty.stderr, `did you mean ".role"`), r_tsv_tty.stderr)
}

@(test)
cli_review_glob_match_no_exponential_backtracking :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Adversarial multi-star and multi-globstar patterns must finish in microseconds (O(|p|*|s|)), never O(2^n).
	t0 := time.tick_now()
	testing.expect(t, !cli.glob_match("*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", false))
	testing.expect(t, !cli.glob_match("**/a/**/a/**/a/**/a/**/a/**/a/**/a/**/a/**/b", "a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/c", false))
	testing.expect(t, !cli.glob_match("**/**/**/**/**/**/**/**/**/x*x*x*x*x*y", "x/x/x/x/x/x/x/x/x/xxxxxxxxxxxxxxxxxxxxxxxx", false))
	elapsed := time.tick_since(t0)
	testing.expectf(t, elapsed < 200 * time.Millisecond, "adversarial glob_match took too long: %v", elapsed)

	// Tricky multi-segment + single-segment wildcard combinations.
	testing.expect(t, cli.glob_match("**/a*b/c*d", "a1b/c2x/a3b/c4d", false))
	testing.expect(t, cli.glob_match("a/**/b*c/d", "a/b1c/x/b2c/d", false))
	testing.expect(t, cli.glob_match("**/a*b/c", "a1b2b/c", false))
	testing.expect(t, cli.glob_match("a/*/**/b", "a/x/y/b", false))
	testing.expect(t, !cli.glob_match("*a", "a/a", false))
	testing.expect(t, !cli.glob_match("a/*", "a/b/c", false))
}

@(test)
cli_review_each_parallel_yaml_deterministic :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	files := make([dynamic]string, 0, 6)
	defer {
		for p in files { delete(p) }
		delete(files)
	}
	for i in 0 ..< 6 {
		name := fmt.aprintf("f%d.json", i); defer delete(name)
		body := fmt.aprintf(`{{"id":%d,"k":"v%d"}}`, i, i); defer delete(body)
		append(&files, write_tmp_file(t, dir, name, transmute([]u8)body))
	}

	args1 := make([dynamic]string, 0, 14); defer delete(args1)
	append(&args1, "--threads", "1", "--each", "--no-filename", "--to", "yaml", ".")
	append(&args1, ..files[:])
	r1 := invoke(args1[:]); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect(t, !strings.has_prefix(r1.stdout, "---\n"), r1.stdout)

	args4 := make([dynamic]string, 0, 14); defer delete(args4)
	append(&args4, "--threads", "4", "--each", "--no-filename", "--to", "yaml", ".")
	append(&args4, ..files[:])
	for _ in 0 ..< 5 {
		r4 := invoke(args4[:]); defer run_out_destroy(&r4)
		testing.expect_value(t, r4.code, 0)
		testing.expect_value(t, r4.stdout, r1.stdout)
	}
}

@(test)
cli_review_seq_chunk_boundary_rs_collapse :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Place consecutive RS (0x1e) bytes straddling the 65536-byte read chunk boundary:
	// byte 65535 = 0x1e, byte 65536 = 0x1e, followed by `{"ok":true}\n`.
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

	// Direct `Byte_Stream` check: exercises the exact 65536-byte `byte_stream_fill` boundary in `byte_stream_next_delim_span`.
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

		// Second span must collapse the chunk-straddling `0x1e, 0x1e` pair and return `{"ok":true}\n` (never empty `""`).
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
}

@(test)
cli_review_stream_bulk_ascii_strings_and_snippets :: proc(t: ^testing.T) {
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

	// 2. Parse error immediately after a >300-byte ASCII string must still report exact line, col, and caret snippet.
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
