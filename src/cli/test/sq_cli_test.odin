package cli_tests

import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "stury:cli"
import "stury:engine"
import "stury:testkit"

@(test)
cli_sq_basic_flags_files_explain_args_with :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// `--sq` expression eval.
	{
		r := invoke({"--sq", `input.a + 1`}, transmute([]u8)string(`{"a":41}`))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, strings.trim_space(r.stdout), "42")
	}
	// `--explain` prints plan/route.
	{
		r := invoke({"-c", "--explain", "--sq", `input.a + 1`}, transmute([]u8)string(`{"a":41}`))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "route:"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "source main:"), r.stderr)
	}
	// `-f path.sq` auto-selects sq.
	{
		prog := write_tmp_str(t, dir, "prog.sq", `input.a + 1`); defer delete(prog)
		r := invoke({"-f", prog}, transmute([]u8)string(`{"a":41}`))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, strings.trim_space(r.stdout), "42")
	}
	// `--arg` / `--argjson` populate `args`.
	{
		r := invoke({"--sq", "--arg", "suffix", "!", `input.name + args.suffix`}, transmute([]u8)string(`{"name":"ada"}`))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, strings.trim_space(r.stdout), `"ada!"`)
	}
	{
		r := invoke({"--sq", "--argjson", "n", "2", `input.n + args.n`}, transmute([]u8)string(`{"n":40}`))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, strings.trim_space(r.stdout), "42")
	}
	// `--with` auxiliary sources.
	{
		users := write_tmp_file(t, dir, "users.yaml", transmute([]u8)string(
			"- id: 1\n  name: ada\n- id: 2\n  name: bob\n",
		)); defer delete(users)
		with_arg := strings.concatenate({"users=", users}); defer delete(with_arg)
		r := invoke({"--sq", "--with", with_arg, `sources.users[*].name`}, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"ada\"\n\"bob\"\n")
	}
	// `--to` output formatting.
	{
		expect_cli(t, {"--sq", "--to", "yaml", `input`}, stdin_text = `{"a":41}`, want_stdout = "a: 41\n")
	}
}

@(test)
cli_sq_streaming_and_slurp :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Streaming NDJSON records.
	{
		expect_cli(t, {"--sq", "--from", "ndjson", `input.a + 1`}, stdin_text = "{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n", want_stdout = "2\n3\n4\n")
	}
	// Streaming CSV rows with --infer.
	{
		csv_file := write_tmp_file(t, dir, "rows.csv", transmute([]u8)string("name,score\nada,99\nbob,70\n")); defer delete(csv_file)
		r := invoke({"--sq", "--from", "csv", "--infer", `input.name`, csv_file})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"ada\"\n\"bob\"\n")
	}
	// `-s` slurp provides `inputs`.
	{
		r := invoke({"--sq", "-s", `count(inputs)`}, transmute([]u8)string("{\"a\":1}\n{\"a\":2}\n"))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, strings.trim_space(r.stdout), "2")
	}
}

@(test)
cli_sq_update_lossless_stdout_and_in_place :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	yaml_src := "# header comment\ntitle: old\nitems:\n  - id: 1\n    amt: 10 # keep\n  - id: 2\n    amt: 20\n"
	expected := "# header comment\ntitle: new\nitems:\n  - id: 1\n    amt: 10 # keep\n  - id: 2\n    amt: 20\n"

	// `stury --sq 'update { ... }' file.yaml` emits patched bytes preserving comments.
	{
		f := write_tmp_str(t, dir, "a.yaml", yaml_src); defer delete(f)
		r := invoke({"--sq", `update { set input.title = "new" }`, f})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, expected)
	}
	// `stury edit --sq 'update { ... }' -i file.yaml` commits atomically in place.
	{
		f := write_tmp_str(t, dir, "b.yaml", yaml_src); defer delete(f)
		r := invoke({"edit", "--sq", `update { set input.title = "new" }`, "-i", f})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		raw, rerr := os.read_entire_file(f, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(raw)
		testing.expect_value(t, string(raw), expected)
	}
	// `stury --sq 'update { ... }' -i file.yaml` also works.
	{
		f := write_tmp_str(t, dir, "c.yaml", yaml_src); defer delete(f)
		r := invoke({"--sq", `update { set input.title = "new" }`, "-i", f})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		raw, rerr := os.read_entire_file(f, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(raw)
		testing.expect_value(t, string(raw), expected)
	}
	// JSON/JSONC/XML lossless edits preserve comments and untouched bytes.
	{
		f := write_tmp_str(t, dir, "a.jsonc", "// head\n{\"a\": 1 /* keep */, \"b\": 2}\n"); defer delete(f)
		r := invoke({"--sq", `update { set input.a = 9 }`, f})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "// head\n{\"a\": 9 /* keep */, \"b\": 2}\n")
	}
	{
		f := write_tmp_str(t, dir, "a.xml", `<root><!-- keep --><item id="1">old</item><other>stay</other></root>`); defer delete(f)
		r := invoke({"--sq", `update { set input.root.item = "new" }`, f})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, `<root><!-- keep --><item id="1">new</item><other>stay</other></root>`)
	}
}

@(test)
cli_sq_check_exit_codes_and_locations :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	bad := write_tmp_str(t, dir, "bad.json", "{\n  \"name\": \"\",\n  \"services\": [\n    {\"name\": \"api\", \"replicas\": 0}\n  ]\n}\n"); defer delete(bad)

	// Any `.Error` finding exits non-zero and prints file:line:col provenance.
	{
		r := invoke({"check", "--sq", `check { assert on input.name: input.name != "" else "name empty"; for s in input.services { assert s.replicas >= 1 else "bad replicas" } }`, bad})
		defer run_out_destroy(&r)
		testing.expect(t, r.code != 0, "expected non-zero exit for failing sq check")
		testing.expect(t, strings.contains(r.stderr, ": error: name empty"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, ": error: bad replicas"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, ":" + "2:"), r.stderr) // line 2 provenance
		testing.expect(t, strings.contains(r.stderr, bad), r.stderr)
	}
	// `stury --sq 'check { ... }' file` also works.
	{
		r := invoke({"--sq", `check { assert input.name != "" else "name empty" }`, bad})
		defer run_out_destroy(&r)
		testing.expect(t, r.code != 0)
	}
	// Warning-only findings exit 0.
	{
		r := invoke({"check", "--sq", `check { warn input.name != "" else "just a warning" }`, bad})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, ": warning: just a warning"), r.stderr)
	}
	// Passing check exits 0 with no findings.
	{
		r := invoke({"check", "--sq", `check { assert 1 + 1 == 2 }`, bad})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stderr, "")
	}
}

@(test)
cli_sq_raw_search_and_tilde_sq_embeds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Raw-source search over non-JSON text without building a DOM; respects Render_Config (`-c`, `-r`, `-e`).
	{
		f := write_tmp_str(t, dir, "notes.md", "# Intro\nTODO: bob\n"); defer delete(f)
		expect_cli(t, {"--sq", "-c", `search(raw(input), ~r/TODO:\s+(?<who>\w+)/)`, f}, stdout_contains = `"who":"bob"`)
	}
	{
		f := write_tmp_str(t, dir, "notes2.md", "# Intro\nTODO: bob\n"); defer delete(f)
		r := invoke({"--sq", "-r", `for m in search(raw(input), ~r/TODO:\s+(?<who>\w+)/) { yield m.captures.who }`, f})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "bob\n")
	}
	{
		f := write_tmp_str(t, dir, "empty.md", "nothing here\n"); defer delete(f)
		r := invoke({"--sq", "-e", `search(raw(input), ~r/TODO/)`, f})
		defer run_out_destroy(&r)
		testing.expect(t, r.code != 0, "expected -e non-zero exit when raw search emits nothing")
	}
	// `~sq(...)` and `~sq{...}` inside jq filters.
	{
		r := invoke({`~sq("input.a + 1")`}, transmute([]u8)string(`{"a":2}`))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, strings.trim_space(r.stdout), "3")
	}
	{
		r := invoke({`~sq{ input.a * 2 }`}, transmute([]u8)string(`{"a":2}`))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, strings.trim_space(r.stdout), "4")
	}
	// `~sq(...)` and `~sq{...}` inside SQL.
	{
		expect_cli(t, {"--sql", `SELECT ~sq('input.a + 1') AS x FROM _`}, stdin_text = `{"a":2}`, stdout_contains = `"x": 3`)
	}
	{
		r := invoke({"--sql", `SELECT ~sq{ input.a * 2 } AS x FROM _`}, transmute([]u8)string(`{"a":2}`))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, `"x": 4`), r.stdout)
	}
}

