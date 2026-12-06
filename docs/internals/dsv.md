# Delimited Text (`dsv`)

`dsv` implements RFC 4180 CSV (`.Csv`), backslash-escaped TSV (`.Tsv`), and unquoted/unescaped delimited text (`.Plain`) on the shared `tape`/`hook` interface. It imports only layers below `lib/query`, holds no mutable global or thread state, builds freestanding on `wasm32` (with `tail-call`), and isolates x86-64 AVX2/BMI2/PCLMUL (`.V3`) kernels behind runtime dispatch so floor paths run on x86-64-v2.

## SIMD Pass and Token Emission

Files: `pass.odin`, `pass_masks.odin`, `walk.odin`, `tokens.odin`, `emit.odin`, `count.odin`, `cells.odin`, `columns.odin`, `table.odin`, `read.odin`, `tier_amd64.odin`.

The scanner processes 64-byte SIMD blocks (`kernel.load_block`, `kernel.pack_n`, `kernel.prefix_xor`) specialized at compile time over `$S: Spec`, hook type `$H`, `$LAX` (step budgets and streaming pieces), and capability flags `$C` (`ONE_RECORD`, `MASK_COLUMNS`, `PIECE_WINDOW`, `.Unkeyed`).

- **`pass.odin`, `pass_masks.odin`, and `walk.odin`:** Maintains quoted-cell carry (`in_quote`, `start`, `close`), comment-line carry, and UTF-8 state across 64-byte blocks. Unquoted blocks take a quote-free fast path without prefix-XOR. On amd64, `tier_amd64.odin` compiles `.V3` entrypoints (`pass_default_v3`, `pass_with_v3`, `line_end_v3`, `read_chunk_v3`) with `enable_target_feature = kernel.FEATURES[.V3]` and keeps `line_end_v3`/`read_chunk_v3` loops inline so separate-module builds retain AVX2/BMI/PCLMUL instructions.
- **`tokens.odin`, `emit.odin`, `cells.odin`, `columns.odin`:** Emits row and cell tokens from block separator and LF bitmasks, replaying header keys from a fixed stack frame (`FRAME_KEYS`) or heap buffer, inferring numbers and booleans under `Dsv_Options.infer`, and masking unwanted columns during `scan` and typed `unmarshal` when `MASK_COLUMNS` is active.
- **`count.odin`:** Cell-counting path for `validate` and `records_validate` runs, counting delimiters per line via `count_ones` instead of emitting per-cell tokens.
- **`table.odin` and `read.odin`:** Stores tabular headers in `tape.Tabular_Ext` (key tokens, column width, duplicate policy) and implements CSV `""` unquoting, TSV backslash unescaping, numeric decoding, and decoded key hashing.

## Framing, Streaming Pieces, Parallel Builds, and Records

- **`frame.odin` and `pieces.odin`:** Frames record boundaries outside quoted cells (64-byte SIMD `line_end_in_blocks` when unquoted and well-formed, byte fallback for bare quotes and streaming windows). `pieces.odin` carries pass state, cut tokens, and header copies across arbitrary streaming windows without copying completed rows.
- **`parallel.odin` and `parallel_plan.odin`:** Two-phase seam splitting for parallel `validate`, `build`, and `unmarshal`. Phase 1 scans each chunk under dual assumptions (`.Line` and `.Quoted` for CSV) to locate record seams and count nodes and comments; phase 2 chains chunk parity and walks disjoint record ranges into segments joined via `build.parts_build` or `typed.read_parallel_list`.
- **`records.odin`, `records_fast.odin`, `records_parallel.odin`, `row_cursor.odin`:** Stateful `.Lines` record cursor (`Records`) supporting `records_validate`, `records_find`, and `records_scan` (whole text and streaming pieces). `records_parallel.odin` captures chunk invariants by value in `Chunk_Context` and drives `build.Validate_Worker`, `build.Find_Worker`, and `build.Scan_Worker` with worker-local `Records` reuse, always syncing `block^ = lr.block` on exit (including CSV quote-fault `astray` fallbacks). At the engine layer, `engine/exec_dsv_common.odin`, `engine/exec_dsv_proj.odin`, `engine/exec_dsv_records.odin`, and `engine/exec_dsv_cond.odin` add wave-bounded, quote-parity-safe coarse parallel routing over DSV `.Lines` streams for `.Projection_Direct`, `.Records_Parallel`, and `.Conditional_Whole`.

