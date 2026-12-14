package cli_tests

import "core:os"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:testkit"

@(test)
baseline_create_suppress_line_shift_and_prune :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "cfg.schema.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["id", "name"],
		"properties": {
			"id": {"type": "integer", "minimum": 1},
			"name": {"type": "string", "minLength": 2}
		},
		"additionalProperties": false
	}`)); defer delete(sch)

	fa := write_tmp_file(t, dir, "a.jsonc", transmute([]u8)string("{\n  \"id\": 0,\n  \"name\": \"x\"\n}\n")); defer delete(fa)
	fb := write_tmp_file(t, dir, "b.json", transmute([]u8)string("{\n  \"id\": 1,\n  \"name\": \"ok\",\n  \"extra\": true\n}\n")); defer delete(fb)
	bl := join_path(t, dir, "baseline.json"); defer delete(bl)

	// 1. `--update-baseline` creates a deterministic sorted version-1 baseline file and exits 0.
	{
		ru := invoke({"check", "--schema", sch, "--update-baseline", bl, fb, fa}); defer run_out_destroy(&ru)
		testing.expect_value(t, ru.code, 0)
		testing.expect_value(t, ru.stdout, "")
		testing.expect_value(t, ru.stderr, "stury: baseline updated (3 entries)\n")

		raw, rerr := os.read_entire_file(bl, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(raw)
		testing.expect(t, !strings.contains(string(raw), `"snippet"`), string(raw))
		doc, berr := engine.build(raw, engine.spec_of_id(.Json), {}, context.allocator)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		r := tape.Reader{doc = &doc}
		vn, vp := tape.member(r, tape.ROOT, "version")
		testing.expect_value(t, vp, tape.Presence.Found)
		ver, _, _, vok := tape.number_exact(&doc, vn)
		testing.expect(t, vok && ver == 1, "expected baseline version 1")
		en, ep := tape.member(r, tape.ROOT, "entries")
		testing.expect_value(t, ep, tape.Presence.Found)
		// First entry should be from `a.jsonc` (sorted before `b.json` even though `b.json` was passed first),
		// stored relative to the baseline file's directory (never a machine-specific absolute path).
		e0, ep0 := tape.element(r, en, 0)
		testing.expect_value(t, ep0, tape.Presence.Found)
		f0, fp0 := tape.member(r, e0, "file")
		testing.expect_value(t, fp0, tape.Presence.Found)
		buf := make([]u8, max(tape.text_room(&doc, f0), 1))
		defer delete(buf)
		fs, _ := tape.node_text(&doc, f0, buf)
		testing.expect_value(t, fs, "a.jsonc")
	}

	// 2. `--baseline` suppresses all 3 baselined findings and exits 0.
	{
		rc := invoke({"check", "--schema", sch, "--baseline", bl, fa, fb}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		testing.expect_value(t, rc.stdout, "")
		testing.expect_value(t, rc.stderr, "stury: 3 baselined, 0 new\n")
	}

	// 3. Inserting blank lines and comments above errors shifts line numbers, yet baseline STILL suppresses them!
	{
		shifted := "// header comment\n\n\n/* block\n   comment */\n{\n  // inline note\n  \"id\": 0,\n\n  \"name\": \"x\"\n}\n"
		testing.expect(t, os.write_entire_file(fa, transmute([]u8)shifted) == nil, "rewrite shifted a.jsonc")
		rc := invoke({"check", "--schema", sch, "--baseline", bl, fa, fb}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		testing.expect_value(t, rc.stderr, "stury: 3 baselined, 0 new\n")
	}

	// 4. Adding a new schema error reports ONLY the new error and exits 1.
	{
		testing.expect(t, os.write_entire_file(fb, transmute([]u8)string("{\n  \"id\": \"bad\",\n  \"name\": \"ok\",\n  \"extra\": true\n}\n")) == nil, "rewrite b.json")
		rc := invoke({"check", "--schema", sch, "--baseline", bl, fa, fb}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 1)
		testing.expect(t, strings.contains(rc.stderr, "stury: 3 baselined, 1 new\n"), rc.stderr)
		testing.expect(t, strings.contains(rc.stderr, "/id"), rc.stderr)
		testing.expect(t, strings.contains(rc.stderr, `  "id": "bad"`), rc.stderr)
		testing.expect(t, strings.contains(rc.stderr, "^\n"), rc.stderr)
		testing.expect(t, !strings.contains(rc.stderr, "/extra"), rc.stderr)
	}

	// 5. Introducing a new syntax error exits 5 while preserving baselined schema errors and printing snippet + caret.
	{
		testing.expect(t, os.write_entire_file(fb, transmute([]u8)string("{\"id\": 01}\n")) == nil, "rewrite bad syntax b.json")
		rc := invoke({"check", "--schema", sch, "--baseline", bl, fa, fb}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 5)
		testing.expect(t, strings.contains(rc.stderr, "stury: 2 baselined, 1 new\n"), rc.stderr)
		testing.expect(t, strings.contains(rc.stderr, "  {\"id\": 01}\n"), rc.stderr)
		testing.expect(t, strings.contains(rc.stderr, "^\n"), rc.stderr)
	}

	// 6. Fixing `b.json` and re-running `--update-baseline` prunes the resolved entry.
	{
		testing.expect(t, os.write_entire_file(fb, transmute([]u8)string("{\"id\": 2, \"name\": \"ok\"}\n")) == nil, "fix b.json")
		ru := invoke({"check", "--schema", sch, "--update-baseline", bl, fa, fb}); defer run_out_destroy(&ru)
		testing.expect_value(t, ru.code, 0)
		testing.expect_value(t, ru.stderr, "stury: baseline updated (2 entries, 1 pruned)\n")

		// Fixing `a.jsonc` as well prunes remaining 2 entries -> 0 entries.
		testing.expect(t, os.write_entire_file(fa, transmute([]u8)string("{\"id\": 1, \"name\": \"ok\"}\n")) == nil, "fix a.jsonc")
		ru2 := invoke({"check", "--schema", sch, "--update-baseline", bl, fa, fb}); defer run_out_destroy(&ru2)
		testing.expect_value(t, ru2.code, 0)
		testing.expect_value(t, ru2.stderr, "stury: baseline updated (0 entries, 2 pruned)\n")
	}
}

@(test)
baseline_all_report_formats_and_duplicates :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["a", "b"],
		"properties": {
			"a": {"type": "integer"},
			"b": {"type": "string"}
		}
	}`)); defer delete(sch)

	f := write_tmp_file(t, dir, "item.json", transmute([]u8)string(`{"a":"wrong","b":"ok"}`)); defer delete(f)
	bl := join_path(t, dir, "bl.json"); defer delete(bl)

	ru := invoke({"check", "--schema", sch, "--update-baseline", bl, f}); defer run_out_destroy(&ru)
	testing.expect_value(t, ru.code, 0)
	testing.expect_value(t, ru.stderr, "stury: baseline updated (1 entry)\n")

	// All-baselined check across all 8 report formats exits 0 cleanly.
	{
		for rep in ([8]string{"lines", "basic", "problem", "json", "sarif", "github", "gitlab", "junit"}) {
			r := invoke({"check", "--schema", sch, "--baseline", bl, "--report", rep, f}); defer run_out_destroy(&r)
			testing.expectf(t, r.code == 0, "all-baselined --report %s got %d (stderr=%q)", rep, r.code, r.stderr)
			switch rep {
			case "lines":
				testing.expect_value(t, r.stdout, "")
				testing.expect_value(t, r.stderr, "stury: 1 baselined, 0 new\n")
			case "basic":
				testing.expect(t, strings.contains(r.stdout, `"valid":true`), r.stdout)
			case "problem":
				testing.expect_value(t, r.stdout, "")
			case "json":
				testing.expect(t, strings.contains(r.stdout, `"baselined": 1`), r.stdout)
				testing.expect(t, strings.contains(r.stdout, `"new": 0`), r.stdout)
				testing.expect(t, strings.contains(r.stdout, `"diagnostics": []`), r.stdout)
			case "sarif":
				testing.expect(t, strings.contains(r.stdout, `"results": []`), r.stdout)
			case "github":
				testing.expect_value(t, r.stdout, "")
			case "gitlab":
				testing.expect_value(t, r.stdout, "[]\n")
			case "junit":
				testing.expect(t, engine.validate(transmute([]u8)r.stdout, engine.spec_of_id(.Xml), {}) == nil, r.stdout)
				testing.expect(t, strings.contains(r.stdout, `tests="1" failures="0"`), r.stdout)
			}
		}
	}

	// Add a 2nd error (`/b` wrong type) -> 1 baselined + 1 new across all 8 report formats (exit 1).
	testing.expect(t, os.write_entire_file(f, transmute([]u8)string(`{"a":"wrong","b":42}`)) == nil, "add 2nd error")
	{
		for rep in ([8]string{"lines", "basic", "problem", "json", "sarif", "github", "gitlab", "junit"}) {
			r := invoke({"check", "--schema", sch, "--baseline", bl, "--report", rep, f}); defer run_out_destroy(&r)
			testing.expectf(t, r.code == 1, "partial-baselined --report %s got %d", rep, r.code)
			if rep == "lines" {
				testing.expect(t, strings.contains(r.stderr, "stury: 1 baselined, 1 new\n"), r.stderr)
				testing.expect(t, strings.contains(r.stderr, "/b"), r.stderr)
				testing.expect(t, !strings.contains(r.stderr, "/a"), r.stderr)
			} else if rep == "junit" {
				testing.expect(t, engine.validate(transmute([]u8)r.stdout, engine.spec_of_id(.Xml), {}) == nil, r.stdout)
				testing.expect(t, strings.contains(r.stdout, `failures="1"`), r.stdout)
				testing.expect(t, strings.contains(r.stdout, "/b"), r.stdout)
				testing.expect(t, !strings.contains(r.stdout, "/a"), r.stdout)
			} else {
				testing.expect(t, strings.contains(r.stdout, "/b"), r.stdout)
				testing.expect(t, !strings.contains(r.stdout, "/a"), r.stdout)
				if rep == "json" {
					testing.expect(t, strings.contains(r.stdout, `"total": 2`), r.stdout)
					testing.expect(t, strings.contains(r.stdout, `"baselined": 1`), r.stdout)
					testing.expect(t, strings.contains(r.stdout, `"new": 1`), r.stdout)
				}
			}
		}
	}

	// Count-aware duplicate matching on NDJSON: 1 baselined bad row + 1 new identical bad row -> 1 baselined, 1 new.
	{
		nd := write_tmp_file(t, dir, "rows.ndjson", transmute([]u8)string("{\"a\":\"bad\",\"b\":\"ok\"}\n")); defer delete(nd)
		nd_bl := join_path(t, dir, "nd_bl.json"); defer delete(nd_bl)
		r1 := invoke({"check", "--schema", sch, "--update-baseline", nd_bl, nd}); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)
		testing.expect(t, os.write_entire_file(nd, transmute([]u8)string("{\"a\":\"bad\",\"b\":\"ok\"}\n{\"a\":\"bad\",\"b\":\"ok\"}\n")) == nil, "write 2nd identical bad row")
		r2 := invoke({"check", "--schema", sch, "--baseline", nd_bl, nd}); defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 1)
		testing.expect(t, strings.contains(r2.stderr, "stury: 1 baselined, 1 new\n"), r2.stderr)
	}
}

