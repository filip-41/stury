# Security policy

## Supported versions

Security fixes ship on the latest `0.7.x` release line.

| Version | Supported |
| --- | --- |
| `0.7.x` (latest) | Yes |
| `< 0.7` | No |

## Reporting a vulnerability

Please report security vulnerabilities privately via [GitHub Security Advisories](https://github.com/filip-41/stury/security/advisories/new) on `filip-41/stury`. Do not open a public issue for an unpatched vulnerability.

Include where possible:

- `stury --version` (or commit SHA), target OS, and CPU architecture
- Exact CLI flags, library entry point, or C/Python API call used
- Minimal reproducer input (or crash / Miri / ASan trace)
- Expected versus actual behavior

## Safety model and hardening

`stury` handles untrusted documents, archives, queries, and schemas without ambient network access, recursive stack overflows, or unbounded resource expansion.

### Memory safety and `unsafe` isolation

- **Core `#![forbid(unsafe_code)]`:** High-level format modules (`formats/parquet`, YAML, XML, HTML, TOML, config, binary, and columnar readers/writers except SIMD/pointer hot paths in `formats/json` and `formats/csv/scan.rs`), lossless CST editing, diff and merge, query frontends, schema validation/subsumption/codegen, `.sty`, `.dbsty/`, `api`, and `serde_bridge` enforce `#![forbid(unsafe_code)]`.
- **Audited `unsafe` boundaries:** `unsafe` is limited to SIMD kernels (`src/kern`), hot JSON/columnar/compression internals, host concurrency primitives, and the C/Python FFI crates (`bindings/`). Workspace lints deny `unsafe_op_in_unsafe_fn` and `clippy::undocumented_unsafe_blocks`.
- **Verification:** `make miri` runs under `-Zmiri-strict-provenance -Zmiri-tree-borrows`, `make asan` runs AddressSanitizer across unit, integration, and `.dbsty/` simulation suites, and libFuzzer targets under `fuzz/` fuzz parsers, writers, CST editing, compression, `.sty`, `.dbsty/`, and schemas.
- **FFI panic and poison barriers (`bindings/c`):** Every `extern "C"` entrypoint wraps Rust code in `std::panic::catch_unwind`, returning `STURY_ERR_PANIC` on panic and poisoning mutable handles (`STURY_ERR_POISONED`) so torn state cannot be observed.

### Input budgets and anti-amplification controls

- **Structural and execution limits:** Parsers and query engines enforce explicit depth (`max_depth`), node (`max_nodes`), step (`max_steps`), call-depth (`max_call_depth`), and memory (`max_memory` / `BudgetPool`) ceilings. The `jq`/`sq` bytecode VM and XML parser run iteratively to prevent call-stack exhaustion.
- **Decompression and expansion caps:** Block decompression (`.sty`, Parquet, Arrow, gzip/zstd/LZ4/Snappy/bzip2/xz, `.xlsx`/`.ods` ZIP members, `.dbsty/` WAL/VLog) enforces explicit uncompressed byte limits and ratio caps (such as `MAX_DECOMP_RATIO = 256` with `MIN_DECOMP_ALLOWANCE = 64 KiB` in `.sty`) so decompression bombs fail before allocating. YAML alias and merge-key expansions enforce cumulative byte budgets, and the XML parser rejects internal `DOCTYPE` entity subsets outright during normal parsing (`--dtd` validates internal DTD subsets under explicit expansion caps).
- **Fallible allocation and `wasm32` safety:** Binary container readers (`.sty`, `.dbsty/`, Parquet, Arrow, CBOR, MessagePack) use checked arithmetic and `try_reserve_exact` on untrusted lengths before allocating, preventing OOM panics on forged headers.
- **Checksum verification:** `.sty` headers, pages, footers, trailers, and CST slabs, along with `.dbsty/` superblocks, WAL, VLog, B+Tree, MANIFEST, and `.sidx` frames, verify masked Castagnoli CRC32C checksums and reject non-zero reserved bytes.

### Offline resolution and filesystem jailing

- **No XXE or network fetches:** XML parsing never fetches external entities or external DTD URIs. Schema compilation (`SchemaResolver`) defaults to `EmptyResolver` (offline); local URIs require explicit mapping and reject cycles (`SchemaError::CyclicInclude`).
- **Root-jailed `stury.toml`:** Auto-discovered project configs enforce a 16 MiB file cap (`MAX_CONFIG_BYTES`), reject unknown keys, and jail referenced paths to the config root directory.
- **Root-jailed MCP file paths (`stury mcp`):** File parameters (`path`, `old_path`, `new_path`, `base_path`, `ours_path`, `theirs_path`, `schema_path`) are confined to `--baseline-root` (default: cwd), reject lexical traversal and symlink escapes, and block sensitive directories (`.ssh`, `.gnupg`, `.aws`, `.kube`, `.git`).
- **Root-jailed XInclude (`--xinclude`):** Disabled by default. When enabled, URI schemes (`http:`, `file:`, `://`) are rejected, included paths are checked both lexically and after symlink resolution against `--xinclude-base`, cycles fail, `<xi:fallback>` applies only to missing files inside the root, and depth (`32`), include count (`256`), and total byte (`16 MiB`, clamped by `--max-memory`) limits apply.
- **Explicit host capabilities:** Library modules have no ambient `std::fs`, `std::net`, `std::env`, or `std::process` access (enforced by `tests/it/layers.rs`); callers inject all I/O through `stury::host`.

## Release verification

Official GitHub Release archives (`linux-x86_64`, `linux-aarch64`, `linux-x86_64-musl`, `linux-aarch64-musl`, `macos-aarch64`, `macos-x86_64`, `windows-x86_64`) ship with `.sha256` checksums and GitHub Artifact Attestations:

```sh
gh attestation verify stury-<version>-linux-x86_64-musl.tar.gz --repo filip-41/stury
```
