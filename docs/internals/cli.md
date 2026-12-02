# Command-Line Interface (`cli`)

`cli` is the standalone `stury` executable built strictly over `engine`, `host`, `jq`, `jsonpath`, `lib/core/tape`,
`lib/query`, and `lib/schema/{schema,ddl,model}`. It never imports format packages directly; all format detection,
dispatch, execution routing, and rendering go through `engine`.

## Package Layout

- **Entrypoint & Argument Parsing (`main.odin`, `args.odin`, `args_parse.odin`)**:
  - `main.odin` parses flags into `Options`, handles terminal/binary-output safety guards, configures color mode
    (`NO_COLOR`, `-C`/`-M`), lazily initializes a `host.Pool` when needed, and dispatches to the selected command
    (`Run`, `Check`, `Fmt`, `Edit`, `Diff`, `Schema`).
  - `args.odin` and `args_parse.odin` define `Options`, parse short/long flags and `--with` / `--key` / `--redact`
    specifiers, validate flag combinations across format families, and print help/version output.
- **I/O, Streams & System Helpers (`io_sys.odin`, `io_stream.odin`, `io_mmap_*.odin`)**:
  - `Input_View` (`read_input_view` / `input_view_release`) maps regular read-only files at or above
    `MMAP_MIN_BYTES` (16 KiB) via `mmap` on Unix (`io_mmap_unix.odin`) and `MapViewOfFile` on Windows
    (`io_mmap_windows.odin`), falling back to heap reads (`io_mmap_other.odin`) for stdin, pipes, small/empty
    files, `--in-place` targets, and buffers whose ownership transfers into a document.
  - `Out_Stream` buffers stdout writes in `engine.WRITE_SINK_BYTES` (64 KiB) chunks with `--unbuffered` support,
    `--each` filename prefixes, and sticky I/O error tracking.
  - `Byte_Stream` provides bounded-memory line (`-R`, `inputs`) and delimited record (NDJSON / RFC 7464 `--seq`)
    streaming from files or stdin using SIMD `bytes.index_byte` delimiter scanning. Compaction runs before
    scanning or refilling so slices returned by `byte_stream_next_raw_line` remain valid until the next
    `byte_stream_next_*` or `byte_stream_close` call.
  - `Rec_Loop` wraps `engine.records_open` / `tape.records_find` for framed streams (`Lines`, `Seq`, `Concatenated`,
    tabular rows).
  - `atomic_write_file` performs atomic temp-file create, `fchmod`, `sync`, `close`, and `rename` for `--in-place`
    and `--plan-out`.
  - `Zone_Cache` caches cross-platform local timezone lookups (`localtime_r` / `_localtime64_s`).
- **Query Execution (`query_run.odin`, `query_state.odin`, `query_eval.odin`, `query_stream.odin`, `query_stream_json.odin`, `query_fast.odin`)**:
  - `query_run.odin` compiles jq filters lazily—resolving executable and working directories only when `-L`
    or module/origin builtins are present—and orchestrates sequential, streaming, and multi-file execution.
  - `query_state.odin` holds immutable per-run `Shared_Query_State` (compiled programs, preloaded `--arg`/`--argjson`/
    `--rawfile`/`--slurpfile`/`--with` inputs, lazy `$ENV` capture via `jq.used_globals_of`, worker pool) and
    per-worker `Query_Worker` (reusable `query.Heap`, `jq.Run`/`jsonpath.Run`, `Render_Scratch`, and `Hook_Ctx`).
  - `query_fast.odin` wires `engine.decide` and `engine.execute` / `engine.execute_files` across `.Projection_Direct`
    (compact JSON, raw `-r` / `Direct_Output.Raw`, CSV, and TSV), `.Spine_Parallel`, `.Conditional_Whole`,
    `.Records_Parallel`, `.Records_Serial`, `.Scan`, `.Whole`, and `.Files_Parallel`, passing `need_record_index`
    only when the query uses `input_line_number` / `input_filename`.
  - `query_eval.odin` bridges `engine` callbacks (`eval_jq_doc`, `eval_jq_each`, `eval_jp_doc`, `eval_jq_each_count`,
    `emit_jq_spine_length`, `eval_jq_pred`, `eval_spine_collect`) to `query.Heap` and `Render_Config`, preserving
    deterministic exit status and first-error ordering via `(file_index, byte_offset, record_index)`.
  - `query_stream.odin` & `query_stream_json.odin` handle `input`/`inputs` hooks, bounded-memory stdin NDJSON/RFC 7464
    streaming (`stream_stdin_delim`, using partial `engine.scan` demand with taint fallback on NDJSON), `--null-input`,
    `--raw-input`, `--slurp`, `--each`, and `Json_Streamer`: a true incremental O(depth)-memory JSON parser for
    `--stream` / `--stream-errors` that emits `[path, value]` leaf and `[path]` close events directly from
    `Byte_Stream`, preserves duplicate keys, tracks physical line/column numbers, and supports `--seq` resync.
- **Rendering (`render.odin`, `render_formats.odin`)**:
  - `render.odin`: iterative JSON serializer with reusable `Render_Scratch` frame/token stacks, bulk-space/tab
    indentation, single-pass `append_fast_json_node` (checking non-canonical escapes only on `SPELLING_DECODE`
    nodes), `-S` sorted keys, `-a` ASCII escaping, `-r`/`-j`/`--raw-output0`, ANSI color (`$JQ_COLORS`), and
    `--where` source location prefixes.
  - `render_formats.odin`: token emission (`value_emit_tokens`), non-JSON format output (`write_value_as_format`)
    reconciling overlays directly when formats share facts, `engine.Dsv_Writer` rows, and `Render_Table_Writer`
    (`--to table` / `--to markdown`).
- **Subcommand Verbs (`verbs.odin`, `verb_check.odin`, `verb_convert.odin`, `verb_schema.odin`)**:
  - `verbs.odin`: `--quarantine` JSONL writer, path-contained `$ref` schema compiler (JSON/YAML/TOML/SQL DDL),
    atomic commit helper, and format error reporting.
  - `verb_check.odin`: `stury check` syntax validation, duplicate-key checking, and JSON Schema validation with
    `lines`, `basic`, and RFC 9457 `problem` reports, parallelizing NDJSON checking across wave-bounded newline
    chunks via `host.Pool` with deterministic ordered output and error reporting.
  - `verb_convert.odin`: `stury fmt` (format/reformat/convert with `--check`/`--in-place`) and `stury edit`
    (format-preserving overlay edits with `--reflow`/`--diff`/`--in-place`).
  - `verb_schema.odin`: `stury diff` (structural diff, RFC 6902 patch, `--shape`, and schema compatibility checks)
    and `stury schema` (`infer`, `sample`, `odin`, `check`, `diff`).

## Build & Linking

`Makefile` links the release binary (`build-cli`) with dead-stripping enabled: `-Wl,-dead_strip_dylibs -Wl,-dead_strip
-Wl,-no_exported_symbols` followed by `strip -x` on Darwin, and `-Wl,--as-needed -Wl,--gc-sections` on Linux.