@(test)
baseline_filter_and_error_handling :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "user.json", transmute([]u8)string(`{
		"type": "object",
		"properties": {"name": {"type": "string"}, "age": {"type": "integer"}},
		"additionalProperties": false
	}`)); defer delete(sch)
	f := write_tmp_file(t, dir, "ok.json", transmute([]u8)string(`{"name":"ada","age":36}`)); defer delete(f)
	fbl := join_path(t, dir, "filter_bl.json"); defer delete(fbl)

	// 1. `check --filter` with `--update-baseline` and `--baseline` (and `schema check`).
	{
		ru := invoke({"check", "--filter", ".nmae, .aeg", "--schema", sch, "--update-baseline", fbl}); defer run_out_destroy(&ru)
		testing.expect_value(t, ru.code, 0)
		testing.expect_value(t, ru.stderr, "stury: baseline updated (2 entries)\n")

		rc := invoke({"schema", "check", "--filter", ".nmae, .aeg", "--schema", sch, "--baseline", fbl}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		testing.expect_value(t, rc.stderr, "stury: 2 baselined, 0 new\n")

		rn := invoke({"check", "--filter", ".nmae, .aeg, .typo", "--schema", sch, "--baseline", fbl, "--report", "json"}); defer run_out_destroy(&rn)
		testing.expect_value(t, rn.code, 1)
		testing.expect(t, strings.contains(rn.stdout, `"baselined": 2`), rn.stdout)
		testing.expect(t, strings.contains(rn.stdout, `"new": 1`), rn.stdout)
		testing.expect(t, strings.contains(rn.stdout, ".typo"), rn.stdout)
		testing.expect(t, !strings.contains(rn.stdout, ".nmae"), rn.stdout)
	}

	// 2. Corrupt / missing / bad-version baselines exit 2.
	{
		missing := join_path(t, dir, "does_not_exist.json"); defer delete(missing)
		bad_json := write_tmp_file(t, dir, "bad.json", transmute([]u8)string(`{not json`)); defer delete(bad_json)
		bad_ver := write_tmp_file(t, dir, "v99.json", transmute([]u8)string(`{"version":99,"entries":[]}`)); defer delete(bad_ver)
		bad_entry := write_tmp_file(t, dir, "no_fp.json", transmute([]u8)string(`{"version":1,"entries":[{"code":"schema.type"}]}`)); defer delete(bad_entry)
		q := join_path(t, dir, "q.jsonl"); defer delete(q)

		bad_cases := [?][]string{
			{"check", "--schema", sch, "--baseline", missing, f},
			{"check", "--schema", sch, "--baseline", bad_json, f},
			{"check", "--schema", sch, "--baseline", bad_ver, f},
			{"check", "--schema", sch, "--baseline", bad_entry, f},
			{"check", "--schema", sch, "--update-baseline", bad_json, f},
			{"check", "--schema", sch, "--baseline", fbl, "--update-baseline", fbl, f},
			{"check", "--schema", sch, "--update-baseline", fbl, "--report", "json", f},
			{"check", "--schema", sch, "--quarantine", q, "--baseline", fbl, f},
			{"fmt", "--check", "--baseline", fbl, f},
			{"diff", "--baseline", fbl, f, f},
			{"--baseline", fbl, ".", f},
		}
		for args in bad_cases {
			r := invoke(args)
			testing.expectf(t, r.code == 2, "expected exit 2 for %v, got %d (stderr=%q)", args, r.code, r.stderr)
			testing.expectf(t, r.stderr != "", "expected stderr for %v", args)
			run_out_destroy(&r)
		}
	}
}

