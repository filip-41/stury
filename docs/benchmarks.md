# Benchmarks

All M5 Max measurements below were produced directly by the tracked [`bench/`](../bench/README.md) harness (`stury-bench`) on `0.7.1`, with output parity verified across every multi-tool case (on warmup for CLI cases).

- **Platform:** Apple M5 Max (`macos` / `aarch64` / `arm64-neon`), 18 logical CPUs
- **Build:** `cargo build --profile release-cli --bin stury` and `cargo build --release --manifest-path bench/Cargo.toml` (`lto = "fat"`, `codegen-units = 1`; release archives add PGO, not used here)
- **Methodology:**
  - CLI runs spawn fresh processes in interleaved rounds (parity verified on warmup, timed with `Stdio::null()`), measuring per-child `Peak RSS` via `wait4`. Note that most CLI inputs outside the 500k tabular fixtures are small (< 1 MB), so CLI startup latency (~1.5–2 ms for `stury` vs ~14–40 ms for heavier peers) contributes significantly on small files; see the steady-state `50k -> 500k` delta table and `2M–10M` scaling table below.
  - Library runs measure in-process wall time plus retired instructions (`Insns/iter`) via macOS `proc_pid_rusage(..., RUSAGE_INFO_V4)` (or Linux `perf_event_open` where permitted). For small round counts (`n < 20`), the empirical 95th-percentile index equals the sample maximum (`Max`).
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

## CLI scorecard

Every CLI benchmark spawns fresh child processes in interleaved rounds (1 warmup + 5 timed rounds by default; `--rounds N` configurable), measures median / min / max wall time and exact per-child peak RSS, and checks canonical output parity against `stury` on warmup (`100%` `ok` across all 31 CLI cases).

## Suite: `cli_json`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `json_filter_count` | stury | 3.63 ms | 3.49 ms | 3.77 ms | 405.8 MB/s | 11.0 MiB | — | 1.00x | ok |
|  | stury-sq | 3.94 ms | 3.67 ms | 4.03 ms | 373.4 MB/s | 11.3 MiB | — | 1.09x |  |
|  | jq | 19.65 ms | 18.43 ms | 19.73 ms | 75.0 MB/s | 18.5 MiB | — | **5.41x faster** |  |
|  | jaq | 14.25 ms | 13.34 ms | 14.31 ms | 103.4 MB/s | 20.8 MiB | — | **3.93x faster** |  |
|  | yq | 48.27 ms | 46.92 ms | 50.46 ms | 30.5 MB/s | 109.4 MiB | — | **13.30x faster** |  |
| `json_extract_field` | stury | 3.17 ms | 2.88 ms | 3.25 ms | 464.3 MB/s | 10.8 MiB | — | 1.00x | ok |
|  | stury-sq | 2.68 ms | 2.53 ms | 2.73 ms | 550.5 MB/s | 10.9 MiB | — | 0.84x |  |
|  | jq | 16.32 ms | 15.83 ms | 16.61 ms | 90.2 MB/s | 18.4 MiB | — | **5.15x faster** |  |
|  | jaq | 9.72 ms | 9.63 ms | 9.73 ms | 151.6 MB/s | 20.5 MiB | — | **3.06x faster** |  |
|  | dasel | 36.17 ms | 35.75 ms | 37.50 ms | 40.7 MB/s | 40.4 MiB | — | **11.40x faster** |  |
| `ndjson_filter_sum` | stury | 3.35 ms | 3.31 ms | 3.40 ms | 812.8 MB/s | 11.5 MiB | — | 1.00x | ok |
|  | stury-jq | 17.78 ms | 17.48 ms | 17.87 ms | 153.0 MB/s | 6.8 MiB | — | 5.31x |  |
|  | jq | 29.72 ms | 29.44 ms | 30.12 ms | 91.5 MB/s | 2.9 MiB | — | **8.88x faster** |  |
|  | jaq | 20.83 ms | 20.54 ms | 21.18 ms | 130.6 MB/s | 6.9 MiB | — | **6.22x faster** |  |
|  | duckdb | 38.47 ms | 38.42 ms | 39.15 ms | 70.7 MB/s | 40.5 MiB | — | **11.50x faster** |  |
|  | mlr | 80.40 ms | 79.30 ms | 80.78 ms | 33.8 MB/s | 96.0 MiB | — | **24.03x faster** |  |

## Suite: `cli_tabular`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `csv_count_50k` | stury | 4.01 ms | 3.91 ms | 4.12 ms | 909.9 MB/s | 15.4 MiB | — | 1.00x | ok |
|  | stury-1t | 3.34 ms | 3.29 ms | 3.51 ms | 1.09 GB/s | 11.3 MiB | — | 0.83x |  |
|  | duckdb | 41.47 ms | 41.34 ms | 41.85 ms | 88.1 MB/s | 38.4 MiB | — | **10.33x faster** |  |
|  | qsv | 13.20 ms | 13.15 ms | 13.40 ms | 276.7 MB/s | 17.7 MiB | — | **3.29x faster** |  |
|  | mlr | 32.91 ms | 30.98 ms | 34.21 ms | 111.0 MB/s | 83.6 MiB | — | **8.20x faster** |  |
| `csv_groupby_sum_50k` | stury | 4.33 ms | 4.33 ms | 4.35 ms | 844.3 MB/s | 14.5 MiB | — | 1.00x | ok |
|  | stury-1t | 4.35 ms | 4.18 ms | 4.36 ms | 839.6 MB/s | 12.3 MiB | — | 1.01x |  |
|  | duckdb | 41.51 ms | 41.44 ms | 42.11 ms | 88.0 MB/s | 41.6 MiB | — | **9.59x faster** |  |
|  | mlr | 32.15 ms | 31.89 ms | 32.80 ms | 113.6 MB/s | 91.1 MiB | — | **7.43x faster** |  |
| `parquet_groupby_sum_50k` | stury | 2.61 ms | 2.61 ms | 2.68 ms | 689.2 MB/s | 8.4 MiB | — | 1.00x | ok |
|  | stury-1t | 2.34 ms | 2.28 ms | 2.39 ms | 769.7 MB/s | 8.3 MiB | — | 0.90x |  |
|  | duckdb | 19.89 ms | 19.52 ms | 19.95 ms | 90.5 MB/s | 32.8 MiB | — | **7.62x faster** |  |
| `parquet_join_dim` | stury | 2.95 ms | 2.92 ms | 3.02 ms | 610.8 MB/s | 9.8 MiB | — | 1.00x | ok |
|  | duckdb | 21.21 ms | 21.16 ms | 21.60 ms | 84.8 MB/s | 40.3 MiB | — | **7.20x faster** |  |
| `parquet_window_top10` | stury | 4.72 ms | 4.61 ms | 4.76 ms | 380.9 MB/s | 16.7 MiB | — | 1.00x | ok |
|  | duckdb | 20.65 ms | 20.19 ms | 20.66 ms | 87.1 MB/s | 35.7 MiB | — | **4.37x faster** |  |
| `tsv_filter_count_50k` | stury | 4.21 ms | 3.88 ms | 4.36 ms | 867.4 MB/s | 15.8 MiB | — | 1.00x | ok |
|  | duckdb | 38.61 ms | 38.05 ms | 38.64 ms | 94.6 MB/s | 36.2 MiB | — | **9.17x faster** |  |
|  | mlr | 50.28 ms | 49.92 ms | 50.62 ms | 72.7 MB/s | 120.2 MiB | — | **11.94x faster** |  |
| `csv_groupby_sum_500k` | stury | 7.86 ms | 7.70 ms | 8.17 ms | 4.78 GB/s | 100.4 MiB | — | 1.00x | ok |
|  | stury-1t | 21.53 ms | 21.30 ms | 21.59 ms | 1.74 GB/s | 12.2 MiB | — | 2.74x |  |
|  | duckdb | 51.84 ms | 51.59 ms | 52.18 ms | 724.0 MB/s | 78.2 MiB | — | **6.60x faster** |  |
|  | mlr | 225.83 ms | 224.73 ms | 227.43 ms | 166.2 MB/s | 454.0 MiB | — | **28.75x faster** |  |
| `parquet_groupby_sum_500k` | stury | 3.47 ms | 3.40 ms | 3.49 ms | 5.30 GB/s | 13.7 MiB | — | 1.00x | ok |
|  | stury-1t | 4.90 ms | 4.88 ms | 4.92 ms | 3.75 GB/s | 8.8 MiB | — | 1.41x |  |
|  | duckdb | 20.69 ms | 20.56 ms | 21.26 ms | 888.1 MB/s | 44.2 MiB | — | **5.96x faster** |  |
| `parquet_join_500k` | stury | 4.11 ms | 4.05 ms | 4.38 ms | 4.47 GB/s | 15.3 MiB | — | 1.00x | ok |
|  | duckdb | 22.10 ms | 21.90 ms | 22.13 ms | 831.2 MB/s | 48.8 MiB | — | **5.38x faster** |  |
| `parquet_nested_query` | stury | 2.56 ms | 2.48 ms | 2.66 ms | 50.3 MB/s | 8.4 MiB | — | 1.00x | ok |
|  | duckdb | 19.24 ms | 19.09 ms | 19.33 ms | 6.7 MB/s | 28.9 MiB | — | **7.51x faster** |  |
| `orc_groupby_50k` | stury | 2.63 ms | 2.62 ms | 2.67 ms | 632.3 MB/s | 9.6 MiB | — | 1.00x | ok |
| `avro_groupby_50k` | stury | 5.17 ms | 5.09 ms | 5.26 ms | 648.4 MB/s | 8.7 MiB | — | 1.00x | ok |
| `sqlite_groupby_50k` | stury | 3.34 ms | 3.17 ms | 3.66 ms | 999.3 MB/s | 13.7 MiB | — | 1.00x | ok |
|  | sqlite3 | 10.94 ms | 10.67 ms | 11.03 ms | 305.1 MB/s | 7.6 MiB | — | **3.28x faster** |  |
| `logfmt_5xx_20k` | stury | 5.53 ms | 5.18 ms | 5.81 ms | 433.4 MB/s | 7.7 MiB | — | 1.00x | ok |

