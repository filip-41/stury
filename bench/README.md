# Benchmarks

This directory holds stury's deterministic A/B benchmark harness (`stury-bench`) and the architecture plan for the
versioned cross-tool benchmark suite. Published cross-tool figures are in [docs/benchmarks.md](../docs/benchmarks.md).

Run all commands from the repository root. `bench/` is a [uv](https://docs.astral.sh/uv/) project (`bench/pyproject.toml`,
entry point `stury-bench`).

---

## Part 1: Using the A/B Harness (`stury-bench ab`)

The A/B runner compiles one or more probes across two (or more) revisions, executes interleaved rounds against a
built-in control loop, reads hardware instruction/cycle counters and allocator stats, checks output parity, and diffs
symbol disassembly.

### Common commands

```sh
# A/B every probe whose imported files differ between HEAD and the working tree
make bench-ab

# Targeted probes and case globs
make bench-ab PROBE="json schema"
uv run --frozen --project bench stury-bench ab json --only "build_*,write_*"

# Attribute regressions across every commit in a range (skips unchanged imports / identical code)
make bench-ab RANGE=main..HEAD PROBE=json

# Cross-target check (host + x86; on Apple Silicon x86 runs under Rosetta)
make bench-ab TARGET=host,x86 PROBE=kernel_scan
uv run --frozen --project bench stury-bench ab kernel_scan --target x86 --tier 3

# Compare against another checkout or external binary (ratios only, verdict `peer`)
uv run --frozen --project bench stury-bench ab json --a /path/to/other-tree --b worktree
uv run --frozen --project bench stury-bench ab json --a 'cmd:./other_bench --json' --b worktree

# Include separate hotspot sampling pass (sample / xctrace on macOS, perf on Linux)
uv run --frozen --project bench stury-bench ab schema --only check_logs --profile --profile-seconds 3

# Strict `odin check` on bench/harness and all committed probes
uv run --frozen --project bench stury-bench check
```

Useful `stury-bench ab` flags:

| Flag | Default | Purpose |
| --- | --- | --- |
| `--affected` / `--all` | — | Select probes whose imports differ between sides, or all committed probes |
| `--a REV` / `--b REV` | `HEAD` / `worktree` | Baseline and candidate: git rev, `worktree`, directory path, or `cmd:PROG ARGS` |
| `--range BASE..HEAD` | — | Measure every distinct commit in a range and attribute moved cases |
| `--probe-src MODE` | `current` | Probe source per side: `current` (checkout's probe), `each` (each side's own), or `a=PATH,b=PATH` |
| `--odin PATH` | `$ODIN` or `odin` | Path to the Odin compiler binary |
| `--only GLOB[,GLOB]` | all cases | Filter probe cases by exact name or glob |
| `--rounds N` | `7` | Number of interleaved wall rounds |
| `--min-ms N` | `40` | Calibration target milliseconds per case |
| `--target host,x86` | `host` | Comma-separated targets (`--tier N` forces x86 `-define:TIER=<n>`) |
| `--opt speed\|minimal\|none` | `speed` | Odin optimization level (`--define K=V` adds `-define:K=V`) |
| `--control MODE` | `builtin` | Control-loop normalization: `builtin` (harness loop), `none`, or an external command |
| `--sym REGEX` / `--no-asm` | all symbols | Filter or skip disassembly diffing (`a.asm`, `b.asm`, `asm.diff`) |
| `--profile` | off | Run a separate hotspot sampling pass (`--profiler auto\|sample\|xctrace\|perf`) |
| `--profile-seconds N` | `2` | Sampling duration in seconds per side when `--profile` is enabled |
| `--out DIR` | `build/bench/runs/...` | Directory for `summary.md`, `result.json`, `parity.diff`, asm, and profiles |

### Measurements, counters, and verdicts

Each probe imports `bench "bench:harness"` (`bench/harness/harness.odin`):

- **Calibration & slicing:** After 3 warm-up calls, each case calibrates an iteration count to `--min-ms` (or uses
  `STURY_BENCH_ITERS`) and runs 8 slices per round. Before each slice, the harness times a fixed-work control loop
  (`control_work`) and scores the slice as `dt / ctrl_ns` so transient host load spikes cancel out.
- **Deterministic hardware counters:** Each timed slice reads retired instructions and cycles via
  `proc_pid_rusage(..., .V4)` on macOS (`bench/harness/counters_darwin.odin`) or `perf_event_open` user-space
  `INSTRUCTIONS` and `CPU_CYCLES` on Linux (`bench/harness/counters_linux.odin`). Under Rosetta (`x86-rosetta`), counters
  reflect translated instructions, so the runner reports them for inspection but disables counter-driven verdicts/flags.
- **Allocation tracking:** After the timed loop, one extra call runs under `mem.Tracking_Allocator` to record
  `mem_peak` (bytes) and `mem_allocs` (count).
- **Parity check:** Every case returns a 64-bit checksum and optional `PARITY` string. Any mismatch between sides writes
  `parity.diff` and exits with code `2`.
