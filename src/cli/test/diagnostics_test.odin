package cli_tests

import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:testkit"

@(private = "file")
invoke_tty :: proc(args: []string, stdin_bytes: Maybe([]u8) = nil, stderr_tty := false, alloc := context.allocator) -> Run_Out {
	ob := strings.builder_make(alloc)
	eb := strings.builder_make(alloc)
	code := cli.run_cli(args, stdin_bytes, strings.to_writer(&ob), strings.to_writer(&eb), alloc = alloc, stderr_is_tty = stderr_tty)
	return {code = code, stdout = strings.to_string(ob), stderr = strings.to_string(eb)}
}

@(test)
stream_json_fault_snippets :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Short line parse fault emits pre-error events and renders snippet + caret on stderr.
	{
		r := invoke_str({"-c", "--stream", "."}, "{\"a\": [1, @, 2]}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect_value(t, r.stdout, "[[\"a\",0],1]\n")
		testing.expect(t, strings.contains(r.stderr, "stury: parse error: <stdin>:1:"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "  {\"a\": [1, @, 2]}\n"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "            ^\n"), r.stderr)
	}

	// 1b. Exact caret columns for missing separator after whitespace (`{"k":[1   tru]}`) and bad token before newline (`{"a": @\n}`).
	{
		r_sep := invoke_str({"-c", "--stream", "."}, `{"k":[1   tru]}`)
		defer run_out_destroy(&r_sep)
		testing.expect_value(t, r_sep.code, 5)
		testing.expect(t, strings.contains(r_sep.stderr, "  {\"k\":[1   tru]}\n"), r_sep.stderr)
		testing.expect(t, strings.contains(r_sep.stderr, "            ^\n"), r_sep.stderr)

		r_nl := invoke_str({"-c", "--stream", "."}, "{\"a\": @\n}")
		defer run_out_destroy(&r_nl)
		testing.expect_value(t, r_nl.code, 5)
		testing.expect(t, strings.contains(r_nl.stderr, "  {\"a\": @\n"), r_nl.stderr)
		testing.expect(t, strings.contains(r_nl.stderr, "        ^\n"), r_nl.stderr)
	}

	// 2. >256-byte line parse fault renders a bounded windowed snippet with caret (no unbounded buffer).
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"pad":"`)
		for _ in 0 ..< 320 {
			strings.write_byte(&sb, 'x')
		}
		strings.write_string(&sb, `", "bad": @}` + "\n")
		r := invoke_str({"-c", "--stream", "."}, strings.to_string(sb))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "stury: parse error:"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "..."), r.stderr)
		testing.expect(t, strings.contains(r.stderr, `"bad": @}`), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "^\n"), r.stderr)
	}

	// 3. Multi-buffer boundary (> 70 KiB file crossing 64 KiB read refills) still shows accurate line + snippet.
	{
		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		for i in 0 ..< 1600 {
			fmt.sbprintf(&sb, "{{\"idx\":%d,\"payload\":\"0123456789abcdef0123456789abcdef\"}}\n", i)
		}
		strings.write_string(&sb, "{\"idx\":1600,\"broken\": @}\n")
		testing.expect(t, strings.builder_len(sb) > 70 * 1024, "expected >70 KiB multi-refill stream")
		path := write_tmp_file(t, dir, "big_stream.ndjson", transmute([]u8)strings.to_string(sb))
		defer delete(path)

		r := invoke({"-c", "--stream", "empty", path})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, ":1601:"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, `{"idx":1600,"broken": @}`), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "^\n"), r.stderr)
	}

	// 4. Invalid UTF-8 under `--stream` fails cleanly without a broken snippet.
	{
		bad_utf8 := []u8{'"', 0xff, 0xfe, '"', '\n'}
		r := invoke({"-c", "--stream", "."}, bad_utf8)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "Invalid UTF-8"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "^\n"), r.stderr)
	}

	// 5. `--stream-errors` keeps stderr empty and emits error event on stdout.
	{
		r := invoke_str({"-c", "--stream-errors", "."}, "{\"a\": [1, @]}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stderr, "")
		testing.expect(t, strings.contains(r.stdout, "[[\"a\",0],1]\n"), r.stdout)
	}
}

