# Benchmarks

Performance measurements for **stury 0.3.0** across CLI workloads and native library APIs (JSON, JSON Schema, Models, CBOR, MessagePack, DSV, TOML, YAML, XML, and HTML5), compared against external peer tools and libraries on identical inputs with verified output parity.

For reproducing these measurements or running local A/B probes, see [bench/README.md](../bench/README.md).

---

## Environment & Methodology

- **Machine:** Apple M5 Max (18 cores, 128 GiB RAM), macOS 27.2 (Darwin 27.2.0, `arm64` NEON).
- **Compiler:** Odin `dev-2026-11:31ce7c0a5` (LLVM 22), `-o:speed`.
- **CLI protocol:** `hyperfine 1.20.0` (`--warmup 2 --min-runs 5`, `-N` / `shell=none`) across 63 CLI cases (59 canonical cases across `jq`, `csv`, `xml`, `yaml`, `html`, `toml` + 4 `showcase` cases). Every benchmarked case exited 0 with **0 parity diffs** across all tools.
- **Native library protocol:** Best of 3 interleaved rounds of each binary's built-in median of 10 timed calls after 2 warm-ups (byte-preserving edit commits: best of 3 commits × 3 interleaved rounds). All comparable rows enforce strict 64-bit FNV-1a checksum parity unless explicitly noted.
- **Multi-threading:** Single-threaded (`1T`) unless explicitly labeled `6T` (6 worker threads).

### Peer Tool & Library Versions

| Category | Peers |
| --- | --- |
| **CLI** | `jq-1.8.2`, `jaq 3.0.0`, `gojq 0.12.19` (`go1.26.1`), `mlr 6.18.1`, `qsv 20.1.0` (Rust 1.95, jemalloc), `dasel 3.10.1`, `htmlq 0.4.0`, `xmllint` (`libxml 20913`) |
| **JSON** | `simdjson v5.0.5` (C++17, AppleClang 21 `-O3 -DNDEBUG`), `yyjson 0.13.0` (C, `-O3 -DNDEBUG`), `sonic-rs 0.5.10` (Rust release, Fat LTO, `codegen-units=1`), `serde_json 1.0.154` |
| **Schema & Model** | `Blaze` (`sourcemeta/blaze` `db923e9b`, C++20 `-O3 -mcpu=native`, Fat LTO, mimalloc), `jsonschema-rs 0.60.2`, `boon 0.6.1`, `garde 0.23.0` + `serde_json 1.0.154`, `msgspec 0.22.0` (CPython 3.13, GC off), `pydantic 2.14.2` (CPython 3.13, GC off) |
| **CBOR & MessagePack** | `minicbor 2.3.1`, `ciborium 0.2.2`, `tinycbor v7.1` (C, no DOM), `QCBOR v1.6.1` (C, no DOM, no UTF-8 check), `libcbor v0.15.0` (C, no UTF-8 check), `cbor2 6.2.0`, `rmp-serde 1.3.1` / `rmpv 1.3.1` (`rmp 0.8.15`), `msgspec 0.22.0` |
| **DSV & TOML** | `simd-csv 0.14.0` (Rust NEON streaming), Rust `csv 1.4.0`, Python 3.13 `_csv`, Rust `toml 1.2.1` (`fast_hash`), `toml_edit 0.25.19`, `toml++ v3.4.0`, `toml11 v4.4.0`, Python `tomllib` / `tomli_w 1.2.0` |
| **YAML, XML, HTML** | `rapidyaml 0.16.0`, `libfyaml 1.0.0-rc2` (NEON), `libyaml 0.2.5`, `saphyr`, `serde_yaml_ng 0.10.0`, `pugixml v1.15` (non-validating), `quick-xml 0.42.0` (non-validating), `libxml2 2.16`, `libexpat`, `roxmltree 0.21.2`, `lexbor 3.0.1`, `gumbo 0.10.1`, `html5ever 0.40.1`, `scraper 0.29.0`, `lol_html 3.0.3` |

---

## Where Peers Win (Honest Trade-Offs)

Stury is not fastest on every single workload. Notable rows where external peers currently lead:

1. **HTML document serialization (`write doc`):** `html5ever` (`0.84–1.39 GB/s`) and `lexbor` (`0.51–0.68 GB/s`) outpace `stury` (`0.14–0.26 GB/s`, `0.17×–0.21×` vs best peer) because stury's HTML writer verifies round-trip equivalence while serializing.
2. **XML DOM build vs non-validating `pugixml`:** `pugixml` leads `stury` 1T on XML DOM build (`0.79×` geomean across 3 files: `1.64` vs `2.85 GB/s` on `osm-beatty.xml`, `2.07` vs `2.36 GB/s` on `nasa.xml`, tied `2.21` vs `2.23 GB/s` on `logs.xml`) and on `nasa.xml` doc write (`1.75` vs `2.34 GB/s`); `quick-xml` leads on `osm-beatty.xml` doc write (`5.09` vs `2.73 GB/s`). Both `pugixml` and `quick-xml` are non-validating (`_nv`), skipping XML name, attribute, entity, and namespace checks that stury, `expat`, `libxml2`, and `roxmltree` enforce.
3. **JSON `doc read` on escape-heavy text (`escape.json`):** `yyjson` (`0.86 GB/s`) beats `stury` (`0.73 GB/s`, `0.86×`) because stury decodes escapes lazily during read while `yyjson` decodes eagerly during build.
4. **Full-file JSON `paths` & tiny NDJSON skipping vs non-validating `simdjson`:** `simdjson` On-Demand beats full-file `stury find` on early/middle `wide.json` (`1187.9 µs` vs `1753.6 µs` early; `1438.1 µs` vs `1599.8 µs` middle) and `iterate_many` beats 1T `stury` on 16-byte-line `docs.ndjson` (`2.12` vs `0.85 GB/s`) because On-Demand / `iterate_many` skip unvisited numbers and escapes without validating them. With `stop_early`, stury answers early `wide.json` in `39 ns` and middle in `843.7 µs`; on 6T `docs.ndjson`, stury validates at `4.91 GB/s`.
5. **MessagePack typed marshal on `twitter` and `canada`:** Monomorphized Rust `rmp-serde` beats `stury` on `twitter` (`9.09` vs `6.97 GB/s`, `0.77×`) and float-heavy `canada` (`6.07` vs `2.69 GB/s`, `0.44×`), while stury leads on `logs` (`6.71` vs `4.84 GB/s`) and `citm` (`3.98` vs `2.75 GB/s`).
6. **YAML `logs.yaml` doc write & prebuilt early query:** `rapidyaml` leads on `logs.yaml` doc write (`1.22` vs `0.96 GB/s`, `0.79×`) and prebuilt early `.logs[0].id` lookup (`14 ns` vs `125 ns`, while stury wins build+query `11.33` vs `22.53 ms` and late query `62.3` vs `343.7 µs`).
7. **DSV streaming-only reads on `text.csv` and `wide.csv` 1T framing:** `simd-csv` slightly leads on `text.csv` streaming read (`2.34` vs `2.23 GB/s` — where stury builds a full DOM) and 1T `wide.csv` record framing (`20.86` vs `18.93 GB/s`, while stury wins 6T at `55.47 GB/s` and `wide.csv` 3-of-200 col scan `1.17` vs `2.10 ms`).
8. **Prebuilt HTML first-cell CSS selector:** `scraper` (`145 ns`) and `lexbor` (`166 ns`) edge out `stury` (`208 ns`) on first-cell lookup over an already-built DOM, while stury wins DOM build (`1.08×` vs `lexbor`), build+read (`1.24×`), and last-cell lookup (`229 ns` vs `4.72 ms` / `3.60 ms`).
9. **Strict ECMA-262 regex in JSON Schema (`krakend`):** Stury refuses `krakend` at compile time under ECMA-262 `u` flag (`invalid escape \&`), whereas `Blaze`, `jsonschema-rs`, and `boon` accept it.

---

## 1. CLI Benchmarks (63 Cases)

Speedup `> 1.00×` means `stury` is faster than the peer (`peer_ms / stury_ms`). All 63 cases matched output parity (`0` diffs). Cold `--version` startup (`hyperfine`, Darwin `arm64`, linked only against `libSystem.B.dylib`): **1.7 ms** vs `jaq` `2.1 ms` and `jq` `2.6 ms`.

### Canonical Summary (59 Cases Across 6 Suites)

| Peer Tool | Cases | Geomean (peer / stury) | Min | Max | Parity Diffs |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `jq` | 32 | **19.63×** | 3.47× | 212.37× | 0 |
| `jaq` | 30 | **10.66×** | 1.70× | 154.60× | 0 |
| `gojq` | 30 | **13.31×** | 2.82× | 112.74× | 0 |
| `mlr` | 4 | **34.69×** | 16.67× | 50.70× | 0 |
| `qsv` | 3 | **7.70×** | 7.22× | 8.10× | 0 |
| `dasel` | 13 | **10.96×** | 4.51× | 25.58× | 0 |
| `xmllint` | 6 | **3.93×** | 2.76× | 4.91× | 0 |
| `htmlq` | 2 | **3.18×** | 3.17× | 3.19× | 0 |

### Per-Suite Geomean Speedups (peer / stury)

