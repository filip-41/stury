# stury

**One query engine, schema validator, and lossless editor across 14+ data formats:** CLI, Odin library, C ABI, and freestanding WebAssembly.

![stury editing YAML, selecting from HTML, and diffing two JSON Schemas](docs/demo/intro.gif)

| Capability | Included |
| --- | --- |
| **Formats** | JSON, JSONC, JSON5, NDJSON, JSON-seq, CSV, TSV, TOML 1.0/1.1, YAML 1.2, XML 1.0, HTML5, CBOR, MessagePack, Apache Arrow IPC, Apache Parquet, Excel (XLSX), OpenDocument (ODS) · `.gz`/`.zst` transparent decompression · `--to table` / `markdown` |
| **Query & edit** | jq 1.8.2 + stateless `--sql` (`JOIN`, `UNNEST`, `LATERAL`) + RFC 9535 `--jsonpath`, CSS selectors, unified `~<lang>(...)` composition, `--with` joins, `--where`, lossless byte-preserving `stury edit`, cross-format facts |
| **Schema & diff** | JSON Schema Drafts 4–2020-12, SQL DDL, and XML XSD 1.0/1.1 subset & DTD (`check`, `infer`, `sample`, `gen`, compatibility `diff` with counterexamples) · structural & RFC 6902 `--patch` diff |
| **CI & workflow** | Project config (`stury.toml` / `.stury.toml` with ordered `[[rules]]` and `[[filters]]`), `--report json|sarif|github|gitlab|junit`, line-independent check `--baseline` / `--update-baseline`, `fmt --diff`, `stury serve` (local Unix-socket NDJSON server), `completions bash|zsh|fish`, GitHub Action (`action.yml`), and `.pre-commit-hooks.yaml` |
| **Embed** | Odin packages (`stury:stury` or per-format), zero-global-state C99/C11/C\+\+11 ABI (`libstury`), freestanding `wasm32` (SIMD128) |

---

## Install

Prebuilt binaries for macOS 15+, Linux (glibc 2.35+), and Windows:

```sh
brew install filip-41/tap/stury     # macOS and Linux (includes man page)
uv tool install stury               # or: pipx install stury
uvx stury '.version' package.json   # run once without installing
```

