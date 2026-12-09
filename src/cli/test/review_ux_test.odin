package cli_tests

import "core:os"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:testkit"

@(private = "file")
ux_invoke_cfg :: proc(args: []string, cwd: string, stdin_bytes: Maybe([]u8) = nil, alloc := context.allocator) -> Run_Out {
	ob := strings.builder_make(alloc)
	eb := strings.builder_make(alloc)
	code := cli.run_cli(
		args,
		stdin_bytes,
		strings.to_writer(&ob),
		strings.to_writer(&eb),
		alloc           = alloc,
		discover_config = true,
		config_cwd      = cwd,
	)
	return {code = code, stdout = strings.to_string(ob), stderr = strings.to_string(eb)}
}

@(private = "file")
ux_put_file :: proc(t: ^testing.T, root, rel, content: string, alloc := context.allocator) -> string {
	p := join_path(t, root, rel, alloc)
	dir := os.dir(p)
	if dir != "" && dir != "." && !os.exists(dir) {
		merr := os.make_directory_all(dir)
		testing.expectf(t, merr == nil || merr == .Exist, "mkdir %s failed: %v", dir, merr)
	}
	werr := os.write_entire_file(p, transmute([]u8)content)
	testing.expectf(t, werr == nil, "write %s failed: %v", p, werr)
	return p
}

@(private = "file")
ux_parse_json :: proc(t: ^testing.T, text: string, loc := #caller_location) -> tape.Document {
	err := engine.validate(transmute([]u8)text, engine.spec_of_id(.Json), {})
	testing.expectf(t, err == nil, "invalid JSON (%v): %s", err, text, loc = loc)
	doc, berr := engine.build(transmute([]u8)text, engine.spec_of_id(.Json), {}, context.allocator)
	testing.expectf(t, berr == nil, "failed to build JSON doc (%v): %s", berr, text, loc = loc)
	return doc
}

@(private = "file")
ux_json_at :: proc(doc: ^tape.Document, steps: []tape.Step) -> (tape.Node_Index, bool) {
	r := tape.Reader{doc = doc}
	cur := tape.ROOT
	for s in steps {
		#partial switch v in s {
		case tape.Name:
			nxt, p := tape.member(r, cur, string(v))
			if p != .Found { return tape.NO_NODE, false }
			cur = nxt
		case tape.Index:
			nxt, p := tape.element(r, cur, int(v))
			if p != .Found { return tape.NO_NODE, false }
			cur = nxt
		case:
			return tape.NO_NODE, false
		}
	}
	return cur, true
}

@(private = "file")
ux_json_int :: proc(t: ^testing.T, doc: ^tape.Document, steps: []tape.Step, loc := #caller_location) -> i64 {
	n, ok := ux_json_at(doc, steps)
	testing.expectf(t, ok, "missing JSON path %v", steps, loc = loc)
	if !ok { return 0 }
	v, _, _, nok := tape.number_exact(doc, n)
	testing.expect(t, nok, "expected integer node", loc = loc)
	return v
}

@(private = "file")
ux_json_len :: proc(t: ^testing.T, doc: ^tape.Document, steps: []tape.Step, loc := #caller_location) -> int {
	n, ok := ux_json_at(doc, steps)
	testing.expectf(t, ok, "missing JSON path %v", steps, loc = loc)
	if !ok { return 0 }
	r := tape.Reader{doc = doc}
	it, _, cerr := tape.children(r, n, context.allocator, .Group)
	testing.expect(t, cerr == nil, "children failed", loc = loc)
	defer tape.destroy_children(&it)
	cnt := 0
	for {
		_, _, p := tape.next_child(r, &it, .Group)
		if p != .Found { break }
		cnt += 1
	}
	return cnt
}

// Fix 2: `--no-ignore` disables `.gitignore`/git ignore files while STILL honoring `[files].exclude` in `stury.toml`.
@(test)
review_ux_no_ignore_preserves_config_exclude :: proc(t: ^testing.T) {
	testkit.deadline(t)
	repo := make_tmp_dir(t); defer drop_tmp_dir(repo)

	delete(ux_put_file(t, repo, ".git/config", "[core]\n"))
	delete(ux_put_file(t, repo, ".gitignore", "gitignored.json\n"))
	delete(ux_put_file(t, repo, "stury.toml", "version = 1\n[files]\nexclude = [\"vendor/**\"]\n"))
	delete(ux_put_file(t, repo, "good.json", `{"ok":true}`))
	gi_f := ux_put_file(t, repo, "gitignored.json", `{broken_gitignored`); defer delete(gi_f)
	delete(ux_put_file(t, repo, "vendor/vendored.json", `{broken_vendor`))

	// Default walk honors both `.gitignore` and `[files].exclude`.
	{
		r := ux_invoke_cfg({"check", repo}, repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stderr, "")
	}

	// `--no-ignore` disables `.gitignore` (catches `gitignored.json`) but STILL honors `[files].exclude` (skips `vendor/`).
	{
		r := ux_invoke_cfg({"check", "--no-ignore", repo}, repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "gitignored.json"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "vendored.json"), r.stderr)
	}

	// Fixing `gitignored.json` makes `check --no-ignore` pass cleanly because `vendor/` stays excluded by `stury.toml`.
	testing.expect_value(t, os.write_entire_file(gi_f, transmute([]u8)string(`{"ok":true}`)), nil)
	{
		r := ux_invoke_cfg({"check", "--no-ignore", repo}, repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stderr, "")
	}

	// `--no-ignore --no-config` disables both gitignore and `stury.toml`, so `vendor/vendored.json` is checked.
	{
		r := ux_invoke_cfg({"check", "--no-ignore", "--no-config", repo}, repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "vendored.json"), r.stderr)
	}
}

