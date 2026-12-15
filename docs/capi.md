# C API (`libstury`)

`src/capi/stury.h` exposes a C99/C11/C\+\+11 ABI for the `stury` engine across all supported formats, with caller owned arenas and no mutable global state. It covers validation, document inspection and pagination, cross format conversion, range formatting, surgical overlay editing (including jq updates), document diffing, multi-language schema validation/inference/diffing (JSON Schema, SQL DDL, XSD, DTD), jq/JSONPath/SQL/XPath queries (with sandboxed external source resolution and `--where` provenance), streaming HTML rewriting, and Zstandard compression.

## Building `libstury`

Build a native shared library with Odin (requires Odin `dev-2026-12-bf8d7f893` / LLVM 22):

```sh
# macOS
odin build src/capi -build-mode:shared -no-entry-point -collection:stury=src -o:speed -out:build/libstury.dylib

# Linux
odin build src/capi -build-mode:shared -no-entry-point -collection:stury=src -o:speed -out:build/libstury.so

# Windows
odin build src/capi -build-mode:shared -no-entry-point -collection:stury=src -o:speed -out:build/stury.dll
```

For static linking, use `make build-capi-static` (writes `build/capi/libstury.a`) or replace `-build-mode:shared` with `-build-mode:static` (`build/libstury.a` / `build/stury.lib`). When linking `libstury.a` into a C/C\+\+ binary, pass `-pthread` on macOS or `-pthread -lm -ldl` on Linux.

Run the C99, C11, C\+\+11, static archive (`libstury.a`), Python `ctypes`, and Clang ASan FFI tests:

```sh
make test-capi
# or directly (supports --skip-static and --skip-asan):
python3 tools/test_capi.py
```

### Version

`src/capi/stury.h` defines `STURY_ABI_VERSION` (`1u`), `STURY_VERSION_MAJOR` (`0`), `STURY_VERSION_MINOR` (`4`), `STURY_VERSION_PATCH` (`4`), and `STURY_VERSION_STRING` (`"0.4.4"`), and exports:

```c
const char *stury_version(void);     /* returns static NUL-terminated "0.4.4" */
uint32_t    stury_abi_version(void); /* returns STURY_ABI_VERSION (1) */
```

## Ownership, lifetimes, and thread safety

`libstury` holds no global mutable state and never panics across FFI boundaries; every entry point checks `NULL` pointers, format IDs, and length overflow.

- **Caller arena (`stury_arena_t`)**: Created with `stury_arena_new()`, reused with `stury_arena_reset(a)`, and destroyed with `stury_arena_free(a)`.
  - Output byte buffers returned by `stury_write`, `stury_write_ex`, `stury_convert`, `stury_fmt_range`, `stury_overlay_commit`, `stury_overlay_commit_ex`, `stury_inspect`, `stury_doc_page_json`, `stury_schema_check_errors`, `stury_schema_infer`, `stury_schema_diff`, `stury_diff`, `stury_zstd_decompress`, and `stury_zstd_compress` are allocated inside `a` and remain valid until `stury_arena_reset(a)` or `stury_arena_free(a)`. These buffer-producing calls require a non-`NULL` arena.
  - Formatted error messages (`stury_err_t.message`) are also copied into `a`. On all calls other than the buffer-producing calls above, passing `a == NULL` is allowed and falls back to static NUL-terminated error strings.
- **Independent handles (`stury_doc_t`, `stury_overlay_t`, `stury_schema_t`, `stury_jq_t`, `stury_jsonpath_t`, `stury_sql_t`, `stury_xpath_t`, `stury_html_rewriter_t`, `stury_zstd_dict_t`)**: Allocated on the library allocator and freed independently with their matching `*_free` function. Calling `stury_arena_reset(a)` or `stury_arena_free(a)` never invalidates these handles.
- **Borrowing contracts**:
  - `stury_doc_t` borrows the caller's `src` byte buffer; keep `src` alive until `stury_doc_free(doc)`.
  - `stury_overlay_t` borrows its base `stury_doc_t`; keep `doc` alive until `stury_overlay_free(ov)`.
  - Callback slices (`bytes`, `norm_path`) passed to `stury_emit_fn` and `stury_jsonpath_emit_fn` are valid only for the duration of that callback invocation and are **not** guaranteed to be NUL-terminated; copy `len` bytes if retaining them.
