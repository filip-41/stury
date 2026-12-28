# Benchmarks

All M5 Max measurements below were produced directly by the tracked [`bench/`](../bench/README.md) harness (`stury-bench`) on `0.6.0` (**85 total cases: 62 library [36 with external peers + 26 stury-only baselines] and 23 CLI [22 with external peers + 1 stury-only baseline]**), with output parity verified across every multi-tool case (on warmup for CLI cases).

- **Platform:** Apple M5 Max (`macos` / `aarch64` / `arm64-neon`), 18 logical CPUs
- **Build:** `cargo build --profile release-cli --bin stury` (non-PGO; release binaries add PGO) and `cargo build --release --manifest-path bench/Cargo.toml` (`lto = "fat"`, `codegen-units = 1`)
- **Methodology:**
  - CLI runs spawn fresh processes in interleaved rounds (parity verified on warmup, timed with `Stdio::null()`), measuring per-child `Peak RSS` via `wait4`. Note that most CLI inputs outside the 500k tabular fixtures are small (< 1 MB), so CLI startup latency (~1.5–2 ms for `stury` vs ~14–40 ms for heavier peers) contributes significantly on small files; see the steady-state `50k -> 500k` delta table and `2M–10M` scaling table below.
  - Library runs measure in-process wall time plus retired instructions (`Insns/iter`) via macOS `proc_pid_rusage(..., RUSAGE_INFO_V4)` (or Linux `perf_event_open` where permitted). For default 5-round CLI and 7-round library runs (`n < 20`), the empirical 95th-percentile index equals the sample maximum (`Max`).
  - Library JSON peers receive an immutable `&[u8]`: `sonic_rs::from_slice::<serde::de::IgnoredAny>` for validation, `yyjson 0.13.0` (`yyjson_read(..., 0) + yyjson_doc_free`), and `simd-json 0.19` copying into a pre-allocated reusable buffer for in-place `simd_json::to_tape`.
  - Tabular and streaming peers use matching configurations: `ProjectionMask` + row-group stats for `parquet-rs 60`, equal Snappy compression for `.sty` vs Parquet writes, equal 1-column projection for CSV/TSV, single read-transaction wrapping for `sqlite3-wal` point lookups (`rusqlite 0.44` / bundled SQLite `3.55.0`), and streaming `-n 'reduce inputs ...'` for `jq`/`jaq` NDJSON.
- **Reproduce:**
  ```sh
  cargo build --profile release-cli --bin stury
  cargo run --release --manifest-path bench/Cargo.toml -- fixtures
  cargo run --release --manifest-path bench/Cargo.toml -- lib --json bench/results/lib.json
  cargo run --release --manifest-path bench/Cargo.toml -- cli --stury target/release-cli/stury --json bench/results/cli.json
  cargo run --release --manifest-path bench/Cargo.toml -- report --in bench/results/lib.json
  ```

---

## CLI scorecard (23 cases, 13 external peers)

Every CLI benchmark spawns fresh child processes in interleaved rounds, measures median / min / max (labeled `Max` for `< 20`-round runs) wall time and exact per-child peak RSS, and checks canonical output parity against `stury` on warmup. **0 external peer losses across all 22 peer-compared CLI cases on Apple M5 Max** (`log_peg_extract_35k` is a stury-only baseline).

### JSON & NDJSON (`cli_json`)

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `json_filter_count` | stury | 3.20 ms | 3.01 ms | 4.43 ms | 460.5 MB/s | 10.0 MiB | 1.00× | ok |
|  | stury-sq | 3.30 ms | 3.24 ms | 4.81 ms | 446.8 MB/s | 10.2 MiB | — |  |
|  | jaq 3.0.0 | 14.13 ms | 13.92 ms | 14.52 ms | 104.2 MB/s | 20.8 MiB | **4.42× faster** |  |
|  | jq 1.8.2 | 18.62 ms | 18.54 ms | 21.88 ms | 79.1 MB/s | 18.6 MiB | **5.82× faster** |  |
|  | yq 4.53.2 | 48.24 ms | 47.86 ms | 49.78 ms | 30.5 MB/s | 109.4 MiB | **15.08× faster** |  |
| `json_extract_field` | stury | 3.00 ms | 2.73 ms | 3.19 ms | 490.2 MB/s | 9.7 MiB | 1.00× | ok |
|  | stury-sq | 2.71 ms | 2.45 ms | 2.94 ms | 543.8 MB/s | 9.8 MiB | — |  |
|  | jaq 3.0.0 | 10.05 ms | 9.87 ms | 10.38 ms | 146.5 MB/s | 20.5 MiB | **3.35× faster** |  |
|  | jq 1.8.2 | 17.25 ms | 16.62 ms | 17.65 ms | 85.4 MB/s | 18.4 MiB | **5.74× faster** |  |
|  | dasel | 37.79 ms | 35.76 ms | 38.45 ms | 39.0 MB/s | 40.0 MiB | **12.58× faster** |  |
| `ndjson_filter_sum` | stury | 3.12 ms | 3.00 ms | 3.33 ms | 870.5 MB/s | 9.4 MiB | 1.00× | ok |
|  | stury-jq | 17.14 ms | 16.91 ms | 17.60 ms | 158.7 MB/s | 5.7 MiB | — |  |
|  | jaq 3.0.0 (`-n` stream) | 21.31 ms | 21.12 ms | 21.40 ms | 127.6 MB/s | 6.8 MiB | **6.82× faster** |  |
|  | jq 1.8.2 (`-n` stream) | 30.23 ms | 29.62 ms | 30.85 ms | 90.0 MB/s | 3.0 MiB | **9.68× faster** |  |
|  | duckdb 2.0.1 | 39.60 ms | 39.33 ms | 40.48 ms | 68.7 MB/s | 40.5 MiB | **12.68× faster** |  |
|  | mlr 6.18.1 | 81.22 ms | 80.57 ms | 83.17 ms | 33.5 MB/s | 96.5 MiB | **26.00× faster** |  |

### Tabular and analytical (`cli_tabular`: 50k, 500k, and nested Parquet)

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `csv_count_50k` | stury | 3.75 ms | 3.51 ms | 3.89 ms | 975.1 MB/s | 13.2 MiB | 1.00× | ok |
|  | stury-1t | 3.45 ms | 3.14 ms | 3.61 ms | 1.06 GB/s | 9.2 MiB | — |  |
|  | qsv 20.1.0 | 14.04 ms | 13.90 ms | 14.55 ms | 260.2 MB/s | 17.8 MiB | **3.75× faster** |  |
|  | mlr 6.18.1 | 32.41 ms | 32.28 ms | 33.11 ms | 112.7 MB/s | 83.1 MiB | **8.65× faster** |  |
|  | duckdb 2.0.1 | 43.54 ms | 42.66 ms | 44.31 ms | 83.9 MB/s | 38.5 MiB | **11.62× faster** |  |
| `csv_groupby_sum_50k` | stury | 4.17 ms | 4.02 ms | 4.24 ms | 875.6 MB/s | 12.0 MiB | 1.00× | ok |
|  | stury-1t | 4.01 ms | 3.81 ms | 4.06 ms | 911.5 MB/s | 9.8 MiB | — |  |
|  | mlr 6.18.1 | 33.18 ms | 33.05 ms | 33.66 ms | 110.1 MB/s | 90.6 MiB | **7.95× faster** |  |
|  | duckdb 2.0.1 | 43.53 ms | 42.94 ms | 44.04 ms | 83.9 MB/s | 41.5 MiB | **10.43× faster** |  |
| `parquet_groupby_sum_50k` | stury | 2.51 ms | 2.40 ms | 2.61 ms | 717.0 MB/s | 6.0 MiB | 1.00× | ok |
|  | stury-1t | 2.34 ms | 2.15 ms | 2.49 ms | 768.9 MB/s | 6.0 MiB | — |  |
|  | duckdb 2.0.1 | 21.27 ms | 20.66 ms | 21.63 ms | 84.6 MB/s | 33.3 MiB | **8.47× faster** |  |
| `parquet_join_dim` | stury | 2.91 ms | 2.91 ms | 3.08 ms | 617.5 MB/s | 7.1 MiB | 1.00× | ok |
|  | duckdb 2.0.1 | 23.08 ms | 22.52 ms | 23.53 ms | 78.0 MB/s | 39.7 MiB | **7.92× faster** |  |
| `parquet_window_top10` | stury | 4.90 ms | 4.72 ms | 4.99 ms | 367.4 MB/s | 14.2 MiB | 1.00× | ok |
|  | duckdb 2.0.1 | 22.12 ms | 21.62 ms | 22.95 ms | 81.4 MB/s | 36.0 MiB | **4.52× faster** |  |
| `tsv_filter_count_50k` | stury | 3.81 ms | 3.53 ms | 3.94 ms | 959.2 MB/s | 11.5 MiB | 1.00× | ok |
|  | duckdb 2.0.1 | 39.79 ms | 39.51 ms | 39.87 ms | 91.8 MB/s | 36.1 MiB | **10.45× faster** |  |
|  | mlr 6.18.1 | 50.58 ms | 48.95 ms | 50.83 ms | 72.2 MB/s | 121.4 MiB | **13.28× faster** |  |
| `csv_groupby_sum_500k` | stury | 7.19 ms | 6.94 ms | 7.59 ms | 5.22 GB/s | 101.9 MiB | 1.00× | ok |
|  | stury-1t | 20.08 ms | 19.82 ms | 20.22 ms | 1.87 GB/s | 9.8 MiB | **2.79× faster** |  |
|  | duckdb 2.0.1 | 52.83 ms | 51.84 ms | 53.11 ms | 710.4 MB/s | 78.7 MiB | **7.34× faster** |  |
|  | mlr 6.18.1 | 227.37 ms | 227.13 ms | 228.46 ms | 165.1 MB/s | 454.4 MiB | **31.61× faster** |  |
| `parquet_groupby_sum_500k` | stury | 3.51 ms | 3.20 ms | 3.55 ms | 5.23 GB/s | 11.2 MiB | 1.00× | ok |
|  | stury-1t | 5.17 ms | 5.01 ms | 5.24 ms | 3.56 GB/s | 6.3 MiB | **1.47× faster** |  |
|  | duckdb 2.0.1 | 22.92 ms | 22.39 ms | 23.11 ms | 801.7 MB/s | 45.2 MiB | **6.53× faster** |  |
| `parquet_join_500k` | stury | 4.23 ms | 3.85 ms | 4.30 ms | 4.35 GB/s | 12.6 MiB | 1.00× | ok |
|  | duckdb 2.0.1 | 23.83 ms | 23.39 ms | 24.17 ms | 771.0 MB/s | 49.2 MiB | **5.64× faster** |  |
| `parquet_nested_query` | stury | 2.69 ms | 2.51 ms | 2.74 ms | 47.9 MB/s | 6.0 MiB | 1.00× | ok |
|  | duckdb 2.0.1 | 21.04 ms | 20.71 ms | 21.67 ms | 6.1 MB/s | 29.1 MiB | **7.83× faster** |  |