Archives (`darwin`/`linux` `amd64`/`arm64`, `windows-amd64`) are on [GitHub Releases](https://github.com/filip-41/stury/releases).

<details>
<summary><b>Build from source, Odin library, or C ABI</b></summary>

#### From source
Requires [Odin](https://odin-lang.org/docs/install/) `dev-2026-12` built with LLVM 22 (matching `.github/actions/setup-odin/action.yml`):

```sh
make build-cli                      # writes build/stury (-o:speed)
```

#### Odin library
Clone stury into your project and pass it as a collection:

```sh
git clone https://github.com/filip-41/stury vendor/stury
odin build . -collection:stury=vendor/stury -o:speed
```

Import `stury:stury` for dynamic dispatch across all formats, or individual packages for dead-stripping: `stury:json`, `stury:dsv`, `stury:toml`, `stury:yaml`, `stury:xml`, `stury:html`, `stury:cbor`, `stury:msgpack`, `stury:arrow`, `stury:parquet`, `stury:sheet`, `stury:lib/base/zstd`, `stury:jq`, `stury:sql`, `stury:jsonpath`, `stury:lib/schema/model`, `stury:lib/schema/schema`, `stury:lib/schema/ddl`, and `stury:lib/schema/xsd`. Core and format packages also target freestanding `wasm32` (`make test-wasm`).

#### C ABI (`libstury`)
`capi/stury.h` exposes a C99/C11/C\+\+11 ABI with caller-owned arenas and zero global mutable state, usable from C, C\+\+, and Python `ctypes`. Run `make test-capi` to build and verify; see [docs/capi.md](docs/capi.md).

</details>

---

## Using stury

`stury` accepts jq filters and options, detects input formats from extensions (or `--from`), and writes any format with `--to`. Input is strict (`NaN`, leading zeros, and invalid UTF-8 fail with line and column). Sample files are in [docs/demo/files](docs/demo/files); full CLI reference in [docs/cli.md](docs/cli.md).

### Formats, tables, JSONPath, and facts

![stury querying CSV to Markdown, converting TOML to YAML, and querying XML with jq and JSONPath](docs/demo/formats.gif)

<details>
<summary>Commands</summary>

```sh
# Query CSV and render as a Markdown table
stury --to markdown 'select(.country == "NO") | {city, population}' cities.csv

# Convert TOML to YAML, preserving comments and datetime tags
stury --to yaml . server.toml

# Read XML attributes (.&attr) and namespaces (.@namespace), or query with RFC 9535 JSONPath
stury -c '.feed.entry | {id: .&id, ns: .@namespace, title}' feed.xml
stury --jsonpath -r '$.feed.entry.title' feed.xml
```

</details>

### Lossless editing

`stury edit` rewrites only the values your filter changes and copies every untargeted byte verbatim, keeping comments, spacing, key order, quoting, and number spellings intact. Use `-i` to edit in place, `--check` in CI, or `--diff` to preview.

![stury editing JSONC, HTML, and YAML while preserving comments and formatting](docs/demo/edit.gif)

<details>
<summary>Commands</summary>

```sh
stury edit '.port = 9090 | .hosts += ["c"]' config.jsonc
stury edit '(css("a.ad") | .&href) = "/sale"' page.html
stury edit --diff '.replicas = 5' deploy.yaml
```

</details>

### Schema validation, sampling, and diff

![stury validating NDJSON against a JSON Schema, sampling instances, and diffing JSON](docs/demo/schema.gif)

<details>
<summary>Commands</summary>

```sh
stury check --schema user.schema.json users.ndjson
stury check --schema order.xsd order.xml
stury schema sample --count 2 --seed 1 user.schema.json
stury schema diff --compat backward v1.schema.json v2.schema.json
stury diff old.json new.json
```

</details>

<details>
<summary><b>More: multi-source joins, redaction, binary formats, and pinned plans</b></summary>

```sh
# Query CSV with stateless SQL and render as a Markdown table
stury --infer --sql "SELECT country, COUNT(*) AS cities, SUM(population) AS pop FROM input GROUP BY country ORDER BY pop DESC" --to markdown cities.csv

# Compose query languages: SQL over jq / JSONPath / CSS, or ~sql(...) inside jq
stury --sql "SELECT u.name, o.total FROM 'users.json' AS u JOIN ~jq('.orders[]', 'events.json') AS o ON u.id = o.uid"

# Multi-source join (--with NAME=[FORMAT:]PATH)
stury --with owners=csv:owners.csv \
  '($owners | index_by(.team)) as $idx | .[] | . + {owner: lookup($idx; .team).owner}' services.yaml

# Project configuration (`stury.toml` / `.stury.toml`): zero-arg repo validation & formatting checks
stury config --check
stury check --explain

# RFC 9457 problem / SARIF / JSON / JUnit diagnostics, baselines, unified fmt diff, and shell completions
stury check --schema schema.json --report problem --redact /auth/token config.json
stury check --schema schema.json --report sarif --baseline .stury-baseline.json config/
stury fmt --check --diff config/
stury completions zsh > "${fpath[1]}/_stury"
stury --where '.services[].port' config.yaml

# Round-trip MessagePack / CBOR, or pin and replay a deterministic query plan
printf '{"service":"api","retries":3}\n' | stury fmt --to msgpack | stury --from msgpack '.retries'
stury --plan-out query.plan 'select(.status >= 500) | .id' logs.ndjson
stury --plan-file query.plan 'select(.status >= 500) | .id' logs.ndjson
```

</details>

---

## Performance

Queries touch only the bytes they need, using single-pass SIMD scans, lazy string decoding, byte-preserving edits, and multi-core pipelines. Warmed `--version` startup is `1.4 ms` on macOS (`hyperfine --warmup 2`).

Measured on an Apple M5 Max (18 cores, `arm64` NEON, Odin `dev-2026-12:709b1cf` / LLVM 22 `-o:speed`, strict validation, 0 parity diffs across all tools; CLI rows show explicit `1T` / `6T` / `18T` wall times via `--threads`, while library rows are `1T` unless marked `6T`):

| Task | `stury` (`1T` / `6T` / `18T`) | Against peers (`1T` unless noted) |
| --- | --- | --- |
| Query 32 MiB NDJSON logs (CLI) | **31.1 / 9.8 / 7.6 ms** | `jaq` `232 ms` (`7.5×` 1T · `24×` 6T · `31×` 18T) · `jq` `253 ms` (`8.1×` / `26×` / `33×`) |
| Validate 32 MiB NDJSON (CLI) | **10.5 / 4.5 / 4.0 ms** | `jaq` `131 ms` (`12×` 1T · `29×` 6T · `32×` 18T) · `jq` `237 ms` (`23×` / `53×` / `59×`) |
| Selective JSON query / partial DOM (CLI, `1T`) | **4.8 ms** (8 MiB wide) · **9.3 ms** (16 MiB nested) | `jaq` `43.7 / 97.2 ms` (`9.1–10×` 1T) · `gojq` `87.6 / 140 ms` (`15–18×`) · `jq` `96.8 / 180 ms` (`19–20×`) |
| Filter 16 MiB CSV table (CLI) | **8.8 / 4.3 / 3.9 ms** (row) · **32.7 / 32.5 / 32.5 ms** (proj.) | `qsv` `34.9 ms` (default) · `mlr` `174 ms` (`1T`) · `jq` `225 ms` (`1T`) |
| CSV to JSON 16 MiB (CLI, `--infer` typed) | **20.6 / 7.6 / 5.3 ms** (`14.8 / 6.3 / 5.0 ms` untyped) | `mlr` `261 ms` (`1T`, typed: `13×` 1T · `34×` 6T · `49×` 18T) |
| Query YAML / TOML / XML / HTML (CLI, `1T`) | **4.6–44.8 ms** (`1T`) | `dasel` (`9.1–19×`), `xmllint` (`4.6×`), `htmlq` (`3.3×`) |
| Parse JSON to a DOM (library, `arm64` NEON, `1T` / `6T`) | **1.6–27.6 GB/s** (`1T`) · **14.5 GB/s** (`6T` `logs`) | `2.1–2.3×` vs `simdjson` (NEON), `yyjson`, `sonic-rs` (`1T`, 11 shapes, lazy strings) |
| Validate JSON Schema (library, `1T`) | **up to 3.3 GB/s** (`1T`) | `2.7×` faster than `Blaze` · `3.6×` faster than `jsonschema-rs` (18/18 schemas) |
| Lossless config / HTML edit (library, `1T`) | **13–36 GB/s** (`1T`) | `43×` faster than `toml_edit` · `52×` faster than `lol_html` |

> [!NOTE]
> By default, the CLI auto-scales threads on eligible multi-record inputs (`clamp(MiB + 3, 2, effective_cores)` up to 24 MiB and all effective cores above 24 MiB, respecting Linux cgroup v2/v1 CPU quotas; pass `--threads 1` for single-threaded runs). Single-document YAML, TOML, XML, and HTML queries run `1T`. Platform and methodology caveats: the JSON DOM ratio above is measured on Apple Silicon (`arm64` NEON) with lazy string decoding. On x86-64, stury dispatches 256-bit AVX2 walk kernels and does not yet ship an AVX-512 (`zmm`) tier, so `simdjson`'s AVX-512 kernel leads on AVX-512 CPUs. stury also isn't fastest on every workload: `html5ever` and `lexbor` serialize HTML faster, and non-validating `pugixml` builds some XML trees faster. Full results, methodology, and trade-offs are in [docs/benchmarks.md](docs/benchmarks.md).

---

## Library & C ABI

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

		res, cerr := stury.commit(&ov)
		if cerr == nil {
			defer stury.destroy_commit_result(&res)
			fmt.println(string(res.bytes))
		}
	}

	// Convert the same document directly to JSON.
	out, _, werr := stury.write(&doc, json.Spec.Json)
	if werr == nil {
		defer delete(out)
		fmt.println(string(out))
	}
}
```

</details>

<details>
<summary><b>C99 (<code>capi/stury.h</code>)</b></summary>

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

</details>

---

## Documentation

| Page | Covers |
| --- | --- |
| [docs/cli.md](docs/cli.md) | CLI options, subcommands, formats, facts, and differences from jq |
| [docs/guide.md](docs/guide.md) | Odin library packages and APIs by task and by format |
| [docs/capi.md](docs/capi.md) | `libstury` C99/C11/C\+\+11 ABI, arena lifetime, and Python `ctypes` |
| [docs/benchmarks.md](docs/benchmarks.md) | Full benchmark figures, methodology, peer versions, and trade-offs |
| [docs/schema-conformance.md](docs/schema-conformance.md) | JSON-Schema-Test-Suite pass matrix (drafts 4–2020-12) |
| [docs/internals/README.md](docs/internals/README.md) | Tape architecture, SIMD kernels, writers, overlays, query VM, and schema engine |
| [docs/releasing.md](docs/releasing.md) | Release process, packaging, and binary distribution |
| [bench/README.md](bench/README.md) | Deterministic A/B harness (`stury-bench`), 29 probes, and `bench/peer/` cross-tool suite |
| [fuzz/README.md](fuzz/README.md) | libFuzzer / AFL\+\+ parser, editor, query, and schema fuzzing harnesses |
| [CHANGELOG.md](CHANGELOG.md) | Release history |

---

## Development

Set `ODIN=/path/to/odin` when the compiler is not on `PATH`. `test/`, `bench/`, and `tools/` are [uv](https://docs.astral.sh/uv/) projects. Run `make help` for all targets.

```sh
make build-cli              # optimized CLI at build/stury (-o:speed)
make check                  # fast edit loop (layers, due host tests, cross-checks)
make lint                   # layer rules, multi-target vet, x86 tiers, Wasm, probes, tables
make test                   # host tests, x86-64 tiers (or Rosetta), Wasm runtime
make test-capi              # build libstury and run C/C++/Python/ASan smoke tests
make test-gates             # bounded-RSS, 100k-deep, and oracle invariant gates
make gate                   # full merge gate
make bench-ab               # A/B affected probes across HEAD vs worktree
```

## License

MIT. See [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).
