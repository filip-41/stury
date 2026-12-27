# Benchmarks

All M5 Max measurements below were produced directly by the tracked [`bench/`](../bench/README.md) harness (`stury-bench`) on `0.6.0` (**85 total cases: 62 library [36 with external peers + 26 stury-only baselines] and 23 CLI [22 with external peers + 1 stury-only baseline]**), with output parity verified across every multi-tool case (on warmup for CLI cases).

- **Platform:** Apple M5 Max (`macos` / `aarch64` / `arm64-neon`), 18 logical CPUs
- **Build:** `cargo build --profile release-cli --bin stury` (non-PGO; release binaries add PGO) and `cargo build --release --manifest-path bench/Cargo.toml` (`lto = "fat"`, `codegen-units = 1`)
- **Methodology:**
  - CLI runs spawn fresh processes in interleaved rounds (parity verified on warmup, timed with `Stdio::null()`), measuring per-child `Peak RSS` via `wait4`. Note that most CLI inputs outside the 500k tabular fixtures are small (< 1 MB), so CLI startup latency (~1.5–2 ms for `stury` vs ~14–40 ms for heavier peers) contributes significantly on small files; see the steady-state `50k -> 500k` delta table below.
  - Library runs measure in-process wall time plus retired instructions (`Insns/iter`) via macOS `proc_pid_rusage(..., RUSAGE_INFO_V4)` (or Linux `perf_event_open` where permitted). For default 5-round CLI and 7-round library runs (`n < 20`), the empirical 95th-percentile index equals the sample maximum (`Max`).
  - Library JSON peers receive an immutable `&[u8]`: `sonic_rs::from_slice::<serde::de::IgnoredAny>` for validation, `yyjson 0.13.0` (`yyjson_read(..., 0) + yyjson_doc_free`), and `simd-json 0.19` copying into a pre-allocated reusable buffer for in-place `simd_json::to_tape`.
  - Tabular and streaming peers use matching configurations: `ProjectionMask` + row-group stats for `parquet-rs`, equal Snappy compression for `.sty` vs Parquet writes, equal 1-column projection for CSV/TSV, and streaming `-n 'reduce inputs ...'` for `jq`/`jaq` NDJSON.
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

| Case | Tool | Median | Min | P95 | Throughput | Peak RSS | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `json_filter_count` | stury | 3.04 ms | 2.85 ms | 3.29 ms | 484.0 MB/s | 9.9 MiB | 1.00× | ok |
| | stury-sq | 3.14 ms | 3.06 ms | 3.40 ms | 469.2 MB/s | 10.3 MiB | — | |
| | jaq 3.0.0 | 13.14 ms | 13.02 ms | 13.48 ms | 112.1 MB/s | 20.8 MiB | **4.32× faster** | |
| | jq 1.8.2 | 18.04 ms | 17.71 ms | 18.61 ms | 81.7 MB/s | 18.6 MiB | **5.93× faster** | |
| | yq 4.53.2 | 47.39 ms | 46.53 ms | 49.14 ms | 31.1 MB/s | 108.9 MiB | **15.57× faster** | |
| `json_extract_field` | stury | 2.81 ms | 2.56 ms | 3.02 ms | 523.3 MB/s | 9.8 MiB | 1.00× | ok |
| | stury-sq | 2.35 ms | 2.26 ms | 2.39 ms | 625.9 MB/s | 9.8 MiB | — | |
| | jaq 3.0.0 | 9.42 ms | 9.32 ms | 9.76 ms | 156.3 MB/s | 20.5 MiB | **3.35× faster** | |
| | jq 1.8.2 | 16.02 ms | 15.75 ms | 16.41 ms | 92.0 MB/s | 18.4 MiB | **5.69× faster** | |
| | dasel | 35.26 ms | 34.97 ms | 36.57 ms | 41.8 MB/s | 40.3 MiB | **12.53× faster** | |
| `ndjson_filter_sum` | stury | 2.92 ms | 2.85 ms | 2.99 ms | 930.0 MB/s | 9.5 MiB | 1.00× | ok |
| | stury-jq | 16.79 ms | 16.37 ms | 17.16 ms | 162.0 MB/s | 5.6 MiB | — | |
| | jaq 3.0.0 (`-n` stream) | 20.45 ms | 20.13 ms | 20.50 ms | 133.0 MB/s | 6.8 MiB | **6.99× faster** | |
| | jq 1.8.2 (`-n` stream) | 29.11 ms | 28.77 ms | 29.37 ms | 93.4 MB/s | 3.0 MiB | **9.95× faster** | |
| | duckdb 2.0.1 | 37.81 ms | 37.72 ms | 38.26 ms | 71.9 MB/s | 40.6 MiB | **12.93× faster** | |
| | mlr 6.18.1 | 78.75 ms | 77.67 ms | 79.13 ms | 34.5 MB/s | 94.6 MiB | **26.93× faster** | |

### Tabular and analytical (`cli_tabular`: 50k, 500k, and nested Parquet)

| Case | Tool | Median | Min | P95 | Throughput | Peak RSS | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `csv_count_50k` | stury | 3.45 ms | 3.23 ms | 3.78 ms | 1.06 GB/s | 13.2 MiB | 1.00× | ok |
| | stury-1t | 2.99 ms | 2.84 ms | 3.18 ms | 1.22 GB/s | 9.2 MiB | — | |
| | qsv 20.1.0 | 12.92 ms | 12.92 ms | 13.33 ms | 282.7 MB/s | 17.7 MiB | **3.75× faster** | |
| | mlr 6.18.1 | 31.25 ms | 31.18 ms | 31.52 ms | 116.9 MB/s | 84.2 MiB | **9.06× faster** | |
| | duckdb 2.0.1 | 41.09 ms | 40.97 ms | 42.03 ms | 88.9 MB/s | 38.5 MiB | **11.92× faster** | |
| `csv_groupby_sum_50k` | stury | 3.85 ms | 3.77 ms | 3.94 ms | 949.5 MB/s | 12.0 MiB | 1.00× | ok |
| | stury-1t | 3.69 ms | 3.61 ms | 3.79 ms | 989.2 MB/s | 9.8 MiB | — | |
| | mlr 6.18.1 | 32.68 ms | 32.18 ms | 32.96 ms | 111.8 MB/s | 89.7 MiB | **8.49× faster** | |
| | duckdb 2.0.1 | 41.49 ms | 41.23 ms | 47.89 ms | 88.1 MB/s | 41.3 MiB | **10.78× faster** | |
| `parquet_groupby_sum_50k` | stury | 2.37 ms | 2.18 ms | 2.50 ms | 759.4 MB/s | 6.0 MiB | 1.00× | ok |
| | stury-1t | 2.13 ms | 1.95 ms | 2.22 ms | 845.2 MB/s | 6.0 MiB | — | |
| | duckdb 2.0.1 | 19.90 ms | 19.45 ms | 20.54 ms | 90.4 MB/s | 33.1 MiB | **8.40× faster** | |
| `parquet_join_dim` | stury | 4.69 ms | 4.62 ms | 4.84 ms | 383.8 MB/s | 7.3 MiB | 1.00× | ok |
| | duckdb 2.0.1 | 21.83 ms | 21.74 ms | 22.04 ms | 82.4 MB/s | 39.9 MiB | **4.65× faster** | |
| `parquet_window_top10` | stury | 4.54 ms | 4.38 ms | 4.57 ms | 396.1 MB/s | 14.3 MiB | 1.00× | ok |
| | duckdb 2.0.1 | 20.66 ms | 20.48 ms | 20.79 ms | 87.1 MB/s | 35.7 MiB | **4.55× faster** | |
| `tsv_filter_count_50k` | stury | 3.51 ms | 3.39 ms | 3.58 ms | 1.04 GB/s | 13.5 MiB | 1.00× | ok |
| | duckdb 2.0.1 | 37.67 ms | 36.92 ms | 38.21 ms | 97.0 MB/s | 36.1 MiB | **10.73× faster** | |
| | mlr 6.18.1 | 49.28 ms | 48.86 ms | 49.75 ms | 74.1 MB/s | 119.9 MiB | **14.04× faster** | |
| `csv_groupby_sum_500k` | stury | 7.29 ms | 6.21 ms | 7.90 ms | 5.15 GB/s | 99.8 MiB | 1.00× | ok |
| | stury-1t | 19.30 ms | 19.06 ms | 19.42 ms | 1.95 GB/s | 9.8 MiB | **2.65× faster** | |
| | duckdb 2.0.1 | 50.68 ms | 49.76 ms | 51.80 ms | 740.6 MB/s | 77.9 MiB | **6.96× faster** | |
| | mlr 6.18.1 | 222.65 ms | 220.70 ms | 225.09 ms | 168.6 MB/s | 455.6 MiB | **30.56× faster** | |
| `parquet_groupby_sum_500k` | stury | 3.06 ms | 3.02 ms | 3.28 ms | 6.00 GB/s | 11.4 MiB | 1.00× | ok |
| | stury-1t | 4.35 ms | 4.19 ms | 4.46 ms | 4.22 GB/s | 6.4 MiB | **1.42× faster** | |
| | duckdb 2.0.1 | 20.82 ms | 20.70 ms | 22.31 ms | 882.5 MB/s | 45.4 MiB | **6.80× faster** | |
| `parquet_join_500k` | stury | 6.97 ms | 6.84 ms | 7.10 ms | 2.64 GB/s | 13.2 MiB | 1.00× | ok |
| | duckdb 2.0.1 | 22.67 ms | 22.32 ms | 22.99 ms | 810.4 MB/s | 49.3 MiB | **3.25× faster** | |
| `parquet_nested_query` | stury | 2.31 ms | 2.28 ms | 2.40 ms | 55.8 MB/s | 6.1 MiB | 1.00× | ok |
| | duckdb 2.0.1 | 19.01 ms | 18.88 ms | 19.21 ms | 6.8 MB/s | 29.0 MiB | **8.23× faster** | |

