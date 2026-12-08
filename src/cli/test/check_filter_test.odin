package cli_tests

import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:testkit"

@(test)
check_filter_jq_and_jsonpath_over_json_schema_and_ddl :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	json_sch := write_tmp_file(t, dir, "user.json", transmute([]u8)string(`{
		"type": "object",
		"properties": {
			"user": {
				"type": "object",
				"properties": {
					"name": {"type": "string"},
					"age": {"type": "integer"}
				},
				"additionalProperties": false
			},
			"items": {
				"type": "array",
				"items": {
					"type": "object",
					"properties": {"sku": {"type": "string"}, "qty": {"type": "integer"}},
					"additionalProperties": false
				}
			}
		},
		"additionalProperties": false
	}`)); defer delete(json_sch)

	ddl_sch := write_tmp_file(t, dir, "users.sql", transmute([]u8)string(`
		CREATE TABLE users (
			id INTEGER PRIMARY KEY,
			email TEXT NOT NULL,
			active BOOLEAN
		);
	`)); defer delete(ddl_sch)

	csv_sch := write_tmp_file(t, dir, "table.json", transmute([]u8)string(`{
		"type": "array",
		"items": {
			"type": "object",
			"properties": {"id": {"type": "integer"}, "name": {"type": "string"}},
			"additionalProperties": false
		}
	}`)); defer delete(csv_sch)

	// Valid jq filter (also works with TTY stdout/stdin without printing usage).
	{
		r := invoke({"check", "--filter", ".user.name", "--schema", json_sch}, nil, stdout_tty = true, stdin_tty = true)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "")
		testing.expect_value(t, r.stderr, "")
	}
	// Invalid jq filter with "did you mean".
	{
		r := invoke({"check", "--filter", ".user.nmae", "--schema", json_sch})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, `unknown property "nmae"`), r.stderr)
		testing.expect(t, strings.contains(r.stderr, `did you mean "name"?`), r.stderr)
	}
	// Whole-op jq filter catches typo.
	{
		r := invoke({"check", "--filter", "select(.usre == 1)", "--schema", json_sch})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, `did you mean "user"?`), r.stderr)
	}
	// Optional access suppressed.
	{
		r := invoke({"check", "--filter", ".maybe_missing?", "--schema", json_sch})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}
	// `--arg` variable binding compiles cleanly with `check --filter`.
	{
		r := invoke({"check", "--arg", "want", "ada", "--filter", `select(.user.name == $want) | .user.age`, "--schema", json_sch})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}
	// RFC 9535 JSONPath (`--jsonpath` and `--path`).
	{
		r := invoke({"check", "--jsonpath", "--filter", "$.items[*].sku", "--schema", json_sch})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}
	{
		r := invoke({"check", "--jsonpath", "--filter", "$.items[*].suk", "--schema", json_sch})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "$.items[*].suk") && strings.contains(r.stderr, `did you mean "sku"?`), r.stderr)
	}
	{
		r := invoke({"check", "--jsonpath", "--filter", `$.items[?@.qyt > 0]`, "--schema", json_sch})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, `did you mean "qty"?`), r.stderr)
	}
	// SQL DDL schema with jq and JSONPath.
	{
		r_ok := invoke({"check", "--filter", ".email", "--schema", ddl_sch}); defer run_out_destroy(&r_ok)
		testing.expect_value(t, r_ok.code, 0)

		r_bad := invoke({"check", "--filter", ".emial", "--schema", ddl_sch}); defer run_out_destroy(&r_bad)
		testing.expect_value(t, r_bad.code, 1)
		testing.expect(t, strings.contains(r_bad.stderr, `did you mean "email"?`), r_bad.stderr)

		r_jp := invoke({"check", "--jsonpath", "--filter", "$.emial", "--schema", ddl_sch}); defer run_out_destroy(&r_jp)
		testing.expect_value(t, r_jp.code, 1)
		testing.expect(t, strings.contains(r_jp.stderr, `did you mean "email"?`), r_jp.stderr)
	}
	// DSV `--from csv`, `--infer`, `--no-header`, `-s`, `-R`, `-n`.
	{
		r1 := invoke({"check", "--from", "csv", "--filter", ".name", "--schema", csv_sch}); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)

		r2 := invoke({"check", "--from", "csv", "--filter", ".nmae", "--schema", csv_sch}); defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 1)

		r3 := invoke({"check", "--from", "csv", "--filter", ".id[0:2]", "--schema", csv_sch}); defer run_out_destroy(&r3)
		testing.expect_value(t, r3.code, 0)

		r4 := invoke({"check", "--from", "csv", "--infer", "--filter", ".id[0:2]", "--schema", csv_sch}); defer run_out_destroy(&r4)
		testing.expect_value(t, r4.code, 1)

		r5 := invoke({"check", "--from", "csv", "--no-header", "--filter", ".[0]", "--schema", csv_sch}); defer run_out_destroy(&r5)
		testing.expect_value(t, r5.code, 0)

		r6 := invoke({"check", "--from", "csv", "--no-header", "--filter", ".name", "--schema", csv_sch}); defer run_out_destroy(&r6)
		testing.expect_value(t, r6.code, 1)

		rs := invoke({"check", "-s", "--filter", ".[0].email", "--schema", ddl_sch}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 0)

		rr := invoke({"check", "-R", "--filter", ".email", "--schema", ddl_sch}); defer run_out_destroy(&rr)
		testing.expect_value(t, rr.code, 1)

		rn := invoke({"check", "-n", "--filter", ".email", "--schema", ddl_sch}); defer run_out_destroy(&rn)
		testing.expect_value(t, rn.code, 1)
	}
	// `--from-file` (`-f`), `--report problem`, `--max-errors`, and `schema check --filter`.
	{
		jq_file := write_tmp_file(t, dir, "q.jq", transmute([]u8)string(".user.nmae\n")); defer delete(jq_file)
		rf := invoke({"check", "-f", "--filter", jq_file, "--schema", json_sch}); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 1)
		testing.expect(t, strings.contains(rf.stderr, `did you mean "name"?`), rf.stderr)

		rp := invoke({"check", "--filter", ".user.nmae", "--schema", json_sch, "--report", "problem"}); defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 1)
		testing.expect(t, engine.validate(transmute([]u8)strings.trim_space(rp.stdout), engine.spec_of_id(.Json), {}) == nil, rp.stdout)
		testing.expect(t, strings.contains(rp.stdout, `"status":422`) && strings.contains(rp.stdout, `"suggestion":"name"`), rp.stdout)

		rm := invoke({"check", "--filter", ".usre, .itmes", "--schema", json_sch, "--max-errors", "1"}); defer run_out_destroy(&rm)
		testing.expect_value(t, rm.code, 1)
		testing.expect(t, strings.contains(rm.stderr, "--max-errors 1"), rm.stderr)

		rsc := invoke({"schema", "check", "--filter", ".user.nmae", "--schema", json_sch}); defer run_out_destroy(&rsc)
		testing.expect_value(t, rsc.code, 1)
	}
	// Exit codes: syntax error => 3, usage/schema conflicts => 2.
	{
		r_jq_syn := invoke({"check", "--filter", ".[", "--schema", json_sch}); defer run_out_destroy(&r_jq_syn)
		testing.expect_value(t, r_jq_syn.code, 3)

		r_jp_syn := invoke({"check", "--jsonpath", "--filter", "$[", "--schema", json_sch}); defer run_out_destroy(&r_jp_syn)
		testing.expect_value(t, r_jp_syn.code, 3)

		r_no_sch := invoke({"check", "--filter", ".a"}); defer run_out_destroy(&r_no_sch)
		testing.expect_value(t, r_no_sch.code, 2)

		r_files := invoke({"check", "--filter", ".a", "--schema", json_sch, json_sch}); defer run_out_destroy(&r_files)
		testing.expect_value(t, r_files.code, 2)

		r_wrong_cmd := invoke({"fmt", "--filter", ".a", "--schema", json_sch}); defer run_out_destroy(&r_wrong_cmd)
		testing.expect_value(t, r_wrong_cmd.code, 2)

		r_basic := invoke({"check", "--filter", ".a", "--schema", json_sch, "--report", "basic"}); defer run_out_destroy(&r_basic)
		testing.expect_value(t, r_basic.code, 2)

		r_glob := invoke({"check", "--filter", ".a", "--schema", json_sch, "-g", "*.json"}); defer run_out_destroy(&r_glob)
		testing.expect_value(t, r_glob.code, 2)

		r_ff := invoke({"check", "--filter", ".a", "--schema", json_sch, "--files-from", json_sch}); defer run_out_destroy(&r_ff)
		testing.expect_value(t, r_ff.code, 2)

		r_ni := invoke({"check", "--filter", ".a", "--schema", json_sch, "--no-ignore"}); defer run_out_destroy(&r_ni)
		testing.expect_value(t, r_ni.code, 2)

		missing_sch := join_path(t, dir, "missing.json"); defer delete(missing_sch)
		r_missing_sch := invoke({"check", "--filter", ".a", "--schema", missing_sch}); defer run_out_destroy(&r_missing_sch)
		testing.expect_value(t, r_missing_sch.code, 2)
	}
	// Static jq idioms (`del`, nested/compound updates, `arrays`, `if type == ...`) must not false-positive.
	for ok_f in ([]string{
		`del(.deprecated)`,
		`.meta.version = "1"`,
		`.extra //= "default"`,
		`.count += 1`,
		`.new |= 42`,
		`def first_or_self: (arrays | .[0]) // .; first_or_self`,
		`if type == "array" then .[0] else . end`,
	}) {
		r := invoke({"check", "--filter", ok_f, "--schema", json_sch}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "filter %q failed unexpectedly: %s", ok_f, r.stderr)
	}
	// `schema check --xml-arrays` is accepted (matches `HELP_SCHEMA_CHECK`), while DSV-only input flags
	// are rejected when `--from` is explicitly a non-tabular format.
	{
		xml_f := write_tmp_file(t, dir, "doc.xml", transmute([]u8)string("<root><item>a</item></root>")); defer delete(xml_f)
		r_xml := invoke({"schema", "check", "--xml-arrays", "auto", xml_f}); defer run_out_destroy(&r_xml)
		testing.expect_value(t, r_xml.code, 0)

		for bad_dsv in ([][]string{
			{"--from", "xml", "--no-header", "."},
			{"--from", "json", "--delimiter", ";", "."},
			{"--from", "yaml", "--ragged", "."},
			{"--from", "toml", "--lazy-quotes", "."},
			{"--from", "json", "--comment", "#", "."},
		}) {
			r := invoke_str(bad_dsv, "{}"); defer run_out_destroy(&r)
			testing.expectf(t, r.code == 2, "args=%v: expected exit 2, got %d (stderr=%q)", bad_dsv, r.code, r.stderr)
			testing.expectf(t, strings.contains(r.stderr, "CSV/TSV/DSV"), "args=%v: stderr=%q", bad_dsv, r.stderr)
		}
	}
}