@(test)
cli_sq_missing_inputs_and_report_json :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	missing := strings.concatenate({dir, "/missing-sq-input.json"}); defer delete(missing)

	// Missing input files must exit non-zero across update, check, and raw paths.
	{
		r := invoke({"--sq", `update { set input.a = 1 }`, missing})
		defer run_out_destroy(&r)
		testing.expect(t, r.code != 0, "expected non-zero exit for missing update input")
	}
	{
		r := invoke({"--sq", `check { assert true }`, missing})
		defer run_out_destroy(&r)
		testing.expect(t, r.code != 0, "expected non-zero exit for missing check input")
	}
	{
		r := invoke({"--sq", `search(raw(input), ~r/TODO/)`, missing})
		defer run_out_destroy(&r)
		testing.expect(t, r.code != 0, "expected non-zero exit for missing raw input")
	}

	// `stury check --sq --report json` emits the unified CI JSON report on stdout.
	bad := write_tmp_str(t, dir, "bad.json", "{\n  \"name\": \"\"\n}\n"); defer delete(bad)
	{
		r := invoke({"check", "--sq", "--report", "json", `check { assert on input.name: input.name != "" else "name empty" }`, bad})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, engine.validate(transmute([]u8)strings.trim_space(r.stdout), engine.spec_of_id(.Json), {}) == nil, r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"version": 1`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"diagnostics"`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"severity": "error"`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"name empty"`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"file"`), r.stdout)
	}
	{
		r := invoke({"check", "--sq", "--report", "json", `check { assert 1 + 1 == 2 }`, bad})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, engine.validate(transmute([]u8)strings.trim_space(r.stdout), engine.spec_of_id(.Json), {}) == nil, r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"total": 0`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"diagnostics": []`), r.stdout)
	}
}

@(private = "file")
sq_failing_writer :: proc(data: rawptr, mode: io.Stream_Mode, buf: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
	_ = data
	_ = buf
	#partial switch mode {
	case .Query:
		return io.query_utility({.Write, .Flush})
	case .Write:
		return 0, .Unknown
	case .Flush:
		return 0, .None
	}
	return 0, .Empty
}

@(test)
cli_sq_round2_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Row comprehension indexing works on nested arrays; member access on scalar rows errors.
	expect_cli(t, {"--sq", `for r in input { yield r[0] }`}, stdin_text = `[[10,20],[30,40]]`, want_stdout = "10\n30\n")
	{
		r := invoke_str({"--sq", `for r in input { yield { k: r.a } }`}, `{"a":1}`)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
	}

	// `count(inputs)` without slurp is 0; with `-s` it counts the slurped input documents.
	expect_cli(t, {"--sq", `count(inputs)`}, stdin_text = `[1,2,3]`, want_stdout = "0\n")
	expect_cli(t, {"--sq", "-s", `count(inputs)`}, stdin_text = "{\"a\":1}\n{\"a\":2}\n", want_stdout = "2\n")

	// Aliased `for` with `first`/`count` through the Fold routes.
	expect_cli(
		t,
		{"--sq", "-c", `let xs = for o in input { where o.x > 5; yield o }; first(xs)`},
		stdin_text = `[{"x":1},{"x":7},{"x":9}]`,
		want_stdout = "{\"x\":7}\n",
	)
	expect_cli(
		t,
		{"--sq", `let xs = for o in input { where o.x > 5; yield o }; count(xs)`},
		stdin_text = `[{"x":1},{"x":7},{"x":9}]`,
		want_stdout = "2\n",
	)

	// Chained projections and optional suffix steps.
	expect_cli(
		t,
		{"--sq", `input.groups[*].items[*].id`},
		stdin_text = `{"groups":[{"items":[{"id":1},{"id":2}]},{"items":[{"id":3}]}]}`,
		want_stdout = "1\n2\n3\n",
	)
	expect_cli(
		t,
		{"--sq", `input.items[*]?.email`},
		stdin_text = `{"items":[{"email":"a@x"},42,{"email":"b@x"}]}`,
		want_stdout = "\"a@x\"\n\"b@x\"\n",
	)

	// `--dups first` falls back cleanly from First_If and Sum folds, reading the first duplicate.
	expect_cli(
		t,
		{"--sq", "-c", "--dups", "first", `first(for o in input { where o.v == 1; yield o })`},
		stdin_text = `[{"v":1,"v":2}]`,
		want_stdout = "{\"v\":1}\n",
	)
	expect_cli(
		t,
		{"--sq", "--dups", "first", `sum(input[*].v)`},
		stdin_text = `[{"v":1,"v":2}]`,
		want_stdout = "1\n",
	)

	// Failed `--report json` stdout write returns EXIT_USAGE (2).
	{
		bad := write_tmp_str(t, dir, "bad.json", "{\n  \"name\": \"\"\n}\n")
		defer delete(bad)
		eb := strings.builder_make(); defer strings.builder_destroy(&eb)
		code := cli.run_cli(
			{"check", "--sq", "--report", "json", `check { assert input.name != "" else "empty" }`, bad},
			nil,
			io.Writer{procedure = sq_failing_writer},
			strings.to_writer(&eb),
			false, false, context.allocator,
		)
		testing.expect_value(t, code, 2)
	}

	// Failed atomic update write returns EXIT_USAGE (2).
	when ODIN_OS != .Windows {
		if os.get_euid() != 0 {
			sub := make_tmp_dir(t)
			defer drop_tmp_dir(sub)
			f := write_tmp_str(t, sub, "a.json", `{"a":1}`)
			defer delete(f)
			testing.expect_value(t, os.chmod(sub, {}), os.ERROR_NONE)
			r := invoke({"--sq", `update { set input.a = 2 }`, "-i", f})
			_ = os.chmod(sub, {.Read_User, .Write_User, .Execute_User})
			defer run_out_destroy(&r)
			testing.expect_value(t, r.code, 2)
		}
	}
}

@(test)
cli_sq_repl_mode :: proc(t: ^testing.T) {
	testkit.deadline(t)
	r := invoke_str({"--repl", "-c", "--sq"}, `{"a":2}`, repl_input = "input.a + 1\n:explain\n:q\n")
	defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, r.stdout, "3\n")
	testing.expect(t, strings.contains(r.stderr, "route:"), r.stderr)

	// REPL rejects `update`/`check` cleanly.
	r2 := invoke_str({"--repl", "-c", "--sq"}, `{"a":2}`, repl_input = "update { set input.a = 3 }\ncheck { assert true }\ninput.a\n:q\n")
	defer run_out_destroy(&r2)
	testing.expect_value(t, r2.code, 0)
	testing.expect(t, strings.contains(r2.stderr, "not supported in --repl"), r2.stderr)
	testing.expect_value(t, r2.stdout, "2\n")
}

@(test)
cli_sq_in_place_preflight_and_guardrails :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// `--in-place` refuses symlinks in both `edit --sq` and `--sq 'update { ... }'` without modifying target.
	target := write_tmp_str(t, dir, "target.json", `{"a":1}`); defer delete(target)
	link := strings.concatenate({dir, "/link.json"}); defer delete(link)
	if os.symlink(target, link) == os.ERROR_NONE {
		for args in ([][]string{
			{"edit", "--sq", `update { set input.a = 9 }`, "-i", link},
			{"--sq", `update { set input.a = 9 }`, "-i", link},
		}) {
			r := invoke(args)
			defer run_out_destroy(&r)
			testing.expect_value(t, r.code, 2)
			testing.expect(t, strings.contains(r.stderr, "symlink"), r.stderr)
		}
		raw, rerr := os.read_entire_file(target, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(raw)
		testing.expect_value(t, string(raw), `{"a":1}`)
	}

	// `--in-place` refuses stdin `-`.
	{
		r := invoke({"edit", "--sq", `update { set input.a = 9 }`, "-i", "-"}, transmute([]u8)string(`{"a":1}`))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
	}

	// `--with aux=-` with stdin main input refuses double-read of stdin.
	{
		r := invoke({"--sq", "--with", "aux=-", `update { set input.a = sources.aux.a }`}, transmute([]u8)string(`{"a":1}`))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "stdin"), r.stderr)
	}

	// `check --sq` supports unified CI reports (`--report sarif|github|gitlab|junit`).
	{
		f := write_tmp_str(t, dir, "ok.json", `{"a":1}`); defer delete(f)
		r := invoke({"check", "--sq", "--report", "sarif", `check { assert true }`, f})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, engine.validate(transmute([]u8)strings.trim_space(r.stdout), engine.spec_of_id(.Json), {}) == nil, r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"results": []`), r.stdout)
	}

	// P1-8: `-i` on non-update `stury --sq -i 'input.a' f.json` returns EXIT_USAGE (2).
	{
		f := write_tmp_str(t, dir, "nonupd.json", `{"a":1}`); defer delete(f)
		expect_cli(t, {"--sq", "-i", `input.a`, f}, want_code = 2, stderr_contains = "update")
	}

	// P1-8: compressed `--in-place` refuses without `--compress auto` and re-compresses with `--compress auto`.
	{
		orig_json := transmute([]u8)string("{\n  \"a\": 1,\n  \"b\": 2\n}\n")
		gz_bytes, cerr := engine.compress_bytes(.Gzip, orig_json, {}, context.allocator)
		testing.expect_value(t, cerr, engine.Compress_Error.None)
		defer delete(gz_bytes)
		gz_path := write_tmp_file(t, dir, "cfg.json.gz", gz_bytes); defer delete(gz_path)

		// Without --compress auto: refused, file untouched.
		r_ref := invoke({"edit", "--sq", "-i", `update { set input.a = 9 }`, gz_path})
		defer run_out_destroy(&r_ref)
		testing.expect_value(t, r_ref.code, 2)
		testing.expect(t, strings.contains(r_ref.stderr, "--compress auto"), r_ref.stderr)

		// With --compress auto: re-compressed gzip on disk with updated value.
		r_ok := invoke({"edit", "--sq", "-i", "--compress", "auto", `update { set input.a = 9 }`, gz_path})
		defer run_out_destroy(&r_ok)
		testing.expect_value(t, r_ok.code, 0)
		on_disk, rerr := os.read_entire_file(gz_path, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(on_disk)
		testing.expect(t, len(on_disk) >= 2 && on_disk[0] == 0x1f && on_disk[1] == 0x8b, "expected gzip magic bytes after --in-place --compress auto")
		plain, comp, owned, derr := engine.maybe_decompress(on_disk, nil, {}, context.allocator)
		testing.expect_value(t, derr, engine.Decompress_Error.None)
		testing.expect_value(t, comp, engine.Compression_Kind.Gzip)
		defer if owned { delete(plain) }
		testing.expect_value(t, string(plain), "{\n  \"a\": 9,\n  \"b\": 2\n}\n")
	}

	// P1-8: `stury edit --sq --check` and `stury edit --sq --diff`.
	{
		f := write_tmp_str(t, dir, "chk.json", "{\"a\": 1}\n"); defer delete(f)
		r_chg := invoke({"edit", "--sq", "--check", `update { set input.a = 2 }`, f})
		defer run_out_destroy(&r_chg)
		testing.expect_value(t, r_chg.code, 1)
		testing.expect(t, strings.contains(r_chg.stderr, "would change"), r_chg.stderr)

		r_same := invoke({"edit", "--sq", "--check", `update { set input.a = 1 }`, f})
		defer run_out_destroy(&r_same)
		testing.expect_value(t, r_same.code, 0)

		r_diff := invoke({"edit", "--sq", "--diff", `update { set input.a = 2 }`, f})
		defer run_out_destroy(&r_diff)
		testing.expect_value(t, r_diff.code, 0)
		testing.expect(t, len(r_diff.stdout) > 0, "expected diff output from edit --sq --diff")
		// Original file stays unmodified after --check and --diff.
		raw, rerr := os.read_entire_file(f, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(raw)
		testing.expect_value(t, string(raw), "{\"a\": 1}\n")
	}

	// P1-9: `--arg` passed to jq is forwarded into `~sq{ args.env }`.
	{
		r := invoke({"--arg", "env", "prod", `. | ~sq{ args.env }`}, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, strings.trim_space(r.stdout), `"prod"`)
	}

	// P0-4: `inputs[0]` on slurped NDJSON indexes each record element-wise (not 0-th record).
	{
		expect_cli(t, {"--sq", "-s", `inputs[0]`}, stdin_text = "[10, 20]\n[30, 40]\n", want_stdout = "10\n30\n")
		r_err := invoke_str({"--sq", "-s", `inputs[0]`}, "{\"a\":1}\n{\"a\":2}\n")
		defer run_out_destroy(&r_err)
		testing.expect_value(t, r_err.code, 5)
	}
}

@(test)
cli_sq_partial_scan_sources_check_explain_shadow_policy_and_paths :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Bug #1b: XML partial-scan taint reruns cleanly without printing partial `{}` or failing `with { ... }`.
	xml_in := `<catalog><book id="b1"><title>A</title></book><book id="b2"><title>B</title></book></catalog>`
	{
		r := invoke({"-c", "--from", "xml", "--sq", `input.catalog.book[1]`}, transmute([]u8)xml_in)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"title\":\"B\"}\n")
		testing.expect(t, !strings.contains(r.stderr, "partial scan"), r.stderr)
	}
	{
		r := invoke({"-c", "--from", "xml", "--sq", `input.catalog.book[0] with { &id: "b9" }`}, transmute([]u8)xml_in)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"title\":\"A\"}\n")
		testing.expect(t, !strings.contains(r.stderr, "cannot edit a partial document"), r.stderr)
	}
	{
		r := invoke({"-c", "--from", "xml", "--sq", `(input.catalog.book[0] with { &id: "b9" }).&id`}, transmute([]u8)xml_in)
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"b9\"\n")
	}

	// 2. Bug #3: `source name = "path"`, `source name = csv("path")`, `--with` override, and `--no-file-refs`.
	{
		owners_csv := write_tmp_str(t, dir, "owners.csv", "svc,team\napi,core\nweb,edge\n"); defer delete(owners_csv)
		owners_txt := write_tmp_str(t, dir, "data.txt", "svc,team\napi,platform\n"); defer delete(owners_txt)
		override_csv := write_tmp_str(t, dir, "override.csv", "svc,team\napi,override-team\n"); defer delete(override_csv)

		q_path := strings.concatenate({"source owners = '", owners_csv, "'; owners[0].team"}); defer delete(q_path)
		r1 := invoke({"--sq", q_path}, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)
		testing.expect_value(t, strings.trim_space(r1.stdout), `"core"`)

		q_hint := strings.concatenate({"source owners = csv('", owners_txt, "'); owners[0].team"}); defer delete(q_hint)
		r2 := invoke({"--sq", q_hint}, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 0)
		testing.expect_value(t, strings.trim_space(r2.stdout), `"platform"`)

		with_arg := strings.concatenate({"owners=", override_csv}); defer delete(with_arg)
		r3 := invoke({"--sq", "--with", with_arg, q_path}, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r3)
		testing.expect_value(t, r3.code, 0)
		testing.expect_value(t, strings.trim_space(r3.stdout), `"override-team"`)

		r4 := invoke({"--sq", "--no-file-refs", q_path}, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r4)
		testing.expect_value(t, r4.code, 2)
		testing.expect(t, strings.contains(r4.stderr, "--no-file-refs"), r4.stderr)
		testing.expect(t, strings.contains(r4.stderr, owners_csv), r4.stderr)

		// Also works inside `check { ... }` mode.
		q_chk := strings.concatenate({"source owners = '", owners_csv, `'; check { assert owners[0].team == "core" }`}); defer delete(q_chk)
		expect_cli(t, {"check", "--sq", q_chk}, stdin_text = `{}`)
	}

	// 3. Bug #4: `stury check --sq -f checks.sq data.json`, `-f -`, and `--max-errors N`.
	{
		data := write_tmp_str(t, dir, "data.json", `{"a":1,"b":2,"c":3,"d":4}`); defer delete(data)
		chk_file := write_tmp_str(t, dir, "checks.sq", `check { assert input.a == 0 else "finding_one"; assert input.b == 0 else "finding_two"; assert input.c == 0 else "finding_three"; assert input.d == 0 else "finding_four" }`); defer delete(chk_file)

		r_file := invoke({"check", "--sq", "-f", chk_file, data})
		defer run_out_destroy(&r_file)
		testing.expect_value(t, r_file.code, 1)
		testing.expect(t, strings.contains(r_file.stderr, "finding_one") && strings.contains(r_file.stderr, "finding_four"), r_file.stderr)

		// `-f -` reads check program from stdin while validating file argument.
		expect_cli(t, {"check", "--sq", "-f", "-", data}, stdin_text = `check { assert input.a == 0 else "from-stdin" }`, want_code = 1, stderr_contains = "from-stdin")

		// `--max-errors 2` caps findings in text mode and prints truncation message.
		r_cap_txt := invoke({"check", "--sq", "--max-errors", "2", "-f", chk_file, data})
		defer run_out_destroy(&r_cap_txt)
		testing.expect_value(t, r_cap_txt.code, 1)
		testing.expect(t, strings.contains(r_cap_txt.stderr, "finding_one") && strings.contains(r_cap_txt.stderr, "finding_two"), r_cap_txt.stderr)
		testing.expect(t, !strings.contains(r_cap_txt.stderr, "finding_three"), r_cap_txt.stderr)
		testing.expect(t, strings.contains(r_cap_txt.stderr, "more failures past --max-errors 2"), r_cap_txt.stderr)

		// `--max-errors 2` caps findings in `--report json` mode, sets `summary.truncated`, and keeps stderr clean.
		r_cap_json := invoke({"check", "--sq", "--report", "json", "--max-errors", "2", "-f", chk_file, data})
		defer run_out_destroy(&r_cap_json)
		testing.expect_value(t, r_cap_json.code, 1)
		testing.expect(t, engine.validate(transmute([]u8)strings.trim_space(r_cap_json.stdout), engine.spec_of_id(.Json), {}) == nil, r_cap_json.stdout)
		testing.expect(t, strings.contains(r_cap_json.stdout, `"finding_one"`) && strings.contains(r_cap_json.stdout, `"finding_two"`), r_cap_json.stdout)
		testing.expect(t, !strings.contains(r_cap_json.stdout, `"finding_three"`), r_cap_json.stdout)
		testing.expect(t, strings.contains(r_cap_json.stdout, `"truncated": true`), r_cap_json.stdout)
		testing.expect(t, strings.contains(r_cap_json.stdout, `"total": 4`), r_cap_json.stdout)
		testing.expect_value(t, r_cap_json.stderr, "")
	}

	// 4. Bug #6: `--explain --sq 'update { ... }'` and `--explain --sq 'check { ... }'`.
	{
		r_upd := invoke({"--explain", "--sq", `update { set input.a = 1 }`}, transmute([]u8)string(`{"a":0}`))
		defer run_out_destroy(&r_upd)
		testing.expect_value(t, r_upd.code, 0)
		testing.expect_value(t, r_upd.stdout, `{"a":1}`)
		testing.expect(t, strings.contains(r_upd.stderr, "mode: update"), r_upd.stderr)
		testing.expect(t, strings.contains(r_upd.stderr, "format:"), r_upd.stderr)
		testing.expect(t, strings.contains(r_upd.stderr, "route:"), r_upd.stderr)

		r_chk := invoke({"--explain", "--sq", `check { assert input.a == 0 }`}, transmute([]u8)string(`{"a":0}`))
		defer run_out_destroy(&r_chk)
		testing.expect_value(t, r_chk.code, 0)
		testing.expect(t, strings.contains(r_chk.stderr, "mode: check"), r_chk.stderr)
		testing.expect(t, strings.contains(r_chk.stderr, "format:"), r_chk.stderr)
		testing.expect(t, strings.contains(r_chk.stderr, "route:"), r_chk.stderr)
	}

	// 5. 4-level `--sq-shadowing-keywords` policy and `stury.toml` `[defaults].sq_shadowing_keywords`.
	{
		// Default (warn): builtin shadows warn, contextual keywords are silent.
		r_warn := invoke({"--sq", `let count = 1; count`}, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r_warn)
		testing.expect_value(t, r_warn.code, 0)
		testing.expect_value(t, strings.trim_space(r_warn.stdout), "1")
		testing.expect(t, strings.contains(r_warn.stderr, "stury: sq warning"), r_warn.stderr)
		testing.expect(t, strings.contains(r_warn.stderr, "count"), r_warn.stderr)

		r_ctx_warn := invoke({"--sq", `let order = 1; order`}, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r_ctx_warn)
		testing.expect_value(t, r_ctx_warn.code, 0)
		testing.expect_value(t, strings.trim_space(r_ctx_warn.stdout), "1")
		testing.expect_value(t, r_ctx_warn.stderr, "")

		// disabled: silent on builtin shadows, still errors if shadowed builtin is called.
		r_dis := invoke({"--sq", "--sq-shadowing-keywords", "disabled", `let count = 1; count`}, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r_dis)
		testing.expect_value(t, r_dis.code, 0)
		testing.expect_value(t, strings.trim_space(r_dis.stdout), "1")
		testing.expect_value(t, r_dis.stderr, "")

		expect_cli(t, {"--sq", "--sq-shadowing-keywords", "disabled", `let count = 1; count([1, 2])`}, stdin_text = `{}`, want_code = 3, stderr_contains = "is a variable, not a function")

		// enforce: compile error on builtin shadow, silent on contextual keyword.
		r_enf := invoke({"--sq", "--sq-shadowing-keywords", "enforce", `let count = 1; count`}, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r_enf)
		testing.expect_value(t, r_enf.code, 3)
		testing.expect(t, strings.contains(r_enf.stderr, "stury: sq error"), r_enf.stderr)
		testing.expect(t, strings.contains(r_enf.stderr, "count"), r_enf.stderr)

		r_enf_ctx := invoke({"--sq", "--sq-shadowing-keywords", "enforce", `let order = 1; order`}, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r_enf_ctx)
		testing.expect_value(t, r_enf_ctx.code, 0)
		testing.expect_value(t, strings.trim_space(r_enf_ctx.stdout), "1")
		testing.expect_value(t, r_enf_ctx.stderr, "")

		// strict-enforce: compile error on BOTH builtins and contextual keywords.
		expect_cli(t, {"--sq", "--sq-shadowing-keywords", "strict-enforce", `let order = 1; order`}, stdin_text = `{}`, want_code = 3, stderr_contains = "shadows keyword 'order'")

		// Invalid value rejected cleanly with exit 2 listing valid modes.
		expect_cli(t, {"--sq", "--sq-shadowing-keywords", "bogus", `input`}, stdin_text = `{}`, want_code = 2, stderr_contains = "strict-enforce")

		// Allowed without `--sq` on query runs (so embedded `~sq{}` can use it), rejected on non-query commands like `fmt`.
		expect_cli(t, {"fmt", "--sq-shadowing-keywords", "enforce"}, stdin_text = `{}`, want_code = 2)

		// Forwarded to check --sq and edit --sq, and configurable via stury.toml.
		expect_cli(t, {"check", "--sq", "--sq-shadowing-keywords", "enforce", `let count = 1; assert count == 1`}, stdin_text = `{}`, want_code = 3)

		expect_cli(t, {"edit", "--sq", "--sq-shadowing-keywords", "strict-enforce", `let order = 2; set input.a = order`}, stdin_text = `{"a":1}`, want_code = 3)

		cfg_path := write_tmp_str(t, dir, "stury.toml", "[defaults]\nsq_shadowing_keywords = \"strict-enforce\"\n"); defer delete(cfg_path)
		expect_cli(t, {"--config", cfg_path, "--sq", `let order = 1; order`}, stdin_text = `{}`, want_code = 3, stderr_contains = "shadows keyword 'order'")

		// CLI flag overrides stury.toml.
		r_override := invoke({"--config", cfg_path, "--sq", "--sq-shadowing-keywords", "disabled", `let order = 1; order`}, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r_override)
		testing.expect_value(t, r_override.code, 0)
		testing.expect_value(t, strings.trim_space(r_override.stdout), "1")

		expect_cli(t, {"config", "--config", cfg_path}, stdout_contains = "defaults.sq_shadowing_keywords: strict-enforce")
	}

	// 6. #1: Rich `Check_Finding.path` in `stury check --sq --report json` and text output.
	{
		r_json := invoke({"check", "--sq", "--report", "json", `shape S { id: string, count: int } input: S; check {}`}, transmute([]u8)string(`{"id":"a","count":"bad"}`))
		defer run_out_destroy(&r_json)
		testing.expect_value(t, r_json.code, 1)
		testing.expect(t, engine.validate(transmute([]u8)strings.trim_space(r_json.stdout), engine.spec_of_id(.Json), {}) == nil, r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, `"severity": "error"`), r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, `"pointer": "/count"`), r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, `"offset": 18`), r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, `"length": 3`), r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, `"format": "json"`), r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, `"message": "`), r_json.stdout)

		r_txt := invoke({"check", "--sq", `shape S { id: string, count: int } input: S; check {}`}, transmute([]u8)string(`{"id":"a","count":"bad"}`))
		defer run_out_destroy(&r_txt)
		testing.expect_value(t, r_txt.code, 1)
		testing.expect(t, strings.contains(r_txt.stderr, "/count"), r_txt.stderr)
	}

	// 7. Multi-file `stury check --sq --max-errors 1` caps findings per file independently.
	{
		f1 := write_tmp_str(t, dir, "fail1.json", `{"a":1}`); defer delete(f1)
		f2 := write_tmp_str(t, dir, "fail2.json", `{"a":2}`); defer delete(f2)
		rule := `check { assert false else "err_first"; assert false else "err_second" }`

		r_multi := invoke({"check", "--sq", "--max-errors", "1", rule, f1, f2})
		defer run_out_destroy(&r_multi)
		testing.expect_value(t, r_multi.code, 1)
		testing.expect_value(t, strings.count(r_multi.stderr, "err_first"), 2)
		testing.expect_value(t, strings.count(r_multi.stderr, "err_second"), 0)
		testing.expect_value(t, strings.count(r_multi.stderr, "more failures past --max-errors 1"), 2)

		r_multi_json := invoke({"check", "--sq", "--max-errors", "1", "--report", "json", rule, f1, f2})
		defer run_out_destroy(&r_multi_json)
		testing.expect_value(t, r_multi_json.code, 1)
		testing.expect(t, engine.validate(transmute([]u8)strings.trim_space(r_multi_json.stdout), engine.spec_of_id(.Json), {}) == nil, r_multi_json.stdout)
		testing.expect_value(t, strings.count(r_multi_json.stdout, `"err_first"`), 2)
		testing.expect_value(t, strings.count(r_multi_json.stdout, `"err_second"`), 0)
		testing.expect(t, strings.contains(r_multi_json.stdout, `"truncated": true`), r_multi_json.stdout)
		testing.expect_value(t, r_multi_json.stderr, "")
	}
}

