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
			"jsonpath", "sql", "no-config",
			"arrow", "arrow:stream", "parquet",
			"xlsx", "ods", "sheet", "all-sheets",
		}) {
			testing.expectf(t, strings.contains(r.stdout, tok), "completions %s missing %q", sh, tok)
		}

		testing.expect(t, !strings.contains(r.stdout, "--alias-limit"), r.stdout)
		testing.expect(t, !strings.contains(r.stdout, "--path "), r.stdout)
		switch sh {
		case "bash":
			testing.expect(t, strings.contains(r.stdout, "_stury_completions()"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "--sql"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "__ltrim_colon_completions"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, `--schema) if [ "$subcmd" != "diff" ]`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, `--patch|--merge-patch) if [ "$subcmd" = "edit" ]`), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "complete -o default -F _stury_completions stury"), r.stdout)
		case "zsh":
			testing.expect(t, strings.has_prefix(r.stdout, "#compdef stury\n"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "--sql["), r.stdout)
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
		case "fish":
			testing.expect(t, strings.contains(r.stdout, "complete -c stury"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "-l sql"), r.stdout)
			testing.expect(t, !strings.contains(r.stdout, "set -l "), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "and not __fish_seen_subcommand_from bash zsh fish"), r.stdout)
			testing.expect(t, strings.contains(r.stdout, "check validate; and not __fish_seen_subcommand_from schema"), r.stdout)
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