## Suite: `cli_markup_config`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `yaml_query_count` | stury | 2.61 ms | 2.46 ms | 2.73 ms | 71.1 MB/s | 6.3 MiB | — | 1.00x | ok |
|  | yq | 14.61 ms | 14.10 ms | 17.71 ms | 12.7 MB/s | 30.7 MiB | — | **5.60x faster** |  |
| `toml_validate_1500` | stury | 2.30 ms | 2.25 ms | 2.40 ms | 72.8 MB/s | 4.1 MiB | — | 1.00x | ok |
|  | taplo | 19.44 ms | 19.37 ms | 21.08 ms | 8.6 MB/s | 20.1 MiB | — | **8.44x faster** |  |
| `toml_extract_scalar` | stury | 2.60 ms | 2.41 ms | 2.71 ms | 64.4 MB/s | 6.1 MiB | — | 1.00x | ok |
|  | yq | 3.053 s | 3.031 s | 3.066 s | 0.1 MB/s | 46.6 MiB | — | **1173.06x faster** |  |
|  | dasel | 9.10 ms | 8.96 ms | 11.81 ms | 18.4 MB/s | 16.4 MiB | — | **3.50x faster** |  |
| `xml_xpath_count_6000` | stury | 2.99 ms | 2.78 ms | 3.11 ms | 240.1 MB/s | 6.5 MiB | — | 1.00x | ok |
|  | xmlstarlet | 6.24 ms | 6.09 ms | 6.33 ms | 115.1 MB/s | 11.2 MiB | — | **2.09x faster** |  |
|  | xmllint | 5.30 ms | 5.26 ms | 5.31 ms | 135.5 MB/s | 9.9 MiB | — | **1.77x faster** |  |
| `html_css_titles_3000` | stury | 3.87 ms | 3.87 ms | 3.95 ms | 150.2 MB/s | 8.8 MiB | — | 1.00x | ok |
|  | htmlq | 14.06 ms | 14.02 ms | 14.07 ms | 41.4 MB/s | 17.0 MiB | — | **3.63x faster** |  |
| `markdown_headings_500` | stury | 2.11 ms | 2.08 ms | 2.21 ms | 37.3 MB/s | 5.4 MiB | — | 1.00x | ok |
| `markdown_to_html_500` | stury | 3.10 ms | 3.01 ms | 3.21 ms | 25.4 MB/s | 5.5 MiB | — | 1.00x | ok |
|  | pandoc | 137.95 ms | 137.51 ms | 139.35 ms | 0.6 MB/s | 129.6 MiB | — | **44.45x faster** |  |
| `textproto_extract_1500` | stury | 2.26 ms | 2.21 ms | 2.39 ms | 82.6 MB/s | 6.8 MiB | — | 1.00x | ok |

## Suite: `cli_binary`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `protobuf_decode_4000` | stury | 6.43 ms | 6.41 ms | 6.43 ms | 36.8 MB/s | 11.2 MiB | — | 1.00x | ok |
|  | protoc | 35.46 ms | 35.10 ms | 35.93 ms | 6.7 MB/s | 12.8 MiB | — | **5.51x faster** |  |

## Suite: `cli_regex_log`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `log_5xx_regex_count` | stury | 2.65 ms | 2.26 ms | 3.04 ms | 1.26 GB/s | 4.9 MiB | — | 1.00x | ok |
|  | rg | 3.57 ms | 3.05 ms | 3.62 ms | 930.3 MB/s | 5.4 MiB | — | **1.35x faster** |  |
| `log_peg_extract_35k` | stury | 3.93 ms | 3.84 ms | 3.97 ms | 844.4 MB/s | 12.1 MiB | — | 1.00x | ok |

## Suite: `cli_edit_diff`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `edit_yaml_scalar` | stury | 2.43 ms | 2.35 ms | 2.48 ms | 20.1 MB/s | 5.2 MiB | — | 1.00x | ok |
|  | yq | 10.69 ms | 10.61 ms | 10.70 ms | 4.6 MB/s | 25.8 MiB | — | **4.39x faster** |  |
| `edit_json_scalar` | stury | 1.76 ms | 1.72 ms | 1.79 ms | 21.2 MB/s | 4.0 MiB | — | 1.00x | ok |
|  | jq | 3.49 ms | 3.43 ms | 3.50 ms | 10.7 MB/s | 3.4 MiB | — | **1.98x faster** |  |

## Suite: `cli_db`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `db_cli_sql_sum_5k` | stury | 2.38 ms | 2.28 ms | 2.46 ms | 381.7 MB/s | 8.0 MiB | — | 1.00x | ok |
|  | sqlite3 | 3.67 ms | 3.45 ms | 3.78 ms | 247.8 MB/s | 3.5 MiB | — | **1.54x faster** |  |

*Note on `toml_extract_scalar`: `yq -p toml` takes ~3.05 s on the 164 KB `config.toml` fixture due to yq's TOML parser; `dasel` (9.10 ms, 3.50×) is the faster external peer in that row.*

#### Steady-state scaling delta (`50k -> 500k` rows, `+450k` incremental)

Comparing 50k and 500k medians isolates steady-state per-row execution cost from CLI startup overhead (`Δt = t_500k - t_50k`):

| Workload | Tool | 50k Median | 500k Median | Incremental `Δt` (+450k rows) | Incremental Throughput |
| --- | --- | ---: | ---: | ---: | ---: |
| `csv_groupby_sum` (~3.6 → 36 MiB) | stury | 4.33 ms | 7.86 ms | **+3.53 ms** | **127.5M rows/s** |
|  | stury-1t | 4.35 ms | 21.53 ms | +17.18 ms | 26.2M rows/s |
|  | duckdb | 41.51 ms | 51.84 ms | +10.33 ms | 43.6M rows/s |
|  | mlr | 32.15 ms | 225.83 ms | +193.68 ms | 2.3M rows/s |
| `parquet_groupby_sum` (~1.8 → 17.5 MiB) | stury | 2.61 ms | 3.47 ms | **+0.86 ms** | **524.9M rows/s** |
|  | stury-1t | 2.34 ms | 4.90 ms | +2.56 ms | 175.5M rows/s |
|  | duckdb | 19.89 ms | 20.69 ms | +0.80 ms | 565.9M rows/s |
| `parquet_join` (`50k` / `500k × 8`) | stury | 2.95 ms | 4.11 ms | **+1.16 ms** | **386.7M rows/s** |
|  | duckdb | 21.21 ms | 22.10 ms | +0.89 ms | 505.4M rows/s |

On CSV `GROUP BY`, `stury` leads both end-to-end (6.60×) and in steady-state incremental throughput (2.92×). On `parquet_groupby_sum` (`5.96×` end-to-end) and `parquet_join` (`5.38×` end-to-end), `stury` reaches `524.9M` and `386.7M` incremental rows/s.

#### Large-scale analytical scaling (`2M–10M` rows, reproducible via `stury-bench`)

To verify steady-state scaling beyond the default `500k` CI fixtures, `stury-bench` includes an opt-in scaling suite (`stury-bench fixtures --scale && stury-bench cli --suite cli_scale`, 5 interleaved rounds, exact int/string + `1e-6` relative float parity, `wait4` peak RSS). Reference numbers on Apple M5 Max against `duckdb 2.0.1` on randomized `2M`-row CSV (`31.8 MiB`) and `10M`-row Snappy Parquet (`168.9 MiB`, covering dictionary-encoded 6-value string keys, 500k integer keys, and 500k plain-encoded string keys; ratios vary with file layout and compression):

| Workload | `stury` | `duckdb 2.0.1` | Peak RSS (`stury` / `duckdb`) | Result |
| --- | ---: | ---: | ---: | --- |
| `pq_groupby_10m` (10M Parquet rows) | **7.6 ms** | 28.0 ms | 24.9 / 91.3 MiB | **3.69× faster** (`stury`) |
| `csv_groupby_2m` (2M CSV rows) | **9.8 ms** | 55.6 ms | 89.5 / 73.3 MiB | **5.69× faster** (`stury`) |
| `pq_join_500k_int_10m` (500k × 10M, random integer key) | **21.9 ms** | 39.2 ms | 93.3 / 210.2 MiB | **1.79× faster** (`stury`) |
| `pq_join_dim6_str_10m` (6-row dim × 10M, dict string key) | **10.8 ms** | 32.3 ms | 27.0 / 109.6 MiB | **3.01× faster** (`stury`) |
| `pq_join_500k_str_10m` (500k × 10M, plain string key) | **45.5 ms** | 71.1 ms | 186.0 / 298.3 MiB | **1.56× faster** (`stury`) |

With zero-copy Parquet dictionary-code joins (`DictProbeCache`), `stury` stays ahead of `duckdb 2.0.1` across all five 2M–10M workloads (`1.56×–5.69×` faster, with `1.6×–4.1×` lower RSS on the Parquet queries).

