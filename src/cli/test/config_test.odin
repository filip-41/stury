package cli_tests

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:testkit"


@(test)
config_discovery_precedence_and_conflicts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	root := make_tmp_dir(t); defer drop_tmp_dir(root)

	// 1. Upward discovery finds `stury.toml` from nested subdir.
	repo := make_subdir(t, root, "repo"); defer delete(repo)
	git_dir := make_subdir(t, repo, ".git"); defer delete(git_dir)
	sub := make_subdir(t, repo, "a/b/c"); defer delete(sub)
	cfg_path := write_tmp_file(t, repo, "stury.toml", transmute([]u8)string("version = 1\n[defaults]\ndups = \"refuse\"\n")); defer delete(cfg_path)

	{
		r := invoke({"config"}, discover_config = true, config_cwd = sub); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "stury.toml"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "defaults.dups: refuse"), r.stdout)
	}

	// 2. `.stury.toml` is not auto-discovered (only `stury.toml`); explicit `--config` / `STURY_CONFIG` still loads it.
	dot_repo := make_subdir(t, root, "dot_repo"); defer delete(dot_repo)
	dot_sub := make_subdir(t, dot_repo, "sub"); defer delete(dot_sub)
	dot_cfg := write_tmp_file(t, dot_repo, ".stury.toml", transmute([]u8)string("[defaults]\nthreads = 2\n")); defer delete(dot_cfg)
	{
		r := invoke({"config"}, discover_config = true, config_cwd = dot_sub); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "config: none\n")
	}

	// 3. Discovery stops at `.git` (directory or file) and does NOT climb past it.
	outer := make_subdir(t, root, "outer"); defer delete(outer)
	outer_cfg := write_tmp_file(t, outer, "stury.toml", transmute([]u8)string("[defaults]\ndups = \"refuse\"\n")); defer delete(outer_cfg)
	inner := make_subdir(t, outer, "inner"); defer delete(inner)
	inner_git := write_tmp_file(t, inner, ".git", transmute([]u8)string("gitdir: /nowhere\n")); defer delete(inner_git)
	inner_sub := make_subdir(t, inner, "nested"); defer delete(inner_sub)
	{
		r := invoke({"config"}, discover_config = true, config_cwd = inner_sub); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "config: none\n")
	}

	// 4. Nearest config wins in monorepo (no implicit merging with parent).
	mono := make_subdir(t, root, "mono"); defer delete(mono)
	mono_cfg := write_tmp_file(t, mono, "stury.toml", transmute([]u8)string("[defaults]\ndups = \"refuse\"\nmax_depth = 50\n")); defer delete(mono_cfg)
	pkg := make_subdir(t, mono, "services/billing"); defer delete(pkg)
	pkg_cfg := write_tmp_file(t, pkg, "stury.toml", transmute([]u8)string("[defaults]\nthreads = 3\n")); defer delete(pkg_cfg)
	{
		r := invoke({"config"}, discover_config = true, config_cwd = pkg); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "billing/stury.toml"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "defaults.threads: 3"), r.stdout)
		testing.expect(t, !strings.contains(r.stdout, "defaults.dups:"), r.stdout)
	}

	// 5. Precedence: `--no-config` > `--config PATH` > `STURY_CONFIG` > upward discovery.
	{
		// STURY_CONFIG overrides upward discovery.
		r := invoke({"config"}, env_config = dot_cfg, discover_config = true, config_cwd = sub); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, ".stury.toml"), r.stdout)
	}
	{
		// --config overrides STURY_CONFIG.
		r := invoke({"config", "--config", cfg_path}, env_config = dot_cfg, discover_config = true, config_cwd = sub); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "repo/stury.toml"), r.stdout)
	}
	{
		// --no-config disables both discovery and STURY_CONFIG.
		r := invoke({"config", "--no-config"}, env_config = dot_cfg, discover_config = true, config_cwd = sub); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "config: none\n")
	}
	{
		// --config and --no-config are mutually exclusive.
		r := invoke({"config", "--config", cfg_path, "--no-config"}, discover_config = true, config_cwd = sub); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "mutually exclusive"), r.stderr)
	}
	{
		// Missing explicit --config exits 2.
		missing := join_path(t, root, "does-not-exist.toml"); defer delete(missing)
		r := invoke({"config", "--config", missing}, discover_config = true, config_cwd = sub); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "Could not open"), r.stderr)
	}
}

@(test)
config_validation_unknown_keys_and_semantics :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object"}`)); defer delete(sch)
	cfg_file := join_path(t, dir, "stury.toml"); defer delete(cfg_file)

	Case :: struct {
		name:    string,
		toml:    string,
		want_in: string,
	}
	bad_cases := [?]Case{
		{"typo in defaults", "[defaults]\nyaml_shcema = \"1.1\"\n", `did you mean "yaml_schema"`},
		{"typo at root", "[defalts]\ndups = \"refuse\"\n", `did you mean "defaults"`},
		{"typo in rule", "[[rules]]\nfiles = [\"*.json\"]\nschem = \"s.json\"\n", `did you mean "schema"`},
		{"enum typo", "[defaults]\ndups = \"refus\"\n", `did you mean "refuse"`},
		{"unsupported version", "version = 2\n", "unsupported config version"},
		{"empty rule files", "[[rules]]\nfiles = []\n", "must not be empty"},
		{"unknown format suggestion", "[[rules]]\nfiles = [\"*.yml\"]\nformat = \"yaaml\"\n", `did you mean "yaml"`},
		{"remote http schema", "[[rules]]\nfiles = [\"*.json\"]\nschema = \"https://example.com/s.json\"\n", "remote/catalog schemas are not enabled"},
		{"missing schema file", "[[rules]]\nfiles = [\"*.json\"]\nschema = \"nope.json\"\n", "not found"},
		{"non-dir schema_ref", "[check]\nschema_ref = \"s.json\"\n", "is not a directory"},
		{"unclosed glob class", "[files]\nexclude = [\"[abc\"]\n", "unclosed character class"},
		{"bad redact ptr", "[check]\nredact = [\"no_slash\"]\n", "RFC 6901"},
		{"bad redact tilde", "[check]\nredact = [\"/a~2b\"]\n", "RFC 6901"},
		{"tab + indent clash", "[fmt]\ntab = true\nindent = 4\n", "tab and indent"},
		{"compact + indent clash", "[fmt]\ncompact = true\nindent = 2\n", "compact cannot be combined"},
		{"rule format-family clash", "[[rules]]\nfiles = [\"*.json\"]\nformat = \"json\"\nyaml_schema = \"1.1\"\n", "applies only to YAML"},
		{"xml_arrays schema without schema", "[[rules]]\nfiles = [\"*.xml\"]\nxml_arrays = \"schema\"\n", "requires a schema binding"},
		{"duplicate key", "[defaults]\ndups = \"refuse\"\ndups = \"last\"\n", "Key defined twice"},
		{"removed report basic", "[check]\nreport = \"basic\"\n", "report"},
		{"removed report problem", "[check]\nreport = \"problem\"\n", "report"},
		{"removed filters section", "[[filters]]\nfiles = [\"*.jq\"]\nschema = \"s.json\"\n", "unknown key \"filters\""},
		{"filter rule missing schema", "[[rules]]\nfiles = [\"*.jq\"]\nlang = \"jq\"\n", "requires a non-empty schema"},
		{"filter rule empty schema", "[[rules]]\nfiles = [\"*.jq\"]\nlang = \"jq\"\nschema = \"\"\n", "requires a non-empty schema"},
		{"filter rule rejects write field", "[[rules]]\nfiles = [\"*.jq\"]\nlang = \"jq\"\nschema = \"s.json\"\nindent = 2\n", "cannot be used in a filter rule"},
		{"filter rule rejects sheet field", "[[rules]]\nfiles = [\"*.jq\"]\nlang = \"jq\"\nschema = \"s.json\"\nsheet = \"Sheet1\"\n", "cannot be used in a filter rule"},
		{"filter rule rejects check-only field", "[[rules]]\nfiles = [\"*.jq\"]\nlang = \"jq\"\nschema = \"s.json\"\nredact = [\"/a\"]\n", "cannot be used in a filter rule"},
		{"non-filter rule rejects slurp", "[[rules]]\nfiles = [\"*.json\"]\nslurp = true\n", "requires lang"},
		{"typo in fmt embedded field", "[fmt]\nsort_kys = true\n", `did you mean "sort_keys"`},
		{"typo in check embedded field", "[check]\nskip_bd = true\n", `did you mean "skip_bad"`},
	}

	for bc in bad_cases {
		err := os.write_entire_file(cfg_file, transmute([]u8)bc.toml)
		testing.expectf(t, err == nil, "%s: write failed", bc.name)
		r := invoke({"config", "--check"}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 2, "%s: expected exit 2, got %d (stderr=%q)", bc.name, r.code, r.stderr)
		testing.expectf(t, strings.contains(r.stderr, bc.want_in), "%s: expected %q in stderr=%q", bc.name, bc.want_in, r.stderr)
	}

	// Valid TOML 1.1 compact 1-line inline table array syntax parses and validates cleanly.
	compact_toml := "version = 1\nrules = [\n  { files = [\"*.json\"], schema = \"s.json\", dups = \"refuse\" },\n  { files = [\".eslintrc\"], format = \"jsonc\" },\n]\n"
	testing.expect_value(t, os.write_entire_file(cfg_file, transmute([]u8)compact_toml), nil)
	r := invoke({"config", "--check"}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
	testing.expectf(t, r.code == 0, "compact TOML 1.1 config failed: %q", r.stderr)
}

