package cli_tests

import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:testkit"

@(test)
completions_bash_zsh_fish_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. All three shells succeed offline with zero stderr and include every engine format, subcommand, and value domain.
	for sh in ([3]string{"bash", "zsh", "fish"}) {
		r := invoke({"completions", sh}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "completions %s exited %d (stderr=%q)", sh, r.code, r.stderr)
		testing.expect_value(t, r.stderr, "")
		testing.expect(t, len(r.stdout) > 500, sh)
		testing.expect(t, !strings.contains(r.stdout, "%!("), r.stdout)

		for id in engine.Format_Id {
			e, ok := engine.entry_of_id(id)
			if !ok || e.name == "" { continue }
			testing.expectf(t, strings.contains(r.stdout, e.name), "completions %s missing format %q", sh, e.name)
		}
		for tok in ([?]string{
			"check", "validate", "fmt", "edit", "diff", "schema", "config", "serve", "completions",
			"socket", "max-cache", "allow-files",
			"infer", "sample", "odin",
			"table", "markdown", "ndjson", "jsonl",
			"sarif", "github", "gitlab", "junit",
			"backward", "forward", "full",
			"auto", "always",
			"core", "failsafe", "1.1",
			"refuse",
			"2020-12",
			"baseline", "update-baseline", "no-baseline", "baseline-root",
			"jsonpath", "sql", "no-config", "path-out", "jq", "xpath", "css", "repl",
			"arrow", "arrow:stream", "parquet",
			"xlsx", "ods", "sheet", "all-sheets",
			"dotenv", "ini", "hcl",
			"edit-anchors", "edit-docs", "doc-where", "range",
			"yaml-schema", "out-yaml-schema",
			"with-attrs", "reject allow", "explain-analyze",
			"no-format",
		}) {
			testing.expectf(t, strings.contains(r.stdout, tok), "completions %s missing %q", sh, tok)
		}

		testing.expect(t, !strings.contains(r.stdout, "--alias-limit"), r.stdout)
		testing.expect(t, !strings.contains(r.stdout, "--path "), r.stdout)
		switch sh {
		case "bash":
			for tok in ([?]string{
				"_stury_completions()", "--sql", "--path-out", "--table", "--edit-anchors",
				"--out-yaml-schema", "--doc-where", `local out_yaml_schemas="core json 1.1"`,
				"__ltrim_colon_completions", "--emit-patch", "--patch", "--merge-patch",
				"complete -o default -F _stury_completions stury",
			}) {
				testing.expectf(t, strings.contains(r.stdout, tok), "bash missing %q", tok)
			}
			testing.expect(t, !strings.contains(r.stdout, "--merge-keys"), r.stdout)
			testing.expect(t, !strings.contains(r.stdout, "--patch|--merge-patch) if"), r.stdout)
		case "zsh":
			testing.expect(t, strings.has_prefix(r.stdout, "#compdef stury\n"), r.stdout)
			for tok in ([?]string{
				"--sql[", "--path-out=[", "--table", "_stury_schema_diff()",
				"_stury_from_formats()", "_stury_to_formats()", "compadd -a fmts",
				":format:_stury_from_formats", ":format:_stury_to_formats",
				"*--glob=", "*--arg[", "_stury()",
				`'\''all'\'' permits doc-count changes`,
				"--out-yaml-schema=[", ":dialect:(core json 1.1)",
				"in-band structured error envelopes",
			}) {
				testing.expectf(t, strings.contains(r.stdout, tok), "zsh missing %q", tok)
			}
			testing.expect(t, !strings.contains(r.stdout, "--arg=["), r.stdout)
			testing.expect(t, !strings.contains(r.stdout, `; 'all' permits doc-count changes`), r.stdout)
			// Verify every zsh flag spec line has no unescaped `'`.
			zit := r.stdout
			for line in strings.split_lines_iterator(&zit) {
				if (strings.has_prefix(line, "    '-") || strings.has_prefix(line, "    '*-")) && strings.has_suffix(line, "' \\") {
					inner := line[5:len(line) - 3]
					cleaned, owned := strings.replace_all(inner, `'\''`, "")
					testing.expectf(t, !strings.contains(cleaned, "'"), "unescaped single quote in zsh spec: %s", line)
					if owned { delete(cleaned) }
				}
			}
		case "fish":
			for tok in ([?]string{
				"complete -c stury", "-l sql", "-l path-out", "-l table",
				"and not __fish_seen_subcommand_from bash zsh fish",
				"check validate; and not __fish_seen_subcommand_from schema",
				`\'all\' permits doc-count changes`,
				`(\\\\.\\pipe\\<name>)`,
				"-l out-yaml-schema -x -a 'core json 1.1'",
				"in-band structured error envelopes",
				"__fish_seen_subcommand_from help; and not __fish_seen_subcommand_from check validate fmt edit diff inspect schema config serve completions sql jsonpath xpath css json jsonc json5 csv yaml xml html toml dotenv ini hcl cbor msgpack columnar sheet'",
			}) {
				testing.expectf(t, strings.contains(r.stdout, tok), "fish missing %q", tok)
			}
			testing.expect(t, !strings.contains(r.stdout, "set -l "), r.stdout)
			testing.expect(t, !strings.contains(r.stdout, `; 'all' permits doc-count changes`), r.stdout)
			// Verify every fish `-d '...'` description has no unescaped single quote inside.
			fit := r.stdout
			for line in strings.split_lines_iterator(&fit) {
				if idx := strings.index(line, " -d '"); idx >= 0 {
					testing.expectf(t, strings.has_suffix(line, "'"), "unterminated fish -d: %s", line)
					inner := line[idx + 5:len(line) - 1]
					for i := 0; i < len(inner); {
						if inner[i] == '\\' {
							testing.expectf(t, i + 1 < len(inner), "trailing backslash in fish -d: %s", line)
							i += 2
							continue
						}
						testing.expectf(t, inner[i] != '\'', "unescaped single quote in fish -d: %s", line)
						i += 1
					}
				}
			}
		}
	}

	// 2. `stury completions --help` prints usage and exits 0.
	expect_cli(t, {"completions", "--help"}, stdout_contains = "stury completions <bash|zsh|fish>")

	// 3. Missing, extra, unknown shell, or unrelated options exit 2 cleanly.
	for args in ([?][]string{
		{"completions"},
		{"completions", "powershell"},
		{"completions", "bash", "zsh"},
		{"completions", "--report", "sarif", "bash"},
		{"completions", "--compact-output", "bash"},
		{"completions", "-c", "zsh"},
	}) {
		r := invoke(args); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 2 && r.stderr != "", "args=%v code=%d stderr=%q", args, r.code, r.stderr)
	}
}

