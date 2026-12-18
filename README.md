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

Query, losslessly edit, validate, and convert JSON, YAML, TOML, XML, CSV, Parquet, and other formats using one tool.

Try it in the [browser playground](https://filip-41.github.io/stury/) (the real CLI compiled to WebAssembly, running locally in your tab). Every sample input file used in the walkthroughs below lives in [docs/demo/files](docs/demo/files).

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
uvx stury '.version' package.json   # run once on your own file without installing
```

Release archives (including Windows zips and Linux `.deb`/`.rpm`/`.apk`/static `musl` tarballs) are on [GitHub Releases](https://github.com/filip-41/stury/releases). See [docs/install.md](docs/install.md) for Linux packages, Docker/OCI, Nix, CI integrations, and building from source.

---

## Using stury

### Query and convert across formats

Query any supported format with jq, `sq`, SQL, JSONPath, XPath, or CSS — or parse custom configs, logs, and diffs inline with [`~peg` grammars](docs/sq/peg.md) — and convert between formats while keeping comments, tags, and dates where the target allows.

![Querying CSV with SQL, converting TOML to YAML with comments intact, and round-tripping through Parquet](docs/demo/formats.gif)

<details>
<summary>Details and examples (SQL, JSONPath, XML/HTML, Parquet, joins)</summary>

Supports jq, stateless `--sql` (window functions `OVER()`, `WITH RECURSIVE`, correlated subqueries, `PIVOT`/`UNPIVOT`, `DESCRIBE`/`SUMMARIZE`), RFC 9535 `--jsonpath`, W3C XPath 1.0 (`--xpath`), and `--css` (`pup` display specifiers like `json{}`, `text{}`, `attr{href}`, `html{}`). Compose query languages with `~jq(...)`, `~sql(...)`, `~jsonpath(...)`, `~css(...)`, and `~xpath(...)`. Use `--root NAME` to wrap values into XML, `--xinclude` for sandboxed XIncludes, and `fmt --facts` / `diff --facts` to report dropped or changed metadata facts.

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

`stury edit` writes back only targeted values and copies every untouched byte verbatim, keeping comments, indentation, key order, and unclosed HTML tags intact.

![Editing YAML and HTML while preserving comments, spacing, and unclosed tags](docs/demo/edit.gif)

<details>
<summary>Details and examples (YAML, JSONC, HTML, patches)</summary>

Supports jq update filters, `--patch`, and `--merge-patch`. Use `-i` to edit in place, `--diff` to preview, or `--check` in CI.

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

### Validate data and catch breaking changes in CI

`stury check` validates any format against JSON Schema, SQL DDL, or XSD with exact file, line, and column diagnostics, and checks schema compatibility across versions.

![Validating NDJSON against JSON Schema, catching a typo in a jq filter, and proving schema compatibility](docs/demo/schema.gif)

<details>
<summary>Details and examples (JSON Schema, DDL, XSD, filter checks, CI reports, baselines)</summary>

Supports JSON Schema drafts 4 to 2020-12, SQL `CREATE TABLE` DDL, and XML XSD/DTD. Also statically checks jq, SQL, and JSONPath filters against closed schemas (`"additionalProperties": false`, DDL, XSD), generates sample fixtures (`schema sample`), infers schemas (`schema infer`), diffs shapes (`diff --shape`), and checks backward/forward compatibility (`schema diff --compat`).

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

Repo-wide rules (`stury.toml`), CI annotations (`--report github|gitlab|sarif|junit|json`), `--redact`, and line-independent baselines:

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

### Handle dirty logs and large streams

Skip or quarantine malformed records, run across directories, and scale large streams across CPU cores automatically.

![Skipping and quarantining bad NDJSON records, explaining a partial scan plan, and querying across files](docs/demo/logs.gif)

<details>
<summary>Details and examples (bad records, multi file runs, compression, limits)</summary>

Input is strict by default. Use `--skip-bad` to keep going past malformed records, `--quarantine FILE` to write them out as structured JSONL, `--explain` to inspect the scan plan, and `--each` to run across multiple files.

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

- Multi-record inputs (NDJSON, CSV, Parquet RowGroups, large arrays) and multi-file runs auto-scale across cores (`--threads N` overrides; output order is deterministic).
- `.gz`, `.zst` (including `--zstd-dict`), `.zlib`, `.lz4`, `.bz2`, and `.xz` inputs decompress on the fly (`--decompress`), `--compress gz|zst|lz4|auto` compresses output, and `--encoding` transcodes UTF-16/UTF-32/Latin-1/Windows-1252. `--follow` tails growing files, and `stury inspect` summarizes Parquet/Arrow/XLSX/ODS/`.bstury`/CSV metadata.
- Untrusted input can be bounded with `--max-memory`, `--max-depth`, `--max-nodes`, and `--max-steps`. `stury serve --socket PATH` keeps compiled filters and schemas warm over a local Unix socket or Windows named pipe.

</details>

---

## Formats

Supports JSON (JSONC, JSON5, NDJSON), YAML, TOML, dotenv, INI, HCL, XML, HTML, CSV/TSV, CBOR, MessagePack, Arrow IPC, Parquet, XLSX, ODS, and native `.bstury`, plus table and Markdown output.

<details>
<summary>Full format matrix, compression, and edit support</summary>

Every format below supports strict `validate`, DOM `build`, `write`, and typed Odin `unmarshal`/`marshal`. Each row corresponds to an independent Odin package you can import on its own (or access dynamically through `stury:stury`).

| Format (`package`) | Specs (`--from` / `--to`) | Facts | Edit | Scan / Parallel | `unmarshal` / `marshal` |
| --- | --- | --- | --- | --- | :---: |
| JSON (`stury:formats/json`) | `json` (`ndjson`, `json-seq`), `jsonc`, `json5` | Comments (`jsonc`, `json5`) | Lossless | Partial scan; parallel lines, seq, arrays | ✓ |
| YAML (`stury:formats/yaml`) | `yaml` (1.2; `--yaml-schema 1.1`), `yaml:merge` | Comments, tags, anchors, aliases, styles, directives | Lossless (multi-doc) | Partial scan; multi-doc stream | ✓ |
| TOML (`stury:formats/toml`) | `toml` (1.1), `toml1.0` | Comments, tags (dates/times), styles | Lossless | Full doc | ✓ |
| dotenv (`stury:formats/dotenv`) | `dotenv` (`env`) | Comments, styles | Lossless | Partial scan | ✓ |
| INI (`stury:formats/ini`) | `ini` (`cfg`) | Comments, styles | Lossless | Partial scan | ✓ |
| HCL (`stury:formats/hcl`) | `hcl` (`tf`, `tfvars`, `hcl2`) | Comments, styles | Lossless | Partial scan | ✓ |
| XML (`stury:formats/xml`) | `xml` (1.0) | Comments, attributes, namespaces, PIs, doctype, directives | Lossless | Partial scan | ✓ |
| HTML (`stury:formats/html`) | `html` (HTML5), `html:fragment` | Comments, attributes, namespaces, PIs, doctype | Lossless | Full doc | ✓ |
| DSV (`stury:formats/dsv`) | `csv`, `tsv`, `plain` | Comments (head/foot with `--comment`) | Lossless | Partial scan; parallel rows | ✓ |
| CBOR (`stury:formats/cbor`) | `cbor`, `cbor:preferred`, `cbor:deterministic`, `cbor:length_first` | Numeric tags (`tag_number`) | Lossless (multi-doc) | Partial scan; parallel arrays, multi-doc | ✓ |
| MessagePack (`stury:formats/msgpack`) | `msgpack`, `msgpack:compact` | Ext tags (`tag`, `tag_number`) | Lossless (multi-doc) | Partial scan; multi-doc | ✓ |
| Arrow IPC (`stury:formats/arrow`) | `arrow` (file), `arrow:stream` | None | Rewrite only | Column-pruned scan | ✓ |
| Parquet (`stury:formats/parquet`) | `parquet` | None | Rewrite only | Column-pruned scan; parallel RowGroups | ✓ |
| Spreadsheets (`stury:formats/sheet`) | `xlsx`, `ods` (`--sheet`, `--all-sheets`, `--header-row`, `--skip-hidden-*`) | None | Rewrite only | Row scan | ✓ |
| Native `.bstury` (`stury:lib/core/bstury`) | `bstury` (`.bstury`, `--compress zstd`) | All facts (lossless across every format) | Lossless (multi-doc) | O(1) multi-doc directory; zero-copy borrow | ✓ |

- **Output-only renderers:** `--to table` (aligned text table) and `--to markdown` (Markdown pipe table).
- **Compression & encoding:** `.gz`, `.zst` (with optional `--zstd-dict`), `.zlib`, `.lz4`, `.bz2`, and `.xz` inputs decompress automatically for all formats (128 MiB max Zstd window, bounded by `--max-memory` / 256 MiB default); `--compress gz|zst|lz4|auto` compresses output, and `--encoding` transcodes UTF-16/UTF-32/Latin-1/Windows-1252.
- **Edits:** lossless formats splice only changed bytes back into the original input (refusing edits that cannot keep layout unless `--reflow` is set); rewrite-only formats must be written whole via `--to` or `write`.

</details>

---

## Differences from jq 1.8.2

jq 1.8.2's answers, messages, and exit codes are the baseline ([src/lang/jq/divergences.tsv](src/lang/jq/divergences.tsv), [docs/cli.md](docs/cli.md#differences-from-jq-182)):

- Strict RFC 8259 JSON by default: leading zeros (`01`), `NaN`/`Infinity`, all lone UTF-16 surrogates (jq 1.8.2 repairs lone low surrogates like `\uDC00` to U+FFFD while rejecting lone high surrogates `\uD800`), and invalid UTF-8 fail. Pass `--non-finite` for `NaN`/`Infinity` in JSON/JSONC, `--from jsonc` for comments and trailing commas, or `--from json5` for JSON5 1.0.0 (unquoted keys, single quotes, hex, `NaN`/`Infinity`, comments, trailing commas — leading zeros, lone surrogates, and invalid UTF-8 still fail).
- Exact 64-bit integers beyond `2^53`; other numbers are IEEE 754 doubles (no `decNumber`, so `have_decnum` and `have_literal_numbers` are `false` and filter float literals normalize like `1.0` → `1`, `1e2` → `100`; document input numbers preserve raw text).
- Byte strings from CBOR, MessagePack, and YAML `!!binary` have type `bytes` and print as base64 in JSON.
- `--argfile` and jq's internal test/debug flags are omitted.

---

## Performance

`stury` ships as a single native binary. Validation builds no DOM (and allocates nothing for JSON, DSV, CBOR, and MessagePack within stack depth bounds; markup, YAML, and columnar/spreadsheet formats use bounded scratch memory), selective queries skip unread fields, `stury edit` copies untouched byte ranges directly, and large streams scale across cores automatically.

Methodology, caveats, and figures are in [docs/benchmarks.md](docs/benchmarks.md) (CLI figures measured on **0.4.4** across the unified 102-case, 27-suite `--mode full` corpus covering all formats, query engines, lossless `edit`, XSD, ZSTD/Gzip streams, multi-file walking, `fmt`, `diff`, `schema infer`, and `inspect` — reproducible via `make bench-fixtures` or the self-contained 52-case `make bench-peer`; in-process library tables are the 0.3.0 external-driver baseline plus 0.4.4 HCL2 vs `hashicorp/hcl/v2`). Reported numbers are warm-cache measurements on a single Apple M5 Max machine, listing both auto-threaded and explicit `1T` `stury` timings alongside peers.

---

## Library, C ABI, and WebAssembly

Clone stury and pass `-collection:stury=vendor/stury/src`. Import `stury:stury` for dynamic dispatch across all formats, or individual packages (`stury:formats/json`, `stury:formats/yaml`, `stury:formats/toml`, `stury:formats/parquet`, `stury:formats/sheet`, `stury:lang/jq`, `stury:lang/sql`, `stury:lib/schema/model`, …) for dead-stripping. There is no mutable global state (only read-once CPU/page-size probes), and `validate` builds no DOM (zero allocation for streaming formats like JSON/DSV/CBOR/MessagePack within inline stack depth).

<details>
<summary><b>Odin (<code>stury:stury</code>)</b></summary>

```odin
package main

import "core:fmt"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:stury"
import "stury:formats/toml"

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

`src/capi/stury.h` provides a C99/C11/C\+\+11 ABI with caller-owned arenas and no mutable global state — covering multi-format validation/conversion, lossless overlays, JSON Schema, jq/JSONPath/SQL/XPath queries, streaming HTML rewriting (`lol_html`-style), and Zstandard dictionary/frame compression & decompression (`make test-capi`; see [docs/capi.md](docs/capi.md)):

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
| [docs/install.md](docs/install.md) | Package managers, containers, CI integrations, and building from source |
| [docs/cli.md](docs/cli.md) | CLI options, subcommands (`stury help [subcommand]`), formats, facts, and differences from jq |
| [docs/sq/README.md](docs/sq/README.md) | `sq` query, lossless update, and declarative `check` language guide |
| [docs/sq/peg.md](docs/sq/peg.md) | Inline `~peg` grammars for parsing custom configs, diffs, and multi-line logs |
| [docs/stury.1](docs/stury.1) | Unix manual page (`man ./docs/stury.1`) |
| [docs/schema-conformance.md](docs/schema-conformance.md) | JSON-Schema-Test-Suite pass matrix (drafts 4 to 2020-12) |
| [docs/guide.md](docs/guide.md) | Odin library packages and APIs |
| [docs/native.md](docs/native.md) | Native `.bstury` canonical binary container format (and future native formats/languages) |
| [docs/capi.md](docs/capi.md) | `libstury` C99/C11/C\+\+11 ABI and Python `ctypes` |
| [docs/architecture.md](docs/architecture.md) | Layered design and package layout |
| [docs/benchmarks.md](docs/benchmarks.md) | Benchmark figures, methodology, and where peers win |
| [STABILITY.md](STABILITY.md) | Pre-1.0 compatibility policy for CLI, C ABI, and Odin packages |
| [CHANGELOG.md](CHANGELOG.md) | Release history |

## Development

Requires Odin `dev-2026-12-bf8d7f893` on LLVM 22 (`ODIN=/path/to/odin` when not on `PATH`). See [CONTRIBUTING.md](CONTRIBUTING.md) for workflow details and run `make help` for all targets.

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
