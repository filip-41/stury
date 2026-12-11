package cli_tests

import "core:os"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:testkit"

@(private = "file")
invoke_tty_str :: proc(args: []string, stdin_text: string, stderr_tty: bool) -> Run_Out {
	ob := strings.builder_make()
	eb := strings.builder_make()
	code := cli.run_cli(args, transmute([]u8)stdin_text, strings.to_writer(&ob), strings.to_writer(&eb), stderr_is_tty = stderr_tty)
	return {code = code, stdout = strings.to_string(ob), stderr = strings.to_string(eb)}
}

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

	// jq on CSV without --infer on a TTY emits hint.
	r1 := invoke_tty_str({"--from", "csv", "-c", "select(.age > 30)"}, csv_data, true); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 0)
	testing.expect(t, strings.contains(r1.stderr, "pass --infer"), r1.stderr)

	// Non-TTY suppresses hint.
	r2 := invoke_tty_str({"--from", "csv", "-c", "select(.age > 30)"}, csv_data, false); defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 0)
	testing.expect_value(t, r2.stderr, "")

	// With --infer, no hint is emitted.
	r3 := invoke_tty_str({"--from", "csv", "--infer", "-c", "select(.age > 30)"}, csv_data, true); defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 0)
	testing.expect_value(t, r3.stderr, "")
	testing.expect_value(t, r3.stdout, "{\"name\":\"alice\",\"age\":40}\n")

	// With tonumber, no hint is emitted.
	r4 := invoke_tty_str({"--from", "csv", "-c", "select((.age | tonumber) > 30)"}, csv_data, true); defer run_out_destroy(&r4)
	testing.expect_value(t, r4.code, 0)
	testing.expect_value(t, r4.stderr, "")

	// SQL on CSV without --infer on a TTY emits hint.
	r5 := invoke_tty_str({"--from", "csv", "--sql", "-c", "SELECT name FROM _ WHERE age > 30"}, csv_data, true); defer run_out_destroy(&r5)
	testing.expect_value(t, r5.code, 0)
	testing.expect(t, strings.contains(r5.stderr, "pass --infer"), r5.stderr)

	// SQL with CAST or --infer does not emit hint.
	r6 := invoke_tty_str({"--from", "csv", "--sql", "-c", "SELECT name FROM _ WHERE CAST(age AS INT) > 30"}, csv_data, true); defer run_out_destroy(&r6)
	testing.expect_value(t, r6.code, 0)
	testing.expect_value(t, r6.stderr, "")

	// SQL CTE over CAST(age AS INT) does not false-positive.
	r6b := invoke_tty_str({"--from", "csv", "--sql", "-c", "WITH t AS (SELECT name, CAST(age AS INT) AS age FROM _) SELECT name FROM t WHERE age > 30"}, csv_data, true); defer run_out_destroy(&r6b)
	testing.expect_value(t, r6b.code, 0)
	testing.expect_value(t, r6b.stderr, "")

	// jq transforming field via tonumber before compare does not false-positive.
	r6c := invoke_tty_str({"--from", "csv", "-c", "(.age |= tonumber) | select(.age > 30)"}, csv_data, true); defer run_out_destroy(&r6c)
	testing.expect_value(t, r6c.code, 0)
	testing.expect_value(t, r6c.stderr, "")

	// jq -s slurp on CSV emits hint.
	r6d := invoke_tty_str({"--from", "csv", "-s", "-c", "map(select(.age > 30))"}, csv_data, true); defer run_out_destroy(&r6d)
	testing.expect_value(t, r6d.code, 0)
	testing.expect(t, strings.contains(r6d.stderr, "pass --infer"), r6d.stderr)

	// --non-finite --stream -n 'inputs' works (does not bypass into strict Json_Streamer).
	rnf := invoke_str({"--non-finite", "--stream", "-n", "-c", "[inputs] | length > 0"}, `{"a":NaN}`); defer run_out_destroy(&rnf)
	testing.expect_value(t, rnf.code, 0)
	testing.expect_value(t, rnf.stdout, "true\n")

	// JSON input never emits CSV hint.
	r7 := invoke_tty_str({"-c", "select(.age > 30)"}, `{"name":"alice","age":40}`, true); defer run_out_destroy(&r7)
	testing.expect_value(t, r7.code, 0)
	testing.expect_value(t, r7.stderr, "")

	// SQL on un-inferred CSV emits runtime hint even on non-TTY stderr (both FROM input and URI FROM 'cities.csv').
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	cities_csv := "city,pop\nA,100\nB,900\n"
	cities_f := write_tmp_file(t, dir, "cities.csv", transmute([]u8)cities_csv); defer delete(cities_f)

	rsql_in := invoke_tty_str({"--from", "csv", "--sql", "-c", "SELECT count(*) n FROM input WHERE pop > 500"}, cities_csv, false); defer run_out_destroy(&rsql_in)
	testing.expect_value(t, rsql_in.code, 0)
	testing.expect(t, strings.contains(rsql_in.stderr, "pass --infer"), rsql_in.stderr)
	testing.expect_value(t, strings.count(rsql_in.stderr, "pass --infer"), 1)

	rsql_in_inf := invoke_tty_str({"--from", "csv", "--infer", "--sql", "-c", "SELECT count(*) n FROM input WHERE pop > 500"}, cities_csv, false); defer run_out_destroy(&rsql_in_inf)
	testing.expect_value(t, rsql_in_inf.code, 0)
	testing.expect_value(t, rsql_in_inf.stderr, "")
	testing.expect_value(t, rsql_in_inf.stdout, "{\"n\":1}\n")

	q_uri := strings.concatenate({"SELECT count(*) n FROM '", cities_f, "' WHERE pop > 500"}); defer delete(q_uri)
	rsql_uri := invoke_tty_str({"--sql", "-c", q_uri}, "", false); defer run_out_destroy(&rsql_uri)
	testing.expect_value(t, rsql_uri.code, 0)
	testing.expect(t, strings.contains(rsql_uri.stderr, "pass --infer"), rsql_uri.stderr)
	testing.expect_value(t, strings.count(rsql_uri.stderr, "pass --infer"), 1)

	rsql_uri_inf := invoke_tty_str({"--infer", "--sql", "-c", q_uri}, "", false); defer run_out_destroy(&rsql_uri_inf)
	testing.expect_value(t, rsql_uri_inf.code, 0)
	testing.expect_value(t, rsql_uri_inf.stderr, "")
	testing.expect_value(t, rsql_uri_inf.stdout, "{\"n\":1}\n")

	// SQL hint is suppressed under `--explain` and `-e`, and does not false-fire on JSON with unreferenced `--with` CSV.
	rsql_exp := invoke_tty_str({"--from", "csv", "--explain", "--sql", "-c", "SELECT count(*) n FROM input WHERE pop > 500"}, cities_csv, false); defer run_out_destroy(&rsql_exp)
	testing.expect_value(t, rsql_exp.code, 0)
	testing.expect(t, !strings.contains(rsql_exp.stderr, "pass --infer"), rsql_exp.stderr)

	rsql_es := invoke_tty_str({"--from", "csv", "-e", "--sql", "-c", "SELECT count(*) n FROM input WHERE pop > 500"}, cities_csv, false); defer run_out_destroy(&rsql_es)
	testing.expect_value(t, rsql_es.code, 0)
	testing.expect_value(t, rsql_es.stderr, "")

	with_arg := strings.concatenate({"unused=", cities_f}); defer delete(with_arg)
	rsql_json_unused := invoke_tty_str({"--with", with_arg, "--sql", "-c", "SELECT count(*) n FROM input WHERE pop > 500"}, `[{"pop":"900"}]`, false); defer run_out_destroy(&rsql_json_unused)
	testing.expect_value(t, rsql_json_unused.code, 0)
	testing.expect_value(t, rsql_json_unused.stderr, "")
}