#### Steady-state scaling delta (`50k -> 500k` rows, `+450k` incremental)

Comparing 50k and 500k medians isolates steady-state per-row execution cost from CLI startup overhead (`Δt = t_500k - t_50k`):

| Workload | Tool | 50k Median | 500k Median | Incremental `Δt` (+450k rows) | Incremental Throughput |
| --- | --- | ---: | ---: | ---: | ---: |
| `csv_groupby_sum` (~3.6 → 36 MiB) | stury | 3.85 ms | 7.29 ms | **+3.44 ms** | **130.8M rows/s** |
| | stury-1t | 3.69 ms | 19.30 ms | +15.61 ms | 28.8M rows/s |
| | duckdb 2.0.1 | 41.49 ms | 50.68 ms | +9.19 ms | 49.0M rows/s |
| | mlr 6.18.1 | 32.68 ms | 222.65 ms | +189.97 ms | 2.4M rows/s |
| `parquet_groupby_sum` (~1.8 → 17.5 MiB) | stury | 2.37 ms | 3.06 ms | **+0.69 ms** | **652.2M rows/s** |
| | stury-1t | 2.13 ms | 4.35 ms | +2.22 ms | 202.7M rows/s |
| | duckdb 2.0.1 | 19.90 ms | 20.82 ms | +0.92 ms | 489.1M rows/s |
| `parquet_join` (`50k` / `500k × 8`) | stury | 4.69 ms | 6.97 ms | +2.28 ms | 197.4M rows/s |
| | duckdb 2.0.1 | 21.83 ms | 22.67 ms | **+0.84 ms** | **535.7M rows/s** |

On CSV and Parquet `GROUP BY` aggregations, `stury` leads both end-to-end (6.80×–6.96×) and in steady-state incremental throughput (1.33×–2.67×).

#### Ad-hoc large-scale analytical scaling (`2M–10M` rows, Apple M5 Max)

To test where DuckDB's steady-state throughput overtakes `stury` beyond the tracked `stury-bench` 500k fixtures, we ran a separate ad-hoc comparison on generated `2M`-row CSV (`34.0 MiB`) and `10M`-row Parquet (`136.6 MiB`) files with verified exact output parity (not part of the tracked 85-case `stury-bench` suite; ratios vary with file layout and compression):

| Workload | `stury` | `duckdb 2.0.1` | Peak RSS (`stury` / `duckdb`) | Result |
| --- | ---: | ---: | ---: | --- |
| `pq_groupby_10m` (10M Parquet rows) | **8.8 ms** | 31.0 ms | 24.2 / 93.4 MiB | **3.51× faster** (`stury`) |
| `csv_groupby_2m` (2M CSV rows) | **11.1 ms** | 59.2 ms | — | **5.35× faster** (`stury`) |
| `pq_join_500k_x_10m` (500k × 10M, integer key) | **30.0 ms** | 47.4 ms | 92.1 / 232.8 MiB | **1.58× faster** (`stury`; 5M→10M slope `+5.7 ms` vs `+5.5 ms`) |
| `pq_join_dim6_10m` (6-row dim × 10M, string key) | 44.6 ms | **34.8 ms** | 32.3 / 104.9 MiB | **1.28× faster (`duckdb`)** — crossover ~6M rows |

On 10M-row aggregations and 500k×10M integer-key hash joins, `stury` remains 1.58×–3.51× faster while using 2.5×–3.9× less RSS. On multi-million-row **string-key** hash joins, DuckDB probes Parquet dictionary codes directly whereas `stury` hashes string values per probe row, so DuckDB pulls ahead around ~6M rows (`34.8 ms` vs `44.6 ms` at 10M).

### Markup, config, logs, edit, and storage (`cli_markup_config`, `cli_regex_log`, `cli_edit_diff`, `cli_db`)

| Case | Tool | Median | Min | P95 | Throughput | Peak RSS | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `yaml_query_count` | stury | 2.22 ms | 2.16 ms | 2.37 ms | 83.6 MB/s | 5.0 MiB | 1.00× | ok |
| | yq 4.53.2 | 13.97 ms | 13.73 ms | 14.27 ms | 13.3 MB/s | 30.7 MiB | **6.29× faster** | |
| `toml_validate_1500` | stury | 2.01 ms | 1.82 ms | 2.10 ms | 83.5 MB/s | 3.6 MiB | 1.00× | ok |
| | taplo 0.10.0 | 19.04 ms | 18.44 ms | 19.59 ms | 8.8 MB/s | 20.2 MiB | **9.48× faster** | |
| `toml_extract_scalar` | stury | 2.25 ms | 2.02 ms | 2.26 ms | 74.7 MB/s | 5.0 MiB | 1.00× | ok |
| | dasel | 8.75 ms | 8.65 ms | 9.21 ms | 19.2 MB/s | 16.3 MiB | **3.89× faster** | |
| | yq 4.53.2† | 3.078 s | 3.040 s | 3.111 s | 0.1 MB/s | 46.8 MiB | **1,370.34× faster**† | |
| `xml_xpath_count_6000` | stury | 2.40 ms | 2.31 ms | 2.46 ms | 298.8 MB/s | 5.8 MiB | 1.00× | ok |
| | xmllint | 5.14 ms | 5.03 ms | 5.31 ms | 139.7 MB/s | 9.9 MiB | **2.14× faster** | |
| | xmlstarlet 1.7.0 | 6.01 ms | 5.89 ms | 6.08 ms | 119.5 MB/s | 11.2 MiB | **2.50× faster** | |
| `html_css_titles_3000` | stury | 3.39 ms | 3.25 ms | 3.53 ms | 171.4 MB/s | 8.1 MiB | 1.00× | ok |
| | htmlq 0.4.0 | 13.84 ms | 13.63 ms | 14.10 ms | 42.0 MB/s | 17.0 MiB | **4.08× faster** | |
| `log_5xx_regex_count` | stury | 2.18 ms | 2.08 ms | 2.30 ms | 1.52 GB/s | 4.1 MiB | 1.00× | ok |
| | rg 15.2.0 | 3.23 ms | 3.06 ms | 3.44 ms | 1.03 GB/s | 5.5 MiB | **1.48× faster** | |
| `log_peg_extract_35k` | stury | 3.77 ms | 3.65 ms | 3.83 ms | 880.0 MB/s | 11.1 MiB | 1.00× | ok |
| `edit_yaml_scalar` | stury | 2.08 ms | 2.05 ms | 2.19 ms | 23.6 MB/s | 4.5 MiB | 1.00× | ok |
| | yq 4.53.2 | 10.79 ms | 10.44 ms | 13.06 ms | 4.5 MB/s | 25.8 MiB | **5.19× faster** | |
| `edit_json_scalar` | stury | 1.57 ms | 1.51 ms | 1.70 ms | 23.8 MB/s | 3.4 MiB | 1.00× | ok |
| | jq 1.8.2 | 3.55 ms | 3.47 ms | 3.62 ms | 10.5 MB/s | 3.4 MiB | **2.27× faster** | |
| `db_cli_sql_sum_5k` | stury | 1.90 ms | 1.77 ms | 2.20 ms | 479.9 MB/s | 5.8 MiB | 1.00× | ok |
| | sqlite3 3.54.0 | 3.49 ms | 3.15 ms | 3.58 ms | 261.1 MB/s | 3.5 MiB | **1.84× faster** | |

