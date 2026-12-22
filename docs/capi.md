# C API (`libstury`)

`src/capi/stury.h` exposes a C99/C11/C\+\+11 ABI for the `stury` engine across all supported formats, with caller owned arenas and no mutable global state. It covers validation, document inspection, cross format conversion, range formatting, surgical overlay editing (including jq and `sq` updates), document diffing, multi-language schema validation/inference/diffing (JSON Schema, SQL DDL, XSD, DTD), jq/JSONPath/SQL/XPath/`sq` queries (with sandboxed external source resolution and `--where` provenance), streaming HTML rewriting, Zstandard compression, Apache Arrow C Data / C Stream Interface export and import, incremental partial-document streaming, and indexed multi-format filestore handles.

## Building `libstury`

Build a native shared library with `make build-capi-shared` (writes the versioned SONAME/install-name library plus the unversioned symlink under `build/capi/`) or invoke Odin directly (requires Odin `dev-2026-12-bf8d7f893` / LLVM 22):

```sh
# Preferred (sets install_name/SONAME, version script, strip, and symlink)
make build-capi-shared

# macOS (direct)
odin build src/capi -build-mode:shared -no-entry-point -collection:stury=src -o:speed -out:build/capi/libstury.dylib

# Linux (direct)
odin build src/capi -build-mode:shared -no-entry-point -collection:stury=src -o:speed -out:build/capi/libstury.so

# Windows (direct)
odin build src/capi -build-mode:shared -no-entry-point -collection:stury=src -o:speed -out:build/capi/stury.dll
```

Release archives place the C ABI under `capi/`:
- **macOS:** `capi/stury.h`, `capi/libstury.0.dylib`, `capi/libstury.dylib` (symlink)
- **Linux (glibc):** `capi/stury.h`, `capi/libstury.so.0`, `capi/libstury.so` (symlink)
- **Linux (musl):** `capi/stury.h`, `capi/libstury.a`
- **Windows:** `capi/stury.h`, `capi/stury.dll` (plus `capi/stury.lib` if present)

For static linking, use `make build-capi-static` (writes `build/capi/libstury.a`) or replace `-build-mode:shared` with `-build-mode:static` (`build/capi/libstury.a` / `build/capi/stury.lib`). When linking `libstury.a` into a C/C\+\+ binary, pass `-pthread` on macOS or `-pthread -lm -ldl` on Linux. When linking the shared library from a directory like `capi/` or `build/capi/`, pass `-Wl,-rpath,<dir>` (e.g. `-Wl,-rpath,'$ORIGIN/capi'` on Linux or `-Wl,-rpath,@executable_path/capi` on macOS).

Run the C99, C11, C\+\+11, static archive (`libstury.a`), Python `ctypes`, and Clang ASan FFI tests:

```sh
make test-capi
# or directly (supports --skip-static and --skip-asan):
python3 tools/test_capi.py
```

### Version

`src/capi/stury.h` defines `STURY_VERSION_MAJOR` (`0`), `STURY_VERSION_MINOR` (`5`), `STURY_VERSION_PATCH` (`1`), and `STURY_VERSION_STRING` (`"0.5.1"`), and exports:

```c
const char *stury_version(void);     /* returns static NUL-terminated "0.5.1" */
```

## Ownership, lifetimes, and thread safety

`libstury` holds no global mutable state and never panics across FFI boundaries; every entry point checks `NULL` pointers, format IDs, and length overflow.

- **Caller arena (`stury_arena_t`)**: Created with `stury_arena_new()`, reused with `stury_arena_reset(a)`, and destroyed with `stury_arena_free(a)`.
  - Output byte buffers returned by `stury_write`, `stury_fmt_range`, `stury_overlay_commit`, `stury_inspect`, `stury_schema_check` (when `out_errors_json != NULL`), `stury_schema_infer`, `stury_schema_diff`, `stury_diff`, `stury_zstd_decompress`, `stury_zstd_compress`, `stury_partial_snapshot_json`, `stury_store_get`, `stury_store_ls_json`, `stury_store_stat_json`, `stury_store_index_ls_json`, `stury_store_search_json`, and `stury_store_query_json` are allocated inside `a` and remain valid until `stury_arena_reset(a)` or `stury_arena_free(a)`. These buffer-producing calls require a non-`NULL` arena.
  - Formatted error messages (`stury_err_t.message`) are also copied into `a`. On all calls other than the buffer-producing calls above (including `stury_partial_feed`, where `a == NULL` falls back to a `ps`-owned `open_path` buffer valid until the next feed/free), passing `a == NULL` is allowed and falls back to static NUL-terminated error strings. Entry points that take no `stury_arena_t *` parameter (`stury_zstd_dict_new`, `stury_html_{el,text,end_tag}_*`, `stury_arrow_*_release`) always return static NUL-terminated error strings or `void`.
- **Independent handles (`stury_doc_t`, `stury_overlay_t`, `stury_schema_t`, `stury_query_t`, `stury_html_rewriter_t`, `stury_zstd_dict_t`, `stury_partial_t`, `stury_store_t`)**: Allocated on the library allocator and freed independently with their matching `*_free` function. Calling `stury_arena_reset(a)` or `stury_arena_free(a)` never invalidates these handles. Exported Apache Arrow `struct ArrowSchema`, `struct ArrowArray`, and `struct ArrowArrayStream` values are likewise independent of `stury_arena_t` and are released via their `.release` callbacks (or `stury_arrow_{schema,array,stream}_release`).
- **Borrowing contracts**:
  - `stury_doc_t` created by `stury_build` borrows the caller's `src` byte buffer; keep `src` alive until `stury_doc_free(doc)`. (`stury_doc_from_arrow` and `stury_partial_snapshot_doc` return self-contained owned `stury_doc_t` handles.)
  - `stury_overlay_t` borrows its base `stury_doc_t`; keep `doc` alive until `stury_overlay_free(ov)`.
  - `stury_partial_t` borrows its optional `schema_opt` (`const stury_schema_t *`); keep `schema_opt` alive until `stury_partial_free(ps)`. When `stury_partial_feed` is called with `a == NULL`, `out_state->open_path` is backed by `ps` and remains valid only until the next `stury_partial_feed` or `stury_partial_free`.
  - When `STURY_ARROW_BORROW_SRC` is passed to `stury_doc_export_arrow` / `stury_doc_export_arrow_stream` (or `stury_arrow_stream_open`), the caller must keep `doc` and its backing source buffer (or `data`) pinned alive until the stream and every exported `ArrowArray` / moved child is released.
  - Callback slices (`bytes`) passed to `stury_emit_fn` are valid only for the duration of that callback invocation and are **not** guaranteed to be NUL-terminated; copy `len` bytes if retaining them.
- **Thread safety**:
  - Built `stury_doc_t`, compiled `stury_schema_t`, compiled `stury_query_t` (including `STURY_QUERY_JQ`, `STURY_QUERY_JSONPATH`, `STURY_QUERY_SQL`, `STURY_QUERY_XPATH`, and `STURY_QUERY_SQ`), and parsed `stury_zstd_dict_t` are immutable and safe to share concurrently across threads.
  - Distinct `stury_arena_t`, `stury_overlay_t`, `stury_html_rewriter_t`, `stury_partial_t`, and `stury_store_t` handles may be used concurrently from different threads; do not mutate or call methods on the same arena, overlay, rewriter, partial decoder, or store handle concurrently without external synchronization. Exported Arrow `ArrowArray` trees share atomic refcounts and may be moved or released from any thread in any order.