// Fix 3: `--redact /PTR` never leaks redacted secrets via sibling diagnostic snippets on the same line
// (plain `--report lines`, `--baseline --report lines`, multi-line vs same-line, wildcards, container redaction, and parse errors).
@(test)
review_ux_redact_sibling_snippet_no_leak :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "user.schema.json", transmute([]u8)string(`{
		"type": "object",
		"properties": {
			"user": {
				"type": "object",
				"properties": {
					"name": {"type": "string"},
					"password": {"type": "string", "minLength": 3},
					"creds": {"type": "object"}
				}
			},
			"count": {"type": "integer"}
		}
	}`)); defer delete(sch)

	// 1. Single-line JSON: sibling diagnostic on `/user/name` must NOT leak `/user/password` in its snippet.
	same_line := `{"user":{"name":123,"password":"SUPER_SECRET_PASSWORD"}}`
	{
		r := invoke_str({"check", "--schema", sch, "--redact", "/user/password"}, same_line); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "/user/name"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "SUPER_SECRET_PASSWORD"), r.stderr)
	}

	// 2. Same check with `--baseline --report lines` (records snippets through `ci_record_schema_errors`).
	empty_bl := write_tmp_file(t, dir, "empty_bl.json", transmute([]u8)string(`{"version":1,"entries":[]}`)); defer delete(empty_bl)
	same_f := write_tmp_file(t, dir, "same.json", transmute([]u8)same_line); defer delete(same_f)
	{
		r := invoke({"check", "--schema", sch, "--baseline", empty_bl, "--report", "lines", "--redact", "/user/password", same_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "/user/name"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "SUPER_SECRET_PASSWORD"), r.stderr)
	}

	// 3. Multi-line JSON: sibling on a DIFFERENT line still gets its safe snippet, while password line never leaks.
	multi_line := "{\n  \"user\": {\n    \"name\": 123,\n    \"password\": \"SUPER_SECRET_PASSWORD\"\n  }\n}\n"
	{
		r := invoke_str({"check", "--schema", sch, "--redact", "/user/password"}, multi_line); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "/user/name"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, `"name": 123`), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "SUPER_SECRET_PASSWORD"), r.stderr)
	}

	// 4. Container redaction (`--redact /user/creds`) suppresses sibling snippet on the same line as a redacted subtree,
	//    while preserving a safe snippet on an unrelated line (`/count`).
	container_doc := "{\n  \"user\": {\"name\": 123, \"creds\": {\"token\": \"TOP_SECRET_TOKEN\"}},\n  \"count\": \"bad\"\n}\n"
	{
		r := invoke_str({"check", "--schema", sch, "--redact", "/user/creds"}, container_doc); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "/user/name"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "/count"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, `"count": "bad"`), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "TOP_SECRET_TOKEN"), r.stderr)
	}

	// 5. Wildcard redaction (`--redact /users/*/password`) on NDJSON suppresses secret line but keeps safe record's snippet.
	wsch := write_tmp_file(t, dir, "users.schema.json", transmute([]u8)string(`{
		"type": "object",
		"properties": {
			"users": {
				"type": "array",
				"items": {
					"type": "object",
					"properties": {
						"name": {"type": "string"},
						"password": {"type": "string"}
					}
				}
			}
		}
	}`)); defer delete(wsch)
	nd_body := "{\"users\":[{\"name\":1,\"password\":\"WILD_SECRET_99\"}]}\n{\"users\":[{\"name\":2}]}\n"
	nd_f := write_tmp_file(t, dir, "users.ndjson", transmute([]u8)nd_body); defer delete(nd_f)
	{
		r := invoke({"check", "--schema", wsch, "--redact", "/users/*/password", nd_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, !strings.contains(r.stderr, "WILD_SECRET_99"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, `"name":2`), r.stderr)
	}

	// 6. Malformed JSON with `--redact` fails closed (omits parse error snippet so secrets on the broken line never leak).
	bad_json := `{"user":{"password":"BROKEN_LINE_SECRET","name":bad}}`
	{
		r := invoke_str({"check", "--schema", sch, "--redact", "/user/password"}, bad_json); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, !strings.contains(r.stderr, "BROKEN_LINE_SECRET"), r.stderr)
	}
}