*†Note on `toml_extract_scalar`: `yq 4.53.2 -p toml` legitimately takes ~3.1–3.5 s on the 164 KB `config.toml` fixture due to yq's TOML parser implementation; `dasel` (8.75 ms, 3.89×) is the faster external peer in that row.*

---

## Library scorecard (62 cases, 20 external Rust/C peer crates and libraries)

**0 external peer losses across all 62 library cases** (internal sibling comparisons noted inline).

### JSON and NDJSON (`json`: including `yyjson 0.13.0`, `simd-json 0.19`, JCS, and partial streaming)

> **Methodology note:** Every tool receives an immutable `&[u8]` JSON buffer and validates strict UTF-8 and RFC 8259 syntax (verified on negative test vectors). `yyjson 0.13.0` (C, MIT, compiled with `-O3` via `cc`) has no DOM-less validator, so both `validate_*` and `dom_build_*` execute `yyjson_read(..., 0)` + `yyjson_doc_free`. `simd-json 0.19` parses in place on a mutable slice, so each timed iteration copies `&[u8]` into a pre-allocated reusable buffer before `simd_json::to_tape`. `stury`'s `TreeTape` stores validated byte spans and decodes numbers and string escapes lazily on access, whereas `yyjson` and `simd-json` eagerly parse floats and unescape strings during DOM/tape construction.

| Case | Tool | Median | Min | P95 | Throughput | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `validate_logs` | stury | 357.0 µs | 354.0 µs | 365.0 µs | 4.13 GB/s | 8.81M | 1.00× | ok |
| | yyjson 0.13.0 | 664.2 µs | 659.1 µs | 677.6 µs | 2.22 GB/s | 15.97M | **1.86× faster** | |
| | simd-json 0.19 | 849.9 µs | 839.4 µs | 862.4 µs | 1.73 GB/s | 26.30M | **2.38× faster** | |
| | serde_json (`IgnoredAny`) | 1.29 ms | 1.27 ms | 1.30 ms | 1.14 GB/s | 21.27M | **3.61× faster** | |
| | sonic-rs (`IgnoredAny`) | 1.43 ms | 1.43 ms | 1.44 ms | 1.03 GB/s | 18.71M | **4.02× faster** | |
| `dom_build_logs` | stury | 401.3 µs | 400.7 µs | 403.0 µs | 3.67 GB/s | 12.38M | 1.00× | ok |
| | sonic-rs | 581.1 µs | 579.1 µs | 585.2 µs | 2.53 GB/s | 18.59M | **1.45× faster** | |
| | yyjson 0.13.0 | 659.6 µs | 655.3 µs | 663.8 µs | 2.23 GB/s | 15.97M | **1.64× faster** | |
| | simd-json 0.19 | 844.1 µs | 836.2 µs | 851.4 µs | 1.75 GB/s | 26.30M | **2.10× faster** | |
| | serde_json | 4.41 ms | 4.39 ms | 4.49 ms | 334.2 MB/s | 114.44M | **10.98× faster** | |
| `validate_twitter` | stury | 83.3 µs | 82.3 µs | 94.3 µs | 7.58 GB/s | 2.17M | 1.00× | ok |
| | yyjson 0.13.0 | 127.5 µs | 126.8 µs | 129.1 µs | 4.95 GB/s | 3.55M | **1.53× faster** | |
| | simd-json 0.19 | 191.8 µs | 190.5 µs | 193.1 µs | 3.29 GB/s | 5.41M | **2.30× faster** | |
| | serde_json (`IgnoredAny`) | 242.3 µs | 240.6 µs | 247.7 µs | 2.61 GB/s | 5.07M | **2.91× faster** | |
| | sonic-rs (`IgnoredAny`) | 286.3 µs | 284.4 µs | 293.8 µs | 2.21 GB/s | 4.21M | **3.44× faster** | |
| `dom_build_twitter` | stury | 91.1 µs | 89.9 µs | 96.7 µs | 6.93 GB/s | 2.70M | 1.00× | ok |
| | yyjson 0.13.0 | 127.9 µs | 127.1 µs | 131.5 µs | 4.94 GB/s | 3.55M | **1.40× faster** | |
| | simd-json 0.19 | 191.8 µs | 191.1 µs | 193.4 µs | 3.29 GB/s | 5.41M | **2.10× faster** | |
| | sonic-rs | 198.2 µs | 195.6 µs | 201.0 µs | 3.19 GB/s | 5.46M | **2.18× faster** | |
| | serde_json | 953.7 µs | 930.2 µs | 977.6 µs | 662.2 MB/s | 21.87M | **10.47× faster** | |
| `validate_citm_catalog` | stury | 166.7 µs | 164.2 µs | 170.2 µs | 10.36 GB/s | 5.05M | 1.00× | ok |
| | yyjson 0.13.0 | 325.6 µs | 324.9 µs | 328.1 µs | 5.30 GB/s | 9.94M | **1.95× faster** | |
| | simd-json 0.19 | 457.6 µs | 451.1 µs | 460.5 µs | 3.77 GB/s | 13.62M | **2.74× faster** | |
| | sonic-rs (`IgnoredAny`) | 590.2 µs | 588.0 µs | 599.7 µs | 2.93 GB/s | 10.52M | **3.54× faster** | |
| | serde_json (`IgnoredAny`) | 705.0 µs | 700.6 µs | 708.1 µs | 2.45 GB/s | 19.51M | **4.23× faster** | |
| `dom_build_citm_catalog` | stury | 195.8 µs | 194.1 µs | 197.7 µs | 8.82 GB/s | 7.03M | 1.00× | ok |
| | yyjson 0.13.0 | 323.1 µs | 321.4 µs | 325.5 µs | 5.35 GB/s | 9.94M | **1.65× faster** | |
| | simd-json 0.19 | 456.7 µs | 453.5 µs | 464.6 µs | 3.78 GB/s | 13.62M | **2.33× faster** | |
| | sonic-rs | 463.3 µs | 462.1 µs | 466.8 µs | 3.73 GB/s | 12.41M | **2.37× faster** | |
| | serde_json | 1.68 ms | 1.68 ms | 1.70 ms | 1.03 GB/s | 47.64M | **8.59× faster** | |
| `validate_canada` | stury | 202.9 µs | 201.7 µs | 215.4 µs | 11.09 GB/s | 6.15M | 1.00× | ok |
| | serde_json (`IgnoredAny`) | 931.8 µs | 923.2 µs | 952.5 µs | 2.42 GB/s | 27.37M | **4.59× faster** | |
| | yyjson 0.13.0 | 1.02 ms | 1.02 ms | 1.02 ms | 2.21 GB/s | 32.28M | **5.03× faster** | |
| | sonic-rs (`IgnoredAny`) | 1.22 ms | 1.21 ms | 1.28 ms | 1.85 GB/s | 24.16M | **5.99× faster** | |
| | simd-json 0.19 | 1.73 ms | 1.73 ms | 1.75 ms | 1.30 GB/s | 41.78M | **8.55× faster** | |
| `dom_build_canada` | stury | 416.6 µs | 414.2 µs | 421.5 µs | 5.40 GB/s | 13.72M | 1.00× | ok |
| | yyjson 0.13.0 | 1.02 ms | 1.02 ms | 1.03 ms | 2.21 GB/s | 32.28M | **2.45× faster** | |
| | sonic-rs | 1.14 ms | 1.13 ms | 1.14 ms | 1.98 GB/s | 36.09M | **2.74× faster** | |
| | simd-json 0.19 | 1.74 ms | 1.72 ms | 1.76 ms | 1.29 GB/s | 41.78M | **4.19× faster** | |
| | serde_json | 4.78 ms | 4.74 ms | 4.79 ms | 471.3 MB/s | 107.92M | **11.46× faster** | |
| `typed_decode_logs` | stury (`#[derive(SturyDecode)]`) | 1.26 ms | 1.25 ms | 1.27 ms | 1.16 GB/s | 32.83M | 1.00× | ok |
| | sonic-rs | 1.66 ms | 1.64 ms | 1.67 ms | 888.3 MB/s | 44.26M | **1.31× faster** | |
| | stury-serde-bridge | 1.70 ms | 1.70 ms | 1.71 ms | 864.8 MB/s | 42.27M | — | |
| | serde_json | 2.34 ms | 2.33 ms | 2.35 ms | 630.0 MB/s | 58.37M | **1.85× faster** | |
| `ndjson_validate_20k` | stury (pool) | 632.4 µs | 626.0 µs | 638.4 µs | 4.30 GB/s | 14.69M | 1.00× | ok |
| | stury-1t | 638.0 µs | 629.1 µs | 662.2 µs | 4.26 GB/s | 14.69M | — | |
| | serde_json (`IgnoredAny`) | 3.01 ms | 3.00 ms | 3.05 ms | 902.8 MB/s | 57.12M | **4.76× faster** | |
| | sonic-rs (`IgnoredAny`) | 3.19 ms | 3.16 ms | 3.21 ms | 852.6 MB/s | 60.94M | **5.04× faster** | |
| `ndjson_columnar_sum` | stury | 1.55 ms | 1.51 ms | 1.58 ms | 1.75 GB/s | 50.25M | 1.00× | ok |
| | sonic-rs | 3.02 ms | 2.97 ms | 3.13 ms | 902.0 MB/s | 64.54M | **1.94× faster** | |
| | serde_json | 3.44 ms | 3.41 ms | 3.46 ms | 791.4 MB/s | 80.08M | **2.21× faster** | |
| `json_jcs_canonicalize_logs` | stury (1,429.0 KiB) | 3.86 ms | 3.81 ms | 3.90 ms | 381.4 MB/s | 91.63M | 1.00× | ok |
| `json_partial_stream` | stury | 3.20 ms | 3.10 ms | 3.35 ms | 459.9 MB/s | 75.87M | 1.00× | ok |