#### Steady-state scaling delta (`50k -> 500k` rows, `+450k` incremental)

Comparing 50k and 500k medians isolates steady-state per-row execution cost from CLI startup overhead (`Δt = t_500k - t_50k`):

| Workload | Tool | 50k Median | 500k Median | Incremental `Δt` (+450k rows) | Incremental Throughput |
| --- | --- | ---: | ---: | ---: | ---: |
| `csv_groupby_sum` (~3.6 → 36 MiB) | stury | 4.17 ms | 7.19 ms | **+3.02 ms** | **148.9M rows/s** |
|  | stury-1t | 4.01 ms | 20.08 ms | +16.07 ms | 28.0M rows/s |
|  | duckdb 2.0.1 | 43.53 ms | 52.83 ms | +9.30 ms | 48.4M rows/s |
|  | mlr 6.18.1 | 33.18 ms | 227.37 ms | +194.19 ms | 2.3M rows/s |
| `parquet_groupby_sum` (~1.8 → 17.5 MiB) | stury | 2.51 ms | 3.51 ms | **+1.00 ms** | **449.6M rows/s** |
|  | stury-1t | 2.34 ms | 5.17 ms | +2.83 ms | 159.2M rows/s |
|  | duckdb 2.0.1 | 21.27 ms | 22.92 ms | +1.64 ms | 273.7M rows/s |
| `parquet_join` (`50k` / `500k × 8`) | stury | 2.91 ms | 4.23 ms | **+1.31 ms** | **342.7M rows/s** |
|  | duckdb 2.0.1 | 23.08 ms | 23.83 ms | +0.74 ms | 604.2M rows/s |

On CSV and Parquet `GROUP BY` aggregations, `stury` leads both end-to-end (6.53×–7.34×) and in steady-state incremental throughput (1.64×–3.08×). On `parquet_join`, zero-copy dictionary-code probing cuts `stury`'s incremental `+450k` join time to `+1.31 ms` (`5.64×` faster end-to-end vs DuckDB).

#### Ad-hoc large-scale analytical scaling (`2M–10M` rows, Apple M5 Max)

To verify steady-state scaling beyond the tracked `stury-bench` 500k fixtures, we ran a separate ad-hoc comparison (5 interleaved rounds, exact output parity, `wait4` peak RSS) against `duckdb 2.0.1` on randomized `2M`-row CSV (`31.8 MiB`) and `10M`-row Snappy Parquet (`168.9 MiB`, covering dictionary-encoded 6-value string keys, 500k integer keys, and 500k plain-encoded string keys; not part of the tracked 85-case suite; ratios vary with file layout and compression):

| Workload | `stury` | `duckdb 2.0.1` | Peak RSS (`stury` / `duckdb`) | Result |
| --- | ---: | ---: | ---: | --- |
| `pq_groupby_10m` (10M Parquet rows) | **7.6 ms** | 28.0 ms | 24.9 / 91.3 MiB | **3.69× faster** (`stury`) |
| `csv_groupby_2m` (2M CSV rows) | **9.8 ms** | 55.6 ms | 89.5 / 73.3 MiB | **5.69× faster** (`stury`) |
| `pq_join_500k_int_10m` (500k × 10M, random integer key) | **21.9 ms** | 39.2 ms | 93.3 / 210.2 MiB | **1.79× faster** (`stury`) |
| `pq_join_dim6_str_10m` (6-row dim × 10M, dict string key) | **10.8 ms** | 32.3 ms | 27.0 / 109.6 MiB | **3.01× faster** (`stury`) |
| `pq_join_500k_str_10m` (500k × 10M, plain string key) | **45.5 ms** | 71.1 ms | 186.0 / 298.3 MiB | **1.56× faster** (`stury`) |

With zero-copy Parquet dictionary-code joins (`DictProbeCache`), `stury` stays ahead of `duckdb 2.0.1` across all five 2M–10M workloads (`1.56×–5.69×` faster, with `1.6×–4.1×` lower RSS on the Parquet queries).

### Markup, config, logs, edit, and storage (`cli_markup_config`, `cli_regex_log`, `cli_edit_diff`, `cli_db`)

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `yaml_query_count` | stury | 2.38 ms | 2.33 ms | 2.99 ms | 78.1 MB/s | 5.0 MiB | 1.00× | ok |
|  | yq 4.53.2 | 15.11 ms | 14.80 ms | 15.30 ms | 12.3 MB/s | 30.9 MiB | **6.35× faster** |  |
| `toml_validate_1500` | stury | 2.10 ms | 1.95 ms | 2.40 ms | 79.8 MB/s | 3.7 MiB | 1.00× | ok |
|  | taplo 0.10.0 | 19.62 ms | 19.47 ms | 21.02 ms | 8.6 MB/s | 20.2 MiB | **9.33× faster** |  |
| `toml_extract_scalar` | stury | 2.42 ms | 2.27 ms | 2.60 ms | 69.4 MB/s | 5.0 MiB | 1.00× | ok |
|  | dasel | 9.36 ms | 8.66 ms | 9.51 ms | 17.9 MB/s | 16.3 MiB | **3.88× faster** |  |
|  | yq 4.53.2† | 3.357 s | 3.221 s | 3.362 s | 0.0 MB/s | 46.8 MiB | **1,389.74× faster**† |  |
| `xml_xpath_count_6000` | stury | 2.56 ms | 2.51 ms | 2.87 ms | 280.8 MB/s | 5.7 MiB | 1.00× | ok |
|  | xmllint | 5.50 ms | 5.19 ms | 5.62 ms | 130.6 MB/s | 9.9 MiB | **2.15× faster** |  |
|  | xmlstarlet 1.7.0 | 6.19 ms | 6.00 ms | 6.48 ms | 116.0 MB/s | 11.2 MiB | **2.42× faster** |  |
| `html_css_titles_3000` | stury | 3.68 ms | 3.40 ms | 3.75 ms | 157.9 MB/s | 8.1 MiB | 1.00× | ok |
|  | htmlq 0.4.0 | 14.48 ms | 13.77 ms | 15.71 ms | 40.2 MB/s | 17.0 MiB | **3.93× faster** |  |
| `log_5xx_regex_count` | stury | 2.15 ms | 2.11 ms | 2.47 ms | 1.54 GB/s | 4.1 MiB | 1.00× | ok |
|  | rg 15.2.0 | 3.13 ms | 3.03 ms | 3.53 ms | 1.06 GB/s | 5.5 MiB | **1.45× faster** |  |
| `log_peg_extract_35k` | stury | 3.88 ms | 3.78 ms | 3.98 ms | 856.9 MB/s | 11.1 MiB | 1.00× | ok |
| `edit_yaml_scalar` | stury | 2.25 ms | 2.07 ms | 2.54 ms | 21.8 MB/s | 4.5 MiB | 1.00× | ok |
|  | yq 4.53.2 | 11.37 ms | 10.71 ms | 11.55 ms | 4.3 MB/s | 25.9 MiB | **5.06× faster** |  |
| `edit_json_scalar` | stury | 1.61 ms | 1.53 ms | 2.08 ms | 23.1 MB/s | 3.3 MiB | 1.00× | ok |
|  | jq 1.8.2 | 3.82 ms | 3.57 ms | 4.03 ms | 9.8 MB/s | 3.4 MiB | **2.37× faster** |  |
| `db_cli_sql_sum_5k` | stury | 2.01 ms | 1.92 ms | 2.41 ms | 452.5 MB/s | 5.8 MiB | 1.00× | ok |
|  | sqlite3 3.54.0 | 3.44 ms | 3.38 ms | 4.10 ms | 264.3 MB/s | 3.5 MiB | **1.71× faster** |  |

