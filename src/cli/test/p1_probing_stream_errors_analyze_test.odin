package cli_tests

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "stury:cli"
import "stury:testkit"

@(private = "file")
invoke_pipe_stdin_p1 :: proc(t: ^testing.T, args: []string, input: []u8) -> Run_Out {
	sync.mutex_guard(&pipe_stdin_lock)
	r, w, perr := os.pipe()
	testing.expectf(t, perr == nil && r != nil && w != nil, "os.pipe failed: %v", perr)
	if perr != nil || r == nil || w == nil {
		return {}
	}
	for left := input; len(left) > 0; {
		n, werr := os.write(w, left)
		testing.expectf(t, werr == nil && n > 0, "pipe write failed: %v", werr)
		if werr != nil || n <= 0 {
			break
		}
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

@(private = "file")
parse_analyze_u64 :: proc(stderr: string, key: string) -> (u64, bool) {
	idx := strings.index(stderr, key)
	if idx < 0 {
		return 0, false
	}
	rest := stderr[idx + len(key):]
	end := 0
	for end < len(rest) && rest[end] >= '0' && rest[end] <= '9' {
		end += 1
	}
	if end == 0 {
		return 0, false
	}
	v, ok := strconv.parse_u64_of_base(rest[:end], 10)
	return v, ok
}

// =========================================================================
// P1-1: Bounded content probing (stdin & extensionless files) + --infer --facts
// =========================================================================

@(test)
p1_probe_piped_stdin_and_extensionless_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	yaml_src := "name: stury\nport: 8080\n"
	yaml_doc_src := "---\nname: stury\nport: 8080\n"
	toml_src := "[server]\nhost = \"127.0.0.1\"\nport = 8080\n"
	xml_src := "<root><item>ok</item></root>"
	html_src := "<!DOCTYPE html><html><body><p>hi</p></body></html>"

	// 1. Piped stdin (real Unix pipe) probes YAML, TOML, XML, HTML cleanly.
	{
		r := invoke_pipe_stdin_p1(t, {"-c", ".port"}, transmute([]u8)yaml_src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "8080\n")
	}
	{
		r := invoke_pipe_stdin_p1(t, {"-c", ".name"}, transmute([]u8)yaml_doc_src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"stury\"\n")
	}
	{
		r := invoke_pipe_stdin_p1(t, {"-c", ".server.port"}, transmute([]u8)toml_src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "8080\n")
	}
	{
		r := invoke_pipe_stdin_p1(t, {"-c", ".root.item"}, transmute([]u8)xml_src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"ok\"\n")
	}
	{
		r := invoke_pipe_stdin_p1(t, {"-c", ".html.body.p"}, transmute([]u8)html_src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"hi\"\n")
	}

	// 2. Buffered stdin (invoke_str) + --explain reports `detected <fmt> (probed)`.
	{
		r := invoke_str({"--explain", "-c", ".port"}, yaml_src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "8080\n")
		testing.expect(t, strings.contains(r.stderr, "detected yaml (probed)"), r.stderr)
	}
	{
		r := invoke_str({"--explain", "-c", ".server.host"}, toml_src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"127.0.0.1\"\n")
		testing.expect(t, strings.contains(r.stderr, "detected toml (probed)"), r.stderr)
	}
	{
		r := invoke_str({"--explain", "-c", ".root.item"}, xml_src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"ok\"\n")
		testing.expect(t, strings.contains(r.stderr, "detected xml (probed)"), r.stderr)
	}
	{
		r := invoke_str({"--explain", "-c", ".html.body.p"}, html_src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"hi\"\n")
		testing.expect(t, strings.contains(r.stderr, "detected html (probed)"), r.stderr)
	}
	// Piped stdin with --explain also reports `(probed)`.
	{
		r := invoke_pipe_stdin_p1(t, {"--explain", "-c", ".port"}, transmute([]u8)yaml_src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "8080\n")
		testing.expect(t, strings.contains(r.stderr, "detected yaml (probed)"), r.stderr)
	}
	// Explicit --from does NOT emit `(probed)`.
	{
		r := invoke_str({"--explain", "--from", "yaml", "-c", ".port"}, yaml_src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, !strings.contains(r.stderr, "(probed)"), r.stderr)
	}

	// 3. Extensionless files work across query, check, fmt, diff, and edit.
	yfile := write_tmp_file(t, dir, "config_yaml", transmute([]u8)yaml_src); defer delete(yfile)
	yfile2 := write_tmp_file(t, dir, "config_yaml2", transmute([]u8)string("name: stury\nport: 9090\n")); defer delete(yfile2)
	tfile := write_tmp_file(t, dir, "config_toml", transmute([]u8)toml_src); defer delete(tfile)
	xfile := write_tmp_file(t, dir, "doc_xml", transmute([]u8)xml_src); defer delete(xfile)
	hfile := write_tmp_file(t, dir, "page_html", transmute([]u8)html_src); defer delete(hfile)

	{
		r := invoke({"--explain", "-c", ".port", yfile})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "8080\n")
		testing.expect(t, strings.contains(r.stderr, "detected yaml (probed)"), r.stderr)
	}
	{
		r := invoke({"-c", ".server.port", tfile})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "8080\n")
	}
	{
		r := invoke({"-c", ".root.item", xfile})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"ok\"\n")
	}
	{
		r := invoke({"-c", ".html.body.p", hfile})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"hi\"\n")
	}
	// `check` on extensionless & piped stdin YAML.
	{
		r := invoke({"check", yfile})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}
	{
		r := invoke_pipe_stdin_p1(t, {"check"}, transmute([]u8)toml_src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}
	// `fmt` on extensionless & piped stdin YAML -> JSON.
	{
		r := invoke({"fmt", "--to", "json", "-c", yfile})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "\"port\":8080"), r.stdout)
	}
	{
		r := invoke_pipe_stdin_p1(t, {"fmt", "--to", "json", "-c"}, transmute([]u8)yaml_src)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "\"port\":8080"), r.stdout)
	}
	// `diff` on extensionless YAML files.
	{
		r := invoke({"diff", yfile, yfile2})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, "8080") && strings.contains(r.stdout, "9090"), r.stdout)
	}
	// `edit` on extensionless YAML file (non-in-place).
	{
		r := invoke({"edit", ".port = 9999", yfile})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "port: 9999"), r.stdout)
	}
}

