# stury command line

`stury` queries, edits, validates, and converts structured data from the command line using jq, SQL, Stury Query (`sq`), JSONPath, XPath, or CSS across JSON, YAML, TOML, XML, HTML, CSV, CBOR, MessagePack, Arrow, Parquet, spreadsheet, and native `.bstury` formats. Diagnostic messages start with `stury:` (filter errors use `jq:` where matching jq), and exit codes match jq 1.8.2 ([Errors and exit codes](#errors-and-exit-codes)).

Besides running filters, `stury` has twelve subcommands:

- **`stury check`**: validates syntax, duplicate-key policy, and optional JSON Schema, SQL DDL, XSD, or DTD schemas, with `lines`, structured `json`, SARIF v2.1.0 (`sarif`), GitHub Actions (`github`), GitLab Code Quality (`gitlab`), or JUnit XML (`junit`) reports, plus `--baseline` / `--update-baseline` suppression.
- **`stury fmt`**: reformats or transcodes inputs across formats, optionally validating against a schema first, with `--in-place`, `--check`, and unified `--diff` (`-d`).
- **`stury edit`**: applies a jq filter, `--sq` update block, or RFC 6902 / RFC 7396 patch and splices changes back into the input's own bytes, preserving untouched formatting and comments.
- **`stury diff`**: compares two documents (structural diff, RFC 6902 JSON Patch, RFC 7396 Merge Patch, or inferred `--shape`) or compares two schemas for compatibility (`stury schema diff`).
- **`stury merge`**: performs a syntax- and schema-aware 3-way structural merge across structured formats with transparent `diff3` fallback and Git merge-driver support (`--git`, `--install-git`).
- **`stury inspect`**: prints schema, column, sheet, batch, row-group, or structural document metadata as JSON across all supported formats (Parquet, Arrow IPC, XLSX, ODS, `.bstury`, CSV/TSV/DSV, JSON, NDJSON, YAML, TOML, XML, HTML, CBOR, MessagePack, dotenv, INI, HCL, JSONC, JSON5).
- **`stury schema`**: infers a JSON Schema from data (`infer`), generates valid or invalid samples (`sample`), generates Odin types (`odin`), or runs `check` and `diff`.
- **`stury config`**: prints or validates the active project configuration (`stury.toml`), or prints the bundled JSON Schema (`stury config schema`).
- **`stury serve`**: runs a persistent line-delimited JSON (NDJSON) server over a local Unix domain socket (Unix), named pipe (Windows), or `--stdio` (all platforms) with S3-FIFO caching for compiled filters, schemas, and parsed documents.
- **`stury db`**: manages a directory-backed, indexed, lossless multi-format filestore (`.stdb/`) with CRUD, directory `sync`/`export`, surgical raw-sidecar edits, equality hash indexes accelerating SQL/`sq` joins, and store-wide UTF-8 trigram fuzzy `search`.
- **`stury completions`**: prints shell completion scripts for `bash`, `zsh`, or `fish` to stdout.
- **`stury help`**: prints top-level or per-subcommand usage (`stury help [subcommand]`, `stury help schema <verb>`, `stury help db index`).

**Contents:** [Quick examples](#quick-examples) · [Positional arguments and subcommands](#positional-arguments-and-subcommands) · [Options](#options) · [Formats](#supported-formats) · [Subcommands](#subcommands) · [Project configuration](#project-configuration-sturytoml--sturytoml) · [Builtins beyond jq 1.8.2](#builtins-beyond-jq-182) · [Errors and exit codes](#errors-and-exit-codes) · [Differences from jq 1.8.2](#differences-from-jq-182)

The examples assume `stury` is on `PATH`. Otherwise build `build/stury` with `make build-cli`.

<details>
<summary>Full command synopsis</summary>

```sh
stury [-c] [-r] [-j] [--raw-output0] [-a] [-S] [-C|-M] [--tab|--indent N] [--unbuffered]
      [-o|--output FILE] [--max-width N]
      [-n] [-R] [-s] [-e] [-f FILE] [-L DIR] [--seq] [--stream] [--stream-errors]
      [--repl] [--jsonpath|--sql|--sq [--sq-shadowing-keywords MODE]|--xpath [--xpath-ns P=URI]...| --css]
      [--from FORMAT] [--to FORMAT] [--root NAME] [--xml-mixed reject|allow] [--with-attrs] [--dups POLICY]
      [--where] [--path-out jq|jsonpath|xpath|css]
      [--xinclude [--xinclude-base DIR]]
      [--compress MODE] [--compress-level 1..9] [--decompress MODE] [--zstd-dict FILE]
      [--encoding NAME] [--encoding-lossy]
      [--with NAME=[FORMAT:]PATH]... [--follow] [--sample N [--seed N]] [--each] [--no-filename]
      [-g|--glob GLOB]... [--files-from FILE] [--no-ignore]
      [--skip-bad] [--quarantine FILE] [--explain|--explain-analyze]
      [--threads N] [--max-depth N] [--max-memory N] [--max-steps N] [--max-nodes N]
      [FORMAT OPTIONS] [--arg NAME VALUE] [--argjson NAME JSON] [--rawfile NAME FILE]
      [--slurpfile NAME FILE] [FILTER] [FILE...] [--args STRING...|--jsonargs JSON...]

stury check [--from FORMAT|--seq] [--canonical-jcs] [--xml-arrays auto|always|schema] [--dups POLICY]
            [--schema FILE [--table NAME] [--schema-ref DIR] [--schema-draft D] [--format-assert]
             [--no-format NAME[,NAME...]]... [--max-errors N] [--redact /PTR]...]
            [--report lines|json|sarif|github|gitlab|junit]
            [--baseline FILE | --update-baseline FILE]
            [-g|--glob GLOB]... [--files-from FILE] [--no-ignore]
            [--skip-bad] [--quarantine FILE] [--threads N] [BUDGET OPTIONS] [FILE...]
stury check --filter EXPR [--jsonpath|--sql] --schema FILE [-n] [-s] [-R] [-L DIR]
            [--from FORMAT] [--no-header] [--infer] [--schema-ref DIR] [--schema-draft D]
            [--format-assert] [--no-format NAME[,NAME...]]... [--max-errors N]
            [--report lines|json|sarif|github|gitlab|junit]
            [--baseline FILE | --update-baseline FILE]
stury check --filter -f FILTER_FILE [--jsonpath|--sql] --schema FILE [...]
stury check -f --filter FILTER_FILE [--jsonpath|--sql] --schema FILE [...]
stury check --sq (FILTER | -f FILE) [--sq-shadowing-keywords MODE] [--from FORMAT]
            [--arg NAME VALUE | --argjson NAME JSON]... [--with NAME=[FORMAT:]PATH]...
            [--max-errors N] [--report lines|json|sarif|github|gitlab|junit]
            [--baseline FILE | --update-baseline FILE] [--no-baseline] [--baseline-root DIR]
            [--explain-config] [BUDGET OPTIONS] [FILE...]

stury fmt [--from FORMAT] [--to FORMAT] [--xml-arrays auto|always|schema] [--xml-mixed reject|allow] [--with-attrs] [--dups POLICY]
          [--schema FILE [--table NAME] [--schema-ref DIR] [--schema-draft D] [--format-assert]
           [--no-format NAME[,NAME...]]... [--max-errors N]]
          [--range L:C-L:C]
          [-i|--in-place|--check [--report lines|json|sarif|github|gitlab|junit]|-d|--diff]
          [-c|--indent N|--tab] [-S] [-a] [--facts]
          [-g|--glob GLOB]... [--files-from FILE] [--no-ignore] [--threads N] [FILE...]

stury edit --sq [-i|--in-place|--check|-d|--diff] [--sq-shadowing-keywords MODE] [--arg/--with] (-f FILE | <expr>) [file...]
stury edit [--from FORMAT|--seq|-R] [-s] [--reflow] [--edit-anchors] [--doc-where EXPR]
           [-i|--in-place|--check [--report lines|json|sarif|github|gitlab|junit]|-d|--diff]
           [-c|--indent N|--tab] [-S] [-a] [-e] [-f FILE] [-L DIR] [--arg...]
           [-g|--glob GLOB]... [--files-from FILE] [--no-ignore]
           [--threads N] [BUDGET OPTIONS] FILTER [FILE...]
stury edit [--from FORMAT|--seq] [--to FORMAT] [--facts] [--reflow] [--edit-anchors] [--doc-where EXPR]
           [-i|--in-place|--check [--report lines|json|sarif|github|gitlab|junit]|-d|--diff]
           [-c|--indent N|--tab] [-S] [-a] [-e]
           [-g|--glob GLOB]... [--files-from FILE] [--no-ignore]
           [--threads N] [BUDGET OPTIONS] (--patch FILE | --merge-patch FILE) [FILE...]

stury diff [--from FORMAT] [--emit-patch|--emit-merge-patch] [--set|--position] [--key [PATH=]MEMBER]...
           [--ignore-path /PTR]... [-C|-M] [--facts] [--report json] OLD NEW
stury diff --shape [--from FORMAT] [--compat backward|forward|full [--allow-unknown] [--report lines|json|sarif|github|gitlab|junit]]
           [--report json] [--ranges] OLD NEW
stury schema diff [--compat backward|forward|full [--allow-unknown] [--report lines|json|sarif|github|gitlab|junit]]
           [--table NAME] [--schema-ref DIR] [--schema-draft D] [--format-assert] [--no-format NAME[,NAME...]]... [--report json] OLD NEW

stury inspect [--from FORMAT] [--to FORMAT] [-c|--indent N|--tab] [-S] [-a]
              [--decompress MODE] [--zstd-dict FILE] [--encoding NAME] [--encoding-lossy]
              [-g|--glob GLOB]... [--files-from FILE] [--no-ignore] [FILE...]

stury schema infer [--from FORMAT] [--to FORMAT] [--infer] [--ranges]
                   [-g|--glob GLOB]... [--files-from FILE] [--no-ignore]
                   [--threads N] [LAYOUT] [FILE...]
stury schema sample [--from FORMAT] [--to FORMAT] [--count N] [--depth N] [--seed N] [--invalid] [--comments]
                    [--table NAME] [--format-assert] [--no-format NAME[,NAME...]]... [--schema-ref DIR] [--schema-draft D] [LAYOUT] SCHEMA
stury schema odin [--from FORMAT] [--package NAME] [--table NAME] [--format-assert] [--no-format NAME[,NAME...]]...
                  [--schema-ref DIR] [--schema-draft D] SCHEMA
stury schema diff [DIFF OPTIONS] ...

stury config [--to json|--check] | stury config schema [-o FILE]

stury serve (--socket PATH | --stdio) [--max-cache N] [--max-request-bytes N]
            [--request-timeout MS] [--idle-timeout MS] [--conn-timeout MS]
            [--max-conns N] [--allow-files] [--dups POLICY] [--schema-ref DIR]
            [--schema-draft D] [--format-assert] [--no-format NAME[,NAME...]]... [-L DIR]... [BUDGET OPTIONS]
            [--config FILE|--no-config]

stury db <init|put|get|edit|rm|mv|ls|stat|compact|sync|export|index|query|search> [OPTIONS] ...

stury completions <bash|zsh|fish>

stury help [SUBCOMMAND] | stury help schema <infer|sample|odin|diff> | stury help db index
stury help <jq|sql|sq|jsonpath|xpath|css|formats|json|csv|yaml|xml|html|toml|dotenv|ini|hcl|properties|lua|cbor|msgpack|bstury|columnar|sheet|table|markdown>

stury -h | -V | --build-configuration
```

</details>

## Quick examples

All file-based examples below use sample files shipped in [docs/demo/files/](demo/files/).

```sh
# Query JSON with jq
echo '{"a": {"b": [1, 2, 3]}}' | stury '.a.b[]'

# Query with RFC 9535 JSONPath
echo '{"items": [{"name": "a", "n": 2}, {"name": "b", "n": 8}]}' \
  | stury --jsonpath '$.items[?@.n > 5].name'

# Query any format with Stury Query (`sq`)
stury --sq 'for s in input.services { yield { s.name, replicas: s.replicas } }' docs/demo/files/services.yaml

# Query any format with stateless SQL (JOINs, window functions, WITH RECURSIVE, subqueries, PIVOT/UNPIVOT, DESCRIBE/SUMMARIZE, ~jq/~jsonpath/~css/~xpath/~sq/~peg embeds)
stury --infer --sql "SELECT country, SUM(population) AS total, RANK() OVER (ORDER BY SUM(population) DESC) AS rnk FROM input GROUP BY country" --to markdown docs/demo/files/cities.csv
stury --sql "SELECT s.name, o.owner FROM ~jq('.services[]') AS s JOIN 'docs/demo/files/owners.csv' AS o ON s.team = o.team" --to table docs/demo/files/services.yaml

# Query XML with W3C XPath 1.0 or HTML with CSS pup display specifiers
stury --xpath --xpath-ns a=http://www.w3.org/2005/Atom '//a:entry/a:title/text()' docs/demo/files/feed.xml
stury --css 'a.story json{}' docs/demo/files/page.html

# Inspect CSV/Parquet/Arrow/XLSX/ODS schema & metadata
stury inspect docs/demo/files/cities.csv

# Wrap multi-key JSON or query streams into valid XML with --root
echo '{"a":1,"b":2}' | stury fmt --to xml --root record

# Compress output with Zstd / Gzip / LZ4 or transcode Latin-1/Windows-1252/UTF-16 input
stury fmt --to json --compress zst --compress-level 6 docs/demo/files/deploy.yaml > /tmp/deploy.json.zst
printf 'name\ncaf\xe9\n' | stury --from csv --encoding windows-1252 '.'

# Validate strict RFC 8259 JSON
printf '{"foo": 01}' | stury check
# stury: parse error: <stdin>:1:10: Leading zero in a number

# Convert TOML to an aligned terminal table or Markdown pipe table
# (note: a single object renders as a two-column key|value table; multiple rows render one column per field)
stury fmt --to table docs/demo/files/server.toml
stury --infer 'select(.population >= 500000)' --to markdown docs/demo/files/cities.csv

# Edit a JSONC or YAML file in place while keeping comments and untouched layout
stury edit '.port = 9090' docs/demo/files/config.jsonc

# Join a YAML file against a CSV lookup table (CSV columns are strings by default; add --infer to type them)
stury --with o=docs/demo/files/owners.csv '.services[] | left_join($o; .team; .team)' docs/demo/files/services.yaml
```

## Positional arguments and subcommands

Subcommands (`check`, `fmt`, `edit`, `diff`, `merge`, `inspect`, `schema`, `config`, `serve`, `db`, `completions`, `help`) are recognized when one is the first non-option argument before `--` (unless `-f` / `--from-file` appeared earlier, in which case that argument is the filter file).

For filter execution:

| Given | Behaviour |
| --- | --- |
| no `FILE` (or `-`) | reads standard input |
| no `FILTER` (and no positional `FILE`) | runs `.` (or `input` under `--sq`, `$` under `--jsonpath`, `SELECT * FROM _` under `--sql`, `/*` under `--xpath`, `*` under `--css`) |
| no `FILTER` and both stdin and stdout are terminals | prints short usage to stderr and exits `2` |

`stury check` (without an active `stury.toml`) and `stury fmt` with no `FILE` when stdin is a terminal print a short usage hint (including `-` for explicit stdin) to stderr and exit `2`. Empty (or BOM-only) input produces zero records (exit `0`) in query mode matching jq 1.8.2; in `check`, `fmt`, and `edit`, empty/BOM-only single-document JSON fails consistently with `empty input` (exit `5`), while framed stream formats (`ndjson`, `--seq`) validly contain zero records (exit `0`).

Long options taking a single argument accept both `--opt VALUE` and `--opt=VALUE`.

## Options

### jq-compatible options

`stury` accepts jq 1.8.2's standard options (`-c`/`--compact-output`, `-r`/`--raw-output`, `-j`/`--join-output`, `--raw-output0`, `-a`/`--ascii-output`, `-S`/`--sort-keys`, `-C`/`--color-output`, `-M`/`--monochrome-output`, `--tab`, `--indent N` for `-1..7` with default `2` and `-1` for tabs, `--unbuffered`, `-b`/`--binary` (hidden; jq no-op), `-n`/`--null-input`, `-R`/`--raw-input`, `-s`/`--slurp`, `-e`/`--exit-status`, `-f`/`--from-file`, `-L`/`--library-path`, `--seq`, `--stream`, `--stream-errors`, `--arg`, `--argjson`, `--rawfile`, `--slurpfile`, `--args`, `--jsonargs`, `-h`/`--help`, `-V`/`--version`, `--build-configuration`). Passing an `.sq` file to `-f`/`--from-file` selects `--sq`; the file holds one Stury Query program (optional `input: Type;`, `let`, `def`, `shape`, and `source` declarations followed by an expression, `update { ... }`, or `check { ... }` body).

Color output is automatic when stdout is a terminal and `-r` is not set, unless `NO_COLOR` is set to a non-empty value or `-M` is given. `$JQ_COLORS` is parsed with jq's colon-separated SGR format.

jq's deprecated `--argfile` flag and internal test/debug flags (`--run-tests`, `--debug-dump-disasm`, `--debug-trace`) are not implemented and return exit `2`.

### Formats and framing

| Option | Behaviour |
| --- | --- |
| `--from FORMAT` | Input format (default `json`, or inferred from file extension). |
| `--to FORMAT` | Output format (default `json`; `fmt` defaults to the input format). Also accepts `json:jcs` (RFC 8785 JCS canonical output), `table`, and `markdown` (`md`). |
| `-o FILE`, `--output FILE` | Write stdout atomically to `FILE` via a temporary file and rename (removing the temporary file on error). When `--to` or `--compress` is omitted, infers the output format and/or compression codec (`.gz`, `.zst`, `.lz4`) from `FILE`'s extension, and bypasses terminal binary/compression refusal. Refuses targeting an input file (use `--in-place` for in-place rewrites). |
| `--max-width N` | Cap total line width (in terminal columns) for `--to table` and `--to markdown` (`N >= 1`), shrinking wide columns proportionally with `…` truncation while preserving column structure. On a TTY without `--max-width`, `--to table` fits the terminal width automatically. |
| `--seq` | Read/write RFC 7464 JSON text sequences (`0x1E`-delimited records). Applies to JSON input and JSON output only (combining `--seq` with a non-JSON `--to` target exits `2`, suggesting `--from json-seq --to FMT`). Non-empty inputs must start with ASCII RS (`0x1E`) after an optional UTF-8 BOM and whitespace (exits `2` otherwise unless `--skip-bad` or `--stream --stream-errors` is set). Matching RFC 7464 and `jq --seq`, query mode warns and ignores malformed/abandoned records (exit `0`, or `4` under `-e` with no output), whereas `stury check --seq` strictly validates and exits `5`. |
| `--dups POLICY` | Duplicate object/map key handling: `default` (format default), `last`, `first`, `all`, or `refuse`. Default semantics by context: **JSON / JSONC / JSON5 / NDJSON / YAML / dotenv / INI / CBOR (`cbor`, `cbor-preferred`) / MessagePack** default to last-wins in query and `check` (pass `--dups refuse` to fail on duplicates; `cbor:deterministic` and `cbor:length_first` enforce unique canonical key ordering); **TOML / HCL / CSV & TSV header columns** refuse duplicate keys/headers by default (pass `--dups last` or `--dups first` explicitly to allow duplicate CSV headers). Under `all`, `fmt`, `check`, and `edit` preserve all duplicate keys; ordinary query mode rejects it rather than silently applying jq's unique-key last-wins semantics. Use `--dups last`/`first` for an ordinary query, or `fmt`/`edit` to inspect and preserve duplicates. |

#### Supported formats

Format names are case-insensitive. When `--from` is omitted, each named file's extension picks the format after stripping an optional compression suffix (`.gz`, `.zst`, `.zlib`, `.lz4`, `.bz2`, `.xz`, `.br`, `.lzma`, `.lz`). Under `--decompress auto` (the default), `.gz` (gzip), `.zst` (Zstandard, including `--zstd-dict` formatted or raw dictionaries, 128 MiB max window), `.zlib`, `.lz4` (LZ4 frame), `.bz2` (bzip2), and `.xz` (XZ/LZMA2) inputs are detected by magic bytes (and extension) and decompressed transparently, bounded by `--max-memory` (256 MiB default) and a default 100× decompression-ratio guard (`max(64 KiB, 100 * compressed_bytes)`; raise with `--expansion-limit`). `BZh9` bzip2 streams use up to 3.6 MiB of temporary decoder scratch even when `--max-memory` is lower (output size stays strictly capped). For stdin and extensionless or unknown-extension files without `--from`, `stury` probes up to the first 8 KiB to auto-detect binary magic (Parquet, Arrow, XLSX/ODS, CBOR/MessagePack) and unambiguous non-JSON formats (XML, HTML, YAML, TOML) while keeping valid or broken JSON as JSON; `--explain` prints `detected <fmt> (probed)` when probing selects a format.

| Format | `--from` / `--to` names & aliases | Extensions | Notes |
| --- | --- | --- | --- |
| JSON | `json` | `.json` | Strict RFC 8259 per document (concatenated multi-document streams accepted). |
| JSON Canonical (JCS) | `json:jcs` (`--to` only) | — | RFC 8785 canonical JSON output (no whitespace or trailing newline, UTF-16 sorted keys, ES6 `Number::toString`, minimal lowercase escapes, raw UTF-8/DEL). Validate with `stury check --canonical-jcs`. |
| NDJSON | `ndjson`, `jsonl`, `ldjson`, `jsonlines` | `.ndjson`, `.jsonl`, `.ldjson`, `.jsonlines` | Line-delimited JSON records. |
| JSON-seq | `json-seq`, `jsonseq`, `rfc7464` | `.jsonseq` | RFC 7464 `0x1E`-framed JSON records. |
| JSONC | `jsonc`, `json-c`, `json_c`, `json+comments` | `.jsonc` | JSON with `//` and `/* */` comments and trailing commas. |
| JSON5 | `json5`, `json-5`, `json_5` | `.json5` | JSON5 grammar (unquoted keys, single quotes, hex/Inf/NaN, comments, trailing commas). |
| TOML 1.1 | `toml`, `toml:1.1`, `toml1.1`, `toml-1.1`, `toml_1_1` | `.toml` | Default TOML spec is **1.1**. Top-level value must be an object/table. |
| TOML 1.0 | `toml1.0`, `toml:1.0`, `toml-1.0`, `toml_1_0` | — | Strict TOML 1.0 grammar. |
| dotenv | `dotenv`, `env` | `.env`, `.env.*`, `.env` extension | Flat key-value `.env` files (`export`, single/double/backtick quotes, `#` comments, last-wins duplicates, lossless edits). |
| Java Properties | `properties`, `props`, `java-properties` | `.properties` | Flat `java.util.Properties` files (`=`/`:`/whitespace delimiters, odd-count `\` continuations, `\uXXXX` + surrogate pairs, `#`/`!` line comments, lossless edits). |
| Lua | `lua`, `lua5.4`, `lua-config` | `.lua` | Data-only Lua 5.4 config tables (`return <expr>` or bare `<ident> = <expr>`, long brackets, hex numbers, `--`/`--[=[...]=]` comments; refuses functions, calls, control flow, and operators). |
| INI | `ini`, `cfg` | `.ini`, `.cfg` | INI configuration files (`[section]` merging, `=`/`:` separators, `#`/`;` comments, continuations, last-wins duplicates, lossless edits). |
| HCL | `hcl`, `tf`, `tfvars`, `hcl2` | `.hcl`, `.tf`, `.tfvars` | HCL2 / Terraform configuration files (labeled blocks, expressions, heredocs, templates, `#`/`//`/`/* */` comments, surgical block/attribute edits). `--ascii-output` emits `\UXXXXXXXX` for supplementary-plane code points (INI/dotenv emit UTF-16 surrogate pairs). |
| YAML 1.2 | `yaml`, `yml`, `yaml:1.2`, `yaml1.2`, `yaml-1.2`, `yaml_1_2` | `.yaml`, `.yml` | YAML 1.2 with multi-document (`---`) support. Default schema is `core`. |
| YAML 1.2 (merge) | `yaml:merge`, `yaml-merge`, `yaml_merge` | — | YAML 1.2 with `<<` merge keys enabled (select via `--from yaml:merge`). |
| CSV | `csv` | `.csv` | RFC 4180 comma-separated table (header row by default). |
| TSV | `tsv` | `.tsv`, `.tab` | Tab-separated table. |
| Plain DSV | `plain`, `dsv`, `dsv:plain`, `dsv_plain` | `.dsv` | Unquoted delimited text (`--delimiter` sets separator). |
| XML 1.0 | `xml`, `xml1.0`, `xml-1.0` | `.xml`, `.xhtml`, `.svg`, `.rss`, `.atom`, `.plist` | XML 1.0 5th Ed. with namespaces and internal DTD subset (no external entities). |
| HTML5 | `html`, `htm`, `html5` | `.html`, `.htm` | WHATWG HTML document parser/serializer. |
| HTML5 fragment | `html:fragment`, `html-fragment`, `html_fragment` | — | WHATWG HTML fragment mode. |
| CBOR | `cbor` | `.cbor` | RFC 8949 binary sequence (concatenated items). |
| CBOR strict specs | `cbor:preferred`, `cbor:deterministic`, `cbor:length_first` (also `-`/`_`) | — | Enforce preferred, RFC 8949 deterministic, or length-first canonical encoding. `fmt --to cbor:deterministic`/`cbor:length_first` refuses non-text map keys even when `check` accepts them. |
| MessagePack | `msgpack`, `mpk`, `msgpk` | `.msgpack`, `.mpk` | MessagePack binary sequence (concatenated items). |
| MessagePack compact | `msgpack:compact`, `msgpack-compact`, `msgpack_compact`, `mpk:compact` | — | Shortest-encoding MessagePack spec. |
| Apache Arrow IPC | `arrow`, `feather`, `ipc`, `arrow:file` | `.arrow`, `.feather`, `.ipc` | Columnar Arrow IPC file (random-access, Uncompressed/LZ4/Zstd body compression for reading and writing, rewrite-only). Streams row objects by default (use `-s` for the full array); `--to arrow` buffers streamed outputs into an LZ4-compressed table. |
| Apache Arrow IPC Stream | `arrow:stream`, `arrows` | `.arrows` | Streaming Arrow IPC encapsulated RecordBatches (Uncompressed/LZ4/Zstd, rewrite-only). Streams row objects by default (use `-s` for the full array); `--to arrow:stream` buffers streamed outputs into an LZ4-compressed stream. |
| Apache Parquet | `parquet`, `pq`, `parq` | `.parquet`, `.pq`, `.parq` | Columnar Parquet file (Uncompressed/Snappy/Gzip/LZ4_RAW/Zstd, dictionary/delta/nested Dremel structs & lists, row-group statistics, and `column_orders` on write, rewrite-only). Streams row objects by default (use `-s` for the full array); `--to parquet` writes Zstd-compressed dictionary/delta row groups. |
| Excel (XLSX/XLSM) | `xlsx`, `excel`, `xlsm` | `.xlsx`, `.xlsm` | Office Open XML spreadsheet workbook (shared/inline strings, typed numbers/booleans, native date/time cells including the 1904 date system and elapsed `[h]:mm:ss` durations, cell formulas `.@formula`, legacy/threaded comments `.@comment`, hyperlinks `.@link`, sparse columns/rows, merged cells with `--fill-merged`, hidden sheets/rows/columns, multi-sheet, per-source `path#Sheet`, `path#table:Name`, `path#A1:D10`, and `path#name:Name` addressing, streaming row-by-row reads for single-sheet queries, and surgical `stury edit` preserving styles/formulas/VBA macros in `.xlsm` plus new comments, new columns, mid-sheet row delete, and `--all-sheets` sheet add/rename/delete). Streams row objects by default (use `-s` for the full array, `--all-sheets` for `{sheet: [rows...]}`); `--to xlsx` writes workbooks (round-tripping `.@formula`, `.@comment`, `.@link`, and native dates) with optional `--xlsx-freeze-header`, `--xlsx-autofilter`, `--xlsx-auto-width`, and `--xlsx-shared-strings`. |
| OpenDocument Spreadsheet | `ods`, `opendocument`, `odf` | `.ods` | OpenDocument Spreadsheet workbook (typed cells including native `date`/`time` values and elapsed durations, formulas `.@formula`, annotations `.@comment`, hyperlinks `.@link`, multi-paragraph text, repeated rows/columns, merged cells with `--fill-merged`, hidden sheets/rows/columns, multi-sheet, per-source `path#Sheet`, `path#A1:D10`, and `path#name:Name` addressing, and surgical `stury edit` preserving untouched XML, styles, formulas, annotations, and repeated blanks plus new columns, mid-sheet row delete, and `--all-sheets` sheet add/rename/delete). Streams row objects by default (use `-s` for the full array, `--all-sheets` for `{sheet: [rows...]}`); `--to ods` writes workbooks round-tripping `.@formula`, `.@comment`, `.@link`, and native dates. |
| Spreadsheet facts, `--where`, & writes | — | — | Date/time cells read as native `.Dates` values (ISO-8601 text tagged `date-local`/`time-local`/`datetime-local`) and stay native across TOML/YAML/Parquet and back into XLSX date serials / ODS date values. Elapsed durations of 24h or more (e.g. `36:00:00`) stay plain strings. Hidden sheets/rows/columns are included by default (`--skip-hidden-*` omits them; `inspect` reports them). `--where` prints spreadsheet-native `FILE:Sheet!A2:` coordinates (or `FILE:Sheet!2:` for computed expressions). Direct `--to xlsx`/`--to ods` preserves `.@formula`, `.@comment`, `.@link`, and native dates while warning on stderr when styles, merges, or hidden state are dropped; `stury fmt -i` refuses lossy rewrites on rich workbooks (use `stury edit -i` instead — XLSX allowlists parts preserved by `write_xlsx` plus `xl/vbaProject.bin`, so unpreserved parts like embeddings, diagrams, slicers, or ink refuse in-place rewrite). `stury inspect` reports all visible headers without a 128-column cap, and ODS reads bound `<text:s>` repeat expansion with `--expansion-limit`/`--max-memory`. |
| Native `.bstury` | `bstury` | `.bstury` | Canonical lossless binary container storing single- or multi-document streams across all formats (preserving comments, tags, anchors, namespaces, styles, spreadsheet metadata, and origin provenance). Auto-detected by `.bstury` extension or `BSTURY\r\n` magic on stdin; supports `--compress zstd` (internal per-stream Zstandard) across `fmt`, `query`, `edit`, `check`, `diff`, `inspect`, and `schema infer`. See [docs/native.md](native.md). |
| Aligned table | `table` (`--to` only) | — | Plain-text aligned columns with automatic right-alignment of numeric columns. |
| Markdown table | `markdown`, `md` (`--to` only) | — | GitHub-Flavored Markdown pipe table. |

Binary output (`--to cbor*`, `--to msgpack*`, `--to arrow*`, `--to parquet`, `--to xlsx`, `--to ods`, `--to bstury`) is refused with exit `2` when stdout is a terminal; redirect or pipe stdout instead. Text formatting flags (`-r`, `-j`, `--raw-output0`, `-a`, `-C`, `-c`, `--indent`, `--tab`) cannot be combined with binary or tabular DSV (`csv`, `tsv`, `plain`) `--to` targets (`--to table` and `--to markdown` accept `-c` and `-S`); `--seq` rejects any non-JSON `--to` target with exit `2` (use `--from json-seq --to FMT` to convert a sequence); `-r`, `-j`, `--raw-output0`, `-C`, `--where`, and `--path-out` apply only to single-document JSON output; and `--to ndjson` refuses `--tab` or `--indent` values greater than `0` because NDJSON requires one compact JSON value per line.

On columnar formats (`parquet`, `arrow`, `arrow:stream`), column-pruned scans and projection queries skip unread column chunks without decoding or judging their contents; use `stury check` or a full read (`-s` or a whole-row query) to validate every column.

**Streaming columnar output:** when stdout is redirected to a regular file, `fmt` conversions to Parquet or Arrow from tabular inputs (CSV/TSV/plain, including `--infer`) and from NDJSON-like record inputs stream RowGroups/RecordBatches to disk with bounded payload plus O(#row-groups) metadata instead of buffering the whole output table first (the `fmt` input itself is still read whole, and per-chunk row collection is not fully bounded). A whole-input prescan freezes the merged schema before the first chunk flushes, so late type widening and new columns behave exactly as in the buffered writer (streamed Parquet columns honor prescan nullability: `REQUIRED` unless a null or absent cell was seen anywhere in the input, `OPTIONAL` otherwise). Rows the prescan cannot merge (conflicting types) abandon streaming and take the buffered path, which writes nothing on failure; a row that passes the prescan but cannot be represented under the frozen schema fails while streaming, leaving a partial, footer-less file on a regular-file sink. Pipes, `--check`/`--in-place`/`--diff`/`--compress`, single-document inputs, and query-lane `--to parquet`/`--to arrow` outputs stay buffered and write nothing on failure. Use a pipe when converting heterogeneous large inputs where failures must leave no partial output.

#### Format boundaries and known limitations

- **Rewrite-only formats:** Parquet and Arrow IPC (`arrow`, `arrow:stream`) are read, convert, and rewrite-only; they are not splice-edited by `stury edit` (rewrite whole outputs with `--to` or `fmt`). XLSX/XLSM and ODS support surgical `stury edit` updates, row appends/deletes (including safe mid-sheet row deletes), new columns on headed sheets, formula/comment edits (pass `--overwrite-formulas` to replace formula cells with literals), and `--all-sheets` worksheet add/rename/delete. Sheet-to-sheet `stury diff old.xlsx new.xlsx` automatically diffs all worksheets when neither side specifies a sheet selector; per-source selectors (`book.xlsx#Orders`, `book.xlsx#A1:D10`, `book.xlsx#table:Sales`, `book.xlsx#name:Totals`) work on CLI paths, `--with`, SQL `FROM`/`JOIN`, and `diff`.
- **Parquet typing and empty output:** `stury fmt --to parquet` preserves the input Parquet file's schema (narrow integer/float types, `date`/`time`/`timestamp`, `uuid`, `decimal` up to precision 76, `binary`, and `map`); query rewrites preserve exact decimal digits, raw binary columns, temporal values, and `NaN`/`±Infinity` floats while inferring new columns through stury's core types. Legacy Spark/Hive `INT96` timestamps and `FLOAT16` values are returned as raw bytes (base64 in JSON). Writing `--to parquet` with zero inferable columns (e.g. an empty `[]` stream) is refused with exit `5` rather than emitting an unreadable 0-column Parquet file; `--to arrow` emits a valid 0-row Arrow IPC file.
- **Arrow IPC:** Dictionary-encoded batches are not supported.
- **YAML complex keys and recursive aliases:** `stury check` (plain validate) accepts valid YAML 1.2 complex collection keys (`? [a, b]: c`), whereas query, `fmt`, and `edit` require scalar object keys. Schema, `--skip-bad`, quarantine and `--dups refuse` routes also refuse them. Plain multi-document checks stop at the first fault. Cyclic/recursive aliases (`&a [*a]`) are refused (`Alias inside its own anchor`) to keep expansion finite and tree-shaped.
- **DSV / TSV dialect and edits:** TSV uses backslash escapes (`\t`, `\n`, `\r`, `\\`) rather than RFC 4180 double-quote escaping. Under `--ragged`, extra cells beyond the header receive 1-based stringified column keys (`"3"`, `"4"`, ...). In `stury edit` on CSV/TSV, deleting a column across all rows (`del(.col)`) removes the column from the header and rows (deleting a cell on only some rows blanks those cells), reordering columns updates the header and rows, and adding or renaming columns is supported under `--reflow`.
- **XML/HTML attributes and namespaces on conversion:** XML and HTML attributes drop when converting to JSON (and other targets without attribute support); both `fmt` and query mode print a `dropped attributes` note on stderr automatically when `--with-attrs` is omitted (pass `--with-attrs` on query or `fmt` to materialize attributes as `@attr` keys and `#text` for attributed scalar elements without drop warnings, pass `--facts` to report all dropped facts, or project attributes explicitly with `.&attr` / `.@attrs`). On the way back, `--to xml` and `--to html` read `@name` members as attributes and `#text` members as character data, so `XML -> JSON --with-attrs -> XML` and `HTML -> JSON --with-attrs -> HTML` round-trip attributes and simple text (including attribute-only void elements such as repeated `<meta>` siblings). Whole documents written to the full `html` target carry a `<!DOCTYPE html>` doctype even when the source document had none, so formatted output passes plain `check`; writes to `html:fragment` never gain one. Plain JSON refuses mixed content with multiple text runs unless `--xml-mixed allow` is passed. Converting XML with prefixed names (`<p:a>`) through plain JSON *without* `--with-attrs` drops `xmlns:p` declarations, so converting back `--to xml` refuses unbound prefixes with an explicit error. With `--with-attrs`, `@xmlns:p` members carry the declarations and `--to xml` binds prefixes from them (including on the prefixed element itself and via a `--root` wrapper), so the prefixed round trip succeeds; `json:stury` remains the planned fact-preserving path for namespaces and mixed content.
- **Record-level streaming:** Streaming is record-level (NDJSON, `--seq`, CSV/TSV, multi-doc YAML, CBOR/MessagePack sequences, Parquet row groups), not arbitrary single-document input streaming. Single-document inputs are loaded whole.

#### Table and Markdown output (`--to table`, `--to markdown`)

Both renderers collect output values into a grid, auto-aligning numeric columns to the right:

- A **single object** renders as a two-column `key` / `value` table (one row per member).
- **Multiple objects** (an array of objects or a multi-document stream of objects) render as columns keyed by the union of member names, with one row per object. Arrays of arrays use 0-based column indices, and scalars or mixed values render in a single `value` column.
- `-S` sorts column headers alphabetically (or member keys for a single object).
- `-c` omits the dashed header divider in `--to table` and removes cell padding in `--to markdown`.
- `-C` / `-M` control ANSI color styling on `--to table` (bold cyan headers, dim dividers, numeric/boolean/null coloring; auto-enabled on a TTY unless `NO_COLOR` or `-M`).
- `--max-width N` constrains table width to `N` display columns via water-filling column shrinkage and UTF-8-aware `…` truncation.
- `--out-no-header` suppresses the header row in `--to table` (ignored by `--to markdown`, since GFM tables require a header).

#### Format-specific options

Passing `--xml-arrays`, `--unread-entities`, `--yaml-schema`, `--out-yaml-schema`, or `--seq` with an incompatible format or file extension is a usage error (exit `2`).

> **Note (CSV/TSV cell types):** CSV, TSV, and Plain DSV cells are read as **strings** by default (matching RFC 4180 and avoiding silent coercion of IDs or leading zeros); for **CSV**, unquoted empty cells read as `""` by default (`null` only under `--infer`), whereas **TSV** and **Plain DSV** read unquoted empty cells as `null`. Pass `--infer` whenever you want numeric, boolean, or `null` typing for numeric filters/comparisons (e.g. `select(.population > 500000)`), `schema infer`, or validating CSV/TSV against numeric JSON Schemas.

| Option | Applies to | Behaviour |
| --- | --- | --- |
| `--delimiter C` | CSV / TSV / Plain input | Single ASCII byte (`\t`, `\r`, `\n`, or literal byte) field delimiter. Refuses `\r`, `\n`, non-ASCII, CSV `"`, and TSV `\`, `t`, `n`, `r`, `0`. |
| `--no-header` | CSV / TSV / Plain / XLSX / ODS input | Read rows as arrays of cells instead of objects keyed by the first row. |
| `--out-sheet NAME` | XLSX / ODS output | Set the worksheet name on single-sheet `--to xlsx` / `--to ods` output (default `"Sheet1"`). |
| `--all-sheets` | XLSX / ODS input | Read all worksheets as a single object `{sheet_name: [rows...]}` under single-document framing. Mutually exclusive with per-source `path#...` fragments. |
| `--header-row N` | XLSX / ODS input | Use 1-based worksheet row `N` as the header row (rows above it are banner/title rows), aligned by the sheet's sparse row numbers. An absent row `N` is an empty header (column-letter keys). With `--no-header`, rows before `N` are dropped instead. |
| `--skip-hidden-sheets` | XLSX / ODS input | Omit `hidden`/`veryHidden` sheets; selecting one explicitly then fails, while the default sheet is the first visible one. Hidden content is included by default. |
| `--skip-hidden-rows` | XLSX / ODS input | Omit hidden rows. |
| `--skip-hidden-cols` | XLSX / ODS input | Omit hidden columns (remaining cells shift left). |
| `--fill-merged` | XLSX / ODS input | Propagate each merged range's top-left cell value across all covered cells before hidden-row/column filtering. |
| `--xlsx-freeze-header` | XLSX output | Freeze row 1 (`<pane ySplit="1" state="frozen"/>`) on headed `--to xlsx` output. |
| `--xlsx-autofilter` | XLSX output | Emit `<autoFilter ref="..."/>` covering the table on headed `--to xlsx` output. |
| `--xlsx-auto-width` | XLSX output | Emit auto-sized `<cols>` column widths on `--to xlsx` output. |
| `--xlsx-shared-strings` | XLSX output | Intern string cells in `xl/sharedStrings.xml` (`t="s"`) instead of inline strings on `--to xlsx` output. |
| `--comment C` | CSV / TSV / Plain input | Skip lines beginning with ASCII byte `C`. Refuses `\r`, `\n`, non-ASCII, delimiter==comment, CSV `"`, and TSV `\`. |
| `--infer` | CSV / TSV / Plain / XML / HTML input | Type unquoted cells or unescaped element text as booleans, numbers, or null instead of strings (by default, CSV/TSV/Plain DSV cells read as strings, with CSV unquoted empty cells reading as `""` and becoming `null` only under `--infer`, while TSV and Plain DSV unquoted empty cells read as `null`). Pairing `--infer` with `--facts` labels inferred scalar types (a stderr note on query/`fmt`, and `(inferred)` / `"inferred": true` annotations in `diff`). |
| `--ragged` | CSV / TSV / Plain input | Tolerate rows with fewer or more fields than the header. |
| `--lazy-quotes` | CSV / TSV / Plain input | Tolerate bare quotes inside unquoted fields. |
| `--out-delimiter C` | CSV / TSV / Plain output | Output field delimiter byte. |
| `--out-comment C` | CSV / TSV / Plain output | Comment prefix byte (also enables `--comments` in `schema sample`). |
| `--table NAME` | SQL DDL | Select a table in a multi-table SQL DDL schema (for XLSX Excel Tables, use per-source `path#table:NAME`). |
| `--range L:C-L:C` | `fmt` | Format only the 1-based `L:C-L:C` line:column range (for XLSX/ODS cell ranges, use per-source `path#A1:D10`, `path#A:D`, `path#2:100`, `path#A2:D`, or `path#Sheet2!B2:E20`). |
| `--overwrite-formulas` | `edit` (XLSX/ODS) | Allow `stury edit` to overwrite spreadsheet formula cells with literal values (protected by default). |
| `--out-no-header` | CSV / TSV / Plain / XLSX / ODS / `table` output | Omit the header row. |
| `--crlf` | CSV / TSV / Plain output | Write `\r\n` line endings. |
| `--grow-header` | CSV / TSV / Plain output | Buffer rows and write a header containing the union of all keys seen (sorted under `-S`). |
| `--yaml-schema MODE` | YAML input or output (`--to yaml`) | YAML schema dialect: `core` (default, YAML 1.2 Core), `json` (YAML 1.2 JSON), `failsafe` (YAML 1.2 Failsafe), or `1.1` (YAML 1.1 booleans `yes`/`no`/`on`/`off`/`y`/`n`, legacy `0755` octal, `0b` binary, numeric `_` underscores, calendar/ISO timestamps, and automatic `<<` merge keys; skips sexagesimal). Sets the YAML input dialect (and output dialect when `--out-yaml-schema` is omitted). |
| `--out-yaml-schema MODE` | YAML output (`--to yaml` or YAML `fmt`) | Set the YAML output schema dialect (`core`, `json`, or `1.1`) independently of the input `--yaml-schema` (for example, transcoding YAML 1.1 input to YAML 1.2 `core` output). |
| `--xml-arrays MODE` | XML input (`run`, `check`, `fmt`) | Repeated child element handling: `auto` (default, scalar for single / array for repeated), `always` (every child element becomes an array), or `schema` (use `--schema FILE` to wrap elements declared as arrays even when only one appears). |
| `--records` | In `check` (including `check --sq` and standalone `--sq 'check { ... }'`), and `schema infer`: split a top-level JSON/YAML array document into its elements as separate records so each element is validated/inferred independently. On multi-document YAML streams (`---`), each document remains its own record. Mutually exclusive with `-s`/`--slurp`. |
| `--with-attrs` | XML / HTML input (query and `fmt`) | Materialize XML/HTML attributes as `@attr` object keys (and `#text` for attributed scalar elements) instead of dropping attributes and emitting the dropped-attributes note. Cannot combine with `--xpath` or `--css`. |
| `--root NAME` | XML output (`--to xml` or XML `fmt`) | Wrap output in a `<NAME>...</NAME>` root element so multi-key objects, arrays, scalars, and multi-value query streams serialize as valid XML 1.0 (0 values -> `<NAME/>`, 1 value -> wrapped directly, N>1 values -> `<NAME><item>...</item>...</NAME>`). `NAME` must be a valid XML 1.0 name. |
| `--xml-mixed reject\|allow` | XML output (`--to xml` or XML `fmt`) | Plain-JSON mixed content (two or more `#text` runs around child elements) is refused by default because the run order cannot be recovered from the object model. `allow` opts into the old lossy projection, writing all `#text` runs at the `#text` member's position. Same-format XML writes and future `json:stury` round-trips do not need this flag. |
| `--xinclude` | XML input (not valid with `edit`) | Expand W3C XInclude 1.0 `<xi:include>` elements (supports `parse="xml"`/`"text"`, `xpointer(...)` via XPath, `encoding="..."`, and `<xi:fallback>`). Disabled by default; percent-decodes `href` file paths (e.g. `%20` for spaces) before containment checks, rejects `#fragment` identifiers in `href` as a fatal syntax error per W3C XInclude 1.0/1.1 §3.1 (never triggering `<xi:fallback>`; use `xpointer="..."` instead), rejects URI schemes (`://`, `file:`, `http:`, etc., including percent-encoded schemes and `%00` NUL bytes), and enforces canonical symlink-resolved path containment (escape returns forbidden and never triggers `<xi:fallback>`). Bounded to depth 16, 256 includes, and `min(budget, 64 MiB)`. |
| `--xinclude-base DIR` | XML input with `--xinclude` | Override the sandbox root directory for XInclude `href` resolution (defaults to each input file's directory, or the current working directory for stdin). |
| `--expansion-limit N` | YAML and XML input | Cap total expanded bytes from YAML aliases and internal-subset DTD entities (positive integer; default `max(1 MiB, 100 * input_bytes)`). |
| `--unread-entities` | XML input | Keep references to undeclared entities as literal text instead of failing. |
| `--non-finite` | JSON / JSONC input and JSON query/`fmt` output | Tolerate `NaN`, `Infinity`, and `-Infinity` tokens in JSON/JSONC input (also `non_finite = true` in `stury.toml`), and map non-finite floats to RFC 8259 JSON in both query mode and `fmt --to json` (`NaN` → `null`, `+Infinity` → `1.7976931348623157e+308`, `-Infinity` → `-1.7976931348623157e+308`). Without `--non-finite`, non-finite JSON output values fail with exit `5` and the offending RFC 6901 JSON Pointer. |

#### Compression and character encoding options

| Option | Behaviour |
| --- | --- |
| `--compress MODE` | Compress output stream: `none` (default), `gz`, `zst`, `lz4`, or `auto` (with `--in-place`, re-compresses back to the input file's `.gz`, `.zst`, or `.lz4` codec). Refuses writing compressed bytes directly to a terminal. |
| `--compress-level N` | Compression level `1..9` for `--compress gz\|zst\|lz4` (default `3` for `zst`, `6` for `gz`). |
| `--decompress MODE` | Input decompression mode: `auto` (default: sniffs magic bytes for `gz`, `zst`, `zlib`, `lz4`, `bz2`, `xz`), `none`, `gz`, `zst`, `zlib`, `lz4`, `bz2`, or `xz`. |
| `--zstd-dict FILE` | Load a formatted (RFC 8878 §5) or raw content Zstandard dictionary for both Zstd decompression and `--compress zst` output. |
| `--encoding NAME` | Input character encoding: `auto` (default: preserves UTF-8 and auto-transcodes UTF-16/UTF-32 BOM inputs and XML/HTML documents declaring `ISO-8859-1`/`latin1`/`windows-1252`), `utf-8`, `utf-16`, `utf-16le`, `utf-16be`, `utf-32`, `utf-32le`, `utf-32be`, `latin1`/`iso-8859-1`, or `windows-1252`/`cp1252`. Rejected for binary `--from` formats. |
| `--encoding-lossy` | Replace invalid byte sequences with U+FFFD during decoding instead of failing with a parse/encoding error. |

### Query modes and diagnostics

| Option | Behaviour |
| --- | --- |
| `--jsonpath` | Evaluate an RFC 9535 JSONPath query instead of a jq filter (default query `$`). Supports `length`, `count`, `match`, `search`, `value`, I-Regexp patterns, `-n`/`--null-input`, `-s`/`--slurp`, `--stream`/`--stream-errors`, normalized paths under `--where`, `--path-out`, `--each`, and piped stdin streaming for framed JSON/JSONC/JSON5/DSV streams. Cannot combine with `--with`, `--sql`, `--sq`, `--xpath`, `--css`, `-R` (outside `--follow`), `--arg*`, `-L`, or `--skip-bad`/`--quarantine` (outside `--follow`). |
| `--sq` | Evaluate a Stury Query (`sq`) program instead of a jq filter (default query `input`). Supports expressions, `for`/`group`/join blocks, `match` (`or`-patterns & guards), destructuring `let`, typed/overloaded `def`, prefix call sequence auto-mapping, `with` fact annotations, lossless `update { ... }` blocks (committed through `stury edit --sq`), declarative `check { ... }` blocks (`stury check --sq`), universal pattern `search`, and shared `snake_case` builtins; `-f query.sq` selects `--sq` from the `.sq` extension. Host bindings `input`, `inputs`, `args`, and `sources` are fed by input files, `--arg`/`--argjson`, and `--with`. Supports `--where`, `--path-out`, `--each`, `-s`/`--slurp`, and multi-file inputs. Mutually exclusive with `--jsonpath`, `--sql`, `--xpath`, and `--css`. See [docs/sq/](sq/README.md) and [docs/native.md](native.md#sq-stury-query). |
| `--sq-shadowing-keywords MODE` | Configure shadowing policy for `sq` bindings that shadow builtins or contextual keywords across `--sq`, `edit --sq`, `check --sq`, and embedded `~sq{...}` inside jq/SQL: `warn` (default: silent on contextual keywords, warning on builtins), `disabled` (silent on all shadows; calling a shadowed builtin still errors), `enforce` (silent on contextual keywords, compile error on builtins), or `strict-enforce` (compile error on both builtins and contextual keywords; exit `3`). Also configurable via `[defaults]` `sq_shadowing_keywords = "..."` in `stury.toml`. |
| `--sql` | Evaluate a read-only, in-memory stateless SQL subset designed for joining and reshaping config and data files (`WITH [RECURSIVE]` CTEs, `SELECT [DISTINCT]`, `FROM input`/`_`/`'file'`/`--with`/subqueries/`UNNEST(...) [WITH ORDINALITY]`/`LATERAL`/`PIVOT`/`UNPIVOT`, `INNER`/`LEFT`/`RIGHT`/`FULL`/`CROSS`/`SEMI`/`ANTI` `JOIN` with `ON`/`USING`, `WHERE`, `GROUP BY`, `HAVING`, window functions `OVER ([PARTITION BY ...] [ORDER BY ...] [ROWS\|RANGE ...])` (`ROW_NUMBER`, `RANK`, `DENSE_RANK`, `LAG`, `LEAD`, `FIRST_VALUE`, `LAST_VALUE`, `NTH_VALUE`, `NTILE`, `PERCENT_RANK`, `CUME_DIST`, and aggregate windows), correlated/scalar/`IN`/`EXISTS` subqueries, `UNION`/`INTERSECT`/`EXCEPT`, `ORDER BY [NULLS FIRST|LAST]`, `LIMIT` / `OFFSET`, `DESCRIBE` / `SUMMARIZE`, strict types with SQL 3-valued `NULL`, aggregate functions including `MEDIAN`, scalar/math/string/ISO-8601 date/JSON functions, `--arg`/`--argjson` `$params`, `--each`, `-s`/`--slurp`, `--stream`/`--stream-errors`, row-streaming piped stdin, and embedded `~jq`/`~jsonpath`/`~css`/`~xpath`/`~sql`/`~sq`/`~peg`). No spill-to-disk and no native `DECIMAL` or `TIMESTAMP` types: dates/times are ISO-8601 strings and compare **lexicographically** (chronological for zero-padded UTC timestamps; use `EPOCH_SECONDS(col)` to compare or sort mixed timezone offsets by instant), `CAST(... AS INT)` / `TRY_CAST(... AS INT)` (and `::INT`) rounds floating-point values (and decimal/exponent strings) to the nearest integer (matching DuckDB/PostgreSQL semantics) rather than truncating toward zero (failing on or returning `NULL` for `NaN`, `Inf`, and out-of-range integers), and fractional `.5` `MEDIAN` midpoints of integers above `2^53` round to IEEE 754 `f64`. Pass `--null-missing-columns` for heterogeneous NDJSON where keys may be absent on some records; unknown tables always error. Use a dedicated analytical engine such as DuckDB for heavy analytics. Notable SQL details: `PERCENTILE_CONT(fraction, value)` takes standard `(fraction, value)` order (`QUANTILE(value, fraction)` is unchanged); `DATE_PART` applies explicit `±HH:MM` offsets for calendar units (UTC for `epoch`); `ROUND` delegates to `query.num_round` and `FLOOR`/`CEIL` preserve wide integers exactly; duplicate CTE column aliases and duplicate `PIVOT IN (...)` values are rejected. Framed inputs (CSV, NDJSON, etc.) feed one row object per record into `FROM ~jq(...)`; pass `-s`/`--slurp` to collect rows into a single array first. Cannot combine with `--jsonpath`, `--sq`, `--xpath`, `--css`, `--raw-input`, `-L`, or non-query subcommands other than `check --filter`. |
| `--xpath` | Evaluate a W3C XPath 1.0 query over XML, HTML, or any parsed document (honoring HTML ASCII case folding, `-c`, `-r`, `--to`, `--root`, `--each`, `--where`, `--path-out`, multi-file, and stdin). Compile/eval depth limit is `192`. Embedded `~xpath(...)` rejects namespaced variables (`$p:x`) at compile time. Mutually exclusive with `--jsonpath`, `--sql`, `--sq`, and `--css`. |
| `--xpath-ns P=URI` | Bind XML namespace prefix `P` to `URI` for `--xpath` queries (repeatable; document `xmlns:*` declarations are not auto-bound). Requires `--xpath`. |
| `--css` | Evaluate a CSS selector query with optional `pup`-style display specifiers (`text{}`, `attr{name}`, `json{}`, `html{}`) over HTML or XML documents (e.g. `stury --css 'a.nav json{}' page.html`). Supports `:checked`, `:disabled` (including disabled ancestor `<fieldset>` outside its first `<legend>`), and `:contains("..." [i])` (non-streamable). Mutually exclusive with `--jsonpath`, `--sql`, `--sq`, and `--xpath`. |
| `--null-missing-columns` | Under `--sql`, treat a missing column as `NULL` instead of failing (unknown columns error by default). Unknown `FROM`/`JOIN` tables always error; use `_`/`input` or `--with` to bind tables. |
| `--no-file-refs` | Disable SQL quoted file URI table loads (`FROM 'file.json'`) in direct `--sql` and embedded `~sql(...)`. |
| `--sample N` | Uniformly reservoir-sample `N` records (`N >= 1`) using Li's Algorithm L (skipping unchosen framed records without parsing) and emit winners in original input order. Framed and piped NDJSON records are validated before reservoir admission so malformed records never poison reservoir counts or slots: bad records fail with exit `5` without `--skip-bad`, are quarantined without polluting the sample, and print a skipped summary with exit `5` under `--skip-bad`. Piped stdin is sampled record-by-record for NDJSON, DSV, `--seq`, and top-level JSON values (bounded memory); single-document formats are loaded whole. Pair with `--seed N` for reproducible sampling. Cannot combine with `--where` or `--path-out`. |
| `--seed N` | Deterministic PRNG seed for `--sample N` and `schema sample`. |
| `--with NAME=[FORMAT:]PATH` | Load an auxiliary data file into jq variable `$NAME` (bringing join helpers into scope), SQL table `NAME` ([Multi-source joins](#multi-source-joins)), or `sq` source `sources.NAME` (also addressable through `source NAME = '...'`). Repeatable for multiple sources. |
| `--where` | Prefix each output value with its source provenance (`file:line:col: ` for text formats, `file:byte N: ` for binary formats; under `--jsonpath`, also includes the RFC 9535 normalized path `$[...]`). Supported across all query modes (`jq`, `--jsonpath`, `--sql`, `--sq`, `--xpath`, `--css`) producing single-document JSON output. Computed/synthesized values fall back to their record-level origin (`file:line:col (computed): `, `file:record N (computed): `, or `file:byte N (computed): `), and `--explain` notes `where: computed value (record-level origin)` when fallback triggers. Refused with `--sample`, `--repl`, and non-JSON `--to` targets. |
| `--path-out DIALECT` | Emit each matched value's origin path formatted in `jq`, `jsonpath`, `xpath`, or `css` dialect. Works standalone (printing paths only) or combined with `--where` across all query modes (`jq`, `--jsonpath`, `--sql`, `--sq`, `--xpath`, `--css`). Refused with `--sample`, `--repl`, and non-JSON `--to` targets. |
| `--follow` | Live-tail one or more growing record-framed files, directories, or glob patterns (`ndjson`, `json`, `--seq`, `csv`, `tsv`, `plain`, `-R`, `yaml`, `cbor`, `msgpack`), holding incomplete trailing records until completed, dynamically discovering newly created matching files, handling truncation, log rotation/rename-reopen, and deletion draining, printing source-switch notices on stderr, and flushing output before waiting. Implies `--unbuffered` and `--skip-bad`. |
| `--repl` | Interactive TTY-gated pipeline REPL (`stury --repl [options] [file...]`). Re-evaluates jq, `--jsonpath`, `--sql`, or `--sq` filters against piped or file input (with content probing, `--with` auxiliary sources, and `--args`/`--jsonargs`) using an in-session compile cache. Supports raw-mode POSIX terminal line editing (arrow keys, Home/End/Ctrl-A/E/K/U, history navigation), trailing `\` multi-line continuation, 40-line TTY preview capping (`:more` to show full output), `:mode jq|jsonpath|sql|sq`, `:raw`, `:compact`, `:history`, `:save PATH`, `:filter`, `:cache`, `:explain [filter]`, `:analyze [filter]`, `:help`/`:h`, and `:quit`/`:q` (or EOF), writing the last successful filter's output to stdout on clean exit. Refuses non-TTY sessions and cannot combine with `--follow`, `--stream`, `--stream-errors`, `--each`, `-f`, `--sample`, `--xpath`, `--css`, `--where`, `--path-out`, or `--explain`. |
| `--each` | Run the query independently on each file and prefix each output line with `FILE:` (colored when color output is active). With `-e`, exits non-zero if any file fails. Combining `--each` with binary (`cbor`, `msgpack`, `arrow`, `parquet`, `xlsx`, `ods`), tabular DSV (`csv`, `tsv`, `plain`), or rendered (`table`, `markdown`) `--to` targets requires `--no-filename`. |
| `--no-filename` | Suppress the `FILE:` prefix of `--each` (required when combining `--each` with binary, tabular DSV, or `table`/`markdown` `--to` targets). |
| `-g GLOB`, `--glob GLOB` | Repeatable gitignore-syntax glob filter when walking directories (`*`, `?`, `[...]`, `**`, leading `!` to exclude, trailing `/` for directories only, leading/internal `/` anchored to the walk root). Positive globs override extension filtering; excluding globs skip matching files or whole directories. |
| `--files-from FILE` | Read input paths (newline- or NUL-separated; empty lines skipped) from `FILE`, or `-` for standard input. Positional `FILE` arguments run first, followed by list entries resolved relative to the current working directory (not the list file's directory). |
| `--no-ignore` | Disable `.gitignore`, `.ignore`, `.sturyignore`, `.git/info/exclude`, and global git excludes when walking directories; `[files].exclude` from `stury.toml` is still honoured (see [Project configuration](#project-configuration-sturytoml--sturytoml)). |
| `--explain` | Print the resolved format, framing, demand analysis, chosen execution route, active optimization hint, and routing reasons to stderr, then run normally (queries only; `check`/`fmt` use `--explain-config`). |
| `--explain-analyze` | Implies `--explain` and appends runtime execution actuals (`bytes_in`, `bytes_scanned`, `nodes_built`, `records_scanned`, `records_matched`, `rows_pruned`, `elapsed_ms`, and any fallback reason) to stderr after execution. |
| `--explain-config` | Print the active config path/root and per-file matched `[[rules]]` to stderr (`check` and `fmt` only). |
| `--canonical-jcs` | In `check`: strictly validate that each input is an RFC 8785 JCS canonical JSON document (no BOM, no insignificant whitespace, UTF-16 sorted unique keys, ES6 `Number::toString` numbers, minimal lowercase escapes, raw UTF-8/DEL). Refuses `--schema`, `--filter`, `--records`, `--seq`, `--non-finite`, `--dups`, `--skip-bad`, `--quarantine`, `-s`, and non-JSON `--from`. |
| `--skip-bad` | In filter runs and `check`: report bad records to stderr, skip them, continue processing, print a summary count to stderr, and exit `5` if any record was bad. Cannot combine with `--stream --stream-errors`. |
| `--stream-errors` | Requires `--stream`. Emits jq-compatible `["error", ...]` stream events on parse errors instead of stopping (and conflicts with `--skip-bad` and `--quarantine`); such a run exits `5` when error events were emitted and no valid stream event was seen, while a run with at least one valid event (e.g. `[1,x]`) keeps exit `0`. |
| `--quarantine FILE` | Implies `--skip-bad`. Write each rejected record (parse error or schema validation failure) as one JSONL object (`{"record":N,"at":"...","text":"...","problem":{...}}`) to `FILE`, slicing only the bad record and capping `"text"` at 64 KiB (with `"truncated": true` on oversized records). In `check --schema --quarantine FILE`, valid records are passed through to stdout. |
| `--redact /PTR` | Repeatable RFC 6901 JSON Pointer. In `check`, redacts offending values (and omits source snippets) at or beneath `/PTR` across `--report lines|json|sarif|github|gitlab|junit` and `--quarantine`. Also accepted on `fmt`, `edit`, and `diff`, where it fails closed by omitting raw source snippets from error messages. |
| `--baseline FILE` | In `check` (and `check --filter`), suppress findings whose line-independent SHA-256 fingerprint matches an entry in `FILE` (count-aware). Exits `0` if no new findings remain, `1` on new schema/filter failures, `5` on new syntax errors, `2` if `FILE` is missing or invalid. |
| `--update-baseline FILE` | In `check` (and `check --filter`), write all current findings to `FILE` atomically as deterministic sorted version-1 JSON, pruning resolved entries, and exit `0`. |

**Hidden expert flags** (parsed, but not shown in `--help` and not offered as completion candidates): `-b`/`--binary` (jq no-op compatibility).

### Parallelism and resource budgets

| Option | Behaviour |
| --- | --- |
| `--threads N` | Worker thread count (`N >= 1`). Default scales automatically up to available cores on large inputs and multi-file runs; `--threads 1` runs purely on the calling thread. Output order and exit status are identical at every `N`. |
| `--max-depth N` | Maximum container nesting depth (positive 32-bit integer; default `10000`). |
| `--max-memory N` | Evaluation and allocator heap budget in bytes (not a hard process RSS cap; unlimited by default on the CLI, `256 MiB` default in `serve`; decompression defaults to 256 MiB; `fmt` and query output also enforce an amplification guard of `max(64 MiB, 100× input)`, with the 64 MiB floor lowered to `--max-memory` when smaller, and input bytes noted as streaming records are consumed). Full queries over large arrays materialize a 16-byte tape node per value; set `--max-memory` or `--max-nodes` when handling untrusted inputs. In parallel runs, applies per worker; memory-mapped (`mmap`) input files do not count toward the heap budget. |
| `--max-steps N` | Maximum VM/SQL step budget for query evaluation (unlimited by default on the CLI, except built-in safeguards of `10000000` steps for PEG VM matching and `10000000` total non-linear regex backtracking retries across start positions; explicit `--max-steps` overrides both tighter and looser; `10000000` default in `serve`). |
| `--max-nodes N` | Maximum visited node count per document, including flat array elements and skipped siblings (unlimited by default on the CLI; `1000000` default in `serve`). |

### Multi-source joins

Passing one or more `--with NAME=[FORMAT:]PATH` flags binds each file to `$NAME` and automatically makes seven join helpers available in the jq filter:

- `index_by(f)`: builds a lookup object keyed by `f` (last row wins).
- `group_by_key(f)`: builds a lookup object mapping each key `f` to an array of matching rows.
- `lookup($idx; $key)`: looks up `$key` in an index built by `index_by`/`group_by_key` (or a plain object/array).
- `hash_join($right; left_key; right_key)`: inner join emitting `[left, right]` pairs.
- `left_join($right; left_key; right_key)`: left outer join emitting `[left, right]` or `[left, null]`.
- `semi_join($right; left_key; right_key)`: keeps left rows that have at least one match in `$right`.
- `anti_join($right; left_key; right_key)`: keeps left rows with no match in `$right`.

The format prefix in `NAME=[FORMAT:]PATH` is optional (e.g. `--with cfg=yaml:merge:config.yaml` or `--with users=users.csv`). Without a prefix, the extension selects the format. Single-value inputs load as their value; framed inputs (`ndjson`, `csv`, `tsv`, `cbor`, `msgpack`, etc.) load as an array of records. Demand analysis also scans `--with` sources partially when only specific fields are referenced.

### Cross-language composition (`~<lang>(...)`)

`jq` and `--sql` share a compile-time embedding sigil `~<lang>(...)` (and raw-brace `~<lang>{ ... }` with language-aware balanced scanning, or hash-delimited `~<lang>#{ ... }#` / `~<lang>##{ ... }##` when the body contains `}` or `}#` — `~jsonpath{ $.a }` trims surrounding ASCII whitespace for RFC 9535 while `~jsonpath#{ $.a }#` skips inner interpretation) for query languages (`~sql`, `~jq`, `~jsonpath`, `~css`, `~xpath`, `~sq`, `~peg`; data formats like `~json` are rejected):

- **Inside `jq`**: `~sql("...")`, `~jsonpath("...")`, `~css("...")`, `~xpath("...")`, `~jq("...")`, `~sq("...")`/`~sq{ ... }`, and `~peg("...")`/`~peg{ ... }` run as streaming generators on `.`, with lexical `$var`/`--with` capture or an optional 2nd-arg bindings object (`~sql("SELECT o.id, u.name FROM orders o JOIN users u ON o.uid = u.id"; {orders: .orders, users: .users})`). For `~sq`, the embedded program receives the current value as `input`, honors `--sq-shadowing-keywords` (and `stury.toml` `[defaults].sq_shadowing_keywords`), prefixes runtime errors with `~sq: `, and streams each emitted result. For `~peg`, the compiled grammar parses string input with its entry rule (raising a `line, col` error on mismatch or non-string input; wrap in `try ~peg{ ... }` for fallible parsing).
- **Inside `--sql`**: `FROM ~jq('.orders[]')`, `JOIN ~jsonpath('$.users[*]', users)`, `FROM ~css('table tr')`, `FROM ~xpath('//item')`, `FROM ~sq{ input.orders[*] }`, and `FROM ~peg{ ... }` act as table sources; scalar `~<lang>('...' [, expr])` (including `~sq('...', row)` and `~peg{ ... }(col)`, which propagates SQL `NULL`), `ARRAY(~<lang>(...))`, and `EXISTS(~<lang>(...))` work in expressions.
- Demand analysis propagates paths across language boundaries (visible under `--explain`), as does `check --filter`. RFC 9535 `--jsonpath` remains pure with no `~` extension.

## Subcommands

### `check`

Validates every named file (or stdin) without running a filter. Prints nothing on success and exits `0`.

- Plain JSON input (`--from json`, `.json`, or stdin) validates each document strictly against RFC 8259; concatenated streams of multiple JSON values (e.g. `[][]`, `{"a":1} "x"`) are accepted as multi-document JSON streams.
- An empty, whitespace-only, or BOM-only single-document JSON input fails with `empty input` (exit `5`), while framed streams (`--from ndjson`, `--seq`) validly contain zero records.
- NDJSON, `--seq`, multi-document YAML, CBOR, and MessagePack streams are checked record by record. Large NDJSON files parallelize automatically across `--threads`.
- CSV, TSV, and Plain DSV tables are validated as a whole document (an array of row objects, or an array of row arrays under `--no-header`). Pass `--infer` when validating against schemas with numeric or boolean cell types. Against a SQL DDL schema a CSV/TSV table is validated as an array of row objects against the selected table (see `--table` below); `--no-header` rows are arrays and do not match a table's row objects.
- Parquet and Arrow (`arrow`, `arrow:stream`) inputs are validated across every column, unlike column-pruned projection queries which skip unread column chunks without judging their contents.
- With `--sq` and a check program (inline `FILTER` or `-f rules.sq`, where relative `source` paths resolve against the `.sq` script's directory), evaluates `shape` contracts and `assert`/`warn` rules against each input — iterating record by record on framed streams (NDJSON, `--seq`, multi-doc YAML `---`, CBOR/MessagePack sequences) with file-accurate line/column/offset provenance (or slurping records into `inputs` under `-s`) — and reports findings through the same unified check/baseline/report pipeline (`--report lines|json|sarif|github|gitlab|junit`, `--baseline`, `--update-baseline`, `--no-baseline`, `--baseline-root`, `--max-errors`, `--explain-config`). Explicit `check { ... }` wrappers are optional under `check --sq` — shape-only programs (`shape S { ... } input: S;`), unwrapped `assert`/`warn`/`for` statements, and plain boolean expressions all work directly. `assert` failures emit `sq.check` errors (exit `1`) and `warn` failures emit `sq.warning` warnings (exit `0` if no errors). Supports `--sq-shadowing-keywords <mode>` to control shadowing policy. See [docs/sq/shapes-and-check.md](sq/shapes-and-check.md).
- With `--schema FILE`, checks each input against a JSON Schema (Drafts 4, 6, 7, 2019-09, and 2020-12), SQL DDL (`.sql` / `.ddl`), W3C XML Schema 1.0/1.1 subset (`.xsd`, or `.xml`/stdin with `<xs:schema>`), or XML DTD (`.dtd`, or `.xml`/stdin with an internal `<!DOCTYPE ... [...]>` subset). Schema files themselves may be written in JSON, YAML, TOML, SQL DDL, XSD, or DTD.
  - XML inputs validated against XSD/DTD need no extra flags (`stury check --schema order.xsd order.xml`). XML attributes (`xs:attribute`, `xs:attributeGroup`, `xs:anyAttribute`, DTD `<!ATTLIST>`), including typed XSD attributes, are validated directly on elements; child-element order is enforced for XSD `xs:sequence` and DTD ordered content models while `<xs:all>` and DTD mixed content stay unordered. Schema-guided scalar checks parse XSD integers, decimals, and booleans (including `+5`, `1`, `0`) while keeping `xs:string` elements like `<zip>12345</zip>` as strings. Single and repeated child elements both validate, and prefixed namespace elements (`<ns:order xmlns:ns="...">`) match `targetNamespace`. Unsupported XSD constructs fail closed at compile time: `xs:assert`/`xs:assertion`, `xs:unique`/`xs:key`/`xs:keyref`, `xs:alternative`, `xs:openContent`/`xs:defaultOpenContent`, `xs:explicitTimezone`, `substitutionGroup`, non-flat ordered content models exceeding 64 NFA states, and external `xs:include`/`xs:import`/`xs:redefine`/`xs:override` or external DTD URI fetches.
  - `--schema-ref DIR` confines local `$ref` file resolution to `DIR` (default: schema file's directory) and indexes schema `$id` / `$anchor` declarations across `DIR` so cross-file URI references resolve without network access (failed resolutions include the full `$ref` resolution chain in the diagnostic). The index scan is capped at 512 files, 16 MiB, and a depth limit; hitting a cap prints a one-time truncation warning, and a `$ref` that cannot be resolved because of a cap fails with a `budget exceeded` diagnostic instead of a silent miss. Repeatable `--schema-ref URL_PREFIX=DIR` (e.g. `--schema-ref http://localhost:1234/=./remotes`) maps remote HTTP/HTTPS `$ref` and `$schema` URIs offline to local directories under the same path-containment rules. Remote URLs are never fetched over the network.
  - `--schema-draft 4|6|7|2019-09|2020-12` sets the draft when `$schema` is omitted (default `2020-12`). When the schema declares a different `$schema`, `$schema` takes precedence and a warning is printed to stderr.
  - `--format-assert` enforces `format` annotations as assertions.
  - `--no-format NAME[,NAME...]` (repeatable or comma-separated) exempts specific JSON Schema `format` names from assertion across `check`, `schema`, `diff`, `fmt`, and `serve` (the 19 standard JSON Schema formats plus stury extensions `local-time` and `local-date-time`).
  - `--table NAME` selects one table from a multi-table SQL DDL schema (`.sql` / `.ddl`) instead of the default first table (which otherwise prints a warning naming the table it uses). `NAME` is case-insensitive and may be schema-qualified (`schema.table`); a name matching no table exits `2`. `--table` applies to every schema the command compiles (`--schema`, `schema diff` files, and `schema sample`/`odin` files) and is an error with a non-DDL schema or no schema. Single-object inputs keep the existing row-object validation, so `--table` changes only which table is compiled.
    - **CSV workflow:** with a tabular input (CSV/TSV/DSV or a sheet with a header row) the selected table is checked as an array of row objects: the header maps cells to table columns (a header column the table does not define is an additional-property failure, since DDL columns are closed by default; a required column missing from the header fails each row), every row is type/required/`CHECK`-checked (pass `--infer` for numeric or boolean cells, as usual for DSV), and primary-key and `UNIQUE` constraints are enforced across rows of that one file (`duplicate primary key value` / `duplicate unique key value`; a key tuple with a NULL or missing component is distinct, as in SQL, and a primary-key column with a `DEFAULT` may be omitted). Key checks are per file, like the foreign-key pass below: rows in another input file are not compared. Framed record streams (NDJSON, `--seq`, multi-document YAML, …) still validate record by record, so cross-row key checks do not span records there; a JSON/YAML array document is likewise not split into rows by default (pass `--records` to validate elements independently; the library's `as_array` DDL compilation covers whole-array DDL checks).
    - **Foreign keys** are a separate pass over a whole tabular dataset. A self-referencing foreign key (`REFERENCES <this table>(...)`, unqualified or schema-qualified) is enforced: each non-NULL tuple must appear in the referenced columns of some row of the same file (`foreign key constraint failed: col -> table(refcol): value` at `/row/col`). Nullability follows SQL `MATCH SIMPLE`: a tuple with any NULL or missing component passes. A foreign key to another table is skipped in a single-file check because the parent rows are not in the input dataset; a referenced table absent from the DDL is not an error. An empty referenced column list (`REFERENCES t`) means the referenced table's primary key (for a self-reference, the selected table's). Single-row inputs are not foreign-key checked.
  - When `anyOf` or `oneOf` fails to match any branch, validation reports the closest failing branch (`best_match`) so diagnostics pinpoint the mismatched field instead of only reporting the union keyword.
  - `--max-errors N` stops reporting after `N` validation errors per file.
  - `--report lines|json|sarif|github|gitlab|junit` selects output format:
    - `lines` (default): `file:line:col: message at /pointer` with source snippets on stderr (with `stury: N baselined, M new` when `--baseline` is active).
    - `json`: one unified structured JSON report (`version: 1`, `summary: {total, errors, warnings, baselined, new}`, and `diagnostics: [{code, severity, message, file, line, column, pointer, schema_path, fingerprint, suggestion?}]`) on stdout, respecting `--redact /PTR`. Zero findings emits an empty `diagnostics: []`.
    - `sarif`: one unified **SARIF v2.1.0** JSON document on stdout across all checked files (`$schema`, `version`, `runs[0].tool.driver` with deduplicated `rules[]`, and `runs[0].results[]` with normalized URI locations, 1-based line/column regions, line-independent `partialFingerprints.{primaryLocationLineHash, "stury/v1"}`, and `properties.{pointer, schemaPath, suggestion}`), respecting `--redact /PTR`. Zero findings emits a valid SARIF document with `"results": []`.
    - `github`: GitHub Actions workflow command annotations (`::error file=...,line=...,col=...,title=...::...`) on stdout with exact GitHub escaping (`%`, `\r`, `\n`, `:`, `,`), omitting `file`/`line`/`col` when absent or stdin. Zero findings emits nothing.
    - `gitlab`: one unified **GitLab Code Quality** JSON array on stdout (`description`, `check_name`, line-independent SHA-256 `fingerprint`, `severity`, `location.{path,lines.begin}`). Zero findings emits `[]`.
    - `junit`: one unified **JUnit XML** document (`<testsuites><testsuite><testcase>...</testcase></testsuite></testsuites>`) on stdout with 1 `<testcase>` per checked file (or `<filter>` / `<schema>`), passing `<testcase/>` on clean files and strictly 1 `<failure type="code" message="...">` per failing `<testcase>` (combining multiple findings for a file into the failure body), with strict XML 1.0 escaping.
  - Stable diagnostic codes: `parse.*` (`parse.empty_input`, `parse.duplicate_key`, `parse.budget_exceeded`, `parse.<fault>`), `io.read_error` (decompression or input read errors), `schema.*` (`schema.type`, `schema.required`, `schema.additional_properties`, `schema.enum`, `schema.minimum`, `schema.maximum`, `schema.multiple_of`, `schema.min_length`, `schema.max_length`, `schema.pattern`, `schema.pattern_limit`, `schema.format`, `schema.min_items`, `schema.max_items`, `schema.unique_items`, `schema.foreign_key`, `schema.any_of`, `schema.one_of`, `schema.one_of_many`, `schema.union`, `schema.number`, `schema.check_failed`), `filter.*` (`filter.unknown_property`, `filter.wrong_type`, `filter.index_out_of_bounds`), `compat.*` (`compat.breaking`, `compat.forward_breaking`, `compat.breaking_change`, `compat.forward_change`, `compat.unproven`, `compat.forward_unproven`, `compat.unproven_change`), `fmt.unformatted`, `fmt.range`, `fmt.error`, `edit.changed`, and `edit.error`.
  - Fingerprints are deterministic 64-character lowercase SHA-256 hex digests over `(code, normalized_file, pointer, schema_path, detail)`. They exclude `line`, `column`, binary byte offsets, and redacted instance values, so inserting or removing blank lines or comments, shifting binary offsets, or toggling `--redact` never breaks baseline suppression or SARIF/GitLab tracking.
  - `--baseline FILE`, `--update-baseline FILE`, `--no-baseline`, and `--baseline-root DIR` let teams adopt schemas incrementally. Paths normalize relative to `--baseline-root`, or the active `stury.toml` directory, or the baseline file's directory, so running from a subdirectory produces identical fingerprints; duplicate identical fingerprints collapse with `"count": N` (`N > 1`). Commit the generated baseline file and pass `--baseline` (or set `[check].baseline` in `stury.toml`) in CI across any `--report` format (`lines`, `json`, `sarif`, `github`, `gitlab`, `junit`) to fail only on new findings (`--max-errors` applies after baseline suppression so baselined findings never hide new errors). Pass `--no-baseline` to inspect all findings for one run, or re-run `--update-baseline` to prune fixed issues (`--update-baseline` cannot combine with `--report`).
  - `--explain-config` prints the active config path/root and per-file matched `[[rules]]` to stderr before validating.
  - Exits `1` when input parses cleanly but fails the schema, `5` on syntax error, `2` if the schema, config, or baseline fails to load or compile.
- With `--filter EXPR --schema FILE` (or `--filter -f FILTER_FILE --schema FILE`, `--filter --from-file FILTER_FILE --schema FILE`, or `-f --filter FILTER_FILE --schema FILE`, where `-f`/`--from-file` reads the filter from `FILTER_FILE` or `-` for stdin; also `--jsonpath` / `--sql`), statically checks a jq filter, stateless SQL query, or RFC 9535 JSONPath query against a JSON Schema, SQL DDL, XSD, or DTD schema without reading any input files, reporting invalid property/index/attribute (`.&attr`) accesses with `"did you mean ...?"` suggestions (exits `0` if valid, `1` on filter errors, `2` on usage/schema/baseline error, `3` on filter syntax error; supports `-f`, `-s`, `-R`, `-n`, `--from csv|tsv|plain|xml`, `--no-header`, `--infer`, `--max-errors`, `--baseline`, `--update-baseline`, and `--report lines|json|sarif|github|gitlab|junit`). `--sq` cannot be combined with `check --filter`; declare `check { ... }` rules and run them standalone with `stury check --sq`. Unknown-property typo checks require a closed object schema (e.g. `"additionalProperties": false`, SQL DDL, or XSD), since open JSON Schemas allow extra keys by default.

### CI reporting, GitHub Action, and pre-commit hooks

`--report json|sarif|github|gitlab|junit` is supported across `check`, `check --filter`, `diff --compat` (`schema diff --compat`, `diff --shape --compat`), `fmt --check`, and `edit --check`. Passing `--report` on unsupported combinations (such as `fmt` or `edit` without `--check`, `--report` values other than `json` on `diff` without `--compat`, or `--diff` with structured CI reports) exits `2`. `diff --report json` (and `schema diff --report json` / `diff --shape --report json` without `--compat`) emits line-delimited JSON change/inclusion objects instead of the human lines.

**GitHub Action (`action.yml`):** Pin to a release tag (e.g. `v0.5.1`):

```yaml
- uses: filip-41/stury@v0.5.1
  with:
    command: check                 # omit to only install stury on PATH
    args: --schema schemas/config.json config/
    config: stury.toml             # optional: explicit project config path (--config)
    report: github
    baseline: .stury-baseline.json # optional: suppress baselined findings
    sarif-file: stury.sarif        # optional: also write SARIF v2.1.0 for codeql-action/upload-sarif
```

**pre-commit (`.pre-commit-hooks.yaml`):**

```yaml
repos:
  - repo: https://github.com/filip-41/stury
    rev: v0.5.1
    hooks:
      - id: stury-check
      - id: stury-fmt-check
      - id: stury-edit-check
        args: ['.version = "0.5.1"']
```

### `fmt`

Reformats each input in canonical layout or transcodes to `--to FORMAT`.

- Without `--to`, writes back in each input's own format.
- TOML table keys are not indented by default; pass `--indent N` or `--tab` to indent keys under `[table]` headers.
- YAML output preserves original plain keys during `fmt` and surgical `edit`, and quotes YAML 1.1 ambiguous words (such as `'y'`, `'yes'`, `'on'`) on synthesized or full-reflowed nodes for YAML 1.1 reader safety.
- `-i` / `--in-place` rewrites each regular file atomically via a temporary file and rename (refuses symlinks, special files, stdin `-`, or a `--to` format differing from the file's format). Running `-i` on a directory requires `--recursive` (and prompts on a terminal unless `--yes` is passed). When multiple files are processed, prints `stury: N of M files changed` to stderr.
- `--check` writes nothing to stdout (unless combined with `--diff`), compares each file against stury's canonical formatter output (so valid but non-canonical files report `is not formatted`), reports each file that would change on stderr (plus `stury: N of M files would change` for multiple files, or emits structured CI reports under `--report json|sarif|github|gitlab|junit`), and exits `1` if any file is not formatted.
- `-d` / `--diff` emits a standard POSIX unified diff (`--- <file>`, `+++ <file>`, `@@ ... @@` hunks with 3 lines of context) to stdout for every file that would change, without modifying any files (exits `0` alone, or `1` when combined with `--check`). Mutually exclusive with `--in-place` and structured CI `--report` formats.
- `--range L:C-L:C` formats only the minimal syntax node(s) covering the 1-based line:column range `[start, end)` on stdin or files and splices the formatted bytes back while leaving surrounding bytes untouched (cannot combine with `--to` format conversion or `--to table`/`markdown`; invalid or unsupported ranges emit the `fmt.range` CI diagnostic code under structured `--report`).
- `--schema FILE` validates every input (and every record in framed streams) before writing any output, leaving `--in-place` targets untouched on failure (supports `--schema-ref`, `--schema-draft`, `--format-assert`, and `--no-format`).
- `--with-attrs` materializes XML/HTML attributes as `@attr` keys (and `#text` for attributed scalar elements) without emitting dropped-attribute notes.
- `--facts` prints a note on stderr if the target format had to drop source facts (for example, comments when converting JSONC to JSON), and labels `--infer` scalar types. Dropped XML/HTML attributes are also noted automatically on stderr when converting to non-attribute targets without `--with-attrs`.
- `--explain-config` prints the active config path/root and per-file formatting policy/matched rules to stderr before formatting.
- Single-document target formats (`toml`, `xml`, `html`) refuse multiple documents on stdout (use `--in-place` to format multiple files independently).
- Output size is bounded by `min(--max-memory, max(64 MiB, 100× input))` (or `max(64 MiB, 100× input)` when `--max-memory` is unset) to guard against deeply nested formatter amplification.

### `edit`

Applies a jq filter (or, with `--sq`, an `sq` `update { ... }` block) to each input and reconciles the result back onto the original bytes:

- With `--sq`, an update program edits through `sq`'s snapshot overlay (`set`, `drop`, `rename`, `insert`, `append`, `prepend`, `move`, `merge`) and commits only changed regions back into the original bytes across single-document formats as well as framed multi-record streams (NDJSON, `--seq`, multi-doc YAML `---`, concatenated JSON, and CBOR/MessagePack sequences, preserving `---` separators and untouched record bytes); explicit `update { ... }` wrappers are optional under `edit --sq` (unwrapped top-level verbs and `for` loops wrap implicitly). Supports `-i`/`--in-place`, `--arg`/`--argjson`, `--with`, and `--sq-shadowing-keywords <mode>` (see `stury edit --sq [-i|--in-place|--check|-d|--diff] [--sq-shadowing-keywords MODE] [--arg/--with] (-f FILE | <expr>) [file...]`). `-f query.sq` reads the program from a file (resolving relative `source` paths against the `.sq` script's directory) and selects `--sq` from the extension when no mode flag is given.
- Untouched bytes, comments, key/number spellings, and indentation are preserved; identity `.` is byte-for-byte identical.
- Single-document formats require the filter to emit exactly 1 output (exit `5` otherwise).
- Multi-document streams (multi-doc YAML `---`, concatenated JSON/JSONC/JSON5, CBOR/MessagePack streams) edit document by document and enforce a 1-to-1 invariant: if any input document yields `0` or `>1` outputs (e.g. `select(...)` or `.[]`), `edit` exits `5` naming the document index and leaves `--in-place` targets untouched.
  - `--doc-where EXPR` evaluates jq predicate `EXPR` on each document and edits only documents where it yields a truthy value, leaving non-matching documents byte-for-byte untouched.
  - Under `-d` / `--diff`, a POSIX unified diff is emitted (with `# unshared ...` notes above if YAML anchors were unshared, and a `! documents: N -> M` header plus stderr warning on document-count changes).
- Line/row record streams (NDJSON, `--seq`, CSV/TSV, `-R` raw lines) edit record by record (`empty` drops a record, multiple outputs insert records), and `-s` runs the filter once on the array of all records (requiring an array output).
- Markdown (`.md` / `.markdown`) files with YAML (`---` ... `---`/`...`) or TOML (`+++` ... `+++`) frontmatter are edited losslessly inside the frontmatter block (including `edit --patch` and `edit --merge-patch`), preserving the Markdown body bytes verbatim.
- Comment facts (`.@comment` / `.@head_comment` / `.@comment_head`, `.@inline_comment` / `.@comment_inline`, and `.@foot_comment` / `.@comment_foot`) support lossless editing across YAML, TOML, JSONC, JSON5, dotenv, INI, and HCL.
- Updating an existing TOML date/time field with a valid RFC 3339 or TOML date/time string preserves it as an unquoted native TOML literal; use `date("...")` in jq filters to construct a typed native TOML date/time value on any key (invalid dates error cleanly).
- `--reflow` permits container reformatting on layout conflicts and unsharing YAML anchors, aliases, or `<<` merge keys (refused without `--reflow`); only the edited path changes while other aliases keep their original value. Every unshare event is reported as a `stury: note` on stderr and as a `# unshared ...` line above the unified diff under `--diff`.
- `--edit-anchors` edits a YAML anchor definition in place so every `*alias` and `<<: *alias` referencing it follows the change (editing through an alias or deleting a live-aliased anchor still refuses unless `--reflow` is also passed).
- `-i` / `--in-place` rewrites regular files atomically (passing a directory requires `--recursive`, and `--yes` skips the interactive prompt); `--check` exits `1` if any file would change (and accepts `--report lines|json|sarif|github|gitlab|junit`); `-d` / `--diff` previews a POSIX unified diff (full file context, including Markdown body context for frontmatter) without modifying files. Both `--in-place` and `--check` print a `stury: N of M files ...` summary to stderr when processing multiple files.
- `-c`, `-S`, and `-a` apply to synthesized extra records, `-s` slurped output, and cross-format `--patch`/`--merge-patch --to` output; format-preserving edits keep existing layout and key order, using `--indent N` / `--tab` only for newly inserted or reflowed containers.
- `--patch` applies a single RFC 6902 patch document to every input document; a patch file containing several concatenated RFC 6902 arrays instead applies them positionally, one per input document (the form `diff --emit-patch` emits for multi-document inputs), and its document count must match the input's. `--merge-patch` always applies its single merge-patch document to every input document.
- `--to` and `--facts` are supported with `--patch` and `--merge-patch` (for jq filter edits, each file is written in its own format; cross-format `--patch`/`--merge-patch` prints a stderr note when source comments or attributes are dropped, and accepts `--facts` matching `fmt --facts`).

### `diff`

Three modes:

1. **Value diff** (`stury diff OLD NEW`): prints human-readable `+`, `-`, `~` lines (or line-delimited JSON with `--report json`), exiting `0` if identical and `1` if differences exist.
   - `--emit-patch` emits an RFC 6902 JSON Patch array (`add`, `remove`, `replace`, `move`). For multi-document streams (NDJSON/`--seq` records, multi-document YAML, concatenated JSON) whose two sides have the same number of documents, it instead emits one compact RFC 6902 array per document, one per line in document order, with paths relative to each document; `stury edit --patch FILE` applies such a sequence positionally, so `stury diff --emit-patch OLD NEW > PATCH; stury edit --patch PATCH OLD` round-trips. A document-count mismatch (including a single-document side) is refused with exit `2` instead of emitting an unapplicable patch. (Plain `diff` output still shows paths into the synthetic document array, e.g. `.[0].a`.)
   - `--emit-merge-patch` emits an RFC 7396 JSON Merge Patch object (mutually exclusive with `--emit-patch`, `--set`, `--position`, `--key`, `--facts`, and `--report`). Limitation: for multi-document inputs it still emits a single merge patch for the synthetic document array, which does not round-trip through `edit --merge-patch` (a single merge patch applies to every document); use `--emit-patch` for multi-document round-trips.
   - `--set` compares arrays as unordered sets; `--position` compares strictly by index (mutually exclusive; default is sequence LCS).
   - `--key [PATH=]MEMBER` (repeatable) matches array elements by object member `MEMBER` (optionally scoped to `PATH`, e.g. `--key .users=id`). Exits `2` if a `--key` rule matches no array element.
   - `--ignore-path /PTR` (repeatable) excludes matching RFC 6901 JSON Pointer subtrees (with `*` single-segment wildcard support, e.g. `--ignore-path /updated_at` or `--ignore-path /items/*/id`) from both default structural diffs and `--emit-patch` output.
   - `-C` / `-M` control ANSI color highlighting on human diff output (unified diffs in `fmt --diff` and `edit --diff`); auto-enabled on a TTY unless `NO_COLOR` or `-M`.
   - `--facts` includes all metadata fact differences (such as comments, tags, anchors, and attributes). XML and HTML attributes are compared by default even without `--facts` and render as `.&attr` paths.
2. **Shape diff** (`stury diff --shape OLD NEW`): infers schemas for both inputs and compares their structure.
3. **Schema compatibility diff** (`stury schema diff OLD NEW`): compares JSON Schema, SQL DDL, XSD, or DTD schemas (including XML attribute constraints), reports keyword changes, and proves backward (`old ⊆ new`) and forward (`new ⊆ old`) inclusion with counterexample witnesses when inclusion fails. For SQL DDL tables, primary-key (`primaryKey`), `UNIQUE` (`uniqueKeys`), and foreign-key (`foreignKey`) changes are reported as changes too (`old -> new` column lists, e.g. `org_id->orgs(id)`; constraint names and group order alone are not changes), so a key-only change still exits `1` without `--compat`. Identifier case alone is not a change, nor is key-group order, but column order within a key (index order) is reported as a change. Key changes also feed the `--compat` verdicts. Keys constrain whole datasets, not single rows, and the inclusion prover judges single rows: it can produce no dataset witness, and an added key may even be redundant (for example `UNIQUE` on the primary-key column), so no precise dataset-level `No` follows from the key lists alone. A key change therefore only ever downgrades a direction it contradicts, from `Yes` to `Unknown` at the key keyword, and `--compat` exits `1` for that direction: a pure addition of key groups (`Narrows`, such as a new `UNIQUE` or foreign key) under `backward`/`full`, a pure removal (`Widens`) under `forward`/`full`, and a changed or incomparable key set (`Both`) under either. The provable direction is kept: purely adding groups does not downgrade `forward` (every dataset valid under the new, larger key set is valid under the old), and purely removing groups does not downgrade `backward`. `--table NAME` selects the compared table in both files when either is multi-table.
   - `--compat backward|forward|full` sets the exit condition (`0` when the requested direction is proven `Yes`, `1` otherwise, including when a key change downgrades it as above). Pass `--allow-unknown` with `--compat` to exit `0` when the verdict is `Unknown` (failing with exit `1` only when proven `Incompatible`). Without `--compat`, exits `0` only when both directions hold and no keyword changed.

### `merge`

Performs a syntax- and schema-aware 3-way structural merge across structured formats (JSON, JSONC, JSON5, YAML including multi-document `---` streams matched by Kubernetes `apiVersion`/`kind`/`metadata.namespace`/`metadata.name`, TOML, XML, HCL, INI, Dotenv, CBOR, and MessagePack). Untouched bytes, comments, and formatting are preserved via `edit.Overlay`; non-conflicting sibling edits merge cleanly even when another key conflicts; unparseable input or duplicate object keys (including repeated XML sibling tags) fall back transparently to line-based `diff3` unless `--no-fallback` is passed.

```sh
stury merge [options] <base> <ours> <theirs>
stury merge --git %O %A %B [--marker-size %L] [--target-path %P]
stury merge --install-git
```

**Options:**

- `--git`: Git custom merge driver mode. Atomically overwrites `<ours>` (`%A`) in place (preserving file mode) on both clean and conflicted merges, writing nothing to stdout.
- `--install-git`: prints ready-to-paste `~/.gitconfig` (`[merge "stury"]`) and `.gitattributes` snippets for supported formats and exits `0`.
- `--target-path PATH`: logical repository path (Git `%P`) used for format detection and `stury.toml` rule matching when temporary files lack the real extension.
- `--marker-size N`: conflict marker width in characters (Git `%L`, default `7`).
- `--ours` / `--theirs`: resolve structural conflicts automatically by favoring one side (mutually exclusive).
- `--diff3`: include the `||||||| <base>` section in conflict markers.
- `--ours-label S`, `--base-label S`, `--theirs-label S`: customize conflict marker labels.
- `--no-fallback`: fail with exit `5` instead of falling back to line-based `diff3` on parse errors or duplicate keys.
- `--key [path=]member`: match array elements by object member key (repeatable; appended after matching `stury.toml` `merge_keys` so CLI rules take precedence).
- `--schema FILE` (plus `--schema-ref`, `--schema-draft`, `--format-assert`, `--no-format`): validate the merged document against a schema and exit `1` with a `[schema]` conflict diagnostic if semantic invariants are violated (e.g. `dependentRequired`).
- `--facts`: merge comment facts and report conflicting comment changes.
- `--reflow` / `--edit-anchors`: opt in to layout reflow (for example when adding new HCL labeled blocks) or YAML anchor editing.
- Also accepts `--from`, `-o`/`--output`, `--dups`, `--yaml-schema`, `--non-finite`, `--unread-entities`, `--max-memory`, `--max-depth`, `--max-nodes`, `--config`, and `--no-config`.

**Exit codes:** `0` clean merge (or `--install-git`), `1` merge conflict or post-merge schema violation (markers written to output or `%A`), `2` usage/config error, `5` I/O error or parse error with `--no-fallback`.

**`stury.toml` integration:** `[[rules]]` accepts `merge_keys = ["services=name", "$.items=id"]` alongside `format`, `schema`, and read options; matching rules apply automatically to `stury merge`.

### `inspect`

Inspects structural and storage metadata across all supported formats, emitting structured JSON (honoring `-c`, `--indent`, `--tab`, `-S`, `--to`, `-o`, directory walks, and stdin auto-detection):

- Single-file / stdin input emits one JSON object; multiple files emit one JSON object per line (NDJSON) with an added `"file"` field.

- **Parquet**: format version, `created_by`, `num_rows`, `num_row_groups`, total compressed/uncompressed byte counts, per-column schema & statistics (`path`, `physical_type`, `logical_type`, `nullable`, `repeated`, `null_count`, `encodings`, `codec`, `min`, `max`), `row_groups`, and `key_value_metadata`.
- **Arrow IPC (`arrow`, `arrow:stream`)**: `is_file`, `num_rows`, `num_batches`, column schema tree (`name`, `type`, `nullable`, `null_count`, `children`), and `batches`.
- **Excel (XLSX/XLSM) and OpenDocument (ODS)**: workbook-level `format`, `date_1904`, `has_macros`, `has_external_links`, `defined_names` (`name`, `value`, `local_sheet_id`), `tables` (`name`, `display_name`, `sheet`, `ref`, `header_rows`, `totals_rows`, `columns`), `pivots` (`name`, `sheet`, `ref`), and per-sheet `sheets` (`name`, `index`, `state`, `hidden`, `row_count`, `col_count`, `headers`, `dimension`, `has_formulas`, `formula_count`, `missing_cached_formulas`, `error_cell_count`, `has_merges`, `merge_count`, `has_comments`, `comment_count`, `has_threaded_comments`, `threaded_comment_count`, `has_auto_filter`, `auto_filter_ref`, `has_drawings`, `has_charts`, `hidden_row_count`, `hidden_col_count`).
- **CSV / TSV / Plain DSV**: `delimiter`, `has_header`, `num_rows`, `num_columns`, and `columns` header names.
- **Document & framed formats (JSON, NDJSON, JSON-seq, JSONC, JSON5, YAML, TOML, XML, HTML, CBOR, MessagePack, dotenv, INI, HCL)**: `format`, `num_documents`, `root_kind`, `node_count`, `max_depth`, top-level `keys` or array `num_rows`/`columns`, and present `facts`.

### `schema`

- `stury schema infer [FILE...]`: infers a JSON Schema (Draft 2020-12) from one or more inputs. `--records` splits a top-level JSON/YAML array into element records; `--ranges` records observed numeric min/max and string/array length bounds; `--infer` types CSV/TSV/XML/HTML scalars; `--to` writes the inferred schema in any data output format (e.g. `json`, `yaml`, `toml`, not `ddl`).
- `stury schema sample SCHEMA`: generates `--count N` (default `1`) deterministic values seeded by `--seed N` (default `0`), with recursion/nesting capped by `--depth N` (`1..32`, default `8`). `--invalid` generates values that fail the schema; `--comments` writes schema `description` fields as comments when the `--to` format supports comments (`jsonc`, `json5`, `yaml`, `toml`, `xml`, `html`, or DSV with `--out-comment`). Exits `1` if no satisfying (or failing) sample can be constructed.
- `stury schema odin SCHEMA`: generates Odin struct definitions and a `stury:lib/schema/model` registration procedure. `--package NAME` sets the package name (default: sanitized snake_case stem of the schema filename, appending `_types` when it collides with an Odin keyword or reserved package name such as `schema`). Unspellable `default` annotations (objects/arrays, carrier types like `time.Time`/`uuid.Identifier`, or defaults outside enum/union arms) are skipped, and bounded `number` without `multipleOf` selects `f64`. Exits `1` if the schema uses a keyword that cannot be represented in Odin types.
- `stury schema diff ...`: compares two schemas directly (`stury schema diff [--compat ...] OLD NEW`).

### `config`

Inspects or validates the project configuration (`stury.toml`):

- `stury config`: prints the resolved config path, project root, effective section settings (including `defaults.lib_dirs` and `check.redact`), and full details of all `[[rules]]` entries (or `config: none`). Pass `--to json` for structured JSON output.
- `stury config --check`: strictly validates the active config file, verifies all referenced schemas compile and any configured baseline exists, and exits `0` or `2`.
- `stury config schema`: prints the bundled JSON Schema for `stury.toml` to stdout (supports `-o`).

### Project configuration (`stury.toml`)

Place a strict TOML 1.1 `stury.toml` at your project root (or point to another path with `--config PATH` / `STURY_CONFIG`) so `stury check`, `stury fmt --check`, `stury fmt --diff`, `stury edit`, `stury diff`, `stury schema infer`, and queries pick up per-glob schemas, formats, dialects, ignores, redaction, and baselines automatically. Editor autocomplete is available via the generated JSON Schema at [docs/schemas/stury.schema.json](schemas/stury.schema.json):

```toml
#:schema https://raw.githubusercontent.com/filip-41/stury/main/docs/schemas/stury.schema.json
version = 1

[defaults]
dups = "refuse"
max_memory = 268435456
sq_shadowing_keywords = "enforce"

[files]
exclude = ["vendor/**", "**/testdata/**"]
respect_gitignore = true

[check]
report = "lines"
baseline = ".ci/stury-baseline.json"
redact = ["/credentials/*"]

[fmt]
indent = 2
sort_keys = true

[[rules]]
files = ["k8s/**/*.yaml"]
schema = "schemas/k8s.json"

[[rules]]
files = [".eslintrc", "tsconfig*.json"]
format = "jsonc"
sort_keys = false

[[rules]]
files = ["queries/*.jq"]
schema = "schemas/event.json"
lang = "jq"
```

- **Discovery & precedence:** `--no-config` > `--config PATH` > `STURY_CONFIG` env var > upward walk from `cwd` stopping at `.git` or filesystem root (nearest `stury.toml` wins). Option precedence is CLI flags > ordered matching `[[rules]]` (last matching rule wins per field; `schema = ""` clears an earlier rule's schema; `redact` unions; `[[rules]]` entries with `lang` set act as static filter-check rules with last-match-wins and require a non-empty `schema`) > `[defaults]`/`[files]`/`[check]`/`[fmt]` > built-in defaults.
- **Root anchoring:** All relative paths and globs inside `stury.toml` anchor to the config file's directory (`config_dir`), which also anchors baseline fingerprints and CI report paths (`sarif`, `json`, `github`, `gitlab`, `junit`). Pass `--baseline-root DIR` to override the report/baseline root explicitly.
- **No-arg project walk:** When a config is loaded and stdin is a terminal or `/dev/null` (CI runners), `stury check`, `stury fmt --check`, and `stury fmt --diff` walk `.` automatically; piped stdin (`echo '{}' | stury check`) continues validating stdin, and `stury fmt -i` still requires an explicit path.
- **Strict validation:** Unknown keys are refused with `"did you mean"` suggestions and `file:line:col` snippets; remote schema URIs (`http://`, `https://`) are refused in favor of local paths. Setting `sq_shadowing_keywords = "disabled"|"warn"|"enforce"|"strict-enforce"` under `[defaults]` configures `--sq-shadowing-keywords` project-wide for all `sq` queries, `edit --sq`, and `check --sq` runs.
- **Ignore-file and preview/JSON flag matrices:**

| Flag / setting | VCS & `.sturyignore` files | `[files].exclude` in `stury.toml` |
| --- | --- | --- |
| default (`respect_gitignore = true`) | applied | applied |
| `respect_gitignore = false` | skipped | applied |
| `--no-ignore` | skipped | applied |
| `--no-config` | applied | ignored (no config loaded) |

| Subcommand | Diff preview | Structured JSON output |
| --- | --- | --- |
| `check` | — | `--report json` (also `sarif`, `gitlab`, `junit`, `github`) |
| `fmt` | `-d` / `--diff` | `--check --report json` |
| `edit` | `-d` / `--diff` | `--check --report json` |
| `diff` | default output | `--report json` (or `--compat ... --report json`) |
| `merge` | — | exit `0` clean, `1` conflict/schema violation |
| `config` | — | `--to json` |

### `serve`

Runs a persistent line-delimited JSON (NDJSON) server over a local Unix domain socket (Unix), named pipe (Windows) (`stury serve --socket PATH`), or stdin/stdout (`stury serve --stdio`, all platforms). Experimental: the protocol and flags may change before 1.0. Keeping one process alive avoids repeated startup and filter or schema compilation across calls from scripts, editors, and local tools. In `--socket` mode, prints `listening on <socket>` to stderr once bound.

**Options:**

- `--socket PATH` / `--stdio` (exactly one required): `--stdio` serves NDJSON directly over stdin/stdout (flushing each response line). `--socket PATH` binds a Unix domain socket on Unix (`0600` permissions, unlinks only stale sockets, cleans up on `SIGINT`/`SIGTERM` or `--idle-timeout`) or a local Windows named pipe (`\\.\pipe\<name>`, current-user DACL, `PIPE_REJECT_REMOTE_CLIENTS`).
- `--max-cache N` (default `128`): total refcounted S3-FIFO cache entries shared across compiled jq, JSONPath, SQL, and schema programs (`0` disables caching compiled programs and parsed documents).
- `--max-request-bytes N` (default `16777216`, 16 MiB): maximum NDJSON request line length before returning `REQUEST_TOO_LARGE` and closing the connection.
- `--request-timeout MS` (default `10000`, 10s; `0` disables): per-request evaluation timeout in milliseconds, returning `TIMEOUT` on expiry.
- `--idle-timeout MS` (default `0`, disabled): exit cleanly after `MS` milliseconds with zero active connections.
- `--conn-timeout MS` (default `30000`, `0` disables): per-connection read/write idle timeout in milliseconds.
- `--max-conns N` (default `16`, max `4096`): maximum concurrent client connections.
- `--allow-files` (default `false`): strictly inline-data-only by default; denies `"file"` / `"schema_file"` fields, jq `import`/`include` module reads, and external schema `$ref` file loads with `FORBIDDEN_IO`. When enabled, file reads are non-blocking, regular-file-only, memory-budgeted, automatically decompressed and transcoded, infer format from file extension when `"from"` is omitted, and are strictly contained within `--schema-ref` (or the working directory) and `-L` directories. SQL file URI sources (`FROM 'path'`) are always rejected with `FORBIDDEN_IO`.
- Reuses `--max-steps` (default `10000000`), `--max-memory` (default `268435456`, 256 MiB), `--max-depth` (default `10000`), `--max-nodes` (default `1000000`), `--expansion-limit` (default `1000000`), `--dups`, `--schema-ref`, `--schema-draft`, `--format-assert`, `--no-format`, `-L`/`--library-path`, `--config`, and `--no-config` (`--schema-ref` and `-L`/`--library-path` require `--allow-files`; project config `[defaults]` budgets/`dups`/`lib_dirs` and `[check]` `schema_ref`/`schema_draft`/`format_assert` apply unless overridden on the command line). Per-request `"budget"` overrides (`max_steps`, `max_memory`, `max_depth`, `max_nodes`, `expansion_limit`) may only tighten limits and are clamped to server caps.

**NDJSON protocol** (1 UTF-8 JSON object per `\n`-terminated line; unknown or duplicate request fields are rejected with `INVALID_REQUEST`; optional string/integer `"id"` is echoed on all response lines):

- `{"id":..., "op":"ping"}` -> `{"id":..., "ok":true, "version":"..."}`
- `{"id":..., "op":"stats"}` -> `{"id":..., "ok":true, "cache":{"entries":N,"max":M,"hits":H,"misses":K,"evictions":E},"doc_cache":{"entries":N,"max":M,"bytes":B,"max_bytes":M,"hits":H,"misses":K,"evictions":E},"requests":R,"active_conns":C}`
- `{"id":..., "op":"compile", "kind":"jq"|"jsonpath"|"sql"|"schema", "source":..., "opts":{...}?}` -> `{"id":..., "ok":true, "key":"<hex>", "cached":bool}`
  - `opts` for `jq`: `{"vars":["name", ...]}`. `opts` for `sql`: `{"vars":["name", ...], "null_missing_columns":bool}`. `opts` for `schema`: `{"schema_format":"json"|"yaml"|"ddl"|"xsd"|"dtd", "draft":"4"|"6"|"7"|"2019-09"|"2020-12", "format_assert":bool, "dups":"..."}`. `jsonpath` accepts no compile options.
- `{"id":..., "op":"query", "lang":"jq"|"jsonpath"|"sql"?, "filter":"..."|"key":"<hex>", "data":<val|str>|"file":"...", "from":"json"?, "to":"json"?, "vars":{...}?, "null_missing_columns":bool?, "dups":"default"?, "stream":false?, "budget":{...}?}`
  - Pass `"key"` from a prior `compile` response instead of `"filter"` (infers `"lang"` from the cached entry; returns `CACHE_MISS` if evicted/unknown).
  - Non-streaming (`"stream":false`): `{"id":..., "ok":true, "results":[...], "cached":bool}` (or `"output":"..."` when `to != "json"`; multi-result `--to yaml` separates documents with `---`, and single-document targets like `toml`/`xml`/`html` return `RUNTIME_ERROR` on multiple results).
  - Streaming (`"stream":true`): emits `{"id":..., "event":"item", "value":...}` for JSON output (or `{"id":..., "event":"item", "output":"..."}` for non-JSON text formats; tabular/`table`/`markdown` output is refused with `INVALID_REQUEST`), ending with `{"id":..., "ok":true, "done":true, "count":N, "cached":bool}`.
- `{"id":..., "op":"check", "schema":<obj|str>?|"schema_file":"..."?|"key":"<hex>"?, "schema_format":"json"|"yaml"|"ddl"|"xsd"|"dtd"?, "draft":"..."?, "format_assert":bool?, "data":<val|str>|"file":"...", "from":"json"?, "dups":"default"?, "max_errors":N?, "budget":{...}?}` -> `{"id":..., "ok":true, "valid":bool, "errors":[...], "cached":bool}` (single-document `from` formats only; framed formats return `UNSUPPORTED_FORMAT`).
- `{"id":..., "op":"fmt", "data":<val|str>|"file":"...", "from":"json"?, "to":"..."? (defaults to from), "indent":N?, "compact":bool?, "sort_keys":bool?, "ascii":bool?, "tab":bool?, "dups":"default"?, "budget":{...}?}` -> `{"id":..., "ok":true, "output":"..."}` (single-document `from` formats only).
- `{"id":..., "op":"inspect", "data":<val|str>|"file":"...", "from":"json"?, "dups":"default"?, "budget":{...}?}` -> `{"id":..., "ok":true, "info":{...}}` (supports columnar, tabular, spreadsheet, and generic document formats).
- `{"id":..., "op":"diff", "old":<val|str>|"old_file":"...", "new":<val|str>|"new_file":"...", "from":"json"?, "old_from":"..."?, "new_from":"..."?, "emit_patch":bool?, "emit_merge_patch":bool?, "facts":bool?, "arrays":"sequence"|"set"|"position"?, "ignore_paths":["/ptr",...]?, "dups":"default"?, "budget":{...}?}` -> `{"id":..., "ok":true, "equal":bool, "changes":[...] | "patch":[...] | "merge_patch":...}`.
- `{"id":..., "op":"edit", "filter":"..."|"key":"<hex>"|"patch":<arr|str>|"merge_patch":<val|str>, "data":<val|str>|"file":"...", "from":"json"?, "reflow":bool?, "edit_anchors":bool?, "dups":"default"?, "budget":{...}?}` -> `{"id":..., "ok":true, "output":"...", "changed":bool, "cached":bool}` (format-preserving edit keeping untouched bytes and comments).

Errors return `{"id":..., "ok":false, "error":{"code":"<CODE>","message":"...","line":L?,"col":C?}}` with stable codes `INVALID_JSON`, `INVALID_REQUEST`, `UNKNOWN_OP`, `CACHE_MISS`, `REQUEST_TOO_LARGE`, `COMPILE_ERROR`, `PARSE_ERROR`, `RUNTIME_ERROR`, `BUDGET_EXCEEDED`, `TIMEOUT`, `FORBIDDEN_IO`, `UNSUPPORTED_FORMAT`, and `INTERNAL_ERROR`. Non-framing errors keep the persistent connection open.

### `db`

Manages a directory-backed, indexed, lossless multi-format filestore (`my.stdb/`). Documents from any supported input format are stored as immutable `.bstury` blobs alongside optional Zstd raw text sidecars (for byte-verbatim surgical edits), an IEEE CRC-32 verified `manifest.stdb`, advisory OS `LOCK` coordination, user-declared equality hash indexes accelerating SQL/`sq` equi-joins, and an automatically maintained store-wide UTF-8 trigram fuzzy search index (`_trigram`). For the exact on-disk directory layout and binary wire formats (`STDBMAN`, `STDBHIDX`, `STDBTRIG`), see [docs/native.md](native.md#stdb-stury-db-directory-backed-indexed-filestore).

**Synopsis:**

```sh
stury db init    <store>
stury db put     <store> <path> [input|-] [--from <fmt>] [--alias <name>] [--tag <t>]... [--keep-raw|--no-keep-raw] [--infer] [--no-header] [--delimiter <c>] [--dups <p>]
stury db get     <store> <path|alias> [--to <fmt>] [-o <file>] [-c|-S|-a|--indent N|--tab|--max-width N|-C|-M]
stury db edit    <store> <path|alias> [--sq] [-f] <expr|file>
stury db rm      <store> <path|alias>
stury db mv      <store> <old> <new> [--alias <name>]
stury db ls      <store> [--prefix <p>] [-g <glob>]... [--to <fmt>] [-o <file>]
stury db stat    <store> [path|alias] [--to <fmt>] [-o <file>]
stury db compact <store> [--to <fmt>] [-o <file>]
stury db sync    <store> <dir> [-g <glob>]... [--no-ignore] [--delete] [--force] [--keep-raw|--no-keep-raw] [--infer] [--to <fmt>] [-o <file>]
stury db export  <store> <dir> [--changed] [--to <fmt>] [-o <file>]
stury db index   add <store> <name> --file <path|alias> --path <col_or_ptr> [--unique]
stury db index   rm  <store> <name>
stury db index   ls  <store> [--to <fmt>] [-o <file>]
stury db query   <store> [--sql [--null-missing-columns] | --sq | --file <ref> | -g <glob>] [-f] <query|file> [--to <fmt>] [-r] [-o <file>]
stury db search  <store> <query> [--limit N] [-g <glob>]... [--keys-only | --values-only] [--to <fmt>] [-o <file>]
```

**Storage & synchronization invariants:**

- **Raw text sidecars (`.raw.zst`) & `origin_compression`**: Under the default `--keep-raw` auto policy, text inputs up to **16 MiB** (`raw_cap_bytes = 16,777,216`) retain a Zstd-compressed `.raw.zst` sidecar (`has_raw: true`), enabling byte-verbatim `db get` and surgical comment/layout-preserving `db edit`. Binary inputs and text files above 16 MiB omit `.raw.zst` (use `--keep-raw` to force on text or `--no-keep-raw` to disable). Compressed inputs (`.gz`, `.zst`, `.lz4`, `.bz2`, `.xz`, `.zlib`) decompress transparently on ingest and record `origin_compression`; `db export` re-compresses `.gz`, `.zst`, and `.lz4` entries and pre-flight refuses read-only codecs (`.bz2`, `.xz`, `.zlib`) before writing any file.
- **Sync & export tracking (`synced_gen` / `exported_gen`)**: Every entry has a monotonic `gen` incremented on `put`, `sync`, and `edit`. `db sync` skips unchanged files by `(mtime, size)` + content hash, honors `.gitignore`/`.sturyignore` and `stury.toml` `[files].exclude` (`--no-ignore` skips ignore files while keeping `[files].exclude`), and refuses to overwrite or `--delete` locally edited entries (`gen > synced_gen`) unless `--force` is passed. `db export` validates path safety, symlink traversal, and case-folded/prefix collisions before writing; `--changed` exports only entries with `gen > exported_gen`.
- **Indexes & built-in `_trigram`**: Every store maintains a built-in store-wide UTF-8 trigram index (`_trigram`, `kind: "trigram"`) powering `db search` (with bounded direct-scan fallback for short `< 3`-rune tokens or `<= 6`-rune typo queries). User-declared equality hash indexes (`db index add`) accelerate SQL and `sq` equi-joins with O(1) batched lookups and optional `--unique` enforcement. Delta segments auto-merge on writes and fully coalesce on `db compact`.
- **Virtual `_files` table in SQL**: `db query --sql` exposes a lazily materialized `_files` catalog table with columns `path`, `alias`, `format`, `framing`, `rows`, `bytes`, `has_raw`, `tags`, `source_path`, and `mtime`. (An exact stored entry named `_files` shadows the virtual table; case-folded entries such as `_FILES.csv` never hijack `_files`.)

**JSON output shapes:**

- `ls`: `[{"path","alias","format","mode","rows","bytes","bstury_bytes","has_raw","gen","tags"}]`
- `stat <store>`: `{"manifest_gen","files","indexes","rows","bytes","bstury_bytes","raw_files","raw_cap_bytes"}`
- `stat <store> <ref>`: `{"path","alias","file_id","gen","synced_gen","exported_gen","format","mode","rows","bytes","bstury_bytes","has_raw","tags","columns"}`
- `compact`: `{"blobs_removed","indexes_removed","indexes_merged","temps_removed","bytes_reclaimed"}`
- `sync`: `{"added","updated","unchanged","deleted"}`
- `export`: `{"exported","skipped","bytes"}`
- `index ls`: `[{"name","kind","file","file_id","path","unique","base_seg_gen","deltas"}]`
- `search`: `[{"path","alias","record_ref","field_path","matched_kind","score","snippet"}]`

**Flag matrix:**

| Action | Action-specific flags | Output / formatting flags |
| --- | --- | --- |
| `init`, `rm` | — | — |
| `put` | `--from`, `--alias`, `--tag`, `--keep-raw`/`--no-keep-raw`, `--infer`, `--no-header`, `--delimiter`, `--dups` | — |
| `get` | — | `--to`, `-o`, `-c`, `-S`, `-a`, `--indent`, `--tab`, `--max-width`, `-C`/`-M` (layout flags require `--to` and are rejected on binary / `csv`/`tsv`/`plain`) |
| `edit` | `--sq`, `-f`/`--from-file`, `--max-steps` | — |
| `mv` | `--alias` | — |
| `ls` | `--prefix`, `-g`/`--glob` | `--to`, `-o`, layout flags, `--max-width`, `-C`/`-M` |
| `stat`, `compact`, `index ls` | — | `--to`, `-o`, layout flags, `--max-width`, `-C`/`-M` |
| `sync` | `-g`/`--glob`, `--no-ignore`, `--delete`, `--force`, `--keep-raw`/`--no-keep-raw`, `--infer` | `--to`, `-o`, layout flags, `--max-width`, `-C`/`-M` |
| `export` | `--changed` | `--to`, `-o`, layout flags, `--max-width`, `-C`/`-M` |
| `index add` / `rm` | `--file`, `--path`, `--unique` (`add` only) | — |
| `query` | `--sql`, `--null-missing-columns`, `--sq`, `--file` (jq only), `-g`/`--glob` (jq only), `-f`/`--from-file`, `-r`, `--max-steps` | `--to`, `-o`, layout flags, `--max-width`, `-C`/`-M` |
| `search` | `--limit`, `-g`/`--glob`, `--keys-only`, `--values-only` | `--to`, `-o`, layout flags, `--max-width`, `-C`/`-M` |

All actions also accept `--config`, `--no-config`, and resource budgets (`--max-depth`, `--max-memory`, `--max-nodes`, `--expansion-limit`). `-o/--output` writes atomically and refuses paths inside `<store>` or an export target directory. Exit codes follow the standard CLI table: `0` success, `2` usage/invalid path/alias conflict/I/O error, `3` query/edit compile error, `5` parse/runtime/conflict/unique-violation/corrupt/budget error.

**Examples:**

```sh
stury db init app.stdb
stury db sync app.stdb ./configs -g '*.yaml' -g '*.csv' --infer
stury db put app.stdb services/auth.yaml auth.yaml --tag prod
stury db get app.stdb auth --to yaml -S
stury db edit app.stdb auth '.port = 9090'
stury db index add app.stdb idx_user_id --file users --path id --unique
stury db query app.stdb --sql 'SELECT u.name, e.kind FROM events e JOIN users u ON e.user_id = u.id' --to table
stury db query app.stdb --sql 'SELECT path, format, rows FROM _files ORDER BY path' --to table
stury db query app.stdb --sq 'for e in sources.events { join u in sources.users on e.user_id == u.id; yield { u.name, e.kind } }'
stury db query app.stdb -g 'services/*.yaml' '{file: input_filename, port: .port}'
stury db search app.stdb timout --limit 10 --to table
stury db export app.stdb ./out --changed
stury db compact app.stdb
```

### `help`

Prints top-level help (`stury help`), per-subcommand help (`stury help <subcommand>`), query-mode and format help (`stury help <jq|sql|sq|jsonpath|xpath|css|formats|json|csv|yaml|xml|html|toml|dotenv|ini|hcl|properties|lua|cbor|msgpack|bstury|columnar|sheet|table|markdown>` or `stury --<mode> --help`), `schema` subverb help (`stury help schema <infer|sample|odin|diff>`), or `db index` help (`stury help db index`). Top-level and subcommand help wrap to `$COLUMNS` (or terminal width, default 80 columns).

### `completions`

Generates shell completion scripts offline to stdout for `bash`, `zsh`, or `fish`, covering all subcommands, schema subverbs, flags, value domains (`--report`, `--compat`, `--dups`, `--xml-arrays`, `--yaml-schema`, `--out-yaml-schema`, `--schema-draft`, `--compress`, `--decompress`, `--encoding`, `--path-out`), and every format registered in the engine (`--from`/`--to`, including `table` and `markdown`):

```sh
stury completions bash > ~/.local/share/bash-completion/completions/stury
stury completions zsh  > "${fpath[1]}/_stury"
stury completions fish > ~/.config/fish/completions/stury.fish
```

## Builtins beyond jq 1.8.2

`stury`'s jq evaluator supports jq 1.8.2's standard library (modules, `import`/`include`, `-L`, `~/.jq`, Oniguruma regexes, streaming, `halt`/`halt_error`) and adds:

- **Facts and markup attributes**: `.@comment` (aliases `.@comment_head`, `.@head_comment`), `.@comment_inline` (alias `.@inline_comment`), `.@comment_foot` (alias `.@foot_comment`), `.@tag`, `.@anchor`, `.@alias`, `.@style`, `.@template_syntax`, `.@name`, `.@namespace`, `.@content`, `.@pi`, `.@doctype`, `.@directives`, `.@attrs`, dynamic `.@(expr)`, and XML/HTML attribute steps `.&attr` / `.&[expr]`. `.@template_syntax` reads/writes whether a string value holds live template/interpolation syntax (for example HCL `${...}`); it is boolean-valued and applies only to strings. In path arrays these are represented as `{"fact": "..."}` or `{"fact": "attribute", "name": "..."}` as the final step.
- **Built-in document/file variables**: `$DOCINDEX` (0-based document/record index within the current stream), `$FILEINDEX` (0-based input file index), and `$FILENAME` (current input filename, or `"<stdin>"` for stdin).
- **CSS selectors**: `css($selector)` selects matching elements in XML and HTML documents (including `:checked`, `:disabled`, and `:contains("..." [i])`).
- **Provenance**: `where` returns the input value's source location object (`file`, `line`, `column` for text inputs; `file`, `offset` for binary inputs) or `null` for synthesized values.
- **Statistics & profiling**: `avg`, `avg(f)`, `variance`, `variance(f)`, `stddev`, `stddev(f)`, `median`, `median(f)`, `quantile($p)`, `quantile($p; f)`, `frequency`, `frequency(f)`, `summary`, `histogram($bins)`, `corr(fx; fy)`, `cov(fx; fy)`, `linreg(fx; fy)`, `fractions`, `zscore`, `minmax_scale`, `iqr`, `mad`, `mode`.
- **Series & streaming**: `windows($n)`, `windows($n; s)`, `moving_avg($n)`, `moving_avg($n; s)` (width must be a positive integer), `deltas`, `deltas(s)`, `cumsum`, `cumsum(s)`, `cummin`, `cummin(s)`, `cummax`, `cummax(s)`, `pct_change`, `pct_change(s)`, `enumerate`, `enumerate(s)`.
- **Set operations, dedup & batching**: `union($b)`, `intersect($b)`, `except($b)`, `dedup`, `dedup(f)`, `chunk($n)`, `partition(f)`.
- **Table & nested reshaping**: `fill_forward`, `fill_backward`, `melt($id_cols)`, `melt($id_cols; $var; $val)`, `pivot($row; $col; $val)`, `flatten_keys`, `flatten_keys($sep)`, `unflatten_keys`, `unflatten_keys($sep)`, `unsparsify`, `unsparsify($default)`, `unnest($field)`, `rename($map)`, `rename_keys(f)`, `prune`.
- **Multi-format codecs**: `decode($fmt)` and `encode($fmt)` across `json`, `jsonc`, `json5`, `yaml`, `yaml:stream`, `toml`, `xml`, `html`, `ini`, `dotenv`, `properties`, `lua`, `csv`, `tsv`, `ndjson`, `jsonseq` (decode), `cbor`, `msgpack`, and `table`/`markdown` (encode).
- **Hashing, encoding, and IDs**: `md5`, `sha1`, `sha256`, `sha512`, `crc32`, `hmac_sha256($key)`, `hmac_sha512($key)`, `hex_encode`, `hex_decode`, `base64url_encode`, `base64url_decode`, `@base32`, `@base32d`, `uuid_v4`, `uuid_v7`.
- **Numbers, text, time, URL, IP, and pointers**: `round($digits)`, `clamp($lo; $hi)`, `replace($old; $new)`, `infer_type`, `to_snake`, `to_camel`, `to_kebab`, `to_pascal`, `clean_whitespace`, `pad_left($n; $ch)`, `pad_right($n; $ch)`, `date("...")` (constructs a native TOML offset/local date-time, date, or time literal), `date_trunc($unit)`, `date_part($unit)`, `parse_duration`, `format_duration`, `parse_url`, `parse_query_string`, `parse_logfmt`, `numfmt($spec)`, `fromrfc3339`, `torfc3339`, `json_pointer($ptr)`, `ip_valid`, `ip_class` (unmaps `::ffff:a.b.c.d` to IPv4), `ip_canonical`, `ip_in_cidr($cidr)` (treats IPv4-mapped IPv6 as IPv6; does not match IPv4 CIDRs), `graphemes`, `grapheme_length`, `grapheme_slice($start)`, `grapheme_slice($start; $end)`.
- **Diagnostics parity notes**: `error(<non-string>)` prints `"(not a string): <value>"` on stderr, `@base32d`/`base64url_decode` report `"base32"`/`"base64url"`, and non-number `halt_error/1` prints `"<type> (<val>) halt_error/1: number required"`.
- **Join helpers** (always in scope): `index_by(f)`, `group_by_key(f)`, `lookup($idx; $key)`, `hash_join`, `left_join`, `semi_join`, `anti_join`.

## Errors and exit codes

| Code | Meaning |
| --- | --- |
| `0` | Success (valid input, no diff, or truthy last output under `-e`). |
| `1` | Falsy (`false` or `null`) last output under `-e`; schema validation failure in `check`; formatting/edit needed under `--check`; differences or failed `--compat` in `diff`; unsatisfiable `schema sample` or unrepresentable `schema odin`. |
| `2` | Usage error, invalid option or flag combination, missing/unreadable file, failed schema compilation, binary output to a terminal, or I/O write error on stdout/quarantine. |
| `3` | jq, JSONPath, SQL, Stury Query (`sq`), XPath, or CSS compile error. |
| `4` | No output produced under `-e`. |
| `5` | Parse error, runtime filter error, edit refusal, budget exceeded, skipped bad records under `--skip-bad`, or a `--stream --stream-errors` run that emitted error events but no valid stream event. |
| `141` | Terminated by `SIGPIPE` (broken output pipe, e.g. piped to `head`), matching jq. |
| `N` | Explicit exit code passed to `halt_error(N)`. |

## Differences from jq 1.8.2

`stury` tracks jq 1.8.2 closely (see `src/lang/jq/divergences.tsv` for the per-test catalog). The intentional differences are:

- **Strict RFC 8259 JSON**: `stury` rejects what jq repairs or extends: leading zeros (`01`), lone low UTF-16 surrogate escapes (`\uDC00`, which jq 1.8.2 repairs to U+FFFD; both tools reject lone high surrogates `\uD800`), `NaN`/`Infinity` literals in `fromjson`, and invalid UTF-8. Pass `--non-finite` for `NaN`/`Infinity` in JSON/JSONC, `--from jsonc` for comments and trailing commas, or `--from json5` for JSON5 1.0.0 (unquoted keys, single quotes, hex, `NaN`/`Infinity`, comments, trailing commas — leading zeros, lone surrogates, and invalid UTF-8 remain rejected).
- **Exact integers and IEEE 754 doubles (no decNumber)**: Integers are exact (preserving digits past 2^53 in arithmetic, including `+ 0`), whereas non-integer decimals are IEEE 754 `f64` doubles. Decimals outside the `f64` range become infinities rather than arbitrary-precision decimals (`have_decnum` and `have_literal_numbers` are `false`, so filter float literals normalize like `1.0` → `1` and `1e2` → `100`; document input numbers preserve raw text). Computed negative zero (`-0.0`) preserves its sign as `-0` (input `-0.0` keeps its verbatim spelling, while integer `0 * -1` evaluates to `0`).
- **Module origin (`get_jq_origin`)**: returns the `stury` executable's directory (even when invoked via `PATH`, so `$ORIGIN/../lib/jq` resolves reliably) rather than `"."`. `-L` search directories are resolved to canonical paths like jq.
- **Native `bytes` type**: Binary byte strings from CBOR, MessagePack, and YAML `!!binary` have `type == "bytes"`, `length` equal to byte count, native lexicographic ordering distinct from strings, and serialize to JSON as RFC 4648 base64.
- **Format-aware paths and facts**: `{"fact": "..."}` path steps address node facts rather than failing as "cannot index with object", and `builtins` includes stury's extensions above.
- **Evaluator refinements**: `limit(n; expr)` and `skip(n; expr)` check that `n` is numeric eagerly (before consuming from `expr`), and update operators whose right-hand side destructures with `?//` evaluate cleanly instead of failing with a path error.
- **Cross-platform consistency and pure-Odin math**: `strftime` follows glibc C-locale behaviour across all OSes, `gamma` is always log-gamma (`lgamma`), `gmtime` handles years past 2^31 without 32-bit overflow, `strptime` computes weekday/yearday from the date, `sort`/`sort_by`/`group_by`/`unique_by` preserve input order when keys are `nan`, and `erf`/`erfc`/`jn`/`yn` use pure-Odin implementations that are bit-exact across platforms (and may differ in the last ULP from platform `libm`).
- **Regular expressions**: Uses stury's own Oniguruma-compatible engine with Unicode 17.0 properties (vs jq 1.8.2's Unicode 16.0) and linear-time handling of ambiguous loops. JSON Schema `pattern` uses ECMA-262 `u`-mode semantics.
- **Omitted jq flags**: `--argfile` (deprecated in jq; use `--slurpfile`), `--run-tests`, `--debug-dump-disasm`, and `--debug-trace` are not supported.

## See also

- [`sq` (Stury Query) documentation suite](sq/README.md): full guide, jq/SQL cheat-sheet, builtins, and design decisions
- [Native formats and languages](native.md): `.bstury` binary container and `sq` overview
- [Installing stury](install.md): package managers, containers, and CI setup
- [Library guide](guide.md): using stury from Odin
- [C API](capi.md): embedding `libstury` from C, C\+\+, and Python
- [Architecture](architecture.md): layered design and package layout
- [JSON Schema conformance](schema-conformance.md): JSON-Schema-Test-Suite pass matrix (drafts 4 to 2020-12)
- [Benchmarks](benchmarks.md): performance measurements
- Man page: `man ./docs/stury.1`