@(test)
config_rules_cascade_clear_and_extensionless :: proc(t: ^testing.T) {
	testkit.deadline(t)
	root := make_tmp_dir(t); defer drop_tmp_dir(root)
	repo := make_subdir(t, root, "repo"); defer delete(repo)
	schemas := make_subdir(t, repo, "schemas"); defer delete(schemas)
	k8s := make_subdir(t, repo, "k8s"); defer delete(k8s)
	k8s_prod := make_subdir(t, repo, "k8s/prod"); defer delete(k8s_prod)
	k8s_fix := make_subdir(t, repo, "k8s/fixtures"); defer delete(k8s_fix)
	vendor := make_subdir(t, repo, "vendor"); defer delete(vendor)

	sa := write_tmp_file(t, schemas, "base.json", transmute([]u8)string(`{"type":"object","required":["kind"]}`)); defer delete(sa)
	sb := write_tmp_file(t, schemas, "prod.json", transmute([]u8)string(`{"type":"object","required":["kind","replicas"]}`)); defer delete(sb)

	cfg_toml := `version = 1
[files]
exclude = ["vendor/**"]

[[rules]]
files = ["k8s/**/*.yaml"]
exclude = ["k8s/fixtures/**"]
schema = "schemas/base.json"
dups = "refuse"

[[rules]]
files = ["k8s/prod/*.yaml"]
schema = "schemas/prod.json"

[[rules]]
files = ["k8s/relaxed.yaml"]
schema = ""

[[rules]]
files = [".eslintrc"]
format = "jsonc"
`
	cfg := write_tmp_file(t, repo, "stury.toml", transmute([]u8)cfg_toml); defer delete(cfg)

	f_dev := write_tmp_file(t, k8s, "dev.yaml", transmute([]u8)string("kind: Service\n")); defer delete(f_dev)
	f_prod_bad := write_tmp_file(t, k8s_prod, "deploy.yaml", transmute([]u8)string("kind: Deployment\n")); defer delete(f_prod_bad)
	f_relaxed := write_tmp_file(t, k8s, "relaxed.yaml", transmute([]u8)string("anything: 1\n")); defer delete(f_relaxed)
	f_fixture := write_tmp_file(t, k8s_fix, "sample.yaml", transmute([]u8)string("no_kind: true\n")); defer delete(f_fixture)
	f_vendor_bad := write_tmp_file(t, vendor, "broken.json", transmute([]u8)string("{broken")); defer delete(f_vendor_bad)
	f_eslint := write_tmp_file(t, repo, ".eslintrc", transmute([]u8)string("// jsonc comment\n{\"root\": true,}\n")); defer delete(f_eslint)

	// 1. Walking repo skips `vendor/broken.json`, skips schema on `fixtures/` and `relaxed.yaml`, validates `.eslintrc` as jsonc,
	//    and catches missing `replicas` on `k8s/prod/deploy.yaml` via rule #2 override.
	{
		r := invoke({"check", repo}, discover_config = true, config_cwd = repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "deploy.yaml"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "replicas"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "relaxed.yaml"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "sample.yaml"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "broken.json"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, ".eslintrc"), r.stderr)
	}

	// 2. Fix prod file; verify rule #2 inherits `dups = "refuse"` from rule #1.
	testing.expect_value(t, os.write_entire_file(f_prod_bad, transmute([]u8)string("kind: Deployment\nreplicas: 2\nreplicas: 3\n")), nil)
	{
		r := invoke({"check", f_prod_bad}, discover_config = true, config_cwd = repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "duplicate") || strings.contains(r.stderr, "Duplicate"), r.stderr)
	}

	// 3. Fix duplicate key -> whole repo passes cleanly, including extensionless `.eslintrc`!
	testing.expect_value(t, os.write_entire_file(f_prod_bad, transmute([]u8)string("kind: Deployment\nreplicas: 2\n")), nil)
	{
		r := invoke({"check", "--explain-config", repo}, discover_config = true, config_cwd = repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, ".eslintrc: format=jsonc"), r.stderr)
		testing.expect(t, strings.contains(r.stderr, "(rules #1, #2)"), r.stderr)
	}

	// 4. Explicitly named excluded file (`vendor/broken.json`) is still checked (not skipped by `[files].exclude`).
	{
		r := invoke({"check", f_vendor_bad}, discover_config = true, config_cwd = repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
	}

	// 5. Files outside `config_dir`: auto-discovered config does NOT apply `[[rules]]`, while explicit `--config` applies unanchored rules.
	ext_dir := make_subdir(t, root, "external"); defer delete(ext_dir)
	ext_file := write_tmp_file(t, ext_dir, "other.yaml", transmute([]u8)string("no_kind: 1\n")); defer delete(ext_file)
	unanchored_cfg := write_tmp_file(t, repo, "shared.toml", transmute([]u8)string("[[rules]]\nfiles = [\"*.yaml\"]\nschema = \"schemas/base.json\"\n")); defer delete(unanchored_cfg)
	{
		r1 := invoke({"check", ext_file}, discover_config = true, config_cwd = repo); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 0)
		r2 := invoke({"check", "--config", unanchored_cfg, ext_file}, discover_config = true, config_cwd = ext_dir); defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 1)
		testing.expect(t, strings.contains(r2.stderr, "kind"), r2.stderr)
	}
}

