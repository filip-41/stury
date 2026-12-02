# stury

**stury** is a multi-format query engine, schema validator, and lossless editing tool — one command line, an Odin
library, a C ABI, and a freestanding WebAssembly core.

## What it does

- **12+ formats on one tape:** JSON, JSONC, JSON5, NDJSON, RFC 7464 JSON sequences, CSV, TSV, plain delimited text,
  TOML 1.0 and 1.1, YAML 1.2, XML 1.0 with namespaces, HTML5 (WHATWG tokenizer, tree builder, and serializer), CBOR and
  CBOR sequences, and MessagePack — plus `--to table` and `--to markdown` rendering.
- **Two query languages and multi-source joins:** full jq 1.8.2 language (tested against jq's own corpus, plus builtins
  for statistics, sets, digests, URLs, IP addresses, Oniguruma regex, and CSS selectors) and RFC 9535 JSONPath
  (`--jsonpath`), plus multi-source joins (`--with NAME=[FORMAT:]PATH`), RFC 6901 field redaction in `check --report problem`
  and `--quarantine` diagnostics (`--redact`), source-location provenance (`--where`), and deterministic query plan
  pinning (`--plan-out` / `--plan-file`).
- **Lossless editing and cross-format conversion:** `stury edit` replaces only what a filter changes and copies
  untargeted bytes verbatim — comments, spacing, key order, quoting, and number spellings survive, so a diff shows only
  the edit. Format facts (comments, YAML tags/anchors/styles, TOML datetimes, XML/HTML attributes and namespaces, CBOR
  tags) carry across formats wherever the target can hold them.
- **JSON Schema (drafts 4–2020-12) and diff:** `check --schema` judges any format with `lines`, `basic`, or RFC 9457
  `problem` reports; `schema infer|sample|gen|check|diff` infers schemas, samples instances, generates Odin types, and
  proves backward and forward schema compatibility with counterexamples; `diff` compares values structurally, by key
  (`--key`), as sets (`--set`), by shape (`--shape`), including facts (`--facts`), or as RFC 6902 JSON Patch
  (`--patch`).