| Suite | Peer Tool | Cases | Geomean | Min | Max |
| :--- | :--- | ---: | ---: | ---: | ---: |
| `jq` (JSON/NDJSON/JSONC/regex) | `jq` / `jaq` / `gojq` | 30 | **17.84×** / **10.66×** / **13.31×** | 3.47× / 1.70× / 2.82× | 212.37× / 154.60× / 112.74× |
| `csv` | `mlr` / `qsv` / `jq` | 4 / 3 / 2 | **34.69×** / **7.70×** / **82.11×** | 16.67× / 7.22× / 50.31× | 50.70× / 8.10× / 134.02× |
| `xml` | `xmllint` | 6 | **3.93×** | 2.76× | 4.91× |
| `yaml` | `dasel` | 7 | **16.02×** | 7.72× | 25.58× |
| `toml` | `dasel` | 6 | **7.04×** | 4.51× | 12.68× |
| `html` | `htmlq` | 2 | **3.18×** | 3.17× | 3.19× |
| `showcase` (33 MiB NDJSON) | `jq` / `jaq` / `gojq` | 2 | **43.98×** / **31.86×** / **56.28×** | 34.81× / 31.34× / 52.18× | 55.56× / 32.38× / 60.70× |

### Representative CLI Case Timings (ms, lower is better)

| Suite | Case | `stury` | Peers (`ms`, speedup) |
| :--- | :--- | ---: | :--- |
| `jq` | `logs_id` | **4.23** | `jaq` 63.98 (15.11×) · `jq` 74.06 (17.50×) · `gojq` 97.54 (23.04×) |
| `jq` | `logs_pretty` | **5.05** | `jaq` 90.99 (18.01×) · `gojq` 118.08 (23.37×) · `jq` 216.64 (42.88×) |
| `jq` | `ndjson_all` | **3.96** | `jaq` 79.05 (19.95×) · `gojq` 131.50 (33.19×) · `jq` 202.43 (51.09×) |
| `jq` | `jsonc_id` | **4.41** | `jaq` 376.43 (85.30×) · `jq` 394.36 (89.36×) · `gojq` 412.88 (93.55×) |
| `jq` | `filter_select` | **4.25** | `jaq` 62.31 (14.66×) · `gojq` 64.58 (15.19×) · `jq` 73.40 (17.27×) |
| `jq` | `filter_group` | **9.72** | `jaq` 62.44 (6.42×) · `gojq` 70.44 (7.25×) · `jq` 113.54 (11.68×) |
| `jq` | `regex_test` | **4.99** | `gojq` 70.00 (14.03×) · `jq` 104.23 (20.90×) · `jaq` 139.94 (28.06×) |
| `jq` | `regex_gsub_raw` | **11.01** | `gojq` 1241.18 (112.74×) · `jaq` 1702.10 (154.60×) · `jq` 2338.15 (212.37×) |
| `jq` | `twitter_names` | **2.48** | `jaq` 4.23 (1.70×) · `gojq` 7.00 (2.82×) · `jq` 8.61 (3.47×) |
| `csv` | `cols_raw` | **4.31** | `qsv` 34.89 (8.10×) · `mlr` 180.38 (41.89×) · `jq` 577.12 (134.02×) |
| `csv` | `filter_raw` | **4.61** | `qsv` 35.92 (7.79×) · `mlr` 188.62 (40.92×) · `jq` 231.90 (50.31×) |
| `csv` | `to_json` | **5.59** | `mlr` 283.42 (50.70×) |
| `xml` | `xml_count` | **13.58** | `xmllint` 66.65 (4.91×) |
| `xml` | `xml_osm_user_raw` | **3.81** | `xmllint` 10.51 (2.76×) |
| `yaml` | `yaml_logs_id` | **18.89** | `dasel` 365.86 (19.36×) |
| `yaml` | `yaml_stripe_paths` | **14.79** | `dasel` 203.54 (13.76×) |
| `toml` | `toml_uv_names` | **4.54** | `dasel` 42.04 (9.25×) |
| `toml` | `toml_logs_ids` | **16.30** | `dasel` 206.63 (12.68×) |
| `html` | `html_first_cell_raw` | **42.56** | `htmlq` 135.66 (3.19×) |
| `showcase` | `showcase_ndjson_33m_raw` | **7.31** | `jaq` 236.67 (32.38×) · `jq` 254.41 (34.81×) · `gojq` 443.68 (60.70×) |
| `showcase` | `showcase_check_ndjson_33m` | **4.39** | `jaq` 137.73 (31.34×) · `gojq` 229.33 (52.18×) · `jq` 244.18 (55.56×) |
| `showcase` | `showcase_check_ndjson_schema` | **3.81** | *(stury streaming schema check)* |
| `showcase` | `showcase_check_applicator_schema` | **8.26** | *(stury factored applicator schema check)* |