@(test)
sq_cli_round2_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. P0: `-R -s --sq` works cleanly without segfaulting (`input`, `type(input)`, `raw(input)`, `search(raw(input), ...)`).
	{
		raw_in := transmute([]u8)string("a\nb\n")

		r_in := invoke({"-R", "-s", "--sq", `input`}, raw_in)
		defer run_out_destroy(&r_in)
		testing.expect_value(t, r_in.code, 0)
		testing.expect_value(t, strings.trim_space(r_in.stdout), `"a\nb\n"`)

		r_type := invoke({"-R", "-s", "--sq", `type(input)`}, raw_in)
		defer run_out_destroy(&r_type)
		testing.expect_value(t, r_type.code, 0)
		testing.expect_value(t, strings.trim_space(r_type.stdout), `"string"`)

		r_raw := invoke({"-R", "-s", "--sq", `raw(input)`}, raw_in)
		defer run_out_destroy(&r_raw)
		testing.expect_value(t, r_raw.code, 0)
		testing.expect_value(t, strings.trim_space(r_raw.stdout), `"a\nb\n"`)

		r_srch := invoke({"-R", "-s", "-c", "--sq", `search(raw(input), ~r/b/)`}, raw_in)
		defer run_out_destroy(&r_srch)
		testing.expect_value(t, r_srch.code, 0)
		testing.expect(t, strings.contains(r_srch.stdout, `"value":"b"`) && strings.contains(r_srch.stdout, `"line":2`), r_srch.stdout)

		r_err := invoke({"-R", "-s", "--sq", `1 / 0`}, raw_in)
		defer run_out_destroy(&r_err)
		testing.expect_value(t, r_err.code, 5)
		testing.expect(t, strings.contains(r_err.stderr, "stury: sq error") && strings.contains(r_err.stderr, "division by zero"), r_err.stderr)
	}

	// 2. P1: `stury check --sq --with owners=owners.csv` is accepted and overrides `source` declarations.
	{
		owners1 := write_tmp_str(t, dir, "owners1.csv", "team,owner\ncore,alice\ndata,bob\n"); defer delete(owners1)
		owners2 := write_tmp_str(t, dir, "owners2.csv", "team,owner\ncore,carol\n"); defer delete(owners2)
		data := write_tmp_str(t, dir, "a.json", `{"ok":true}`); defer delete(data)

		r_with := invoke({"check", "--sq", "--with", fmt.tprintf("owners=%s", owners1), `check { assert count(sources.owners) == 2 }`, data})
		defer run_out_destroy(&r_with)
		testing.expect_value(t, r_with.code, 0)

		r_over := invoke({"check", "--sq", "--with", fmt.tprintf("owners=%s", owners2), fmt.tprintf("source owners = %q; check {{ assert count(sources.owners) == 1 }}", owners1), data})
		defer run_out_destroy(&r_over)
		testing.expect_value(t, r_over.code, 0)
	}

	// 3. P1: Source shape errors report the source's filename rather than the primary input file.
	{
		bad_owners := write_tmp_str(t, dir, "bad_owners.csv", "team,count\ncore,not_an_int\n"); defer delete(bad_owners)
		main_json := write_tmp_str(t, dir, "primary.json", `{"ok":true}`); defer delete(main_json)
		q := fmt.tprintf("shape Row {{ team: string, count: int }}\nsource owners: [Row] = %q;\ncheck {{ assert true }}", bad_owners)

		r_json := invoke({"check", "--sq", "--report", "json", q, main_json})
		defer run_out_destroy(&r_json)
		testing.expect_value(t, r_json.code, 1)
		testing.expect(t, strings.contains(r_json.stdout, `"format": "csv"`), r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, "bad_owners.csv"), r_json.stdout)
		testing.expect(t, !strings.contains(r_json.stdout, "primary.json"), r_json.stdout)

		r_txt := invoke({"check", "--sq", q, main_json})
		defer run_out_destroy(&r_txt)
		testing.expect_value(t, r_txt.code, 1)
		testing.expect(t, strings.contains(r_txt.stderr, bad_owners), r_txt.stderr)
		testing.expect(t, !strings.contains(r_txt.stderr, "primary.json"), r_txt.stderr)
	}

	// 4. P1: `stury check --sq --explain-config` prints config and per-file policy on stderr.
	{
		data := write_tmp_str(t, dir, "cfg_data.json", `{"a":1}`); defer delete(data)
		r_nc := invoke({"check", "--sq", "--no-config", "--explain-config", `check { assert 1 == 1 }`, data})
		defer run_out_destroy(&r_nc)
		testing.expect_value(t, r_nc.code, 0)
		testing.expect(t, strings.contains(r_nc.stderr, "config: none"), r_nc.stderr)
		testing.expect(t, strings.contains(r_nc.stderr, "format=json"), r_nc.stderr)

		cfg := write_tmp_str(t, dir, "stury_explain.toml", "[defaults]\ndups = \"first\"\n"); defer delete(cfg)
		r_cfg := invoke({"check", "--sq", "--config", cfg, "--explain-config", `check { assert 1 == 1 }`, data})
		defer run_out_destroy(&r_cfg)
		testing.expect_value(t, r_cfg.code, 0)
		testing.expect(t, strings.contains(r_cfg.stderr, "stury_explain.toml"), r_cfg.stderr)
		testing.expect(t, strings.contains(r_cfg.stderr, "format=json"), r_cfg.stderr)
	}

	// 5. P1: Runtime and update errors include query `line:col`.
	{
		r_div := invoke({"--sq", `1 / 0`}, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r_div)
		testing.expect_value(t, r_div.code, 5)
		testing.expect(t, strings.contains(r_div.stderr, "1:") && strings.contains(r_div.stderr, "division by zero"), r_div.stderr)

		r_date := invoke({"--sq", `to_date("2026-02-30")`}, transmute([]u8)string(`{}`))
		defer run_out_destroy(&r_date)
		testing.expect_value(t, r_date.code, 5)
		testing.expect(t, strings.contains(r_date.stderr, "query 1:1):") && strings.contains(r_date.stderr, "parse error"), r_date.stderr)

		r_upd := invoke({"edit", "--sq", "update {\n  set input.a = 1\n  set input.a = 2\n}"}, transmute([]u8)string(`{"a":0}`))
		defer run_out_destroy(&r_upd)
		testing.expect_value(t, r_upd.code, 5)
		testing.expect(t, strings.contains(r_upd.stderr, "query 3:3):") && strings.contains(r_upd.stderr, "conflicting value edits"), r_upd.stderr)
	}
}

