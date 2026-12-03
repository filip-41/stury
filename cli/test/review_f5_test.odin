package cli_tests

import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "stury:cli"
import "stury:testkit"

@(private = "file")
pipe_stdin_lock: sync.Mutex

@(private = "file")
invoke_pipe_stdin :: proc(t: ^testing.T, args: []string, input: []u8) -> Run_Out {
	sync.mutex_guard(&pipe_stdin_lock)
	r, w, perr := os.pipe()
	testing.expectf(t, perr == nil && r != nil && w != nil, "os.pipe failed: %v", perr)
	if perr != nil || r == nil || w == nil {
		return {}
	}
	for left := input; len(left) > 0; {
		n, werr := os.write(w, left)
		testing.expectf(t, werr == nil && n > 0, "pipe write failed: %v", werr)
		if werr != nil || n <= 0 { break }
		left = left[n:]
	}
	_ = os.close(w)

	prev_stdin := os.stdin
	os.stdin = r
	defer {
		os.stdin = prev_stdin
		_ = os.close(r)
	}

	ob := strings.builder_make(context.allocator)
	eb := strings.builder_make(context.allocator)
	code := cli.run_cli(args, nil, strings.to_writer(&ob), strings.to_writer(&eb), false, false, context.allocator)
	return {code = code, stdout = strings.to_string(ob), stderr = strings.to_string(eb)}
}

// HIGH 7: `--to csv`/`tsv` with piped stdin and file input exits 5 on refusal with ZERO partial row bytes.
@(test)
f5_high7_tabular_refusal_no_partial_row_and_exit5 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	BAD_ROW :: `{"a":1,"h":[1,2]}`
	bad_file := write_tmp_file(t, dir, "bad_row.json", transmute([]u8)string(BAD_ROW + "\n")); defer delete(bad_file)

	for fmt_name in ([2]string{"csv", "tsv"}) {
		// Piped stdin (exercises `stream_stdin_delim` + `tab_flush_fn`).
		rp := invoke_pipe_stdin(t, {"--to", fmt_name, "."}, transmute([]u8)string(BAD_ROW)); defer run_out_destroy(&rp)
		testing.expectf(t, rp.code == 5, "piped --to %s: code=%d stdout=%q stderr=%q", fmt_name, rp.code, rp.stdout, rp.stderr)
		testing.expectf(t, rp.stdout == "", "piped --to %s leaked partial row: %q", fmt_name, rp.stdout)
		testing.expect(t, len(rp.stderr) > 0, "expected error message on stderr")

		// File argument.
		rf := invoke({"--to", fmt_name, ".", bad_file}); defer run_out_destroy(&rf)
		testing.expectf(t, rf.code == 5, "file --to %s: code=%d stdout=%q stderr=%q", fmt_name, rf.code, rf.stdout, rf.stderr)
		testing.expectf(t, rf.stdout == "", "file --to %s leaked partial row: %q", fmt_name, rf.stdout)
		testing.expect(t, len(rf.stderr) > 0, "expected error message on stderr")

		// Second row refusal after valid first row must not emit a truncated row 2.
		two_rows := "{\"a\":1,\"b\":2}\n{\"a\":3,\"b\":[4,5]}\n"
		r2p := invoke_pipe_stdin(t, {"--to", fmt_name, "."}, transmute([]u8)two_rows); defer run_out_destroy(&r2p)
		testing.expectf(t, r2p.code == 5, "piped 2-row --to %s: code=%d stdout=%q", fmt_name, r2p.code, r2p.stdout)
		testing.expectf(t, !strings.contains(r2p.stdout, "3,"), "piped 2-row --to %s leaked partial row 2: %q", fmt_name, r2p.stdout)
		testing.expectf(t, !strings.contains(r2p.stdout, "3\t"), "piped 2-row --to %s leaked partial row 2: %q", fmt_name, r2p.stdout)
	}
}