@(test)
config_precedence_cli_over_rule_over_section :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	lib_dir := make_subdir(t, dir, "jqlib"); defer delete(lib_dir)
	mod := write_tmp_file(t, lib_dir, "helpers.jq", transmute([]u8)string("def twice: . * 2;\n")); defer delete(mod)

	sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{
		"type": "object",
		"properties": {
			"secret": {"type": "integer"},
			"token": {"type": "integer"}
		}
	}`)); defer delete(sch)
	cli_sch := write_tmp_file(t, dir, "cli.json", transmute([]u8)string(`{"type":"object"}`)); defer delete(cli_sch)

	cfg_toml := `[defaults]
dups = "refuse"
lib_dirs = ["jqlib"]

[check]
redact = ["/secret"]

[fmt]
indent = 4
sort_keys = true

[[rules]]
files = ["data.json"]
schema = "s.json"
redact = ["/token"]
`
	cfg := write_tmp_file(t, dir, "stury.toml", transmute([]u8)cfg_toml); defer delete(cfg)
	plain := write_tmp_file(t, dir, "plain.json", transmute([]u8)string("{\"b\":1,\"a\":2}\n")); defer delete(plain)
	red_file := write_tmp_file(t, dir, "data.json", transmute([]u8)string("{\"secret\":\"TOPSECRET\",\"token\":\"TOKVAL\"}\n")); defer delete(red_file)

	// 1. Redact unions `[check].redact` + `[[rules]].redact`.
	{
		r := invoke({"check", "--report", "json", red_file}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, !strings.contains(r.stdout, "TOPSECRET"), r.stdout)
		testing.expect(t, !strings.contains(r.stdout, "TOKVAL"), r.stdout)
	}

	// 2. CLI `--schema` overrides rule `schema`.
	{
		r := invoke({"check", "--schema", cli_sch, red_file}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}

	// 3. CLI `--dups last` overrides `[defaults].dups = "refuse"`.
	dup_file := write_tmp_file(t, dir, "dup.json", transmute([]u8)string("{\"a\":1,\"a\":2}\n")); defer delete(dup_file)
	{
		r_cfg := invoke({"check", dup_file}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_cfg)
		testing.expect_value(t, r_cfg.code, 5)
		r_cli := invoke({"check", "--dups", "last", dup_file}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_cli)
		testing.expect_value(t, r_cli.code, 0)
	}

	// 4. `[fmt]` indent=4 + sort_keys=true applies to `stury fmt`, does NOT affect plain `stury '.'`, and CLI `-c` / `--tab` / `--indent 2` override `[fmt]`.
	{
		r_fmt := invoke({"fmt", plain}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_fmt)
		testing.expect_value(t, r_fmt.code, 0)
		testing.expect_value(t, r_fmt.stdout, "{\n    \"a\": 2,\n    \"b\": 1\n}\n")

		r_cli_c := invoke({"fmt", "-c", plain}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_cli_c)
		testing.expect_value(t, r_cli_c.code, 0)
		testing.expect_value(t, r_cli_c.stdout, "{\"a\":2,\"b\":1}\n")

		r_cli_tab := invoke({"fmt", "--tab", plain}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_cli_tab)
		testing.expect_value(t, r_cli_tab.code, 0)
		testing.expect_value(t, r_cli_tab.stdout, "{\n\t\"a\": 2,\n\t\"b\": 1\n}\n")

		// Plain query keeps standard jq indent=2 & original key order (`b` before `a`).
		r_q := invoke({".", plain}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_q)
		testing.expect_value(t, r_q.code, 0)
		testing.expect_value(t, r_q.stdout, "{\n  \"b\": 1,\n  \"a\": 2\n}\n")
	}

	// 5. `[defaults].lib_dirs` loads jq module relative to `config_dir`.
	{
		r := invoke({"-n", `include "helpers"; 21 | twice`}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "42\n")
	}
}

@(test)
config_filters_ci_report_baseline_and_root_anchoring :: proc(t: ^testing.T) {
	testkit.deadline(t)
	repo := make_tmp_dir(t); defer drop_tmp_dir(repo)
	ci_dir := make_subdir(t, repo, ".ci"); defer delete(ci_dir)
	schemas := make_subdir(t, repo, "schemas"); defer delete(schemas)
	data_dir := make_subdir(t, repo, "sub/data"); defer delete(data_dir)
	queries := make_subdir(t, repo, "queries"); defer delete(queries)

	sch := write_tmp_file(t, schemas, "event.json", transmute([]u8)string(`{
		"type": "object",
		"required": ["id", "name"],
		"properties": {
			"id": {"type": "integer"},
			"name": {"type": "string"}
		},
		"additionalProperties": false
	}`)); defer delete(sch)

	cfg_toml := `version = 1

[check]
baseline = ".ci/stury-baseline.json"

[[rules]]
files = ["sub/data/*.json"]
schema = "schemas/event.json"

[[rules]]
files = ["queries/*.jq"]
schema = "schemas/event.json"
lang = "jq"

