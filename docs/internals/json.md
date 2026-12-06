# JSON, JSONC, and JSON5 (`json`)

`json` implements strict RFC 8259 JSON, JSONC (comments and trailing commas), and JSON5 on the shared `tape`/`hook` interface. It imports only layers below `lib/query`, holds no mutable global or thread state, builds freestanding on `wasm32` (with `tail-call`), and isolates x86-64 AVX2/BMI2/PCLMUL (`.V3`) kernels behind runtime dispatch so floor paths run on x86-64-v2.

## Walk State Machine

Files: `walk.odin`, `states.odin`, `states_after.odin`, `states_string.odin`, `states_gap.odin`, `states_skip.odin`, `states_cold.odin`, `states_tier.odin`, `states_v3_amd64.odin`, `specs.odin`, `json5.odin`, `json5_read.odin`.

The walk is a `#must_tail` `"preserve/none"` state machine specialized at compile time over `$S: Spec` (`.Json`, `.Jsonc`, `.Json5`), hook type `$H`, `$LAX` (step budgets and streaming pieces), and `$on`. Every state shares one procedure signature and passes `(p, end, d, ind, w, s0, s1, s2, m)` in registers (on amd64, `ind` lives in `Walk` so states stay within 8 register arguments). `Walk` has no padding so `w: Walk = ---` avoids zeroing per read. `WALK_LEVELS` (1,024) open-container entries sit on the stack and spill to `w.allocator` via `hook.deepen`.

- **`states.odin` and `states_after.odin`:** Core grammar states (`st_value`, `st_key`, `colon_fast`, `st_open`, `st_after`, `st_close`) and tight run loops (`st_open_run`, `st_number_run`, `st_member_run`). Under `H == build.Builder` and `!LAX`, hot loops hoist `w.base`, `doc.nodes`, and `h.stack` into SSA locals.
- **`states_string.odin`, `strings.odin`, `strings_long.odin`, `states_tier.odin`, `states_v3_amd64.odin`:** Six-stage string scanner (`string_short`, `string_probe` for keys, `string_lean`, `string_escaped_scan`, `string_long` dispatching `.V2`/`.V3` `string_span`, and `string_exact`).
- **`states_gap.odin` and `members.odin`:** 64-row by 32-slot member-gap predictor that turns on at the third object at a tree position, matching comma, whitespace, ASCII key, and colon in one compare and chaining `st_hit_string`, `st_hit_number`, and `st_hit_literal`.
- **`states_skip.odin` and `states_cold.odin`:** `.Skip`, `.Keep`, `.Keep_Stubs`, and `.Rest` hook transitions plus cold grow, deepen, and fault states.
- **`whitespace.odin`, `json5_read.odin`, `number_blocks.odin`:** Indentation predictor (`indent_fast`/`skip_indent`), mantissa-folding number scanner (`number_h`), and 64-byte SIMD array-of-numbers scanner (`st_number_blocks`, with `.V2`/`.V3` x86 wrappers).
- **ASan trampoline (`walk.odin`):** Under `.Address in ODIN_SANITIZER_FLAGS`, entry shims (`enter`, `enter_member`, `enter_place`, `enter_run`) unpack `hook.Regs` into scalar arguments and enter `"preserve/none"` states through a non-polymorphic `@(no_sanitize_address)` `call_state` bridge so LLVM does not allocate an `x19` base pointer across a `"preserve/none"` call.

## Streaming Pieces, Parallel Builds, and Records

- **Streaming (`pieces.odin`, `pieces_cut.odin`, `pieces_comments.odin`, `piece_reads.odin`):** Runs the `$LAX` walk window-by-window, saving open levels, gaps, cut tokens, and comment runs across windows without copying completed bytes.
- **Parallel (`parallel.odin`, `parallel_lex.odin`, `parallel_lex_scan.odin`, `parallel_unmarshal.odin`):** Two-phase seam splitting. Phase 1 runs dual-assumption (`Lex.Out`/`Lex.Double`) lexing across chunks (using `.V2`/`.V3` x86 wrappers for AVX2 + `vpclmulqdq` prefix-XOR when available) with temporary planning buffers routed through `hook.scratch`. Phase 2 chains chunk states and fans `walk_seam` into one pre-sized node buffer joined via `build.segments_join`. `unmarshal_parallel` splits top-level arrays via `split_json_list` and `typed.read_parallel_spine`.
- **Records (`records.odin`, `records_lines.odin`, `records_parallel.odin`, `records_frame.odin`, `spine.odin`):** Keeps one `Walk` and its learned `Gaps` alive across records for `.Lines` (NDJSON), `.Seq` (RFC 7464), `.Concatenated`, and container `.Elements`/`.Members`. Parallel `.Lines`/`.Seq` chunking uses `.V2`/`.V3` `count_lines_records` with a whole-block `count_ones` fast path when no whitespace follows `\n`.

