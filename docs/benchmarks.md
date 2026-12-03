# Benchmarks

How **stury 0.3.0** performs on everyday command-line jobs and in-process library workloads, measured against
established C, C\+\+, Rust, Go, and Python tools on identical inputs with verified output parity.

To run local A/B regression probes across commits with `stury-bench`, see [bench/README.md](../bench/README.md) (the
external cross-tool peer scripts used for the tables below are not yet vendored into this repository).

---

## At a Glance

Measured on an Apple M5 Max (18 cores, macOS `arm64`, NEON). Every tool ran with strict output/checksum parity checked
before timing. CLI rows ran `stury` with its default automatic thread scaling (no `--threads 1` flag — scaling across
cores on large parallelizable inputs `>= 4 MiB`, or `>= 128 KiB` for `check` NDJSON, and running `1T` on smaller or
single-document serial workloads) against each peer's default CLI invocation; library rows are strictly single-threaded
(`1T`) unless marked `6T`.

### Real-World CLI Workloads (`hyperfine --warmup 2 --min-runs 5`, median wall time)

| Job | Input | `stury` `1T` | `stury` `6T` | `stury` `18T` | Peer tools (default CLI) |
| --- | --- | ---: | ---: | ---: | --- |
| Extract field from NDJSON logs | 32 MiB | **31.2 ms** | **9.4 ms** | **7.5 ms** | `jaq` 227 ms (`1T`) · `jq` 245 ms (`1T`) · `gojq` 409 ms (`1T`) |
| Validate 32 MiB NDJSON | 32 MiB | **10.6 ms** | **4.2 ms** | **4.2 ms** | `jaq` 127 ms (`1T`) · `gojq` 210 ms (`1T`) · `jq` 229 ms (`1T`) |
| Filter rows from CSV table (whole-row / projected) | 16 MiB | **22.7 / 65.6 ms** | **7.7 / 15.1 ms** | **6.7 / 11.2 ms** | `qsv` 35.3 ms (default) · `mlr` 176 ms (`1T`) · `jq` 220 ms (`1T`) |
| Convert CSV to JSON (`--infer` typed / untyped) | 16 MiB | **34.0 / 26.3 ms** | **10.7 / 9.5 ms** | **8.7 / 8.5 ms** | `mlr` 283 ms (`1T`, typed) |
| Query YAML config (`logs`) | 7.9 MiB | **19.4 ms** | — | — | `dasel` 361 ms (`1T`, `19×`) |
| Query TOML lockfile (`uv.lock`) | 3.1 MiB | **5.3 ms** | — | — | `dasel` 40.8 ms (`1T`, `7.7×`) |
| Count XML records (`logs.xml`) | 11.3 MiB | **13.7 ms** | — | — | `xmllint` 66.5 ms (`1T`, `4.8×`) |
| Select HTML table cell | 7.9 MiB | **40.7 ms** | — | — | `htmlq` 130 ms (`1T`, `3.2×`) |
| `--version` startup (warmed, `--warmup 2`) | — | **1.5 ms** | — | — | `jaq` 2.1 ms (`1T`) · `jq` 2.3 ms (`1T`) |

### In-Process Library Highlights (`1T` unless noted)

| Workload | `stury` | Against peers (geomean) |
| --- | --- | --- |
| **JSON DOM build** (11 shapes, `arm64` NEON, lazy strings) | `1.4–25.0 GB/s` (`13.9 GB/s` 6T `logs`) | `2.35×` `yyjson` · `2.16×` `simdjson` (NEON) · `2.33×` `sonic-rs` |
| **JSON Schema** (18/18 supported schemas) | up to `3.20 GB/s` | `2.68×` `Blaze` (`6.30×` all-errors) · `3.57×` `jsonschema-rs` · `6.05×` `boon` |
| **Streaming NDJSON validate** (`logs`) | `5.27 GB/s` (1T) · `24.1 GB/s` (6T) | `1.95×` 1T / `6.86×` 6T `simdjson parse_many` |
| **TOML / YAML / XML / HTML DOM build** | `0.30–2.38 GB/s` | `7.3×` Rust `toml` · `1.9×` `rapidyaml` · `6.3×` `libxml2` · `1.08×` `lexbor` |
| **CBOR / MessagePack DOM build** | `2.4–6.5 GB/s` (`12–13 GB/s` 6T) | `4.1×` `minicbor` · `6.4×` `rmpv` · `8.3×` `msgspec` |
| **Lossless byte-preserving edit** | `12.8–34.8 GB/s` | `41×` `toml_edit` (TOML) · `47×` `lol_html` (HTML) |

