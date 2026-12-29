# Architecture

`stury` is a layered `#![no_std]` + `alloc` Rust data engine, library, and CLI with no global mutable state in library layers. Callers inject execution and OS effects explicitly through `stury::host`: thread pools (`Executor`), I/O (`ReadAt`, `ByteRead`, `ByteWrite`, `StoreVfs`, `SpillIo`), clocks (`Clock`), RNG seeds (`Rng`), and cancellation (`CancelToken`).

This design keeps the core embeddable in WebAssembly, C, Python, and sandboxed Rust services without hidden background threads or ambient filesystem access.

## Module DAG

The core crate (`src/`) enforces a strictly acyclic bottom-up dependency graph verified on every build by [`tests/it/layers.rs`](../tests/it/layers.rs):

```text
   CLI (`src/cli`, `src/main.rs`) · C ABI (`bindings/c`) · Python (`bindings/python`)
                                      │
                  Public Facade (`src/api.rs`, `src/lib.rs`)
                                      │
          ┌───────────────────────────┴───────────────────────────┐
   Operations (`src/ops/*`)                             Typed Codecs
   (edit, diff, query, schema, store)         (`crates/stury-derive`, `src/serde_bridge.rs`)
          │
          ├───────────────────────────┬───────────────────────────┐
   Query Languages (`src/lang/*`)  Execution Engine (`src/engine/*`)  Formats (`src/formats/*`)
   (sq, jq, sql, jsonpath,         (push morsel pipeline, hash        (FormatId variants behind a
    xpath, css, peg)                agg/join, window, sort, JqVm)      single `dispatch` gateway)
          │                           │                           │
          └──────────────┬────────────┘                           │
              Unified IR (`src/ir/*`)                        I/O (`src/io/*`)
              (plan, expr, nav, auto, bytecode)              (stream, compress, zip, checksum)
                         │                                        │
                         └───────────────────┬────────────────────┘
                                    Data Model (`src/model/*`)
                       (TreeTape, TreeFacts, CstTree, VectorBatch, StringView, Variant)
                                             │
                       ┌─────────────────────┴─────────────────────┐
               SIMD Kernels (`src/kern/*`)                Host Capabilities (`src/host/*`)
               (NEON, x86-64 v2/v3/v4, Wasm128, Portable) (Executor, CancelToken, ReadAt, StoreVfs)
```

### Layer rules enforced by CI

`tests/it/layers.rs` parses every `.rs` file in `src/` and rejects:

- Any upward or cross-layer import breaking the bottom-up DAG (`kern`, `host` -> `model` -> `io` -> `formats` / `ir` -> `engine` / `lang` -> `ops` -> `api` -> `cli`).
- Sibling format imports under `src/formats/*` (only `formats::dispatch`, `yaml -> json` flow fast-path, and `sheet -> xml` may cross format boundaries).
- Ambient OS access (`std::fs`, `std::net`, `std::env`, `std::process`, `std::thread`, `std::os`, `std::time`, `std::io::{stdin,stdout,stderr}`, `println!`, `eprintln!`) outside `host`, `cli`, and `main.rs`.
- Global or thread-local mutable state (`static mut`, `thread_local!`, `OnceLock`, `LazyLock`, `Mutex`, `RwLock`, `Atomic*`, `RefCell`, `UnsafeCell`) anywhere in library modules (`src/lib.rs` and layers 1–11).
- Downward Cargo feature gates (`cfg(feature = "cli")` or `cfg(feature = "ops-*")` inside lower layers).

## Layer breakdown

### 1. SIMD kernels (`src/kern`)

Stateless byte-scanning primitives dispatched at runtime via `IsaTier` and differential-tested against the portable scalar implementation:

- `Arm64Neon`: 64-bit ARM NEON.
- `X86V2`: x86-64-v2 baseline (`SSSE3`, `SSE4.1`, `SSE4.2`, `POPCNT`).
- `X86V3`: x86-64-v3 (`AVX2`, `BMI1`, `BMI2`, `LZCNT`, `PCLMULQDQ`).
- `X86V4`: x86-64-v4 (`AVX-512 F/CD/BW/VL/DQ/VBMI`, `VPCLMULQDQ`).
- `WasmSimd128`: WebAssembly 128-bit SIMD (`+simd128`).
- `Portable`: Scalar and SWAR baseline available on every little-endian target.

This layer provides structural JSON scanning and delimiter slicing (`kern::json`), CSV structural scanning (`kern::csv`), UTF-8 validation (`kern::utf8`), hardware and table CRC32C (`kern::crc32c`), and JSON string escaping (`kern::write`).

### 2. Host capabilities (`src/host`)

Defines effect traits with no implicit global runtime:

- **Execution and cancellation:** `Executor` (`InlineExecutor`, `ThreadPoolExecutor` where `parallelism()` includes the calling thread) and `CancelToken` (`NeverCancel`, `AtomicCancelToken`).
- **I/O and storage:** `ByteRead`, `ByteWrite`, `ReadAt`, `WriteAt`, `SliceReadAt`, `OwnedReadAt`, `SpillIo` (`MemSpillIo`, `TempSpillIo`), and `StoreVfs` / `StoreFile` / `StoreLock` (`OsStoreVfs` under `std`).
- **Time and determinism:** `Clock` (`NoopClock`, `MonotonicClock`, `SystemClock`) and `Rng` (`SplitMix64`).

### 3. Data model (`src/model`)

Different workloads pay very different costs, so `stury` separates four data representations and picks the cheapest one each command needs:

- **Streaming sink and flat tape (`model::tape`, `model::sink`, `model::facts`):** `DemandSink` walks input bytes with zero DOM allocation and supports `SkipSubtree`, `SkipRestOfContainer`, and `Abort`. When a tree is needed, `TreeTape` stores flat 16-byte nodes referencing validated input spans. Format-specific metadata (comments, YAML tags/anchors, XML attributes/namespaces/PI/CDATA/DOCTYPE, CBOR tags, MessagePack extensions, HCL templates) lives in an optional `TreeFacts` side-table so JSON and tabular scans pay zero overhead for it.
- **Lossless CST (`model::cst`, feature `cst`):** Contiguous `CstTree` with `SourceBuf` (UTF-8, UTF-8 BOM, UTF-16 LE/BE, CRLF) and `TriviaPiece` attachments. Built only for editing, formatting, and 3-way merging, never for read-only queries.
- **Columnar vectors (`model::columnar`):** Arrow-compatible 2,048-row `VectorBatch` / `OwnedBatch` with `ColumnVector`, `ValidityBitmap`, 16-byte `StringView` (inlining strings up to 12 bytes), dictionary encoding, `LogicalType` (`Decimal128`, `Date32`, `Timestamp64`, `Variant`, `Struct`, `List`), Parquet `Variant` v1 framing, and sketches (`UltraLogLog`, `FlatKll`, `DdSketch`, `Sbbf256`).
- **Capability matrix (`model::format`):** Static `FormatId`, `FormatCaps`, `CapFlags`, `Duplicates`, and `RecordFraming`. Higher layers check capabilities rather than hardcoding format names.

### 4. Streaming I/O (`src/io`)

Pure-Rust chunked UTF-8/UTF-16/UTF-32/Latin-1/Windows-1252 transcoding (`io::stream`), compression codecs (`io::compress`: gzip/zlib via `zlib-rs`/`miniz_oxide`, zstd via `zstd`/`ruzstd`, raw LZ4, Snappy, bzip2, xz), ZIP archive reading and writing (`io::zip`), deterministic ordered fan-in (`io::ordered`), and Castagnoli CRC32C / XXH64 checksums (`io::checksum`).

### 5. Formats (`src/formats`)

Format modules sit behind one dispatch gateway (`formats::dispatch`) and a non-draining sniffer (`formats::detect`):

| Family | `FormatId` variants | Feature | Capabilities |
| --- | --- | --- | --- |
| JSON | `Json`, `Jsonc`, `Json5`, `Ndjson`, `Rfc7464` | `fmt-json` | Parallel scan, streaming, CST (`Json`/`Jsonc`/`Json5`), tabular (`Ndjson`) |
| Logfmt / CLF | `Logfmt` | `fmt-logfmt` | Streaming, zero-DOM `DemandSink`, CLF/Combined access logs, tabular batches |
| CSV / TSV | `Csv`, `Tsv` | `fmt-csv` | Parallel scan, multi-offset sniffer, tabular batches |
| Apache Parquet | `Parquet` | `fmt-parquet` | Parallel `ReadAt`, Page Index, Bloom filters, VARIANT v1 |
| Apache ORC | `Orc` | `fmt-orc` | Parallel `ReadAt`, stripe zone maps, RLEv1/RLEv2, `DICTIONARY_V2` |
| Apache Arrow IPC | `ArrowIpc` | `fmt-arrow` | Parallel `ReadAt`, file & stream IPC, zero-copy C Data/Stream |
| Apache Avro OCF | `Avro` | `fmt-avro` | Streaming `ReadAt` & `ByteRead`, `null`/`deflate`/`snappy`/`zstandard` codecs, logical types |
| Native `.sty` | `Sty` | `fmt-sty` | `STYF v1.0` encoding cascades, VARIANT shredding, optional CST slab |
| SQLite 3 | `Sqlite` | `fmt-sqlite` | Pure-Rust read-only `ReadAt` B-tree reader, `WITHOUT ROWID`, overflow chains, UTF-16 |
| Spreadsheets | `Xlsx`, `Ods` | `fmt-sheet` | Streaming sheet reader, formula engine, cell writeback |
| YAML | `Yaml` | `fmt-yaml` | YAML 1.2 multi-doc, anchors/aliases, CST, expansion budgets |
| XML | `Xml` | `fmt-xml` | Iterative XML 1.0/1.1, namespaces, CST, virtual arrays |
| HTML5 | `Html` | `fmt-html` | HTML5 tokenizer, tree builder, CST editor, streaming rewriter |
| Markdown | `Markdown` | `fmt-markdown` | CommonMark / GFM markup tree, style facts, streaming writer & GFM batch table writer |
| TOML | `Toml` | `fmt-config` | TOML 1.0/1.1, native temporals, CST |
| HCL | `Hcl` | `fmt-config` | HCL2 blocks/attributes/templates, CST |
| INI | `Ini` | `fmt-config` | Sections, key-value pairs, CST |
| Dotenv | `Dotenv` | `fmt-config` | `.env` with optional expansion, CST |
| Properties | `Properties` | `fmt-config` | Java `.properties`, CST |
| Lua | `Lua` | `fmt-config` | Data-only Lua tables, CST |
| CBOR | `Cbor` | `fmt-binary` | RFC 8949 streaming multi-doc, tags, raw numerics |
| MessagePack | `MsgPack` | `fmt-binary` | Streaming multi-doc, ext types, timestamps |
| Protobuf / Textproto | `Protobuf`, `Textproto` | `fmt-protobuf` | Wire binary (`.pb`), `.proto` proto2/proto3 schema, schemaless fallback, lossless TextFormat CST |

*(Each format group above maps to its own directory under `src/formats/`.)*

### 6. IR, query frontends, and execution engine (`src/ir`, `src/lang`, `src/engine`)

- **`src/ir`:** Shared relational `PlanArena`, `Expr`, navigation `NavPlan`, `PegProgram`, and `JqProgram` bytecode.
- **`src/lang`:** Parsers and lowerers for `sq`, `jq`, `sql`, `jsonpath`, `xpath`, `css`, and `~peg`.
- **`src/engine`:**
  - **Vectorized push morsel engine (`engine::pipeline`):** 3-stage optimizer (`engine::opt`, including decorrelation and AEGraph rewrites), spilling `HashAggregate` (with `ROLLUP`/`CUBE`/`GROUPING SETS`), spilling `HashJoin` and `MergeJoin` (with build-side dynamic filters), coalesced `O(P log P)` segment-tree `Window` operators, radix `Sort`, dynamic `TopK`, and dynamic `BudgetPool` disk spilling (`engine::row_store`, `engine::spill`).
  - **Iterative `JqVm` (`engine::vm`):** Shared heap-stack bytecode VM executing `jq` and dynamic `sq` expressions without Rust call-stack recursion, bounded by `max_steps`, `max_call_depth`, and `max_mem_bytes`.
  - **Navigation and automata (`engine::nav`, `engine::auto`):** Shared JSONPath/XPath/CSS evaluator, linear-time regex cache, and cut-bounded `~peg` VM.

### 7. Operations (`src/ops`)

- **`ops::edit`:** `EditSession` over `CstTree`, fast JSON/HCL single-path updates (`ops::edit::fast_json`), and post-commit CST verification.
- **`ops::diff`:** Structural tree diff, keyed columnar diff, RFC 6902 patch application, and guarded 3-way CST merge.
- **`ops::query`:** `QueryEngine`, `TableSource` adapters for each tabular/tree format, `UnionTableSource`, cross-language `~lang{...}` embed dispatch, `sq` execution/check/update wiring, and streaming `--stream` / `fromstream`.
- **`ops::schema`:** 3-tier schema validator, 0%-FP bounded-DNF subsumption, `impact` and `migrate` analysis, 1- and 2-pass inference, and 5-target `codegen` (see [Schema engine and conformance](schema-conformance.md)).
- **`ops::store`:** Embedded `.dbsty/` ACID/MVCC directory database with VLog, group-commit WAL, CoW B+Tree indexes, `.sidx` BM25F/trigram search, and SQL pushdown (see [Native storage formats](native.md)).

### 8. Public facade, typed codecs, and bindings

- **Public facade (`src/api.rs`, `src/lib.rs`):** `stury::sniff`, `validate`, `format`, `convert`, `edit`, `diff`, `diff_formats`, `patch`, `merge`, streaming `*_stream` / `*_io` helpers, and `stury::Error`.
- **Typed Rust codecs (`crates/stury-derive`, `src/serde_bridge.rs`):** Zero-`syn` `#[derive(SturyDecode, SturyEncode, SturyModel)]` (feature `derive`) and an opt-in `serde` bridge (feature `serde`; never pulled in by default features).
- **C99/C11 ABI (`bindings/c`):** `libstury_c` (`cdylib`/`staticlib`/`rlib`) exposing versioned `stury_*` symbols plus Apache Arrow C Data and C Stream interfaces (see [C API reference](capi.md)).
- **Python bindings (`bindings/python`):** Free-threaded PyO3 extension with zero-copy Arrow PyCapsule interop for Polars, PyArrow, DuckDB, and Pandas.

## Feature matrix (`no_std + alloc` and WebAssembly)

Disable default features (`default-features = false`) for `no_std + alloc` and `wasm32-unknown-unknown` builds, then enable only the slices you need:

| Feature | Enables | `no_std` | `wasm32` |
| --- | --- | :---: | :---: |
| `std` | OS I/O (`OsStoreVfs`, `FileReadAt`), `ThreadPoolExecutor`, `SystemClock` | No | WASI |
| `cli` | `stury` binary (`lexopt` + all formats, query, schema, `dbsty`) | No | WASI |
| `cst` | Lossless `CstTree`, `ops::edit`, `ops::diff`, `merge`, `patch` | Yes | Yes |
| `fmt-json` | JSON, JSONC, JSON5, NDJSON, RFC 7464, `SturyDecode`/`SturyEncode` traits | Yes | Yes |
| `fmt-csv` | CSV / TSV streaming & parallel scanners + sniffer | Yes | Yes |
| `fmt-parquet` | Apache Parquet reader/writer + Page Index + Bloom + VARIANT | Yes | Yes |
| `fmt-orc` | Apache ORC v0.12 reader/writer + stripe pruning + RLEv1/v2 | Yes | Yes |
| `fmt-arrow` | Apache Arrow IPC file & stream reader/writer | Yes | Yes |
| `fmt-avro` | Apache Avro 1.11.1 OCF reader/writer (`null`, `deflate`, `snappy`, `zstandard`) | Yes | Yes |
| `fmt-sty` | Native `.sty` (`STYF v1.0`) container reader/writer | Yes | Yes |
| `fmt-sqlite` | Pure-Rust read-only SQLite 3 database reader | Yes | Yes |
| `dbsty` | Embedded `.dbsty/` ACID/MVCC database (implies `fmt-sty`) | Yes | Yes |
| `fmt-sheet` | Excel (`.xlsx`/`.xlsm`) and OpenDocument (`.ods`) | Yes | Yes |
| `fmt-yaml`, `fmt-xml`, `fmt-html`, `fmt-markdown` | YAML, XML, HTML5, CommonMark/GFM Markdown | Yes | Yes |
| `fmt-config` | TOML, HCL, INI, Dotenv, Properties, Lua (implies `cst`) | Yes | Yes |
| `fmt-binary` | CBOR (RFC 8949) and MessagePack | Yes | Yes |
| `fmt-logfmt` | Logfmt and Apache/Nginx CLF/Combined access logs | Yes | Yes |
| `fmt-protobuf` | Protobuf wire binary (`.pb`) + `.proto` schema + lossless TextFormat CST | Yes | Yes |
| `query-nav`, `query-peg`, `query-core` | JSONPath/XPath/CSS, `~peg`, and full `sq`/`jq`/`SQL` engine | Yes | Yes |
| `schema-validate`, `schema-tools`, `schema` | 3-tier validator, subsumption/impact/migrate/infer/codegen | Yes | Yes |
| `io-gzip`, `io-zstd`, `io-zstd-c` | Pure-Rust gzip/zstd (`miniz_oxide`/`ruzstd`); `zlib-rs`/`zstd` on non-Wasm | Yes (`io-zstd-c` needs `std`) | Pure-Rust |
| `derive` | Zero-`syn` `#[derive(SturyDecode, SturyEncode, SturyModel)]` proc macros | Yes | Yes |
| `serde` | Opt-in zero-DOM `serde_bridge` | Yes | Yes |

## See also

- [Rust library guide](guide.md)
- [C API reference](capi.md)
- [Native storage formats (`.sty` & `.dbsty/`)](native.md)
- [Schema engine and conformance](schema-conformance.md)
- [Stury Query (`sq`) reference](sq/README.md)
