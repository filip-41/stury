# stury

**stury** is a multi-format query engine, schema validator, and lossless editing tool — one command line, a library,
and a freestanding WebAssembly core.

![stury editing YAML, selecting from HTML, and diffing two JSON Schemas](docs/demo/intro.gif)

## What it does

- **One tool across 12+ formats:** JSON, JSONC, JSON5, NDJSON, RFC 7464 JSON sequences, CSV, TSV, plain delimited text,
  TOML 1.0 and 1.1, YAML 1.2, XML 1.0 with namespaces, HTML5 (WHATWG), CBOR (and sequences), and MessagePack — plus
  `--to table` and `--to markdown`.
- **jq 1.8.2 and RFC 9535 JSONPath:** full jq filters, exit codes, and extra builtins (statistics, sets, digests, URLs,
  IPs, regex, CSS selectors), plus `--jsonpath`, multi-source joins (`--with`), `--where` source provenance, and pinned
  query plans (`--plan-out` / `--plan-file`).
- **Lossless edits and format facts:** `stury edit` changes only what your filter modifies and copies the rest of the
  file byte for byte — comments, spacing, key order, quoting, and number spellings survive. Comments, YAML
  tags/anchors, TOML datetimes, XML/HTML attributes/namespaces, and CBOR tags carry across formats wherever supported.
- **JSON Schema and structural diff:** `check --schema` validates any format against Drafts 4–2020-12 (`lines`,
  `basic`, or RFC 9457 `problem` reports with `--redact`); `schema infer|sample|gen|diff` infers schemas, samples
  instances, generates Odin types, and proves backward/forward compatibility with counterexamples; `diff` compares
  values structurally, by key, as sets, by shape, or as RFC 6902 JSON Patch (`--patch`).
- **Embeddable everywhere:** Odin facade (`stury:stury`) and individually dead-strippable format packages, a
  zero-global-state C99/C11/C++11 ABI (`libstury`, `capi/stury.h`) usable from C, C++, and Python `ctypes`, and
  freestanding `wasm32` (SIMD128 + tail-call) core and format libraries.

## Install

Prebuilt binaries for macOS 15+, Linux (glibc 2.35+), and Windows:

```sh
brew install filip-41/tap/stury     # macOS and Linux, with the manual page
uv tool install stury               # or: pipx install stury
uvx stury '.version' package.json   # run once without installing
```