---

## Trade-Offs & Where Peers Win

stury enforces strict validation and round-trip fidelity by default, and isn't fastest on every workload:

| Area | Faster peer | Why |
| --- | --- | --- |
| **JSON DOM build on AVX-512 x86-64** | `simdjson` (AVX-512 `zmm`) | The headline `2.16×` vs `simdjson` ratio is measured on Apple Silicon (`arm64` NEON) with stury's lazy string decoding. On x86-64, stury dispatches specialized 256-bit AVX2 walk states (`V3`) and does not yet ship an AVX-512 (`zmm`) tier, so `simdjson`'s AVX-512 kernel leads on AVX-512 CPUs. |
| **HTML serialization** (`write doc`) | `html5ever` (`0.84–1.39 GB/s`), `lexbor` (`0.51–0.68 GB/s`) vs stury (`0.14–0.26 GB/s`) | stury verifies round-trip equivalence while serializing HTML. |
| **XML DOM build** (vs non-validating) | `pugixml` (`0.79×` geomean 1T) & `quick-xml` on `osm` write | `pugixml`/`quick-xml` skip XML name, attribute, entity, and namespace validation enforced by stury, `expat`, and `libxml2`. |
| **Escape-heavy JSON read** (`escape.json`) | `yyjson` (`0.86` vs `0.73 GB/s`) | stury decodes escapes lazily on read; `yyjson` decodes eagerly during build. |
| **Full-file JSON skip & 16 B NDJSON** | `simdjson` On-Demand / `iterate_many` on early `wide.json` & 1T `docs.ndjson` | `simdjson` skips unvisited numbers/escapes without validating them (`stury` `stop_early` answers early `wide.json` in `39 ns`, and 6T `docs.ndjson` hits `4.91 GB/s`). |
| **MessagePack float-heavy struct marshal** | `rmp-serde` on `canada` (`6.07` vs `2.69 GB/s`) and `twitter` (`9.09` vs `6.97 GB/s`) | Monomorphized Rust encode paths vs runtime-plan reflection (`stury` leads on `logs` and `citm`). |
| **Prebuilt single-item YAML / HTML lookup** | `rapidyaml` (`14 ns` vs `125 ns`) · `scraper` / `lexbor` first-cell (`145–166 ns` vs `208 ns`) | Specialized DOM pointer layouts (`stury` wins `build+query` and late lookups by wide margins). |
| **JSON Schema `krakend` regex** | `Blaze`, `jsonschema-rs`, `boon` accept it | stury refuses invalid ECMA-262 `u`-flag escape `\&` at compile time. |

---

## Environment & Methodology

