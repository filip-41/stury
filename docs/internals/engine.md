# Execution Engine (`engine`)

`engine` is the frontend-agnostic format dispatch, detection, routing, and execution layer. It wires all eight format
packages (`json`, `toml`, `xml`, `dsv`, `cbor`, `yaml`, `html`, `msgpack`), `render`, and `lib/*` (`tape`, `build`,
`write`, `edit`, `diff`, `css`, `rules`, `schema`, `query`), while remaining strictly independent of query language
frontends (`jq`, `jsonpath`) and user shells (`stury`, `capi`, `cli`).

## Format Registry and Detection

- **Registry (`registry.odin`)**: maps between `Format_Id`, `Family`, tagged `Spec`, `tape.Format_Id`, canonical
  names/aliases (defaulting `"toml"` and `.toml` to `.Toml_1_1`, with `"toml-1.0"` selecting `.Toml_1_0`), file
  extensions, default `Framing`, runtime `^tape.Format` descriptors, and `^tape.Reads` tables.
- **Detection (`detect.odin`)**: identifies compression containers (`detect_compression`, `strip_compression_suffix`),
  maps file paths to `(Format_Entry, Framing)` (`format_of_path`), and inspects raw byte payloads (`detect_format`)
  using BOM/binary heuristics, magic prefixes, and format validators (validating TOML candidates as `.Toml_1_1`).
- **Universal Operations (`ops.odin`)**: dynamically dispatches `validate`, `build`, `find`, `scan`, `records_open`,
  `write`/`write_to`, `unmarshal`, `marshal`/`marshal_to`, `format`/`format_to`, `check_schema`/`check_document`,
  `diff_documents`/`diff_bytes`, `edit_commit`/`edit_commit_document`, `reconcile_edit`, `markup_hook`, and
  `schema_reader`.
- **Value Materialization & XML Arrays (`value_doc.odin`, `xml_arrays.odin`)**: `value_to_document` iteratively lowers
  `query.Value` trees into neutral `tape.Document`s (preserving native `.Bytes` for binary targets and RFC 4648 base64
  strings for text targets). `apply_xml_arrays` and `schema_expects_array` normalize XML element children under
  `.Always` or `.Schema` modes without recursion or `context.temp_allocator`.

## Query Contract Router and Explain

- **Routing (`route.odin`)**: `decide` combines a `query.Plan` (source demand, serial flags, and hints) with
  `Format_Entry` capabilities, `Framing`, and `Route_Options` to pick a deterministic `Route_Kind`:
  - `.Whole`: full document build (forced whole, edit/fmt/in-place, slurp/raw/null modes, non-scannable formats, or
    incompatible duplicate-key policies).
  - `.Scan`: single-document partial scan driven by `plan.main`.
  - `.Records_Serial` / `.Records_Parallel`: framed record streams (`.Lines`, `.Seq`, `.Elements`, `.Members`,
    `.Concatenated`), dispatching across `tape.Runner` when above `RECORDS_PARALLEL_FROM` with no serial blockers.
  - `.Projection_Direct` (Hint 2): direct leaf/column projection straight from scanned `tape.Document` answers to JSON,
    CSV, TSV, or raw output without invoking the query evaluator.
  - `.Conditional_Whole` (Hint 3): predicate-first partial scan that builds the whole record/document only on match.
  - `.Spine_Parallel` (Hint 1): per-element parallel array splitting over strict JSON/CBOR documents above
    `SPINE_PARALLEL_FROM`.
  - `.Files_Parallel`: multi-file parallel dispatch in `execute_files` when `file_count > 1` and evaluation contexts
    are thread-safe or provide `Worker_Hooks`.
- **Explain & Plan Pins (`explain.odin`)**: formats human-readable route/plan summaries (`explain`, `explain_plan`) and
  round-trippable JSON plan pins (`explain_pin_json`, `parse_plan_pin_json`, `compare_plan_pin`).

## Execution Architecture and Invariants