@(test)
cli_sq_round2_subcommand_shortcuts_absent_and_with :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `stury check --sq` shortcuts: shape-only, unwrapped assert, bare boolean expr, unwrapped check-for, update rejected.
	{
		r_shape_ok := invoke({"check", "--sq", `shape S { port: int } input: S;`}, transmute([]u8)string(`{"port":8080}`))
		defer run_out_destroy(&r_shape_ok)
		testing.expect_value(t, r_shape_ok.code, 0)

		r_shape_bad := invoke({"check", "--sq", `shape S { port: int } input: S;`}, transmute([]u8)string(`{"port":"x"}`))
		defer run_out_destroy(&r_shape_bad)
		testing.expect_value(t, r_shape_bad.code, 1)
		testing.expect(t, strings.contains(r_shape_bad.stderr, "/port"), r_shape_bad.stderr)

		expect_cli(t, {"check", "--sq", `assert input.port > 0`}, stdin_text = `{"port":80}`)

		expect_cli(t, {"check", "--sq", `assert input.port > 0 else "bad port"`}, stdin_text = `{"port":0}`, want_code = 1, stderr_contains = "bad port")

		expect_cli(t, {"check", "--sq", `input.port > 0`}, stdin_text = `{"port":443}`)

		expect_cli(t, {"check", "--sq", `input.port > 0`}, stdin_text = `{"port":-1}`, want_code = 1)

		r_for := invoke({"check", "--sq", `for s in input.services where s.env == "prod" { assert s.replicas >= 2 else "too few" }`},
			transmute([]u8)string(`{"services":[{"env":"dev","replicas":1},{"env":"prod","replicas":1}]}`))
		defer run_out_destroy(&r_for)
		testing.expect_value(t, r_for.code, 1)
		testing.expect(t, strings.contains(r_for.stderr, "too few"), r_for.stderr)

		r_upd_in_chk := invoke({"check", "--sq", `update { set input.a = 1 }`}, transmute([]u8)string(`{"a":0}`))
		defer run_out_destroy(&r_upd_in_chk)
		testing.expect_value(t, r_upd_in_chk.code, 3)
	}

	// 2. `stury edit --sq` shortcuts: unwrapped set+insert, unwrapped for+drop (XML), let + set, explicit update still works.
	{
		r_ed := invoke({"edit", "--sq", `set input.a = 2; insert b = 3 after input.a`}, transmute([]u8)string(`{"a": 1, "c": 4}`))
		defer run_out_destroy(&r_ed)
		testing.expect_value(t, r_ed.code, 0)
		testing.expect_value(t, strings.trim_space(r_ed.stdout), `{"a": 2, "b": 3, "c": 4}`)

		r_let := invoke({"edit", "--sq", `let v = 9; set input.a = v`}, transmute([]u8)string(`{"a":1}`))
		defer run_out_destroy(&r_let)
		testing.expect_value(t, r_let.code, 0)
		testing.expect_value(t, strings.trim_space(r_let.stdout), `{"a":9}`)

		xml_in := `<catalog><book id="b1">A</book><book id="b2">B</book></catalog>`
		r_xml := invoke({"edit", "--sq", "--from", "xml", `for b in input.catalog.book where b.&id == "b2" { drop b }`}, transmute([]u8)xml_in)
		defer run_out_destroy(&r_xml)
		testing.expect_value(t, r_xml.code, 0)
		testing.expect(t, strings.contains(r_xml.stdout, `id="b1"`) && !strings.contains(r_xml.stdout, `id="b2"`), r_xml.stdout)
	}

	// 3. `absent` pattern and `with { ... }` end-to-end via CLI.
	{
		r_abs := invoke({"--sq", `match input { { host: h, tls: absent } -> h, _ -> "other" }`}, transmute([]u8)string(`{"host":"api"}`))
		defer run_out_destroy(&r_abs)
		testing.expect_value(t, r_abs.code, 0)
		testing.expect_value(t, strings.trim_space(r_abs.stdout), `"api"`)

		r_with := invoke({"--sq", "-c", `(trim(input.name) with { @comment: "a" }).@comment`}, transmute([]u8)string(`{"name":"  hi  "}`))
		defer run_out_destroy(&r_with)
		testing.expect_value(t, r_with.code, 0)
		testing.expect_value(t, strings.trim_space(r_with.stdout), `["a"]`)
	}
}