- **Thread safety**:
  - Built `stury_doc_t`, compiled `stury_schema_t`, `stury_jq_t`, `stury_jsonpath_t`, `stury_sql_t`, `stury_xpath_t`, and parsed `stury_zstd_dict_t` are immutable and safe to share concurrently across threads.
  - Distinct `stury_arena_t`, `stury_overlay_t`, and `stury_html_rewriter_t` handles may be used concurrently from different threads; do not mutate the same arena, overlay, or rewriter concurrently without external synchronization.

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
| `STURY_ERR_SYNTAX` | `2` | Input syntax error or schema/jq/JSONPath/SQL/XPath compile error. |
| `STURY_ERR_BUDGET` | `3` | Depth, node, memory, step, or entity/alias expansion budget exceeded. |
| `STURY_ERR_NO_MEMORY` | `4` | Allocator out of memory. |
| `STURY_ERR_UNSPELLABLE` | `5` | Target format cannot represent a value (e.g. non-object root for TOML). |
| `STURY_ERR_SCHEMA_INVALID` | `6` | Input parsed cleanly but failed schema validation in `stury_schema_check` or `stury_schema_check_errors`. |
| `STURY_ERR_EDIT_REFUSED` | `7` | Overlay mutation or commit refused (e.g. layout conflict without `reflow`). |
| `STURY_ERR_QUERY_RUNTIME` | `8` | Runtime error during jq, JSONPath, SQL, or XPath evaluation. |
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
| `STURY_FORMAT_UNKNOWN` | `255` | Sentinel returned on failed lookup/detection |

### Capabilities (`stury_caps_t`)

Returned by `stury_format_caps(fmt)`:

| Bitmask | Bit | Meaning |
| --- | --- | --- |
| `STURY_CAP_REWALK` | `1u << 0` | Format supports re-walking sub-spans from their start offset |
| `STURY_CAP_NAMES_AHEAD` | `1u << 1` | Keys precede values (e.g. DSV header / inline keys) |
| `STURY_CAP_BINARY` | `1u << 2` | Binary wire format (CBOR, MessagePack, Arrow, Parquet, XLSX, ODS) |
| `STURY_CAP_JSON_NUMBERS` | `1u << 3` | Numbers match RFC 8259 JSON grammar |
| `STURY_CAP_WALKS_ALONE` | `1u << 4` | Independent walk with no document-wide table state |
| `STURY_CAP_FOLD_CSS` | `1u << 5` | ASCII element and attribute names fold case in CSS selector matching (HTML5) |

### Fact bitmasks (`stury_facts_t`)

Returned by `stury_format_facts(fmt)`, `stury_doc_facts(doc)`, and the optional `stury_facts_t *dropped` out-parameter of `stury_write`, `stury_write_ex`, `stury_convert`, `stury_overlay_commit`, and `stury_overlay_commit_ex`:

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
| `STURY_FACT_ABSENT` | `1u << 16` | Missing tabular cells emitted as empty |
| `STURY_FACT_TEMPLATE_SYNTAX` | `1u << 17` | Live template/interpolation syntax in a string |
| `STURY_FACT_FORMULA` | `1u << 18` | Spreadsheet formula (reported dropped by value-only writes) |
| `STURY_FACT_MERGE` | `1u << 19` | Spreadsheet merged-cell range (reported dropped by value-only writes) |
| `STURY_FACT_HIDDEN` | `1u << 20` | Spreadsheet hidden sheets/rows/columns (reported dropped by value-only writes) |
| `STURY_FACT_LINK` | `1u << 21` | Spreadsheet hyperlink URL or internal sheet target |
| `STURY_FACTS_COMMENTS` | `0x7` | Shorthand for all three comment bits |

## API summary

