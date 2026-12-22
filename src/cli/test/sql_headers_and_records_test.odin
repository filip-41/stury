package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_zero_row_sql_headers :: proc(t: ^testing.T) {
	testkit.deadline(t)

	empty_rows := `[{"a":1,"b":"x"}]`
	// 1-column & multi-column 0-row CSV/TSV headers (including --no-header suppression)
	{
		r1 := invoke_str({"--sql", "SELECT a FROM input WHERE 1 = 0", "--to", "csv"}, empty_rows); defer run_out_destroy(&r1)
		testing.expectf(t, r1.code == 0, "stderr=%s", r1.stderr)
		testing.expect_value(t, r1.stdout, "a\n")

		r2 := invoke_str({"--sql", "SELECT b, a FROM input WHERE 1 = 0", "--to", "tsv"}, empty_rows); defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)
		testing.expect_value(t, r2.stdout, "b\ta\n")

		rnh := invoke_str({"--sql", "SELECT b, a FROM input WHERE 1 = 0", "--to", "csv", "--out-no-header"}, empty_rows); defer run_out_destroy(&rnh)
		testing.expect_value(t, rnh.code, 0)
		testing.expect_value(t, rnh.stdout, "")

		rsk := invoke_str({"--sql", "SELECT b, a FROM input WHERE 1 = 0", "--to", "csv", "--sort-keys"}, empty_rows); defer run_out_destroy(&rsk)
		testing.expect_value(t, rsk.code, 0)
		testing.expect_value(t, rsk.stdout, "a,b\n")

		// Pipeline SQL query (GROUP BY ... HAVING 1 = 0) also emits 0-row header.
		rpipe := invoke_str({"--sql", "SELECT a, COUNT(*) AS cnt FROM input GROUP BY a HAVING 1 = 0", "--to", "csv"}, empty_rows); defer run_out_destroy(&rpipe)
		testing.expect_value(t, rpipe.code, 0)
		testing.expect_value(t, rpipe.stdout, "a,cnt\n")
	}

	// 0-row Table and Markdown headers (including sort_keys, compact, out-no-header, GFM pipe escaping)
	{
		rt := invoke_str({"--sql", "SELECT a, b FROM input WHERE 1 = 0", "--to", "table"}, empty_rows); defer run_out_destroy(&rt)
		testing.expect_value(t, rt.code, 0)
		testing.expect_value(t, rt.stdout, "a  b\n-  -\n")

		rtnh := invoke_str({"--sql", "SELECT a, b FROM input WHERE 1 = 0", "--to", "table", "--out-no-header"}, empty_rows); defer run_out_destroy(&rtnh)
		testing.expect_value(t, rtnh.code, 0)
		testing.expect_value(t, rtnh.stdout, "")

		rmd := invoke_str({"--sql", `SELECT b AS "x|y", a FROM input WHERE 1 = 0`, "--to", "markdown", "--sort-keys", "-c"}, empty_rows); defer run_out_destroy(&rmd)
		testing.expect_value(t, rmd.code, 0)
		testing.expect_value(t, rmd.stdout, "| a | x\\|y |\n| --- | --- |\n")
	}

	// 0-row Parquet and Arrow synthesize schema from static SELECT columns and round-trip cleanly.
	{
		rpq := invoke_str({"--sql", "SELECT b, a FROM input WHERE 1 = 0", "--to", "parquet"}, empty_rows); defer run_out_destroy(&rpq)
		testing.expectf(t, rpq.code == 0 && len(rpq.stdout) > 0, "0-row parquet failed: code=%d stderr=%s", rpq.code, rpq.stderr)
		rpq_in := invoke_str({"inspect", "--from", "parquet"}, rpq.stdout); defer run_out_destroy(&rpq_in)
		testing.expectf(t, rpq_in.code == 0 && strings.contains(rpq_in.stdout, `"num_rows": 0`) && strings.contains(rpq_in.stdout, `"b"`) && strings.contains(rpq_in.stdout, `"a"`), "parquet inspect=%s stderr=%s", rpq_in.stdout, rpq_in.stderr)

		rar := invoke_str({"--sql", "SELECT b, a FROM input WHERE 1 = 0", "--to", "arrow"}, empty_rows); defer run_out_destroy(&rar)
		testing.expectf(t, rar.code == 0 && len(rar.stdout) > 0, "0-row arrow failed: code=%d stderr=%s", rar.code, rar.stderr)
		rar_in := invoke_str({"inspect", "--from", "arrow"}, rar.stdout); defer run_out_destroy(&rar_in)
		testing.expectf(t, rar_in.code == 0 && strings.contains(rar_in.stdout, `"num_rows": 0`) && strings.contains(rar_in.stdout, `"b"`) && strings.contains(rar_in.stdout, `"a"`), "arrow inspect=%s stderr=%s", rar_in.stdout, rar_in.stderr)
	}

	// Empty-column refusal message mentions --schema FILE.
	{
		re := invoke_str({"--to", "parquet"}, `[]`); defer run_out_destroy(&re)
		testing.expect_value(t, re.code, 5)
		testing.expect(t, strings.contains(re.stderr, "(or pass --schema FILE)"), re.stderr)
	}
}

