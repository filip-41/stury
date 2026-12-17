package cli_tests

import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:testkit"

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

	// 5. `--stream --stream-errors` keeps stderr empty and emits error event on stdout.
	{
		r := invoke_str({"-c", "--stream", "--stream-errors", "."}, "{\"a\": [1, @]}\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stderr, "")
		testing.expect(t, strings.contains(r.stdout, "[[\"a\",0],1]\n"), r.stdout)
	}
}

@(test)
tape_error_flag_cure_hints :: proc(t: ^testing.T) {
	testkit.deadline(t)

	Cure_Case :: struct {
		args:      []string,
		src:       string,
		want_code: int,
		wants:     []string,
		forbid:    string,
	}
	xml_ext :: `<!DOCTYPE root SYSTEM "ext.dtd"><root>&ext;</root>`
	for tc in ([?]Cure_Case{
		{{"."},                                     "// comment\n{\"a\": 1}\n",  5, {"--from jsonc", "--from json5"}, ""},
		{{"."},                                     "/* block */ {\"a\": 1}\n",  5, {"--from jsonc"}, ""},
		{{"."},                                     `{"a": 1,}`,                 5, {"--from jsonc", "--from json5"}, ""},
		{{"--from", "jsonc", "."},                  `{"a": @}`,                  5, nil, "--from jsonc"},
		{{"--dups", "refuse", "."},                 `{"a": 1, "a": 2}`,          5, {"--dups last", "--dups first"}, ""},
		{{"--from", "csv", "."},                    "a,b\n1,2,3\n",              5, {"--ragged"}, ""},
		{{"--from", "csv", "."},                    "a,b\n1,he\"llo\n",          5, {"--lazy-quotes"}, ""},
		{{"--from", "xml", "."},                    xml_ext,                     5, {"--unread-entities"}, ""},
		{{"--from", "xml", "--unread-entities", "-c", "."}, xml_ext,             0, nil, ""},
		{{"--from", "ndjson", "--skip-bad", "-c", "."}, "{\"a\": 1,}\n{\"a\": 2}\n", 5, nil, "--from jsonc"},
	}) {
		r := invoke_str(tc.args, tc.src); defer run_out_destroy(&r)
		testing.expectf(t, r.code == tc.want_code, "args=%v code=%d want=%d stderr=%q", tc.args, r.code, tc.want_code, r.stderr)
		for w in tc.wants { testing.expectf(t, strings.contains(r.stderr, w), "args=%v stderr=%q missing %q", tc.args, r.stderr, w) }
		if tc.forbid != "" { testing.expectf(t, !strings.contains(r.stderr, tc.forbid), "args=%v stderr=%q unexpectedly has %q", tc.args, r.stderr, tc.forbid) }
	}

	// Deterministic / length-first CBOR duplicate-key refusal does NOT suggest `--dups last`/`first`.
	dup_cbor := []u8{0xa2, 0x61, 'a', 0x01, 0x61, 'a', 0x02}
	for cbor_fmt in ([]string{"cbor:deterministic", "cbor:length-first"}) {
		rc := invoke({"--from", cbor_fmt, "."}, dup_cbor); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 5)
		testing.expectf(t, !strings.contains(rc.stderr, "--dups"), "%s should not hint --dups: %q", cbor_fmt, rc.stderr)
	}
}

@(test)
tty_gated_plain_filter_did_you_mean :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	obj := `{"user": "alice", "role": "admin"}`
	nested := `{"user": {"name": "alice", "age": 30}}`
	arr_in := `[{"user": "alice"}]`
	hyph := `{"a-b": {"user": "alice"}}`
	arr_obj := `{"user": [1, 2]}`
	csv_in := "user,role\nalice,admin\n"
	tsv_in := "user\trole\nalice\tadmin\n"
	f1 := write_tmp_str(t, dir, "f1.json", obj); defer delete(f1)
	f2 := write_tmp_str(t, dir, "f2.json", obj); defer delete(f2)

	Dym_Case :: struct {
		args:         []string,
		src:          Maybe(string),
		tty:          bool,
		want_code:    int,
		want_stdout:  Maybe(string),
		want_stderr:  string, // substring if non-empty; exact "" if empty and !allow_other_err
		forbid_dym:   bool,
	}
	for tc in ([?]Dym_Case{
		// Top-level typo: TTY gets hint, pipe gets 0 bytes; `-r` and `-e` suppress hint.
		{{".usre"},                obj,     true,  0, "null\n", `did you mean ".user"`, false},
		{{".usre"},                obj,     false, 0, "null\n", "", false},
		{{"-r", ".usre"},          obj,     true,  0, nil,      "", false},
		{{"-e", ".usre"},          obj,     true,  1, nil,      "", false},
		// Nested and indexed field typos.
		{{".user.nmae"},           nested,  true,  0, "null\n", `did you mean ".user.name"`, false},
		{{".user.nmae"},           nested,  false, 0, nil,      "", false},
		{{".[0].usre"},            arr_in,  true,  0, nil,      `did you mean ".[0].user"`, false},
		{{".[].usre"},             arr_in,  true,  0, nil,      `did you mean ".[].user"`, false},
		{{`.["a-b"].usre`},        hyph,    true,  0, nil,      `did you mean ".[\"a-b\"].user"`, false},
		// Runtime failure iterating missing field.
		{{".usre[]"},              arr_obj, true,  5, nil,      `did you mean ".user"`, false},
		{{".usre[]"},              arr_obj, false, 5, nil,      "", true},
		// Present falsy/null fields and distant keys stay silent on TTY.
		{{".active"},              `{"active": false}`, true, 0, nil, "", false},
		{{".user"},                `{"user": null}`,    true, 0, nil, "", false},
		{{".zzzzzz"},              obj,                 true, 0, nil, "", false},
		// Multi-file parallel query respects TTY gate.
		{{".usre", f1, f2},        nil,     true,  0, nil,      `did you mean ".user"`, false},
		{{".usre", f1, f2},        nil,     false, 0, nil,      "", false},
		// Tabular CSV and TSV header-keyed rows emit TTY-gated suggestions.
		{{"--from", "csv", ".usre"}, csv_in, true,  0, "null\n", `did you mean ".user"`, false},
		{{"--from", "csv", ".usre"}, csv_in, false, 0, nil,      "", false},
		{{"--from", "tsv", ".rol"},  tsv_in, true,  0, "null\n", `did you mean ".role"`, false},
	}) {
		in_b: Maybe([]u8) = nil
		if s, ok := tc.src.?; ok { in_b = transmute([]u8)s }
		r := invoke(tc.args, in_b, stderr_tty = tc.tty); defer run_out_destroy(&r)
		testing.expectf(t, r.code == tc.want_code, "args=%v tty=%v code=%d want=%d stderr=%q", tc.args, tc.tty, r.code, tc.want_code, r.stderr)
		if ws, ok := tc.want_stdout.?; ok {
			testing.expectf(t, r.stdout == ws, "args=%v stdout=%q want=%q", tc.args, r.stdout, ws)
		}
		if tc.want_stderr != "" {
			testing.expectf(t, strings.contains(r.stderr, tc.want_stderr), "args=%v stderr=%q missing %q", tc.args, r.stderr, tc.want_stderr)
		} else if tc.forbid_dym {
			testing.expectf(t, !strings.contains(r.stderr, "did you mean"), "args=%v stderr=%q unexpectedly had did you mean", tc.args, r.stderr)
		} else {
			testing.expectf(t, r.stderr == "", "args=%v expected empty stderr, got %q", tc.args, r.stderr)
		}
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