---

## Library scorecard

All 73 library cases verified `ok` output parity (3 rounds per case, hardware retired instructions enabled). Note: on `markdown_parse_500`, `stury` builds a full `TreeTape` DOM (`259.8 us`, 1.63× faster than `comrak`) whereas `pulldown-cmark` (`188.6 us`) emits streaming events without building a DOM; on apples-to-apples streaming events (`markdown_stream_500`), `stury` runs in `147.7 us` (1.26× faster than `pulldown-cmark`).

## Suite: `json`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `validate_logs` | stury | 360.7 us | 356.9 us | 361.8 us | 4.08 GB/s | 7.6 MiB | 8.81M | 1.00x | ok |
|  | yyjson | 701.8 us | 699.5 us | 705.0 us | 2.10 GB/s | 12.0 MiB | 15.97M | **1.95x faster** |  |
|  | simd-json | 851.6 us | 849.4 us | 855.5 us | 1.73 GB/s | 19.8 MiB | 26.30M | **2.36x faster** |  |
|  | sonic-rs | 1.44 ms | 1.43 ms | 1.44 ms | 1.02 GB/s | 19.9 MiB | 18.71M | **3.99x faster** |  |
|  | serde_json | 1.31 ms | 1.31 ms | 1.32 ms | 1.12 GB/s | 20.0 MiB | 21.28M | **3.64x faster** |  |
| `dom_build_logs` | stury | 402.0 us | 400.4 us | 403.5 us | 3.66 GB/s | 20.1 MiB | 12.38M | 1.00x | ok |
|  | yyjson | 707.8 us | 700.5 us | 725.1 us | 2.08 GB/s | 20.1 MiB | 15.97M | **1.76x faster** |  |
|  | simd-json | 849.0 us | 847.3 us | 852.6 us | 1.73 GB/s | 20.1 MiB | 26.30M | **2.11x faster** |  |
|  | sonic-rs | 587.6 us | 587.5 us | 590.5 us | 2.51 GB/s | 21.9 MiB | 18.59M | **1.46x faster** |  |
|  | serde_json | 4.43 ms | 4.42 ms | 4.46 ms | 332.6 MB/s | 30.0 MiB | 114.45M | **11.02x faster** |  |
| `validate_twitter` | stury | 84.8 us | 83.7 us | 85.4 us | 7.45 GB/s | 30.0 MiB | 2.17M | 1.00x | ok |
|  | yyjson | 130.2 us | 129.3 us | 130.6 us | 4.85 GB/s | 30.0 MiB | 3.55M | **1.54x faster** |  |
|  | simd-json | 193.6 us | 192.1 us | 193.6 us | 3.26 GB/s | 30.1 MiB | 5.41M | **2.28x faster** |  |
|  | sonic-rs | 288.4 us | 287.3 us | 291.1 us | 2.19 GB/s | 30.1 MiB | 4.21M | **3.40x faster** |  |
|  | serde_json | 246.4 us | 245.5 us | 250.0 us | 2.56 GB/s | 30.1 MiB | 5.07M | **2.91x faster** |  |
| `dom_build_twitter` | stury | 91.8 us | 91.5 us | 92.2 us | 6.88 GB/s | 30.1 MiB | 2.70M | 1.00x | ok |
|  | yyjson | 129.6 us | 129.1 us | 129.8 us | 4.87 GB/s | 30.1 MiB | 3.55M | **1.41x faster** |  |
|  | simd-json | 193.6 us | 193.2 us | 193.7 us | 3.26 GB/s | 30.1 MiB | 5.41M | **2.11x faster** |  |
|  | sonic-rs | 200.7 us | 198.6 us | 200.9 us | 3.15 GB/s | 30.1 MiB | 5.46M | **2.19x faster** |  |
|  | serde_json | 955.2 us | 948.4 us | 976.1 us | 661.2 MB/s | 31.6 MiB | 21.96M | **10.40x faster** |  |
| `validate_citm_catalog` | stury | 166.0 us | 163.9 us | 168.2 us | 10.40 GB/s | 31.6 MiB | 5.06M | 1.00x | ok |
|  | yyjson | 326.4 us | 326.2 us | 327.3 us | 5.29 GB/s | 31.6 MiB | 9.94M | **1.97x faster** |  |
|  | simd-json | 459.3 us | 457.2 us | 459.9 us | 3.76 GB/s | 31.9 MiB | 13.62M | **2.77x faster** |  |
|  | sonic-rs | 595.6 us | 592.4 us | 605.5 us | 2.90 GB/s | 31.9 MiB | 10.52M | **3.59x faster** |  |
|  | serde_json | 665.3 us | 663.1 us | 667.5 us | 2.60 GB/s | 31.9 MiB | 19.51M | **4.01x faster** |  |
| `dom_build_citm_catalog` | stury | 193.5 us | 192.5 us | 193.5 us | 8.92 GB/s | 31.9 MiB | 7.03M | 1.00x | ok |
|  | yyjson | 327.4 us | 325.0 us | 328.9 us | 5.28 GB/s | 31.9 MiB | 9.94M | **1.69x faster** |  |
|  | simd-json | 456.6 us | 456.6 us | 458.9 us | 3.78 GB/s | 31.9 MiB | 13.62M | **2.36x faster** |  |
|  | sonic-rs | 466.4 us | 466.3 us | 466.7 us | 3.70 GB/s | 32.0 MiB | 12.41M | **2.41x faster** |  |
|  | serde_json | 1.72 ms | 1.71 ms | 1.74 ms | 1.00 GB/s | 34.3 MiB | 47.78M | **8.91x faster** |  |
| `validate_canada` | stury | 203.7 us | 203.0 us | 203.8 us | 11.05 GB/s | 34.3 MiB | 6.15M | 1.00x | ok |
|  | yyjson | 1.02 ms | 1.02 ms | 1.02 ms | 2.21 GB/s | 36.4 MiB | 32.28M | **5.00x faster** |  |
|  | simd-json | 1.76 ms | 1.75 ms | 1.76 ms | 1.28 GB/s | 43.0 MiB | 41.79M | **8.63x faster** |  |
|  | sonic-rs | 1.19 ms | 1.18 ms | 1.20 ms | 1.90 GB/s | 43.0 MiB | 24.16M | **5.83x faster** |  |
|  | serde_json | 962.2 us | 956.1 us | 970.8 us | 2.34 GB/s | 43.0 MiB | 27.37M | **4.72x faster** |  |
| `dom_build_canada` | stury | 417.8 us | 416.5 us | 418.6 us | 5.39 GB/s | 44.6 MiB | 13.75M | 1.00x | ok |
|  | yyjson | 1.02 ms | 1.02 ms | 1.02 ms | 2.21 GB/s | 44.6 MiB | 32.28M | **2.44x faster** |  |
|  | simd-json | 1.77 ms | 1.77 ms | 1.78 ms | 1.27 GB/s | 44.9 MiB | 41.78M | **4.24x faster** |  |
|  | sonic-rs | 1.15 ms | 1.14 ms | 1.16 ms | 1.96 GB/s | 45.3 MiB | 36.09M | **2.75x faster** |  |
|  | serde_json | 4.86 ms | 4.85 ms | 4.86 ms | 463.6 MB/s | 52.0 MiB | 107.93M | **11.62x faster** |  |
| `typed_decode_logs` | stury | 1.28 ms | 1.28 ms | 1.29 ms | 1.15 GB/s | 52.0 MiB | 32.86M | 1.00x | ok |
|  | stury-serde-bridge | 1.73 ms | 1.73 ms | 1.74 ms | 849.7 MB/s | 52.0 MiB | 42.28M | 1.35x |  |
|  | sonic-rs | 1.65 ms | 1.64 ms | 1.66 ms | 892.6 MB/s | 52.0 MiB | 44.26M | **1.29x faster** |  |
|  | serde_json | 2.37 ms | 2.37 ms | 2.39 ms | 620.9 MB/s | 52.0 MiB | 58.38M | **1.85x faster** |  |
| `ndjson_validate_20k` | stury-1t | 648.6 us | 637.4 us | 652.5 us | 4.19 GB/s | 52.0 MiB | 14.69M | 6.09x | ok |
|  | stury | 106.5 us | 82.1 us | 107.3 us | 25.54 GB/s | 52.0 MiB | 15.21M | 1.00x |  |
|  | sonic-rs | 3.24 ms | 3.23 ms | 3.28 ms | 839.1 MB/s | 52.0 MiB | 60.95M | **30.43x faster** |  |
|  | serde_json | 3.06 ms | 3.03 ms | 3.09 ms | 890.2 MB/s | 52.0 MiB | 57.13M | **28.69x faster** |  |
| `ndjson_columnar_sum` | stury | 1.53 ms | 1.51 ms | 1.54 ms | 1.78 GB/s | 52.0 MiB | 50.44M | 1.00x | ok |
|  | sonic-rs | 3.07 ms | 3.07 ms | 3.07 ms | 886.3 MB/s | 52.0 MiB | 64.55M | **2.01x faster** |  |
|  | serde_json | 3.50 ms | 3.49 ms | 3.51 ms | 776.2 MB/s | 52.0 MiB | 80.09M | **2.30x faster** |  |
| `json_jcs_canonicalize_logs` | stury (1429.0 KiB) | 4.05 ms | 4.00 ms | 4.07 ms | 363.8 MB/s | 52.0 MiB | 91.78M | 1.00x | ok |
| `json_partial_stream` | stury | 3.15 ms | 3.09 ms | 3.27 ms | 467.8 MB/s | 52.0 MiB | 75.88M | 1.00x | ok |

