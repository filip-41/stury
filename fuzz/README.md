# Fuzzing stury (`fuzz/`)

libFuzzer + AddressSanitizer harnesses over the C ABI (`libstury`, `capi/stury.h`), covering all 19 format specs,
overlay edits, jq/JSONPath queries, and JSON Schema validation. Compile with `-DSTURY_FUZZ_STANDALONE` for standalone
reproduction or AFL++.

## Targets

| Target | Source | Exercises |
| --- | --- | --- |
| `parse` | [fuzz_parse.c](fuzz_parse.c) | `stury_format_detect`, `stury_validate` vs `stury_build` syntax parity, and round-trip `stury_write` validity across all 19 formats |
| `edit` | [fuzz_edit.c](fuzz_edit.c) | `stury_build`, `stury_overlay_new`, RFC 6901 edits, `stury_overlay_commit` (`reflow=false` and `reflow=true`), and output syntax re-validation |
| `query_schema` | [fuzz_query_schema.c](fuzz_query_schema.c) | `stury_jq_compile`/`eval`, `stury_jsonpath_compile`/`eval`, and `stury_schema_compile`/`check` under tight step and memory budgets |

Seed inputs live in `fuzz/corpus/{parse,edit,query_schema}/`.

Note on instrumentation: `libstury` is compiled with Odin's `-sanitize:address` (plus LSan on Linux). Odin does not
currently expose LLVM sanitizer-coverage flags (`-fsanitize-coverage`), so mutation inside `libstury` is corpus-guided
rather than edge-coverage-guided until compiler support lands.

## Running locally

Requires LLVM Clang with libFuzzer (`brew install llvm@22` on macOS, since Apple Clang omits libFuzzer; `clang-22` on
Linux) and Odin:

```sh
# 5-second smoke run per target (all 3 targets)
make fuzz-smoke

# Longer local campaign or specific targets
python3 tools/run_fuzz.py --targets parse,edit --seconds 60
python3 tools/run_fuzz.py --targets query_schema --seconds 60
```

## AFL++ and standalone reproduction

Compile any target with `-DSTURY_FUZZ_STANDALONE` to replay crash files or drive with AFL++:

```sh
# After building libstury in build/fuzz/
afl-clang-fast -std=c11 -O1 -fsanitize=address -DSTURY_FUZZ_STANDALONE \
  fuzz/fuzz_parse.c build/fuzz/libstury.so -Wl,-rpath,build/fuzz -o build/fuzz/afl_parse
afl-fuzz -i fuzz/corpus/parse -o build/fuzz/afl-out -- build/fuzz/afl_parse @@
```

## CI schedule and crash policy

- `.github/workflows/fuzz.yml` runs all three targets weekly (Sunday 04:00 UTC) and on `workflow_dispatch` on
  `ubuntu-24.04` under ASan/LSan.
- Any crash, sanitizer error, or timeout uploads the reproducer from `build/fuzz/artifacts/`.
- Confirmed crash inputs are minimized, added as regression tests or seed inputs, and fixed before release.