*†Note on `toml_extract_scalar`: `yq 4.53.2 -p toml` legitimately takes ~3.1–3.4 s on the 164 KB `config.toml` fixture due to yq's TOML parser implementation; `dasel` (9.36 ms, 3.88×) is the faster external peer in that row.*

---

## Library scorecard (62 cases, 20 external Rust/C peer crates and libraries)

**0 external peer losses across all 62 library cases on Apple M5 Max** (internal sibling comparisons noted inline).

### JSON and NDJSON (`json`: including `yyjson 0.13.0`, `simd-json 0.19`, JCS, and partial streaming)

> **Methodology note:** Every tool receives an immutable `&[u8]` JSON buffer and validates strict UTF-8 and RFC 8259 syntax (verified on negative test vectors). `yyjson 0.13.0` (C, MIT, compiled with `-O3` via `cc`) has no DOM-less validator, so both `validate_*` and `dom_build_*` execute `yyjson_read(..., 0)` + `yyjson_doc_free`. `simd-json 0.19` parses in place on a mutable slice, so each timed iteration copies `&[u8]` into a pre-allocated reusable buffer before `simd_json::to_tape`. `stury`'s `TreeTape` stores validated byte spans and decodes numbers and string escapes lazily on access, whereas `yyjson` and `simd-json` eagerly parse floats and unescape strings during DOM/tape construction.

| Case | Tool | Median | Min | Max | Throughput | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `validate_logs` | stury | 380.9 µs | 370.7 µs | 382.4 µs | 3.87 GB/s | 8.81M | 1.00× | ok |
|  | yyjson 0.13.0 | 705.7 µs | 688.4 µs | 715.6 µs | 2.09 GB/s | 15.97M | **1.85× faster** |  |
|  | simd-json 0.19 | 888.0 µs | 867.6 µs | 908.0 µs | 1.66 GB/s | 26.31M | **2.33× faster** |  |
|  | serde_json (`IgnoredAny`) | 1.41 ms | 1.38 ms | 1.43 ms | 1.05 GB/s | 21.28M | **3.69× faster** |  |
|  | sonic-rs (`IgnoredAny`) | 1.59 ms | 1.56 ms | 1.61 ms | 925.2 MB/s | 18.71M | **4.18× faster** |  |
| `dom_build_logs` | stury | 423.4 µs | 408.6 µs | 426.9 µs | 3.48 GB/s | 12.38M | 1.00× | ok |
|  | sonic-rs | 619.8 µs | 607.7 µs | 622.4 µs | 2.38 GB/s | 18.59M | **1.46× faster** |  |
|  | yyjson 0.13.0 | 712.1 µs | 690.6 µs | 715.2 µs | 2.07 GB/s | 15.97M | **1.68× faster** |  |
|  | simd-json 0.19 | 879.2 µs | 855.8 µs | 899.5 µs | 1.68 GB/s | 26.30M | **2.08× faster** |  |
|  | serde_json | 4.71 ms | 4.65 ms | 4.79 ms | 312.7 MB/s | 114.45M | **11.13× faster** |  |
| `validate_twitter` | stury | 90.3 µs | 87.8 µs | 90.7 µs | 7.00 GB/s | 2.17M | 1.00× | ok |
|  | yyjson 0.13.0 | 134.5 µs | 131.3 µs | 136.1 µs | 4.70 GB/s | 3.55M | **1.49× faster** |  |
|  | simd-json 0.19 | 205.7 µs | 199.1 µs | 210.2 µs | 3.07 GB/s | 5.41M | **2.28× faster** |  |
|  | serde_json (`IgnoredAny`) | 263.1 µs | 259.2 µs | 267.1 µs | 2.40 GB/s | 5.07M | **2.92× faster** |  |
|  | sonic-rs (`IgnoredAny`) | 317.0 µs | 311.5 µs | 320.8 µs | 1.99 GB/s | 4.21M | **3.51× faster** |  |
| `dom_build_twitter` | stury | 96.6 µs | 94.0 µs | 97.9 µs | 6.53 GB/s | 2.70M | 1.00× | ok |
|  | yyjson 0.13.0 | 134.7 µs | 130.9 µs | 135.8 µs | 4.69 GB/s | 3.55M | **1.39× faster** |  |
|  | simd-json 0.19 | 203.0 µs | 199.6 µs | 203.8 µs | 3.11 GB/s | 5.41M | **2.10× faster** |  |
|  | sonic-rs | 212.7 µs | 206.4 µs | 214.3 µs | 2.97 GB/s | 5.46M | **2.20× faster** |  |
|  | serde_json | 1.02 ms | 1.00 ms | 1.04 ms | 618.1 MB/s | 21.92M | **10.57× faster** |  |
| `validate_citm_catalog` | stury | 174.1 µs | 169.7 µs | 174.8 µs | 9.92 GB/s | 5.06M | 1.00× | ok |
|  | yyjson 0.13.0 | 354.2 µs | 344.1 µs | 355.8 µs | 4.88 GB/s | 9.94M | **2.03× faster** |  |
|  | simd-json 0.19 | 484.6 µs | 471.1 µs | 489.9 µs | 3.56 GB/s | 13.62M | **2.78× faster** |  |
|  | sonic-rs (`IgnoredAny`) | 654.4 µs | 637.0 µs | 659.6 µs | 2.64 GB/s | 10.53M | **3.76× faster** |  |
|  | serde_json (`IgnoredAny`) | 714.4 µs | 707.9 µs | 724.0 µs | 2.42 GB/s | 19.51M | **4.10× faster** |  |
| `dom_build_citm_catalog` | stury | 208.1 µs | 204.6 µs | 211.2 µs | 8.30 GB/s | 7.03M | 1.00× | ok |
|  | yyjson 0.13.0 | 349.8 µs | 343.8 µs | 354.8 µs | 4.94 GB/s | 9.94M | **1.68× faster** |  |
|  | simd-json 0.19 | 484.0 µs | 475.6 µs | 490.0 µs | 3.57 GB/s | 13.62M | **2.33× faster** |  |
|  | sonic-rs | 492.3 µs | 487.1 µs | 496.8 µs | 3.51 GB/s | 12.41M | **2.37× faster** |  |
|  | serde_json | 1.81 ms | 1.77 ms | 1.86 ms | 955.4 MB/s | 47.60M | **8.69× faster** |  |
| `validate_canada` | stury | 213.9 µs | 209.7 µs | 214.7 µs | 10.52 GB/s | 6.15M | 1.00× | ok |
|  | serde_json (`IgnoredAny`) | 1.02 ms | 1.00 ms | 1.03 ms | 2.20 GB/s | 27.37M | **4.78× faster** |  |
|  | yyjson 0.13.0 | 1.07 ms | 1.04 ms | 1.08 ms | 2.10 GB/s | 32.28M | **5.01× faster** |  |
|  | sonic-rs (`IgnoredAny`) | 1.33 ms | 1.31 ms | 1.35 ms | 1.69 GB/s | 24.16M | **6.23× faster** |  |
|  | simd-json 0.19 | 1.83 ms | 1.81 ms | 1.86 ms | 1.23 GB/s | 41.79M | **8.57× faster** |  |
| `dom_build_canada` | stury | 436.9 µs | 432.8 µs | 443.3 µs | 5.15 GB/s | 13.72M | 1.00× | ok |
|  | yyjson 0.13.0 | 1.07 ms | 1.04 ms | 1.07 ms | 2.11 GB/s | 32.28M | **2.44× faster** |  |
|  | sonic-rs | 1.19 ms | 1.16 ms | 1.21 ms | 1.89 GB/s | 36.09M | **2.73× faster** |  |
|  | simd-json 0.19 | 1.84 ms | 1.80 ms | 1.85 ms | 1.23 GB/s | 41.79M | **4.20× faster** |  |
|  | serde_json | 5.07 ms | 5.04 ms | 5.10 ms | 443.7 MB/s | 107.93M | **11.61× faster** |  |
| `typed_decode_logs` | stury (`#[derive(SturyDecode)]`) | 1.35 ms | 1.31 ms | 1.36 ms | 1.09 GB/s | 32.87M | 1.00× | ok |
|  | sonic-rs | 1.76 ms | 1.73 ms | 1.77 ms | 837.9 MB/s | 44.27M | **1.30× faster** |  |
|  | stury-serde-bridge | 1.81 ms | 1.79 ms | 1.84 ms | 814.7 MB/s | 42.26M | — |  |
|  | serde_json | 2.50 ms | 2.46 ms | 2.53 ms | 588.6 MB/s | 58.39M | **1.85× faster** |  |
| `ndjson_validate_20k` | stury (pool) | 114.4 µs | 112.1 µs | 125.3 µs | 23.77 GB/s | 15.27M | 1.00× | ok |
|  | stury-1t | 684.4 µs | 671.1 µs | 696.3 µs | 3.97 GB/s | 14.69M | **5.98× faster** (pool) |  |
|  | serde_json (`IgnoredAny`) | 3.33 ms | 3.29 ms | 3.35 ms | 816.5 MB/s | 57.13M | **29.11× faster** |  |
|  | sonic-rs (`IgnoredAny`) | 3.69 ms | 3.55 ms | 3.71 ms | 736.7 MB/s | 60.96M | **32.26× faster** |  |
| `ndjson_columnar_sum` | stury | 1.63 ms | 1.59 ms | 1.69 ms | 1.67 GB/s | 51.13M | 1.00× | ok |
|  | sonic-rs | 3.25 ms | 3.21 ms | 3.28 ms | 837.3 MB/s | 64.56M | **1.99× faster** |  |
|  | serde_json | 3.72 ms | 3.67 ms | 3.74 ms | 730.7 MB/s | 80.09M | **2.28× faster** |  |
| `json_jcs_canonicalize_logs` | stury (1,429.0 KiB) | 4.28 ms | 4.15 ms | 4.33 ms | 344.2 MB/s | 91.65M | 1.00× | ok |
| `json_partial_stream` | stury | 3.56 ms | 3.43 ms | 3.69 ms | 414.3 MB/s | 75.89M | 1.00× | ok |