@(test)
check_baseline_snippets_and_fingerprint_stability :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "s.schema.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["id", "name"],
		"properties": {
			"id": {"type": "integer", "minimum": 1},
			"name": {"type": "string", "minLength": 2}
		}
	}`)); defer delete(sch)

	fa := write_tmp_file(t, dir, "a.json", transmute([]u8)string("{\n  \"id\": 0,\n  \"name\": \"ok\"\n}\n")); defer delete(fa)
	bl := join_path(t, dir, "baseline.json"); defer delete(bl)

	ru := invoke({"check", "--schema", sch, "--update-baseline", bl, fa})
	defer run_out_destroy(&ru)
	testing.expect_value(t, ru.code, 0)

	// Baseline file must never store snippet text.
	bl_raw, rerr := os.read_entire_file(bl, context.allocator)
	testing.expect_value(t, rerr, nil)
	defer delete(bl_raw)
	testing.expect(t, !strings.contains(string(bl_raw), `"snippet"`), string(bl_raw))

	// Shift lines and add a new schema error: baselined `/id` stays suppressed, new `/name` prints source snippet + caret.
	testing.expect(t, os.write_entire_file(fa, transmute([]u8)string("\n\n{\n  \"id\": 0,\n  \"name\": \"x\"\n}\n")) == nil, "rewrite a.json")
	rc := invoke({"check", "--schema", sch, "--baseline", bl, fa})
	defer run_out_destroy(&rc)
	testing.expect_value(t, rc.code, 1)
	testing.expect(t, strings.contains(rc.stderr, "stury: 1 baselined, 1 new\n"), rc.stderr)
	testing.expect(t, strings.contains(rc.stderr, `  "name": "x"`), rc.stderr)
	testing.expect(t, strings.contains(rc.stderr, "^\n"), rc.stderr)
	testing.expect(t, !strings.contains(rc.stderr, "/id"), rc.stderr)

	// New parse error under `--baseline` also displays its source snippet + caret.
	testing.expect(t, os.write_entire_file(fa, transmute([]u8)string("{\"id\": 01}\n")) == nil, "rewrite bad syntax a.json")
	rp := invoke({"check", "--schema", sch, "--baseline", bl, fa})
	defer run_out_destroy(&rp)
	testing.expect_value(t, rp.code, 5)
	testing.expect(t, strings.contains(rp.stderr, "  {\"id\": 01}\n"), rp.stderr)
	testing.expect(t, strings.contains(rp.stderr, "^\n"), rp.stderr)
}

@(test)
tape_error_flag_cure_hints :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Strict JSON line comment hints `--from jsonc` / `--from json5`.
	{
		r := invoke_str({"."}, "// comment\n{\"a\": 1}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "--from jsonc"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "--from json5"), r.stderr)
	}

	// 2. Strict JSON block comment hints `--from jsonc` / `--from json5`.
	{
		r := invoke_str({"."}, "/* block */ {\"a\": 1}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "--from jsonc"), r.stderr)
	}

	// 3. Strict JSON trailing comma hints `--from jsonc` / `--from json5`.
	{
		r := invoke_str({"."}, `{"a": 1,}`)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "--from jsonc"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "--from json5"), r.stderr)
	}

	// 4. Already using `--from jsonc` does NOT suggest `--from jsonc`.
	{
		r := invoke_str({"--from", "jsonc", "."}, `{"a": @}`)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, !strings.contains(r.stderr, "--from jsonc"), r.stderr)
	}

	// 5. Duplicate key refusal hints `--dups last` / `--dups first`.
	{
		r := invoke_str({"--dups", "refuse", "."}, `{"a": 1, "a": 2}`)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "--dups last"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "--dups first"), r.stderr)
	}

	// 6. CSV ragged width hints `--ragged`, and CSV bare quote hints `--lazy-quotes`.
	{
		r1 := invoke_str({"--from", "csv", "."}, "a,b\n1,2,3\n")
		defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 5)
		testing.expect(t, strings.contains(r1.stderr, "--ragged"), r1.stderr)

		r2 := invoke_str({"--from", "csv", "."}, "a,b\n1,he\"llo\n")
		defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 5)
		testing.expect(t, strings.contains(r2.stderr, "--lazy-quotes"), r2.stderr)
	}

	// 7. XML unread external entity hints `--unread-entities` (and succeeds when passed).
	{
		xml_src := `<!DOCTYPE root SYSTEM "ext.dtd"><root>&ext;</root>`
		r := invoke_str({"--from", "xml", "."}, xml_src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "--unread-entities"), r.stderr)

		rok := invoke_str({"--from", "xml", "--unread-entities", "-c", "."}, xml_src)
		defer run_out_destroy(&rok)
		testing.expect_value(t, rok.code, 0)
	}

	// 8. Ignored records under `--skip-bad` do not spam flag hints.
	{
		r := invoke_str({"--from", "ndjson", "--skip-bad", "-c", "."}, "{\"a\": 1,}\n{\"a\": 2}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, !strings.contains(r.stderr, "--from jsonc"), r.stderr)
	}

	// 9. Deterministic / length-first CBOR duplicate-key refusal does NOT suggest `--dups last`/`first`.
	{
		// CBOR map {"a": 1, "a": 2}: a2 61 61 01 61 61 02
		dup_cbor := []u8{0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02}
		for cbor_fmt in ([]string{"cbor:deterministic", "cbor:length-first"}) {
			rc := invoke({"--from", cbor_fmt, "."}, dup_cbor)
			defer run_out_destroy(&rc)
			testing.expect_value(t, rc.code, 5)
			testing.expectf(t, !strings.contains(rc.stderr, "--dups"), "%s should not hint --dups: %q", cbor_fmt, rc.stderr)
		}
	}
}

@(test)
tty_gated_plain_filter_did_you_mean :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	obj := transmute([]u8)string(`{"user": "alice", "role": "admin"}`)

	// 1. Typo returning null: TTY stderr gets concise suggestion; piped stderr gets 0 bytes.
	{
		r_tty := invoke_tty({".usre"}, obj, stderr_tty = true)
		defer run_out_destroy(&r_tty)
		testing.expect_value(t, r_tty.code, 0)
		testing.expect_value(t, r_tty.stdout, "null\n")
		testing.expect(t, strings.contains(r_tty.stderr, `did you mean ".user"`), r_tty.stderr)

		r_pipe := invoke_tty({".usre"}, obj, stderr_tty = false)
		defer run_out_destroy(&r_pipe)
		testing.expect_value(t, r_pipe.code, 0)
		testing.expect_value(t, r_pipe.stdout, "null\n")
		testing.expect_value(t, r_pipe.stderr, "")
	}

	// 2. `-r` and `-e` strictly suppress the TTY hint (0 stderr bytes).
	{
		r_raw := invoke_tty({"-r", ".usre"}, obj, stderr_tty = true)
		defer run_out_destroy(&r_raw)
		testing.expect_value(t, r_raw.code, 0)
		testing.expect_value(t, r_raw.stderr, "")

		r_exit := invoke_tty({"-e", ".usre"}, obj, stderr_tty = true)
		defer run_out_destroy(&r_exit)
		testing.expect_value(t, r_exit.code, 1)
		testing.expect_value(t, r_exit.stderr, "")
	}

	// 3. Nested and indexed field typos (`.user.nmae`, `.[0].usre`, `.[].usre`, `.["a-b"].usre`).
	{
		nested := transmute([]u8)string(`{"user": {"name": "alice", "age": 30}}`)
		r_tty := invoke_tty({".user.nmae"}, nested, stderr_tty = true)
		defer run_out_destroy(&r_tty)
		testing.expect_value(t, r_tty.code, 0)
		testing.expect_value(t, r_tty.stdout, "null\n")
		testing.expect(t, strings.contains(r_tty.stderr, `did you mean ".user.name"`), r_tty.stderr)

		r_pipe := invoke_tty({".user.nmae"}, nested, stderr_tty = false)
		defer run_out_destroy(&r_pipe)
		testing.expect_value(t, r_pipe.stderr, "")

		arr_in := transmute([]u8)string(`[{"user": "alice"}]`)
		r_idx := invoke_tty({".[0].usre"}, arr_in, stderr_tty = true)
		defer run_out_destroy(&r_idx)
		testing.expect_value(t, r_idx.code, 0)
		testing.expect(t, strings.contains(r_idx.stderr, `did you mean ".[0].user"`), r_idx.stderr)

		r_all := invoke_tty({".[].usre"}, arr_in, stderr_tty = true)
		defer run_out_destroy(&r_all)
		testing.expect_value(t, r_all.code, 0)
		testing.expect(t, strings.contains(r_all.stderr, `did you mean ".[].user"`), r_all.stderr)

		hyph := transmute([]u8)string(`{"a-b": {"user": "alice"}}`)
		r_hyph := invoke_tty({`.["a-b"].usre`}, hyph, stderr_tty = true)
		defer run_out_destroy(&r_hyph)
		testing.expect_value(t, r_hyph.code, 0)
		testing.expect(t, strings.contains(r_hyph.stderr, `did you mean ".[\"a-b\"].user"`), r_hyph.stderr)
	}

	// 4. Runtime failure when iterating missing field (`.usre[]` on `{"user":[1,2]}`).
	{
		arr_obj := transmute([]u8)string(`{"user": [1, 2]}`)
		r_tty := invoke_tty({".usre[]"}, arr_obj, stderr_tty = true)
		defer run_out_destroy(&r_tty)
		testing.expect_value(t, r_tty.code, 5)
		testing.expect(t, strings.contains(r_tty.stderr, `did you mean ".user"`), r_tty.stderr)

		r_pipe := invoke_tty({".usre[]"}, arr_obj, stderr_tty = false)
		defer run_out_destroy(&r_pipe)
		testing.expect_value(t, r_pipe.code, 5)
		testing.expect(t, !strings.contains(r_pipe.stderr, "did you mean"), r_pipe.stderr)
	}

	// 5. Present falsy/null fields and distant keys produce 0 stderr bytes even on a TTY.
	{
		r_false := invoke_tty({".active"}, transmute([]u8)string(`{"active": false}`), stderr_tty = true)
		defer run_out_destroy(&r_false)
		testing.expect_value(t, r_false.code, 0)
		testing.expect_value(t, r_false.stderr, "")

		r_null := invoke_tty({".user"}, transmute([]u8)string(`{"user": null}`), stderr_tty = true)
		defer run_out_destroy(&r_null)
		testing.expect_value(t, r_null.code, 0)
		testing.expect_value(t, r_null.stderr, "")

		r_far := invoke_tty({".zzzzzz"}, obj, stderr_tty = true)
		defer run_out_destroy(&r_far)
		testing.expect_value(t, r_far.code, 0)
		testing.expect_value(t, r_far.stderr, "")
	}

	// 6. Multi-file parallel query respects the same TTY gate.
	{
		f1 := write_tmp_file(t, dir, "f1.json", obj); defer delete(f1)
		f2 := write_tmp_file(t, dir, "f2.json", obj); defer delete(f2)

		r_tty := invoke_tty({".usre", f1, f2}, nil, stderr_tty = true)
		defer run_out_destroy(&r_tty)
		testing.expect_value(t, r_tty.code, 0)
		testing.expect(t, strings.contains(r_tty.stderr, `did you mean ".user"`), r_tty.stderr)

		r_pipe := invoke_tty({".usre", f1, f2}, nil, stderr_tty = false)
		defer run_out_destroy(&r_pipe)
		testing.expect_value(t, r_pipe.code, 0)
		testing.expect_value(t, r_pipe.stderr, "")
	}

	// 7. Tabular CSV and TSV header-keyed row objects also emit TTY-gated suggestions.
	{
		csv_in := transmute([]u8)string("user,role\nalice,admin\n")
		r_csv_tty := invoke_tty({"--from", "csv", ".usre"}, csv_in, stderr_tty = true)
		defer run_out_destroy(&r_csv_tty)
		testing.expect_value(t, r_csv_tty.code, 0)
		testing.expect_value(t, r_csv_tty.stdout, "null\n")
		testing.expect(t, strings.contains(r_csv_tty.stderr, `did you mean ".user"`), r_csv_tty.stderr)

		r_csv_pipe := invoke_tty({"--from", "csv", ".usre"}, csv_in, stderr_tty = false)
		defer run_out_destroy(&r_csv_pipe)
		testing.expect_value(t, r_csv_pipe.code, 0)
		testing.expect_value(t, r_csv_pipe.stderr, "")

		tsv_in := transmute([]u8)string("user\trole\nalice\tadmin\n")
		r_tsv_tty := invoke_tty({"--from", "tsv", ".rol"}, tsv_in, stderr_tty = true)
		defer run_out_destroy(&r_tsv_tty)
		testing.expect_value(t, r_tsv_tty.code, 0)
		testing.expect_value(t, r_tsv_tty.stdout, "null\n")
		testing.expect(t, strings.contains(r_tsv_tty.stderr, `did you mean ".role"`), r_tsv_tty.stderr)
	}
}

@(test)
redact_sibling_snippet_and_malformed_quarantine_no_leak :: proc(t: ^testing.T) {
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

	// 1. Single-line JSON: sibling diagnostic on `/user/name` must not leak `/user/password` in its snippet.
	same_line := `{"user":{"name":123,"password":"SUPER_SECRET_PASSWORD"}}`
	{
		r := invoke_str({"check", "--schema", sch, "--redact", "/user/password"}, same_line); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "/user/name"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "SUPER_SECRET_PASSWORD"), r.stderr)
	}

	// 2. Same check with `--baseline --report lines`.
	empty_bl := write_tmp_file(t, dir, "empty_bl.json", transmute([]u8)string(`{"version":1,"entries":[]}`)); defer delete(empty_bl)
	same_f := write_tmp_file(t, dir, "same.json", transmute([]u8)same_line); defer delete(same_f)
	{
		r := invoke({"check", "--schema", sch, "--baseline", empty_bl, "--report", "lines", "--redact", "/user/password", same_f}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "/user/name"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "SUPER_SECRET_PASSWORD"), r.stderr)
	}

	// 3. Multi-line JSON: sibling on a different line still gets its safe snippet, while password line never leaks.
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

	// 6. Malformed JSON with `--redact` fails closed (omits parse error snippet and redacts quarantine record).
	bad_json := `{"user":{"password":"BROKEN_LINE_SECRET","name":bad}}`
	{
		r := invoke_str({"check", "--schema", sch, "--redact", "/user/password"}, bad_json); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, !strings.contains(r.stderr, "BROKEN_LINE_SECRET"), r.stderr)
	}
	{
		q_path := join_path(t, dir, "bad.jsonl"); defer delete(q_path)
		inp := "{\"secret\":\"TOP_SECRET\", broken\n"
		r := invoke({"check", "--schema", sch, "--from", "ndjson", "--skip-bad", "--redact", "/secret", "--quarantine", q_path}, transmute([]u8)inp)
		defer run_out_destroy(&r)
		qbytes, qerr := os.read_entire_file(q_path, context.allocator)
		testing.expect(t, qerr == nil)
		defer delete(qbytes)
		testing.expect(t, !strings.contains(string(qbytes), "TOP_SECRET"), string(qbytes))
		testing.expect(t, strings.contains(string(qbytes), "[REDACTED: unable to redact record]"), string(qbytes))
	}
}

@(test)
runtime_error_record_number_and_line_relative_columns :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Runtime errors on multi-record streams include record/line number `(at file:N)`.
	nd := "{\"a\":1}\n{\"a\":\"x\"}\n"
	f := write_tmp_file(t, dir, "rt.ndjson", transmute([]u8)nd); defer delete(f)

	for args in ([][]string{
		{".a + 1", f},
		{"--threads", "1", ".a + 1", f},
		{"--threads", "4", ".a + 1", f},
	}) {
		r := invoke(args); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, ":2):"), r.stderr)
	}

	rs := invoke_str({"--from", "ndjson", ".a + 1"}, nd); defer run_out_destroy(&rs)
	testing.expect_value(t, rs.code, 5)
	testing.expect(t, strings.contains(rs.stderr, ":2):"), rs.stderr)

	rr := invoke_str({"-R", `if . == "b" then error("bad") else . end`}, "a\nb\n"); defer run_out_destroy(&rr)
	testing.expect_value(t, rr.code, 5)
	testing.expect(t, strings.contains(rr.stderr, ":2):"), rr.stderr)

	// `-n` should not print `<null>:0`.
	rn := invoke({"-n", `error("boom")`}); defer run_out_destroy(&rn)
	testing.expect_value(t, rn.code, 5)
	testing.expect(t, !strings.contains(rn.stderr, ":0"), rn.stderr)

	// 2. Parse-error column on stdin and streaming JSON values is line-relative, not record-relative.
	r1 := invoke_str({"."}, "1 2 xyz"); defer run_out_destroy(&r1)
	testing.expect_value(t, r1.code, 5)
	testing.expect(t, strings.contains(r1.stderr, ":1:5:"), r1.stderr)

	r2 := invoke_str({"."}, "1\n2 3 xyz"); defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 5)
	testing.expect(t, strings.contains(r2.stderr, ":2:5:"), r2.stderr)

	r3 := invoke_str({"."}, `{"a":1} {"b":}`); defer run_out_destroy(&r3)
	testing.expect_value(t, r3.code, 5)
	testing.expect(t, strings.contains(r3.stderr, ":1:14:"), r3.stderr)

	// Verify `Byte_Stream` streaming JSON value reader tracks line-relative `start_col` directly.
	sf := write_tmp_file(t, dir, "stream_cols.json", transmute([]u8)string("1 2 xyz\n  [1] bad")); defer delete(sf)
	bs, ok := cli.byte_stream_open(sf, nil, io.Writer{}, context.allocator)
	testing.expect(t, ok, "byte_stream_open")
	defer cli.byte_stream_close(&bs)

	rec := make([dynamic]u8); defer delete(rec)
	lines_before, col_before := i64(0), i64(0)
	Want :: struct {
		text:      string,
		line, col: i64,
	}
	wants := []Want{
		{"1", 0, 0},
		{"2", 0, 2},
		{"xyz", 0, 4},
		{"[1]", 1, 2},
		{"bad", 1, 6},
	}
	for w in wants {
		has, sl, sc, err := cli.byte_stream_next_json_value(&bs, &rec, &lines_before, &col_before)
		testing.expect_value(t, err, os.Error(nil))
		testing.expect(t, has, "expected token")
		testing.expect_value(t, string(rec[:]), w.text)
		testing.expect_value(t, sl, w.line)
		testing.expect_value(t, sc, w.col)
	}
}