---

## 2. JSON Library (`json`, `lib/schema/check`, `lib/schema/model`)

### DOM Build, Read-All, and Key-Lookup (11 Shapes, GB/s)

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

- **Zero-alloc strict validate (1T):** `4.60 GB/s` (`logs.json`, 6T `16.85 GB/s`), `6.71 GB/s` (`twitter.json`), `11.21 GB/s` (`citm_catalog.json`), `10.30 GB/s` (`canada.json`), `26.57 GB/s` (`longtext.json`).
- **JSONC & JSON5 (`logs.jsonc`, `logs.json5`, 8.0 MiB):** validate `4.29` / `3.47 GB/s` (1T), `15.63` / `9.11 GB/s` (6T); DOM build `3.30` / `3.32 GB/s` (1T), `11.03` / `7.84 GB/s` (6T).

### Paths, Typed Unmarshal, NDJSON Records, and Write

- **Get-one-field latency (lower is better):**
  - *Stop on answer (`stop_early` vs `sonic-rs` non-validating skip):* `wide.json` early **39 ns** vs `44 ns` (`1.13×`), middle **843.7 µs** vs `2722.7 µs` (`3.23×`), late **1579.5 µs** vs `5459.5 µs` (`3.46×`), absent **1607.8 µs** vs `7165.1 µs` (`4.46×`); `twitter.json` last key **92.7 µs** vs `316.1 µs` (`3.41×`).
  - *Whole-file read (`stury find` strict vs `simdjson` On-Demand non-validating skip):* `wide.json` early `1753.6 µs` vs **1187.9 µs** (`0.68×`), middle `1599.8 µs` vs **1438.1 µs** (`0.90×`), late **1611.0 µs** vs `1802.2 µs` (`1.12×`), absent **1599.0 µs** vs `1728.7 µs` (`1.08×`); `twitter.json` last key `93.6 µs` vs **89.9 µs** (`0.96×`).

- **Typed Unmarshal (GB/s, 100% parity):**

| Shape | Mode | `stury` | `sonic-rs` | `serde_json` | `stury`/`sonic` | `stury`/`serde` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `logs.json` | borrow / copy | **4.28** / **2.81** | 1.60 / 1.31 | 1.17 / 1.02 | 2.67× / 2.14× | 3.66× / 2.76× |
| `twitter.json` | borrow / copy | **4.74** / **4.31** | 2.03 / 1.90 | 1.88 / 1.81 | 2.33× / 2.27× | 2.53× / 2.38× |
| `citm_catalog.json` | borrow / copy | **8.27** / **6.80** | 2.68 / 2.57 | 2.21 / 1.90 | 3.09× / 2.64× | 3.74× / 3.58× |
| **Geomean** | borrow / copy | — | — | — | **2.68×** / **2.34×** | **3.26×** / **2.87×** |

- **NDJSON Records (GB/s):**
  - *1T validate:* `logs.ndjson` **5.27** vs `simdjson parse_many` `2.70` (`1.95×`), `serde_json` `1.40` (`3.78×`), `sonic-rs` `0.86` (`6.10×`); `twitter.ndjson` **5.28** vs `3.94` / `1.97` / `1.20`; `docs.ndjson` (16 B lines) **0.85** vs `simdjson parse_many` `0.85` (non-validating `iterate_many` `2.12`).
  - *6T validate (vs `simdjson` stage-1 thread):* `logs.ndjson` **24.13** vs `3.52` (`6.86×`, `4.86×` vs `iterate_many`); `twitter.ndjson` **28.97** vs `6.56` (`4.42×`); `docs.ndjson` **4.91** vs `1.07` (`4.60×`, `1.50×` vs `iterate_many`).
  - *Build per record:* `logs.ndjson` **4.79** (1T) / **16.86** (6T) vs `sonic` `0.79`, `serde` `0.37`; `twitter.ndjson` **4.87** / **22.80** vs `1.27` / `0.50`; `docs.ndjson` **0.82** / **4.05** vs `0.41` / `0.20`.
- **Document Write & Struct Marshal (GB/s):**
  - *Doc compact (8 shapes geomean):* `16.18–44.41 GB/s` — **7.99×** `yyjson`, **21.64×** `simdjson` DOM, **2.26×** raw `simdjson::minify`, **8.09×** `sonic-rs`.
  - *Doc pretty (8 shapes geomean):* `6.62–42.91 GB/s` — **5.89×** `yyjson`, **7.34×** `sonic-rs`, **12.03×** `serde_json`.
  - *Typed marshal compact:* `logs` **7.56** vs `yyjson` `2.47` / `sonic` `2.92` / `serde` `1.76`; `twitter` **6.82** vs `2.65` / `4.81` / `2.11`; `citm` **4.94** vs `2.64` / `2.59` / `1.90` (`sort_keys=true` in stury sorts struct fields alongside map keys); `canada` **2.52** vs `1.20` / `1.73` / `1.74`; `nested` **3.19** vs `1.63` / `1.09` / `1.04`.