### Tabular (`tabular`: including nested Parquet and complex Arrow IPC)

| Case | Tool | Median | Min | Max | Throughput | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `csv_scan_50k` | stury (pool, 1-col) | 661.8 µs | 642.2 µs | 667.0 µs | 5.52 GB/s | 24.82M | 1.00× | ok |
|  | stury-1t (1-col) | 1.04 ms | 1.02 ms | 1.06 ms | 3.52 GB/s | 23.78M | **1.57× faster** (pool) |  |
|  | csv crate | 3.16 ms | 3.12 ms | 3.22 ms | 1.16 GB/s | 67.16M | **4.78× faster** |  |
| `tsv_scan_50k` | stury (pool, 1-col) | 639.3 µs | 632.4 µs | 645.4 µs | 5.71 GB/s | 24.57M | 1.00× | ok |
|  | stury-1t (1-col) | 1.03 ms | 1.01 ms | 1.04 ms | 3.55 GB/s | 23.46M | **1.61× faster** (pool) |  |
|  | csv crate | 3.19 ms | 3.13 ms | 3.19 ms | 1.15 GB/s | 67.17M | **4.98× faster** |  |
| `parquet_read_50k` | stury | 1.24 ms | 1.23 ms | 1.26 ms | 1.45 GB/s | 23.12M | 1.00× | ok |
|  | stury-1t | 1.25 ms | 1.22 ms | 1.28 ms | 1.44 GB/s | 23.12M | — |  |
|  | parquet-rs 60 | 2.49 ms | 2.45 ms | 2.54 ms | 721.8 MB/s | 30.89M | **2.01× faster** |  |
| `arrow_ipc_read_50k` | stury | 165.0 µs | 161.2 µs | 167.7 µs | 24.77 GB/s | 4.11M | 1.00× | ok |
|  | arrow-ipc 60 | 310.1 µs | 298.7 µs | 320.0 µs | 13.18 GB/s | 7.87M | **1.88× faster** |  |
| `sql_groupby_parquet` | stury | 2.20 ms | 2.17 ms | 2.21 ms | 819.7 MB/s | 49.34M | 1.00× | ok |
|  | stury-1t | 2.21 ms | 2.16 ms | 2.24 ms | 814.3 MB/s | 49.38M | — |  |
| `sql_join_parquet` | stury | 514.1 µs | 501.6 µs | 520.0 µs | 3.50 GB/s | 13.30M | 1.00× | ok |
|  | stury-1t | 518.8 µs | 501.9 µs | 521.3 µs | 3.47 GB/s | 13.32M | — |  |
| `sql_window_parquet` | stury | 1.86 ms | 1.85 ms | 1.87 ms | 969.5 MB/s | 50.15M | 1.00× | ok |
|  | stury-1t | 2.30 ms | 2.29 ms | 2.37 ms | 783.8 MB/s | 49.41M | — |  |
| `parquet_nested_read_10k` | stury | 245.9 µs | 241.9 µs | 247.0 µs | 523.8 MB/s | 6.08M | 1.00× | ok |
|  | stury-1t | 246.7 µs | 238.5 µs | 255.4 µs | 522.2 MB/s | 6.09M | — |  |
|  | parquet-rs 60 | 579.7 µs | 550.0 µs | 613.1 µs | 222.2 MB/s | 10.37M | **2.36× faster** |  |
| `parquet_nested_write_10k` | stury-parquet (125.8 KiB) | 348.2 µs | 339.2 µs | 362.1 µs | 369.9 MB/s | 6.63M | 1.00× | ok |
|  | parquet-rs 60 (111.4 KiB) | 1.16 ms | 1.13 ms | 1.20 ms | 111.2 MB/s | 24.56M | **3.33× faster** |  |
| `arrow_complex_roundtrip_10k` | stury | 3.13 ms | 3.07 ms | 3.15 ms | 286.3 MB/s | 76.63M | 1.00× | ok |

### Markup and config (`markup_config`: including streaming `HtmlRewriter` and `#[derive(SturyModel)]`)

| Case | Tool | Median | Min | Max | Throughput | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `yaml_parse_1500` | stury | 193.8 µs | 190.7 µs | 200.5 µs | 958.4 MB/s | 5.67M | 1.00× | ok |
|  | saphyr | 2.74 ms | 2.70 ms | 2.76 ms | 67.7 MB/s | 59.48M | **14.15× faster** |  |
|  | serde_yaml_ng | 3.50 ms | 3.46 ms | 3.55 ms | 53.1 MB/s | 91.95M | **18.05× faster** |  |
| `toml_parse_1500` | stury | 148.5 µs | 143.3 µs | 149.8 µs | 1.13 GB/s | 4.78M | 1.00× | ok |
|  | toml | 2.70 ms | 2.64 ms | 2.72 ms | 62.2 MB/s | 53.73M | **18.15× faster** |  |
| `xml_parse_6000` | stury | 512.8 µs | 497.3 µs | 517.5 µs | 1.40 GB/s | 17.89M | 1.00× | ok |
|  | quick-xml | 1.23 ms | 1.14 ms | 1.24 ms | 585.0 MB/s | 25.93M | **2.39× faster** |  |
|  | roxmltree | 1.54 ms | 1.51 ms | 1.55 ms | 465.1 MB/s | 44.96M | **3.01× faster** |  |
| `html_parse_3000` | stury | 1.18 ms | 1.15 ms | 1.19 ms | 493.4 MB/s | 36.86M | 1.00× | ok |
| `hcl_validate_1000` | stury | 123.7 µs | 119.9 µs | 125.9 µs | 1.07 GB/s | 3.49M | 1.00× | ok |
| `ini_validate_1500` | stury | 492.5 µs | 472.4 µs | 497.8 µs | 250.2 MB/s | 14.77M | 1.00× | ok |
| `dotenv_validate_3000` | stury | 269.6 µs | 260.1 µs | 274.4 µs | 726.2 MB/s | 7.17M | 1.00× | ok |
| `properties_validate_3000` | stury | 387.4 µs | 374.5 µs | 392.3 µs | 528.2 MB/s | 9.98M | 1.00× | ok |
| `lua_validate_1200` | stury | 1.34 ms | 1.31 ms | 1.35 ms | 87.2 MB/s | 38.08M | 1.00× | ok |
| `jsonc_validate_1200` | stury | 118.9 µs | 114.7 µs | 119.3 µs | 1.27 GB/s | 2.33M | 1.00× | ok |
| `json5_validate_1200` | stury | 108.5 µs | 106.2 µs | 109.7 µs | 1.03 GB/s | 2.76M | 1.00× | ok |
| `html_rewrite_stream_500` | stury (99.7 KiB) | 370.7 µs | 361.6 µs | 376.6 µs | 228.2 MB/s | 7.34M | 1.00× | ok |
|  | lol_html (99.7 KiB) | 454.4 µs | 444.1 µs | 457.7 µs | 186.2 MB/s | 9.91M | **1.23× faster** |  |
| `typed_model_yaml_1500` | stury (`#[derive(SturyModel)]`) | 673.1 µs | 658.5 µs | 684.6 µs | 275.9 MB/s | 18.24M | 1.00× | ok |
|  | serde_yaml_ng | 2.84 ms | 2.80 ms | 2.85 ms | 65.5 MB/s | 75.12M | **4.21× faster** |  |