### Tabular (`tabular`: including nested Parquet and complex Arrow IPC)

| Case | Tool | Median | Min | P95 | Throughput | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `csv_scan_50k` | stury (1-col projection) | 967.4 µs | 951.0 µs | 976.5 µs | 3.78 GB/s | 23.71M | 1.00× | ok |
| | stury-1t | 966.3 µs | 965.0 µs | 980.2 µs | 3.78 GB/s | 23.73M | — | |
| | csv crate | 3.16 ms | 3.01 ms | 3.18 ms | 1.15 GB/s | 67.15M | **3.27× faster** | |
| `tsv_scan_50k` | stury (1-col projection) | 957.1 µs | 946.7 µs | 957.8 µs | 3.82 GB/s | 23.46M | 1.00× | ok |
| | stury-1t | 959.4 µs | 952.1 µs | 997.0 µs | 3.81 GB/s | 23.46M | — | |
| | csv crate | 2.99 ms | 2.98 ms | 3.02 ms | 1.22 GB/s | 67.15M | **3.12× faster** | |
| `parquet_read_50k` | stury | 1.10 ms | 1.04 ms | 1.11 ms | 1.64 GB/s | 23.17M | 1.00× | ok |
| | stury-1t | 1.10 ms | 1.07 ms | 1.12 ms | 1.64 GB/s | 23.17M | — | |
| | parquet-rs | 2.53 ms | 2.49 ms | 2.57 ms | 712.3 MB/s | 35.70M | **2.31× faster** | |
| `arrow_ipc_read_50k` | stury | 157.8 µs | 157.4 µs | 158.6 µs | 25.90 GB/s | 4.11M | 1.00× | ok |
| | arrow-ipc | 290.0 µs | 285.8 µs | 293.1 µs | 14.09 GB/s | 7.11M | **1.84× faster** | |
| `sql_groupby_parquet` | stury | 1.96 ms | 1.94 ms | 1.97 ms | 918.2 MB/s | 48.04M | 1.00× | ok |
| | stury-1t | 1.96 ms | 1.95 ms | 1.98 ms | 919.2 MB/s | 48.10M | — | |
| `sql_join_parquet` | stury | 2.41 ms | 2.39 ms | 2.44 ms | 748.1 MB/s | 63.24M | 1.00× | ok |
| | stury-1t | 2.43 ms | 2.40 ms | 2.48 ms | 741.2 MB/s | 63.24M | — | |
| `sql_window_parquet` | stury | 2.08 ms | 2.06 ms | 2.11 ms | 865.0 MB/s | 50.84M | 1.00× | ok |
| | stury-1t | 2.09 ms | 2.08 ms | 2.21 ms | 860.3 MB/s | 50.87M | — | |
| `parquet_nested_read_10k` | stury | 225.7 µs | 222.5 µs | 228.8 µs | 570.6 MB/s | 6.08M | 1.00× | ok |
| | stury-1t | 228.9 µs | 224.0 µs | 232.4 µs | 562.6 MB/s | 6.08M | — | |
| | parquet-rs | 642.6 µs | 627.0 µs | 648.0 µs | 200.4 MB/s | 14.14M | **2.85× faster** | |
| `parquet_nested_write_10k` | stury-parquet (125.8 KiB) | 1.50 ms | 1.49 ms | 1.52 ms | 85.7 MB/s | 37.76M | 1.00× | ok |
| | parquet-rs (112.0 KiB) | 1.65 ms | 1.63 ms | 1.68 ms | 78.1 MB/s | 37.12M | **1.10× faster** | |
| `arrow_complex_roundtrip_10k` | stury | 3.22 ms | 3.20 ms | 3.30 ms | 277.8 MB/s | 86.48M | 1.00× | ok |

### Markup and config (`markup_config`: including streaming `HtmlRewriter` and `#[derive(SturyModel)]`)

