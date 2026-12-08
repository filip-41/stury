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

`stury` is a jq-compatible CLI and library for JSON, YAML, TOML, XML, HTML, CSV, CBOR, MessagePack, Arrow, Parquet, Excel, and ODS. It runs jq, SQL, JSONPath, XPath, and CSS queries across formats, inspects columnar/spreadsheet metadata (`stury inspect`), edits files in place without disturbing comments or formatting, and checks data against JSON Schema, SQL DDL, and XSD.

Try it in the [browser playground](https://filip-41.github.io/stury/) (the real CLI compiled to WebAssembly, running locally in your tab). Every sample file used below lives in [docs/demo/files](docs/demo/files).

![Checking a YAML file against a schema, fixing it without losing comments, and joining it with CSV in SQL](docs/demo/intro.gif)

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
$ diff services.yaml fixed.yaml
11c11
<     replicas: "4"      # scaled by hand
---
>     replicas: 4      # scaled by hand
$ stury --sql --to markdown "SELECT o.owner, COUNT(*) AS services, SUM(s.replicas) AS replicas
    FROM ~jq('.services[]') AS s JOIN 'owners.csv' AS o ON o.team = s.team
    GROUP BY o.owner ORDER BY replicas DESC" fixed.yaml
| owner | services | replicas |
| ----- | -------: | -------: |
| ada   |        2 |        5 |
| grace |        1 |        4 |
```

</details>

---

## Install

Prebuilt binaries for macOS 15+, Linux (glibc 2.35+), and Windows:

```sh
brew install filip-41/tap/stury     # macOS and Linux (includes man page)
uv tool install stury               # or: pipx install stury
uvx stury '.version' package.json   # run once without installing
```

Release archives (`darwin`/`linux` `amd64`/`arm64`, `windows-amd64`) are on [GitHub Releases](https://github.com/filip-41/stury/releases). Shell completions: `stury completions bash|zsh|fish`. To build from source, install [Odin](https://odin-lang.org/docs/install/) `dev-2026-12` on LLVM 22 and run `make build-cli`.

---

## Using stury

### Query and convert across formats

Run jq, stateless `--sql` (including window functions `OVER()`, `WITH RECURSIVE`, correlated subqueries, `PIVOT`/`UNPIVOT`, and `DESCRIBE`/`SUMMARIZE`), RFC 9535 `--jsonpath`, W3C XPath 1.0 (`--xpath`), or `--css` (`pup` display specifiers like `json{}`, `text{}`, `attr{href}`, `html{}`) on any format, and compose them with `~jq(...)`, `~sql(...)`, `~jsonpath(...)`, `~css(...)`, and `~xpath(...)`. Conversions carry comments, tags, and datetimes wherever the target format supports them (`--facts` lists anything dropped; `--root NAME` wraps arbitrary values or streams into valid XML, `--xinclude` expands sandboxed XIncludes, and `--to parquet` supports nested structs and lists).

![Querying CSV with SQL, converting TOML to YAML with comments intact, and round-tripping through Parquet](docs/demo/formats.gif)

<details>
<summary>Inputs and commands (SQL, JSONPath, XML/HTML, Parquet, Excel)</summary>

```console
$ cat cities.csv
city,country,population
Oslo,NO,709000
Stockholm,SE,984000
Bergen,NO,286000
$ stury --infer --sql --to markdown "SELECT country, COUNT(*) AS cities, SUM(population) AS pop
    FROM input GROUP BY country ORDER BY pop DESC" cities.csv
| country | cities |    pop |
| ------- | -----: | -----: |
| NO      |      2 | 995000 |
| SE      |      1 | 984000 |
$ cat server.toml
[server]
host = "a.example" # primary
port = 8080
started = 2026-11-12T09:00:00Z
$ stury --to yaml . server.toml
server:
  host: "a.example" # primary
  port: 8080
  started: !!timestamp 2026-11-12T09:00:00Z
$ stury fmt --infer --to parquet cities.csv | stury --from parquet -c 'select(.country == "NO")'
{"city":"Oslo","country":"NO","population":709000}
{"city":"Bergen","country":"NO","population":286000}
```

More query and conversion patterns:

```console
$ cat feed.xml
<feed xmlns="http://www.w3.org/2005/Atom"><entry id="7"><title>Hi</title></entry></feed>
$ stury -c '.feed.entry | {id: .&id, ns: .@namespace, title}' feed.xml
{"id":"7","ns":"http://www.w3.org/2005/Atom","title":"Hi"}
$ stury --jsonpath -r '$.feed.entry.title' feed.xml
Hi
$ cat page.html
<!doctype html>
<title>News</title>
<ul>
  <li><a class="story" href="/a">First</a>
  <li><a class="story" href="/b">Second</a>
  <li><a class="ad" href="/x">Buy</a>
</ul>
$ stury --where 'css("a.story") | .&href' page.html
page.html:4:30: "/a"
page.html:5:30: "/b"
$ stury --with o=owners.csv -c '.services[] | hash_join($o; .team; .team) | {name: .[0].name, owner: .[1].owner}' services.yaml
{"name":"api","owner":"ada"}
{"name":"web","owner":"ada"}
{"name":"worker","owner":"grace"}
```

</details>

### Edit configs and HTML without losing comments

`stury edit` writes back only the values your filter (or `--patch` / `--merge-patch`) changed and copies every untouched byte verbatim. Comments, indentation, key order, and unclosed HTML tags stay as written. Use `-i` to edit in place, `--diff` to preview, or `--check` in CI.

![Editing YAML and HTML while preserving comments, spacing, and unclosed tags](docs/demo/edit.gif)

<details>
<summary>Inputs and commands (YAML, JSONC, HTML, patches, fmt)</summary>

```console
$ cat deploy.yaml
# web servers
replicas: 3 # scaled by hand
image: web:1.4
ports: [80, 443]
$ stury edit '.replicas = 5 | .ports += [8443]' deploy.yaml
# web servers
replicas: 5 # scaled by hand
image: web:1.4
ports: [80, 443, 8443]
$ cat config.jsonc
{
  // the port the server listens on
  "port": 8080,
  "hosts": ["a", "b"]
}
$ stury edit '.port = 9090 | .hosts += ["c"]' config.jsonc
{
  // the port the server listens on
  "port": 9090,
  "hosts": ["a", "b", "c"]
}
$ stury edit '(css("a.ad") | .&href) = "/sale"' page.html
<!doctype html>
<title>News</title>
<ul>
  <li><a class="story" href="/a">First</a>
  <li><a class="story" href="/b">Second</a>
  <li><a class="ad" href="/sale">Buy</a>
</ul>
```

</details>

### Validate data, check filters, and catch breaking changes in CI

`stury check` validates any format against JSON Schema (drafts 4–2020-12), SQL `CREATE TABLE` DDL, or XML XSD/DTD. You can also statically check jq, SQL, and JSONPath filters against a schema before data exists (unknown-property checks apply to closed object schemas such as `"additionalProperties": false`, DDL, or XSD), generate fixtures (`schema sample`), infer schemas (`schema infer`), diff documents or inferred shapes (`diff --shape`), and prove backward/forward schema compatibility (`schema diff --compat`).

![Validating NDJSON against JSON Schema, catching a typo in a jq filter, and proving schema compatibility](docs/demo/schema.gif)

<details>
<summary>Inputs and commands (JSON Schema, SQL DDL, XSD, stury.toml, baselines, diff)</summary>

```console
$ cat users.ndjson
{"name": "ada", "age": 36}
{"name": "b", "age": -1}
{"age": "9"}
$ stury check --schema user.schema.json users.ndjson
users.ndjson:2:11: string must have at least 2 characters at /name
  {"name": "b", "age": -1}
            ^
users.ndjson:2:22: number must be at least 0 at /age
  {"name": "b", "age": -1}
                       ^
users.ndjson:3:1: missing required property "name" at /
  {"age": "9"}
  ^
users.ndjson:3:10: expected integer at /age
  {"age": "9"}
           ^
$ stury check --filter '.nmae' --schema user.schema.json
stury: filter error: unknown property "nmae" at .nmae; did you mean "name"?
$ cat v1.schema.json
{"properties": {"id": {"minimum": 0}}}
$ cat v2.schema.json
{"properties": {"id": {"minimum": 1}}}
$ stury schema diff --compat backward v1.schema.json v2.schema.json
.id  minimum: 0 -> 1  Narrows
backward: No, {"id":0} passes old and fails new
forward: Yes
```

Repo-wide rules (`stury.toml`), CI annotations (`--report github|gitlab|sarif|junit|problem`), `--redact`, and line-independent baselines:

```console
$ cd project
$ cat stury.toml
[[rules]]
files = ["deploy/*.yaml"]
schema = "schemas/deploy.schema.json"
$ cat deploy/worker.yaml
image: worker:2.0
replicas: 0 # paused
$ stury check --report github .
::error file=deploy/worker.yaml,line=2,col=11,title=schema.minimum::number must be at least 1 at /replicas
$ stury check --update-baseline .stury-baseline.json .
stury: baseline updated (1 entry)
$ stury check --baseline .stury-baseline.json .
stury: 1 baselined, 0 new
```

GitHub Action: [action.yml](action.yml). Pre-commit hooks: [.pre-commit-hooks.yaml](.pre-commit-hooks.yaml).

</details>

### Dirty logs, large streams, and multi-file runs

Input is strict by default. For messy logs, `--skip-bad` reports malformed records and keeps going while `--quarantine FILE` writes the bad records out as structured JSONL. `--explain` prints the scan plan, and `--each` runs across multiple files with filenames prefixed:

![Skipping and quarantining bad NDJSON records, explaining a partial scan plan, and querying across files](docs/demo/logs.gif)

<details>
<summary>Inputs and commands (--skip-bad, --quarantine, --explain, --each)</summary>

```console
$ cat events.ndjson
{"id": 1, "ms": 120}
{"id": 2, "ms": 34
{"id": 3, "ms": 340}
$ stury --skip-bad --quarantine /tmp/bad.ndjson -c '.id' events.ndjson
1
3
stury: ignoring parse error: events.ndjson:2:19: Unfinished input
  {"id": 2, "ms": 34
                    ^
stury: 1 bad record skipped
$ stury -c '{record, at, text}' /tmp/bad.ndjson
{"record":2,"at":"events.ndjson:2:19","text":"{\"id\": 2, \"ms\": 34"}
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

</details>

- Multi-record inputs (NDJSON, CSV, Parquet RowGroups, large arrays) and multi-file runs auto-scale across cores (`--threads N` overrides; output order is deterministic).
- `.gz`, `.zst` (including `--zstd-dict`), `.zlib`, `.lz4`, `.bz2`, and `.xz` inputs decompress on the fly (`--decompress`), `--compress gz|zst|lz4|auto` compresses output, and `--encoding` transcodes UTF-16/UTF-32/Latin-1/Windows-1252. `--follow` tails growing files, `--each` runs across directories/globs, `stury inspect` summarizes Parquet/Arrow/XLSX/ODS/CSV metadata, and `--explain` shows the query plan.
- Untrusted input can be bounded with `--max-memory`, `--max-depth`, `--max-nodes`, and `--max-steps`. `stury serve --socket PATH` keeps compiled filters and schemas warm over a local Unix socket.

---

## Formats

Every format below supports strict `validate`, DOM `build`, `write`, and typed Odin `unmarshal`/`marshal`. Each row corresponds to an independent Odin package you can import on its own (or access dynamically through `stury:stury`).

| Format (`package`) | Specs (`--from` / `--to`) | Facts | Edit | Scan / Parallel | `unmarshal` / `marshal` |
| --- | --- | --- | --- | --- | :---: |
| JSON (`stury:json`) | `json` (`ndjson`, `json-seq`), `jsonc`, `json5` | Comments (`jsonc`, `json5`) | Lossless | Partial scan; parallel lines, seq, arrays | ✓ |
| YAML (`stury:yaml`) | `yaml` (1.2; `--yaml-schema 1.1`), `yaml:merge` | Comments, tags, anchors, aliases, styles, directives | Lossless (multi-doc) | Partial scan; multi-doc stream | ✓ |
| TOML (`stury:toml`) | `toml` (1.1), `toml1.0` | Comments, tags (dates/times), styles | Lossless | Full doc | ✓ |
| XML (`stury:xml`) | `xml` (1.0) | Comments, attributes, namespaces, PIs, doctype, directives | Lossless | Partial scan | ✓ |
| HTML (`stury:html`) | `html` (HTML5), `html:fragment` | Comments, attributes, namespaces, PIs, doctype | Lossless | Full doc | ✓ |
| DSV (`stury:dsv`) | `csv`, `tsv`, `plain` | Comments (head/foot with `--comment`) | Lossless | Partial scan; parallel rows | ✓ |
| CBOR (`stury:cbor`) | `cbor`, `cbor:preferred`, `cbor:deterministic`, `cbor:length_first` | Numeric tags (`tag_number`) | Lossless (multi-doc) | Partial scan; parallel arrays, multi-doc | ✓ |
| MessagePack (`stury:msgpack`) | `msgpack`, `msgpack:compact` | Ext tags (`tag`, `tag_number`) | Lossless (multi-doc) | Partial scan; multi-doc | ✓ |
| Arrow IPC (`stury:arrow`) | `arrow` (file), `arrow:stream` | None | Rewrite only | Column-pruned scan | ✓ |
| Parquet (`stury:parquet`) | `parquet` | None | Rewrite only | Column-pruned scan; parallel RowGroups | ✓ |
| Spreadsheets (`stury:sheet`) | `xlsx`, `ods` (`--sheet`, `--all-sheets`) | None | Rewrite only | Row scan | ✓ |

- **Output-only renderers:** `--to table` (aligned text table) and `--to markdown` (Markdown pipe table).
- **Compression & encoding:** `.gz`, `.zst` (with optional `--zstd-dict`), `.zlib`, `.lz4`, `.bz2`, and `.xz` inputs decompress automatically for all formats (128 MiB max Zstd window, bounded by `--max-memory` / 256 MiB default); `--compress gz|zst|lz4|auto` compresses output, and `--encoding` transcodes UTF-16/UTF-32/Latin-1/Windows-1252.
- **Edits:** lossless formats splice only changed bytes back into the original input (refusing edits that cannot keep layout unless `--reflow` is set); rewrite-only formats must be written whole via `--to` or `write`.

---

## Differences from jq 1.8.2

jq 1.8.2's answers, messages, and exit codes are the baseline ([jq/divergences.tsv](jq/divergences.tsv), [docs/cli.md](docs/cli.md#differences-from-jq-182)):

- Strict JSON by default: `01`, `NaN`, lone surrogates, and invalid UTF-8 fail instead of being repaired (pass `--from jsonc` or `--from json5` for relaxed JSON).
- Exact 64-bit integers beyond `2^53`; other numbers are IEEE 754 doubles (no decNumber).
- Byte strings from CBOR, MessagePack, and YAML `!!binary` have type `bytes` and print as base64 in JSON.
- `--argfile` and jq's internal test/debug flags are omitted.

---

## Performance

Validation does not allocate, selective queries decode only the paths a filter reads, and `stury edit` copies untouched byte ranges directly. Measured on an Apple M5 Max (18 cores, `arm64` NEON, Odin `dev-2026-12:709b1cf` / LLVM 22 `-o:speed`, strict validation, 0 parity diffs).

### CLI (median wall time, lower is better)

Warmed `--version` startup is `1.4 ms` (`jaq` `1.9 ms`, `jq` `2.1 ms`). Single-document YAML, TOML, XML, and HTML queries run on 1 thread; multi-record inputs scale across cores automatically (`--threads 1` forces single-threaded).

| Job | Input | `stury` (1T) | `stury` (18T) | Other tools |
| --- | ---: | ---: | ---: | --- |
| Query NDJSON logs | 32 MiB | 31.1 ms | 7.6 ms | `jaq` 232 ms, `jq` 253 ms, `gojq` 415 ms |
| Validate NDJSON | 32 MiB | 10.5 ms | 4.0 ms | `jaq` 131 ms, `gojq` 211 ms, `jq` 237 ms |
| Pick 3 keys from wide JSON | 8 MiB | 4.8 ms | — | `jaq` 43.7 ms, `gojq` 87.6 ms, `jq` 96.8 ms |
| Sparse nested JSON query | 16 MiB | 9.3 ms | — | `jaq` 97.2 ms, `gojq` 140 ms, `jq` 180 ms |
| Filter CSV rows | 16 MiB | 8.8 ms | 3.9 ms | `qsv` 34.9 ms, `mlr` 174 ms, `jq` 225 ms |
| Convert CSV to typed JSON | 16 MiB | 20.6 ms | 5.3 ms | `mlr` 261 ms |
| Query YAML | 7.9 MiB | 19.8 ms | — | `dasel` 380 ms |
| Query TOML | 3.1 MiB | 4.6 ms | — | `dasel` 41.7 ms |
| Count XML records | 11.3 MiB | 14.5 ms | — | `xmllint` 66.3 ms |
| Select HTML table cell | 7.9 MiB | 44.8 ms | — | `htmlq` 146 ms |

### Library (1 thread, higher is better)

| Workload | `stury` | Against peers (geomean) |
| --- | ---: | --- |
| JSON DOM build (11 shapes, lazy strings) | 1.6–27.6 GB/s | 2.1× `simdjson` (NEON), 2.3× `yyjson`, 2.3× `sonic-rs` |
| Streaming NDJSON validate (`logs`) | 6.8 GB/s | 2.3× `simdjson parse_many` (36.7 GB/s at 6T) |
| JSON Schema check (18 schemas) | up to 3.3 GB/s | 2.7× `Blaze`, 3.6× `jsonschema-rs`, 6.2× `boon` (16 schemas) |
| TOML / YAML / XML / HTML DOM build | 0.29–2.28 GB/s | 7.1× Rust `toml`, 1.8× `rapidyaml`, 6.3× `libxml2`, 1.14× `lexbor` |
| CBOR / MessagePack DOM build | 2.5–6.7 GB/s | 4.0× `minicbor`, 6.7× `rmpv`, 8.4× `msgspec` |
| Lossless byte-preserving edit | 13.4–35.7 GB/s | 43× `toml_edit`, 52× `lol_html` |

Where peers win: `simdjson` builds JSON DOMs faster on AVX-512 x86-64 CPUs (stury dispatches up to AVX2), `html5ever` and `lexbor` serialize HTML faster, and non-validating `pugixml` builds some XML trees faster. Full results, tool versions, and methodology are in [docs/benchmarks.md](docs/benchmarks.md).

---

## Library, C ABI, and WebAssembly

Clone stury and pass `-collection:stury=vendor/stury`. Import `stury:stury` for dynamic dispatch across all formats, or individual packages (`stury:json`, `stury:yaml`, `stury:toml`, `stury:parquet`, `stury:sheet`, `stury:jq`, `stury:sql`, `stury:lib/schema/model`, …) for dead-stripping. There is no mutable global state (only read-once CPU/page-size probes), and `validate` does not allocate.

<details open>
<summary><b>Odin (<code>stury:stury</code>)</b></summary>

```odin
package main

import "core:fmt"
import "stury:json"
import "stury:lib/core/tape"
import "stury:stury"
import "stury:toml"

main :: proc() {
	src := transmute([]u8)string("# service\n[server]\nport = 8080\n")

	doc, err := stury.build(src, toml.Spec.Toml_1_1)
	if err != nil {
		fmt.eprintln(err)
		return
	}
	defer stury.destroy(&doc)

	// Lossless overlay edit preserving comments and untouched bytes.
	ov: stury.Overlay
	if stury.edit_init(&ov, &doc) == nil {
		defer stury.edit_destroy(&ov)
		path := [?]tape.Step{tape.Name("server"), tape.Name("port")}
		_, _ = stury.set_path(&ov, path[:], stury.val_int(9090))

		if res, cerr := stury.commit(&ov); cerr == nil {
			defer stury.destroy_commit_result(&res)
			fmt.println(string(res.bytes))
		}
	}

	// Convert the same document directly to JSON.
	if out, _, werr := stury.write(&doc, json.Spec.Json); werr == nil {
		defer delete(out)
		fmt.println(string(out))
	}
}
```

</details>

<details>
<summary><b>C99 / C++11 / Python (<code>libstury</code>) and WebAssembly</b></summary>

`capi/stury.h` provides a C99/C11/C\+\+11 ABI with caller-owned arenas and no mutable global state — covering multi-format validation/conversion, lossless overlays, JSON Schema, jq/JSONPath/SQL/XPath queries, streaming HTML rewriting (`lol_html`-style), and Zstandard dictionary/frame compression & decompression (`make test-capi`; see [docs/capi.md](docs/capi.md)):

```c
#include "capi/stury.h"
#include <stdio.h>
#include <string.h>

int main(void) {
    stury_arena_t *a = stury_arena_new();
    const char *toml = "[server]\nport = 8080\n";
    uint8_t *json = NULL;
    size_t json_len = 0;

    stury_err_t err = stury_convert(
        a, (const uint8_t *)toml, strlen(toml),
        STURY_FORMAT_TOML_1_1, STURY_FORMAT_JSON,
        NULL, &json, &json_len, NULL
    );
    if (err.code == STURY_OK) {
        printf("%.*s\n", (int)json_len, (const char *)json);
    }
    stury_arena_free(a);
    return err.code != STURY_OK;
}
```

Core and format packages build for freestanding `wasm32` with SIMD128 (`make test-wasm`), and `make playground` builds the CLI for `wasi_wasm32` alongside the static site in [playground/](playground/README.md).

</details>

---

## Documentation

| Page | Covers |
| --- | --- |
| [docs/cli.md](docs/cli.md) | CLI options, subcommands, formats, facts, and differences from jq |
| [docs/guide.md](docs/guide.md) | Odin library packages and APIs by task and by format |
| [docs/capi.md](docs/capi.md) | `libstury` C99/C11/C\+\+11 ABI, arena lifetimes, and Python `ctypes` |
| [docs/benchmarks.md](docs/benchmarks.md) | Full benchmark figures, methodology, peer versions, and trade-offs |
| [docs/schema-conformance.md](docs/schema-conformance.md) | JSON-Schema-Test-Suite pass matrix (drafts 4–2020-12) |
| [docs/internals/README.md](docs/internals/README.md) | Tape architecture, SIMD kernels, writers, overlays, query VM, and schema engine |
| [playground/README.md](playground/README.md) | Browser playground architecture, local server, and WASI build |
| [docs/releasing.md](docs/releasing.md) | Release process, packaging, and binary distribution |
| [bench/README.md](bench/README.md) | Deterministic A/B harness (`stury-bench`) and `bench/peer/` cross-tool suite |
| [fuzz/README.md](fuzz/README.md) | libFuzzer / AFL\+\+ parser, editor, query, and schema fuzzing harnesses |
| [CHANGELOG.md](CHANGELOG.md) | Release history |

## Development

Requires Odin `dev-2026-12` on LLVM 22 (`ODIN=/path/to/odin` when not on `PATH`). `test/`, `bench/`, and `tools/` are [uv](https://docs.astral.sh/uv/) projects. Run `make help` for all targets.

```sh
make build-cli       # optimized CLI at build/stury (-o:speed)
make check           # fast edit loop (layers, due host tests, cross-checks)
make lint            # layer rules, multi-target vet, x86 tiers, Wasm, probes, tables
make test            # host tests, x86-64 tiers (or Rosetta), Wasm runtime
make test-capi       # build libstury and run C/C++/Python/ASan smoke tests
make test-gates      # bounded-RSS, 100k-deep, and oracle invariant gates
make playground      # browser playground site at build/playground
make gate            # full merge gate
make bench-ab        # A/B affected probes across HEAD vs worktree
```

## License

MIT. See [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).