- **Verdict rules (`bench/runner/verdict.py`):**
  - `faster` / `slower`: median wall speedup clears `±3%` (`WALL_THRESHOLD = 0.03`) over at least 3 rounds with every
    round on the same side. Any `slower` case exits with code `3`.
  - `layout`: wall moved past `±3%` consistently, but native retired instructions stayed within `max(0.2%, insns_spread)`
    — indicates code-layout or alignment sensitivity rather than a change in work done.
  - `noise`: wall stayed inside threshold. If native instructions moved past `max(0.5%, 2 * insns_spread)`, the runner
    attaches an `insn+` or `insn-` flag.

Every run writes `summary.md`, `result.json`, `a.asm`, `b.asm`, and `asm.diff` into `build/bench/runs/<timestamp>-<pid>/`.

### Committed probes (29)

All 29 probes under `bench/probes/` are checked by `make lint` and `stury-bench check`:

| Group | Probes |
| --- | --- |
| Core & primitives | `kernel_scan`, `spell`, `regex`, `tape`, `hook`, `build` |
| Operations & rendering | `write`, `edit`, `diff`, `css`, `typed`, `render` |
| Query & engine | `query`, `jq`, `jsonpath`, `engine` |
| Schema & models | `rules`, `check`, `schema`, `ddl`, `model` |
| Formats | `json`, `dsv`, `toml`, `yaml`, `xml`, `html`, `cbor`, `msgpack` |

### Adding a probe

1. Create `bench/probes/<name>/main.odin` with `package <name>_probe` and `import bench "bench:harness"`.
2. Guard fixture setup with `if bench.selected("case_a", "case_b")` so `--only` skips unneeded setup.
3. Run each case with `bench.run(name, bytes_per_iter, fn)` or `bench.run_with(name, bytes_per_iter, &data, fn, parity)`,
   returning a deterministic `u64` checksum folded from the operation's output so LLVM cannot dead-code-eliminate the work
   and the runner can verify parity.
4. Check and run it:

```sh
uv run --frozen --project bench stury-bench check
make bench-ab PROBE=<name>
```

---

## Part 2: Cross-Tool Benchmark Suite Plan (0.3.x)

The published cross-tool comparisons in [docs/benchmarks.md](../docs/benchmarks.md) currently run from external scripts.
During 0.3.x, we will promote that suite into a self-contained, reproducible harness under `bench/` alongside the A/B
runner.

### Architecture

```text
bench/
├── fixtures.toml                 # Pinned SHA-256 manifest for generated & downloaded inputs
├── fixtures/                     # Gitignored cache populated by `stury-bench fetch`
├── harness/                      # Existing Odin A/B harness + shared timing helper for C/Rust/Py
├── probes/                       # Existing 29 A/B probes
├── peers/                        # Pinned CMake (C/C++), Cargo (Rust), and uv (Python) drivers
├── lanes/
│   ├── doc/lane.toml             # Validate, DOM build, read-all, key-lookup (all formats)
│   ├── paths/lane.toml           # Single-field find/stop-early, multi-match scan, prebuilt query
│   ├── typed/lane.toml           # Struct unmarshal (borrow & copy)
│   ├── write/lane.toml           # Document write & struct marshal (compact, pretty, canonical)
│   ├── records/lane.toml         # NDJSON, CSV/TSV, YAML streams, CBOR/MessagePack sequences (1T/6T)
│   ├── edit/lane.toml            # Byte-preserving scalar and structural overlay commits
│   ├── schema/lane.toml          # JSON Schema verdict & all-errors across 18 supported schemas (19 in corpus)
│   ├── model/lane.toml           # Streaming validated model load (valid/invalid) & dump
│   └── cli/lane.toml             # End-to-end CLI workflows via hyperfine
└── runner/                       # Extended with `fetch`, `cross`, and `report` subcommands
```

### 1. Pinned fixture manifest (`bench/fixtures.toml` + `stury-bench fetch`)

- **`[generated]` section:** Deterministic seeded Python generators for all synthetic shapes (`logs`, `wide`, `nested`,
  `deep`, `escape`, `utf8`, `longtext`, `pretty`, `docs.ndjson`, `logs.ndjson`, `twitter.ndjson`, `table.csv`,
  `table.tsv`, `text.csv`, `wide.csv`, `logs.{jsonc,json5,yaml,toml,xml,html,cbor,msgpack}`, `logs.seq.{cbor,msgpack}`,
  `model/{logs,twitter}.{valid,invalid}.ndjson`, `schema/applicator.*`), each pinned by SHA-256. Cross-format copies are
  written by pinned Python libraries, never by stury itself.
- **`[[download]]` section:** Exact commit URLs or immutable `web.archive.org` snapshots plus SHA-256 digests for
  external corpora (`twitter.json`, `citm_catalog.json`, `canada.json`, `sourcemeta-research/jsonschema-benchmark`
  schemas and instances, Kubernetes YAML manifests, Stripe OpenAPI, Cargo/uv lockfiles, OpenStreetMap XML, WHATWG HTML,
  and Wikipedia pages). External files are fetched on demand into gitignored `bench/fixtures/`, never committed.