### JSON Schema Validation (18 Schemas, GB/s)

Single-threaded parse + validate from raw JSON text. Exact verdict parity (`PASS`) on all 18/18 supported schemas (`krakend` refused at compile time under ECMA-262 `u`; `boon` refuses `ui5-manifest` and `cspell`).

| Mode | Geomean vs `Blaze` | Geomean vs `jsonschema-rs` | Geomean vs `boon` (16 schemas) | Selected Rows (`stury` / `Blaze` / `jsonschema-rs` / `boon`, GB/s) |
| :--- | ---: | ---: | ---: | :--- |
| **Verdict (first error)** | **2.68×** (18/18) | **3.57×** (18/18) | **6.05×** (16/16) | `logs`: **1.57** / 0.54 / 0.45 / 0.29 · `openapi`: **1.33** / 0.59 / 0.40 / 0.28 · `geojson`: **1.09** / 0.29 / 0.39 / 0.12 · `applicator`: **0.31** / 0.14 / 0.11 / 0.06 · `aws-cdk`: **3.20** / 0.74 / 0.53 / 0.49 |
| **All errors (sink)** | **6.30×** (18/18) | **3.49×** (18/18) | **5.75×** (16/16) | `logs`: **1.58** / 0.26 / 0.44 / 0.29 · `openapi`: **1.24** / 0.34 / 0.40 / 0.30 · `geojson`: **1.09** / 0.14 / 0.39 / 0.12 · `applicator`: **0.28** / 0.05 / 0.11 / 0.06 · `ansible-meta`: **0.50** / 0.01 / 0.24 / 0.04 |

### Streaming Model Load & Direct Dump (8.0 MiB NDJSON, GB/s)

| Operation | Shape | `stury` | `msgspec` | `garde` (`serde_json`) | `pydantic` |
| :--- | :--- | ---: | ---: | ---: | ---: |
| Load valid | `logs` / `twitter` | **1.37** / **1.94** | 0.30 / 1.12 | 0.28 / 0.94 | 0.22 / 0.86 |
| Load invalid (all errors) | `logs` / `twitter` | **1.15** / **1.93** | — | 0.28 / 0.91 | 0.13 / 0.64 |
| Load invalid (first error) | `logs` / `twitter` | **1.40** / **2.01** | 0.33 / 1.19 | — | — |
| Direct `json.dump` | `logs` / `twitter` | **3.68** / **5.65** | 1.07 / 1.87 | 1.30 / 1.53 | 0.30 / 0.51 |

---

## 3. Binary Formats (`cbor`, `msgpack`)

### CBOR (`logs.cbor` 7.0 MiB, `twitter.cbor` 393 KiB, `citm.cbor` 334 KiB, `logs.seq.cbor` 36,992 items)

- **Validate (strict RFC 8949 + UTF-8):** `5.20` (1T) / `26.78 GB/s` (6T) on `logs.cbor`; `5.88 GB/s` (`twitter`); `3.09 GB/s` (`citm`).
- **DOM Build (geomean across 3 shapes):** **4.09×** `minicbor`, **3.73×** `QCBOR` (no DOM, no UTF-8), **5.41×** `tinycbor` (no DOM), **7.82×** `libcbor` (no UTF-8), **10.9×** `ciborium` (`logs`: **4.78** 1T / **12.18** 6T vs `minicbor` `1.23`, `QCBOR` `1.28`, `ciborium` `0.43`, `cbor2` `0.30 GB/s`).
- **DOM Read-All & Key-Lookup (geomean):** Read **3.21×** `minicbor` / **2.66×** `QCBOR`; Key-lookup **3.84×** `minicbor` / **2.87×** `QCBOR`.
- **Paths (`logs.cbor`):** early `.logs[0].id` **125 ns** (`stop_early`) vs `minicbor` `166 ns`; late `.logs[36972].id` **1.50 ms** (`find`) vs `minicbor` `4.66 ms`.
- **Typed Unmarshal (`logs.cbor`):** borrow **3.29 GB/s** vs `minicbor` `1.67` (`1.97×`), `ciborium` `0.58` (`5.67×`); copy **2.27 GB/s** vs `1.28` (`1.78×`), `0.58` (`3.95×`).
- **Marshal & Write (`logs.cbor`):** typed `.Preferred` **7.47 GB/s** vs `minicbor` `4.25` (`1.76×`), `ciborium` `3.45`, `tinycbor` `2.28`; doc `.Cbor` **70.92 GB/s** (verbatim), `.Preferred` **6.48 GB/s** vs `minicbor` `3.17` (`2.04×`), `ciborium` `1.70`, `cbor2` `0.27`.
- **RFC 8742 Concatenated Records (`logs.seq.cbor`, 36,992 items):**
  - 1T: validate **5.03 GB/s** (vs `minicbor` `1.63`, `ciborium` `0.50`), doc build **2.94 GB/s** (vs `ciborium` `0.35`), scan `.id` **1.61 GB/s**.
  - 6T: validate **28.78 GB/s**, doc build **8.12 GB/s**, scan `.id` **5.83 GB/s**.
