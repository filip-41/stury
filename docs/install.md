# Installing stury

`stury` ships as a standalone CLI binary, a Rust crate on `crates.io`, a Python package with zero-copy Arrow PyCapsule bindings, a C99/C11 library (`libstury_c`), OCI containers, a Nix flake, and WebAssembly (`wasm32-unknown-unknown` and WASI) builds.

## CLI binary

### GitHub Releases

Prebuilt archives (including static Linux `musl` tarballs), Linux packages (`.deb`, `.rpm`, `.apk`), `.sha256` checksums, and GitHub Artifact Attestations are published on [GitHub Releases](https://github.com/filip-41/stury/releases).

> **Note on unsigned binaries:** Prebuilt macOS and Windows archives may be unsigned when signing credentials are not configured, so Gatekeeper or SmartScreen may warn on first run. On macOS, install with Homebrew (`brew install filip-41/tap/stury`), remove the quarantine attribute (`xattr -dr com.apple.quarantine ./stury`), or build from source. On Windows, choose **More info -> Run anyway** in SmartScreen or install via `cargo install stury --locked`.

```sh
# Example: static Linux musl tarball
ver=0.7.1
arch=x86_64 # or aarch64
curl -fsSLO "https://github.com/filip-41/stury/releases/download/v${ver}/stury-${ver}-linux-${arch}-musl.tar.gz"
curl -fsSLO "https://github.com/filip-41/stury/releases/download/v${ver}/stury-${ver}-linux-${arch}-musl.tar.gz.sha256"
sha256sum -c "stury-${ver}-linux-${arch}-musl.tar.gz.sha256"
tar -xzf "stury-${ver}-linux-${arch}-musl.tar.gz"
sudo install -m 755 "stury-${ver}-linux-${arch}-musl/stury" /usr/local/bin/stury
```

Verify provenance with the GitHub CLI:

```sh
gh attestation verify "stury-${ver}-linux-${arch}-musl.tar.gz" --repo filip-41/stury
```

### Cargo (`crates.io`)

Requires Rust **1.89.0** or later (`edition = "2024"`):

```sh
cargo install stury --locked
```

### Homebrew (macOS and Linux)

```sh
brew install filip-41/tap/stury
```

### `pipx` / `uvx` (`stury-cli` binary wheel)

Zero-dependency prebuilt CLI wheels are published separately from the Python library as `stury-cli`:

```sh
pipx install stury-cli
# or run without installing:
uvx --from stury-cli stury --version
```

### Linux packages (`.deb`, `.rpm`, `.apk`)

Download the package for your distro and architecture (`amd64`/`x86_64` or `arm64`/`aarch64`) from [GitHub Releases](https://github.com/filip-41/stury/releases):

```sh
# Debian / Ubuntu (.deb)
curl -fsSLO https://github.com/filip-41/stury/releases/download/v0.7.1/stury_0.7.1_amd64.deb
sudo apt install ./stury_0.7.1_amd64.deb

# Fedora / RHEL / openSUSE (.rpm)
curl -fsSLO https://github.com/filip-41/stury/releases/download/v0.7.1/stury-0.7.1-1.x86_64.rpm
sudo dnf install ./stury-0.7.1-1.x86_64.rpm

# Alpine Linux (.apk)
curl -fsSLO https://github.com/filip-41/stury/releases/download/v0.7.1/stury-0.7.1-r0.x86_64.apk
sudo apk add --allow-untrusted ./stury-0.7.1-r0.x86_64.apk
```

### `mise` and `asdf`

`mise` installs `stury` directly from GitHub Releases without a separate plugin:

```sh
mise use -g github:filip-41/stury@latest
# or pin a version per project:
mise use github:filip-41/stury@0.7.1
```

For `asdf`, `tools/packaging/asdf-mise/` contains the `bin/list-all`, `bin/download`, and `bin/install` scripts that fetch verified release tarballs (selecting static `musl` builds on Alpine and older glibc Linux systems).

### Docker / OCI container (GHCR)

```sh
echo '{"name":"ada","age":36}' | docker run --rm -i ghcr.io/filip-41/stury '.name'
docker run --rm -v "$PWD:/work:ro" -w /work ghcr.io/filip-41/stury check config.yaml
```

### Nix (Flakes)

```sh
nix run github:filip-41/stury -- --version
nix profile install github:filip-41/stury
```

### Shell completions

`stury completions` writes completion scripts for `bash`, `zsh`, `fish`, `powershell`, and `elvish` (see [CLI reference](cli.md#shell-completions)):

```sh
# Bash
stury completions bash       > ~/.local/share/bash-completion/completions/stury

# Zsh (ensure the target directory is in $fpath before compinit)
stury completions zsh        > "${fpath[1]}/_stury"

# Fish
stury completions fish       > ~/.config/fish/completions/stury.fish

# PowerShell (source from $PROFILE)
stury completions powershell > stury.ps1

# Elvish
stury completions elvish     > ~/.config/elvish/lib/stury.elv
```

## Rust library (`crates.io`)

```sh
cargo add stury
```

For `no_std + alloc` or smaller feature slices (for example, JSON and lossless editing only):

```toml
[dependencies]
stury = { version = "0.7", default-features = false, features = ["fmt-json", "cst"] }
```

To enable the derive macros (`#[derive(SturyDecode, SturyEncode, SturyModel)]`) or the opt-in `serde` bridge:

```toml
[dependencies]
stury = { version = "0.7", features = ["derive"] }
# or:
stury = { version = "0.7", features = ["serde"] }
```

## Python (`pip` / `uv`)

Prebuilt Python wheels support CPython 3.9+ (including free-threaded builds) and talk to Polars, PyArrow, DuckDB, and Pandas over the Arrow PyCapsule interface without requiring `pyarrow` at install time:

```sh
uv pip install stury
# or:
pip install stury
```

See [Using stury in Python](guides/python-and-arrow.md) for examples.

## C99/C11 library (`libstury_c`)

Build the shared (`cdylib`) and static (`staticlib`) libraries from a source checkout alongside [`bindings/c/include/stury.h`](../bindings/c/include/stury.h):

```sh
cargo build --manifest-path bindings/c/Cargo.toml --release
```

This creates:

- Header: `bindings/c/include/stury.h`
- Shared library: `target/release/libstury_c.{so,dylib}` (or `stury_c.dll` on Windows with `bindings/c/stury.def`)
- Static library: `target/release/libstury_c.a` (or `stury_c.lib`)

See [C API reference](capi.md#building-and-linking) for compiler and linker flags.

## WebAssembly (`wasm32-unknown-unknown` and WASI)

`stury` compiles for browser Wasm (`wasm32-unknown-unknown`, `no_std + alloc`, packaged as [`@stury/wasm`](../bindings/wasm/README.md)) and WASI Preview 1 (`wasm32-wasip1`):

```sh
rustup target add wasm32-unknown-unknown wasm32-wasip1

# Freestanding library for browser Wasm with Wasm SIMD128:
CARGO_TARGET_WASM32_UNKNOWN_UNKNOWN_RUSTFLAGS="-C target-feature=+simd128" \
  cargo build --lib --release --target wasm32-unknown-unknown \
  --no-default-features --features fmt-json,cst,query-core

# WASI CLI / std build:
cargo build --release --target wasm32-wasip1
```

Native C compression (`io-zstd-c`) and `zlib-rs` are excluded automatically on `target_family = "wasm"`, while pure-Rust `miniz_oxide` (`io-gzip`) and `ruzstd` (`io-zstd`) work on Wasm as usual.

## CI integrations

### GitHub Action

Pin the action to a release tag:

```yaml
steps:
  - uses: actions/checkout@v4
  - uses: filip-41/stury@v0.7.1
    with:
      command: check
      args: "--schema schemas/deploy.schema.json deploy/"
```

Upload SARIF findings to GitHub Code Scanning:

```yaml
steps:
  - uses: actions/checkout@v4
  - uses: filip-41/stury@v0.7.1
    id: stury
    with:
      command: check
      args: "config/"
      sarif-file: results/stury.sarif
  - uses: github/codeql-action/upload-sarif@v3
    if: always() && steps.stury.outputs.sarif-file != ''
    with:
      sarif_file: ${{ steps.stury.outputs.sarif-file }}
```

### `pre-commit` hooks

```yaml
repos:
  - repo: https://github.com/filip-41/stury
    rev: v0.7.1
    hooks:
      - id: stury-check
      - id: stury-fmt-check
```

See [Validating configs and enforcing rules in CI](guides/ci-and-validation.md) for `stury.toml`, baselines, and GitLab/JUnit setups.

## Building from source

Install Rust **1.89.0+**, clone the repository, and build:

```sh
cargo build --profile release-cli --bin stury
```

To run the full test and lint suite:

```sh
make gate
```

## Next steps

- [Task-oriented guides](guides/README.md) (MCP, 3-way merge, lossless editing, coming from `yq`/`jq`/DuckDB)
- [Getting started with `sq`](sq/getting-started.md)
- [CLI reference](cli.md)