- **`stury-bench fetch [--check]`:** Downloads missing files, runs generators, verifies every SHA-256, and exits
  non-zero on any mismatch.

### 2. Unified lane definitions and peer build matrix

Each `bench/lanes/<lane>/lane.toml` declaratively specifies its fixtures, rows, parity rule, and arm definitions. A
single build matrix under `bench/peers/` compiles all external peers from pinned versions with host-native vector flags
(`-march=native` / `-mcpu=native`, `-O3 -DNDEBUG`, Rust Fat LTO, `codegen-units = 1`), skipping any arm whose toolchain
is absent with an explicit note:

| Domain | External peers |
| --- | --- |
| JSON | `simdjson`, `yyjson`, `sonic-rs`, `serde_json` |
| Schema & Model | `Blaze`, `jsonschema` (Rust), `boon`, `pydantic`, `msgspec`, `garde` |
| DSV | `simd-csv`, Rust `csv`, Python `csv` |
| TOML | `toml++`, `toml11`, Rust `toml`, `toml_edit`, `tomllib` / `tomli_w` |
| YAML | `rapidyaml`, `libfyaml`, `libyaml`, `saphyr`, `serde_yaml_ng` |
| XML | `pugixml` (`_nv`), `libxml2`, `expat`, `roxmltree`, `quick-xml` (`_nv`) |
| HTML | `lexbor`, `gumbo`, `html5ever`, `scraper`, `lol_html` |
| CBOR & MessagePack | `ciborium`, `minicbor`, `tinycbor`, `QCBOR` (`_nv`), `libcbor` (`_nv`), `rmp-serde` / `rmpv`, `msgspec` |
| CLI | `jq`, `jaq`, `gojq`, `mlr`, `qsv`, `dasel`, `xmllint`, `htmlq` |

Non-validating peers (such as `pugixml`, `quick-xml`, `QCBOR`, `libcbor`, or `simdjson::iterate_many`) are explicitly
tagged `_nv` in `lane.toml` and in generated tables.

### 3. Mandatory pre-timing parity gate

- Every library driver outputs a canonical 64-bit FNV-1a checksum (`check=...`) over every decoded value, written byte,
  record count, or schema verdict bitset.
- Every CLI arm hashes canonicalized stdout and verifies exit status against `stury`.
- `stury-bench cross` runs a parity pass for every row before any timing round begins and refuses to publish timings for
  any row that disagrees. Rows with known formatting-only differences (for example exponent or escape spelling in
  `write`) must declare `parity = "unchecked"` with a mandatory `reason` string in `lane.toml`.

### 4. Interleaved execution (`stury-bench cross`), JSON schema, doc generation, and nightly trends

- **Execution:** `stury-bench cross [lane...] [--rounds N] [--rows ...] [--arms ...]` acquires
  `build/bench/timing.lock`, runs `N` interleaved rounds (each arm executes median-of-10 timed calls after 2 warm-ups;
  CLI rows run `hyperfine --warmup 2 --min-runs 5 -N`), records best-of-rounds throughput/latency, and captures median
  peak RSS via `wait4` (killing any child exceeding a configurable RSS ceiling).
- **Result schema (`result.json`):** Stores `schema_version`, `date`, `git_sha`, `host` (CPU, cores, OS, arch),
  `compiler` (Odin version and flags), `tool_versions`, and `lanes[].rows[]` with per-arm `gb_per_s`, `ns`, `rss_bytes`,
  `parity`, and `ratio_vs_stury`.
- **Automated `docs/benchmarks.md` generation:** `stury-bench report <result.json> --write-docs` renders the Markdown
  tables, per-lane geometric means, and tool-version footnotes directly from `result.json` so published numbers stay
  mechanically tied to measured artifacts.
- **Nightly hardware-counter tracking:** Extend `.github/workflows/nightly.yml` to run the 29 A/B probes on a pinned
  machine and archive per-commit instruction and cycle totals from `result.json`, alerting on creeping instruction
  regressions that stay below single-PR wall noise.

### Rollout roadmap

The cross-tool harness lands in three stages:

- **Fixtures and CLI lane:** `bench/fixtures.toml`, seeded Python generators, `stury-bench fetch`, and
  `bench/lanes/cli/lane.toml` with the SHA-256 parity gate and `hyperfine` runner.
- **JSON, Schema, and Model lanes:** `bench/peers/` (CMake, Cargo, and `uv`), shared timing helpers,
  `stury-bench cross`, and the `doc`, `paths`, `typed`, `records`, `write`, `schema`, and `model` lanes for JSON.
- **Remaining format lanes and reporting:** DSV, TOML, YAML, XML, HTML, CBOR, and MessagePack rows across `doc`,
  `paths`, `typed`, `records`, `write`, and `edit`, followed by `stury-bench report --write-docs` and nightly
  hardware-counter trend tracking.
