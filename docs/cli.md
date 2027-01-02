# stury command-line reference

`stury` is a single-binary CLI for querying, validating, formatting, converting, diffing, merging, inspecting, and editing structured data across text, config, markup, binary, tabular, and columnar formats with multiple composable query languages.

Looking for step-by-step walkthroughs instead of a flag reference? See the [task-oriented guides](guides/README.md) (including [MCP setup](guides/mcp.md), [3-way merge & Git driver](guides/merge.md), and [Coming from yq, jq, and other tools](guides/coming-from-other-tools.md)).

**Contents:** [Synopsis](#synopsis) · [Quick examples](#quick-examples) · [Subcommands](#subcommands) · [Query languages](#query-languages) · [Supported formats](#supported-formats) · [Options](#options) · [Directory walk & ignore rules](#directory-walk--ignore-rules) · [Project configuration (`stury.toml`)](#project-configuration-sturytoml) · [CI reporting, baselines & quarantine](#ci-reporting-baselines--quarantine) · [Interactive REPL & follow mode](#interactive-repl--follow-mode) · [Persistent daemon (`serve`) & MCP server (`mcp`)](#persistent-daemon-serve--mcp-server-mcp) · [Resource limits](#resource-limits) · [Builtins beyond jq 1.8.2](#builtins-beyond-jq-182) · [Differences from jq 1.8.2](#differences-from-jq-182) · [Exit codes & environment](#exit-codes--environment) · [Shell completions](#shell-completions)

## Synopsis

<details open>
<summary>Command synopsis</summary>

```sh
stury [OPTIONS] [FILTER] [FILE...] [--args STRING... | --jsonargs JSON...]

stury validate [OPTIONS] [FILE...]
stury check [OPTIONS] [FILE...]
stury check --schema SCHEMA [OPTIONS] [FILE...]
stury check --sq [OPTIONS] FILTER [FILE...]

stury schema infer [INPUT...] [--dialect json-schema|sql-ddl] [--two-pass] [--table NAME] [--name NAME] [--out PATH]
stury schema impact <OLD> <NEW> [--mode backward|forward|full] [--format text|json] [--out PATH]
stury schema migrate <OLD> <NEW> [--table NAME] [--format text|json] [--out PATH]
stury schema codegen <SCHEMA> --target rust|ts|typescript|python|sql|json-schema|proto|avro [--name NAME] [--table NAME] [--serde|--no-serde] [--python-style dataclass|typeddict] [--out PATH]
stury schema convert <SCHEMA> --to json-schema|sql-ddl|proto|avro [--name NAME] [--table NAME] [--out PATH]

stury fmt [OPTIONS] [FILE...]
stury edit [OPTIONS] [FILTER] [FILE...]
stury rewrite --html [RULE...] [FILE...]
stury patch [OPTIONS] PATCH [FILE...]
stury diff [OPTIONS] OLD NEW
stury merge [OPTIONS] BASE OURS THEIRS
stury inspect [OPTIONS] [FILE...]
stury outline [OPTIONS] [FILE...]

stury db init <DB_DIR>
stury db import <DB_DIR> <TABLE> <FILE> [--key COL[,COL...]] [--from FORMAT]
stury db export <DB_DIR> <TABLE> [-o FILE] [--to FORMAT]
stury db search <DB_DIR> <TABLE> <INDEX> <QUERY> [--limit N] [--require-all]
stury db get <DB_DIR> <TABLE> <PK_JSON>
stury db delete <DB_DIR> <TABLE> <PK_JSON>
stury db drop <DB_DIR> <TABLE>
stury db compact <DB_DIR> [--budget-bytes N]
stury db verify <DB_DIR>
stury db status <DB_DIR>
stury db index create <DB_DIR> <TABLE> <NAME> --cols COL[,COL...] [--unique|--secondary|--search] [--weights W[,W...]]
stury db index list <DB_DIR> [TABLE]
stury db index drop <DB_DIR> <NAME>

stury anonymize [OPTIONS] [FILE]
stury synth [OPTIONS]
stury pipeline [OPTIONS] [SPEC]
stury config [show|validate|schema] [OPTIONS]
stury repl [OPTIONS] [FILE]
stury serve <--stdio|--socket PATH> [OPTIONS]
stury mcp [OPTIONS]
stury lsp [--stdio] [--schema PATH] [OPTIONS]
stury completions <bash|zsh|fish|powershell|elvish> [-o FILE]
stury help [SUBCOMMAND|anonymize|synth|pipeline|config|jq|sq|sql|jsonpath|xpath|css|peg|formats|languages|ci|streaming|joins|follow|lsp|exit-codes|all]
stury help <db|schema> <SUBCMD>
stury -h | --help | -V | --version
```

</details>

Long options taking a value accept both `--opt VALUE` and `--opt=VALUE`. Subcommands are recognized when one appears as the first non-option positional argument (unless `-f`/`--from-file` or an explicit language flag such as `--jq` was given earlier). When no `FILE` is provided (or `-` is given), `stury` reads standard input. When reading stdin with no positional arguments in query mode, each language runs its identity query (`input` for `sq`, `.` for `jq`, `SELECT * FROM _` for `sql`, `$` for `jsonpath`, `/*` for `xpath`, `*` for `css`; `--peg` requires an explicit grammar). When passing a file path in query mode, pass a filter before the file (for example, `stury '.' data.json` or `stury --sql 'SELECT * FROM _' data.csv`), matching `jq`'s positional convention.

## Quick examples

```sh
# Query JSON with jq 1.8.2 (default)
echo '{"a":{"b":[1,2,3]}}' | stury '.a.b[]'

# Query with Stury Query (--sq, or set defaults.query_lang = "sq" in stury.toml)
echo '{"items":[{"name":"a","n":2},{"name":"b","n":8}]}' \
  | stury --sq 'for x in input.items where x.n > 5 { yield x.name }'

# Query CSV/Parquet/JSON with stateless SQL and render an aligned table
stury --sql 'SELECT team, COUNT(*) AS n FROM _ GROUP BY team ORDER BY n DESC' --table metrics.csv

# Query JSON with RFC 9535 JSONPath, XML with XPath 1.0, or HTML with CSS selectors
stury --jsonpath '$.items[?@.n > 5].name' data.json
stury --xpath --xpath-ns a=http://www.w3.org/2005/Atom '//a:entry/a:title/text()' feed.xml
stury --css 'a[href] attr{href}' page.html

# Validate syntax or schemas across a repository with SARIF output for CI
stury check --schema schemas/deploy.schema.json --report sarif deploy/ > results.sarif

# Lossless byte-preserving edit keeping comments and formatting intact
stury edit -i '.server.port = 9090' config.jsonc

# Convert YAML to TOML or CSV to Parquet
stury fmt --from yaml --to toml config.yaml -o config.toml
stury fmt --to parquet events.csv -o events.parquet

# Zero-scan O(1) metadata and schema inspection
stury inspect --table warehouse.parquet
```

## Subcommands

| Subcommand | Purpose |
| --- | --- |
| *(default / query)* | Evaluate a query (`--jq` default, `--sq`, `--sql`, `--jsonpath`, `--xpath`, `--css`, `--peg`; configurable via `stury.toml`) over files, directories, or stdin. Also supports `-F`/`--follow`, `--repl`, and `--mcp`. |
| `validate` \| `check` | Validate syntax (`stury validate`), validate against JSON Schema / SQL DDL / XSD 1.0 (`stury check --schema`), or run declarative `sq` assertions (`stury check --sq`). |
| `schema` | Infer schemas (`infer`), analyze backward/forward/full evolution (`impact`), generate migration plans (`migrate`), or generate Rust/TypeScript/Python/SQL/JSON Schema code (`codegen`). |
| `fmt` | Reformat or transcode between any readable and writable formats (`--from` / `--to`), with `-i`/`--in-place`, `--check`, and `--diff`. |
| `edit` | Lossless byte-preserving CST editing across text, config, and markup formats (including HTML5 and Textproto) via edit grammar (`--jq`/default), `sq` update blocks (`--sq`), or RFC 7396 JSON Merge Patch (`--merge-patch`), preserving untouched bytes and comments. |
| `rewrite` | Constant-memory streaming HTML5 rewriter (`stury rewrite --html`) driven by CSS selector rules. |
| `patch` | Apply an RFC 6902 JSON Patch (inline array or file) losslessly via CST. |
| `diff` | Semantic tree diff (with optional move detection and `--emit-patch`) or keyed columnar diff (`--key`, `--table`, `--stat`). |
| `merge` | Guarded 3-way semantic CST merge (`BASE OURS THEIRS`) with `--strategy strict|ours|theirs|conflict-markers` and optional `--key`. |
| `inspect` | Zero-scan O(1) metadata and schema inspection (reads footers/headers for Parquet, Arrow IPC, experimental `.sty` and `.dbsty/`, XLSX/ODS, CSV/TSV, and sniffed files). |
| `outline` | Budget-bounded structural outline with exact copyable paths (`--budget`, `--budget-tokens`, `--max-depth`, `--path-style`, `--json`) across tree, stream, and columnar formats. |
| `db` | Manage experimental embedded ACID/MVCC `.dbsty/` directory databases (`init`, `import`, `export`, `search`, `get`, `delete`, `drop`, `compact`, `verify`, `status`, `index create|list|drop`). |
| `anonymize` | Keyed deterministic pseudonymization and heuristic sanitization across CST formats, NDJSON, RFC 7464 JSON-seq, CSV, and TSV (zero ambient entropy). |
| `synth` | Deterministic synthetic data generation from JSON Schema, privacy-aware `STSP` sketch profiles, or sampled data (parallel order-preserving morsels). |
| `pipeline` | Run zero-serialization declarative multi-stage data pipelines (in-process `VectorBatch` passing). |
| `config` | Inspect effective project configuration (`show`, default), validate `stury.toml` and referenced schemas/baselines (`validate`), or emit its JSON Schema (`schema`). |
| `repl` | Interactive cancellable multi-language query REPL (equivalent to `stury --repl`). |
| `serve` | Persistent NDJSON / JSON-RPC 2.0 daemon over `--stdio` or Unix domain `--socket PATH` with bounded LRU caching. |
| `mcp` | Model Context Protocol (MCP) JSON-RPC 2.0 server over stdio or loopback HTTP (`--http`) exposing workspace-jailed `stury_*` tools (equivalent to `stury --mcp`). |
| `lsp` | Lightweight synchronous stdio Language Server Protocol (LSP) server with offline schema diagnostics, hover, document symbols, completion, code actions, and lossless CST formatting. |
| `completions` | Emit shell completion scripts for `bash`, `zsh`, `fish`, `powershell`, or `elvish`. |
| `help` | Show focused help for a subcommand, language, or topic (`validate`, `check`, `edit`, `patch`, `rewrite`, `fmt`, `diff`, `merge`, `inspect`, `outline`, `anonymize`, `synth`, `pipeline`, `config`, `db`, `schema`, `repl`, `follow`, `serve`, `mcp`, `lsp`, `completions`, `formats`, `languages`, `jq`, `sq`, `sql`, `jsonpath`, `xpath`, `css`, `peg`, `ci`, `streaming`, `joins`, `exit-codes`, `all`), plus sub-subcommand help via `stury help db <subcmd>`, `stury help schema <subcmd>`, or `stury <subcmd> <sub-subcmd> --help`. |

### Subcommand details

#### `validate` / `check`

- `stury validate [OPTIONS] [FILE...]` / `stury check [OPTIONS] [FILE...]`: strict syntax validation across all readable formats (including `--from toml:1.0`, `ndjson`, `json-seq`, `csv`, etc.).
- `stury check --schema SCHEMA [OPTIONS] [FILE...]`: validates inputs against JSON Schema (Draft 2020-12 / 2019-09 / Draft-07 / Draft-06 / Draft-04), SQL DDL, W3C XSD 1.0, or XML DTD.
  - Draft and dialect options: `--schema-draft 4|6|7|2019-09|2020-12`, `--dtd` (external `.dtd` or internal `<!DOCTYPE [...]>` subset), `--allow-files` / `--no-file-refs` (local `$ref`/`xs:include` resolution; enabled by default on CLI), `--format-assert` / `--no-format`.
  - Output and CI options: `--format text|json`, `--to json`, `-o`/`--output`/`--out FILE`, `--max-steps N`, `--report`, `--baseline`, `--max-errors`. Cannot combine with `-n`/`--null-input` or `--sq`.
- `stury check --sq [OPTIONS] FILTER [FILE...]` (or `stury check -f rules.sq [FILE...]`): runs declarative `sq` validation rules (`check { ... }`, `assert`, `warn`, `shape`). Accepts `--max-steps N`, `--to json`, `--report`, `--baseline`, and `--arg`/`--argjson`/`--with` bindings.
- When `stury.toml` defines `[[rules]]` with `schema = "..."`, running `stury check .` (or `stury check <dir|file...>`) automatically runs schema validation for matching files.

#### `schema`

- `stury schema infer [INPUT...]`: infers a schema from one or more inputs. Options: `--dialect json-schema|sql-ddl` (default: `json-schema`), `--two-pass` (re-validates and widens constraints), `--table NAME`, `--name NAME`, `-o`/`--output`/`--out PATH`.
- `stury schema impact <OLD> <NEW>`: compares two schemas for compatibility. Options: `--mode backward|forward|full` (default: `backward`), `--format text|json` (default: `text`), `-o`/`--output`/`--out PATH`. Exits `0` when compatible, `1` when breaking or review-required.
- `stury schema migrate <OLD> <NEW>`: generates a migration plan between schemas. Options: `--table NAME`, `--format text|json`, `-o`/`--output`/`--out PATH`. Exits `0` on valid schemas.
- `stury schema codegen <SCHEMA> --target TARGET`: emits typed definitions for `rust`, `ts`|`typescript`, `python`, `sql`, or `json-schema`. Options: `--name NAME`, `--table NAME`, `--serde` / `--no-serde` (Rust serde derives; default off), `--python-style dataclass|typeddict` (default: `dataclass`), `-o`/`--output`/`--out PATH`.

#### `fmt`

- Reformats or converts structured data (`--from FORMAT`, `--to FORMAT`). Supports `-i`/`--in-place` (refuses compressed inputs; requires `-r`/`--recursive` on directories), `-o`/`--output FILE` (atomic rename on overwrite), `--check` (exits `1` if any file would change; supports `--report`), and `--diff` (unified diff preview; exits `1` if changed).
- Writing multiple input files directly to single-table columnar/spreadsheet targets (`--to parquet`, `orc`, `arrow`, `avro`, `xlsx`, `ods`, `sty`) is rejected; use `--sql 'SELECT * FROM _'` to union multiple files.

#### `edit`, `rewrite` & `patch`

- `stury edit [OPTIONS] FILTER [FILE...]` applies byte-preserving edits across all CST formats (JSON, JSONC, JSON5, YAML, TOML, XML, HTML5, Markdown, HCL, INI, dotenv, `.properties`, Lua, Textproto) and cell-level writeback on `.xlsx`/`.xlsm`/`.ods` spreadsheets (using A1 cell paths such as `.A1 = 42` or `.Sheet2.B2 = "=SUM(A1:A5)"`). See the [Lossless editing guide](guides/lossless-editing.md).
  - **Language auto-detection (`--sq` vs `--jq`):** If `--sq` or `--jq` is passed explicitly, that grammar is used. Otherwise, if `-f`/`--from-file` has a `.sq` extension, `sq` is selected. For inline scripts without an explicit language flag, scripts whose trimmed text starts with `.`, `[`, `del(`, `add(`, or `rename(` (or is empty) use the `jq`/JSON-Patch edit grammar; all other scripts (such as `set ...`, `insert ...`, `drop ...`, `update { ... }`) are parsed as `sq` update scripts.
  - `jq`/JSON-Patch edit grammar supports `.a.b = <json>`, quoted keys and negative array indices (e.g. `."a.b"[-1] = 1`), `add(.a.b; <json>)`, `del(.a.b)`, `rename(.a.b; "new")`, inline RFC 6902 JSON Patch arrays (`[{"op":...}]`), and `|` pipelines (e.g. `.a = 1 | del(.b)`).
  - `sq` update mode (`--sq`, `-f script.sq`, or auto-detected) executes `sq` `update { ... }` blocks (or unwrapped `set` / `insert` / `drop` / `rename` statements).
  - Options: `-f`/`--from-file FILE`, `--merge-patch FILE` (apply an RFC 7396 JSON Merge Patch file losslessly via CST), `-i`/`--in-place`, `-o`/`--output FILE`, `--check`, `--diff`, `--create` / `--upsert` (create missing parent/leaf keys), `--atomic` (stage, verify all targets, and commit via atomic rename only if every file passes), `--verify` (run post-commit CST verifier), `--verify-schema FILE` (validate every staged output against JSON Schema / DDL / XSD), `--verify-query EXPR` + `--verify-lang LANG` (default `jq`; fail on error, empty result, `false`, or `null`), `--edit-anchors` (allow unsharing YAML anchors/aliases), `--facts-policy MODE`.
- `stury patch [OPTIONS] PATCH [FILE...]` applies an RFC 6902 JSON Patch (inline JSON array, patch file, or `-f PATCH_FILE`) or RFC 7396 JSON Merge Patch (`--merge-patch FILE`) losslessly via CST. Supports `-i`/`--in-place`, `-o`/`--output`, `--check`, `--diff`, `--atomic`, `--verify`, `--verify-schema`, `--verify-query`, `--verify-lang`, `--edit-anchors`, `--facts-policy`.
- `stury rewrite --html [RULE...] [FILE...]` streams constant-memory HTML5 rewrites driven by CSS selectors without building a DOM.
  - Repeatable rule flags (applied in match order): `--remove SEL`, `--remove-keep SEL` (strip tags, keep inner content), `--set-attr SEL K=V`, `--remove-attr SEL K`, `--set-text SEL TEXT`, `--replace SEL CONTENT`, `--before SEL CONTENT`, `--after SEL CONTENT`, `--prepend SEL CONTENT`, `--append SEL CONTENT` (prefix `text:` to escape literal text), and `--rename SEL TAG`.
  - I/O options: `-i`/`--in-place`, `-o`/`--output`, `--encoding`, `--encoding-lossy`, `--decompress`, `--compress`, and `--compress-level`.

#### `diff` & `merge`

- `stury diff [OPTIONS] OLD NEW`: compares two documents semantically.
  - Options: `--from FORMAT`, `--to json`, `--table` (aligned tabular diff), `--emit-patch` (RFC 6902 JSON Patch pipeable to `stury patch`), `--emit-merge-patch` (RFC 7396 JSON Merge Patch pipeable to `stury edit --merge-patch`), `--key COLS` (comma-separated primary key columns for tabular diff), `--ignore-path PTR` (ignore an RFC 6901 JSON Pointer path during diff; repeatable), `--stat` (`+added`, `-removed`, `~modified` summary counts), `--no-moves` (disable tree move detection), `-C`/`-M`/`--color`, `-o`/`--output FILE`.
  - Exits `0` if equal, `1` if differences are found.
- `stury merge [OPTIONS] BASE OURS THEIRS`: guarded 3-way semantic CST merge.
  - Conflict options: `--strategy strict|ours|theirs|conflict-markers` (default: `strict`; `conflict-markers` requires a CST format), `--ours` / `--theirs` (mutually exclusive), `--diff3`, `--base-label L`, `--ours-label L`, `--theirs-label L`, `--marker-size N` (`1..=64`).
  - Format and output options: `--from FORMAT`, `--key COL` (single primary key field for keyed array merging), `--git` (Git custom merge-driver mode), `--install-git` / `--uninstall-git` (register/remove Git merge driver with `--global`, `--repo-attributes`, `--dry-run`, `--enable-xml`, `--enable-lua`, `--formats`, `--driver-name`, `--stury-bin`), `-i`/`--in-place` (atomically writes merged result to `OURS`), `-o`/`--output FILE`.
  - Exits `0` on clean merge, `1` on conflict. See [3-way structural merging and Git merge driver](guides/merge.md).

#### `inspect`

- `stury inspect [OPTIONS] [FILE...]`: O(1) footer/header inspection for Parquet, Arrow IPC, experimental `.sty` and `.dbsty/` databases, XLSX/ODS workbooks, CSV/TSV headers, and sniffed documents without full scans.
- Options: `--from FORMAT`, `--to json|yaml|toml|csv|table` (default: `json`), `--table`, CSV/TSV options (`--header`/`--no-header`, `--delimiter`, `--quote`, `--all-strings`, `--comment`), `--max-memory BYTES`, `-c`, `-C`/`-M`/`--color`. (`--sheet` and `--explain` are not supported with `inspect`.)

#### `outline`

- `stury outline [OPTIONS] [FILE...]`: budget-bounded structural summary of tree, multi-doc stream (`ndjson`, `yaml`, `cbor`, `msgpack`, `json-seq`), and columnar/tabular (`csv`, `tsv`, `parquet`, `arrow`, `.sty`, `xlsx`, `ods`, `.dbsty/`) inputs with exact copyable paths and hard byte/token budget enforcement.
- Options: `--budget N` (alias `--budget-bytes`, default `4096`), `--budget-tokens N` (~4 bytes/token), `--max-depth N`, `--path-style jq|sq|json-pointer` (default `jq`), `--to json` / `--json`, `--from FORMAT`, CSV/TSV options, `--sheet NAME|IDX`, `--max-memory BYTES`.

#### `db`

Manages experimental embedded ACID/MVCC `.dbsty/` directory databases (see [Native Formats](native.md) and [STABILITY.md](../STABILITY.md)). Database directories can also be queried directly via `--sql 'SELECT ... FROM <table>' my.dbsty/` or joined via `--with <table>=my.dbsty/` (arbitrary aliases work for single-table DBs).

- `stury db init <DB_DIR>`: initialize a new `.dbsty/` database directory.
- `stury db import <DB_DIR> <TABLE> <FILE>`: import any readable tabular/document format into `TABLE`. Options: `--key COL[,COL...]` (default: first column), `--from FORMAT`, CSV/TSV and XLSX/ODS read options, `--threads N`.
- `stury db export <DB_DIR> <TABLE>`: export a table (`-o FILE`, `--to FORMAT`, `--table`, `--threads N`, `-e`/`--exit-status` exits `4` if no rows emitted).
- `stury db search <DB_DIR> <TABLE> <INDEX> <QUERY>`: run a BM25F/trigram search query against a search index and emit ranked rows with `_score` (`--limit N`, default `20`; `--require-all` for AND semantics; `--to table|markdown|json|ndjson|csv`, `-o`, `-e`).
- `stury db get <DB_DIR> <TABLE> <PK_JSON>`: point-fetch one row by JSON-encoded primary key (scalar or array for composite PKs; `-e`/`--exit-status` exits `4` when not found; `--to`, `--table`, `-o`).
- `stury db delete <DB_DIR> <TABLE> <PK_JSON>`: delete one row by JSON-encoded primary key and print `{path, table, deleted, commit_seq}`.
- `stury db drop <DB_DIR> <TABLE>`: drop a table and print `{path, table, status, commit_seq}`.
- `stury db compact <DB_DIR>`: compact storage (`--budget-bytes N` for incremental maintenance budget; omit for full compaction).
- `stury db verify <DB_DIR>` / `stury db status <DB_DIR>`: verify checksums/integrity or inspect tables, versions, and stats (`--to`, `--table`, `-o`).
- `stury db index create <DB_DIR> <TABLE> <NAME> --cols COL[,COL...] [--unique|--secondary|--search] [--weights W[,W...]]`: create an index (default: `--unique`; `--weights` is only valid with `--search` and takes comma-separated positive numbers in `(0, 4095]` quantized to 1/16 fixed-point steps — minimum effective weight `0.03125` — for per-column BM25F weighting).
- `stury db index list <DB_DIR> [TABLE]` / `stury db index drop <DB_DIR> <NAME>`: list or drop secondary/search indexes.

#### `anonymize` & `synth`

- `stury anonymize [OPTIONS] [FILE]`: keyed deterministic pseudonymization and heuristic sanitization across CST formats, NDJSON, RFC 7464 JSON-seq, CSV, and TSV. Requires an explicit key source (`--key-env`, `--key-file`, `--secret-key`, or non-secret `--seed`) unless running `--detect-only`. Supports inline `--rule PATH=CLASS`, `--rules FILE` (TOML), `--schema FILE`, opt-in `--detect`/`--detect-only`, `--per-field`, `--preserve-prefix`, `--full-ip-space`, `--phone-full-hash`, `--per-entity-shift`, `--dups refuse`, `--salt-key`, and `--report-file PATH|-` (never emits raw values or keys).
- `stury synth [OPTIONS]`: deterministic synthetic dataset generation from `--schema FILE`, privacy-aware `STSP` `--sketch FILE`, or `--sample FILE`, plus `--emit-sketch FILE` (omits raw KLL samples and category strings unless `--include-kll` / `--include-categories` are passed). Supports `--seed`, `--rows`, `--threads` (order-preserving parallel morsels), `--to ndjson|json|csv|tsv`, `--fallback-pattern`, and amplification caps (`--max-rows`, `--max-output-bytes`, `--max-depth`, `--max-array-len`, `--max-map-entries`, `--max-string-len`, `--max-pattern-steps`, `--max-ref-expansions`).

## Query languages

The query language flags are mutually exclusive (`--jq` is the default; override per project with `[defaults] query_lang` in `stury.toml`). Passing a file to `-f`/`--from-file` without an explicit language flag auto-detects the language from its extension: `.sq`, `.jq`, `.sql`, `.jsonpath`/`.jp`, `.xpath`/`.xp`, `.css`, `.peg`.

| Flag | Language | Default identity | Notes |
| --- | --- | --- | --- |
| `--jq` | jq 1.8.2 *(default)* | `.` | Full jq 1.8.2 filter semantics, `-L`/`--library-path` modules, `--stream`/`--stream-errors`, `--arg`/`--argjson`/`--rawfile`/`--slurpfile`/`--args`/`--jsonargs`, `env`. |
| `--sq` | Stury Query | `input` | Readable pipelines, joins, grouping/windows, `shape`/`check`, and lossless `update { ... }` blocks. Controlled by `--sq-shadowing-keywords warn\|disabled\|enforce\|strict-enforce`. See [sq Reference](sq/README.md). |
| `--sql` | Stateless SQL | `SELECT * FROM _` | Vectorized SQL over any format (primary input bound as `_` or `input`; supports `FROM '<glob>'` with bounded `{a,b}` braces, parameterized `read_*` / `read_docs(...)` table functions, hidden `_file` and `_format` columns selectable by name, `--with NAME=[FORMAT:]PATH`, `--with-filename`, `--null-missing-columns`, and `.dbsty/` tables). |
| `--jsonpath` | RFC 9535 JSONPath | `$` | Normalized JSONPath queries over tree formats (streams NDJSON and RFC 7464 sequences). |
| `--xpath` | W3C XPath 1.0 | `/*` | XPath 1.0 over XML/HTML and tree formats. Bind XML namespaces with repeatable `--xpath-ns PREFIX=URI`. Emits a hint when a default `xmlns="..."` causes 0 matches. |
| `--css` | CSS Selectors | `*` | CSS selector engine over HTML/XML with display suffixes: `text{}`, `attr{name}`, `html{}`, `json{}`, `table{}`. Also accepts `--xpath-ns PREFIX=URI`. |
| `--peg` | PEG Grammar | *(required)* | Cut-bounded Parsing Expression Grammar extraction over raw text (`-R` streams line-by-line) or structured documents. |

### Cross-language embeds (`~lang{...}`)

All query languages (`sq`, `jq`, `sql`, `jsonpath`, `xpath`, `css`, `peg`) can embed any of the others inline using `~lang[(target)][:mode][#...]{...}[#...]`:

- Supported tags: `~sq{...}`, `~jq{...}`, `~sql{...}`, `~jsonpath{...}`, `~xpath{...}`, `~css{...}`, `~peg{...}`.
- Optional `(target)` overrides the subject (defaults to the current input/row/node).
- Optional `:scalar`, `:table`, or `:text` controls how results are bridged (`~sql` defaults to `:table`; all others default to `:scalar`).
- Optional raw hash delimiters (`~jq#{ .a | "{" }#`) permit unbalanced braces inside the embedded query.
- **Per-language placement:**
  - `sq`: anywhere an expression is expected (`let links = ~css(input.html){a.external}`).
  - `jq`: piped (`expr | ~lang{...}`), targeted (`~lang(expr){...}`), or with trailing bindings (`~sql{...}({"k": 1})`).
  - `sql`: table-valued `FROM ~lang[(SELECT ...)]{...}`, standalone scalar `SELECT ~lang{...}`, or per-row scalar `SELECT ~jq(col){.a} FROM t`.
  - `jsonpath` / `xpath` / `css`: trailing chained embeds (`$.html ~css{script text{}} ~jq{.port}`, `a.story text{} ~sq{upper(input)}`), plus inline filter/expression embeds in JSONPath and XPath (`$.items[? ~jq(@){.a + .b} == 5]`, `//item[~peg(text()){ c <- [0-9]+ }]`).
  - `peg`: field-level transforms inside `{ ... }` (`user: .* ~jq{fromjson | .user.name}`) and top-level post-match embeds (`line <- { ... } ~jq{ select(.status >= 500) }`, or `-R --peg` with `~sql{ ... }` aggregating across lines).

```sq
let names = ~jsonpath(input){$.items[*].name}
let links = ~css(input.html){a.external}
let rows  = ~jq(input){.records | map({id, score})}
```

## Supported formats

`stury` supports built-in data formats (`FormatId`), plus two output-only display renderers (`table` and `raw`). Format names are case-insensitive.

When `--from` is omitted, `stury` detects the format from the file extension (after stripping `.gz`/`.gzip`, `.zst`/`.zstd`, `.lz4`, `.bz2`/`.bzip2`, or `.xz`) or sniffs magic bytes on stdin and extensionless files. Compressed inputs decompress automatically within `--max-memory` (or explicitly via `--decompress`), outputs compress with `--compress none|gzip|zstd|lz4` and `--compress-level N`, and UTF-16, UTF-32, Latin-1, and Windows-1252 inputs transcode to UTF-8 via BOM detection or `--encoding` / `--encoding-lossy`.

| Format | `--from` / `--to` name & aliases | Extensions | Read | Write | CST Edit | Notes |
| --- | --- | --- | :---: | :---: | :---: | --- |
| JSON | `json`, `json:jcs` | `.json` | Tree | Tree/Batch | Yes | Strict RFC 8259 JSON (`--to json:jcs` / `--canonical-jcs` for RFC 8785 Canonical JSON). |
| JSONC | `jsonc` | `.jsonc` | Tree | Tree | Yes | JSON with `//`/`/* */` comments and trailing commas. |
| JSON5 | `json5` | `.json5` | Tree | Tree | Yes | Unquoted keys, single quotes, hex/Inf/NaN, comments. |
| NDJSON | `ndjson`, `jsonl`, `ldjson`, `jsonlines` | `.ndjson`, `.jsonl` | Stream/Table | Tree/Batch | No | Newline-delimited JSON records. Refuses `--tab` and `--indent > 0` on `--to`. |
| Logfmt | `logfmt`, `clf`, `combined-log`, `access-log`, `logfmt:clf` | `.logfmt`, `.clf` | Stream/Table | Tree/Batch | No | Brandur/Heroku `logfmt` and Apache/Nginx Common & Combined access logs (use `--from clf` for strict CLF). |
| JSON-seq | `json-seq`, `jsonseq`, `rfc7464`, `seq` | `.jsonseq` | Stream | Tree/Batch | No | RFC 7464 `0x1E`-framed JSON text sequences (`--seq`). Refuses `--tab` and `--indent > 0` on `--to`. |
| YAML | `yaml`, `yml` | `.yaml`, `.yml` | Tree (multi-doc) | Tree/Batch | Yes | YAML 1.2 (multi-doc, anchors/aliases, tags, comments; `--yaml-schema`/`--out-yaml-schema`). |
| TOML | `toml`, `toml:1.1`, `toml1.1`, `toml:1.0`, `toml1.0` | `.toml` | Tree | Tree | Yes | TOML 1.1 default; pass `--from toml:1.0` for strict TOML 1.0. |
| HCL | `hcl`, `hcl2`, `tf`, `tfvars` | `.hcl`, `.tf`, `.tfvars` | Tree | Tree | Yes | HCL2 / Terraform configuration files. |
| XML | `xml` | `.xml`, `.xhtml`, `.svg` | Markup | Tree/Batch | Yes | XML 1.0 (accepts 1.1 declaration) with namespaces, comments, `--dtd`, `--xml-arrays`, `--xml-mixed`, `--with-attrs`, and sandboxed `--xinclude`. |
| HTML | `html`, `htm`, `html5` | `.html`, `.htm` | Markup | Tree | Yes | HTML5 parser, lossless CST editor (`HtmlEditor`), and streaming `stury rewrite --html`. |
| INI | `ini`, `cfg` | `.ini`, `.cfg` | Tree | Tree | Yes | INI sections & key-value pairs. |
| Dotenv | `dotenv`, `env` | `.env`, `.env.*` | Tree | Tree | Yes | `.env` key-value files (`--expand-env` expands `$VAR` / `${VAR}`). |
| Properties | `properties`, `props`, `java-properties` | `.properties` | Tree | Tree | Yes | Java `.properties` key-value files. |
| Lua | `lua`, `lua5.4`, `lua-config` | `.lua` | Tree | Tree | Yes | Data-only Lua 5.4 tables (no functions/control flow). |
| CSV | `csv` | `.csv` | Stream/Table | Batch | No | RFC 4180 comma-separated values. |
| TSV | `tsv`, `tab` | `.tsv`, `.tab` | Stream/Table | Batch | No | Tab-separated values. |
| CBOR | `cbor` | `.cbor` | Stream (multi-doc) | Tree | No | RFC 8949 binary sequence (native tags, bytes, non-string keys). |
| MessagePack | `msgpack`, `mp`, `mpk`, `msgpk` | `.msgpack`, `.mpk` | Stream (multi-doc) | Tree | No | MessagePack binary sequence (native ext/bytes). |
| Protobuf | `protobuf`, `pb`, `proto-wire`, `binpb` | `.pb`, `.binpb` | Tree | Tree | No | Protocol Buffers binary wire (`--proto`, `--proto-message`, or schemaless numeric-key fallback; `bytes` serialize as base64). |
| Textproto | `textproto`, `txtpb`, `pbtxt`, `ascii-proto` | `.textproto`, `.txtpb`, `.pbtxt` | Tree | Tree | Yes | Protocol Buffers TextFormat (`{}`/`<>`, repeated fields, adjacent strings, comments). |
| Apache Parquet | `parquet`, `pq`, `parq` | `.parquet`, `.pq` | Parallel Table | Batch | No | Nested `Struct`/`List`/`Map`, `DataPageV2`, `DELTA_BINARY_PACKED`, `BYTE_STREAM_SPLIT` (rewrite-only). |
| Apache ORC | `orc` | `.orc` | Parallel Table | Batch | No | ORC v0.12, stripe zone maps, RLEv1/RLEv2, `DICTIONARY_V2` (read-only `MAP`/`UNION` writer unsupported; no row-index/bloom pruning). |
| Apache Arrow IPC | `arrow`, `arrow-ipc`, `arrow:file`, `arrow:stream`, `arrows`, `ipc`, `feather` | `.arrow`, `.ipc`, `.feather`, `.arrows` | Stream/Parallel Table | Batch | No | Full Arrow IPC types; file (`--to arrow`) or stream (`--to arrow:stream`). |
| Apache Avro OCF | `avro`, `avro-ocf` | `.avro` | Stream Table | Batch | No | Avro 1.11.1 OCF (`null`/`deflate`/`snappy`/`zstandard`; recursive records, aliases, and `duration` unsupported). |
| Native `.sty` *(experimental)* | `sty`, `styf` | `.sty`, `.styf` | Parallel Table | Batch | No | Experimental `STYF v1.0` single-file columnar binary container (see [Native Formats](native.md) and [STABILITY.md](../STABILITY.md)). |
| SQLite 3 | `sqlite`, `sqlite3`, `sqlite-db`, `db` | `.sqlite`, `.sqlite3`, `.db` | Tree/Table | Single-table | No | Pure-Rust SQLite 3 B-tree reader (`--sheet NAME` selects table; virtual tables unsupported, generated cols read as `NULL`) and single-table writer (`--to sqlite`). |
| Excel (XLSX) | `xlsx`, `xlsm`, `excel` | `.xlsx`, `.xlsm` | Tree/Table | Batch | No | Office Open XML workbook (`--sheet`, `--eval-formulas`). |
| OpenDocument (ODS) | `ods`, `odf`, `opendocument` | `.ods` | Tree/Table | Batch | No | OpenDocument Spreadsheet (`--sheet`, `--eval-formulas`). |
| Markdown | `markdown`, `md` | `.md`, `.markdown` | Markup Tree / Table | Tree/Batch | Yes | CommonMark / GFM markup tree (default `max_nodes = 1M`, raw `<frontmatter lang="...">`), lossless CST edit, tabular views (`--md-view sections\|tables\|code\|links\|frontmatter\|tasks\|blocks`), or GFM pipe table on tabular/JSON outputs (`--max-width`). |
| Aligned table | `table` (`--to` only, or `--table`) | — | — | Display | — | Aligned terminal table (Unicode/ASCII box borders, CJK/emoji widths, `COLUMNS`/`--max-width` clamping, right-aligned numbers, dimmed `null`). |
| Raw output | `raw` (`--to` only) | — | — | Scalar | — | Unquoted raw scalar strings (compact JSON for non-strings). |

Writing a binary format (`cbor`, `msgpack`, `protobuf`, `parquet`, `orc`, `arrow`, `avro`, `sty`, `xlsx`, `ods`) directly to an interactive terminal is refused unless `--force` is passed or output is redirected / sent to `-o FILE`.

### Format-specific options

| Option | Formats | Behaviour |
| --- | --- | --- |
| `--from FORMAT` | All | Force input format (including `toml:1.0` / `toml:1.1`). |
| `--to FORMAT` | All writable + `table`, `markdown`, `raw` | Force output format (including `arrow:stream`, `arrow:file`). Cannot combine with `--table` unless both select `table`. |
| `--table` | Display / `schema` / `check` | Shorthand for `--to table`. Under `stury schema <infer\|migrate\|codegen>` and `stury check --schema` (alias `--schema-table`), `--table NAME` selects the SQL DDL table name instead. |
| `--max-width N` | `table`, `markdown` | Cap rendered column/table width to `N` display columns (overrides terminal width detection). |
| `--dups MODE` | JSON / YAML / object formats | Duplicate object/mapping key handling: `default`, `last` (default on JSON), `first`, `refuse` (default on YAML/TOML), or `all`. |
| `--force` | Binary outputs | Allow writing binary format bytes directly to an interactive TTY. |
| `--facts-policy MODE` | Cross-format `fmt`/`edit`/`patch` | How to handle semantic facts (comments, tags, attributes, styles) unsupported by the target format: `preserve` (default), `drop`, `strict` (error on loss), or `warn`. |
| `--binary-format MODE` | CBOR / MsgPack / Parquet / Arrow / STY → text | Encoding for binary byte scalars in text outputs: `base64` (default) or `hex`. |
| `--show-tags` | CBOR / YAML / MsgPack → JSON | Emit CBOR, YAML, or MessagePack semantic tags as JSON wrapper objects. |
| `--sheet NAME_OR_INDEX` | XLSX / ODS / SQLite | Select worksheet (XLSX/ODS) or table (SQLite) by name or index. |
| `--eval-formulas` | XLSX / ODS | Re-evaluate spreadsheet formulas instead of reading cached cell values. |
| `--expand-env` | Dotenv | Expand `$VAR` and `${VAR}` variable references in Dotenv inputs. |
| `--header` / `--no-header` | CSV / TSV | Force header row interpretation on or off. |
| `--delimiter CHAR` | CSV / TSV | Single ASCII field delimiter byte (accepts `\t` or `tab` for tab). |
| `--quote CHAR` | CSV / TSV | Single ASCII quote byte (default `"`). |
| `--all-strings` | CSV / TSV | Disable CSV/TSV column type inference; read all cells as strings. |
| `--comment CHAR` | CSV / TSV | Single ASCII line-comment prefix byte (e.g. `#`). |
| `--ragged` | CSV / TSV | Tolerate ragged rows (pad/truncate instead of failing). |
| `--out-delimiter CHAR` | CSV / TSV (`--to csv\|tsv`) | Single ASCII output field delimiter byte (accepts `\t` or `tab` for tab). |
| `--out-no-header` | CSV / TSV (`--to csv\|tsv`) | Omit the header row when writing CSV/TSV output. |
| `--crlf` | CSV / TSV (`--to csv\|tsv`) | Emit `\r\n` (CRLF) line endings instead of `\n` when writing CSV/TSV output. |
| `--root NAME` | XML (`--to xml`) | Set the wrapper root element name when writing XML output. |
| `--xinclude` | XML (not `edit`/`patch`/`diff`/`merge`/`inspect`/`config`/`serve`/`mcp`) | Expand sandboxed W3C XInclude 1.0 `<xi:include>` directives (`parse="xml"`/`"text"`, direct-child `<xi:fallback>`). Rejects URI schemes (`://`, `file:`, `http:`, UNC paths) and NUL bytes, checks symlinks (including dangling symlinks) against the sandbox root, detects cycles, and enforces caps (depth `32`, `256` includes, `min(max_memory, 16 MiB)` live + output bytes). |
| `--xinclude-base DIR` | XML with `--xinclude` | Override the sandbox root directory for XInclude `href` resolution (defaults to the input file's directory, or CWD for stdin). Requires `--xinclude`. |
| `--xml-arrays TAG[,TAG...]` | XML | Force listed XML element tag names to always project as arrays even when appearing once. |
| `--xml-mixed MODE` | XML | XML mixed-content handling mode: `preserve`, `text`, or `structured`. |
| `--with-attrs` | XML / HTML | Materialize XML attributes as `@name` keys in projected values. |
| `--yaml-schema MODE` | YAML | Input YAML schema dialect: `core` (default), `json`, `failsafe`, or `1.1`. |
| `--out-yaml-schema MODE` | YAML (`--to yaml`) | Output YAML schema dialect for quoting/typing: `core`, `json`, `failsafe`, or `1.1`. |
| `--md-view VIEW` | Markdown (query / `fmt`) | Project Markdown as a relational table (`sections`, `tables`, `code`, or `links`) across `--sql`, `--sq`, `--jq`, `--table`, and `fmt`. Use `--sheet` / `--all-sheets` with `--md-view tables` to select or union GFM pipe tables. |
| `--proto FILE` | Protobuf | `.proto` (proto2/proto3) schema file for typed binary wire decoding/encoding (jailed offline `import` resolution relative to `FILE`'s directory). |
| `--proto-message NAME` | Protobuf (with `--proto`) | Root message name inside `--proto FILE` (full name or unambiguous short name). |
| `--canonical-jcs` | JSON (`check`/`fmt`/query) | Validate strict RFC 8785 Canonical JSON or emit JCS output (also `--to json:jcs`). |
| `--encoding ENC` | All text inputs | Explicit input text encoding: `auto`, `utf-8`, `utf-16le`, `utf-16be`, `utf-32le`, `utf-32be`, `latin1`, or `windows-1252`. |
| `--encoding-lossy` | All text inputs | Replace invalid input byte sequences with `U+FFFD` during transcoding instead of erroring. |
| `--decompress` | All compressed inputs | Explicitly decompress `gzip`, `zstd`, `lz4`, `bzip2`, or `xz` input streams. |
| `--compress CODEC` | All outputs | Compress output stream with `none`, `gzip`, `zstd`, or `lz4`. |
| `--compress-level N` | Outputs with `--compress` | Integer compression level passed to the output codec (requires `--compress`). |
| `--all-sheets` | XLSX / ODS | Read all worksheets instead of only the active/selected sheet. |
| `--header-row N` | XLSX / ODS | 0-based header row index (`>= 0`). |
| `--values-only` | XLSX / ODS | Read cached cell values only, ignoring formulas/metadata. |
| `--fill-merged` | XLSX / ODS | Propagate merged-cell anchor values into covered cells. |
| `--skip-hidden-sheets` | XLSX / ODS | Skip hidden worksheets when reading workbooks. |
| `--skip-hidden-rows` | XLSX / ODS | Skip hidden rows when reading worksheets. |
| `--skip-hidden-cols` | XLSX / ODS | Skip hidden columns when reading worksheets. |
| `--out-sheet NAME` | XLSX / ODS (`--to xlsx\|ods`) | Target worksheet name when writing spreadsheet outputs. |
| `--xlsx-auto-width` | XLSX (`--to xlsx`) | Auto-fit column widths to cell content. |
| `--xlsx-autofilter` | XLSX (`--to xlsx`) | Enable Excel AutoFilter on the header row. |
| `--xlsx-freeze-header` | XLSX (`--to xlsx`) | Freeze the header row pane in generated workbooks. |
| `--xlsx-shared-strings` | XLSX (`--to xlsx`) | Emit deduplicated `<sst>` shared strings instead of inline strings. |

## Options

### Output & formatting options

| Option | Description |
| --- | --- |
| `-o`, `--output`, `--out FILE` | Write output to `FILE` instead of stdout (atomic temp-file rename on overwrite). Cannot combine with `-i` or `--check`. |
| `-c`, `--compact-output` | Compact single-line output. |
| `-r`, `--raw-output` | Emit raw unquoted strings (note: `-r` means `--recursive` on `fmt` and `edit`). |
| `-j`, `--join-output` | Like `-r`, without a trailing newline after each value. |
| `--raw-output0` | Like `-r`, terminating each value with a NUL (`\0`) byte. |
| `-S`, `--sort-keys` | Sort object/map keys lexicographically. |
| `-a`, `--ascii-output` | Escape non-ASCII characters in output. |
| `-C`, `--color-output` | Force ANSI color output. |
| `-M`, `--monochrome-output` | Disable ANSI color output. |
| `--color MODE` | Set color policy: `auto` (default), `always` (`true`/`1`), or `never` (`false`/`0`). |
| `--indent N` | Indentation width `-1..7` (`-1` selects tab indentation). |
| `--tab` | Indent with tabs (shorthand for `--indent -1`). |
| `--unbuffered` | Flush stdout after each emitted value. |

### Input, framing, binding & query options

| Option | Description |
| --- | --- |
| `-n`, `--null-input` | Evaluate filter once with `null` as input instead of reading stdin/files. |
| `-R`, `--raw-input` | Read input lines as raw strings (with `--peg`, streams line-by-line; with `-F`, tails raw lines). |
| `-s`, `--slurp` | Collect all input values into a single array before running the filter. |
| `-e`, `--exit-status` | Set exit status from the last emitted value (`1` if `false`/`null`, `4` if no output, `0` otherwise). |
| `-f`, `--from-file FILE` | Read filter, edit script, or patch from `FILE`. Auto-detects query language by extension if no language flag is set. |
| `-L`, `--library-path DIR` | Add a directory to the module search path (repeatable). |
| `--arg NAME VALUE` | Bind `$NAME` to string `VALUE` (repeatable). |
| `--argjson NAME JSON` | Bind `$NAME` to parsed JSON `JSON` (repeatable). |
| `--rawfile NAME FILE` | Bind `$NAME` to raw UTF-8 contents of `FILE` (repeatable). |
| `--slurpfile NAME FILE` | Bind `$NAME` to an array of JSON values read from `FILE` (repeatable). |
| `--args` | Consume remaining positional arguments as `$ARGS.positional` strings. |
| `--jsonargs` | Consume remaining positional arguments as `$ARGS.positional` parsed JSON values. |
| `--seq` | Read and write RFC 7464 JSON text sequences (defaults `--from` and `--to` to `json-seq`). |
| `--stream` | Emit jq streaming `[path, leaf]` events (`--jq` only). |
| `--stream-errors` | Implies `--stream`; emit parse errors as `[error_msg, path]` values (`--jq` only). |
| `--with NAME=[FORMAT:]PATH` | Register an auxiliary table or variable (repeatable; names must be unique case-insensitively). |
| `--with-filename` | Promote the hidden `_file` provenance column into `SELECT *` in SQL/relational queries (`_file` and `_format` are always selectable explicitly by name). |
| `--no-filename` | Suppress filename prefixes on multi-file output and diagnostics. |
| `--each` | Evaluate multi-file inputs independently per file rather than merging into one combined stream/table. |
| `--null-missing-columns` | Fill missing columns with `NULL` when unioning heterogeneous files in SQL/relational queries. |
| `--partition-by COL[,COL...]` | Write Hive-partitioned `--to parquet` or `--to arrow` output under `-o <dir>`, stripping partition columns from data files. |
| `--explain` | Print the compiled query/navigation execution plan to stderr and exit `0`. |
| `--explain-analyze` | Execute the query and print the plan plus runtime timings/metrics to stderr. |

### Rewrite, edit, diff, merge, schema & db options

| Option | Applies to | Description |
| --- | --- | --- |
| `-i`, `--in-place` | `fmt`, `edit`, `rewrite`, `patch`, `merge` | Atomically update file(s) in place (refuses compressed files; requires `-r`/`--recursive` on directories). |
| `--check` | `fmt`, `edit`, `patch`, `config` | Exit `1` if any file would change (on `config`, alias for `config validate`). |
| `--diff` | `fmt`, `edit`, `patch` | Print a unified diff preview without writing (exits `1` if changed). |
| `--create`, `--upsert` | `edit` | Create missing parent/leaf keys when assigning paths. |
| `--verify` | `edit`, `patch` | Run post-commit CST verification before writing. |
| `--atomic` | `edit`, `patch` | Stage and verify every target before committing any file via atomic rename (implies `-i`). |
| `--verify-schema FILE` | `edit`, `patch` | Validate every staged output against JSON Schema, SQL DDL, or XSD. |
| `--verify-query EXPR` | `edit`, `patch` | Verify every staged output via query (fails on error, empty result, `false`, or `null`). |
| `--verify-lang LANG` | `edit`, `patch` | Query language for `--verify-query` (default: `jq`; supports `sq`, `sql`, `jsonpath`, `xpath`, `css`). |
| `--edit-anchors` | `edit`, `patch` | Allow unsharing YAML anchors/aliases when editing aliased nodes. |
| `--merge-patch FILE` | `edit`, `patch` | Apply an RFC 7396 JSON Merge Patch file losslessly via CST. |
| `--emit-patch` | `diff` | Emit an RFC 6902 JSON Patch array. |
| `--emit-merge-patch` | `diff` | Emit an RFC 7396 JSON Merge Patch object. |
| `--stat` | `diff` | Print summary counts (`+added`, `-removed`, `~modified`). |
| `--no-moves` | `diff` | Disable move detection on tree diffs. |
| `--key COLS` | `diff`, `merge`, `db import` | Comma-separated primary key column(s) (`merge` accepts a single key column). |
| `--strategy MODE` | `merge` | Conflict resolution strategy: `strict` (alias `fail`, default), `ours`, `theirs`, or `conflict-markers` (alias `markers`). |
| `--ignore-path PTR` | `diff` | Ignore differences under RFC 6901 JSON Pointer `PTR` (repeatable). |
| `--diff3` | `merge` | Emit diff3-style base section (`\|\|\|\|\|\|\|`) inside conflict markers. |
| `--base-label L`, `--ours-label L`, `--theirs-label L` | `merge` | Custom labels for conflict marker headers. |
| `--marker-size N` | `merge` | Conflict marker character width (`1..=64`). |
| `--ours`, `--theirs` | `merge` | Favor ours or theirs on conflicts (mutually exclusive). |
| `--git` | `merge` | Run in Git custom merge-driver compatibility mode. |
| `--install-git`, `--uninstall-git` | `merge` | Register or remove `stury` as a Git merge driver (`info/attributes` locally by default). |
| `--global`, `--repo-attributes` | `merge` | Target user global Git config/`core.attributesFile` or tracked `.gitattributes`. |
| `--dry-run` | `merge` | Print planned Git config and attributes changes without writing. |
| `--enable-xml`, `--enable-lua` | `merge` | Opt in to `*.xml` (auto-excluding OOXML/ODF) or `*.lua` merge patterns with `--install-git`. |
| `--formats LIST`, `--driver-name NAME`, `--stury-bin PATH` | `merge` | Allowlist, custom driver name (default `stury`), and explicit executable path for `--install-git`. |
| `--schema FILE` | `check`/`validate` | Validate inputs against a JSON Schema (Draft-04/06/07/2019-09/2020-12), SQL DDL, W3C XSD 1.0, or XML DTD file. |
| `--schema-draft VER` | `check --schema` | Override JSON Schema draft dialect: `4`, `6`, `7`, `2019-09`, or `2020-12`. |
| `--dtd` | `check` | Validate XML against an external `.dtd` file (`--schema`) or internal `<!DOCTYPE [...]>` subset. |
| `--allow-files` / `--no-file-refs` | `check --schema`, `schema`, `config validate` | Enable (default) or forbid local filesystem `$ref`, `xs:include`, and `xs:import` resolution when loading schemas. |
| `--format-assert` / `--no-format` | `check --schema`, `schema` | Force JSON Schema `format` keyword assertions on or off (overriding the schema dialect default). |
| `--dialect NAME` | `schema infer` | Schema output dialect: `json-schema` (default) or `sql-ddl`. |
| `--two-pass` | `schema infer` | Run two-pass inference (re-validate and widen constraints). |
| `--mode MODE` | `schema impact` | Compatibility direction: `backward` (default), `forward`, or `full`. |
| `--format text\|json` | `check --schema`, `schema impact\|migrate` | Diagnostic/plan output format (`text` default or `json`). |
| `--target TARGET` | `schema codegen` | Codegen target: `rust`, `ts`\|`typescript`, `python`, `sql`, `json-schema`. |
| `--name NAME` | `schema infer\|codegen` | Root type or schema name. |
| `--serde` / `--no-serde` | `schema codegen` | Enable or disable Rust `serde` derives (default: off). |
| `--python-style MODE` | `schema codegen` | Python codegen style: `dataclass` (default) or `typeddict`. |
| `--budget-bytes N` | `db compact` | Incremental maintenance byte budget for compaction. |
| `--cols COLS` | `db index create` | Comma-separated indexed column names. |
| `--limit N` | `db search` | Maximum number of ranked search hits to return (default: `20`). |
| `--require-all` | `db search` | Require every query term to match in at least one indexed field. |
| `--unique`, `--secondary`, `--search` | `db index create` | Mutually exclusive index kind (default: `--unique`). |
| `--weights W[,W...]` | `db index create --search` | Per-column positive finite BM25F weights in `[0.03125, 4095]` (1/16 fixed-point steps). |

Legacy jq flags `--argfile`, `--run-tests`, `--debug-dump-disasm`, and `--debug-trace` are explicitly rejected with exit code `2`.

## Directory walk & ignore rules

Subcommands that accept multiple inputs (`query`, `validate`/`check`, `fmt`, `edit`, `inspect`, `schema infer`) recursively walk directory arguments in deterministic sorted order:

- **Symlink safety:** Uses `lstat` (`symlink_metadata`) only and never follows directory or file symlinks during a walk. Maximum recursion depth is `256`.
- **Automatic skips:** VCS directories (`.git`, `.hg`, `.svn`, `.jj`) and embedded `.dbsty/` database directories are never descended into as plain files. Compressed files (`.gz`, `.gzip`, `.zst`, `.zstd`, `.lz4`, `.bz2`, `.bzip2`, `.xz`) are skipped automatically during `--in-place` walks.
- **Ignore files:** Honors hierarchical `.gitignore` (when inside a Git work tree, including `.git/info/exclude`, linked worktrees, and `core.ignorecase`), `.ignore`, and `.sturyignore`.
- **Format filtering:** Without positive globs, walks pick files whose extension matches a known format (or a `[[rules]]` format in `stury.toml`); if `--from` is set, filters to matching formats (`--from jsonc`/`json5` also matches `.json`).

| Option | Description |
| --- | --- |
| `-g`, `--glob PAT` | Filter walked files with gitignore-style glob patterns (`*`, `?`, `**`, `[abc]`, `{a,b}`, `!negation`; repeatable). |
| `--include PAT` | Alias for adding a positive `--glob` pattern. |
| `--exclude PAT` | Add a negated glob pattern (prepends `!` if absent). |
| `--no-ignore` | Disable `.gitignore`, `.ignore`, and `.sturyignore` filtering. |
| `--hidden` | Include hidden dotfiles/dotdirectories (VCS directories remain skipped). |
| `-r`, `--recursive` | Required to allow `--in-place` rewrites across directory arguments (short form `-r` applies on `fmt` and `edit`). |
| `--files-from FILE` | Read input file paths from `FILE` (or `-` for stdin; supports newline-delimited or NUL-delimited lists; bounded by `min(max_memory, 64 MiB)`). |

## Project configuration (`stury.toml`)

Unless `--no-config` is passed, `stury` discovers configuration in this precedence order:

1. `--config FILE` (explicit)
2. `STURY_CONFIG` environment variable (explicit)
3. Upward search for `stury.toml` starting from the current working directory and stopping at the first `.git` boundary (auto-discovered).

Explicit CLI flags always override `stury.toml` settings. Config files are capped at `16 MiB`, strictly reject unknown keys (with `did you mean` suggestions), and require `version = 1` if `version` is specified.

### Security jail for auto-discovered configs

When `stury.toml` is discovered automatically (not via `--config` or `STURY_CONFIG`), every filesystem path referenced inside it (`defaults.lib_dirs`, `check.baseline`, `rules[].schema`) is strictly jailed to the config's root directory:

- Absolute paths, `..` traversal, `$ORIGIN`, NUL bytes, and remote URI schemes (`://`) are rejected.
- Every path component is inspected with `lstat` before canonicalization so symlinks (including dangling symlinks) escaping the config root are rejected.
- Per-file `[[rules]]` do not apply to files outside the config root unless the config was loaded explicitly.

### Configuration schema & keys

Editor autocomplete and validation are available via the generated JSON Schema at [docs/schemas/stury.schema.json](schemas/stury.schema.json) (`stury config schema`). Add the `#:schema` header comment to the top of `stury.toml`:

```toml
#:schema https://raw.githubusercontent.com/filip-41/stury/main/docs/schemas/stury.schema.json
version = 1

[defaults]
query_lang = "jq"               # jq | sq | sql | jsonpath | xpath | css
color = "auto"                  # auto | always | never
lib_dirs = ["lib"]              # module search dirs (-L)
threads = 4                     # >= 1
max_depth = 256                 # >= 1
max_memory = 268435456          # bytes, >= 1
max_steps = 10000000            # >= 1
max_nodes = 10000000            # >= 1
delimiter = ","                 # single ASCII byte or "\t"/"tab"
comment = "#"                   # single ASCII byte
quote = "\""                    # single ASCII byte
no_header = false
ragged = false
all_strings = false
facts_policy = "preserve"       # preserve | drop | strict | warn
sq_shadowing_keywords = "warn"  # warn | disabled | enforce | strict-enforce

[files]
include = ["config/**"]
exclude = ["vendor/**"]
respect_gitignore = true
hidden = false

[check]
report = "lines"                # lines | json | sarif | github | gitlab | junit
baseline = ".stury-baseline.json"
max_errors = 50                 # >= 1
skip_bad = false
max_bad_rows = 10               # >= 0
max_bad_ratio = 0.05            # 0.0..=1.0

[fmt]
indent = 2                      # 0..=7 (mutually exclusive with tab / compact)
tab = false
compact = false
sort_keys = false
ascii = false
facts_policy = "preserve"       # preserve | drop | strict | warn
report = "lines"                # lines | json | sarif | github | gitlab | junit

[[rules]]
files = ["deploy/**/*.yaml"]    # required, non-empty glob list
exclude = ["deploy/legacy/**"]
format = "yaml"
schema = "schemas/deploy.schema.json"   # set "" in a later rule to clear
indent = 2                      # 0..=7 (or tab / compact)
sort_keys = false
ascii = false
facts_policy = "strict"
delimiter = ","
comment = "#"
quote = "\""
no_header = false
ragged = false
all_strings = false
sheet = "Sheet1"
eval_formulas = false
expand_env = false
```

Matching `[[rules]]` apply in order (later rules override earlier ones; setting `schema = ""` clears an earlier rule's schema).

| Option / Subcommand | Description |
| --- | --- |
| `--config FILE` | Load an explicit `stury.toml` (cannot combine with `--no-config`). |
| `--no-config` | Disable `stury.toml` discovery and `STURY_CONFIG`. |
| `--explain-config` | Print the active config path/root and each file's resolved format, schema, layout, and matched rule indices to stderr. |
| `stury config [show]` | Print resolved configuration (`--to json` for JSON output; `--check` validates instead). |
| `stury config validate` | Validate `stury.toml`, its baseline file, and every schema referenced in `[[rules]]`. |
| `stury config schema` | Emit the JSON Schema (Draft 2020-12) for `stury.toml` (`-o FILE` supported). |

## CI reporting, baselines & quarantine

### CI reporters (`--report` / `--ci-format`)

Supported on `check` / `validate`, `check --schema`, `check --sq`, and `fmt --check`:

| Format | Aliases | Output |
| --- | --- | --- |
| `lines` | `text` | Human-readable `file:line:col: message` lines on stderr (default). |
| `json` | — | Structured JSON report (`version: 1`, `summary`, `diagnostics[]` with `code`, `severity`, `file`, `line`, `column`, `pointer`, `schema_path`, `fingerprint`, optional `offset`/`record`/`format`/`suggestion`). |
| `sarif` | — | SARIF v2.1.0 JSON (`runs[0].tool.driver.rules` + `results[]` with `partialFingerprints` and `physicalLocation`). |
| `github` | `github-actions` | GitHub Actions workflow commands (`::error file=...,line=...,col=...,title=...::message`). |
| `gitlab` | — | GitLab Code Quality JSON array (`description`, `check_name`, `fingerprint`, `severity`, `location`). |
| `junit` | `junit-xml` | JUnit XML `<testsuites>` / `<testsuite>` / `<testcase>` report. |

Every finding receives a deterministic, **line- and column-independent** 64-character lowercase SHA-256 fingerprint derived from `(code, file, pointer, schema_path, detail)` so unrelated line edits do not churn baselines.

### Baseline drift tracking

| Option | Description |
| --- | --- |
| `--baseline FILE` | Suppress findings already recorded in `FILE` (count-aware). Exits non-zero only on new findings. Cannot combine with `--update-baseline`. |
| `--update-baseline FILE`, `--write-baseline FILE` | Atomically write current findings as a sorted version-1 JSON baseline and exit `0`. |
| `--baseline-root DIR` | Root directory used to normalize relative finding paths (precedence: `--baseline-root` > `stury.toml` root > baseline file parent). |
| `--no-baseline` | Ignore a `baseline` configured in `stury.toml`. |
| `--redact POINTER` | Redact values matching the given RFC 6901 JSON Pointer in diagnostics, reports, or output (repeatable). |
| `--max-errors N` | Cap emitted active findings per file to `N` (sets `summary.truncated = true` in JSON reports). |

### Quarantine & circuit breakers

For malformed rows in streaming NDJSON and CSV/TSV inputs:

| Option | Description |
| --- | --- |
| `--quarantine FILE` | Implies `--skip-bad`. Writes each bad record as a compact NDJSON envelope (`record`, `at`, `text` capped at 64 KiB with `truncated: true`, `problem: {title, status, errors}`) to `FILE` (or `/dev/stderr`, `/dev/stdout`; refuses `-`). |
| `--skip-bad` | Skip malformed records/rows instead of aborting immediately. |
| `--max-bad-rows N` | Circuit breaker: abort with exit `5` as soon as bad rows exceed `N` (`N >= 0`, cumulative across files). |
| `--max-bad-ratio R` | Circuit breaker: abort with exit `5` when `bad_rows / total_rows > R` (`0.0..=1.0`, checked mid-stream after 20 rows and always at EOF). |

## Interactive REPL & follow mode

### Interactive REPL (`stury repl` / `stury --repl`)

Launch with `stury repl [OPTIONS] [FILE]` or `stury --repl [OPTIONS] [FILE]` (defaults to `null` input if no file is given; accepts at most one initial file).

- Multi-line expressions continue automatically on unclosed strings, `()`, `[]`, `{}`, block comments, or an odd trailing `\`.
- Pressing `Ctrl-C` cancels an in-flight query or clears a pending multi-line buffer; pressing `Ctrl-C` twice on an empty prompt exits cleanly.
- Keeps up to 512 expressions in session history and supports all languages except `--peg`.

| REPL command | Action |
| --- | --- |
| `:lang [sq\|jq\|sql\|jsonpath\|xpath\|css]` | Show or switch the active query language. |
| `:load <FILE>` | Load a new input document (respecting `:from` override and resource caps). |
| `:to [FORMAT\|table\|raw]` | Show or switch the output format. |
| `:from [FORMAT\|auto]` | Show, set, or reset (`auto`) the input format override. |
| `:schema` | Infer JSON Schema (Draft 2020-12) for the loaded document. |
| `:history` | Print session expression history. |
| `:clear` | Clear terminal screen / reset multi-line buffer. |
| `:help`, `:?` | Print REPL command reference. |
| `:quit`, `:q`, `:exit` | Exit the REPL cleanly. |

### Incremental file tailing (`-F` / `--follow`)

Tail one or more named NDJSON, RFC 7464 JSON-seq (`--seq`), or raw-line (`-R`) files with bounded per-record memory (`--max-memory`, default `64 MiB` carry cap). Automatically detects file truncation (`size < pos`) and Unix log rotation (inode/device change or unlink), flushes after every emitted event, and exits `130` on `SIGINT`. Cannot follow stdin (`-`), directories, or combine with subcommands, `--slurp`, `--null-input`, `--stream`, `--in-place`, `--check`, or `--diff`.

| Option | Description |
| --- | --- |
| `-F`, `--follow` | Follow growing NDJSON, JSON-seq, or raw-line files. |
| `--follow-poll-ms N` | Idle poll interval in milliseconds (default: `25`). |
| `--from-start` | Start reading from byte `0` (default: tail from EOF). |
| `--follow-max-events N` | Stop cleanly with exit `0` after emitting `N` output events or windows. |
| `--every DUR` | Aggregate streaming records into tumbling windows (e.g. `500ms`, `5s`, `1m30s`). |
| `--window DUR` | Sliding window span (must be an integer multiple of `--every`, max 360 panes). |
| `--emit-empty` | Emit empty windows on idle ticks (catch-up capped at 10 ticks). |
| `--no-window-meta` | Suppress `_window_start`, `_window_end`, and `_window_count` fields. |

## Persistent daemon (`serve`) & MCP server (`mcp`)

### `stury serve`

Runs a persistent request/response server with a bounded LRU cache of compiled queries and parsed schemas (`--max-cache` entries, default `128`, `0` disables; byte cap defaults to `16 MiB`, or `max_memory / 4` when `--max-memory` is set).

| Option | Description |
| --- | --- |
| `--stdio` | Serve newline-delimited requests over stdin/stdout (mutually exclusive with `--socket`). |
| `--socket PATH` | Listen on a Unix domain socket (Unix only). Atomically binds a temp socket, sets mode `0600`, renames into `PATH`, removes stale sockets safely, refuses live/non-socket paths, and unlinks `PATH` on exit. Per-connection read/write timeout is 30 s. |
| `--db DIR` | Keep a warm `.dbsty/` database open for `db_*` operations (`busy_timeout_ms = 5000`; closed cleanly on shutdown). |
| `--baseline-root DIR` | Workspace root jail for file path parameters (`path`, `old_path`, `new_path`, `base_path`, `ours_path`, `theirs_path`, `schema_path`; defaults to cwd). |
| `--max-cache N` | Maximum cached compiled queries and schemas (`0` disables; default `128`). |
| `--max-request-bytes N` | Maximum single request payload in bytes (default: `4194304` / 4 MiB, further capped by `--max-memory`). |
| `--conn-timeout S` | Per-connection total timeout in seconds (`>= 1`). |
| `--idle-timeout S` | Connection idle timeout in seconds (`>= 0`; `0` disables). |
| `--request-timeout S` | Per-request execution timeout in seconds (`>= 1`). |
| `--max-conns N` | Maximum concurrent socket connections (`>= 1`). |

`stury serve` accepts both **NDJSON op objects** (`{"id": 1, "op": "query", ...}` → `{"id": 1, "ok": true, ...}`) and **JSON-RPC 2.0 envelopes** (`{"jsonrpc": "2.0", "id": 1, "method": "query", "params": {...}}`):

| Operation (`op` / `method`) | Key fields / params |
| --- | --- |
| `ping`, `version` | Returns `{version, isa}`. |
| `stats` | Returns `{requests, cache: {entries, max, bytes, hits, misses, evictions}}`. |
| `query` | `filter`, `data`/`raw`/`input` (or workspace-jailed `path`), optional `lang` (`jq` default, or `defaults.query_lang` in `stury.toml`), `format`, `params` (JSON object binding `$name` in SQL and `args.<name>` in `sq`), `xpath_ns`, `md_view`, `sheet`, `all_sheets`, `to`. In `sql`, workspace-jailed `FROM '<glob>'` and `read_*` / `read_docs(...)` table functions are supported directly. Returns `{results, cached}` or `{output, cached}`. |
| `validate`, `check` | `data`/`raw`/`input` or `path`, optional `format` (delegates to `schema.check` if `schema` or `schema_path` is provided). Returns `{valid, format[, error]}`. |
| `convert`, `fmt` | `data`/`raw`/`input` or `path`, `from`, `to`, optional `compact`, `sort_keys`. Returns `{output, from, to}`. |
| `diff` | `old` (`a`) or `old_path`, `new` (`b`) or `new_path`, optional `format`/`from`, `key`, `emit_patch`. Returns `{equal, ops[, patch]}`. |
| `edit` | `data`/`raw`/`input` or `path`, optional `format`/`sheet`, and `filter`, `patch`, or `merge_patch`, plus optional `create`, `verify`, `edit_anchors`, `in_place`, `dry_run`. Returns `{changed[, output, path, diff, written]}`. |
| `edit.batch` | `files` (paths or per-file edit objects), optional shared `filter`/`patch`/`merge_patch`, `verify_schema`/`verify_schema_path`, `verify_query`/`verify_lang`, `create`, `verify`, `edit_anchors`, `in_place`, `dry_run`. Atomically stages and verifies all files before committing. |
| `patch` | `data`/`raw`/`input` or `path`, optional `format`/`sheet`, and `patch` (RFC 6902) or `merge_patch` (RFC 7396), plus optional `verify`, `edit_anchors`, `in_place`, `dry_run`. Returns `{changed[, output, path, diff, written]}`. |
| `merge` | `base`/`ours`/`theirs` or `base_path`/`ours_path`/`theirs_path`, optional `format`, `strategy`, `diff3`, `key`, `in_place`, `dry_run`. Returns `{clean, changed[, output, path, conflicts, conflict_count, diff, written]}`. |
| `inspect` | `data`/`raw`/`input` or `path`, optional `format`. Returns `{format, bytes, root_kind[, len, keys]}`. |
| `outline` | `data`/`input` or `path`, optional `format`, `table`, `budget_bytes`, `budget_tokens`, `max_depth`, `sample_values`, `path_style` (`jq`, `sq`, `json-pointer`), `output` (`text`, `json`). Returns budget-bounded structural outline. |
| `schema.check` | `schema` or `schema_path`, `data`/`raw`/`input` or `path`, optional `format`, `dialect` (`json-schema`, `sql-ddl`, `xsd`). Returns `{valid, error_count, errors, cached}`. |
| `schema.infer` | `data`/`raw`/`input` or `path`, optional `format`, `dialect` (`json-schema`, `sql-ddl`). Returns `{schema}`. |
| `schema.impact` | `old_schema`/`new_schema` or `old_path`/`new_path`, optional `dialect`, `mode` (`backward`, `forward`, `full`). Returns compatibility verdict and verified counterexamples. |
| `db_status` | Requires `--db`. Returns database status (UUID, generation, commit seq, tables, indexes, segment stats). |
| `db_query` | Requires `--db`. `sql` (or `query`), optional `params` JSON object binding `$name` parameters. Returns `{columns, rows, row_count}`. |
| `db_get` | Requires `--db`. `table`, `pk` (scalar or array; alias `key`). Returns `{found, row}`. |
| `db_put` | Requires `--db`. `table`, `row` (object or array) or `rows` (array of rows). Returns `{commit_seq, written}`. |
| `db_delete` | Requires `--db`. `table`, `pk` (scalar or array; alias `key`). Returns `{commit_seq}`. |
| `db_search` | Requires `--db`. `table`, `index`, `query`, optional `limit`. Returns `{hits, count}`. |
| `db_compact` | Requires `--db`. Optional `budget_bytes` (incremental maintenance; omit for full compaction). Returns compaction counters. |

### `stury mcp` / `stury --mcp`

Runs a Model Context Protocol (MCP) JSON-RPC 2.0 server over stdio (default) or opt-in loopback-only Streamable HTTP (`--http <ADDR>`, accepting `127.0.0.1`, `[::1]`, or `localhost` on `POST /mcp` with strict `Origin` validation). Accepts `--baseline-root DIR` (workspace root jail for file path and resource parameters; defaults to cwd), `--max-cache`, `--max-request-bytes`, `--max-conns`, `--idle-timeout`, and resource limits (`--socket` is not supported). Handles both newline-delimited JSON-RPC and LSP-style `Content-Length` framing over stdio, negotiating protocol versions `2025-11-25`, `2025-06-18`, `2025-03-26`, and `2024-11-05` (unknown or newer client versions negotiate to `2025-11-25`).

See [Using stury as an MCP server](guides/mcp.md) for client configs (Claude Code, Claude Desktop, Cursor) and workspace-jail details, and [docs/agent-skill.md](agent-skill.md) for agent usage patterns.

- **Methods:** `initialize`, `notifications/initialized` (and other notifications), `ping`, `tools/list`, `tools/call`, `resources/list`, `resources/templates/list`, `resources/read`, `prompts/list`, `prompts/get`.
- **Resources:** `stury://formats`, `stury://languages`, `stury://help/<topic>`, and workspace-jailed `file://<path>` files under `--baseline-root`.
- **Prompts:** `inspect_and_query`, `safe_edit`, `schema_validate_and_check`, `diff_and_merge`.
- **Exposed tools:**
  - `stury_query`: evaluate `jq` (default, or `defaults.query_lang`), `sq`, `sql`, `jsonpath`, `xpath`, or `css` queries (inline, workspace-jailed `path`, or workspace-jailed SQL `FROM '<glob>'` / `read_*` / `read_docs(...)` with optional `params`).
  - `stury_validate`: validate syntax across supported formats.
  - `stury_convert`: convert between formats (`compact`, `sort_keys`).
  - `stury_diff`: semantic structural diff and optional RFC 6902 JSON Patch.
  - `stury_edit`: lossless CST or spreadsheet edit (`filter`, `patch`, `merge_patch`, `in_place`, `dry_run`).
  - `stury_edit_batch`: atomically edit multiple workspace files with optional shared/per-file schema or query verification before committing.
  - `stury_merge`: guarded 3-way lossless CST merge (`strategy`, `diff3`, `key`, `in_place`, `dry_run`).
  - `stury_inspect`: inspect format, size, root kind, and keys.
  - `stury_outline`: produce a budget-bounded structural outline with exact copyable paths (`jq`, `sq`, or `json-pointer`).
  - `stury_schema_check`: validate against JSON Schema, SQL DDL, or XSD.
  - `stury_schema_infer`: infer JSON Schema or SQL DDL from sample data.
  - `stury_schema_impact`: check schema compatibility and return verified counterexamples.

### `stury lsp`

Runs a synchronous stdio Language Server Protocol (LSP) server using strict `Content-Length` JSON-RPC 2.0 framing (no `--socket` or `--http`). Provides syntax and offline schema diagnostics (`--schema PATH` supporting JSON Schema, SQL DDL, XSD, and DTD with cooperative cancellation and debounce), hover, document symbols, completion, strict-JSON quick-fix/sort-keys code actions, and lossless CST formatting.

| Option | Description |
| --- | --- |
| `--stdio` | Use strict `Content-Length` JSON-RPC 2.0 over stdio (default). |
| `--schema PATH` | Offline schema file (JSON Schema, SQL DDL, XSD, or DTD). |
| `--from FMT` | Force document format when URI extension is absent. |
| `--no-formatting` | Disable `textDocument/formatting` capability. |
| `--max-doc-bytes N` | Maximum open document size in bytes (default: `8 MiB`). |
| `--max-docs N` | Maximum simultaneously open documents (default: `64`). |
| `--max-request-bytes N` | Maximum incoming JSON-RPC body size in bytes (default: `16 MiB`). |

## Resource limits

All resource limits take plain positive integers (`>= 1`, no unit suffixes) and can also be set under `[defaults]` in `stury.toml`:

| Option | Description |
| --- | --- |
| `--threads N` | Worker thread count for parallel scans, walks, and `db` import/export (inputs `< 256 KiB` run inline with zero thread-pool overhead). |
| `--max-depth N` | Maximum nesting depth for parsing, schemas, and query compilation/evaluation. |
| `--max-steps N` | Maximum evaluation steps for `sq`/`jq`/nav queries, `check --sq`, and `check --schema`. |
| `--max-nodes N` | Maximum tape/tree nodes per document. |
| `--max-memory N` | Query-engine reservation budget and input-size cap in bytes: triggers disk spilling via `TempSpillIo` on spillable operators (hash aggregates, joins, sorts, windows) and bounds file reads, decompression, `--files-from`, baselines, `--follow` carry buffer, XInclude expansion, and `serve`/`mcp` request & cache caps. Because OS allocations, allocator arenas, and format scan buffers live outside the reservation pool, peak process RSS may exceed `N`. |

## Builtins beyond jq 1.8.2

When invoked with `--jq`, `stury` implements the jq 1.8.2 standard library (modules, `import`/`include`, `-L`, regexes, streaming, `halt`/`halt_error`, `INDEX`/`JOIN`) and adds:

- **Facts and markup attributes:** `.@comment` (aliases `.@comment_head`, `.@head_comment`), `.@comment_inline` (alias `.@inline_comment`), `.@comment_foot` (aliases `.@foot_comment`, `.@footer_comment`), `.@tag`, `.@anchor`, `.@alias`, `.@style`, `.@template_syntax`, `.@name`, `.@namespace`, `.@content`, `.@pi`, `.@doctype`, `.@directives`, `.@attrs`, and XML/HTML attribute steps `.&attr`. In path arrays, these appear as `{"fact": "..."}` or `{"fact": "attribute", "name": "..."}`.
- **Statistics:** `avg`, `avg(f)`, `quantile($p)`, `quantile($p; f)`, `median`, `median(f)`, `variance`, `variance(f)`, `stddev`, `stddev(f)`, `frequency`, `frequency(f)`.
- **Set operations & table reshaping:** `union($b)`, `intersect($b)`, `except($b)`, `fill_forward`, `melt($ids)`, `melt($ids; $kname; $vname)`, `pivot($ids; $kcol; $vcol)`.
- **Encoding, hashing, timestamps & IDs:** `hex_encode`, `hex_decode`, `base64url_encode`, `base64url_decode`, `@base32`, `@base32d`, `md5`, `sha256`, `fromrfc3339`, `torfc3339`, `uuid_v4`, `uuid_v7`.

For broader data-analysis, networking, parsing, and lossless editing builtins (including `std/encode`, `std/crypto`, `std/stats`, and `std/net`), use `--sq` (or set `defaults.query_lang = "sq"` in `stury.toml`) or embed `~sq{...}` inline.

## Differences from jq 1.8.2

Under `--jq`, `stury` tracks jq 1.8.2 closely (cataloged per-test divergences live in `tests/fixtures/jq/divergences.tsv` and engine-level exclusions live in `tests/it/jq_conformance.rs`, covering Oniguruma-only regexes, lone-surrogate inputs, overflow/Infinity cases, and deep-`paths` budgets). The intentional differences are:

- **Strict RFC 8259 JSON:** Rejects what jq's own parser repairs or extends: leading zeros (`01`), lone UTF-16 surrogate escapes (`\uDC00` and `\uD800`), `NaN`/`Infinity` literals, and invalid UTF-8 whenever parsing `.json` files, `--from json`, or `fromjson`. Untyped stdin without `--from` runs format sniffing, which auto-detects JSON5 syntax (such as `NaN`, `Infinity`, `+1`, `.5`, or unquoted keys) as `json5`; pass `--from json` on stdin to enforce strict RFC 8259 JSON. Pass `--from jsonc` for comments/trailing commas or `--from json5` for JSON5 1.0.0.
- **Exact integers and IEEE 754 doubles (no `decNumber`):** Integers stay exact past `2^53` in arithmetic (including `+ 0`), whereas non-integer decimals are IEEE 754 `f64` doubles (`have_decnum` and `have_literal_numbers` are `false`). Computed `-0.0` prints as `0` and infinities serialize as `null` in JSON.
- **Native `bytes` type:** Binary byte strings from CBOR, MessagePack, Arrow, and YAML `!!binary` have `type == "bytes"`, `length` equal to byte count, native lexicographic ordering distinct from strings, and serialize to JSON as RFC 4648 base64 (or hex via `--binary-format hex`).
- **Format-aware paths & `@csv`/`@tsv` diagnostics:** `{"fact": "..."}` path steps address node facts rather than failing as "cannot index with object"; `@tsv` errors name `tsv` instead of `csv`; `@base32`/`@base32d` are supported; and `builtins` includes `stury`'s extensions above.
- **Evaluator refinements:** `limit(n; expr)` and `skip(n; expr)` validate that `n` is numeric eagerly; update bodies destructuring with `?//` evaluate cleanly; right-hand sides of update operators evaluate as plain values; and `sort`/`sort_by`/`group_by`/`unique_by` preserve input order on `nan` keys.
- **Cross-platform consistency & math:** `strftime` follows glibc C-locale formatting across all OSes, `gamma` is log-gamma (`lgamma`), `gmtime` handles years past `2^31` without 32-bit `tm_year` wraparound, `strptime` computes weekday from the date, and math functions (`erf`, `erfc`, `jn`, `yn`) are pure Rust (bit-exact across platforms; `sin`/`cos`/`tan`/`exp`/`pow` may differ within 1 ULP from platform `libm`).
- **Regular expressions:** Uses `stury`'s linear-time regex engine (no ReDoS backtracking limits on ambiguous loops such as `(a|b)(a|aa)+c`) with Unicode 17.0 character properties.
- **Omitted jq flags:** `--argfile` (use `--slurpfile`), `--run-tests`, `--debug-dump-disasm`, and `--debug-trace` are rejected with exit code `2`.

## Exit codes & environment

### Exit codes

| Code | Meaning |
| --- | --- |
| `0` | Success (valid input, equal documents, clean `--check`, or baseline updated). |
| `1` | Falsy last result (`false`/`null`) under `-e`, differences found (`diff`), merge conflict (`merge`), validation/schema/`check --sq` findings, incompatible `schema impact`, or dirty files under `--check`/`--diff`. |
| `2` | CLI usage error, invalid or conflicting flag, config error (`stury.toml`), schema parse error, or I/O open error. |
| `3` | Query, edit script, or PEG grammar compile error. |
| `4` | No output values produced under `-e`/`--exit-status`. |
| `5` | Runtime error, input parse error (`validate`), quarantine circuit-breaker trip, or resource-limit error. |
| `130` | Interrupted by `SIGINT` / `Ctrl-C`. |
| `141` *(Unix `SIGPIPE`)* | Broken stdout pipe (re-raises `SIGPIPE` cleanly on Unix). |

Under `--jq`, `halt_error(N)` exits with caller-specified code `N` and matches `jq 1.8.2` stderr output verbatim: `null` prints nothing, strings print raw unquoted bytes without adding a newline or `jq: error:` prefix, and other JSON values print compact JSON followed by a newline (`halt` exits `0` silently).

### Environment variables

| Variable | Effect |
| --- | --- |
| `STURY_CONFIG` | Explicit path to `stury.toml` (used when `--config` and `--no-config` are not passed). |
| `NO_COLOR` | When non-empty, disables automatic ANSI color unless `-C`/`--color always` is set. |
| `CLICOLOR_FORCE` | When non-empty and not `"0"`, enables automatic ANSI color unless `-M`/`--color never` or `NO_COLOR` is set. |
| `CLICOLOR` | When `"0"`, disables automatic ANSI color under `--color auto`. |
| `JQ_COLORS` | Colon-separated SGR color palette used when colorized JSON output is enabled. |
| `COLUMNS` | Terminal width override (`>= 20`, default `120`) for `--table` / `--to table` clamping. |
| `LC_ALL`, `LC_CTYPE`, `LANG` | Checked for `UTF-8` to select Unicode vs. ASCII box borders in `--table`. |

Color precedence: `-C`/`-M`/`--color` > `NO_COLOR` > `CLICOLOR_FORCE` > `CLICOLOR` > TTY detection. Inside `--jq`, the `env` builtin exposes process environment variables.

## Shell completions

Generate completion scripts for any supported shell (`bash`, `zsh`, `fish`, `powershell`/`pwsh`/`ps`, `elvish`):

```sh
stury completions bash       > ~/.local/share/bash-completion/completions/stury
stury completions zsh        > "${fpath[1]}/_stury"
stury completions fish       > ~/.config/fish/completions/stury.fish
stury completions powershell > stury.ps1
stury completions elvish     > ~/.config/elvish/lib/stury.elv
```

See [Installing stury](install.md#shell-completions) for shell profile activation details.

## See also

- [Task-oriented guides (`docs/guides/`)](guides/README.md)
- [Stury Query (`sq`) reference](sq/README.md)
- [Rust library guide](guide.md)
- [Installing stury](install.md)
- [Native storage formats (`.sty` & `.dbsty/`)](native.md)
- [Architecture overview](architecture.md)
- [C API reference](capi.md)
- [Schema engine and conformance](schema-conformance.md)
- [Stability policy](../STABILITY.md)