[[rules]]
files = ["queries/*.jsonpath"]
schema = "schemas/event.json"
lang = "jsonpath"
`
	cfg := write_tmp_file(t, repo, "stury.toml", transmute([]u8)cfg_toml); defer delete(cfg)
	bad_data := write_tmp_file(t, data_dir, "ev.json", transmute([]u8)string(`{"id":"oops","name":"ok"}` + "\n")); defer delete(bad_data)
	good_jq := write_tmp_file(t, queries, "good.jq", transmute([]u8)string(".name\n")); defer delete(good_jq)
	bad_jq := write_tmp_file(t, queries, "bad.jq", transmute([]u8)string(".nam\n")); defer delete(bad_jq)
	good_jp := write_tmp_file(t, queries, "good.jsonpath", transmute([]u8)string("$.id\n")); defer delete(good_jp)
	bl_path := join_path(t, ci_dir, "stury-baseline.json"); defer delete(bl_path)

	// 1. `--update-baseline` records BOTH data-file and filter-rule findings anchored to `config_dir` (NOT `.ci/`).
	{
		r := invoke({"check", "--update-baseline", bl_path, repo}, discover_config = true, config_cwd = repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "2 entries"), r.stderr)

		raw, rerr := os.read_entire_file(bl_path, context.allocator)
		testing.expect_value(t, rerr, nil)
		defer delete(raw)
		txt := string(raw)
		testing.expect(t, strings.contains(txt, `"sub/data/ev.json"`), txt)
		testing.expect(t, strings.contains(txt, `"queries/bad.jq"`), txt)
		testing.expect(t, !strings.contains(txt, `"../`), txt)
	}

	// 2. Subsequent `stury check` uses `[check].baseline` and suppresses both baselined findings -> exit 0.
	{
		r := invoke({"check", repo}, discover_config = true, config_cwd = repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "2 baselined, 0 new"), r.stderr)
	}

	// 3. `--no-baseline` bypasses `[check].baseline` while keeping data and filter `[[rules]]` active -> exit 1!
	{
		r := invoke({"check", "--no-baseline", "--report", "sarif", repo}, discover_config = true, config_cwd = repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, `"sub/data/ev.json"`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"queries/bad.jq"`), r.stdout)
	}

	// 4. Running SARIF from subdirectory still anchors URI to `config_dir` (`sub/data/ev.json`).
	{
		r := invoke({"check", "--no-baseline", "--report", "sarif", bad_data}, discover_config = true, config_cwd = data_dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, `"sub/data/ev.json"`), r.stdout)
	}

	// 5. `--baseline-root` explicitly overrides `base_dir` outside config.
	{
		r := invoke({"check", "--no-config", "--schema", sch, "--baseline-root", repo, "--report", "sarif", bad_data}, discover_config = true, config_cwd = data_dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, `"sub/data/ev.json"`), r.stdout)
	}
	{
		bad_root := join_path(t, repo, "no-such-dir"); defer delete(bad_root)
		r := invoke({"check", "--no-config", "--baseline-root", bad_root, bad_data}, discover_config = true, config_cwd = data_dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "is not a directory"), r.stderr)
	}
}

@(test)
config_no_arg_walk_stdin_and_fmt_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object","required":["ok"]}`)); defer delete(sch)
	cfg := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string("[fmt]\nindent = 2\n[[rules]]\nfiles = [\"*.json\"]\nexclude = [\"s.json\"]\nschema = \"s.json\"\n")); defer delete(cfg)
	f := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"ok":true}` + "\n")); defer delete(f)

	// 1. Config loaded + stdin TTY (even when stdout is redirected, i.e. stdout_tty=false!) -> auto-walks `.`.
	{
		r := invoke({"check", "--report", "json"}, stdout_tty = false, stdin_tty = true, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, `"diagnostics": []`), r.stdout)
	}

	// 2. Config loaded + stdin `/dev/null` (CI runners) -> auto-walks `.` for `check`, `fmt --check`, and `fmt --diff`.
	{
		r_chk := invoke({"check"}, stdin_null = true, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_chk)
		testing.expect_value(t, r_chk.code, 0)

		r_fmt_chk := invoke({"fmt", "--check"}, stdin_null = true, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_fmt_chk)
		testing.expect_value(t, r_fmt_chk.code, 1)
		testing.expect(t, strings.contains(r_fmt_chk.stderr, "a.json"), r_fmt_chk.stderr)

		r_fmt_diff := invoke({"fmt", "--diff"}, stdin_null = true, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_fmt_diff)
		testing.expect_value(t, r_fmt_diff.code, 0)
		testing.expect(t, strings.contains(r_fmt_diff.stdout, "--- "), r_fmt_diff.stdout)
	}

	// 3. Config loaded + piped stdin (`Stdin_Kind.Stream`) -> still validates stdin!
	{
		r_ok := invoke({"check"}, stdin_bytes = transmute([]u8)string(`{"x":1}`), discover_config = true, config_cwd = dir); defer run_out_destroy(&r_ok)
		testing.expect_value(t, r_ok.code, 0)

		r_empty := invoke({"check"}, stdin_bytes = transmute([]u8)string(""), discover_config = true, config_cwd = dir); defer run_out_destroy(&r_empty)
		testing.expect_value(t, r_empty.code, 5)
		testing.expect(t, strings.contains(r_empty.stderr, "hint: pass '.'"), r_empty.stderr)
	}

	// 4. `stury fmt -i` with no args MUST still exit 2 for safety even with config + TTY/null stdin.
	{
		r1 := invoke({"fmt", "-i"}, stdin_tty = true, discover_config = true, config_cwd = dir); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 2)
		testing.expect(t, strings.contains(r1.stderr, "--in-place requires at least one file"), r1.stderr)

		r2 := invoke({"fmt", "-i"}, stdin_null = true, discover_config = true, config_cwd = dir); defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 2)
	}

	// 5. Without config + TTY stdin & stdout -> `stury fmt --check` prints help and exits 2.
	no_cfg_dir := make_tmp_dir(t); defer drop_tmp_dir(no_cfg_dir)
	{
		r := invoke({"fmt", "--check"}, stdout_tty = true, stdin_tty = true, discover_config = true, config_cwd = no_cfg_dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "Usage: stury fmt"), r.stderr)
	}
}

@(test)
config_subcommand_explain_and_schema_parity :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object"}`)); defer delete(sch)
	cfg := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string("version = 1\n[defaults]\ndups = \"refuse\"\n[fmt]\nindent = 4\n[[rules]]\nfiles = [\"a.json\"]\nschema = \"s.json\"\n")); defer delete(cfg)
	f := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"a":1}` + "\n")); defer delete(f)

	// 1. `stury config --to json` emits valid JSON with expected fields; non-json `--to` and removed `--json` exit 2.
	{
		r := invoke({"config", "--to", "json"}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		doc, berr := engine.build(transmute([]u8)r.stdout, engine.spec_of_id(.Json), {}, context.allocator)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		testing.expect(t, strings.contains(r.stdout, `"loaded": true`), r.stdout)

		r_yaml := invoke({"config", "--to", "yaml"}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_yaml)
		testing.expect_value(t, r_yaml.code, 2)

		r_old := invoke({"config", "--json"}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_old)
		testing.expect_value(t, r_old.code, 2)
	}

	// 2. `stury config --check` returns 0 on valid config, 2 when no config, invalid baseline, or invalid flags/args.
	{
		Case :: struct { args: []string, want: int }
		for tc in ([?]Case{
			{{"config", "--check"}, 0},
			{{"config", "--check", "--no-config"}, 2},
			{{"config", "extra.toml"}, 2},
			{{"config", "-c"}, 2},
		}) { expect_cli(t, tc.args, want_code = tc.want, discover_config = true, config_cwd = dir) }
		bad_bl := write_tmp_file(t, dir, "bad_bl.json", transmute([]u8)string("{not json")); defer delete(bad_bl)
		bad_cfg := write_tmp_file(t, dir, "bad_bl.toml", transmute([]u8)string("version = 1\n[check]\nbaseline = \"bad_bl.json\"\n")); defer delete(bad_cfg)
		expect_cli(t, {"config", "--check", "--config", bad_cfg}, want_code = 2, stderr_contains = "invalid baseline")
	}

	// 3. `stury fmt --explain-config` and `stury --explain` print config header when active.
	{
		r_fmt := invoke({"fmt", "--explain-config", f}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_fmt)
		testing.expect_value(t, r_fmt.code, 0)
		testing.expect(t, strings.contains(r_fmt.stderr, "config: "), r_fmt.stderr)
		testing.expect(t, strings.contains(r_fmt.stderr, "indent=4"), r_fmt.stderr)
		testing.expect(t, strings.contains(r_fmt.stderr, "(rules #1)"), r_fmt.stderr)

		r_q := invoke({"--explain", ".", f}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_q)
		testing.expect_value(t, r_q.code, 0)
		testing.expect(t, strings.contains(r_q.stderr, "config: "), r_q.stderr)

		r_q_nocfg := invoke({"--explain", "--no-config", ".", f}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_q_nocfg)
		testing.expect_value(t, r_q_nocfg.code, 0)
		testing.expect(t, !strings.contains(r_q_nocfg.stderr, "config: "), r_q_nocfg.stderr)
	}

	// 4. Parity test: `docs/schemas/stury.schema.json` stays byte-identical to `stury config schema`.
	{
		r_sc := invoke({"config", "schema"}); defer run_out_destroy(&r_sc)
		testing.expect_value(t, r_sc.code, 0)

		schema_file, jerr := filepath.join({#directory, "..", "..", "..", "docs", "schemas", "stury.schema.json"}, context.allocator)
		testing.expect_value(t, jerr, nil)
		defer delete(schema_file)

		committed, rerr := os.read_entire_file(schema_file, context.allocator)
		testing.expectf(t, rerr == nil, "could not read %s: %v", schema_file, rerr)
		defer delete(committed)

		committed_lf, was_alloc := strings.replace_all(string(committed), "\r\n", "\n", context.allocator)
		defer if was_alloc { delete(committed_lf) }

		testing.expect(t, r_sc.stdout == committed_lf, "docs/schemas/stury.schema.json is out of sync with `stury config schema`")
	}
}

@(test)
config_defaults_families_and_anchored_exclude :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	vendor := make_subdir(t, dir, "vendor"); defer delete(vendor)
	sub_vendor := make_subdir(t, dir, "sub/vendor"); defer delete(sub_vendor)

	cfg := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string(
		"version = 1\n" +
		"[files]\n" +
		"exclude = [\"vendor/**\"]\n" +
		"[defaults]\n" +
		"yaml_schema = \"1.1\"\n" +
		"expansion_limit = 64\n" +
		"xml_arrays = \"always\"\n" +
		"delimiter = \";\"\n" +
		"no_header = false\n" +
		"ragged = true\n",
	)); defer delete(cfg)

	ok_f := write_tmp_file(t, dir, "ok.json", transmute([]u8)string(`{"ok":true}` + "\n")); defer delete(ok_f)
	v_bad := write_tmp_file(t, vendor, "bad.json", transmute([]u8)string("{broken")); defer delete(v_bad)

	// 1. YAML/XML/DSV [defaults] must not fail a JSON-only directory walk, and anchored `vendor/**` skips top-level `vendor/`.
	{
		r := invoke({"check", dir}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}

	// 2. Explicit CLI `--yaml-schema` on a JSON-only directory walk still fails with exit 2.
	{
		r := invoke({"check", "--yaml-schema", "1.1", dir}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--yaml-schema applies to YAML input"), r.stderr)
	}

	// 3. Anchored `[files].exclude = ["vendor/**"]` must NOT skip nested `sub/vendor/bad.json`.
	sv_bad := write_tmp_file(t, sub_vendor, "bad.json", transmute([]u8)string("{broken")); defer delete(sv_bad)
	{
		r := invoke({"check", dir}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "sub"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, v_bad), r.stderr)
	}
}

@(test)
config_schema_check_non_json_and_stdin_schema_reuse :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}`)); defer delete(sch)
	y_ok := write_tmp_file(t, dir, "ok.yaml", transmute([]u8)string("id: 42\n")); defer delete(y_ok)
	y_bad := write_tmp_file(t, dir, "bad.yaml", transmute([]u8)string("id: nope\n")); defer delete(y_bad)

	// 1. `stury schema check --from yaml` must not override the JSON schema's format.
	{
		r_ok := invoke({"check", "--no-config", "--from", "yaml", "--schema", sch, y_ok}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_ok)
		testing.expect_value(t, r_ok.code, 0)

		r_bad := invoke({"check", "--no-config", "--from", "yaml", "--schema", sch, y_bad}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_bad)
		testing.expect_value(t, r_bad.code, 1)
	}

	// 2. `--schema -` with multiple files and rule overrides reuses the pre-compiled stdin schema.
	cfg := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string(
		"version = 1\n" +
		"[[rules]]\n" +
		"files = [\"b.json\"]\n" +
		"format_assert = true\n",
	)); defer delete(cfg)
	f_a := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"id":1}`)); defer delete(f_a)
	f_b := write_tmp_file(t, dir, "b.json", transmute([]u8)string(`{"id":"bad"}`)); defer delete(f_b)
	{
		stdin_sch := `{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}`
		r := invoke({"check", "--schema", "-", f_a, f_b}, stdin_bytes = transmute([]u8)stdin_sch, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "b.json"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "a.json"), r.stderr)
	}

	// 3. Case-insensitive remote `HTTP://` URI is refused.
	bad_cfg := write_tmp_file(t, dir, "remote.toml", transmute([]u8)string(
		"version = 1\n" +
		"[[rules]]\n" +
		"files = [\"*.json\"]\n" +
		"schema = \"HTTP://example.com/package.json\"\n",
	)); defer delete(bad_cfg)
	{
		r := invoke({"config", "--check", "--config", bad_cfg}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "remote/catalog schemas are not enabled"), r.stderr)
	}
}

@(test)
config_dsv_defaults_and_filter_precedence :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sch_a := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"type":"object","properties":{"alpha":{"type":"integer"}},"additionalProperties":false}`)); defer delete(sch_a)
	sch_b := write_tmp_file(t, dir, "b.json", transmute([]u8)string(`{"type":"object","properties":{"beta":{"type":"integer"}},"additionalProperties":false}`)); defer delete(sch_b)
	data_f := write_tmp_file(t, dir, "data.json", transmute([]u8)string(`{"alpha":1}` + "\n")); defer delete(data_f)
	flt_f := write_tmp_file(t, dir, "q.jq", transmute([]u8)string(".beta\n")); defer delete(flt_f)

	cfg := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string(
		"version = 1\n" +
		"[defaults]\n" +
		"delimiter = \";\"\n" +
		"no_header = false\n" +
		"ragged = true\n" +
		"[[rules]]\n" +
		"files = [\"**/*\"]\n" +
		"schema = \"a.json\"\n" +
		"lang = \"jq\"\n" +
		"[[rules]]\n" +
		"files = [\"*.jq\"]\n" +
		"schema = \"b.json\"\n" +
		"lang = \"jq\"\n",
	)); defer delete(cfg)

	// 1. DSV [defaults] do not force JSON `check --filter` into tabular `cells` mode.
	{
		r_ok := invoke({"check", "--filter", ".alpha", "--schema", sch_a}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_ok)
		testing.expect_value(t, r_ok.code, 0)

		r_bad := invoke({"check", "--filter", ".typo", "--schema", sch_a}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_bad)
		testing.expect_value(t, r_bad.code, 1)
	}

	// 2. Walked filter `[[rules]]` skips recognized `.json` data files (no double-processing) and uses last-match-wins (`b.json`).
	{
		r := invoke({"check", dir}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}
	{
		r_exp := invoke({"check", "--explain-config", dir}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_exp)
		testing.expect_value(t, r_exp.code, 0)
		testing.expect(t, strings.contains(r_exp.stderr, "filter lang="), r_exp.stderr)
	}

	// 3. Explicit CLI `--schema` overrides filter rule `schema` during `check`.
	{
		r := invoke({"check", "--schema", sch_a, flt_f}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "beta"), r.stderr)
	}

	// 4. Explicit CLI `-s` (slurp) overrides filter rule input mode.
	arr_flt := write_tmp_file(t, dir, "slurp.jq", transmute([]u8)string(".[0].beta\n")); defer delete(arr_flt)
	{
		r_no_s := invoke({"check", arr_flt}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_no_s)
		testing.expect_value(t, r_no_s.code, 1)

		r_s := invoke({"check", "-s", arr_flt}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_s)
		testing.expect_value(t, r_s.code, 0)
	}
}