// MEDIUM 6: `fmt` cleanly converts CSV/TSV to YAML and NDJSON (one JSON object per line).
@(test)
f5_medium6_fmt_csv_to_yaml_and_ndjson :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	csv_f := write_tmp_file(t, dir, "x.csv", transmute([]u8)string("a,b\n1,2\n3,4\n")); defer delete(csv_f)
	tsv_f := write_tmp_file(t, dir, "x.tsv", transmute([]u8)string("a\tb\n1\t2\n3\t4\n")); defer delete(tsv_f)
	empty_csv := write_tmp_file(t, dir, "empty.csv", transmute([]u8)string("a,b\n")); defer delete(empty_csv)

	// CSV -> YAML succeeds and round-trips cleanly back to JSON.
	ry := invoke({"fmt", "--to", "yaml", csv_f}); defer run_out_destroy(&ry)
	testing.expectf(t, ry.code == 0, "fmt csv->yaml failed: code=%d stderr=%q", ry.code, ry.stderr)
	ry_back := invoke_str({"--from", "yaml", "-c", "."}, ry.stdout); defer run_out_destroy(&ry_back)
	testing.expect_value(t, ry_back.code, 0)
	testing.expect_value(t, ry_back.stdout, "[{\"a\":\"1\",\"b\":\"2\"},{\"a\":\"3\",\"b\":\"4\"}]\n")

	// TSV -> YAML succeeds too.
	rty := invoke({"fmt", "--to", "yaml", tsv_f}); defer run_out_destroy(&rty)
	testing.expectf(t, rty.code == 0, "fmt tsv->yaml failed: code=%d stderr=%q", rty.code, rty.stderr)
	rty_back := invoke_str({"--from", "yaml", "-c", "."}, rty.stdout); defer run_out_destroy(&rty_back)
	testing.expect_value(t, rty_back.code, 0)
	testing.expect_value(t, rty_back.stdout, "[{\"a\":\"1\",\"b\":\"2\"},{\"a\":\"3\",\"b\":\"4\"}]\n")

	// CSV -> NDJSON emits one JSON object per line (not a single JSON array).
	rnd := invoke({"fmt", "--to", "ndjson", csv_f}); defer run_out_destroy(&rnd)
	testing.expectf(t, rnd.code == 0, "fmt csv->ndjson failed: code=%d stderr=%q", rnd.code, rnd.stderr)
	testing.expect_value(t, rnd.stdout, "{\"a\":\"1\",\"b\":\"2\"}\n{\"a\":\"3\",\"b\":\"4\"}\n")

	// TSV -> NDJSON emits one JSON object per line too.
	rtnd := invoke({"fmt", "--to", "ndjson", tsv_f}); defer run_out_destroy(&rtnd)
	testing.expectf(t, rtnd.code == 0, "fmt tsv->ndjson failed: code=%d stderr=%q", rtnd.code, rtnd.stderr)
	testing.expect_value(t, rtnd.stdout, "{\"a\":\"1\",\"b\":\"2\"}\n{\"a\":\"3\",\"b\":\"4\"}\n")

	// Header-only empty CSV -> NDJSON emits empty output (0 records).
	rempty := invoke({"fmt", "--to", "ndjson", empty_csv}); defer run_out_destroy(&rempty)
	testing.expect_value(t, rempty.code, 0)
	testing.expect_value(t, rempty.stdout, "")
}

// MEDIUM 18: `--stream` strictly rejects invalid UTF-8 and unpaired UTF-16 surrogates (no U+FFFD substitution).
@(test)
f5_medium18_stream_strict_utf8_and_surrogates :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Invalid UTF-8 sequences must fail with exit 5.
	bad_utf8_1 := []u8{'"', 0xff, '"'}
	r1 := invoke({"--stream", "-c", "."}, bad_utf8_1); defer run_out_destroy(&r1)
	testing.expectf(t, r1.code == 5, "stream 0xff: code=%d stdout=%q stderr=%q", r1.code, r1.stdout, r1.stderr)
	testing.expect(t, strings.contains(r1.stderr, "Invalid UTF-8"), r1.stderr)

	// UTF-8-encoded surrogate U+D800 (ED A0 80) must fail with exit 5.
	bad_utf8_2 := []u8{'"', 0xed, 0xa0, 0x80, '"'}
	r2 := invoke({"--stream", "-c", "."}, bad_utf8_2); defer run_out_destroy(&r2)
	testing.expectf(t, r2.code == 5, "stream utf8 surrogate: code=%d stdout=%q stderr=%q", r2.code, r2.stdout, r2.stderr)
	testing.expect(t, strings.contains(r2.stderr, "Invalid UTF-8"), r2.stderr)

	// Lone high surrogate, lone low surrogate, and high surrogate + non-low escape must fail with exit 5.
	for bad_esc in ([3]string{`"\uD800"`, `"\uDC00"`, `"\uD800\u0041"`}) {
		re := invoke_str({"--stream", "-c", "."}, bad_esc); defer run_out_destroy(&re)
		testing.expectf(t, re.code == 5, "stream %s: code=%d stdout=%q stderr=%q", bad_esc, re.code, re.stdout, re.stderr)
		testing.expect(t, strings.contains(re.stderr, "Invalid escape"), re.stderr)
	}

	// Valid surrogate pair and literal valid UTF-8 U+FFFD must still succeed.
	rok1 := invoke_str({"--stream", "-c", "."}, `"\uD83D\uDE00"`); defer run_out_destroy(&rok1)
	testing.expect_value(t, rok1.code, 0)
	testing.expect_value(t, rok1.stdout, "[[],\"😀\"]\n")

	valid_fffd := []u8{'"', 0xef, 0xbf, 0xbd, '"'}
	rok2 := invoke({"--stream", "-c", "."}, valid_fffd); defer run_out_destroy(&rok2)
	testing.expect_value(t, rok2.code, 0)
	testing.expect_value(t, rok2.stdout, "[[],\"\uFFFD\"]\n")

	// `--stream-errors` surfaces invalid UTF-8 / lone surrogate as error events.
	rse := invoke_str({"--stream-errors", "-c", "."}, "\"\\uD800\"\n1\n"); defer run_out_destroy(&rse)
	testing.expect_value(t, rse.code, 0)
	testing.expect(t, strings.contains(rse.stdout, "Invalid escape"), rse.stdout)
	testing.expect(t, strings.contains(rse.stdout, "[[],1]\n"), rse.stdout)
}