| Case | Tool | Median | Min | P95 | Throughput | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `yaml_parse_1500` | stury | 186.4 µs | 185.5 µs | 190.4 µs | 996.5 MB/s | 5.83M | 1.00× | ok |
| | saphyr | 2.59 ms | 2.58 ms | 2.64 ms | 71.7 MB/s | 59.48M | **13.90× faster** | |
| | serde_yaml_ng | 3.21 ms | 3.19 ms | 3.25 ms | 57.8 MB/s | 91.90M | **17.23× faster** | |
| `toml_parse_1500` | stury | 141.7 µs | 141.1 µs | 143.6 µs | 1.18 GB/s | 4.78M | 1.00× | ok |
| | toml | 2.50 ms | 2.50 ms | 2.53 ms | 67.0 MB/s | 53.95M | **17.67× faster** | |
| `xml_parse_6000` | stury | 472.1 µs | 470.3 µs | 474.4 µs | 1.52 GB/s | 17.73M | 1.00× | ok |
| | quick-xml | 1.07 ms | 1.06 ms | 1.10 ms | 670.3 MB/s | 24.59M | **2.27× faster** | |
| | roxmltree | 1.46 ms | 1.43 ms | 1.53 ms | 490.5 MB/s | 44.95M | **3.10× faster** | |
| `html_parse_3000` | stury | 1.16 ms | 1.16 ms | 1.17 ms | 501.5 MB/s | 37.00M | 1.00× | ok |
| `hcl_validate_1000` | stury | 113.1 µs | 112.6 µs | 114.6 µs | 1.17 GB/s | 3.49M | 1.00× | ok |
| `ini_validate_1500` | stury | 463.3 µs | 457.3 µs | 465.6 µs | 266.0 MB/s | 14.77M | 1.00× | ok |
| `dotenv_validate_3000` | stury | 247.9 µs | 245.1 µs | 255.0 µs | 789.6 MB/s | 7.17M | 1.00× | ok |
| `properties_validate_3000` | stury | 361.4 µs | 355.9 µs | 371.3 µs | 566.1 MB/s | 9.98M | 1.00× | ok |
| `lua_validate_1200` | stury | 1.28 ms | 1.27 ms | 1.29 ms | 91.0 MB/s | 38.08M | 1.00× | ok |
| `jsonc_validate_1200` | stury | 107.8 µs | 106.2 µs | 110.1 µs | 1.41 GB/s | 2.33M | 1.00× | ok |
| `json5_validate_1200` | stury | 101.1 µs | 100.7 µs | 102.5 µs | 1.11 GB/s | 2.76M | 1.00× | ok |
| `html_rewrite_stream_500` | stury (99.7 KiB) | 335.5 µs | 333.4 µs | 339.5 µs | 252.1 MB/s | 7.33M | 1.00× | ok |
| | lol_html (99.7 KiB) | 417.9 µs | 417.0 µs | 423.4 µs | 202.4 MB/s | 9.91M | **1.25× faster** | |
| `typed_model_yaml_1500` | stury (`#[derive(SturyModel)]`) | 646.0 µs | 642.4 µs | 666.8 µs | 287.5 MB/s | 18.41M | 1.00× | ok |
| | serde_yaml_ng | 2.61 ms | 2.58 ms | 2.62 ms | 71.2 MB/s | 75.11M | **4.04× faster** | |

### Binary and spreadsheets (`binary_sheet`)

