package cli_tests

import "core:os"
import "core:strings"
import "core:testing"
import "stury:testkit"

// Regression suite for the 2026-12-14 CLI bugbash pass (Group 1).

@(test)
bugbash_edit_raw_and_slurp_no_uaf :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Exercises `edit -R`, `edit -R -s`, and `edit -s` (previously double-released input values).
	{
		r := invoke_str({"edit", "-R", `. + "!"`}, "alpha\nbeta\n"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "alpha!\nbeta!\n")
	}
	{
		// Multiple outputs on final line without trailing newline must be separated by '\n'.
		r := invoke_str({"edit", "-R", `., (. + "2")`}, "last"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "last\nlast2")
	}
	{
		r := invoke_str({"edit", "-R", "-s", `. + "\nend"`}, "line1\nline2"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "line1\nline2\nend")
	}
	{
		r := invoke_str({"edit", "-s", "--from", "ndjson", `map(.a += 1)`}, "{\"a\":1}\n{\"a\":2}\n"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, `2`) && strings.contains(r.stdout, `3`), r.stdout)
	}
	{
		// `edit -R --diff` must produce a unified diff instead of JSON parse errors.
		r := invoke_str({"edit", "-R", "--diff", `. + "!"`}, "hello\n"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stderr, "")
		testing.expect(t, strings.contains(r.stdout, "-hello") && strings.contains(r.stdout, "+hello!"), r.stdout)
	}
}

@(test)
bugbash_fmt_yaml_separators_and_range_guard :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Parallel multi-file YAML `fmt` (>= 4 files / --threads 2) must preserve `---` between files.
	f1 := write_tmp_file(t, dir, "a.yaml", transmute([]u8)string("k: 1\n")); defer delete(f1)
	f2 := write_tmp_file(t, dir, "b.yaml", transmute([]u8)string("k: 2\n")); defer delete(f2)
	f3 := write_tmp_file(t, dir, "c.yaml", transmute([]u8)string("k: 3\n")); defer delete(f3)
	f4 := write_tmp_file(t, dir, "d.yaml", transmute([]u8)string("k: 4\n")); defer delete(f4)
	{
		r := invoke({"fmt", "--threads", "2", f1, f2, f3, f4}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, strings.count(r.stdout, "---\n"), 3)
		// Output must parse cleanly as 4 YAML documents.
		rq := invoke_str({"--from", "yaml", "-s", "-c", "map(.k)"}, r.stdout); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 0)
		testing.expect_value(t, rq.stdout, "[1,2,3,4]\n")
	}

	// 2. Multi-file TOML -> `--to yaml` must also emit `---` between files.
	t1 := write_tmp_file(t, dir, "t1.toml", transmute([]u8)string("k = 1\n")); defer delete(t1)
	t2 := write_tmp_file(t, dir, "t2.toml", transmute([]u8)string("k = 2\n")); defer delete(t2)
	{
		r := invoke({"fmt", "--threads", "1", "--to", "yaml", t1, t2}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "---\n"), r.stdout)
		rq := invoke_str({"--from", "yaml", "-s", "-c", "map(.k)"}, r.stdout); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 0)
		testing.expect_value(t, rq.stdout, "[1,2]\n")
	}

	// 3. `fmt -i` on 2 YAML files must NOT prepend `---` to file 2.
	{
		r := invoke({"fmt", "--threads", "1", "-i", f1, f2}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		raw2, rerr := os.read_entire_file(f2, context.allocator); defer delete(raw2)
		testing.expect_value(t, rerr, nil)
		testing.expect(t, !strings.has_prefix(string(raw2), "---"), string(raw2))
	}

	// 4. `fmt --range` on YAML with a key anchor/tag must be refused by the YAML fact-loss guard.
	yc := write_tmp_file(t, dir, "commented.yaml", transmute([]u8)string("&k a: 1\nb: 2\n")); defer delete(yc)
	{
		r := invoke({"fmt", "--range", "1:1-1:8", yc}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "YAML formatting would drop"), r.stderr)
	}

	// 5. `fmt -i --to json` on `.ndjson` must be rejected due to framing mismatch.
	nd := write_tmp_file(t, dir, "data.ndjson", transmute([]u8)string("{\"a\":1}\n{\"a\":2}\n")); defer delete(nd)
	{
		r := invoke({"fmt", "-i", "--to", "json", nd}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--in-place cannot combine with --to"), r.stderr)
	}
}

@(test)
bugbash_schema_binary_and_sample_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"integer","minimum":1,"maximum":5}`)); defer delete(sch)
	obj_sch := write_tmp_file(t, dir, "obj.json", transmute([]u8)string(`{"type":"object","properties":{"a":{"type":"integer"}},"required":["a"]}`)); defer delete(obj_sch)

	// 1. `schema infer --to cbor` must NOT append a trailing 0x0A byte.
	{
		r := invoke_str({"schema", "infer", "--to", "cbor"}, `{"a":1}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		// Round-tripping CBOR output must yield exactly 1 document, not 2 (trailing 0x0A = CBOR int 10).
		rq := invoke({"--from", "cbor", "-s", "-c", "length"}, transmute([]u8)r.stdout); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 0)
		testing.expect_value(t, rq.stdout, "1\n")
	}

	// 2. `schema sample --to toml` on scalar schema must fail cleanly instead of silently writing JSON.
	{
		r := invoke({"schema", "sample", "--to", "toml", sch}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "cannot be formatted as toml"), r.stderr)
	}

	// 3. `schema sample --count 2 --to toml` must fail with exit 2 (single-doc target).
	{
		r := invoke({"schema", "sample", "--count", "2", "--to", "toml", obj_sch}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "cannot emit multiple"), r.stderr)
	}

	// 4. Passing both positional schema and `--schema` to `schema sample` must fail with exit 2.
	{
		r := invoke({"schema", "sample", "--schema", sch, obj_sch}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "not both"), r.stderr)
	}
}