@(test)
cli_sq_aux_parse_error_blames_aux_file_and_help_lists_sq :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	services := write_tmp_str(t, dir, "services.yaml", "services:\n  - name: api\n"); defer delete(services)
	bad_src := write_tmp_str(t, dir, "bad-src.json", "{\n  \"a\": }\n"); defer delete(bad_src)

	// 1. Query mode, check --sq, and edit --sq all attribute aux source parse errors to bad-src.json (not services.yaml).
	for args in ([][]string{
		{"--sq", fmt.tprintf(`source owners = %q; owners[0].team`, bad_src), services},
		{"check", "--sq", fmt.tprintf(`source owners = %q; owners[0].team`, bad_src), services},
		{"check", "--sq", fmt.tprintf(`source owners = %q; check {{ assert owners[0].team == "x" }}`, bad_src), services},
		{"edit", "--sq", fmt.tprintf(`source owners = %q; set input.x = owners[0].team`, bad_src), services},
		{"check", "--sq", "--with", fmt.tprintf("owners=%s", bad_src), `assert sources.owners[0].team == "x"`, services},
	}) {
		r := invoke(args)
		defer run_out_destroy(&r)
		testing.expectf(t, r.code == 5, "args=%v code=%d stderr=%q", args, r.code, r.stderr)
		testing.expectf(t, strings.contains(r.stderr, "bad-src.json"), "args=%v stderr=%q", args, r.stderr)
		testing.expectf(t, strings.contains(r.stderr, `"a": }`), "args=%v stderr=%q", args, r.stderr)
		testing.expectf(t, !strings.contains(r.stderr, "services.yaml"), "args=%v stderr=%q", args, r.stderr)
	}

	// 2. `stury --help` / `stury help` lists `sq` in the help topics and usage.
	{
		r := invoke({"--help"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "stury --sq [options] <sq> [file...]"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "stury help <jq|sq|sql|jsonpath|xpath|css>"), r.stdout)
	}
}