- **Edit & Model:** 1,000 scalar edits `27.34 GB/s`; streaming `cbor.load` `1.13 GB/s`, `cbor.dump` `4.28 GB/s`.

### MessagePack (`logs`, `twitter`, `citm`, `canada`, `logs.seq.msgpack`)

- **Validate:** `logs` **5.83** (1T) / **14.84** (6T) vs `rmp-serde` `1.27 GB/s` (`4.60×` 1T); `twitter` **7.58** vs `1.40` (`5.42×`); `citm` **3.38** vs `0.96` (`3.54×`); `canada` **4.66** vs `2.19` (`2.13×`).
- **DOM Build / Read-All / Key-Lookup (geomean across 4 payloads):**
  - Build: **8.30×** `msgspec.msgpack`, **6.42×** `rmpv` (`logs`: **5.58** 1T / **13.05** 6T vs `0.67` / `0.66 GB/s`).
  - Read-All: **28.0×** `msgspec.msgpack`, **4.85×** `rmpv`. Key-Lookup: **18.0×** `msgspec.msgpack`, **7.14×** `rmpv`.
- **Typed Unmarshal:** borrow `logs` **3.85** vs `rmp-serde` `1.56` (`2.48×`), `twitter` **4.16** vs `1.75` (`2.37×`), `citm` **2.23** vs `1.27` (`1.75×`); copy `logs` **2.61** vs `rmp-serde` `1.20` (`2.18×`) / `msgspec` `0.86` (`3.04×`), `twitter` **3.75** vs `1.60` / `2.32`, `citm` **2.18** vs `1.18` / `1.28`.
- **Typed Marshal & Write:**
  - Typed: `logs` **6.34** (`.Compact` **6.71**) vs `rmp-serde` `4.84` / `msgspec` `2.22`; `citm` **3.98** vs `2.75` / `1.80`; `twitter` `6.97` vs `rmp-serde` **9.09** (`0.77×`) / `msgspec` `3.70`; `canada` `2.69` vs `rmp-serde` **6.07** (`0.44×`) / `msgspec` `2.05`.
  - Doc write: verbatim `70.91–88.40 GB/s`; `.Compact` `3.20–9.24 GB/s` (beats both `rmpv` `1.48–3.21` and `msgspec` `1.33–2.89` on all 4 payloads).
- **Records, Edit & Model:** `logs.seq.msgpack` validate **5.69** (1T) / **9.19** (6T) vs `rmp-serde` `1.16 GB/s` (`4.90×` 1T); doc build **1.96** (1T) / **3.89** (6T) vs `rmpv` `0.53 GB/s`; 1,000 scalar edits `29.59 GB/s`; `msgpack.load` `1.23 GB/s`, `msgpack.dump` `3.95 GB/s`.

---

## 4. Tabular & Config Formats (`dsv`, `toml`, `yaml`)

### DSV (`table.csv` 16 MiB, `table.tsv` 8 MiB, `text.csv` 16 MiB, `wide.csv` 8 MiB)

- **Validate & DOM Build (GB/s):**
  - Validate 1T / 6T: `table.csv` **16.62** / **60.27**; `table.tsv` **16.70** / **87.93**; `text.csv` **6.58** / **32.76**; `wide.csv` **20.29** / **68.79**.
  - Build 1T / 6T: `table.csv` **5.06** / **19.39**; `table.tsv` **5.27** / **21.37**; `text.csv` **3.38** / **13.80**; `wide.csv` **5.11** / **21.05**.