- **Machine:** Apple M5 Max (18 cores, 128 GiB RAM), macOS 27.2 (Darwin 27.2.0, `arm64` NEON).
- **Compiler:** Odin `dev-2026-11:31ce7c0a5` (LLVM 22), `-o:speed` (CLI binary linked only against `libSystem.B.dylib`).
- **CLI protocol:** `hyperfine 1.20.0` (`--warmup 2 --min-runs 5`, `-N` / `shell=none`) across 63 cases (59 canonical across `jq`, `csv`, `xml`, `yaml`, `html`, `toml` + 4 `showcase` cases). Because every case runs with `--warmup 2`, all CLI timings — including `--version` process startup — are **warm-cache (post-warmup)** wall times rather than cold-disk launches. `stury` ran with its default automatic thread scaling (not `--threads 1`), parallelizing eligible inputs `>= 4 MiB` (`>= 128 KiB` for `check` NDJSON) while small inputs and single-document YAML, TOML, and HTML run `1T`; peers ran with their default CLI flags (`jq`, `jaq`, `gojq`, `mlr`, `dasel`, `xmllint`, and `htmlq` are `1T`; `qsv` uses its default threading). Every case exited 0 with **0 parity diffs**.
- **Library protocol:** Best of 3 interleaved rounds of each binary's built-in median of 10 timed calls after 2 warm-ups (edits: best of 3 commits × 3 interleaved rounds). Strict 64-bit FNV-1a checksum parity unless noted.
- **Harness status:** The cross-tool CLI and library peer drivers are currently external scripts not yet vendored into this repository; in-repo `bench/` provides the deterministic Odin A/B harness (`stury-bench`, see [bench/README.md](../bench/README.md)).

<details>
<summary><b>Peer tool and library versions</b></summary>

| Category | Peers |
| --- | --- |
| **CLI** | `jq-1.8.2`, `jaq 3.0.0`, `gojq 0.12.19` (`go1.26.1`), `mlr 6.18.1`, `qsv 20.1.0` (Rust 1.95, jemalloc), `dasel 3.10.1`, `htmlq 0.4.0`, `xmllint` (`libxml 20913`) |
| **JSON** | `simdjson v5.0.5` (C\+\+17, AppleClang 21 `-O3 -DNDEBUG`), `yyjson 0.13.0` (C, `-O3 -DNDEBUG`), `sonic-rs 0.5.10` (Rust release, Fat LTO, `codegen-units=1`), `serde_json 1.0.154` |
| **Schema & Model** | `Blaze` (`sourcemeta/blaze` `db923e9b`, C\+\+20 `-O3 -mcpu=native`, Fat LTO, mimalloc), `jsonschema-rs 0.60.2`, `boon 0.6.1`, `garde 0.23.0` + `serde_json 1.0.154`, `msgspec 0.22.0` (CPython 3.13, GC off), `pydantic 2.14.2` (CPython 3.13, GC off) |
| **CBOR & MessagePack** | `minicbor 2.3.1`, `ciborium 0.2.2`, `tinycbor v7.1` (C, no DOM), `QCBOR v1.6.1` (C, no DOM, no UTF-8 check), `libcbor v0.15.0` (C, no UTF-8 check), `cbor2 6.2.0`, `rmp-serde 1.3.1` / `rmpv 1.3.1` (`rmp 0.8.15`), `msgspec 0.22.0` |
| **DSV & TOML** | `simd-csv 0.14.0` (Rust NEON streaming), Rust `csv 1.4.0`, Python 3.13 `_csv`, Rust `toml 1.2.1` (`fast_hash`), `toml_edit 0.25.19`, `toml++ v3.4.0`, `toml11 v4.4.0`, Python `tomllib` / `tomli_w 1.2.0` |
| **YAML, XML, HTML** | `rapidyaml 0.16.0`, `libfyaml 1.0.0-rc2` (NEON), `libyaml 0.2.5`, `saphyr`, `serde_yaml_ng 0.10.0`, `pugixml v1.15` (non-validating), `quick-xml 0.42.0` (non-validating), `libxml2 2.16`, `libexpat`, `roxmltree 0.21.2`, `lexbor 3.0.1`, `gumbo 0.10.1`, `html5ever 0.40.1`, `scraper 0.29.0`, `lol_html 3.0.3` |

</details>

---

## Detailed Results

<details open>
<summary><b>1. CLI Benchmarks (63 Cases)</b></summary>

