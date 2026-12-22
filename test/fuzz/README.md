# stury Fuzzing Suite

Coverage-guided, leak-checked fuzzing across every `stury` surface using **Odin LLVM IR → LLVM 22 `default<O1/O2>,sancov-module,asan` → libFuzzer + ASan/LSan/TSan**.

## Architecture

- **Proper-Order LLVM SanitizerCoverage (`tools/run_fuzz.py`)**: Emits un-ASan'd per-module Odin LLVM IR (`-build-mode:llvm-ir -use-separate-modules -define:STURY_ASAN=true`), runs `opt -passes="default<O1/O2>,sancov-module,asan"` on stury allowlisted modules (and `default<O1/O2>,asan` on stdlib/harness modules), pipes bitcode directly into `llc` (`-function-sections -data-sections`), archives per-group static libraries with source-signature skip and bounded caches, and links [driver.c](driver.c) with `-Wl,-dead_strip` / `-Wl,--gc-sections`. Running `default<O1/O2>` before `sancov-module` and `sancov-module` before `asan` eliminates stack-local ASan checks, ASan shadow-byte edge counters, and `(0, 0)` TORC pollution.
- **Per-Iteration Leak & Temp-Allocator Guard ([runtime.odin](harness/common/runtime.odin))**: Every Odin fuzz entry wraps execution in a lock-free (single-threaded) or mutex-guarded (`parallel`) `Fuzz_Allocator` that traps on any memory leak or bad/double free with exact source call-sites, and poisons `context.temp_allocator` for library targets (`allow_temp = false`).
- **Real Coverage Assertion**: Every libFuzzer campaign asserts that peak `cov:` meets the target's minimum threshold so broken instrumentation fails loudly.

## Target Matrix (6 Suites, 41 Targets, 23 Lean Groups)

| Suite | Group(s) | Targets | What It Tests |
| :--- | :--- | :--- | :--- |
| **codecs** | `zstd`, `compress`, `columnar`, `sheet`, `bstury` | `zstd`, `encoding`, `compress`, `parquet`, `arrow`, `sheet`, `bstury` | Zstd/Bzip2/multi-codec decompression & binary-safe dict round-trip, UTF-8/16/32 & Latin-1/Windows-1252 transcoding, Parquet/Arrow decode/scan/stats-pushdown/find/records & value-diff round-trip, raw & container-aware ZIP XLSX/ODS + `xlsx_stream` records + surgical `xlsx_patch`/`ods_patch`, `.bstury` wire container validation/scan/records & round-trip |
| **formats** | `text`, `markup`, `binary` | `json`, `toml`, `dsv`, `hcl`, `ini`, `dotenv`, `yaml`, `xml`, `html`, `cbor`, `msgpack` | Bidirectional `validate` == `build` parity, all 6 `Duplicates` policies, write/re-parse semantic round-trip (NaN-aware), cross-format `X -> Y` fact conservation, `render` aligned tables & Markdown, XML XInclude (`xpointer` + `transcode` + `.Security` confinement) |
| **ops** | `edit`, `diff`, `html_rw` | `edit`, `diff_patch`, `fmt_range`, `html_rewrite` | Dynamic path-harvesting overlays across all 19 editable formats (including ODS/XLSX, container ops, `overlay_apply_jq`, splice-vs-reflow parity), engine-free RFC 6902 & RFC 7396 diff/patch round-trip, `format_range` semantic preservation, streaming `html.Rewriter` chunk-boundary invariance |
| **query** | `regex`, `peg`, `query`, `jsonpath`, `markup_query` | `regex`, `peg`, `jq`, `sql`, `sq`, `jsonpath`, `xpath`, `css` | Onig/ECMA/I-Regexp DFA-vs-VM differential + `regex.sample`, `~peg` grammar compile/match/event/memo differential, `jq`/`sql`/`sq` unlocked fast-path vs serial-whole differential + columnar SQL/Parquet + `Aux_Source` multi-table joins + `~embeds` (`~sq`), `sq` `update` lossless splice-vs-reflow & `overlay_apply_sq` + `check`/`shape` `sq_check`-vs-`sq_check_doc` parity + universal `search`, engine-free `jsonpath` fast-vs-general differential + RFC 9535 singular path checks, `xpath` namespaces, `css` order/uniqueness |
| **schema** | `schema`, `typed` | `schema_json`, `schema_ops`, `schema_ddl_xsd`, `typed_model` | JSON Schema / DDL (+ foreign keys) / XSD / DTD 3-way parity across JSON/YAML/TOML/CSV/XML/CBOR, `infer`/`sample`/`compare` prover soundness + `schema.write_schema` + `gen.write_odin`, 11-format typed `unmarshal`/`marshal` + full `model` streaming/direct/partial-stream/union/patch/redact suite |
| **runtime** | `engine`, `cli`, `cli_config`, `capi` | `partial_scan`, `parallel`, `streaming`, `serve`, `cli_stream`, `cli_config`, `capi_hostile` | Demand-driven `find`/`scan` vs `build`+`query` + `check_filter_paths`, 1T-vs-4T `host.Pool` determinism (`validate`/`build`/`records`/`json.unmarshal`/Parquet/Arrow/CBOR/MsgPack under ASan + TSan), `tape.Pieces` window invariance & framed records, hermetic `stury serve --stdio`, `stury --stream` streaming JSON parser, isolated `cli_config`, hostile C ABI caller |

## Common Commands

```sh
# Fast 5s smoke sweep across representative targets
make fuzz-smoke

# Deterministic ASan replay of every corpus seed and regression repro
make fuzz-replay

# Run one suite or specific targets
python3 tools/run_fuzz.py --targets codecs --seconds 30
python3 tools/run_fuzz.py --targets html_rewrite,regex --seconds 60 --opt speed

# Multi-core parallel fuzzing
python3 tools/run_fuzz.py --targets parquet --seconds 120 --fork 4

# ThreadSanitizer replay on parallel target
python3 tools/run_fuzz.py --targets parallel --sanitize thread --replay

# ASan + UBSan replay on a target
python3 tools/run_fuzz.py --targets bstury --sanitize address,undefined --replay

# Replay a single crash artifact
python3 tools/run_fuzz.py --targets html_rewrite --repro build/fuzz/artifacts/html_rewrite-crash-...

# Regenerate initial seed corpora and dictionaries
python3 tools/seed_fuzz_corpus.py
```

## Regression Workflow

1. Reproduce with `--repro <artifact>` and minimize if needed.
2. Copy the minimized repro into `test/fuzz/regressions/<target>/<descriptive_name>`.
3. Fix the root cause and add a targeted unit test in the owning package's `test/` directory.
4. Confirm `make fuzz-replay FUZZ_TARGETS=<target>` passes with zero crashes and zero leaks.
