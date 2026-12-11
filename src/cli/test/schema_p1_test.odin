package cli_tests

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

		r_ok := invoke_str({"check", "--schema", root_p, "--schema-ref", ref_dir, "--format-assert"},
			`{"contact":"a@example.com","port":8080,"tags":["prod"],"score":42}`)
		defer run_out_destroy(&r_ok)
		testing.expectf(t, r_ok.code == 0, "expected valid (got code=%d stderr=%q)", r_ok.code, r_ok.stderr)

		r_bad_anchor := invoke_str({"check", "--schema", root_p, "--schema-ref", ref_dir, "--format-assert"},
			`{"contact":"not-an-email","port":8080,"tags":["prod"],"score":42}`)
		defer run_out_destroy(&r_bad_anchor)
		testing.expect_value(t, r_bad_anchor.code, 1)
		testing.expect(t, strings.contains(r_bad_anchor.stderr, "/contact"), r_bad_anchor.stderr)

		r_bad_def := invoke_str({"check", "--schema", root_p, "--schema-ref", ref_dir},
			`{"contact":"a@example.com","port":70000,"tags":["prod"],"score":42}`)
		defer run_out_destroy(&r_bad_def)
		testing.expect_value(t, r_bad_def.code, 1)
		testing.expect(t, strings.contains(r_bad_def.stderr, "/port"), r_bad_def.stderr)

		r_bad_urn := invoke_str({"check", "--schema", root_p, "--schema-ref", ref_dir},
			`{"contact":"a@example.com","port":80,"tags":[],"score":42}`)
		defer run_out_destroy(&r_bad_urn)
		testing.expect_value(t, r_bad_urn.code, 1)
		testing.expect(t, strings.contains(r_bad_urn.stderr, "/tags"), r_bad_urn.stderr)

		r_bad_emb := invoke_str({"check", "--schema", root_p, "--schema-ref", ref_dir},
			`{"contact":"a@example.com","port":80,"tags":["x"],"score":200}`)
		defer run_out_destroy(&r_bad_emb)
		testing.expect_value(t, r_bad_emb.code, 1)
		testing.expect(t, strings.contains(r_bad_emb.stderr, "/score"), r_bad_emb.stderr)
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

			// Direct relative `$ref` pointing at an escaping symlink inside `--schema-ref` is also rejected.
			rel_esc_p := write_tmp_file(t, contained, "use_escape.json", transmute([]u8)string(`{"$ref":"escape.json"}`)); defer delete(rel_esc_p)
			r_rel_esc := invoke_str({"check", "--schema", rel_esc_p, "--schema-ref", contained}, `42`)
			defer run_out_destroy(&r_rel_esc)
			testing.expect_value(t, r_rel_esc.code, 2)
			testing.expect(t, strings.contains(r_rel_esc.stderr, "escape.json"), r_rel_esc.stderr)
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
			fname := "bad_ref_"
			switch idx {
			case 0: fname = "bad_ref_0.json"
			case 1: fname = "bad_ref_1.json"
			case 2: fname = "bad_ref_2.json"
			case 3: fname = "bad_ref_3.json"
			case 4: fname = "bad_ref_4.json"
			case 5: fname = "bad_ref_5.json"
			case:   fname = "bad_ref_6.json"
			}
			bad_p := write_tmp_file(t, contained, fname, transmute([]u8)sch_txt); defer delete(bad_p)
			r_bad := invoke_str({"check", "--schema", bad_p, "--schema-ref", contained}, `42`)
			defer run_out_destroy(&r_bad)
			testing.expectf(t, r_bad.code == 2, "ref %q expected exit 2, got %d (stderr=%q)", bad_ref, r_bad.code, r_bad.stderr)
		}
	}

	// 3. Resolution-chain error messages on missing JSON Pointer, missing anchor, and missing `$id`.
	{
		chain_dir := join_path(t, dir, "chains"); defer delete(chain_dir)
		testing.expect(t, os.make_directory(chain_dir) == nil, "mkdir chains")

		c_ptr := write_tmp_file(t, chain_dir, "common.json", transmute([]u8)string(`{"properties":{"x":{"$ref":"#/$defs/missing"}}}`)); defer delete(c_ptr)
		r_ptr := write_tmp_file(t, chain_dir, "root.json", transmute([]u8)string(`{"$ref":"common.json"}`)); defer delete(r_ptr)
		res_ptr := invoke_str({"check", "--schema", r_ptr, "--schema-ref", chain_dir}, `{"x":1}`)
		defer run_out_destroy(&res_ptr)
		testing.expect_value(t, res_ptr.code, 2)
		testing.expectf(t, strings.contains(res_ptr.stderr, "root.json -> common.json -> #/$defs/missing"), "stderr=%q", res_ptr.stderr)

		c_anc := write_tmp_file(t, chain_dir, "anchors.json", transmute([]u8)string(`{"$id":"https://example.com/anchors.json","type":"string"}`)); defer delete(c_anc)
		r_anc := write_tmp_file(t, chain_dir, "root_anc.json", transmute([]u8)string(`{"$ref":"https://example.com/anchors.json#noSuchAnchor"}`)); defer delete(r_anc)
		res_anc := invoke_str({"check", "--schema", r_anc, "--schema-ref", chain_dir}, `"hi"`)
		defer run_out_destroy(&res_anc)
		testing.expect_value(t, res_anc.code, 2)
		testing.expectf(t, strings.contains(res_anc.stderr, "root_anc.json -> https://example.com/anchors.json -> #noSuchAnchor"), "stderr=%q", res_anc.stderr)

		c_mid := write_tmp_file(t, chain_dir, "mid.json", transmute([]u8)string(`{"$id":"https://example.com/mid.json","$ref":"urn:example:does-not-exist"}`)); defer delete(c_mid)
		r_mid := write_tmp_file(t, chain_dir, "root_mid.json", transmute([]u8)string(`{"$ref":"https://example.com/mid.json"}`)); defer delete(r_mid)
		res_mid := invoke_str({"check", "--schema", r_mid, "--schema-ref", chain_dir}, `{}`)
		defer run_out_destroy(&res_mid)
		testing.expect_value(t, res_mid.code, 2)
		testing.expectf(t, strings.contains(res_mid.stderr, "root_mid.json -> https://example.com/mid.json -> urn:example:does-not-exist"), "stderr=%q", res_mid.stderr)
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

	// 1. `--format-assert` alone rejects bad email.
	{
		r := invoke_str({"check", "--schema", sch_p, "--format-assert"}, bad_email); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "/email"), r.stderr)
	}

	// 2. `--format-assert --no-format email` accepts bad email while still rejecting bad uuid.
	{
		r_ok := invoke_str({"check", "--schema", sch_p, "--format-assert", "--no-format", "email"}, bad_email); defer run_out_destroy(&r_ok)
		testing.expectf(t, r_ok.code == 0, "expected valid (code=%d stderr=%q)", r_ok.code, r_ok.stderr)

		r_bad := invoke_str({"check", "--schema", sch_p, "--format-assert", "--no-format", "email"}, bad_email_and_uuid); defer run_out_destroy(&r_bad)
		testing.expect_value(t, r_bad.code, 1)
		testing.expect(t, strings.contains(r_bad.stderr, "/id"), r_bad.stderr)
		testing.expect(t, !strings.contains(r_bad.stderr, "/email"), r_bad.stderr)
	}

	// 3. Comma-separated `--no-format email,uri` AND repeatable `--no-format email --no-format uri` both work.
	{
		r_comma := invoke_str({"check", "--schema", sch_p, "--format-assert", "--no-format", "email,uri"}, bad_email_and_uri); defer run_out_destroy(&r_comma)
		testing.expectf(t, r_comma.code == 0, "comma --no-format failed: code=%d stderr=%q", r_comma.code, r_comma.stderr)

		r_rep := invoke_str({"check", "--schema", sch_p, "--format-assert", "--no-format", "email", "--no-format", "uri"}, bad_email_and_uri); defer run_out_destroy(&r_rep)
		testing.expectf(t, r_rep.code == 0, "repeatable --no-format failed: code=%d stderr=%q", r_rep.code, r_rep.stderr)
	}

	// 4. Schema declaring format-assertion vocabulary is also exempted by `--no-format email`.
	{
		vocab_p := write_tmp_file(t, dir, "vocab.schema.json", transmute([]u8)string(
			`{"$id":"https://example.com/v","$schema":"https://example.com/v","$vocabulary":{"https://json-schema.org/draft/2020-12/vocab/core":true,"https://json-schema.org/draft/2020-12/vocab/validation":true,"https://json-schema.org/draft/2020-12/vocab/format-assertion":true},"type":"string","format":"email"}`,
		)); defer delete(vocab_p)
		r_vbad := invoke_str({"check", "--schema", vocab_p}, `"nope"`); defer run_out_destroy(&r_vbad)
		testing.expect_value(t, r_vbad.code, 1)
		r_vok := invoke_str({"check", "--schema", vocab_p, "--no-format", "email"}, `"nope"`); defer run_out_destroy(&r_vok)
		testing.expect_value(t, r_vok.code, 0)
	}

	// 5. Invalid format names exit 2 and list valid names; inapplicable commands also exit 2.
	{
		r_unk := invoke_str({"check", "--schema", sch_p, "--no-format", "not-a-format"}, `{}`); defer run_out_destroy(&r_unk)
		testing.expect_value(t, r_unk.code, 2)
		testing.expect(t, strings.contains(r_unk.stderr, "email") && strings.contains(r_unk.stderr, "uuid"), r_unk.stderr)

		r_empty := invoke_str({"check", "--schema", sch_p, "--no-format", ""}, `{}`); defer run_out_destroy(&r_empty)
		testing.expect_value(t, r_empty.code, 2)

		r_trail := invoke_str({"check", "--schema", sch_p, "--no-format", "email,"}, `{}`); defer run_out_destroy(&r_trail)
		testing.expect_value(t, r_trail.code, 2)

		r_edit := invoke_str({"edit", "--no-format", "email", "."}, `{}`); defer run_out_destroy(&r_edit)
		testing.expect_value(t, r_edit.code, 2)
	}
}