Speedup `> 1.00×` means `stury` is faster (`peer_ms / stury_ms`). In the tables below, `auto` means `stury` ran with its default automatic thread scaling (no `--threads 1` flag); `auto (1T)` means default invocation where the workload is below the 4 MiB auto-pool threshold or uses a single-threaded single-document parser (YAML, TOML, HTML).

### Canonical Summary (59 Cases Across 6 Suites)

| Peer Tool (Threads) | `stury` Threads | Cases | Geomean (`peer / stury`) | Min | Max | Parity Diffs |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `jq` (`1T`) | `auto` (not `--threads 1`) | 32 | **19.63×** | 3.47× | 212.37× | 0 |
| `jaq` (`1T`) | `auto` (not `--threads 1`) | 30 | **10.66×** | 1.70× | 154.60× | 0 |
| `gojq` (`1T`) | `auto` (not `--threads 1`) | 30 | **13.31×** | 2.82× | 112.74× | 0 |
| `mlr` (`1T`) | `auto` (not `--threads 1`) | 4 | **34.69×** | 16.67× | 50.70× | 0 |
| `qsv` (default) | `auto` (not `--threads 1`) | 3 | **7.70×** | 7.22× | 8.10× | 0 |
| `dasel` (`1T`) | `auto` (`1T` single-doc YAML/TOML) | 13 | **10.96×** | 4.51× | 25.58× | 0 |
| `xmllint` (`1T`) | `auto` (`1T` single-doc XML) | 6 | **3.93×** | 2.76× | 4.91× | 0 |
| `htmlq` (`1T`) | `auto` (`1T` HTML) | 2 | **3.18×** | 3.17× | 3.19× | 0 |

### Representative Case Timings (ms, lower is better)

| Suite | Case | `stury` Threads | `stury` | Peers (`ms`, speedup) |
| :--- | :--- | :--- | ---: | :--- |
| `jq` | `logs_id` | `auto` | **4.23** | `jaq` 63.98 (15.11×) · `jq` 74.06 (17.50×) · `gojq` 97.54 (23.04×) |
| `jq` | `logs_pretty` | `auto` | **5.05** | `jaq` 90.99 (18.01×) · `gojq` 118.08 (23.37×) · `jq` 216.64 (42.88×) |
| `jq` | `ndjson_all` | `auto` | **3.96** | `jaq` 79.05 (19.95×) · `gojq` 131.50 (33.19×) · `jq` 202.43 (51.09×) |
| `jq` | `jsonc_id` | `auto` | **4.41** | `jaq` 376.43 (85.30×) · `jq` 394.36 (89.36×) · `gojq` 412.88 (93.55×) |
| `jq` | `filter_select` | `auto` | **4.25** | `jaq` 62.31 (14.66×) · `gojq` 64.58 (15.19×) · `jq` 73.40 (17.27×) |
| `jq` | `filter_group` | `auto` | **9.72** | `jaq` 62.44 (6.42×) · `gojq` 70.44 (7.25×) · `jq` 113.54 (11.68×) |
| `jq` | `regex_test` | `auto` | **4.99** | `gojq` 70.00 (14.03×) · `jq` 104.23 (20.90×) · `jaq` 139.94 (28.06×) |
| `jq` | `regex_gsub_raw` | `auto` | **11.01** | `gojq` 1241.18 (112.74×) · `jaq` 1702.10 (154.60×) · `jq` 2338.15 (212.37×) |
| `jq` | `twitter_names` | `auto (1T)` | **2.48** | `jaq` 4.23 (1.70×) · `gojq` 7.00 (2.82×) · `jq` 8.61 (3.47×) |
| `csv` | `cols_raw` | `auto` | **4.31** | `qsv` 34.89 (8.10×) · `mlr` 180.38 (41.89×) · `jq` 577.12 (134.02×) |
| `csv` | `filter_raw` | `auto` | **4.61** | `qsv` 35.92 (7.79×) · `mlr` 188.62 (40.92×) · `jq` 231.90 (50.31×) |
| `csv` | `to_json` (untyped vs `mlr` typed; `--infer` typed: 34.0/10.7/8.7 ms `1T/6T/18T`) | `auto` | **5.59** | `mlr` 283.42 (50.70× untyped; 8.3–33× with `--infer`) |
| `xml` | `xml_count` | `auto (1T)` | **13.58** | `xmllint` 66.65 (4.91×) |
| `xml` | `xml_osm_user_raw` | `auto (1T)` | **3.81** | `xmllint` 10.51 (2.76×) |
| `yaml` | `yaml_logs_id` | `auto (1T)` | **18.89** | `dasel` 365.86 (19.36×) |
| `yaml` | `yaml_stripe_paths` | `auto (1T)` | **14.79** | `dasel` 203.54 (13.76×) |
| `toml` | `toml_uv_names` | `auto (1T)` | **4.54** | `dasel` 42.04 (9.25×) |
| `toml` | `toml_logs_ids` | `auto (1T)` | **16.30** | `dasel` 206.63 (12.68×) |
| `html` | `html_first_cell_raw` | `auto (1T)` | **42.56** | `htmlq` 135.66 (3.19×) |
| `showcase` | `showcase_ndjson_33m_raw` | `auto` | **7.31** | `jaq` 236.67 (32.38×) · `jq` 254.41 (34.81×) · `gojq` 443.68 (60.70×) |
| `showcase` | `showcase_check_ndjson_33m` | `auto` | **4.39** | `jaq` 137.73 (31.34×) · `gojq` 229.33 (52.18×) · `jq` 244.18 (55.56×) |