## Suite: `tabular`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `csv_scan_50k` | stury-1t | 991.4 us | 981.7 us | 992.3 us | 3.68 GB/s | 52.0 MiB | 23.81M | 1.55x | ok |
|  | stury | 639.3 us | 632.3 us | 642.2 us | 5.71 GB/s | 52.0 MiB | 24.82M | 1.00x |  |
|  | csv | 3.14 ms | 3.14 ms | 3.15 ms | 1.16 GB/s | 52.0 MiB | 67.15M | **4.92x faster** |  |
| `tsv_scan_50k` | stury-1t | 984.3 us | 964.3 us | 993.8 us | 3.71 GB/s | 52.0 MiB | 23.46M | 1.58x | ok |
|  | stury | 624.2 us | 623.4 us | 625.5 us | 5.85 GB/s | 52.0 MiB | 24.56M | 1.00x |  |
|  | csv | 3.01 ms | 2.98 ms | 3.06 ms | 1.21 GB/s | 52.0 MiB | 67.15M | **4.83x faster** |  |
| `parquet_read_50k` | stury-1t | 1.11 ms | 1.10 ms | 1.14 ms | 1.61 GB/s | 53.3 MiB | 22.93M | 1.03x | ok |
|  | stury | 1.08 ms | 1.06 ms | 1.10 ms | 1.67 GB/s | 53.3 MiB | 22.93M | 1.00x |  |
|  | parquet-rs | 2.31 ms | 2.25 ms | 2.32 ms | 778.7 MB/s | 55.1 MiB | 30.94M | **2.14x faster** |  |
| `arrow_ipc_read_50k` | stury | 158.5 us | 157.9 us | 158.6 us | 25.79 GB/s | 63.2 MiB | 4.11M | 1.00x | ok |
|  | arrow-ipc | 293.9 us | 286.5 us | 294.4 us | 13.90 GB/s | 63.4 MiB | 7.90M | **1.85x faster** |  |
| `sql_groupby_parquet` | stury-1t | 2.06 ms | 2.04 ms | 2.07 ms | 875.2 MB/s | 63.8 MiB | 49.27M | 1.01x | ok |
|  | stury | 2.04 ms | 2.03 ms | 2.05 ms | 881.4 MB/s | 63.8 MiB | 49.27M | 1.00x |  |
| `sql_join_parquet` | stury-1t | 484.0 us | 483.4 us | 487.3 us | 3.72 GB/s | 64.3 MiB | 13.28M | 1.01x | ok |
|  | stury | 481.5 us | 480.3 us | 482.2 us | 3.74 GB/s | 64.4 MiB | 13.27M | 1.00x |  |
| `sql_window_parquet` | stury-1t | 2.04 ms | 2.03 ms | 2.06 ms | 881.5 MB/s | 67.0 MiB | 46.93M | 1.16x | ok |
|  | stury | 1.75 ms | 1.72 ms | 1.76 ms | 1.03 GB/s | 67.8 MiB | 47.60M | 1.00x |  |
| `parquet_nested_read_10k` | stury-1t | 235.9 us | 235.2 us | 239.2 us | 545.9 MB/s | 68.2 MiB | 6.10M | 0.99x | ok |
|  | stury | 238.3 us | 238.3 us | 240.8 us | 540.4 MB/s | 68.2 MiB | 6.09M | 1.00x |  |
|  | parquet-rs | 554.2 us | 542.8 us | 563.5 us | 232.4 MB/s | 68.5 MiB | 10.40M | **2.33x faster** |  |
| `parquet_nested_write_10k` | stury-parquet (125.8 KiB) | 361.8 us | 358.9 us | 365.7 us | 356.0 MB/s | 68.9 MiB | 7.76M | 1.00x | ok |
|  | parquet-rs (111.4 KiB) | 1.14 ms | 1.13 ms | 1.16 ms | 112.8 MB/s | 69.6 MiB | 24.58M | **3.16x faster** |  |
| `arrow_complex_roundtrip_10k` | stury | 3.00 ms | 2.97 ms | 3.02 ms | 298.8 MB/s | 70.5 MiB | 76.91M | 1.00x | ok |
| `avro_scan_50k` | stury | 2.72 ms | 2.63 ms | 2.74 ms | 1.23 GB/s | 71.0 MiB | 59.04M | 1.00x | ok |
|  | apache-avro | 6.13 ms | 6.06 ms | 6.15 ms | 547.3 MB/s | 71.3 MiB | 163.53M | **2.25x faster** |  |
| `orc_scan_50k` | stury-1t | 140.7 us | 140.0 us | 141.2 us | 11.83 GB/s | 71.4 MiB | 3.90M | 1.02x | ok |
|  | stury | 138.6 us | 137.3 us | 141.1 us | 12.01 GB/s | 71.4 MiB | 3.90M | 1.00x |  |
|  | orc-rust | 221.8 us | 219.1 us | 222.9 us | 7.51 GB/s | 71.7 MiB | 7.63M | **1.60x faster** |  |
| `sqlite_scan_50k` | stury-1t | 1.32 ms | 1.32 ms | 1.33 ms | 2.53 GB/s | 72.4 MiB | 37.55M | 6.36x | ok |
|  | stury | 207.7 us | 185.9 us | 225.7 us | 16.07 GB/s | 73.0 MiB | 38.58M | 1.00x |  |
|  | rusqlite | 2.35 ms | 2.34 ms | 2.35 ms | 1.42 GB/s | 75.9 MiB | 65.46M | **11.32x faster** |  |
| `logfmt_table_20k` | stury | 1.87 ms | 1.86 ms | 1.88 ms | 1.28 GB/s | 77.5 MiB | 54.43M | 1.00x | ok |
|  | stury-stream | 2.17 ms | 2.16 ms | 2.20 ms | 1.11 GB/s | 77.6 MiB | 45.51M | 1.16x |  |
|  | tpt-logfmt-parse | 2.20 ms | 2.19 ms | 2.21 ms | 1.09 GB/s | 77.6 MiB | 54.67M | **1.18x faster** |  |
|  | logfmt | 8.44 ms | 8.35 ms | 8.61 ms | 284.0 MB/s | 77.6 MiB | 269.15M | **4.52x faster** |  |
| `sql_shared_cte_50k` | stury | 672.8 us | 668.4 us | 721.2 us | 1.79 GB/s | 81.0 MiB | 18.36M | 1.00x | ok |
| `sql_asof_join_50k` | stury | 1.30 ms | 1.29 ms | 1.31 ms | 1.86 GB/s | 83.0 MiB | 32.80M | 1.00x | ok |
| `sql_agg_stats_quantile_50k` | stury | 1.64 ms | 1.62 ms | 1.65 ms | 735.9 MB/s | 83.1 MiB | 49.47M | 1.00x | ok |

## Suite: `markup_config`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `yaml_parse_1500` | stury | 206.4 us | 203.1 us | 206.6 us | 899.9 MB/s | 83.1 MiB | 5.69M | 1.00x | ok |
|  | saphyr | 2.59 ms | 2.58 ms | 2.59 ms | 71.8 MB/s | 85.5 MiB | 59.57M | **12.53x faster** |  |
|  | serde_yaml_ng | 3.29 ms | 3.25 ms | 3.34 ms | 56.4 MB/s | 88.0 MiB | 92.21M | **15.95x faster** |  |
| `toml_parse_1500` | stury | 147.7 us | 146.5 us | 150.2 us | 1.14 GB/s | 88.0 MiB | 4.89M | 1.00x | ok |
|  | toml | 2.55 ms | 2.53 ms | 2.55 ms | 65.8 MB/s | 92.3 MiB | 53.94M | **17.26x faster** |  |
| `xml_parse_6000` | stury | 496.2 us | 490.8 us | 499.5 us | 1.45 GB/s | 92.4 MiB | 18.57M | 1.00x | ok |
|  | roxmltree | 1.47 ms | 1.46 ms | 1.47 ms | 487.4 MB/s | 92.4 MiB | 44.95M | **2.97x faster** |  |
|  | quick-xml | 1.13 ms | 1.11 ms | 1.14 ms | 637.5 MB/s | 92.5 MiB | 25.93M | **2.27x faster** |  |
| `html_parse_3000` | stury | 1.12 ms | 1.12 ms | 1.14 ms | 520.0 MB/s | 92.7 MiB | 36.86M | 1.00x | ok |
| `hcl_validate_1000` | stury | 113.8 us | 112.1 us | 114.0 us | 1.17 GB/s | 92.8 MiB | 3.49M | 1.00x | ok |
| `ini_validate_1500` | stury | 470.4 us | 468.5 us | 474.2 us | 262.0 MB/s | 93.1 MiB | 14.79M | 1.00x | ok |
| `dotenv_validate_3000` | stury | 257.5 us | 248.2 us | 258.9 us | 760.3 MB/s | 93.1 MiB | 7.17M | 1.00x | ok |
| `properties_validate_3000` | stury | 375.7 us | 371.6 us | 377.3 us | 544.6 MB/s | 93.1 MiB | 10.18M | 1.00x | ok |
| `lua_validate_1200` | stury | 1.27 ms | 1.26 ms | 1.27 ms | 91.6 MB/s | 94.2 MiB | 38.15M | 1.00x | ok |
| `jsonc_validate_1200` | stury | 108.4 us | 105.5 us | 108.9 us | 1.40 GB/s | 94.2 MiB | 2.33M | 1.00x | ok |
| `json5_validate_1200` | stury | 101.4 us | 100.9 us | 102.6 us | 1.10 GB/s | 94.2 MiB | 2.76M | 1.00x | ok |
| `html_rewrite_stream_500` | stury (99.7 KiB) | 349.8 us | 348.7 us | 355.8 us | 241.8 MB/s | 94.3 MiB | 7.36M | 1.00x | ok |
|  | lol_html (99.7 KiB) | 427.9 us | 427.0 us | 428.8 us | 197.7 MB/s | 94.5 MiB | 9.94M | **1.22x faster** |  |
| `typed_model_yaml_1500` | stury | 667.2 us | 666.7 us | 673.1 us | 278.4 MB/s | 94.5 MiB | 18.24M | 1.00x | ok |
|  | serde_yaml_ng | 2.62 ms | 2.62 ms | 2.63 ms | 70.9 MB/s | 94.5 MiB | 75.14M | **3.93x faster** |  |
| `markdown_parse_500` | stury | 259.8 us | 258.8 us | 262.2 us | 303.1 MB/s | 94.7 MiB | 7.19M | 1.00x | ok |
|  | comrak | 423.1 us | 418.4 us | 424.4 us | 186.1 MB/s | 95.1 MiB | 11.90M | **1.63x faster** |  |
|  | pulldown-cmark | 188.6 us | 187.7 us | 190.1 us | 417.5 MB/s | 95.2 MiB | 5.09M | 0.73x (peer faster) |  |
| `markdown_stream_500` | stury | 147.7 us | 146.4 us | 150.0 us | 533.1 MB/s | 95.2 MiB | 3.92M | 1.00x | ok |
|  | pulldown-cmark | 186.4 us | 185.8 us | 187.7 us | 422.5 MB/s | 95.2 MiB | 5.09M | **1.26x faster** |  |
| `textproto_parse_1500` | stury | 355.1 us | 353.4 us | 358.3 us | 527.1 MB/s | 95.6 MiB | 9.97M | 1.00x | ok |
|  | prost-reflect | 877.1 us | 872.5 us | 878.1 us | 213.4 MB/s | 96.8 MiB | 23.43M | **2.47x faster** |  |

