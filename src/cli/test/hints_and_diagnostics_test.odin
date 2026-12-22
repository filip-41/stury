package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_hints_sql_where_empty_stdin_facts_tty_and_serve_help :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `-f missing.txt` never emits the unrelated `--each` directory hint,
	//    even when a directory argument was walked; parse failure on a walked dir still does.
	{
		HINT :: "stury: hint: --each runs each file on its own"
		d := make_tmp_dir(t); defer drop_tmp_dir(d)
		f_ok := write_tmp_file(t, d, "a.json", transmute([]u8)string(`{"v":1}`)); defer delete(f_ok)
		f_bad := write_tmp_file(t, d, "b.json", transmute([]u8)string(`{broken`)); defer delete(f_bad)
		missing := join_path(t, d, "missing.jq"); defer delete(missing)

		rm := invoke({"-f", missing, d}); defer run_out_destroy(&rm)
		testing.expect_value(t, rm.code, 2)
		testing.expect(t, !strings.contains(rm.stderr, HINT), rm.stderr)

		rm_dot := invoke({"-f", missing, "."}); defer run_out_destroy(&rm_dot)
		testing.expect_value(t, rm_dot.code, 2)
		testing.expect(t, !strings.contains(rm_dot.stderr, HINT), rm_dot.stderr)

		r_walk := invoke({".v", d}); defer run_out_destroy(&r_walk)
		testing.expect_value(t, r_walk.code, 5)
		testing.expect(t, strings.contains(r_walk.stderr, HINT), r_walk.stderr)
	}

	// Non-string jq errors match jq 1.8.2 spacing without sniffing message text.
	{
		re := invoke_str({"-c", "error({a:1})"}, "null"); defer run_out_destroy(&re)
		testing.expect_value(t, re.code, 5)
		testing.expect_value(t, re.stderr, "jq: error (at <stdin>:1) (not a string): {\"a\":1}\n")

		rs := invoke_str({"-c", `error("(not a string): foo")`}, "null"); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 5)
		testing.expect_value(t, rs.stderr, "jq: error (at <stdin>:1): (not a string): foo\n")

		rn_obj := invoke_str({"-n", "error({a:1})"}, ""); defer run_out_destroy(&rn_obj)
		testing.expect_value(t, rn_obj.code, 5)
		testing.expect_value(t, rn_obj.stderr, "jq: error (at <unknown>) (not a string): {\"a\":1}\n")

		rn_str := invoke_str({"-n", `error("boom")`}, ""); defer run_out_destroy(&rn_str)
		testing.expect_value(t, rn_str.code, 5)
		testing.expect_value(t, rn_str.stderr, "jq: error (at <unknown>): boom\n")
	}

	// 2. Empty and whitespace-only stdin wording is consistent across fmt, edit, edit --patch, and check,
	//    while plain jq query `.` keeps jq 1.8.2 exit 0 parity.
	{
		pf := write_tmp_file(t, dir, "empty_test_patch.json", transmute([]u8)string(`[]`)); defer delete(pf)
		for empty_in in ([2]string{"", "   \n\t  "}) {
			rq := invoke_str({"."}, empty_in); defer run_out_destroy(&rq)
			testing.expect_value(t, rq.code, 0)
			testing.expect_value(t, rq.stdout, "")

			rf := invoke_str({"fmt"}, empty_in); defer run_out_destroy(&rf)
			testing.expect_value(t, rf.code, 5)
			testing.expect_value(t, rf.stderr, "stury: parse error (<stdin>): empty input\n")

			re := invoke_str({"edit", "."}, empty_in); defer run_out_destroy(&re)
			testing.expect_value(t, re.code, 5)
			testing.expect_value(t, re.stderr, "stury: parse error (<stdin>): empty input\n")

			rep := invoke_str({"edit", "--patch", pf}, empty_in); defer run_out_destroy(&rep)
			testing.expect_value(t, rep.code, 5)
			testing.expect_value(t, rep.stderr, "stury: parse error (<stdin>): empty input\n")

			rc := invoke_str({"check"}, empty_in); defer run_out_destroy(&rc)
			testing.expect_value(t, rc.code, 5)
			testing.expect_value(t, rc.stderr, "stury: parse error (<stdin>): empty input\n")
		}
	}

	// 4. `--facts` is accepted with `edit --patch` and `edit --merge-patch` (reporting dropped facts on
	//    cross-format YAML -> JSON), while `edit --facts <jq filter>` without patch is refused with exit 2.
	{
		yf := write_tmp_file(t, dir, "commented.yaml", transmute([]u8)string("# header comment\na: 1\n")); defer delete(yf)
		pf := write_tmp_file(t, dir, "patch.json", transmute([]u8)string(`[{"op":"replace","path":"/a","value":2}]`)); defer delete(pf)
		mpf := write_tmp_file(t, dir, "mpatch.json", transmute([]u8)string(`{"a":3}`)); defer delete(mpf)

		rp := invoke({"edit", "--patch", pf, "--to", "json", "--facts", yf}); defer run_out_destroy(&rp)
		testing.expectf(t, rp.code == 0, "edit --patch --facts failed: %s", rp.stderr)
		testing.expect(t, strings.contains(rp.stderr, "dropped comments"), rp.stderr)

		rmp := invoke({"edit", "--merge-patch", mpf, "--to", "json", "--facts", yf}); defer run_out_destroy(&rmp)
		testing.expectf(t, rmp.code == 0, "edit --merge-patch --facts failed: %s", rmp.stderr)
		testing.expect(t, strings.contains(rmp.stderr, "dropped comments"), rmp.stderr)

		rbad := invoke({"edit", "--facts", ".a = 2", yf}); defer run_out_destroy(&rbad)
		testing.expect_value(t, rbad.code, 2)
		testing.expect(t, strings.contains(rbad.stderr, "--facts"), rbad.stderr)
	}

	// 4. Binary and compressed output on a TTY clearly direct users to redirect stdout or pipe while keeping format labels.
	{
		Tty_Case :: struct {
			flag, val, label, forbid: string,
		}
		for tc in ([?]Tty_Case{
			{"--to", "cbor",            "binary CBOR output",        ""},
			{"--to", "msgpack",         "binary MessagePack output", "CBOR"},
			{"--to", "msgpack:compact", "binary MessagePack output", ""},
			{"--to", "arrow",           "Arrow",                     ""},
			{"--to", "parquet",         "Parquet",                   ""},
			{"--to", "xlsx",            "XLSX",                      ""},
			{"--to", "ods",             "ODS",                       ""},
			{"--compress", "gz",        "compressed gzip output",    ""},
			{"--compress", "zst",       "compressed zstd output",    ""},
		}) {
			r := invoke({tc.flag, tc.val, "."}, transmute([]u8)string(`[{"a":1}]`), stdout_tty = true); defer run_out_destroy(&r)
			testing.expectf(t, r.code == 2, "%s %s on TTY should exit 2, got %d", tc.flag, tc.val, r.code)
			testing.expectf(t, strings.contains(r.stderr, tc.label), "%s %s stderr missing %q: %q", tc.flag, tc.val, tc.label, r.stderr)
			testing.expectf(t, strings.contains(r.stderr, "redirect stdout or pipe"), "%s %s stderr missing redirect/pipe hint: %q", tc.flag, tc.val, r.stderr)
			if tc.forbid != "" {
				testing.expectf(t, !strings.contains(r.stderr, tc.forbid), "%s %s stderr unexpectedly has %q: %q", tc.flag, tc.val, tc.forbid, r.stderr)
			}
		}
	}

	// 6. `serve --help` / `help serve` includes an NDJSON protocol overview with all ops and example,
	//    and all lines fit within 80 columns.
	{
		for args in ([2][]string{{"serve", "--help"}, {"help", "serve"}}) {
			rs := invoke(args); defer run_out_destroy(&rs)
			testing.expectf(t, rs.code == 0, "%v failed: %s", args, rs.stderr)
			testing.expect(t, strings.contains(rs.stdout, "Protocol"), rs.stdout)
			for op in ([6]string{"ping", "stats", "compile", "query", "check", "fmt"}) {
				testing.expectf(t, strings.contains(rs.stdout, op), "%v missing op %q", args, op)
			}
			testing.expect(t, strings.contains(rs.stdout, `"op":"query"`), rs.stdout)
			testing.expect(t, strings.contains(rs.stdout, `"ok":true`), rs.stdout)
			s := rs.stdout
			for line in strings.split_lines_iterator(&s) {
				testing.expectf(t, len(line) <= 80, "%v line > 80 cols (%d): %q", args, len(line), line)
			}
		}
	}
}