@(test)
p1_probe_broken_json_stays_json_exit_5 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Valid JSON on piped stdin stays JSON with no `(probed)` label.
	{
		r := invoke_pipe_stdin_p1(t, {"--explain", "-c", ".a"}, transmute([]u8)string("{\"a\":1}\n"))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "1\n")
		testing.expect(t, !strings.contains(r.stderr, "(probed)"), r.stderr)
	}

	// Broken JSON inputs must NEVER be misdetected as YAML/TOML — must fail as JSON with exit 5.
	for bad in ([]string{"{broken", "[1, 2", "{\"a\": 1,}"}) {
		{
			r := invoke_pipe_stdin_p1(t, {"-c", "."}, transmute([]u8)bad)
			defer run_out_destroy(&r)
			testing.expectf(t, r.code == 5, "piped bad JSON %q expected exit 5, got %d (out=%q err=%q)", bad, r.code, r.stdout, r.stderr)
		}
		{
			r := invoke_str({"-c", "."}, bad)
			defer run_out_destroy(&r)
			testing.expectf(t, r.code == 5, "stdin bad JSON %q expected exit 5, got %d (out=%q err=%q)", bad, r.code, r.stdout, r.stderr)
		}
		fpath := write_tmp_file(t, dir, "broken_noext", transmute([]u8)bad)
		r := invoke({"-c", ".", fpath})
		delete(fpath)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 5, "file bad JSON %q expected exit 5, got %d (out=%q err=%q)", bad, r.code, r.stdout, r.stderr)
	}

	// Valid NDJSON single-element arrays `[1]\n[2]\n` and `["a"]\n["b"]\n` must stay JSON (NOT TOML).
	for nd_arr in ([?]struct{ src, want: string }{
		{"[1]\n[2]\n", "[1]\n[2]\n"},
		{"[\"a\"]\n[\"b\"]\n", "[\"a\"]\n[\"b\"]\n"},
	}) {
		rp := invoke_pipe_stdin_p1(t, {"-c", "."}, transmute([]u8)nd_arr.src)
		defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 0)
		testing.expect_value(t, rp.stdout, nd_arr.want)

		rs := invoke_str({"-c", "."}, nd_arr.src)
		defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 0)
		testing.expect_value(t, rs.stdout, nd_arr.want)
	}

	// Chunked `---` YAML pipe (`"-"` then `"--\na: 1\n"`) does not prematurely lock onto JSON.
	{
		sync.mutex_guard(&pipe_stdin_lock)
		r_fd, w_fd, perr := os.pipe()
		testing.expect(t, perr == nil && r_fd != nil && w_fd != nil)
		if perr == nil && r_fd != nil && w_fd != nil {
			Chunk_Ctx :: struct { w: ^os.File }
			cctx := Chunk_Ctx{w = w_fd}
			th := thread.create_and_start_with_data(&cctx, proc(raw: rawptr) {
				c := (^Chunk_Ctx)(raw)
				_, _ = os.write(c.w, transmute([]u8)string("-"))
				time.sleep(15 * time.Millisecond)
				_, _ = os.write(c.w, transmute([]u8)string("--\na: 1\n"))
				_ = os.close(c.w)
			})
			prev_stdin := os.stdin
			os.stdin = r_fd
			ob := strings.builder_make(); defer strings.builder_destroy(&ob)
			eb := strings.builder_make(); defer strings.builder_destroy(&eb)
			code := cli.run_cli({"-c", ".a"}, nil, strings.to_writer(&ob), strings.to_writer(&eb), false, false, context.allocator)
			os.stdin = prev_stdin
			_ = os.close(r_fd)
			thread.join(th)
			thread.destroy(th)
			testing.expect_value(t, code, 0)
			testing.expect_value(t, strings.to_string(ob), "1\n")
		}
	}

	// Probed stdin pipe `halt` (exit 0) and `halt_error(3)` (exit 3) on YAML input.
	{
		rh0 := invoke_pipe_stdin_p1(t, {"-c", "halt"}, transmute([]u8)string("a: 1\n"))
		defer run_out_destroy(&rh0)
		testing.expect_value(t, rh0.code, 0)
		testing.expect_value(t, rh0.stdout, "")

		rh3 := invoke_pipe_stdin_p1(t, {"-c", `"boom" | halt_error(3)`}, transmute([]u8)string("a: 1\n"))
		defer run_out_destroy(&rh3)
		testing.expect_value(t, rh3.code, 3)
		testing.expect(t, strings.contains(rh3.stderr, "boom"), rh3.stderr)
	}

	// `--sample` probes YAML on stdin/extensionless inputs cleanly.
	{
		rsmp := invoke_str({"--sample", "1", "-c", ".a"}, "a: 1\n")
		defer run_out_destroy(&rsmp)
		testing.expect_value(t, rsmp.code, 0)
		testing.expect_value(t, rsmp.stdout, "1\n")
	}

	// >8 KiB multibyte UTF-8 XML piped stdin probes cleanly without splitting a UTF-8 rune.
	{
		buf := make([dynamic]u8, 0, 10000)
		defer delete(buf)
		append(&buf, "<root><v>")
		for len(buf) < 8191 {
			append(&buf, 'x')
		}
		append(&buf, "€€</v></root>")
		rxml := invoke_pipe_stdin_p1(t, {"-c", ".root.v | length"}, buf[:])
		defer run_out_destroy(&rxml)
		testing.expect_value(t, rxml.code, 0)
		testing.expect(t, strings.trim_space(rxml.stdout) != "", rxml.stdout)
	}
}