- **Read-All Cells (full DOM vs streaming peers, GB/s):** `table.csv` **3.30** vs `simd-csv` `3.16` / Rust `csv` `1.16` / Py `csv` `0.13`; `table.tsv` **3.40** vs `3.02` / `1.17` / `0.12`; `text.csv` `2.23` vs `simd-csv` **2.34** / `1.14` / `0.17`; `wide.csv` **3.00** vs `2.88` / `1.19` / `0.13`.
- **3-of-200 Column Scan (`wide.csv`, lower is better):** `stury scan` **1.17 ms** (build+query `1.87 ms`, prebuilt query `166.0 µs`) vs `simd-csv` `2.10 ms`, Rust `csv` `6.27 ms`, Python `csv` `45.21 ms`.
- **Typed Unmarshal (copy mode, GB/s):** `table.csv` **1.38** (1T) / **6.66** (6T) vs `simd-csv` `0.75` (`1.83×` 1T, `8.83×` 6T), Rust `csv` `0.54`; `table.tsv` **1.37** / **6.56** vs `0.75` / `0.54`; `text.csv` **1.33** / **6.79** vs `0.69` / `0.52`. (Borrow 6T reaches `6.91–9.07 GB/s`.)
- **Typed Marshal & Edit:** Typed marshal **1.57** (`table.csv`), **1.44** (`text.csv`), **1.36** (`table.tsv`) vs Rust `csv` `0.41` / `1.18` / `0.40` (`1.22×–3.81×`). Doc write `4.99–6.22 GB/s` (same delimiter). 1,000-cell byte-preserving edit `27.32–37.89 GB/s`.

### TOML (`logs.toml` 8.3 MiB, `uv-lock-airflow.toml` 3.1 MiB, `cargo-lock-zed.toml` 483 KiB, `pyproject-airflow.toml` 87 KiB)

| Operation | `stury` (GB/s) | Geomean vs Peers (4 files) |
| :--- | :--- | :--- |
| **Validate** | `1.44–2.83` | — |
| **DOM Build** | `1.28–2.38` | **7.28×** Rust `toml` · **15.9×** `toml++` · **93.9×** `tomllib` · **141×** `toml11` |
| **DOM Read-All** | `1.22–2.22` | **6.85×** Rust `toml` · **14.9×** `toml++` |
| **DOM Key-Lookup** | `1.20–2.19` | **6.85×** Rust `toml` · **14.8×** `toml++` |
| **Typed Unmarshal** (`logs.toml`) | **1.21** borrow / **1.00** copy | **5.40×** / **4.63×** Rust `toml` · **75.3×** `msgspec.toml` |
| **Typed Marshal** (`logs.toml`) | **6.31** unsorted / **6.21** sorted | **7.39×** Rust `toml` (`0.85 GB/s`) |
| **Doc Write** (4 files) | `1.32–6.02` unsorted | Beats Rust `toml` (`0.35–0.88`), `toml++` (`0.24–0.49`), `tomli_w` (`0.03–0.06`) 4/4 |
| **Byte-Preserving Edit** (scalar) | `13.84–34.79` | **41.3×** geomean vs `toml_edit` (up to **76.0×** on `logs.toml`: `31.38` vs `0.41 GB/s`) |

### YAML (`logs.yaml` 7.9 MiB, `twitter.yaml` 494 KiB, `citm.yaml` 575 KiB, `openapi-stripe.yaml` 7.6 MiB)

- **DOM Build (geomean across 4 files):** **1.86×** `rapidyaml`, **6.59×** `libfyaml`, **6.43×** `libyaml`, **7.17×** `saphyr` (`0.435–0.753 GB/s` vs `rapidyaml` `0.282–0.395`, `libfyaml` `0.069–0.134`).
- **DOM Read-All / Key-Lookup (geomean):** Read **1.82×** `rapidyaml` / **6.54×** `libfyaml` / **5.84×** `libyaml` / **6.40×** `saphyr`; Key-lookup **1.93×** / **7.36×** / **6.33×** / **7.00×**.
- **Paths (`logs.yaml`):** early `.logs[0].id` `stop_early` **375 ns**, build+query **11.33 ms** vs `rapidyaml` `22.53 ms` (prebuilt query `125 ns` vs `rapidyaml` **14 ns**); late `.logs[36972].id` build+query **11.50 ms** vs `26.93 ms` (prebuilt query **62.3 µs** vs `343.7 µs`).
- **Typed Unmarshal & Marshal:** Unmarshal borrow/copy `logs.yaml` **0.664** / **0.598 GB/s** vs `serde_yaml_ng` `0.075` (`8.85×` / `8.00×`); `twitter.yaml` **0.708** / **0.715** vs `0.100` / `0.098`. Typed block marshal `logs.yaml` **1.740 GB/s** vs `rapidyaml` `0.439` (`3.96×`), `serde_yaml_ng` `0.117` (`14.9×`). Doc write `logs.yaml` `0.962 GB/s` vs `rapidyaml` **1.215** (`0.79×`), `serde_yaml_ng` `0.122` (`7.88×`).
- **Multi-Doc `---` Streams & Edit:** `k8s-prometheus-operator.yaml` (4.4 MiB) validate **1.50** (1T) / **3.15** (6T), build **1.10 GB/s** vs `rapidyaml` `0.41`, `libyaml` `0.18`; `k8s-argo-cd.yaml` (2.0 MiB) build **0.91 GB/s** vs `0.42` / `0.16`. 1,000 scalar edits on `logs.yaml`: `1.07 GB/s`.