</details>

<details>
<summary><b>2. JSON, JSON Schema &amp; Streaming Models</b></summary>

### JSON DOM Build, Read-All, and Key-Lookup (11 Shapes, GB/s)

| Fixture | Size | `stury` 1T Build | `stury` 6T Build | `yyjson` Build | `simdjson` Build | `sonic-rs` Build | `stury` Read | `yyjson` Read | `stury` Key | `yyjson` Key |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `logs.json` | 8.0 MiB | **4.33** | **13.93** | 2.74 | 2.51 | 2.95 | **3.36** | 2.25 | **3.46** | 2.13 |
| `twitter.json` | 617 KiB | **6.20** | — | 4.57 | 5.02 | 2.74 | **4.63** | 3.55 | **4.78** | 3.36 |
| `citm_catalog.json` | 1.6 MiB | **9.21** | — | 4.85 | 5.53 | 3.54 | **6.56** | 3.96 | **6.25** | 3.72 |
| `canada.json` | 2.1 MiB | **4.30** | — | 1.98 | 1.72 | 1.83 | **1.74** | 1.59 | **3.69** | 1.53 |
| `wide.json` | 8.0 MiB | **5.34** | — | 2.37 | 1.83 | 2.08 | **2.65** | 1.97 | **3.97** | 1.95 |
| `pretty.json` | 11.8 MiB | **4.74** | — | 2.66 | 2.22 | 1.62 | **3.19** | 2.12 | **3.63** | 1.96 |
| `nested.json` | 16.0 MiB | **2.90** | — | 1.72 | 1.43 | 1.48 | **1.50** | 1.24 | **2.07** | 1.24 |
| `deep.json` | 8.0 MiB | **1.40** | — | 0.59 | 0.54 | 0.19 | **1.00** | 0.22 | **1.16** | 0.22 |
| `escape.json` | 8.0 MiB | **1.87** | — | 1.02 | 0.70 | 1.00 | 0.73 | **0.86** | **1.25** | 0.86 |
| `utf8.json` | 8.0 MiB | **9.86** | — | 1.17 | 5.18 | 7.28 | **6.70** | 1.15 | **9.09** | 1.12 |
| `longtext.json` | 8.0 MiB | **25.03** | — | 4.61 | 7.72 | 12.19 | **12.70** | 4.64 | **24.24** | 4.70 |
| **Geomean vs peer** | — | — | — | **2.35×** | **2.16×** | **2.33×** | **1.77×** `yy` · **1.68×** `simd` · **2.08×** `sonic` | — | **2.44×** `yy` · **2.34×** `simd` · **2.75×** `sonic` | — |