### Binary and spreadsheets (`binary_sheet`)

| Case | Tool | Median | Min | Max | Throughput | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cbor_decode_4000` | stury | 316.1 µs | 310.3 µs | 320.3 µs | 1.73 GB/s | 10.73M | 1.00× | ok |
|  | ciborium | 2.97 ms | 2.93 ms | 3.02 ms | 183.8 MB/s | 69.49M | **9.40× faster** |  |
| `msgpack_decode_4000` | stury | 253.8 µs | 248.4 µs | 255.5 µs | 2.17 GB/s | 8.77M | 1.00× | ok |
|  | rmp-serde | 1.94 ms | 1.92 ms | 1.96 ms | 283.8 MB/s | 46.92M | **7.65× faster** |  |
| `xlsx_read_4000` | stury | 1.62 ms | 1.61 ms | 1.67 ms | 118.0 MB/s | 39.37M | 1.00× | ok |
|  | calamine 0.41 | 6.15 ms | 6.03 ms | 6.21 ms | 31.1 MB/s | 145.65M | **3.80× faster** |  |
| `ods_read_4000` | stury | 4.65 ms | 4.60 ms | 4.72 ms | 34.9 MB/s | 120.48M | 1.00× | ok |
|  | calamine 0.41 | 6.98 ms | 6.84 ms | 7.04 ms | 23.2 MB/s | 156.74M | **1.50× faster** |  |

### Regex, PEG, and schema validation (`regex_schema`: including Draft-06 and XML DTD)

> Note: `schema_tier1_4000`, `schema_tier2_4000`, and `schema_validate_draft06` measure end-to-end raw JSON byte validation. `stury` validates raw JSON bytes directly with zero DOM construction (Tier 1) or zero-copy tape projection (Tier 2), while `jsonschema` and `boon` parse each record into `serde_json::Value` before validation.

| Case | Tool | Median | Min | Max | Throughput | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `log_extract_35k` | stury (`~peg`) | 3.00 ms | 2.94 ms | 3.03 ms | 1.11 GB/s | 68.71M | 1.00× | ok |
|  | regex crate | 8.44 ms | 8.37 ms | 8.46 ms | 393.6 MB/s | 127.25M | **2.82× faster** |  |
| `schema_tier1_4000` | stury | 866.3 µs | 841.7 µs | 879.3 µs | 632.1 MB/s | 25.92M | 1.00× | ok |
|  | jsonschema | 1.74 ms | 1.71 ms | 1.76 ms | 313.8 MB/s | 42.92M | **2.01× faster** |  |
|  | boon | 2.76 ms | 2.71 ms | 2.80 ms | 198.3 MB/s | 66.31M | **3.19× faster** |  |
| `schema_tier2_4000` | stury | 1.17 ms | 1.13 ms | 1.18 ms | 469.9 MB/s | 31.36M | 1.00× | ok |
|  | jsonschema | 1.88 ms | 1.87 ms | 1.90 ms | 290.7 MB/s | 46.53M | **1.62× faster** |  |
|  | boon | 3.03 ms | 2.98 ms | 3.09 ms | 181.0 MB/s | 73.61M | **2.60× faster** |  |
| `schema_validate_draft06` | stury | 864.6 µs | 857.9 µs | 893.5 µs | 633.4 MB/s | 27.05M | 1.00× | ok |
|  | jsonschema | 2.14 ms | 2.12 ms | 2.18 ms | 256.0 MB/s | 51.94M | **2.47× faster** |  |
| `schema_validate_xml_dtd` | stury | 1.11 ms | 1.08 ms | 1.13 ms | 214.9 MB/s | 31.29M | 1.00× | ok |

### Storage (`.sty`, `.dbsty/`, and codecs) and lossless CST edit / diff (`storage`, `edit_diff`)

| Case | Tool | Median | Min | Max | Throughput | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `container_write_50k` | stury-sty (Snappy, 927.6 KiB) | 3.29 ms | 3.18 ms | 3.41 ms | 1.11 GB/s | 54.76M | 1.00× | ok |
|  | stury-parquet (Snappy, 1,757.6 KiB) | 2.27 ms | 2.23 ms | 2.37 ms | 1.61 GB/s | 37.20M | 0.69× (sibling faster) |  |
|  | stury-arrow (3,990.4 KiB) | 3.93 ms | 3.85 ms | 4.00 ms | 929.6 MB/s | 89.83M | **1.19× faster** |  |
| `container_full_scan_50k` | stury-sty (926.4 KiB) | 955.9 µs | 950.5 µs | 976.7 µs | 992.4 MB/s | 17.13M | 1.00× | ok |
|  | stury-parquet (1,757.6 KiB) | 1.26 ms | 1.23 ms | 1.28 ms | 1.43 GB/s | 23.07M | **1.32× faster** |  |
|  | stury-arrow (3,990.4 KiB) | 173.0 µs | 166.1 µs | 174.0 µs | 23.62 GB/s | 4.20M | 0.18× (sibling faster) |  |
|  | parquet-rs 60 (1,757.6 KiB) | 2.46 ms | 2.39 ms | 2.50 ms | 731.4 MB/s | 30.49M | **2.57× faster** |  |
| `container_selective_prune` | stury-sty (`Projection` + zone-map/SBBF) | 46.9 µs | 46.1 µs | 47.2 µs | 20.23 GB/s | 652.0K | 1.00× | ok |
|  | stury-parquet (`Projection` + row-group stats) | 75.7 µs | 73.8 µs | 76.3 µs | 23.78 GB/s | 1.68M | **1.61× faster** |  |
|  | parquet-rs 60 (`ProjectionMask` + row-group stats) | 468.7 µs | 459.0 µs | 471.0 µs | 3.84 GB/s | 7.00M | **10.00× faster** |  |
| `db_batch_insert_5k` | stury-dbsty (`Buffered`) | 2.26 ms | 2.22 ms | 2.29 ms | 403.3 MB/s | 53.85M | 1.00× | ok |
|  | sqlite3-wal 3.55.0 (`synchronous=NORMAL`) | 3.47 ms | 3.39 ms | 3.52 ms | 262.0 MB/s | 56.15M | **1.54× faster** |  |
| `db_point_lookup_1000` | stury-dbsty (`get_projected`) | 28.2 µs | 27.6 µs | 28.3 µs | — | 873.2K | 1.00× | ok |
|  | sqlite3-wal 3.55.0 *(single read tx)* | 113.4 µs | 110.3 µs | 113.7 µs | — | 2.14M | **4.03× faster** |  |
| `db_sql_scan_sum_5k` | stury-dbsty | 55.8 µs | 54.8 µs | 56.3 µs | 16.29 GB/s | 946.7K | 1.00× | ok |
|  | sqlite3-wal 3.55.0 | 90.6 µs | 87.9 µs | 92.8 µs | 10.04 GB/s | 2.05M | **1.62× faster** |  |
| `db_fts_search_5k` | stury-dbsty-bm25f | 29.7 µs | 29.2 µs | 30.3 µs | 30.61 GB/s | 785.3K | 1.00× | ok |
|  | sqlite3-fts5 3.55.0 | 78.3 µs | 76.5 µs | 79.2 µs | 11.62 GB/s | 1.71M | **2.63× faster** |  |
| `io_bz2_xz_decompress` | stury-bz2 (12.7 KiB) | 1.26 ms | 1.22 ms | 1.30 ms | 147.8 MB/s | 21.58M | 1.00× | ok |
|  | stury-xz (11.9 KiB) | 1.12 ms | 1.08 ms | 1.24 ms | 165.2 MB/s | 14.12M | — |  |
|  | stury-gzip (20.3 KiB) | 259.6 µs | 251.3 µs | 260.8 µs | 715.4 MB/s | 2.53M | — |  |
|  | stury-zstd (39.3 KiB) | 264.2 µs | 261.0 µs | 267.8 µs | 702.9 MB/s | 2.80M | — |  |
|  | stury-lz4 (52.4 KiB) | 222.3 µs | 220.2 µs | 223.2 µs | 835.6 MB/s | 1.87M | — |  |
| `io_compress_roundtrip` | stury-gzip (20.3 KiB) | 1.26 ms | 1.25 ms | 1.28 ms | 147.3 MB/s | 17.04M | 1.00× | ok |
|  | stury-zstd (18.6 KiB) | 378.1 µs | 366.5 µs | 381.0 µs | 491.3 MB/s | 5.14M | — |  |
|  | stury-lz4 (52.4 KiB) | 399.0 µs | 388.4 µs | 416.7 µs | 465.5 MB/s | 5.58M | — |  |
| `edit_json_cst` | stury | 164.9 µs | 160.2 µs | 166.9 µs | 226.5 MB/s | 5.04M | 1.00× | ok |
| `edit_jsonc_cst` | stury | 125.8 µs | 123.1 µs | 127.4 µs | 298.9 MB/s | 3.91M | 1.00× | ok |
| `edit_yaml_cst` | stury | 329.9 µs | 320.4 µs | 333.3 µs | 148.4 MB/s | 9.24M | 1.00× | ok |
| `edit_toml_cst` | stury | 148.6 µs | 146.0 µs | 149.4 µs | 296.4 MB/s | 4.67M | 1.00× | ok |
| `edit_xml_cst` | stury | 228.4 µs | 226.1 µs | 231.0 µs | 312.0 MB/s | 7.29M | 1.00× | ok |
| `edit_html_500` | stury | 243.9 µs | 240.6 µs | 244.9 µs | 346.8 MB/s | 6.46M | 1.00× | ok |
| `semantic_diff_json_500` | stury | 94.9 µs | 93.5 µs | 95.8 µs | 787.6 MB/s | 2.91M | 1.00× | ok |
| `rfc6902_patch_json_500` | stury | 206.3 µs | 202.7 µs | 211.6 µs | 181.1 MB/s | 6.08M | 1.00× | ok |

---

## Where other tools are faster

Every design makes trade-offs. Here is where peer tools are faster or a better fit:

1. **Heavy multi-table OLAP and out-of-core multi-GB analytics (`duckdb`):** On tracked 500k-row CSV and Parquet CLI queries (`5.64×–7.34×`) and ad-hoc 2M–10M single-join/aggregation benchmarks (`1.56×–5.69×`, including dictionary-encoded and plain string-key Parquet joins), `stury` leads DuckDB with lower peak RSS. For complex multi-way join plans over tens of millions of rows, multi-GB out-of-core analytical pipelines, and rich SQL catalog/extension ecosystems, DuckDB remains purpose-built for that workload.
2. **Lazy `TreeTape` vs eager mutable DOMs (`yyjson`, `simd-json`, `saphyr`, `toml`, `ciborium`, `rmp-serde`):** `stury`'s `TreeTape` stores validated byte spans and decodes floats and escaped strings on demand. That contributes to its edge on `dom_build_*` (1.39×–2.44× vs `yyjson 0.13.0`, 2.08×–4.20× vs `simd-json 0.19`), `validate_*` (1.49×–5.01× vs `yyjson`, 2.28×–8.57× vs `simd-json`), and parse lanes for YAML (`saphyr`, 14.15×), TOML (`toml`, 18.15×), CBOR (`ciborium`, 9.40×), and MessagePack (`rmp-serde`, 7.65×).

   Eager typed decoding benchmarks are apples-to-apples (`#[derive(SturyModel)]` 4.21× vs `serde_yaml_ng`; `#[derive(SturyDecode)]` 1.30× vs `sonic-rs`). Callers that need every float parsed and every string unescaped into a mutable DOM up front (or already own a mutable buffer for `simd-json` in-place parsing) avoid per-access decode work with `yyjson` or `simd-json`.