## Suite: `binary_sheet`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `cbor_decode_4000` | stury | 322.1 us | 320.5 us | 324.4 us | 1.70 GB/s | 96.8 MiB | 10.55M | 1.00x | ok |
|  | ciborium | 2.82 ms | 2.81 ms | 2.83 ms | 193.5 MB/s | 101.8 MiB | 69.51M | **8.76x faster** |  |
| `msgpack_decode_4000` | stury | 246.6 us | 245.2 us | 246.7 us | 2.23 GB/s | 101.8 MiB | 8.77M | 1.00x | ok |
|  | rmp-serde | 1.83 ms | 1.80 ms | 1.86 ms | 301.1 MB/s | 101.9 MiB | 46.91M | **7.42x faster** |  |
| `xlsx_read_4000` | stury | 1.47 ms | 1.45 ms | 1.48 ms | 129.8 MB/s | 102.1 MiB | 35.16M | 1.00x | ok |
|  | calamine | 5.99 ms | 5.94 ms | 6.08 ms | 31.9 MB/s | 102.4 MiB | 145.64M | **4.07x faster** |  |
| `ods_read_4000` | stury | 4.05 ms | 4.03 ms | 4.11 ms | 40.0 MB/s | 105.7 MiB | 109.27M | 1.00x | ok |
|  | calamine | 6.64 ms | 6.53 ms | 6.67 ms | 24.4 MB/s | 105.8 MiB | 156.66M | **1.64x faster** |  |
| `protobuf_wire_4000` | stury | 820.5 us | 817.8 us | 823.9 us | 288.6 MB/s | 105.9 MiB | 23.28M | 1.00x | ok |
|  | prost-reflect | 1.04 ms | 1.03 ms | 1.04 ms | 228.0 MB/s | 107.8 MiB | 30.82M | **1.27x faster** |  |

## Suite: `compression`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `io_bz2_xz_decompress` | stury-bz2 (12.7 KiB) | 1.19 ms | 1.16 ms | 1.19 ms | 156.0 MB/s | 107.8 MiB | 20.96M | 1.00x | ok |
|  | stury-xz (11.9 KiB) | 1.12 ms | 1.05 ms | 1.14 ms | 165.7 MB/s | 107.9 MiB | 14.08M | 0.94x |  |
|  | stury-gzip (20.3 KiB) | 225.2 us | 224.3 us | 226.6 us | 824.7 MB/s | 107.9 MiB | 2.00M | 0.19x |  |
|  | stury-zstd (39.3 KiB) | 245.7 us | 244.1 us | 245.9 us | 756.1 MB/s | 108.0 MiB | 2.84M | 0.21x |  |
|  | stury-lz4 (52.4 KiB) | 207.4 us | 207.4 us | 208.2 us | 895.5 MB/s | 108.0 MiB | 1.98M | 0.17x |  |
| `io_compress_roundtrip` | stury-gzip (20.3 KiB) | 1.12 ms | 1.12 ms | 1.13 ms | 165.2 MB/s | 108.0 MiB | 15.89M | 1.00x | ok |
|  | stury-zstd (18.6 KiB) | 349.8 us | 345.8 us | 350.5 us | 531.0 MB/s | 108.1 MiB | 5.17M | 0.31x |  |
|  | stury-lz4 (52.4 KiB) | 368.0 us | 365.8 us | 372.6 us | 504.8 MB/s | 108.1 MiB | 5.71M | 0.33x |  |

## Suite: `regex_schema`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `log_extract_35k` | stury-peg | 2.78 ms | 2.76 ms | 2.81 ms | 1.19 GB/s | 108.5 MiB | 68.70M | 1.00x | ok |
|  | regex | 7.83 ms | 7.81 ms | 7.92 ms | 424.3 MB/s | 108.5 MiB | 127.20M | **2.81x faster** |  |
| `schema_tier1_4000` | stury | 854.9 us | 836.9 us | 867.0 us | 640.5 MB/s | 110.2 MiB | 27.29M | 1.00x | ok |
|  | boon | 2.56 ms | 2.55 ms | 2.60 ms | 213.8 MB/s | 110.3 MiB | 66.30M | **3.00x faster** |  |
|  | jsonschema | 1.64 ms | 1.63 ms | 1.65 ms | 333.8 MB/s | 110.3 MiB | 42.91M | **1.92x faster** |  |
| `schema_tier2_4000` | stury | 1.14 ms | 1.13 ms | 1.15 ms | 480.9 MB/s | 110.5 MiB | 33.27M | 1.00x | ok |
|  | boon | 2.92 ms | 2.90 ms | 2.93 ms | 187.7 MB/s | 110.6 MiB | 73.87M | **2.56x faster** |  |
|  | jsonschema | 1.79 ms | 1.77 ms | 1.80 ms | 305.6 MB/s | 110.6 MiB | 46.80M | **1.57x faster** |  |
| `schema_validate_draft06` | stury | 878.0 us | 874.9 us | 882.2 us | 623.7 MB/s | 110.8 MiB | 28.54M | 1.00x | ok |
|  | jsonschema | 2.05 ms | 2.03 ms | 2.07 ms | 267.2 MB/s | 110.8 MiB | 51.94M | **2.33x faster** |  |
| `schema_validate_xml_dtd` | stury | 1.10 ms | 1.09 ms | 1.11 ms | 217.0 MB/s | 110.8 MiB | 32.45M | 1.00x | ok |

## Suite: `storage`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `container_write_50k` | stury-sty (927.6 KiB) | 3.35 ms | 3.28 ms | 3.35 ms | 1.09 GB/s | 112.7 MiB | 60.05M | 1.00x | ok |
|  | stury-parquet (1757.6 KiB) | 2.62 ms | 2.53 ms | 2.62 ms | 1.40 GB/s | 112.7 MiB | 50.44M | 0.78x |  |
|  | stury-arrow (3990.4 KiB) | 3.72 ms | 3.70 ms | 3.74 ms | 982.2 MB/s | 143.2 MiB | 89.84M | 1.11x |  |
| `container_full_scan_50k` | stury-sty (926.4 KiB) | 958.8 us | 947.9 us | 970.7 us | 989.4 MB/s | 152.0 MiB | 18.79M | 1.00x | ok |
|  | stury-parquet (1757.6 KiB) | 1.18 ms | 1.16 ms | 1.20 ms | 1.53 GB/s | 153.0 MiB | 22.87M | 1.23x |  |
|  | stury-arrow (3990.4 KiB) | 164.1 us | 163.4 us | 165.2 us | 24.90 GB/s | 155.0 MiB | 4.20M | 0.17x |  |
|  | parquet-rs (1757.6 KiB) | 2.33 ms | 2.30 ms | 2.33 ms | 772.5 MB/s | 155.0 MiB | 30.49M | **2.43x faster** |  |
| `container_selective_prune` | stury-sty | 42.8 us | 42.2 us | 43.0 us | 22.19 GB/s | 155.0 MiB | 652.6K | 1.00x | ok |
|  | stury-parquet | 69.6 us | 69.5 us | 70.0 us | 25.84 GB/s | 155.0 MiB | 1.64M | 1.63x |  |
|  | parquet-rs | 434.7 us | 434.0 us | 436.0 us | 4.14 GB/s | 155.0 MiB | 7.02M | **10.17x faster** |  |
| `db_batch_insert_5k` | stury-dbsty | 2.28 ms | 2.20 ms | 2.30 ms | 399.0 MB/s | 158.8 MiB | 55.23M | 1.00x | ok |
|  | sqlite3-wal | 3.01 ms | 2.98 ms | 3.18 ms | 302.6 MB/s | 159.0 MiB | 54.89M | **1.32x faster** |  |
| `db_point_lookup_1000` | stury-dbsty | 26.2 us | 26.1 us | 26.3 us | — | 215.5 MiB | 869.2K | 1.00x | ok |
|  | sqlite3-wal | 109.0 us | 108.6 us | 109.4 us | — | 215.5 MiB | 2.14M | **4.16x faster** |  |
| `db_sql_scan_sum_5k` | stury-dbsty | 51.2 us | 50.9 us | 51.7 us | 17.77 GB/s | 215.5 MiB | 953.0K | 1.00x | ok |
|  | sqlite3-wal | 86.4 us | 86.2 us | 87.0 us | 10.53 GB/s | 215.5 MiB | 2.05M | **1.69x faster** |  |
| `db_fts_search_5k` | stury-dbsty-bm25f | 31.4 us | 31.0 us | 31.6 us | 28.96 GB/s | 215.5 MiB | 868.6K | 1.00x | ok |
|  | sqlite3-fts5 | 74.3 us | 74.0 us | 74.4 us | 12.25 GB/s | 215.5 MiB | 1.71M | **2.36x faster** |  |

