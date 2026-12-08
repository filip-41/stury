package cli_tests

import "core:os"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:testkit"

@(test)
unified_diff_unit_hunks_context_and_eof :: proc(t: ^testing.T) {
	testkit.deadline(t)

	run_udiff :: proc(display, old_s, new_s: string, binary := false) -> string {
		sb := strings.builder_make()
		sink: cli.Out_Stream
		cli.out_stream_init(&sink, strings.to_writer(&sb))
		ok := cli.write_unified_diff(&sink, display, transmute([]u8)old_s, transmute([]u8)new_s, binary, context.allocator)
		_ = cli.out_stream_flush(&sink)
		if !ok {
			strings.builder_destroy(&sb)
			return ""
		}
		return strings.to_string(sb)
	}

	// 1. Identical bytes produce empty diff.
	{
		d := run_udiff("a.json", "{\n  \"a\": 1\n}\n", "{\n  \"a\": 1\n}\n")
		defer delete(d)
		testing.expect_value(t, d, "")
	}

	// 2. Missing trailing newline is flagged with `\ No newline at end of file`.
	{
		d := run_udiff("a.json", `{"a":1}`, "{\n  \"a\": 1\n}\n")
		defer delete(d)
		want := "--- a.json\n+++ a.json\n@@ -1 +1,3 @@\n-{\"a\":1}\n\\ No newline at end of file\n+{\n+  \"a\": 1\n+}\n"
		testing.expect_value(t, d, want)
	}

	// 3. Two distant edits produce two separate hunks with 3 context lines each.
	{
		old_s := "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n"
		new_s := "1\nTWO\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\nFOURTEEN\n15\n"
		d := run_udiff("nums.txt", old_s, new_s)
		defer delete(d)
		testing.expect(t, strings.contains(d, "@@ -1,5 +1,5 @@\n 1\n-2\n+TWO\n 3\n 4\n 5\n"), d)
		testing.expect(t, strings.contains(d, "@@ -11,5 +11,5 @@\n 11\n 12\n 13\n-14\n+FOURTEEN\n 15\n"), d)
	}

	// 4. Binary files emit standard binary notice.
	{
		d := run_udiff("data.cbor", "\x01", "\x02", binary = true)
		defer delete(d)
		testing.expect_value(t, d, "Binary files data.cbor and data.cbor differ\n")
	}
}

