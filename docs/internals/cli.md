# Command-Line Interface (`cli`)

`cli` is the standalone `stury` executable built over `engine`, `host`, `jq`, `jsonpath`, `sql`, `lib/core/tape`, `lib/query`, and `lib/schema/{schema,ddl,xsd,model,gen}`. It never imports format packages directly; format detection, dispatch, execution routing, and rendering all go through `engine`.

## Entrypoint, Configuration, and File Discovery

- **Entrypoint and argument parsing (`main.odin`, `args.odin`, `args_parse.odin`, `args_validate.odin`, `args_help.odin`):** `main.odin` parses flags into `Options`, guards terminal and binary output, configures color (`NO_COLOR`, `-C`/`-M`), lazily spins up a `host.Pool` when inputs justify parallelism, and dispatches to the active subcommand (`Run`, `Check`, `Fmt`, `Edit`, `Schema`, `Diff`, `Completions`, `Config`, `Serve`).
- **Project configuration and discovery (`config*.odin`, `walk*.odin`, `completions*.odin`):** `config.odin`, `config_load.odin`, `config_model.odin`, `config_policy.odin`, `config_validate.odin`, and `config_inspect.odin` discover and validate project config files (rules, schemas, defaults) and drive `stury config`. `walk.odin`, `walk_glob.odin`, and `walk_git.odin` handle recursive directory walks, glob matching, and `.gitignore` filtering. `completions.odin` and `completions_shells.odin` generate bash, zsh, and fish completion scripts.

## I/O, Streams, and System Helpers

Files: `io_sys.odin`, `io_input.odin`, `io_files.odin`, `io_stream.odin`, `io_mmap_{unix,windows,other}.odin`, `io_zone_{libc,wasi}.odin`, `io_follow*.odin`.

- **`Input_View` (`io_input.odin`, `io_mmap_*.odin`):** Maps regular read-only files at or above `MMAP_MIN_BYTES` (16 KiB) with `mmap` on Unix and `MapViewOfFile` on Windows. Stdin, pipes, small or empty files, `--in-place` targets, and buffers whose ownership moves into a document fall back to heap reads.
- **`Out_Stream` (`io_stream.odin`):** Buffers stdout writes in `engine.WRITE_SINK_BYTES` (64 KiB) chunks with `--unbuffered` support, `--each` filename prefixes, and sticky I/O error tracking.
- **`Byte_Stream` (`io_stream.odin`):** Bounded-memory line (`-R`, `inputs`) and delimited record (NDJSON and RFC 7464 `--seq`) streaming over files or stdin using SIMD `bytes.index_byte` delimiter scans. Compaction runs before scanning or refilling so slices returned by `byte_stream_next_raw_line` stay valid until the next `byte_stream_next_*` or `byte_stream_close` call.
- **Follow mode and atomic writes (`io_follow*.odin`, `io_files.odin`, `io_sys.odin`):** `io_follow.odin` and `io_follow_run.odin` tail growing files with platform watchers (`io_follow_unix.odin`, `io_follow_windows.odin`, `io_follow_other.odin`). `atomic_write_file` creates a temp file, applies `fchmod`, syncs, closes, and renames for `--in-place` and `--plan-out`. `Zone_Cache` caches local timezone lookups via `localtime_r` / `_localtime64_s` (`io_zone_libc.odin`), answering UTC on WASI (`io_zone_wasi.odin`).

## Query Execution

Files: `query_run.odin`, `query_compile.odin`, `query_state.odin`, `query_preload.odin`, `query_fast.odin`, `query_hint.odin`, `query_eval.odin`, `query_each.odin`, `query_hook.odin`, `query_special.odin`, `query_writers.odin`, `query_stream.odin`, `query_stream_json.odin`, `query_stream_json_step.odin`.