## Reading, Writing, Marshaling, and Direct Model Dump

- **`read.odin`:** Inline integer fast path in `number_value`, SIMD 16-byte (`decode_vec16`) and 64-byte (`decode_blocks`) escape decoding, and chunked plain-run `same_text` and `key_hash_decoded`.
- **`put_string.odin`, `write.odin`, `write_comments.odin`, `write_rows.odin`, `write_dense.odin`, `marshal.odin`, `tokens.odin`:**
  - `put_string.odin` holds the shared SIMD string writers (`fast_put_string_inline`, `put_string_long_fast`, `put_string_mixed` with branchless `JSON_ESC_SEQ`, `put_string_checked` for single-pass UTF-8 validate-and-write, and little-endian-safe loads/stores) used by `write`, `marshal`, `tokens`, and `model`.
  - `write_rows.odin` emits document runs with pre-checked chunk room; `write_dense.odin` strips blanks outside strings in 64-byte SIMD blocks (using count-only `.Sample` and state-only `.State` loops without dummy `compress` buffers).
  - `marshal.odin` drives `typed.marshal_direct` with `typed.quoted_key` pre-encoded struct keys and a `Fast_Json` OOM-scratch fallback so `write.room` failures never dereference nil.
- **`unmarshal.odin`, `check.odin`, `model.odin`:** Forwarders `#force_inline` the spec switch so unused specs dead-strip. `plan_make` defaults `Plan_Options.keys = typed.quoted_key`. `model.odin` splits `$REFUSE` for streaming `json.load` and streams `json.dump`/`json.dump_to` through `model.dump_to_tokens_raw` into `write.Out` and `put_string.odin` without building an intermediate `tape.Document`.

## Byte-Preserving Edits (`edit.odin`, `edit_compose.odin`, `edit_container.odin`, `edit_reorder.odin`, `edit_dups.odin`)

`commit` and `commit_document` splice minimal byte replacements into the source while keeping untouched bytes, indentation, trailing commas, and comments (including JSON5 U+2028/U+2029 line terminators).

Scalar replacements spell straight into the output buffer without materializing a temporary `tape.Document`. `.Style` overrides use `tape.Style` (`.Single` for JSON5 single-quoted strings); `edit_compose` reads base children through `edit.base_reader(cx.ov)` and passes `opts.budget` through validation and fallback builds. `edit_dups.odin` checks objects up to 64 keys inline and larger container-delta objects via an O(N) open-addressed hash table over `tape.text_hash`.

## Key Files and Testing

- **Public entry and metadata:** `api.odin`, `json.odin`, `format.odin`, `faults.odin`.
- **Walk and specs:** `walk.odin`, `states.odin`, `states_after.odin`, `states_string.odin`, `states_gap.odin`, `states_skip.odin`, `states_cold.odin`, `states_tier.odin`, `states_v3_amd64.odin`, `strings.odin`, `strings_long.odin`, `whitespace.odin`, `number_blocks.odin`, `members.odin`, `specs.odin`, `json5.odin`, `json5_read.odin`.
- **Streaming, parallel, records:** `pieces.odin`, `pieces_cut.odin`, `pieces_comments.odin`, `piece_reads.odin`, `parallel.odin`, `parallel_lex.odin`, `parallel_lex_scan.odin`, `parallel_unmarshal.odin`, `records.odin`, `records_lines.odin`, `records_parallel.odin`, `records_frame.odin`, `spine.odin`.
- **Read, write, typed, schema, edit:** `read.odin`, `put_string.odin`, `write.odin`, `write_comments.odin`, `write_rows.odin`, `write_dense.odin`, `marshal.odin`, `tokens.odin`, `unmarshal.odin`, `check.odin`, `model.odin`, `edit.odin`, `edit_compose.odin`, `edit_container.odin`, `edit_reorder.odin`, `edit_dups.odin`.
- **Tests and probes:** `json/test/` (agreement laws, conformance corpus in `json/test/conformance/`, edits, records, parallel, typed, marshal, model, check), `json/test/deep/` (100,000-level 1 MiB stack tests), `test/probes/wasm_json/` (freestanding Wasm32 runtime probe), and `bench/probes/json/`.