@(test)
cli_sq_check_shared_reports_and_baselines :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	bad_f := write_tmp_str(t, dir, "svc.json", "{\n  \"name\": \"\",\n  \"replicas\": 0\n}\n"); defer delete(bad_f)
	ok_f := write_tmp_str(t, dir, "ok.json", "{\n  \"name\": \"api\",\n  \"replicas\": 2\n}\n"); defer delete(ok_f)
	rule := `check { assert on input.name: input.name != "" else "name empty"; warn on input.replicas: input.replicas >= 1 else "low replicas" }`

	// 1. All 5 structured CI reports (`json`, `sarif`, `github`, `gitlab`, `junit`) on failing + passing files.
	for rep in ([5]string{"json", "sarif", "github", "gitlab", "junit"}) {
		r := invoke({"check", "--sq", "--report", rep, rule, bad_f, ok_f})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect_value(t, r.stderr, "")
		switch rep {
		case "json":
			testing.expect(t, engine.validate(transmute([]u8)strings.trim_space(r.stdout), engine.spec_of_id(.Json), {}) == nil, r.stdout)
			testing.expect(t, strings.contains(r.stdout, `"errors": 1`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, `"warnings": 1`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, `"code": "sq.check"`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, `"code": "sq.warning"`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, `"line": 2`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, `"line": 3`), r.stdout)
		case "sarif":
			testing.expect(t, engine.validate(transmute([]u8)strings.trim_space(r.stdout), engine.spec_of_id(.Json), {}) == nil, r.stdout)
			testing.expect(t, strings.contains(r.stdout, `"ruleId": "sq.check"`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, `"ruleId": "sq.warning"`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, `"level": "warning"`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, `"startLine": 2`), r.stdout)
		case "github":
			testing.expect(t, strings.contains(r.stdout, "::error file=") && strings.contains(r.stdout, ",line=2,") && strings.contains(r.stdout, "title=sq.check::name empty"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "::warning file=") && strings.contains(r.stdout, ",line=3,") && strings.contains(r.stdout, "title=sq.warning::low replicas"), r.stdout)
		case "gitlab":
			testing.expect(t, engine.validate(transmute([]u8)strings.trim_space(r.stdout), engine.spec_of_id(.Json), {}) == nil, r.stdout)
			testing.expect(t, strings.contains(r.stdout, `"check_name": "sq.check"`) && strings.contains(r.stdout, `"severity": "major"`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, `"check_name": "sq.warning"`) && strings.contains(r.stdout, `"severity": "minor"`), r.stdout)
		case "junit":
			testing.expect(t, engine.validate(transmute([]u8)r.stdout, engine.spec_of_id(.Xml), {}) == nil, r.stdout)
			testing.expect(t, strings.contains(r.stdout, `tests="2" failures="1"`) && strings.contains(r.stdout, `name empty`), r.stdout)
		}
	}

	// 2. Warning-only check exits 0 across structured reports too.
	{
		expect_cli(t, {"check", "--sq", "--report", "sarif", `warn on input.replicas: input.replicas >= 1 else "low replicas"`, bad_f}, stdout_contains = `"level": "warning"`)
	}

	// 3. `--update-baseline`, `--baseline`, line-shift fingerprint stability, `--baseline --max-errors`, `--no-baseline`, `--baseline-root`.
	{
		bl := strings.concatenate({dir, "/sq-baseline.json"}); defer delete(bl)
		expect_cli(t, {"check", "--sq", "--update-baseline", bl, "--baseline-root", dir, rule, bad_f}, stderr_contains = "baseline updated")

		// Re-running with `--baseline` suppresses both findings and exits 0 (even after inserting blank lines!).
		testing.expect(t, os.write_entire_file(bad_f, transmute([]u8)string("\n\n\n{\n  \"name\": \"\",\n  \"replicas\": 0\n}\n")) == nil)
		r_bl := invoke({"check", "--sq", "--baseline", bl, "--baseline-root", dir, "--report", "json", rule, bad_f})
		defer run_out_destroy(&r_bl)
		testing.expect_value(t, r_bl.code, 0)
		testing.expect(t, strings.contains(r_bl.stdout, `"baselined": 2`) && strings.contains(r_bl.stdout, `"new": 0`), r_bl.stdout)

		// Adding a new error fails with exit 1 even when `--max-errors 1` is active (baselined findings never mask new errors).
		rule_more := `check { assert on input.name: input.name != "" else "name empty"; warn on input.replicas: input.replicas >= 1 else "low replicas"; assert false else "brand new error" }`
		r_new := invoke({"check", "--sq", "--baseline", bl, "--baseline-root", dir, "--max-errors", "1", "--report", "lines", rule_more, bad_f})
		defer run_out_destroy(&r_new)
		testing.expect_value(t, r_new.code, 1)
		testing.expect(t, strings.contains(r_new.stderr, "brand new error"), r_new.stderr)
		testing.expect(t, !strings.contains(r_new.stderr, "name empty"), r_new.stderr)
		testing.expect(t, strings.contains(r_new.stderr, "2 baselined, 1 new"), r_new.stderr)

		// Adding only a new warning under `--baseline` exits 0 while printing the new warning.
		rule_warn := `check { assert on input.name: input.name != "" else "name empty"; warn on input.replicas: input.replicas >= 1 else "low replicas"; warn false else "brand new warn" }`
		r_nw := invoke({"check", "--sq", "--baseline", bl, "--baseline-root", dir, "--report", "lines", rule_warn, bad_f})
		defer run_out_destroy(&r_nw)
		testing.expect_value(t, r_nw.code, 0)
		testing.expect(t, strings.contains(r_nw.stderr, "warning: brand new warn"), r_nw.stderr)
		testing.expect(t, strings.contains(r_nw.stderr, "2 baselined, 1 new"), r_nw.stderr)

		// `--no-baseline` with `stury.toml` `[check].baseline` surfaces all findings again.
		cfg := write_tmp_str(t, dir, "stury.toml", "[check]\nbaseline = \"sq-baseline.json\"\n"); defer delete(cfg)
		expect_cli(t, {"check", "--sq", "--config", cfg, rule, bad_f})

		expect_cli(t, {"check", "--sq", "--config", cfg, "--no-baseline", rule, bad_f}, want_code = 1, stderr_contains = "name empty")
	}
}

