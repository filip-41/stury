# C ABI (`capi`)

`capi` exposes the multi-format data engine as a C99/C11/C++11 shared-library interface declared in `capi/stury.h`,
plus the low-level chunked token hook (`chunk.odin`) for batched cross-FFI walks. Every exported entry point initializes
its Odin `context` explicitly, holds zero global mutable state, validates NULL pointers and `size_t` bounds, and never
panics across the FFI boundary.

## Package Layout

- **Core ABI & Format Registry (`capi.odin`)**: C-compatible struct definitions (`Err`, `Budget`, `Arena`), bitmask
  constants with compile-time `#assert` layout checks against `tape.Caps`, `tape.Facts`, and `engine.Format_Id`,
  internal argument/error conversion helpers, arena lifecycle (`stury_arena_*`), and format lookup/detection
  (`stury_format_*`, where `"toml"`, `.toml`, and content detection default to `STURY_FORMAT_TOML_1_1` while
  `"toml-1.0"` selects `STURY_FORMAT_TOML_1_0`).
- **Documents & Transcoding (`capi_doc.odin`)**: `stury_validate`, `stury_build`, `stury_doc_free`, `stury_doc_facts`,
  `stury_doc_node_count`, `stury_write`, and `stury_convert`.
- **Format-Preserving Editing (`capi_edit.odin`)**: RFC 6901 JSON Pointer parsing and unescaping (`~0` -> `~`, `~1` ->
  `/`) with live overlay container resolution (`stury_overlay_*`).
- **Schema & Query Execution (`capi_query.odin`)**: JSON Schema 2020-12 compilation and multi-format streaming
  validation (`stury_schema_*`), jq compilation and callback evaluation (`stury_jq_*`), and RFC 9535 JSONPath
  compilation and callback evaluation with optional normalized paths (`stury_jsonpath_*`).
- **Chunked Walk Hook (`chunk.odin`)**: `Chunk_Hook` batches up to `CHUNK` (256) `tape.Token` values in a caller-pinned
  buffer before crossing the C callback boundary.

## Opaque Handles and Ownership

| Handle | Backing Allocator | Lifetime & Threading Contract |
| --- | --- | --- |
| `stury_arena_t` | Library default allocator (`mem.Dynamic_Arena`) | Caller-owned; owns output byte slices (`stury_write`, `stury_convert`, `stury_overlay_commit`) and formatted error strings (`stury_err_t.message`). Reset with `stury_arena_reset`; free with `stury_arena_free`. Not shared concurrently without external synchronization. |
| `stury_doc_t` | Independent library allocator | Borrows input slice `src` (caller keeps `src` alive while `doc` lives). Survives `stury_arena_reset` / `stury_arena_free`. Immutable once built and safe to read concurrently across threads. Free with `stury_doc_free`. |
| `stury_overlay_t` | Independent library allocator | Borrows its base `stury_doc_t` (caller keeps `doc` alive while `ov` lives). Single-writer mutable state; survives arena resets. Free with `stury_overlay_free`. |
| `stury_schema_t` | Independent library allocator | Immutable compiled schema plan; safe to share concurrently across threads. Free with `stury_schema_free`. |
| `stury_jq_t` | Independent library allocator | Immutable compiled jq program; safe to share concurrently across threads. Free with `stury_jq_free`. |
| `stury_jsonpath_t` | Independent library allocator | Immutable compiled JSONPath program; safe to share concurrently across threads. Free with `stury_jsonpath_free`. |

- **Optional Error Arena**: calls that only use `stury_arena_t *a` for diagnostic strings accept `a == NULL` and fall
  back to static NUL-terminated error messages. Output-producing calls (`stury_write`, `stury_convert`,
  `stury_overlay_commit`) require a non-NULL arena and return `STURY_ERR_INVALID_ARG` otherwise.
- **Callback Borrowing**: byte slices (`bytes`, `norm_path`) passed to `stury_emit_fn` and `stury_jsonpath_emit_fn` are
  borrowed only for the duration of the callback and are not NUL-terminated; callers that retain them must copy `len`
  bytes.
- **Null-Safe Cleanup**: every `*_free` and `stury_arena_reset` accepts `NULL` as a no-op.