@(test)
p1_infer_facts_labels_inferred_scalars :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	csv1 := write_tmp_file(t, dir, "a.csv", transmute([]u8)string("name,age,ok\nalice,30,true\n")); defer delete(csv1)
	csv2 := write_tmp_file(t, dir, "b.csv", transmute([]u8)string("name,age,ok\nalice,31,false\n")); defer delete(csv2)

	// Query with --infer --facts notes that inferred scalar types are inferred.
	{
		r := invoke({"--infer", "--facts", "-c", ".", csv1})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "\"age\":30"), r.stdout)
		testing.expect(t, strings.contains(r.stderr, "inferred"), r.stderr)
	}
	// fmt with --infer --facts notes inferred scalar types.
	{
		r := invoke({"fmt", "--infer", "--facts", "--to", "json", "-c", csv1})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "inferred"), r.stderr)
	}
	// diff with --infer --facts labels inferred scalar changes in text and NDJSON reports.
	{
		r := invoke({"diff", "--infer", "--facts", csv1, csv2})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, "(inferred)"), r.stdout)
	}
	{
		r := invoke({"diff", "--infer", "--facts", "--report", "ndjson", csv1, csv2})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, "\"inferred\":true"), r.stdout)
	}
}

// =========================================================================
// P1-2: In-band error envelopes (--stream-errors unified with --skip-bad)
// =========================================================================