Each [GitHub Release](https://github.com/filip-41/stury/releases) also carries `stury-VERSION-OS-ARCH.tar.gz`
(`darwin`/`linux`, `amd64`/`arm64`) and `stury-VERSION-windows-amd64.zip` (binary plus `docs/stury.1`).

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

`stury` takes jq's arguments, detects input format from file extensions (or `--from`), and writes any format with
`--to`. Input is strict (`NaN`, leading zeros, and invalid UTF-8 are errors at their line and column). Every option and
subcommand is documented in [docs/cli.md](docs/cli.md). Sample files from the demos below are in
[docs/demo/files](docs/demo/files).

<details open>
<summary><b>Formats, tables, JSONPath, and facts</b></summary>

A CSV row is an object keyed by the header; XML/HTML attributes are `.&name`, namespaces `.@namespace`, TOML/YAML/CBOR
tags `.@tag`, and comments `.@comment`.

![stury querying CSV to Markdown, converting TOML to YAML, and querying XML with jq and JSONPath](docs/demo/formats.gif)

```sh
# Query CSV and render as a Markdown table
stury --to markdown 'select(.country == "NO") | {city, population}' cities.csv

# Convert TOML to YAML, keeping comments and datetimes
stury --to yaml . server.toml

# Read XML attributes/namespaces, or query with RFC 9535 JSONPath
stury -c '.feed.entry | {id: .&id, ns: .@namespace, title}' feed.xml
stury --jsonpath -r '$.feed.entry.title' feed.xml
```

</details>

<details>
<summary><b>Lossless editing</b></summary>

`stury edit FILTER FILE` replaces only the values the filter changes and copies every untargeted byte verbatim. Pass
`-i` / `--in-place` to rewrite files, `--check` to test for changes, or `--diff` to preview them.

![stury editing JSONC, HTML, and YAML while preserving comments and formatting](docs/demo/edit.gif)

```sh
stury edit '.port = 9090 | .hosts += ["c"]' config.jsonc
stury edit '(css("a.ad") | .&href) = "/sale"' page.html
stury edit --diff '.replicas = 5' deploy.yaml
```

</details>

<details>
<summary><b>Schema validation, sampling, and diff</b></summary>

Validate any format against JSON Schema Drafts 4–2020-12, sample valid inputs, generate Odin types, or compare two
files or two schemas.

![stury validating NDJSON against a JSON Schema, sampling instances, and diffing JSON](docs/demo/schema.gif)

```sh
stury check --schema user.schema.json users.ndjson
stury schema sample --count 2 --seed 1 user.schema.json
stury schema diff --compat backward v1.schema.json v2.schema.json
stury diff old.json new.json
```

</details>

<details>
<summary><b>Joins, redaction, binary formats, and pinned plans</b></summary>

```sh
# Multi-source join (--with NAME=[FORMAT:]PATH)
stury --with owners=csv:owners.csv \
  '($owners | index_by(.team)) as $idx | .[] | . + {owner: lookup($idx; .team).owner}' services.yaml

# RFC 9457 problem diagnostics with RFC 6901 field redaction, and source provenance
stury check --schema schema.json --report problem --redact /auth/token config.json
stury --where '.services[].port' config.yaml

# Round-trip MessagePack / CBOR, or pin and replay a deterministic execution plan
printf '{"service":"api","retries":3}\n' | stury fmt --to msgpack | stury --from msgpack '.retries'
stury --plan-out query.plan 'select(.status >= 500) | .id' logs.ndjson
stury --plan-file query.plan 'select(.status >= 500) | .id' logs.ndjson
```

</details>

## Performance

stury is built to touch only the bytes a query needs — single-pass SIMD scans, lazy string decoding, byte-preserving
edits, and multi-core record pipelines — with `1.7 ms` cold startup on macOS.

A few concrete workloads on an Apple M5 Max (strict validation, 0 parity diffs across all tools):

| Task | stury | Against peers |
| --- | --- | --- |
| Query 33 MiB NDJSON logs (CLI) | **7.3 ms** | `32×` faster than `jaq` (`237 ms`), `35×` faster than `jq` (`254 ms`) |
| Filter 25 MiB CSV table (CLI) | **4.6 ms** | `7.8×` faster than `qsv` (`36 ms`), `41×` faster than `mlr` (`189 ms`) |
| Query YAML / XML / HTML files (CLI) | **3.8–19 ms** | `3–16×` faster than `dasel`, `xmllint`, and `htmlq` |
| Parse JSON to a DOM (1T library) | **1.4–25 GB/s** | `2.2–2.4×` faster than `simdjson`, `yyjson`, and `sonic-rs` (11 shapes) |
| Validate JSON Schema (1T library) | **up to 3.2 GB/s** | `2.7×` faster than `Blaze`, `3.6×` faster than `jsonschema-rs` (18/18 schemas) |
| Lossless config/HTML edit (1T library) | **13–35 GB/s** | `41×` faster than `toml_edit`, `47×` faster than `lol_html` |

stury isn't fastest at every single row — for example, `html5ever` and `lexbor` serialize HTML faster, and
non-validating `pugixml` builds some XML trees faster. Full numbers, methodology, and honest trade-offs are in
[docs/benchmarks.md](docs/benchmarks.md).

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
| [docs/benchmarks.md](docs/benchmarks.md) | full benchmark figures, methodology, peer versions, and honest trade-offs |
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