- **Zero-alloc validate (1T):** `4.60 GB/s` (`logs`, 6T `16.85 GB/s`), `6.71 GB/s` (`twitter`), `11.21 GB/s` (`citm`), `10.30 GB/s` (`canada`), `26.57 GB/s` (`longtext`). JSONC/JSON5 `logs`: `4.29`/`3.47 GB/s` (1T), `15.63`/`9.11 GB/s` (6T).
- **Typed Unmarshal (3 shapes geomean):** borrow **2.68×** `sonic-rs` / **3.26×** `serde_json`; copy **2.34×** `sonic-rs` / **2.87×** `serde_json` (`logs` 4.28/2.81, `twitter` 4.74/4.31, `citm` 8.27/6.80 GB/s).
- **NDJSON Records (`logs.ndjson`):** validate **5.27 GB/s** (1T) / **24.13 GB/s** (6T) vs `simdjson parse_many` `2.70` (1T) / `3.52` (threaded); per-record build **4.79** (1T) / **16.86 GB/s** (6T).
- **Document Write & Marshal:** compact doc write `16.18–44.41 GB/s` (**7.99×** `yyjson`, **21.64×** `simdjson` DOM, **8.09×** `sonic-rs`); pretty doc write `6.62–42.91 GB/s` (**5.89×** `yyjson`, **7.34×** `sonic-rs`); typed marshal `2.52–7.56 GB/s`.

### JSON Schema Validation (18 Supported Schemas, GB/s)

| Mode | Geomean vs `Blaze` | Geomean vs `jsonschema-rs` | Geomean vs `boon` (16 schemas) | Selected Rows (`stury` / `Blaze` / `jsonschema-rs` / `boon`, GB/s) |
| :--- | ---: | ---: | ---: | :--- |
| **Verdict (first error)** | **2.68×** (18/18) | **3.57×** (18/18) | **6.05×** (16/16) | `logs`: **1.57** / 0.54 / 0.45 / 0.29 · `openapi`: **1.33** / 0.59 / 0.40 / 0.28 · `geojson`: **1.09** / 0.29 / 0.39 / 0.12 · `aws-cdk`: **3.20** / 0.74 / 0.53 / 0.49 |
| **All errors (sink)** | **6.30×** (18/18) | **3.49×** (18/18) | **5.75×** (16/16) | `logs`: **1.58** / 0.26 / 0.44 / 0.29 · `openapi`: **1.24** / 0.34 / 0.40 / 0.30 · `applicator`: **0.28** / 0.05 / 0.11 / 0.06 · `ansible-meta`: **0.50** / 0.01 / 0.24 / 0.04 |

### Streaming Model Load & Direct Dump (8.0 MiB NDJSON, GB/s)

| Operation | Shape | `stury` | `msgspec` | `garde` (`serde_json`) | `pydantic` |
| :--- | :--- | ---: | ---: | ---: | ---: |
| Load valid | `logs` / `twitter` | **1.37** / **1.94** | 0.30 / 1.12 | 0.28 / 0.94 | 0.22 / 0.86 |
| Load invalid (all errors) | `logs` / `twitter` | **1.15** / **1.93** | — | 0.28 / 0.91 | 0.13 / 0.64 |
| Direct `json.dump` | `logs` / `twitter` | **3.68** / **5.65** | 1.07 / 1.87 | 1.30 / 1.53 | 0.30 / 0.51 |

</details>

<details>
<summary><b>3. Binary Formats (CBOR &amp; MessagePack)</b></summary>

### CBOR (`logs.cbor` 7.0 MiB, `twitter.cbor` 393 KiB, `citm.cbor` 334 KiB, `logs.seq.cbor` 36,992 items)

