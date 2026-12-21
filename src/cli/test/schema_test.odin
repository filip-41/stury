package cli_tests

import "core:os"
import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
schema_diff_compat_prover_and_allow_unknown :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	int_excl := write_tmp_str(t, dir, "int_excl.json", `{"type":"integer","exclusiveMaximum":5}`); defer delete(int_excl)
	int_incl := write_tmp_str(t, dir, "int_incl.json", `{"type":"integer","maximum":4}`); defer delete(int_incl)
	re_wide := write_tmp_str(t, dir, "re_wide.json", `{"type":"string","pattern":"^a"}`); defer delete(re_wide)
	re_narrow := write_tmp_str(t, dir, "re_narrow.json", `{"type":"string","pattern":"^ab"}`); defer delete(re_narrow)
	re_look := write_tmp_str(t, dir, "re_look.json", `{"type":"string","pattern":"^(?=a)a$"}`); defer delete(re_look)
	re_look2 := write_tmp_str(t, dir, "re_look2.json", `{"type":"string","pattern":"^(?!b)a$"}`); defer delete(re_look2)

	// #12a: Integer exclusiveMaximum: 5 <-> maximum: 4 proves Compatible both directions.
	expect_cli(t, {"schema", "diff", "--compat", "full", int_excl, int_incl}, want_code = 0)

	// #12a: Bounded regex DFA inclusion ^a -> ^ab narrows (^ab ⊆ ^a, ^a ⊈ ^ab).
	expect_cli(t, {"schema", "diff", "--compat", "forward", re_wide, re_narrow}, want_code = 0)
	expect_cli(t, {"schema", "diff", "--compat", "backward", re_wide, re_narrow}, want_code = 1)
	expect_cli(t, {"schema", "diff", "--compat", "full", re_wide, re_narrow}, want_code = 1)

	// #12b: --allow-unknown exits 0 on Unknown verdicts, still exits 1 on Incompatible (.No).
	expect_cli(t, {"schema", "diff", "--compat", "full", re_look, re_look2}, want_code = 1, stdout_contains = "Unknown")
	expect_cli(t, {"schema", "diff", "--compat", "full", "--allow-unknown", re_look, re_look2}, want_code = 0)
	expect_cli(t, {"schema", "diff", "--compat", "backward", "--allow-unknown", re_look, re_wide}, want_code = 0)
	expect_cli(t, {"schema", "diff", "--compat", "full", "--allow-unknown", re_wide, re_narrow}, want_code = 1)

	// #12b: Flag validation & help documentation.
	expect_cli(t, {"schema", "diff", "--allow-unknown", re_look, re_look2}, want_code = 2, stderr_contains = "--compat")
	expect_cli(t, {"check", "--allow-unknown", "--schema", int_excl}, want_code = 2, stderr_contains = "--allow-unknown")
	expect_cli(t, {"schema", "diff", "--help"}, want_code = 0, stdout_contains = "--allow-unknown")
	expect_cli(t, {"diff", "--help"}, want_code = 0, stdout_contains = "--allow-unknown")
}

@(test)
ddl_duplicate_key_error_location_and_value :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sql_sch := write_tmp_str(t, dir, "users.sql", `
		CREATE TABLE users (
			id INTEGER PRIMARY KEY,
			email TEXT UNIQUE NOT NULL
		);
	`); defer delete(sql_sch)

	// Duplicate primary key on CSV row 2 (line 3): reports real line, instance location, and duplicate value.
	dup_pk_csv := write_tmp_str(t, dir, "dup_pk.csv", "id,email\n1,a@x\n1,b@x\n"); defer delete(dup_pk_csv)
	r_pk := invoke({"check", "--from", "csv", "--infer", "--schema", sql_sch, dup_pk_csv}); defer run_out_destroy(&r_pk)
	testing.expectf(t, r_pk.code == 1, "code=%d stderr=%q stdout=%q", r_pk.code, r_pk.stderr, r_pk.stdout)
	testing.expectf(t, strings.contains(r_pk.stderr, ":3:"), "missing :3: in %q", r_pk.stderr)
	testing.expectf(t, strings.contains(r_pk.stderr, "id=1"), "missing id=1 in %q", r_pk.stderr)
	testing.expectf(t, strings.contains(r_pk.stderr, "/1/id"), "missing /1/id in %q", r_pk.stderr)

	// Structured JSON report output also includes duplicate key value & instance location.
	r_pk_json := invoke({"check", "--from", "csv", "--infer", "--report", "json", "--schema", sql_sch, dup_pk_csv}); defer run_out_destroy(&r_pk_json)
	testing.expectf(t, r_pk_json.code == 1, "code=%d stderr=%q stdout=%q", r_pk_json.code, r_pk_json.stderr, r_pk_json.stdout)
	testing.expectf(t, strings.contains(r_pk_json.stdout, "id=1"), "missing id=1 in %q", r_pk_json.stdout)
	testing.expectf(t, strings.contains(r_pk_json.stdout, "/1/id"), "missing /1/id in %q", r_pk_json.stdout)

	// Duplicate unique key on CSV row 3 (line 4): reports line 4 and duplicate email value.
	dup_uq_csv := write_tmp_str(t, dir, "dup_uq.csv", "id,email\n1,same@x\n2,other@x\n3,same@x\n"); defer delete(dup_uq_csv)
	r_uq := invoke({"check", "--from", "csv", "--infer", "--schema", sql_sch, dup_uq_csv}); defer run_out_destroy(&r_uq)
	testing.expectf(t, r_uq.code == 1, "code=%d stderr=%q stdout=%q", r_uq.code, r_uq.stderr, r_uq.stdout)
	testing.expectf(t, strings.contains(r_uq.stderr, ":4:"), "missing :4: in %q", r_uq.stderr)
	testing.expectf(t, strings.contains(r_uq.stderr, "email=same@x"), "missing email=same@x in %q", r_uq.stderr)
	testing.expectf(t, strings.contains(r_uq.stderr, "/2/email"), "missing /2/email in %q", r_uq.stderr)

	// Composite PRIMARY KEY / UNIQUE key duplicate reports offending line, row location, and key=val list.
	comp_sch := write_tmp_str(t, dir, "comp.sql", `
		CREATE TABLE memberships (
			org INTEGER NOT NULL,
			email TEXT NOT NULL,
			role TEXT NOT NULL,
			UNIQUE (org, email)
		);
	`); defer delete(comp_sch)
	dup_comp_csv := write_tmp_str(t, dir, "dup_comp.csv", "org,email,role\n10,a@x,admin\n10,a@x,user\n"); defer delete(dup_comp_csv)
	r_comp := invoke({"check", "--from", "csv", "--infer", "--schema", comp_sch, dup_comp_csv}); defer run_out_destroy(&r_comp)
	testing.expectf(t, r_comp.code == 1, "code=%d stderr=%q stdout=%q", r_comp.code, r_comp.stderr, r_comp.stdout)
	testing.expectf(t, strings.contains(r_comp.stderr, ":3:"), "missing :3: in %q", r_comp.stderr)
	testing.expectf(t, strings.contains(r_comp.stderr, "org=10, email=a@x"), "missing org=10, email=a@x in %q", r_comp.stderr)
	testing.expectf(t, strings.contains(r_comp.stderr, "/1"), "missing /1 in %q", r_comp.stderr)
}

