# Benchmarks

How **stury** performs on everyday command-line jobs and in-process library workloads, compared against established C, C\+\+, Rust, Go, and Python tools on identical inputs with verified output parity.

The core CLI and library tables below are the **stury 0.3.0** baseline (prior to 0.4.x's stateless SQL, Arrow IPC/Parquet, XLSX/ODS spreadsheets, and dotenv/INI/HCL2 additions); a clearly labeled **0.4.x** subsection below adds measured HCL2 numbers against Go `hashicorp/hcl/v2` on the same Apple M5 Max machine. All measurements are warm-cache timings from a single Apple M5 Max machine; the 0.3.0 in-process library tables used external peer drivers.

To run CLI peer benchmarks locally or on Linux x86-64 / ARM64 CI runners, see [bench/README.md](../bench/README.md#cross-tool-comparisons)
(`make bench-peer`). Benchmark fixtures live under `/bench/fixtures/` (gitignored; generate or fetch them locally using the fixture commands in `bench/README.md`). For commit-to-commit A/B probes, see [bench/README.md](../bench/README.md).

---

## At a Glance

Measured warm-cache on a single Apple M5 Max (18 cores, macOS `arm64`, NEON). Every tool ran with strict output and checksum parity checked before timing. Headline and detailed CLI comparisons run `stury` with its default automatic thread scaling (`auto`: scaling across cores on large parallelizable inputs `>= 4 MiB`, or `>= 128 KiB` for `check` NDJSON, and running `1T` on smaller or single-document serial workloads) against mostly single-threaded (`1T`) peer defaults (`qsv` uses its own default threading); the summary table below also lists explicit `1T`, `6T`, and `18T` wall times. Library rows are single-threaded (`1T`) unless marked `6T`.

### Real-World CLI Workloads (`hyperfine --warmup 2 --min-runs 5`, median warm-cache wall time; auto-threaded `stury` vs `1T` peers unless noted)

| Job | Input | `stury` `1T` | `stury` `6T` | `stury` `18T` | Peer tools (default CLI) |
| --- | --- | ---: | ---: | ---: | --- |
| Extract field from NDJSON logs | 32 MiB | **31.1 ms** | **9.8 ms** | **7.6 ms** | `jaq` 232 ms (`1T`) · `jq` 253 ms (`1T`) · `gojq` 415 ms (`1T`) |
| Validate 32 MiB NDJSON | 32 MiB | **10.5 ms** | **4.5 ms** | **4.0 ms** | `jaq` 131 ms (`1T`) · `gojq` 211 ms (`1T`) · `jq` 237 ms (`1T`) |
| Pick 3 keys from wide JSON (342k keys, direct projection) | 8.0 MiB | **4.8 ms** | — | — | `jaq` 43.7 ms (`9.1×`) · `gojq` 87.6 ms (`18×`) · `jq` 96.8 ms (`20×`) |
| Sparse nested query (partial DOM + jq VM) | 16.0 MiB | **9.3 ms** | — | — | `jaq` 97.2 ms (`10×`) · `gojq` 140 ms (`15×`) · `jq` 180 ms (`19×`) |
| Conditional-whole NDJSON filter (`4.8%` match) | 8.0 MiB | **9.0 ms** | — | **7.2 ms** (`auto`) | `jaq` 50.4 ms (`5.6×` 1T) · `gojq` 77.6 ms (`8.6×`) · `jq` 78.6 ms (`8.7×`) |
| Filter rows from CSV table (whole-row / projected) | 16 MiB | **8.8 / 32.7 ms** | **4.3 / 32.5 ms** | **3.9 / 32.5 ms** | `qsv` 34.9 ms (default) · `mlr` 174 ms (`1T`) · `jq` 225 ms (`1T`) |
| Convert CSV to JSON (`--infer` typed / untyped) | 16 MiB | **20.6 / 14.8 ms** | **7.6 / 6.3 ms** | **5.3 / 5.0 ms** | `mlr` 261 ms (`1T`, typed) |
| Query YAML config (`logs`) | 7.9 MiB | **19.8 ms** | — | — | `dasel` 380 ms (`1T`, `19×`) |
| Query TOML lockfile (`uv.lock`) | 3.1 MiB | **4.6 ms** | — | — | `dasel` 41.7 ms (`1T`, `9.1×`) |
| Count XML records (`logs.xml`, jq-style `.logs.log \| length`, not `--xpath`) | 11.3 MiB | **14.5 ms** | — | — | `xmllint` 66.3 ms (`1T`, `4.6×`) |
| Select HTML table cell | 7.9 MiB | **44.8 ms** | — | — | `htmlq` 146 ms (`1T`, `3.3×`) |
| `--version` startup (warmed, `--warmup 2`) | — | **1.4 ms** | — | — | `jaq` 1.9 ms (`1T`) · `jq` 2.1 ms (`1T`) |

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
- **CLI protocol:** `hyperfine 1.20.0` (`--warmup 2 --min-runs 5`, `-N` / `shell=none`) across 64 cases (62 canonical across `jq`, `csv`, `xml`, `yaml`, `html`, `toml` plus 2 `showcase` cases). Because every case runs with `--warmup 2`, all CLI timings (including `--version` process startup) are warm-cache wall times rather than cold-disk launches. `stury` ran with its default automatic thread scaling (not `--threads 1`), parallelizing eligible inputs `>= 4 MiB` (`>= 128 KiB` for `check` NDJSON) while small inputs and single-document YAML, TOML, and HTML run `1T`. Peers ran with their default CLI flags (`jq`, `jaq`, `gojq`, `mlr`, `dasel`, `xmllint`, and `htmlq` are `1T`; `qsv` uses its default threading). Notable case details: `xml_count` uses stury's jq-style `.logs.log | length` route (not `--xpath`) against `xmllint --xpath 'count(/logs/log)'`; `filter_group` runs `group_by` over a single JSON array (`logs.json`, not slurped NDJSON); and `jsonc_id` peer timings include `awk` comment-stripping preprocessing (`awk -f strip_jsonc.awk | ...`) since those peers do not parse JSONC natively. Every case exited 0 with **0 parity diffs** across all 8 reported peer tools. Typical single-threaded NDJSON/JSON filter speedups are 5–12× (and 9–20× on sparse wide/nested selective queries); tail ratios such as 174× vs `jq` on `filter_string_raw` or 155× on `regex_gsub_raw` reflect string/regex-engine and threading gains compounding on one case.
- **Library protocol:** Measured on stury 0.3.0 (predating 0.4.x SQL/columnar/spreadsheet additions); best of 3 interleaved rounds of each binary's built-in median of 10 timed calls after 2 warm-ups (edits: best of 3 commits × 3 interleaved rounds). Strict 64-bit FNV-1a checksum parity unless noted.
- **Harnesses & reproducibility:** CLI peer benchmarks live in [bench/peer/](../bench/peer/run.py) and the Odin A/B harness (`stury-bench`) lives in [bench/](../bench/README.md). The `/bench/fixtures/` corpus is gitignored and materialized locally via `bench/README.md`. In-process C/C++/Rust/Python library peer drivers used for the 0.3.0 library tables remain external and are not checked into this repository.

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

<details>
<summary><b>1. CLI Benchmarks (64 Cases)</b></summary>

Speedup `> 1.00×` means `stury` is faster (`peer_ms / stury_ms`). In the tables below, `auto` means `stury` ran with its default automatic thread scaling (no `--threads 1` flag); `auto (1T)` means default invocation where the workload is below the 4 MiB auto-pool threshold or uses a single-threaded single-document parser (YAML, TOML, HTML, or single-document JSON scan).

### Canonical Summary (62 Cases Across 6 Suites — Auto-Threaded `stury` vs Mostly `1T` Peers)

| Peer Tool (Threads) | `stury` Threads | Cases | Geomean (`peer / stury`) | Min | Max | Parity Diffs |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `jq` (`1T`) | `auto` (not `--threads 1`) | 35 | **18.71×** | 3.57× | 173.70× | 0 |
| `jaq` (`1T`) | `auto` (not `--threads 1`) | 33 | **10.02×** | 1.71× | 112.11× | 0 |
| `gojq` (`1T`) | `auto` (not `--threads 1`) | 33 | **12.82×** | 2.82× | 92.37× | 0 |
| `mlr` (`1T`) | `auto` (not `--threads 1`) | 4 | **36.08×** | 16.81× | 51.18× | 0 |
| `qsv` (default) | `auto` (not `--threads 1`) | 3 | **8.46×** | 7.86× | 8.84× | 0 |
| `dasel` (`1T`) | `auto` (`1T` single-doc YAML/TOML) | 13 | **10.53×** | 4.43× | 25.04× | 0 |
| `xmllint` (`1T`) | `auto` (`1T` single-doc XML) | 6 | **3.82×** | 2.82× | 4.59× | 0 |
| `htmlq` (`1T`) | `auto` (`1T` HTML) | 2 | **3.21×** | 3.16× | 3.26× | 0 |

### Selective Query Reads & Partial Documents (`1T` Apples-to-Apples)

These three `jq` cases isolate stury's demand-driven query planner without multi-core spine splitting (all `stury` `1T` runs pass `--threads 1`):

| Case | Input & Filter | Engine Route | `stury` `1T` | `stury` `auto` | Peers (`ms`, speedup vs `stury` `1T`) |
| :--- | :--- | :--- | ---: | ---: | :--- |
| `wide_pick` | `wide.json` (8.0 MiB, 342k keys): `{first: .field000000, mid: .field171329, last: .field342657}` | `projection_direct` (zero DOM) | **4.78** | 5.10 | `jaq` 43.67 (**9.14×**) · `gojq` 87.63 (**18.35×**) · `jq` 96.77 (**20.26×**) |
| `nested_partial` | `nested.json` (16.0 MiB, 80k objs): `{id: .[40000].id, tags_sum: (.[40000].tags \| add), c: .[40000].nested.b.c}` | `partial` document scan + jq VM | **9.31** | 9.90 | `jaq` 97.21 (**10.44×**) · `gojq` 139.70 (**15.00×**) · `jq` 179.72 (**19.30×**) |
| `ndjson_cond_whole` | `logs.ndjson` (8.0 MiB, 4.8% match): `select(.status >= 485)` | `conditional_whole` (scan `.status`, build on match) | **9.01** | **7.22** | `jaq` 50.37 (**5.59×** 1T / 6.98× auto) · `gojq` 77.61 (**8.61×**) · `jq` 78.64 (**8.72×**) |

### Representative Case Timings (ms, lower is better)

| Suite | Case | `stury` Threads | `stury` | Peers (`ms`, speedup) |
| :--- | :--- | :--- | ---: | :--- |
| `jq` | `logs_id` | `auto` | **4.35** | `jaq` 64.29 (14.76×) · `jq` 74.04 (17.00×) · `gojq` 100.43 (23.06×) |
| `jq` | `logs_pretty` | `auto` | **5.41** | `jaq` 94.27 (17.43×) · `gojq` 121.81 (22.53×) · `jq` 225.03 (41.62×) |
| `jq` | `ndjson_all` | `auto` | **4.27** | `jaq` 81.07 (18.97×) · `gojq` 135.68 (31.75×) · `jq` 208.96 (48.89×) |
| `jq` | `jsonc_id` (peers include `awk` comment-stripping) | `auto` | **4.72** | `jaq` 388.16 (82.17×) · `gojq` 436.34 (92.37×) · `jq` 444.46 (94.09×) |
| `jq` | `filter_select` | `auto` | **4.49** | `jaq` 60.75 (13.52×) · `gojq` 62.76 (13.96×) · `jq` 71.78 (15.97×) |
| `jq` | `filter_group` (single JSON array in `logs.json`, not slurped NDJSON) | `auto` | **8.68** | `jaq` 60.65 (6.99×) · `gojq` 66.85 (7.70×) · `jq` 113.38 (13.06×) |
| `jq` | `regex_test` | `auto` | **4.86** | `gojq` 67.75 (13.94×) · `jq` 101.93 (20.98×) · `jaq` 135.07 (27.80×) |
| `jq` | `regex_gsub_raw` | `auto` | **15.32** | `gojq` 1258.14 (82.11×) · `jaq` 1717.87 (112.11×) · `jq` 2368.53 (154.57×) |
| `jq` | `twitter_names` | `auto (1T)` | **2.44** | `jaq` 4.17 (1.71×) · `gojq` 7.14 (2.92×) · `jq` 8.73 (3.57×) |
| `csv` | `cols_raw` | `auto` | **4.06** | `qsv` 35.35 (8.72×) · `mlr` 182.21 (44.92×) · `jq` 578.23 (142.57×) |
| `csv` | `filter_raw` | `auto` | **4.12** | `qsv` 36.38 (8.84×) · `mlr` 180.55 (43.87×) · `jq` 234.69 (57.02×) |
| `csv` | `to_json` (untyped vs `mlr` `-S`; `--infer` typed: 20.6/7.6/5.3 ms `1T/6T/18T`) | `auto` | **5.30** | `mlr` 271.37 (51.18× untyped; 13–49× with `--infer`) |
| `xml` | `xml_count` (jq-style `.logs.log \| length`, not `--xpath`) | `auto (1T)` | **14.46** | `xmllint` 66.33 (4.59×) |
| `xml` | `xml_osm_user_raw` | `auto (1T)` | **3.86** | `xmllint` 10.88 (2.82×) |
| `yaml` | `yaml_logs_id` | `auto (1T)` | **19.84** | `dasel` 379.50 (19.13×) |
| `yaml` | `yaml_stripe_paths` | `auto (1T)` | **16.72** | `dasel` 212.54 (12.71×) |
| `toml` | `toml_uv_names` | `auto (1T)` | **4.59** | `dasel` 41.73 (9.10×) |
| `toml` | `toml_logs_ids` | `auto (1T)` | **16.62** | `dasel` 196.10 (11.80×) |
| `html` | `html_first_cell_raw` | `auto (1T)` | **44.82** | `htmlq` 145.97 (3.26×) |
| `showcase` | `showcase_ndjson_33m_raw` | `auto` | **7.54** | `jaq` 233.61 (30.97×) · `jq` 255.04 (33.82×) · `gojq` 425.43 (56.41×) |
| `showcase` | `showcase_check_ndjson_33m` | `auto` | **4.03** | `jaq` 131.27 (32.56×) · `gojq` 211.47 (52.44×) · `jq` 236.30 (58.60×) |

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

### 0.4.x Addition: HCL2 (`stury` vs Go `hashicorp/hcl/v2`, Apple M5 Max, `1T`)

Measured on the current 0.4.x tree on the same Apple M5 Max machine against Go `hashicorp/hcl/v2` (`hclsyntax` and `hclwrite`) on a 625 KB, 2,000-resource `.tf` fixture (`1T`):

| Operation | `stury` (`1T`) | Go `hashicorp/hcl/v2` (`1T`) | Speedup |
| :--- | ---: | ---: | ---: |
| **Validate** | **849 MB/s** | `18.1 MB/s` (`hclsyntax`) | **47×** |
| **DOM Build** | **768 MB/s** | `18.1 MB/s` (`hclsyntax`) | **42×** |
| **Write** | **3,250 MB/s** | `28.6 MB/s` (`hclwrite`) | **114×** |

Overall, `stury`'s HCL2 parser and writer run **42×–114× faster** than `hashicorp/hcl/v2` on this fixture. Other 0.4.x additions (SQL, Arrow IPC/Parquet, XLSX/ODS, dotenv, INI) do not yet have full peer-comparison tables published here.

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
