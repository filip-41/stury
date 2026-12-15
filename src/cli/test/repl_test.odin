package cli_tests

import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
repl_rejects_non_tty_and_invalid_flag_combinations :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	jpath := write_tmp_file(t, dir, "data.json", transmute([]u8)string(`{"a":1}`)); defer delete(jpath)

	// 1. `--help` lists `--repl`.
	{
		rh := invoke({"--help"}); defer run_out_destroy(&rh)
		testing.expect_value(t, rh.code, 0)
		testing.expect(t, strings.contains(rh.stdout, "--repl"), rh.stdout)
	}

	// 2. Non-TTY invocation (piped data and file input) fails cleanly with exit 2.
	{
		r1 := invoke_str({"--repl"}, `{"a":1}`); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 2)
		testing.expect_value(t, r1.stdout, "")
		testing.expect(t, strings.contains(r1.stderr, "--repl requires an interactive terminal"), r1.stderr)

		r2 := invoke({"--repl", jpath}); defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 2)
		testing.expect_value(t, r2.stdout, "")
		testing.expect(t, strings.contains(r2.stderr, "--repl requires an interactive terminal"), r2.stderr)
	}

	// 3. Incompatible flag combinations fail with exit 2.
	bad_cases := [?][]string{
		{"--repl", "--follow", jpath},
		{"--repl", "--stream", jpath},
		{"--repl", "--stream-errors", jpath},
		{"--repl", "--each", jpath},
		{"--repl", "-f", jpath},
		{"--repl", "--sample", "5", jpath},
		{"--repl", "--xpath", jpath},
		{"--repl", "--css", jpath},
		{"--repl", "--explain", jpath},
		{"--repl", "--where", jpath},
		{"--repl", "--path-out", "jq", jpath},
		{"check", "--repl", jpath},
		{"fmt", "--repl", jpath},
		{"edit", "--repl", ".a=1", jpath},
	}
	for args in bad_cases {
		r := invoke(args); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 2, "args=%v: expected exit 2, got %d (stderr=%q)", args, r.code, r.stderr)
		testing.expectf(t, r.stderr != "", "args=%v: expected stderr message", args)
	}
}

@(test)
repl_interactive_session_cache_recovery_and_pipeline_stdout :: proc(t: ^testing.T) {
	testkit.deadline(t)

	sample_data := `{"items":[{"name":"alpha","active":true},{"name":"beta","active":false},{"name":"gamma","active":true}]}`

	// Drive a full interactive session:
	// - empty line (no-op)
	// - :help & :filter (before any filter)
	// - valid filter `.items | length` -> previewed on stderr
	// - syntax error `[.broken` -> compile error on stderr, recovers cleanly
	// - runtime error `"x" + 1` -> runtime error on stderr, recovers cleanly
	// - repeat `.items | length` -> compile cache HIT!
	// - :cache -> verifies hits >= 1
	// - :filter -> verifies last successful filter is `.items | length`
	// - final filter `.items[] | select(.active) | .name`
	// - :quit -> emits ONLY final filter's results to stdout!
	cmds := strings.concatenate({
		"\n",
		"   \n",
		":help\n",
		":filter\n",
		":unknowncmd\n",
		".items | length\n",
		"[.broken\n",
		"\"x\" + 1\n",
		".items | length\n",
		":cache\n",
		":filter\n",
		".items[] | select(.active) | .name\n",
		":quit\n",
	})
	defer delete(cmds)

	r := invoke_str({"--repl", "-c"}, sample_data, repl_input = cmds)
	defer run_out_destroy(&r)

	testing.expect_value(t, r.code, 0)
	// Stdout contains ONLY the final successful filter's evaluated values (pipeline-safe!).
	testing.expect_value(t, r.stdout, "\"alpha\"\n\"gamma\"\n")
	// Stderr contains prompts, help, error recovery messages, cache hit stats, and previews.
	testing.expect(t, strings.contains(r.stderr, "stury> "), r.stderr)
	testing.expect(t, strings.contains(r.stderr, "REPL commands:"), r.stderr)
	testing.expect(t, strings.contains(r.stderr, "(none)"), r.stderr)
	testing.expect(t, strings.contains(r.stderr, "unknown command"), r.stderr)
	testing.expect(t, strings.contains(r.stderr, "compile error"), r.stderr)
	testing.expect(t, strings.contains(r.stderr, "stury: error:"), r.stderr)
	testing.expect(t, strings.contains(r.stderr, "cache: hits=1 misses=3 entries=2"), r.stderr)
	testing.expect(t, strings.contains(r.stderr, ".items | length\n"), r.stderr)
}