## Document Writing, Token Streaming, and Typed I/O

Files: `write.odin`, `table_write.odin`, `table_header.odin`, `table_cells.odin`, `table_stream.odin`, `marshal.odin`, `marshal_flat.odin`, `unmarshal.odin`, `model.odin`, `dsv.odin`.

- **`table_cells.odin`:** Holds per-spec `Cell_Tables` (special-byte table, leading-byte triggers for `infer`, comments, and BOM, `typed_plain` flag, and 16-byte SIMD probes), verbatim/translate multi-cell source-run copying (`put_verbatim_run`), and shared cell spelling (`write_cell_spelled_out`, `has_special_tables`).
- **`table_header.odin`:** Resolves table headers, unions heterogeneous object keys with an open-addressing hash index over `tape.text_hash` (past `HEADER_HASH_MIN = 8`), and computes `sort_keys` and duplicate-column output order.
- **`table_write.odin` and `table_stream.odin`:** `Table_Writer` and streaming token `Writer` emit rows in bounded batches (`BATCH_NODES`/`BATCH_BYTES`) or buffer all rows under `opts.grow_header`.
- **`marshal.odin` and `marshal_flat.odin`:** Streams flat struct and list-of-struct tables directly into `write.Out` through `typed.marshal_direct` plus `Cell_Tables`, with compile-time ASCII fast-stop tables for inline short cells, `prep_plan` header emission (supporting `sort_keys`), OOM-safe scratch fallback, and automatic fallback to `Table_Writer` for dynamic or heterogeneous shapes (`grow_header`, explicit `header`, maps, nested or omittable structs, or non-plain delimiters/comments).
- **`unmarshal.odin`, `dsv.odin`, and `model.odin`:** Typed unmarshaling uses `typed.Cells_Reader` (with parallel list dispatch); `check` (in `dsv.odin`) and `model.odin` stream directly without an intermediate `tape.Document`.

## Byte-Preserving Edits (`edit.odin`, `edit_compose.odin`)

`commit` and `commit_document` splice minimal byte replacements into the source while keeping untouched rows, cells, delimiters, quoting, BOMs, comments, and CRLF/LF line endings.

Uniform-width tables resolve touched, inserted, and deleted rows in O(edits) via table stride without scanning untouched rows, reading base children through `edit.base_reader(cx.ov)`. `Dsv_Compose_Cx` caches `Cell_Tables` once per commit and spells replaced scalar `Edit_Value`s straight into the splice buffer without materializing a temporary `tape.Document`. Wide tables (`len(hdr_keys) > HEADER_HASH_MIN` with unique column names) build an open-addressing hash index over `tape.text_hash` and reuse a per-commit column map so object-row spelling runs in O(width).

## Key Files and Testing

- **Public entry and metadata:** `api.odin`, `dsv.odin`, `options.odin`, `faults.odin`.
- **Walk and SIMD pass:** `pass.odin`, `pass_masks.odin`, `walk.odin`, `tier_amd64.odin`, `tokens.odin`, `emit.odin`, `count.odin`, `cells.odin`, `columns.odin`, `table.odin`, `read.odin`.
- **Framing, streaming, parallel, records:** `frame.odin`, `pieces.odin`, `parallel.odin`, `parallel_plan.odin`, `records.odin`, `records_fast.odin`, `records_parallel.odin`, `row_cursor.odin`.
- **Write, typed, schema, model, edit:** `write.odin`, `table_write.odin`, `table_header.odin`, `table_cells.odin`, `table_stream.odin`, `marshal.odin`, `marshal_flat.odin`, `unmarshal.odin`, `model.odin`, `edit.odin`, `edit_compose.odin`.
- **Tests and probes:** `dsv/test/` (walk, build, cells, find, scan, pieces, parallel, records, repeats, spans, tolerate, typed, utf8, write, edit, check, OOM allocation sweeps), `test/probes/wasm_dsv/` (freestanding Wasm32 runtime probe), and `bench/probes/dsv/`.