- **Odin library, C99/C11/C++11 ABI, and WebAssembly:** `stury:stury` unified facade plus individually dead-strippable
  format, query, and schema packages (see [Odin library](#odin-library)); zero-global-state `libstury` (`capi/stury.h`)
  usable from C, C++, and Python `ctypes`; freestanding `wasm32` (SIMD128 + tail-call) core and format libraries.
- **Speed:** single-pass SIMD walks, demand-driven path scans, and parallel multi-threaded record and DOM pipelines,
  with 1.7 ms cold `--version` startup.

## Benchmarks

Measured on an Apple M5 Max (18 cores, macOS arm64, NEON) with strict validation and mandatory output/checksum parity
before timing. Full tables, versions, methodology, and honest gaps are in [docs/benchmarks.md](docs/benchmarks.md).

### Command line (59 canonical cases, `hyperfine`, 0 parity diffs)

| Peer | Cases | Geomean (`peer / stury`) | Range |
| --- | ---: | ---: | ---: |
| `jq` 1.8.2 | 32 | **19.6×** | 3.5×–212× |
| `jaq` 3.0.0 | 30 | **10.7×** | 1.7×–155× |
| `gojq` 0.12.19 | 30 | **13.3×** | 2.8×–113× |
| `qsv` 20.1.0 | 3 | **7.7×** | 7.2×–8.1× |
| `mlr` 6.18.1 | 4 | **34.7×** | 16.7×–50.7× |
| `dasel` 3.10.1 | 13 | **11.0×** | 4.5×–25.6× |
| `xmllint` (libxml2) | 6 | **3.9×** | 2.8×–4.9× |
| `htmlq` 0.4.0 | 2 | **3.2×** | 3.2×–3.2× |

### Library highlights (1T unless noted)

| Workload | stury | Against peers (geomean) |
| --- | --- | --- |
| JSON DOM build (11 shapes) | 1.4–25.0 GB/s (13.9 GB/s 6T `logs`) | **2.35×** `yyjson` · **2.16×** `simdjson` · **2.33×** `sonic-rs` |
| JSON compact doc write (8 shapes) | 16.2–44.4 GB/s | **7.99×** `yyjson` · **21.6×** `simdjson` · **8.09×** `sonic-rs` |
| JSON Schema (18 schemas) | up to 3.20 GB/s (sweeps 18/18) | Verdict: **2.68×** `Blaze` · **3.57×** `jsonschema-rs` · **6.05×** `boon`; All-errors: **6.30×** `Blaze` |
| NDJSON validate (`logs.ndjson`) | 5.27 GB/s (1T) · 24.1 GB/s (6T) | **6.86×** `simdjson` `parse_many` (threaded) |
| CBOR DOM build | 2.4–5.3 GB/s (12.2 GB/s 6T `logs`) | **4.09×** `minicbor` · **3.73×** `QCBOR` (no DOM, no UTF-8) · **10.9×** `ciborium` |
| MessagePack DOM build | 2.8–6.5 GB/s (13.1 GB/s 6T `logs`) | **6.42×** `rmpv` · **8.30×** `msgspec.msgpack` |
| TOML DOM build / edit | 1.3–2.4 GB/s build · 13.8–34.8 GB/s edit (31.4 GB/s `logs.toml`) | Build: **7.28×** Rust `toml` · **15.9×** `toml++`; Edit: **41.3×** `toml_edit` |
| YAML DOM build | 0.44–0.75 GB/s | **1.86×** `rapidyaml` · **6.59×** `libfyaml` · **6.43×** `libyaml` |
| XML validate / HTML build & edit | 2.0–2.3 GB/s XML · 12.8 GB/s HTML edit | XML: **6.26×** `expat` · **3.90×** `libxml2`; HTML: **1.08×** `lexbor` · **46.6×** `lol_html` |

## Install

The command line ships for macOS 15+, Linux (glibc 2.35+), and Windows:

```sh
brew install filip-41/tap/stury     # macOS and Linux, with the manual page
uv tool install stury               # or: pipx install stury
uvx stury '.version' package.json   # run once without installing
```

Each [GitHub Release](https://github.com/filip-41/stury/releases) also provides `stury-VERSION-OS-ARCH.tar.gz` for
`darwin` and `linux` on `amd64` and `arm64`, and `stury-VERSION-windows-amd64.zip` (binary plus `docs/stury.1`).

### Build from source

Requires [Odin](https://odin-lang.org/docs/install/) master (commit `31ce7c0a5` or later, built with LLVM 22):

```sh
make build-cli                      # writes build/stury (-o:speed)
```

### Odin library

Clone stury into your project and add it as an Odin collection:

```sh
git clone https://github.com/filip-41/stury vendor/stury
odin build . -collection:stury=vendor/stury -o:speed
```

Import `stury:stury` for dynamic dispatch across all formats, or import only the packages you need for dead-stripping:
`stury:json`, `stury:dsv`, `stury:toml`, `stury:yaml`, `stury:xml`, `stury:html`, `stury:cbor`, `stury:msgpack`,
`stury:jq`, `stury:jsonpath`, `stury:lib/schema/model`, `stury:lib/schema/schema`, and `stury:lib/schema/ddl`. Core and
format packages also target freestanding `wasm32` (SIMD128 + tail-call); see `make test-wasm`.

### C ABI (`libstury`)

`capi/stury.h` exposes a C99/C11/C++11 ABI with zero global mutable state and caller-owned arenas. Build the shared
library and run the C99/C11/C++11, Clang ASan, and Python `ctypes` checks with `make test-capi`. See
[docs/capi.md](docs/capi.md).

## Command line

`stury` accepts jq filters and options, detects input format from file extensions (or `--from`), and writes any
supported format with `--to`. Input is strict (`NaN`, leading zeros, and invalid UTF-8 are errors at their line and
column). Every option and subcommand is documented in [docs/cli.md](docs/cli.md).

### Formats, facts, CSS selectors, and tables

```sh
# Query CSV and render as a plain table or GitHub-Flavored Markdown
printf 'city,country,pop\nOslo,NO,709037\nBergen,NO,289330\nLund,SE,95000\n' \
  | stury --from csv --infer --to markdown 'select(.country == "NO")'

# Convert TOML to YAML, keeping comments and datetimes
printf '# service config\nport = 8080\nstarted = 2026-12-01T08:00:00Z\n' \
  | stury fmt --from toml --to yaml

# Inspect XML/HTML attributes (.&attr) and query with CSS selectors
printf '<html><body><a class="doc" href="/guide">Guide</a></body></html>' \
  | stury --from html -r 'css("a.doc") | "\(.): \(.&href)"'

# Round-trip binary formats (CBOR and MessagePack)
printf '{"service":"api","retries":3}\n' \
  | stury fmt --to msgpack | stury --from msgpack '.retries'
```

### jq, RFC 9535 JSONPath, joins, redaction, and pinned plans

```sh
# RFC 9535 JSONPath over any format
printf '{"items":[{"id":1,"ok":true},{"id":2,"ok":false}]}' \
  | stury --jsonpath '$.items[?@.ok].id'

# Multi-source join (--with NAME=[FORMAT:]PATH)
stury --with owners=csv:owners.csv '($owners | index_by(.team)) as $idx | .[] | . + {owner: lookup($idx; .team).owner}' services.yaml

# Redact field values by RFC 6901 JSON Pointer in problem/quarantine diagnostics, or print provenance with --where
stury check --schema schema.json --report problem --redact /auth/token config.json
stury --where '.services[].port' config.yaml

# Pin and replay a deterministic query plan
stury --plan-out query.plan 'select(.status >= 500) | .id' logs.ndjson
stury --plan-file query.plan 'select(.status >= 500) | .id' logs.ndjson
```

### Lossless editing

```sh
# Edit in place while preserving comments, formatting, key order, and number spellings
stury edit --diff '.server.port = 9090 | .server.port.@comment_inline = "updated"' config.toml
stury edit -i '.replicas = 4' deploy.yaml
```

### JSON Schema and diff

```sh
# Validate any format against JSON Schema (drafts 4–2020-12), with RFC 9457 problem output
stury check --schema schema.json --report problem config.yaml

# Infer a schema, sample valid data, generate Odin types, and prove schema compatibility
stury schema infer events.ndjson > schema.json
stury schema sample --count 3 --seed 1 schema.json
stury schema gen --package events schema.json > events.odin
stury schema diff --compat backward v1.schema.json v2.schema.json

# Structural, keyed, shape, and RFC 6902 patch diffs across any format
stury diff --key .users=id old.yaml new.yaml
stury diff --patch old.json new.json
stury diff --shape expected.json actual.json
```

## Library and C ABI

### Odin (`stury:stury`)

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

### C99 (`capi/stury.h`)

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

## Documentation

| Page | Covers |
| --- | --- |
| [docs/cli.md](docs/cli.md) | command line options, subcommands, formats, facts, and differences from jq |
| [docs/guide.md](docs/guide.md) | Odin library packages and APIs by task and by format |
| [docs/capi.md](docs/capi.md) | `libstury` C99/C11/C++11 ABI, arena lifetime, and Python `ctypes` usage |
| [docs/benchmarks.md](docs/benchmarks.md) | full benchmark figures, methodology, peer versions, and honest gaps |
| [docs/internals/README.md](docs/internals/README.md) | tape architecture, SIMD kernels, writers, overlays, query VM, and schema engine |
| [docs/releasing.md](docs/releasing.md) | release process, packaging, and binary distribution |
| [bench/README.md](bench/README.md) | A/B benchmark harness, probes, and cross-tool benchmark suite plan |
| [CHANGELOG.md](CHANGELOG.md) | release history |

## Development

Set `ODIN=/path/to/odin` when the compiler is not on `PATH`. `test/`, `bench/`, and `tools/` are
[uv](https://docs.astral.sh/uv/) projects. Run `make help` for all targets and knobs.

```sh
make build-cli              # optimized CLI at build/stury (-o:speed)
make check                  # fast edit loop (layers, due host tests, cross-checks)
make lint                   # layer rules, multi-target vet, x86 tiers, Wasm, probes, tables
make test                   # host tests, x86-64 tiers (or Rosetta), Wasm runtime
make test-one P=<pkg> T=<n> # single package or test on host
make test-wasm              # freestanding wasm32 probes under Node.js
make test-asan              # AddressSanitizer suite
make test-tsan              # ThreadSanitizer suite
make test-deep              # randomized sweeps (ROUNDS=16)
make test-capi              # build libstury and run C/C++/Python/ASan smoke tests
make test-gates             # bounded-RSS, 100k-deep, and oracle invariant gates
make gate                   # full merge gate
make bench-ab               # A/B affected probes across HEAD vs worktree
make gen                    # regenerate binary lookup tables via tools/generators
```

## Roadmap

stury is pre-1.0; flags, output, and library APIs can still change between minor releases. Planned work:

- Directory tree walking, globs, `.gitignore` filtering, and parallel multi-file processing.
- Streaming and incomplete input (such as partial JSON from LLMs) and transparent compressed inputs (gzip/zstd).
- Additional formats: Apache Arrow, Parquet, INI, dotenv, and Java `.properties`.
- Additional `schema gen` targets (TypeScript, Go, Rust, Python) and SchemaStore auto-resolution.
- First-class language bindings over `libstury` (Python `pystury`, Node, Go, Rust).
- SARIF and GitHub Actions annotations from `check` and `diff`.

## License

MIT. See [LICENSE](LICENSE). Third-party notices are in [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).