## Errors and budgets

Every fallible entry point returns a `stury_err_t` by value (24 bytes):

```c
typedef struct stury_err {
    stury_err_code_t code;    /* STURY_OK (0) on success */
    uint64_t         at;      /* Byte offset in input, or STURY_NO_BYTE (UINT64_MAX) */
    const char      *message; /* NUL-terminated message (in arena or static); NULL on STURY_OK */
} stury_err_t;
```

| `stury_err_code_t` | Value | Meaning |
| --- | --- | --- |
| `STURY_OK` | `0` | Success. |
| `STURY_ERR_INVALID_ARG` | `1` | `NULL` pointer, unknown format ID, invalid JSON Pointer, or length overflow. |
| `STURY_ERR_SYNTAX` | `2` | Input syntax error, schema/jq/JSONPath/SQL/XPath/`sq` compile error, invalid HTML CSS selector, or malformed Zstd frame/dictionary. |
| `STURY_ERR_BUDGET` | `3` | Depth, node, memory, step, or entity/alias expansion budget exceeded. |
| `STURY_ERR_NO_MEMORY` | `4` | Allocator out of memory. |
| `STURY_ERR_UNSPELLABLE` | `5` | Target format cannot represent a value (e.g. non-object root for TOML). |
| `STURY_ERR_SCHEMA_INVALID` | `6` | Input parsed cleanly but failed schema validation in `stury_schema_check`. |
| `STURY_ERR_EDIT_REFUSED` | `7` | Overlay mutation or commit refused (e.g. layout conflict without `reflow`). |
| `STURY_ERR_QUERY_RUNTIME` | `8` | Runtime error during jq, JSONPath, SQL, XPath, or `sq` evaluation, or HTML rewriter handler failure. |
| `STURY_ERR_STOPPED` | `9` | Emit callback returned `false` to stop early. |
| `STURY_ERR_UNSUPPORTED` | `10` | Unsupported operation or schema feature. |
| `STURY_ERR_HALTED` | `11` | jq program terminated explicitly via `halt` / `halt_error`. |

Resource budgets are passed via an optional `const stury_budget_t *budget` (`NULL` or zero fields mean default/unlimited):

```c
typedef struct stury_budget {
    uint32_t depth;     /* Max container nesting depth (0 = default 10,000) */
    uint32_t nodes;     /* Max tape nodes kept in a build (0 = unlimited) */
    uint64_t memory;    /* Max memory in bytes (0 = unlimited) */
    uint64_t steps;     /* Max walk/eval steps (0 = unlimited) */
    uint64_t expansion; /* Max XML entity / YAML alias expansion bytes (0 = default) */
} stury_budget_t;
```

Sentinel: `STURY_NO_BYTE` (`UINT64_MAX`).

## Format IDs, capabilities, and facts

### Format IDs (`stury_format_t`)

| Constant | Value | Description |
| --- | --- | --- |
| `STURY_FORMAT_JSON` | `0` | Strict RFC 8259 JSON |
| `STURY_FORMAT_JSONC` | `1` | JSON with comments and trailing commas |
| `STURY_FORMAT_JSON5` | `2` | JSON5 1.0.0 |
| `STURY_FORMAT_TOML_1_0` | `3` | TOML 1.0 |
| `STURY_FORMAT_TOML_1_1` | `4` | TOML 1.1 (default for `"toml"` / `.toml`) |
| `STURY_FORMAT_XML` | `5` | XML 1.0 5th Ed. with namespaces & internal DTD |
| `STURY_FORMAT_CSV` | `6` | RFC 4180 CSV |
| `STURY_FORMAT_TSV` | `7` | Tab-separated values |
| `STURY_FORMAT_PLAIN` | `8` | Plain unquoted DSV |
| `STURY_FORMAT_CBOR` | `9` | RFC 8949 CBOR (any well-formed item) |
| `STURY_FORMAT_CBOR_PREFERRED` | `10` | CBOR preferred serialization |
| `STURY_FORMAT_CBOR_DETERMINISTIC` | `11` | CBOR deterministic serialization |
| `STURY_FORMAT_CBOR_LENGTH_FIRST` | `12` | CBOR length-first deterministic |
| `STURY_FORMAT_YAML` | `13` | YAML 1.2 (core schema) |
| `STURY_FORMAT_YAML_MERGE` | `14` | YAML 1.2 with `<<` merge keys |
| `STURY_FORMAT_HTML` | `15` | WHATWG HTML5 document |
| `STURY_FORMAT_HTML_FRAGMENT` | `16` | WHATWG HTML5 fragment |
| `STURY_FORMAT_MSGPACK` | `17` | MessagePack |
| `STURY_FORMAT_MSGPACK_COMPACT` | `18` | Compact shortest-encoding MessagePack |
| `STURY_FORMAT_ARROW` | `19` | Apache Arrow IPC File (Feather v2) |
| `STURY_FORMAT_ARROW_STREAM` | `20` | Apache Arrow IPC Stream |
| `STURY_FORMAT_PARQUET` | `21` | Apache Parquet |
| `STURY_FORMAT_XLSX` | `22` | Excel Workbook (`.xlsx`) |
| `STURY_FORMAT_ODS` | `23` | OpenDocument Spreadsheet (`.ods`) |
| `STURY_FORMAT_DOTENV` | `24` | dotenv (`.env`, `.env.*`) |
| `STURY_FORMAT_INI` | `25` | INI (`.ini`, `.cfg`) |
| `STURY_FORMAT_HCL` | `26` | HCL2 / Terraform (`.hcl`, `.tf`, `.tfvars`) |
| `STURY_FORMAT_BSTURY` | `27` | Native `.bstury` canonical binary container (see [docs/native.md](native.md)) |
| `STURY_FORMAT_PROPERTIES` | `28` | Java `.properties` (`java.util.Properties`) |
| `STURY_FORMAT_LUA` | `29` | Data-only Lua 5.4 config tables (`.lua`) |
| `STURY_FORMAT_UNKNOWN` | `255` | Sentinel returned on failed lookup/detection |

### Capabilities (`stury_caps_t`)

Returned by `stury_format_caps(fmt)`:

| Bitmask | Bit | Meaning |
| --- | --- | --- |
| `STURY_CAP_REWALK` | `1u << 0` | Format supports re-walking sub-spans from their start offset |
| `STURY_CAP_NAMES_AHEAD` | `1u << 1` | Keys precede values (e.g. DSV header / inline keys) |
| `STURY_CAP_BINARY` | `1u << 2` | Binary wire format (CBOR, MessagePack, Arrow, Parquet, XLSX, ODS, `.bstury`) |
| `STURY_CAP_JSON_NUMBERS` | `1u << 3` | Numbers match RFC 8259 JSON grammar |
| `STURY_CAP_WALKS_ALONE` | `1u << 4` | Independent walk with no document-wide table state |
| `STURY_CAP_FOLD_CSS` | `1u << 5` | ASCII element and attribute names fold case in CSS selector matching (HTML5) |
| `STURY_CAP_EXT_TAGS` | `1u << 6` | Numeric tags map to MessagePack `ext` types rather than CBOR tags |
| `STURY_CAP_PLAIN_EXPRS` | `1u << 7` | Unquoted HCL expression / template tokens |
| `STURY_CAP_BINARY_TYPED_NUMBERS` | `1u << 8` | Binary format distinguishes exact typed numbers (`1 = int`, `2 = float`); `.Binary` alone does not |
| `STURY_CAP_PRESERVE_FLOAT` | `1u << 9` | Format preserves distinct float values/spellings on edit/overlay |
| `STURY_CAP_DSV_TEXT_COERCE` | `1u << 10` | Format stores cells as raw text coerced on columnar write |

### Fact bitmasks (`stury_facts_t`)

Returned by `stury_format_facts(fmt)`, `stury_doc_facts(doc)`, and the optional `stury_facts_t *dropped` out-parameter of `stury_write` and `stury_overlay_commit`:

| Bitmask | Bit | Description |
| --- | --- | --- |
| `STURY_FACT_COMMENT` | `1u << 0` | Leading comment |
| `STURY_FACT_COMMENT_INLINE` | `1u << 1` | Same-line trailing comment |
| `STURY_FACT_COMMENT_FOOT` | `1u << 2` | Footer comment inside a container |
| `STURY_FACT_TAG` | `1u << 3` | Text tag (YAML tag or TOML datetime kind) |
| `STURY_FACT_TAG_NUMBER` | `1u << 4` | Numeric tag (CBOR tag or MessagePack ext type) |
| `STURY_FACT_ANCHOR` | `1u << 5` | YAML anchor |
| `STURY_FACT_ALIAS` | `1u << 6` | YAML alias |
| `STURY_FACT_INSTRUCTION` | `1u << 7` | XML processing instruction |
| `STURY_FACT_INSTRUCTION_FOOT` | `1u << 8` | Trailing XML processing instruction |
| `STURY_FACT_DOCTYPE` | `1u << 9` | XML/HTML doctype |
| `STURY_FACT_DIRECTIVE` | `1u << 10` | Document directive (XML decl, YAML `%YAML`/`%TAG`) |
| `STURY_FACT_ATTRIBUTE` | `1u << 11` | XML/HTML element attribute |
| `STURY_FACT_NAMESPACE` | `1u << 12` | XML/HTML namespace scope |
| `STURY_FACT_STYLE` | `1u << 13` | Scalar or container formatting style |
| `STURY_FACT_NAME` | `1u << 14` | Element name metadata |
| `STURY_FACT_CONTENT` | `1u << 15` | Element content metadata |
| `STURY_FACT_FORMULA` | `1u << 16` | Spreadsheet formula (reported dropped by value-only writes) |
| `STURY_FACT_MERGE` | `1u << 17` | Spreadsheet merged-cell range (reported dropped by value-only writes) |
| `STURY_FACT_HIDDEN` | `1u << 18` | Spreadsheet hidden sheets/rows/columns (reported dropped by value-only writes) |
| `STURY_FACT_ABSENT` | `1u << 19` | Missing tabular cells emitted as empty |
| `STURY_FACT_TEMPLATE_SYNTAX` | `1u << 20` | Live template/interpolation syntax in a string |
| `STURY_FACT_LINK` | `1u << 21` | Spreadsheet hyperlink URL or internal sheet target |
| `STURY_FACT_TABLE` | `1u << 22` | Excel Table metadata (reported dropped by value-only writes) |
| `STURY_FACT_DEFINED_NAME` | `1u << 23` | Workbook/sheet defined name metadata (reported dropped by value-only writes) |
| `STURY_FACT_AUTO_FILTER` | `1u << 24` | Worksheet auto-filter metadata (reported dropped by value-only writes) |
| `STURY_FACTS_COMMENTS` | `0x7` | Shorthand for all three comment bits |

## API summary