## Suite: `edit_diff`

| Case | Tool | Median | Min | Max | Throughput | Peak RSS | Insns/iter | vs stury | Parity |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `edit_json_cst` | stury | 161.2 us | 159.7 us | 161.6 us | 231.8 MB/s | 215.5 MiB | 5.04M | 1.00x | ok |
| `edit_jsonc_cst` | stury | 123.1 us | 122.8 us | 123.4 us | 305.4 MB/s | 215.5 MiB | 3.91M | 1.00x | ok |
| `edit_yaml_cst` | stury | 316.6 us | 315.0 us | 316.9 us | 154.6 MB/s | 215.5 MiB | 9.25M | 1.00x | ok |
| `edit_toml_cst` | stury | 146.0 us | 146.0 us | 148.2 us | 301.7 MB/s | 215.5 MiB | 4.71M | 1.00x | ok |
| `edit_xml_cst` | stury | 217.1 us | 214.4 us | 217.2 us | 328.3 MB/s | 215.5 MiB | 7.28M | 1.00x | ok |
| `semantic_diff_json_500` | stury | 89.3 us | 88.8 us | 89.8 us | 836.8 MB/s | 215.5 MiB | 2.91M | 1.00x | ok |
| `rfc6902_patch_json_500` | stury | 204.1 us | 204.0 us | 204.1 us | 183.1 MB/s | 215.5 MiB | 6.10M | 1.00x | ok |
| `edit_html_500` | stury | 232.1 us | 231.0 us | 232.4 us | 364.5 MB/s | 215.5 MiB | 6.44M | 1.00x | ok |

---

## Where other tools are faster

Every design makes trade-offs. Here is where peer tools are faster or a better fit:

1. **Heavy multi-table OLAP and out-of-core multi-GB analytics (`duckdb`):** On tracked 500k-row CSV and Parquet CLI queries (`5.38×–6.60×`) and ad-hoc 2M–10M single-join/aggregation benchmarks (`1.56×–5.69×`, including dictionary-encoded and plain string-key Parquet joins), `stury` leads DuckDB with lower peak RSS. For complex multi-way join plans over tens of millions of rows, multi-GB out-of-core analytical pipelines, and rich SQL catalog/extension ecosystems, DuckDB remains purpose-built for that workload.
2. **Lazy `TreeTape` vs eager mutable DOMs (`yyjson`, `simd-json`, `saphyr`, `toml`, `ciborium`, `rmp-serde`):** `stury`'s `TreeTape` stores validated byte spans and decodes floats and escaped strings on demand. That contributes to its edge on `dom_build_*` (1.41×–2.44× vs `yyjson 0.13.0`, 2.11×–4.24× vs `simd-json 0.19`), `validate_*` (1.54×–5.00× vs `yyjson`, 2.28×–8.63× vs `simd-json`), and parse lanes for YAML (`saphyr`, 12.53×), TOML (`toml`, 17.26×), CBOR (`ciborium`, 8.76×), and MessagePack (`rmp-serde`, 7.42×).

   Eager typed decoding benchmarks are apples-to-apples (`#[derive(SturyModel)]` 3.93× vs `serde_yaml_ng`; `#[derive(SturyDecode)]` 1.29× vs `sonic-rs`). Callers that need every float parsed and every string unescaped into a mutable DOM up front (or already own a mutable buffer for `simd-json` in-place parsing) avoid per-access decode work with `yyjson` or `simd-json`.
3. **Generic `serde::Deserialize` (`sonic-rs` vs `stury-serde-bridge`):** `#[derive(SturyDecode)]` beats `sonic-rs` on `typed_decode_logs` (`1.28 ms` vs `1.65 ms`, 1.29× faster). Going through the opt-in generic `serde` bridge (`stury-serde-bridge`, `1.73 ms`), `sonic-rs` (`1.65 ms`) is ~4.8% faster. Prefer `#[derive(SturyDecode)]` for hot Rust struct decoding.
4. **Platform-specific peer edges on CI runners (`parquet-rs 60`, `orc-rust`, `tpt-logfmt-parse`, `pulldown-cmark`, `prost-reflect`, `protoc`, `rg`):**
   - On `windows-2025` CI (`x86_64-v4`), `parquet-rs 60` edges ahead on full-schema `parquet_read_50k` (`2.70 ms` vs `2.76 ms`, `0.98×`) and `prost-reflect` edges ahead on `protobuf_wire_4000` (`1.97 ms` vs `2.15 ms`, `0.92×`), while `stury` leads on Linux x86-64 (`1.19×` / `1.06×`), Linux ARM64 (`1.47×` / `1.96×`), macOS CI (`2.20×` / `1.31×`), Apple M5 Max (`2.14×`), and Windows `container_full_scan_50k` (`stury-parquet` `1.92 ms` vs `parquet-rs 60` `2.17 ms`). `arrow_ipc_read_50k` on Windows is a near-tie (`346.4 µs` vs `346.8 µs`, `1.00×`).
   - Across all four CI runners, `orc-rust` leads `orc_scan_50k` (`0.63×–0.86×` vs `1.60×` on M5 Max), `pulldown-cmark` leads full-DOM `markdown_parse_500` (`0.65×–0.76×`; apples-to-apples streaming `markdown_stream_500` leads `1.19×–1.33×` on every runner), and `tpt-logfmt-parse` leads `logfmt_table_20k` (`0.71×–0.96×` vs `1.18×` on M5 Max; `stury-stream` beats `tpt-logfmt-parse` on Linux x86-64 `3.70 ms` vs `3.76 ms` and macOS CI `3.17 ms` vs `3.43 ms`).
   - On `protobuf_decode_4000`, `protoc` leads on Linux x86-64 (`0.84×`) and Linux ARM64 (`0.91×`), while `stury` leads on macOS CI (`1.73×`), Windows CI (`2.35×`), and Apple M5 Max (`5.51×`).
   - On M5 Max (`1.35×`, `4.9 MiB` vs `5.4 MiB` RSS), Linux x86-64 CI (`1.07×`, `10.6 MiB` vs `10.6 MiB` RSS), macOS CI (`1.14×`, `3.8 MiB` vs `4.1 MiB` RSS), and Windows CI (`4.70×`), `stury` leads `rg` on `log_5xx_regex_count`; on Linux ARM64 CI (`0.92×`, `2.70 ms` vs `2.47 ms`, `9.6 MiB` RSS each), `rg` edges ahead. For recursive directory-wide plain-text grep, `rg` is built specifically for that job.
   - The virtualized `macos-15` CI runner exhibited wide variance on `dom_build_twitter` (`362.5 µs`, min `179.0 µs`–p95 `408.0 µs` vs `yyjson` `327.0 µs`, `0.90×`) and `dom_build_canada` (`5.00 ms`, min `3.00 ms`–p95 `5.64 ms` vs `yyjson` `2.74 ms`, `0.55×`); on Linux x86-64, Linux ARM64, Windows x86-64, and quiet Apple M5 Max, `stury` leads all peers on both workloads.
5. **Concurrent multi-writer OLTP (`sqlite`, PostgreSQL):** `.dbsty/` is a single-writer local filestore built for analytics, batch ingest, point lookups (`26.2 µs` vs `109.0 µs`, `4.16×` vs single-tx `sqlite3-wal` on M5 Max), and BM25F search. Applications that need concurrent multi-writer OLTP transactions or networked database features should use SQLite or PostgreSQL.

---

## Cross-platform benchmarks (4 CI platforms)

Measured by [`.github/workflows/bench-peer.yml`](../.github/workflows/bench-peer.yml) across all four GitHub Actions runners (`ubuntu-24.04` x86-64 v3, `ubuntu-24.04-arm` ARM64 NEON, `macos-15` ARM64 NEON, `windows-2025` x86-64 v4) with `100%` `ok` output parity across all 416 cases (73 library + 31 CLI × 4 platforms; installed CLI peers vary by OS runner):

