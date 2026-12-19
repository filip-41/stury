package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
review_0_5_0_serve_budgets_and_streams :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. serve --stdio non-JSON query output (previously UAF in build_collected_json_doc).
	{
		req := `{"id":1,"op":"query","lang":"jq","filter":".","to":"yaml","data":{"a":1,"s":"hello"}}` + "\n"
		r := invoke({"serve", "--stdio"}, transmute([]u8)string(req)); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "serve yaml: code=%d stderr=%q", r.code, r.stderr)
		testing.expect(t, strings.contains(r.stdout, `"ok":true`) && strings.contains(r.stdout, `a: 1\ns: hello`), r.stdout)
	}

	// 2. serve --stdio --request-timeout enforces deadline on infinite jq stream.
	{
		req := `{"id":2,"op":"query","lang":"jq","filter":"repeat(.)","data":1}` + "\n"
		r := invoke({"serve", "--stdio", "--request-timeout", "25"}, transmute([]u8)string(req)); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "serve timeout: code=%d stderr=%q", r.code, r.stderr)
		testing.expect(t, strings.contains(r.stdout, `"id":2`) && strings.contains(r.stdout, `"TIMEOUT"`), r.stdout)
	}

	// 3. serve REQUEST_TOO_LARGE recovers top-level id without emitting duplicate error.
	{
		pad := strings.repeat("a", 5000); defer delete(pad)
		req := strings.concatenate({`{"id":99,"op":"query","data":"`, pad, `"}`, "\n"}); defer delete(req)
		r := invoke({"serve", "--stdio", "--max-request-bytes", "1024"}, transmute([]u8)req); defer run_out_destroy(&r)
		lines := strings.split_lines(strings.trim_space(r.stdout)); defer delete(lines)
		testing.expectf(t, len(lines) == 1, "expected 1 error line, got %d:\n%s", len(lines), r.stdout)
		if len(lines) == 1 {
			testing.expect(t, strings.contains(lines[0], `"id":99`) && strings.contains(lines[0], `"REQUEST_TOO_LARGE"`), lines[0])
		}
	}

	// 4. --max-depth overflow in render fails with exit 5 instead of emitting `<skipped: too deep>`.
	{
		r := invoke_str({"--max-depth", "2", "{a:{b:{c:1}}}"}, `null`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, !strings.contains(r.stdout, "skipped"), r.stdout)
		testing.expect(t, strings.contains(r.stderr, "maximum nesting depth"), r.stderr)
	}

	// 5. Cumulative --max-steps and --max-nodes across NDJSON streams.
	{
		nd := strings.repeat("{\"a\":1}\n", 40); defer delete(nd)
		rs := invoke_str({"--from", "ndjson", "--max-steps", "10", ".a"}, nd); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 5)
		testing.expect(t, strings.contains(rs.stderr, "step limit exceeded"), rs.stderr)
		rn := invoke_str({"--from", "ndjson", "--max-nodes", "10", ".a"}, nd); defer run_out_destroy(&rn)
		testing.expect_value(t, rn.code, 5)
		testing.expect(t, strings.contains(rn.stderr, "node limit"), rn.stderr)
	}
}

