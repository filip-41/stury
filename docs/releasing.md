# Releasing stury

Steps to cut a versioned `stury` release on GitHub Releases, PyPI, and Homebrew.

## 1. Bump versions and changelog

Update the version `X.Y.Z` in all canonical locations:

1. `Makefile`: default `STURY_VERSION ?= X.Y.Z`.
2. `cli/args.odin`: `#config(STURY_VERSION, "X.Y.Z")`.
3. `capi/capi.odin`: `#config(STURY_VERSION, "X.Y.Z")`.
4. `capi/stury.h`: `STURY_VERSION_MAJOR`, `STURY_VERSION_MINOR`, `STURY_VERSION_PATCH`, and `STURY_VERSION_STRING`.
5. `capi/test/capi.odin`, `tools/capi_smoke/c_consumer_test.c`, and `tools/capi_smoke/test_pystury.py`: expected version assertions.
6. `test/pyproject.toml`, `bench/pyproject.toml`, `tools/pyproject.toml` and their `uv.lock` files (`uv lock --project <dir>` if needed).
7. `docs/capi.md` and `docs/stury.1`: `STURY_VERSION_STRING` / `stury_version(void)` and `.TH STURY 1 "<YYYY-MM-DD>" "stury X.Y.Z" ...`.
8. `CHANGELOG.md`: add a non-empty `## X.Y.Z` section (`.github/workflows/release.yml` extracts release notes from this heading and fails if it is missing or empty).

## 2. Run local release checks

Check version consistency and run the local suite before merging to `main`:

```sh
make release-check
make gate
make test-capi
make test-gates
make test-runner
make test-packages
make build-cli
./build/stury --version
```

`./build/stury --version` must print `stury-X.Y.Z`.

Also confirm the Python runner entrypoints work with frozen lockfiles:

```sh
uv run --frozen --project test stury-test --help
uv run --frozen --project bench stury-bench --help
uv run --frozen --project tools stury-tools --help
```

## 3. Tag and trigger the draft release

1. Wait until `ci.yml` has completed with all jobs passing on `main` for the release commit (if `main`'s CI run is already green on the tagged SHA, `release.yml` reuses it instead of re-running the full CI matrix).
2. Create and push an annotated tag:

```sh
git tag -a vX.Y.Z -m "stury X.Y.Z"
git push origin vX.Y.Z
```

3. `.github/workflows/release.yml` will:
   - Reuse the passing `ci.yml` run on `main`, or invoke `ci.yml` as a gate if none exists.
   - Build release binaries across `linux-amd64`, `linux-arm64` (Ubuntu 22.04 for a glibc 2.35 floor), `darwin-arm64`, `darwin-amd64` (cross-compiled and Rosetta-verified), and `windows-amd64` (with `cli/stury.rc` segment heap and long-path manifest).
   - Smoke-test every binary across formats (`--version`, jq, JSONPath, YAML, TOML, CSV, CBOR, MessagePack, lossless `edit`, `check`, and `--schema`).
   - Package `stury` / `stury.exe`, `LICENSE`, `THIRD_PARTY_NOTICES`, `README.md`, `CHANGELOG.md`, `docs/`, and `capi/stury.h` into `stury-X.Y.Z-OS-ARCH.{tar.gz,zip}` plus `.sha256` checksums.
   - Extract the `## X.Y.Z` section from `CHANGELOG.md` and create a **draft** GitHub release.

## 4. Review and publish

1. Open the draft release on GitHub Releases.
2. Verify:
   - All five platform archives and their five `.sha256` files are attached.
   - Release notes match `CHANGELOG.md`.
   - The tag and title read `vX.Y.Z` / `stury X.Y.Z`.
3. Click **Publish release**.

Publishing the release triggers `.github/workflows/publish.yml`:

- **`packages`**: downloads the release archives, builds platform wheels (`tools/packages.py wheels`) and the Homebrew formula (`tools/packages.py formula`), and smoke-tests installing the Linux `x86_64` wheel in a clean virtualenv.
- **`pypi`**: uploads the wheels to PyPI using OIDC Trusted Publishing (`environment: pypi`, no static API token).
- **`tap`**: commits and pushes `Formula/stury.rb` to `filip-41/homebrew-tap` using `secrets.TAP_TOKEN`.
- **`brew`**: runs `brew install filip-41/tap/stury` and `brew test filip-41/tap/stury` on macOS and Linux.

## 5. Post-release checks

After `publish.yml` passes:

- Confirm the new version appears on PyPI and `uvx stury --version` prints `stury-X.Y.Z`.
- Confirm `brew upgrade stury && stury --version` prints `stury-X.Y.Z`.
- If GitHub upgrades macOS release runners to a new macOS major version without a Homebrew symbol yet, update `MACOS_NAMES` in `tools/packages.py`.
