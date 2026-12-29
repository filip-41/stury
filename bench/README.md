# stury Benchmark Harness (`stury-bench`)

Standalone, reproducible multi-format library and CLI benchmark harness comparing `stury` against real external libraries and CLI tools across `stury`'s format suite, embedded storage, compression codecs, schemas, regex/PEG extraction, and lossless CST editing.

`bench/Cargo.toml` defines an isolated `[workspace]` so peer benchmark dependencies never affect the root `stury` workspace or `Cargo.lock`.

## Quick Start

```sh
# 1. Build the stury CLI binary and stury-bench runner
cargo build --profile release-cli
cargo build --release --manifest-path bench/Cargo.toml

# 2. Generate & SHA-256-verify synthetic fixtures (+ simdjson-data corpus)
bench/target/release/stury-bench fixtures
bench/target/release/stury-bench fixtures --check

# 3. Run in-process Rust library benchmarks vs external crates
bench/target/release/stury-bench lib --json bench/results/lib.json --md bench/results/lib.md

# 4. Run end-to-end CLI benchmarks vs installed external peers
bench/target/release/stury-bench cli --stury target/release-cli/stury --json bench/results/cli.json --md bench/results/cli.md

# 5. Statistical A/B comparison between two runs (exits 2 on parity mismatch, 3 on slower/insn+)
bench/target/release/stury-bench ab --base bench/results/base.json --cand bench/results/cand.json

# 6. Render Markdown tables directly from measured JSON
bench/target/release/stury-bench report --in bench/results/lib.json --md bench/results/lib.md
```

## Coverage

### Library Suites (`stury-bench lib`)

| Suite | Workloads | External Peers |
| --- | --- | --- |
| `json` | Strict validate, tape/DOM build, `#[derive(SturyDecode)]`, zero-DOM serde bridge, NDJSON stream validate (1t & mt), columnar NDJSON aggregation | `yyjson`, `simd-json`, `sonic-rs`, `serde_json` |
| `tabular` | CSV/TSV scan (1t & mt), Parquet/ORC/Avro/SQLite/logfmt decode, Arrow IPC decode, SQL Group-By, Hash Join, Window `ROW_NUMBER()` | `csv`, `parquet`, `arrow-ipc`, `apache-avro`, `orc-rust`, `rusqlite`, `tpt-logfmt-parse`, `logfmt` (+ `bench/py_bench.py` for Polars/PyArrow) |
| `markup_config` | YAML, TOML, XML, HTML5 (parse + streaming rewrite), Markdown, Textproto, HCL, INI, Dotenv, `.properties`, Lua, JSONC, JSON5 | `saphyr`, `serde_yaml_ng`, `toml`, `roxmltree`, `quick-xml`, `lol_html`, `comrak`, `pulldown-cmark`, `prost-reflect` (`protox`) |
| `binary_sheet` | CBOR, MessagePack, Protobuf wire, OOXML `.xlsx`, OpenDocument `.ods` | `ciborium`, `rmp-serde`, `prost-reflect` (`protox`), `calamine` |
| `compression` | Streaming decompression (`bz2`, `xz`, `gzip`, `zstd`, `lz4`) and compress/decompress round-trip (`gzip`, `zstd`, `lz4`) | — |
| `regex_schema` | Log extraction (`~peg` vs regex), JSON Schema Draft 2020-12 Tier 1 & Tier 2 + Draft-06 validation | `regex`, `boon`, `jsonschema` |
| `storage` | `.dbsty/` batch insert, PK point lookups, SQL scan, `.sidx` BM25F search; `.sty` vs Parquet vs Arrow IPC write, size, scan, and selective predicate pruning | `rusqlite` (SQLite WAL + FTS5), `parquet` |
| `edit_diff` | Lossless CST edits (JSON, JSONC, YAML, TOML, XML, `edit_html_500`), semantic diff, RFC 6902 patch | — |

### CLI Suites (`stury-bench cli`)

- `cli_json`: JSON filter count, field extract, NDJSON filtered sum vs `jq`, `jaq`, `duckdb`, `dasel`, `mlr`, `yq`
- `cli_tabular`: CSV count/Group-By, Parquet/ORC/Avro/SQLite Group-By/Join/Window, TSV filter count, native logfmt SQL count (1t & multi-thread) vs `duckdb`, `qsv`, `mlr`, `sqlite3`
- `cli_markup_config`: YAML query, TOML validate/extract, XML XPath count, HTML/Markdown CSS selector & HTML render, Textproto query vs `yq`, `dasel`, `taplo`, `xmlstarlet`, `xmllint`, `htmlq`, `pandoc`
- `cli_binary`: Typed Protobuf wire decode to TextFormat vs `protoc`
- `cli_regex_log`: Access log 5xx count & structured `--peg` extraction vs `rg` (ripgrep)
- `cli_edit_diff`: Lossless YAML/JSON scalar edit vs `yq`, `jq`
- `cli_db`: Embedded `.dbsty/` SQL aggregation vs `sqlite3`

## Methodology

- **Output Parity**: Every multi-tool case computes a canonical parity digest (row count, sum, canonical table hash, or scalar answer; checked on warmup for CLI cases). Mismatches fail the run with exit code `2`.
- **Hardware Counters & RSS**: Library runs read retired instructions and CPU cycles via macOS `proc_pid_rusage(..., RUSAGE_INFO_V4)` or Linux `perf_event_open` (when permitted) and process RSS via `getrusage`. CLI runs record exact per-child peak RSS via `wait4` (`Insns/iter` is library-only). Tail columns are labeled `Max` when `rounds < 20` and `P95` for `rounds >= 20`.
- **A/B Verdicts**: `stury-bench ab` classifies paired rounds into `faster`, `slower` (±3% wall across all rounds), `layout` (wall moved while retired instructions stayed within `max(0.2%, spread)`), and `noise` (attaching `insn+` if instructions rose past `max(0.5%, 2 * spread)`).
