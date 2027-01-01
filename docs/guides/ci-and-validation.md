# Validating configs and enforcing rules in CI

Structured config files break deployments in three different ways: syntax typos, values that violate a schema, and valid configs that still break a team policy (such as setting `replicas: 0` in production). `stury` handles all three layers in one CLI, tracks pre-existing issues with stable baselines, and outputs native CI reports for GitHub Actions, GitLab, SARIF, and JUnit.

## Three levels of validation

You can start with plain syntax checks and layer on schemas and policy rules as your repository matures.

### 1. Syntax validation (`stury validate`)

`stury validate` (or `stury check` without schemas) verifies syntax across every readable format, including JSON, JSONC, JSON5, YAML, TOML, XML, HCL, INI, CSV, and NDJSON. Duplicate keys are rejected automatically on YAML and TOML (and on JSON if you pass `--dups refuse`).

```sh
stury validate playground/files/deploy.yaml playground/files/server.toml
```

A valid file produces no output and exits `0`. A parse error prints a line-and-column snippet to stderr and exits `5`:

```text
stury: broken.json:1:12: parse error: unexpected character
  1 | {"broken": }
    |            ^
```

### 2. Schema validation (`stury check --schema`)

`stury check --schema` validates documents against JSON Schema (Draft-04 through 2020-12), W3C XSD 1.0, XML DTD (`--dtd`), or SQL `CREATE TABLE` DDL. A JSON Schema can validate JSON, NDJSON, YAML, TOML, JSONC, or CSV directly.

```sh
stury check --schema playground/files/user.schema.json playground/files/users.ndjson
```

```text
playground/files/users.ndjson:2: /name: [minLength] minLength
playground/files/users.ndjson:2: /age: [minimum] minimum
playground/files/users.ndjson:3: /age: [type] type
playground/files/users.ndjson:3: <root>: [required] required
```

Schema violations exit `1`. When you map schemas in `stury.toml`, `stury check .` (or `stury check <dir|file...>`) runs the matching schema check automatically.

### 3. Custom policy rules (`stury check --sq`)

For rules that go beyond a static schema, write `sq` checks using `shape`, `assert`, and `warn`. Prefixing a condition with `on <expr>:` pins the diagnostic caret directly to the offending field's line and column.

```sh
stury check --sq '
  shape Deploy { image: string, replicas: int }
  input: Deploy
  check {
    assert on input.replicas: input.replicas >= 1 else "replicas must be at least 1"
    warn on input.replicas: input.replicas >= 2 else "single replica has no failover"
  }
' playground/files/project/deploy/web.yaml playground/files/project/deploy/worker.yaml
```

```text
playground/files/project/deploy/worker.yaml:2:11: error: replicas must be at least 1
  2 | replicas: 0 # paused
    |           ^
playground/files/project/deploy/worker.yaml:2:11: warning: single replica has no failover
  2 | replicas: 0 # paused
    |           ^
```

`assert` records an error (exit `1`), while `warn` records a warning without failing the run on its own. You can keep longer rule sets in a `.sq` file and pass `-f rules.sq`.

## Setting up `stury.toml`

Instead of repeating `--schema` and formatting flags in every CI job, commit a `stury.toml` at the repository root. Adding the `#:schema` comment on line 1 enables autocomplete and validation in editors that support Taplo or Even Better TOML.

```toml
#:schema https://raw.githubusercontent.com/filip-41/stury/main/docs/schemas/stury.schema.json
version = 1

[defaults]
query_lang = "jq"              # default query language: jq | sq | sql | jsonpath | xpath | css
color = "auto"                 # auto | always | never
lib_dirs = ["lib"]             # module search dirs (-L)
threads = 4                    # parallel worker threads (>= 1)
max_depth = 256
max_memory = 268435456         # hard memory limit in bytes (256 MiB)
facts_policy = "preserve"      # preserve | drop | strict | warn
sq_shadowing_keywords = "warn" # warn | disabled | enforce | strict-enforce

[files]
include = ["deploy/**", "config/**"]
exclude = ["vendor/**", "dist/**"]
respect_gitignore = true
hidden = false

[check]
report = "lines"               # lines | json | sarif | github | gitlab | junit
baseline = ".stury-baseline.json"
max_errors = 50                # cap active findings per file

[fmt]
indent = 2                     # 0..=7 (mutually exclusive with tab and compact)
sort_keys = false
ascii = false
report = "lines"

[[rules]]
files = ["deploy/**/*.yaml"]
exclude = ["deploy/legacy/**"]
format = "yaml"
schema = "schemas/deploy.schema.json"
indent = 2

[[rules]]
# Later rules override earlier ones; setting schema = "" clears an earlier schema.
files = ["deploy/sandbox/*.yaml"]
schema = ""
```