@(test)
config_xml_schema_query_and_fmt_behavior :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	xml_sch := write_tmp_file(t, dir, "xml.schema.json", transmute([]u8)string(
		`{"type":"object","properties":{"root":{"type":"object","properties":{"item":{"type":"array","items":{"type":"string"}}}}}}`,
	)); defer delete(xml_sch)
	strict_sch := write_tmp_file(t, dir, "strict.schema.json", transmute([]u8)string(
		`{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}`,
	)); defer delete(strict_sch)

	cfg := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string(
		"version = 1\n" +
		"[[rules]]\n" +
		"files = [\"*.xml\"]\n" +
		"xml_arrays = \"schema\"\n" +
		"schema = \"xml.schema.json\"\n" +
		"[[rules]]\n" +
		"files = [\"*.json\"]\n" +
		"schema = \"strict.schema.json\"\n" +
		"tab = true\n" +
		"[[rules]]\n" +
		"files = [\"spaces.json\"]\n" +
		"tab = false\n",
	)); defer delete(cfg)

	xml_f := write_tmp_file(t, dir, "doc.xml", transmute([]u8)string("<root><item>one</item></root>\n")); defer delete(xml_f)
	bad_json := write_tmp_file(t, dir, "spaces.json", transmute([]u8)string("{\n  \"other\": 1\n}\n")); defer delete(bad_json)

	// 1. `stury` query honors `[[rules]]` `xml_arrays = "schema"` + `schema`.
	{
		r := invoke({"-c", ".root.item | type", xml_f}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "\"array\"\n")
	}

	// 2. `stury fmt` uses `[[rules]].schema` for XML `xml_arrays = "schema"` conversion.
	{
		r := invoke({"fmt", "--to", "json", "-c", xml_f}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\"root\":{\"item\":[\"one\"]}}\n")
	}

	// 3. `stury fmt --check` does NOT enforce `[[rules]].schema` unless CLI `--schema` is passed,
	//    and `tab = false` in a later rule overrides `tab = true` back to 2 spaces.
	{
		r_chk := invoke({"fmt", "--check", bad_json}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_chk)
		testing.expect_value(t, r_chk.code, 0)

		r_fmt := invoke({"fmt", bad_json}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_fmt)
		testing.expect_value(t, r_fmt.code, 0)
		testing.expect_value(t, r_fmt.stdout, "{\n  \"other\": 1\n}\n")

		r_cli_sch := invoke({"fmt", "--check", "--schema", strict_sch, bad_json}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_cli_sch)
		testing.expect_value(t, r_cli_sch.code, 1)
	}
}