@(test)
external_schema_ref_containment_includes_hint :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	inner := make_subdir(t, dir, "inner"); defer delete(inner)
	outside := make_subdir(t, dir, "outside"); defer delete(outside)

	sub_sch := write_tmp_str(t, outside, "sub.json", `{"type":"string"}`); defer delete(sub_sch)
	root_sch := write_tmp_str(t, inner, "root.json", `{"type":"object","properties":{"name":{"$ref":"../outside/sub.json"}}}`); defer delete(root_sch)

	// Blocked external $ref includes actionable --schema-ref hint; passing --schema-ref succeeds.
	expect_cli(t, {"check", "--schema", root_sch}, stdin_text = `{"name":"ada"}`, want_code = 2, stderr_contains = "--schema-ref")
	expect_cli(t, {"check", "--schema", root_sch, "--schema-ref", outside}, stdin_text = `{"name":"ada"}`, want_code = 0)
	// G222-F02: relative $ref inside directory containing `#`. G199-F03: schema sample --to yaml defaults to indent 2.
	hash_dir := join_path(t, dir, "g222#probe"); defer delete(hash_dir)
	testing.expect(t, os.make_directory(hash_dir) == nil, "mkdir hash_dir")
	h_sub := write_tmp_str(t, hash_dir, "sub.json", `{"type":"string"}`); defer delete(h_sub)
	h_root := write_tmp_str(t, hash_dir, "root.json", `{"type":"object","required":["a"],"properties":{"a":{"type":"object","required":["b"],"properties":{"b":{"$ref":"sub.json"}}}}}`); defer delete(h_root)
	expect_cli(t, {"check", "--schema", h_root}, stdin_text = `{"a":{"b":"ok"}}`, want_code = 0)
	rs := invoke({"schema", "sample", "--to", "yaml", h_root}); defer run_out_destroy(&rs)
	testing.expect(t, rs.code == 0 && strings.contains(rs.stdout, "\n  b:"), rs.stdout)
}

@(test)
check_filter_f_file_and_stray_f_refusal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_str(t, dir, "sch.json", `{
		"type": "object",
		"properties": {"user": {"type": "object", "properties": {"name": {"type": "string"}}, "additionalProperties": false}},
		"additionalProperties": false
	}`); defer delete(sch)
	bad_jq := write_tmp_str(t, dir, "bad.jq", ".user.nmae\n"); defer delete(bad_jq)
	good_jp := write_tmp_str(t, dir, "good.jp", "$.user.name\n"); defer delete(good_jp)
	data_json := write_tmp_str(t, dir, "data.json", `{"user":{"name":"ada"}}`); defer delete(data_json)

	// Supported forms: `check --filter -f FILE`, `check --filter --from-file FILE`, and `-f -` stdin.
	expect_cli(t, {"check", "--filter", "-f", bad_jq, "--schema", sch}, want_code = 1, stderr_contains = `did you mean "name"?`)
	expect_cli(t, {"check", "--jsonpath", "--filter", "--from-file", good_jp, "--schema", sch}, want_code = 0)
	expect_cli(t, {"check", "--filter", "-f", "-", "--schema", sch}, stdin_text = ".user.nmae\n", want_code = 1, stderr_contains = `did you mean "name"?`)

	// Stray `-f` refusals (usage exit 2).
	expect_cli(t, {"check", "-f", data_json, "--schema", sch}, want_code = 2, stderr_contains = "-f")
	expect_cli(t, {"check", "--filter", "-f", "--schema", sch}, want_code = 2)
	expect_cli(t, {"check", "--filter", "-f"}, want_code = 2)
	expect_cli(t, {"fmt", "-f", data_json}, want_code = 2, stderr_contains = "-f")
	expect_cli(t, {"inspect", "-f", data_json}, want_code = 2, stderr_contains = "-f")
	expect_cli(t, {"edit", "-f"}, want_code = 2)
}
