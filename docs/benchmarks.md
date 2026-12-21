# Benchmarks

How **stury** performs on everyday command-line jobs and in-process library workloads, compared against established C, C\+\+, Rust, Go, and Python tools on identical inputs with verified output parity.

> **Note:** The CLI tables below are the `0.4.4` baseline and the in-process library tables are the `0.3.0` baseline; both predate the current `0.5.x` cleanup series and await a fresh post-cleanup benchmark run.

The CLI tables below are measured on **stury 0.4.4** across the **102-case full corpus** (`--mode full`, 27 suites covering JSON, JSONC, JSON5, NDJSON, CSV, TSV, YAML, TOML, XML, HTML, CBOR, MessagePack, Parquet, Arrow IPC, XLSX, ODS, HCL2, INI, dotenv, SQL, XPath, JSONPath, JSON Schema, XSD, lossless `edit`, ZSTD/Gzip streaming, multi-file walking, `fmt`, `diff`, `schema infer`, and `inspect`) — including both `auto` and `--threads 1` (`1T`) runs for `stury`. The in-process library tables below are the **0.3.0** external-driver baseline alongside the **0.4.4** HCL2 comparison against Go `hashicorp/hcl/v2` on the same Apple M5 Max machine. All measurements are warm-cache timings from a single Apple M5 Max machine.