- **Dispatch & Serial Execution (`exec.odin`, `exec_stream.odin`, `exec_cond.odin`)**: `execute` and `execute_files`
  coordinate evaluators (`Eval_Doc_Proc`, `Pred_Doc_Proc`, `Count_Doc_Proc`), taint guards, bad-record policies, and
  canonical fast-JSON serialization (`append_fast_json_doc`, bypassing `query.Heap` on strict canonical JSON).
  - **Strict Taint Guard**: partial-scan evaluation may fall back and re-run whole only when zero outputs have been
    emitted (`emitted == 0`) and `rerun_whole_on_taint` or `dec.rerun_safe` is set; once any byte is emitted, a taint
    aborts cleanly with `.Tainted`.
- **Direct Projection (`exec_direct.odin`, `exec_direct_fmt.odin`)**: scans only demanded leaf paths, validates field
  presence (honoring `Projection_Template.omit_absent` so JSONPath omits absent leaves while jq emits `null`), formats
  compact JSON, raw (`-r`), CSV, or TSV rows directly into reusable buffers using stack-first decoding and SIMD byte-run
  escaping, defers CSV/TSV headers until the first valid record succeeds, and falls back per record to the evaluator on
  `.Wrong_Kind`. Strict JSON `.Lines`/`.Seq` and DSV `.Lines` streams parallelize in bounded waves.
- **Parallel Execution (`exec_parallel.odin`, `exec_parallel_records.odin`, `exec_parallel_dsv.odin`,
  `exec_parallel_spine.odin`, `exec_parallel_spine_coarse.odin`, `tier_amd64.odin`)**:
  - **Wave-Bounded Streaming & Deterministic Order**: coarse parallel executors (`exec_direct_coarse_parallel`,
    `exec_records_coarse_parallel`, `exec_parallel_dsv.odin`, and `.Stream`/`.Length` in `exec_spine_coarse_parallel`)
    partition large inputs into byte-bounded waves (`COARSE_WAVE_BYTES` / `DSV_WAVE_BYTES`) with full per-wave chunk
    parallelism, reusing slot buffers across waves and draining ordered results to the sink per wave so peak RSS stays
    bounded and early stops skip later waves.
  - **Coarse Parallel DSV Routing (`exec_parallel_dsv.odin`)**: plans quote-parity-safe SIMD chunk seams (never
    splitting multi-line quoted CSV cells) and runs wave-bounded parallel `.Projection_Direct`, `.Records_Parallel`
    (direct JSON for `.` and coarse per-chunk `dsv.records_scan` for general filters), and `.Conditional_Whole`
    (inline scalar/`tonumber` predicates or per-chunk worker predicates with direct CSV/TSV/JSON emission).
  - **Optional Record-Index Pass**: `exec_records_coarse_parallel` skips the pass-1 `count_json_records_chunk` scan
    unless `Exec_Options.need_record_index` is set; taint reruns compute exact global record indices at drain time.
  - **Allocator Safety**: custom non-heap allocators and scratch allocators are guarded with `hook.Locked_Allocator`
    (sharing one mutex when allocator and scratch share a backing). Every dynamic buffer allocation checks OOM cleanly.
  - **Zero-Copy Coarse JSON Spine Splitting**: locates the bulk array via `json.spine`, runs parallel SIMD quote/depth
    and top-level comma scans (`spine_quote_run`, `spine_scan_commas`, with x86-64 `.V3` AVX2 dispatch in
    `tier_amd64.odin`), validates the surrounding JSON shell once, and scans each array partition in place directly
    over `src` without copying payloads into wrapped buffers.
- **Multi-Source Joins (`join.odin`, `join_load.odin`)**: `load_aux_sources` narrows auxiliary demands (unwrapping
  framed record paths and preserving `index_by_key` fields), `aux_binding_to_value` / `aux_binding_hash_index` expose
  bindings to evaluators, and `execute_with_sources` bridges `Aux_Set` cleanly through serial and worker-pool hooks.
