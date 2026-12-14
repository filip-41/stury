package cli_tests

import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
help_subcommand_descriptions_and_typos :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Main --help includes subcommand table and per-flag descriptions.
	r := invoke({"--help"}); defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 0)
	testing.expect(t, strings.contains(r.stdout, "Subcommands:"), r.stdout)
	testing.expect(t, strings.contains(r.stdout, "Input:") && strings.contains(r.stdout, "Output:") && strings.contains(r.stdout, "Query:") && strings.contains(r.stdout, "Budgets:") && strings.contains(r.stdout, "Checks/CI:"), r.stdout)
	testing.expect(t, strings.contains(r.stdout, "--non-finite"), r.stdout)
	testing.expect(t, strings.contains(r.stdout, "Tolerate NaN and Infinity"), r.stdout)
	testing.expect(t, strings.contains(r.stdout, "Evaluate filter as stateless SQL"), r.stdout)
	testing.expect(t, strings.contains(r.stdout, "CSV/TSV cells are strings by default") && strings.contains(r.stdout, "--infer"), r.stdout)

	// `stury help` and `stury help <subcommand>` match `<subcommand> --help`.
	rh := invoke({"help"}); defer run_out_destroy(&rh)
	testing.expect_value(t, rh.code, 0)
	testing.expect_value(t, rh.stdout, r.stdout)

	rc := invoke({"help", "check"}); defer run_out_destroy(&rc)
	rc2 := invoke({"check", "--help"}); defer run_out_destroy(&rc2)
	testing.expect_value(t, rc.code, 0)
	testing.expect_value(t, rc.stdout, rc2.stdout)

	rs := invoke({"help", "schema", "infer"}); defer run_out_destroy(&rs)
	rs2 := invoke({"schema", "infer", "--help"}); defer run_out_destroy(&rs2)
	testing.expect_value(t, rs.code, 0)
	testing.expect_value(t, rs.stdout, rs2.stdout)

	// Typo suggestions on flags, schema verbs, help topics, formats, and shells.
	tf := invoke({"--form", "json", "."}); defer run_out_destroy(&tf)
	testing.expect_value(t, tf.code, 2)
	testing.expect(t, strings.contains(tf.stderr, "did you mean --from?"), tf.stderr)

	ts := invoke({"schema", "infr"}); defer run_out_destroy(&ts)
	testing.expect_value(t, ts.code, 2)
	testing.expect(t, strings.contains(ts.stderr, `did you mean "infer"?`), ts.stderr)

	th := invoke({"help", "chck"}); defer run_out_destroy(&th)
	testing.expect_value(t, th.code, 2)
	testing.expect(t, strings.contains(th.stderr, `did you mean "check"?`), th.stderr)

	tfmt := invoke({"--from", "jsno", "."}); defer run_out_destroy(&tfmt)
	testing.expect_value(t, tfmt.code, 2)
	testing.expect(t, strings.contains(tfmt.stderr, `did you mean "json"?`), tfmt.stderr)

	tsh := invoke({"completions", "zhs"}); defer run_out_destroy(&tsh)
	testing.expect_value(t, tsh.code, 2)
	testing.expect(t, strings.contains(tsh.stderr, `did you mean "zsh"?`), tsh.stderr)
}