@(test)
baseline_max_errors_parity_redact_cbor_and_gzip :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "reg.schema.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["a", "b", "secret"],
		"properties": {
			"a": {"type": "integer", "minimum": 1},
			"b": {"type": "integer", "minimum": 1},
			"secret": {"type": "string", "minLength": 10}
		},
		"additionalProperties": false
	}`)); defer delete(sch)

	// 1. `--baseline` + `--max-errors 1` MUST NOT mask a new error behind baselined errors (both `check` and `check --filter`).
	{
		f := write_tmp_file(t, dir, "m.json", transmute([]u8)string(`{"a":0,"b":0,"secret":"0123456789"}`)); defer delete(f)
		bl := join_path(t, dir, "m_bl.json"); defer delete(bl)
		ru := invoke({"check", "--schema", sch, "--update-baseline", bl, f}); defer run_out_destroy(&ru)
		testing.expect_value(t, ru.code, 0)

		// Add a 3rd new error (`/secret` too short) while `/a` and `/b` are baselined; `--max-errors 1` must still catch it!
		testing.expect(t, os.write_entire_file(f, transmute([]u8)string(`{"a":0,"b":0,"secret":"tiny"}`)) == nil, "rewrite m.json")
		rc := invoke({"check", "--schema", sch, "--baseline", bl, "--max-errors", "1", "--report", "json", f}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 1)
		testing.expect(t, strings.contains(rc.stdout, `"baselined": 2`), rc.stdout)
		testing.expect(t, strings.contains(rc.stdout, `"new": 1`), rc.stdout)
		testing.expect(t, strings.contains(rc.stdout, "/secret"), rc.stdout)

		// Same for `check --filter --baseline --max-errors 1`.
		fbl := join_path(t, dir, "mf_bl.json"); defer delete(fbl)
		ruf := invoke({"check", "--filter", ".x1, .x2", "--schema", sch, "--update-baseline", fbl}); defer run_out_destroy(&ruf)
		testing.expect_value(t, ruf.code, 0)
		rcf := invoke({"check", "--filter", ".x1, .x2, .x3", "--schema", sch, "--baseline", fbl, "--max-errors", "1"}); defer run_out_destroy(&rcf)
		testing.expect_value(t, rcf.code, 1)
		testing.expect(t, strings.contains(rcf.stderr, ".x3"), rcf.stderr)
		testing.expect(t, strings.contains(rcf.stderr, "stury: 2 baselined, 1 new\n"), rcf.stderr)
	}

	// 2. `--baseline` with empty baseline matches non-baselined `--report basic` and `--report problem` byte-for-byte.
	{
		empty_bl := write_tmp_file(t, dir, "empty_bl.json", transmute([]u8)string(`{"version":1,"entries":[]}`)); defer delete(empty_bl)
		par_body := transmute([]u8)string(`{"a":0,"b":"bad","secret":"short"}`)
		f := write_tmp_file(t, dir, "par.json", par_body); defer delete(f)

		// Byte-for-byte parity on stdin for both `basic` and `problem`, and on file for `basic`.
		for rep in ([2]string{"basic", "problem"}) {
			r_plain := invoke({"check", "--schema", sch, "--report", rep, "--max-errors", "2"}, par_body); defer run_out_destroy(&r_plain)
			r_base := invoke({"check", "--schema", sch, "--report", rep, "--max-errors", "2", "--baseline", empty_bl}, par_body); defer run_out_destroy(&r_base)
			testing.expect_value(t, r_base.code, r_plain.code)
			testing.expect_value(t, r_base.stdout, r_plain.stdout)
			testing.expect_value(t, r_base.stderr, r_plain.stderr)
		}
		{
			r_plain := invoke({"check", "--schema", sch, "--report", "basic", "--max-errors", "2", f}); defer run_out_destroy(&r_plain)
			r_base := invoke({"check", "--schema", sch, "--report", "basic", "--max-errors", "2", "--baseline", empty_bl, f}); defer run_out_destroy(&r_base)
			testing.expect_value(t, r_base.code, r_plain.code)
			testing.expect_value(t, r_base.stdout, r_plain.stdout)
			testing.expect_value(t, r_base.stderr, r_plain.stderr)
		}
		{
			r_base := invoke({"check", "--schema", sch, "--report", "problem", "--max-errors", "2", "--baseline", empty_bl, f}); defer run_out_destroy(&r_base)
			testing.expect_value(t, r_base.code, 1)
			testing.expect(t, strings.contains(r_base.stdout, `"file":"par.json"`), r_base.stdout)
			testing.expect(t, strings.contains(r_base.stdout, `"truncated":true`), r_base.stdout)
		}

		// `--baseline --report basic` without `--schema` emits nothing on stdout (matching plain `--report basic`).
		r_nosch := invoke({"check", "--report", "basic", "--baseline", empty_bl, f}); defer run_out_destroy(&r_nosch)
		testing.expect_value(t, r_nosch.code, 0)
		testing.expect_value(t, r_nosch.stdout, "")
	}

	// 3. `--redact /secret` preserves fingerprint stability (unredacted baseline suppresses redacted check!).
	{
		f := write_tmp_file(t, dir, "red.json", transmute([]u8)string(`{"a":1,"b":1,"secret":"s3cr3t!"}`)); defer delete(f)
		bl := join_path(t, dir, "red_bl.json"); defer delete(bl)
		ru := invoke({"check", "--schema", sch, "--update-baseline", bl, f}); defer run_out_destroy(&ru)
		testing.expect_value(t, ru.code, 0)

		rc := invoke({"check", "--schema", sch, "--baseline", bl, "--redact", "/secret", "--report", "json", f}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		testing.expect(t, strings.contains(rc.stdout, `"baselined": 1`), rc.stdout)
		testing.expect(t, strings.contains(rc.stdout, `"new": 0`), rc.stdout)
		testing.expect(t, !strings.contains(rc.stdout, "s3cr3t!"), rc.stdout)
	}

	// 4. Binary CBOR byte-offset shift preserves fingerprint stability.
	{
		// Truncated CBOR map (`0xa1 0x61 'a'`) after 1 vs 2 leading valid items (`0x01`).
		cbor_f := write_tmp_file(t, dir, "bad.cbor", []u8{0x01, 0xa1, 0x61, 'a'}); defer delete(cbor_f)
		cbl := join_path(t, dir, "cbor_bl.json"); defer delete(cbl)
		ru := invoke({"check", "--update-baseline", cbl, cbor_f}); defer run_out_destroy(&ru)
		testing.expect_value(t, ru.code, 0)
		testing.expect_value(t, ru.stderr, "stury: baseline updated (1 entry)\n")

		// Prepend extra valid CBOR items (`0x01, 0x02, 0x03`) shifting the error byte offset.
		testing.expect(t, os.write_entire_file(cbor_f, []u8{0x01, 0x02, 0x03, 0x01, 0xa1, 0x61, 'a'}) == nil, "rewrite shifted cbor")
		rc := invoke({"check", "--baseline", cbl, cbor_f}); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		testing.expect_value(t, rc.stderr, "stury: 1 baselined, 0 new\n")
	}

	// 5. Corrupt `.gz` records `io.read_error` in `--report json` with empty stderr and is never false-greened by `--baseline`.
	{
		corrupt_gz := write_tmp_file(t, dir, "corrupt.json.gz", []u8{0x1f, 0x8b, 0x08, 0x00, 0xde, 0xad, 0xbe, 0xef}); defer delete(corrupt_gz)
		empty_bl := write_tmp_file(t, dir, "empty_gz_bl.json", transmute([]u8)string(`{"version":1,"entries":[]}`)); defer delete(empty_bl)

		rj := invoke({"check", "--report", "json", corrupt_gz}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 5)
		testing.expect_value(t, rj.stderr, "")
		testing.expect(t, strings.contains(rj.stdout, `"code": "io.read_error"`), rj.stdout)

		rbl := invoke({"check", "--baseline", empty_bl, "--report", "json", corrupt_gz}); defer run_out_destroy(&rbl)
		testing.expect_value(t, rbl.code, 5)
		testing.expect(t, strings.contains(rbl.stdout, `"code": "io.read_error"`), rbl.stdout)
	}
}

@(test)
baseline_root_relative_counts_and_multiwave_ndjson :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["id"],
		"properties": {
			"id": {"type": "integer", "minimum": 1},
			"p": {"type": "string"}
		}
	}`)); defer delete(sch)

	// 1. Root-relative path normalization: baseline created at `dir/bl.json` suppresses findings
	//    even when referenced via `dir/subdir/../a.json` across both `--report json` and `--report basic`.
	{
		subdir := join_path(t, dir, "subdir"); defer delete(subdir)
		testing.expect(t, os.make_directory(subdir) == nil, "mkdir subdir")
		fa := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"id":0}`)); defer delete(fa)
		bl := join_path(t, dir, "bl.json"); defer delete(bl)

		ru := invoke({"check", "--schema", sch, "--update-baseline", bl, fa}); defer run_out_destroy(&ru)
		testing.expect_value(t, ru.code, 0)
		bl_raw, rerr := os.read_entire_file(bl, context.allocator); defer delete(bl_raw)
		testing.expect_value(t, rerr, nil)
		testing.expect(t, strings.contains(string(bl_raw), `"file": "a.json"`), string(bl_raw))

		// Access via `subdir/../a.json` (simulating invocation from a nested directory).
		via_sub := strings.concatenate({subdir, "/../a.json"}); defer delete(via_sub)
		for rep in ([3]string{"lines", "json", "basic"}) {
			rc := invoke({"check", "--schema", sch, "--baseline", bl, "--report", rep, via_sub}); defer run_out_destroy(&rc)
			testing.expectf(t, rc.code == 0, "root-relative --report %s got %d (stderr=%q)", rep, rc.code, rc.stderr)
		}

		// Unit-level check of `ci_normalize_path` with `base_dir` for child & outside paths.
		abs_dir, aerr := os.get_absolute_path(dir, context.allocator); defer delete(abs_dir)
		testing.expect_value(t, aerr, nil)
		norm_dir, nerr := cli.ci_normalize_path(abs_dir, context.allocator); defer delete(norm_dir)
		testing.expect_value(t, nerr, nil)
		rel_a, r1 := cli.ci_normalize_path(via_sub, context.allocator, norm_dir); defer delete(rel_a)
		testing.expect_value(t, r1, nil)
		testing.expect_value(t, rel_a, "a.json")
	}

	// 2. Duplicate collapsing with `"count": N`: 2 identical findings collapse to 1 entry with `"count": 2`,
	//    suppress 2 occurrences, catch a 3rd, and reject invalid `"count"` values (`0`, `1.5`, `-1`).
	{
		nd := write_tmp_file(t, dir, "dup.ndjson", transmute([]u8)string("{\"id\":\"bad\"}\n{\"id\":\"bad\"}\n")); defer delete(nd)
		bl := join_path(t, dir, "dup_bl.json"); defer delete(bl)
		ru := invoke({"check", "--schema", sch, "--update-baseline", bl, nd}); defer run_out_destroy(&ru)
		testing.expect_value(t, ru.code, 0)
		testing.expect_value(t, ru.stderr, "stury: baseline updated (1 entry, 2 findings)\n")

		bl_raw, rerr := os.read_entire_file(bl, context.allocator); defer delete(bl_raw)
		testing.expect_value(t, rerr, nil)
		bl_doc, berr := engine.build(bl_raw, engine.spec_of_id(.Json), {}, context.allocator)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&bl_doc)
		br := tape.Reader{doc = &bl_doc}
		en, ep := tape.member(br, tape.ROOT, "entries")
		testing.expect_value(t, ep, tape.Presence.Found)
		_, ep1 := tape.element(br, en, 1)
		testing.expect_value(t, ep1, tape.Presence.Missing) // strictly 1 collapsed entry
		e0, ep0 := tape.element(br, en, 0)
		testing.expect_value(t, ep0, tape.Presence.Found)
		cn, cp := tape.member(br, e0, "count")
		testing.expect_value(t, cp, tape.Presence.Found)
		cnt_val, _, _, cok := tape.number_exact(&bl_doc, cn)
		testing.expect(t, cok && cnt_val == 2, "expected collapsed count == 2")

		r2 := invoke({"check", "--schema", sch, "--baseline", bl, "--report", "json", nd}); defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)
		testing.expect(t, strings.contains(r2.stdout, `"baselined": 2`), r2.stdout)
		testing.expect(t, strings.contains(r2.stdout, `"new": 0`), r2.stdout)

		// Adding a 3rd identical bad row -> 2 baselined, 1 new (exit 1).
		testing.expect(t, os.write_entire_file(nd, transmute([]u8)string("{\"id\":\"bad\"}\n{\"id\":\"bad\"}\n{\"id\":\"bad\"}\n")) == nil, "write 3 dup rows")
		r3 := invoke({"check", "--schema", sch, "--baseline", bl, "--report", "json", nd}); defer run_out_destroy(&r3)
		testing.expect_value(t, r3.code, 1)
		testing.expect(t, strings.contains(r3.stdout, `"baselined": 2`), r3.stdout)
		testing.expect(t, strings.contains(r3.stdout, `"new": 1`), r3.stdout)

		// Invalid `"count"` values exit 2.
		for bad_cnt in ([3]string{
			`{"version":1,"entries":[{"fingerprint":"abc","count":0}]}`,
			`{"version":1,"entries":[{"fingerprint":"abc","count":-1}]}`,
			`{"version":1,"entries":[{"fingerprint":"abc","count":1.5}]}`,
		}) {
			bad_bl := write_tmp_file(t, dir, "bad_cnt.json", transmute([]u8)bad_cnt); defer delete(bad_bl)
			rb := invoke({"check", "--schema", sch, "--baseline", bad_bl, nd}); defer run_out_destroy(&rb)
			testing.expect_value(t, rb.code, 2)
			testing.expect(t, rb.stderr != "", bad_cnt)
		}
	}

	// 3. `--baseline --max-errors 1 --report problem` on multi-record NDJSON MUST NOT mark record 1
	//    with `"truncated":true` when record 1 itself was not truncated.
	{
		empty_bl := write_tmp_file(t, dir, "empty_prob.json", transmute([]u8)string(`{"version":1,"entries":[]}`)); defer delete(empty_bl)
		nd3 := write_tmp_file(t, dir, "three.ndjson", transmute([]u8)string("{\"id\":\"a\"}\n{\"id\":\"b\"}\n{\"id\":\"c\"}\n")); defer delete(nd3)
		rp := invoke({"check", "--schema", sch, "--baseline", empty_bl, "--max-errors", "1", "--report", "problem", nd3}); defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 1)
		testing.expect(t, strings.contains(rp.stdout, `"detail":"1 validation error"`), rp.stdout)
		testing.expect(t, !strings.contains(rp.stdout, `"truncated":true`), rp.stdout)
	}

	// 4. Multi-wave >8 MiB NDJSON `--baseline --report problem` keeps wave-1 and wave-2 records distinct
	//    (no `rec_id` collision across waves).
	{
		empty_bl := write_tmp_file(t, dir, "empty_mw.json", transmute([]u8)string(`{"version":1,"entries":[]}`)); defer delete(empty_bl)
		pad := strings.repeat("a", 90 * 1024); defer delete(pad)
		valid_line := strings.concatenate({`{"id":1,"p":"`, pad, `"}`, "\n"}); defer delete(valid_line)
		sb := strings.builder_make(0, 9 * 1024 * 1024); defer strings.builder_destroy(&sb)
		// First line (wave 1): invalid.
		strings.write_string(&sb, "{\"id\":\"wave1\"}\n")
		// ~96 padded valid lines (~8.6 MiB) to cross the 8 MiB CHECK_WAVE_BYTES boundary.
		for _ in 0 ..< 96 {
			strings.write_string(&sb, valid_line)
		}
		// Final line (wave 2): invalid.
		strings.write_string(&sb, "{\"id\":\"wave2\"}\n")
		mw_f := write_tmp_file(t, dir, "multiwave.ndjson", transmute([]u8)strings.to_string(sb)); defer delete(mw_f)

		rm := invoke({"check", "--schema", sch, "--threads", "2", "--baseline", empty_bl, "--report", "problem", mw_f}); defer run_out_destroy(&rm)
		testing.expect_value(t, rm.code, 1)
		lines := strings.split_lines(strings.trim_right(rm.stdout, "\n")); defer delete(lines)
		testing.expect_value(t, len(lines), 2)
	}
}
