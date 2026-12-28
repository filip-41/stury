<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="playground/header.png">
    <source media="(prefers-color-scheme: light)" srcset="playground/header-light.png">
    <img alt="stury" src="playground/header-light.png" height="60">
  </picture>
</h1>

[![CI](https://github.com/filip-41/stury/actions/workflows/ci.yml/badge.svg)](https://github.com/filip-41/stury/actions/workflows/ci.yml)
[![Benchmarks](https://github.com/filip-41/stury/actions/workflows/bench-peer.yml/badge.svg)](https://github.com/filip-41/stury/actions/workflows/bench-peer.yml)
[![Release](https://img.shields.io/github/v/release/filip-41/stury)](https://github.com/filip-41/stury/releases)
[![crates.io](https://img.shields.io/crates/v/stury)](https://crates.io/crates/stury)
[![PyPI](https://img.shields.io/pypi/v/stury)](https://pypi.org/project/stury/)
[![Playground](https://img.shields.io/badge/playground-try%20in%20browser-3a56d4)](https://filip-41.github.io/stury/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**One fast native CLI and library for structured data.**
Query, edit, validate, diff, merge, and convert JSON, YAML, TOML, XML, HTML, CSV, Parquet, Arrow, Excel, and more. Pick [`sq`](docs/sq/README.md), `jq`, SQL, JSONPath, XPath, CSS, or inline [`~peg`](docs/sq/peg.md) grammars, or mix them inside a single query.

Try it in the [browser playground](https://filip-41.github.io/stury/) (the full CLI compiled to WebAssembly, running locally in your tab). Sample inputs below live in [playground/files](playground/files).

![stury demo](docs/demo/intro.gif)

<details>
<summary>Quick tour: validate YAML against a schema, fix it without losing comments, and join it with CSV in SQL</summary>

```console
$ cat services.yaml
# production services
services:
  - name: api
    team: core
    replicas: 3
  - name: web          # behind the CDN
    team: core
    replicas: 2
  - name: worker
    team: data
    replicas: "4"      # scaled by hand
$ cat owners.csv
team,owner
core,ada
data,grace
$ cat service.schema.json
{"properties": {"services": {"items": {"properties": {"replicas": {"type": "integer"}}}}}}
$ stury check --schema service.schema.json services.yaml
services.yaml: /services/2/replicas: [type] type mismatch
$ stury edit '.services[2].replicas = 4' services.yaml > fixed.yaml
$ diff -U 1 services.yaml fixed.yaml
--- services.yaml
+++ fixed.yaml
@@ -10,2 +10,2 @@
     team: data
-    replicas: "4"      # scaled by hand
+    replicas: 4      # scaled by hand
$ stury --jq -c '.services[]' fixed.yaml | stury --from ndjson --sql --with owners=owners.csv --to table "SELECT o.owner, COUNT(*) AS services, SUM(s.replicas) AS replicas FROM input AS s JOIN owners AS o ON o.team = s.team GROUP BY o.owner ORDER BY replicas DESC"
┌───────┬──────────┬──────────┐
│ owner │ services │ replicas │
├───────┼──────────┼──────────┤
│ ada   │        2 │        5 │
│ grace │        1 │        4 │
└───────┴──────────┴──────────┘
(2 rows)
```

</details>

## At a glance

| Area | What stury supports | Read more |
| --- | --- | --- |
| **30 format IDs (23 groups)** | JSON, JSONC, JSON5, NDJSON, RFC 7464 JSON-seq, logfmt/CLF, YAML, TOML, HCL, INI, dotenv, `.properties`, Lua, XML, HTML5, Markdown, CSV/TSV, CBOR, MessagePack, Protobuf/Textproto, SQLite 3, Arrow IPC, Avro OCF, ORC, Parquet, XLSX/ODS, and experimental `.sty` | [Formats](#formats) |
| **7 query languages** | `jq 1.8.2` (default; configurable in `stury.toml`), [`sq`](docs/sq/README.md), SQL (joins, windows, `SUMMARIZE`), JSONPath, XPath 1.0, CSS selectors, and `~peg` grammars, mixable inline via `~lang{...}` | [Query & mix](#query-across-formats-and-mix-languages) |
| **Lossless edits & 3-way merge** | Byte-preserving edits across 13 config/markup formats (including HTML5 and Textproto, plus `.xlsx`/`.ods` spreadsheets) keep comments, indentation, key order, CRLF, and untouched formulas intact; streaming `stury rewrite --html`; formatting-preserving 3-way `stury merge` across 12 text formats (plus semantic merge for HTML/CBOR/MsgPack/NDJSON) with Git driver mode | [Edit & merge](#edit-configs-and-spreadsheets-without-breaking-diffs) |
| **Schemas & CI checks** | JSON Schema (100% required pass rate across all 5 drafts, `4,941/4,941`), XSD 1.0, XML DTD, SQL DDL, breaking-change detection (`impact`/`migrate`), `infer`, `codegen`, `stury.toml`, baselines, and SARIF/JUnit reports | [CI & schemas](#validate-configs-and-catch-breaking-schemas-in-ci) |
| **Logs, streams & automation** | Parallel execution with `--max-memory` spill, `--quarantine` for bad rows, `.gz`/`.zst`/`.lz4`/`.bz2`/`.xz` decompression and `--compress`, `--repl`, `--follow`, `stury serve`, `stury mcp` (13 tools), and experimental `.dbsty/` local storage | [Logs, streams & automation](#handle-dirty-logs-live-streams-and-automation) |
| **Libraries & bindings** | `no_std + alloc` Rust crate (with `#[derive(SturyDecode, SturyEncode, SturyModel)]` and opt-in `serde`), free-threaded Python wheel with Arrow PyCapsule, C99/C++11 ABI (94 symbols), and Wasm SIMD / WASI | [Library, Python, C & Wasm](#library-python-c-abi-and-webassembly) |

## Install

Prebuilt binaries are available for macOS, Linux (glibc and static `musl`), and Windows:

```sh
brew install filip-41/tap/stury     # macOS and Linux (includes man page)
cargo install stury                 # Rust CLI from source
uv pip install stury                # Python library (Arrow PyCapsule, no pyarrow dep)
```

Containers (`docker run --rm -i ghcr.io/filip-41/stury`), Nix (`nix run github:filip-41/stury`), C library archives (`libstury_c` + `stury.h`), GitHub Action ([action.yml](action.yml)), and pre-commit hooks ([.pre-commit-hooks.yaml](.pre-commit-hooks.yaml)) are also available. See [docs/install.md](docs/install.md) for all installation options.

By default, `stury` runs `jq 1.8.2` queries across every format (with strict RFC 8259 JSON parsing and exact 64-bit integers). Pass `--sq` for [`sq`](docs/sq/README.md) or set `defaults.query_lang = "sq"` in `stury.toml`. If you already use `yq`, `jq`, DuckDB, Miller, `xmllint`, `htmlq`, or `taplo`, see [Coming from other tools](docs/guides/coming-from-other-tools.md) for side-by-side command translations.

---

## What you can do with stury

### Query across formats and mix languages

Pick the query language that fits your input: `jq 1.8.2` by default (`--jq`), [`sq`](docs/sq/README.md) (`--sq`) for typed pipelines and updates, `--sql` for tabular joins and aggregations, `--jsonpath` for RFC 9535 paths, `--xpath` for XML, `--css` for HTML, or `--peg` for unstructured text. Any of the 7 languages can embed any of the others inline with `~sq{...}`, `~jq{...}`, `~sql{...}`, `~jsonpath{...}`, `~xpath{...}`, `~css{...}`, or `~peg{...}` (including `(target)` overrides, `:scalar`/`:table`/`:text` modes, and raw `#{...}#` delimiters).

Guides: [Tabular & SQL analytics](docs/guides/tabular-and-analytics.md) · [HTML & XML](docs/guides/html-and-xml.md) · [Getting started with `sq`](docs/sq/getting-started.md)

<details>
<summary>Examples: SQL over CSV, CSS on HTML, <code>sq</code> on YAML, and inline <code>~peg</code></summary>

```console
$ stury --sql --to table "SELECT country, SUM(population) AS pop FROM input GROUP BY country ORDER BY pop DESC" cities.csv
┌─────────┬────────┐
│ country │ pop    │
├─────────┼────────┤
│ NO      │ 995000 │
│ SE      │ 984000 │
└─────────┴────────┘
(2 rows)
$ stury --css 'a.story attr{href}' page.html
/a
/b
$ stury --sq -c 'for s in input.services where s.team == "core" { yield { s.name, replicas: s.replicas } }' services.yaml
{"name":"api","replicas":3}
{"name":"web","replicas":2}
```

Parse unstructured logs into typed records with `--peg`:

```console
$ stury -R --peg 'line <- { ip: [0-9.]+, " ", method: [A-Z]+, " ", status: [0-9]+ :int }' access.log
```

</details>

### Edit configs and spreadsheets without breaking diffs

`stury edit` updates values in 13 text, markup, and config formats (JSON, JSONC, JSON5, YAML, TOML, XML, HTML5, HCL, INI, dotenv, `.properties`, Lua, and Textproto) by rewriting only the changed byte spans. Comments, indentation, key order, quote styles, BOM, and CRLF line endings stay untouched.

The same command edits `.xlsx`, `.xlsm`, and `.ods` spreadsheets using A1 cell paths (such as `.A1 = 42` or `.Sheet2.B2 = "=SUM(A1:A5)"`), keeping untouched formulas and styles intact and clearing stale `calcChain.xml` entries. For large HTML5 streams, `stury rewrite --html` applies CSS-selector rules in constant memory. For branches that touched the same config file, `stury merge` performs a semantic 3-way merge that works standalone or as a Git merge driver (`--git`).

Guides: [Lossless editing](docs/guides/lossless-editing.md) · [3-way merging & Git merge driver](docs/guides/merge.md)

<details>
<summary>Examples: lossless TOML update, RFC 6902 patch, and 3-way <code>stury merge</code></summary>

```console
$ stury edit 'set input.server.port = 9090; insert tls = true after input.server.port' server.toml
[server]
host = "a.example" # primary
port = 9090
tls = true
started = 2026-11-12T09:00:00Z
$ stury diff --emit-patch old.json new.json | stury patch - old.json
$ stury merge --key id --strategy strict base.yaml ours.yaml theirs.yaml
```

Pass `-i` for atomic in-place writes, `--diff` to preview a unified diff, `--verify` to check the result before writing, or `--check` in CI.

</details>

### Validate configs and catch breaking schemas in CI

Validate any readable format against JSON Schema (100% required pass rate across Draft-04, Draft-06, Draft-07, Draft 2019-09, and Draft 2020-12: `4,941/4,941`), W3C XSD 1.0, XML DTD (`--dtd`), SQL `CREATE TABLE` DDL, or custom `sq` rules. You can also infer a starting schema from sample data, detect breaking schema changes with verified counterexamples, generate migration plans, and emit Rust, TypeScript, Python, or SQL types.

For repository-wide checks, define file globs and rules in `stury.toml`, track pre-existing findings with `--baseline`, and emit SARIF, GitHub Actions, GitLab, JUnit, or JSON reports.

Guides: [CI & validation](docs/guides/ci-and-validation.md) · [Schemas & evolution](docs/guides/schemas-and-evolution.md)

<details>
<summary>Examples: <code>sq</code> assertions, schema evolution, <code>stury.toml</code>, and SARIF</summary>

```console
$ stury check --sq '
    assert on input.server.port: input.server.port < 1024 else "privileged port expected"
    warn on input.server.host: not ends_with(input.server.host, ".example") else "placeholder host"
  ' server.toml
$ stury schema impact v1.schema.json v2.schema.json
$ stury schema migrate v1.schema.json v2.schema.json
$ stury schema infer data.ndjson
$ stury schema codegen --target rust user.schema.json
```

```toml
# stury.toml
[check]
baseline = ".stury-baseline.json"
report = "sarif"

[[rules]]
files = ["deploy/*.yaml"]
schema = "schemas/deploy.schema.json"
```

</details>

### Convert formats and pack `.sty` containers

Convert between text, markup, binary, and columnar formats with `stury fmt --to <format>`. When a source format carries comments, tags, or attributes that the target format cannot represent, `--facts-policy preserve|drop|strict|warn` controls what happens.

For local caching and repeated scans, `stury` also includes an experimental single-file columnar format, [`.sty`](docs/native.md) (`STYF v1.0`), with column compression, automatic Parquet VARIANT shredding, stripe pruning, and optional CST/trivia storage. You can export `.sty` back to Parquet or Arrow in one command.

<details>
<summary>Examples: TOML to YAML, CSV to Parquet, and <code>.sty</code> + <code>inspect</code></summary>

```console
$ stury fmt --to yaml server.toml
$ stury fmt --from csv --to parquet cities.csv > cities.parquet
$ stury fmt --to sty access.ndjson > access.sty
$ stury inspect access.sty
```

</details>

### Handle dirty logs, live streams, and automation

Keep batch jobs running past broken rows with `--skip-bad`, `--quarantine`, `--max-bad-rows`, and `--max-bad-ratio`. `stury` decompresses `.gz`, `.zst`, `.lz4`, `.bz2`, and `.xz` files automatically, writes compressed output with `--compress`, transcodes non-UTF-8 inputs via `--encoding`, and scales across cores within `--max-memory`.

For interactive or long-running workflows, `stury` ships with `--repl` for exploring files, `--follow` for tailing rotating logs, `stury serve` for a warm RPC daemon, `stury mcp` (13 tools with workspace-jailed file paths) for AI assistants, and `stury db` for experimental `.dbsty/` local analytical and full-text search databases.

Guides: [Logs & streams](docs/guides/logs-and-streams.md) · [MCP server](docs/guides/mcp.md) · [REPL & `serve` daemon](docs/guides/repl-and-daemon.md) · [Local `.dbsty/` database](docs/guides/local-database.md)

<details>
<summary>Examples: quarantine, <code>--explain-analyze</code>, <code>--repl</code>, <code>--follow</code>, <code>serve</code>, <code>mcp</code>, and <code>stury db</code></summary>

```console
$ stury --skip-bad --quarantine bad.ndjson --max-bad-ratio 0.05 --jq '.id' events.ndjson
$ stury --explain-analyze --sql "SELECT region, SUM(amount) FROM input GROUP BY region" sales.parquet
$ stury --repl data.json                       # interactive REPL (:lang, :to, :load, :schema)
$ stury --follow --jq 'select(.level == "ERR")' app.ndjson
$ stury serve --socket /tmp/stury.sock         # warm RPC daemon (or --stdio)
$ stury mcp                                    # MCP stdio server (13 tools + workspace-jailed paths)
$ stury db init store.dbsty && stury db import store.dbsty events events.parquet
$ stury db index create store.dbsty events idx_msg --search --cols message
$ stury --sql "SELECT id FROM events WHERE search(message, 'timeout')" store.dbsty
```

</details>

---

## Formats

All 30 format IDs (23 format groups) support validation, parsing, writing, inspection, and cross-format conversion. Two extra `--to` targets render human-readable output: `table` and `raw`.

<details>
<summary>Full format matrix (23 format groups / 30 format IDs)</summary>

| Format family | `--from` / `--to` IDs | Lossless edit | Notes |
| --- | --- | --- | --- |
| JSON | `json`, `jsonc`, `json5`, `ndjson`, `json-seq` | JSON, JSONC, JSON5 | Parallel JSON/NDJSON scans, RFC 8785 JCS (`json:jcs`) |
| Logfmt / CLF | `logfmt` (`clf`, `combined-log`) | Rewrite | Streaming zero-DOM `DemandSink`, Apache/Nginx CLF/Combined access logs |
| Native `.sty` *(Experimental)* | `sty` | Optional CST slab | Columnar container with stripe pruning and VARIANT auto-shredding |
| DSV | `csv`, `tsv` | Rewrite | Multi-offset delimiter sniffing and parallel scan |
| Parquet | `parquet` | Rewrite | Nested `Struct`/`List`/`Map`, `DataPageV2`, Page Index, Bloom filters, parallel RowGroups |
| ORC | `orc` | Rewrite | Apache ORC v0.12 with stripe zone maps, RLEv1/RLEv2, `DICTIONARY_V2` |
| Avro OCF | `avro` | Rewrite | Apache Avro 1.11.1 OCF (`null`, `deflate`, `snappy`, `zstandard` codecs) |
| Arrow IPC | `arrow`, `arrow:stream` | Rewrite | Full Arrow IPC types, zero-copy `StringView` and `arrow.parquet.variant` |
| SQLite 3 | `sqlite` (`sqlite3`, `db`) | Read-only | Pure-Rust `ReadAt` B-tree reader (`--sheet NAME` selects table) |
| YAML | `yaml` (1.2) | Lossless | 100% YAML 1.2 parse/reject (`402/402`; `253/256` golden JSON), anchors/aliases, expansion budgets, multi-doc |
| TOML | `toml` (1.1), `toml:1.0` | Lossless | Native date, time, and timestamp types |
| HCL | `hcl` | Lossless | HCL2 blocks, attributes, heredocs, templates |
| XML | `xml` (1.0) | Lossless | Iterative stack-safe parser, namespaces, `--dtd`, sandboxed `--xinclude` |
| HTML | `html` (HTML5) | Lossless + streaming | CSS/XPath queries, `stury edit`, and streaming `stury rewrite --html` |
| Markdown | `markdown` (`md`) | Rewrite | CommonMark / GFM markup tree, raw frontmatter, style facts, GFM table output |
| Spreadsheets | `xlsx`, `ods` | Cell writeback | CLI `stury edit`/`patch` and Rust `patch_workbook`, formula evaluation |
| CBOR | `cbor` | Rewrite | Deterministic writer, semantic tags, multi-doc |
| MessagePack | `msgpack` | Rewrite | Ext and timestamp types, multi-doc |
| Protobuf / Textproto | `protobuf` (`pb`), `textproto` | Lossless (textproto) | `.proto` proto2/proto3 schema, schemaless wire fallback, lossless TextFormat CST |
| INI / Dotenv / Properties / Lua | `ini`, `dotenv`, `properties`, `lua` | Lossless | `--expand-env` for dotenv |

</details>

---

## Performance

`stury` skips work a command does not need: validation allocates no DOM, selective queries prune Parquet RowGroups, `.sty` stripes, and unused JSON keys before decoding, columnar pipelines process 2,048-row batches across cores, and `stury edit` copies untouched byte ranges directly.

Highlights from the tracked 85-case [`bench/`](bench/README.md) suite (`Apple M5 Max`, `aarch64`; 22 peer-compared + 1 stury-only CLI cases and 36 peer-compared + 26 stury-only library cases; output parity verified across every multi-tool case; **0 external peer losses across all peer-compared CLI and library cases**):

### CLI highlights (`stury-bench cli`, fresh process per run)

| Workload | `stury` | Peer tools | Speedup |
| --- | ---: | --- | ---: |
| JSON filter & count (`logs.json`) | **3.20 ms** | `jaq` 14.13 ms · `jq` 18.62 ms · `yq` 48.24 ms | **4.42×–15.08×** |
| NDJSON filter & sum (20k rows) | **3.12 ms** (`--sql`) · **17.14 ms** (`--jq`) | `jaq -n` 21.31 ms · `jq -n` 30.23 ms · `duckdb` 39.60 ms · `mlr` 81.22 ms | **6.82×–26.00×** (`--jq`: **1.24×–1.76×**) |
| CSV `GROUP BY` sum (50k / 500k rows) | **4.17 / 7.19 ms** (`5.22 GB/s`) | `duckdb` 43.53 / 52.83 ms · `mlr` 33.18 / 227.37 ms | **7.34×–31.61×** |
| Parquet `GROUP BY` sum (50k / 500k rows) | **2.51 / 3.51 ms** (`5.23 GB/s`) | `duckdb` 21.27 / 22.92 ms | **6.53×–8.47×** |
| Parquet Hash Join + `GROUP BY` (50k / 500k rows) | **2.91 / 4.23 ms** (`4.35 GB/s`) | `duckdb` 23.08 / 23.83 ms | **5.64×–7.92×** |
| Nested Parquet query (`parquet_nested_query`) | **2.69 ms** | `duckdb` 21.04 ms | **7.83×** |
| YAML query (`yq`) / TOML validate (`taplo`) | **2.38 / 2.10 ms** | `yq` 15.11 ms · `taplo` 19.62 ms | **6.35× / 9.33×** |
| XML XPath / HTML CSS | **2.56 / 3.68 ms** | `xmllint` 5.50 ms · `xmlstarlet` 6.19 ms · `htmlq` 14.48 ms | **2.15×–3.93×** |
| Regex 5xx log filter (35k lines) | **2.15 ms** (`1.54 GB/s`, `4.1 MiB` RSS) | `rg` (`ripgrep 15.2.0`) 3.13 ms (`5.5 MiB` RSS) | **1.45×** |
| Lossless edit (YAML / JSON) | **2.25 / 1.61 ms** | `yq` 11.37 ms · `jq` 3.82 ms | **5.06× / 2.37×** |
| Embedded DB SQL sum (5k rows) | **2.01 ms** | `sqlite3` 3.44 ms | **1.71×** |

### Library highlights (`stury-bench lib`, in-process with hardware instruction counters)

| Workload | `stury` | Peer crates / C libraries | Speedup |
| --- | ---: | --- | ---: |
| JSON validate (`logs`, `twitter`, `citm`, `canada`) | **3.87–10.52 GB/s** | `yyjson 0.13.0` 2.09–4.88 GB/s · `simd-json 0.19` 1.23–3.56 GB/s · `serde_json` 1.05–2.42 GB/s · `sonic-rs` 0.93–2.64 GB/s | **1.49×–8.57×** |
| JSON DOM build (`logs`, `twitter`, `citm`, `canada`) | **3.48–8.30 GB/s** | `yyjson 0.13.0` 2.07–4.94 GB/s · `simd-json 0.19` 1.23–3.57 GB/s · `sonic-rs` 1.89–3.51 GB/s · `serde_json` 0.31–0.96 GB/s | **1.39×–11.61×** |
| Typed decode (`SturyDecode` JSON / `SturyModel` YAML) | **1.35 ms / 673.1 µs** | `sonic-rs` 1.76 ms · `serde_json` 2.50 ms · `serde_yaml_ng` 2.84 ms | **1.30×–4.21×** |
| NDJSON 20k validate / CSV & TSV 50k scan (pool) | **114.4 µs (`23.77 GB/s`) / 661.8 & 639.3 µs** | `serde_json` 3.33 ms · `csv` crate 3.16 / 3.19 ms | **4.78×–29.11×** |
| Arrow IPC / Parquet 50k read | **165.0 µs (`24.77 GB/s`) / 1.24 ms** | `arrow-ipc 60` 310.1 µs · `parquet-rs 60` 2.49 ms | **1.88× / 2.01×** |
| Nested Parquet 10k read / write | **245.9 µs / 348.2 µs** | `parquet-rs 60` 579.7 µs / 1.16 ms | **2.36× / 3.33×** |
| `.sty` write / selective prune (50k rows) | **3.29 ms (`927.6 KiB`) / 46.9 µs** | `stury-parquet` 2.27 ms (`1,757.6 KiB`) · `parquet-rs 60` prune 468.7 µs | **1.9× smaller / 10.00× prune** |
| YAML / TOML / XML / CBOR / MsgPack *(lazy tape; see caveats)* | **148.5–512.8 µs** | `saphyr` 14.15× · `serde_yaml_ng` 18.05× · `toml` 18.15× · `quick-xml` 2.39× · `roxmltree` 3.01× · `ciborium` 9.40× · `rmp-serde` 7.65× | **2.39×–18.15×** |
| Streaming HTML5 rewrite (`html_rewrite_stream_500`) | **370.7 µs** (`228.2 MB/s`) | `lol_html` 454.4 µs | **1.23×** |
| Excel XLSX / ODS 4,000-row read | **1.62 / 4.65 ms** | `calamine 0.41` 6.15 / 6.98 ms | **3.80× / 1.50×** |
| `~peg` extract / JSON Schema (Tier 1, 2, Draft-06) | **3.00 ms / 865–1,170 µs** | `regex` 8.44 ms · `jsonschema` 1.74–2.14 ms · `boon` 2.76–3.03 ms | **1.62×–3.19×** |
| `.dbsty/` *(Experimental)* insert / 1k PK lookup / SQL / BM25F | **2.26 ms / 28.2 µs / 55.8 µs / 29.7 µs** | `sqlite3-wal` 3.47 ms / 113.4 µs / 90.6 µs · `sqlite3-fts5` 78.3 µs | **1.54×–4.03×** |

### Where other tools are faster

- **Heavy multi-table OLAP and out-of-core analytics (`duckdb`):** `stury` leads DuckDB by 5.64×–7.34× at 500k rows and 1.56×–5.69× across tested 2M–10M single-join/aggregation workloads (including 10M dictionary-encoded string joins at `10.8 ms` vs `32.3 ms`, 3.01×, and 500k×10M plain string joins at `45.5 ms` vs `71.1 ms`, 1.56×) with lower RSS. DuckDB remains purpose-built for complex multi-way join plans over tens of millions of rows, multi-GB out-of-core pipelines, and rich SQL catalog/extension ecosystems.
- **Eager mutable DOMs (`yyjson`, `simd-json`, `saphyr`, `toml`, `ciborium`, `rmp-serde`):** `stury`'s `TreeTape` stores validated byte spans and decodes floats and escaped strings on demand. That accounts for part of its speed edge on `dom_build_*`, `validate_*`, YAML, TOML, CBOR, and MessagePack parse lanes. Eager typed decoding still wins apples-to-apples (`#[derive(SturyModel)]` 4.21× vs `serde_yaml_ng`; `#[derive(SturyDecode)]` 1.30× vs `sonic-rs`), while callers who need every number parsed and every string unescaped into a mutable DOM up front (or already own a mutable buffer for `simd-json`) can avoid per-read decode overhead with `yyjson` or `simd-json`.
- **Generic `serde::Deserialize` (`sonic-rs` vs `stury-serde-bridge`):** `#[derive(SturyDecode)]` beats `sonic-rs` (`1.35 ms` vs `1.76 ms`, 1.30×), while going through the opt-in `serde` bridge (`1.81 ms`) trails `sonic-rs` by ~2.8%. Prefer `#[derive(SturyDecode)]` when typed decode throughput is hot.
- **Windows full-schema `parquet_read_50k` (`parquet-rs 60`) and CI log regex (`rg`):** On Windows CI, `parquet-rs 60` edges ahead on `parquet_read_50k` (`2.86 ms` vs `2.94 ms`, 0.97×; `stury` leads 1.22×–2.03× on Linux, macOS, and M5 Max). On `log_5xx_regex_count`, `stury` leads `rg` on M5 Max (1.45×), Linux x86-64 CI (1.11×, lower RSS), and Windows CI (5.04×), while `rg` edges ahead on Linux ARM64 CI (0.94×, `6.0 MiB` vs `8.7 MiB` RSS) and virtualized macOS CI (0.75×), and `rg` is built specifically for recursive directory plain-text search.
- **Concurrent multi-writer OLTP (`sqlite`, PostgreSQL):** `.dbsty/` is a single-writer local filestore for analytics, batch ingest, point lookups (`4.03×` vs single-tx `sqlite3-wal`), and embedded search. Use SQLite or PostgreSQL for concurrent multi-writer OLTP workloads.

See [docs/benchmarks.md](docs/benchmarks.md) for all 85 cases, M5 Max instruction counts, 2M–10M DuckDB scaling numbers, and 4-platform CI scorecards (`linux-x86_64`, `linux-aarch64`, `macos-aarch64`, `windows-x86_64`). Multi-platform peer runs live in [bench-peer.yml](.github/workflows/bench-peer.yml).

### Safety and verification

- **Isolated `unsafe`:** 287 direct `#![forbid(unsafe_code)]` attributes cover 375 of 494 files in `src/` via module inheritance, including all of `ops/`, `lang/`, `ir/`, `api.rs`, `serde_bridge.rs`, and 20 of 23 format modules (only `csv` and `json` contain `unsafe` blocks; 43 of 494 `src/` files total). The remaining `unsafe` code (SIMD kernels, hot JSON/CSV pointer loops, columnar/sort/compression internals, host concurrency, and FFI) denies `unsafe_op_in_unsafe_fn` and `clippy::undocumented_unsafe_blocks`, and is checked with AddressSanitizer, ThreadSanitizer, `PROT_NONE` guard-page tests, and Miri (Stacked Borrows and Tree Borrows, with `-Zmiri-strict-provenance` on Tree Borrows).
- **Portability:** Tested on Linux, macOS, Windows, MSRV `1.89.0`, and 14 WebAssembly/WASI build configurations across 2 targets (`wasm32-unknown-unknown`, `wasm32-wasip1` via `wasmtime`).
- **Fuzzing and simulation:** 24 libFuzzer targets cover parsers, writers, CST editing, compression, schemas, and storage, alongside seeded VOPR crash-recovery simulation for `.dbsty/`.
- **Conformance:** Checked against `jq 1.8.2`, DuckDB, JSONTestSuite, yaml-test-suite, toml-test, JSON-Schema-Test-Suite, and html5lib/WPT.

---

## Library, Python, C ABI, and WebAssembly

All public Rust handles (`QueryEngine`, `EditSession`, `CstTree`, `SchemaDoc`, `DbEngine`, `ReadTx`, `WriteTx`, `OptimisticTx`, `Error`) are `'static + Send + Sync` with no global mutable state. Modular Cargo feature flags (`fmt-json`, `fmt-sty`, `dbsty`, `schema-validate`, `schema`, `derive`, `serde`, and more) support `no_std + alloc` and freestanding `wasm32-unknown-unknown`.

<details>
<summary><b>Rust (<code>stury</code> + zero-<code>syn</code> <code>#[derive(SturyDecode, SturyEncode, SturyModel)]</code>)</b></summary>

Enable `features = ["derive"]` in `Cargo.toml` for single-pass JSON decoding (`SturyDecode`/`SturyEncode`) and cross-format `SturyModel` / `TapeDecode` / `TapeEncode`. Streaming `validate_stream`/`convert_stream`/`format_stream`, `HtmlRewriter`, `HtmlEditor`, `PartialJsonParser`, `jcs`, and `parse_dtd` are included in the library API:

```rust
use stury::{from_json_slice, to_json_vec, validate, FormatId, SturyDecode, SturyEncode};

#[derive(SturyDecode, SturyEncode)]
struct Service {
    name: String,
    replicas: i64,
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let raw = br#"{"name":"api","replicas":3}"#;
    validate(raw, FormatId::Json)?;                     // streaming, no DOM
    let mut svc: Service = from_json_slice(raw)?;       // single-pass typed decode
    svc.replicas += 1;
    println!("{}", String::from_utf8(to_json_vec(&svc))?);
    Ok(())
}
```

See [docs/guide.md](docs/guide.md) for cross-format conversion, editing, `QueryEngine`, `SchemaDoc`, `.dbsty/`, and the opt-in `serde` bridge.

</details>

<details>
<summary><b>Python (free-threaded PyO3 + Arrow PyCapsule, no <code>pyarrow</code> dependency)</b></summary>

```python
import stury
import polars as pl
import duckdb

# Zero-copy Arrow PyCapsule stream directly into Polars, DuckDB, PyArrow, or Pandas:
csv = b"a,b\n1,10\n2,20\n"
sql = "SELECT a, b * 2 AS b2 FROM input"
df = pl.from_arrow(stury.query_arrow(csv, sql, lang="sql", format="csv"))
rel = duckdb.from_arrow(stury.query_arrow(csv, sql, lang="sql", format="csv"))

# Lossless config editing (comments and formatting stay intact):
with stury.open_edit(b"[server]\nport = 8080 # default\n", format="toml") as ed:
    ed.set("/server/port", 9090)
    updated = ed.commit()
```

See [docs/guides/python-and-arrow.md](docs/guides/python-and-arrow.md) for full Python examples.

</details>

<details>
<summary><b>C99 / C++11 (<code>bindings/c/include/stury.h</code>) and WebAssembly</b></summary>

`bindings/c/` exposes a versioned C99/C11/C++11 ABI (`STURY_ABI_VERSION == 1`, 94 symbols) with panic-catching FFI guards, an opaque cursor (`StuCursorV1`), reusable compiled queries (`stury_query_compile`), lossless editing and range formatting, streaming HTML5 rewriting, partial JSON parsing, compression, schemas, `.dbsty/`, and zero-copy Apache Arrow C Data (`ArrowSchema`/`ArrowArray`) and C Stream (`ArrowArrayStream`) interfaces. See [docs/capi.md](docs/capi.md).

```sh
cargo build -p stury-c --release
cc -std=c99 -Ibindings/c/include main.c target/release/libstury_c.a -lpthread -ldl -lm -o demo
```

Core and format feature slices build for freestanding `wasm32-unknown-unknown` with `+simd128` (`make wasm`), and `playground/` ships the full CLI compiled to `wasm32-wasip1` in the browser.

</details>

---

## Differences from jq 1.8.2

With `--jq`, `stury` follows jq 1.8.2 answers, messages, and exit codes (`0`–`5`):

<details>
<summary>Summary of intentional differences</summary>

- **Strict RFC 8259 JSON by default:** Leading zeros (`01`), `NaN`/`Infinity`, lone UTF-16 surrogates, and invalid UTF-8 fail on `.json` files, `--from json`, and `fromjson`. Untyped stdin without `--from` runs format sniffing (auto-detecting JSON5 syntax as `json5`); pass `--from json` on stdin for strict RFC 8259 JSON, `--from jsonc` for comments/trailing commas, or `--from json5` for JSON5 1.0.0.
- **Exact 64-bit integers and native `Decimal128`:** Integers above `2^53` stay exact; SQL, Parquet, and Arrow decimals keep fixed-point precision.
- **Native byte strings:** Binary values from CBOR, MessagePack, and Arrow print as base64 in JSON (or hex with `--binary-format hex`).
- **Hardened iterative VM:** Linear-time regex (no ReDoS backtracking), explicit `--max-depth`, `--max-steps`, and `--max-memory` caps, and no recursive stack overflows.

</details>

---

## Documentation

### Task-oriented guides ([`docs/guides/`](docs/guides/README.md))

| Guide | Covers |
| --- | --- |
| [Coming from other tools](docs/guides/coming-from-other-tools.md) | Translating everyday commands from `yq`, `jq`, DuckDB, Miller, `qsv`, `xmllint`, `htmlq`, and `taplo` |
| [Using stury as an MCP server](docs/guides/mcp.md) | Claude Code, Claude Desktop, and Cursor setup, all 13 tools, `dry_run`/`in_place`, and workspace path jailing |
| [3-way structural merge & Git driver](docs/guides/merge.md) | How `stury merge` works, keyed array merges (`--key`), conflict strategies, and `.gitconfig`/`.gitattributes` setup |
| [Lossless editing](docs/guides/lossless-editing.md) | Editing 13 text/config/markup formats (including Textproto) plus `.xlsx`/`.ods` spreadsheets while keeping comments and formatting intact |
| [CI & validation](docs/guides/ci-and-validation.md) | `stury.toml`, baselines, SARIF/GitHub/GitLab/JUnit reports, GitHub Actions, and `pre-commit` |
| [Schemas & evolution](docs/guides/schemas-and-evolution.md) | Schema validation, `infer`, breaking-change `impact` witnesses, `migrate`, and `codegen` |
| [Logs & streams](docs/guides/logs-and-streams.md) | NDJSON, compression, `~peg` log parsing, `--quarantine` circuit breakers, and `--follow` tailing |
| [Tabular & SQL analytics](docs/guides/tabular-and-analytics.md) | Stateless `--sql`, cross-format joins, `inspect`, keyed diffs, and Excel/ODS options |
| [HTML & XML](docs/guides/html-and-xml.md) | CSS selectors, XPath with namespaces, streaming `stury rewrite --html`, DTD/XSD, and `--xinclude` |
| [Local `.dbsty/` database](docs/guides/local-database.md) | Importing tables, SQL queries, secondary and BM25F search indexes, compaction, and trade-offs |
| [REPL & `serve` daemon](docs/guides/repl-and-daemon.md) | Interactive `stury repl` sessions and warm NDJSON / JSON-RPC 2.0 `stury serve` daemons |
| [Python & Arrow](docs/guides/python-and-arrow.md) | Zero-copy Arrow PyCapsule interop with Polars, DuckDB, PyArrow, and Pandas, plus Python editing and `.dbsty/` |

### Reference docs

| Page | Covers |
| --- | --- |
| [docs/install.md](docs/install.md) | Package managers, containers, Nix, GitHub Action, pre-commit, shell completions |
| [docs/cli.md](docs/cli.md) | All 18 subcommands, flags, formats, `stury.toml`, CI reporters, `repl`, `follow`, `serve`, `mcp` |
| [docs/stury.1](docs/stury.1) | Unix manual page (`man ./docs/stury.1`) |
| [docs/sq/README.md](docs/sq/README.md) | `sq` language guide, expressions, joins/windows, `shape`/`check`, `update`, and builtins |
| [docs/native.md](docs/native.md) | Native `.sty` (`STYF v1.0`) container and `.dbsty/` storage specification |
| [docs/schema-conformance.md](docs/schema-conformance.md) | Schema engine internals, 5-draft JSON Schema conformance matrix, XSD 1.0, subsumption, and codegen |
| [docs/guide.md](docs/guide.md) | Rust library APIs, `#[derive(SturyDecode, SturyEncode, SturyModel)]`, streaming APIs, and `no_std` |
| [docs/capi.md](docs/capi.md) | `stury-c` C99/C++11 ABI (`STURY_ABI_VERSION == 1`, 94 functions) and Arrow C Data/Stream |
| [docs/architecture.md](docs/architecture.md) | Layered architecture, SIMD tiers, columnar engine, and module DAG |
| [docs/benchmarks.md](docs/benchmarks.md) | Full 85-case CLI and library peer scorecards and reproduction steps |
| [STABILITY.md](STABILITY.md) | Stability policy for CLI, Rust facade, C ABI, and `.sty`/`.dbsty/` wire formats |
| [CHANGELOG.md](CHANGELOG.md) | Release notes and `0.5.x -> 0.6.0` rewrite summary |

## Development

Building from source requires Rust `1.89.0+` (edition 2024). See [CONTRIBUTING.md](CONTRIBUTING.md) for contributor guidelines.

```sh
make check           # fmt + workspace tests + clippy -D warnings
make gate            # full gate: fmt, all tests, 16 clippy slices, rustdoc, fuzz clippy, 14 Wasm configs, MSRV 1.89, release-check
cargo build --profile release-cli --bin stury   # optimized standalone CLI binary
```

<details>
<summary>More development targets</summary>

```sh
make wasm            # 14 wasm32-unknown-unknown / +simd128 / wasm32-wasip1 configs + wasmtime tests
make msrv            # 7 Rust 1.89.0 MSRV compilation slices
make miri            # Miri Stacked Borrows + Tree Borrows (-Zmiri-strict-provenance) checks
make asan            # AddressSanitizer suite
make fuzz-smoke      # 24 libFuzzer targets smoke sweep
cargo run --release --manifest-path bench/Cargo.toml -- lib --quick   # peer library benchmarks
```

</details>

## License

MIT. See [LICENSE](LICENSE), [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), and [SECURITY.md](SECURITY.md).