To run CLI peer benchmarks locally or on Linux x86-64 / ARM64 CI runners, see [bench/README.md](../bench/README.md#cross-tool-comparisons)
(`make bench-peer` for the self-contained 52-case synthetic suite, or `make bench-fixtures && python3 bench/peer/run.py --mode full` for the full 102-case corpus). Benchmark fixtures live under `/bench/fixtures/` (gitignored; materialize the SHA-256-pinned corpus with [make bench-fixtures](../bench/README.md#materializing-benchmark-fixtures)). For commit-to-commit A/B probes, see [bench/README.md](../bench/README.md).

---

## At a Glance

Measured warm-cache on a single Apple M5 Max (18 cores, macOS `arm64`, NEON). Every tool ran with strict output parity checked before timing. CLI comparisons run `stury` in its default automatic multi-threaded mode (`auto`) and with explicit `--threads 1` (`1T`); `qsv` and `duckdb` use their default threading, and `jq`, `jaq`, `gojq`, `mlr`, `dasel`, `yq`, `xmllint`, `xmlstarlet`, and `htmlq` run `1T`. Library rows are single-threaded (`1T`) unless marked `6T`.

### Real-World CLI Workloads (`hyperfine 2.0.0 --warmup 2 --min-runs 5`, median warm-cache wall time; `stury 0.4.4`)

| Job | Input | `stury` `1T` | `stury` `auto` | Peer tools (default CLI unless noted) |
| --- | --- | ---: | ---: | --- |
| Extract field from NDJSON logs (`showcase_ndjson_33m_raw`) | 32 MiB | **31.4 ms** | **5.9 ms** | `jaq` 239 ms · `jq` 258 ms · `gojq` 439 ms |
| Validate 32 MiB NDJSON (`showcase_check_ndjson_33m`) | 32 MiB | **11.7 ms** | **4.5 ms** | `jaq` 137 ms · `gojq` 234 ms · `jq` 246 ms |
| Pick 3 keys from wide JSON (342k keys, direct projection) | 8.0 MiB | **4.5 ms** | **4.5 ms** | `jaq` 39.4 ms (`8.8×`) · `gojq` 79.4 ms (`18×`) · `jq` 81.5 ms (`18×`) |
| Sparse nested query (partial DOM + jq VM) | 16.0 MiB | **9.3 ms** | **8.1 ms** | `jaq` 97.6 ms (`12×`) · `gojq` 136 ms (`17×`) · `jq` 178 ms (`22×`) |
| Conditional-whole NDJSON filter (`4.8%` match) | 8.0 MiB | **8.0 ms** | **3.7 ms** | `jaq` 49.5 ms · `gojq` 72.0 ms · `jq` 77.2 ms |
| Filter rows from CSV table (whole-row / projected) | 16 MiB | **7.1 / 6.4 ms** | **3.9 / 3.7 ms** | `qsv` 38.2 / 34.9 ms (default) · `mlr` 174 / 191 ms · `jq` 235 / 584 ms |
| SQL `GROUP BY` aggregate over CSV (`table.csv`, 243k rows) | 16 MiB | **25.5 ms** | **5.4 ms** | `duckdb` 90.7 ms (`16.7×` auto, `3.6×` 1T) |
| SQL hash join + `GROUP BY` over NDJSON (`logs.ndjson` ⋈ dim) | 8.0 MiB | **9.6 ms** | **4.2 ms** | `duckdb` 42.7 ms (`10.2×` auto, `4.5×` 1T) |
| Convert CSV to ZSTD Parquet (`table.csv`, 243k rows) | 16 MiB | **101.7 ms** | **40.0 ms** | `duckdb` 138.5 ms (`3.5×` auto, `1.4×` 1T) |
| Filter Parquet rows (`table.parquet`, `qty >= 9500`) | 243k rows | **10.3 ms** | **6.0 ms** | `duckdb` 13.0 ms (`2.17×` auto, `1.27×` 1T) |
| Query HCL2 Terraform (`infra.tf`, 2,000 resources) | 610 KiB | **3.4 ms** | **3.4 ms** | `yq` 81.1 ms (`24×`) |
| Query INI config (`services.ini`, 12,000 sections) | 1.0 MiB | **4.9 ms** | **5.0 ms** | `yq` 190 ms (`38×`) |
| Query YAML config (`logs.yaml`) | 7.9 MiB | **16.7 ms** | **16.3 ms** | `dasel` 359 ms (`22×`) |
| Query TOML lockfile (`uv-lock-airflow.toml`) | 3.1 MiB | **4.0 ms** | **4.1 ms** | `dasel` 41.8 ms (`10×`) |
| Count XML records (`logs.xml`, jq vs `--xpath`) | 11.3 MiB | **12.0 / 48.6 ms** | **11.9 / 47.0 ms** | `xmllint` 66.1 ms (`5.6×` jq / `1.41×` XPath) · `xmlstarlet` 75.0 ms |
| Validate XML against XSD (`logs.xml` + `logs.xsd`) | 11.3 MiB | **25.8 ms** | **26.4 ms** | `xmllint --schema` 77.9 ms (`2.95×`) |
| Lossless byte-preserving edit (`logs.json` / `logs.toml` / `infra.tf`) | 8.0 / 8.7 / 0.6 MiB | **11.9 / 18.6 / 4.1 ms** | **11.0 / 17.9 / 4.1 ms** | `jaq` 60.5 ms (`5.5×`) · `dasel` 402 ms (`22×`) · `yq` 148 ms (`36×`) |
| Stream ZSTD / Gzip NDJSON filter (`status >= 450`) | 8.0 MiB raw | **19.3 / 14.1 ms** | **12.4 / 8.9 ms** | `zstd\|jaq` 83.3 ms (`6.7×`) · `gzip\|jq` 71.1 ms (`8.0×`) |
| Multi-file query across 64 JSON files (`.logs[].id`) | 8.0 MiB (64 files) | **9.2 ms** | **6.5 ms** | `jaq` 58.8 ms (`9.1×`) · `jq` 72.3 ms (`11.2×`) |
| Select HTML table cell (`logs.html`) | 7.9 MiB | **35.2 ms** | **35.4 ms** | `htmlq` 136 ms (`3.8×`) |
| `--version` startup (warmed, `--warmup 2`) | — | **1.6 ms** | **1.6 ms** | `jaq` 2.1 ms · `jq` 2.3 ms · `gojq` 2.6 ms · `duckdb` 10.7 ms |

### In-Process Library Highlights (stury 0.3.0, external peer drivers, `1T` unless noted)

| Workload | `stury` | Against peers (geomean) |
| --- | --- | --- |
| **JSON DOM build** (11 shapes, `arm64` NEON, lazy strings) | `1.6–27.6 GB/s` (`14.5 GB/s` 6T `logs`) | `2.34×` `yyjson` · `2.11×` `simdjson` (NEON) · `2.30×` `sonic-rs` |
| **JSON Schema** (18/18 supported schemas) | up to `3.33 GB/s` | `2.73×` `Blaze` (`6.36×` all-errors) · `3.61×` `jsonschema-rs` · `6.18×` `boon` |
| **Streaming NDJSON validate** (`logs`) | `6.83 GB/s` (1T) · `36.7 GB/s` (6T) | `2.27×` 1T / `7.98×` 6T `simdjson parse_many` |
| **TOML / YAML / XML / HTML DOM build** | `0.29–2.28 GB/s` | `7.1×` Rust `toml` · `1.8×` `rapidyaml` · `6.3×` `libxml2` · `1.14×` `lexbor` |
| **CBOR / MessagePack DOM build** | `2.5–6.7 GB/s` (`11.9–13.0 GB/s` 6T) | `4.0×` `minicbor` · `6.7×` `rmpv` · `8.4×` `msgspec` |
| **Lossless byte-preserving edit** | `13.4–35.7 GB/s` (up to `56.8 GB/s` CSV) | `43×` `toml_edit` (TOML) · `52×` `lol_html` (HTML) |

---

## Trade-Offs & Where Peers Win

stury enforces strict validation and round-trip fidelity by default, and isn't fastest on every workload:

| Area | Faster peer | Why |
| --- | --- | --- |
| **Parquet SQL aggregation (`parquet_sql_agg`, `1T`)** | `duckdb` (`12.8 ms` vs `stury 1T` `23.7 ms`, `0.54×`; `stury auto` leads at `9.2 ms`, `1.39×`) | DuckDB's vectorized columnar SQL engine leads single-threaded analytical Parquet aggregations (and beats `stury` on the smaller synthetic Parquet file, `12.0` vs `17.4 ms`). |
| **Full-DOM XPath (`--xpath`) on small XML** | `xmllint` (`15.6 ms`, `0.84×`) and `xmlstarlet` (`17.6 ms`, `0.94×`) vs `stury --xpath` (`18.7 ms`) on synthetic `records.xml` | `stury --xpath` walks the full XML DOM (`stury --xpath` leads on 11.3 MiB `logs.xml` at `47.0` vs `66.1 ms`, while `stury`'s jq-style `.logs.log \| length` runs in `11.9 ms`). |
| **JSON DOM build on AVX-512 x86-64** | `simdjson` (AVX-512 `zmm`) | The headline `2.11×` vs `simdjson` ratio is measured on Apple Silicon (`arm64` NEON) with stury's lazy string decoding. On x86-64, stury dispatches specialized 256-bit AVX2 walk states (`V3`) and does not yet ship an AVX-512 (`zmm`) tier, so `simdjson`'s AVX-512 kernel leads on AVX-512 CPUs. |
| **HTML serialization** (`write doc`) | `html5ever` (`0.78–1.40 GB/s`), `lexbor` (`0.49–0.63 GB/s`) vs stury (`0.19–0.37 GB/s`) | stury verifies round-trip equivalence while serializing HTML. |
| **XML DOM build** (vs non-validating) | `pugixml` (`0.80×` geomean 1T) & `quick-xml` on `osm` write | `pugixml`/`quick-xml` skip XML name, attribute, entity, and namespace validation enforced by stury, `expat`, and `libxml2`. |
| **Escape-heavy JSON read** (`escape.json`) | `yyjson` (`0.97` vs `0.82 GB/s`) | stury decodes escapes lazily on read; `yyjson` decodes eagerly during build. |
| **Full-file JSON skip & 16 B NDJSON** | `simdjson` On-Demand / `iterate_many` on early `wide.json` & 1T `docs.ndjson` | `simdjson` skips unvisited numbers/escapes without validating them (`stury` `stop_early` answers early `wide.json` in `35 ns`, and 6T `docs.ndjson` hits `4.94 GB/s`). |
| **MessagePack float-heavy struct marshal** | `rmp-serde` on `canada` (`6.37` vs `3.02 GB/s`) and `twitter` (`9.41` vs `7.08 GB/s`) | Monomorphized Rust encode paths vs runtime-plan reflection (`stury` leads on `logs` and `citm`). |
| **Prebuilt single-item YAML / HTML lookup** | `rapidyaml` (`14 ns` vs `104 ns`) · `scraper` / `lexbor` first-cell (`166–167 ns` vs `208 ns`) | Specialized DOM pointer layouts (`stury` wins `build+query` and late lookups by wide margins). |
| **JSON Schema `krakend` regex** | `Blaze`, `jsonschema-rs`, `boon` accept it | stury refuses invalid ECMA-262 `u`-flag escape `\&` at compile time. |

---

## Environment & Methodology

- **Machine:** Single Apple M5 Max (18 cores, 128 GiB RAM), macOS 27.2 (Darwin 27.2.0, `arm64` NEON). All tables below are warm-cache Apple Silicon measurements only; run `make bench-peer` or `.github/workflows/bench-peer.yml` for Linux x86-64 or ARM64 CLI numbers.
- **Compiler:** Odin `dev-2026-12:709b1cf` (LLVM 22), `-o:speed` (linked only against `libSystem.B.dylib`).
- **CLI protocol:** `hyperfine 2.0.0` (`--warmup 2 --min-runs 5`, `-N` / `--shell=default` when piped/redirected/globbed) across the **102-case full corpus** (`bench/peer/run.py --mode full`: 62 cases in `cases.toml`, 2 32 MiB NDJSON `showcase` cases, and 38 full-corpus 0.4.x cases across `sql`, `parquet`, `arrow`, `cbor`, `msgpack`, `json5`, `sheet`, `tsv`, `hcl`, `ini`, `dotenv`, `xpath`, `jsonpath`, `schema`, `xsd`, `edit`, `compress`, `multifile`, `fmt`, and `ops`). Every run measures both `stury` (`auto`) and `stury` (`--threads 1`), alongside single-threaded `jq`, `jaq`, `gojq`, `mlr`, `dasel`, `yq`, `xmllint`, `xmlstarlet`, `htmlq`, and default-threaded `qsv` and `duckdb`. Notable case details: `gojq` sorts object keys on `logs_all` (`.logs[][]`), so it is excluded from that single row's parity table (`stury` and all other peers agree with 0 diffs across all 102 cases); `jsonc_id` peer timings include `awk` comment-stripping preprocessing since those peers do not parse JSONC natively; lossless edits and format conversions verify semantic JSON equivalence outside timed runs.
- **Library protocol:** Measured on stury 0.3.0 (predating 0.4.x SQL/columnar/spreadsheet additions); best of 3 interleaved rounds of each binary's built-in median of 10 timed calls after 2 warm-ups (edits: best of 3 commits × 3 interleaved rounds). Strict 64-bit FNV-1a checksum parity unless noted.
- **Harnesses & reproducibility:** CLI peer benchmarks live in [bench/peer/](../bench/peer/run.py) and the Odin A/B harness (`stury-bench`) lives in [bench/](../bench/README.md). Materialize `/bench/fixtures/` via `make bench-fixtures` (verified against [bench/fixtures.toml](../bench/fixtures.toml)). In-process C/C++/Rust/Python library peer drivers used for the 0.3.0 library tables remain external and are not checked into this repository.

<details>
<summary><b>Peer tool and library versions</b></summary>

| Category | Peers |
| --- | --- |
| **CLI** | `jq-1.8.2`, `jaq 3.0.0`, `gojq 0.12.19` (`go1.26.1`), `duckdb v1.5.3`, `yq v4.53.2`, `mlr 6.18.1`, `qsv 20.1.0` (Rust 1.95, jemalloc), `dasel 3.10.1`, `htmlq 0.4.0`, `xmllint` (`libxml 20913`), `xmlstarlet 1.7.0`, `hyperfine 2.0.0` |
| **JSON** | `simdjson v5.0.5` (C\+\+17, AppleClang 21 `-O3 -DNDEBUG`), `yyjson 0.13.0` (C, `-O3 -DNDEBUG`), `sonic-rs 0.5.10` (Rust release, Fat LTO, `codegen-units=1`), `serde_json 1.0.154` |
| **Schema & Model** | `Blaze` (`sourcemeta/blaze` `db923e9b`, C\+\+20 `-O3 -mcpu=native`, Fat LTO, mimalloc), `jsonschema-rs 0.60.2`, `boon 0.6.1`, `garde 0.23.0` + `serde_json 1.0.154`, `msgspec 0.22.0` (CPython 3.13, GC off), `pydantic 2.14.2` (CPython 3.13, GC off) |
| **CBOR & MessagePack** | `minicbor 2.3.1`, `ciborium 0.2.2`, `tinycbor v7.1` (C, no DOM), `QCBOR v1.6.1` (C, no DOM, no UTF-8 check), `libcbor v0.15.0` (C, no UTF-8 check), `cbor2 6.2.0`, `rmp-serde 1.3.1` / `rmpv 1.3.1` (`rmp 0.8.15`), `msgspec 0.22.0` |
| **DSV & TOML** | `simd-csv 0.14.0` (Rust NEON streaming), Rust `csv 1.4.0`, Python 3.13 `_csv`, Rust `toml 1.2.1` (`fast_hash`), `toml_edit 0.25.19`, `toml++ v3.4.0`, `toml11 v4.4.0`, Python `tomllib` / `tomli_w 1.2.0` |
| **YAML, XML, HTML** | `rapidyaml 0.16.0`, `libfyaml 1.0.0-rc2` (NEON), `libyaml 0.2.5`, `saphyr`, `serde_yaml_ng 0.10.0`, `pugixml v1.15` (non-validating), `quick-xml 0.42.0` (non-validating), `libxml2 2.16`, `libexpat`, `roxmltree 0.21.2`, `lexbor 3.0.1`, `gumbo 0.10.1`, `html5ever 0.40.1`, `scraper 0.29.0`, `lol_html 3.0.3` |

</details>

---

## Detailed Results

<details>
<summary><b>1. CLI Benchmarks (0.4.4: 102-Case Full Corpus Across 27 Suites)</b></summary>

Speedup `> 1.00×` means `stury` is faster (`peer_ms / stury_ms`). `stury` is benchmarked in both `auto` (default multi-threaded scaling) and explicit `--threads 1` (`1T`) modes.

### Full-Corpus Summary (102 Cases Across 27 Suites)

| Peer Tool (Mode) | Cases | Geomean vs `stury` `auto` (Min–Max) | Geomean vs `stury` `1T` (Min–Max) | Parity Diffs |
| :--- | ---: | ---: | ---: | ---: |
| `jaq` (`1T`) | 39 | **10.25×** (1.35×–134.05×) | **5.93×** (1.04×–28.33×) | 0 |
| `gojq` (`1T`) | 35 | **13.07×** (2.52×–98.28×) | **7.58×** (1.72×–23.00×) | 0* |
| `jq` (`1T`) | 41 | **18.37×** (3.40×–187.14×) | **10.60×** (3.17×–91.19×) | 0 |
| `duckdb` (default) | 6 | **5.02×** (1.39×–16.68×) | **1.94×** (0.54×–4.45×) | 0 |
| `mlr` (`1T`, CSV + TSV) | 5 | **38.70×** (18.94×–57.05×) | **16.10×** (7.32×–29.77×) | 0 |
| `qsv` (default) | 3 | **9.35×** (8.82×–9.92×) | **4.64×** (3.41×–5.45×) | 0 |
| `dasel` (`1T`, YAML/TOML/edit/fmt) | 15 | **12.46×** (4.28×–26.11×) | **12.41×** (4.13×–26.76×) | 0 |
| `yq` (`1T`, HCL/INI/dotenv/edit/fmt) | 6 | **66.86×** (19.86×–3411.81×) | **67.24×** (22.16×–3293.55×) | 0 |
| `xmllint` (`1T`, XML + XPath + XSD) | 8 | **3.53×** (1.41×–5.65×) | **3.45×** (1.36×–5.61×) | 0 |
| `xmlstarlet` (`1T`, XPath) | 1 | **1.59×** (1.59×–1.59×) | **1.54×** (1.54×–1.54×) | 0 |
| `htmlq` (`1T`) | 2 | **3.84×** (3.84×–3.84×) | **3.82×** (3.78×–3.87×) | 0 |

*\*`gojq` sorts object keys alphabetically on `logs_all` (`.logs[][]`), so it is excluded from that single case.*

### Selective Query Reads & Partial Documents (`1T` Apples-to-Apples)

These three `jq` cases isolate stury's demand-driven query planner without multi-core spine splitting:

| Case | Input & Filter | Engine Route | `stury` `1T` | `stury` `auto` | Peers (`ms`, speedup vs `stury` `1T`) |
| :--- | :--- | :--- | ---: | ---: | :--- |
| `wide_pick` | `wide.json` (8.0 MiB, 342k keys): `{first: .field000000, mid: .field171329, last: .field342657}` | `projection_direct` (zero DOM) | **4.47** | **4.45** | `jaq` 39.4 (`8.80×`) · `gojq` 79.4 (`17.75×`) · `jq` 81.5 (`18.22×`) |
| `nested_partial` | `nested.json` (16.0 MiB, 80k objs): `{id: .[40000].id, tags_sum: (.[40000].tags \| add), c: .[40000].nested.b.c}` | `partial` document scan + jq VM | **9.27** | **8.06** | `jaq` 97.6 (`10.52×`) · `gojq` 136 (`14.67×`) · `jq` 178 (`19.16×`) |
| `ndjson_cond_whole` | `logs.ndjson` (8.0 MiB, 4.8% match): `select(.status >= 485)` | `conditional_whole` (scan `.status`, build on match) | **7.98** | **3.69** | `jaq` 49.5 (`6.21×`) · `gojq` 72.0 (`9.02×`) · `jq` 77.2 (`9.67×`) |

### New 0.4.4 Full-Corpus Lanes (38 Cases Across 21 Additional Suites)

Measured in `bench/peer/run.py --mode full` (0 parity diffs across all 38 cases; `stury` vs `duckdb` geomean **5.02×** auto / **1.94×** 1T across 6 SQL/Parquet cases):

| Suite | Case | Input | `stury` `auto` | `stury` `1T` | Peers (`ms`, speedup vs `stury` `auto` / `1T`) |
| :--- | :--- | :--- | ---: | ---: | :--- |
| `sql` | `sql_csv_agg` | `table.csv` (16 MiB, 243k rows) | **5.44** | 25.47 | `duckdb` 90.70 (`16.68×` auto, `3.56×` 1T) |
| `sql` | `sql_ndjson_filter` | `logs.ndjson` (8.0 MiB, 37k rows) | **4.64** | 11.72 | `duckdb` 41.78 (`9.00×` auto, `3.56×` 1T) |
| `sql` | `sql_ndjson_join` | `logs.ndjson` ⋈ `services_dim.csv` | **4.19** | 9.61 | `duckdb` 42.71 (`10.19×` auto, `4.45×` 1T) |
| `parquet` | `parquet_filter_id_raw` | `table.parquet` (243k rows) | **6.00** | 10.26 | `duckdb` 13.05 (`2.17×` auto, `1.27×` 1T) |
| `parquet` | `parquet_sql_agg` | `table.parquet` (243k rows) | **9.23** | 23.65 | `duckdb` 12.84 (`1.39×` auto, `0.54×` 1T) |
| `parquet` | `csv_to_parquet` | `table.csv` (16 MiB) → ZSTD Parquet | **39.99** | 101.69 | `duckdb` 138.52 (`3.46×` auto, `1.36×` 1T) |
| `arrow` | `arrow_filter_id_raw` | `table.arrow` (243k rows) | **4.48** | 7.09 | — |
| `arrow` | `csv_to_arrow` | `table.csv` (16 MiB) → Arrow IPC | **52.98** | 69.01 | — |
| `cbor` | `cbor_logs_id` | `logs.cbor` (7.4 MiB) | **6.83** | 6.55 | — |
| `msgpack` | `msgpack_logs_id` | `logs.msgpack` (7.0 MiB) | **6.52** | 6.51 | — |
| `json5` | `json5_logs_id` | `logs.json5` (8.0 MiB) | **4.13** | 7.55 | — |
| `sheet` | `xlsx_filter_id_raw` | `table20k.xlsx` (1.2 MiB, 20k rows) | **27.59** | 28.59 | — |
| `sheet` | `ods_filter_id_raw` | `table20k.ods` (1.2 MiB, 20k rows) | **31.28** | 32.24 | — |
| `tsv` | `tsv_cols_raw` | `table.tsv` (8.0 MiB) | **4.53** | 17.46 | `mlr` 157.21 (`34.73×` auto, `9.01×` 1T) |
| `hcl` | `hcl_resource_amis_raw` | `infra.tf` (610 KiB, 2,000 blocks) | **3.40** | 3.40 | `yq` 81.09 (`23.82×`) |
| `hcl` | `hcl_validate` | `infra.tf` (610 KiB, 2,000 blocks) | **2.86** | 2.82 | — |
| `ini` | `ini_section_regions_raw` | `services.ini` (1.0 MiB, 12k sections) | **4.95** | 4.90 | `yq` 190.40 (`38.49×`) |
| `ini` | `ini_validate` | `services.ini` (1.0 MiB, 12k sections) | **2.73** | 2.66 | — |
| `dotenv` | `dotenv_pick_keys` | `app.env` (1.0 MiB, 32k lines) | **2.74** | 2.84 | `yq` 9343.94 (`3411.81×`) |
| `dotenv` | `dotenv_validate` | `app.env` (1.0 MiB, 32k lines) | **2.38** | 2.36 | — |
| `xpath` | `xpath_logs_count_raw` | `logs.xml` (11.3 MiB) | **47.03** | 48.60 | `xmllint` 66.09 (`1.41×`) · `xmlstarlet` 74.97 (`1.59×`) |
| `xsd` | `xsd_validate` | `logs.xml` (11.3 MiB) + `logs.xsd` | **26.44** | 25.76 | `xmllint` 77.89 (`2.95×`) |
| `jsonpath` | `jsonpath_logs_id` | `logs.json` (8.0 MiB) | **6.04** | 6.18 | — |
| `schema` | `schema_logs_ndjson` | `logs.ndjson` (8.0 MiB) | **4.01** | 11.59 | — |
| `edit` | `edit_json_set` | `logs.json` (8.0 MiB, lossless) | **10.95** | 11.94 | `jaq` 60.49 (`5.52×`) · `gojq` 69.56 (`6.35×`) · `jq` 200.22 (`18.28×`) |
| `edit` | `edit_yaml_set` | `logs.yaml` (8.3 MiB, lossless) | **41.72** | 37.38 | `yq` 828.46 (`19.86×` auto, `22.16×` 1T) |
| `edit` | `edit_toml_set` | `logs.toml` (8.7 MiB, lossless) | **17.89** | 18.63 | `dasel` 402.43 (`22.49×`) |
| `edit` | `edit_hcl_set` | `infra.tf` (610 KiB, lossless) | **4.12** | 4.14 | `yq` 148.32 (`36.02×`) |
| `compress` | `zst_ndjson_filter` | `logs.ndjson.zst` (8.0 MiB raw) | **12.37** | 19.34 | `zstd\|jq` 76.67 (`6.20×`) · `zstd\|jaq` 83.25 (`6.73×`) |
| `compress` | `gz_ndjson_filter` | `logs.ndjson.gz` (8.0 MiB raw) | **8.86** | 14.13 | `gzip\|jq` 71.06 (`8.02×`) · `gzip\|jaq` 75.48 (`8.52×`) |
| `multifile` | `multifile_logs_id` | 64 JSON files (8.0 MiB total) | **6.46** | 9.15 | `jaq` 58.75 (`9.10×`) · `jq` 72.27 (`11.19×`) |
| `fmt` | `fmt_json_to_yaml` | `logs.json` (8.0 MiB) → YAML | **17.68** | 18.54 | `yq` 706.37 (`39.94×`) |
| `fmt` | `fmt_json_to_toml` | `logs.json` (8.0 MiB) → TOML | **18.51** | 19.40 | `dasel` 333.49 (`18.01×`) |
| `fmt` | `fmt_csv_to_xlsx` | `table20k.csv` (20k rows) → XLSX | **96.97** | 95.95 | — |
| `fmt` | `fmt_csv_to_ods` | `table20k.csv` (20k rows) → ODS | **72.39** | 72.68 | — |
| `ops` | `diff_json` | 10k-record JSON diff (`--emit-patch`) | **12.40** | 12.92 | — |
| `ops` | `schema_infer_ndjson` | `logs.ndjson` (8.0 MiB) | **11.83** | 11.80 | — |
| `ops` | `inspect_parquet` | `table.parquet` (243k rows) | **2.07** | 1.93 | — |

### Representative Canonical Case Timings (ms, lower is better)

| Suite | Case | `stury` `auto` | `stury` `1T` | Peers (`ms`, speedup vs `stury` `auto`) |
| :--- | :--- | ---: | ---: | :--- |
| `jq` | `logs_id` | **4.25** | 6.90 | `jaq` 62.14 (`14.61×`) · `jq` 72.00 (`16.93×`) · `gojq` 97.31 (`22.88×`) |
| `jq` | `logs_pretty` | **4.78** | 16.14 | `jaq` 90.03 (`18.85×`) · `gojq` 117.01 (`24.50×`) · `jq` 218.72 (`45.80×`) |
| `jq` | `ndjson_all` | **3.90** | 10.46 | `jaq` 76.96 (`19.76×`) · `gojq` 130.33 (`33.46×`) · `jq` 202.17 (`51.90×`) |
| `jq` | `jsonc_id` (peers include `awk` strip) | **4.65** | 4.54 | `jq` 80.21 (`17.26×`) · `jaq` 85.36 (`18.36×`) · `gojq` 104.36 (`22.45×`) |
| `jq` | `filter_select` | **4.42** | 6.82 | `jaq` 60.05 (`13.60×`) · `gojq` 62.10 (`14.07×`) · `jq` 70.63 (`16.00×`) |
| `jq` | `filter_group` | **8.92** | 8.75 | `jaq` 59.69 (`6.69×`) · `gojq` 67.15 (`7.53×`) · `jq` 111.71 (`12.52×`) |
| `jq` | `regex_test` | **4.80** | 10.71 | `gojq` 66.18 (`13.79×`) · `jq` 98.53 (`20.53×`) · `jaq` 129.30 (`26.94×`) |
| `jq` | `regex_gsub_raw` | **12.73** | 60.26 | `gojq` 1251.34 (`98.28×`) · `jaq` 1706.88 (`134.05×`) · `jq` 2382.78 (`187.14×`) |
| `jq` | `twitter_names` | **2.13** | 2.17 | `jaq` 4.25 (`1.99×`) · `gojq` 7.17 (`3.36×`) · `jq` 8.89 (`4.16×`) |
| `csv` | `cols_raw` | **3.73** | 6.40 | `qsv` 34.88 (`9.35×`) · `mlr` 190.55 (`51.08×`) · `jq` 583.59 (`156.46×`) |
| `csv` | `filter_raw` | **3.85** | 7.09 | `qsv` 38.18 (`9.92×`) · `mlr` 174.21 (`45.27×`) · `jq` 234.89 (`61.04×`) |
| `csv` | `to_json` | **4.84** | 12.32 | `mlr` 276.14 (`57.05×` auto, `22.42×` 1T) |
| `xml` | `xml_count` | **11.89** | 11.97 | `xmllint` 67.19 (`5.65×`) |
| `xml` | `xml_osm_user_raw` | **3.54** | 3.55 | `xmllint` 10.54 (`2.98×`) |
| `yaml` | `yaml_logs_id` | **16.32** | 16.70 | `dasel` 359.49 (`22.03×`) |
| `yaml` | `yaml_stripe_paths` | **13.09** | 13.20 | `dasel` 205.49 (`15.70×`) |
| `toml` | `toml_uv_names` | **4.07** | 4.02 | `dasel` 41.84 (`10.29×`) |
| `toml` | `toml_logs_ids` | **13.44** | 13.61 | `dasel` 195.97 (`14.58×`) |
| `html` | `html_first_cell_raw` | **35.37** | 35.16 | `htmlq` 135.92 (`3.84×`) |
| `showcase` | `showcase_ndjson_33m_raw` | **5.86** | 31.39 | `jaq` 238.88 (`40.80×`) · `jq` 258.23 (`44.10×`) · `gojq` 438.88 (`74.95×`) |
| `showcase` | `showcase_check_ndjson_33m` | **4.50** | 11.65 | `jaq` 136.92 (`30.42×`) · `gojq` 233.79 (`51.95×`) · `jq` 246.09 (`54.68×`) |

</details>

<details>
<summary><b>2. JSON, JSON Schema &amp; Streaming Models</b></summary>

### JSON DOM Build, Read-All, and Key-Lookup (11 Shapes, GB/s)

| Fixture | Size | `stury` 1T Build | `stury` 6T Build | `yyjson` Build | `simdjson` Build | `sonic-rs` Build | `stury` Read | `yyjson` Read | `stury` Key | `yyjson` Key |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `logs.json` | 8.0 MiB | **4.50** | **14.54** | 2.96 | 2.99 | 3.20 | **3.60** | 2.52 | **4.00** | 2.51 |
| `twitter.json` | 617 KiB | **6.39** | — | 4.82 | 5.27 | 3.09 | **5.26** | 4.03 | **5.46** | 3.69 |
| `citm_catalog.json` | 1.6 MiB | **9.95** | — | 5.16 | 5.79 | 3.78 | **7.29** | 4.39 | **7.73** | 4.19 |
| `canada.json` | 2.1 MiB | **4.52** | — | 2.10 | 1.90 | 1.94 | **1.87** | 1.74 | **4.12** | 1.74 |
| `wide.json` | 8.0 MiB | **5.22** | — | 2.47 | 1.96 | 2.17 | **3.10** | 2.19 | **4.73** | 2.23 |
| `pretty.json` | 11.8 MiB | **5.31** | — | 2.81 | 2.39 | 1.77 | **3.59** | 2.37 | **4.17** | 2.22 |
| `nested.json` | 16.0 MiB | **3.12** | — | 1.82 | 1.54 | 1.61 | **1.68** | 1.54 | **2.46** | 1.47 |
| `deep.json` | 8.0 MiB | **1.60** | — | 0.67 | 0.63 | 0.22 | **1.11** | 0.24 | **1.34** | 0.25 |
| `escape.json` | 8.0 MiB | **2.09** | — | 1.10 | 0.77 | 1.08 | 0.82 | **0.97** | **1.43** | 0.95 |
| `utf8.json` | 8.0 MiB | **10.37** | — | 1.25 | 5.55 | 7.53 | **7.74** | 1.25 | **10.35** | 1.27 |
| `longtext.json` | 8.0 MiB | **27.60** | — | 5.14 | 8.35 | 14.21 | **14.20** | 5.03 | **27.11** | 5.11 |
| **Geomean vs peer** | — | — | — | **2.34×** | **2.11×** | **2.30×** | **1.77×** `yy` · **1.66×** `simd` · **2.07×** `sonic` | — | **2.51×** `yy` · **2.34×** `simd` · **2.79×** `sonic` | — |

- **Zero-alloc validate (1T):** `4.84 GB/s` (`logs`, 6T `17.14 GB/s`), `7.04 GB/s` (`twitter`), `11.18 GB/s` (`citm`), `10.91 GB/s` (`canada`), `27.91 GB/s` (`longtext`). JSONC/JSON5 `logs`: `4.54`/`3.75 GB/s` (1T), `16.11`/`9.92 GB/s` (6T).
- **Selective Path Scan & `stop_early` (1T):** early `wide.json` `stop_early` **35 ns** (vs `sonic-rs` `40 ns`); full-file `find` **1.52–1.65 ms** (beats `simdjson` On-Demand on late/absent `1.72–1.73 ms` while strictly validating every byte); `logs.json` `scan` **4.41 GB/s** (`.logs[].id`), **4.73 GB/s** (`.logs[-1]`), **3.23 GB/s** (five keys per record).
- **Typed Unmarshal (3 shapes geomean):** borrow **2.74×** `sonic-rs` / **3.32×** `serde_json`; copy **2.51×** `sonic-rs` / **2.97×** `serde_json` (`logs` 4.48/2.92, `twitter` 5.10/4.75, `citm` 9.06/8.99 GB/s).
- **NDJSON Records (`logs.ndjson`):** validate **6.83 GB/s** (1T) / **36.66 GB/s** (6T) vs `simdjson parse_many` `3.00` (1T) / `4.59` (threaded); per-record build **4.93** (1T) / **19.36 GB/s** (6T).
- **Document Write & Marshal:** compact doc write `16.95–46.78 GB/s` (**8.03×** `yyjson`, **21.55×** `simdjson` DOM, **8.05×** `sonic-rs`); pretty doc write `6.69–44.91 GB/s` (**5.74×** `yyjson`, **7.27×** `sonic-rs`); typed marshal `2.63–7.99 GB/s`.

### JSON Schema Validation (18 Supported Schemas, GB/s)

| Mode | Geomean vs `Blaze` | Geomean vs `jsonschema-rs` | Geomean vs `boon` (16 schemas) | Selected Rows (`stury` / `Blaze` / `jsonschema-rs` / `boon`, GB/s) |
| :--- | ---: | ---: | ---: | :--- |
| **Verdict (first error)** | **2.73×** (18/18) | **3.61×** (18/18) | **6.18×** (16/16) | `logs`: **1.69** / 0.57 / 0.47 / 0.31 · `openapi`: **1.46** / 0.61 / 0.43 / 0.31 · `geojson`: **1.11** / 0.29 / 0.41 / 0.13 · `aws-cdk`: **3.33** / 0.76 / 0.57 / 0.50 |
| **All errors (sink)** | **6.36×** (18/18) | **3.49×** (18/18) | **5.77×** (16/16) | `logs`: **1.70** / 0.27 / 0.45 / 0.31 · `openapi`: **1.30** / 0.35 / 0.40 / 0.31 · `applicator`: **0.29** / 0.05 / 0.11 / 0.06 · `ansible-meta`: **0.54** / 0.01 / 0.25 / 0.05 |

### Streaming Model Load & Direct Dump (8.0 MiB NDJSON, GB/s)

| Operation | Shape | `stury` | `msgspec` | `garde` (`serde_json`) | `pydantic` |
| :--- | :--- | ---: | ---: | ---: | ---: |
| Load valid | `logs` / `twitter` | **1.33** / **2.11** | 0.31 / 1.18 | 0.28 / 0.96 | 0.24 / 0.92 |
| Load invalid (all errors) | `logs` / `twitter` | **1.16** / **2.04** | — | 0.28 / 0.93 | 0.14 / 0.72 |
| Direct `json.dump` | `logs` / `twitter` | **3.81** / **5.94** | 1.20 / 2.11 | 1.34 / 1.71 | 0.31 / 0.52 |

</details>

<details>
<summary><b>3. Binary Formats (CBOR &amp; MessagePack)</b></summary>

### CBOR (`logs.cbor` 7.0 MiB, `twitter.cbor` 393 KiB, `citm.cbor` 334 KiB, `logs.seq.cbor` 36,992 items)

- **Validate (RFC 8949 + UTF-8):** `5.63` (1T) / `29.17 GB/s` (6T) on `logs.cbor`; `5.60 GB/s` (`twitter`); `3.09 GB/s` (`citm`).
- **DOM Build (3-shape geomean):** **4.04×** `minicbor`, **3.91×** `QCBOR` (no DOM, no UTF-8), **5.34×** `tinycbor` (no DOM), **7.82×** `libcbor` (no UTF-8), **11.2×** `ciborium` (`logs`: **5.00** 1T / **11.92** 6T vs `minicbor` `1.29`, `ciborium` `0.43 GB/s`).
- **Typed Unmarshal & Marshal (`logs.cbor`):** borrow **3.39** / copy **2.33 GB/s** vs `minicbor` `1.74` / `1.30`; `.Preferred` marshal **7.44 GB/s** vs `minicbor` `4.19`, `ciborium` `3.40`.
- **Concatenated Records (`logs.seq.cbor`):** 1T validate **5.45**, build **4.66**, scan **1.66 GB/s**; 6T validate **29.02**, build **11.18**, scan **6.50 GB/s**.
- **Edit & Model:** 1,000 scalar edits `32.83 GB/s`; `cbor.load` `1.20 GB/s`, `cbor.dump` `4.38 GB/s`.

### MessagePack (`logs`, `twitter`, `citm`, `canada`, `logs.seq.msgpack`)

- **Validate:** `logs` **5.77** (1T) / **13.93 GB/s** (6T) vs `rmp-serde` `1.22 GB/s`; `twitter` **7.92**, `citm` **3.57**, `canada` **5.67 GB/s**.
- **DOM Build (4-shape geomean):** **8.41×** `msgspec.msgpack`, **6.69×** `rmpv` (`logs`: **5.45** 1T / **13.00 GB/s** 6T).
- **Typed Unmarshal & Marshal:** borrow `logs` **4.04** vs `rmp-serde` `1.53` (`2.64×`), `twitter` **4.24** vs `1.83`, `citm` **2.36** vs `1.25`. Marshal `.Compact` `logs` **7.07** vs `rmp-serde` `5.14`, `citm` **4.17** vs `2.78`; `rmp-serde` leads on `twitter` (`9.41` vs `6.98`) and `canada` (`6.37` vs `2.82`).
- **Records, Edit & Model:** `logs.seq.msgpack` validate **5.72** (1T) / **9.37 GB/s** (6T); 1,000 scalar edits `34.57 GB/s`; `msgpack.load` `1.24 GB/s`, `msgpack.dump` `3.96 GB/s`.

</details>

<details>
<summary><b>4. Tabular &amp; Config Formats (CSV/TSV, TOML, YAML)</b></summary>

### DSV (`table.csv` 16 MiB, `table.tsv` 8 MiB, `text.csv` 16 MiB, `wide.csv` 8 MiB)

- **Validate (1T / 6T):** `table.csv` **16.7** / **61.5**, `table.tsv` **17.6** / **85.5**, `text.csv` **6.6** / **33.3**, `wide.csv` **17.1** / **63.2 GB/s**.
- **DOM Build (1T / 6T):** `3.45–5.49 GB/s` (1T), `13.93–21.60 GB/s` (6T).
- **3-of-200 Column Scan (`wide.csv`):** `stury scan` **1.12 ms** vs `simd-csv` `2.08 ms`, Rust `csv` `5.97 ms`, Python `csv` `44.94 ms`.
- **Typed Unmarshal (copy):** `table.csv` **1.40** (1T) / **6.38 GB/s** (6T) vs `simd-csv` `0.78`, Rust `csv` `0.55`. Byte-preserving 1,000-cell edit: `37.7–56.8 GB/s`.

### TOML (`logs.toml`, `uv-lock-airflow.toml`, `cargo-lock-zed.toml`, `pyproject-airflow.toml`)

| Operation | `stury` (GB/s) | Geomean vs Peers (4 files) |
| :--- | :--- | :--- |
| **DOM Build** | `1.28–2.28` | **7.13×** Rust `toml` · **15.7×** `toml++` · **93.6×** `tomllib` · **142×** `toml11` |
| **Typed Unmarshal** (`logs.toml`) | **1.13** borrow / **1.02** copy | **5.31×** / **4.88×** Rust `toml` · **79.7×** `msgspec.toml` |
| **Typed Marshal** (`logs.toml`) | **6.35** unsorted | **7.52×** Rust `toml` (`0.84 GB/s`) |
| **Byte-Preserving Edit** | `17.61–35.71` | **43.0×** geomean vs `toml_edit` (up to **85.9×** on `logs.toml`) |

### YAML (`logs.yaml`, `twitter.yaml`, `citm.yaml`, `openapi-stripe.yaml`)

- **DOM Build (4-file geomean):** **1.80×** `rapidyaml`, **6.39×** `libfyaml`, **6.21×** `libyaml`, **6.95×** `saphyr` (`0.40–0.76 GB/s`).
- **Typed Unmarshal & Marshal:** borrow/copy `logs.yaml` **0.62** / **0.55 GB/s** (**8.61×** / **8.27×** `serde_yaml_ng`); typed block marshal **1.81 GB/s** (**3.98×** `rapidyaml`, **15.1×** `serde_yaml_ng`).
- **Multi-Doc `---` Streams & Edit:** `k8s-prometheus-operator.yaml` validate **1.57** (1T) / **3.18 GB/s** (6T), build **1.10 GB/s** vs `rapidyaml` `0.44`; 1,000 scalar edits on `logs.yaml` `1.35 GB/s`.

### 0.4.4 Addition: HCL2 (`stury` vs Go `hashicorp/hcl/v2`, Apple M5 Max, `1T`)

Measured on the 0.4.4 tree on the same Apple M5 Max machine against Go `hashicorp/hcl/v2` (`hclsyntax` and `hclwrite`) on a 625 KB, 2,000-resource `.tf` fixture (`1T`):

| Operation | `stury` (`1T`) | Go `hashicorp/hcl/v2` (`1T`) | Speedup |
| :--- | ---: | ---: | ---: |
| **Validate** | **849 MB/s** | `18.1 MB/s` (`hclsyntax`) | **47×** |
| **DOM Build** | **768 MB/s** | `18.1 MB/s` (`hclsyntax`) | **42×** |
| **Write** | **3,250 MB/s** | `28.6 MB/s` (`hclwrite`) | **114×** |

Overall, `stury`'s HCL2 parser and writer run **42×–114× faster** than `hashicorp/hcl/v2` on this fixture. CLI peer comparisons for SQL, Parquet, Arrow IPC, HCL2, INI, dotenv, XPath, and JSONPath are in Section 1 above.

</details>

<details>
<summary><b>5. Markup Formats (XML 1.0 &amp; HTML5)</b></summary>

### XML 1.0 (`logs.xml` 11.3 MiB, `osm-beatty.xml` 1.4 MiB, `nasa.xml` 23.9 MiB)

*`pugixml` (`_nv`) and `quick-xml` (`_nv`) are non-validating: they skip XML name, attribute, entity, and namespace checks enforced by `stury`, `expat`, `libxml2`, and `roxmltree`.*

| Operation | `stury` (GB/s) | Geomean vs Peers (3 files) |
| :--- | :--- | :--- |
| **Validate (1T)** | `2.16–2.38` | **6.23×** `expat` · **4.06×** `libxml2` SAX · **2.46×** `quick-xml` (`_nv`) |
| **DOM Build (1T / 6T)** | `1.59–2.13` / `2.56–6.03` | **6.29×** `libxml2` · **4.16×** `roxmltree` · **2.12×** `quick-xml` (`_nv`) · **0.80×** `pugixml` (`_nv`) |
| **Typed Unmarshal / Marshal** (`logs.xml`) | **1.23** borrow · **6.42** marshal | **3.65×** unmarshal / **10.7×** marshal vs `quick-xml` |
| **Byte-Preserving Edit** (`logs.xml`) | **21.50** | 1,000 scalar edits |

### HTML5 (`logs.html`, `whatwg-html.html`, `wikipedia-united-states.html`, `wikipedia-world-war-ii.html`)

| Operation | `stury` | Geomean vs Peers (4 files) |
| :--- | :--- | :--- |
| **DOM Build / Read-All** | `0.29–0.55 GB/s` | **1.14×** / **1.29×** `lexbor` · **2.87×** `html5ever` · **5.60×** `gumbo` |
| **Typed Unmarshal** (`logs.html`, 36,973 rows) | **33.1 ms** borrow (`250 MB/s`) · **37.8 ms** copy | — |
| **Doc Write** | `0.19–0.37 GB/s` | `0.47×` `lexbor` · `0.25×` `html5ever` |
| **Byte-Preserving Edit** (`logs.html`, 1,000 set) | **13.44 GB/s** | **52.0×** `lol_html` (`0.259 GB/s`) |

</details>