- **Library:** `stury` leads most peer comparisons across all four platforms, including apples-to-apples streaming `markdown_stream_500` (`1.19×–1.33×`), `avro_scan_50k` (`2.61×–3.98×`), `sqlite_scan_50k` (`2.99×–7.63×`), and `textproto_parse_1500` (`2.26×–3.24×`). Peer edges are `orc_scan_50k` vs `orc-rust` (`0.63×–0.86×`), `logfmt_table_20k` vs `tpt-logfmt-parse` (`0.71×–0.96×`), full-DOM `markdown_parse_500` vs streaming `pulldown-cmark` (`0.65×–0.76×`), Windows `parquet_read_50k` (`0.98×`) and `protobuf_wire_4000` (`0.92×`), and noisy `macos-15` CI medians on `dom_build_twitter` (`0.90×`, min `179.0 µs`–p95 `408.0 µs`) and `dom_build_canada` (`0.55×`, min `3.00 ms`–p95 `5.64 ms`).
- **CLI:** `stury` leads every installed peer comparison on macOS ARM64 and Windows x86-64 (including `markdown_to_html_500` `22.44×–96.70×` vs `pandoc` and `sqlite_groupby_50k` `2.83×–4.36×` vs `sqlite3`). Peer edges are `protobuf_decode_4000` vs `protoc` on Linux x86-64 (`0.84×`) and Linux ARM64 (`0.91×`), and `log_5xx_regex_count` vs `rg` on Linux ARM64 (`0.92×`).

### Cross-platform library scorecard (stury median and speedup vs fastest external peer)

| Case | Linux x86-64 (v3) | Linux ARM64 (NEON) | macOS ARM64 (CI) | Windows x86-64 (v4) |
| --- | --- | --- | --- | --- |
| `validate_logs` | **654.9 µs** (1.73× `yyjson`) | **600.8 µs** (1.75× `yyjson`) | **628.7 µs** (2.53× `yyjson`) | **457.7 µs** (2.09× `sonic-rs`) |
| `dom_build_logs` | **824.6 µs** (1.37× `yyjson`) | **768.1 µs** (1.37× `yyjson`) | **1.32 ms** (1.52× `sonic-rs`) | **1.11 ms** (1.18× `yyjson`) |
| `validate_twitter` | **162.1 µs** (1.81× `yyjson`) | **176.0 µs** (1.39× `yyjson`) | **181.8 µs** (2.44× `sonic-rs`) | **101.6 µs** (1.28× `yyjson`) |
| `dom_build_twitter` | **220.4 µs** (1.36× `yyjson`) | **209.9 µs** (1.16× `yyjson`) | **362.5 µs** (0.90× `yyjson`) | **141.9 µs** (1.18× `yyjson`) |
| `validate_citm_catalog` | **336.6 µs** (2.07× `yyjson`) | **366.5 µs** (1.71× `yyjson`) | **287.0 µs** (2.36× `yyjson`) | **224.9 µs** (3.28× `serde_json`) |
| `dom_build_citm_catalog` | **478.3 µs** (1.43× `yyjson`) | **461.4 µs** (1.35× `yyjson`) | **474.7 µs** (1.42× `yyjson`) | **445.0 µs** (1.80× `yyjson`) |
| `validate_canada` | **576.4 µs** (2.69× `sonic-rs`) | **573.9 µs** (2.85× `serde_json`) | **379.3 µs** (5.42× `sonic-rs`) | **274.4 µs** (3.21× `serde_json`) |
| `dom_build_canada` | **1.09 ms** (2.44× `yyjson`) | **1.14 ms** (1.63× `yyjson`) | **5.00 ms** (0.55× `yyjson`) | **1.40 ms** (1.64× `yyjson`) |
| `typed_decode_logs` | **3.15 ms** (1.36× `sonic-rs`) | **2.93 ms** (1.33× `sonic-rs`) | **2.47 ms** (1.28× `sonic-rs`) | **3.56 ms** (1.21× `sonic-rs`) |
| `ndjson_validate_20k` | **461.9 µs** (8.76× `serde_json`) | **253.4 µs** (16.42× `serde_json`) | **607.9 µs** (7.78× `serde_json`) | **355.6 µs** (8.24× `serde_json`) |
| `ndjson_columnar_sum` | **4.45 ms** (1.25× `sonic-rs`) | **3.95 ms** (1.30× `sonic-rs`) | **2.95 ms** (1.80× `sonic-rs`) | **2.19 ms** (1.58× `sonic-rs`) |
| `csv_scan_50k` | **1.22 ms** (5.40× `csv`) | **1.27 ms** (3.99× `csv`) | **1.36 ms** (3.64× `csv`) | **794.3 µs** (5.74× `csv`) |
| `tsv_scan_50k` | **1.20 ms** (5.47× `csv`) | **1.25 ms** (4.02× `csv`) | **1.34 ms** (3.68× `csv`) | **754.5 µs** (5.88× `csv`) |
| `parquet_read_50k` | **2.93 ms** (1.19× `parquet-rs`) | **1.84 ms** (1.47× `parquet-rs`) | **1.90 ms** (2.20× `parquet-rs`) | **2.76 ms** (0.98× `parquet-rs`) |
| `arrow_ipc_read_50k` | **495.6 µs** (1.25× `arrow-ipc`) | **482.4 µs** (1.52× `arrow-ipc`) | **436.7 µs** (1.35× `arrow-ipc`) | **346.4 µs** (1.00× `arrow-ipc`) |
| `parquet_nested_read_10k` | **705.0 µs** (1.41× `parquet-rs`) | **518.0 µs** (1.63× `parquet-rs`) | **550.6 µs** (1.69× `parquet-rs`) | **494.1 µs** (1.37× `parquet-rs`) |
| `parquet_nested_write_10k` | **841.9 µs** (2.99× `parquet-rs`) | **940.3 µs** (2.20× `parquet-rs`) | **792.5 µs** (2.69× `parquet-rs`) | **487.4 µs** (3.68× `parquet-rs`) |
| `avro_scan_50k` | **5.59 ms** (3.23× `apache-avro`) | **4.64 ms** (3.98× `apache-avro`) | **5.48 ms** (2.61× `apache-avro`) | **3.83 ms** (3.89× `apache-avro`) |
| `orc_scan_50k` | **376.1 µs** (0.71× `orc-rust`) | **288.8 µs** (0.86× `orc-rust`) | **321.6 µs** (0.63× `orc-rust`) | **202.0 µs** (0.82× `orc-rust`) |
| `sqlite_scan_50k` | **1.54 ms** (3.44× `rusqlite`) | **702.2 µs** (7.63× `rusqlite`) | **1.54 ms** (2.99× `rusqlite`) | **851.3 µs** (4.83× `rusqlite`) |
| `logfmt_table_20k` | **4.44 ms** (0.85× `tpt-logfmt-parse`) | **4.36 ms** (0.72× `tpt-logfmt-parse`) | **3.56 ms** (0.96× `tpt-logfmt-parse`) | **2.90 ms** (0.71× `tpt-logfmt-parse`) |
| `yaml_parse_1500` | **461.8 µs** (15.73× `saphyr`) | **385.7 µs** (17.69× `saphyr`) | **352.9 µs** (13.40× `saphyr`) | **222.0 µs** (19.55× `saphyr`) |
| `toml_parse_1500` | **343.9 µs** (18.75× `toml`) | **318.0 µs** (19.22× `toml`) | **352.9 µs** (14.41× `toml`) | **219.3 µs** (25.63× `toml`) |
| `xml_parse_6000` | **1.35 ms** (1.77× `quick-xml`) | **1.15 ms** (1.72× `quick-xml`) | **1.05 ms** (1.74× `quick-xml`) | **1.10 ms** (1.13× `quick-xml`) |
| `html_rewrite_stream_500` | **790.5 µs** (1.25× `lol_html`) | **617.4 µs** (1.53× `lol_html`) | **694.0 µs** (1.30× `lol_html`) | **442.3 µs** (1.84× `lol_html`) |
| `typed_model_yaml_1500` | **1.44 ms** (4.65× `serde_yaml_ng`) | **1.26 ms** (4.95× `serde_yaml_ng`) | **1.31 ms** (4.18× `serde_yaml_ng`) | **1.06 ms** (5.64× `serde_yaml_ng`) |
| `markdown_parse_500` | **759.2 µs** (0.67× `pulldown-cmark`) | **579.5 µs** (0.76× `pulldown-cmark`) | **446.4 µs** (0.69× `pulldown-cmark`) | **441.9 µs** (0.65× `pulldown-cmark`) |
| `markdown_stream_500` | **426.0 µs** (1.20× `pulldown-cmark`) | **330.3 µs** (1.33× `pulldown-cmark`) | **258.3 µs** (1.19× `pulldown-cmark`) | **238.6 µs** (1.22× `pulldown-cmark`) |
| `textproto_parse_1500` | **918.6 µs** (2.56× `prost-reflect`) | **796.0 µs** (2.81× `prost-reflect`) | **772.9 µs** (2.26× `prost-reflect`) | **579.1 µs** (3.24× `prost-reflect`) |
| `cbor_decode_4000` | **813.9 µs** (11.85× `ciborium`) | **605.1 µs** (15.80× `ciborium`) | **687.0 µs** (7.09× `ciborium`) | **711.8 µs** (19.34× `ciborium`) |
| `msgpack_decode_4000` | **614.9 µs** (8.29× `rmp-serde`) | **520.1 µs** (9.57× `rmp-serde`) | **524.0 µs** (6.66× `rmp-serde`) | **776.9 µs** (4.37× `rmp-serde`) |
| `xlsx_read_4000` | **3.09 ms** (4.59× `calamine`) | **2.87 ms** (4.50× `calamine`) | **2.58 ms** (3.90× `calamine`) | **1.83 ms** (4.68× `calamine`) |
| `ods_read_4000` | **6.63 ms** (2.34× `calamine`) | **6.38 ms** (2.20× `calamine`) | **6.29 ms** (1.87× `calamine`) | **4.85 ms** (1.95× `calamine`) |
| `protobuf_wire_4000` | **2.41 ms** (1.06× `prost-reflect`) | **1.67 ms** (1.96× `prost-reflect`) | **1.59 ms** (1.31× `prost-reflect`) | **2.15 ms** (0.92× `prost-reflect`) |
| `log_extract_35k` | **6.13 ms** (2.11× `regex`) | **4.92 ms** (2.54× `regex`) | **5.21 ms** (2.29× `regex`) | **5.65 ms** (1.70× `regex`) |
| `schema_tier1_4000` | **2.47 ms** (1.49× `jsonschema`) | **2.11 ms** (1.58× `jsonschema`) | **1.52 ms** (2.01× `jsonschema`) | **1.30 ms** (2.30× `jsonschema`) |
| `schema_tier2_4000` | **3.37 ms** (1.30× `jsonschema`) | **2.87 ms** (1.32× `jsonschema`) | **2.02 ms** (1.63× `jsonschema`) | **1.79 ms** (1.79× `jsonschema`) |
| `schema_validate_draft06` | **2.65 ms** (1.74× `jsonschema`) | **2.19 ms** (1.82× `jsonschema`) | **1.55 ms** (2.40× `jsonschema`) | **1.33 ms** (2.78× `jsonschema`) |
| `container_full_scan_50k` | **2.00 ms** (1.73× `parquet-rs`) | **1.54 ms** (1.74× `parquet-rs`) | **1.76 ms** (2.18× `parquet-rs`) | **1.70 ms** (1.27× `parquet-rs`) |
| `container_selective_prune` | **67.5 µs** (12.75× `parquet-rs`) | **52.1 µs** (13.44× `parquet-rs`) | **57.3 µs** (12.76× `parquet-rs`) | **38.8 µs** (14.18× `parquet-rs`) |
| `db_batch_insert_5k` | **4.91 ms** (1.67× `sqlite3-wal`) | **4.56 ms** (2.24× `sqlite3-wal`) | **6.79 ms** (1.15× `sqlite3-wal`) | **6.83 ms** (8.89× `sqlite3-wal`) |
| `db_point_lookup_1000` | **82.0 µs** (3.25× `sqlite3-wal`) | **60.8 µs** (3.72× `sqlite3-wal`) | **56.7 µs** (3.65× `sqlite3-wal`) | **77.3 µs** (1.95× `sqlite3-wal`) |
| `db_sql_scan_sum_5k` | **118.5 µs** (1.85× `sqlite3-wal`) | **127.0 µs** (1.54× `sqlite3-wal`) | **91.8 µs** (1.83× `sqlite3-wal`) | **79.9 µs** (1.55× `sqlite3-wal`) |
| `db_fts_search_5k` | **98.1 µs** (2.04× `sqlite3-fts5`) | **93.3 µs** (1.83× `sqlite3-fts5`) | **59.2 µs** (2.26× `sqlite3-fts5`) | **54.5 µs** (2.26× `sqlite3-fts5`) |