@(test)
review_0_5_0_formats_edits_and_queries :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. --non-finite fmt --to json maps NaN/±Infinity consistently with query mode.
	{
		r := invoke_str({"fmt", "-c", "--non-finite", "--from", "json5", "--to", "json"}, `[NaN, Infinity, -Infinity]`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, strings.trim_space(r.stdout), `[null,1.7976931348623157e+308,-1.7976931348623157e+308]`)
	}

	// 2. Synthesized whole-number floats keep `.0` in TOML/YAML edits (both jq and sq).
	{
		rt := invoke_str({"edit", "--from", "toml", ".count = 2.0"}, "count = 1\n"); defer run_out_destroy(&rt)
		testing.expect_value(t, rt.code, 0)
		testing.expect_value(t, strings.trim_space(rt.stdout), "count = 2.0")
		ry := invoke_str({"edit", "--from", "yaml", ".f = 2.0"}, "f: 1.5\n"); defer run_out_destroy(&ry)
		testing.expect_value(t, ry.code, 0)
		testing.expect_value(t, strings.trim_space(ry.stdout), "f: 2.0")
	}

	// 3. INI fmt preserves `;` comment prefix.
	{
		r := invoke_str({"fmt", "--from", "ini"}, "; keep semi\n[s]\nk = 1\n"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "; keep semi"), r.stdout)
	}

	// 4. YAML merge own-key edit works without --reflow.
	{
		src := "base: &b\n  x: 1\nchild:\n  <<: *b\n  y: 2\n"
		r := invoke_str({"edit", "--from", "yaml:merge", ".child.y = 9"}, src); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "yaml:merge edit: code=%d stderr=%q", r.code, r.stderr)
		testing.expect(t, strings.contains(r.stdout, "y: 9"), r.stdout)
	}

	// 5. sq elif, zero-record stdin, exact percentile(0.95), ~sq bindings & lexical capture, ~peg {rule}.
	{
		expect_cli(t, {"-n", "-c", "--sq", `let x = 2; if x == 1 then "a" elif x == 2 then "b" else "c"`}, want_stdout = "\"b\"\n")
		expect_cli(t, {"-c", "--sq", `[3,1,2] | sort()`}, stdin_text = "", want_stdout = "[1,2,3]\n")
		expect_cli(t, {"-n", "--sq", `[1,2,3,4,5,6,7,8,9,10] | percentile(0.95)`}, want_stdout = "9.55\n")
		expect_cli(t, {"-n", "-c", `[1, null, 2, 3, 4] | quantile(0.5)`}, want_stdout = "2.5\n")
		expect_cli(t, {"-n", "-c", `42 as $x | ~sq("args.x + 1")`}, want_stdout = "43\n")
		expect_cli(t, {"-n", "-c", `{"o":[{"n":"ada"}]} | ~sq("for x in sources.o { yield x.n }"; {o: .o})`}, want_stdout = "\"ada\"\n")
		expect_cli(t, {"-n", "--sq", `search("a=1 b=2", ~peg{ doc <- pair+; pair <- k: [a-z]+ "=" v: [0-9]+ }, {rule: "pair"}) | count()`}, want_stdout = "2\n")
	}

	// 6. Mixed --args and --jsonargs, SQL ragged CSV, zero-row CSV/table headers, SQL date/stats/FILTER.
	{
		expect_cli(t, {"-n", "-c", `$ARGS.positional`, "--args", "hello", "--jsonargs", "42", "true"}, want_stdout = "[\"hello\",42,true]\n")
		expect_cli(t, {"--from", "csv", "--ragged", "-c", "--sql", `SELECT a, "3" FROM _`}, stdin_text = "a,b\n1,2\n3,4,extra\n", want_stdout = "{\"a\":\"1\",\"3\":null}\n{\"a\":\"3\",\"3\":\"extra\"}\n")
		expect_cli(t, {"--sql", "SELECT id, name FROM _ WHERE id > 999", "--to", "csv"}, stdin_text = `[{"id":1,"name":"a"}]`, want_stdout = "id,name\n")
		expect_cli(t, {"-n", "-c", "--sql", `SELECT DATE('2026-03-15T23:30:00+02:00') AS d, DATE_DIFF('day', '2026-03-01', '2026-03-15') AS dd, STRFTIME('2026-03-15T14:05:09Z', '%Y/%m/%d') AS sf, DATE_TRUNC('day', '2026-03-15T23:30:00+02:00') AS dt`}, want_stdout = "{\"d\":\"2026-03-15\",\"dd\":14,\"sf\":\"2026/03/15\",\"dt\":\"2026-03-15T00:00:00+02:00\"}\n")
		expect_cli(t, {"-c", "--sql", `SELECT QUANTILE(x, 0.95) AS q95, COUNT(*) FILTER (WHERE x > 5) AS big FROM _`}, stdin_text = `[{"x":1},{"x":2},{"x":3},{"x":4},{"x":5},{"x":6},{"x":7},{"x":8},{"x":9},{"x":10}]`, want_stdout = "{\"q95\":9.55,\"big\":5}\n")
	}

	// 7. --records on JSON array (check + schema infer) and warnings-only JUnit.
	{
		sch := write_tmp_file(t, dir, "rec.schema.json", transmute([]u8)string(`{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}`)); defer delete(sch)
		arr := write_tmp_file(t, dir, "arr.json", transmute([]u8)string("[{\"id\":1},{\"id\":\"bad\"}]\n")); defer delete(arr)
		rc := invoke({"check", "--records", "--schema", sch, arr}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 1)
		testing.expect(t, strings.contains(rc.stderr, "expected integer"), rc.stderr)
		ri := invoke({"schema", "infer", "--records", arr}); defer run_out_destroy(&ri)
		testing.expect_value(t, ri.code, 0)
		testing.expect(t, strings.contains(ri.stdout, `"type": "object"`), ri.stdout)

		rju := invoke_str({"check", "--sq", `check { warn input.id > 10 else "low" }`, "--report", "junit"}, `{"id":1}`); defer run_out_destroy(&rju)
		testing.expect_value(t, rju.code, 0)
		testing.expect(t, strings.contains(rju.stdout, `failures="0"`) && strings.contains(rju.stdout, `<system-out>`), rju.stdout)
	}

	// 8. --from csv --infer mixed-type column exports cleanly to Parquet & Arrow.
	{
		csv_in := "city,zip\nLA,90210\nBoston,02139\n"
		rp := invoke_str({"fmt", "--infer", "--from", "csv", "--to", "parquet"}, csv_in); defer run_out_destroy(&rp)
		testing.expectf(t, rp.code == 0 && len(rp.stdout) > 0, "csv->parquet failed: code=%d stderr=%q", rp.code, rp.stderr)
		ra := invoke_str({"fmt", "--infer", "--from", "csv", "--to", "arrow"}, csv_in); defer run_out_destroy(&ra)
		testing.expectf(t, ra.code == 0 && len(ra.stdout) > 0, "csv->arrow failed: code=%d stderr=%q", ra.code, ra.stderr)
	}
}