| Case | Tool | Median | Min | P95 | Throughput | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cbor_decode_4000` | stury | 283.3 µs | 278.8 µs | 297.7 µs | 1.93 GB/s | 10.73M | 1.00× | ok |
| | ciborium | 2.81 ms | 2.78 ms | 2.84 ms | 194.7 MB/s | 69.47M | **9.90× faster** | |
| `msgpack_decode_4000` | stury | 244.2 µs | 241.9 µs | 245.1 µs | 2.26 GB/s | 8.77M | 1.00× | ok |
| | rmp-serde | 1.84 ms | 1.80 ms | 2.10 ms | 300.0 MB/s | 46.85M | **7.52× faster** | |
| `xlsx_read_4000` | stury | 1.55 ms | 1.54 ms | 1.59 ms | 123.5 MB/s | 39.36M | 1.00× | ok |
| | calamine | 7.29 ms | 7.19 ms | 7.40 ms | 26.2 MB/s | 182.92M | **4.71× faster** | |
| `ods_read_4000` | stury | 4.24 ms | 4.22 ms | 4.32 ms | 38.2 MB/s | 120.45M | 1.00× | ok |
| | calamine | 7.06 ms | 7.03 ms | 7.17 ms | 22.9 MB/s | 177.07M | **1.66× faster** | |

### Regex, PEG, and schema validation (`regex_schema`: including Draft-06 and XML DTD)

> Note: `schema_tier1_4000`, `schema_tier2_4000`, and `schema_validate_draft06` measure end-to-end raw JSON byte validation. `stury` validates raw JSON bytes directly with zero DOM construction (Tier 1) or zero-copy tape projection (Tier 2), while `jsonschema` and `boon` parse each record into `serde_json::Value` before validation.

| Case | Tool | Median | Min | P95 | Throughput | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `log_extract_35k` | stury (`~peg`) | 2.81 ms | 2.79 ms | 2.82 ms | 1.18 GB/s | 68.70M | 1.00× | ok |
| | regex crate | 7.94 ms | 7.89 ms | 8.06 ms | 418.5 MB/s | 127.20M | **2.83× faster** | |
| `schema_tier1_4000` | stury | 823.0 µs | 808.6 µs | 836.6 µs | 665.4 MB/s | 25.91M | 1.00× | ok |
| | jsonschema | 1.67 ms | 1.66 ms | 1.69 ms | 327.8 MB/s | 42.92M | **2.03× faster** | |
| | boon | 2.59 ms | 2.57 ms | 2.60 ms | 211.8 MB/s | 66.30M | **3.14× faster** | |
| `schema_tier2_4000` | stury | 1.10 ms | 1.10 ms | 1.11 ms | 497.3 MB/s | 31.35M | 1.00× | ok |
| | jsonschema | 1.77 ms | 1.76 ms | 1.79 ms | 310.1 MB/s | 46.53M | **1.60× faster** | |
| | boon | 2.92 ms | 2.85 ms | 2.94 ms | 187.7 MB/s | 73.60M | **2.65× faster** | |
| `schema_validate_draft06` | stury | 837.7 µs | 834.3 µs | 848.5 µs | 653.7 MB/s | 27.05M | 1.00× | ok |
| | jsonschema | 2.00 ms | 1.97 ms | 2.05 ms | 273.3 MB/s | 51.94M | **2.39× faster** | |
| `schema_validate_xml_dtd` | stury | 1.06 ms | 1.05 ms | 1.07 ms | 226.4 MB/s | 31.23M | 1.00× | ok |

### Storage (`.sty`, `.dbsty/`, and codecs) and lossless CST edit / diff (`storage`, `edit_diff`)

| Case | Tool | Median | Min | P95 | Throughput | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `container_write_50k` | stury-sty (Snappy, 927.6 KiB) | 3.07 ms | 2.99 ms | 3.15 ms | 1.19 GB/s | 54.19M | 1.00× | ok |
| | stury-parquet (Snappy, 1,757.6 KiB) | 3.01 ms | 2.98 ms | 3.12 ms | 1.21 GB/s | 50.26M | 0.98× (sibling faster) | |
| | stury-arrow (3,990.4 KiB) | 4.42 ms | 4.39 ms | 4.48 ms | 826.5 MB/s | 113.56M | **1.44× faster** | |
| `container_full_scan_50k` | stury-sty (926.4 KiB) | 886.2 µs | 871.5 µs | 895.3 µs | 1.07 GB/s | 17.12M | 1.00× | ok |
| | stury-parquet (1,757.6 KiB) | 1.07 ms | 1.06 ms | 1.13 ms | 1.68 GB/s | 23.11M | **1.21× faster** | |
| | stury-arrow (3,990.4 KiB) | 161.3 µs | 160.9 µs | 162.2 µs | 25.33 GB/s | 4.20M | 0.18× (sibling faster) | |
| | parquet-rs (1,757.6 KiB) | 2.52 ms | 2.49 ms | 2.60 ms | 714.7 MB/s | 35.13M | **2.84× faster** | |
| `container_selective_prune` | stury-sty (`Projection` + zone-map/SBBF) | 42.5 µs | 42.1 µs | 42.8 µs | 22.32 GB/s | 651.1K | 1.00× | ok |
| | stury-parquet (`Projection` + row-group stats) | 69.5 µs | 69.2 µs | 73.1 µs | 25.90 GB/s | 1.68M | **1.63× faster** | |
| | parquet-rs (`ProjectionMask` + row-group stats) | 456.2 µs | 454.7 µs | 456.6 µs | 3.95 GB/s | 7.52M | **10.73× faster** | |
| `db_batch_insert_5k` | stury-dbsty (`Buffered`) | 2.19 ms | 2.15 ms | 2.20 ms | 415.1 MB/s | 53.62M | 1.00× | ok |
| | sqlite3-wal (`synchronous=NORMAL`) | 3.36 ms | 3.30 ms | 3.37 ms | 271.2 MB/s | 60.22M | **1.53× faster** | |
| `db_point_lookup_1000` | stury-dbsty (`get_projected`) | 121.0 µs | — | — | — | — | 1.00× | ok |
| | sqlite3-wal *(single read tx)* | 122.7 µs | — | — | — | — | **1.01×**\* | |
| `db_sql_scan_sum_5k` | stury-dbsty | 50.9 µs | 50.3 µs | 51.4 µs | 17.89 GB/s | 947.0K | 1.00× | ok |
| | sqlite3-wal | 92.7 µs | 92.0 µs | 93.8 µs | 9.82 GB/s | 2.14M | **1.82× faster** | |
| `db_fts_search_5k` | stury-dbsty-bm25f | 31.2 µs | 31.0 µs | 31.7 µs | 29.16 GB/s | 835.4K | 1.00× | ok |
| | sqlite3-fts5 | 79.1 µs | 78.4 µs | 79.3 µs | 11.50 GB/s | 1.85M | **2.53× faster** | |
| `io_bz2_xz_decompress` | stury-bz2 (12.7 KiB) | 1.16 ms | 1.14 ms | 1.21 ms | 160.3 MB/s | 21.53M | 1.00× | ok |
| | stury-xz (11.9 KiB) | 1.02 ms | 991.8 µs | 1.18 ms | 181.2 MB/s | 14.10M | — | |
| | stury-gzip (20.3 KiB) | 235.9 µs | 234.5 µs | 236.3 µs | 787.4 MB/s | 2.57M | — | |
| | stury-zstd (39.3 KiB) | 245.7 µs | 244.7 µs | 246.7 µs | 755.9 MB/s | 2.84M | — | |
| | stury-lz4 (52.4 KiB) | 203.7 µs | 203.3 µs | 205.9 µs | 911.9 MB/s | 1.87M | — | |
| `io_compress_roundtrip` | stury-gzip (20.3 KiB) | 1.14 ms | 1.13 ms | 1.15 ms | 162.5 MB/s | 17.02M | 1.00× | ok |
| | stury-zstd (18.6 KiB) | 343.7 µs | 342.6 µs | 349.4 µs | 540.5 MB/s | 5.17M | — | |
| | stury-lz4 (52.4 KiB) | 378.1 µs | 374.6 µs | 384.0 µs | 491.2 MB/s | 5.59M | — | |
| `edit_json_cst` | stury | 154.7 µs | 152.2 µs | 155.4 µs | 241.5 MB/s | 5.02M | 1.00× | ok |
| `edit_jsonc_cst` | stury | 118.4 µs | 117.4 µs | 118.8 µs | 317.6 MB/s | 3.89M | 1.00× | ok |
| `edit_yaml_cst` | stury | 311.9 µs | 309.9 µs | 312.7 µs | 157.0 MB/s | 9.32M | 1.00× | ok |
| `edit_toml_cst` | stury | 142.7 µs | 141.4 µs | 144.4 µs | 308.5 MB/s | 4.67M | 1.00× | ok |
| `edit_xml_cst` | stury | 215.9 µs | 213.8 µs | 218.4 µs | 330.0 MB/s | 7.28M | 1.00× | ok |
| `edit_html_500` | stury | 230.3 µs | 229.3 µs | 233.3 µs | 367.4 MB/s | 6.45M | 1.00× | ok |
| `semantic_diff_json_500` | stury | 89.8 µs | 89.0 µs | 91.1 µs | 832.1 MB/s | 2.91M | 1.00× | ok |
| `rfc6902_patch_json_500` | stury | 196.7 µs | 194.0 µs | 197.6 µs | 189.9 MB/s | 6.05M | 1.00× | ok |

---

## Where other tools are faster

Every design makes trade-offs. Here is where peer tools are faster or a better fit:

1. **Large string-key hash joins and heavy multi-table OLAP (`duckdb`):** On 500k-row CSV and Parquet CLI queries, `stury` leads DuckDB by **3.25×–6.96×** end-to-end, and stays ahead at 10M rows on Parquet `GROUP BY` (`8.8 ms` vs `31.0 ms`, **3.51×**) and 500k×10M integer-key hash joins (`30.0 ms` vs `47.4 ms`, **1.58×**) with 2.5×–3.9× lower RSS. On large **string-key** Parquet joins (`pq_join_dim6_10m`), DuckDB probes Parquet dictionary codes directly while `stury` hashes string rows per probe, so DuckDB overtakes `stury` around ~6M rows (`34.8 ms` vs `44.6 ms` at 10M, **1.28× DuckDB**) and is the stronger fit for multi-table OLAP over tens of millions of rows.
2. **Lazy `TreeTape` vs eager mutable DOMs (`yyjson`, `simd-json`, `saphyr`, `toml`, `ciborium`, `rmp-serde`):** `stury`'s `TreeTape` stores validated byte spans and decodes floats and escaped strings on demand. That contributes to its edge on `dom_build_*` (1.40×–2.45× vs `yyjson 0.13.0`, 2.10×–4.19× vs `simd-json 0.19`), `validate_*` (1.53×–5.03× vs `yyjson`, 2.30×–8.55× vs `simd-json`), and parse lanes for YAML (`saphyr`, 13.90×), TOML (`toml`, 17.67×), CBOR (`ciborium`, 9.90×), and MessagePack (`rmp-serde`, 7.52×).

   Eager typed decoding benchmarks are apples-to-apples (`#[derive(SturyModel)]` 4.04× vs `serde_yaml_ng`; `#[derive(SturyDecode)]` 1.31× vs `sonic-rs`). Callers that need every float parsed and every string unescaped into a mutable DOM up front (or already own a mutable buffer for `simd-json` in-place parsing) avoid per-access decode work with `yyjson` or `simd-json`.
3. **Generic `serde::Deserialize` (`sonic-rs` vs `stury-serde-bridge`):** `#[derive(SturyDecode)]` beats `sonic-rs` on `typed_decode_logs` (`1.26 ms` vs `1.66 ms`, 1.31× faster). Going through the opt-in generic `serde` bridge (`stury-serde-bridge`, `1.70 ms`), `sonic-rs` (`1.66 ms`) is ~2.4% faster. Prefer `#[derive(SturyDecode)]` for hot Rust struct decoding.
4. **Linux ARM64 log regex and recursive directory text grep (`rg`):** On M5 Max, Linux x86-64, macOS CI, and Windows, `stury` leads `rg` on `log_5xx_regex_count` (**1.12×–5.04×** faster) with lower peak RSS (`7.4 MiB` vs `9.4 MiB` on Linux x86-64; `4.1 MiB` vs `5.5 MiB` on M5 Max). On Linux ARM64 CI, `rg` edges ahead (`1.69 ms` vs `1.79 ms`, `0.94×`, while `stury` uses less RSS: `6.0 MiB` vs `8.7 MiB`). For recursive directory-wide plain-text grep, `rg` is built specifically for that job.
5. **Concurrent multi-writer OLTP (`sqlite`, PostgreSQL):** `.dbsty/` is a single-writer local filestore built for analytics, batch ingest, point lookups, and BM25F search. Applications that need concurrent multi-writer OLTP transactions or networked database features should use SQLite or PostgreSQL.

   *\*Methodology note on `db_point_lookup_1000`: wrapping SQLite's 1,000 point lookups in a single read transaction (matching `stury-dbsty`'s single `ReadTx`) brings `stury-dbsty` and `sqlite3-wal` to a near-tie (~121.0 µs vs ~122.7 µs, 1.01× on Apple M5 Max).*

---

## Cross-platform benchmarks (4 CI platforms)