## Error Model and Budgets

All fallible functions return `stury_err_t` by value (24 bytes on 64-bit targets: `code` at offset 0, `at` at offset 8,
`message` at offset 16):

- `code`: `stury_err_code_t` (`uint32_t`), `STURY_OK` (`0`) on success, or one of `STURY_ERR_INVALID_ARG` (`1`),
  `STURY_ERR_SYNTAX` (`2`), `STURY_ERR_BUDGET` (`3`), `STURY_ERR_NO_MEMORY` (`4`), `STURY_ERR_UNSPELLABLE` (`5`),
  `STURY_ERR_SCHEMA_INVALID` (`6`), `STURY_ERR_EDIT_REFUSED` (`7`), `STURY_ERR_QUERY_RUNTIME` (`8`),
  `STURY_ERR_STOPPED` (`9`), `STURY_ERR_UNSUPPORTED` (`10`), `STURY_ERR_HALTED` (`11`).
- `at`: 0-based byte offset in the input, or `STURY_NO_BYTE` (`UINT64_MAX`) when not applicable.
- `message`: NUL-terminated UTF-8 diagnostic in the caller arena or static storage; `NULL` when `code == STURY_OK`.

`stury_budget_t` (32 bytes) mirrors `tape.Budget` field-for-field (`depth`, `nodes`, `memory`, `steps`, `expansion`);
zero fields select defaults/unlimited. Any exhausted budget maps to `STURY_ERR_BUDGET`.

## `stury_facts_t` and `stury_caps_t` Bit Layouts

`stury_facts_t` is `uint32_t`, matching `tape.Facts` (`bit_set[tape.Fact_Kind; u32]`) 1-to-1. Compile-time `#assert`
checks in `capi/capi.odin` enforce exact bit alignment for every variant:

| Bit | Mask Constant | `tape.Fact_Kind` |
| --- | --- | --- |
| 0 | `STURY_FACT_COMMENT` | `.Comment` |
| 1 | `STURY_FACT_COMMENT_INLINE` | `.Comment_Inline` |
| 2 | `STURY_FACT_COMMENT_FOOT` | `.Comment_Foot` |
| 3 | `STURY_FACT_TAG` | `.Tag` |
| 4 | `STURY_FACT_TAG_NUMBER` | `.Tag_Number` |
| 5 | `STURY_FACT_ANCHOR` | `.Anchor` |
| 6 | `STURY_FACT_ALIAS` | `.Alias` |
| 7 | `STURY_FACT_INSTRUCTION` | `.Instruction` |
| 8 | `STURY_FACT_INSTRUCTION_FOOT` | `.Instruction_Foot` |
| 9 | `STURY_FACT_DOCTYPE` | `.Doctype` |
| 10 | `STURY_FACT_DIRECTIVE` | `.Directive` |
| 11 | `STURY_FACT_ATTRIBUTE` | `.Attribute` |
| 12 | `STURY_FACT_NAMESPACE` | `.Namespace` |
| 13 | `STURY_FACT_STYLE` | `.Style` |
| 14 | `STURY_FACT_NAME` | `.Name` |
| 15 | `STURY_FACT_CONTENT` | `.Content` |
| 16 | `STURY_FACT_ABSENT` | `.Absent` |

`STURY_FACTS_COMMENTS` is the bitwise OR of bits 0..2 (`tape.COMMENTS`).

`stury_caps_t` is `uint32_t`, matching `tape.Caps` (`bit_set[tape.Cap; u32]`): `STURY_CAP_REWALK` (bit 0),
`STURY_CAP_NAMES_AHEAD` (bit 1), `STURY_CAP_BINARY` (bit 2), `STURY_CAP_JSON_NUMBERS` (bit 3), and
`STURY_CAP_WALKS_ALONE` (bit 4).

## Verification Harness

`tools/test_capi.py` builds `libstury` as a shared library under `build/capi/`, compiles and executes
`tools/capi_smoke/c_consumer_test.c` under C99 (`-pedantic`), C11, C++11, and Clang AddressSanitizer (`-fsanitize=address`
linked against an ASan-instrumented `libstury`), and runs the Python `ctypes` smoke suite in
`tools/capi_smoke/test_pystury.py`.