- **Version**: `stury_version`, `stury_abi_version`
- **Arena**: `stury_arena_new`, `stury_arena_reset`, `stury_arena_free`
- **Formats**: `stury_format_by_name`, `stury_format_of_path`, `stury_format_detect`, `stury_format_caps`, `stury_format_facts`
- **Documents, inspection, pagination, & conversion**: `stury_validate`, `stury_build`, `stury_build_ex`, `stury_inspect`, `stury_doc_free`, `stury_doc_facts`, `stury_doc_node_count`, `stury_doc_page_json`, `stury_write`, `stury_write_ex`, `stury_convert`, `stury_fmt_range` (formats only the minimal syntax node(s) covering a 1-based half-open line:col range `[start_line:start_col, end_line:end_col)` and splices the result back into `src`, taking an optional `const stury_fmt_opts_t *opts` with `indent`, `compact`, `tab`, `sort_keys`, `ascii`, and `budget`), `stury_diff`
- **Schemas (JSON Schema Drafts 4–2020-12, SQL DDL, XSD, DTD)**: `stury_schema_compile`, `stury_schema_compile_ex`, `stury_schema_free`, `stury_schema_check`, `stury_schema_check_errors`, `stury_schema_infer`, `stury_schema_diff`
- **Lossless overlay editing (RFC 6901 JSON Pointer paths & jq updates)**: `stury_overlay_new`, `stury_overlay_free`, `stury_overlay_set_raw`, `stury_overlay_set_string`, `stury_overlay_set_int`, `stury_overlay_set_json`, `stury_overlay_del_path` (deleting a missing path is an idempotent no-op and returns `STURY_OK`), `stury_overlay_apply_jq`, `stury_overlay_commit`, `stury_overlay_commit_ex` (pass `STURY_FORMAT_UNKNOWN` as `target` to commit in the base document's own format, or another format ID to convert the edited document)
- **jq**: `stury_jq_compile`, `stury_jq_free`, `stury_jq_eval`, `stury_jq_eval_ex`
- **RFC 9535 JSONPath**: `stury_jsonpath_compile`, `stury_jsonpath_free`, `stury_jsonpath_eval`
- **Stateless SQL**: `stury_sql_compile`, `stury_sql_free`, `stury_sql_eval`, `stury_sql_eval_ex`
- **W3C XPath 1.0**: `stury_xpath_compile`, `stury_xpath_free`, `stury_xpath_eval`
- **Streaming HTML Rewriter (`lol_html`-style)**: `stury_html_rewriter_new`, `stury_html_rewriter_free`, `stury_html_rewriter_on_element`, `stury_html_rewriter_on_text`, `stury_html_rewriter_write`, `stury_html_rewriter_end`, plus element (`stury_html_el_*`), text chunk (`stury_html_text_*`), and end-tag (`stury_html_end_tag_*`) mutation handles
- **Zstandard (RFC 8878) dictionaries, compression, and decompression**: `stury_zstd_dict_new` (accepts both RFC 8878 §5 formatted dictionaries and raw content dictionaries), `stury_zstd_dict_free`, `stury_zstd_decompress` (supports concatenated frames and optional `stury_budget_t.memory` output limit), `stury_zstd_compress` (`level` `0` = default `3`, or `1..9`)

## Extended inspection, schema, query, and editing APIs

### Document inspection, extended build options, and pagination

- `stury_inspect(a, src, len, fmt, budget, &out_json, &out_json_len)`: inspects `src` and writes a compact UTF-8 JSON metadata summary (format, size, sheets/columns/row counts, facts, etc.) into `a`.
- `stury_build_ex(a, src, len, fmt, opts, &out_doc)`: builds a `stury_doc_t` using an optional `stury_build_opts_t` (`NULL` or zero-initialized = defaults):
  - `struct_size`: `sizeof(stury_build_opts_t)` or `0`.
  - `flags`: bitmask of `STURY_BUILD_NO_HEADER` (`1u << 0`), `STURY_BUILD_ALL_SHEETS` (`1u << 1`), `STURY_BUILD_SKIP_HIDDEN_ROWS` (`1u << 2`), `STURY_BUILD_SKIP_HIDDEN_COLS` (`1u << 3`), `STURY_BUILD_INFER_TYPES` (`1u << 4`), and `STURY_BUILD_SKIP_HIDDEN_SHEETS` (`1u << 5`).
  - `budget`: `stury_budget_t` limits.
  - `sheet_selector`: `STURY_SHEET_SELECTOR_SHEET` (`0`), `STURY_SHEET_SELECTOR_TABLE` (`1`), `STURY_SHEET_SELECTOR_RANGE` (`2`), or `STURY_SHEET_SELECTOR_DEFINED_NAME` (`3`), paired with `sheet_name` / `sheet_name_len`.
  - `header_row`: 1-based worksheet header row (`0` = default/first).
  - `csv_delim`: delimiter byte for CSV/TSV (`0` = format default).
  - `dups_policy`: `STURY_DUPS_DEFAULT` (`0`), `STURY_DUPS_LAST` (`1`), `STURY_DUPS_FIRST` (`2`), `STURY_DUPS_ALL` (`3`), `STURY_DUPS_REFUSE` (`4`), or `STURY_DUPS_GROUP` (`5`).
- `stury_doc_page_json(a, doc, offset, limit, flags, &out_json, &out_json_len, &out_total_rows)`: serializes a paginated UTF-8 JSON view `{"total_rows":N,"offset":O,"limit":L,"headers":[...],"rows":[...],"cell_facts"?:{...}}` into `a` (`limit == 0` defaults to `100`; non-array roots yield 1 row). Pass `STURY_PAGE_INCLUDE_FACTS` (`1u << 0`) in `flags` to include per-cell formulas, comments, and merges keyed by RFC 6901 JSON Pointer.
- `stury_write_ex(a, doc, to, opts, &out, &out_len, &dropped)`: serializes `doc` into format `to` using an optional `stury_write_opts_t` (`NULL` or zero-initialized = compact defaults):
  - `struct_size`: `sizeof(stury_write_opts_t)` or `0`.
  - `flags`: bitmask of `STURY_WRITE_TAB` (`1u << 0`), `STURY_WRITE_SORT_KEYS` (`1u << 1`), `STURY_WRITE_ASCII` (`1u << 2`), `STURY_WRITE_NO_HEADER` (`1u << 3`), `STURY_WRITE_CRLF` (`1u << 4`), `STURY_WRITE_GROW_HEADER` (`1u << 5`), and `STURY_WRITE_ALLOW_MIXED` (`1u << 6`).
  - `indent`: spaces per indent level (`0` with `!STURY_WRITE_TAB` = compact). Formats that do not support indentation (`CSV`, `TSV`, `PLAIN`, `CBOR`, `MSGPACK`, `PARQUET`, `ARROW`, `XLSX`, `ODS`, `DOTENV`) reject non-zero `indent` / `STURY_WRITE_TAB` with `STURY_ERR_INVALID_ARG`.
  - `framing`: JSON record framing — `STURY_FRAMING_NONE` (`0`), `STURY_FRAMING_LINES` (`1`, NDJSON; requires compact output and emits one record per line for root arrays), or `STURY_FRAMING_SEQ` (`2`, RFC 7464 JSON-seq).
  - `delim`: DSV delimiter byte for `CSV`/`TSV`/`PLAIN` (`0` = spec default).
  - `yaml_dialect`: `STURY_YAML_CORE` (`0`), `STURY_YAML_JSON` (`1`), `STURY_YAML_FAILSAFE` (`2`), or `STURY_YAML_1_1` (`3`).
  - `xml_root` / `xml_root_len`: optional XML wrapper element name (valid XML NCName).
  - `sheet_name` / `sheet_name_len`: optional XLSX/ODS worksheet name.

### Multi-language schemas, structured diagnostics, inference, and schema diff

Schema language selector `stury_schema_lang_t`: `STURY_SCHEMA_JSON` (`0`), `STURY_SCHEMA_DDL` (`1`), `STURY_SCHEMA_XSD` (`2`), and `STURY_SCHEMA_DTD` (`3`).

- `stury_schema_compile_ex(a, schema_src, schema_len, lang, &out)`: compiles a schema in any supported language. `STURY_SCHEMA_DDL` compiles with `as_array = true` so the schema validates whole tabular documents (arrays of row objects) directly.
- `stury_schema_check_errors(a, schema, src, len, fmt, build_opts, max_errors, &out_valid, &out_errors_json, &out_errors_json_len)`: validates `src` against `schema` and writes up to `max_errors` (`0` = unlimited) diagnostics into `a` as a UTF-8 JSON array `[{"path":"...","line":N,"col":M,"at":U,"keyword":"...","message":"..."}]`. On validation failure, sets `*out_valid = false`, populates `out_errors_json`, and returns `STURY_ERR_SCHEMA_INVALID`.
- `stury_schema_infer(a, doc, target_lang, &out, &out_len)`: infers a schema from `doc` as `STURY_SCHEMA_JSON` or `STURY_SCHEMA_DDL` into `a` (other languages return `STURY_ERR_UNSUPPORTED`).
- `stury_schema_diff(a, old_schema, new_schema, &out_json, &out_json_len)`: compares two compiled schemas for backward/forward compatibility and writes `{"backward":...,"forward":...,"changes":[...],"witness_backward"?:...,"witness_forward"?:...}` into `a`.

### Sandboxed cross-file queries and provenance (`stury_sql_eval_ex`, `stury_jq_eval_ex`)

`stury_eval_opts_t` configures extended SQL and jq evaluation:

- `struct_size`: `sizeof(stury_eval_opts_t)` or `0`.
- `flags`: bitmask supporting `STURY_EVAL_WHERE` (`1u << 0`). When `STURY_EVAL_WHERE` is set, each emitted result is wrapped in a compact JSON provenance envelope `{"value":<v>,"path":"/...","line":N,"col":M,"at":B}` delivered via `stury_emit_fn`. Constructed or aggregated values omit `path`; binary formats (whose source buffer is not line-oriented text) and unplaced values omit `line`, `col`, and `at`.
- `budget`: `stury_budget_t` resource limits.
- `resolve` / `resolve_ctx`: optional `stury_source_resolve_fn` callback resolving referenced external sources (such as SQL `FROM 'file.csv'` / `JOIN 'file.csv'` or named bindings) to host-owned in-memory byte slices (`*out_fmt = STURY_FORMAT_UNKNOWN` auto-detects from name or bytes; `out_build_opts` is pre-zeroed with `out_build_opts->struct_size` pre-populated to the callee's `sizeof(stury_build_opts_t)` capacity so hosts can check capacity before writing newer fields and leave `struct_size` unchanged). Return `false` to refuse or signal not-found.
- `primary_opts`: optional `const stury_build_opts_t *` for parsing the primary `src`.

- `stury_sql_eval_ex(a, prog, src, len, fmt, opts, emit, emit_ctx)`: evaluates `prog` with optional primary input (`src == NULL` and `len == 0` is permitted when querying solely resolved external sources) and `opts`.
- `stury_jq_eval_ex(a, prog, src, len, fmt, opts, emit, emit_ctx)`: evaluates `prog` with `primary_opts`, optional `resolve`, and `opts->flags`.

### Extended overlay commits, structured JSON assignment, jq updates, and document diff

- `stury_overlay_set_json(a, ov, pointer, pointer_len, json, json_len)`: parses a single strict RFC 8259 JSON value (`null`, boolean, number, string, array, or object — including nested containers and escaped strings) and assigns it structurally at RFC 6901 JSON Pointer `pointer` (including `/-` array append and `/len` append on tabular formats like CSV/TSV). Unlike `stury_overlay_set_raw`, the assigned value carries real structural overlay nodes so every target format (JSON, YAML, TOML, CSV, TSV, XML, etc.) spells it natively. Returns `STURY_ERR_SYNTAX` on malformed JSON.
- `stury_overlay_commit_ex(a, ov, target, flags, &out, &out_len, &dropped)`: commits edits in `ov` into `a` with commit flags:
  - `STURY_COMMIT_REFLOW` (`1u << 0`): allow reflowing layout when format-preserving splice is impossible.
  - `STURY_COMMIT_EDIT_ANCHORS` (`1u << 1`): allow editing YAML anchor definitions.
  - `STURY_COMMIT_OVERWRITE_FORMULAS` (`1u << 2`): allow value-only writes to overwrite spreadsheet formula cells.
- `stury_overlay_apply_jq(a, ov, prog, budget)`: evaluates a compiled jq update filter `prog` against `ov` and reconciles the single output back onto `ov` in place while preserving document-origin formatting.
- `stury_diff(a, old_doc, new_doc, mode, &out_json, &out_json_len)`: compares two parsed documents into `a` according to `stury_diff_mode_t`:
  - `STURY_DIFF_VALUE` (`0`): JSON array of structural changes `[{"path":...,"op":...,"old"?:...,"new"?:...}]`.
  - `STURY_DIFF_SHAPE` (`1`): schema compatibility report `{"backward":...,"forward":...,"changes":[...],"witness_backward"?:...,"witness_forward"?:...}`.
  - `STURY_DIFF_JSON_PATCH` (`2`): RFC 6902 JSON Patch array `[{"op":...,"path":...,"value"?:...}]`.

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

    /* 1. Convert YAML to compact JSON */
    const char *yaml = "# service config\nname: ada\nport: 8080\n";
    uint8_t *json_out = NULL;
    size_t json_len = 0;
    stury_facts_t dropped = 0;

    stury_err_t err = stury_convert(
        arena,
        (const uint8_t *)yaml, strlen(yaml),
        STURY_FORMAT_YAML, STURY_FORMAT_JSON,
        NULL, &json_out, &json_len, &dropped
    );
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
            stury_overlay_set_int(arena, ov, "/port", 5, 9090);
            uint8_t *edited = NULL;
            size_t edited_len = 0;
            if (stury_overlay_commit(arena, ov, STURY_FORMAT_UNKNOWN, false, &edited, &edited_len, NULL).code == STURY_OK) {
                printf("edited:\n%.*s", (int)edited_len, (const char *)edited);
            }
            stury_overlay_free(ov);
        }
        stury_doc_free(doc);
    }

    /* 3. Compile a jq query once and run it on YAML */
    stury_jq_t *prog = NULL;
    if (stury_jq_compile(arena, ".name", 5, &prog).code == STURY_OK) {
        stury_jq_eval(arena, prog, (const uint8_t *)yaml, strlen(yaml), STURY_FORMAT_YAML, NULL, on_jq_value, NULL);
        stury_jq_free(prog);
    }

    stury_arena_free(arena);
    return 0;
}
```

Compile and link (macOS / Linux):

```sh
cc -std=c99 -Wall -Wextra -Werror -Isrc main.c build/libstury.dylib -Wl,-rpath,build -o main
# or with C++11:
c++ -std=c++11 -Wall -Wextra -Werror -Isrc main.cpp build/libstury.so -Wl,-rpath,build -o main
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