@(test)
p1_stream_errors_inband_ndjson_and_piped_stdin :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	mixed := "{\"a\":1}\n{broken\n{\"a\":2}\n"
	path := write_tmp_file(t, dir, "mixed.ndjson", transmute([]u8)mixed); defer delete(path)

	// 1. --stream-errors --skip-bad --from ndjson interleaves valid records + structured error envelope on stdout and exits 5.
	{
		r := invoke_str({"--stream-errors", "--skip-bad", "--from", "ndjson", "-c", "."}, mixed)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		lines := strings.split_lines(strings.trim_space(r.stdout))
		defer delete(lines)
		testing.expect_value(t, len(lines), 3)
		if len(lines) == 3 {
			testing.expect_value(t, lines[0], "{\"a\":1}")
			testing.expect(t, strings.contains(lines[1], "\"record\":2"), lines[1])
			testing.expect(t, strings.contains(lines[1], "\"at\":\"<stdin>:2:"), lines[1])
			testing.expect(t, strings.contains(lines[1], "\"text\":\"{broken\""), lines[1])
			testing.expect(t, strings.contains(lines[1], "\"problem\":{"), lines[1])
			testing.expect_value(t, lines[2], "{\"a\":2}")
		}
	}

	// 2. --stream-errors --from ndjson (without explicit --skip-bad) also emits in-band envelopes on file input.
	{
		r := invoke({"--stream-errors", "--from", "ndjson", "-c", ".", path})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		lines := strings.split_lines(strings.trim_space(r.stdout))
		defer delete(lines)
		testing.expect_value(t, len(lines), 3)
		if len(lines) == 3 {
			testing.expect_value(t, lines[0], "{\"a\":1}")
			testing.expect(t, strings.contains(lines[1], "\"record\":2"), lines[1])
			testing.expect(t, strings.contains(lines[1], "\"problem\":{"), lines[1])
			testing.expect_value(t, lines[2], "{\"a\":2}")
		}
	}

	// 3. Piped stdin streaming with --stream-errors --skip-bad --from ndjson.
	{
		r := invoke_pipe_stdin_p1(t, {"--stream-errors", "--skip-bad", "--from", "ndjson", "-c", "."}, transmute([]u8)mixed)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		lines := strings.split_lines(strings.trim_space(r.stdout))
		defer delete(lines)
		testing.expect_value(t, len(lines), 3)
		if len(lines) == 3 {
			testing.expect_value(t, lines[0], "{\"a\":1}")
			testing.expect(t, strings.contains(lines[1], "\"record\":2"), lines[1])
			testing.expect(t, strings.contains(lines[1], "\"text\":\"{broken\""), lines[1])
			testing.expect(t, strings.contains(lines[1], "\"problem\":{"), lines[1])
			testing.expect_value(t, lines[2], "{\"a\":2}")
		}
	}

	// 4. Record-level budget failure emits structured budget envelope and continues.
	{
		deep := "{\"a\":1}\n[[[[1]]]]\n{\"a\":2}\n"
		r := invoke_str({"--stream-errors", "--skip-bad", "--max-depth", "2", "--from", "ndjson", "-c", "."}, deep)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		lines := strings.split_lines(strings.trim_space(r.stdout))
		defer delete(lines)
		testing.expect_value(t, len(lines), 3)
		if len(lines) == 3 {
			testing.expect_value(t, lines[0], "{\"a\":1}")
			testing.expect(t, strings.contains(lines[1], "\"record\":2"), lines[1])
			testing.expect(t, strings.contains(lines[1], "Budget exceeded"), lines[1])
			testing.expect_value(t, lines[2], "{\"a\":2}")
		}
	}

	// 5. Existing jq 1.8.2 `--stream --stream-errors` behavior stays intact (`[msg, path]`, exit 0).
	{
		r := invoke_str({"--stream", "--stream-errors", "-c", "."}, "[1,2")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "[\"Unfinished JSON term"), r.stdout)
	}

	// 6. `.ndjson` file with `--stream-errors` (no explicit `--from ndjson` or `--skip-bad`) stays in record-framed mode.
	{
		r := invoke({"--stream-errors", "-c", ".a", path})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		lines := strings.split_lines(strings.trim_space(r.stdout))
		defer delete(lines)
		testing.expect_value(t, len(lines), 3)
		if len(lines) == 3 {
			testing.expect_value(t, lines[0], "1")
			testing.expect(t, strings.contains(lines[1], "\"record\":2") && strings.contains(lines[1], "\"problem\":{"), lines[1])
			testing.expect_value(t, lines[2], "2")
		}
	}

	// 7. `--from json-seq --stream-errors` emits NDJSON error envelopes (no 0x1E) unless output framing is JSON-seq (`--to json-seq`).
	{
		seq_mixed := "\x1e{\"a\":1}\n\x1e{broken\n\x1e{\"a\":2}\n"
		r_nd := invoke_pipe_stdin_p1(t, {"--from", "json-seq", "--stream-errors", "-c", "."}, transmute([]u8)seq_mixed)
		defer run_out_destroy(&r_nd)
		testing.expect_value(t, r_nd.code, 5)
		testing.expect(t, !strings.contains(r_nd.stdout, "\x1e"), r_nd.stdout)
		testing.expect(t, strings.contains(r_nd.stdout, "\"record\":2") && strings.contains(r_nd.stdout, "\"problem\":{"), r_nd.stdout)

		r_seq := invoke_pipe_stdin_p1(t, {"--from", "json-seq", "--stream-errors", "--to", "json-seq", "-c", "."}, transmute([]u8)seq_mixed)
		defer run_out_destroy(&r_seq)
		testing.expect_value(t, r_seq.code, 5)
		testing.expect(t, strings.contains(r_seq.stdout, "\x1e{\"record\":2"), r_seq.stdout)
	}

	// 8. `--sample` + `--stream-errors` on NDJSON emits in-band error envelopes for bad records.
	{
		r := invoke({"--sample", "2", "--seed", "1", "--stream-errors", "-c", ".", path})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stdout, "\"record\":2") && strings.contains(r.stdout, "\"problem\":{"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "{\"a\":1}") && strings.contains(r.stdout, "{\"a\":2}"), r.stdout)
	}
}

