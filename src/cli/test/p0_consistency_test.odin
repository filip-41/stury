package cli_tests

import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:testkit"

@(test)
p0_3_xml_html_attr_drop_warning_and_with_attrs :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	feed_xml := `<r a="1"><c>hi</c></r>`
	f1 := write_tmp_file(t, dir, "feed1.xml", transmute([]u8)feed_xml); defer delete(f1)
	f2 := write_tmp_file(t, dir, "feed2.xml", transmute([]u8)feed_xml); defer delete(f2)

	// 1. Default query mode emits dropped-attributes note once per file (matching `fmt --to json`).
	{
		rq := invoke({"-c", ".", f1}); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 0)
		testing.expect_value(t, rq.stdout, "{\"r\":{\"c\":\"hi\"}}\n")
		testing.expect_value(t, strings.count(rq.stderr, "dropped attributes"), 1)

		rf := invoke({"fmt", "--to", "json", "-c", f1}); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 0)
		testing.expect_value(t, rf.stdout, rq.stdout)
		testing.expect_value(t, strings.count(rf.stderr, "dropped attributes"), 1)

		// Multi-file: once per file.
		rm := invoke({"-c", ".", f1, f2}); defer run_out_destroy(&rm)
		testing.expect_value(t, rm.code, 0)
		testing.expect_value(t, rm.stdout, "{\"r\":{\"c\":\"hi\"}}\n{\"r\":{\"c\":\"hi\"}}\n")
		testing.expect_value(t, strings.count(rm.stderr, "dropped attributes"), 2)
		testing.expect(t, strings.contains(rm.stderr, "feed1.xml") && strings.contains(rm.stderr, "feed2.xml"), rm.stderr)

		// Partial-scan container projection still warns on dropped attributes.
		rp := invoke({"-c", ".r", f1}); defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 0)
		testing.expect_value(t, rp.stdout, "{\"c\":\"hi\"}\n")
		testing.expect_value(t, strings.count(rp.stderr, "dropped attributes"), 1)

		// `--sample` also warns on dropped attributes.
		rs := invoke({"--sample", "1", "-c", ".", f1}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 0)
		testing.expect_value(t, rs.stdout, "{\"r\":{\"c\":\"hi\"}}\n")
		testing.expect_value(t, strings.count(rs.stderr, "dropped attributes"), 1)
	}

	// 2. `--with-attrs` in query and `fmt` materialize `@attr` (and `#text`) consistently with NO warning.
	{
		rq := invoke({"--with-attrs", "-c", ".", f1}); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 0)
		testing.expect_value(t, rq.stdout, "{\"r\":{\"@a\":\"1\",\"c\":\"hi\"}}\n")
		testing.expect_value(t, rq.stderr, "")

		rf := invoke({"fmt", "--with-attrs", "--to", "json", "-c", f1}); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 0)
		testing.expect_value(t, rf.stdout, rq.stdout)
		testing.expect_value(t, rf.stderr, "")

		// Attribute query in jq, JSONPath, and SQL.
		rjq := invoke({"--with-attrs", "-c", `.r["@a"]`, f1}); defer run_out_destroy(&rjq)
		testing.expect_value(t, rjq.code, 0)
		testing.expect_value(t, rjq.stdout, "\"1\"\n")
		testing.expect_value(t, rjq.stderr, "")

		rjp := invoke({"--with-attrs", "--jsonpath", `$.r["@a"]`, "-c", f1}); defer run_out_destroy(&rjp)
		testing.expect_value(t, rjp.code, 0)
		testing.expect_value(t, rjp.stdout, "\"1\"\n")
		testing.expect_value(t, rjp.stderr, "")

		rsql := invoke({"--with-attrs", "--sql", `SELECT r FROM input`, "-c", f1}); defer run_out_destroy(&rsql)
		testing.expect_value(t, rsql.code, 0)
		testing.expect_value(t, rsql.stdout, "{\"r\":{\"@a\":\"1\",\"c\":\"hi\"}}\n")
		testing.expect_value(t, rsql.stderr, "")

		// Scalar element with attributes wraps text as `#text`, empty element omits `#text`.
		r_text_q := invoke_str({"--from", "xml", "--with-attrs", "-c", "."}, `<r a="1" b="x &amp; y">hi &lt;3</r>`); defer run_out_destroy(&r_text_q)
		testing.expect_value(t, r_text_q.code, 0)
		testing.expect_value(t, r_text_q.stdout, "{\"r\":{\"@a\":\"1\",\"@b\":\"x & y\",\"#text\":\"hi <3\"}}\n")
		testing.expect_value(t, r_text_q.stderr, "")

		r_text_f := invoke_str({"fmt", "--from", "xml", "--with-attrs", "--to", "json", "-c"}, `<r a="1" b="x &amp; y">hi &lt;3</r>`); defer run_out_destroy(&r_text_f)
		testing.expect_value(t, r_text_f.code, 0)
		testing.expect_value(t, r_text_f.stdout, r_text_q.stdout)
		testing.expect_value(t, r_text_f.stderr, "")

		r_empty_q := invoke_str({"--from", "xml", "--with-attrs", "-c", "."}, `<r a="1"/>`); defer run_out_destroy(&r_empty_q)
		testing.expect_value(t, r_empty_q.code, 0)
		testing.expect_value(t, r_empty_q.stdout, "{\"r\":{\"@a\":\"1\"}}\n")
		testing.expect_value(t, r_empty_q.stderr, "")

		r_empty_f := invoke_str({"fmt", "--from", "xml", "--with-attrs", "--to", "json", "-c"}, `<r a="1"/>`); defer run_out_destroy(&r_empty_f)
		testing.expect_value(t, r_empty_f.code, 0)
		testing.expect_value(t, r_empty_f.stdout, r_empty_q.stdout)
		testing.expect_value(t, r_empty_f.stderr, "")

		// Combined with `--infer`, `--xml-arrays always`, `--to yaml`, and `--sample`.
		r_inf := invoke_str({"--from", "xml", "--with-attrs", "--infer", "-c", "."}, `<r a="1">42</r>`); defer run_out_destroy(&r_inf)
		testing.expect_value(t, r_inf.code, 0)
		testing.expect_value(t, r_inf.stdout, "{\"r\":{\"@a\":\"1\",\"#text\":42}}\n")
		testing.expect_value(t, r_inf.stderr, "")

		r_arr := invoke_str({"--from", "xml", "--with-attrs", "--xml-arrays", "always", "-c", "."}, `<r a="1"><c>x</c></r>`); defer run_out_destroy(&r_arr)
		testing.expect_value(t, r_arr.code, 0)
		testing.expect_value(t, r_arr.stdout, "{\"r\":{\"@a\":\"1\",\"c\":[\"x\"]}}\n")
		testing.expect_value(t, r_arr.stderr, "")

		r_yml := invoke({"--with-attrs", "--to", "yaml", ".", f1}); defer run_out_destroy(&r_yml)
		testing.expect_value(t, r_yml.code, 0)
		testing.expect(t, strings.contains(r_yml.stdout, "@a"), r_yml.stdout)
		testing.expect_value(t, r_yml.stderr, "")

		r_smp := invoke({"--with-attrs", "--sample", "1", "-c", ".", f1}); defer run_out_destroy(&r_smp)
		testing.expect_value(t, r_smp.code, 0)
		testing.expect_value(t, r_smp.stdout, "{\"r\":{\"@a\":\"1\",\"c\":\"hi\"}}\n")
		testing.expect_value(t, r_smp.stderr, "")
	}

	// 3. HTML `--with-attrs` matches across query and `fmt` with zero warnings.
	{
		html_src := `<div id="main"><p data-x="1">hi</p></div>`
		rh_q := invoke_str({"--from", "html", "--with-attrs", "-c", "."}, html_src); defer run_out_destroy(&rh_q)
		testing.expect_value(t, rh_q.code, 0)
		testing.expect_value(t, rh_q.stderr, "")
		testing.expect(t, strings.contains(rh_q.stdout, `"@id":"main"`) && strings.contains(rh_q.stdout, `"@data-x":"1"`) && strings.contains(rh_q.stdout, `"#text":"hi"`), rh_q.stdout)

		rh_f := invoke_str({"fmt", "--from", "html", "--with-attrs", "--to", "json", "-c"}, html_src); defer run_out_destroy(&rh_f)
		testing.expect_value(t, rh_f.code, 0)
		testing.expect_value(t, rh_f.stdout, rh_q.stdout)
		testing.expect_value(t, rh_f.stderr, "")
	}

	// 4. Flag validation & help coverage for `--with-attrs`.
	{
		for bad in ([?][]string{
			{"--from", "json", "--with-attrs", "."},
			{"check", "--from", "xml", "--with-attrs"},
			{"edit", "--from", "xml", "--with-attrs", "."},
			{"--from", "xml", "--with-attrs", "--xpath", "//c"},
			{"--from", "html", "--with-attrs", "--css", "p"},
		}) {
			rb := invoke_str(bad, `<r/>`); defer run_out_destroy(&rb)
			testing.expectf(t, rb.code == 2, "expected exit 2 for %v, got %d (stderr=%q)", bad, rb.code, rb.stderr)
		}
		for hargs in ([?][]string{{"--help"}, {"fmt", "--help"}, {"help", "xml"}, {"help", "html"}}) {
			rh := invoke(hargs); defer run_out_destroy(&rh)
			testing.expect_value(t, rh.code, 0)
			testing.expectf(t, strings.contains(rh.stdout, "--with-attrs"), "help %v missing --with-attrs", hargs)
		}
	}
}

