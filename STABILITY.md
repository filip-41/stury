# Stability policy

`stury` `0.7.x` is pre-1.0. Starting with **`1.0.0`**, Semantic Versioning (`MAJOR.MINOR.PATCH`) will formally freeze the `stury` CLI (with `jq` as the default bare query language, configurable via `defaults.query_lang` in `stury.toml`), core parsers, query engines, lossless CST APIs, the public Rust facade (`stury::*`), and the versioned C99/C11 ABI (`STURY_ABI_VERSION`).

The native `.sty` columnar container and `.dbsty/` MVCC database on-disk wire formats are **experimental** and are not covered by the initial `1.0.0` wire-format freeze until proven in external workloads. The sections below describe the compatibility contract maintained across `0.7.x` and guaranteed in `1.0.0`.

## Versioning guarantees (`1.x`)

- **Patch releases (`1.x.y`):** Bug fixes, security hardening, performance improvements, and diagnostic refinements with no breaking changes to stable surfaces.
- **Minor releases (`1.x.0`):** Backward-compatible additions (new formats, flags, builtins, Rust API items, additive C ABI functions, or optional wire capability bits).
- **Major releases (`2.0.0`):** Required for breaking changes to stable CLI contracts, public Rust APIs, C ABI signatures/discriminants, or incompatible wire format majors.

Security fixes follow [SECURITY.md](SECURITY.md) and may tighten malformed-input validation or default anti-DoS limits in any release.

## Surface-by-surface stability

### 1. Command-line interface (`stury`)

- **Core subcommands & flags:** Default `jq` querying (`--jq`, jq 1.8.2 parity floor and `0–5` / `130` / `141` / `halt_error(N)` exit codes), `--sq`, `--sql`, `--jsonpath`, `--xpath`, `--css`, `--peg`, and subcommands (`validate`/`check`, `fmt`, `edit`, `patch`, `rewrite`, `diff`, `merge`, `inspect`, `outline`, `anonymize`, `synth`, `pipeline`, `schema`, `db`, `config`, `repl`, `serve`, `mcp`, `lsp`, `completions`, `help`) maintain backward-compatible flag semantics across `1.x`.
- **Machine-readable reports:** `--report json`, `sarif` (SARIF v2.1.0), `github`, `gitlab`, and `junit` preserve top-level schemas and diagnostic codes across `1.x`; additive fields and new diagnostic codes may be introduced in minor releases.
- **Project configuration (`stury.toml`):** `version = 1` schema remains backward-compatible across `1.x`. The published JSON Schema lives at [docs/schemas/stury.schema.json](docs/schemas/stury.schema.json) (reproducible via `stury config schema`), and editors supporting TOML schema comments can pin `#:schema https://raw.githubusercontent.com/filip-41/stury/main/docs/schemas/stury.schema.json` at the top of `stury.toml`.
- **Human-readable stderr wording & `--explain` text:** Informational diagnostics and plan pretty-printing are not a machine-parsing contract and may improve in any release.

### 2. Rust public facade (`stury::*`)