@(test)
non_finite_json_flag_and_config :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Strict JSON refuses NaN/Infinity by default and hints --non-finite.
	r0 := invoke_str({"-c", "."}, `{"a":NaN,"b":Infinity,"c":-Infinity}`); defer run_out_destroy(&r0)
	testing.expect(t, r0.code != 0)
	testing.expect(t, strings.contains(r0.stderr, "--non-finite"), r0.stderr)

	// Opt-in --non-finite accepts NaN/Infinity on stdin without needing --from json.
	r1 := invoke_str({"--non-finite", "-c", "[(.a | isnan), (.b | isinfinite), .b > 0, .c < 0]"}, `{"a":NaN,"b":Infinity,"c":-Infinity}`); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r1.stdout, "[true,true,true,true]\n")

	// Projection output uses jq's JSON rendering (NaN -> null) instead of refusing.
	r2 := invoke_str({"--non-finite", "-c", "{x: .a}"}, `{"a":NaN}`); defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 0)
	testing.expect_value(t, r2.stdout, "{\"x\":null}\n")

	// Conversion to YAML / JSON5 preserves NaN/Infinity.
	r3 := invoke_str({"--non-finite", "--to", "json5", "-c", "."}, `{"a":NaN,"b":-Infinity}`); defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 0)
	testing.expect(t, strings.contains(r3.stdout, "NaN") && strings.contains(r3.stdout, "-Infinity"), r3.stdout)

	// `check --non-finite` validates JSON containing NaN/Infinity.
	r4 := invoke_str({"check", "--non-finite"}, `{"a":NaN,"b":Infinity}`); defer run_out_destroy(&r4)
	testing.expect_value(t, r4.code, 0)

	// `fmt --non-finite --to json5` converts cleanly.
	r5 := invoke_str({"fmt", "--non-finite", "--to", "json5", "-c"}, `[NaN, Infinity]`); defer run_out_destroy(&r5)
	testing.expect_value(t, r5.code, 0)
	testing.expect(t, strings.contains(r5.stdout, "NaN") && strings.contains(r5.stdout, "Infinity"), r5.stdout)

	// Accept --non-finite on non-JSON inputs (YAML, JSON5, TOML, etc.) so users can opt in to JSON serialization.
	r6 := invoke_str({"--from", "yaml", "--non-finite", "-c", "."}, "a: .inf\nb: .nan\n"); defer run_out_destroy(&r6)
	testing.expect_value(t, r6.code, 0)
	testing.expect_value(t, r6.stdout, "{\"a\":1.7976931348623157e+308,\"b\":null}\n")

	// Project config `non_finite = true` works.
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	cfg_path := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string("[defaults]\nnon_finite = true\n")); defer delete(cfg_path)
	data_path := write_tmp_file(t, dir, "vals.json", transmute([]u8)string(`{"v":NaN}`)); defer delete(data_path)
	r7 := invoke({"--config", cfg_path, "-c", ".v | isnan", data_path}); defer run_out_destroy(&r7)
	testing.expect_value(t, r7.code, 0)
	testing.expect_value(t, r7.stdout, "true\n")
}