3. **Generic `serde::Deserialize` (`sonic-rs` vs `stury-serde-bridge`):** `#[derive(SturyDecode)]` beats `sonic-rs` on `typed_decode_logs` (`1.35 ms` vs `1.76 ms`, 1.30× faster). Going through the opt-in generic `serde` bridge (`stury-serde-bridge`, `1.81 ms`), `sonic-rs` (`1.76 ms`) is ~2.8% faster. Prefer `#[derive(SturyDecode)]` for hot Rust struct decoding.
4. **Windows full-schema `parquet_read_50k` (`parquet-rs 60`) and CI log regex (`rg`):**
   - On `windows-2025` CI (`x86_64-v4`), `parquet-rs 60` edges ahead of `stury` on full-schema `parquet_read_50k` (`2.86 ms` vs `2.94 ms`, `0.97×`), while `stury` leads on Linux x86-64 (`1.22×`), Linux ARM64 (`1.47×`), macOS CI (`2.03×`), Apple M5 Max (`2.01×`), and on Windows `container_full_scan_50k` (`stury-parquet` `1.94 ms` vs `parquet-rs 60` `2.26 ms`).
   - On M5 Max (`1.45×`, `4.1 MiB` vs `5.5 MiB` RSS), Linux x86-64 CI (`1.11×`, `7.1 MiB` vs `9.2 MiB` RSS), and Windows CI (`5.04×`), `stury` leads `rg` on `log_5xx_regex_count`. On Linux ARM64 CI (`0.94×`, `2.91 ms` vs `2.74 ms`, lower RSS for `stury`: `6.0 MiB` vs `8.7 MiB`) and virtualized macOS CI (`0.75×`, `8.46 ms` vs `6.33 ms` in a 3-round `--quick` run), `rg` edges ahead; for recursive directory-wide plain-text grep, `rg` is built specifically for that job.
5. **Concurrent multi-writer OLTP (`sqlite`, PostgreSQL):** `.dbsty/` is a single-writer local filestore built for analytics, batch ingest, point lookups (`28.2 µs` vs `113.4 µs`, `4.03×` vs single-tx `sqlite3-wal` on M5 Max), and BM25F search. Applications that need concurrent multi-writer OLTP transactions or networked database features should use SQLite or PostgreSQL.

---

## Cross-platform benchmarks (4 CI platforms)

Measured by [`.github/workflows/bench-peer.yml`](../.github/workflows/bench-peer.yml) across all 4 GitHub Actions runners (`ubuntu-24.04` x86-64 v3 4 vCPU, `ubuntu-24.04-arm` ARM64 NEON 4 vCPU, `macos-15` ARM64 NEON 3 vCPU, `windows-2025` x86-64 v4 4 vCPU) on the **85-case** suite (**62 library + 23 CLI**, `--quick` profile, **100% output parity**; installed CLI peers vary by OS runner):

- **Library (36 peer-compared + 26 stury-only cases × 4 platforms = 144 peer comparisons):** **143/144 wins** — **0 external peer losses** on Linux x86-64, Linux ARM64, and macOS ARM64; on Windows x86-64, `stury` wins 35/36 with `parquet_read_50k` in a `0.97×` near-tie vs `parquet-rs 60` (`80 µs` gap).
- **CLI (72 peer-compared rows across the 4 runners: 22 on macOS, 20 on each Linux runner, 10 on Windows):** **70/72 wins** — **0 external peer losses** on Linux x86-64 (20/20) and Windows x86-64 (10/10); `log_5xx_regex_count` vs `rg` is `0.94×` on Linux ARM64 (19/20, lower RSS: `6.0 MiB` vs `8.7 MiB`) and `0.75×` on virtualized macOS CI (21/22).

### Cross-platform library scorecard (stury median and speedup vs fastest external peer)