@(test)
repl_eof_file_modes_languages_and_memory_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. EOF (Ctrl-D without :quit) with file input and `-r` raw output emits final result cleanly.
	{
		jpath := write_tmp_file(t, dir, "users.json", transmute([]u8)string(`{"user":"ada","role":"eng"}`)); defer delete(jpath)
		r := invoke({"--repl", "-r", jpath}, repl_input = ".role\n.user\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "ada\n")
		testing.expect(t, strings.contains(r.stderr, "eng\n"), r.stderr)
	}

	// 2. Empty session (`:q` immediately) emits nothing to stdout and exits 0.
	{
		r := invoke_str({"--repl", "-c"}, `{"a":1}`, repl_input = ":q\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "")
	}

	// 3. `-n` null input + `--arg` variable binding works in `--repl`.
	{
		r := invoke({"--repl", "-n", "-c", "--arg", "who", "stury"}, repl_input = "$who\n{greeting: $who}\n:q\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"greeting\":\"stury\"}\n")
	}

	// 4. `--slurp` NDJSON input and `--to yaml` output.
	{
		nd := "{\"n\":1}\n{\"n\":2}\n{\"n\":3}\n"
		r := invoke_str({"--repl", "-s", "--to", "yaml"}, nd, repl_input = "map(.n) | {total: add}\n:q\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "total: 6\n")
	}

	// 5. `--jsonpath` and `--sql` modes work in `--repl` using `serve`'s compile cache.
	{
		data := `[{"id":1,"v":10},{"id":2,"v":25}]`
		rjp := invoke_str({"--repl", "-c", "--jsonpath"}, data, repl_input = "$[?@.v > 15].id\n$[?@.v > 15].id\n:cache\n:q\n")
		defer run_out_destroy(&rjp)
		testing.expect_value(t, rjp.code, 0)
		testing.expect_value(t, rjp.stdout, "2\n")
		testing.expect(t, strings.contains(rjp.stderr, "cache: hits=1 misses=1 entries=1"), rjp.stderr)

		rsql := invoke_str({"--repl", "-c", "--sql"}, data, repl_input = "SELECT id FROM _ WHERE v > 15\n:q\n")
		defer run_out_destroy(&rsql)
		testing.expect_value(t, rsql.code, 0)
		testing.expect_value(t, rsql.stdout, "{\"id\":2}\n")
	}

	// 6. `--max-memory` is enforced on input loading (exit 5).
	{
		pad := strings.repeat("a", 8192); defer delete(pad)
		big_payload := strings.concatenate({"{\"s\":\"", pad, "\"}"}); defer delete(big_payload)
		big_f2 := write_tmp_file(t, dir, "big2.json", transmute([]u8)big_payload); defer delete(big_f2)

		rm := invoke({"--repl", "--max-memory", "2048", big_f2}, repl_input = ".\n:q\n")
		defer run_out_destroy(&rm)
		testing.expect_value(t, rm.code, 5)
		testing.expect(t, strings.contains(rm.stderr, "memory limit"), rm.stderr)
	}
}

@(test)
repl_slurpfile_ndjson_and_output_memory_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `--slurpfile x data.ndjson` slurps multi-doc NDJSON into an array and keeps doc.src alive across
	//    multiple REPL evaluations (regression for UAF under ASan and single-doc slurpfile bug).
	{
		nd_path := write_tmp_file(t, dir, "data.ndjson", transmute([]u8)string("{\"k\":\"alpha\",\"n\":10}\n{\"k\":\"beta\",\"n\":20}\n{\"k\":\"gamma\",\"n\":30}\n"))
		defer delete(nd_path)
		cmds := "$x | length\n$x | map(.k) | join(\"-\")\n{names: ($x | map(.k)), sum: ($x | map(.n) | add), base: .base}\n:q\n"
		r := invoke_str({"--repl", "-c", "--slurpfile", "x", nd_path}, `{"base":5}`, repl_input = cmds)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"names\":[\"alpha\",\"beta\",\"gamma\"],\"sum\":60,\"base\":5}\n")
		testing.expect(t, strings.contains(r.stderr, "3\n"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "\"alpha-beta-gamma\"\n"), r.stderr)
	}

	// 2. `--max-memory` enforces total budget across loaded input + evaluation + rendered preview/stdout:
	//    a small filter succeeds, an oversized output filter fails cleanly with memory limit error, and
	//    the previous successful stdout result is preserved on `:q`.
	{
		pad := strings.repeat("x", 32768); defer delete(pad)
		payload := strings.concatenate({"{\"s\":\"", pad, "\",\"ok\":42}"}); defer delete(payload)
		// 256 KiB budget: fits 32 KiB input + small `.ok` output, but rejects repeating `.s` 8x (256 KiB+).
		cmds := ".ok\n[range(8) | .s] | join(\"\")\n:q\n"
		r := invoke_str({"--repl", "-c", "--max-memory", "262144"}, payload, repl_input = cmds)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "42\n")
		testing.expect(t, strings.contains(r.stderr, "memory limit"), r.stderr)
	}

	// 3. `load_guard.used` is accounted against `eval_guard` so cached input + evaluation cannot
	//    bypass `--max-memory` by 2x: 160 KiB input under a 256 KiB budget leaves ~96 KiB for eval,
	//    so echoing `.s` (160 KiB) must fail even though 160 KiB < 256 KiB alone.
	{
		pad := strings.repeat("y", 163840); defer delete(pad)
		payload := strings.concatenate({"{\"s\":\"", pad, "\"}"}); defer delete(payload)
		r := invoke_str({"--repl", "-c", "--max-memory", "262144"}, payload, repl_input = ".s\n:q\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "")
		testing.expect(t, strings.contains(r.stderr, "memory limit"), r.stderr)
	}
}