// =========================================================================
// P1-3: --explain-analyze (runtime actuals & --plan-out / --plan-file)
// =========================================================================

@(test)
p1_explain_analyze_json_ndjson_csv_parquet_and_plan_pin :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. JSON partial scan (.a) builds fewer nodes than whole document (.) and reports analyze actuals.
	big_json := strings.builder_make(); defer strings.builder_destroy(&big_json)
	strings.write_string(&big_json, `{"a":42,"unused":[`)
	for i in 0 ..< 200 {
		if i > 0 { strings.write_byte(&big_json, ',') }
		fmt.sbprintf(&big_json, `{{"k":%d,"v":"item-%d"}}`, i, i)
	}
	strings.write_string(&big_json, `]}`)
	jpath := write_tmp_file(t, dir, "big.json", transmute([]u8)strings.to_string(big_json)); defer delete(jpath)

	{
		r_part := invoke({"--explain-analyze", "-c", ".a", jpath}); defer run_out_destroy(&r_part)
		r_whole := invoke({"--explain-analyze", "-c", ".", jpath}); defer run_out_destroy(&r_whole)
		testing.expect_value(t, r_part.code, 0)
		testing.expect_value(t, r_whole.code, 0)
		testing.expect_value(t, r_part.stdout, "42\n")
		testing.expect(t, strings.contains(r_part.stderr, "route:"), r_part.stderr)
		testing.expect(t, strings.contains(r_part.stderr, "analyze ("), r_part.stderr)
		testing.expect(t, strings.contains(r_part.stderr, "elapsed_ms="), r_part.stderr)

		n_part, ok_p := parse_analyze_u64(r_part.stderr, "nodes_built=")
		n_whole, ok_w := parse_analyze_u64(r_whole.stderr, "nodes_built=")
		testing.expect(t, ok_p && ok_w, r_part.stderr)
		testing.expectf(t, n_part < n_whole, "expected partial nodes_built (%d) < whole (%d)", n_part, n_whole)
	}

	// 2. NDJSON conditional-whole query reports records_scanned, records_matched, rows_pruned.
	ndjson_src := "{\"id\":1,\"keep\":true}\n{\"id\":2,\"keep\":false}\n{\"id\":3,\"keep\":true}\n{\"id\":4,\"keep\":false}\n"
	npath := write_tmp_file(t, dir, "events.ndjson", transmute([]u8)ndjson_src); defer delete(npath)
	{
		r := invoke({"--explain-analyze", "-c", "select(.keep == true)", npath})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"id\":1,\"keep\":true}\n{\"id\":3,\"keep\":true}\n")
		scanned, ok_s := parse_analyze_u64(r.stderr, "records_scanned=")
		matched, ok_m := parse_analyze_u64(r.stderr, "records_matched=")
		pruned, ok_r := parse_analyze_u64(r.stderr, "rows_pruned=")
		testing.expect(t, ok_s && ok_m && ok_r, r.stderr)
		testing.expect_value(t, scanned, u64(4))
		testing.expect_value(t, matched, u64(2))
		testing.expect_value(t, pruned, u64(2))
	}

	// 3. CSV conditional-whole query reports rows_pruned == 2; partial query reports nodes_built > 0.
	csv_src := "name,dept\nalice,eng\nbob,sales\ncarol,eng\ndave,ops\n"
	cpath := write_tmp_file(t, dir, "staff.csv", transmute([]u8)csv_src); defer delete(cpath)
	{
		r := invoke({"--explain-analyze", "-c", `select(.dept == "eng")`, cpath})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "\"alice\""), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "\"carol\""), r.stdout)
		pruned, ok_r := parse_analyze_u64(r.stderr, "rows_pruned=")
		testing.expect(t, ok_r && pruned == 2, r.stderr)
	}
	{
		r := invoke({"--explain-analyze", "-c", `select(.dept == "eng") | .name`, cpath})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"alice\"\n\"carol\"\n")
		nodes, ok_n := parse_analyze_u64(r.stderr, "nodes_built=")
		scanned, ok_s := parse_analyze_u64(r.stderr, "records_scanned=")
		matched, ok_m := parse_analyze_u64(r.stderr, "records_matched=")
		testing.expect(t, ok_n && nodes > 0 && ok_s && scanned == 4 && ok_m && matched == 2, r.stderr)
	}

	// 4. Parquet query with --explain-analyze reports actuals and row-group pruning.
	pq_in := "[{\"city\":\"oslo\",\"temp\":5},{\"city\":\"rome\",\"temp\":28},{\"city\":\"paris\",\"temp\":22}]\n"
	rpq_gen := invoke_str({"fmt", "--from", "json", "--to", "parquet"}, pq_in); defer run_out_destroy(&rpq_gen)
	testing.expectf(t, rpq_gen.code == 0, "fmt to parquet failed: %s", rpq_gen.stderr)
	pq_path := write_tmp_file(t, dir, "weather.parquet", transmute([]u8)rpq_gen.stdout); defer delete(pq_path)
	{
		r := invoke({"--explain-analyze", "-c", "select(.temp > 20) | .city", pq_path})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"rome\"\n\"paris\"\n")
		testing.expect(t, strings.contains(r.stderr, "analyze ("), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "elapsed_ms="), r.stderr)
	}
	{
		r := invoke({"--explain-analyze", "-c", "select(.temp > 100) | .city", pq_path})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "")
		pruned, ok_r := parse_analyze_u64(r.stderr, "rows_pruned=")
		testing.expect(t, ok_r && pruned == 3, r.stderr)
	}

	// 5. Fallback reason reporting when direct projection falls back on type mismatch.
	{
		mixed_types := "{\"a\":1}\n123\n{\"a\":2}\n"
		mpath := write_tmp_file(t, dir, "mixed_types.ndjson", transmute([]u8)mixed_types); defer delete(mpath)
		r := invoke({"--explain-analyze", "-c", ".a", mpath})
		defer run_out_destroy(&r)
		testing.expect(t, strings.contains(r.stderr, "fallback="), r.stderr)
	}

	// 6. --explain-analyze --plan-out writes JSON with `"analyze":{...}`, and --plan-file verifies cleanly.
	pin_path := join_path(t, dir, "plan.json"); defer delete(pin_path)
	{
		r := invoke({"--explain-analyze", "--plan-out", pin_path, "-c", ".a", jpath})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		raw, rerr := os.read_entire_file(pin_path, context.allocator)
		testing.expect(t, rerr == nil, "plan-out file readable")
		defer delete(raw)
		pin_str := string(raw)
		testing.expect(t, strings.contains(pin_str, "\"analyze\":{"), pin_str)
		testing.expect(t, strings.contains(pin_str, "\"bytes_in\":"), pin_str)
		testing.expect(t, strings.contains(pin_str, "\"elapsed_ms\":"), pin_str)
	}
	{
		r := invoke({"--plan-file", pin_path, "-c", ".a", jpath})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "42\n")
	}
}