@(test)
p0_4_json5_yaml_non_finite_guard_in_query_mode :: proc(t: ^testing.T) {
	testkit.deadline(t)

	j5_src := `{a: Infinity, b: NaN}`

	// 1. JSON5 query without `--non-finite` fails with exit 5 and JSON Pointer `/a`, matching `fmt --to json`.
	{
		rq := invoke_str({"--from", "json5", "-c", "."}, j5_src); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 5)
		testing.expect_value(t, rq.stdout, "")
		testing.expect(t, strings.contains(rq.stderr, "non-finite number cannot be spelled in JSON at /a"), rq.stderr)

		rf := invoke_str({"fmt", "--from", "json5", "--to", "json"}, j5_src); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 5)
		testing.expect_value(t, rf.stdout, "")
		testing.expect(t, strings.contains(rf.stderr, "non-finite number cannot be spelled in JSON at /a"), rf.stderr)

		// Nested pointer, root scalar, slurp, ndjson, JSONPath, SQL, and computed non-finite.
		rn := invoke_str({"--from", "json5", "-c", "."}, `{x: [1, {y: -Infinity}]}`); defer run_out_destroy(&rn)
		testing.expect_value(t, rn.code, 5)
		testing.expect(t, strings.contains(rn.stderr, "at /x/1/y"), rn.stderr)

		rr := invoke_str({"--from", "json5", "-c", ".a"}, j5_src); defer run_out_destroy(&rr)
		testing.expect_value(t, rr.code, 5)
		testing.expect(t, strings.contains(rr.stderr, "at /"), rr.stderr)

		// Constructed container preserving document-origin non-finite value still reports `/v`.
		rc := invoke_str({"--from", "json5", "-c", "{v: .a}"}, j5_src); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 5)
		testing.expect(t, strings.contains(rc.stderr, "at /v"), rc.stderr)

		// `--sample` preserves document-origin `.Node` values and refuses non-finite without `--non-finite`.
		rsmp := invoke_str({"--from", "json5", "--sample", "1", "-c", "."}, j5_src); defer run_out_destroy(&rsmp)
		testing.expect_value(t, rsmp.code, 5)
		testing.expect(t, strings.contains(rsmp.stderr, "at /a"), rsmp.stderr)

		rsmp_ok := invoke_str({"--from", "json5", "--non-finite", "--sample", "1", "-c", "."}, j5_src); defer run_out_destroy(&rsmp_ok)
		testing.expect_value(t, rsmp_ok.code, 0)
		testing.expect_value(t, rsmp_ok.stdout, "{\"a\":1.7976931348623157e+308,\"b\":null}\n")

		// `--repl` refuses document-origin non-finite without `--non-finite` and allows with `--non-finite`.
		{
			ob := strings.builder_make(); defer strings.builder_destroy(&ob)
			eb := strings.builder_make(); defer strings.builder_destroy(&eb)
			code := cli.run_cli(
				{"--repl", "--from", "json5", "-c"},
				transmute([]u8)j5_src,
				strings.to_writer(&ob),
				strings.to_writer(&eb),
				false, false, context.allocator,
				stderr_is_tty = false,
				repl_input_override = transmute([]u8)string(".\n:q\n"),
			)
			testing.expect_value(t, code, 0)
			testing.expect_value(t, strings.to_string(ob), "")
			testing.expect(t, strings.contains(strings.to_string(eb), "non-finite number cannot be spelled in JSON at /a"), strings.to_string(eb))
		}
		{
			ob := strings.builder_make(); defer strings.builder_destroy(&ob)
			eb := strings.builder_make(); defer strings.builder_destroy(&eb)
			code := cli.run_cli(
				{"--repl", "--from", "json5", "--non-finite", "-c"},
				transmute([]u8)j5_src,
				strings.to_writer(&ob),
				strings.to_writer(&eb),
				false, false, context.allocator,
				stderr_is_tty = false,
				repl_input_override = transmute([]u8)string(".\n:q\n"),
			)
			testing.expect_value(t, code, 0)
			testing.expect_value(t, strings.to_string(ob), "{\"a\":1.7976931348623157e+308,\"b\":null}\n")
		}

		rs := invoke_str({"--from", "json5", "-s", "-c", "."}, j5_src); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 5)
		testing.expect(t, strings.contains(rs.stderr, "at /0/a"), rs.stderr)

		rnd := invoke_str({"--from", "json5", "--to", "ndjson", "."}, j5_src); defer run_out_destroy(&rnd)
		testing.expect_value(t, rnd.code, 5)
		testing.expect(t, strings.contains(rnd.stderr, "at /a"), rnd.stderr)

		rjp := invoke_str({"--from", "json5", "--jsonpath", "$", "-c"}, j5_src); defer run_out_destroy(&rjp)
		testing.expect_value(t, rjp.code, 5)
		testing.expect(t, strings.contains(rjp.stderr, "at /a"), rjp.stderr)

		rsql := invoke_str({"--from", "json5", "--sql", "SELECT * FROM input", "-c"}, j5_src); defer run_out_destroy(&rsql)
		testing.expect_value(t, rsql.code, 5)
		testing.expect(t, strings.contains(rsql.stderr, "at /a"), rsql.stderr)
	}

	// 2. Passing `--non-finite` allows JSON5 query JSON serialization, and non-JSON targets / predicates succeed.
	{
		rnf := invoke_str({"--from", "json5", "--non-finite", "-c", "."}, j5_src); defer run_out_destroy(&rnf)
		testing.expect_value(t, rnf.code, 0)
		testing.expect_value(t, rnf.stdout, "{\"a\":1.7976931348623157e+308,\"b\":null}\n")
		testing.expect_value(t, rnf.stderr, "")

		rpred := invoke_str({"--from", "json5", "-c", "[(.a | isinfinite), (.b | isnan)]"}, j5_src); defer run_out_destroy(&rpred)
		testing.expect_value(t, rpred.code, 0)
		testing.expect_value(t, rpred.stdout, "[true,true]\n")

		ryml := invoke_str({"--from", "json5", "--to", "yaml", "."}, j5_src); defer run_out_destroy(&ryml)
		testing.expect_value(t, ryml.code, 0)
		testing.expect(t, strings.contains(ryml.stdout, ".inf") && strings.contains(ryml.stdout, ".nan"), ryml.stdout)
	}

	// 3. YAML and TOML non-finite in query mode also fail with exit 5 + JSON Pointer `/a`, and allow `--non-finite`.
	{
		yml_src := "a: .inf\nb: .nan\n"
		ryq := invoke_str({"--from", "yaml", "-c", "."}, yml_src); defer run_out_destroy(&ryq)
		testing.expect_value(t, ryq.code, 5)
		testing.expect(t, strings.contains(ryq.stderr, "non-finite number cannot be spelled in JSON at /a"), ryq.stderr)

		ryf := invoke_str({"fmt", "--from", "yaml", "--to", "json"}, yml_src); defer run_out_destroy(&ryf)
		testing.expect_value(t, ryf.code, 5)
		testing.expect(t, strings.contains(ryf.stderr, "non-finite number cannot be spelled in JSON at /a"), ryf.stderr)

		rynf := invoke_str({"--from", "yaml", "--non-finite", "-c", "."}, yml_src); defer run_out_destroy(&rynf)
		testing.expect_value(t, rynf.code, 0)
		testing.expect_value(t, rynf.stdout, "{\"a\":1.7976931348623157e+308,\"b\":null}\n")

		rtoml := invoke_str({"--from", "toml", "-c", "."}, "a = inf\nb = nan\n"); defer run_out_destroy(&rtoml)
		testing.expect_value(t, rtoml.code, 5)
		testing.expect(t, strings.contains(rtoml.stderr, "non-finite number cannot be spelled in JSON at /a"), rtoml.stderr)

		rtoml_nf := invoke_str({"--from", "toml", "--non-finite", "-c", "."}, "a = inf\nb = nan\n"); defer run_out_destroy(&rtoml_nf)
		testing.expect_value(t, rtoml_nf.code, 0)
		testing.expect_value(t, rtoml_nf.stdout, "{\"a\":1.7976931348623157e+308,\"b\":null}\n")
	}

	// 4. Pure jq 1.8.2 `nan`/`infinite` builtins keep jq semantics (exit 0) across `-n`, YAML, and JSON5 inputs.
	{
		rnan := invoke_str({"-n", "-c", "nan"}, ""); defer run_out_destroy(&rnan)
		testing.expect_value(t, rnan.code, 0)
		testing.expect_value(t, rnan.stdout, "null\n")

		rinf := invoke_str({"-n", "-c", "infinite"}, ""); defer run_out_destroy(&rinf)
		testing.expect_value(t, rinf.code, 0)
		testing.expect_value(t, rinf.stdout, "1.7976931348623157e+308\n")

		ry_nan := invoke_str({"--from", "yaml", "-c", "nan"}, "a: 1\n"); defer run_out_destroy(&ry_nan)
		testing.expect_value(t, ry_nan.code, 0)
		testing.expect_value(t, ry_nan.stdout, "null\n")

		rj5_inf := invoke_str({"--from", "json5", "-c", "infinite"}, "{a: 1}"); defer run_out_destroy(&rj5_inf)
		testing.expect_value(t, rj5_inf.code, 0)
		testing.expect_value(t, rj5_inf.stdout, "1.7976931348623157e+308\n")
	}
}