Measured by [`.github/workflows/bench-peer.yml`](../.github/workflows/bench-peer.yml) across all 4 GitHub Actions runners (`ubuntu-24.04` x86-64 v4 4 vCPU, `ubuntu-24.04-arm` ARM64 NEON 4 vCPU, `macos-15` ARM64 NEON 3 vCPU, `windows-2025` x86-64 v3 4 vCPU) on the **85-case** suite (**62 library + 23 CLI**; note manual workflow dispatches default to `--quick` and installed CLI peers vary by OS runner):

- **Library (36 peer-compared + 26 stury-only cases × 4 platforms):** **0 external peer losses** on any platform (`stury` wins every peer-compared library lane on all 4 architectures/OSes, including `yyjson 0.13.0`, `simd-json 0.19`, `lol_html`, nested `parquet-rs`, Draft-06 `jsonschema`, and `#[derive(SturyModel)]`).
- **CLI (~71 peer-compared rows across the 4 runners: 22 on macOS, 20 on each Linux runner, 9 on Windows, reflecting platform-installed peers):** **0 external peer losses** on Linux x86-64, macOS ARM64, and Windows x86-64; on Linux ARM64, `stury` wins 19/20 peer-compared cases with `log_5xx_regex_count` in a `0.94×` near-tie with `rg` (`102 µs` gap, lower RSS: `6.0 MiB` vs `8.7 MiB`).

### Cross-platform library scorecard (stury median and speedup vs fastest external peer)

| Case | Linux x86-64 (v4) | Linux ARM64 (NEON) | macOS ARM64 (CI) | Windows x86-64 (v3) |
| --- | --- | --- | --- | --- |
| `validate_logs` | **597.1 µs** (1.80× `yyjson`) | **542.0 µs** (1.70× `yyjson`) | **643.5 µs** (2.10× `yyjson`) | **677.1 µs** (2.06× `sonic-rs`) |
| `dom_build_logs` | **637.0 µs** (1.68× `yyjson`) | **620.1 µs** (1.48× `yyjson`) | **805.8 µs** (1.65× `sonic-rs`) | **1.65 ms** (1.24× `yyjson`) |
| `validate_twitter` | **137.8 µs** (1.51× `yyjson`) | **140.5 µs** (1.27× `yyjson`) | **138.3 µs** (1.97× `yyjson`) | **173.1 µs** (1.74× `yyjson`) |
| `dom_build_twitter` | **150.0 µs** (1.39× `yyjson`) | **155.0 µs** (1.15× `yyjson`) | **151.5 µs** (1.39× `yyjson`) | **200.2 µs** (1.46× `yyjson`) |
| `validate_citm_catalog` | **281.7 µs** (2.07× `yyjson`) | **251.3 µs** (2.07× `yyjson`) | **291.9 µs** (2.68× `yyjson`) | **368.5 µs** (3.57× `serde_json`) |
| `dom_build_citm_catalog` | **336.5 µs** (1.72× `yyjson`) | **321.3 µs** (1.61× `yyjson`) | **878.4 µs** (1.00× `sonic-rs`) | **704.5 µs** (2.29× `yyjson`) |
| `validate_canada` | **323.9 µs** (4.30× `sonic-rs`) | **565.7 µs** (2.75× `yyjson`) | **497.4 µs** (3.13× `serde_json`) | **645.4 µs** (2.55× `sonic-rs`) |
| `dom_build_canada` | **672.8 µs** (3.11× `yyjson`) | **934.2 µs** (1.66× `yyjson`) | **981.7 µs** (1.96× `yyjson`) | **2.08 ms** (1.80× `yyjson`) |
| `typed_decode_logs` | **2.00 ms** (1.43× `sonic-rs`) | **2.08 ms** (1.39× `sonic-rs`) | **2.57 ms** (1.25× `sonic-rs`) | **5.56 ms** (1.21× `sonic-rs`) |
| `ndjson_validate_20k` | **992.5 µs** (3.08× `serde_json`) | **924.6 µs** (4.48× `serde_json`) | **1.03 ms** (4.57× `serde_json`) | **1.68 ms** (2.50× `serde_json`) |
| `ndjson_columnar_sum` | **2.54 ms** (1.68× `sonic-rs`) | **2.78 ms** (1.69× `sonic-rs`) | **2.77 ms** (1.89× `sonic-rs`) | **4.23 ms** (1.42× `sonic-rs`) |
| `csv_scan_50k` | **1.58 ms** (3.17× `csv`) | **1.46 ms** (2.83× `csv`) | **1.46 ms** (3.33× `csv`) | **1.89 ms** (3.56× `csv`) |
| `tsv_scan_50k` | **1.57 ms** (3.19× `csv`) | **1.43 ms** (2.88× `csv`) | **1.44 ms** (3.46× `csv`) | **1.85 ms** (3.61× `csv`) |
| `parquet_read_50k` | **2.11 ms** (1.62× `parquet-rs`) | **1.69 ms** (1.63× `parquet-rs`) | **1.89 ms** (2.38× `parquet-rs`) | **4.42 ms** (1.36× `parquet-rs`) |
| `arrow_ipc_read_50k` | **462.3 µs** (1.19× `arrow-ipc`) | **331.5 µs** (2.03× `arrow-ipc`) | **450.2 µs** (1.25× `arrow-ipc`) | **509.5 µs** (1.18× `arrow-ipc`) |
| `parquet_nested_read_10k` | **519.3 µs** (2.07× `parquet-rs`) | **372.6 µs** (2.36× `parquet-rs`) | **427.8 µs** (2.97× `parquet-rs`) | **794.9 µs** (2.36× `parquet-rs`) |
| `parquet_nested_write_10k` | **2.27 ms** (1.13× `parquet-rs`) | **1.91 ms** (1.26× `parquet-rs`) | **3.00 ms** (1.05× `parquet-rs`) | **3.78 ms** (1.03× `parquet-rs`) |
| `yaml_parse_1500` | **324.1 µs** (13.02× `saphyr`) | **291.4 µs** (15.58× `saphyr`) | **336.8 µs** (13.95× `saphyr`) | **414.0 µs** (20.05× `saphyr`) |
| `toml_parse_1500` | **223.2 µs** (19.93× `toml`) | **241.4 µs** (18.03× `toml`) | **304.1 µs** (15.98× `toml`) | **384.9 µs** (22.46× `toml`) |
| `xml_parse_6000` | **786.9 µs** (2.04× `quick-xml`) | **771.8 µs** (2.17× `quick-xml`) | **964.6 µs** (2.11× `quick-xml`) | **1.65 ms** (1.56× `quick-xml`) |
| `html_rewrite_stream_500` | **538.6 µs** (1.19× `lol_html`) | **445.8 µs** (1.56× `lol_html`) | **628.7 µs** (1.45× `lol_html`) | **834.2 µs** (1.56× `lol_html`) |
| `typed_model_yaml_1500` | **1.00 ms** (4.37× `serde_yaml_ng`) | **873.6 µs** (4.64× `serde_yaml_ng`) | **1.41 ms** (3.75× `serde_yaml_ng`) | **1.68 ms** (5.72× `serde_yaml_ng`) |
| `cbor_decode_4000` | **565.5 µs** (11.18× `ciborium`) | **472.8 µs** (14.33× `ciborium`) | **665.7 µs** (7.06× `ciborium`) | **1.07 ms** (9.67× `ciborium`) |
| `msgpack_decode_4000` | **477.2 µs** (7.18× `rmp-serde`) | **363.9 µs** (8.24× `rmp-serde`) | **484.2 µs** (7.70× `rmp-serde`) | **1.14 ms** (5.20× `rmp-serde`) |
| `xlsx_read_4000` | **2.92 ms** (4.04× `calamine`) | **2.32 ms** (5.17× `calamine`) | **2.69 ms** (5.02× `calamine`) | **3.75 ms** (5.97× `calamine`) |
| `ods_read_4000` | **6.33 ms** (1.78× `calamine`) | **5.36 ms** (2.01× `calamine`) | **6.69 ms** (2.12× `calamine`) | **9.81 ms** (2.07× `calamine`) |
| `log_extract_35k` | **4.95 ms** (2.19× `regex`) | **4.40 ms** (2.36× `regex`) | **5.48 ms** (2.14× `regex`) | **8.51 ms** (1.65× `regex`) |
| `schema_tier1_4000` | **1.47 ms** (1.60× `jsonschema`) | **1.30 ms** (1.77× `jsonschema`) | **1.43 ms** (2.09× `jsonschema`) | **2.49 ms** (2.02× `jsonschema`) |
| `schema_tier2_4000` | **2.04 ms** (1.32× `jsonschema`) | **1.81 ms** (1.42× `jsonschema`) | **1.89 ms** (1.74× `jsonschema`) | **3.41 ms** (1.67× `jsonschema`) |
| `schema_validate_draft06` | **1.53 ms** (2.02× `jsonschema`) | **1.37 ms** (2.05× `jsonschema`) | **1.50 ms** (2.46× `jsonschema`) | **2.60 ms** (2.42× `jsonschema`) |
| `container_full_scan_50k` | **1.52 ms** (2.22× `parquet-rs`) | **1.18 ms** (2.34× `parquet-rs`) | **1.64 ms** (2.67× `parquet-rs`) | **2.30 ms** (2.00× `parquet-rs`) |
| `container_selective_prune` | **48.9 µs** (15.38× `parquet-rs`) | **41.3 µs** (17.29× `parquet-rs`) | **57.0 µs** (16.09× `parquet-rs`) | **68.8 µs** (14.33× `parquet-rs`) |
| `db_batch_insert_5k` | **2.93 ms** (1.54× `sqlite3-wal`) | **2.82 ms** (1.75× `sqlite3-wal`) | **5.75 ms** (1.17× `sqlite3-wal`) | **12.44 ms** (7.99× `sqlite3-wal`) |
| `db_point_lookup_1000` | **221.9 µs** (3.99× `sqlite3-wal`) | **226.4 µs** (3.77× `sqlite3-wal`) | **197.1 µs** (6.29× `sqlite3-wal`) | **285.3 µs** (10.22× `sqlite3-wal`) |
| `db_sql_scan_sum_5k` | **82.0 µs** (1.72× `sqlite3-wal`) | **101.5 µs** (1.52× `sqlite3-wal`) | **87.4 µs** (1.95× `sqlite3-wal`) | **132.1 µs** (1.78× `sqlite3-wal`) |
| `db_fts_search_5k` | **75.5 µs** (1.84× `sqlite3-fts5`) | **60.3 µs** (2.25× `sqlite3-fts5`) | **61.5 µs** (2.27× `sqlite3-fts5`) | **102.2 µs** (2.33× `sqlite3-fts5`) |