@(test)
csv_string_vs_number_comparison_hint :: proc(t: ^testing.T) {
	testkit.deadline(t)
	csv_data := "name,age\nalice,40\nbob,20\n"
	cities_csv := "city,pop\nA,100\nB,900\n"
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	cities_f := write_tmp_str(t, dir, "cities.csv", cities_csv); defer delete(cities_f)
	with_arg := strings.concatenate({"unused=", cities_f}); defer delete(with_arg)

	Hint_Case :: struct {
		args:      []string,
		input:     string,
		tty:       bool,
		want_hint: bool,
		want_out:  string,
		check_out: bool,
		allow_err: bool,
	}
	cases := [?]Hint_Case{
		{{"--from", "csv", "-c", "select(.age > 30)"}, csv_data, true, true, "", false, false},
		{{"--from", "csv", "-c", "select(.age > 30)"}, csv_data, false, false, "", false, false},
		{{"--from", "csv", "--infer", "-c", "select(.age > 30)"}, csv_data, true, false, "{\"name\":\"alice\",\"age\":40}\n", true, false},
		{{"--from", "csv", "-c", "select((.age | tonumber) > 30)"}, csv_data, true, false, "", false, false},
		{{"--from", "csv", "--sql", "-c", "SELECT name FROM _ WHERE age > 30"}, csv_data, true, true, "", false, false},
		{{"--from", "csv", "--sql", "-c", "SELECT name FROM _ WHERE CAST(age AS INT) > 30"}, csv_data, true, false, "", false, false},
		{{"--from", "csv", "--sql", "-c", "WITH t AS (SELECT name, CAST(age AS INT) AS age FROM _) SELECT name FROM t WHERE age > 30"}, csv_data, true, false, "", false, false},
		{{"--from", "csv", "-c", "(.age |= tonumber) | select(.age > 30)"}, csv_data, true, false, "", false, false},
		{{"--from", "csv", "-s", "-c", "map(select(.age > 30))"}, csv_data, true, true, "", false, false},
		{{"--non-finite", "--stream", "-n", "-c", "[inputs] | length > 0"}, `{"a":NaN}`, false, false, "true\n", true, false},
		{{"-c", "select(.age > 30)"}, `{"name":"alice","age":40}`, true, false, "", false, false},
		// SQL hint is suppressed under `--explain` and `-e`, and does not false-fire on JSON with unreferenced `--with` CSV.
		{{"--from", "csv", "--explain", "--sql", "-c", "SELECT count(*) n FROM input WHERE pop > 500"}, cities_csv, false, false, "", false, true},
		{{"--from", "csv", "-e", "--sql", "-c", "SELECT count(*) n FROM input WHERE pop > 500"}, cities_csv, false, false, "", false, false},
		{{"--with", with_arg, "--sql", "-c", "SELECT count(*) n FROM input WHERE pop > 500"}, `[{"pop":"900"}]`, false, false, "", false, false},
	}
	for c in cases {
		r := invoke_str(c.args, c.input, stderr_tty = c.tty); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "args=%v code=%d stderr=%q", c.args, r.code, r.stderr)
		if c.want_hint {
			testing.expectf(t, strings.contains(r.stderr, "pass --infer"), "args=%v stderr=%q", c.args, r.stderr)
		} else if c.allow_err {
			testing.expectf(t, !strings.contains(r.stderr, "pass --infer"), "args=%v stderr=%q", c.args, r.stderr)
		} else {
			testing.expectf(t, r.stderr == "", "args=%v stderr=%q", c.args, r.stderr)
		}
		if c.check_out {
			testing.expectf(t, r.stdout == c.want_out, "args=%v stdout=%q want=%q", c.args, r.stdout, c.want_out)
		}
	}
}