Rules in `[[rules]]` apply top to bottom, so a later rule can refine or clear settings from an earlier one. Unknown keys fail immediately with a `did you mean` suggestion.

### Config precedence

Unless `--no-config` is passed, `stury` looks for configuration in this order:

1. `--config FILE`
2. The `STURY_CONFIG` environment variable
3. An upward search for `stury.toml` from the current working directory, stopping at the first `.git` directory or file

Any explicit CLI flag overrides the value from `stury.toml`.

### Inspecting and debugging config

`stury` provides subcommands and flags for checking what config is active before rolling it out to CI:

- `stury config show` prints the loaded file path, root directory, defaults, and rules (add `--to json` for machine-readable output).
- `stury config validate` (or `stury config --check`) parses `stury.toml`, verifies the configured baseline file if present, and loads every schema referenced in `[[rules]]`.
- `stury config schema` outputs the Draft 2020-12 JSON Schema for `stury.toml` (for local editor setups, pass `-o stury.schema.json`).
- `--explain-config` prints the active config and each walked file's effective format, schema, and matched rule numbers to stderr.

Running `--explain-config` inside [`playground/files/project/`](../../playground/files/project/):

```sh
cd playground/files/project
stury config show
```

```text
config: /path/to/playground/files/project/stury.toml
root: /path/to/playground/files/project
version: 1
files.respect_gitignore: true
rules: 1
  rule #1: files=[deploy/*.yaml] schema=schemas/deploy.schema.json
```

```sh
stury check --explain-config deploy
```

```text
config: /path/to/playground/files/project/stury.toml (root: /path/to/playground/files/project)
deploy/web.yaml: format=auto, schema=/path/to/playground/files/project/schemas/deploy.schema.json (rules #1)
deploy/worker.yaml: format=auto, schema=/path/to/playground/files/project/schemas/deploy.schema.json (rules #1)
deploy/worker.yaml: /replicas: [minimum] minimum
```

## Directory walks and ignore rules

When you pass one or more directories to `validate`, `check`, `fmt`, `edit`, `inspect`, `schema infer`, or query mode, `stury` walks them recursively in deterministic sorted order. Inside a Git work tree, it honors hierarchical `.gitignore` files (including `.git/info/exclude`, linked worktrees, and `core.ignorecase`), along with `.ignore` and `.sturyignore` in every directory.

VCS directories (`.git`, `.hg`, `.svn`, `.jj`) and embedded `.dbsty/` databases are always skipped, and compressed files (`.gz`, `.gzip`, `.zst`, `.zstd`, `.lz4`, `.bz2`, `.bzip2`, `.xz`) are skipped automatically during `--in-place` walks. Walks inspect entries with `lstat` and never follow file or directory symlinks, stopping at a maximum depth of 256. Without positive globs, `stury` picks files whose extensions match a known format or a `[[rules]]` entry in `stury.toml`.

| Flag | Purpose |
| --- | --- |
| `-g`, `--glob PAT` | Gitignore-style glob filter (`*`, `?`, `**`, `[abc]`, `{a,b}`, `!negation`; repeatable) |
| `--include PAT` | Alias for adding a positive `--glob` pattern |
| `--exclude PAT` | Add a negated glob pattern (prepends `!` if missing) |
| `--no-ignore` | Disable `.gitignore`, `.ignore`, and `.sturyignore` filtering |
| `--hidden` | Include hidden dotfiles and dotdirectories (such as `.env` or `.github/`); VCS directories (`.git`, `.hg`, `.svn`, `.jj`) remain skipped |
| `--files-from FILE` | Read input paths from `FILE` (or `-` for stdin; accepts newline- or NUL-delimited lists) |

## Adopting checks gradually with baselines

Turning on strict schema checks in a large repository often surfaces dozens of pre-existing warnings or errors. Baselines let you record current debt once, fail CI only on new problems, and pay down old findings over time.

1. Generate a baseline from the current state (exits `0` and writes atomically):

```sh
stury check --update-baseline .stury-baseline.json deploy/
```

```text
stury: baseline updated (1 entry)
```

`.stury-baseline.json` stores sorted entries with a 64-character SHA-256 fingerprint:

```json
{
  "version": 1,
  "entries": [
    {
      "fingerprint": "c669b32b1c232175d057196926a90dd072e9d573d42ad0cacc31be348987fa58",
      "code": "schema.minimum",
      "file": "deploy/worker.yaml",
      "pointer": "/replicas",
      "schema_path": "#node/1",
      "message": "minimum"
    }
  ]
}
```

2. Run checks against the baseline (or set `baseline = ".stury-baseline.json"` under `[check]` in `stury.toml`):

```sh
stury check --baseline .stury-baseline.json deploy/
```

```text
stury: 1 baselined, 0 new
```

Because each fingerprint hashes `(code, file, pointer, schema_path, detail)` without line or column numbers, adding comments or blank lines above an existing violation does not churn the baseline. Matching is also count-aware: if a second identical violation appears in the same file, `stury` reports the new one and exits `1`.

When someone fixes a baselined issue, the summary reports `resolved` counts (`stury: 0 baselined, 0 new, 1 resolved`), and re-running `--update-baseline` prunes the fixed entries.

### Normalization, overrides, caps, and redaction

- `--baseline-root DIR` sets the root directory used to compute relative file paths in fingerprints and reports (precedence: `--baseline-root` > `stury.toml` root > baseline file parent directory).
- `--no-baseline` ignores a `baseline` configured in `stury.toml` when you want a full unbaselined audit.
- `--max-errors N` caps emitted active findings per file (and sets `"truncated": true` in JSON reports).
- `--redact POINTER` (repeatable RFC 6901 JSON Pointer) hides sensitive field details in CI diagnostics and reports:

```sh
stury check --schema secret.schema.json --redact /secret --report json app.json
```

```json
{
  "version": 1,
  "summary": {
    "total": 1,
    "errors": 1,
    "warnings": 0,
    "baselined": 0,
    "new": 1,
    "resolved": 0
  },
  "diagnostics": [
    {
      "code": "schema.minLength",
      "severity": "error",
      "message": "minLength ([REDACTED])",
      "file": "app.json",
      "line": 0,
      "column": 0,
      "pointer": "/secret",
      "schema_path": "#node/1",
      "fingerprint": "f43b3550ed43bf41341763e7242dd87fff076ea31440155d01877aa26ea872e6"
    }
  ]
}
```

## CI report formats and exit codes

Pass `--report FORMAT` (alias `--ci-format`) on `check`, `validate`, `check --schema`, `check --sq`, `fmt --check`, `edit --check`, or `patch --check`.

| `--report` value | Aliases | Output format |
| --- | --- | --- |
| `lines` | `text` | Human-readable `file:line:col: message` lines on stderr (default) |
| `json` | | Version-1 JSON object with `summary` and `diagnostics[]` |
| `sarif` | | SARIF v2.1.0 JSON with rules, `partialFingerprints`, and `physicalLocation` |
| `github` | `github-actions` | GitHub Actions `::error` / `::warning` workflow annotations |
| `gitlab` | | GitLab Code Quality JSON array (`description`, `check_name`, `fingerprint`, `severity`, `location`) |
| `junit` | `junit-xml` | JUnit XML `<testsuites>` / `<testsuite>` / `<testcase>` report |

Sample outputs from `playground/files/project/`:

```text
# --report github
::error file=deploy/worker.yaml,title=schema.minimum::minimum
```

```xml
<!-- --report junit -->
<?xml version="1.0" encoding="UTF-8"?>
<testsuites tests="2" failures="1" errors="0">
  <testsuite name="stury" tests="2" failures="1" errors="0">
    <testcase classname="stury" name="deploy/web.yaml"/>
    <testcase classname="stury" name="deploy/worker.yaml">
      <failure type="schema.minimum" message="minimum">deploy/worker.yaml: minimum (schema: #node/1)</failure>
    </testcase>
  </testsuite>
</testsuites>
```

### Exit codes

| Exit code | Meaning |
| --- | --- |
| `0` | Clean run: all files valid, formatted, or within baseline (also returned by `--update-baseline`). |
| `1` | Active validation findings, schema errors, policy assertion failures, dirty `--check`/`--diff`, or breaking `schema impact`. |
| `2` | CLI usage error, invalid flag combination, `stury.toml` config error, schema parse error, or file open error. |
| `3` | Query, `sq` check script, or edit expression compile error. |
| `5` | Syntax parse error (`validate`), runtime error, quarantine circuit-breaker trip, or resource limit exceeded. |

## Ready-to-copy CI integrations

### GitHub Actions