@(test)
config_skip_bad_edit_patch_and_cli_surface :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	cfg := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string(
		"version = 1\n" +
		"[defaults]\n" +
		"delimiter = \";\"\n" +
		"no_header = true\n" +
		"[check]\n" +
		"max_errors = 5\n" +
		"[fmt]\n" +
		"indent = 2\n" +
		"out_delimiter = \"|\"\n" +
		"crlf = true\n" +
		"[[rules]]\n" +
		"files = [\"*.ndjson\"]\n" +
		"skip_bad = true\n" +
		"[[rules]]\n" +
		"files = [\"target.yaml\"]\n" +
		"indent = 4\n",
	)); defer delete(cfg)

	nd := write_tmp_file(t, dir, "data.ndjson", transmute([]u8)string("{\"id\":1}\n{broken\n{\"id\":2}\n")); defer delete(nd)
	tgt := write_tmp_file(t, dir, "target.yaml", transmute([]u8)string("a: 1\n")); defer delete(tgt)
	patch := write_tmp_file(t, dir, "patch.json", transmute([]u8)string(`{"b":2}` + "\n")); defer delete(patch)

	// 1. Per-rule `skip_bad = true` prints skipped count in both `check` and query mode.
	{
		r_chk := invoke({"check", nd}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_chk)
		testing.expect_value(t, r_chk.code, 5)
		testing.expect(t, strings.contains(r_chk.stderr, "1 bad record skipped"), r_chk.stderr)

		r_q := invoke({"-c", ".id", nd}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_q)
		testing.expect_value(t, r_q.code, 5)
		testing.expect_value(t, r_q.stdout, "1\n2\n")
		testing.expect(t, strings.contains(r_q.stderr, "1 bad record skipped"), r_q.stderr)
	}

	// 2. `stury edit --merge-patch --to json` propagates per-file rule `indent = 4` into `serialize_patched_value`.
	{
		r := invoke({"edit", "--merge-patch", patch, "--to", "json", tgt}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "\n    \"a\": 1"), r.stdout)
	}

	// 3. `stury config --to json` includes defaults/check/fmt, text includes DSV fields, and `--check --to json` is refused.
	{
		r_json := invoke({"config", "--to", "json"}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_json)
		testing.expect_value(t, r_json.code, 0)
		doc, berr := engine.build(transmute([]u8)r_json.stdout, engine.spec_of_id(.Json), {}, context.allocator)
		testing.expect_value(t, berr, nil)
		defer tape.destroy_document(&doc)
		testing.expect(t, strings.contains(r_json.stdout, `"defaults":`), r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, `"check":`), r_json.stdout)
		testing.expect(t, strings.contains(r_json.stdout, `"fmt":`), r_json.stdout)

		r_txt := invoke({"config"}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_txt)
		testing.expect_value(t, r_txt.code, 0)
		testing.expect(t, strings.contains(r_txt.stdout, "defaults.delimiter: ;"), r_txt.stdout)
		testing.expect(t, strings.contains(r_txt.stdout, "defaults.no_header: true"), r_txt.stdout)
		testing.expect(t, strings.contains(r_txt.stdout, "fmt.out_delimiter: |"), r_txt.stdout)
		testing.expect(t, strings.contains(r_txt.stdout, "fmt.crlf: true"), r_txt.stdout)

		r_both := invoke({"config", "--check", "--to", "json"}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_both)
		testing.expect_value(t, r_both.code, 2)
		testing.expect(t, strings.contains(r_both.stderr, "mutually exclusive"), r_both.stderr)
	}

	// 4. Help output for diff and schema subcommands mentions `--config` and `--no-config`.
	help_cases := [?][]string{
		{"diff", "--help"},
		{"schema", "infer", "--help"},
		{"schema", "sample", "--help"},
		{"schema", "odin", "--help"},
		{"schema", "diff", "--help"},
	}
	for hc in help_cases {
		r := invoke(hc, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "--config"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "--no-config"), r.stdout)
	}
}

