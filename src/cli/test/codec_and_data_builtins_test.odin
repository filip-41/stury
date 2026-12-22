package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_decode_encode_and_data_builtins :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `decode($fmt)` / `encode($fmt)` across YAML, TOML, HTML (+ `css`), CSV, NDJSON, INI, dotenv, CBOR, MessagePack, table & markdown.
	{
		r := invoke_str(
			{"-c", `.cfg | decode("yaml") | .server.port = 9090 | encode("toml") | decode("toml") | .server.port`},
			`{"cfg":"server:\n  host: localhost\n  port: 8080\n"}`,
		)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "yaml/toml codec pipeline failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, "9090\n")
	}
	{
		r := invoke_str(
			{"-c", `[.body | decode("html") | css("a") | .&href]`},
			`{"body":"<div><a href=\"/one\">1</a><a href=\"/two\">2</a></div>"}`,
		)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "html decode + css failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, "[\"/one\",\"/two\"]\n")
	}
	{
		r_csv := invoke_str(
			{"-c", `decode("csv") | infer_type | unsparsify | encode("ndjson") | decode("ndjson")`},
			`"a,b\n1,hi\n2,yo\n"`,
		)
		defer run_out_destroy(&r_csv)
		testing.expectf(t, r_csv.code == 0, "csv/ndjson codec failed: %s", r_csv.stderr)
		testing.expect_value(t, r_csv.stdout, "[{\"a\":1,\"b\":\"hi\"},{\"a\":2,\"b\":\"yo\"}]\n")

		r_empty := invoke_str({"-c", `decode("csv")`}, `""`)
		defer run_out_destroy(&r_empty)
		testing.expectf(t, r_empty.code == 0, "empty csv decode failed: %s", r_empty.stderr)
		testing.expect_value(t, r_empty.stdout, "[]\n")
	}
	{
		// Framed decode with nested containers AND top-level scalars (exercises deep-copy safety and scalar normalization).
		r_nd := invoke_str(
			{"-c", `decode("ndjson")`},
			`"{\"a\":{\"b\":1}}\n\"hello\"\n42\ntrue\n"`,
		)
		defer run_out_destroy(&r_nd)
		testing.expectf(t, r_nd.code == 0, "ndjson nested+scalar decode failed: %s", r_nd.stderr)
		testing.expect_value(t, r_nd.stdout, "[{\"a\":{\"b\":1}},\"hello\",42,true]\n")

		r_ys := invoke_str(
			{"-c", `decode("yaml:stream")`},
			`"---\n\"hi\"\n---\n42\n---\n{}\n"`,
		)
		defer run_out_destroy(&r_ys)
		testing.expectf(t, r_ys.code == 0, "yaml:stream scalar decode failed: %s", r_ys.stderr)
		testing.expect_value(t, r_ys.stdout, "[\"hi\",42,{}]\n")

		// Explicit empty / comment-only YAML doc normalizes to `null` (never `.Absent`); empty stream yields `[]`.
		r_ye := invoke_str({"-c", `[("---\n" | decode("yaml") == null), ("---\n# comment\n" | decode("yaml") == null), ("" | decode("yaml:stream"))]`}, `null`)
		defer run_out_destroy(&r_ye)
		testing.expectf(t, r_ye.code == 0, "empty yaml decode failed: %s", r_ye.stderr)
		testing.expect_value(t, r_ye.stdout, "[true,true,[]]\n")

		// XML with internal DTD entity (exercises XML source ownership / zero leak).
		r_xml := invoke_str({"-c", `decode("xml") | .r`}, `"<!DOCTYPE r [<!ENTITY a \"hi\">]><r>&a;</r>"`)
		defer run_out_destroy(&r_xml)
		testing.expectf(t, r_xml.code == 0, "xml DTD entity decode failed: %s", r_xml.stderr)
		testing.expect_value(t, r_xml.stdout, "\"hi\"\n")
	}
	{
		// `encode("yaml")` demands document facts so comments survive even in partial-scan mode.
		r_cmt := invoke_str({"--from", "yaml", "-r", `encode("yaml")`}, "# header note\na: 1\n")
		defer run_out_destroy(&r_cmt)
		testing.expectf(t, r_cmt.code == 0, "yaml comment-preserving encode failed: %s", r_cmt.stderr)
		testing.expect(t, strings.contains(r_cmt.stdout, "# header note"), r_cmt.stdout)
	}
	{
		r_ini := invoke_str({"-c", `decode("ini") | .db.port | infer_type`}, `"[db]\nport = 5432\n"`)
		defer run_out_destroy(&r_ini)
		testing.expectf(t, r_ini.code == 0, "ini decode failed: %s", r_ini.stderr)
		testing.expect_value(t, r_ini.stdout, "5432\n")

		r_env := invoke_str({"-c", `decode("dotenv") | .PORT | infer_type`}, `"PORT=3000\n"`)
		defer run_out_destroy(&r_env)
		testing.expectf(t, r_env.code == 0, "dotenv decode failed: %s", r_env.stderr)
		testing.expect_value(t, r_env.stdout, "3000\n")

		r_prop := invoke_str({"-c", `decode("properties") | ."a.b"`}, `"a.b=hello\\u0020world\n"`)
		defer run_out_destroy(&r_prop)
		testing.expectf(t, r_prop.code == 0 && r_prop.stdout == "\"hello world\"\n", "properties decode failed: rc=%d out=%q err=%s", r_prop.code, r_prop.stdout, r_prop.stderr)

		r_lua := invoke_str({"-c", `decode("lua") | .port`}, `"return { port = 8080 }\n"`)
		defer run_out_destroy(&r_lua)
		testing.expectf(t, r_lua.code == 0 && r_lua.stdout == "8080\n", "lua decode failed: rc=%d out=%q err=%s", r_lua.code, r_lua.stdout, r_lua.stderr)

		r_lua_enc := invoke_str({"-r", `encode("lua")`}, `{"host":"localhost","port":8080}`)
		defer run_out_destroy(&r_lua_enc)
		testing.expectf(t, r_lua_enc.code == 0 && strings.contains(r_lua_enc.stdout, "\n  "), "lua encode should indent nicely: rc=%d out=%q err=%s", r_lua_enc.code, r_lua_enc.stdout, r_lua_enc.stderr)
	}
	{
		r_bin := invoke_str(
			{"-c", `[(. | encode("cbor") | type), (. | encode("cbor") | decode("cbor")), (. | encode("msgpack") | decode("msgpack"))]`},
			`{"ok":true,"n":42}`,
		)
		defer run_out_destroy(&r_bin)
		testing.expectf(t, r_bin.code == 0, "binary codec round-trip failed: %s", r_bin.stderr)
		testing.expect_value(t, r_bin.stdout, "[\"bytes\",{\"ok\":true,\"n\":42},{\"ok\":true,\"n\":42}]\n")
	}
	{
		r_md := invoke_str({"-r", `encode("markdown")`}, `[{"a":1,"b":"x"}]`)
		defer run_out_destroy(&r_md)
		testing.expectf(t, r_md.code == 0, "markdown encode failed: %s", r_md.stderr)
		testing.expect(t, strings.contains(r_md.stdout, "---:") && strings.contains(r_md.stdout, "|    1 | x"), r_md.stdout)
	}
	{
		r_err := invoke_str({"-c", `[try decode("cbor") catch "bin-err", try decode("parquet") catch "fmt-err"]`}, `"abc"`)
		defer run_out_destroy(&r_err)
		testing.expectf(t, r_err.code == 0, "codec error guardrail failed: %s", r_err.stderr)
		testing.expect_value(t, r_err.stdout, "[\"bin-err\",\"fmt-err\"]\n")
	}

	// 2. End-to-end CLI reshaping + always-on `group_by_key` without `--with`.
	{
		r := invoke_str(
			{"-c", `unnest("tags") | map(flatten_keys | rename({"tags":"tag"})) | dedup(.id, .tag) | unsparsify | group_by_key(.tag) | lookup(.; "go") | map(.id)`},
			`[{"id":1,"tags":["go","odin"]},{"id":1,"tags":["go"]},{"id":2,"tags":["go"],"extra":true}]`,
		)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "cli data pipeline failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, "[1,2]\n")
	}
}