The official `filip-41/stury@v0.7.1` composite action downloads a verified release binary, adds `stury` to `PATH`, and runs your command. When you set `sarif-file` alongside the default `report: github`, the action both writes a SARIF v2.1.0 file and emits inline PR annotations in one pass.

```yaml
name: Validate configs

on:
  pull_request:
  push:
    branches: [main]

permissions:
  contents: read
  security-events: write

jobs:
  stury:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - name: Check configs and schemas
        uses: filip-41/stury@v0.7.1
        with:
          command: check
          args: deploy/
          baseline: .stury-baseline.json
          sarif-file: stury-results.sarif

      - name: Upload SARIF to GitHub Code Scanning
        if: always()
        uses: github/codeql-action/upload-sarif@v3
        with:
          sarif_file: stury-results.sarif
```

Useful action inputs:

- `command`: `check`, `fmt`, `edit`, `patch`, `diff`, `schema`, or empty to only install `stury` on `PATH`.
- `args`: extra arguments passed to the subcommand (for example, `"--check config/"` with `command: fmt`).
- `config`: explicit path to a `stury.toml` file.
- `working-directory`: directory in which to run `stury`.
- `libc`: Linux variant (`auto`, `glibc`, or `musl`; `auto` picks static musl on Alpine or glibc < 2.35).

### GitLab CI

Emit both a GitLab Code Quality artifact and a JUnit test report (or pick whichever fits your pipeline):

```yaml
validate-configs:
  stage: test
  script:
    - stury check --report gitlab -o gl-code-quality-report.json deploy/
  artifacts:
    when: always
    reports:
      codequality: gl-code-quality-report.json
```

For JUnit integration in GitLab merge requests:

```yaml
validate-configs-junit:
  stage: test
  script:
    - stury check --report junit -o stury-junit.xml deploy/
  artifacts:
    when: always
    reports:
      junit: stury-junit.xml
```

### pre-commit hooks

`stury` ships hook definitions in `.pre-commit-hooks.yaml`. Add `.pre-commit-config.yaml` to your repository:

```yaml
repos:
  - repo: https://github.com/filip-41/stury
    rev: v0.7.1
    hooks:
      - id: stury-check
      - id: stury-fmt-check
      - id: stury-schema
        args: ["--schema", "schemas/deploy.schema.json"]
        files: ^deploy/.*\.ya?ml$
```

Available hook IDs:

- `stury-check`: runs `stury check` (automatically applies `[[rules]]` in `stury.toml`).
- `stury-fmt`: runs `stury fmt -i` to rewrite files in place.
- `stury-fmt-check`: runs `stury fmt --check` for read-only formatting checks.
- `stury-schema`: runs `stury check` (pass `--schema PATH` in `args` or configure `[[rules]]`).
- `stury-edit-check`: manual-stage hook running `stury edit --check` (requires `args`, e.g. `args: ['.version = "2"']` or `args: ['-f', 'rules.sq']`, and `stages: [pre-commit]` to run automatically).

The default hooks build `stury` with Cargo (`language: rust`). If `stury` is already installed on your machine via Homebrew, Nix, GitHub Releases, or `cargo install stury`, use the zero-compile system variants instead: `stury-check-system`, `stury-fmt-check-system`, `stury-fmt-system`, `stury-schema-system`, and `stury-edit-check-system`.

## Security jail for auto-discovered `stury.toml`

When `stury` discovers a `stury.toml` automatically by walking upward from your working directory, it treats that config file as untrusted repository content and jails all referenced paths to the config's root directory:

- Every path in `defaults.lib_dirs`, `check.baseline`, and `rules[].schema` must stay inside the directory containing `stury.toml`.
- Absolute paths, `..` traversal, `$ORIGIN`, NUL bytes, remote URIs (`://`), and symlinks (even dangling ones) that point outside the config root are rejected with exit `2`:

```text
stury: config error (/repo/stury.toml): 'rules.schema' path '../outside/deploy.schema.json' escapes config root directory
```

- Per-file `[[rules]]` also skip target files located outside the config root.

When you intentionally want a shared config file outside the repository (for example, a central team schema directory), load it explicitly with `--config /path/to/stury.toml` or set `STURY_CONFIG=/path/to/stury.toml`. Explicitly loaded configs allow paths outside the config directory.

## See also

- [Schemas: validation, inference, breaking changes, and codegen](schemas-and-evolution.md)
- [Lossless config, markup, and spreadsheet editing](lossless-editing.md)
- [Structural shapes and `check` blocks in `sq`](../sq/shapes-and-check.md)
- [CLI reference](../cli.md)