@(test)
config_rules_everywhere_include_negation_and_sql_filters :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `[files].include` negated `!` globs + filter `[[rules]]` `lang = "sql"` + invalid filter flag combinations.
	{
		dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
		sch := write_tmp_file(t, dir, "s.json", transmute([]u8)string(`{"type":"object","properties":{"name":{"type":"string"}},"additionalProperties":false}`)); defer delete(sch)
		f_keep := write_tmp_file(t, dir, "keep.json", transmute([]u8)string(`{"name":"ada"}` + "\n")); defer delete(f_keep)
		f_skip := write_tmp_file(t, dir, "skip.json", transmute([]u8)string(`{broken`)); defer delete(f_skip)
		sql_ok := write_tmp_file(t, dir, "good.sql", transmute([]u8)string("SELECT name FROM _\n")); defer delete(sql_ok)
		sql_bad := write_tmp_file(t, dir, "bad.sql", transmute([]u8)string("SELECT nmae FROM _\n")); defer delete(sql_bad)
		cfg := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string(
			"version = 1\n" +
			"[files]\n" +
			"include = [\"**/*.json\", \"!skip.json\"]\n" +
			"[[rules]]\n" +
			"files = [\"good.sql\"]\n" +
			"schema = \"s.json\"\n" +
			"lang = \"sql\"\n",
		)); defer delete(cfg)

		// `skip.json` is excluded by `!skip.json`, and `good.sql` passes SQL filter check.
		r_chk := invoke({"check", dir}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_chk)
		testing.expect_value(t, r_chk.code, 0)

		r_cfg := invoke({"config", "--to", "json"}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_cfg)
		testing.expect_value(t, r_cfg.code, 0)
		testing.expect(t, strings.contains(r_cfg.stdout, `"lang": "sql"`), r_cfg.stdout)

		// Bad SQL filter rule catches column typo with exit 1.
		cfg_bad_sql := write_tmp_file(t, dir, "bad_sql.toml", transmute([]u8)string(
			"version = 1\n" +
			"[[rules]]\n" +
			"files = [\"bad.sql\"]\n" +
			"schema = \"s.json\"\n" +
			"lang = \"sql\"\n",
		)); defer delete(cfg_bad_sql)
		r_bads := invoke({"check", "--config", cfg_bad_sql, sql_bad}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_bads)
		testing.expect_value(t, r_bads.code, 1)
		testing.expect(t, strings.contains(r_bads.stderr, "did you mean \"name\""), r_bads.stderr)

		// `jsonpath` allows `slurp`/`null_input`, while `raw_input` with `jsonpath` or `sql` fails config load with exit 2.
		cfg_jp_slurp := write_tmp_file(t, dir, "jp_slurp.toml", transmute([]u8)string(
			"version = 1\n[[rules]]\nfiles = [\"good.sql\"]\nschema = \"s.json\"\nlang = \"jsonpath\"\nslurp = true\nnull_input = false\n",
		)); defer delete(cfg_jp_slurp)
		r_jps := invoke({"config", "--check", "--config", cfg_jp_slurp}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_jps)
		testing.expect_value(t, r_jps.code, 0)

		cfg_jp_raw := write_tmp_file(t, dir, "jp_raw.toml", transmute([]u8)string(
			"version = 1\n[[rules]]\nfiles = [\"good.sql\"]\nschema = \"s.json\"\nlang = \"jsonpath\"\nraw_input = true\n",
		)); defer delete(cfg_jp_raw)
		r_jpr := invoke({"config", "--check", "--config", cfg_jp_raw}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_jpr)
		testing.expect_value(t, r_jpr.code, 2)
		testing.expect(t, strings.contains(r_jpr.stderr, "raw_input cannot be combined with lang = \"jsonpath\""), r_jpr.stderr)

		cfg_sql_raw := write_tmp_file(t, dir, "sql_raw.toml", transmute([]u8)string(
			"version = 1\n[[rules]]\nfiles = [\"good.sql\"]\nschema = \"s.json\"\nlang = \"sql\"\nraw_input = true\n",
		)); defer delete(cfg_sql_raw)
		r_sr := invoke({"config", "--check", "--config", cfg_sql_raw}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_sr)
		testing.expect_value(t, r_sr.code, 2)
		testing.expect(t, strings.contains(r_sr.stderr, "raw_input cannot be combined with lang = \"sql\""), r_sr.stderr)
	}

	// 2. `[defaults] xml_arrays = "schema"` without schema binding errors on XML in `check`/`fmt`/query, passes on JSON.
	{
		dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
		cfg := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string("version = 1\n[defaults]\nxml_arrays = \"schema\"\n")); defer delete(cfg)
		x := write_tmp_file(t, dir, "a.xml", transmute([]u8)string(`<r><item>1</item></r>`)); defer delete(x)
		j := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"a":1}` + "\n")); defer delete(j)

		r_j := invoke({"check", j}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_j)
		testing.expect_value(t, r_j.code, 0)

		for args in ([?][]string{
			{"check", x},
			{"fmt", "--to", "json", x},
			{".", x},
			{"--each", ".", x},
			{"-s", ".", x},
			{"-n", "[inputs]", x},
			{"schema", "infer", x},
		}) {
			r := invoke(args, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
			testing.expectf(t, r.code == 2 && strings.contains(r.stderr, "xml_arrays=schema requires a schema binding"), "args=%v code=%d stderr=%s", args, r.code, r.stderr)
		}
	}

	// 3. `[[rules]]` non-`format` keys (`infer = true`, `dups = "refuse"`) honored across `--each`, `-s`, `-n`/`inputs`, `input`, `diff`, `schema infer`.
	{
		dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
		cfg := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string(
			"version = 1\n" +
			"[[rules]]\n" +
			"files = [\"*.csv\"]\n" +
			"infer = true\n" +
			"[[rules]]\n" +
			"files = [\"strict*.json\"]\n" +
			"dups = \"refuse\"\n",
		)); defer delete(cfg)
		csv_a := write_tmp_file(t, dir, "a.csv", transmute([]u8)string("n\n42\n")); defer delete(csv_a)
		csv_b := write_tmp_file(t, dir, "b.csv", transmute([]u8)string("n\n7\n")); defer delete(csv_b)
		json_a := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`[{"n":42}]` + "\n")); defer delete(json_a)
		strict_dup := write_tmp_file(t, dir, "strict_dup.json", transmute([]u8)string(`{"k":1,"k":2}` + "\n")); defer delete(strict_dup)

		// `--each` infers `n` as number (`42 | type == "number"`).
		r_each := invoke({"--each", "--no-filename", "-c", ".n | type", csv_a, csv_b}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_each)
		testing.expect_value(t, r_each.code, 0)
		testing.expect_value(t, r_each.stdout, "\"number\"\n\"number\"\n")

		// `-s` infers `n` as number.
		r_slurp := invoke({"-s", "-c", ".[0].n | type", csv_a}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_slurp)
		testing.expect_value(t, r_slurp.code, 0)
		testing.expect_value(t, r_slurp.stdout, "\"number\"\n")

		// `-n` + `[inputs]` infers `n` as number.
		r_null := invoke({"-n", "-c", "[inputs][0].n | type", csv_a}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_null)
		testing.expect_value(t, r_null.code, 0)
		testing.expect_value(t, r_null.stdout, "\"number\"\n")

		// `input` hook honors `dups = "refuse"` on `strict_dup.json`.
		r_inp := invoke({"[., input]", json_a, strict_dup}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_inp)
		testing.expect(t, r_inp.code != 0, "expected strict_dup.json to fail dups=refuse under input")

		// `diff` honors `infer = true` on `a.csv` vs `a.json` (both have integer 42 -> 0 diff!).
		r_diff := invoke({"diff", csv_a, json_a}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_diff)
		testing.expect_value(t, r_diff.code, 0)
		testing.expect_value(t, r_diff.stdout, "")

		// `diff` honors `dups = "refuse"` on `strict_dup.json`.
		r_diff_dup := invoke({"diff", strict_dup, json_a}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_diff_dup)
		testing.expect(t, r_diff_dup.code != 0, "expected diff to honor dups=refuse rule")

		// `schema infer` honors `infer = true` on `a.csv` (infers `"integer"` instead of `"string"`).
		r_inf := invoke({"schema", "infer", csv_a}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r_inf)
		testing.expect_value(t, r_inf.code, 0)
		testing.expect(t, strings.contains(r_inf.stdout, `"type": "integer"`), r_inf.stdout)
	}
}

@(test)
config_no_ignore_preserves_exclude :: proc(t: ^testing.T) {
	testkit.deadline(t)
	repo := make_tmp_dir(t); defer drop_tmp_dir(repo)

	git_dir := make_subdir(t, repo, ".git"); defer delete(git_dir)
	vendor_dir := make_subdir(t, repo, "vendor"); defer delete(vendor_dir)
	delete(write_tmp_file(t, git_dir, "config", transmute([]u8)string("[core]\n")))
	delete(write_tmp_file(t, repo, ".gitignore", transmute([]u8)string("gitignored.json\n")))
	delete(write_tmp_file(t, repo, "stury.toml", transmute([]u8)string("version = 1\n[files]\nexclude = [\"vendor/**\"]\n")))
	delete(write_tmp_file(t, repo, "good.json", transmute([]u8)string(`{"ok":true}`)))
	gi_f := write_tmp_file(t, repo, "gitignored.json", transmute([]u8)string(`{broken_gitignored`)); defer delete(gi_f)
	delete(write_tmp_file(t, vendor_dir, "vendored.json", transmute([]u8)string(`{broken_vendor`)))

	// Default walk honors both `.gitignore` and `[files].exclude`.
	{
		r := invoke({"check", repo}, discover_config = true, config_cwd = repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stderr, "")
	}

	// `--no-ignore` disables `.gitignore` (catches `gitignored.json`) while still honoring `[files].exclude` (skips `vendor/`).
	{
		r := invoke({"check", "--no-ignore", repo}, discover_config = true, config_cwd = repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "gitignored.json"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "vendored.json"), r.stderr)
	}

	// Fixing `gitignored.json` makes `check --no-ignore` pass cleanly because `vendor/` stays excluded by `stury.toml`.
	testing.expect_value(t, os.write_entire_file(gi_f, transmute([]u8)string(`{"ok":true}`)), nil)
	{
		r := invoke({"check", "--no-ignore", repo}, discover_config = true, config_cwd = repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stderr, "")
	}

	// `--no-ignore --no-config` disables both gitignore and `stury.toml`, so `vendor/vendored.json` is checked.
	{
		r := invoke({"check", "--no-ignore", "--no-config", repo}, discover_config = true, config_cwd = repo); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "vendored.json"), r.stderr)
	}
}

@(test)
config_policy_audit_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `--schema -` caches by full Schema_Cache_Key (e.g. per-file `format_assert` rules).
	{
		dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
		delete(write_tmp_file(t, dir, "stury.toml", transmute([]u8)string(
			"version = 1\n" +
			"[[rules]]\nfiles = [\"loose.json\"]\nformat_assert = false\n" +
			"[[rules]]\nfiles = [\"strict.json\"]\nformat_assert = true\n",
		)))
		loose_f := write_tmp_file(t, dir, "loose.json", transmute([]u8)string(`"not-an-email"`)); defer delete(loose_f)
		strict_f := write_tmp_file(t, dir, "strict.json", transmute([]u8)string(`"not-an-email"`)); defer delete(strict_f)
		schema_src := `{"$schema":"https://json-schema.org/draft/2020-12/schema","type":"string","format":"email"}`

		r := invoke({"check", "--schema", "-", loose_f, strict_f}, transmute([]u8)schema_src, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "strict.json"), r.stderr)
		testing.expect(t, !strings.contains(r.stderr, "loose.json"), r.stderr)
	}

	// 2. `[fmt] tab = true` -> rule `compact = true` -> later rule `compact = false` resets indent to 2 (not -1 / 0).
	{
		dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
		delete(write_tmp_file(t, dir, "stury.toml", transmute([]u8)string(
			"version = 1\n[fmt]\ntab = true\n" +
			"[[rules]]\nfiles = [\"*.json\"]\ncompact = true\n" +
			"[[rules]]\nfiles = [\"a.json\"]\ncompact = false\n",
		)))
		af := write_tmp_file(t, dir, "a.json", transmute([]u8)string(`{"a":1}`)); defer delete(af)
		r := invoke({"fmt", af}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "{\n  \"a\": 1\n}\n")
	}

	// 3. `[defaults] encoding` without any `[[rules]]` is still stripped for binary formats.
	{
		dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
		delete(write_tmp_file(t, dir, "stury.toml", transmute([]u8)string("version = 1\n[defaults]\nencoding = \"windows-1252\"\n")))
		cbor_f := write_tmp_file(t, dir, "a.cbor", []u8{0xa1, 0x61, 'a', 0x01}); defer delete(cbor_f)
		r := invoke({".a", cbor_f}, discover_config = true, config_cwd = dir); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "1\n")
	}

	// 4. `stury help json` includes `--canonical-jcs`.
	{
		r := invoke({"help", "json"}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "--canonical-jcs"), r.stdout)
	}
}