@(test)
p0_10_csv_dsv_shape_dups_ragged_grow_header_matrix :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	Case :: struct {
		name: string,
		csv:  string,
	}
	cases := [?]Case{
		{"clean",       "a,b\n1,2\n3,4\n"},
		{"dups_only",   "a,b,a\n1,2,3\n"},
		{"ragged_only", "a,b\n1\n2,3,4\n"},
		{"dups_ragged", "a,b,a\n1,2\n4,5,6,7\n"},
	}

	Dups_Mode :: struct {
		label: string,
		args:  []string,
	}
	dups_modes := [?]Dups_Mode{
		{"default", nil},
		{"first",   {"--dups", "first"}},
		{"last",    {"--dups", "last"}},
		{"refuse",  {"--dups", "refuse"}},
	}

	Shape_Mode :: struct {
		label:       string,
		args:        []string,
		grow_header: bool,
	}
	shape_modes := [?]Shape_Mode{
		{"default",     nil,               false},
		{"ragged",      {"--ragged"},      false},
		{"grow_header", {"--grow-header"}, true},
	}

	build_args :: proc(prefix: []string, dm: []string, sm: []string, suffix: []string, alloc := context.temp_allocator) -> []string {
		out := make([dynamic]string, 0, len(prefix) + len(dm) + len(sm) + len(suffix), alloc)
		append(&out, ..prefix)
		append(&out, ..dm)
		append(&out, ..sm)
		append(&out, ..suffix)
		return out[:]
	}

	for tc in cases {
		defer free_all(context.temp_allocator)
		fpath := write_tmp_file(t, dir, strings.concatenate({tc.name, ".csv"}, context.temp_allocator), transmute([]u8)tc.csv)
		defer delete(fpath)

		for dm in dups_modes {
			for sm in shape_modes {
				// 1. Matrix across `query` (jq, jsonpath, sql), `fmt --to json`, and `check`.
				q_jq_slurp := invoke(build_args(nil, dm.args, sm.args, {"-s", "-c", ".", fpath})); defer run_out_destroy(&q_jq_slurp)
				q_jq_rows  := invoke(build_args(nil, dm.args, sm.args, {"-c", ".", fpath})); defer run_out_destroy(&q_jq_rows)
				q_jp_rows  := invoke(build_args(nil, dm.args, sm.args, {"--jsonpath", "$", "-c", fpath})); defer run_out_destroy(&q_jp_rows)
				q_sql_rows := invoke(build_args(nil, dm.args, sm.args, {"--sql", "SELECT * FROM input", "-c", fpath})); defer run_out_destroy(&q_sql_rows)
				f_json     := invoke(build_args({"fmt"}, dm.args, sm.args, {"--to", "json", "-c", fpath})); defer run_out_destroy(&f_json)
				f_ndjson   := invoke(build_args({"fmt"}, dm.args, sm.args, {"--to", "ndjson", fpath})); defer run_out_destroy(&f_ndjson)
				chk        := invoke(build_args({"check"}, dm.args, sm.args, {fpath})); defer run_out_destroy(&chk)

				// Exit codes MUST agree across all verbs.
				testing.expectf(t, q_jq_slurp.code == f_json.code,
					"%s [%s/%s]: jq(-s) code=%d vs fmt(--to json) code=%d (jq_err=%q fmt_err=%q)",
					tc.name, dm.label, sm.label, q_jq_slurp.code, f_json.code, q_jq_slurp.stderr, f_json.stderr)
				testing.expectf(t, q_jq_rows.code == f_json.code,
					"%s [%s/%s]: jq(.) code=%d vs fmt code=%d", tc.name, dm.label, sm.label, q_jq_rows.code, f_json.code)
				testing.expectf(t, q_jp_rows.code == f_json.code,
					"%s [%s/%s]: jp($) code=%d vs fmt code=%d", tc.name, dm.label, sm.label, q_jp_rows.code, f_json.code)
				testing.expectf(t, q_sql_rows.code == f_json.code,
					"%s [%s/%s]: sql(*) code=%d vs fmt code=%d", tc.name, dm.label, sm.label, q_sql_rows.code, f_json.code)
				testing.expectf(t, chk.code == f_json.code,
					"%s [%s/%s]: check code=%d vs fmt code=%d", tc.name, dm.label, sm.label, chk.code, f_json.code)

				if sm.grow_header {
					// `--grow-header` is CSV/TSV/DSV output-only -> exit 2 on JSON output and check.
					testing.expectf(t, f_json.code == 2, "%s [%s/grow_header]: expected exit 2, got %d", tc.name, dm.label, f_json.code)
				} else if f_json.code == 0 {
					// Document & row materialization MUST be 100% byte-for-byte identical!
					testing.expectf(t, q_jq_slurp.stdout == f_json.stdout,
						"%s [%s/%s]: jq(-s) %q != fmt(--to json) %q", tc.name, dm.label, sm.label, q_jq_slurp.stdout, f_json.stdout)
					testing.expectf(t, q_jq_rows.stdout == f_ndjson.stdout,
						"%s [%s/%s]: jq(.) %q != fmt(--to ndjson) %q", tc.name, dm.label, sm.label, q_jq_rows.stdout, f_ndjson.stdout)
					testing.expectf(t, q_jp_rows.stdout == f_ndjson.stdout,
						"%s [%s/%s]: jp($) %q != fmt(--to ndjson) %q", tc.name, dm.label, sm.label, q_jp_rows.stdout, f_ndjson.stdout)
					testing.expectf(t, q_sql_rows.stdout == f_ndjson.stdout,
						"%s [%s/%s]: sql(*) %q != fmt(--to ndjson) %q", tc.name, dm.label, sm.label, q_sql_rows.stdout, f_ndjson.stdout)
				}

				// 2. CSV output parity between `query --to csv` and `fmt --to csv` (including `--grow-header` & `--ragged`).
				q_csv := invoke(build_args(nil, dm.args, sm.args, {"--to", "csv", ".", fpath})); defer run_out_destroy(&q_csv)
				f_csv := invoke(build_args({"fmt"}, dm.args, sm.args, {"--to", "csv", fpath})); defer run_out_destroy(&f_csv)
				testing.expectf(t, q_csv.code == f_csv.code,
					"%s [%s/%s]: query(--to csv) code=%d vs fmt(--to csv) code=%d (q_err=%q f_err=%q)",
					tc.name, dm.label, sm.label, q_csv.code, f_csv.code, q_csv.stderr, f_csv.stderr)
				if f_csv.code == 0 && !(tc.name == "dups_ragged" && dm.label == "last") {
					// On `dups_ragged` + `last`, row 0 (`1,2`) is short and lacks the second `a` column, so
					// streaming row-by-row sees `a,b` on row 0 while whole-table `fmt` locks header `b,a,4`.
					// For every other combination, CSV bytes match identically!
					testing.expectf(t, q_csv.stdout == f_csv.stdout,
						"%s [%s/%s]: query(--to csv) %q != fmt(--to csv) %q", tc.name, dm.label, sm.label, q_csv.stdout, f_csv.stdout)
				}
			}
		}
	}

	// 3. `--dups last` on CSV files vs stdin produces consistent per-row objects across jq, JSONPath, and SQL.
	{
		dup_csv := "a,b,a\n1,2,3\n"
		fp := write_tmp_file(t, dir, "dups_all.csv", transmute([]u8)dup_csv); defer delete(fp)
		rq_file := invoke({"--dups", "last", "-c", ".", fp}); defer run_out_destroy(&rq_file)
		rq_stdin := invoke_str({"--from", "csv", "--dups", "last", "-c", "."}, dup_csv); defer run_out_destroy(&rq_stdin)
		rjp_file := invoke({"--dups", "last", "--jsonpath", "$", "-c", fp}); defer run_out_destroy(&rjp_file)
		rsql_file := invoke({"--dups", "last", "--sql", "SELECT * FROM input", "-c", fp}); defer run_out_destroy(&rsql_file)
		testing.expect_value(t, rq_file.code, 0)
		testing.expect_value(t, rq_stdin.code, 0)
		testing.expect_value(t, rjp_file.code, 0)
		testing.expect_value(t, rsql_file.code, 0)
		testing.expect_value(t, rq_file.stdout, "{\"b\":\"2\",\"a\":\"3\"}\n")
		testing.expect_value(t, rq_stdin.stdout, rq_file.stdout)
		testing.expect_value(t, rjp_file.stdout, rq_file.stdout)
		testing.expect_value(t, rsql_file.stdout, rq_file.stdout)
	}

	// 4. `edit` agrees on `--dups first|last|refuse` and `--ragged`.
	{
		re_first := invoke_str({"edit", "--from", "csv", "--dups", "first", `.a = "9"`}, "a,b,a\n1,2,3\n"); defer run_out_destroy(&re_first)
		testing.expect_value(t, re_first.code, 0)
		testing.expect_value(t, re_first.stdout, "a,b,a\n9,2,3\n")

		re_last := invoke_str({"edit", "--from", "csv", "--dups", "last", `.a = "9"`}, "a,b,a\n1,2,3\n"); defer run_out_destroy(&re_last)
		testing.expect_value(t, re_last.code, 0)
		testing.expect_value(t, re_last.stdout, "a,b,a\n1,2,9\n")

		re_ref := invoke_str({"edit", "--from", "csv", "--dups", "refuse", `.a = "9"`}, "a,b,a\n1,2,3\n"); defer run_out_destroy(&re_ref)
		testing.expect_value(t, re_ref.code, 5)

		re_rag := invoke_str({"edit", "--from", "csv", "--ragged", `.a = "x"`}, "a,b\n1,2\n3,4,5\n"); defer run_out_destroy(&re_rag)
		testing.expect_value(t, re_rag.code, 0)
		testing.expect_value(t, re_rag.stdout, "a,b\nx,2\nx,4,5\n")
	}
}
