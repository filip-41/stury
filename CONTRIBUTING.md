# Contributing to stury

Contributions, bug reports, and small focused pull requests are welcome.

## Toolchain Requirements

- **Odin `dev-2026-12-bf8d7f893` built against LLVM 22** (older Odin checkouts fail to build). Set `ODIN=/path/to/odin` if it is not on `PATH`, and ensure LLVM 22 tools (`llvm-objdump`, `wasm-ld`) are available when running `make lint` or Wasm targets.
- **Python 3** and **[`uv`](https://docs.astral.sh/uv/)** for the test, benchmark, and generator runners.

## Building & Testing

Run `make help` for the full list of targets. The main development loop:

```sh
make build-cli-minimal  # fast compile for probing CLI behaviour (build/stury-minimal)
make build-cli          # optimized CLI binary at build/stury (-o:speed)
make check              # fast compile/check edit loop (layers, due host tests, cross-checks)
make test               # full test suite: host, x86-64 tiers / Rosetta, Wasm, and conformance
make lint               # layer rules, multi-target strict vet, x86 tiers, Wasm, generated tables
make test-capi          # C99/C++11/Python/ASan C-API smoke tests
make test-gates         # bounded-RSS, deep-stack, and oracle invariant gates
make gate               # full merge gate before landing a branch
```

Pass `P=<pkg>` (and `T=<name>`) to narrow runs, e.g.:

```sh
make test-one P=formats/json
make test-one P=lib/schema/schema T=json_schema_test_suite_conformance
```

## Conformance Suites

- **JSON Schema:** Vendored official [JSON-Schema-Test-Suite](docs/schema-conformance.md) (Drafts 4, 6, 7, 2019-09, and 2020-12), executed by `make test`, `make gate`, and CI.
- **jq 1.8.2 parity:** Runs against jq 1.8.2 test cases with intentional differences tracked in [src/lang/jq/divergences.tsv](src/lang/jq/divergences.tsv).
- **XML 1.0:** W3C XML conformance suite under `src/formats/xml/test/conformance/` (fetched on demand in CI via `python3 src/formats/xml/test/conformance/fetch.py`).

## Pull Request Guidelines

- **Correctness first:** Strict RFC 8259 JSON and format fidelity take priority over speedups. Add regression tests for every bug fix and new behaviour.
- **Code style:** All Odin packages compile with `-strict-style -warnings-as-errors` and respect the architectural layer boundaries in [docs/architecture.md](docs/architecture.md) (checked by `make lint`). Avoid mutable global state in library packages.
- **Performance changes:** Verify with `make bench-ab` (`stury-bench ab`) rather than ad-hoc shell loops, and do not add unmeasured benchmark claims to code or docs.
- **Keep PRs focused:** One logical change per PR. Run `make test` and `make lint` (or `make gate`) before opening a PR; docs-only changes do not need a full gate.
- **Version bumps:** Run `make release-check` when touching release versions.

## License

By contributing, you agree that your contributions will be licensed under the [MIT License](LICENSE). Third-party attributions live in [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).