lib = ctypes.CDLL("./build/libstury.dylib")  # or libstury.so / stury.dll
vp, cp, sz, u32 = ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_uint32
u8p = ctypes.POINTER(ctypes.c_uint8)

lib.stury_arena_new.restype = vp
lib.stury_arena_free.argtypes = [vp]
lib.stury_format_by_name.argtypes = [cp, sz]
lib.stury_format_by_name.restype = u32
lib.stury_convert.argtypes = [
    vp, cp, sz, u32, u32, vp, ctypes.POINTER(u8p), ctypes.POINTER(sz), ctypes.POINTER(u32)
]
lib.stury_convert.restype = SturyErr
lib.stury_jq_compile.argtypes = [vp, cp, sz, ctypes.POINTER(vp)]
lib.stury_jq_compile.restype = SturyErr
lib.stury_jq_free.argtypes = [vp]
lib.stury_jq_eval.argtypes = [vp, vp, cp, sz, u32, vp, EMIT_FN, vp]
lib.stury_jq_eval.restype = SturyErr

fmt_toml = lib.stury_format_by_name(b"toml", 4)
fmt_json = lib.stury_format_by_name(b"json", 4)

arena = lib.stury_arena_new()
try:
    toml_src = b'[user]\nname = "ada"\nscore = 99\n'
    out_p, out_len = u8p(), sz()
    err = lib.stury_convert(
        arena, toml_src, len(toml_src), fmt_toml, fmt_json,
        None, ctypes.byref(out_p), ctypes.byref(out_len), None,
    )
    assert err.code == 0, err.message
    print(ctypes.string_at(out_p, out_len.value).decode())

    prog = vp()
    assert lib.stury_jq_compile(arena, b".user.name", 10, ctypes.byref(prog)).code == 0
    try:
        results = []

        @EMIT_FN
        def on_emit(_ctx, ptr, length):
            results.append(ctypes.string_at(ptr, length).decode())
            return True

        assert lib.stury_jq_eval(arena, prog, toml_src, len(toml_src), fmt_toml, None, on_emit, None).code == 0
        print(results)  # ['"ada"']
    finally:
        lib.stury_jq_free(prog)
finally:
    lib.stury_arena_free(arena)
```

For C and Python `ctypes` smoke tests and usage examples exercising the core C ABI (documents, queries, schemas, overlays, plus C coverage of HTML rewriting, XPath, and Zstd), see [c_consumer_test.c](../tools/capi_smoke/c_consumer_test.c) and [test_pystury.py](../tools/capi_smoke/test_pystury.py). There is no packaged Python wheel or `import stury` wrapper; load `libstury` directly via `ctypes`.

## See also

- [Library guide](guide.md): native Odin API
- [CLI reference](cli.md): `stury` command line tool
- [Architecture](architecture.md): layered design and package layout