- **Stable surface:** Crate-root facade functions (`sniff`, `validate`, `validate_with_options`, `format`, `convert`, `convert_with_read_options`, `edit`, `diff`, `diff_formats`, `patch`, `merge`), `stury::Error` / `ErrorKind`, `FormatId` / `FormatCaps`, `ReadOptions` / `WriteOptions` / `ProtoReadOptions`, `OutlineReport`, `EditSession`, `QueryEngine`, `SchemaDoc` and `ops::schema::*`, `host::*`, `model::*`, `formats::*` (excluding experimental `formats::sty`), `SturyDecode` / `SturyEncode` (`derive`), and `serde_bridge` (`serde`).
- **Experimental surfaces (exempt from `1.0.0` freeze):** `formats::sty` (`.sty` `STYF v1.0` columnar container Rust API and on-disk wire format) and `ops::store` (`.dbsty/` `DbEngine` embedded MVCC database Rust API and on-disk wire format) are **experimental**; see [§6](#6-native-on-disk-formats-sty-and-dbsty-experimental).
- **Extensible enums & option structs:** Public enums (`FormatId`, `ErrorKind`, `CstLimitError`, `EditError`, `QueryError`, `SchemaError`, `SchemaDialect`, `StyError`, `DbError`, `FactsPolicy`, `BinaryFormat`, `PathStyle`, `LogfmtMode`, `YamlSchema`, etc.) and extensible structs (`ReadOptions`, `ProtoReadOptions`, `WriteOptions`, `OutlineReport`) are marked `#[non_exhaustive]` so minor releases can add variants or fields safely. Construct option structs via `Default::default()` plus field mutation rather than exhaustive struct literals.
- **Hidden internals:** Modules, types, fields, and functions marked `#[doc(hidden)]` (including `engine`, `io`, `ir`, `kern`, `lang`, and internal workspace-glue helpers) are implementation details and carry no SemVer guarantee.

### 3. C99/C11 ABI (`bindings/c/include/stury.h` / `libstury_c`)

- **`STURY_ABI_VERSION == 1`:** Exported `stury_*` symbols in `bindings/c/stury.def`, error code ordinals (`STURY_OK`..`STURY_ERR_PANIC`), format ordinals (`STURY_FORMAT_JSON`..`STURY_FORMAT_ORC`), node kind ordinals, flag bit positions, and opaque handle semantics (`stury_doc_t`, `StuCursorV1`, `stury_edit_t`, `stury_schema_t`, `stury_query_t`, `stury_html_rewriter_t`, `stury_html_el_t`, `stury_partial_t`, `stury_db_t`, `stury_db_read_t`, `stury_db_write_t`) remain ABI-compatible across `1.x`.
- **Apache Arrow C Data & C Stream:** `ArrowSchema`, `ArrowArray`, and `ArrowArrayStream` match the official Apache Arrow C ABI verbatim.
- Minor releases may add new `stury_*` symbols without bumping `STURY_ABI_VERSION`; breaking ABI changes bump `STURY_ABI_VERSION` and major version together.

### 4. Python bindings (`bindings/python`, `stury` on PyPI)

- **Python API (`import stury`):** Built with PyO3 (`abi3-py39` stable ABI wheels plus free-threaded `cp314t` wheels) with zero required runtime dependencies (no `pyarrow` dependency). Top-level functions (`sniff`, `validate`, `format`, `format_caps`, `convert`, `write`, `query`, `query_arrow`, `sql`, `from_arrow`, `open_edit`, `patch`, `patch_workbook`, `rewrite_html`, `diff`, `merge`, `inspect`, `outline`, `compile_schema`, `infer_schema`, `compress`, `decompress`, `open_db`, `version`), typed validation models (`Model`, `TypeAdapter`, `Field`, `ConfigDict`, validators/serializers), and the exception hierarchy (`SturyError` subclasses) follow the same pre-1.0 / `1.x` compatibility contract as the Rust facade.
- **Arrow PyCapsule Interface:** Exposed via `__arrow_c_schema__`, `__arrow_c_array__`, and `__arrow_c_stream__` per the standard Arrow PyCapsule protocol for zero-copy interchange with Polars, DuckDB, PyArrow, and Pandas.

### 5. WebAssembly & WASI (`wasm32-unknown-unknown`, `wasm32-wasip1`)

- Core library slices (`no_std + alloc`, optional `+simd128`) target `wasm32-unknown-unknown`, the `@stury/wasm` npm package (`bindings/wasm/`) exposes a `wasm-bindgen` JS/TS API, and the CLI/playground builds target `wasm32-wasip1` (verified under `wasmtime`). Public Rust facade stability applies identically on WebAssembly targets; browser playground JavaScript glue (`playground/`) is app-level rather than a SemVer-frozen library ABI.

### 6. Native on-disk formats (`.sty` and `.dbsty/`, experimental)

The `.sty` single-file columnar container and `.dbsty/` embedded MVCC directory database on-disk wire formats are **experimental** and exempt from the initial `1.0.0` freeze until proven in external production workloads. Format-breaking adjustments remain possible across `0.7.x` and early `1.x` releases (announced clearly in [CHANGELOG.md](CHANGELOG.md)) before graduating to a frozen wire contract:

- **`.sty` (`STYF v1.0`, experimental):** `MAJOR_VERSION = 1`, `MINOR_VERSION = 0`. Once frozen, forward compatibility will be governed by the 64-bit capability mask: bits `0..31` are mandatory reader capabilities (unknown required bits return `StyError::UnsupportedCapability`), and bits `32..63` are optional hints (safely skipped by older readers).
- **`.dbsty/` (v1.0, experimental):** Superblock (`DBSTYSB1` v1), lock frame (`DBSTYLK1` v1), WAL (`WBTX`), Manifest (`MNFE` v1), CoW B+Tree (`DBPG`), and `.sidx` (`STYS` v1) wire formats reserve high ignorable-tag bits (`0x80` / `0x8000`) for future backward-compatible minor extensions once graduated from experimental status.

### 7. Minimum supported Rust version (MSRV)

- `stury` targets **Rust 1.89.0** (`edition = "2024"`), verified continuously by `make msrv` and CI.
- Raising the MSRV is treated as a minor-version change (`1.x.0`), never a patch release, and is announced clearly in [CHANGELOG.md](CHANGELOG.md).