@(test)
cli_sq_multi_record_check_and_edit_framing :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `check --sq` on NDJSON: exact line/col/offset provenance, `--max-errors` per file, and `-s` slurp.
	{
		nd := write_tmp_str(t, dir, "users.ndjson", "{\"id\":1,\"name\":\"ada\"}\n{\"id\":2,\"name\":\"bob\"}\n{\"id\":3,\"name\":\"\"}\n{\"id\":4,\"name\":\"\"}\n"); defer delete(nd)
		r := invoke({"check", "--sq", `assert on input.name: input.name != "" else f"empty name for {input.id}"`, nd})
		defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, ":3:16: error: empty name for 3"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, ":4:16: error: empty name for 4"), r.stderr)

		r_cap := invoke({"check", "--sq", "--max-errors", "1", `assert on input.name: input.name != "" else f"empty name for {input.id}"`, nd})
		defer run_out_destroy(&r_cap)
		testing.expect_value(t, r_cap.code, 1)
		testing.expect(t, strings.contains(r_cap.stderr, "empty name for 3"), r_cap.stderr)
		testing.expect(t, !strings.contains(r_cap.stderr, "empty name for 4"), r_cap.stderr)
		testing.expect(t, strings.contains(r_cap.stderr, "more failures past --max-errors 1"), r_cap.stderr)

		// G220-F02: record-3 quarantine `at` line matches finding line (line 3, never double-offset).
		q_sq := join_path(t, dir, "q_sq.jsonl"); defer delete(q_sq)
		expect_cli(t, {"check", "--sq", "--quarantine", q_sq, `assert on input.name: input.name != "" else "empty"`, nd}, want_code = 1)
		qraw, qerr := os.read_entire_file_from_path(q_sq, context.allocator); defer delete(qraw)
		testing.expect(t, qerr == nil && strings.contains(string(qraw), ":3:16"), string(qraw))

		// `-s` slurps NDJSON into `inputs`.
		expect_cli(t, {"check", "--sq", "-s", `assert count(inputs) == 4`}, stdin_text = "{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n{\"a\":4}\n")
	}

	// 2. `check --sq` on multi-doc YAML (`---`): violation on line 10 reports real file line/col/offset!
	{
		multi_yaml := strings.concatenate({
			"---\n",            // line 1
			"name: api\n",      // line 2
			"replicas: 2\n",    // line 3
			"---\n",            // line 4
			"name: web\n",      // line 5
			"replicas: 3\n",    // line 6
			"---\n",            // line 7
			"# third doc\n",    // line 8
			"name: worker\n",   // line 9
			"replicas: 0\n",    // line 10
		}); defer delete(multi_yaml)
		yf := write_tmp_str(t, dir, "multi.yaml", multi_yaml); defer delete(yf)

		r_txt := invoke({"check", "--sq", `assert on input.replicas: input.replicas >= 1 else f"bad replicas for {input.name}"`, yf})
		defer run_out_destroy(&r_txt)
		testing.expect_value(t, r_txt.code, 1)
		testing.expect(t, strings.contains(r_txt.stderr, ":10:11: error: bad replicas for worker"), r_txt.stderr)

		r_json := invoke({"check", "--sq", "--report", "json", `assert on input.replicas: input.replicas >= 1 else f"bad replicas for {input.name}"`, yf})
		defer run_out_destroy(&r_json)
		testing.expect_value(t, r_json.code, 1)
		testing.expect(t, strings.contains(r_json.stdout, `"line": 10`), r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, `"column": 11`), r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, `"format": "yaml"`), r_json.stdout)
	}

	// 3. `check --sq` on CBOR sequence: checks every item and reports file-relative byte offset!
	{
		// Two CBOR maps: {"v": 1} (7 bytes) followed by {"v": 0} (7 bytes).
		cbor_seq := [?]u8{
			0xa1, 0x61, 'v', 0x01,
			0xa1, 0x61, 'v', 0x00,
		}
		cf := write_tmp_file(t, dir, "seq.cbor", cbor_seq[:]); defer delete(cf)
		r_cbor := invoke({"check", "--sq", "--report", "json", `assert on input.v: input.v >= 1 else "zero v"`, cf})
		defer run_out_destroy(&r_cbor)
		testing.expect_value(t, r_cbor.code, 1)
		testing.expect(t, strings.contains(r_cbor.stdout, `"message": "zero v"`), r_cbor.stdout)
		testing.expect(t, strings.contains(r_cbor.stdout, `"offset": 7`), r_cbor.stdout)
		testing.expect(t, strings.contains(r_cbor.stdout, `"format": "cbor"`), r_cbor.stdout)
	}

	// 4. `edit --sq` on NDJSON: edits matching record losslessly, keeps untouched records byte-identical, supports --diff/--check/-i.
	{
		nd_src := "{ \"id\": 1,  \"v\": 10 }\n{\"id\":2,\"v\":20}\n{ \"id\": 3,  \"v\": 30 }\n"
		nd_want := "{ \"id\": 1,  \"v\": 10 }\n{\"id\":2,\"v\":99}\n{ \"id\": 3,  \"v\": 30 }\n"
		nd_f := write_tmp_str(t, dir, "edit.ndjson", nd_src); defer delete(nd_f)
		upd := `for x in [input] where x.id == 2 { set x.v = 99 }`

		r_out := invoke({"edit", "--sq", upd, nd_f})
		defer run_out_destroy(&r_out)
		testing.expect_value(t, r_out.code, 0)
		testing.expect_value(t, r_out.stdout, nd_want)

		expect_cli(t, {"edit", "--sq", "--check", upd, nd_f}, want_code = 1)

		r_diff := invoke({"edit", "--sq", "--diff", upd, nd_f})
		defer run_out_destroy(&r_diff)
		testing.expect_value(t, r_diff.code, 0)
		testing.expect(t, len(r_diff.stdout) > 0, "expected diff output for NDJSON edit --sq --diff")

		expect_cli(t, {"edit", "--sq", "-i", upd, nd_f})
		raw, rerr := os.read_entire_file(nd_f, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(raw)
		testing.expect_value(t, string(raw), nd_want)
	}

	// 5. `edit --sq` on multi-doc YAML (`---`): preserves `---` separators, comments, and untouched documents across stdout/--diff/--check/-i.
	{
		y_src := "# doc 1\n---\nname: api\nreplicas: 1\n---\n# doc 2 keep\nname: web\nreplicas: 2\n---\nname: worker\nreplicas: 3\n"
		y_want := "# doc 1\n---\nname: api\nreplicas: 1\n---\n# doc 2 keep\nname: web\nreplicas: 5\n---\nname: worker\nreplicas: 3\n"
		yf := write_tmp_str(t, dir, "edit_multi.yaml", y_src); defer delete(yf)
		upd := `for d in [input] where d.name == "web" { set d.replicas = 5 }`

		r_out := invoke({"edit", "--sq", upd, yf})
		defer run_out_destroy(&r_out)
		testing.expect_value(t, r_out.code, 0)
		testing.expect_value(t, r_out.stdout, y_want)

		expect_cli(t, {"edit", "--sq", "--check", upd, yf}, want_code = 1)

		r_diff := invoke({"edit", "--sq", "--diff", upd, yf})
		defer run_out_destroy(&r_diff)
		testing.expect_value(t, r_diff.code, 0)
		testing.expect(t, len(r_diff.stdout) > 0, "expected diff output for multi-doc YAML edit --sq --diff")

		expect_cli(t, {"edit", "--sq", "-i", upd, yf})
		raw, rerr := os.read_entire_file(yf, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(raw)
		testing.expect_value(t, string(raw), y_want)
	}
}

@(test)
cli_sq_relative_sources_embed_shadow_prefix_and_inputs_warn :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Item 4: relative `source` paths inside `-f <dir>/script.sq` resolve relative to `<dir>`, while `--with` overrides resolve against CWD.
	{
		sub := strings.concatenate({dir, "/scripts"}); defer delete(sub)
		testing.expect_value(t, os.make_directory(sub), os.ERROR_NONE)
		owners := write_tmp_str(t, sub, "owners.csv", "svc,team\napi,core\n"); defer delete(owners)
		override_owners := write_tmp_str(t, dir, "override.csv", "svc,team\napi,override\n"); defer delete(override_owners)
		data := write_tmp_str(t, dir, "data.json", `{"svc":"api","team":"old"}`); defer delete(data)

		q_sq := write_tmp_str(t, sub, "query.sq", "source owners = \"owners.csv\";\nowners[0].team\n"); defer delete(q_sq)
		c_sq := write_tmp_str(t, sub, "check.sq", "source owners = \"owners.csv\";\ncheck { assert owners[0].team == \"core\" }\n"); defer delete(c_sq)
		e_sq := write_tmp_str(t, sub, "edit.sq", "source owners = \"owners.csv\";\nupdate { set input.team = owners[0].team }\n"); defer delete(e_sq)

		r_q := invoke({"-f", q_sq, data})
		defer run_out_destroy(&r_q)
		testing.expect_value(t, r_q.code, 0)
		testing.expect_value(t, strings.trim_space(r_q.stdout), `"core"`)

		expect_cli(t, {"check", "--sq", "-f", c_sq, data})

		r_e := invoke({"edit", "--sq", "-f", e_sq, data})
		defer run_out_destroy(&r_e)
		testing.expect_value(t, r_e.code, 0)
		testing.expect_value(t, strings.trim_space(r_e.stdout), `{"svc":"api","team":"core"}`)

		// `--with` overrides `source` and resolves its path normally.
		with_arg := strings.concatenate({"owners=", override_owners}); defer delete(with_arg)
		r_over := invoke({"-f", q_sq, "--with", with_arg, data})
		defer run_out_destroy(&r_over)
		testing.expect_value(t, r_over.code, 0)
		testing.expect_value(t, strings.trim_space(r_over.stdout), `"override"`)

		// Relative `source` inside an included `.sq` module resolves relative to the included file's directory.
		mod_dir := strings.concatenate({sub, "/nested"}); defer delete(mod_dir)
		testing.expect_value(t, os.make_directory(mod_dir), os.ERROR_NONE)
		nested_csv := write_tmp_str(t, mod_dir, "items.csv", "k,v\nx,from_included\n"); defer delete(nested_csv)
		mod_sq := write_tmp_str(t, mod_dir, "mod.sq", "source items = \"items.csv\";\ndef first_val() = items[0].v\n"); defer delete(mod_sq)
		main_inc_sq := write_tmp_str(t, sub, "main_inc.sq", "include \"nested/mod.sq\";\nfirst_val()\n"); defer delete(main_inc_sq)

		r_inc := invoke({"-f", main_inc_sq, data})
		defer run_out_destroy(&r_inc)
		testing.expect_value(t, r_inc.code, 0)
		testing.expect_value(t, strings.trim_space(r_inc.stdout), `"from_included"`)

		inline_inc := fmt.tprintf("include %q; first_val()", mod_sq)
		r_inline := invoke({"--sq", inline_inc, data})
		defer run_out_destroy(&r_inline)
		testing.expect_value(t, r_inline.code, 0)
		testing.expect_value(t, strings.trim_space(r_inline.stdout), `"from_included"`)
	}

	// 2. Item 7b: `--sq-shadowing-keywords` and `stury.toml` `[defaults].sq_shadowing_keywords` apply inside `~sq{}` embeds (jq + SQL).
	{
		// Default `warn` emits warning on stderr.
		r_jq_warn := invoke_str({"-c", `~sq{ let count = 1; count }`}, `{}`)
		defer run_out_destroy(&r_jq_warn)
		testing.expect_value(t, r_jq_warn.code, 0)
		testing.expect_value(t, strings.trim_space(r_jq_warn.stdout), "1")
		testing.expect(t, strings.contains(r_jq_warn.stderr, "stury: sq warning") && strings.contains(r_jq_warn.stderr, "count"), r_jq_warn.stderr)

		// `disabled` suppresses warning.
		r_jq_dis := invoke_str({"-c", "--sq-shadowing-keywords", "disabled", `~sq{ let count = 1; count }`}, `{}`)
		defer run_out_destroy(&r_jq_dis)
		testing.expect_value(t, r_jq_dis.code, 0)
		testing.expect_value(t, r_jq_dis.stderr, "")

		// `enforce` rejects builtin shadowing inside `~sq{}` in both jq and SQL.
		r_jq_enf := invoke_str({"-c", "--sq-shadowing-keywords", "enforce", `~sq{ let count = 1; count }`}, `{}`)
		defer run_out_destroy(&r_jq_enf)
		testing.expect_value(t, r_jq_enf.code, 3)

		r_sql_enf := invoke_str({"--sql", "--sq-shadowing-keywords", "enforce", `SELECT ~sq{ let count = 1; count } AS x FROM _`}, `{}`)
		defer run_out_destroy(&r_sql_enf)
		testing.expect_value(t, r_sql_enf.code, 3)

		// `stury.toml` `[defaults].sq_shadowing_keywords = "strict-enforce"` applies to embedded `~sq{}`.
		cfg := write_tmp_str(t, dir, "stury.toml", "[defaults]\nsq_shadowing_keywords = \"strict-enforce\"\n"); defer delete(cfg)
		r_cfg := invoke_str({"--config", cfg, "-c", `~sq{ let order = 1; order }`}, `{}`)
		defer run_out_destroy(&r_cfg)
		testing.expect_value(t, r_cfg.code, 3)
	}

	// 3. Item 6: runtime errors from embedded `~sq{}` are prefixed with `~sq: `.
	{
		r_jq_err := invoke_str({`~sq{ input.a.b }`}, `{"a":1}`)
		defer run_out_destroy(&r_jq_err)
		testing.expect_value(t, r_jq_err.code, 5)
		testing.expect(t, strings.contains(r_jq_err.stderr, "~sq: "), r_jq_err.stderr)
		testing.expect(t, strings.contains(r_jq_err.stderr, "cannot access member 'b' of number"), r_jq_err.stderr)

		r_sql_err := invoke_str({"--sql", `SELECT ~sq{ 1 / 0 } AS x FROM _`}, `{}`)
		defer run_out_destroy(&r_sql_err)
		testing.expect_value(t, r_sql_err.code, 5)
		testing.expect(t, strings.contains(r_sql_err.stderr, "~sq: ") && strings.contains(r_sql_err.stderr, "division by zero"), r_sql_err.stderr)
	}

	// 4. Item 5: warn ONCE when `inputs` is used without `-s`, even on multi-record NDJSON; no warning with `-s` or `-n`.
	{
		r_nd := invoke_str({"--sq", "--from", "ndjson", `count(inputs)`}, "{\"a\":1}\n{\"a\":2}\n{\"a\":3}\n")
		defer run_out_destroy(&r_nd)
		testing.expect_value(t, r_nd.code, 0)
		testing.expect_value(t, r_nd.stdout, "0\n0\n0\n")
		testing.expect_value(t, strings.count(r_nd.stderr, "stury: sq warning (<sq>): 'inputs' is empty without -s/--slurp"), 1)

		r_sl := invoke_str({"--sq", "-s", "--from", "ndjson", `count(inputs)`}, "{\"a\":1}\n{\"a\":2}\n")
		defer run_out_destroy(&r_sl)
		testing.expect_value(t, r_sl.code, 0)
		testing.expect_value(t, strings.trim_space(r_sl.stdout), "2")
		testing.expect_value(t, r_sl.stderr, "")

		r_nl := invoke({"--sq", "-n", `count(inputs)`})
		defer run_out_destroy(&r_nl)
		testing.expect_value(t, r_nl.code, 0)
		testing.expect_value(t, r_nl.stderr, "")
	}
}