| Case | Linux x86-64 (v3) | Linux ARM64 (NEON) | macOS ARM64 (CI) | Windows x86-64 (v4) |
| --- | --- | --- | --- | --- |
| `validate_logs` | **643.5 µs** (1.71× `yyjson`) | **597.8 µs** (1.75× `yyjson`) | **1.10 ms** (2.37× `yyjson`) | **459.5 µs** (2.19× `sonic-rs`) |
| `dom_build_logs` | **824.5 µs** (1.42× `yyjson`) | **779.8 µs** (1.34× `yyjson`) | **2.53 ms** (1.35× `yyjson`) | **1.19 ms** (1.39× `yyjson`) |
| `validate_twitter` | **160.2 µs** (1.94× `yyjson`) | **176.9 µs** (1.41× `yyjson`) | **289.4 µs** (2.02× `yyjson`) | **102.8 µs** (1.35× `yyjson`) |
| `dom_build_twitter` | **200.3 µs** (1.54× `yyjson`) | **208.6 µs** (1.17× `yyjson`) | **161.4 µs** (3.52× `yyjson`) | **154.1 µs** (1.16× `yyjson`) |
| `validate_citm_catalog` | **339.2 µs** (2.06× `yyjson`) | **364.4 µs** (1.72× `yyjson`) | **616.2 µs** (1.42× `sonic-rs`) | **231.7 µs** (3.36× `serde_json`) |
| `dom_build_citm_catalog` | **474.1 µs** (1.48× `yyjson`) | **455.4 µs** (1.37× `yyjson`) | **758.6 µs** (2.58× `simd-json`) | **478.3 µs** (1.79× `yyjson`) |
| `validate_canada` | **597.6 µs** (2.61× `sonic-rs`) | **571.6 µs** (2.98× `serde_json`) | **397.0 µs** (6.52× `sonic-rs`) | **284.5 µs** (3.21× `serde_json`) |
| `dom_build_canada` | **1.10 ms** (2.39× `yyjson`) | **1.14 ms** (1.64× `yyjson`) | **1.43 ms** (1.65× `yyjson`) | **1.51 ms** (1.59× `yyjson`) |
| `typed_decode_logs` | **3.15 ms** (1.39× `sonic-rs`) | **2.89 ms** (1.35× `sonic-rs`) | **2.72 ms** (1.60× `serde_json`) | **3.84 ms** (1.17× `sonic-rs`) |
| `ndjson_validate_20k` | **420.4 µs** (9.44× `serde_json`) | **252.5 µs** (16.63× `serde_json`) | **592.0 µs** (8.48× `serde_json`) | **272.6 µs** (11.08× `serde_json`) |
| `ndjson_columnar_sum` | **4.23 ms** (1.27× `sonic-rs`) | **3.96 ms** (1.29× `sonic-rs`) | **3.48 ms** (1.53× `sonic-rs`) | **2.24 ms** (1.57× `sonic-rs`) |
| `csv_scan_50k` | **1.23 ms** (5.18× `csv`) | **1.27 ms** (3.93× `csv`) | **1.36 ms** (3.71× `csv`) | **803.5 µs** (6.39× `csv`) |
| `tsv_scan_50k` | **1.21 ms** (5.28× `csv`) | **1.23 ms** (4.01× `csv`) | **1.13 ms** (4.31× `csv`) | **1.06 ms** (4.37× `csv`) |
| `parquet_read_50k` | **2.82 ms** (1.22× `parquet-rs`) | **1.85 ms** (1.47× `parquet-rs`) | **2.04 ms** (2.03× `parquet-rs`) | **2.94 ms** (0.97× `parquet-rs`) |
| `arrow_ipc_read_50k` | **472.3 µs** (1.36× `arrow-ipc`) | **483.2 µs** (1.50× `arrow-ipc`) | **426.2 µs** (1.38× `arrow-ipc`) | **346.9 µs** (1.15× `arrow-ipc`) |
| `parquet_nested_read_10k` | **689.0 µs** (1.45× `parquet-rs`) | **520.4 µs** (1.63× `parquet-rs`) | **424.2 µs** (2.25× `parquet-rs`) | **487.2 µs** (1.43× `parquet-rs`) |
| `parquet_nested_write_10k` | **800.7 µs** (3.25× `parquet-rs`) | **892.7 µs** (2.32× `parquet-rs`) | **877.6 µs** (2.93× `parquet-rs`) | **471.8 µs** (3.89× `parquet-rs`) |
| `yaml_parse_1500` | **476.1 µs** (13.83× `saphyr`) | **387.8 µs** (17.59× `saphyr`) | **353.7 µs** (13.94× `saphyr`) | **226.2 µs** (18.98× `saphyr`) |
| `toml_parse_1500` | **386.4 µs** (16.97× `toml`) | **312.3 µs** (19.76× `toml`) | **333.4 µs** (14.82× `toml`) | **202.0 µs** (27.84× `toml`) |
| `xml_parse_6000` | **1.21 ms** (1.95× `quick-xml`) | **1.07 ms** (1.87× `quick-xml`) | **978.6 µs** (1.94× `quick-xml`) | **1.06 ms** (1.15× `quick-xml`) |
| `html_rewrite_stream_500` | **766.9 µs** (1.31× `lol_html`) | **606.4 µs** (1.53× `lol_html`) | **574.4 µs** (1.45× `lol_html`) | **437.4 µs** (1.84× `lol_html`) |
| `typed_model_yaml_1500` | **1.44 ms** (4.57× `serde_yaml_ng`) | **1.24 ms** (4.98× `serde_yaml_ng`) | **1.25 ms** (4.27× `serde_yaml_ng`) | **1.14 ms** (5.31× `serde_yaml_ng`) |
| `cbor_decode_4000` | **783.6 µs** (11.97× `ciborium`) | **632.0 µs** (15.46× `ciborium`) | **698.2 µs** (6.97× `ciborium`) | **751.4 µs** (21.22× `ciborium`) |
| `msgpack_decode_4000` | **642.8 µs** (7.68× `rmp-serde`) | **538.4 µs** (9.45× `rmp-serde`) | **514.1 µs** (7.02× `rmp-serde`) | **826.1 µs** (4.19× `rmp-serde`) |
| `xlsx_read_4000` | **3.74 ms** (3.88× `calamine`) | **3.09 ms** (4.19× `calamine`) | **3.47 ms** (2.94× `calamine`) | **2.24 ms** (4.15× `calamine`) |
| `ods_read_4000` | **7.70 ms** (2.07× `calamine`) | **7.08 ms** (1.97× `calamine`) | **6.74 ms** (1.81× `calamine`) | **5.63 ms** (1.72× `calamine`) |
| `log_extract_35k` | **6.17 ms** (2.14× `regex`) | **4.96 ms** (2.52× `regex`) | **5.35 ms** (2.25× `regex`) | **5.62 ms** (1.79× `regex`) |
| `schema_tier1_4000` | **2.35 ms** (1.55× `jsonschema`) | **2.03 ms** (1.66× `jsonschema`) | **1.52 ms** (2.04× `jsonschema`) | **1.38 ms** (2.25× `jsonschema`) |
| `schema_tier2_4000` | **3.29 ms** (1.25× `jsonschema`) | **2.72 ms** (1.41× `jsonschema`) | **2.09 ms** (1.61× `jsonschema`) | **1.92 ms** (1.80× `jsonschema`) |
| `schema_validate_draft06` | **2.45 ms** (1.87× `jsonschema`) | **2.06 ms** (1.90× `jsonschema`) | **1.49 ms** (2.53× `jsonschema`) | **1.41 ms** (2.76× `jsonschema`) |
| `container_full_scan_50k` | **1.71 ms** (2.01× `parquet-rs`) | **1.46 ms** (1.86× `parquet-rs`) | **2.44 ms** (1.76× `parquet-rs`) | **2.16 ms** (1.05× `parquet-rs`) |
| `container_selective_prune` | **66.7 µs** (12.40× `parquet-rs`) | **53.1 µs** (12.95× `parquet-rs`) | **63.9 µs** (12.12× `parquet-rs`) | **40.1 µs** (14.77× `parquet-rs`) |
| `db_batch_insert_5k` | **4.68 ms** (1.73× `sqlite3-wal`) | **4.69 ms** (3.77× `sqlite3-wal`) | **5.84 ms** (1.16× `sqlite3-wal`) | **8.19 ms** (8.76× `sqlite3-wal`) |
| `db_point_lookup_1000` | **78.9 µs** (3.26× `sqlite3-wal`) | **61.8 µs** (3.70× `sqlite3-wal`) | **56.5 µs** (3.85× `sqlite3-wal`) | **84.6 µs** (1.81× `sqlite3-wal`) |
| `db_sql_scan_sum_5k` | **113.9 µs** (1.84× `sqlite3-wal`) | **125.0 µs** (1.58× `sqlite3-wal`) | **90.6 µs** (1.96× `sqlite3-wal`) | **75.8 µs** (1.66× `sqlite3-wal`) |
| `db_fts_search_5k` | **93.0 µs** (2.10× `sqlite3-fts5`) | **92.5 µs** (1.89× `sqlite3-fts5`) | **61.2 µs** (2.23× `sqlite3-fts5`) | **54.9 µs** (2.29× `sqlite3-fts5`) |

### Cross-platform CLI scorecard (22 peer-compared cases: stury median and speedup vs fastest installed peer)

*(Excludes the stury-only `log_peg_extract_35k` baseline, which has no external CLI peer; see the M5 Max CLI table above for its timing.)*