// MEDIUM 19: Shared total `--max-memory` across parallel workers and proper `"Exceeds the memory limit"` message.
@(test)
f5_medium19_shared_memory_budget_and_spine_error :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Build a ~2.2 MiB JSON array so `--threads 4` uses parallel paths and exceeds a 400 KiB limit.
	sb := strings.builder_make(context.allocator); defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '[')
	pad := strings.repeat("x", 180, context.allocator); defer delete(pad)
	for i in 0 ..< 10000 {
		if i > 0 { strings.write_byte(&sb, ',') }
		fmt.sbprintf(&sb, "{{\"id\":%d,\"text\":\"%s\"}}", i, pad)
	}
	strings.write_byte(&sb, ']')
	big := write_tmp_file(t, dir, "big.json", transmute([]u8)strings.to_string(sb)); defer delete(big)

	// Whole-doc parallel build (`--threads 4`) and serial build (`--threads 1`) both fail with `"Exceeds the memory limit"`.
	for th in ([2]string{"1", "4"}) {
		r := invoke({"--threads", th, "--max-memory", "400000", ".", big}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 5, "threads=%s '.': code=%d stderr=%q", th, r.code, r.stderr)
		testing.expectf(t, strings.contains(r.stderr, "Exceeds the memory limit"), "threads=%s '.': stderr=%q", th, r.stderr)
		testing.expectf(t, !strings.contains(r.stderr, ": parse error\n"), "threads=%s '.': bare parse error: %q", th, r.stderr)
	}

	// Parallel spine collect (`map(.id)`) under `--threads 4` with tight `--max-memory` reports `"Exceeds the memory limit"`, not bare `"parse error"`.
	for th in ([2]string{"1", "4"}) {
		rm := invoke({"--threads", th, "--max-memory", "100000", "map(.id)", big}); defer run_out_destroy(&rm)
		testing.expectf(t, rm.code == 5, "threads=%s map: code=%d stderr=%q", th, rm.code, rm.stderr)
		testing.expectf(t, strings.contains(rm.stderr, "Exceeds the memory limit"), "threads=%s map: stderr=%q", th, rm.stderr)
		testing.expectf(t, !strings.contains(rm.stderr, ": parse error\n"), "threads=%s map: bare parse error: %q", th, rm.stderr)
	}
}

// Low 5a + 5b: `halt_error` no extra `\n` on strings (jq-1.8.2 parity) AND writer refusal path + reason.
@(test)
f5_low_halt_error_and_writer_refusal_path :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `halt_error` string messages print verbatim without appending an extra newline.
	rh1 := invoke_str({`"missing x\n" | halt_error(1)`}, "null"); defer run_out_destroy(&rh1)
	testing.expect_value(t, rh1.code, 1)
	testing.expect_value(t, rh1.stderr, "missing x\n")

	rh2 := invoke_str({`"err" | halt_error(1)`}, "null"); defer run_out_destroy(&rh2)
	testing.expect_value(t, rh2.code, 1)
	testing.expect_value(t, rh2.stderr, "err")

	// Non-string `halt_error` values still emit JSON followed by `\n`.
	rh3 := invoke_str({`123 | halt_error(2)`}, "null"); defer run_out_destroy(&rh3)
	testing.expect_value(t, rh3.code, 2)
	testing.expect_value(t, rh3.stderr, "123\n")

	// Writer refusal reports specific reason and JSON pointer path.
	rt1 := invoke_str({"--to", "toml", "."}, `{"a":{"b":null}}`); defer run_out_destroy(&rt1)
	testing.expect_value(t, rt1.code, 5)
	testing.expect(t, strings.contains(rt1.stderr, "null") && strings.contains(rt1.stderr, "/a/b"), rt1.stderr)

	rt2 := invoke_str({"fmt", "--from", "json", "--to", "toml"}, `{"a":{"b":null}}`); defer run_out_destroy(&rt2)
	testing.expect_value(t, rt2.code, 5)
	testing.expect(t, strings.contains(rt2.stderr, "null") && strings.contains(rt2.stderr, "/a/b"), rt2.stderr)

	rt3 := invoke_str({"--to", "toml", "."}, `[1,2]`); defer run_out_destroy(&rt3)
	testing.expect_value(t, rt3.code, 5)
	testing.expect(t, strings.contains(rt3.stderr, "object") && strings.contains(rt3.stderr, "/"), rt3.stderr)
}

