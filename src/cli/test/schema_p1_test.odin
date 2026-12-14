package cli_tests

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:testkit"

// P1-4: `$id`/`$anchor` registry across `--schema-ref <dir>` (including nested subdirs, `urn:` URIs,
// YAML/TOML schemas, embedded `$id`, symlink containment) and resolution-chain diagnostics.
@(test)
cli_schema_ref_id_and_anchor_registry_and_resolution_chains :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Multi-file `$id` resolution across `--schema-ref <dir>` (nested subdirs, `https://` + `urn:` + YAML + `#/$defs/...` + `#$anchor`).
	{
		ref_dir := join_path(t, dir, "schemas"); defer delete(ref_dir)
		sub_dir := join_path(t, ref_dir, "common"); defer delete(sub_dir)
		yaml_dir := join_path(t, ref_dir, "extra"); defer delete(yaml_dir)
		testing.expect(t, os.make_directory(ref_dir) == nil, "mkdir schemas")
		testing.expect(t, os.make_directory(sub_dir) == nil, "mkdir common")
		testing.expect(t, os.make_directory(yaml_dir) == nil, "mkdir extra")

		common_p := write_tmp_file(t, sub_dir, "shared.json", transmute([]u8)string(
			`{"$id":"https://example.com/common.json","$defs":{"email":{"$anchor":"emailAddr","type":"string","format":"email"},"port":{"type":"integer","minimum":1,"maximum":65535}}}`,
		)); defer delete(common_p)

		urn_p := write_tmp_file(t, yaml_dir, "tags.yaml", transmute([]u8)string(
			"$id: urn:example:tags\n" +
			"type: array\n" +
			"minItems: 1\n" +
			"items:\n  type: string\n",
		)); defer delete(urn_p)

		bundle_p := write_tmp_file(t, sub_dir, "bundle.json", transmute([]u8)string(
			`{"$id":"https://example.com/bundle.json","$defs":{"score":{"$id":"https://example.com/score.json","type":"integer","minimum":0,"maximum":100}}}`,
		)); defer delete(bundle_p)

		root_p := write_tmp_file(t, dir, "root.json", transmute([]u8)string(
			`{"$id":"https://example.com/root.json","type":"object","required":["contact","port","tags","score"],"properties":{` +
			`"contact":{"$ref":"https://example.com/common.json#emailAddr"},` +
			`"port":{"$ref":"https://example.com/common.json#/$defs/port"},` +
			`"tags":{"$ref":"urn:example:tags"},` +
			`"score":{"$ref":"https://example.com/score.json"}}}`,
		)); defer delete(root_p)

		expect_cli(t, {"check", "--schema", root_p, "--schema-ref", ref_dir, "--format-assert"},
			stdin_text = `{"contact":"a@example.com","port":8080,"tags":["prod"],"score":42}`)
		for bc in ([4]struct{ args: []string, doc, err_sub: string }{
			{{"check", "--schema", root_p, "--schema-ref", ref_dir, "--format-assert"}, `{"contact":"not-an-email","port":8080,"tags":["prod"],"score":42}`, "/contact"},
			{{"check", "--schema", root_p, "--schema-ref", ref_dir}, `{"contact":"a@example.com","port":70000,"tags":["prod"],"score":42}`, "/port"},
			{{"check", "--schema", root_p, "--schema-ref", ref_dir}, `{"contact":"a@example.com","port":80,"tags":[],"score":42}`, "/tags"},
			{{"check", "--schema", root_p, "--schema-ref", ref_dir}, `{"contact":"a@example.com","port":80,"tags":["x"],"score":200}`, "/score"},
		}) {
			expect_cli(t, bc.args, stdin_text = bc.doc, want_code = 1, stderr_contains = bc.err_sub)
		}
	}

	// 2. Symlink containment: a symlink inside `--schema-ref` escaping outside MUST NOT be indexed by `$id`
	//    or loaded by direct relative `$ref`, and UNC/device `$ref` URIs must be rejected pre-open.
	{
		contained := join_path(t, dir, "contained"); defer delete(contained)
		outside := join_path(t, dir, "outside_id"); defer delete(outside)
		testing.expect(t, os.make_directory(contained) == nil, "mkdir contained")
		testing.expect(t, os.make_directory(outside) == nil, "mkdir outside_id")

		secret_p := write_tmp_file(t, outside, "secret.json", transmute([]u8)string(`{"$id":"https://example.com/secret.json","type":"integer"}`)); defer delete(secret_p)
		escape_link := join_path(t, contained, "escape.json"); defer delete(escape_link)
		if os.symlink(secret_p, escape_link) == nil {
			top_p := write_tmp_file(t, dir, "top_secret.json", transmute([]u8)string(`{"$ref":"https://example.com/secret.json"}`)); defer delete(top_p)
			r_esc := invoke_str({"check", "--schema", top_p, "--schema-ref", contained}, `42`)
			defer run_out_destroy(&r_esc)
			testing.expect_value(t, r_esc.code, 2)
			testing.expect(t, strings.contains(r_esc.stderr, "https://example.com/secret.json"), r_esc.stderr)
		}

		// UNC, remote-authority `file://`, device-prefix, and lexical `..` `$ref` URIs are rejected cleanly.
		bad_refs := [?]string{
			"file:////attacker.invalid/s/a.json",
			"file://attacker.invalid/s/a.json",
			"//attacker.invalid/s/a.json",
			`\\attacker.invalid\s\a.json`,
			`\\?\C:\Windows\win.ini`,
			`\\.\COM1`,
			"../outside_id/secret.json",
		}
		for bad_ref, idx in bad_refs {
			escaped, _ := strings.replace_all(bad_ref, `\`, `\\`, context.temp_allocator)
			sch_txt := strings.concatenate({`{"$ref":"`, escaped, `"}`}, context.temp_allocator)
			bad_p := write_tmp_str(t, contained, fmt.tprintf("bad_ref_%d.json", idx), sch_txt); defer delete(bad_p)
			expect_cli(t, {"check", "--schema", bad_p, "--schema-ref", contained}, stdin_text = `42`, want_code = 2)
		}
	}

	// 3. Resolution-chain error messages on missing JSON Pointer, missing anchor, and missing `$id`.
	{
		chain_dir := make_subdir(t, dir, "chains"); defer delete(chain_dir)
		for cc in ([3]struct{ target_name, target_body, root_name, root_body, doc, want_chain: string }{
			{"common.json", `{"properties":{"x":{"$ref":"#/$defs/missing"}}}`, "root.json", `{"$ref":"common.json"}`, `{"x":1}`, "root.json -> common.json -> #/$defs/missing"},
			{"anchors.json", `{"$id":"https://example.com/anchors.json","type":"string"}`, "root_anc.json", `{"$ref":"https://example.com/anchors.json#noSuchAnchor"}`, `"hi"`, "root_anc.json -> https://example.com/anchors.json -> #noSuchAnchor"},
			{"mid.json", `{"$id":"https://example.com/mid.json","$ref":"urn:example:does-not-exist"}`, "root_mid.json", `{"$ref":"https://example.com/mid.json"}`, `{}`, "root_mid.json -> https://example.com/mid.json -> urn:example:does-not-exist"},
		}) {
			tp := write_tmp_str(t, chain_dir, cc.target_name, cc.target_body); defer delete(tp)
			rp := write_tmp_str(t, chain_dir, cc.root_name, cc.root_body); defer delete(rp)
			expect_cli(t, {"check", "--schema", rp, "--schema-ref", chain_dir}, stdin_text = cc.doc, want_code = 2, stderr_contains = cc.want_chain)
		}
	}
}

// P1-5: `best_match` for `anyOf` / `oneOf` picks the closest branch on a discriminated object and
// reports its near-miss field error cleanly across lines, basic, and problem reports.
@(test)
cli_best_match_anyof_oneof_diagnostics :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	schema_src := `{
		"oneOf": [
			{
				"type": "object",
				"required": ["kind", "url"],
				"properties": {
					"kind": {"const": "http"},
					"url": {"type": "string", "minLength": 4},
					"timeout": {"type": "integer", "minimum": 1}
				}
			},
			{
				"type": "object",
				"required": ["kind", "path"],
				"properties": {
					"kind": {"const": "file"},
					"path": {"type": "string", "minLength": 1}
				}
			}
		]
	}`
	sch_p := write_tmp_file(t, dir, "union.schema.json", transmute([]u8)schema_src); defer delete(sch_p)
	near_miss := `{"kind":"http","url":"https://example.com","timeout":-3}`

	// 1. Default `--report lines`: names closest branch 0 and reports the `/timeout` minimum failure,
	// without dumping branch 1's missing `path` or `kind` const mismatch.
	{
		r := invoke_str({"check", "--schema", sch_p}, near_miss); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expectf(t, strings.contains(r.stderr, "closest: branch 0"), "stderr=%q", r.stderr)
		testing.expectf(t, strings.contains(r.stderr, "at /timeout"), "stderr=%q", r.stderr)
		testing.expectf(t, !strings.contains(r.stderr, "\"path\""), "should not dump unrelated branch 1 errors: %q", r.stderr)
	}

	// 2. `--report basic`: emits `/oneOf` with closest branch 0 and `/oneOf/0/properties/timeout/minimum` at `/timeout`.
	{
		r := invoke_str({"check", "--schema", sch_p, "--report", "basic"}, near_miss); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, `"/oneOf"`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "closest: branch 0"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"/oneOf/0/properties/timeout/minimum"`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"/timeout"`), r.stdout)
		testing.expect(t, !strings.contains(r.stdout, `"/oneOf/1/`), r.stdout)
	}

	// 3. `--report problem`: includes the closest branch diagnostic and `/timeout` failure.
	{
		r := invoke_str({"check", "--schema", sch_p, "--report", "problem"}, near_miss); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, "closest: branch 0"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"/timeout"`), r.stdout)
		testing.expect(t, !strings.contains(r.stdout, `"/oneOf/1/`), r.stdout)
	}

	// 4. `anyOf` picks branch 1 when `kind == "file"` has a near-miss on `path`.
	{
		any_src, _ := strings.replace(schema_src, `"oneOf"`, `"anyOf"`, 1, context.temp_allocator)
		any_p := write_tmp_file(t, dir, "any.schema.json", transmute([]u8)any_src); defer delete(any_p)
		r := invoke_str({"check", "--schema", any_p}, `{"kind":"file","path":""}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expectf(t, strings.contains(r.stderr, "closest: branch 1"), "stderr=%q", r.stderr)
		testing.expectf(t, strings.contains(r.stderr, "at /path"), "stderr=%q", r.stderr)
		testing.expectf(t, !strings.contains(r.stderr, "\"url\""), "should not dump branch 0 errors: %q", r.stderr)
	}
}

// P1-10: `--no-format NAME[,NAME...]` exempts listed formats even when `--format-assert` (or format-assertion
// vocabulary) is active, while enforcing remaining formats and rejecting unknown format names with exit 2.
@(test)
cli_no_format_disables_selected_formats_and_validates_names :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch_p := write_tmp_file(t, dir, "fmts.schema.json", transmute([]u8)string(
		`{"type":"object","properties":{` +
		`"email":{"type":"string","format":"email"},` +
		`"id":{"type":"string","format":"uuid"},` +
		`"ts":{"type":"string","format":"date-time"},` +
		`"site":{"type":"string","format":"uri"}}}`,
	)); defer delete(sch_p)

	bad_email := `{"email":"not-an-email","id":"550e8400-e29b-41d4-a716-446655440000","ts":"2026-01-02T03:04:05Z","site":"https://example.com"}`
	bad_email_and_uuid := `{"email":"not-an-email","id":"nope","ts":"2026-01-02T03:04:05Z","site":"https://example.com"}`
	bad_email_and_uri := `{"email":"not-an-email","id":"550e8400-e29b-41d4-a716-446655440000","ts":"2026-01-02T03:04:05Z","site":"not a uri"}`

	vocab_p := write_tmp_str(t, dir, "vocab.schema.json",
		`{"$id":"https://example.com/v","$schema":"https://example.com/v","$vocabulary":{"https://json-schema.org/draft/2020-12/vocab/core":true,"https://json-schema.org/draft/2020-12/vocab/validation":true,"https://json-schema.org/draft/2020-12/vocab/format-assertion":true},"type":"string","format":"email"}`,
	); defer delete(vocab_p)

	No_Fmt_Case :: struct { args: []string, doc: string, want_code: int, err_has, err_not: string }
	for nc in ([?]No_Fmt_Case{
		{{"check", "--schema", sch_p, "--format-assert"}, bad_email, 1, "/email", ""},
		{{"check", "--schema", sch_p, "--format-assert", "--no-format", "email"}, bad_email, 0, "", ""},
		{{"check", "--schema", sch_p, "--format-assert", "--no-format", "email"}, bad_email_and_uuid, 1, "/id", "/email"},
		{{"check", "--schema", sch_p, "--format-assert", "--no-format", "email,uri"}, bad_email_and_uri, 0, "", ""},
		{{"check", "--schema", sch_p, "--format-assert", "--no-format", "email", "--no-format", "uri"}, bad_email_and_uri, 0, "", ""},
		{{"check", "--schema", vocab_p}, `"nope"`, 1, "", ""},
		{{"check", "--schema", vocab_p, "--no-format", "email"}, `"nope"`, 0, "", ""},
		{{"check", "--schema", sch_p, "--no-format", ""}, `{}`, 2, "", ""},
		{{"check", "--schema", sch_p, "--no-format", "email,"}, `{}`, 2, "", ""},
		{{"edit", "--no-format", "email", "."}, `{}`, 2, "", ""},
	}) {
		expect_cli(t, nc.args, stdin_text = nc.doc, want_code = nc.want_code, stderr_contains = nc.err_has, stderr_not_contains = nc.err_not)
	}
	r_unk := invoke_str({"check", "--schema", sch_p, "--no-format", "not-a-format"}, `{}`); defer run_out_destroy(&r_unk)
	testing.expect_value(t, r_unk.code, 2)
	testing.expect(t, strings.contains(r_unk.stderr, "email") && strings.contains(r_unk.stderr, "uuid"), r_unk.stderr)
}