@(test)
bugbash_each_slurp_and_edit_patch :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	j1 := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"a":1}`)); defer delete(j1)
	j2 := write_tmp_file(t, dir, "b.json", transmute([]u8)string(`{"a":2}`)); defer delete(j2)

	// 1. `--each --no-filename --to toml` must reset `docs_emitted` across files.
	{
		r := invoke({"--each", "--no-filename", "--to", "toml", ".", j1, j2}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "a = 1") && strings.contains(r.stdout, "a = 2"), r.stdout)
	}

	// 2. `--each --no-filename --to parquet` must emit ONE valid Parquet file with rows from both files.
	{
		r := invoke({"--each", "--no-filename", "--to", "parquet", ".", j1, j2}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		rq := invoke({"--from", "parquet", "-s", "-c", "map(.a)"}, transmute([]u8)r.stdout); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 0)
		testing.expect_value(t, rq.stdout, "[1,2]\n")
	}

	// 3. `-s` (slurp) on content-probed stdin TOML must recompute `single_doc_mode`.
	{
		r := invoke_str({"-s", "-c", ".[0].x"}, "x = 42\n"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "42\n")
	}

	// 4. `edit a.json b.json --patch p.json` must edit both files instead of mistaking `a.json` for a jq filter.
	pf := write_tmp_file(t, dir, "p.json", transmute([]u8)string(`[{"op":"replace","path":"/a","value":9}]`)); defer delete(pf)
	{
		r := invoke({"edit", j1, j2, "--patch", pf}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, strings.count(r.stdout, "9"), 2)
	}

	// 5. `edit --patch --edit-docs 0 --to json` on multi-doc YAML must only patch doc 0.
	my := write_tmp_file(t, dir, "m.yaml", transmute([]u8)string("a: 1\n---\na: 2\n")); defer delete(my)
	{
		r := invoke({"edit", "--patch", pf, "--edit-docs", "0", "--to", "json", my}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		rq := invoke_str({"-s", "-c", "map(.a)"}, r.stdout); defer run_out_destroy(&rq)
		testing.expect_value(t, rq.code, 0)
		testing.expect_value(t, rq.stdout, "[9,2]\n")
	}
}

@(test)
bugbash_diff_args_and_config_fixes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	j1 := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"a":1}`)); defer delete(j1)
	j2 := write_tmp_file(t, dir, "b.json", transmute([]u8)string(`{"a":2}`)); defer delete(j2)

	// 1. `stury diff a.json b.json --patch` must give the rename error.
	{
		r := invoke({"diff", j1, j2, "--patch"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--emit-patch"), r.stderr)
	}

	// 2. `diff --shape - -` and `schema diff - -` must reject reading stdin twice.
	{
		r := invoke_str({"diff", "--shape", "-", "-"}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "cannot read stdin"), r.stderr)
	}
	{
		r := invoke_str({"schema", "diff", "-", "-"}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "cannot read stdin"), r.stderr)
	}

	// 3. Single-schema drift on NDJSON must validate record-by-record.
	sch := write_tmp_file(t, dir, "sch.json", transmute([]u8)string(`{"type":"object","properties":{"a":{"type":"integer"}}}`)); defer delete(sch)
	nd := write_tmp_file(t, dir, "data.ndjson", transmute([]u8)string("{\"a\":1}\n{\"a\":2,\"extra\":true}\n")); defer delete(nd)
	{
		r := invoke({"diff", "--old-schema", sch, nd}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, "extra"), r.stdout)
	}

	// 4. `diff --emit-patch -c` honors `-c` compact output.
	{
		r := invoke({"diff", "--emit-patch", "-c", j1, j2}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect_value(t, strings.count(strings.trim_space(r.stdout), "\n"), 0)
	}

	// 5. Typo suggestion on `--form=json` and boolean flag value hint on `--compact-output=true`.
	{
		r := invoke({"--form=json", "."}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "did you mean --from?"), r.stderr)
	}
	{
		r := invoke({"--compact-output=true", "."}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "does not take a value"), r.stderr)
	}

	// 6. `--tab -c --to ndjson` must succeed because `-c` clears `--tab`.
	{
		r := invoke_str({"--tab", "-c", "--to", "ndjson", "."}, `{"a":1}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"a\":1}\n")
	}

	// 7. `stury -f` without filter file must exit 2 instead of silently running `.`.
	{
		r := invoke_str({"-f"}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
	}

	// 8. `stury schema check -f --filter - --schema -` must reject double stdin.
	{
		r := invoke_str({"schema", "check", "-f", "--filter", "-", "--schema", "-"}, `{}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "cannot both read from standard input"), r.stderr)
	}

	// 9. Empty flag values rejected for `--quarantine`, `--glob`, `--package`.
	bad_empty := [3][]string{
		{"--quarantine", "", "."},
		{"-g", "", "."},
		{"schema", "odin", "--package", "", sch},
	}
	for bad in bad_empty {
		r := invoke(bad); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
	}

	// 10. Config `[defaults] dups = "all"` must not break query mode.
	cfg := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string("version = 1\n[defaults]\ndups = \"all\"\n")); defer delete(cfg)
	{
		r := invoke_str({"--config", cfg, "-c", ".a"}, `{"a":1,"a":2}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "2\n")
	}
}
