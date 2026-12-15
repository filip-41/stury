# Stability Policy

**stury is pre-1.0 (`0.x`).** No interface is frozen before `1.0.0`. We aim to keep everyday CLI workflows predictable, avoid gratuitous churn, and document every breaking change clearly in [CHANGELOG.md](CHANGELOG.md) and GitHub Release notes.

## Versioning (Pre-1.0)

- **Patch releases (`0.x.y`)**: bug fixes, performance work, new diagnostics, and backward-compatible additions. Breaking changes are avoided in patch releases unless required to fix a correctness or security defect.
- **Minor releases (`0.x.0`)**: may add new formats, subcommands, or flags, and may rename, tighten, or remove pre-1.0 flags, Odin library symbols, or C ABI declarations. Breaking changes are called out explicitly in [CHANGELOG.md](CHANGELOG.md).
- **1.0.0 and beyond**: once `1.0.0` is tagged, semantic versioning will govern the CLI, `libstury` C ABI, and public Odin facade.

## Surface-by-Surface Expectations

### Command-Line Interface (`stury`)

- **jq 1.8.2 parity floor**: core jq filter semantics, standard flags, and exit codes (`0`, `1`, `2`, `3`, `4`, `5`, `141`, and `halt_error(N)`) follow jq 1.8.2; intentional differences are cataloged in [docs/cli.md](docs/cli.md#differences-from-jq-182).
- **Subcommands and stury-specific flags**: `check`, `fmt`, `edit`, `diff`, `inspect`, `schema`, `config`, `serve`, `completions`, and `help` are actively maintained, though flag names, defaults, and human-readable stderr wording may still be refined before `1.0`.
- **Machine-readable outputs**:
  - `--report json`, `sarif` (SARIF v2.1.0), `github`, `gitlab`, `junit`, `basic`, and `problem` (RFC 9457) carry stable top-level structures and diagnostic codes; new fields or codes may be added. `diff --report ndjson` lines are stable as well.
  - `stury serve` NDJSON operations (`ping`, `stats`, `compile`, `query`, `check`, `convert`, `fmt`) and error codes are documented in [docs/cli.md](docs/cli.md#serve) (experimental; may change before 1.0). Unknown request fields are rejected strictly.
  - `stury.toml` uses `version = 1` with strict key validation (`docs/schemas/stury.schema.json`).

### C ABI (`src/capi/stury.h` / `libstury`)

- The C99/C11/C++11 API in `src/capi/stury.h` is **unstable pre-1.0**: struct layouts, enum ordinals, and function signatures may change across `0.x` minor releases.
- Pin a specific release tag when embedding `libstury`, and rebuild C/C++/Python bindings against the matching `stury.h` header when upgrading. ABI stability guarantees begin at `1.0.0`.

### Odin Library Packages (`src/`)

- `stury:stury` is the primary high-level entry point; format packages (`stury:formats/*`) and language packages (`stury:lang/*`) may also be imported directly for dead-stripping.
- Before `1.0.0`, unused or awkward public symbols may be trimmed, renamed, or reorganized across `0.x` minor releases without shims. Internal `lib/` packages carry no compatibility guarantee.
- Minimum Odin toolchain: tracks the Odin version pinned in [README.md](README.md#development) and CI (`dev-2026-12-bf8d7f893` on LLVM 22).

## Deprecations

- Pre-1.0, breaking changes may ship directly in a `0.x.0` minor release with migration notes in [CHANGELOG.md](CHANGELOG.md). Where a replacement exists for a widely used CLI flag or config key, we prefer documenting the migration path in release notes (and, where practical, emitting an actionable error or suggestion).
- Security fixes follow [SECURITY.md](SECURITY.md) and may tighten input validation or default resource limits in any release.
