# Installing stury

`stury` ships as a standalone native binary for macOS, Linux, and Windows.

## Quick install

### Homebrew (macOS and Linux)

Includes the `stury` binary and man page (`man stury`):

```sh
brew install filip-41/tap/stury
```

### PyPI (`uv`, `pipx`, `pip`)

Prebuilt binary wheels for macOS, Linux (glibc and static musl), and Windows:

```sh
uv tool install stury               # or: pipx install stury
uvx stury '.version' package.json   # run once without installing
```

### GitHub Releases

Prebuilt archives and checksums for macOS, Linux, and Windows are on [GitHub Releases](https://github.com/filip-41/stury/releases).

> **Note (unsigned binaries):** Prebuilt macOS and Windows release binaries are currently unsigned/unnotarized, so macOS Gatekeeper or Windows SmartScreen may warn on first run. On macOS, install via Homebrew (`brew install filip-41/tap/stury`), clear the quarantine attribute (`xattr -dr com.apple.quarantine ./stury`), or build from source.

---

## Other published installation methods

<details>
<summary>Linux packages (.deb, .rpm, .apk) and static musl tarballs (GitHub Releases)</summary>

### Debian and Ubuntu (`.deb`)

```sh
curl -fsSLO https://github.com/filip-41/stury/releases/download/v0.5.0/stury_0.5.0_amd64.deb
sudo apt install ./stury_0.5.0_amd64.deb
```

### Fedora, RHEL, and openSUSE (`.rpm`)

```sh
curl -fsSLO https://github.com/filip-41/stury/releases/download/v0.5.0/stury-0.5.0-1.x86_64.rpm
sudo dnf install ./stury-0.5.0-1.x86_64.rpm
```

### Alpine Linux (`.apk`)

```sh
curl -fsSLO https://github.com/filip-41/stury/releases/download/v0.5.0/stury-0.5.0-r0.x86_64.apk
sudo apk add --allow-untrusted ./stury-0.5.0-r0.x86_64.apk
```

### Static Linux `musl` tarballs

For minimal containers, Alpine, or older Linux distributions with glibc < 2.35:

```sh
ver=0.5.0
arch=amd64 # or arm64
curl -fsSLO "https://github.com/filip-41/stury/releases/download/v${ver}/stury-${ver}-linux-${arch}-musl.tar.gz"
curl -fsSLO "https://github.com/filip-41/stury/releases/download/v${ver}/stury-${ver}-linux-${arch}-musl.tar.gz.sha256"
sha256sum -c "stury-${ver}-linux-${arch}-musl.tar.gz.sha256"
tar -xzf "stury-${ver}-linux-${arch}-musl.tar.gz"
sudo install -m 755 "stury-${ver}-linux-${arch}-musl/stury" /usr/local/bin/stury
```

</details>

<details>
<summary>Docker / OCI container (GHCR) and Nix (Flakes)</summary>

### Docker / OCI Container (GHCR)

```sh
echo '{"name":"ada","age":36}' | docker run --rm -i ghcr.io/filip-41/stury '.name'
docker run --rm -v "$PWD:/work:ro" -w /work ghcr.io/filip-41/stury check config.yaml
```

### Nix (Flakes)

```sh
nix run github:filip-41/stury -- --version
nix profile install github:filip-41/stury
```

</details>

<details>
<summary>Packaging manifests (not yet published to upstream registries)</summary>

The release pipeline generates manifests for **AUR** (`PKGBUILD`), **Scoop** (`stury.json`), and **winget** as workflow artifacts via `tools/packages.py`, and [tools/packaging/asdf-mise/](../tools/packaging/asdf-mise/README.md) contains an `asdf` plugin skeleton and `mise` GitHub-backend config. None of these are published to the AUR, a Scoop bucket, `winget-pkgs`, or the `asdf` plugin registry yet — on Windows and Arch Linux, use [GitHub Releases](https://github.com/filip-41/stury/releases) or PyPI (`uv tool install stury` / `pipx install stury`).

</details>

<details>
<summary>CI integrations (GitHub Action and pre-commit)</summary>

### GitHub Action

Pin the action to a release tag such as `v0.5.0` (there is no floating `v0` tag). Validate files with inline PR annotations:

```yaml
steps:
  - uses: actions/checkout@v4
  - uses: filip-41/stury@v0.5.0
    with:
      command: check
      args: "--schema schemas/deploy.schema.json deploy/"
```

Upload SARIF results to GitHub Code Scanning:

```yaml
steps:
  - uses: actions/checkout@v4
  - uses: filip-41/stury@v0.5.0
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
    rev: v0.5.0
    hooks:
      - id: stury-check
      - id: stury-fmt-check
```

For air-gapped or system-installed setups, use `stury-check-system`, `stury-fmt-check-system`, or `stury-edit-check-system`.

</details>

<details>
<summary>Shell completions, provenance verification, and building from source</summary>

### Shell completions

```sh
stury completions bash > ~/.local/share/bash-completion/completions/stury
stury completions zsh  > ~/.zsh/completions/_stury
stury completions fish > ~/.config/fish/completions/stury.fish
```

### Verifying release provenance

All GitHub Release archives and Linux packages include `.sha256` checksums and GitHub Artifact Attestations:

```sh
gh attestation verify stury-0.5.0-linux-amd64-musl.tar.gz --repo filip-41/stury
```

### Building from source

Install [Odin](https://odin-lang.org/docs/install/) `dev-2026-12-bf8d7f893` built against LLVM 22, then run:

```sh
make build-cli
```

For a static Linux `musl` binary (`sudo apt install musl-tools`):

```sh
mkdir -p build/musl-obj
odin build src/cli -build-mode:obj -collection:stury=src -o:speed -strict-style -warnings-as-errors -out:build/musl-obj/stury.o
musl-gcc -static -Wl,--as-needed -Wl,--gc-sections -s build/musl-obj/*.o -o build/stury -lm -lpthread
```

</details>