- **Compilation and shared state (`query_compile.odin`, `query_state.odin`, `query_preload.odin`):** Compiles jq, JSONPath, or SQL queries lazily, resolving executable and working directories only when `-L` or module/origin builtins appear. `Shared_Query_State` holds immutable compiled programs, preloaded `--arg`/`--argjson`/`--rawfile`/`--slurpfile`/`--with` inputs, lazy `$ENV` capture via `jq.used_globals_of`, and the worker pool. Each worker keeps a reusable `Query_Worker` (`query.Heap`, `jq.Run`/`jsonpath.Run`, `Render_Scratch`, and `Hook_Ctx`).
- **Engine routing and evaluation (`query_run.odin`, `query_fast.odin`, `query_hint.odin`, `query_eval.odin`, `query_each.odin`):** `query_fast.odin` wires `engine.decide` and `engine.execute` / `engine.execute_files` across `.Projection_Direct` (compact JSON, raw `-r`, CSV, TSV), `.Spine_Parallel`, `.Conditional_Whole`, `.Records_Parallel`, `.Records_Serial`, `.Scan`, `.Whole`, and `.Files_Parallel`. `need_record_index` is enabled only when the query reads `input_line_number` or `input_filename`. `query_eval.odin` bridges engine callbacks to `query.Heap` and `Render_Config`, preserving deterministic exit codes and first-error order via `(file_index, byte_offset, record_index)`.
- **Streaming and `--stream` (`query_stream.odin`, `query_stream_json.odin`, `query_stream_json_step.odin`, `query_special.odin`):** Handles `input`/`inputs` hooks (`query_hook.odin`), bounded-memory stdin NDJSON/RFC 7464 streaming (`stream_stdin_delim`, using partial `engine.scan` demand with taint fallback on NDJSON), `--null-input`, `--raw-input`, `--slurp`, and `--each`. `Json_Streamer` is an incremental O(depth)-memory JSON parser for `--stream` / `--stream-errors` that emits `[path, value]` leaf and `[path]` close events straight from `Byte_Stream`, keeps duplicate keys, tracks line/column numbers, and supports `--seq` resync.

## Rendering and CI Reports

- **Value rendering (`render.odin`, `render_formats.odin`, `query_writers.odin`):** `render.odin` is an iterative JSON serializer with reusable `Render_Scratch` stacks, bulk-space/tab indentation, single-pass `append_fast_json_node` (checking non-canonical escapes only on `SPELLING_DECODE` nodes), `-S` sorted keys, `-a` ASCII escaping, `-r`/`-j`/`--raw-output0`, ANSI color (`$JQ_COLORS`), and `--where` source prefixes. `render_formats.odin` handles token emission (`value_emit_tokens`), non-JSON format output (`write_value_as_format`, reconciling overlays when formats share facts), `engine.Dsv_Writer` rows, and `Render_Table_Writer` (`--to table` / `--to markdown`).
- **CI reports and baselines (`report_ci*.odin`, `baseline.odin`, `unified_diff.odin`):** `report_ci.odin`, `report_ci_emit.odin`, `report_ci_junit.odin`, and `report_ci_record.odin` format diagnostics as `lines`, `basic`, RFC 9457 `problem`, `json`, `sarif`, `github`, `gitlab`, and `junit`. `baseline.odin` suppresses known issues against saved baselines; `unified_diff.odin` renders unified text diffs for `--diff`.

## Subcommand Verbs and Server Mode

- **Shared helpers (`verbs.odin`, `verbs_quarantine.odin`, `verbs_schema_load.odin`):** `--quarantine` JSONL writing, path-contained `$ref` schema loading (JSON Schema, YAML, TOML, SQL DDL, XSD/DTD), atomic commit helpers, and diagnostic formatting.
- **Check (`verb_check.odin`, `verb_check_schema.odin`, `verb_check_par.odin`, `verb_check_filter.odin`):** `stury check` runs syntax checks, duplicate-key checks, check filters, and schema validation. NDJSON inputs parallelize across wave-bounded newline chunks via `host.Pool` with deterministic ordered output.
- **Format, edit, diff, schema (`verb_fmt.odin`, `verb_fmt_run.odin`, `verb_edit.odin`, `verb_edit_modes.odin`, `verb_edit_patch.odin`, `verb_diff.odin`, `verb_schema.odin`):** `stury fmt` formats or converts files (`--check`, `--in-place`). `stury edit` applies format-preserving overlay edits and patches (`--reflow`, `--diff`, `--in-place`). `stury diff` computes structural diffs, RFC 6902 patches, `--shape`, and schema compatibility checks. `stury schema` runs `infer`, `sample`, `odin`, `check`, and `diff`.
- **Persistent server (`serve.odin`, `serve_cache.odin`, `serve_compile.odin`, `serve_handlers.odin`, `serve_op_check.odin`, `serve_op_convert.odin`, `serve_op_query.odin`, `serve_unix.odin`, `serve_stub.odin`):** `stury serve` speaks a line-delimited NDJSON request/response protocol over stdio or Unix domain sockets (`serve_unix.odin`, with `serve_stub.odin` on non-Unix targets). It caches compiled schemas and queries (`serve_cache.odin`, `serve_compile.odin`) across requests for check, convert, and query operations.

## Build and Linking

`Makefile` links the release binary (`build-cli`) with dead-stripping: `-Wl,-dead_strip_dylibs -Wl,-dead_strip -Wl,-no_exported_symbols` followed by `strip -x` on Darwin, and `-Wl,--as-needed -Wl,--gc-sections` on Linux.