@(test)
reservoir_sampling_across_formats_and_queries :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build 100 NDJSON records.
	nd_sb := strings.builder_make(); defer strings.builder_destroy(&nd_sb)
	for i in 0 ..< 100 {
		strings.write_string(&nd_sb, `{"id":`)
		buf: [16]u8
		strings.write_string(&nd_sb, int_str(buf[:], i))
		strings.write_string(&nd_sb, "}\n")
	}
	nd := strings.to_string(nd_sb)

	// Deterministic with --seed: two runs produce identical output of length 10.
	r1 := invoke_str({"--from", "ndjson", "--sample", "10", "--seed", "42", "-c", ".id"}, nd); defer run_out_destroy(&r1)
	r2 := invoke_str({"--from", "ndjson", "--sample", "10", "--seed", "42", "-c", ".id"}, nd); defer run_out_destroy(&r2)
	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r2.code, 0)
	testing.expect_value(t, r1.stdout, r2.stdout)
	lines := strings.split(strings.trim_right(r1.stdout, "\n"), "\n"); defer delete(lines)
	testing.expect_value(t, len(lines), 10)

	// Different seed yields a different sample.
	r3 := invoke_str({"--from", "ndjson", "--sample", "10", "--seed", "99", "-c", ".id"}, nd); defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 0)
	testing.expect(t, r3.stdout != r1.stdout)

	// Sample larger than input returns all records in original order.
	r4 := invoke_str({"--from", "ndjson", "--sample", "500", "--seed", "1", "-s", "length"}, nd); defer run_out_destroy(&r4)
	testing.expect_value(t, r4.code, 0)
	testing.expect_value(t, r4.stdout, "100\n")

	// CSV with header + --infer + --sql.
	csv_sb := strings.builder_make(); defer strings.builder_destroy(&csv_sb)
	strings.write_string(&csv_sb, "k,v\n")
	for i in 0 ..< 50 {
		strings.write_string(&csv_sb, "row,")
		buf: [16]u8
		strings.write_string(&csv_sb, int_str(buf[:], i))
		strings.write_byte(&csv_sb, '\n')
	}
	// CSV with header + --infer + --sql (dereferencing columns to catch UAF under ASan).
	r5 := invoke_str({"--from", "csv", "--infer", "--sample", "7", "--seed", "7", "--sql", "-c", "SELECT COUNT(*) AS n, MIN(k) AS k FROM _"}, strings.to_string(csv_sb)); defer run_out_destroy(&r5)
	testing.expect_value(t, r5.code, 0)
	testing.expect_value(t, r5.stdout, "{\"n\":7,\"k\":\"row\"}\n")

	// Quoted CSV preserves row 1 and header keys.
	rq := invoke_str({"--from", "csv", "--sample", "10", "--seed", "1", "-c", ".name"}, "name,note\n\"alice\",\"hello, world\"\n\"bob\",\"hi\"\n"); defer run_out_destroy(&rq)
	testing.expect_value(t, rq.code, 0)
	testing.expect_value(t, rq.stdout, "\"alice\"\n\"bob\"\n")

	// --no-header CSV returns flat row arrays (not double-wrapped).
	rnh := invoke_str({"--from", "csv", "--no-header", "--sample", "5", "--seed", "1", "-c", "."}, "a,1\nb,2\n"); defer run_out_destroy(&rnh)
	testing.expect_value(t, rnh.code, 0)
	testing.expect_value(t, rnh.stdout, "[\"a\",\"1\"]\n[\"b\",\"2\"]\n")

	// CRLF CSV + interior blank lines parse cleanly.
	rcrlf := invoke_str({"--from", "csv", "--sample", "5", "--seed", "1", "-c", ".a"}, "\r\na,b\r\n1,2\r\n\r\n3,4\r\n"); defer run_out_destroy(&rcrlf)
	testing.expect_value(t, rcrlf.code, 0)
	testing.expect_value(t, rcrlf.stdout, "\"1\"\n\"3\"\n")

	// Concatenated JSON objects (default framing) and multi-doc YAML.
	rcat := invoke_str({"--sample", "2", "--seed", "7", "-s", "length"}, "{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n"); defer run_out_destroy(&rcat)
	testing.expect_value(t, rcat.code, 0)
	testing.expect_value(t, rcat.stdout, "2\n")
	ryml := invoke_str({"--from", "yaml", "--sample", "2", "--seed", "7", "-s", "length"}, "---\na: 1\n---\na: 2\n---\na: 3\n"); defer run_out_destroy(&ryml)
	testing.expect_value(t, ryml.code, 0)
	testing.expect_value(t, ryml.stdout, "2\n")

	// Huge --sample N on tiny input grows lazily without OOM.
	rhuge := invoke_str({"--from", "ndjson", "--sample", "10000000", "--seed", "1", "-s", "length"}, "{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&rhuge)
	testing.expect_value(t, rhuge.code, 0)
	testing.expect_value(t, rhuge.stdout, "2\n")

	// Single JSON array sampling.
	r6 := invoke_str({"--sample", "3", "--seed", "123", "-s", "length"}, "[0,1,2,3,4,5,6,7,8,9]"); defer run_out_destroy(&r6)
	testing.expect_value(t, r6.code, 0)
	testing.expect_value(t, r6.stdout, "3\n")

	// Raw lines `-R` + `--sample`.
	r7 := invoke_str({"-R", "--sample", "2", "--seed", "5", "-s", "length"}, "a\nb\nc\nd\ne\n"); defer run_out_destroy(&r7)
	testing.expect_value(t, r7.code, 0)
	testing.expect_value(t, r7.stdout, "2\n")

	// JSONPath + --sample.
	r8 := invoke_str({"--from", "ndjson", "--sample", "4", "--seed", "11", "--jsonpath", "$.id"}, nd); defer run_out_destroy(&r8)
	testing.expect_value(t, r8.code, 0)
	jplines := strings.split(strings.trim_right(r8.stdout, "\n"), "\n"); defer delete(jplines)
	testing.expect_value(t, len(jplines), 4)

	// Validation rejections.
	bad1 := invoke({"--sample", "0", "."}); defer run_out_destroy(&bad1)
	testing.expect_value(t, bad1.code, 2)
	bad2 := invoke({"check", "--sample", "5"}); defer run_out_destroy(&bad2)
	testing.expect_value(t, bad2.code, 2)
	bad3 := invoke({"-n", "--sample", "5", "."}); defer run_out_destroy(&bad3)
	testing.expect_value(t, bad3.code, 2)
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
		strings.write_string(&late_sb, `{"id":`)
		buf: [16]u8
		strings.write_string(&late_sb, int_str(buf[:], i))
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
	rp_skip := invoke_pipe_stdin_async(t, {"--from", "ndjson", "--sample", "2", "--seed", "42", "--skip-bad", "--quarantine", qp_pipe, "-c", ".id"}, transmute([]u8)mixed)
	defer run_out_destroy(&rp_skip)
	testing.expect_value(t, rp_skip.code, 5)
	plines := strings.split(strings.trim_right(rp_skip.stdout, "\n"), "\n"); defer delete(plines)
	testing.expect_value(t, len(plines), 2)
	testing.expect(t, strings.contains(rp_skip.stderr, "1 bad record skipped"), rp_skip.stderr)
	qpb, qpe := os.read_entire_file_from_path(qp_pipe, context.allocator)
	testing.expect(t, qpe == nil, "read piped sample quarantine file")
	defer delete(qpb)
	testing.expect(t, strings.contains(string(qpb), `"text":"{bad_rec}"`), string(qpb))

	rp_fail := invoke_pipe_stdin_async(t, {"--from", "ndjson", "--sample", "2", "--seed", "42", "-c", ".id"}, transmute([]u8)strings.to_string(late_sb))
	defer run_out_destroy(&rp_fail)
	testing.expect_value(t, rp_fail.code, 5)
	testing.expect_value(t, rp_fail.stdout, "")
	testing.expect(t, strings.contains(rp_fail.stderr, "parse error"), rp_fail.stderr)
}

@(private = "file")
int_str :: proc "contextless" (buf: []u8, n: int) -> string {
	if n == 0 {
		buf[0] = '0'
		return string(buf[:1])
	}
	v := n
	i := len(buf)
	for v > 0 {
		i -= 1
		buf[i] = u8('0' + (v % 10))
		v /= 10
	}
	return string(buf[i:])
}