@(test)
repl_query_output_amplification_cap :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Deeply nested document (3400 deep): pretty-printing with a wide indent blows
	// past the 64 MiB / 100x amplification cap from a ~7 KiB cached input.
	nest := make_deep_json(3400, "[", "]", ""); defer delete(nest)
	data := strings.concatenate({`{"a":1,"n":`, nest, "}"}); defer delete(data)

	// A normal filter succeeds, an amplifying filter fails with the budget
	// diagnostic (no partial preview/stdout committed), and `:q` still emits
	// the last successful filter's output.
	r := invoke_str({"--repl", "--indent", "7"}, data, repl_input = ".a\n.\n:q\n")
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, r.stdout, "1\n")
	testing.expect(t, strings.contains(r.stderr, "budget exceeded"), r.stderr)
	testing.expect(t, strings.contains(r.stderr, "amplification limit"), r.stderr)
	testing.expectf(t, len(r.stderr) < 65536, "failed preview leaked to stderr: %d bytes", len(r.stderr))

	// `--max-memory` interaction: with a small memory budget the 64 MiB floor
	// drops to the remaining budget; the amplifying filter fails with a
	// budget/memory diagnostic naming `--max-memory` and commits no stdout.
	// (In the buffered REPL the budgeted allocator may trip before the cap
	// flush, so either budget diagnostic is accepted here.)
	small_nest := make_deep_json(200, "[", "]", ""); defer delete(small_nest)
	rm := invoke_str({"--repl", "--max-memory", "131072", "--indent", "7"}, small_nest, repl_input = ".\n:q\n")
	defer run_out_destroy(&rm)
	testing.expect_value(t, rm.code, 0)
	testing.expect_value(t, rm.stdout, "")
	testing.expect(t, strings.contains(rm.stderr, "--max-memory"), rm.stderr)
	testing.expect(t, strings.contains(rm.stderr, "memory limit") || strings.contains(rm.stderr, "budget exceeded"), rm.stderr)
}

@(test)
repl_explain_and_analyze_meta_commands_and_stages :: proc(t: ^testing.T) {
	testkit.deadline(t)

	data := `{"items":[{"name":"alpha","active":true},{"name":"beta","active":false}],"k":42}`

	// 1. `:help` lists `:explain` & `:analyze`; before any filter both print `(none)`;
	//    `:explain <expr>` and `:analyze <expr>` inspect without overwriting `last_filter`/`last_stdout`;
	//    `:explain` & `:analyze` (no args) inspect the last successful filter and include stage timings.
	{
		cmds := strings.concatenate({
			":help\n",
			":explain\n",
			":analyze\n",
			".k\n",
			":explain .items[] | .name\n",
			":analyze .items[] | .name\n",
			":filter\n",
			":explain\n",
			":analyze\n",
			":quit\n",
		})
		defer delete(cmds)

		r := invoke_str({"--repl", "-c"}, data, repl_input = cmds)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		// `:explain <expr>` / `:analyze <expr>` did NOT overwrite `last_filter` (`.k`).
		testing.expect_value(t, r.stdout, "42\n")
		testing.expect(t, strings.contains(r.stderr, ":explain [filter]"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, ":analyze [filter]"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "(none)\n"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "format: JSON (json), framing:"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "source main:"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "route: records_serial"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "route: projection_direct"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "why:"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "analyze (<stdin>):"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "elapsed_ms="), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "read_ms="), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "plan_ms="), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "parse_ms="), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "eval_ms="), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "write_ms="), r.stderr)
	}

	// 2. `:explain` matches the actual executed route under default JSON output (including `:mode sql` -> `:mode jsonpath` parity).
	{
		arr_data := `[{"id":1,"v":10},{"id":2,"v":30}]`
		cmds := strings.concatenate({
			":mode sql\n",
			"SELECT id FROM _ WHERE v > 15\n",
			":explain\n",
			":analyze\n",
			":mode jsonpath\n",
			"$[?@.v > 15].id\n",
			":explain\n",
			":analyze\n",
			":quit\n",
		})
		defer delete(cmds)

		r := invoke_str({"--repl", "-c"}, arr_data, repl_input = cmds)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "2\n")
		testing.expect(t, strings.contains(r.stderr, "mode: sql\n"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "mode: jsonpath\n"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "route: projection_direct"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "route:"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "parse_ms="), r.stderr)
	}

	// 3. `:explain .a` on default JSON REPL input reports the exact executed route (`records_serial`, not `projection_direct` under guarded JSON output).
	{
		r := invoke_str({"--repl", "-c"}, `{"a":1,"b":2}`, repl_input = ":explain .a\n:analyze .a\n:quit\n")
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "route: records_serial"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "route: projection_direct"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "read_ms="), r.stderr)
	}
}