- **Validate (RFC 8949 + UTF-8):** `5.20` (1T) / `26.78 GB/s` (6T) on `logs.cbor`; `5.88 GB/s` (`twitter`); `3.09 GB/s` (`citm`).
- **DOM Build (3-shape geomean):** **4.09×** `minicbor`, **3.73×** `QCBOR` (no DOM, no UTF-8), **5.41×** `tinycbor` (no DOM), **7.82×** `libcbor` (no UTF-8), **10.9×** `ciborium` (`logs`: **4.78** 1T / **12.18** 6T vs `minicbor` `1.23`, `ciborium` `0.43 GB/s`).
- **Typed Unmarshal & Marshal (`logs.cbor`):** borrow **3.29** / copy **2.27 GB/s** vs `minicbor` `1.67` / `1.28`; `.Preferred` marshal **7.47 GB/s** vs `minicbor` `4.25`, `ciborium` `3.45`.
- **Concatenated Records (`logs.seq.cbor`):** 1T validate **5.03**, build **2.94**, scan **1.61 GB/s**; 6T validate **28.78**, build **8.12**, scan **5.83 GB/s**.
- **Edit & Model:** 1,000 scalar edits `27.34 GB/s`; `cbor.load` `1.13 GB/s`, `cbor.dump` `4.28 GB/s`.

### MessagePack (`logs`, `twitter`, `citm`, `canada`, `logs.seq.msgpack`)

- **Validate:** `logs` **5.83** (1T) / **14.84 GB/s** (6T) vs `rmp-serde` `1.27 GB/s`; `twitter` **7.58**, `citm` **3.38**, `canada` **4.66 GB/s**.
- **DOM Build (4-shape geomean):** **8.30×** `msgspec.msgpack`, **6.42×** `rmpv` (`logs`: **5.58** 1T / **13.05 GB/s** 6T).
- **Typed Unmarshal & Marshal:** borrow `logs` **3.85** vs `rmp-serde` `1.56` (`2.48×`), `twitter` **4.16** vs `1.75`, `citm` **2.23** vs `1.27`. Marshal `.Compact` `logs` **6.71** vs `rmp-serde` `4.84`, `citm` **3.98** vs `2.75`; `rmp-serde` leads on `twitter` (`9.09` vs `6.97`) and `canada` (`6.07` vs `2.69`).
- **Records, Edit & Model:** `logs.seq.msgpack` validate **5.69** (1T) / **9.19 GB/s** (6T); 1,000 scalar edits `29.59 GB/s`; `msgpack.load` `1.23 GB/s`, `msgpack.dump` `3.95 GB/s`.

</details>

<details>
<summary><b>4. Tabular &amp; Config Formats (CSV/TSV, TOML, YAML)</b></summary>

### DSV (`table.csv` 16 MiB, `table.tsv` 8 MiB, `text.csv` 16 MiB, `wide.csv` 8 MiB)

- **Validate (1T / 6T):** `table.csv` **16.6** / **60.3**, `table.tsv` **16.7** / **87.9**, `text.csv` **6.6** / **32.8**, `wide.csv` **20.3** / **68.8 GB/s**.
- **DOM Build (1T / 6T):** `3.38–5.27 GB/s` (1T), `13.80–21.37 GB/s` (6T).
- **3-of-200 Column Scan (`wide.csv`):** `stury scan` **1.17 ms** vs `simd-csv` `2.10 ms`, Rust `csv` `6.27 ms`, Python `csv` `45.21 ms`.
- **Typed Unmarshal (copy):** `table.csv` **1.38** (1T) / **6.66 GB/s** (6T) vs `simd-csv` `0.75`, Rust `csv` `0.54`. Byte-preserving 1,000-cell edit: `27.3–37.9 GB/s`.

### TOML (`logs.toml`, `uv-lock-airflow.toml`, `cargo-lock-zed.toml`, `pyproject-airflow.toml`)