---

## 5. Markup Formats (`xml`, `html`)

### XML 1.0 (`logs.xml` 11.3 MiB, `osm-beatty.xml` 1.4 MiB, `nasa.xml` 23.9 MiB)

*`pugixml` (`_nv`) and `quick-xml` (`_nv`) are non-validating: they check tag nesting only and skip XML name, attribute, entity, and namespace validation enforced by `stury`, `expat`, `libxml2`, and `roxmltree`.*

| Operation | `stury` (GB/s) | Peer Comparisons (Geomean across 3 files) |
| :--- | :--- | :--- |
| **Validate (1T)** | `2.02–2.25` | **6.26×** `expat` · **3.90×** `libxml2` SAX · **2.41×** `quick-xml` (`_nv`) |
| **DOM Build (1T / 6T)** | `1.64–2.21` / `2.51–6.38` | **6.32×** `libxml2` · **4.15×** `roxmltree` · **2.16×** `quick-xml` (`_nv`) · **0.79×** `pugixml` (`_nv`, 1T) |
| **DOM Read-All (1T)** | `1.56–2.10` | **6.02×** `libxml2` · **3.98×** `roxmltree` · **1.03×** `pugixml` (`_nv`) |
| **DOM Key-Lookup (1T)** | `1.56–1.99` | **6.22×** `libxml2` · **3.97×** `roxmltree` · **1.07×** `pugixml` (`_nv`) |
| **Paths (`logs.xml`)** | early `stop`: **208 ns** · query: **166 ns** | `build+query`: **8.08 ms** vs `pugixml` `9.89 ms` (late query **167 ns** vs `pugixml` `2.21 ms`, `quick-xml` `15.74 ms`) |
| **Typed Unmarshal & Marshal** (`logs.xml`) | borrow **1.29** · copy **1.06** · marshal **6.77** | Unmarshal **3.49×** / **2.94×** `quick-xml`; marshal **11.1×** `quick-xml` (`0.61 GB/s`) |
| **Doc Write** | `logs` **3.12** · `osm` `2.73` · `nasa` `1.75` | Beats `pugixml` on `logs` (`2.22`) & `osm` (`1.95`), trails on `nasa` (`2.34`); trails `quick-xml` on `osm` (`5.09`) |
| **Byte-Preserving Edit** (`logs.xml`, 1,000 set) | **19.48** | — |

### HTML5 (`logs.html` 7.9 MiB, `whatwg-html.html` 13.2 MiB, `wikipedia-united-states.html` 1.5 MiB, `wikipedia-world-war-ii.html` 1.1 MiB)

| Operation | `stury` | Peer Comparisons (Geomean across 4 files) |
| :--- | :--- | :--- |
| **DOM Build** | `0.304–0.547 GB/s` | **1.08×** `lexbor` · **2.70×** `html5ever` · **5.21×** `gumbo` |
| **DOM Read-All** | `0.302–0.507 GB/s` | **1.24×** `lexbor` · **2.73×** `html5ever` · **5.19×** `gumbo` |
| **DOM Key-Lookup** | `0.286–0.502 GB/s` | **1.24×** `lexbor` · **2.63×** `html5ever` · **4.98×** `gumbo` |
| **Paths / CSS (`logs.html`)** | first `stop`: **22.41 ms** · prebuilt first/last: **208 ns** / **229 ns** | `build+select` first: `31.84 ms` vs `lexbor` **29.53 ms**; last: **31.57 ms** vs `lexbor` `34.29 ms` (prebuilt last **229 ns** vs `lexbor` `4.72 ms`, `scraper` `3.60 ms`) |
| **Typed Unmarshal (`logs.html`, 36,973 rows)** | borrow **32.06 ms** (`258 MB/s`) · copy **34.71 ms** (`238 MB/s`) | — |
| **Doc Write** | `0.141–0.257 GB/s` | `0.34×` `lexbor` (`0.511–0.677 GB/s`) · `0.18×` `html5ever` (`0.841–1.391 GB/s`) |
| **Byte-Preserving Edit** (`logs.html`, 1,000 set) | **12.82 GB/s** | **46.6×** `lol_html` (`0.275 GB/s`) |