### Cross-platform CLI scorecard (stury median and speedup vs fastest installed peer)

*(Excludes the stury-only `log_peg_extract_35k` baseline, which has no external CLI peer; see the M5 Max CLI table above for its timing.)*

| Case | Linux x86-64 | Linux ARM64 | macOS ARM64 (CI) | Windows x86-64 |
| --- | --- | --- | --- | --- |
| `json_filter_count` | **6.97 ms** (6.52× `jq`) | **5.97 ms** (6.60× `jq`) | **11.44 ms** (3.21× `jaq`) | **8.62 ms** (10.23× `jq`) |
| `json_extract_field` | **5.70 ms** (7.09× `jq`) | **4.59 ms** (7.67× `jq`) | **11.96 ms** (2.14× `jaq`) | **8.00 ms** (9.67× `jq`) |
| `ndjson_filter_sum` | **5.02 ms** (10.80× `jq`) | **4.12 ms** (12.43× `jq`) | **6.82 ms** (5.37× `jaq`) | **8.63 ms** (13.10× `jq`) |
| `csv_count_50k` | **5.92 ms** (12.37× `mlr`) | **5.29 ms** (11.40× `mlr`) | **7.81 ms** (4.94× `qsv`) | **8.67 ms** |
| `csv_groupby_sum_50k` | **6.82 ms** (12.93× `duckdb`) | **6.12 ms** (11.26× `mlr`) | **13.40 ms** (6.67× `mlr`) | **10.70 ms** |
| `parquet_groupby_sum_50k` | **3.54 ms** (12.89× `duckdb`) | **3.32 ms** (11.69× `duckdb`) | **8.64 ms** (5.05× `duckdb`) | **6.66 ms** |
| `parquet_join_dim` | **4.18 ms** (12.53× `duckdb`) | **4.05 ms** (11.16× `duckdb`) | **8.23 ms** (6.78× `duckdb`) | **7.98 ms** |
| `parquet_window_top10` | **10.29 ms** (4.66× `duckdb`) | **8.19 ms** (5.06× `duckdb`) | **17.46 ms** (2.84× `duckdb`) | **11.37 ms** |
| `tsv_filter_count_50k` | **6.01 ms** (13.11× `duckdb`) | **5.63 ms** (12.72× `duckdb`) | **10.96 ms** (7.83× `duckdb`) | **8.75 ms** |
| `csv_groupby_sum_500k` | **19.98 ms** (7.43× `duckdb`) | **12.48 ms** (9.45× `duckdb`) | **22.10 ms** (6.55× `duckdb`) | **22.63 ms** |
| `parquet_groupby_sum_500k` | **6.74 ms** (7.26× `duckdb`) | **5.52 ms** (7.48× `duckdb`) | **9.73 ms** (4.87× `duckdb`) | **8.02 ms** |
| `parquet_join_500k` | **8.61 ms** (6.23× `duckdb`) | **6.86 ms** (6.56× `duckdb`) | **10.80 ms** (5.19× `duckdb`) | **9.32 ms** |
| `parquet_nested_query` | **3.32 ms** (12.74× `duckdb`) | **3.36 ms** (11.24× `duckdb`) | **5.46 ms** (8.08× `duckdb`) | **5.61 ms** |
| `sqlite_groupby_50k` | **7.35 ms** (2.83× `sqlite3`) | **5.02 ms** (3.48× `sqlite3`) | **12.53 ms** (3.74× `sqlite3`) | **10.46 ms** (4.36× `sqlite3`) |
| `yaml_query_count` | **3.13 ms** (12.38× `yq`) | **3.03 ms** (10.07× `yq`) | **5.88 ms** (8.27× `yq`) | **7.06 ms** (10.40× `yq`) |
| `toml_validate_1500` | **2.03 ms** | **1.99 ms** | **7.46 ms** (5.97× `taplo`) | **4.95 ms** |
| `toml_extract_scalar` | **3.08 ms** (2,852× `yq`) | **2.84 ms** (3,676× `yq`) | **4.91 ms** (4.26× `dasel`) | **7.78 ms** (882× `yq`) |
| `xml_xpath_count_6000` | **4.71 ms** (3.04× `xmllint`) | **4.27 ms** (2.89× `xmllint`) | **6.32 ms** (2.36× `xmllint`) | **7.59 ms** (2.57× `xmllint`) |
| `html_css_titles_3000` | **6.88 ms** | **6.28 ms** | **9.59 ms** (3.50× `htmlq`) | **8.54 ms** |
| `markdown_to_html_500` | **3.98 ms** (91.79× `pandoc`) | **3.68 ms** (96.70× `pandoc`) | **6.18 ms** (54.71× `pandoc`) | **7.23 ms** (22.44× `pandoc`) |
| `protobuf_decode_4000` | **16.38 ms** (0.84× `protoc`) | **14.04 ms** (0.91× `protoc`) | **26.24 ms** (1.73× `protoc`) | **17.66 ms** (2.35× `protoc`) |
| `log_5xx_regex_count` | **2.54 ms** (1.07× `rg`) | **2.70 ms** (0.92× `rg`) | **5.02 ms** (1.14× `rg`) | **7.15 ms** (4.70× `rg`) |
| `edit_yaml_scalar` | **3.24 ms** (6.56× `yq`) | **2.93 ms** (5.44× `yq`) | **5.37 ms** (5.61× `yq`) | **6.95 ms** (7.33× `yq`) |
| `edit_json_scalar` | **1.46 ms** (2.57× `jq`) | **1.57 ms** (2.08× `jq`) | **7.20 ms** (1.28× `jq`) | **6.01 ms** (12.10× `jq`) |
| `db_cli_sql_sum_5k` | **2.37 ms** (1.21× `sqlite3`) | **2.29 ms** (1.04× `sqlite3`) | **4.52 ms** (4.29× `sqlite3`) | **7.18 ms** (4.96× `sqlite3`) |