@(test)
reservoir_sampling_across_formats_and_queries :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build 100 NDJSON records.
	nd_sb := strings.builder_make(); defer strings.builder_destroy(&nd_sb)
	for i in 0 ..< 100 {
		buf: [16]u8
		strings.write_string(&nd_sb, `{"id":`)
		strings.write_string(&nd_sb, strconv.write_int(buf[:], i64(i), 10))
		strings.write_string(&nd_sb, "}\n")
	}
	nd := strings.to_string(nd_sb)

	// Deterministic with --seed: two runs produce identical output of length 10; different seed differs.
	r1 := invoke_str({"--from", "ndjson", "--sample", "10", "--seed", "42", "-c", ".id"}, nd); defer run_out_destroy(&r1)
	r2 := invoke_str({"--from", "ndjson", "--sample", "10", "--seed", "42", "-c", ".id"}, nd); defer run_out_destroy(&r2)
	r3 := invoke_str({"--from", "ndjson", "--sample", "10", "--seed", "99", "-c", ".id"}, nd); defer run_out_destroy(&r3)
	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r2.code, 0)
	testing.expect_value(t, r3.code, 0)
	testing.expect_value(t, r1.stdout, r2.stdout)
	testing.expect(t, r3.stdout != r1.stdout)
	lines := strings.split(strings.trim_right(r1.stdout, "\n"), "\n"); defer delete(lines)
	testing.expect_value(t, len(lines), 10)

	// CSV with header + --infer + --sql (dereferencing columns to catch UAF under ASan).
	csv_sb := strings.builder_make(); defer strings.builder_destroy(&csv_sb)
	strings.write_string(&csv_sb, "k,v\n")
	for i in 0 ..< 50 {
		buf: [16]u8
		strings.write_string(&csv_sb, "row,")
		strings.write_string(&csv_sb, strconv.write_int(buf[:], i64(i), 10))
		strings.write_byte(&csv_sb, '\n')
	}

	Sample_Case :: struct {
		args: []string,
		src:  string,
		want: string,
	}
	for c in ([?]Sample_Case{
		{{"--from", "ndjson", "--sample", "500", "--seed", "1", "-s", "length"}, nd, "100\n"},
		{{"--from", "csv", "--infer", "--sample", "7", "--seed", "7", "--sql", "-c", "SELECT COUNT(*) AS n, MIN(k) AS k FROM _"}, strings.to_string(csv_sb), "{\"n\":7,\"k\":\"row\"}\n"},
		{{"--from", "csv", "--sample", "10", "--seed", "1", "-c", ".name"}, "name,note\n\"alice\",\"hello, world\"\n\"bob\",\"hi\"\n", "\"alice\"\n\"bob\"\n"},
		{{"--from", "csv", "--no-header", "--sample", "5", "--seed", "1", "-c", "."}, "a,1\nb,2\n", "[\"a\",\"1\"]\n[\"b\",\"2\"]\n"},
		{{"--from", "csv", "--sample", "5", "--seed", "1", "-c", ".a"}, "\r\na,b\r\n1,2\r\n\r\n3,4\r\n", "\"1\"\n\"3\"\n"},
		{{"--sample", "2", "--seed", "7", "-s", "length"}, "{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n", "2\n"},
		{{"--from", "yaml", "--sample", "2", "--seed", "7", "-s", "length"}, "---\na: 1\n---\na: 2\n---\na: 3\n", "2\n"},
		{{"--from", "ndjson", "--sample", "10000000", "--seed", "1", "-s", "length"}, "{\"a\":1}\n{\"a\":2}\n", "2\n"},
		{{"--sample", "3", "--seed", "123", "-s", "length"}, "[0,1,2,3,4,5,6,7,8,9]", "3\n"},
		{{"-R", "--sample", "2", "--seed", "5", "-s", "length"}, "a\nb\nc\nd\ne\n", "2\n"},
	}) {
		expect_cli(t, c.args, stdin_text = c.src, want_stdout = c.want)
	}

	// JSONPath + --sample.
	r8 := invoke_str({"--from", "ndjson", "--sample", "4", "--seed", "11", "--jsonpath", "$.id"}, nd); defer run_out_destroy(&r8)
	testing.expect_value(t, r8.code, 0)
	jplines := strings.split(strings.trim_right(r8.stdout, "\n"), "\n"); defer delete(jplines)
	testing.expect_value(t, len(jplines), 4)

	// Validation rejections.
	for bad in ([?][]string{
		{"--sample", "0", "."},
		{"check", "--sample", "5"},
		{"-n", "--sample", "5", "."},
	}) {
		expect_cli(t, bad, want_code = 2)
	}
}

