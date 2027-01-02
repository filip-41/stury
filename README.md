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

**The guardrail layer for structured data — one fast offline binary and library.**
Check, edit, merge, query, and convert JSON, YAML, TOML, XML, HTML, CSV, Parquet, Arrow, Excel, and more without breaking comments, configs, or CI. Pick [`sq`](docs/sq/README.md), `jq`, SQL, JSONPath, XPath, CSS, or inline [`~peg`](docs/sq/peg.md) grammars, or mix them inside a single query.

Try it in the [browser playground](https://filip-41.github.io/stury/) (query, edit, validate, diff, merge, and convert compiled to `wasm32-wasip1`, running locally in your tab; interactive/daemon commands like `repl`, `serve`, `mcp`, `lsp`, and `--follow` are native-only). Sample inputs below live in [playground/files](playground/files).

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
$ stury validate --schema service.schema.json services.yaml
services.yaml: /services/2/replicas: [type] type mismatch
$ stury edit '.services[2].replicas = 4' services.yaml > fixed.yaml
$ diff -U 1 services.yaml fixed.yaml
--- services.yaml
+++ fixed.yaml
@@ -10,2 +10,2 @@
     team: data
-    replicas: "4"      # scaled by hand
+    replicas: 4      # scaled by hand
$ stury --jq -c '.services[]' fixed.yaml | stury --from ndjson --sql --with owners=owners.csv --to table "SELECT o.owner, COUNT(*) AS services, SUM(s.replicas) AS replicas FROM _ AS s JOIN owners AS o ON o.team = s.team GROUP BY o.owner ORDER BY replicas DESC"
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
| **Multi-format engine** | JSON, JSONC, JSON5, NDJSON, RFC 7464 JSON-seq, logfmt/CLF, YAML, TOML, HCL, INI, dotenv, `.properties`, Lua, XML, HTML5, Markdown, CSV/TSV, CBOR, MessagePack, Protobuf/Textproto, SQLite 3, Arrow IPC, Avro OCF, ORC, Parquet, XLSX/ODS, and experimental `.sty` | [Formats](#formats) |
| **Composable query languages** | `jq 1.8.2` (default; configurable in `stury.toml`), [`sq`](docs/sq/README.md), SQL (joins, windows, `SUMMARIZE`), JSONPath, XPath 1.0, CSS selectors, and `~peg` grammars, mixable inline via `~lang{...}` | [Query & mix](#query-across-formats-and-mix-languages) |
| **Lossless edits & 3-way merge** | Byte-preserving edits across text, config, and markup formats (including HTML5 and Textproto, plus `.xlsx`/`.ods` spreadsheets) with `--atomic` and `--verify-*` checks; streaming `stury rewrite --html`; formatting-preserving 3-way `stury merge` with `--install-git` driver setup | [Edit & merge](#edit-configs-and-spreadsheets-without-breaking-diffs) |
| **Schemas & CI checks** | JSON Schema (Draft-04 through 2020-12), XSD 1.0, XML DTD, SQL DDL, breaking-change detection (`impact`/`migrate`), `infer`, `codegen`, `stury.toml`, baselines, and SARIF/JUnit reports | [CI & schemas](#validate-configs-and-catch-breaking-schemas-in-ci) |
| **Logs, streams, privacy & automation** | Parallel execution with `--max-memory` spill, `--quarantine`, `.gz`/`.zst`/`.lz4`/`.bz2`/`.xz` decompression and `--compress`, `--follow` with `--every`/`--window`, `outline`, `anonymize`, `synth`, `repl`, `serve`, `mcp`, `lsp`, and experimental `.dbsty/` | [Logs, streams & automation](#handle-dirty-logs-live-streams-and-automation) |
| **Libraries & bindings** | `no_std + alloc` Rust crate (`#[derive(SturyDecode, SturyEncode, SturyModel)]`, opt-in `serde`), free-threaded Python wheel with Arrow PyCapsule, versioned C99/C++11 ABI, and [`@stury/wasm`](bindings/wasm/README.md) | [Library, Python, C & Wasm](#library-python-c-abi-and-webassembly) |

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

Pick the query language that fits your input: `jq 1.8.2` by default (`--jq`), [`sq`](docs/sq/README.md) (`--sq`) for typed pipelines and updates, `--sql` for tabular joins and aggregations, `--jsonpath` for RFC 9535 paths, `--xpath` for XML, `--css` for HTML, or `--peg` for unstructured text. Any language can embed any other inline with `~sq{...}`, `~jq{...}`, `~sql{...}`, `~jsonpath{...}`, `~xpath{...}`, `~css{...}`, or `~peg{...}` (including `(target)` overrides, `:scalar`/`:table`/`:text` modes, and raw `#{...}#` delimiters).

Guides: [Tabular & SQL analytics](docs/guides/tabular-and-analytics.md) · [HTML & XML](docs/guides/html-and-xml.md) · [Getting started with `sq`](docs/sq/getting-started.md)

<details>
<summary>Examples: SQL over CSV, CSS on HTML, <code>sq</code> on YAML, and inline <code>~peg</code></summary>

```console
$ stury --sql --to table "SELECT country, SUM(population) AS pop FROM _ GROUP BY country ORDER BY pop DESC" cities.csv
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

`stury edit` updates values in JSON, JSONC, JSON5, YAML, TOML, XML, HTML5, HCL, INI, dotenv, `.properties`, Lua, and Textproto by rewriting only the changed byte spans. Comments, indentation, key order, quote styles, BOM, and CRLF line endings stay untouched.

The same command edits `.xlsx`, `.xlsm`, and `.ods` spreadsheets using A1 cell paths (such as `.A1 = 42` or `.Sheet2.B2 = "=SUM(A1:A5)"`), keeping untouched formulas and styles intact and clearing stale `calcChain.xml` entries. Pass `--atomic` with `--verify-schema` or `--verify-query` to stage and verify multi-file edits before committing. For large HTML5 streams, `stury rewrite --html` applies CSS-selector rules in constant memory. For branches that touched the same config file, `stury merge` performs a semantic 3-way merge standalone or via `stury merge --install-git`.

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
$ stury diff --emit-patch old.json new.json | stury edit - old.json
$ stury merge --key id --strategy fail base.yaml ours.yaml theirs.yaml
```

Pass `-i` for atomic in-place writes, `--diff` to preview a unified diff, `--atomic --verify-schema schema.json` or `--verify-query` to verify staged edits before renaming, or `--check` in CI.

</details>

### Validate configs and catch breaking schemas in CI

Validate any readable format against JSON Schema (Draft-04, Draft-06, Draft-07, Draft 2019-09, and Draft 2020-12), W3C XSD 1.0, XML DTD (`--dtd`), SQL `CREATE TABLE` DDL, or custom `sq` rules. You can also infer a starting schema from sample data, detect breaking schema changes with verified counterexamples, generate migration plans, and emit Rust, TypeScript, Python, or SQL types.

For repository-wide checks, define file globs and rules in `stury.toml`, track pre-existing findings with `--baseline`, and emit SARIF, GitHub Actions, GitLab, JUnit, or JSON reports.

Guides: [CI & validation](docs/guides/ci-and-validation.md) · [Schemas & evolution](docs/guides/schemas-and-evolution.md)

<details>
<summary>Examples: <code>sq</code> assertions, schema evolution, <code>stury.toml</code>, and SARIF</summary>

```console
$ stury validate --sq '
    assert on input.server.port: input.server.port < 1024 else "privileged port expected"
    warn on input.server.host: not ends_with(input.server.host, ".example") else "placeholder host"
  ' server.toml
$ stury schema impact v1.schema.json v2.schema.json
$ stury schema migrate v1.schema.json v2.schema.json
$ stury schema infer data.ndjson
$ stury schema codegen --target rust user.schema.json
$ stury validate --update-baseline .stury-baseline.json deploy/   # snapshot existing findings once
```

```toml
# stury.toml (then run `stury validate .` in CI)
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

For interactive or long-running workflows, `stury` ships with `outline` for budget-bounded structural summaries, `anonymize` for keyed deterministic pseudonymization, `synth` for deterministic synthetic data generation, `stury repl` for exploring files, `--follow` with `--every`/`--window` for live windowed aggregation, `stury serve` for a warm RPC daemon, `stury mcp` (workspace-jailed tools for AI assistants; see [agent skill](docs/agent-skill.md)), `stury lsp` for editor diagnostics and formatting, and `stury db` for experimental `.dbsty/` local analytical and full-text search databases.

Guides: [Logs & streams](docs/guides/logs-and-streams.md) · [MCP server](docs/guides/mcp.md) · [REPL & `serve` daemon](docs/guides/repl-and-daemon.md) · [Local `.dbsty/` database](docs/guides/local-database.md) · [Anonymize & synth](docs/guides/anonymize-and-synth.md)

<details>
<summary>Examples: quarantine, <code>outline</code>, <code>--every</code>/<code>--window</code>, <code>anonymize</code>, <code>synth</code>, <code>serve</code>, <code>mcp</code>, <code>lsp</code>, and <code>stury db</code></summary>

```console
$ stury --skip-bad --quarantine bad.ndjson --max-bad-ratio 0.05 --jq '.id' events.ndjson
$ stury outline --budget-bytes 512 config.yaml
$ stury -F --every 10s --window 1m --sql 'SELECT status, COUNT(*) FROM _ GROUP BY status' app.ndjson
$ stury anonymize --key-env STURY_ANON_KEY --rule email=email users.ndjson
$ stury synth --schema user.schema.json --rows 1000 --seed 42 -o users.ndjson
$ stury repl data.json                         # interactive REPL (:lang, :to, :load, :schema)
$ stury serve --socket /tmp/stury.sock         # warm RPC daemon (or --stdio)
$ stury mcp                                    # MCP stdio server (or --http 127.0.0.1:PORT)
$ stury lsp --stdio                            # offline schema diagnostics & CST formatting
$ stury db init store.dbsty && stury db import store.dbsty events events.parquet
$ stury db index create store.dbsty events idx_msg --search --cols message
$ stury db search store.dbsty events idx_msg 'timeout' --limit 10 --to table
```

</details>

---

## Formats

All built-in formats support validation, parsing, writing, inspection, and cross-format conversion. Two extra `--to` targets render human-readable output: `table` and `raw`.

<details>
<summary>Full format matrix</summary>

| Format family | `--from` / `--to` IDs | Lossless edit | Notes |
| --- | --- | --- | --- |
| JSON | `json`, `jsonc`, `json5`, `ndjson`, `json-seq` | JSON, JSONC, JSON5 | Parallel JSON/NDJSON scans, RFC 8785 JCS (`--canonical-jcs`) |
| Logfmt / CLF | `logfmt`, `logfmt:clf` | Rewrite | Streaming zero-DOM `DemandSink`, Apache/Nginx CLF/Combined access logs |
| Native `.sty` *(Experimental)* | `sty` | Optional CST slab | Columnar container with stripe pruning and VARIANT auto-shredding |
| DSV | `csv`, `tsv` | Rewrite | Multi-offset delimiter sniffing and parallel scan |
| Parquet | `parquet` | Rewrite | Nested `Struct`/`List`/`Map`, `DataPageV2`, Page Index, Bloom filters, parallel RowGroups |
| ORC | `orc` | Rewrite | Apache ORC v0.12 with stripe zone maps, RLEv1/RLEv2, `DICTIONARY_V2` |
| Avro OCF | `avro` | Rewrite | Apache Avro 1.11.1 OCF (`null`, `deflate`, `snappy`, `zstandard` codecs) |
| Arrow IPC | `arrow`, `arrow:stream` | Rewrite | Full Arrow IPC types, zero-copy `StringView` and `arrow.parquet.variant` |
| SQLite 3 | `sqlite` | Read-only | Pure-Rust `ReadAt` B-tree reader (`--sheet NAME` selects table) |
| YAML | `yaml` (1.2) | Lossless | YAML 1.2 Core/JSON/Failsafe/1.1 schemas, anchors/aliases, expansion budgets, multi-doc |
| TOML | `toml` (1.1) | Lossless | Native date, time, and timestamp types |
| HCL | `hcl` | Lossless | HCL2 blocks, attributes, heredocs, templates |
| XML | `xml` (1.0) | Lossless | Iterative stack-safe parser, namespaces, `--dtd`, sandboxed `--xinclude` |
| HTML | `html` (HTML5) | Lossless + streaming | CSS/XPath queries, `stury edit`, and streaming `stury rewrite --html` |
| Markdown | `markdown` | Lossless | CommonMark / GFM markup tree, raw frontmatter, lossless CST editing, style facts, GFM table output |
| Spreadsheets | `xlsx`, `ods` | Cell writeback | CLI `stury edit` and Rust `patch_workbook`, formula evaluation |
| CBOR | `cbor` | Rewrite | Deterministic writer, semantic tags, multi-doc |
| MessagePack | `msgpack` | Rewrite | Ext and timestamp types, multi-doc |
| Protobuf / Textproto | `protobuf`, `textproto` | Lossless (textproto) | `.proto` proto2/proto3 schema, schemaless wire fallback, lossless TextFormat CST |
| INI / Dotenv / Properties / Lua | `ini`, `dotenv`, `properties`, `lua` | Lossless | `--expand-env` for dotenv |

</details>

---

## Performance

`stury` skips work a command does not need: validation allocates no DOM, selective queries prune Parquet RowGroups, `.sty` stripes, and unused JSON keys before decoding, columnar pipelines process vectorized batches across cores, and `stury edit` copies untouched byte ranges directly.

Representative highlights from [`bench/`](bench/README.md) (`Apple M5 Max`, `aarch64`; output parity verified across multi-tool cases; small 1–3 MB CLI fixtures include warm-cache process startup alongside compute — see the 500k and scaling sections in [docs/benchmarks.md](docs/benchmarks.md) for steady-state throughput):

| Workload | `stury` | Peer tools / crates | Speedup |
| --- | ---: | --- | ---: |
| CLI JSON filter & count (`logs.json`) | **3.63 ms** | `jaq` 14.25 ms · `jq` 19.65 ms · `yq` 48.27 ms | **3.93×–13.30×** |
| CLI NDJSON filter & sum | **3.35 ms** (`--sql`) · **17.78 ms** (`--jq`) | `jaq` 20.83 ms · `jq` 29.72 ms · `duckdb` 38.47 ms · `mlr` 80.40 ms | **6.22×–24.03×** (`--jq`: **1.17×–1.67×**) |
| CLI CSV / Parquet `GROUP BY` sum (500k rows) | **7.86 / 3.47 ms** (`4.78 / 5.30 GB/s`) | `duckdb` 51.84 / 20.69 ms · `mlr` 225.83 ms | **5.96×–28.75×** |
| CLI Parquet Join + `GROUP BY` (500k rows) | **4.11 ms** (`4.47 GB/s`) | `duckdb` 22.10 ms | **5.38×** |
| CLI SQLite / Protobuf / Markdown | **3.34 / 6.43 / 3.10 ms** | `sqlite3` 10.94 ms · `protoc` 35.46 ms · `pandoc` 137.95 ms | **3.28×–44.45×** |
| CLI YAML / TOML / XML / HTML | **2.30–3.87 ms** | `yq` 14.61 ms · `taplo` 19.44 ms · `xmllint` 5.30 ms · `htmlq` 14.06 ms | **1.77×–8.44×** |
| CLI lossless edit (YAML / JSON) | **2.43 / 1.76 ms** | `yq` 10.69 ms · `jq` 3.49 ms | **1.98×–4.39×** |
| Lib JSON validate / DOM build (`logs`..`canada`) | **4.08–11.05 / 3.66–8.92 GB/s** | `yyjson` · `simd-json` · `sonic-rs` · `serde_json` | **1.41×–11.62×** |
| Lib typed decode (`SturyDecode` / `SturyModel`) | **1.28 ms / 667.2 µs** | `sonic-rs` 1.65 ms · `serde_json` 2.37 ms · `serde_yaml_ng` 2.62 ms | **1.29×–3.93×** |
| Lib SQLite / ORC / Avro / Logfmt scan | **207.7 µs / 138.6 µs / 2.72 ms / 1.87 ms** | `rusqlite` · `orc-rust` · `apache-avro` · `tpt-logfmt-parse` | **1.18×–11.32×** |
| Lib Arrow IPC / Parquet read & prune | **158.5 µs / 1.08 ms / 42.8 µs** | `arrow-ipc` · `parquet-rs` | **1.85×–10.17×** |
| Lib streaming HTML5 / Markdown / XLSX / schema | **349.8 / 147.7 µs / 1.47 ms / 855–1,140 µs** | `lol_html` · `pulldown-cmark` · `calamine` · `jsonschema` · `boon` | **1.22×–4.07×** |
| Lib `.dbsty/` *(Experimental)* lookup / SQL / BM25F | **26.2 / 51.2 / 31.4 µs** | `sqlite3-wal` · `sqlite3-fts5` | **1.69×–4.16×** |

### Trade-offs

- **Heavy multi-table OLAP (`duckdb`):** `duckdb` remains purpose-built for complex multi-way join plans over tens of millions of rows, multi-GB out-of-core pipelines, and broad SQL extension ecosystems.
- **Eager mutable DOMs and generic `serde` (`yyjson`, `simd-json`, `sonic-rs`):** `stury`'s `TreeTape` validates spans lazily; if you need every float parsed and string unescaped up front (or go through the opt-in `serde` bridge instead of `#[derive(SturyDecode)]`), eager parsers avoid per-access decode overhead.
- **Concurrent multi-writer OLTP (`sqlite`, PostgreSQL) and recursive grep (`rg`):** `.dbsty/` is a single-writer local store for analytics, point lookups, and embedded search; `rg` is specialized for recursive directory plain-text search.

See [docs/benchmarks.md](docs/benchmarks.md) for full CLI and library scorecards, hardware instruction counts, scaling notes, and multi-platform CI results ([bench-peer.yml](.github/workflows/bench-peer.yml)), and [docs/conformance-and-limits.md](docs/conformance-and-limits.md) for per-format support tiers, SQL dialect rules, upstream conformance scores, and DuckDB/Polars interop recipes.

### Safety and verification

- **Isolated `unsafe`:** Core operations, query languages, IR, schema, storage, facade, and most format modules enforce `#![forbid(unsafe_code)]`; remaining `unsafe` blocks require safety documentation and are checked under ASan and Miri (Stacked and Tree Borrows).
- **Bounded untrusted input:** Explicit depth, node, step, memory, decompression-ratio, alias, entity, and ZIP caps prevent stack overflows and amplification bombs, with zero ambient OS I/O outside `host` and `cli`.
- **Continuous verification:** Fuzzing, crash-recovery simulation for `.dbsty/`, multi-OS CI, MSRV checks, and conformance testing against upstream suites (see [SECURITY.md](SECURITY.md)).

---

## Library, Python, C ABI, and WebAssembly

All public Rust handles (`QueryEngine`, `EditSession`, `CstTree`, `SchemaDoc`, `DbEngine`, `ReadTx`, `WriteTx`, `OptimisticTx`, `Error`) are `'static + Send + Sync` with no global mutable state. Modular Cargo feature flags (`fmt-json`, `fmt-sty`, `dbsty`, `schema-validate`, `schema`, `derive`, `serde`, and more) support `no_std + alloc` and freestanding `wasm32-unknown-unknown`.

<details>
<summary><b>Rust (<code>stury</code> + zero-<code>syn</code> <code>#[derive(SturyDecode, SturyEncode, SturyModel)]</code>)</b></summary>

Enable `features = ["derive"]` in `Cargo.toml` for single-pass JSON decoding (`SturyDecode`/`SturyEncode`) and cross-format `SturyModel` / `TapeDecode` / `TapeEncode`. Streaming `validate_stream`/`convert_stream`, `HtmlRewriter`, `HtmlEditor`, `PartialJsonParser`, `jcs`, and `parse_dtd` are included in the library API:

```rust
use stury::formats::json::ParseOptions;
use stury::host::{InlineExecutor, NeverCancel};
use stury::{
    FormatId, ReadOptions, SturyDecode, SturyEncode, from_json_slice, to_json_vec, validate,
};

#[derive(SturyDecode, SturyEncode)]
struct Service {
    name: String,
    replicas: i64,
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let raw = br#"{"name":"api","replicas":3}"#;
    validate(raw, FormatId::Json, &ReadOptions::default(), &InlineExecutor, &NeverCancel)?; // streaming, no DOM
    let mut svc: Service = from_json_slice(raw, ParseOptions::default())?;                  // single-pass typed decode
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
sql = "SELECT a, b * 2 AS b2 FROM _"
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

`bindings/c/` exposes a C99/C11/C++11 ABI with panic-catching FFI guards, an opaque cursor (`stury_cursor_t`), reusable compiled queries (`stury_query_compile`), lossless editing, range formatting, surgical spreadsheet patching (`stury_sheet_patch_json`), streaming HTML5 rewriting, partial JSON parsing, compression, schemas, `.dbsty/`, and zero-copy Apache Arrow C Data (`ArrowSchema`/`ArrowArray`) and C Stream (`ArrowArrayStream`) interfaces. See [docs/capi.md](docs/capi.md).

```sh
cargo build -p stury-c --release
cc -std=c99 -Ibindings/c/include main.c target/release/libstury_c.a -lpthread -ldl -lm -o demo
```

Core and format feature slices build for freestanding `wasm32-unknown-unknown` with `+simd128` (`@stury/wasm`, see [bindings/wasm/README.md](bindings/wasm/README.md)), and `playground/` ships the CLI's query, edit, validate, diff, merge, and convert workflows compiled to `wasm32-wasip1` in the browser (native-only daemon/interactive commands are omitted).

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
| [Using stury as an MCP server](docs/guides/mcp.md) | Claude Code, Claude Desktop, and Cursor setup, MCP tools, `dry_run`/`in_place`, loopback `--http`, and workspace path jailing |
| [3-way structural merge & Git driver](docs/guides/merge.md) | How `stury merge` works, keyed array merges (`--key`), conflict strategies, and `--install-git` setup |
| [Lossless editing](docs/guides/lossless-editing.md) | Editing text/config/markup formats (including Textproto) plus `.xlsx`/`.ods` spreadsheets while keeping comments and formatting intact |
| [CI & validation](docs/guides/ci-and-validation.md) | `stury.toml`, baselines, SARIF/GitHub/GitLab/JUnit reports, GitHub Actions, and `pre-commit` |
| [Schemas & evolution](docs/guides/schemas-and-evolution.md) | Schema validation, `infer`, breaking-change `impact` witnesses, `migrate`, and `codegen` |
| [Logs & streams](docs/guides/logs-and-streams.md) | Native `logfmt`/CLF, NDJSON, compression, `~peg`, `--quarantine`, `--follow`, and `--every`/`--window` |
| [Tabular & SQL analytics](docs/guides/tabular-and-analytics.md) | Stateless `--sql`, cross-format joins, SQLite/Avro/ORC, `inspect`, keyed diffs, and Excel/ODS options |
| [HTML & XML](docs/guides/html-and-xml.md) | CSS selectors, XPath with namespaces, streaming `stury rewrite --html`, DTD/XSD, and `--xinclude` |
| [Local `.dbsty/` database](docs/guides/local-database.md) | Importing tables, SQL queries, secondary and BM25F search indexes, `db search`/`get`/`delete`/`drop`, and compaction |
| [Anonymize, synth & outline](docs/guides/anonymize-and-synth.md) | Keyed pseudonymization, privacy-aware synthetic data generation, and budget-bounded outlines |
| [REPL & `serve` daemon](docs/guides/repl-and-daemon.md) | Interactive `stury repl`, warm `stury serve` daemons (including `edit.batch`, `outline`, `db_*`), and `stury lsp` |
| [Python & Arrow](docs/guides/python-and-arrow.md) | Zero-copy Arrow PyCapsule interop with Polars, DuckDB, PyArrow, and Pandas, plus Python editing and `.dbsty/` |

### Reference docs

| Page | Covers |
| --- | --- |
| [docs/install.md](docs/install.md) | Package managers, containers, Nix, GitHub Action, pre-commit, shell completions |
| [docs/cli.md](docs/cli.md) | Subcommands, flags, formats, `stury.toml`, CI reporters, `repl`, `follow`, `serve`, `mcp`, `lsp` |
| [docs/stury.1](docs/stury.1) | Unix manual page (`man ./docs/stury.1`) |
| [docs/sq/README.md](docs/sq/README.md) | `sq` language guide, expressions, joins/windows, `shape`/`check`, `update`, and builtins |
| [docs/native.md](docs/native.md) | Native `.sty` (`STYF v1.0`) container and `.dbsty/` storage specification |
| [docs/schema-conformance.md](docs/schema-conformance.md) | Schema engine internals, 5-draft JSON Schema conformance matrix, XSD 1.0, subsumption, and codegen |
| [docs/guide.md](docs/guide.md) | Rust library APIs, `#[derive(SturyDecode, SturyEncode, SturyModel)]`, streaming APIs, and `no_std` |
| [docs/capi.md](docs/capi.md) | `stury-c` C99/C++11 ABI and Arrow C Data/Stream |
| [docs/agent-skill.md](docs/agent-skill.md) | Recommended AI-agent workflow using CLI and MCP tools |
| [docs/architecture.md](docs/architecture.md) | Layered architecture, SIMD tiers, columnar engine, and module DAG |
| [docs/benchmarks.md](docs/benchmarks.md) | CLI and library peer scorecards and reproduction steps |
| [bindings/wasm/README.md](bindings/wasm/README.md) | Zero-WASI `@stury/wasm` WebAssembly package and usage |
| [STABILITY.md](STABILITY.md) | Stability policy for CLI, Rust facade, C ABI, and `.sty`/`.dbsty/` wire formats |
| [CHANGELOG.md](CHANGELOG.md) | Release notes |

## Development

Building from source requires Rust `1.89.0+` (edition 2024).

```sh
make check                                      # fmt + workspace tests + clippy -D warnings
cargo build --profile release-cli --bin stury   # optimized standalone CLI binary
```

See [CONTRIBUTING.md](CONTRIBUTING.md) for the full `Makefile` verification targets (`make gate`, `make wasm`, `make msrv`, `make miri`, `make asan`, `make fuzz-smoke`), architectural invariants, and contribution guidelines.

## License

MIT. See [LICENSE](LICENSE), [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), and [SECURITY.md](SECURITY.md).