### Cross-platform CLI scorecard (22 peer-compared cases: stury median and speedup vs fastest installed peer)

*(Excludes the stury-only `log_peg_extract_35k` baseline, which has no external CLI peer; see the M5 Max CLI table above for its timing.)*

| Case | Linux x86-64 | Linux ARM64 | macOS ARM64 (CI) | Windows x86-64 |
| --- | --- | --- | --- | --- |
| `json_filter_count` | **4.81 ms** (6.39× `jq`) | **4.57 ms** (5.85× `jq`) | **9.15 ms** (4.89× `jaq`) | **11.93 ms** (11.20× `jq`) |
| `json_extract_field` | **3.27 ms** (7.91× `jq`) | **3.32 ms** (7.20× `jq`) | **5.76 ms** (4.87× `jaq`) | **10.94 ms** (11.12× `jq`) |
| `ndjson_filter_sum` | **3.46 ms** (10.97× `jq`) | **3.09 ms** (11.27× `jq`) | **6.50 ms** (5.64× `jaq`) | **11.03 ms** (19.07× `jq`) |
| `csv_count_50k` | **4.31 ms** (11.21× `mlr`) | **3.82 ms** (11.35× `mlr`) | **7.33 ms** (5.30× `qsv`) | **11.26 ms** |
| `csv_groupby_sum_50k` | **5.48 ms** (10.50× `mlr`) | **4.94 ms** (10.40× `mlr`) | **8.93 ms** (8.47× `mlr`) | **12.90 ms** |
| `csv_groupby_sum_500k` | **16.03 ms** (6.98× `duckdb`) | **10.47 ms** (8.57× `duckdb`) | **19.57 ms** (6.00× `duckdb`) | **31.94 ms** |
| `tsv_filter_count_50k` | **4.97 ms** (11.71× `duckdb`) | **4.31 ms** (13.26× `duckdb`) | **6.16 ms** (10.83× `duckdb`) | **12.26 ms** |
| `parquet_groupby_sum_50k` | **2.02 ms** (14.74× `duckdb`) | **2.17 ms** (13.29× `duckdb`) | **4.39 ms** (9.39× `duckdb`) | **8.37 ms** |
| `parquet_groupby_sum_500k` | **4.29 ms** (8.14× `duckdb`) | **3.77 ms** (8.34× `duckdb`) | **7.79 ms** (6.05× `duckdb`) | **11.78 ms** |
| `parquet_join_dim` | **6.24 ms** (5.75× `duckdb`) | **6.10 ms** (5.50× `duckdb`) | **9.35 ms** (5.37× `duckdb`) | **14.93 ms** |
| `parquet_join_500k` | **19.52 ms** (1.93× `duckdb`) | **13.15 ms** (2.58× `duckdb`) | **28.05 ms** (1.72× `duckdb`) | **37.22 ms** |
| `parquet_window_top10` | **6.57 ms** (4.86× `duckdb`) | **6.15 ms** (5.01× `duckdb`) | **9.04 ms** (4.84× `duckdb`) | **14.70 ms** |
| `parquet_nested_query` | **2.34 ms** (12.81× `duckdb`) | **2.21 ms** (12.81× `duckdb`) | **4.12 ms** (9.19× `duckdb`) | **8.12 ms** |
| `yaml_query_count` | **2.06 ms** (11.94× `yq`) | **2.08 ms** (11.19× `yq`) | **4.04 ms** (7.71× `yq`) | **9.47 ms** (9.43× `yq`) |
| `toml_validate_1500` | **1.15 ms** | **1.29 ms** | **3.56 ms** (8.80× `taplo`) | **6.84 ms** |
| `toml_extract_scalar` | **2.09 ms** (3,156× `yq`) | **2.04 ms** (4,311× `yq`) | **4.17 ms** (3.56× `dasel`) | **8.46 ms** (1,208× `yq`) |
| `xml_xpath_count_6000` | **2.56 ms** (3.31× `xmllint`) | **2.79 ms** (2.84× `xmllint`) | **4.95 ms** (2.67× `xmlstarlet`) | **10.14 ms** (2.45× `xmllint`) |
| `html_css_titles_3000` | **4.25 ms** | **4.14 ms** | **7.11 ms** (4.34× `htmlq`) | **11.71 ms** |
| `log_5xx_regex_count` | **1.68 ms** (1.12× `rg`) | **1.79 ms** (0.94× `rg`) | **4.39 ms** (1.23× `rg`) | **8.97 ms** (5.04× `rg`) |
| `edit_yaml_scalar` | **1.73 ms** (7.43× `yq`) | **1.85 ms** (6.31× `yq`) | **4.29 ms** (4.51× `yq`) | **8.50 ms** (7.90× `yq`) |
| `edit_json_scalar` | **855.4 µs** (2.91× `jq`) | **883.6 µs** (2.45× `jq`) | **2.84 ms** (2.17× `jq`) | **7.11 ms** (16.00× `jq`) |
| `db_cli_sql_sum_5k` | **1.20 ms** (1.26× `sqlite3`) | **1.49 ms** (1.10× `sqlite3`) | **2.98 ms** (4.21× `sqlite3`) | **8.11 ms** (5.64× `sqlite3`) |