- **Version**: `stury_version`
- **Arena**: `stury_arena_new`, `stury_arena_reset`, `stury_arena_free`
- **Formats**: `stury_format_by_name`, `stury_format_of_path`, `stury_format_detect`, `stury_format_caps`, `stury_format_facts`
- **Documents, inspection, & formatting**: `stury_validate`, `stury_build`, `stury_inspect`, `stury_doc_free`, `stury_doc_facts`, `stury_doc_node_count`, `stury_write`, `stury_fmt_range` (formats only the minimal syntax node(s) covering a 1-based half-open line:col range `[start_line:start_col, end_line:end_col)` and splices the result back into `src`, taking optional `const stury_write_opts_t *opts` and `const stury_build_opts_t *build_opts`), `stury_diff`
- **Schemas (JSON Schema Drafts 4–2020-12, SQL DDL, XSD, DTD)**: `stury_schema_compile`, `stury_schema_free`, `stury_schema_check`, `stury_schema_infer`, `stury_schema_diff`
- **Lossless overlay editing (RFC 6901 JSON Pointer paths, jq & `sq` updates)**: `stury_overlay_new`, `stury_overlay_free`, `stury_overlay_set_json`, `stury_overlay_del_path` (deleting a missing path or traversing through scalars / non-index array segments returns `STURY_OK` as an idempotent no-op; RFC 6901 `-` delete returns `STURY_ERR_EDIT_REFUSED`), `stury_overlay_apply_jq`, `stury_overlay_apply_sq`, `stury_overlay_commit` (pass `STURY_FORMAT_UNKNOWN` as `target` to commit in the base document's own format, or another format ID to convert the edited document)
- **Queries (jq, RFC 9535 JSONPath, stateless SQL, W3C XPath 1.0, `sq`)**: `stury_query_compile`, `stury_query_free`, `stury_query_eval`
- **Streaming HTML Rewriter (`lol_html`-style)**: `stury_html_rewriter_new`, `stury_html_rewriter_free`, `stury_html_rewriter_on_element`, `stury_html_rewriter_on_text`, `stury_html_rewriter_write`, `stury_html_rewriter_end`, plus element (`stury_html_el_*`), text chunk (`stury_html_text_*`), and end-tag (`stury_html_end_tag_*`) mutation handles
- **Zstandard (RFC 8878) dictionaries, compression, and decompression**: `stury_zstd_dict_new` (accepts both RFC 8878 §5 formatted dictionaries and raw content dictionaries), `stury_zstd_dict_free`, `stury_zstd_decompress` (supports concatenated frames and optional `stury_budget_t.memory` output limit), `stury_zstd_compress` (`level` `0` = default `3`, or `1..9`)
- **Apache Arrow C Data & C Stream Interface**: `stury_doc_export_arrow`, `stury_doc_export_arrow_stream`, `stury_arrow_stream_open`, `stury_doc_from_arrow`, `stury_arrow_schema_release`, `stury_arrow_array_release`, `stury_arrow_stream_release`
- **Incremental partial streaming**: `stury_partial_new`, `stury_partial_free`, `stury_partial_feed`, `stury_partial_snapshot_json`, `stury_partial_snapshot_doc`
- **Indexed multi-format filestore (`stury_store_*`)**: `stury_store_open_memory`, `stury_store_open_io`, `stury_store_free`, `stury_store_put`, `stury_store_get`, `stury_store_edit`, `stury_store_rm`, `stury_store_mv`, `stury_store_ls_json`, `stury_store_stat_json`, `stury_store_compact`, `stury_store_index_add`, `stury_store_index_rm`, `stury_store_index_ls_json`, `stury_store_search_json`, `stury_store_query_json`

## Extended inspection, schema, query, and editing APIs

### Document inspection and extended build options

- `stury_inspect(a, src, len, fmt, opts, &out_json, &out_json_len)`: inspects `src` with optional `stury_build_opts_t` and writes a compact UTF-8 JSON metadata summary (format, size, sheets/columns/row counts, facts, etc.) into `a`.
- `stury_validate(a, src, len, fmt, opts)` / `stury_build(a, src, len, fmt, opts, &out_doc)`: validates or builds a `stury_doc_t` using an optional `stury_build_opts_t` (`NULL` or zero-initialized = defaults):
  - `flags`: bitmask of `STURY_BUILD_NO_HEADER` (`1u << 0`), `STURY_BUILD_ALL_SHEETS` (`1u << 1`), `STURY_BUILD_SKIP_HIDDEN_ROWS` (`1u << 2`), `STURY_BUILD_SKIP_HIDDEN_COLS` (`1u << 3`), `STURY_BUILD_INFER_TYPES` (`1u << 4`), and `STURY_BUILD_SKIP_HIDDEN_SHEETS` (`1u << 5`).
  - `budget`: `stury_budget_t` limits.
  - `sheet_selector`: `STURY_SHEET_SELECTOR_SHEET` (`0`), `STURY_SHEET_SELECTOR_TABLE` (`1`), `STURY_SHEET_SELECTOR_RANGE` (`2`), or `STURY_SHEET_SELECTOR_DEFINED_NAME` (`3`), paired with `sheet_name` / `sheet_name_len`.
  - `header_row`: 1-based worksheet header row (`0` = default/first).
  - `csv_delim`: delimiter byte for CSV/TSV (`0` = format default).
  - `dups_policy`: `STURY_DUPS_DEFAULT` (`0`), `STURY_DUPS_LAST` (`1`), `STURY_DUPS_FIRST` (`2`), `STURY_DUPS_ALL` (`3`), `STURY_DUPS_REFUSE` (`4`), or `STURY_DUPS_GROUP` (`5`).
- `stury_write(a, doc, to, opts, &out, &out_len, &dropped)`: serializes `doc` into format `to` using an optional `stury_write_opts_t` (`NULL` or zero-initialized = compact defaults):
  - `flags`: bitmask of `STURY_WRITE_TAB` (`1u << 0`), `STURY_WRITE_SORT_KEYS` (`1u << 1`), `STURY_WRITE_ASCII` (`1u << 2`), `STURY_WRITE_NO_HEADER` (`1u << 3`), `STURY_WRITE_CRLF` (`1u << 4`), and `STURY_WRITE_ALLOW_MIXED` (`1u << 5`).
  - `indent`: spaces per indent level (`0` with `!STURY_WRITE_TAB` = compact). Formats that do not support indentation (`CSV`, `TSV`, `PLAIN`, `CBOR`, `MSGPACK`, `PARQUET`, `ARROW`, `XLSX`, `ODS`, `DOTENV`, `PROPERTIES`, `BSTURY`) reject non-zero `indent` / `STURY_WRITE_TAB` with `STURY_ERR_INVALID_ARG`.
  - `framing`: JSON record framing — `STURY_FRAMING_NONE` (`0`), `STURY_FRAMING_LINES` (`1`, NDJSON; requires compact output and emits one record per line for root arrays), or `STURY_FRAMING_SEQ` (`2`, RFC 7464 JSON-seq).
  - `delim`: DSV delimiter byte for `CSV`/`TSV`/`PLAIN` (`0` = spec default).
  - `yaml_dialect`: `STURY_YAML_CORE` (`0`), `STURY_YAML_JSON` (`1`), `STURY_YAML_FAILSAFE` (`2`), or `STURY_YAML_1_1` (`3`).
  - `xml_root` / `xml_root_len`: optional XML wrapper element name (valid XML NCName).
  - `sheet_name` / `sheet_name_len`: optional XLSX/ODS worksheet name.

### Multi-language schemas, structured diagnostics, inference, and schema diff

Schema language selector `stury_schema_lang_t`: `STURY_SCHEMA_JSON` (`0`), `STURY_SCHEMA_DDL` (`1`), `STURY_SCHEMA_XSD` (`2`), and `STURY_SCHEMA_DTD` (`3`).

- `stury_schema_compile(a, schema_src, schema_len, lang, &out)`: compiles a schema in any supported language. `STURY_SCHEMA_DDL` compiles with `as_array = true` so the schema validates whole tabular documents (arrays of row objects) directly.
- `stury_schema_check(a, schema, src, len, fmt, build_opts, max_errors, &out_valid, &out_errors_json, &out_errors_json_len)`: validates `src` against `schema`. Pass `out_errors_json == NULL && out_errors_json_len == NULL` for the fast streaming path (`a` is optional; `max_errors` is ignored). If either `out_errors_json` or `out_errors_json_len` is non-`NULL`, both pointers and `a` must be non-`NULL` (otherwise `STURY_ERR_INVALID_ARG`); stury collects up to `max_errors` (`0` = unlimited) structured diagnostics into `a` as a UTF-8 JSON array `[{"path":"...","line":N,"col":M,"at":U,"keyword":"...","message":"..."}]`. On validation failure, sets `*out_valid = false`, populates `out_errors_json` (if requested), and returns `STURY_ERR_SCHEMA_INVALID`.
- `stury_schema_infer(a, doc, &out, &out_len)`: infers a JSON Schema (Draft 2020-12) from `doc` and writes UTF-8 JSON into `a`.
- `stury_schema_diff(a, old_schema, new_schema, &out_json, &out_json_len)`: compares two compiled schemas for backward/forward compatibility and writes `{"backward":...,"forward":...,"changes":[...],"witness_backward"?:...,"witness_forward"?:...}` into `a`.

### Unified queries, sandboxed cross-file resolution, and provenance (`stury_query_compile`, `stury_query_eval`)

Query language selector `stury_query_lang_t`: `STURY_QUERY_JQ` (`0`), `STURY_QUERY_JSONPATH` (`1`), `STURY_QUERY_SQL` (`2`), `STURY_QUERY_XPATH` (`3`), and `STURY_QUERY_SQ` (`4`).

- `stury_query_compile(a, src, len, lang, &out)` / `stury_query_free(prog)`: compiles a query in `lang` into an immutable, thread-safe `stury_query_t` handle. For `STURY_QUERY_SQ`, query expressions run with `stury_query_eval` and `update { ... }` blocks run with `stury_overlay_apply_sq`.
- `stury_query_eval(a, prog, src, len, fmt, opts, emit, emit_ctx)`: evaluates `prog` against `src` with optional `stury_eval_opts_t`. In `STURY_QUERY_SQL`, the primary input document `src` is bound to both table names `input` and `_` (e.g. `SELECT * FROM _` or `SELECT * FROM input`). For `STURY_QUERY_SQL`, `src == NULL`, `len == 0`, and `fmt == STURY_FORMAT_UNKNOWN` are permitted when querying solely resolved external sources.
- **Buffer pointer contract:** Required input buffers (`src`, `pointer`, `json`, `schema_src`, `selector`, `dict_bytes`, `name`, `path`) reject `NULL` with `STURY_ERR_INVALID_ARG` even when `len == 0` (to pass an empty RFC 6901 root pointer or empty string, pass a non-`NULL` pointer such as `""` with `len == 0`). The sole required-input exception is `stury_query_eval` for `STURY_QUERY_SQL` with `src == NULL`, `len == 0`, and `fmt == STURY_FORMAT_UNKNOWN` when the query does not reference the main input. Optional struct string fields (`opts.sheet_name`, `opts.xml_root`), `stury_source_resolve_fn` output buffers, `stury_html_rewriter_write` chunks, `stury_html_el_set_attr` `val`, and `stury_html_*_insert` `content` accept `{NULL, 0}`.

`stury_eval_opts_t` configures query evaluation:

- `flags`: bitmask supporting `STURY_EVAL_WHERE` (`1u << 0`).
  - For jq, SQL, and `sq`, when `STURY_EVAL_WHERE` is set, each emitted result is wrapped in a compact JSON provenance envelope `{"value":<v>,"path":"/...","line":N,"col":M,"at":B}` delivered via `stury_emit_fn` (constructed or aggregated values omit `path`; binary formats and unplaced values omit `line`, `col`, and `at`).
  - For JSONPath, when `STURY_EVAL_WHERE` is set, each emitted result is wrapped in `{"value":<v>,"path":"<RFC 9535 normalized path>"}`.
  - XPath currently accepts only `flags == 0` (compile/eval depth limit is `192`).
- `budget`: `stury_budget_t` resource limits.
- `resolve` / `resolve_ctx`: optional `stury_source_resolve_fn` callback resolving referenced external sources (such as SQL `FROM 'file.csv'` / `JOIN 'file.csv'` or named bindings) to host-owned in-memory byte slices (`{NULL, 0}` empty resolved buffers are accepted; `*out_fmt = STURY_FORMAT_UNKNOWN` auto-detects from name or bytes; `out_build_opts` is pre-zeroed). Return `false` to refuse or signal not-found.
- `primary_opts`: optional `const stury_build_opts_t *` for parsing the primary `src`.

### Overlay commits, structured JSON assignment, jq updates, and document diff

- `stury_overlay_set_json(a, ov, pointer, pointer_len, json, json_len)`: parses a single strict RFC 8259 JSON value (`null`, boolean, number, string, array, or object — including nested containers and escaped strings) and assigns it structurally at RFC 6901 JSON Pointer `pointer` (including `/-` array append and `/len` append on tabular formats like CSV/TSV), so every target format (JSON, YAML, TOML, CSV, TSV, XML, etc.) spells it natively. Returns `STURY_ERR_SYNTAX` on malformed JSON.
- `stury_overlay_commit(a, ov, target, flags, &out, &out_len, &dropped)`: commits edits in `ov` into `a` with commit flags (`0` = default):
  - `STURY_COMMIT_REFLOW` (`1u << 0`): allow reflowing layout when format-preserving splice is impossible.
  - `STURY_COMMIT_EDIT_ANCHORS` (`1u << 1`): allow editing YAML anchor definitions.
  - `STURY_COMMIT_OVERWRITE_FORMULAS` (`1u << 2`): allow value-only writes to overwrite spreadsheet formula cells.
- `stury_overlay_apply_jq(a, ov, prog, budget)`: evaluates a compiled `STURY_QUERY_JQ` update filter `prog` against `ov` and reconciles the single output back onto `ov` in place while preserving document-origin formatting. Returns `STURY_ERR_INVALID_ARG` if `prog` was not compiled with `STURY_QUERY_JQ`.
- `stury_overlay_apply_sq(a, ov, prog, budget)`: evaluates a compiled `STURY_QUERY_SQ` `update { ... }` program `prog` against `ov` and applies the resulting surgical mutations and metadata fact edits onto `ov` in place while preserving document-origin formatting. Returns `STURY_ERR_INVALID_ARG` if `prog` was not compiled with `STURY_QUERY_SQ` or is not an `update` program.
- `stury_diff(a, old_doc, new_doc, mode, &out_json, &out_json_len)`: compares two parsed documents into `a` according to `stury_diff_mode_t`:
  - `STURY_DIFF_VALUE` (`0`): JSON array of structural changes `[{"path":...,"op":...,"old"?:...,"new"?:...}]`.
  - `STURY_DIFF_SHAPE` (`1`): schema compatibility report `{"backward":...,"forward":...,"changes":[...],"witness_backward"?:...,"witness_forward"?:...}`.
  - `STURY_DIFF_JSON_PATCH` (`2`): RFC 6902 JSON Patch array `[{"op":...,"path":...,"value"?:...}]`.

### Streaming HTML rewriter (`stury_html_rewriter_*`)

Rewrites HTML chunks in a single streaming pass via CSS selector callbacks, delivering output bytes through `stury_emit_fn`:

- **Options (`stury_html_rewriter_opts_t`)**: `{ size_t max_depth; size_t max_buffer_bytes; size_t max_memory; }` (`NULL` or zero fields = defaults: `512`, `1 MiB`, `32 MiB`).
- **Insertion positions (`stury_html_pos_t`)**: `STURY_HTML_POS_BEFORE` (`0`), `STURY_HTML_POS_AFTER` (`1`), `STURY_HTML_POS_PREPEND` (`2`), `STURY_HTML_POS_APPEND` (`3`), `STURY_HTML_POS_SET_INNER` (`4`), `STURY_HTML_POS_REPLACE` (`5`).
- **Lifecycle & streaming**:
  - `stury_html_rewriter_new(a, opts, sink, sink_ctx, &out)` / `stury_html_rewriter_free(rw)`
  - `stury_html_rewriter_on_element(a, rw, selector, selector_len, fn, ctx)` (rejects lookahead selectors such as `:has()` with `STURY_ERR_UNSUPPORTED` and invalid selectors or `(NULL, 0)` with `STURY_ERR_SYNTAX` / `STURY_ERR_INVALID_ARG`)
  - `stury_html_rewriter_on_text(a, rw, selector, selector_len, fn, ctx)` (same selector rules as `on_element`)
  - `stury_html_rewriter_write(a, rw, chunk, len)` (accepts `(NULL, 0)` as a no-op) / `stury_html_rewriter_end(a, rw)`
- **Element handles (`stury_html_el_t`, valid only inside `stury_html_el_fn`)**:
  - `stury_html_el_tag_name(el, &out, &out_len)` / `stury_html_el_set_tag_name(el, name, len)` (borrowed `tag_name` slice is invalidated immediately by `set_tag_name`)
  - `stury_html_el_get_attr(el, name, name_len, &val, &val_len)` (`val` and `val_len` may be `NULL` to test attribute existence; borrowed `val` slice is invalidated immediately by `set_attr` or `remove_attr`) / `stury_html_el_set_attr(el, name, name_len, val, val_len)` (`val` accepts `(NULL, 0)`) / `stury_html_el_remove_attr(el, name, name_len)`
  - `stury_html_el_insert(el, pos, content, len, is_html)` (all 6 `STURY_HTML_POS_*` positions; `content` accepts `(NULL, 0)`)
  - `stury_html_el_remove(el)` / `stury_html_el_remove_and_keep_content(el)`
  - `stury_html_el_on_end_tag(el, fn, ctx)`
- **Text chunk handles (`stury_html_text_t`, valid only inside `stury_html_text_fn`)**:
  - `stury_html_text_bytes(tc, &out, &out_len)` / `stury_html_text_is_last(tc)`
  - `stury_html_text_insert(tc, pos, content, len, is_html)` (`BEFORE`, `AFTER`, `REPLACE`; `content` accepts `(NULL, 0)`) / `stury_html_text_remove(tc)`
- **End-tag handles (`stury_html_end_tag_t`, valid only inside `stury_html_end_tag_fn`)**:
  - `stury_html_end_tag_name(et, &out, &out_len)`
  - `stury_html_end_tag_insert(et, pos, content, len, is_html)` (`BEFORE`, `AFTER` only; `REPLACE` and other positions return `STURY_ERR_INVALID_ARG`; `content` accepts `(NULL, 0)`) / `stury_html_end_tag_remove(et)`

### Apache Arrow C Data Interface & C Stream Interface

`stury.h` defines the canonical `struct ArrowSchema` (72 B on 64-bit), `struct ArrowArray` (80 B), and `struct ArrowArrayStream` (40 B) ABI layouts inside standard `#ifndef ARROW_C_DATA_INTERFACE` and `#ifndef ARROW_C_STREAM_INTERFACE` guards so `stury.h` composes cleanly with PyArrow, DuckDB, Polars, Arrow C++, and nanoarrow.

| Flag (`stury_arrow_flags_t`) | Value | Meaning |
| --- | --- | --- |
| `0` (default) | `0` | Owned standard Arrow buffers (`"u"`/`"z"` for strings/binaries) backed by an atomic refcounted arena; zero dependency on `doc` or `data` after export. |
| `STURY_ARROW_UTF8_VIEW` | `1u << 0` | Export strings/binaries as 16-byte `Utf8View` (`"vu"`) / `BinaryView` (`"vz"`) (`n_buffers = 3 + k` with mandatory `const int64_t[k]` lengths at `buffers[2 + k]`). |
| `STURY_ARROW_BORROW_SRC` | `1u << 1` | Opt-in zero-copy borrowing of caller-pinned `doc` / `data` (including uncompressed Arrow IPC RecordBatch buffers). Caller must keep source alive until stream and all yielded arrays/children are released. |

| Entry point | Behavior & ownership |
| --- | --- |
| `stury_doc_export_arrow(a, doc, flags, &out_schema, &out_array)` | Exports a tabular/structured `stury_doc_t` as a top-level `"+s"` Struct. Children share an atomic refcounted arena and may be moved or released in any order. |
| `stury_doc_export_arrow_stream(a, doc, flags, batch_rows, &out_stream)` | Exports `doc` as a batched `ArrowArrayStream` (`batch_rows == 0` defaults to `65,536`). |
| `stury_arrow_stream_open(a, data, len, fmt, flags, opts, &out_stream)` | Opens an `ArrowArrayStream` directly from bytes (zero-copy RecordBatches for uncompressed Arrow IPC under `STURY_ARROW_BORROW_SRC`; also Parquet, CSV/TSV/DSV, JSON/NDJSON, XLSX/ODS, YAML, CBOR, `.bstury`, etc.). |
| `stury_doc_from_arrow(a, &schema, &array, &out_doc)` | Imports an `ArrowSchema` + `ArrowArray` (primitives, bool, null, `"u"`/`"U"`/`"vu"`, `"z"`/`"Z"`/`"vz"`, `"w:N"`, dates/times/timestamps, decimals, `"+l"`/`"+L"`/`"+w:N"`/`"+s"`/`"+m"`, non-zero slice offsets) into an owned `stury_doc_t` without releasing `schema`/`array`. |
| `stury_arrow_{schema,array,stream}_release(ptr)` | Null-safe helpers invoking `.release` and setting `.release = NULL`. |

Errors map to `STURY_ERR_INVALID_ARG` (null/malformed structs, negative lengths/offsets, stride overflow), `STURY_ERR_UNSUPPORTED` (unsupported Arrow types such as dictionary-encoded arrays), `STURY_ERR_UNSPELLABLE` (non-tabular root), `STURY_ERR_SYNTAX` (invalid IPC/UTF-8/offsets), `STURY_ERR_BUDGET`, or `STURY_ERR_NO_MEMORY`.

```c
/* Export a CSV document to an ArrowArrayStream and import each batch back into a stury_doc_t */
struct ArrowArrayStream stream = {0};
if (stury_arrow_stream_open(arena, csv_bytes, csv_len, STURY_FORMAT_CSV,
                            STURY_ARROW_UTF8_VIEW, &bopts, &stream).code == STURY_OK) {
    struct ArrowSchema schema = {0};
    if (stream.get_schema(&stream, &schema) == 0) {
        struct ArrowArray batch = {0};
        while (stream.get_next(&stream, &batch) == 0 && batch.release != NULL) {
            stury_doc_t *imported = NULL;
            if (stury_doc_from_arrow(arena, &schema, &batch, &imported).code == STURY_OK) {
                stury_doc_free(imported);
            }
            stury_arrow_array_release(&batch);
        }
        stury_arrow_schema_release(&schema);
    }
    stury_arrow_stream_release(&stream);
}
```

### Incremental partial streaming (`stury_partial_*`)

Feeds arbitrary byte chunks (including 1-byte or token streams) into piece-capable formats with optional open-spine schema validation. `stury_partial_t` is not thread-safe; serialize calls per handle.

| Format group | Snapshot availability |
| --- | --- |
| `JSON`, `JSONC`, `JSON5`, `XML`, `CSV`, `TSV`, `PLAIN` | Incremental snapshots emitted mid-stream (`STURY_PARTIAL_INCOMPLETE`) as well as on completion. |
| `TOML_1_0`, `TOML_1_1`, `HTML`, `HTML_FRAGMENT` | Buffered until `is_last = true`; snapshots become available upon completion (`STURY_PARTIAL_COMPLETE`). |

| Type / constant | Definition |
| --- | --- |
| `stury_partial_status_t` | `STURY_PARTIAL_INCOMPLETE` (`0`), `STURY_PARTIAL_COMPLETE` (`1`), `STURY_PARTIAL_ERROR` (`2`). |
| `stury_partial_state_t` | `{ stury_partial_status_t status; uint32_t _pad; uint64_t consumed_bytes; const char *open_path; size_t open_path_len; }` (`open_path` is an RFC 6901 pointer, arena-owned when `a != NULL` or backed by `ps` until next feed/free when `a == NULL`). |

- `stury_partial_new(a, fmt, schema_opt, opts_opt, &out_partial)` / `stury_partial_free(ps)`: creates and destroys a partial decoder (buffer capped by `opts_opt->budget.memory`, default `64 MiB`; `schema_opt` is borrowed until `stury_partial_free`).
- `stury_partial_feed(a, ps, chunk, chunk_len, is_last, &out_state)`: pushes a chunk (`(NULL, 0)` allowed to flush), validates closed values eagerly while deferring close-only and whole-container constraints (`required`, `minProperties`, `minItems`, `dependentRequired`, `dependencies`, `contains`, `minContains`, `anyOf`, `oneOf`, `not`, `const`, `enum`, `dependentSchemas`, DDL `check`, and `then`/`else` branches under an open container) strictly on truly open containers. Schema violations return `STURY_ERR_SCHEMA_INVALID`; feeding after `STURY_PARTIAL_COMPLETE` or `STURY_PARTIAL_ERROR` returns `STURY_ERR_INVALID_ARG`.
- `stury_partial_snapshot_json(a, ps, &out_json, &out_len)` / `stury_partial_snapshot_doc(a, ps, &out_doc)`: returns arena-owned compact JSON or an independent owned `stury_doc_t` (freed by `stury_doc_free`). Non-finite floats (`NaN`/`Infinity`) are preserved for JSON5, TOML, and `--non-finite`. Snapshot failures (such as a tight node/memory budget) are non-destructive: `ps` stays usable for subsequent `stury_partial_feed` calls.

```c
stury_partial_t *ps = NULL;
stury_partial_state_t st = {0};
if (stury_partial_new(arena, STURY_FORMAT_JSON, schema, NULL, &ps).code == STURY_OK) {
    const char *c1 = "{\"name\":\"ada\",\"scores\":[10,";
    const char *c2 = "20]}";
    if (stury_partial_feed(arena, ps, (const uint8_t *)c1, strlen(c1), false, &st).code == STURY_OK) {
        /* st.status == STURY_PARTIAL_INCOMPLETE, st.open_path == "/scores" */
        uint8_t *snap = NULL;
        size_t snap_len = 0;
        if (stury_partial_snapshot_json(arena, ps, &snap, &snap_len).code == STURY_OK) {
            /* snap == "{\"name\":\"ada\",\"scores\":[10]}" */
        }
        stury_partial_feed(arena, ps, (const uint8_t *)c2, strlen(c2), true, &st);
    }
    stury_partial_free(ps);
}
```

### Indexed multi-format filestore (`stury_store_*`)

Exposes `stury.Store` across the C ABI without any OS/filesystem dependency inside `libstury`. `stury_store_t` is not thread-safe; serialize calls per handle. Byte and JSON outputs returned by `stury_store_get` and `stury_store_*_json` are allocated in the caller's arena `a`.

| Enum / struct | Values / fields |
| --- | --- |
| `stury_store_io_err_t` | `OK` (`0`), `NOT_FOUND` (`1`), `ALREADY_EXISTS` (`2`), `PERMISSION` (`3`), `INVALID_PATH` (`4`), `NOT_DIR` (`5`), `IS_DIR` (`6`), `BUSY` (`7`), `FAILED` (`8`), `NO_MEMORY` (`9`), `UNSUPPORTED` (`10`). |
| `stury_store_keep_raw_t` | `STURY_STORE_KEEP_RAW_AUTO` (`0`, keep raw Zstd sidecar for text files <= 16 MiB), `STURY_STORE_KEEP_RAW_ALWAYS` (`1`), `STURY_STORE_KEEP_RAW_NEVER` (`2`). |
| `stury_store_search_flags_t` | `0` (keys + values), `STURY_STORE_SEARCH_KEYS_ONLY` (`1u << 0`), `STURY_STORE_SEARCH_VALUES_ONLY` (`1u << 1`). Passing both flags returns `STURY_ERR_INVALID_ARG`. |
| `stury_store_stat_t` | `{ uint64_t size; int64_t mtime_ns; uint8_t is_dir; uint8_t exists; uint8_t _pad[6]; }`. In `stury_store_io_t.stat_path`, missing paths may return either `STURY_STORE_IO_OK` with `exists = 0` or `STURY_STORE_IO_NOT_FOUND`. |
| `stury_store_io_t` | Pluggable storage vtable (`ctx`, `read_file`, `write_new`, `write_atomic`, `remove_file`, `list_dir`, `stat_path`, `mkdir_all`, `lock_shared`, `lock_exclusive`, `unlock`, optional `destroy_ctx`). `destroy_ctx` is invoked by `stury_store_free` only after a successful `stury_store_open_io`. |

| Store condition | `stury_err_code_t` |
| --- | --- |
| Invalid path, invalid option, unknown format, non-empty `file_opt` with SQL/`sq` | `STURY_ERR_INVALID_ARG` |
| Input parse failure, query compile error, corrupt manifest/blob/index | `STURY_ERR_SYNTAX` |
| Overlay edit refusal | `STURY_ERR_EDIT_REFUSED` |
| Target encoding/write refusal | `STURY_ERR_UNSPELLABLE` |
| Allocator OOM | `STURY_ERR_NO_MEMORY` |
| Not found, already exists, alias/sync conflict, unique index violation, query runtime error, storage I/O error | `STURY_ERR_QUERY_RUNTIME` |

- **Opening & closing**: `stury_store_open_memory(a, &out_store)`, `stury_store_open_io(a, &io, create_if_missing, &out_store)`, `stury_store_free(store)`.
- **CRUD & maintenance**: `stury_store_put`, `stury_store_get` (`to_fmt == STURY_FORMAT_UNKNOWN` returns verbatim raw sidecar or origin format), `stury_store_edit` (`STURY_QUERY_JQ` or `STURY_QUERY_SQ`), `stury_store_rm`, `stury_store_mv`, `stury_store_ls_json`, `stury_store_stat_json`, `stury_store_compact`.
- **Indexes, search, and queries**: `stury_store_index_add`, `stury_store_index_rm`, `stury_store_index_ls_json`, `stury_store_search_json` (`limit == 0` defaults to 20, clamped at 10,000), and `stury_store_query_json` (`STURY_QUERY_SQL`, `STURY_QUERY_SQ`, or `STURY_QUERY_JQ`; `file_opt` is valid only for `STURY_QUERY_JQ` and returns `STURY_ERR_INVALID_ARG` for SQL/`sq`).

```c
stury_store_t *store = NULL;
if (stury_store_open_memory(arena, &store).code == STURY_OK) {
    const char *yaml = "port: 8080\nstatus: timeout\n";
    stury_store_put(arena, store, "services/auth.yaml", 18,
                    (const uint8_t *)yaml, strlen(yaml),
                    STURY_FORMAT_UNKNOWN, NULL, STURY_STORE_KEEP_RAW_AUTO, NULL);
    stury_store_edit(arena, store, "auth", 4, ".port = 9090", 12, STURY_QUERY_JQ);

    uint8_t *out = NULL;
    size_t out_len = 0;
    if (stury_store_query_json(arena, store, "SELECT path, format FROM _files", 31,
                               STURY_QUERY_SQL, NULL, &out, &out_len).code == STURY_OK) {
        printf("%.*s\n", (int)out_len, (const char *)out);
    }
    stury_store_free(store);
}
```

## C99 / C\+\+11 quickstart

```c
#include "capi/stury.h"

#include <stdio.h>
#include <string.h>

static bool on_jq_value(void *ctx, const uint8_t *bytes, size_t len) {
    (void)ctx;
    printf("jq: %.*s\n", (int)len, (const char *)bytes);
    return true;
}

int main(void) {
    stury_arena_t *arena = stury_arena_new();
    if (!arena) return 1;

    /* 1. Convert YAML to compact JSON via build + write */
    const char *yaml = "# service config\nname: ada\nport: 8080\n";
    uint8_t *json_out = NULL;
    size_t json_len = 0;
    stury_facts_t dropped = 0;
    stury_doc_t *ydoc = NULL;

    stury_err_t err = stury_build(arena, (const uint8_t *)yaml, strlen(yaml), STURY_FORMAT_YAML, NULL, &ydoc);
    if (err.code == STURY_OK) {
        err = stury_write(arena, ydoc, STURY_FORMAT_JSON, NULL, &json_out, &json_len, &dropped);
        stury_doc_free(ydoc);
    }
    if (err.code != STURY_OK) {
        fprintf(stderr, "convert error: %s\n", err.message);
        stury_arena_free(arena);
        return 1;
    }
    printf("json (%s): %.*s\n",
           (dropped & STURY_FACTS_COMMENTS) ? "comments dropped" : "lossless",
           (int)json_len, (const char *)json_out);

    /* 2. Lossless edit preserving JSONC comments */
    const char *jsonc = "{\n  // keep this comment\n  \"port\": 8080\n}\n";
    stury_doc_t *doc = NULL;
    err = stury_build(arena, (const uint8_t *)jsonc, strlen(jsonc), STURY_FORMAT_JSONC, NULL, &doc);
    if (err.code == STURY_OK) {
        stury_overlay_t *ov = NULL;
        if (stury_overlay_new(arena, doc, &ov).code == STURY_OK) {
            stury_overlay_set_json(arena, ov, "/port", 5, (const uint8_t *)"9090", 4);
            uint8_t *edited = NULL;
            size_t edited_len = 0;
            if (stury_overlay_commit(arena, ov, STURY_FORMAT_UNKNOWN, 0, &edited, &edited_len, NULL).code == STURY_OK) {
                printf("edited:\n%.*s", (int)edited_len, (const char *)edited);
            }
            stury_overlay_free(ov);
        }
        stury_doc_free(doc);
    }

    /* 3. Compile a jq query once and run it on YAML */
    stury_query_t *prog = NULL;
    if (stury_query_compile(arena, ".name", 5, STURY_QUERY_JQ, &prog).code == STURY_OK) {
        stury_query_eval(arena, prog, (const uint8_t *)yaml, strlen(yaml), STURY_FORMAT_YAML, NULL, on_jq_value, NULL);
        stury_query_free(prog);
    }

    stury_arena_free(arena);
    return 0;
}
```

Compile and link (macOS / Linux):

```sh
cc -std=c99 -Wall -Wextra -Werror -Isrc main.c build/capi/libstury.dylib -Wl,-rpath,build/capi -o main
# or with C++11:
c++ -std=c++11 -Wall -Wextra -Werror -Isrc main.cpp build/capi/libstury.so -Wl,-rpath,build/capi -o main
# or statically against build/capi/libstury.a (add -lm -ldl on Linux):
cc -std=c99 -Wall -Wextra -Werror -Isrc main.c build/capi/libstury.a -pthread -o main
```

## Python `ctypes` quickstart

```python
import ctypes

class SturyErr(ctypes.Structure):
    _fields_ = [
        ("code", ctypes.c_uint32),
        ("at", ctypes.c_uint64),
        ("message", ctypes.c_char_p),
    ]

EMIT_FN = ctypes.CFUNCTYPE(
    ctypes.c_bool, ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t
)

lib = ctypes.CDLL("./build/capi/libstury.dylib")  # or libstury.so / stury.dll
vp, cp, sz, u32 = ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_uint32
u8p = ctypes.POINTER(ctypes.c_uint8)

lib.stury_arena_new.restype = vp
lib.stury_arena_free.argtypes = [vp]
lib.stury_format_by_name.argtypes = [cp, sz]
lib.stury_format_by_name.restype = u32
lib.stury_build.argtypes = [vp, cp, sz, u32, vp, ctypes.POINTER(vp)]
lib.stury_build.restype = SturyErr
lib.stury_doc_free.argtypes = [vp]
lib.stury_write.argtypes = [
    vp, vp, u32, vp, ctypes.POINTER(u8p), ctypes.POINTER(sz), ctypes.POINTER(u32)
]
lib.stury_write.restype = SturyErr
lib.stury_query_compile.argtypes = [vp, cp, sz, u32, ctypes.POINTER(vp)]
lib.stury_query_compile.restype = SturyErr
lib.stury_query_free.argtypes = [vp]
lib.stury_query_eval.argtypes = [vp, vp, cp, sz, u32, vp, EMIT_FN, vp]
lib.stury_query_eval.restype = SturyErr

fmt_toml = lib.stury_format_by_name(b"toml", 4)
fmt_json = lib.stury_format_by_name(b"json", 4)

arena = lib.stury_arena_new()
try:
    toml_src = b'[user]\nname = "ada"\nscore = 99\n'
    doc, out_p, out_len = vp(), u8p(), sz()
    assert lib.stury_build(arena, toml_src, len(toml_src), fmt_toml, None, ctypes.byref(doc)).code == 0
    try:
        err = lib.stury_write(
            arena, doc, fmt_json, None, ctypes.byref(out_p), ctypes.byref(out_len), None,
        )
        assert err.code == 0, err.message
        print(ctypes.string_at(out_p, out_len.value).decode())
    finally:
        lib.stury_doc_free(doc)

    prog = vp()
    assert lib.stury_query_compile(arena, b".user.name", 10, 0, ctypes.byref(prog)).code == 0
    try:
        results = []

        @EMIT_FN
        def on_emit(_ctx, ptr, length):
            results.append(ctypes.string_at(ptr, length).decode())
            return True

        assert lib.stury_query_eval(arena, prog, toml_src, len(toml_src), fmt_toml, None, on_emit, None).code == 0
        print(results)  # ['"ada"']
    finally:
        lib.stury_query_free(prog)
finally:
    lib.stury_arena_free(arena)
```

For C and Python `ctypes` smoke tests and usage examples exercising the core C ABI (documents, queries, schemas, overlays, plus C coverage of HTML rewriting, XPath, and Zstd), see [c_consumer_test.c](../tools/capi_smoke/c_consumer_test.c) and [test_pystury.py](../tools/capi_smoke/test_pystury.py). There is no packaged Python wheel or `import stury` wrapper; load `libstury` directly via `ctypes`.

## See also

- [Library guide](guide.md): native Odin API
- [CLI reference](cli.md): `stury` command line tool
- [Architecture](architecture.md): layered design and package layout