@(test)
help_topics_hidden_flags_and_flag_migrations :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 0. Concise `-h` is shorter than full `--help` and points to `stury --help`; `--help` lists `--path-out`.
	{
		rh := invoke({"-h"}); defer run_out_destroy(&rh)
		rfull := invoke({"--help"}); defer run_out_destroy(&rfull)
		testing.expect_value(t, rh.code, 0)
		testing.expect_value(t, rfull.code, 0)
		testing.expect(t, len(rh.stdout) < len(rfull.stdout), "expected -h to be more concise than --help")
		testing.expect(t, strings.contains(rh.stdout, "stury --help"), rh.stdout)
		testing.expect(t, strings.contains(rfull.stdout, "--path-out"), rfull.stdout)
	}

	// 1. Format & query help topics exit 0, carry only their own flags, and fit within 80 cols.
	Topic_Case :: struct {
		topic: string,
		want:  []string,
		forb:  []string,
	}
	for tc in ([?]Topic_Case{
		{"csv",      {"--delimiter"}, {"--xinclude", "--yaml-schema"}},
		{"yaml",     {"--yaml-schema", "--out-yaml-schema", "--encoding-lossy"}, {"--delimiter"}},
		{"xml",      {"--xinclude"}, {"--delimiter", "--xpath-ns"}},
		{"html",     {"--infer"}, {"--root"}},
		{"sheet",    {"--sheet", "--table", "--range", "--overwrite-formulas"}, {"--infer", "--encoding-lossy"}},
		{"parquet",  {"Parquet / Arrow"}, nil},
		{"xlsx",     {"XLSX / ODS"}, nil},
		{"json",     nil, nil},
		{"jsonc",    nil, nil},
		{"json5",    nil, nil},
		{"toml",     nil, nil},
		{"dotenv",   nil, nil},
		{"ini",      nil, nil},
		{"hcl",      nil, nil},
		{"cbor",     nil, nil},
		{"msgpack",  nil, nil},
		{"columnar", nil, nil},
		{"arrow",    nil, nil},
		{"ods",      nil, nil},
	}) {
		r := invoke({"help", tc.topic}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0 && len(r.stdout) > 20, "help %s code=%d err=%q", tc.topic, r.code, r.stderr)
		for w in tc.want { testing.expectf(t, strings.contains(r.stdout, w), "help %s missing %q", tc.topic, w) }
		for b in tc.forb { testing.expectf(t, !strings.contains(r.stdout, b), "help %s unexpectedly has %q", tc.topic, b) }
	}

	// Query language help topics match `--<topic> --help`, document `--path-out`, and stay <= 80 columns.
	for qt in ([4]struct{name, flag, needle: string}{
		{"sql",      "--sql",      "Usage: stury --sql"},
		{"jsonpath", "--jsonpath", "Usage: stury --jsonpath"},
		{"xpath",    "--xpath",    "Usage: stury --xpath"},
		{"css",      "--css",      "Usage: stury --css"},
	}) {
		r1 := invoke({"help", qt.name}); defer run_out_destroy(&r1)
		testing.expectf(t, r1.code == 0 && strings.contains(r1.stdout, qt.needle) && strings.contains(r1.stdout, "--path-out"), "help %s: %s", qt.name, r1.stderr)
		s := r1.stdout
		for line in strings.split_lines_iterator(&s) {
			testing.expectf(t, len(line) <= 80, "help %s line > 80 cols (%d): %q", qt.name, len(line), line)
		}
		r2 := invoke({qt.flag, "--help"}); defer run_out_destroy(&r2)
		testing.expectf(t, r2.code == 0 && r2.stdout == r1.stdout, "%s --help mismatch", qt.flag)
	}
	expect_cli(t, {"help", "xpth"}, want_code = 2, stderr_contains = `did you mean "xpath"?`)

	// 2. Subcommand help is grouped (not a flat dump) and lists expected flags.
	Sub_Help :: struct {
		args: []string,
		want: []string,
		forb: []string,
	}
	for sh in ([?]Sub_Help{
		{{"check", "--help"}, {"Tolerances:\n", "Checks/CI:\n", "--table"}, nil},
		{{"fmt", "--help"},   {"Modes:\n"}, nil},
		{{"edit", "--help"},  {"--edit-anchors", "--edit-docs", "--doc-where"}, nil},
		{{"diff", "--help"},  {"--emit-patch", "--emit-merge-patch"}, {"--patch", "--merge-patch"}},
	}) {
		r := invoke(sh.args); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		for w in sh.want { testing.expectf(t, strings.contains(r.stdout, w), "%v missing %q", sh.args, w) }
		for b in sh.forb { testing.expectf(t, !strings.contains(r.stdout, b), "%v unexpectedly has %q", sh.args, b) }
	}

	// 3. Hidden expert flags are absent from --help and every shell's completions, but still parse.
	{
		hidden := [?]string{"--binary", "--plan-out", "--plan-file", "--merge-keys"}
		r_help := invoke({"--help"}); defer run_out_destroy(&r_help)
		for tok in hidden {
			testing.expectf(t, !strings.contains(r_help.stdout, tok), "root help still lists hidden %s", tok)
		}
		for sh in ([3]string{"bash", "zsh", "fish"}) {
			r := invoke({"completions", sh}); defer run_out_destroy(&r)
			for tok in hidden {
				if sh == "bash" && (tok == "--plan-out" || tok == "--plan-file") {
					needle := strings.concatenate({tok, " "}, context.temp_allocator)
					needle_q := strings.concatenate({tok, "\""}, context.temp_allocator)
					testing.expectf(t, !strings.contains(r.stdout, needle) && !strings.contains(r.stdout, needle_q), "completions %s still offers hidden %s", sh, tok)
				} else {
					testing.expectf(t, !strings.contains(r.stdout, tok), "completions %s still lists hidden %s", sh, tok)
				}
			}
		}
		expect_cli(t, {"-b", "-c", ".a"}, stdin_text = `{"a":1}`, want_stdout = "1\n")
		expect_cli(t, {"--binary", "-c", ".a"}, stdin_text = `{"a":1}`, want_stdout = "1\n")
	}

	// 4. Removed spellings & invalid flag combinations fail with migration/flag guidance.
	{
		a_p := write_tmp_str(t, dir, "a.json", `{"a":1}`); defer delete(a_p)
		b_p := write_tmp_str(t, dir, "b.json", `{"a":2}`); defer delete(b_p)
		bad_cfg := write_tmp_str(t, dir, "badcfg.toml", "[defaults]\nmerge_keys = true\n"); defer delete(bad_cfg)
		cfg2 := write_tmp_str(t, dir, "cfg2.toml", "[check]\nreport = \"ndjson\"\n"); defer delete(cfg2)
		pf := write_tmp_str(t, dir, "patch.json", `[{"op":"replace","path":"/a","value":9}]`); defer delete(pf)
		patch_eq := strings.concatenate({"--patch=", pf}, context.temp_allocator)

		Mig_Case :: struct {
			args:  []string,
			stdin: Maybe(string),
			want:  string,
		}
		for mc in ([?]Mig_Case{
			{{"--merge-keys", "-c", "."}, "a: 1\n", "--from yaml:merge"},
			{{"diff", "--patch", a_p, b_p}, nil, "--emit-patch"},
			{{"diff", "--merge-patch", a_p, b_p}, nil, "--emit-merge-patch"},
			{{"diff", "--schema", a_p, b_p}, nil, "schema diff"},
			{{"--json", "."}, `{}`, "--report ndjson"},
			{{"check", "--explain"}, "{}\n", "--explain-config"},
			{{"fmt", "--explain"}, "{}\n", "--explain-config"},
			{{"--explain-config", "-c", "."}, "{}\n", "(use --explain for queries)"},
			{{"check", "--filter", ".a", "--schema", a_p, "--explain-config"}, nil, "--explain-config cannot be combined"},
			{{"check", "--explain-analyze"}, "{}\n", ""},
			{{"fmt", "--explain-analyze"}, "{}\n", ""},
			{{"config", "--check", "--config", bad_cfg}, nil, "merge_keys"},
			{{"schema", "--schema", a_p, "diff", a_p, b_p}, nil, "schema diff"},
			{{"diff", "--json", a_p, b_p}, nil, "--report ndjson"},
			{{"check", "--report", "ndjson"}, "{}\n", "--report ndjson only applies to diff"},
			{{"diff", "--emit-patch", "--emit-merge-patch", a_p, b_p}, nil, "mutually exclusive"},
			{{"diff", "--patc", a_p, b_p}, nil, "--emit-patch"},
			{{"config", "--check", "--config", cfg2}, nil, "/check/report"},
			{{"diff", patch_eq, a_p, b_p}, nil, "--emit-patch"},
			{{"diff", "--old-schema", a_p, a_p, b_p}, nil, "exactly one data file"},
			{{"diff", "--old-schema", a_p, "--new-schema", b_p, a_p}, nil, "no positional files"},
			{{"diff", "-s", "a.json", "b.json"}, nil, "-s/--slurp does not apply to diff"},
			{{"fmt", "--max-steps", "10", "a.json"}, nil, "--max-steps cannot be combined with fmt"},
			{{"inspect", "--slurp", "a.csv"}, nil, "-s/--slurp does not apply to inspect"},
			{{"edit", "--table", "users", "."}, `{"id":1}`, ""},
		}) {
			expect_cli(t, mc.args, stdin_text = mc.stdin, want_code = 2, stderr_contains = mc.want)
		}

		// Positive migration checks: `--from yaml:merge` schema check + `--patch` before `edit`.
		msch := write_tmp_str(t, dir, "mschema.yaml", "base: &base\n  a: {type: integer}\ntype: object\nproperties:\n  <<: *base\nrequired: [a]\nadditionalProperties: false\n"); defer delete(msch)
		good := write_tmp_str(t, dir, "good.yaml", "a: 1\n"); defer delete(good)
		bad := write_tmp_str(t, dir, "bad.yaml", "a: x\n"); defer delete(bad)
		expect_cli(t, {"check", "--from", "yaml:merge", "--schema", msch, good})
		expect_cli(t, {"check", "--from", "yaml:merge", "--schema", msch, bad}, want_code = 1, stderr_contains = "expected integer")
		expect_cli(t, {"--patch", pf, "edit", a_p}, stdout_contains = "9")
	}
}

@(test)
completion_format_words_are_unique :: proc(t: ^testing.T) {
	testkit.deadline(t)

	r := invoke({"completions", "zsh"}); defer run_out_destroy(&r)
	testing.expect_value(t, r.code, 0)

	arrays := 0
	it := r.stdout
	for raw in strings.split_lines_iterator(&it) {
		line := strings.trim_space(raw)
		if !strings.has_prefix(line, "local -a fmts=(") { continue }
		arrays += 1
		body := line[len("local -a fmts=("):]
		if strings.has_suffix(body, ")") { body = body[:len(body) - 1] }
		seen := make(map[string]bool, 64)
		defer delete(seen)
		for w in strings.split_iterator(&body, " ") {
			if w == "" { continue }
			testing.expectf(t, w not_in seen, "duplicate completion format word %q", w)
			seen[w] = true
		}
	}
	testing.expect_value(t, arrays, 2)
}
