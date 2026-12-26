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
[![PyPI](https://img.shields.io/pypi/v/stury)](https://pypi.org/project/stury/)
[![Playground](https://img.shields.io/badge/playground-try%20in%20browser-3a56d4)](https://filip-41.github.io/stury/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**One fast native CLI and library for all your structured data.**
Query, losslessly edit, validate, diff, merge, and convert JSON, YAML, TOML, XML, HTML, CSV, Parquet, Arrow, Excel, and more — using [`sq`](docs/sq/README.md), `jq`, SQL, JSONPath, XPath, CSS, or inline [`~peg`](docs/sq/peg.md) grammars, mixed in a single query.

Try it in the [browser playground](https://filip-41.github.io/stury/) (the real CLI compiled to WebAssembly, running locally in your tab). Sample inputs below live in [playground/files](playground/files).

![stury demo](docs/demo/intro.gif)

<details>
<summary>Quick tour: validate YAML against a schema, fix it losslessly keeping comments, and join it with CSV in SQL</summary>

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

| Capability | Summary | Jump to |
| --- | --- | --- |
| **20 format families (23 IDs) + `.sty`** | JSON/JSONC/JSON5/NDJSON/JSON-seq, YAML, TOML, HCL, INI, dotenv, `.properties`, Lua, XML, HTML, CSV/TSV, CBOR, MessagePack, Arrow IPC, Parquet, XLSX/ODS, and `.sty` | [Formats](#formats) |
| **7 composable query grammars** | [`sq`](docs/sq/README.md) by default alongside `jq 1.8.2`, SQL (joins, windows, `SUMMARIZE`), JSONPath, XPath, CSS, and cut-bounded `~peg` grammars — mixable via `~lang{...}` embeds | [Query & mix](#query-across-formats-and-mix-languages-in-one-query) |
| **Lossless editing & 3-way merge** | Contiguous CST splices only changed bytes across 12 text/markup/config formats (including HTML5) — comments, indentation, key order, UTF-16/BOM/CRLF, and untouched Excel/ODS formulas stay intact; streaming `stury rewrite --html` and structural 3-way `stury merge` | [Edit & merge](#edit-configs-and-spreadsheets-without-wrecking-formatting) |
| **3-tier schemas, diff & CI** | 100% 5-draft JSON Schema (`4,941/4,941`, Draft-04 to 2020-12), W3C XSD 1.0, XML DTD, SQL DDL, `.sty` metadata, 0%-FP subsumption, `impact`/`migrate`/`infer`/`codegen`, `stury.toml`, baselines, and SARIF/JUnit | [CI & schemas](#catch-bad-configs-and-breaking-schema-changes-in-ci) |
| **Streams, `.dbsty/` & scale** | Vectorized morsel engine with spilling `Window`, quarantine circuit breakers, pure-Rust `.gz`/`.zst`/`.lz4`/`.bz2`/`.xz` decompression & `--compress`, explicit text encodings, `--repl`, `--follow`, `stury serve`, `--mcp`, and ACID MVCC/B+Tree/BM25F `stury db` filestores | [Logs, streams & db](#triage-broken-logs-stream-and-store-at-scale) |
| **Embeddable everywhere** | Safe `no_std + alloc` Rust crate (`#[derive(SturyDecode, SturyEncode, SturyModel)]`, cross-format `TapeDecode`/`TapeEncode`, streaming `ByteRead -> ByteWrite` API, opt-in `serde`), free-threaded Python Arrow PyCapsule wheel, versioned C99/C++11 ABI (94 functions), and Wasm SIMD / WASI | [Library, Python, C & Wasm](#library-python-c-abi-and-webassembly) |

## Install

Prebuilt binaries for macOS, Linux (glibc and static `musl`), and Windows:

```sh
brew install filip-41/tap/stury     # macOS and Linux (includes man page)
cargo install stury                 # Rust CLI from source
uv pip install stury                # Python library (zero-copy Arrow PyCapsule, no pyarrow dep)
```

Containers (`docker run --rm -i ghcr.io/filip-41/stury`), Nix (`nix run github:filip-41/stury`), C library archives (`libstury` + `stury.h`), GitHub Action ([action.yml](action.yml)), and pre-commit hooks ([.pre-commit-hooks.yaml](.pre-commit-hooks.yaml)) are also supported. See [docs/install.md](docs/install.md) for all install options.

By default, `stury` runs [`sq`](docs/sq/README.md) across every format (pass `--jq` for `jq 1.8.2` mode with strict RFC 8259 JSON parsing and exact 64-bit integers).

---

## Use cases

### Query across formats and mix languages in one query

Reach for the query language that fits the data — [`sq`](docs/sq/README.md) (`import`, closures, structural types, `over (...)` windows, `rollup`/`cube`/`grouping_sets`, joins), `jq 1.8.2`, analytical SQL (hash/range joins, CTEs, coalesced windows, `UltraLogLog`/`KLL` sketches, `SUMMARIZE`), RFC 9535 JSONPath, W3C XPath 1.0, or CSS selectors — or mix them inline with `~jq{...}`, `~sql{...}`, `~jsonpath{...}`, `~xpath{...}`, `~css{...}`, `~sq{...}`, and cut-bounded [`~peg{...}`](docs/sq/peg.md) grammars.

<details>
<summary>Examples: SQL over CSV, CSS selectors on HTML, <code>sq</code> with YAML comments, and inline <code>~peg</code></summary>

Aggregate CSV with SQL, extract HTML attributes with CSS selectors, or query YAML alongside inline comments in [`sq`](docs/sq/README.md):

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
$ stury -c 'for s in input.services where s.team == "core" { yield { s.name, replicas: s.replicas } }' services.yaml
{"name":"api","replicas":3}
{"name":"web","replicas":2}
```

Parse unstructured logs directly into typed columnar records with `~peg`:

```console
$ stury -R --peg 'line <- { ip: [0-9.]+, " ", method: [A-Z]+, " ", status: [0-9]+ :int }' access.log
```

</details>

### Edit configs and spreadsheets without wrecking formatting

Update values in the 12 CST text, markup, and config formats (JSON, JSONC, JSON5, YAML, TOML, XML, HTML5, HCL, INI, dotenv, `.properties`, and Lua) via CLI `stury edit` while preserving every untouched byte — comments, indentation, key order, quote styles, BOM, and CRLF stay intact. Stream constant-RAM HTML5 transformations with `stury rewrite --html`. For `.xlsx`/`.xlsm` and `.ods` spreadsheets, surgical writeback that keeps untouched formulas and styles intact and sanitizes `calcChain.xml` is available through the Rust API (`stury::formats::sheet::patch_workbook`). `stury merge` performs syntax- and key-aware 3-way merges across formats (with `--diff3`, `--ours`/`--theirs`, labels, and `--git`).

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

Pass `-i` for atomic in-place writes, `--diff` to preview unified diffs, `--verify` to run the post-commit CST verifier, or `--check` in CI.

</details>

### Catch bad configs and breaking schema changes in CI

Validate any format against JSON Schema (**100% 5-draft required conformance, 4,941/4,941**: Draft-04, Draft-06, Draft-07, Draft 2019-09, Draft 2020-12), W3C XSD 1.0 (Counting Glushkov automata + UPA), XML DTD (standalone `.dtd` or internal `<!DOCTYPE [...]>` subset via `--dtd`), SQL `CREATE TABLE` DDL, `.sty` metadata, or declarative `sq` rules — and analyze schema evolution before breaking changes land.

<details>
<summary>Examples: declarative <code>sq</code> rules, schema impact/migrate/codegen, <code>stury.toml</code>, and SARIF</summary>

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

Walk whole repositories with `.gitignore`/`.sturyignore` + globs, enforce root-jailed `stury.toml` policies (`stury config show|validate|schema`), track drift with `--baseline` / `--update-baseline`, and emit `--report sarif|junit|github|gitlab|json` (or wire in [action.yml](action.yml) and [.pre-commit-hooks.yaml](.pre-commit-hooks.yaml)):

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

Convert across text, markup, binary, and columnar formats while preserving comments, tags, attributes, namespaces, and temporal/decimal types wherever supported (`--facts-policy preserve|drop|strict|warn`) — or store data in native [`.sty`](docs/native.md) (`STYF v1.0`) with Vortex-compatible encodings (ALP, BitPack, Dictionary, FSST, RunEnd, FoR), Parquet VARIANT auto-shredding, zone-map/SBBF stripe pruning, and optional lossless CST/trivia sections.

<details>
<summary>Examples: TOML to YAML, CSV to Parquet, and <code>.sty</code> + <code>inspect</code></summary>

```console
$ stury fmt --to yaml server.toml
$ stury fmt --from csv --to parquet cities.csv > cities.parquet
$ stury fmt --to sty access.ndjson > access.sty
$ stury inspect access.sty
```

</details>

### Triage broken logs, stream, and store at scale

Keep ETL pipelines running past malformed records with `--quarantine`, `--skip-bad`, `--max-bad-rows`, and `--max-bad-ratio` circuit breakers; scale multi-record and multi-file workloads across CPU cores automatically with bounded `--max-memory` spill (including spilling `Window` operators), RFC 8785 Canonical JSON (`--canonical-jcs` / `--to json:jcs`), incremental partial JSON streaming, explicit text encodings (`--encoding`, `--encoding-lossy`), pure-Rust `.gz`/`.zst`/`.lz4`/`.bz2`/`.xz` decompression, and streaming output `--compress`.

<details>
<summary>Examples: quarantine breakers, <code>--explain-analyze</code>, <code>--repl</code>, <code>--follow</code>, <code>serve</code>, <code>--mcp</code>, and <code>stury db</code></summary>

```console
$ stury --skip-bad --quarantine bad.ndjson --max-bad-ratio 0.05 --jq '.id' events.ndjson
$ stury --explain-analyze --sql "SELECT region, SUM(amount) FROM input GROUP BY region" sales.parquet
$ stury --repl data.json                       # interactive cancellable REPL (:lang, :to, :load, :schema)
$ stury --follow --jq 'select(.level == "ERR")' app.ndjson
$ stury serve --socket /tmp/stury.sock         # warm RPC daemon (or --stdio)
$ stury --mcp                                  # JSON-RPC 2.0 MCP server over stdio
$ stury db init store.dbsty && stury db import store.dbsty events events.parquet
$ stury db index create store.dbsty events idx_msg --search --cols message
$ stury --sql "SELECT id FROM events WHERE search(message, 'timeout')" store.dbsty
```

</details>

---

## Formats

All 20 format families (23 format IDs) support strict validation, parsing, writing, inspection, and cross-format conversion. Output-only renderers: `--to table`, `--to markdown`, and `--to raw`.

<details>
<summary>Full format matrix (20 format families / 23 format IDs)</summary>

| Format family | `--from` / `--to` IDs | Lossless CST Edit | Columnar / Parallel |
| --- | --- | --- | --- |
| JSON | `json`, `jsonc`, `json5`, `ndjson`, `json-seq` | Lossless (JSON/JSONC/JSON5) | Parallel single-doc & cursor-sliced NDJSON |
| Native `.sty` | `sty` | Optional compressed CST slab | Vortex encodings + VARIANT auto-shred + stripe pruning |
| DSV | `csv`, `tsv` | Rewrite | Multi-offset sniffing + parallel morsel scan |
| Parquet | `parquet` | Rewrite | Nested `Struct`/`List`/`Map`, `DataPageV2`, `DELTA_BINARY_PACKED`, `BYTE_STREAM_SPLIT`, Page Index, Bloom filters, `ReadAt` range-reads, parallel RowGroups |
| Arrow IPC | `arrow`, `arrow:stream` | Rewrite | Full Arrow IPC types, zero-copy `StringView` + `arrow.parquet.variant`, parallel batches |
| YAML | `yaml` (1.2) | Lossless (anchors/aliases/merge/flow↔block) | 100% YAML 1.2 (`402/402`), cumulative expansion budgets, multi-doc stream |
| TOML | `toml` (1.1), `toml:1.0` | Lossless | Native temporal types |
| HCL | `hcl` | Lossless | Full block/attribute/template support |
| XML | `xml` (1.0) | Lossless (namespaces + repeated elements) | Iterative stack-safe + sandboxed `--xinclude` + `--dtd` |
| HTML | `html` (HTML5) | Lossless CST edit + streaming `HtmlRewriter` | Tree + CSS/XPath query + `stury rewrite --html` |
| Spreadsheets | `xlsx`, `ods` | Surgical OOXML/ODS writeback via Rust API (`patch_workbook`) + formula recalc | Streaming `SheetReader` + Arrow formula families |
| CBOR | `cbor` | Rewrite | Deterministic writer, semantic tags, multi-doc |
| MessagePack | `msgpack` | Rewrite | Ext/timestamp support, multi-doc |
| INI / Dotenv / Properties / Lua | `ini`, `dotenv`, `properties`, `lua` | Lossless | `--expand-env` for dotenv |

</details>

---

## Performance

`stury` avoids work your command does not need: validation allocates no DOM, selective queries prune Parquet RowGroups / `.sty` stripes / JSON keys before materializing, vectorized morsel pipelines process 2,048-row `StringView` + dictionary batches across cores, and `stury edit` copies untouched byte ranges verbatim.

Measured highlights from the tracked 85-case [`bench/`](bench/README.md) peer suite (`Apple M5 Max`, `aarch64`, 100% output parity verified per case — **0 external peer losses across all 23 CLI cases and 62 library cases**):

### CLI Highlights (`stury-bench cli`, fresh process per run)

| Workload | `stury` | Peer tools | Speedup |
| --- | ---: | --- | ---: |
| JSON filter & count (`logs.json`) | **3.04 ms** | `jaq` 13.14 ms · `jq` 18.04 ms · `yq` 47.39 ms | **4.32×–15.57×** |
| NDJSON filter & sum (20k rows) | **2.92 ms** | `jaq -n` 20.45 ms · `jq -n` 29.11 ms · `duckdb` 37.81 ms · `mlr` 78.75 ms | **6.99×–26.93×** |
| CSV `GROUP BY` sum (50k / 500k rows) | **3.85 / 7.29 ms** (`5.15 GB/s`) | `duckdb` 41.49 / 50.68 ms · `mlr` 32.68 / 222.65 ms | **6.96×–30.56×** |
| Parquet `GROUP BY` sum (50k / 500k rows) | **2.37 / 3.06 ms** (`6.00 GB/s`) | `duckdb` 19.90 / 20.82 ms | **6.80×–8.40×** |
| Parquet Hash Join + `GROUP BY` (50k / 500k rows) | **4.69 / 6.97 ms** (`2.64 GB/s`) | `duckdb` 21.83 / 22.67 ms | **3.25×–4.65×** |
| Nested Parquet query (`parquet_nested_query`) | **2.31 ms** | `duckdb` 19.01 ms | **8.23×** |
| YAML query (`yq`) / TOML validate (`taplo`) | **2.22 / 2.01 ms** | `yq` 13.97 ms · `taplo` 19.04 ms | **6.29× / 9.48×** |
| XML XPath / HTML CSS | **2.40 / 3.39 ms** | `xmllint` 5.14 ms · `xmlstarlet` 6.01 ms · `htmlq` 13.84 ms | **2.14×–4.08×** |
| Regex 5xx log filter (35k lines) | **2.18 ms** (`1.52 GB/s`, `4.1 MiB` RSS) | `rg` (`ripgrep 15.2.0`) 3.23 ms (`5.5 MiB` RSS) | **1.48×** |
| Lossless edit (YAML / JSON) | **2.08 / 1.57 ms** | `yq` 10.79 ms · `jq` 3.55 ms | **5.19× / 2.27×** |
| Embedded DB SQL sum (5k rows) | **1.90 ms** | `sqlite3` 3.49 ms | **1.84×** |

### Library Highlights (`stury-bench lib`, in-process with hardware instruction counters)

| Workload | `stury` | Peer crates / C libraries | Speedup |
| --- | ---: | --- | ---: |
| JSON validate (`logs`, `twitter`, `citm`, `canada`) | **4.13–11.09 GB/s** | `yyjson 0.13.0` 2.21–5.30 GB/s · `simd-json 0.19` 1.30–3.77 GB/s · `serde_json` 1.14–2.61 GB/s · `sonic-rs` 1.03–2.93 GB/s | **1.53×–8.55×** |
| JSON DOM build (`logs`, `twitter`, `citm`, `canada`) | **3.67–8.82 GB/s** | `yyjson 0.13.0` 2.21–5.35 GB/s · `simd-json 0.19` 1.29–3.78 GB/s · `sonic-rs` 1.98–3.73 GB/s · `serde_json` 0.33–1.03 GB/s | **1.40×–11.46×** |
| Typed decode (`SturyDecode` JSON / `SturyModel` YAML) | **1.26 ms / 646 µs** | `sonic-rs` 1.66 ms · `serde_json` 2.34 ms · `serde_yaml_ng` 2.61 ms | **1.31×–4.04×** |
| CSV / TSV 50k scan (1-col projection) | **967 / 957 µs** (`3.78–3.82 GB/s`) | `csv` crate 3.16 / 2.99 ms | **3.12×–3.27×** |
| Arrow IPC / Parquet 50k read | **157.8 µs (`25.90 GB/s`) / 1.10 ms** | `arrow-ipc` 290.0 µs · `parquet-rs` 2.53 ms | **1.84× / 2.31×** |
| Nested Parquet 10k read / write | **225.7 µs / 1.50 ms** | `parquet-rs` 642.6 µs / 1.65 ms | **2.85× / 1.10×** |
| `.sty` write / selective prune (50k rows) | **3.07 ms (`927.6 KiB`) / 42.5 µs** | `stury-parquet` 3.01 ms (`1,757.6 KiB`) · `parquet-rs` prune 456.2 µs | **1.9× smaller / 10.73× prune** |
| YAML / TOML / XML / CBOR / MsgPack | **141.7–472.1 µs** | `saphyr` 13.90× · `serde_yaml_ng` 17.23× · `toml` 17.67× · `quick-xml` 2.27× · `roxmltree` 3.10× · `ciborium` 9.90× · `rmp-serde` 7.52× | **2.27×–17.67×** |
| Streaming HTML5 rewrite (`html_rewrite_stream_500`) | **335.5 µs** (`252.1 MB/s`) | `lol_html` 417.9 µs | **1.25×** |
| Excel XLSX / ODS 4,000-row read | **1.55 / 4.24 ms** | `calamine` 7.29 / 7.06 ms | **4.71× / 1.66×** |
| `~peg` extract / JSON Schema (Tier 1, 2, Draft-06) | **2.81 ms / 823–1,100 µs** | `regex` 7.94 ms · `jsonschema` 1.67–2.00 ms · `boon` 2.59–2.92 ms | **1.60×–3.14×** |
| `.dbsty/` batch insert / lookup / SQL / BM25F | **2.19 ms / 113.5 µs / 50.9 µs / 31.2 µs** | `sqlite3-wal` 3.36 ms / 812.9 µs / 92.7 µs · `sqlite3-fts5` 79.1 µs | **1.53×–7.16×** |

### Where other tools are faster

- **Multi-million-row string-key hash joins & heavy OLAP (`duckdb`):** `stury` wins 3.25×–6.96× end-to-end at 500k rows and still leads at 10M rows on Parquet `GROUP BY` (`8.8 ms` vs `31.0 ms`, **3.51×**) and 500k×10M integer-key hash joins (`30.0 ms` vs `47.4 ms`, **1.58×**) with 2.5×–3.9× lower RSS. On large **string-key** Parquet joins (`pq_join_dim6_10m`), DuckDB probes Parquet dictionary codes directly while `stury` hashes string rows per probe, overtaking `stury` around ~6M rows (`34.8 ms` vs `44.6 ms` at 10M = **1.28× DuckDB**).
- **Eagerly parsed mutable JSON DOMs (`yyjson`, `simd-json`):** `stury`'s `TreeTape` validates spans and defers float conversion and string unescaping until access, giving it a 1.40×–2.45× advantage on `dom_build_*` and 1.53×–5.03× on `validate_*` vs `yyjson 0.13.0` (and 2.10×–4.19× / 2.30×–8.55× vs `simd-json 0.19`). When an application must eagerly parse every number and unescape every string into a mutable DOM up front — or already owns a mutable buffer for `simd-json` in-place parsing — `yyjson` and `simd-json` avoid per-read decode overhead.
- **Generic `serde::Deserialize` (`sonic-rs` vs `stury-serde-bridge`):** `#[derive(SturyDecode)]` beats `sonic-rs` (`1.26 ms` vs `1.66 ms`, 1.31×), whereas going through the opt-in `serde` trait bridge (`stury-serde-bridge`, `1.70 ms`) trails `sonic-rs` by ~2.4%. Use `#[derive(SturyDecode)]` when typed decode throughput matters most.
- **Linux ARM64 log regex & recursive directory grep (`rg`):** `stury` beats `rg` on M5 Max, Linux x86-64 (`1.68 ms` / `7.4 MiB` vs `1.89 ms` / `9.4 MiB`, `1.12×`), macOS CI, and Windows (`5.04×`). On Linux ARM64 CI, `rg` edges ahead (`1.69 ms` vs `1.79 ms`, `0.94×`, while `stury` uses `6.0 MiB` vs `8.7 MiB` RSS), and `rg` remains purpose-built for directory-wide plain-text recursive searches.
- **Multi-writer concurrent OLTP (`sqlite`, PostgreSQL):** `.dbsty/` is a single-writer ACID/MVCC filestore built for local analytics, batch ingest, and embedded search — not high-concurrency multi-writer OLTP servers.

Full 85-case tables (including M5 Max instruction counts, 50k→500k and 2M–10M DuckDB scaling deltas, `yyjson 0.13.0` / `simd-json 0.19` JSON methodology, and 4-platform CI scorecards across `linux-x86_64`, `linux-aarch64`, `macos-aarch64`, and `windows-x86_64`) live in [docs/benchmarks.md](docs/benchmarks.md). Multi-platform peer benchmarks run via [bench-peer.yml](.github/workflows/bench-peer.yml).

**Verification:**
- **Memory safety:** Core Rust enforces `#![forbid(unsafe_code)]` (except isolated, audited SIMD kernels and FFI crates), gated by AddressSanitizer, ThreadSanitizer, and Miri (Stacked Borrows + Tree Borrows with `-Zmiri-strict-provenance` across all `unsafe`-containing modules).
- **Portability:** Verified across Linux, macOS, Windows, MSRV `1.89.0`, and 14 WebAssembly/WASI targets (`wasmtime`).
- **Fuzzing & simulation:** Continuously tested with 24 libFuzzer targets and seeded VOPR Deterministic Simulation Testing for `.dbsty/` crash recovery.
- **Differential conformance:** Checked against `jq 1.8.2`, DuckDB, and official format/schema test suites (JSONTestSuite, yaml-test-suite, toml-test, JSON-Schema-Test-Suite, html5lib/WPT).

---

## Library, Python, C ABI, and WebAssembly

All public handles (`QueryEngine`, `EditSession`, `CstTree`, `SchemaDoc`, `DbEngine`, `ReadTx`, `WriteTx`, `OptimisticTx`, `Error`) are `'static + Send + Sync` with zero mutable global state. Modular Cargo feature flags (`fmt-json`, `fmt-sty`, `dbsty`, `schema-validate`, `schema`, `derive`, `serde`, etc.) support `no_std + alloc` and freestanding `wasm32-unknown-unknown`.

<details>
<summary><b>Rust (<code>stury</code> + zero-<code>syn</code> <code>#[derive(SturyDecode, SturyEncode, SturyModel)]</code>)</b></summary>

Enable `features = ["derive"]` in `Cargo.toml` to use `#[derive(SturyDecode, SturyEncode, SturyModel)]` (plus cross-format `TapeDecode`/`TapeEncode`, streaming `validate_stream`/`convert_stream`/`format_stream`, `HtmlRewriter`, `HtmlEditor`, `PartialJsonParser`, `jcs`, and `parse_dtd`):

```rust
use stury::{from_json_slice, to_json_vec, validate, FormatId, SturyDecode, SturyEncode};

#[derive(SturyDecode, SturyEncode)]
struct Service {
    name: String,
    replicas: i64,
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let raw = br#"{"name":"api","replicas":3}"#;
    validate(raw, FormatId::Json)?;                     // streaming, zero DOM
    let mut svc: Service = from_json_slice(raw)?;       // single-pass typed decode
    svc.replicas += 1;
    println!("{}", String::from_utf8(to_json_vec(&svc))?);
    Ok(())
}
```

See [docs/guide.md](docs/guide.md) for cross-format `convert`/`edit`/`diff`, `QueryEngine`, `SchemaDoc`, `.dbsty/`, and opt-in `serde` bridge.

</details>

<details>
<summary><b>Python (free-threaded PyO3 + zero-copy Arrow PyCapsule, zero <code>pyarrow</code> dep)</b></summary>

```python
import stury
import polars as pl
import duckdb

# Zero-copy Arrow PyCapsule stream directly into Polars, DuckDB, PyArrow, or Pandas:
csv = b"a,b\n1,10\n2,20\n"
sql = "SELECT a, b * 2 AS b2 FROM input"
df = pl.from_arrow(stury.query_arrow(csv, sql, lang="sql", format="csv"))
rel = duckdb.from_arrow(stury.query_arrow(csv, sql, lang="sql", format="csv"))

# Lossless CST editing (comments & formatting preserved):
with stury.open_edit(b"[server]\nport = 8080 # default\n", format="toml") as ed:
    ed.set("/server/port", 9090)
    updated = ed.commit()
```

</details>

<details>
<summary><b>C99 / C++11 (<code>bindings/c/include/stury.h</code>) and WebAssembly</b></summary>

`bindings/c/` exposes a versioned C99/C11/C++11 ABI (`STURY_ABI_VERSION == 1`, 94 symbols) with unified panic-catching `ffi_guard!`, opaque versioned cursor (`StuCursorV1`), reusable compiled queries (`stury_query_compile`), lossless CST edit & range format, streaming `stury_html_rewriter_*`, incremental `stury_partial_*`, compression (`stury_compress`/`stury_decompress`/`stury_zstd_*`), schema + DTD/diff, `.dbsty/` (`stury_db_try_begin_write`, indexes, search, compact, stat), and zero-copy Apache Arrow C Data (`ArrowSchema`/`ArrowArray`) and C Stream (`ArrowArrayStream`) interfaces ([docs/capi.md](docs/capi.md)):

```sh
cargo build -p stury-c --release
cc -std=c99 -Ibindings/c/include main.c target/release/libstury_c.a -lpthread -ldl -lm -o demo
```

Core and format slices compile cleanly to freestanding `wasm32-unknown-unknown` with `+simd128` (`make wasm`), and `playground/` ships the full CLI compiled to `wasm32-wasip1` running locally in the browser.

</details>

---

## Differences from jq 1.8.2

When invoked with `--jq`, `stury` tracks jq 1.8.2 answers, messages, and exit codes (`0`–`5`):

<details>
<summary>Summary of intentional differences</summary>

- **Strict RFC 8259 JSON by default:** leading zeros (`01`), `NaN`/`Infinity`, lone UTF-16 surrogates, and invalid UTF-8 fail. Pass `--from jsonc` for comments/trailing commas or `--from json5` for JSON5 1.0.0.
- **Exact 64-bit integers and native `Decimal128`:** integers above `2^53` stay exact; SQL/Parquet/Arrow decimals preserve fixed-point precision.
- **Native byte strings** from CBOR, MessagePack, and Arrow print as base64 (or `--binary-format hex`) in JSON.
- **Hardened iterative VM:** linear-time regex (no ReDoS), explicit `--max-depth`/`--max-steps`/`--max-memory` caps, and zero recursive stack overflows.

</details>

---

## Documentation

| Page | Covers |
| --- | --- |
| [docs/install.md](docs/install.md) | Package managers, containers, Nix, GitHub Action, pre-commit, shell completions |
| [docs/cli.md](docs/cli.md) | All 17 subcommands (including `rewrite --html`), 194 flags, formats, `stury.toml`, CI reporters, `repl`, `follow`, `serve`, `--mcp` |
| [docs/stury.1](docs/stury.1) | Unix manual page (`man ./docs/stury.1`) |
| [docs/sq/README.md](docs/sq/README.md) | `sq` language guide, expressions, joins/windows, `shape`/`check`, `update`, and all 170 builtins |
| [docs/native.md](docs/native.md) | Native `.sty` (`STYF v1.0`) container and `.dbsty/` ACID MVCC/B+Tree/BM25F filestore spec |
| [docs/schema-conformance.md](docs/schema-conformance.md) | 3-tier schema engine (100% 5-draft JSON Schema, XSD 1.0, XML DTD, SQL DDL, subsumption, `impact`/`migrate`/`infer`/`codegen`) |
| [docs/guide.md](docs/guide.md) | Rust library APIs, `#[derive(SturyDecode, SturyEncode, SturyModel)]`, streaming `api`, `HtmlRewriter`/`HtmlEditor`, `PartialJsonParser`, feature slices, and `no_std` |
| [docs/capi.md](docs/capi.md) | `stury-c` C99/C++11 ABI (`STURY_ABI_VERSION == 1`, 94 functions) and zero-copy Arrow C Data/Stream |
| [docs/architecture.md](docs/architecture.md) | Layered architecture, SIMD tiers, columnar engine, and module DAG |
| [docs/benchmarks.md](docs/benchmarks.md) | Full 85-case CLI & library peer scorecards and reproduction steps |
| [STABILITY.md](STABILITY.md) | Stability policy for CLI, Rust facade, C ABI, and `.sty`/`.dbsty/` wire formats |
| [CHANGELOG.md](CHANGELOG.md) | Release notes and `0.5.x -> 0.6.0` rewrite summary |

## Development

Building from source requires Rust `1.89.0+` (edition 2024). See [CONTRIBUTING.md](CONTRIBUTING.md) for workflow details.

```sh
make check           # fmt + workspace tests + clippy -D warnings
make gate            # full gate: fmt, all tests, 15 clippy slices, rustdoc, fuzz clippy, 14 Wasm targets, MSRV 1.89
cargo build --profile release-cli --bin stury   # optimized standalone CLI binary
```

<details>
<summary>More development targets</summary>

```sh
make wasm            # 14 wasm32-unknown-unknown / +simd128 / wasm32-wasip1 checks + wasmtime
make msrv            # 7 Rust 1.89.0 MSRV compilation slices
make miri            # Miri Stacked Borrows + Tree Borrows strict-provenance checks
make asan            # AddressSanitizer suite
make fuzz-smoke      # 24 libFuzzer targets smoke sweep
cargo run --release --manifest-path bench/Cargo.toml -- lib --quick   # peer library benchmarks
```

</details>

## License

MIT. See [LICENSE](LICENSE), [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), and [SECURITY.md](SECURITY.md).