// Fix 4: `--report problem` must not emit duplicate empty truncated records under `--max-errors`,
// and `--report json` summary must accurately report totals and set `"truncated": true` when capped.
@(test)
review_ux_problem_and_json_max_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "item.schema.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["a", "b", "c"],
		"properties": {
			"a": {"type": "integer"},
			"b": {"type": "integer"},
			"c": {"type": "integer"}
		},
		"additionalProperties": false
	}`)); defer delete(sch)

	// 4A-1: Multi-record NDJSON (3 invalid records, 1 error each) with `--max-errors 1 --report problem`:
	//       must emit strictly 1 Problem Details object (no duplicate empty truncated records) and match empty baseline!
	nd3 := write_tmp_file(t, dir, "nd3.ndjson", transmute([]u8)string(
		"{\"a\":\"bad1\",\"b\":1,\"c\":1}\n" +
		"{\"a\":\"bad2\",\"b\":1,\"c\":1}\n" +
		"{\"a\":\"bad3\",\"b\":1,\"c\":1}\n",
	)); defer delete(nd3)
	empty_bl := write_tmp_file(t, dir, "empty_bl.json", transmute([]u8)string(`{"version":1,"entries":[]}`)); defer delete(empty_bl)
	{
		rp := invoke({"check", "--schema", sch, "--max-errors", "1", "--report", "problem", nd3}); defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 1)
		lines := strings.split_lines(strings.trim_right(rp.stdout, "\n")); defer delete(lines)
		testing.expect_value(t, len(lines), 1)
		testing.expect(t, !strings.contains(rp.stdout, `"errors":[]`), rp.stdout)
		testing.expect(t, !strings.contains(rp.stdout, "input failed schema validation"), rp.stdout)

		rpb := invoke({"check", "--schema", sch, "--baseline", empty_bl, "--max-errors", "1", "--report", "problem", nd3}); defer run_out_destroy(&rpb)
		testing.expect_value(t, rpb.code, 1)
		bl_lines := strings.split_lines(strings.trim_right(rpb.stdout, "\n")); defer delete(bl_lines)
		testing.expect_value(t, len(bl_lines), 1)
	}

	// 4A-2: Multi-record NDJSON where record 1 itself has 2 errors and record 2 has 2 errors with `--max-errors 1 --report problem`:
	//       emits strictly 1 line with 1 error and `"truncated":true`, never a second empty truncated record.
	nd2_multi := write_tmp_file(t, dir, "nd2m.ndjson", transmute([]u8)string(
		"{\"a\":\"x\",\"b\":\"y\",\"c\":1}\n" +
		"{\"a\":\"z\",\"b\":\"w\",\"c\":1}\n",
	)); defer delete(nd2_multi)
	{
		rp := invoke({"check", "--schema", sch, "--max-errors", "1", "--report", "problem", nd2_multi}); defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 1)
		lines := strings.split_lines(strings.trim_right(rp.stdout, "\n")); defer delete(lines)
		testing.expect_value(t, len(lines), 1)
		testing.expect(t, strings.contains(rp.stdout, `"truncated":true`), rp.stdout)
		testing.expect(t, !strings.contains(rp.stdout, `"errors":[]`), rp.stdout)
	}

	// 4B-1: Single JSON doc with 3 errors under `--max-errors 1 --report json`:
	//       `diagnostics` has 1 item, `summary` reports `total: 3, errors: 3, new: 3, truncated: true`.
	single3 := write_tmp_file(t, dir, "single3.json", transmute([]u8)string(`{"a":"x","b":"y","c":"z"}`)); defer delete(single3)
	{
		rj := invoke({"check", "--schema", sch, "--max-errors", "1", "--report", "json", single3}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 1)
		doc := ux_parse_json(t, rj.stdout); defer tape.destroy_document(&doc)
		testing.expect_value(t, ux_json_len(t, &doc, {tape.Name("diagnostics")}), 1)
		testing.expect_value(t, ux_json_int(t, &doc, {tape.Name("summary"), tape.Name("total")}), 3)
		testing.expect_value(t, ux_json_int(t, &doc, {tape.Name("summary"), tape.Name("errors")}), 3)
		testing.expect_value(t, ux_json_int(t, &doc, {tape.Name("summary"), tape.Name("new")}), 3)
		tn, tok := ux_json_at(&doc, {tape.Name("summary"), tape.Name("truncated")})
		testing.expect(t, tok && doc.nodes[tn].kind == .True, rj.stdout)
	}

	// 4B-2: Non-truncated `--report json` omits `summary.truncated`.
	{
		rj := invoke({"check", "--schema", sch, "--max-errors", "10", "--report", "json", single3}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 1)
		doc := ux_parse_json(t, rj.stdout); defer tape.destroy_document(&doc)
		testing.expect_value(t, ux_json_len(t, &doc, {tape.Name("diagnostics")}), 3)
		testing.expect_value(t, ux_json_int(t, &doc, {tape.Name("summary"), tape.Name("total")}), 3)
		_, tok := ux_json_at(&doc, {tape.Name("summary"), tape.Name("truncated")})
		testing.expect(t, !tok, rj.stdout)
	}

	// 4B-3: Multi-record NDJSON (3 invalid records) under `--max-errors 1 --report json`:
	//       `diagnostics` has 1 item, `summary` reports `total: 3, errors: 3, new: 3, truncated: true`.
	{
		rj := invoke({"check", "--schema", sch, "--max-errors", "1", "--report", "json", nd3}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 1)
		doc := ux_parse_json(t, rj.stdout); defer tape.destroy_document(&doc)
		testing.expect_value(t, ux_json_len(t, &doc, {tape.Name("diagnostics")}), 1)
		testing.expect_value(t, ux_json_int(t, &doc, {tape.Name("summary"), tape.Name("total")}), 3)
		testing.expect_value(t, ux_json_int(t, &doc, {tape.Name("summary"), tape.Name("errors")}), 3)
		testing.expect_value(t, ux_json_int(t, &doc, {tape.Name("summary"), tape.Name("new")}), 3)
		tn, tok := ux_json_at(&doc, {tape.Name("summary"), tape.Name("truncated")})
		testing.expect(t, tok && doc.nodes[tn].kind == .True, rj.stdout)
	}

	// 4B-4: `--skip-bad --max-errors 2 --report json` on 5 malformed NDJSON lines:
	//       `diagnostics` has 2 items, `summary` reports `total: 5, errors: 5, new: 5, truncated: true`.
	bad5 := write_tmp_file(t, dir, "bad5.ndjson", transmute([]u8)string("{\n{\n{\n{\n{\n")); defer delete(bad5)
	{
		rj := invoke({"check", "--from", "ndjson", "--skip-bad", "--max-errors", "2", "--report", "json", bad5}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 5)
		doc := ux_parse_json(t, rj.stdout); defer tape.destroy_document(&doc)
		testing.expect_value(t, ux_json_len(t, &doc, {tape.Name("diagnostics")}), 2)
		testing.expect_value(t, ux_json_int(t, &doc, {tape.Name("summary"), tape.Name("total")}), 5)
		testing.expect_value(t, ux_json_int(t, &doc, {tape.Name("summary"), tape.Name("errors")}), 5)
		testing.expect_value(t, ux_json_int(t, &doc, {tape.Name("summary"), tape.Name("new")}), 5)
		tn, tok := ux_json_at(&doc, {tape.Name("summary"), tape.Name("truncated")})
		testing.expect(t, tok && doc.nodes[tn].kind == .True, rj.stdout)
	}

	// 4B-5: `--baseline --max-errors 1 --report json` sets `summary.truncated: true` and keeps exact counts.
	{
		rj := invoke({"check", "--schema", sch, "--baseline", empty_bl, "--max-errors", "1", "--report", "json", single3}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 1)
		doc := ux_parse_json(t, rj.stdout); defer tape.destroy_document(&doc)
		testing.expect_value(t, ux_json_len(t, &doc, {tape.Name("diagnostics")}), 1)
		testing.expect_value(t, ux_json_int(t, &doc, {tape.Name("summary"), tape.Name("total")}), 3)
		testing.expect_value(t, ux_json_int(t, &doc, {tape.Name("summary"), tape.Name("errors")}), 3)
		testing.expect_value(t, ux_json_int(t, &doc, {tape.Name("summary"), tape.Name("new")}), 3)
		tn, tok := ux_json_at(&doc, {tape.Name("summary"), tape.Name("truncated")})
		testing.expect(t, tok && doc.nodes[tn].kind == .True, rj.stdout)
	}

	// 4B-6: `check --filter --max-errors 1 --report json` sets `summary.truncated: true`.
	{
		rj := invoke({"check", "--filter", ".x1, .x2, .x3", "--schema", sch, "--max-errors", "1", "--report", "json"}); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 1)
		doc := ux_parse_json(t, rj.stdout); defer tape.destroy_document(&doc)
		testing.expect_value(t, ux_json_len(t, &doc, {tape.Name("diagnostics")}), 1)
		tn, tok := ux_json_at(&doc, {tape.Name("summary"), tape.Name("truncated")})
		testing.expect(t, tok && doc.nodes[tn].kind == .True, rj.stdout)
	}
}
