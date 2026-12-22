<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="playground/header.png">
    <source media="(prefers-color-scheme: light)" srcset="playground/header-light.png">
    <img alt="stury" src="playground/header-light.png" height="60">
  </picture>
</h1>

[![CI](https://github.com/filip-41/stury/actions/workflows/ci.yml/badge.svg)](https://github.com/filip-41/stury/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/filip-41/stury)](https://github.com/filip-41/stury/releases)
[![PyPI](https://img.shields.io/pypi/v/stury)](https://pypi.org/project/stury/)
[![Playground](https://img.shields.io/badge/playground-try%20in%20browser-3a56d4)](https://filip-41.github.io/stury/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

**One fast native CLI and library for all your structured data.**
Query, losslessly edit, validate, diff, merge, and convert JSON, YAML, TOML, XML, CSV, Parquet, and more — using `jq`, SQL, JSONPath, XPath, CSS, [`sq`](docs/sq/README.md), or inline [`~peg`](docs/sq/peg.md) grammars, mixed in a single query.

Try it in the [browser playground](https://filip-41.github.io/stury/) (the real CLI compiled to WebAssembly, running locally in your tab). Sample inputs below live in [docs/demo/files](docs/demo/files).

![Validating YAML against a schema, fixing it losslessly with jq while keeping comments, and joining it with CSV in SQL](docs/demo/intro.gif)

<details>
<summary>Inputs and commands</summary>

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
services.yaml:11:16: expected integer at /services/2/replicas
      replicas: "4"      # scaled by hand
                 ^
$ stury edit '.services[].replicas |= tonumber' services.yaml > fixed.yaml
$ diff -U 1 services.yaml fixed.yaml
--- services.yaml
+++ fixed.yaml
@@ -10,2 +10,2 @@
     team: data
-    replicas: "4"      # scaled by hand
+    replicas: 4      # scaled by hand
$ stury --sql --to table "SELECT o.owner, COUNT(*) AS services, SUM(s.replicas) AS replicas
    FROM ~jq('.services[]') AS s JOIN 'owners.csv' AS o ON o.team = s.team
    GROUP BY o.owner ORDER BY replicas DESC" fixed.yaml
owner  services  replicas
-----  --------  --------
ada           2         5
grace         1         4
```

</details>

## At a glance

| Capability | Summary | Jump to |
| --- | --- | --- |
| **16 formats + `.bstury`** | JSON, YAML, TOML, HCL, INI, dotenv, Java `.properties`, Lua, XML, HTML, CSV/TSV, CBOR, MessagePack, Arrow, Parquet, XLSX/ODS, and `.bstury` | [Formats](#formats) |
| **7 composable query grammars** | Mix `jq`, SQL, [`sq`](docs/sq/README.md), JSONPath, XPath, CSS, and inline [`~peg`](docs/sq/peg.md) in one query | [Query & mix](#query-across-formats-and-mix-languages-in-one-query) |
| **Lossless editing & 3-way merge** | Splices only changed bytes, leaving comments, formatting, and untouched Excel formulas alone; structural 3-way `stury merge` with Git driver support | [Edit & merge](#edit-configs-html-and-spreadsheets-without-wrecking-formatting) |
| **Validation, diff & CI** | JSON Schema (4–2020-12), SQL DDL, XSD/DTD, `sq` rules, baselines, redaction, and SARIF | [CI & schemas](#catch-bad-configs-and-breaking-schema-changes-in-ci) |
| **Streams, stores & scale** | Streaming validation, partial scans, auto-threading, `--skip-bad`, `--repl`, `stury serve`, and indexed `stury db` filestores | [Logs & streams](#triage-broken-logs-and-process-large-streams-across-cores) |
| **Embeddable library** | Modular Odin packages, C99/C++11 `libstury` ABI (Arrow C Data/Stream, partial streaming, filestore), and WebAssembly / WASI | [Library & C ABI](#library-c-abi-and-webassembly) |

## Install

Prebuilt binaries for macOS 15+, Linux (glibc 2.35+ and static `musl`), and Windows:

```sh
brew install filip-41/tap/stury     # macOS and Linux (includes man page)
uv tool install stury               # or: pipx install stury (prebuilt CLI wheel)
uvx stury '.version' package.json   # run once without installing
```

Containers (`docker run --rm -i ghcr.io/filip-41/stury`), Nix (`nix run github:filip-41/stury`), and Linux/Windows release archives (`.deb`, `.rpm`, `.apk`, static `musl`, Windows zips) are on [GitHub Releases](https://github.com/filip-41/stury/releases). See [docs/install.md](docs/install.md) for all install options.

By default, `stury` runs jq 1.8.2-compatible filters across every format, with strict RFC 8259 JSON parsing and exact 64-bit integers ([details](#differences-from-jq-182)).

---

## Use cases

### Query across formats and mix languages in one query

Reach for the query language that fits the data — `jq`, stateless SQL (joins, window functions, `WITH RECURSIVE`, `PIVOT`), RFC 9535 JSONPath, W3C XPath 1.0, CSS selectors, or [`sq`](docs/sq/README.md) — or mix them in a single expression with `~jq(...)`, `~sql(...)`, `~jsonpath(...)`, `~xpath(...)`, `~css(...)`, and `~sq{...}`. When a custom config or log file doesn't match a standard format, parse it inline with a [`~peg{...}`](docs/sq/peg.md) grammar inside `sq`.

<details>
<summary>Examples: SQL inside jq, CSS with source locations, sq with YAML comments, and inline <code>~peg</code></summary>

Aggregate a CSV with SQL and format the output in `jq`, or extract HTML attributes with exact `file:line:col` locations:

```console
$ stury -s -r --infer '~sql("SELECT country, SUM(population) AS pop FROM input GROUP BY country ORDER BY pop DESC") | "\(.country): \(.pop)"' cities.csv
NO: 995000
SE: 984000
$ stury --where --css 'a.story attr{href}' page.html
page.html:4:30: "/a"
page.html:5:30: "/b"
```

Query YAML alongside its inline comments in [`sq`](docs/sq/README.md), or parse an ad-hoc block config into typed JSON with [`~peg`](docs/sq/peg.md):

```console
$ stury --sq -c 'for s in input.services where s.team == "core" { yield { s.name, note: first(s.name.@comment_inline) ?? null } }' services.yaml
{"name":"api","note":null}
{"name":"web","note":"behind the CDN"}
$ echo 'server { listen 8080; upstream api:9000; }' \
  | stury -R -s -c --sq '
      let g = ~peg{
        %skip := [ \t\r\n]+
        block <- { name: ident, "{" rules: @[ stmt* ] "}" } !.
        stmt  <- { key: ident, val: ([0-9]+ :int / [^\s;]+), ";" }
        ident := [a-z_]+
      };
      parse(raw(input), g)
    '
{"name":"server","rules":[{"key":"listen","val":8080},{"key":"upstream","val":"api:9000"}]}
```

Pass `--infer` to type numeric and boolean CSV cells, and `--where` or `--path-out` to emit source locations across any query language. Embedded paren forms take a quoted expression; brace forms (`~sq{...}`, `~peg{...}`) take a raw body.

</details>

### Edit configs, HTML, and spreadsheets without wrecking formatting

Update values in YAML, TOML, JSONC, HCL, INI, HTML, or Markdown frontmatter while copying every untouched byte verbatim — comments, indentation, key order, quotes, and unclosed HTML tags stay untouched, and layout-breaking edits are refused unless `--reflow` is set. On XLSX and ODS spreadsheets, surgical edits keep untouched formulas and styles intact. `stury merge` applies the same lossless approach to syntax- and schema-aware 3-way merges across JSON, YAML (including multi-doc Kubernetes manifests), TOML, XML, HCL, INI, dotenv, CBOR, and MessagePack — merging non-conflicting sibling edits, falling back cleanly to `diff3` on unparseable input or duplicate keys, and plugging straight into Git via `stury merge --install-git` ([details](docs/cli.md#merge)).

<details>
<summary>Examples: editing TOML with <code>--sq</code>, HTML attributes with CSS selectors, and 3-way <code>stury merge</code></summary>

Update a port and insert a sibling key in TOML without touching comments or timestamps, or rewrite an HTML `href` while leaving unclosed `<li>` tags alone:

```console
$ stury edit --sq 'set input.server.port = 9090; insert tls = true after input.server.port' server.toml
[server]
host = "a.example" # primary
port = 9090
tls = true
started = 2026-11-12T09:00:00Z
$ stury edit '(css("a.ad") | .&href) = "/sale"' page.html     # .&href targets the href attribute
<!doctype html>
<title>News</title>
<ul>
  <li><a class="story" href="/a">First</a>
  <li><a class="story" href="/b">Second</a>
  <li><a class="ad" href="/sale">Buy</a>
</ul>
```

Edits work with `jq` update filters, `--sq` update blocks (`set`, `drop`, `rename`, `insert`, `move`, `append`, `prepend`, `merge`), RFC 6902 `--patch`, and RFC 7396 `--merge-patch`. Target spreadsheet regions via `path#Sheet`, `#table:Name`, or `#A1:D10`. Pass `-i` for atomic in-place writes, `--diff` to preview, or `--check` in CI.

For 3-way structural merges (with keyed arrays, post-merge schema validation, and Git merge driver setup):

```console
$ stury merge --key services=name --schema service.schema.json base.yaml ours.yaml theirs.yaml
$ stury merge --install-git    # prints ~/.gitconfig and .gitattributes snippets
```

</details>

### Catch bad configs and breaking schema changes in CI

Validate any format with `file:line:col` diagnostics against JSON Schema (Drafts 4–2020-12; 100% pass rate on required and format suites — [docs/schema-conformance.md](docs/schema-conformance.md)), SQL `CREATE TABLE` DDL, XML XSD/DTD, strict RFC 8785 Canonical JSON (`--canonical-jcs`), or declarative `sq` rules — and check schema compatibility before a breaking change lands.

<details>
<summary>Examples: declarative rules, static filter checks, compatibility diffs, and <code>stury.toml</code></summary>

Enforce custom assertions on TOML, catch a typo in a `jq` filter statically against a schema, and check whether a schema revision breaks existing payloads:

```console
$ stury check --sq '
    assert on input.server.port: input.server.port < 1024 else "privileged port expected"
    warn on input.server.host: not ends_with(input.server.host, ".example") else "placeholder host"
  ' server.toml
server.toml:3:8: error: privileged port expected (at /server/port)
server.toml:2:8: warning: placeholder host (at /server/host)
$ stury check --filter '.nmae' --schema user.schema.json      # static filter check (no input file needed)
stury: filter error: unknown property "nmae" at .nmae; did you mean "name"?
$ stury schema diff --compat backward v1.schema.json v2.schema.json
.id  minimum: 0 -> 1  Narrows
backward: No, {"id":0} passes old and fails new
forward: Yes
```

Configure repo-wide rules, baselines, and secret redaction in `stury.toml` (`stury config --check`, `stury config schema`), emit `--report github|gitlab|sarif|junit|json` (exit codes: `0` clean, `1` findings, `5` syntax error, `2` usage), or wire in the [GitHub Action](action.yml) and [pre-commit hooks](.pre-commit-hooks.yaml):

```toml
# stury.toml
[check]
baseline = ".stury-baseline.json"
redact = ["/db/password"]

[[rules]]
files = ["deploy/*.yaml"]
schema = "schemas/deploy.schema.json"
```

`stury schema` also infers schemas (`infer`), generates test fixtures (`sample`), and emits Odin structs (`odin`). `stury diff` compares any two formats by value, shape (`--shape`), or metadata facts (`--facts`), supports `--ignore-path`, and emits RFC 6902 patches with `move` detection (`--emit-patch`).

</details>

### Convert formats without losing metadata

Convert between config, markup, and columnar formats while carrying comments, tags, attributes, namespaces, dates, and styles wherever the target format supports them — or pack documents into [`.bstury`](docs/native.md) for a compact binary container that round-trips values, provenance, and supported facts (semantic + fact round-trip, without embedding raw source bytes).

<details>
<summary>Examples: TOML to YAML with comments, CSV to Parquet, and <code>.bstury</code> + <code>inspect</code></summary>

Convert TOML to YAML keeping inline comments and native timestamps, or pipe CSV through Parquet and filter directly:

```console
$ stury --to yaml . server.toml
server:
  host: "a.example" # primary
  port: 8080
  started: !!timestamp 2026-11-12T09:00:00Z
$ stury fmt --infer --to parquet cities.csv | stury --from parquet -c 'select(.country == "NO")'
{"city":"Oslo","country":"NO","population":709000}
{"city":"Bergen","country":"NO","population":286000}
```

Pack any document or multi-document stream into [`.bstury`](docs/native.md) (tree or columnar streams, optional per-stream Zstd, CRC-32 checksums, O(1) multi-doc directory, zero-copy borrow), inspect its metadata, and convert back to its original format:

```console
$ stury fmt server.toml -o server.bstury --compress zstd
$ stury inspect server.bstury | stury -c '{format, origin_format, node_count, facts}'
{"format":"bstury","origin_format":"toml","node_count":9,"facts":["comment_inline","tag","style"]}
$ stury fmt server.bstury
[server]
host = "a.example" # primary
port = 8080
started = 2026-11-12T09:00:00Z
```

Use `fmt --facts` or `diff --facts` to report dropped or changed metadata. `stury inspect` summarizes schema, sheets, columns, row counts, and facts for any format (without full decode on Parquet, Arrow, XLSX, ODS, `.bstury`, and CSV/TSV).

</details>

### Triage broken logs and process large streams across cores

Keep pipelines moving past malformed records with `--skip-bad` and `--quarantine`, run across directory trees with `--each`, and let multi-record and multi-file workloads scale across CPU cores automatically with transparent decompression (`.gz`, `.zst`, `.bz2`, `.xz`, `.lz4`).

<details>
<summary>Examples: quarantining bad records, partial scan plans, multi-file runs, REPL &amp; daemon mode</summary>

Quarantine broken NDJSON lines while extracting valid records, inspect how the planner skips unread fields with `--explain`, and query across a directory of configs:

```console
$ stury --skip-bad --quarantine /tmp/bad.ndjson -c '.id' events.ndjson
1
stury: ignoring parse error: events.ndjson:2:19: Unfinished input
  {"id": 2, "ms": 34
                    ^
3
stury: 1 bad record skipped
$ stury --explain 'select(.ms >= 100) | .url' access.ndjson
format: JSON (json), framing: lines
source main: partial [.url, .ms]
route: records_serial (hint=none, parallel=no, facts=no, origins=no)
why: framed input iterates record by record
because: no multi-thread worker pool supplied
because: partial demand scans only needed paths
"https://shop.example/cart?item=3"
"https://shop.example/cart?item=9"
$ stury --each -c '{image, replicas}' project/deploy/*.yaml
project/deploy/web.yaml:{"image":"web:1.4","replicas":3}
project/deploy/worker.yaml:{"image":"worker:2.0","replicas":0}
```

Multi-record inputs (NDJSON, CSV, Parquet RowGroups, large arrays) and multi-file runs parallelize automatically with deterministic output order (`--threads N` overrides). Compressed inputs (`.gz`, `.zst` with optional `--zstd-dict`, `.zlib`, `.lz4`, `.bz2`, `.xz`) decompress on the fly within `--max-memory` (256 MiB default); `--compress gz|zst|lz4|auto` compresses output, and `--encoding` transcodes UTF-16, UTF-32, Latin-1, and Windows-1252.

For interactive and long-running workflows, `--repl` opens an interactive prompt (`:mode`, `:explain`, `:analyze`), `--follow` tails growing files, `stury serve --socket PATH` / `--stdio` keeps compiled filters, schemas, and parsed documents warm over a Unix socket, Windows named pipe, or stdio, and `stury db` maintains a directory-backed indexed multi-format filestore (`.stdb/`) with incremental directory `sync`/`export`, lossless edits, equality hash indexes accelerating SQL/`sq` joins, and store-wide UTF-8 trigram fuzzy `search` ([details](docs/cli.md#db)). Cap untrusted inputs with `--max-memory`, `--max-depth`, `--max-nodes`, and `--max-steps`.

</details>

---

## Formats

All 16 data formats plus `.bstury` support strict `validate`, DOM `build`, `write`, `inspect`, and typed Odin `unmarshal`/`marshal`. Each lives in its own Odin package so you can import just what you need, or dispatch dynamically through `stury:stury`. Output-only renderers: `--to table` and `--to markdown`.

<details>
<summary>Full format matrix (16 data formats + native <code>.bstury</code>)</summary>

| Format (`package`) | Specs (`--from` / `--to`) | Facts | Edit | Scan / Parallel |
| --- | --- | --- | --- | --- |
| JSON (`stury:formats/json`) | `json` (`ndjson`, `json-seq`, `json:jcs`), `jsonc`, `json5` | Comments (`jsonc`, `json5`) | Lossless | Partial scan; parallel lines, seq, arrays |
| YAML (`stury:formats/yaml`) | `yaml` (1.2; `--yaml-schema 1.1`), `yaml:merge` | Comments, tags, anchors, aliases, styles, directives | Lossless (multi-doc, frontmatter) | Partial scan; multi-doc stream |
| TOML (`stury:formats/toml`) | `toml` (1.1), `toml1.0` | Comments, tags (dates/times), styles | Lossless (frontmatter) | Full doc |
| dotenv (`stury:formats/dotenv`) | `dotenv` (`env`) | Comments, styles | Lossless | Partial scan |
| Java Properties (`stury:formats/properties`) | `properties` (`props`, `java-properties`) | Comments (`#`/`!`), styles | Lossless | Partial scan |
| Lua (`stury:formats/lua`) | `lua` (`lua5.4`, `lua-config`) | Comments (`--`/`--[=[...]=]`), styles | Lossless (in-place / `--reflow`) | Partial scan |
| INI (`stury:formats/ini`) | `ini` (`cfg`) | Comments, styles | Lossless | Partial scan |
| HCL (`stury:formats/hcl`) | `hcl` (`tf`, `tfvars`, `hcl2`) | Comments, styles, templates | Lossless | Partial scan |
| XML (`stury:formats/xml`) | `xml` (1.0) | Comments, attributes, namespaces, PIs, doctype, directives | Lossless | Partial scan; parallel validate |
| HTML (`stury:formats/html`) | `html` (HTML5), `html:fragment` | Comments, attributes, namespaces, PIs, doctype | Lossless (+ streaming rewriter) | Full doc |
| DSV (`stury:formats/dsv`) | `csv`, `tsv`, `plain` | Comments (`--comment`) | Lossless | Partial scan; parallel rows |
| CBOR (`stury:formats/cbor`) | `cbor`, `cbor:preferred`, `cbor:deterministic`, `cbor:length_first` | Numeric tags (`tag_number`) | Lossless (multi-doc) | Partial scan; parallel arrays, multi-doc |
| MessagePack (`stury:formats/msgpack`) | `msgpack`, `msgpack:compact` | Ext tags (`tag`, `tag_number`) | Lossless (multi-doc) | Partial scan; multi-doc |
| Arrow IPC (`stury:formats/arrow`) | `arrow` (file), `arrow:stream` | None | Rewrite only | Column-pruned scan; parallel batches |
| Parquet (`stury:formats/parquet`) | `parquet` | Key-value metadata | Rewrite only | Column-pruned scan; parallel RowGroups |
| Spreadsheets (`stury:formats/sheet`) | `xlsx`, `xlsm`, `ods` (`path#Sheet`, `#table:Name`, `#A1:D10`, `#name:Name`) | Formulas, comments, links, styles, merges, hidden flags | Surgical (values/rows/cols) or rewrite | Row scan |
| Native `.bstury` (`stury:formats/bstury`) | `bstury` (`.bstury`, `--compress zstd`) | Semantic + fact round-trip across formats | Lossless (multi-doc) | O(1) multi-doc directory; zero-copy borrow |

</details>

---

## Performance

`stury` skips work your command doesn't need: validation builds no DOM (using zero heap allocations and bounded stack scratch for JSON, DSV, CBOR, and MessagePack), selective queries scan only referenced paths or columns, and `stury edit` copies untouched byte ranges directly. ARM64 NEON and x86-64 AVX2 kernels (over an x86-64-v2 baseline) pair with automatic multi-core scaling.

CLI highlights from the 102-case corpus (`stury 0.4.4`, `hyperfine`, warm cache, single Apple M5 Max, 0-diff parity; peers at `1T` except `duckdb` default-threaded — `jq 1.8.2`, `jaq 3.0.0`, `gojq 0.12.19`, `duckdb 1.5.3`, `dasel 3.10.1`, `yq 4.53.2`, `xmllint`):

| Workload | Input | `stury` `1T` | `stury` `auto` | Peer tools |
| --- | --- | ---: | ---: | --- |
| Extract field from NDJSON logs (`showcase_ndjson_33m_raw`) | 32 MiB | 31.4 ms | 5.9 ms | `jaq` 239 ms · `jq` 258 ms · `gojq` 439 ms |
| Pick 3 keys from wide JSON (342k keys, `projection_direct`) | 8.0 MiB | 4.5 ms | 4.5 ms | `jaq` 39.4 ms · `gojq` 79.4 ms · `jq` 81.5 ms |
| SQL `GROUP BY` over CSV (243k rows) | 16 MiB | 25.5 ms | 5.4 ms | `duckdb` 90.7 ms |
| Filter Parquet rows (`qty >= 9500`, 243k rows) | 243k rows | 10.3 ms | 6.0 ms | `duckdb` 13.0 ms |
| Query YAML (`logs.yaml`) | 7.9 MiB | 16.7 ms | 16.3 ms | `dasel` 359 ms |
| Query HCL2 Terraform (`infra.tf`, 2k resources) | 610 KiB | 3.4 ms | 3.4 ms | `yq` 81.1 ms |
| Lossless edit (`logs.toml`) | 8.7 MiB | 18.6 ms | 17.9 ms | `dasel` 402 ms |
| Validate XML against XSD (`logs.xml`) | 11.3 MiB | 25.8 ms | 26.4 ms | `xmllint --schema` 77.9 ms |

**Where other tools are faster:** DuckDB leads single-threaded analytical Parquet `GROUP BY` (`12.8` vs `23.7 ms` `1T`; `stury auto` leads at `9.2 ms`), `simdjson` leads on AVX-512 x86-64 CPUs, non-validating XML parsers (`pugixml`, `quick-xml`) skip spec checks, and `html5ever`/`lexbor` lead HTML serialization. Full 102-case CLI figures, 0.3.0 in-process library tables, caveats (`.bstury`, x86-64 CI runs, startup), and reproduction steps are in [docs/benchmarks.md](docs/benchmarks.md).

**Testing:** `stury` is verified against the jq 1.8.2 test suite, the JSON-Schema-Test-Suite (100% pass rate on required and format suites — [docs/schema-conformance.md](docs/schema-conformance.md)), fuzz harnesses (`make fuzz-smoke`), and AddressSanitizer, ThreadSanitizer, deep-stack, and bounded-RSS gates (`make test-gates`).

---

## Library, C ABI, and WebAssembly

`stury` is written in Odin and is pre-1.0 (`0.x`), so the Odin API and C ABI may still change before `1.0.0` ([STABILITY.md](STABILITY.md)). The library holds no mutable global state: built documents are immutable and safe to share across threads, independent arenas and overlays run concurrently without locks, and allocators, budgets, and thread pools are always passed explicitly.

Clone the repository and pass `-collection:stury=vendor/stury/src`. Import a single format package (such as `stury:formats/json`) so the linker dead-strips the rest, or import `stury:stury` for dynamic dispatch across all formats and query engines ([docs/guide.md](docs/guide.md)).

<details>
<summary><b>Odin (dead-stripped single format: <code>stury:formats/json</code>)</b></summary>

```odin
package main

import "core:fmt"
import "stury:formats/json"

Service :: struct {
	name:     string `json:"name"`,
	replicas: i64    `json:"replicas"`,
}

main :: proc() {
	src := transmute([]u8)string(`{"name":"api","replicas":3}`)

	// Streaming validation: no DOM, zero heap allocations.
	if err := json.validate(src, .Json); err != nil {
		buf: [256]u8
		fmt.eprintln(json.error_message(buf[:], err, src, json.as(.Json)))
		return
	}

	// Single-pass typed decode directly into an Odin struct (no DOM).
	svc: Service
	if err := json.unmarshal(src, &svc, .Json); err != nil {
		fmt.eprintln(err)
		return
	}
	defer delete(svc.name)

	svc.replicas += 1
	if out, werr := json.marshal(&svc); werr == nil {
		defer delete(out)
		fmt.println(string(out))
	}
}
```

See [docs/guide.md](docs/guide.md) for cross-format `stury:stury` dispatch, lossless overlays, and query/schema APIs.

</details>

<details>
<summary><b>C99 / C++11 / Python <code>ctypes</code> (<code>libstury</code>) and WebAssembly</b></summary>

`src/capi/stury.h` exposes a C99/C11/C++11 ABI with caller-owned arenas covering validation, conversion, lossless overlays, JSON Schema / DDL / XSD / DTD, jq/JSONPath/SQL/XPath/`sq` queries, streaming HTML rewriting (`lol_html`-style), Zstandard compression, Apache Arrow C Data / C Stream Interface export and import, incremental partial-document streaming (`stury_partial_*`), and indexed multi-format filestore handles (`stury_store_*`). Build the static archive (`make build-capi-static`) or shared library (`make build-capi-shared`) and link directly; Python uses `ctypes` against `libstury` ([docs/capi.md](docs/capi.md)):

```sh
make build-capi-static
cc -std=c99 -Isrc main.c build/capi/libstury.a -pthread -o demo   # add -lm -ldl on Linux
```

```c
#include "capi/stury.h"
#include <stdio.h>
#include <string.h>

int main(void) {
    stury_arena_t *a = stury_arena_new();
    const char *toml = "[server]\nport = 8080\n";
    stury_doc_t *doc = NULL;
    uint8_t *json = NULL;
    size_t json_len = 0;

    stury_err_t err = stury_build(
        a, (const uint8_t *)toml, strlen(toml),
        STURY_FORMAT_TOML_1_1, NULL, &doc
    );
    if (err.code == STURY_OK) {
        err = stury_write(a, doc, STURY_FORMAT_JSON, NULL, &json, &json_len, NULL);
        stury_doc_free(doc);
    }
    if (err.code != STURY_OK) {
        fprintf(stderr, "stury: %s\n", err.message);
        stury_arena_free(a);
        return 1;
    }
    printf("%.*s\n", (int)json_len, (const char *)json);
    stury_arena_free(a);
    return 0;
}
```

Core and format packages compile to freestanding `wasm32` with SIMD128 (`make test-wasm`) for browser or edge embedding, and `make playground` builds the full CLI for `wasi_wasm32` alongside the static site in [playground/](playground/README.md).

</details>

---

## Differences from jq 1.8.2

jq 1.8.2's answers, messages, and exit codes are the baseline ([src/lang/jq/divergences.tsv](src/lang/jq/divergences.tsv), [docs/cli.md](docs/cli.md#differences-from-jq-182)):

<details>
<summary>Summary of intentional differences</summary>

- **Strict RFC 8259 JSON by default:** leading zeros (`01`), `NaN`/`Infinity`, all lone UTF-16 surrogates, and invalid UTF-8 fail. Pass `--non-finite` for `NaN`/`Infinity`, `--from jsonc` for comments and trailing commas, or `--from json5` for JSON5 1.0.0.
- **Exact 64-bit integers** beyond `2^53`; other numbers are IEEE 754 doubles (no `decNumber`, so `have_decnum` and `have_literal_numbers` are `false` and filter float literals normalize while document input numbers preserve raw text).
- **Native byte strings** from CBOR, MessagePack, and YAML `!!binary` have type `bytes` and print as base64 in JSON.
- `--argfile` and jq's internal test/debug flags are omitted.

</details>

---

## Documentation

| Page | Covers |
| --- | --- |
| [docs/install.md](docs/install.md) | Package managers, containers, CI integrations, and building from source |
| [docs/cli.md](docs/cli.md) | CLI options, subcommands (`stury help [subcommand]`), formats, facts, `stury.toml`, `serve`, and differences from jq |
| [docs/sq/README.md](docs/sq/README.md) | `sq` query, lossless `update`, `shape`, and declarative `check` language guide |
| [docs/sq/peg.md](docs/sq/peg.md) | Inline `~peg` grammars for custom configs, diffs, and multi-line logs |
| [docs/native.md](docs/native.md) | Native `.bstury` binary container, `.stdb/` (`stury db`) wire format specification, and `sq` overview |
| [docs/stury.1](docs/stury.1) | Unix manual page (`man ./docs/stury.1`) |
| [docs/schema-conformance.md](docs/schema-conformance.md) | JSON-Schema-Test-Suite pass matrix (Drafts 4 to 2020-12) |
| [docs/guide.md](docs/guide.md) | Odin library packages and APIs |
| [docs/capi.md](docs/capi.md) | `libstury` C99/C11/C++11 ABI and Python `ctypes` |
| [docs/architecture.md](docs/architecture.md) | Layered design and package layout |
| [docs/benchmarks.md](docs/benchmarks.md) | Full 102-case benchmark figures, methodology, and where peers win |
| [STABILITY.md](STABILITY.md) | Pre-1.0 compatibility policy for CLI, C ABI, and Odin packages |
| [CHANGELOG.md](CHANGELOG.md) | Release history |

## Development

Building from source requires Odin `dev-2026-12-bf8d7f893` on LLVM 22 (`ODIN=/path/to/odin` when not on `PATH`). See [CONTRIBUTING.md](CONTRIBUTING.md) for workflow details and run `make help` for all targets.

```sh
make build-cli       # build build/stury (-o:speed)
make check           # fast compile/check edit loop
make test            # full test suite (including conformance suites)
```

<details>
<summary>More development targets</summary>

```sh
make lint            # layer rules, multi-target vet, x86 tiers, Wasm
make test-capi       # build libstury and run C/C++/Python/ASan smoke tests
make test-gates      # bounded-RSS, deep-stack, and oracle invariant gates
make playground      # browser playground site at build/playground
make bench-ab        # A/B affected probes across HEAD vs worktree
```

</details>

## License

MIT. See [LICENSE](LICENSE), [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES), and [SECURITY.md](SECURITY.md).
