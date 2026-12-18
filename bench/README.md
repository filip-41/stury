# Benchmarks

This directory holds stury's deterministic A/B benchmark harness (`stury-bench`), its 43 committed Odin probes,
pinned fixture generator/fetcher (`bench/fixtures.toml`), and the cross-tool CLI suite (`bench/peer/`).
Published cross-tool figures are in [docs/benchmarks.md](../docs/benchmarks.md).

Run all commands from the repository root. `bench/` is a [uv](https://docs.astral.sh/uv/) project (`bench/pyproject.toml`,
entry point `stury-bench`, subcommands `ab`, `check`, and `fixtures`):

```text
bench/
├── pyproject.toml   # uv project manifest (`stury-bench` entry point)
├── uv.lock          # pinned Python lockfile
├── fixtures.toml    # SHA-256 manifest for generated and downloaded fixtures
├── harness/         # Odin timing, control-loop, parity, and hardware-counter harness
├── peer/            # Cross-tool CLI parity and benchmark suite (`run.py`, `cases.toml`)
├── probes/          # 43 committed Odin A/B probes
├── runner/          # `stury-bench ab`, `check`, and `fixtures` Python runner
└── tools/check_ir/  # Compiles JSON Schemas into IR for `bench/probes/check`
```

---

## Using the A/B Harness (`stury-bench ab` and `stury-bench check`)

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
| `--odin PATH` | `$ODIN` or `odin` | Path to the Odin compiler binary (`--odin-a` / `--odin-b` override per side) |
| `--only GLOB[,GLOB]` | all cases | Filter probe cases by exact name or glob |
| `--rounds N` | `7` | Number of interleaved wall rounds |
| `--min-ms N` | `40` | Calibration target milliseconds per case |
| `--target host,x86` | `host` | Comma-separated targets (`--tier N` forces x86 `-define:TIER=<n>`) |
| `--opt speed\|minimal\|none` | `speed` | Odin optimization level (`--define K=V` adds `-define:K=V`) |
| `--control MODE` | `builtin` | Control-loop normalization: `builtin` (harness loop), `none`, or an external command |
| `--asm` / `--sym REGEX` | off | Opt into disassembly diffing (`a.asm`, `b.asm`, `asm.diff`); `--sym` implies `--asm` |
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

### Committed probes (43)

All 43 probes under `bench/probes/` are checked by `make lint` and `stury-bench check`:

| Group | Probes |
| --- | --- |
| Core & primitives | `kernel_scan`, `spell`, `regex`, `zstd`, `bzip2`, `encoding`, `tape`, `hook`, `build`, `bstury` |
| Operations & rendering | `write`, `edit`, `diff`, `css`, `typed`, `render` |
| Query & engine | `query`, `jq`, `jsonpath`, `xpath`, `sql`, `sq`, `engine` |
| Schema & models | `rules`, `check`, `schema`, `ddl`, `model`, `xsd` |
| Formats | `json`, `dsv`, `toml`, `dotenv`, `ini`, `hcl`, `yaml`, `xml`, `html`, `cbor`, `msgpack`, `arrow`, `parquet`, `sheet` |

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

## Materializing Benchmark Fixtures

`bench/fixtures/` is gitignored because third-party corpus files carry their publishers' licenses and generated files
total several hundred MiB. Anyone cloning the repository can materialize the exact SHA-256-pinned corpus in one command
(used by `bench/peer/run.py --mode full` and the 21 fixture-backed Odin probes):

```sh
# Fetch pinned remote corpus/natural/schema files, generate deterministic fixtures, and compile check-ir:
make bench-fixtures

# Equivalent direct CLI commands:
uv run --frozen --project bench stury-bench fixtures --check-ir
uv run --frozen --project bench stury-bench fixtures --generated-only        # offline synthetic fixtures only
uv run --frozen --project bench stury-bench fixtures --group corpus          # simdjson-data JSON corpus only
uv run --frozen --project bench stury-bench fixtures --check                 # verify SHA-256 hashes without writing
```

All generated files and remote downloads are verified against [bench/fixtures.toml](fixtures.toml) and cached across
runs (pass `--force` to regenerate).

---

## Cross-Tool Comparisons

- **CLI peers (`bench/peer/`):** builds local synthetic fixtures (**52 cases** across `jq`, `schema`, `csv`, `tsv`,
  `yaml`, `toml`, `xml`, `html`, `sql`, `parquet`, `arrow`, `cbor`, `msgpack`, `json5`, `sheet`, `hcl`, `ini`,
  `dotenv`, `xpath`, `jsonpath`, `edit`, `xsd`, `compress`, `multifile`, `fmt`, and `ops`), or runs `--mode full
  --fixtures bench/fixtures` for the unified **102-case, 27-suite** corpus (all 62 `cases.toml` cases + 2 32 MiB NDJSON
  showcase cases + 38 full-corpus 0.4.x format, query, edit, compression, conversion, XSD, multi-file, and ops cases),
  checks output parity against `stury`, and times both auto-threaded and `--threads 1` runs against every installed peer
  (`jq`, `jaq`, `gojq`, `yq` v4, `dasel` v3, `qsv`, `mlr`, `duckdb`, `xmllint`, `htmlq`, `xmlstarlet`, `pup`). Uses
  `hyperfine` when installed, falling back to Python timing (`--timer python`).

  ```sh
  make build-cli
  make bench-peer                                                              # self-contained 52-case synthetic suite
  python3 bench/peer/run.py --verify-only                                      # parity check only
  python3 bench/peer/run.py --suite jq,edit,sql --size-scale 0.25              # filtered subset
  make bench-fixtures && python3 bench/peer/run.py --mode full                 # full 102-case, 27-suite corpus
  ```

  `.github/workflows/bench-peer.yml` runs the same suite on Linux x86-64 (`ubuntu-24.04`) and ARM64
  (`ubuntu-24.04-arm`).
- **External library binary against a stury probe:** pass `--a 'cmd:...'` to `stury-bench ab`:

  ```sh
  uv run --frozen --project bench stury-bench ab json --a 'cmd:./other_bench --json' --b worktree
  ```
