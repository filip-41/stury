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
	expect_cli(t, {"check", "--filter", ".user.name", "--schema", json_sch}, want_stdout = "", stdout_tty = true, stdin_tty = true)

	// jq, RFC 9535 JSONPath, SQL DDL, and DSV filter checks.
	jq_file := write_tmp_str(t, dir, "q.jq", ".user.nmae\n"); defer delete(jq_file)
	missing_sch := join_path(t, dir, "missing.json"); defer delete(missing_sch)

	Check_Case :: struct { args: []string, want_code: int, err1, err2: string }
	for tc in ([?]Check_Case{
		{{"check", "--filter", ".user.nmae", "--schema", json_sch}, 1, `unknown property "nmae"`, `did you mean "name"?`},
		{{"check", "--filter", "select(.usre == 1)", "--schema", json_sch}, 1, `did you mean "user"?`, ""},
		{{"check", "--filter", ".maybe_missing?", "--schema", json_sch}, 0, "", ""},
		{{"check", "--arg", "want", "ada", "--filter", `select(.user.name == $want) | .user.age`, "--schema", json_sch}, 0, "", ""},
		{{"check", "--jsonpath", "--filter", "$.items[*].sku", "--schema", json_sch}, 0, "", ""},
		{{"check", "--jsonpath", "--filter", "$.items[*].suk", "--schema", json_sch}, 1, "$.items[*].suk", `did you mean "sku"?`},
		{{"check", "--jsonpath", "--filter", `$.items[?@.qyt > 0]`, "--schema", json_sch}, 1, `did you mean "qty"?`, ""},
		{{"check", "--filter", ".email", "--schema", ddl_sch}, 0, "", ""},
		{{"check", "--filter", ".emial", "--schema", ddl_sch}, 1, `did you mean "email"?`, ""},
		{{"check", "--jsonpath", "--filter", "$.emial", "--schema", ddl_sch}, 1, `did you mean "email"?`, ""},
		// DSV `--from csv`, `--infer`, `--no-header`, `-s`, `-R`, `-n`.
		{{"check", "--from", "csv", "--filter", ".name", "--schema", csv_sch}, 0, "", ""},
		{{"check", "--from", "csv", "--filter", ".nmae", "--schema", csv_sch}, 1, "", ""},
		{{"check", "--from", "csv", "--filter", ".id[0:2]", "--schema", csv_sch}, 0, "", ""},
		{{"check", "--from", "csv", "--infer", "--filter", ".id[0:2]", "--schema", csv_sch}, 1, "", ""},
		{{"check", "--from", "csv", "--no-header", "--filter", ".[0]", "--schema", csv_sch}, 0, "", ""},
		{{"check", "--from", "csv", "--no-header", "--filter", ".name", "--schema", csv_sch}, 1, "", ""},
		{{"check", "-s", "--filter", ".[0].email", "--schema", ddl_sch}, 0, "", ""},
		{{"check", "-R", "--filter", ".email", "--schema", ddl_sch}, 1, "", ""},
		{{"check", "-n", "--filter", ".email", "--schema", ddl_sch}, 1, "", ""},
		// `-f`, `--max-errors`, syntax & usage errors.
		{{"check", "-f", "--filter", jq_file, "--schema", json_sch}, 1, `did you mean "name"?`, ""},
		{{"check", "--filter", ".usre, .itmes", "--schema", json_sch, "--max-errors", "1"}, 1, "--max-errors 1", ""},
		{{"check", "--filter", ".user.nmae", "--schema", json_sch}, 1, "", ""},
		{{"check", "--filter", ".[", "--schema", json_sch}, 3, "", ""},
		{{"check", "--jsonpath", "--filter", "$[", "--schema", json_sch}, 3, "", ""},
		{{"check", "--filter", ".a"}, 2, "", ""},
		{{"check", "--filter", ".a", "--schema", json_sch, json_sch}, 2, "", ""},
		{{"fmt", "--filter", ".a", "--schema", json_sch}, 2, "", ""},
		{{"check", "--filter", ".a", "--schema", json_sch, "-g", "*.json"}, 2, "", ""},
		{{"check", "--filter", ".a", "--schema", json_sch, "--files-from", json_sch}, 2, "", ""},
		{{"check", "--filter", ".a", "--schema", json_sch, "--no-ignore"}, 2, "", ""},
		{{"check", "--filter", ".a", "--schema", missing_sch}, 2, "", ""},
	}) {
		r := invoke(tc.args); defer run_out_destroy(&r)
		testing.expectf(t, r.code == tc.want_code, "args=%v code=%d want=%d stderr=%q", tc.args, r.code, tc.want_code, r.stderr)
		if tc.err1 != "" { testing.expectf(t, strings.contains(r.stderr, tc.err1), "args=%v stderr=%q missing %q", tc.args, r.stderr, tc.err1) }
		if tc.err2 != "" { testing.expectf(t, strings.contains(r.stderr, tc.err2), "args=%v stderr=%q missing %q", tc.args, r.stderr, tc.err2) }
	}
	// `--report json` returns valid structured JSON with suggestion.
	{
		rp := invoke({"check", "--filter", ".user.nmae", "--schema", json_sch, "--report", "json"}); defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 1)
		testing.expect(t, engine.validate(transmute([]u8)strings.trim_space(rp.stdout), engine.spec_of_id(.Json), {}) == nil, rp.stdout)
		testing.expect(t, strings.contains(rp.stdout, `"filter.unknown_property"`) && strings.contains(rp.stdout, `"suggestion": "name"`), rp.stdout)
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
		r_xml := invoke({"check", "--xml-arrays", "auto", xml_f}); defer run_out_destroy(&r_xml)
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
	// G245-F01: 33-level closed schema sets truncation flag/note even when valid.
	{
		sb := strings.builder_make(); defer strings.builder_destroy(&sb)
		for _ in 0 ..< 33 { strings.write_string(&sb, `{"type":"object","additionalProperties":false,"properties":{"a":`) }
		strings.write_string(&sb, `{"type":"integer"}`)
		for _ in 0 ..< 33 { strings.write_string(&sb, `}}`) }
		deep_sch := write_tmp_file(t, dir, "deep33.json", transmute([]u8)strings.to_string(sb)); defer delete(deep_sch)
		deep_f := strings.repeat(".a", 33, context.allocator); defer delete(deep_f)
		expect_cli(t, {"check", "--filter", deep_f, "--schema", deep_sch}, want_code = 0, stderr_contains = "truncated")
		expect_cli(t, {"check", "--filter", deep_f, "--schema", deep_sch, "--report", "json"}, want_code = 0, stdout_contains = `"truncated": true`)
	}
	// G245-F02: compile error emits `--report json` with real error text.
	expect_cli(t, {"check", "--filter", ".[", "--schema", json_sch, "--report", "json"}, want_code = 3, stdout_contains = `"filter.compile"`)
}
