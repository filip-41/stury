package cli_tests

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:testkit"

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

	Probe_Case :: struct {
		fname, src, expr, want, explain_needle: string,
	}
	yaml_src := "name: stury\nport: 8080\n"
	toml_src := "[server]\nhost = \"127.0.0.1\"\nport = 8080\n"
	cases := [?]Probe_Case{
		{"config_yaml", yaml_src, ".port", "8080\n", "detected yaml (probed)"},
		{"",            "---\nname: stury\nport: 8080\n", ".name", "\"stury\"\n", "detected yaml (probed)"},
		{"config_toml", toml_src, ".server.port", "8080\n", "detected toml (probed)"},
		{"doc_xml",     "<root><item>ok</item></root>", ".root.item", "\"ok\"\n", "detected xml (probed)"},
		{"page_html",   "<!DOCTYPE html><html><body><p>hi</p></body></html>", ".html.body.p", "\"hi\"\n", "detected html (probed)"},
	}

	// 1-3. Piped stdin, buffered stdin + `--explain`, and extensionless files probe YAML/TOML/XML/HTML cleanly.
	for pc in cases {
		rp := invoke_pipe_stdin(t, {"--explain", "-c", pc.expr}, transmute([]u8)pc.src); defer run_out_destroy(&rp)
		testing.expectf(t, rp.code == 0 && rp.stdout == pc.want && strings.contains(rp.stderr, pc.explain_needle), "pipe %s: code=%d out=%q err=%q", pc.expr, rp.code, rp.stdout, rp.stderr)

		expect_cli(t, {"--explain", "-c", pc.expr}, stdin_text = pc.src, want_stdout = pc.want, stderr_contains = pc.explain_needle)

		if pc.fname != "" {
			fp := write_tmp_str(t, dir, pc.fname, pc.src); defer delete(fp)
			expect_cli(t, {"--explain", "-c", pc.expr, fp}, want_stdout = pc.want, stderr_contains = pc.explain_needle)
		}
	}
	// Explicit `--from` does NOT emit `(probed)`.
	expect_cli(t, {"--explain", "--from", "yaml", "-c", ".port"}, stdin_text = yaml_src, want_stdout = "8080\n", stderr_not_contains = "(probed)")

	// Extensionless & piped `check`, `fmt`, `diff`, `edit`.
	yfile := write_tmp_str(t, dir, "config_yaml_ops", yaml_src); defer delete(yfile)
	yfile2 := write_tmp_str(t, dir, "config_yaml_ops2", "name: stury\nport: 9090\n"); defer delete(yfile2)
	expect_cli(t, {"check", yfile})
	{
		rc := invoke_pipe_stdin(t, {"check"}, transmute([]u8)toml_src); defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
	}
	expect_cli(t, {"fmt", "--to", "json", "-c", yfile}, stdout_contains = "\"port\":8080")
	{
		rf := invoke_pipe_stdin(t, {"fmt", "--to", "json", "-c"}, transmute([]u8)yaml_src); defer run_out_destroy(&rf)
		testing.expect_value(t, rf.code, 0)
		testing.expect(t, strings.contains(rf.stdout, "\"port\":8080"), rf.stdout)
	}
	{
		rd := invoke({"diff", yfile, yfile2}); defer run_out_destroy(&rd)
		testing.expect_value(t, rd.code, 1)
		testing.expect(t, strings.contains(rd.stdout, "8080") && strings.contains(rd.stdout, "9090"), rd.stdout)
	}
	expect_cli(t, {"edit", ".port = 9999", yfile}, stdout_contains = "port: 9999")
}

@(test)
p1_probe_broken_json_stays_json_exit_5 :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Valid JSON on piped stdin stays JSON with no `(probed)` label.
	{
		r := invoke_pipe_stdin(t, {"--explain", "-c", ".a"}, transmute([]u8)string("{\"a\":1}\n"))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "1\n")
		testing.expect(t, !strings.contains(r.stderr, "(probed)"), r.stderr)
	}

	// Broken JSON inputs must NEVER be misdetected as YAML/TOML — must fail as JSON with exit 5.
	for bad in ([]string{"{broken", "[1, 2", "{\"a\": 1,}"}) {
		{
			r := invoke_pipe_stdin(t, {"-c", "."}, transmute([]u8)bad)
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
		rp := invoke_pipe_stdin(t, {"-c", "."}, transmute([]u8)nd_arr.src)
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
		rc := invoke_pipe_stdin(t, {"-c", ".a"}, transmute([]u8)string("---\na: 1\n"), first_chunk_size = 1, chunk_delay = 15 * time.Millisecond)
		defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		testing.expect_value(t, rc.stdout, "1\n")
	}

	// Probed stdin pipe `halt` (exit 0) and `halt_error(3)` (exit 3) on YAML input.
	{
		rh0 := invoke_pipe_stdin(t, {"-c", "halt"}, transmute([]u8)string("a: 1\n"))
		defer run_out_destroy(&rh0)
		testing.expect_value(t, rh0.code, 0)
		testing.expect_value(t, rh0.stdout, "")

		rh3 := invoke_pipe_stdin(t, {"-c", `"boom" | halt_error(3)`}, transmute([]u8)string("a: 1\n"))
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
		rxml := invoke_pipe_stdin(t, {"-c", ".root.v | length"}, buf[:])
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
		r := invoke_pipe_stdin(t, {"--stream-errors", "--skip-bad", "--from", "ndjson", "-c", "."}, transmute([]u8)mixed)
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
		r_nd := invoke_pipe_stdin(t, {"--from", "json-seq", "--stream-errors", "-c", "."}, transmute([]u8)seq_mixed)
		defer run_out_destroy(&r_nd)
		testing.expect_value(t, r_nd.code, 5)
		testing.expect(t, !strings.contains(r_nd.stdout, "\x1e"), r_nd.stdout)
		testing.expect(t, strings.contains(r_nd.stdout, "\"record\":2") && strings.contains(r_nd.stdout, "\"problem\":{"), r_nd.stdout)

		r_seq := invoke_pipe_stdin(t, {"--from", "json-seq", "--stream-errors", "--to", "json-seq", "-c", "."}, transmute([]u8)seq_mixed)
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