| Operation | `stury` (GB/s) | Geomean vs Peers (4 files) |
| :--- | :--- | :--- |
| **DOM Build** | `1.28–2.38` | **7.28×** Rust `toml` · **15.9×** `toml++` · **93.9×** `tomllib` · **141×** `toml11` |
| **Typed Unmarshal** (`logs.toml`) | **1.21** borrow / **1.00** copy | **5.40×** / **4.63×** Rust `toml` · **75.3×** `msgspec.toml` |
| **Typed Marshal** (`logs.toml`) | **6.31** unsorted | **7.39×** Rust `toml` (`0.85 GB/s`) |
| **Byte-Preserving Edit** | `13.84–34.79` | **41.3×** geomean vs `toml_edit` (up to **76.0×** on `logs.toml`) |

### YAML (`logs.yaml`, `twitter.yaml`, `citm.yaml`, `openapi-stripe.yaml`)

- **DOM Build (4-file geomean):** **1.86×** `rapidyaml`, **6.59×** `libfyaml`, **6.43×** `libyaml`, **7.17×** `saphyr` (`0.44–0.75 GB/s`).
- **Typed Unmarshal & Marshal:** borrow/copy `logs.yaml` **0.66** / **0.60 GB/s** (**8.85×** / **8.00×** `serde_yaml_ng`); typed block marshal **1.74 GB/s** (**3.96×** `rapidyaml`, **14.9×** `serde_yaml_ng`).
- **Multi-Doc `---` Streams & Edit:** `k8s-prometheus-operator.yaml` validate **1.50** (1T) / **3.15 GB/s** (6T), build **1.10 GB/s** vs `rapidyaml` `0.41`; 1,000 scalar edits on `logs.yaml` `1.07 GB/s`.

</details>

<details>
<summary><b>5. Markup Formats (XML 1.0 &amp; HTML5)</b></summary>

### XML 1.0 (`logs.xml` 11.3 MiB, `osm-beatty.xml` 1.4 MiB, `nasa.xml` 23.9 MiB)

*`pugixml` (`_nv`) and `quick-xml` (`_nv`) are non-validating: they skip XML name, attribute, entity, and namespace checks enforced by `stury`, `expat`, `libxml2`, and `roxmltree`.*

| Operation | `stury` (GB/s) | Geomean vs Peers (3 files) |
| :--- | :--- | :--- |
| **Validate (1T)** | `2.02–2.25` | **6.26×** `expat` · **3.90×** `libxml2` SAX · **2.41×** `quick-xml` (`_nv`) |
| **DOM Build (1T / 6T)** | `1.64–2.21` / `2.51–6.38` | **6.32×** `libxml2` · **4.15×** `roxmltree` · **2.16×** `quick-xml` (`_nv`) · **0.79×** `pugixml` (`_nv`) |
| **Typed Unmarshal / Marshal** (`logs.xml`) | **1.29** borrow · **6.77** marshal | **3.49×** unmarshal / **11.1×** marshal vs `quick-xml` |
| **Byte-Preserving Edit** (`logs.xml`) | **19.48** | 1,000 scalar edits |

### HTML5 (`logs.html`, `whatwg-html.html`, `wikipedia-united-states.html`, `wikipedia-world-war-ii.html`)

| Operation | `stury` | Geomean vs Peers (4 files) |
| :--- | :--- | :--- |
| **DOM Build / Read-All** | `0.30–0.55 GB/s` | **1.08×** / **1.24×** `lexbor` · **2.70×** `html5ever` · **5.21×** `gumbo` |
| **Typed Unmarshal** (`logs.html`, 36,973 rows) | **32.1 ms** borrow (`258 MB/s`) · **34.7 ms** copy | — |
| **Doc Write** | `0.14–0.26 GB/s` | `0.34×` `lexbor` · `0.18×` `html5ever` |
| **Byte-Preserving Edit** (`logs.html`, 1,000 set) | **12.82 GB/s** | **46.6×** `lol_html` (`0.275 GB/s`) |

</details>
