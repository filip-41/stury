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
			"edit-anchors", "edit-docs", "range",
			"with-attrs",
			"no-format",
		}) {
			testing.expectf(t, strings.contains(r.stdout, tok), "completions %s missing %q", sh, tok)
		}

		testing.expect(t, !strings.contains(r.stdout, "--alias-limit"), r.stdout)
		testing.expect(t, !strings.contains(r.stdout, "--path "), r.stdout)
		switch sh {
		case "bash":
			testing.expect(t, strings.contains(r.stdout, "_stury_completions()"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "--sql"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "--path-out"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "__ltrim_colon_completions"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, `--emit-patch`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "--patch") && strings.contains(r.stdout, "--merge-patch"), r.stdout)
			testing.expect(t, !strings.contains(r.stdout, `--merge-keys`), r.stdout)
			testing.expect(t, !strings.contains(r.stdout, `--patch|--merge-patch) if`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "complete -o default -F _stury_completions stury"), r.stdout)
		case "zsh":
			testing.expect(t, strings.has_prefix(r.stdout, "#compdef stury\n"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "--sql["), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "--path-out=["), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "_stury_schema_diff()"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "_stury_from_formats()"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "_stury_to_formats()"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "compadd -a fmts"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, ":format:_stury_from_formats"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, ":format:_stury_to_formats"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "*--glob="), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "*--arg["), r.stdout)
			testing.expect(t, !strings.contains(r.stdout, "--arg=["), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "_stury()"), r.stdout)
			// Verify zsh single-quote escaping on `--edit-docs` and `--stream-errors` description.
			testing.expect(t, strings.contains(r.stdout, `'\''all'\'' permits doc-count changes`), r.stdout)
			testing.expect(t, !strings.contains(r.stdout, `; 'all' permits doc-count changes`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "in-band structured error envelopes"), r.stdout)
			// Verify every zsh flag spec line (`    '--...' \` or `    '-...' \` or `    '*--...' \`) has no unescaped `'`.
			zit := r.stdout
			for line in strings.split_lines_iterator(&zit) {
				if (strings.has_prefix(line, "    '-") || strings.has_prefix(line, "    '*-")) && strings.has_suffix(line, "' \\") {
					inner := line[5:len(line) - 3]
					// Strip valid zsh single-quote escapes `'\''` and ensure no bare `'` remains.
					cleaned, owned := strings.replace_all(inner, `'\''`, "")
					testing.expectf(t, !strings.contains(cleaned, "'"), "unescaped single quote in zsh spec: %s", line)
					if owned { delete(cleaned) }
				}
			}
		case "fish":
			testing.expect(t, strings.contains(r.stdout, "complete -c stury"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "-l sql"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "-l path-out"), r.stdout)
			testing.expect(t, !strings.contains(r.stdout, "set -l "), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "and not __fish_seen_subcommand_from bash zsh fish"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "check validate; and not __fish_seen_subcommand_from schema"), r.stdout)
			// Verify fish escaping for `--edit-docs` single quotes and `--socket` backslashes (`\\.\pipe\`),
			// plus full help-topic guard and `--stream-errors` description.
			testing.expect(t, strings.contains(r.stdout, `\'all\' permits doc-count changes`), r.stdout)
			testing.expect(t, !strings.contains(r.stdout, `; 'all' permits doc-count changes`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, `(\\\\.\\pipe\\<name>)`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "in-band structured error envelopes"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "__fish_seen_subcommand_from help; and not __fish_seen_subcommand_from check validate fmt edit diff inspect schema config serve completions sql jsonpath xpath css json jsonc json5 csv yaml xml html toml dotenv ini hcl cbor msgpack columnar sheet'"), r.stdout)
			// Verify every fish `-d '...'` description has no unescaped single quote inside.
			fit := r.stdout
			for line in strings.split_lines_iterator(&fit) {
				if idx := strings.index(line, " -d '"); idx >= 0 {
					testing.expectf(t, strings.has_suffix(line, "'"), "unterminated fish -d: %s", line)
					inner := line[idx + 5:len(line) - 1]
					i := 0
					for i < len(inner) {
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
	{
		rh := invoke({"completions", "--help"}); defer run_out_destroy(&rh)
		testing.expect_value(t, rh.code, 0)
		testing.expect(t, strings.contains(rh.stdout, "stury completions <bash|zsh|fish>"), rh.stdout)
	}

	// 3. Missing, extra, unknown shell, or unrelated options exit 2 cleanly.
	{
		bad_cases := [?][]string{
			{"completions"},
			{"completions", "powershell"},
			{"completions", "bash", "zsh"},
			{"completions", "--report", "sarif", "bash"},
			{"completions", "--compact-output", "bash"},
			{"completions", "-c", "zsh"},
		}
		for args in bad_cases {
			r := invoke(args)
			testing.expectf(t, r.code == 2, "expected exit 2 for %v, got %d (stderr=%q)", args, r.code, r.stderr)
			testing.expectf(t, r.stderr != "", "expected stderr for %v", args)
			run_out_destroy(&r)
		}
	}
}

@(test)
help_topics_hidden_flags_and_flag_migrations :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Format help topics exit 0 and carry only their own format's flags.
	{
		r_csv := invoke({"help", "csv"}); defer run_out_destroy(&r_csv)
		testing.expect_value(t, r_csv.code, 0)
		testing.expect(t, strings.contains(r_csv.stdout, "--delimiter"), r_csv.stdout)
		testing.expect(t, !strings.contains(r_csv.stdout, "--xinclude"), r_csv.stdout)
		testing.expect(t, !strings.contains(r_csv.stdout, "--yaml-schema"), r_csv.stdout)

		r_yaml := invoke({"help", "yaml"}); defer run_out_destroy(&r_yaml)
		testing.expect_value(t, r_yaml.code, 0)
		testing.expect(t, strings.contains(r_yaml.stdout, "--yaml-schema"), r_yaml.stdout)
		testing.expect(t, !strings.contains(r_yaml.stdout, "--delimiter"), r_yaml.stdout)
			testing.expect(t, strings.contains(r_yaml.stdout, "--encoding-lossy"), r_yaml.stdout)

		r_xml := invoke({"help", "xml"}); defer run_out_destroy(&r_xml)
		testing.expect_value(t, r_xml.code, 0)
		testing.expect(t, strings.contains(r_xml.stdout, "--xinclude"), r_xml.stdout)
		testing.expect(t, !strings.contains(r_xml.stdout, "--delimiter"), r_xml.stdout)
			testing.expect(t, !strings.contains(r_xml.stdout, "--xpath-ns"), r_xml.stdout)

		r_html := invoke({"help", "html"}); defer run_out_destroy(&r_html)
		testing.expect_value(t, r_html.code, 0)
		testing.expect(t, strings.contains(r_html.stdout, "--infer"), r_html.stdout)
		testing.expect(t, !strings.contains(r_html.stdout, "--root"), r_html.stdout)

		r_sheet := invoke({"help", "sheet"}); defer run_out_destroy(&r_sheet)
		testing.expect_value(t, r_sheet.code, 0)
		testing.expect(t, strings.contains(r_sheet.stdout, "--sheet"), r_sheet.stdout)
		testing.expect(t, !strings.contains(r_sheet.stdout, "--infer"), r_sheet.stdout)
		testing.expect(t, !strings.contains(r_sheet.stdout, "--encoding-lossy"), r_sheet.stdout)

		for topic in ([?]string{"json", "html", "toml", "columnar", "sheet", "parquet", "arrow", "xlsx", "ods", "sql"}) {
			r := invoke({"help", topic}); defer run_out_destroy(&r)
			testing.expectf(t, r.code == 0, "help %s exited %d (stderr=%q)", topic, r.code, r.stderr)
		}

		r_pq := invoke({"help", "parquet"}); defer run_out_destroy(&r_pq)
		testing.expect_value(t, r_pq.code, 0)
		testing.expect(t, strings.contains(r_pq.stdout, "Parquet / Arrow"), r_pq.stdout)

		r_xlsx := invoke({"help", "xlsx"}); defer run_out_destroy(&r_xlsx)
		testing.expect_value(t, r_xlsx.code, 0)
		testing.expect(t, strings.contains(r_xlsx.stdout, "XLSX / ODS"), r_xlsx.stdout)
	}

	// 2. Subcommand help is grouped (not a flat dump) and lists the renamed diff flags.
	{
		r_check := invoke({"check", "--help"}); defer run_out_destroy(&r_check)
		testing.expect(t, strings.contains(r_check.stdout, "Tolerances:\n"), r_check.stdout)
		testing.expect(t, strings.contains(r_check.stdout, "Checks/CI:\n"), r_check.stdout)

		r_fmt := invoke({"fmt", "--help"}); defer run_out_destroy(&r_fmt)
		testing.expect(t, strings.contains(r_fmt.stdout, "Modes:\n"), r_fmt.stdout)

		r_diff := invoke({"diff", "--help"}); defer run_out_destroy(&r_diff)
		testing.expect(t, strings.contains(r_diff.stdout, "--emit-patch"), r_diff.stdout)
		testing.expect(t, strings.contains(r_diff.stdout, "--emit-merge-patch"), r_diff.stdout)
		testing.expect(t, !strings.contains(r_diff.stdout, "--patch"), r_diff.stdout)
		testing.expect(t, !strings.contains(r_diff.stdout, "--merge-patch"), r_diff.stdout)
	}

	// 3. Hidden expert flags are absent from --help and every shell's completions, but still parse.
	{
		r_help := invoke({"--help"}); defer run_out_destroy(&r_help)
		for tok in ([?]string{"--binary", "--plan-out", "--plan-file", "--merge-keys"}) {
			testing.expectf(t, !strings.contains(r_help.stdout, tok), "root help still lists hidden %s", tok)
		}
		for sh in ([3]string{"bash", "zsh", "fish"}) {
			r := invoke({"completions", sh}); defer run_out_destroy(&r)
			for tok in ([?]string{"--binary", "--plan-out", "--plan-file", "--merge-keys"}) {
				if sh == "bash" && (tok == "--plan-out" || tok == "--plan-file") {
					// Hidden plan flags may appear in bash word-skip patterns but are never offered as candidates.
					needle := strings.concatenate({tok, " "}, context.allocator); defer delete(needle)
					needle_q := strings.concatenate({tok, "\""}, context.allocator); defer delete(needle_q)
					testing.expectf(t, !strings.contains(r.stdout, needle) && !strings.contains(r.stdout, needle_q), "completions %s still offers hidden %s", sh, tok)
				} else {
					testing.expectf(t, !strings.contains(r.stdout, tok), "completions %s still lists hidden %s", sh, tok)
				}
			}
		}
		// -b is a parsed jq no-op (plan pinning is covered by the plan-out/plan-file suites in cli_test).
		rb := invoke_str({"-b", "-c", ".a"}, `{"a":1}`); defer run_out_destroy(&rb)
		testing.expect_value(t, rb.code, 0)
		testing.expect_value(t, rb.stdout, "1\n")

		rb_long := invoke_str({"--binary", "-c", ".a"}, `{"a":1}`); defer run_out_destroy(&rb_long)
		testing.expect_value(t, rb_long.code, 0)
		testing.expect_value(t, rb_long.stdout, "1\n")
	}

	// 4. Removed spellings fail with migration guidance naming the replacement.
	{
		a_p := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"a":1}`)); defer delete(a_p)
		b_p := write_tmp_file(t, dir, "b.json", transmute([]u8)string(`{"a":2}`)); defer delete(b_p)

		rmk := invoke_str({"--merge-keys", "-c", "."}, "a: 1\n"); defer run_out_destroy(&rmk)
		testing.expect_value(t, rmk.code, 2)
		testing.expect(t, strings.contains(rmk.stderr, "--from yaml:merge"), rmk.stderr)

		rp := invoke({"diff", "--patch", a_p, b_p}); defer run_out_destroy(&rp)
		testing.expect_value(t, rp.code, 2)
		testing.expect(t, strings.contains(rp.stderr, "--emit-patch"), rp.stderr)

		rmp := invoke({"diff", "--merge-patch", a_p, b_p}); defer run_out_destroy(&rmp)
		testing.expect_value(t, rmp.code, 2)
		testing.expect(t, strings.contains(rmp.stderr, "--emit-merge-patch"), rmp.stderr)

		rs := invoke({"diff", "--schema", a_p, b_p}); defer run_out_destroy(&rs)
		testing.expect_value(t, rs.code, 2)
		testing.expect(t, strings.contains(rs.stderr, "schema diff"), rs.stderr)

		rj := invoke_str({"--json", "."}, `{}`); defer run_out_destroy(&rj)
		testing.expect_value(t, rj.code, 2)
		testing.expect(t, strings.contains(rj.stderr, "--report ndjson"), rj.stderr)

		rex1 := invoke_str({"check", "--explain"}, "{}\n"); defer run_out_destroy(&rex1)
		testing.expect_value(t, rex1.code, 2)
		testing.expect(t, strings.contains(rex1.stderr, "--explain-config"), rex1.stderr)

		rex2 := invoke_str({"fmt", "--explain"}, "{}\n"); defer run_out_destroy(&rex2)
		testing.expect_value(t, rex2.code, 2)
		testing.expect(t, strings.contains(rex2.stderr, "--explain-config"), rex2.stderr)

		rex3 := invoke_str({"--explain-config", "-c", "."}, "{}\n"); defer run_out_destroy(&rex3)
		testing.expect_value(t, rex3.code, 2)
		testing.expect(t, strings.contains(rex3.stderr, "(use --explain for queries)"), rex3.stderr)

		rex4 := invoke({"check", "--filter", ".a", "--schema", a_p, "--explain-config"}); defer run_out_destroy(&rex4)
		testing.expect_value(t, rex4.code, 2)
		testing.expect(t, strings.contains(rex4.stderr, "--explain-config cannot be combined"), rex4.stderr)

		rea_chk := invoke_str({"check", "--explain-analyze"}, "{}\n"); defer run_out_destroy(&rea_chk)
		testing.expect_value(t, rea_chk.code, 2)
		rea_fmt := invoke_str({"fmt", "--explain-analyze"}, "{}\n"); defer run_out_destroy(&rea_fmt)
		testing.expect_value(t, rea_fmt.code, 2)
		for sh in ([3]string{"bash", "zsh", "fish"}) {
			rc := invoke({"completions", sh}); defer run_out_destroy(&rc)
			testing.expect_value(t, rc.code, 0)
			testing.expectf(t, strings.contains(rc.stdout, "explain-analyze"), "completions %s missing explain-analyze", sh)
		}

		bad_cfg := write_tmp_file(t, dir, "badcfg.toml", transmute([]u8)string("[defaults]\nmerge_keys = true\n")); defer delete(bad_cfg)
		r_cfg := invoke({"config", "--check", "--config", bad_cfg}); defer run_out_destroy(&r_cfg)
		testing.expect_value(t, r_cfg.code, 2)
		testing.expect(t, strings.contains(r_cfg.stderr, "merge_keys"), r_cfg.stderr)

		rsv := invoke({"schema", "--schema", a_p, "diff", a_p, b_p}); defer run_out_destroy(&rsv)
		testing.expect_value(t, rsv.code, 2)
		testing.expect(t, strings.contains(rsv.stderr, "schema diff"), rsv.stderr)

		rj2 := invoke({"diff", "--json", a_p, b_p}); defer run_out_destroy(&rj2)
		testing.expect_value(t, rj2.code, 2)
		testing.expect(t, strings.contains(rj2.stderr, "--report ndjson"), rj2.stderr)

		rnd_rej := invoke_str({"check", "--report", "ndjson"}, "{}\n"); defer run_out_destroy(&rnd_rej)
		testing.expect_value(t, rnd_rej.code, 2)
		testing.expect(t, strings.contains(rnd_rej.stderr, "--report ndjson only applies to diff"), rnd_rej.stderr)

		rmutex := invoke({"diff", "--emit-patch", "--emit-merge-patch", a_p, b_p}); defer run_out_destroy(&rmutex)
		testing.expect_value(t, rmutex.code, 2)
		testing.expect(t, strings.contains(rmutex.stderr, "mutually exclusive"), rmutex.stderr)

		rsug := invoke({"diff", "--patc", a_p, b_p}); defer run_out_destroy(&rsug)
		testing.expect_value(t, rsug.code, 2)
		testing.expect(t, strings.contains(rsug.stderr, "--emit-patch"), rsug.stderr)

		cfg2 := write_tmp_file(t, dir, "cfg2.toml", transmute([]u8)string("[check]\nreport = \"ndjson\"\n")); defer delete(cfg2)
		rcfg2 := invoke({"config", "--check", "--config", cfg2}); defer run_out_destroy(&rcfg2)
		testing.expect_value(t, rcfg2.code, 2)
		testing.expect(t, strings.contains(rcfg2.stderr, "/check/report"), rcfg2.stderr)

		msch := write_tmp_file(t, dir, "mschema.yaml", transmute([]u8)string("base: &base\n  a: {type: integer}\ntype: object\nproperties:\n  <<: *base\nrequired: [a]\nadditionalProperties: false\n")); defer delete(msch)
		good := write_tmp_file(t, dir, "good.yaml", transmute([]u8)string("a: 1\n")); defer delete(good)
		bad := write_tmp_file(t, dir, "bad.yaml", transmute([]u8)string("a: x\n")); defer delete(bad)
		rmerge_ok := invoke({"check", "--from", "yaml:merge", "--schema", msch, good}); defer run_out_destroy(&rmerge_ok)
		testing.expect_value(t, rmerge_ok.code, 0)
		rmerge_bad := invoke({"check", "--from", "yaml:merge", "--schema", msch, bad}); defer run_out_destroy(&rmerge_bad)
		testing.expect_value(t, rmerge_bad.code, 1)
		testing.expect(t, strings.contains(rmerge_bad.stderr, "expected integer"), rmerge_bad.stderr)

		pf := write_tmp_file(t, dir, "patch.json", transmute([]u8)string(`[{"op":"replace","path":"/a","value":9}]`)); defer delete(pf)
		r_pre := invoke({"--patch", pf, "edit", a_p}); defer run_out_destroy(&r_pre)
		testing.expect_value(t, r_pre.code, 0)
		testing.expect(t, strings.contains(r_pre.stdout, "9"), r_pre.stdout)

		patch_eq := strings.concatenate({"--patch=", pf}, context.allocator); defer delete(patch_eq)
		r_eq := invoke({"diff", patch_eq, a_p, b_p}); defer run_out_destroy(&r_eq)
		testing.expect_value(t, r_eq.code, 2)
		testing.expect(t, strings.contains(r_eq.stderr, "--emit-patch"), r_eq.stderr)

		rg1 := invoke({"diff", "--old-schema", a_p, a_p, b_p}); defer run_out_destroy(&rg1)
		testing.expect_value(t, rg1.code, 2)
		testing.expect(t, strings.contains(rg1.stderr, "exactly one data file"), rg1.stderr)

		rg2 := invoke({"diff", "--old-schema", a_p, "--new-schema", b_p, a_p}); defer run_out_destroy(&rg2)
		testing.expect_value(t, rg2.code, 2)
		testing.expect(t, strings.contains(rg2.stderr, "no positional files"), rg2.stderr)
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