// Low 5c + 5d: `schema diff --json` control-char escaping AND `--redact` problem + quarantine redaction.
@(test)
f5_low_schema_diff_json_escape_and_redact :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 5c: `schema diff --json` emits RFC 8259 JSON escapes (\u0001, \t) instead of Odin %q (\x01).
	s1 := write_tmp_file(t, dir, "s1.json", transmute([]u8)string(`{"type":"object","properties":{"a\u0001b\tc":{"type":"string"}}}`)); defer delete(s1)
	s2 := write_tmp_file(t, dir, "s2.json", transmute([]u8)string(`{"type":"object","properties":{"a\u0001b\tc":{"type":"integer"}}}`)); defer delete(s2)
	rsd := invoke({"schema", "diff", "--json", s1, s2}); defer run_out_destroy(&rsd)
	testing.expect_value(t, rsd.code, 1)
	testing.expect(t, strings.contains(rsd.stdout, `\u0001`) && strings.contains(rsd.stdout, `\t`), rsd.stdout)
	testing.expect(t, !strings.contains(rsd.stdout, `\x01`), rsd.stdout)
	// Every output line must parse as valid JSON.
	rchk := invoke_str({"check", "--from", "ndjson"}, rsd.stdout); defer run_out_destroy(&rchk)
	testing.expectf(t, rchk.code == 0, "schema diff --json emitted invalid JSON: %q (err=%q)", rsd.stdout, rchk.stderr)

	// 5d: `--redact` masks matching paths without duplicating unrelated messages, AND redacts quarantine record text.
	rsch := write_tmp_file(t, dir, "redact.schema.json", transmute([]u8)string(`{"type":"object","properties":{"secret":{"type":"string","minLength":10},"age":{"type":"integer","minimum":0}}}`)); defer delete(rsch)
	rdata := write_tmp_file(t, dir, "redact.ndjson", transmute([]u8)string("{\"secret\":\"topsecret\",\"age\":-3}\n")); defer delete(rdata)

	rprob := invoke({"check", "--schema", rsch, "--report", "problem", "--redact", "/secret", rdata}); defer run_out_destroy(&rprob)
	testing.expect_value(t, rprob.code, 1)
	testing.expect(t, strings.contains(rprob.stdout, "[REDACTED]"), rprob.stdout)
	testing.expect(t, !strings.contains(rprob.stdout, "topsecret"), rprob.stdout)
	// Unrelated `/age` error must keep its clean `schema.error_message` without duplicated "Title, detail".
	testing.expect(t, !strings.contains(rprob.stdout, "Number is below minimum, number must be at least 0"), rprob.stdout)
	testing.expect(t, strings.contains(rprob.stdout, `"message":"number must be at least 0"`), rprob.stdout)

	qfile := join_path(t, dir, "q.jsonl"); defer delete(qfile)
	rq := invoke({"check", "--schema", rsch, "--quarantine", qfile, "--redact", "/secret", rdata}); defer run_out_destroy(&rq)
	testing.expect_value(t, rq.code, 1)
	qraw, qerr := os.read_entire_file_from_path(qfile, context.allocator)
	testing.expect(t, qerr == nil, "quarantine file readable")
	defer delete(qraw)
	qs := string(qraw)
	testing.expect(t, strings.contains(qs, "[REDACTED]"), qs)
	testing.expect(t, !strings.contains(qs, "topsecret"), qs)
	testing.expect(t, !strings.contains(qs, "Number is below minimum, number must be at least 0"), qs)
	testing.expect(t, strings.contains(qs, `"message":"number must be at least 0"`), qs)
}