@(test)
cli_sq_unified_edit_and_check_features :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `edit --sq` restores `--reflow`, `--edit-anchors`, unshare notes, `--to <fmt>`, Markdown frontmatter, and `--where`.
	{
		yf := write_tmp_str(t, dir, "anchor.yaml", "a: &a\n  x: 1\nb: *a\n"); defer delete(yf)
		expect_cli(t, {"edit", "--sq", `set input.b.x = 9`, yf}, want_code = 5, stderr_contains = "--reflow")

		r_rf := invoke({"edit", "--sq", "--reflow", `set input.b.x = 9`, yf})
		defer run_out_destroy(&r_rf)
		testing.expect_value(t, r_rf.code, 0)
		testing.expect(t, strings.contains(r_rf.stdout, "x: 9") && strings.contains(r_rf.stdout, "x: 1"), r_rf.stdout)
		testing.expect(t, strings.contains(r_rf.stderr, "unshared"), r_rf.stderr)

		expect_cli(t, {"edit", "--sq", "--to", "yaml", `set input.a = 2`}, stdin_text = `{"a":1,"b":"ok"}`, want_stdout = "a: 2\nb: ok\n")

		mdf := write_tmp_str(t, dir, "post.md", "---\ntitle: old\ndraft: true\n---\n# Hello\nBody text.\n"); defer delete(mdf)
		expect_cli(t, {"edit", "--sq", `set input.draft = false`, mdf}, want_stdout = "---\ntitle: old\ndraft: false\n---\n# Hello\nBody text.\n")

		myf := write_tmp_str(t, dir, "docs.yaml", "---\nkind: a\nv: 1\n---\nkind: b\nv: 1\n"); defer delete(myf)
		expect_cli(t, {"edit", "--sq", "--doc-where", `.kind == "b"`, `set input.v = 9`, myf}, want_stdout = "---\nkind: a\nv: 1\n---\nkind: b\nv: 9\n")
	}

	// 2. `check --sq` restores `--records`, `--quarantine`, and parallel multi-file checking.
	{
		csv_f := write_tmp_str(t, dir, "rows.csv", "id,v\n1,10\n2,0\n3,5\n"); defer delete(csv_f)
		r_rec := invoke({"check", "--sq", "--records", "--infer", `assert input.v > 0 else f"bad {input.id}"`, csv_f})
		defer run_out_destroy(&r_rec)
		testing.expect_value(t, r_rec.code, 1)
		testing.expect(t, strings.contains(r_rec.stderr, "bad 2") && !strings.contains(r_rec.stderr, "bad 1"), r_rec.stderr)

		nd_f := write_tmp_str(t, dir, "q.ndjson", "{\"id\":1,\"ok\":true}\n{\"id\":2,\"ok\":false}\n{\"id\":3,\"ok\":true}\n"); defer delete(nd_f)
		qf := strings.concatenate({dir, "/bad.jsonl"}); defer delete(qf)
		r_q := invoke({"check", "--sq", "--quarantine", qf, `assert input.ok else f"failed {input.id}"`, nd_f})
		defer run_out_destroy(&r_q)
		testing.expect_value(t, r_q.code, 1)
		testing.expect_value(t, r_q.stdout, "{\"id\":1,\"ok\":true}\n{\"id\":3,\"ok\":true}\n")
		qraw, qerr := os.read_entire_file(qf, context.allocator)
		testing.expect_value(t, qerr, nil)
		defer delete(qraw)
		testing.expect(t, strings.contains(string(qraw), "failed 2"), string(qraw))

		f1 := write_tmp_str(t, dir, "p1.json", `{"v":1}`); defer delete(f1)
		f2 := write_tmp_str(t, dir, "p2.json", `{"v":0}`); defer delete(f2)
		f3 := write_tmp_str(t, dir, "p3.json", `{"v":2}`); defer delete(f3)
		r_par := invoke({"check", "--sq", "--threads", "2", "--report", "json", `assert input.v > 0 else "zero"`, f1, f2, f3})
		defer run_out_destroy(&r_par)
		testing.expect_value(t, r_par.code, 1)
		testing.expect(t, strings.contains(r_par.stdout, `"errors": 1`) && strings.contains(r_par.stdout, "p2.json"), r_par.stdout)
	}

	// 3. Parallel NDJSON `check --sq` (>64 KiB, 600 lines, `--threads 4`) keeps per-chunk workers isolated without racing.
	{
		sb := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&sb)
		fail_count := 0
		for i in 0 ..< 600 {
			dur := 150 if i % 5 == 0 else 25
			if dur >= 100 { fail_count += 1 }
			strings.write_string(&sb, `{"ts":"2026-10-03T04:03:24.502Z","level":"info","service":"shipping","msg":"request pipeline payload batch record `)
			fmt.sbprintf(&sb, `%d","duration_ms":%d,"id":"req-%06d"`, i, dur, i)
			strings.write_string(&sb, "}\n")
		}
		testing.expect(t, strings.builder_len(sb) >= 64 * 1024)
		nd_big := write_tmp_str(t, dir, "big.ndjson", strings.to_string(sb)); defer delete(nd_big)
		r_big := invoke({"check", "--sq", "--threads", "4", "--max-errors", "1000", "--report", "json", `assert input.duration_ms < 100`, nd_big})
		defer run_out_destroy(&r_big)
		testing.expect_value(t, r_big.code, 1)
		want_errs := fmt.aprintf(`"errors": %d`, fail_count)
		defer delete(want_errs)
		testing.expect(t, strings.contains(r_big.stdout, want_errs), r_big.stdout)
	}

	// 4. `help` unknown-topic hint lists `sq`, and multiline `-f` sq files report exact runtime line/col.
	{
		expect_cli(t, {"help", "unknown_sq_topic_xyz"}, want_code = 2, stderr_contains = "(topics: jq, sql, sq,")

		sqf := write_tmp_str(t, dir, "divzero.sq", "let a = 1;\nlet b = 2;\nlet c = 3;\n1 / 0\n"); defer delete(sqf)
		want_rt := fmt.aprintf("query %s:4:3): division by zero", sqf); defer delete(want_rt)
		r_rt := invoke({"--sq", "-f", sqf, "-n"})
		defer run_out_destroy(&r_rt)
		testing.expect_value(t, r_rt.code, 5)
		testing.expect(t, strings.contains(r_rt.stderr, want_rt), r_rt.stderr)
		testing.expect(t, strings.contains(r_rt.stderr, "1 / 0"), r_rt.stderr)

		// Inline `<sq>` keeps `(input ..., query <line>:<col>)` without a filename.
		expect_cli(t, {"--sq", "-n", "1 / 0"}, want_code = 5, stderr_contains = "query 1:3): division by zero")

		// Unknown `sources.*` warning includes `line:col` and span snippet; `-f` preserves leading newline line numbers.
		r_src := invoke({"--sq", "-n", `sources.missing`})
		defer run_out_destroy(&r_src)
		testing.expect_value(t, r_src.code, 0)
		testing.expect(t, strings.contains(r_src.stderr, "1:1: unknown source 'sources.missing'"), r_src.stderr)
		testing.expect(t, strings.contains(r_src.stderr, "^~~~~~~~~~~~~~~"), r_src.stderr)

		sq_lead := write_tmp_str(t, dir, "leading.sq", "\nunknown_id\n"); defer delete(sq_lead)
		r_lead := invoke({"--sq", "-f", sq_lead, "-n"})
		defer run_out_destroy(&r_lead)
		testing.expect_value(t, r_lead.code, 3)
		testing.expect(t, strings.contains(r_lead.stderr, ":2:1: unknown identifier 'unknown_id'"), r_lead.stderr)
		testing.expect(t, strings.contains(r_lead.stderr, "^~~~~~~~~~"), r_lead.stderr)
	}
}

@(test)
sq_cli_include_modules :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	lib_dir, _ := filepath.join({dir, "lib"}); defer delete(lib_dir)
	_ = os.make_directory(lib_dir)

	base := write_tmp_str(t, lib_dir, "helpers.sq", "def triple(x) = x * 3\n"); defer delete(base)
	mid := write_tmp_str(t, dir, "mid.sq", "include \"helpers\"\ndef six(x) = triple(x) * 2\n"); defer delete(mid)
	main_f := write_tmp_str(t, dir, "main.sq", "include \"mid\"\nsix(input.n)\n"); defer delete(main_f)

	r_ok := invoke({"--sq", "-L", lib_dir, "-f", main_f}, transmute([]u8)string(`{"n":7}`))
	defer run_out_destroy(&r_ok)
	testing.expectf(t, r_ok.code == 0, "code=%d stderr=%s", r_ok.code, r_ok.stderr)
	testing.expect_value(t, strings.trim_space(r_ok.stdout), "42")

	// `--no-file-refs` rejects `include`.
	r_deny := invoke({"--sq", "--no-file-refs", "-L", lib_dir, "-f", main_f}, transmute([]u8)string(`{"n":7}`))
	defer run_out_destroy(&r_deny)
	testing.expect_value(t, r_deny.code, 3)
	testing.expect(t, strings.contains(r_deny.stderr, "--no-file-refs"), r_deny.stderr)

	// Compile error snippet renders from the included file.
	bad_inc := write_tmp_str(t, dir, "bad_inc.sq", "let ok = 1;\nlet nope = missing_var;\n"); defer delete(bad_inc)
	bad_main := write_tmp_str(t, dir, "bad_main.sq", "include \"bad_inc.sq\"\n1\n"); defer delete(bad_main)
	r_err := invoke({"--sq", "-f", bad_main, "-n"})
	defer run_out_destroy(&r_err)
	testing.expect_value(t, r_err.code, 3)
	testing.expect(t, strings.contains(r_err.stderr, "bad_inc.sq"), r_err.stderr)
	testing.expect(t, strings.contains(r_err.stderr, "missing_var"), r_err.stderr)

	// Cycle detection works across files.
	cyc_a := write_tmp_str(t, dir, "cyc_a.sq", "include \"cyc_b.sq\"\n1\n"); defer delete(cyc_a)
	cyc_b := write_tmp_str(t, dir, "cyc_b.sq", "include \"cyc_a.sq\"\n"); defer delete(cyc_b)
	r_cyc := invoke({"--sq", "-f", cyc_a, "-n"})
	defer run_out_destroy(&r_cyc)
	testing.expect_value(t, r_cyc.code, 3)
	testing.expect(t, strings.contains(r_cyc.stderr, "cyclic include:"), r_cyc.stderr)
}