@(test)
fmt_diff_cli_single_stdin_walk_check_and_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	wdir := join_path(t, dir, "walk"); defer delete(wdir)
	testing.expect(t, os.make_directory(wdir) == nil, "mkdir walk")

	clean_src := "{\n  \"a\": 1,\n  \"b\": 2\n}\n"
	ugly_src := "{\"a\":1,\"b\":2}\n"
	ugly2_src := "{\n  \"a\": 1,\n  \"b\":2\n}\n"

	clean_f := write_tmp_file(t, wdir, "01_clean.json", transmute([]u8)clean_src); defer delete(clean_f)
	ugly_f := write_tmp_file(t, wdir, "02_ugly.json", transmute([]u8)ugly_src); defer delete(ugly_f)
	ugly2_f := write_tmp_file(t, wdir, "03_ugly2.json", transmute([]u8)ugly2_src); defer delete(ugly2_f)

	// 1. `fmt --diff` and `fmt -d` on unformatted file: exit 0, unified diff on stdout, file untouched.
	{
		r := invoke({"fmt", "--diff", ugly_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stderr, "")
		testing.expect(t, strings.contains(r.stdout, "--- "), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "+++ "), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "@@ -1 +1,4 @@"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "-{\"a\":1,\"b\":2}\n"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "+  \"a\": 1,\n"), r.stdout)

		rd := invoke({"fmt", "-d", ugly_f}); defer run_out_destroy(&rd)
		testing.expect_value(t, rd.code, 0)
		testing.expect_value(t, rd.stdout, r.stdout)

		on_disk, rerr := os.read_entire_file(ugly_f, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(on_disk)
		testing.expect_value(t, string(on_disk), ugly_src)
	}

	// 2. `fmt --diff` on already formatted file produces empty output and exit 0.
	{
		r := invoke({"fmt", "--diff", clean_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "")
		testing.expect_value(t, r.stderr, "")
	}

	// 3. `fmt --check --diff` exits 1 on unformatted file while emitting unified diff to stdout; exits 0 on clean file.
	{
		rc_bad := invoke({"fmt", "--check", "--diff", ugly_f}); defer run_out_destroy(&rc_bad)
		testing.expect_value(t, rc_bad.code, 1)
		testing.expect(t, strings.contains(rc_bad.stdout, "@@ -1 +1,4 @@"), rc_bad.stdout)
		testing.expect(t, strings.contains(rc_bad.stderr, "is not formatted"), rc_bad.stderr)

		rc_ok := invoke({"fmt", "--check", "--diff", clean_f}); defer run_out_destroy(&rc_ok)
		testing.expect_value(t, rc_ok.code, 0)
		testing.expect_value(t, rc_ok.stdout, "")
		testing.expect_value(t, rc_ok.stderr, "")
	}

	// 4. `fmt --diff -` (stdin) emits unified diff with `<stdin>` headers.
	{
		rs := invoke_str({"fmt", "--diff", "-"}, `{"x":1,"y":2}`); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 0)
		testing.expect(t, strings.has_prefix(rs.stdout, "--- <stdin>\n+++ <stdin>\n@@ "), rs.stdout)
		testing.expect(t, strings.contains(rs.stdout, "+  \"x\": 1,\n"), rs.stdout)
	}

	// 5. Directory walk: only unformatted files emit diffs; `--check --diff` exits 1.
	{
		rw := invoke({"fmt", "--diff", wdir}); defer run_out_destroy(&rw)
		testing.expect_value(t, rw.code, 0)
		testing.expect(t, !strings.contains(rw.stdout, "01_clean.json"), rw.stdout)
		testing.expect(t, strings.contains(rw.stdout, "02_ugly.json"), rw.stdout)
		testing.expect(t, strings.contains(rw.stdout, "03_ugly2.json"), rw.stdout)

		rwc := invoke({"fmt", "--check", "--diff", wdir}); defer run_out_destroy(&rwc)
		testing.expect_value(t, rwc.code, 1)
		testing.expect_value(t, rwc.stdout, rw.stdout)
	}

	// 6. `-d` short flag also works on `edit`.
	{
		re := invoke({"edit", "-d", ".a = 99", clean_f}); defer run_out_destroy(&re)
		testing.expect_value(t, re.code, 0)
		testing.expect(t, strings.contains(re.stdout, "~ .a: 1 -> 99"), re.stdout)
	}

	// 7. Mutually exclusive / invalid combinations exit 2.
	{
		bad_cases := [?][]string{
			{"fmt", "--in-place", "--diff", ugly_f},
			{"fmt", "-i", "-d", ugly_f},
			{"edit", "--in-place", "--diff", ".a = 2", clean_f},
			{"fmt", "--check", "--diff", "--report", "sarif", ugly_f},
			{"fmt", "--check", "--diff", "--report", "json", ugly_f},
			{"fmt", "--check", "--diff", "--report", "junit", ugly_f},
			{"check", "-d", clean_f},
		}
		for args in bad_cases {
			r := invoke(args)
			testing.expectf(t, r.code == 2, "expected exit 2 for %v, got %d (stderr=%q)", args, r.code, r.stderr)
			testing.expectf(t, r.stderr != "", "expected stderr for %v", args)
			run_out_destroy(&r)
		}
	}

	// 8. `fmt --diff --to cbor` works even on a TTY (prints binary notice instead of refusing binary output).
	{
		out_sb := strings.builder_make(); defer strings.builder_destroy(&out_sb)
		err_sb := strings.builder_make(); defer strings.builder_destroy(&err_sb)
		code := cli.run_cli({"fmt", "--diff", "--to", "cbor", clean_f}, nil, strings.to_writer(&out_sb), strings.to_writer(&err_sb), stdout_is_tty = true, stdin_is_tty = false)
		testing.expect_value(t, code, 0)
		testing.expect_value(t, strings.to_string(err_sb), "")
		testing.expect(t, strings.contains(strings.to_string(out_sb), "Binary files "), strings.to_string(out_sb))
	}

	// 9. Large 10k-line diff under tight `--max-memory 4194304` stays cleanly bounded via packed trace / streaming fallback.
	{
		big_sb := strings.builder_make()
		defer strings.builder_destroy(&big_sb)
		strings.write_byte(&big_sb, '[')
		for i in 0 ..< 5000 {
			if i > 0 { strings.write_byte(&big_sb, ',') }
			strings.write_string(&big_sb, `{"k":1}`)
		}
		strings.write_string(&big_sb, "]\n")
		big_f := write_tmp_file(t, dir, "big.json", transmute([]u8)strings.to_string(big_sb)); defer delete(big_f)

		rb := invoke({"fmt", "--diff", "--max-memory", "4194304", big_f}); defer run_out_destroy(&rb)
		testing.expectf(t, rb.code == 0, "big fmt --diff failed: code=%d stderr=%q", rb.code, rb.stderr)
		testing.expect(t, strings.contains(rb.stdout, "@@ -1 +1,"), rb.stdout[:min(len(rb.stdout), 120)])
	}

	// 10. `write_unified_diff` with `budget_bytes = 16` (`max_d == 0`) never panics and streams valid diff.
	{
		sb := strings.builder_make(); defer strings.builder_destroy(&sb)
		sink: cli.Out_Stream
		cli.out_stream_init(&sink, strings.to_writer(&sb))
		ok := cli.write_unified_diff(&sink, "tiny.json", transmute([]u8)string("a\nb\n"), transmute([]u8)string("a\nc\n"), false, context.allocator, budget_bytes = 16)
		testing.expect(t, ok, "budget_bytes=16 should fall back cleanly without panic")
		testing.expect(t, cli.out_stream_flush(&sink))
		out := strings.to_string(sb)
		testing.expect(t, strings.contains(out, "--- tiny.json\n+++ tiny.json\n@@"), out)
		testing.expect(t, strings.contains(out, "-b\n+c\n"), out)
	}

	// 11. 5 KB single-line file under tight `--max-memory` NEVER silently truncates while exiting 0.
	{
		pad := strings.repeat("x", 5000); defer delete(pad)
		line_json := strings.concatenate({`{"a":1,"blob":"`, pad, `TAIL_MARKER"}`, "\n"}); defer delete(line_json)
		long_f := write_tmp_file(t, dir, "longline.json", transmute([]u8)line_json); defer delete(long_f)

		// Tight memory cap where `fmt` succeeds — streaming diff must emit the ENTIRE 5 KB line (zero truncation).
		for cap_str in ([2]string{"65536", "16384"}) {
			rl := invoke({"fmt", "--diff", "--max-memory", cap_str, long_f}); defer run_out_destroy(&rl)
			if rl.code == 0 {
				testing.expectf(t, strings.contains(rl.stdout, "TAIL_MARKER"), "exit 0 with truncated diff under --max-memory %s (len=%d)", cap_str, len(rl.stdout))
			} else {
				testing.expect_value(t, rl.code, 5)
			}
		}
	}
}