// Low 5e + 5f + 5g + 5h + 5i: `--jsonpath -f`, `fmt --to toml` multi-record, `uv.lock`/`Cargo.lock`,
// CSV duplicate header line 1 on piped stdin, and no `Flush` on stderr at exit.
@(test)
f5_low_jsonpath_f_toml_multi_lockfiles_csv_hdr_and_stderr_flush :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 5e: `--jsonpath -f FILE` reads query from FILE.
	qjp := write_tmp_file(t, dir, "q.jp", transmute([]u8)string("$.a.b\n")); defer delete(qjp)
	rjp := invoke_str({"--jsonpath", "-f", qjp}, `{"a":{"b":42}}`); defer run_out_destroy(&rjp)
	testing.expect_value(t, rjp.code, 0)
	testing.expect_value(t, rjp.stdout, "42\n")

	bad_jp := write_tmp_file(t, dir, "bad.jp", transmute([]u8)string("invalid\n")); defer delete(bad_jp)
	rjp_bad := invoke_str({"--jsonpath", "-f", bad_jp}, `{"a":1}`); defer run_out_destroy(&rjp_bad)
	testing.expect_value(t, rjp_bad.code, 3)
	testing.expect(t, strings.contains(rjp_bad.stderr, "bad.jp"), rjp_bad.stderr)

	// 5f: `fmt --to toml` on multi-record input emits ZERO partial TOML before exiting 5.
	rtm1 := invoke_str({"fmt", "--from", "ndjson", "--to", "toml"}, "{\"a\":1}\n{\"b\":2}\n"); defer run_out_destroy(&rtm1)
	testing.expect_value(t, rtm1.code, 5)
	testing.expect_value(t, rtm1.stdout, "")
	testing.expect(t, strings.contains(rtm1.stderr, "writes one document"), rtm1.stderr)

	ja := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"a":1}`)); defer delete(ja)
	jb := write_tmp_file(t, dir, "b.json", transmute([]u8)string(`{"b":2}`)); defer delete(jb)
	rtm2 := invoke({"fmt", "--to", "toml", ja, jb}); defer run_out_destroy(&rtm2)
	testing.expect_value(t, rtm2.code, 5)
	testing.expect_value(t, rtm2.stdout, "")
	testing.expect(t, strings.contains(rtm2.stderr, "writes one document"), rtm2.stderr)

	// 5g: `uv.lock` and `Cargo.lock` auto-detect as TOML.
	uv_lock := write_tmp_file(t, dir, "uv.lock", transmute([]u8)string("version = 1\nrevision = 2\n")); defer delete(uv_lock)
	cargo_lock := write_tmp_file(t, dir, "Cargo.lock", transmute([]u8)string("version = 3\n[[package]]\nname = \"stury\"\n")); defer delete(cargo_lock)
	ruv := invoke({"-c", ".version", uv_lock}); defer run_out_destroy(&ruv)
	testing.expect_value(t, ruv.code, 0)
	testing.expect_value(t, ruv.stdout, "1\n")
	rcargo := invoke({"-c", ".package[0].name", cargo_lock}); defer run_out_destroy(&rcargo)
	testing.expect_value(t, rcargo.code, 0)
	testing.expect_value(t, rcargo.stdout, "\"stury\"\n")

	// 5h: CSV duplicate-header refusal on piped stdin reports line 1 (header), not the data row.
	rcsv_dup := invoke_pipe_stdin(t, {"--from", "csv", "--dups", "refuse", "."}, transmute([]u8)string("a,a\n1,2\n")); defer run_out_destroy(&rcsv_dup)
	testing.expect_value(t, rcsv_dup.code, 5)
	testing.expect(t, strings.contains(rcsv_dup.stderr, "<stdin>:1:3:"), rcsv_dup.stderr)
	testing.expect(t, strings.contains(rcsv_dup.stderr, "a,a"), rcsv_dup.stderr)

	rcsv_hdr_only := invoke_pipe_stdin(t, {"--from", "csv", "--dups", "refuse", "."}, transmute([]u8)string("a,a\n")); defer run_out_destroy(&rcsv_hdr_only)
	testing.expect_value(t, rcsv_hdr_only.code, 5)
	testing.expect(t, strings.contains(rcsv_hdr_only.stderr, "<stdin>:1:3:"), rcsv_hdr_only.stderr)

	// 5i: `stderr_file_writer` does not advertise `.Flush` (so `fmt.wprintf` and exit never call `fsync()` on stderr).
	sw := cli.stderr_file_writer(os.stderr)
	_, has_flush := io.to_flusher(sw)
	testing.expect(t, !has_flush, "stderr_file_writer must not expose .Flush (fsync)")
}