| Case | Linux x86-64 | Linux ARM64 | macOS ARM64 (CI) | Windows x86-64 |
| --- | --- | --- | --- | --- |
| `json_filter_count` | **6.39 ms** (6.55× `jq`) | **6.08 ms** (6.61× `jq`) | **8.23 ms** (4.89× `jaq`) | **8.80 ms** (10.50× `jq`) |
| `json_extract_field` | **5.53 ms** (6.87× `jq`) | **4.80 ms** (7.53× `jq`) | **12.23 ms** (4.15× `jaq`) | **7.94 ms** (10.21× `jq`) |
| `ndjson_filter_sum` | **4.72 ms** (11.28× `jq`) | **4.00 ms** (12.82× `jq`) | **9.71 ms** (5.62× `jaq`) | **8.47 ms** (13.78× `jq`) |
| `csv_count_50k` | **5.44 ms** (14.64× `mlr`) | **5.33 ms** (11.54× `mlr`) | **8.20 ms** (4.92× `qsv`) | **8.22 ms** |
| `csv_groupby_sum_50k` | **6.28 ms** (13.46× `duckdb`) | **6.19 ms** (11.41× `mlr`) | **17.20 ms** (6.20× `mlr`) | **9.54 ms** |
| `csv_groupby_sum_500k` | **19.63 ms** (7.39× `duckdb`) | **12.39 ms** (9.83× `duckdb`) | **39.86 ms** (4.47× `duckdb`) | **23.98 ms** |
| `tsv_filter_count_50k` | **5.73 ms** (13.35× `duckdb`) | **5.77 ms** (13.03× `duckdb`) | **10.19 ms** (8.95× `duckdb`) | **9.26 ms** |
| `parquet_groupby_sum_50k` | **3.16 ms** (13.50× `duckdb`) | **3.15 ms** (13.31× `duckdb`) | **8.01 ms** (6.39× `duckdb`) | **5.76 ms** |
| `parquet_groupby_sum_500k` | **6.41 ms** (7.18× `duckdb`) | **5.37 ms** (8.35× `duckdb`) | **13.66 ms** (4.23× `duckdb`) | **8.55 ms** |
| `parquet_join_dim` | **3.87 ms** (12.72× `duckdb`) | **3.90 ms** (12.78× `duckdb`) | **7.00 ms** (8.83× `duckdb`) | **6.66 ms** |
| `parquet_join_500k` | **8.58 ms** (5.94× `duckdb`) | **6.40 ms** (7.63× `duckdb`) | **10.65 ms** (5.96× `duckdb`) | **10.32 ms** |
| `parquet_window_top10` | **10.02 ms** (4.45× `duckdb`) | **8.42 ms** (5.41× `duckdb`) | **25.28 ms** (2.70× `duckdb`) | **10.76 ms** |
| `parquet_nested_query` | **3.10 ms** (13.10× `duckdb`) | **3.27 ms** (12.49× `duckdb`) | **4.78 ms** (10.56× `duckdb`) | **6.06 ms** |
| `yaml_query_count` | **2.89 ms** (12.54× `yq`) | **3.08 ms** (10.45× `yq`) | **5.87 ms** (6.13× `yq`) | **6.81 ms** (9.60× `yq`) |
| `toml_validate_1500` | **1.89 ms** | **2.01 ms** | **7.47 ms** (5.83× `taplo`) | **4.84 ms** |
| `toml_extract_scalar` | **2.77 ms** (2,888× `yq`) | **2.78 ms** (4,110× `yq`) | **7.56 ms** (3.28× `dasel`) | **7.08 ms** (1,018× `yq`) |
| `xml_xpath_count_6000` | **4.50 ms** (3.03× `xmllint`) | **4.34 ms** (2.98× `xmllint`) | **8.97 ms** (2.17× `xmllint`) | **6.64 ms** (2.63× `xmllint`) |
| `html_css_titles_3000` | **6.94 ms** | **6.48 ms** | **10.82 ms** (4.07× `htmlq`) | **8.12 ms** |
| `log_5xx_regex_count` | **2.32 ms** (1.11× `rg`) | **2.91 ms** (0.94× `rg`) | **8.46 ms** (0.75× `rg`) | **6.58 ms** (5.04× `rg`) |
| `edit_yaml_scalar` | **2.91 ms** (7.06× `yq`) | **2.98 ms** (5.62× `yq`) | **6.80 ms** (5.66× `yq`) | **6.23 ms** (7.54× `yq`) |
| `edit_json_scalar` | **1.35 ms** (2.73× `jq`) | **1.70 ms** (2.03× `jq`) | **5.71 ms** (2.02× `jq`) | **5.07 ms** (14.34× `jq`) |
| `db_cli_sql_sum_5k` | **1.82 ms** (1.32× `sqlite3`) | **2.27 ms** (1.13× `sqlite3`) | **7.09 ms** (3.23× `sqlite3`) | **5.36 ms** (5.52× `sqlite3`) |

---

## New format families (Logfmt/CLF, SQLite, Markdown, Protobuf/Textproto, Avro, ORC)

Measured on Apple M5 Max (`--profile release-cli`, 5 interleaved rounds, exact per-child peak RSS via `wait4`, output parity verified on warmup).

| Workload | Input | Before | After | Throughput / RSS | vs Peer | Parity |
| --- | ---: | ---: | ---: | ---: | --- | --- |
| `clf_groupby_100k` | 17.35 MiB | 82.69 ms | **18.36 ms** | 944.9 MiB/s · 6.2 MiB | **4.50× faster** than baseline | ok |
| `logfmt_groupby_100k` | 16.71 MiB | 103.26 ms | **30.75 ms** | 543.6 MiB/s · 6.4 MiB | **3.36× faster** than baseline | ok |
| `clf_validate_100k` | 17.35 MiB | 30.03 ms | **13.56 ms** | 1,280.0 MiB/s · 20.4 MiB | **2.21× faster** than baseline | ok |
| `logfmt_validate_100k` | 16.71 MiB | 49.03 ms | **26.39 ms** | 633.2 MiB/s · 19.8 MiB | **1.86× faster** than baseline | ok |
| `sqlite_kv_without_rowid_200k` | 21.16 MiB | 31.95 ms | **21.19 ms** | 998.6 MiB/s · 6.0 MiB | **1.74× faster** than `sqlite3` (3.2× less RSS) | ok |
| `sqlite_events_groupby_200k` | 21.16 MiB | 36.50 ms | **23.70 ms** | 892.9 MiB/s · 6.1 MiB | **1.52× faster** than `sqlite3` (3.2× less RSS) | ok |
| `sqlite_validate` | 21.16 MiB | 25.14 ms | **24.03 ms** | 880.9 MiB/s · 24.4 MiB | **1.46× faster** than `sqlite3 integrity_check` | ok |
| `markdown_to_html_6mb` *(`--max-nodes 5M`)* | 5.72 MiB | 86.20 ms | **52.86 ms** | 108.3 MiB/s · 39.1 MiB | **148.01× faster** than `pandoc` (32.7× less RSS) | ok (`<h2>`) |
| `markdown_validate_6mb` *(`--max-nodes 5M`)* | 5.72 MiB | 63.64 ms | **35.67 ms** | 160.4 MiB/s · 33.1 MiB | **1.78× faster** than baseline | ok |
| `markdown_xpath_h2_6mb` *(`--max-nodes 5M`)* | 5.72 MiB | 67.30 ms | **37.60 ms** | 152.2 MiB/s · 33.7 MiB | **1.79× faster** than baseline | ok |
| `markdown_css_h2_6mb` *(`--max-nodes 5M`)* | 5.72 MiB | 70.12 ms | **39.55 ms** | 144.7 MiB/s · 33.9 MiB | **1.77× faster** than baseline | ok |
| `textproto_validate_5mb` | 5.65 MiB | 38.29 ms | **19.88 ms** | 284.3 MiB/s · 41.9 MiB | **1.93× faster** than baseline | ok |
| `textproto_to_json_5mb` | 5.65 MiB | 48.56 ms | **30.70 ms** | 184.1 MiB/s · 49.1 MiB | **1.58× faster** than baseline | ok |
| `protobuf_typed_encode_40k` | 5.65 MiB | 68.42 ms | **54.15 ms** | 104.4 MiB/s · 69.1 MiB | **2.37× faster** than `protoc` (byte-identical) | ok (2,749,486 B) |
| `protobuf_typed_decode_40k` | 2.62 MiB | 43.66 ms | **36.71 ms** | 71.4 MiB/s · 72.4 MiB | **1.88× faster** than `protoc` | ok |
| `orc_where_id500_200k` *(none)* | 3.98 MiB | 4.61 ms *(unfiltered)* | **4.37 ms** | 910.5 MiB/s · 7.7 MiB | **5.52× faster** than `duckdb` Parquet | ok (`1,8500`) |
| `orc_groupby_200k` *(none / zstd / zlib)* | 3.98 MiB | 4.87 / 8.38 / 9.46 ms | **5.24 / 7.50 / 9.56 ms** | 759 / 530 / 416 MiB/s | **4.92× faster** than `duckdb` Parquet (none) | ok |
| `orc_1col_sum_200k` *(none / zstd)* | 3.98 MiB | 4.57 / 6.93 ms | **4.81 / 7.18 ms** | 827 / 554 MiB/s | **5.11× faster** than `duckdb` Parquet (none) | ok |
| `avro_groupby_200k` *(none / zstd / deflate)* | 3.98 MiB | 15.42 / 21.79 / 25.29 ms | **15.00 / 22.79 / 25.66 ms** | 265 / 175 / 155 MiB/s | **1.72× faster** than `duckdb` Parquet (none) | ok |
| `write_200k_from_parquet` *(ORC / Avro)* | 3.98 MiB | 70.01 / 39.43 ms | **24.51 / 18.01 ms** | 162 / 221 MiB/s | **2.86× / 2.19× faster** than baseline | ok |

*(The synthetic 5.72 MiB GFM fixture contains ~1.17M `MARKUP_TREE` nodes, exceeding `DEFAULT_MARKDOWN_MAX_NODES = 1_000_000`; pass `--max-nodes` for multi-megabyte documents. New deterministic fixtures are also wired into `bench/` (`stury-bench`) for cross-platform `Peer Benchmarks` runs.)*