@(test)
cli_xpath_xml_and_css_flags :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Unbound prefix suggests --xpath-ns (not --ns).
	{
		r := invoke_str({"--xpath", "//ns:a", "--from", "xml"}, `<ns:a xmlns:ns="urn:x">1</ns:a>`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 3)
		testing.expect(t, strings.contains(r.stderr, "--xpath-ns"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "--ns "), r.stderr)
	}
	// Embedded ~xpath(...) with unbound prefix fails at compile time (exit 3).
	{
		r := invoke_str({"--from", "xml", `~xpath("//ns:a")`}, `<ns:a xmlns:ns="urn:x">1</ns:a>`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 3)
	}
	// Refined XML array refusals.
	{
		re := invoke_str({"--to", "xml"}, `{"a":[]}`); defer run_out_destroy(&re)
		testing.expect_value(t, re.code, 5)
		testing.expect(t, strings.contains(re.stderr, "empty array cannot be spelled in XML"), re.stderr)

		rt := invoke_str({"--to", "xml"}, `{"a":[1,2]}`); defer run_out_destroy(&rt)
		testing.expect_value(t, rt.code, 5)
		testing.expect(t, strings.contains(rt.stderr, "XML cannot spell a repeated top-level element without an enclosing root (pass --root NAME)"), rt.stderr)

		rn := invoke_str({"--to", "xml"}, `{"r":{"a":[[1],[2]]}}`); defer run_out_destroy(&rn)
		testing.expect_value(t, rn.code, 5)
		testing.expect(t, strings.contains(rn.stderr, "array value cannot be spelled in XML"), rn.stderr)
	}
	// CSS :checked, :disabled, :contains("..." [i]) via CLI.
	{
		html_src := `<form><fieldset disabled><legend><input id="ok" type="checkbox" checked></legend><button id="no">Submit</button></fieldset><p id="p">Hello <b>World</b></p></form>`
		rc := invoke_str({"-r", "--from", "html", "--css", ":checked attr{id}"}, html_src); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		testing.expect_value(t, rc.stdout, "ok\n")

		rd := invoke_str({"-r", "--from", "html", "--css", "button:disabled attr{id}"}, html_src); defer run_out_destroy(&rd)
		testing.expect_value(t, rd.code, 0)
		testing.expect_value(t, rd.stdout, "no\n")

		rt := invoke_str({"-r", "--from", "html", "--css", `p:contains("hello world" i) attr{id}`}, html_src); defer run_out_destroy(&rt)
		testing.expect_value(t, rt.code, 0)
		testing.expect_value(t, rt.stdout, "p\n")
	}
}

@(test)
cli_records_and_sq_check_quarantine :: proc(t: ^testing.T) {
	testkit.deadline(t)

	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	arr_p := write_tmp_file(t, dir, "arr.json", transmute([]u8)string(`[{"id":1},{"id":-2},{"id":3}]`)); defer delete(arr_p)
	sch_p := write_tmp_file(t, dir, "sch.json", transmute([]u8)string(`{"type":"object","properties":{"id":{"type":"integer","minimum":1}},"required":["id"]}`)); defer delete(sch_p)
	quar_p := strings.concatenate({dir, "/quar.ndjson"}); defer delete(quar_p)

	// --sq 'check { ... }' --records arr.json works; non-check --sq --records exits 2.
	{
		rsq := invoke({"--sq", `check { assert input.id > 0 else "positive" }`, "--records", arr_p}); defer run_out_destroy(&rsq)
		testing.expectf(t, rsq.code == 1, "code=%d stderr=%s", rsq.code, rsq.stderr)

		rbad := invoke({"--sq", `input`, "--records", arr_p}); defer run_out_destroy(&rbad)
		testing.expect_value(t, rbad.code, 2)
	}
	// --quarantine emits valid array elements to stdout and invalid element to quarantine file.
	{
		rq := invoke({"check", "--schema", sch_p, "--records", "--quarantine", quar_p, arr_p}); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 1)
		testing.expect_value(t, rq.stdout, "{\"id\":1}\n{\"id\":3}\n")
	}
	// Multi-doc YAML `---` is preserved under --records (not collapsed into one doc).
	{
		ym_p := write_tmp_file(t, dir, "multi.yaml", transmute([]u8)string("---\nid: 1\n---\nid: -2\n---\nid: 3\n")); defer delete(ym_p)
		rm := invoke({"check", "--schema", sch_p, "--records", ym_p}); defer run_out_destroy(&rm)
		testing.expect_value(t, rm.code, 1)
		testing.expect(t, strings.contains(rm.stderr, "at /id"), rm.stderr)

		ri := invoke({"schema", "infer", "--records", ym_p}); defer run_out_destroy(&ri)
		testing.expectf(t, ri.code == 0 && strings.contains(ri.stdout, `"id"`), "infer multi.yaml: code=%d out=%s err=%s", ri.code, ri.stdout, ri.stderr)
	}
	// Single YAML array IS split under --records.
	{
		ya_p := write_tmp_file(t, dir, "arr.yaml", transmute([]u8)string("- id: 1\n- id: -2\n")); defer delete(ya_p)
		ry := invoke({"check", "--schema", sch_p, "--records", ya_p}); defer run_out_destroy(&ry)
		testing.expect_value(t, ry.code, 1)
		testing.expect(t, strings.contains(ry.stderr, "at /id"), ry.stderr)
	}
}