@(test)
sample_skip_bad_quarantine_and_parse_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `--sample 2 --seed 42 --skip-bad --quarantine` over 3 valid + 1 bad record:
	//    must emit EXACTLY 2 valid records (never poisoned by bad record), write the 1 bad record
	//    to quarantine, print skipped count summary, and exit 5.
	mixed := "{\"id\":1}\n{bad_rec}\n{\"id\":2}\n{\"id\":3}\n"
	mixed_p := write_tmp_file(t, dir, "mixed.ndjson", transmute([]u8)mixed); defer delete(mixed_p)
	for seed in ([?]string{"1", "7", "42", "99", "123"}) {
		qp := join_path(t, dir, "q_sample.ndjson"); defer delete(qp)
		r := invoke({"--sample", "2", "--seed", seed, "--skip-bad", "--quarantine", qp, "-c", ".id", mixed_p})
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 5, "seed=%s code=%d stderr=%q", seed, r.code, r.stderr)
		out_lines := strings.split(strings.trim_right(r.stdout, "\n"), "\n")
		defer delete(out_lines)
		testing.expectf(t, len(out_lines) == 2, "seed=%s expected 2 valid records, got %d (%q)", seed, len(out_lines), r.stdout)
		testing.expect(t, strings.contains(r.stderr, "1 bad record skipped"), r.stderr)

		qbytes, qerr := os.read_entire_file_from_path(qp, context.allocator)
		testing.expect(t, qerr == nil, "read sample quarantine file")
		defer delete(qbytes)
		qs := string(qbytes)
		testing.expect(t, strings.contains(qs, `"record":2`) && strings.contains(qs, `"text":"{bad_rec}"`), qs)
	}

	// 2. `--sample 2 --skip-bad -s` (slurp) also preserves 2 valid records, quarantines bad record, and exits 5.
	qp_s := join_path(t, dir, "q_sample_slurp.ndjson"); defer delete(qp_s)
	rs := invoke({"--sample", "2", "--seed", "42", "--skip-bad", "--quarantine", qp_s, "-s", "-c", "length", mixed_p})
	defer run_out_destroy(&rs)
	testing.expect_value(t, rs.code, 5)
	testing.expect_value(t, rs.stdout, "2\n")
	testing.expect(t, strings.contains(rs.stderr, "1 bad record skipped"), rs.stderr)
	qsb, qse := os.read_entire_file_from_path(qp_s, context.allocator)
	testing.expect(t, qse == nil, "read slurp quarantine file")
	defer delete(qsb)
	testing.expect(t, strings.contains(string(qsb), `"text":"{bad_rec}"`), string(qsb))

	// 3. `--sample 2` WITHOUT `--skip-bad` MUST report parse errors and exit 5 even when the bad
	//    record appears late in the stream where reservoir skip would not select it!
	late_sb := strings.builder_make(); defer strings.builder_destroy(&late_sb)
	for i in 1 ..= 20 {
		buf: [16]u8
		strings.write_string(&late_sb, `{"id":`)
		strings.write_string(&late_sb, strconv.write_int(buf[:], i64(i), 10))
		strings.write_string(&late_sb, "}\n")
	}
	strings.write_string(&late_sb, "{corrupt_tail}\n")
	late_p := write_tmp_file(t, dir, "late_bad.ndjson", transmute([]u8)strings.to_string(late_sb)); defer delete(late_p)

	r_fail := invoke({"--sample", "2", "--seed", "42", "-c", ".id", late_p}); defer run_out_destroy(&r_fail)
	testing.expect_value(t, r_fail.code, 5)
	testing.expect_value(t, r_fail.stdout, "")
	testing.expect(t, strings.contains(r_fail.stderr, "parse error"), r_fail.stderr)

	// Also verify default (concatenated JSON) framing without `--from ndjson` on mixed input.
	r_noskip := invoke_str({"--sample", "2", "--seed", "42", "-c", ".id"}, mixed); defer run_out_destroy(&r_noskip)
	testing.expect_value(t, r_noskip.code, 5)
	testing.expect(t, strings.contains(r_noskip.stderr, "parse error"), r_noskip.stderr)

	// 4. Piped stdin NDJSON `--sample` with and without `--skip-bad` + `--quarantine`.
	qp_pipe := join_path(t, dir, "q_sample_pipe.ndjson"); defer delete(qp_pipe)
	rp_skip := invoke_pipe_stdin(t, {"--from", "ndjson", "--sample", "2", "--seed", "42", "--skip-bad", "--quarantine", qp_pipe, "-c", ".id"}, transmute([]u8)mixed)
	defer run_out_destroy(&rp_skip)
	testing.expect_value(t, rp_skip.code, 5)
	plines := strings.split(strings.trim_right(rp_skip.stdout, "\n"), "\n"); defer delete(plines)
	testing.expect_value(t, len(plines), 2)
	testing.expect(t, strings.contains(rp_skip.stderr, "1 bad record skipped"), rp_skip.stderr)
	qpb, qpe := os.read_entire_file_from_path(qp_pipe, context.allocator)
	testing.expect(t, qpe == nil, "read piped sample quarantine file")
	defer delete(qpb)
	testing.expect(t, strings.contains(string(qpb), `"text":"{bad_rec}"`), string(qpb))

	rp_fail := invoke_pipe_stdin(t, {"--from", "ndjson", "--sample", "2", "--seed", "42", "-c", ".id"}, transmute([]u8)strings.to_string(late_sb))
	defer run_out_destroy(&rp_fail)
	testing.expect_value(t, rp_fail.code, 5)
	testing.expect_value(t, rp_fail.stdout, "")
	testing.expect(t, strings.contains(rp_fail.stderr, "parse error"), rp_fail.stderr)
}
